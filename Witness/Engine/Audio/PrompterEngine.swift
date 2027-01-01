import AVFoundation
import CoreMedia
import Foundation
import Speech
import os

/// On-device teleprompter engine backed by iOS 26 `SpeechAnalyzer` + `SpeechTranscriber`,
/// with WPM auto-scroll, manual tap/rewind stepping, `[cue]` triggers (e.g. `[ride]`, `[doors]`),
/// `UserDefaults` script persistence, and race-free `said.json` writing.
///
/// Safety guarantees:
/// - **Never downloads speech models mid-take**: checks `SpeechTranscriber.isAvailable`, matches
///   `SpeechTranscriber.installedLocales` (falling back to `en-US`), and verifies
///   `AssetInventory.status(forModules:) == .installed` before starting.
/// - **Never overwrites another take's `said.json`**: `stop()` immediately captures and clears
///   `targetFile` and bumps `generation`; each run collects words in its own `RunSession` and
///   checks per-path generation ownership before writing.
/// - **Only writes `said.json` when `config.on == true`** and `saveDirectory != nil`.
final class PrompterEngine: @unchecked Sendable {
    struct Cue: Equatable, Sendable {
        /// Display-word index at which this cue fires (fires when `currentWordIndex >= wordIndex`).
        var wordIndex: Int
        /// Lowercased, trimmed cue name without brackets (e.g. `"ride"`, `"doors"`).
        var name: String
    }

    struct ParsedScript: Equatable, Sendable {
        /// Spoken display words (punctuation/casing preserved, `[cue]` markers removed).
        var displayWords: [String]
        /// Normalized alphanumeric tokens used for fuzzy voice tracking.
        var plainWords: [String]
        /// Maps each `plainWords` index to its owning `displayWords` index.
        var plainToDisplay: [Int]
        /// Maps each `displayWords` index to the first `plainWords` index at or after it (length `displayWords.count + 1`).
        var displayToPlain: [Int]
        /// Ordered cues encountered in the script.
        var cues: [Cue]
        var beats: [ScriptBeat] = []
    }

    struct RunSummary: Equatable, Sendable {
        var scrollMode: String?
        var beatTimestamps: [ScriptBeatTimestamp] = []
    }

    private var stoppedSummary = RunSummary()

    func lastRunSummary() -> RunSummary {
        lock.withLock { stoppedSummary }
    }

    /// Matches Witness v1 `UserDefaults` key so existing scripts carry forward.
    static let scriptDefaultsKey = "script"

    private let defaults: UserDefaults
    private let lock = NSLock()
    private let pcmConverter = PCMConverter()
    private let timerQueue = DispatchQueue(label: "anomaly.witness.prompter.pace", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "anomaly.witness.prompter.audio", qos: .userInitiated)

    // Protected by `lock`.
    private var _state = PrompterState()
    private var parsed = ParsedScript(displayWords: [], plainWords: [], plainToDisplay: [], displayToPlain: [0], cues: [])
    private var currentPlainIndex: Int = 0
    private var firedCueIndices: Set<Int> = []
    private var activeConfig = Setup.Script()
    private var generation: UInt64 = 0
    private var voiceSessionID: UInt64 = 0
    private var cueEpoch: UInt64 = 0
    private var seekCutoffRelS: Double = 0
    private var stateSequence: UInt64 = 0
    private var lastDeliveredSequence: UInt64 = 0
    private var latestGenerationByPath: [String: UInt64] = [:]

    private var activeRun: RunSession?
    private var targetFile: URL?
    private var feed: AsyncStream<AnalyzerInput>.Continuation?
    private var targetFormat: AVAudioFormat?
    private var analyzer: SpeechAnalyzer?
    // Accessed strictly on `audioQueue` (never under `lock`).
    private var audioConverter: AVAudioConverter?
    private var audioConverterGeneration: UInt64 = 0
    private var audioConverterVoiceID: UInt64 = 0
    private var workTask: Task<Void, Never>?
    private var paceTimer: DispatchSourceTimer?
    private var wpmBaseProgress: Double = 0
    private var wpmAnchorTHost: Double = 0
    private var lastBufferEnd: CMTime = .zero

    private var _onState: ((PrompterState) -> Void)?
    private var _onCue: ((String) -> Void)?

    /// Per-take isolated transcript container so a late-finalizing run can never bleed into a newer run.
    private final class RunSession: @unchecked Sendable {
        let generation: UInt64
        let script: String
        let startedTHost: Double
        let configOn: Bool

        private let lock = NSLock()
        private var said: [[String: Any]] = []
        private var cues: [[String: Any]] = []
        private var localeID: String?
        private var firstAudioTHost: Double?
        private var didWrite: Bool = false

        private var beatTimestamps: [ScriptBeatTimestamp] = []
        private var effectiveScrollMode = "tap"

        func setScrollMode(_ mode: String) {
            lock.withLock { effectiveScrollMode = mode }
        }

        func recordBeats(_ beats: [ScriptBeat], through displayIndex: Int, at tHost: Double) {
            lock.withLock {
                // Beats are ordered. Rewinding never resets a beat's first crossing.
                while beatTimestamps.count < beats.count {
                    let beat = beats[beatTimestamps.count]
                    guard beat.wordIndex <= displayIndex else { break }
                    beatTimestamps.append(ScriptBeatTimestamp(
                        index: beat.index, title: beat.title, wordIndex: beat.wordIndex,
                        tHost: tHost, elapsedSeconds: max(0, tHost - startedTHost)
                    ))
                }
            }
        }

        func summary() -> RunSummary {
            lock.withLock { RunSummary(scrollMode: effectiveScrollMode, beatTimestamps: beatTimestamps) }
        }

        init(generation: UInt64, script: String, startedTHost: Double, configOn: Bool) {
            self.generation = generation
            self.script = script
            self.startedTHost = startedTHost
            self.configOn = configOn
        }

        func setLocale(_ id: String) {
            lock.withLock { localeID = id }
        }

        func noteAudioStart(_ tHost: Double) {
            guard tHost.isFinite else { return }
            lock.withLock {
                if firstAudioTHost == nil { firstAudioTHost = tHost }
            }
        }

        func appendSaid(_ entries: [[String: Any]]) {
            guard !entries.isEmpty else { return }
            lock.withLock { said.append(contentsOf: entries) }
        }

        func recordCue(_ name: String, tHost: Double) {
            lock.withLock {
                cues.append([
                    "cue": name,
                    "t_host": SafeJSON.finite(tHost),
                    "offset": SafeJSON.finite(max(0.0, tHost - startedTHost)),
                ])
            }
        }

        func writeOnce(to url: URL) {
            guard configOn else { return }
            let payload: [String: Any]? = lock.withLock {
                guard !didWrite else { return nil }
                didWrite = true
                var dict: [String: Any] = [
                    "script": script,
                    "started": SafeJSON.finite(startedTHost),
                    "words": said,
                ]
                if let localeID { dict["locale"] = localeID }
                if let firstAudioTHost { dict["first_audio_t_host"] = SafeJSON.finite(firstAudioTHost) }
                if !cues.isEmpty { dict["cues"] = cues }
                return dict
            }
            guard let payload else { return }
            SafeJSON.write(payload, to: url)
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var saved = defaults.string(forKey: Self.scriptDefaultsKey) ?? ""
        if saved.utf8.count > ScriptDocumentParser.maxFileBytes {
            defaults.removeObject(forKey: Self.scriptDefaultsKey)
            saved = ""
        }
        let p = Self.parseScript(saved)
        self.parsed = p
        self._state = PrompterState(
            script: saved,
            words: p.displayWords,
            currentWordIndex: 0,
            isListening: false,
            isRunning: false,
            statusNote: nil,
            pendingCue: nil
        )
        _state.beats = parsed.beats
        updateActiveBeatLocked()
    }

    deinit {
        let (timer, cont, task, prevAnalyzer) = lock.withLock {
            () -> (DispatchSourceTimer?, AsyncStream<AnalyzerInput>.Continuation?, Task<Void, Never>?, SpeechAnalyzer?) in
            generation &+= 1
            voiceSessionID &+= 1
            cueEpoch &+= 1
            let t = paceTimer; paceTimer = nil
            let f = feed; feed = nil
            let w = workTask; workTask = nil
            let a = analyzer; analyzer = nil
            targetFile = nil
            activeRun = nil
            return (t, f, w, a)
        }
        timer?.cancel()
        cont?.finish()
        task?.cancel()
        if let prevAnalyzer {
            Task { await prevAnalyzer.cancelAndFinishNow() }
        }
    }

    // MARK: - Public State & Callbacks

    var state: PrompterState {
        lock.withLock { _state }
    }

    var script: String {
        lock.withLock { _state.script }
    }

    var onState: ((PrompterState) -> Void)? {
        get { lock.withLock { _onState } }
        set { lock.withLock { _onState = newValue } }
    }

    var onCue: ((String) -> Void)? {
        get { lock.withLock { _onCue } }
        set { lock.withLock { _onCue = newValue } }
    }

    // MARK: - Lifecycle

    /// Starts (or resets) the prompter for a take.
    /// Does not write `said.json` or start speech/WPM when `config.on == false`.
    func start(script: String, config: Setup.Script, saveDirectory: URL?, startAtWordIndex: Int = 0) {
        let now = ClockSync.hostTimeNow()
        let micGranted = AVAudioApplication.shared.recordPermission == .granted

        let prep = lock.withLock { () -> (
            prevTimer: DispatchSourceTimer?,
            prevFeed: AsyncStream<AnalyzerInput>.Continuation?,
            prevTask: Task<Void, Never>?,
            prevAnalyzer: SpeechAnalyzer?,
            prevRun: RunSession?,
            prevFile: URL?,
            prevGen: UInt64,
            run: RunSession?,
            runGen: UInt64,
            voiceID: UInt64,
            epoch: UInt64,
            initialCues: [String],
            shouldStartVoice: Bool,
            snap: PrompterState,
            seq: UInt64
        ) in
            // Detach any prior unstopped run cleanly.
            let prevGen = generation
            let prevTimer = paceTimer; paceTimer = nil
            let prevFeed = feed; feed = nil
            let prevTask = workTask; workTask = nil
            let prevAnalyzer = analyzer; analyzer = nil
            let prevRun = activeRun; activeRun = nil
            let prevFile = targetFile; targetFile = nil
            targetFormat = nil
            lastBufferEnd = .zero
            seekCutoffRelS = 0

            generation &+= 1
            voiceSessionID &+= 1
            cueEpoch &+= 1
            let runGen = generation
            let voiceID = voiceSessionID
            let epoch = cueEpoch

            if script != _state.script {
                defaults.set(script, forKey: Self.scriptDefaultsKey)
                parsed = Self.parseScript(script)
                _state.script = script
                _state.words = parsed.displayWords
            }

            activeConfig = config
            let startIndex = saveDirectory == nil && parsed.displayWords.indices.contains(startAtWordIndex)
                ? startAtWordIndex : 0
            currentPlainIndex = parsed.displayToPlain[startIndex]
            firedCueIndices = Set(parsed.cues.indices.filter { parsed.cues[$0].wordIndex < startIndex })
            _state.currentWordIndex = startIndex
            _state.wordProgress = Double(startIndex)
            wpmBaseProgress = _state.wordProgress
            wpmAnchorTHost = now
            _state.beats = parsed.beats
            updateActiveBeatLocked()
            _state.isPaused = false
            _state.isUsingAutoFallback = false
            _state.effectiveScrollMode = Self.modeName(config.move)
            _state.pendingCue = nil
            _state.isListening = false
            _state.statusNote = nil

            guard config.on else {
                _state.isRunning = false
                let (snap, seq) = consumeSnapshotLocked()
                return (prevTimer, prevFeed, prevTask, prevAnalyzer, prevRun, prevFile, prevGen,
                        nil, runGen, voiceID, epoch, [], false, snap, seq)
            }

            let file = saveDirectory?.appending(path: "said.json")
            targetFile = file
            if let file {
                latestGenerationByPath[file.path] = runGen
                // Keep map bounded across very long sessions.
                if latestGenerationByPath.count > 256 {
                    latestGenerationByPath = latestGenerationByPath.filter { $0.value + 128 >= runGen }
                }
            }

            let run = RunSession(generation: runGen, script: script, startedTHost: now, configOn: true)
            activeRun = run
            _state.isRunning = true

            run.setScrollMode(_state.effectiveScrollMode)
            run.recordBeats(parsed.beats, through: startIndex, at: now)
            let leading = collectCuesLocked(upTo: startIndex, at: now)

            var startVoice = false
            switch config.move {
            case .tap:
                break
            case .speed:
                startWPMTimerLocked(at: now)
            case .voice:
                if let reason = voiceStartBlockReasonLocked(micGranted: micGranted) {
                    activateAutoFallbackLocked(note: reason)
                } else {
                    startVoice = true
                }
            }

            let (snap, seq) = consumeSnapshotLocked()
            return (prevTimer, prevFeed, prevTask, prevAnalyzer, prevRun, prevFile, prevGen,
                    run, runGen, voiceID, epoch, leading, startVoice, snap, seq)
        }

        // Tear down any superseded run outside the lock.
        prep.prevTimer?.cancel()
        prep.prevFeed?.finish()
        prep.prevTask?.cancel()
        if let prevAnalyzer = prep.prevAnalyzer {
            Task { await prevAnalyzer.cancelAndFinishNow() }
        }
        if let prevRun = prep.prevRun, let prevFile = prep.prevFile, prevRun.configOn {
            let owns = lock.withLock { latestGenerationByPath[prevFile.path] == prep.prevGen }
            if owns {
                prevRun.writeOnce(to: prevFile)
            }
        }

        deliver(
            state: prep.snap,
            seq: prep.seq,
            cues: prep.initialCues,
            cueToken: (prep.runGen, prep.epoch)
        )

        if prep.shouldStartVoice, let run = prep.run {
            launchVoiceSession(run: run, voiceID: prep.voiceID)
        }
    }

    /// Immediately captures and clears `targetFile`, stops pacing/listening, finalizes any active
    /// `SpeechAnalyzer` (with a bounded timeout), and writes `said.json` iff `config.on == true`
    /// and this generation still owns the captured path.
    func stop() async {
        let captured = lock.withLock { takeStopSnapshotLocked() }
        captured.timer?.cancel()
        deliver(state: captured.snap, seq: captured.seq, cues: [])
        captured.feed?.finish()

        if let analyzer = captured.analyzer {
            let finalizeSucceeded = OSAllocatedUnfairLock(initialState: false)
            let completed = await awaitWithTimeout(seconds: 0.7) {
                do {
                    try await analyzer.finalizeAndFinishThroughEndOfInput()
                    finalizeSucceeded.withLock { $0 = true }
                } catch {
                    AppLogger.warn("prompter", "SpeechAnalyzer finalize failed: \(error.localizedDescription)")
                }
            } onTimeout: {
                AppLogger.warn("prompter", "SpeechAnalyzer finalize timed out; cancelling asynchronously")
                Task.detached { await analyzer.cancelAndFinishNow() }
            }
            let finalized = completed && finalizeSucceeded.withLock { $0 }
            if completed && !finalized {
                Task.detached { await analyzer.cancelAndFinishNow() }
            }
            if let work = captured.work {
                if !finalized { work.cancel() }
                _ = await awaitWithTimeout(seconds: 0.3) {
                    await work.value
                } onTimeout: {
                    work.cancel()
                }
            }
        } else if let work = captured.work {
            work.cancel()
            _ = await awaitWithTimeout(seconds: 1.0) {
                await work.value
            }
        }

        if let run = captured.run,
           run.configOn,
           run.generation == captured.generation,
           let file = captured.file {
            let stillOwnsPath = lock.withLock { latestGenerationByPath[file.path] == captured.generation }
            if stillOwnsPath {
                run.writeOnce(to: file)
            }
        }
    }

    /// Feeds a captured audio `CMSampleBuffer` (any LPCM bit depth/layout, including 24-bit packed int
    /// and multi-channel FOA) into the active `SpeechAnalyzer` with an aligned `bufferStartTime`.
    func feedAudio(_ sampleBuffer: CMSampleBuffer, tHost: Double) {
        let target: (run: RunSession, voiceID: UInt64, dstFormat: AVAudioFormat)? = lock.withLock {
            guard feed != nil, let dstFormat = targetFormat, let run = activeRun else { return nil }
            return (run, voiceSessionID, dstFormat)
        }
        guard let target else { return }

        guard let decoded = pcmConverter.decode(sampleBuffer),
              let mono = decoded.channels.first,
              !mono.isEmpty,
              let srcFormat = AVAudioFormat(standardFormatWithSampleRate: decoded.sampleRate, channels: 1),
              let srcBuffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(mono.count)),
              let srcData = srcBuffer.floatChannelData else {
            return
        }
        srcBuffer.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            memcpy(srcData[0], base, mono.count * MemoryLayout<Float>.size)
        }

        let run = target.run
        let voiceID = target.voiceID
        let dstFormat = target.dstFormat
        audioQueue.async { [weak self] in
            guard let self else { return }
            let stillActive = self.lock.withLock {
                self.activeRun === run
                    && self.generation == run.generation
                    && self.voiceSessionID == voiceID
                    && self.feed != nil
            }
            guard stillActive else { return }

            let outBuffer: AVAudioPCMBuffer
            if srcFormat == dstFormat {
                outBuffer = srcBuffer
            } else {
                if self.audioConverterGeneration != run.generation
                    || self.audioConverterVoiceID != voiceID
                    || self.audioConverter?.inputFormat != srcFormat
                    || self.audioConverter?.outputFormat != dstFormat {
                    let conv = AVAudioConverter(from: srcFormat, to: dstFormat)
                    conv?.primeMethod = .none
                    self.audioConverter = conv
                    self.audioConverterGeneration = run.generation
                    self.audioConverterVoiceID = voiceID
                }
                guard let conv = self.audioConverter else { return }
                let ratio = dstFormat.sampleRate / srcFormat.sampleRate
                let outCap = AVAudioFrameCount(max(1.0, (Double(srcBuffer.frameLength) * ratio).rounded(.up))) + 32
                guard let dst = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: outCap) else { return }
                var supplied = false
                var convError: NSError?
                let status = conv.convert(to: dst, error: &convError) { _, outStatus in
                    if supplied {
                        outStatus.pointee = .noDataNow
                        return nil
                    }
                    supplied = true
                    outStatus.pointee = .haveData
                    return srcBuffer
                }
                guard status != .error, convError == nil, dst.frameLength > 0 else { return }
                outBuffer = dst
            }

            let prepared: (AsyncStream<AnalyzerInput>.Continuation, AnalyzerInput)? = self.lock.withLock {
                guard self.activeRun === run,
                      self.generation == run.generation,
                      self.voiceSessionID == voiceID,
                      let feed = self.feed else { return nil }
                run.noteAudioStart(tHost)
                let startTime: CMTime?
                if tHost.isFinite, dstFormat.sampleRate > 0, dstFormat.sampleRate.isFinite {
                    let scale = CMTimeScale(max(1, Int32(clamping: Int64(dstFormat.sampleRate.rounded()))))
                    let rawRel = max(0.0, tHost - run.startedTHost)
                    let rawStart = CMTime(seconds: rawRel, preferredTimescale: scale)
                    let prevEnd = self.lastBufferEnd.isNumeric
                        ? CMTimeConvertScale(self.lastBufferEnd, timescale: scale, method: .roundTowardPositiveInfinity)
                        : CMTime(value: 0, timescale: scale)
                    // Keep bufferStartTime monotonically non-overlapping in exact sample-rate ticks.
                    let start = CMTimeMaximum(rawStart, prevEnd)
                    let dur = CMTime(value: Int64(outBuffer.frameLength), timescale: scale)
                    self.lastBufferEnd = CMTimeAdd(start, dur)
                    startTime = start
                } else {
                    startTime = nil
                }
                return (feed, AnalyzerInput(buffer: outBuffer, bufferStartTime: startTime))
            }

            if let (continuation, input) = prepared {
                continuation.yield(input)
            }
        }
    }

    /// Runs `operation` in an unstructured task so a hung `SpeechAnalyzer` that ignores cancellation
    /// cannot block `stop()` past `seconds` (unlike `withTaskGroup`, which awaits all children).
    private func awaitWithTimeout(
        seconds: Double,
        operation: @escaping @Sendable () async -> Void,
        onTimeout: (@Sendable () -> Void)? = nil
    ) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let finished = OSAllocatedUnfairLock(initialState: false)
            let timeout = DispatchWorkItem {
                let shouldResume = finished.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    onTimeout?()
                    cont.resume(returning: false)
                }
            }
            timerQueue.asyncAfter(deadline: .now() + max(0.05, seconds), execute: timeout)
            Task.detached {
                await operation()
                let shouldResume = finished.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    timeout.cancel()
                    cont.resume(returning: true)
                }
            }
        }
    }

    // MARK: - Script Editing & Navigation

    func updateScript(_ script: String) {
        guard script.utf8.count <= ScriptDocumentParser.maxFileBytes else { return }
        let now = ClockSync.hostTimeNow()
        let update: (PrompterState, UInt64)? = lock.withLock {
            guard script != _state.script else { return nil }
            parsed = Self.parseScript(script)
            defaults.set(script, forKey: Self.scriptDefaultsKey)
            _state.script = script
            _state.words = parsed.displayWords
            _state.beats = parsed.beats
            _state.currentWordIndex = 0
            _state.pendingCue = nil
            currentPlainIndex = 0
            firedCueIndices.removeAll(keepingCapacity: true)
            cueEpoch &+= 1
            seekCutoffRelS = currentAudioCutoffLocked(at: now)
            _state.wordProgress = 0
            updateActiveBeatLocked()
            startWPMTimerLocked(at: now)
            return consumeSnapshotLocked()
        }
        if let (snap, seq) = update {
            deliver(state: snap, seq: seq, cues: [])
        }
    }

    /// Advances (`delta > 0`) or rewinds (`delta < 0`) by `delta` display words.
    /// Works in all modes (including as a fallback when voice recognition is unavailable).
    func step(delta: Int) {
        guard delta != 0 else { return }
        navigate { current in current + min(delta, Int.max - current) }
    }

    func seek(toWordIndex index: Int) {
        navigate { _ in index }
    }

    private func navigate(_ destination: (Int) -> Int) {
        let result = lock.withLock { () -> (snap: PrompterState, seq: UInt64, cues: [String], gen: UInt64, epoch: UInt64) in
            let now = ClockSync.hostTimeNow()
            let next = max(0, min(parsed.displayWords.count, destination(_state.currentWordIndex)))
            if next < _state.currentWordIndex { cueEpoch &+= 1 }
            seekCutoffRelS = currentAudioCutoffLocked(at: now)
            let cues = moveLocked(toDisplayIndex: next, at: now, allowBackward: true)
            _state.wordProgress = Double(next)
            wpmBaseProgress = _state.wordProgress
            wpmAnchorTHost = now
            let (snap, seq) = consumeSnapshotLocked()
            return (snap, seq, cues, generation, cueEpoch)
        }
        deliver(state: result.snap, seq: result.seq, cues: result.cues, cueToken: (result.gen, result.epoch))
    }

    func setPaused(_ paused: Bool) {
        let update: (PrompterState, UInt64)? = lock.withLock {
            guard _state.isRunning, _state.isPaused != paused else { return nil }
            _state.isPaused = paused
            if paused {
                paceTimer?.cancel()
                paceTimer = nil
                wpmBaseProgress = _state.wordProgress
            } else {
                let now = ClockSync.hostTimeNow()
                if _state.isListening { seekCutoffRelS = currentAudioCutoffLocked(at: now) }
                startWPMTimerLocked(at: now)
            }
            return consumeSnapshotLocked()
        }
        if let (snap, seq) = update { deliver(state: snap, seq: seq, cues: []) }
    }

    func togglePlayPause(config: Setup.Script) {
        let current = state
        if !current.isRunning {
            start(script: current.script, config: config, saveDirectory: nil, startAtWordIndex: current.currentWordIndex)
        } else if current.isPaused {
            if !current.words.isEmpty, current.currentWordIndex >= current.words.count {
                seek(toWordIndex: 0)
            }
            setPaused(false)
        } else {
            setPaused(true)
        }
    }

    /// Rewinds to the start of the script and clears fired cues.
    func reset() {
        let now = ClockSync.hostTimeNow()
        let result = lock.withLock { () -> (PrompterState, UInt64) in
            _state.currentWordIndex = 0
            _state.pendingCue = nil
            currentPlainIndex = 0
            firedCueIndices.removeAll(keepingCapacity: true)
            cueEpoch &+= 1
            seekCutoffRelS = currentAudioCutoffLocked(at: now)
            _state.wordProgress = 0
            updateActiveBeatLocked()
            wpmBaseProgress = 0
            wpmAnchorTHost = now
            return consumeSnapshotLocked()
        }
        deliver(state: result.0, seq: result.1, cues: [])
    }

    /// Alias for `reset()`.
    func rewind() {
        reset()
    }

    /// Clears `state.pendingCue` after the UI has acknowledged it.
    func clearPendingCue() {
        let result: (PrompterState, UInt64)? = lock.withLock {
            guard _state.pendingCue != nil else { return nil }
            _state.pendingCue = nil
            return consumeSnapshotLocked()
        }
        if let (snap, seq) = result {
            deliver(state: snap, seq: seq, cues: [])
        }
    }

    /// Allows switching between `.tap`, `.speed` (WPM), and `.voice`, toggling `on`,
    /// or adjusting WPM pace mid-take.
    func updateConfig(_ config: Setup.Script) {
        let micGranted = AVAudioApplication.shared.recordPermission == .granted
        let action = lock.withLock { () -> (
            feed: AsyncStream<AnalyzerInput>.Continuation?, task: Task<Void, Never>?,
            analyzer: SpeechAnalyzer?, voiceRun: RunSession?, voiceID: UInt64,
            update: (PrompterState, UInt64)?
        ) in
            let previous = activeConfig
            activeConfig = config
            guard previous.on != config.on || previous.move != config.move else {
                if previous.pace != config.pace, activeConfig.move == .speed || _state.isUsingAutoFallback {
                    startWPMTimerLocked(at: ClockSync.hostTimeNow())
                }
                return (nil, nil, nil, nil, voiceSessionID, nil)
            }

            voiceSessionID &+= 1
            let oldFeed = feed; feed = nil
            let oldTask = workTask; workTask = nil
            let oldAnalyzer = analyzer; analyzer = nil
            targetFormat = nil
            lastBufferEnd = .zero
            paceTimer?.cancel()
            paceTimer = nil
            _state.isListening = false
            _state.statusNote = nil
            _state.isUsingAutoFallback = false
            _state.effectiveScrollMode = Self.modeName(config.move)
            var voiceRun: RunSession?
            if _state.isRunning, config.on {
                activeRun?.setScrollMode(_state.effectiveScrollMode)
                if config.move == .voice {
                    if let reason = voiceStartBlockReasonLocked(micGranted: micGranted) {
                        activateAutoFallbackLocked(note: reason)
                    } else {
                        voiceRun = activeRun
                    }
                } else if config.move == .speed {
                    startWPMTimerLocked(at: ClockSync.hostTimeNow())
                }
            }
            return (oldFeed, oldTask, oldAnalyzer, voiceRun, voiceSessionID, consumeSnapshotLocked())
        }
        action.feed?.finish()
        action.task?.cancel()
        if let oldAnalyzer = action.analyzer {
            Task { await oldAnalyzer.cancelAndFinishNow() }
        }
        if let (snap, seq) = action.update { deliver(state: snap, seq: seq, cues: []) }
        if let run = action.voiceRun { launchVoiceSession(run: run, voiceID: action.voiceID) }
    }

    private static func modeName(_ move: Setup.Script.Move) -> String {
        switch move {
        case .voice: return "voice"
        case .speed: return "auto"
        case .tap: return "tap"
        }
    }

    // MARK: - Permissions Helper

    /// On-device `SpeechAnalyzer`/`SpeechTranscriber` needs only microphone access, not
    /// `SFSpeechRecognizer`'s server-based Speech Recognition authorization.
    static func speechPermissionState() -> PermissionState { .granted }

    static func requestSpeechPermission() async -> PermissionState { .granted }

    // MARK: - Speech Model Status & Pre-Take Installation

    enum SpeechModelStatus: Equatable, Sendable {
        case unavailable
        case installed(localeID: String)
        case notInstalled(localeID: String)
        case downloading(localeID: String)
        case unsupported(localeID: String)
    }

    static func uiState(from status: SpeechModelStatus) -> SpeechModelUIState {
        switch status {
        case .unavailable: return .unavailable
        case .installed(let id): return .installed(localeID: id)
        case .notInstalled(let id): return .notInstalled(localeID: id)
        case .downloading(let id): return .downloading(localeID: id, fraction: nil)
        case .unsupported(let id): return .unsupported(localeID: id)
        }
    }

    func setSpeechModelState(_ modelState: SpeechModelUIState) {
        let (snap, seq) = lock.withLock {
            _state.speechModel = modelState
            return consumeSnapshotLocked()
        }
        deliver(state: snap, seq: seq, cues: [])
    }

    private static func makeTranscriber(locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
    }

    private static func resolveTargetLocale(preferred: Locale) async -> Locale? {
        if let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return equivalent
        }
        return await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "en-US"))
    }

    /// Checks the on-device `SpeechTranscriber` model status for `preferred` (falling back to `en-US`)
    /// without triggering any download.
    static func speechModelStatus(preferred: Locale = .current) async -> SpeechModelStatus {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        guard let target = await resolveTargetLocale(preferred: preferred) else {
            let installed = await SpeechTranscriber.installedLocales
            if let fallback = selectInstalledLocale(preferred: preferred, installed: installed) {
                let status = await AssetInventory.status(forModules: [makeTranscriber(locale: fallback)])
                if status == .installed {
                    return .installed(localeID: fallback.identifier(.bcp47))
                }
            }
            return .unsupported(localeID: preferred.identifier(.bcp47))
        }
        let tag = target.identifier(.bcp47)
        let status = await AssetInventory.status(forModules: [makeTranscriber(locale: target)])
        switch status {
        case .installed: return .installed(localeID: tag)
        case .supported: return .notInstalled(localeID: tag)
        case .downloading: return .downloading(localeID: tag)
        case .unsupported: return .unsupported(localeID: tag)
        @unknown default: return .unavailable
        }
    }

    /// Explicitly downloads and installs the on-device `SpeechTranscriber` model for `preferred`
    /// (falling back to `en-US`). Invoke only from an explicit user action outside an active take;
    /// `runVoiceSession` never calls this.
    @discardableResult
    static func installSpeechModel(
        preferred: Locale = .current,
        onProgress: (@Sendable (Progress) -> Void)? = nil
    ) async throws -> SpeechModelStatus {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        guard let target = await resolveTargetLocale(preferred: preferred) else {
            return .unsupported(localeID: preferred.identifier(.bcp47))
        }
        let tag = target.identifier(.bcp47)
        let transcriber = makeTranscriber(locale: target)
        let status = await AssetInventory.status(forModules: [transcriber])
        if status == .installed { return .installed(localeID: tag) }
        if status == .unsupported { return .unsupported(localeID: tag) }
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            onProgress?(request.progress)
            try await request.downloadAndInstall()
        }
        return await speechModelStatus(preferred: preferred)
    }

    // MARK: - Pure-Swift Script Parsing & Voice Matching

    /// Parses a script into spoken display words, normalized tokens, and `[cue]` markers
    /// (both standalone-line cues like `[ride]` / `[doors]` and inline `[cue]` markers).
    static func parseScript(_ script: String) -> ParsedScript {
        let doc = ScriptDocumentParser.parse(script)
        var plainWords: [String] = []
        var plainToDisplay: [Int] = []
        var displayToPlain: [Int] = []
        for (index, word) in doc.displayWords.enumerated() {
            displayToPlain.append(plainWords.count)
            for token in normalizeWords(word) {
                plainWords.append(token)
                plainToDisplay.append(index)
            }
        }
        displayToPlain.append(plainWords.count)
        return ParsedScript(
            displayWords: doc.displayWords,
            plainWords: plainWords,
            plainToDisplay: plainToDisplay,
            displayToPlain: displayToPlain,
            cues: doc.cues.map { Cue(wordIndex: $0.wordIndex, name: $0.normalized) },
            beats: doc.beats
        )
    }

    /// Normalizes text into lowercase alphanumeric/`&` matching tokens (stripping apostrophes & punctuation).
    static func normalizeWords(_ text: String) -> [String] {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'&"))
        return text
            .lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .components(separatedBy: allowed.inverted)
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
    }

    /// Matches the tail of `heard` against a forward lookahead window of normalized `words`,
    /// returning the new exclusive plain-word index (`> currentIndex`) when a confident match is found.
    static func matchPosition(heard: String, words: [String], currentIndex: Int) -> Int? {
        guard !words.isEmpty, currentIndex < words.count else { return nil }
        let tail = Array(normalizeWords(heard).suffix(4))
        guard let last = tail.last else { return nil }

        let lo = max(0, currentIndex - 1)
        let hi = min(words.count, currentIndex + 16)
        guard lo < hi else { return nil }

        var bestMatches = 0
        var bestPos = -1
        var bestScore = Int.min

        for p in lo..<hi where words[p] == last {
            var matched = 1
            for k in 1..<4 where k < tail.count && p - k >= 0 {
                if words[p - k] == tail[tail.count - 1 - k] {
                    matched += 1
                }
            }
            let near = p - currentIndex
            let confident = (matched >= 2) || (near <= 1 && last.count > 2) || (near <= 0)
            guard confident else { continue }
            let score = matched * 4 - max(0, near)
            if bestPos < 0 || score > bestScore {
                bestMatches = matched
                bestPos = p
                bestScore = score
            }
        }

        if bestMatches > 0, bestPos >= currentIndex { return bestPos + 1 }

        // A longer jump requires a consecutive phrase. Keep the nearest tie.
        guard tail.count >= 3, hi < words.count else { return nil }
        bestMatches = 2
        bestPos = -1
        for p in hi..<min(words.count, currentIndex + 48) where words[p] == last {
            var matched = 1
            while matched < tail.count, p >= matched,
                  words[p - matched] == tail[tail.count - 1 - matched] {
                matched += 1
            }
            if matched > bestMatches {
                bestMatches = matched
                bestPos = p
                if matched == tail.count { break }
            }
        }
        return bestPos < 0 ? nil : bestPos + 1
    }

    /// Picks the best already-installed locale matching `preferred`, falling back to `en-US` (then any `en`).
    static func selectInstalledLocale(
        preferred: Locale = .current,
        equivalent: Locale? = nil,
        installed: [Locale]
    ) -> Locale? {
        guard !installed.isEmpty else { return nil }
        func bcp(_ l: Locale) -> String { l.identifier(.bcp47).lowercased() }

        let candidates = [equivalent, preferred].compactMap { $0 }
        for cand in candidates {
            let tag = bcp(cand)
            if let exact = installed.first(where: { bcp($0) == tag }) {
                return exact
            }
        }
        if let lang = preferred.language.languageCode?.identifier.lowercased() {
            if let region = preferred.region?.identifier.lowercased(),
               let match = installed.first(where: {
                   $0.language.languageCode?.identifier.lowercased() == lang &&
                   $0.region?.identifier.lowercased() == region
               }) {
                return match
            }
            if let match = installed.first(where: {
                $0.language.languageCode?.identifier.lowercased() == lang
            }) {
                return match
            }
        }
        if let enUS = installed.first(where: { bcp($0) == "en-us" }) {
            return enUS
        }
        if let enAny = installed.first(where: {
            $0.language.languageCode?.identifier.lowercased() == "en"
        }) {
            return enAny
        }
        return nil
    }

    // MARK: - Voice Session (No Mid-Take Downloads)

    private func voiceStartBlockReasonLocked(micGranted: Bool) -> String? {
        if parsed.displayWords.isEmpty {
            return "Add script text to follow your voice"
        }
        if Self.speechPermissionState() == .denied { return "Auto-scrolling · Speech access off" }
        if !micGranted { return "Auto-scrolling · Mic access off" }
        if !SpeechTranscriber.isAvailable {
            return "Auto-scrolling · Voice unavailable"
        }
        return nil
    }

    private func launchVoiceSession(run: RunSession, voiceID: UInt64) {
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.runVoiceSession(run: run, voiceID: voiceID)
        }
        let accepted = lock.withLock { () -> Bool in
            guard generation == run.generation,
                  voiceSessionID == voiceID,
                  activeRun === run,
                  _state.isRunning,
                  activeConfig.on,
                  activeConfig.move == .voice else { return false }
            workTask = task
            return true
        }
        if !accepted {
            task.cancel()
        }
    }

    private func runVoiceSession(run: RunSession, voiceID: UInt64) async {
        let gen = run.generation
        let installed = await SpeechTranscriber.installedLocales
        guard isCurrentVoice(gen, voiceID: voiceID), !Task.isCancelled else { return }

        let equivalent = await SpeechTranscriber.supportedLocale(equivalentTo: .current)
        guard isCurrentVoice(gen, voiceID: voiceID), !Task.isCancelled else { return }

        guard let chosenLocale = Self.selectInstalledLocale(
            preferred: .current,
            equivalent: equivalent,
            installed: installed
        ) else {
            // Probe status solely to produce an accurate statusNote; NEVER call downloadAndInstall().
            let probeLocale = equivalent ?? Locale(identifier: "en-US")
            let probe = Self.makeTranscriber(locale: probeLocale)
            let status = await AssetInventory.status(forModules: [probe])
            guard isCurrentVoice(gen, voiceID: voiceID), !Task.isCancelled else { return }
            activateAutoFallback(note: Self.note(for: status), generation: gen, voiceID: voiceID)
            return
        }

        let transcriber = Self.makeTranscriber(locale: chosenLocale)

        let assetStatus = await AssetInventory.status(forModules: [transcriber])
        guard isCurrentVoice(gen, voiceID: voiceID), !Task.isCancelled else { return }
        guard assetStatus == .installed else {
            activateAutoFallback(note: Self.note(for: assetStatus), generation: gen, voiceID: voiceID)
            return
        }

        guard let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            activateAutoFallback(note: "Auto-scrolling · Voice unavailable", generation: gen, voiceID: voiceID)
            return
        }
        guard isCurrentVoice(gen, voiceID: voiceID), !Task.isCancelled else { return }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream(
            bufferingPolicy: .bufferingNewest(64)
        )

        let chosenTag = chosenLocale.identifier(.bcp47)
        let currentLang = Locale.current.language.languageCode?.identifier.lowercased()
        let chosenLang = chosenLocale.language.languageCode?.identifier.lowercased()
        let fallbackNote: String? = (currentLang != nil && chosenLang != currentLang)
            ? "Listening (\(chosenTag))"
            : nil
        run.setLocale(chosenTag)

        // Start the analyzer BEFORE publishing it so stop() can never finalize an unstarted instance.
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            continuation.finish()
            activateAutoFallback(note: "Auto-scrolling · Voice unavailable", generation: gen, voiceID: voiceID)
            await analyzer.cancelAndFinishNow()
            return
        }

        let attached: (PrompterState, UInt64)? = lock.withLock {
            guard generation == gen,
                  voiceSessionID == voiceID,
                  activeRun === run,
                  _state.isRunning,
                  activeConfig.on,
                  activeConfig.move == .voice,
                  !Task.isCancelled else { return nil }
            self.targetFormat = bestFormat
            self.feed = continuation
            self.analyzer = analyzer
            self.lastBufferEnd = .zero
            self._state.isListening = true
            self._state.isUsingAutoFallback = false
            self._state.effectiveScrollMode = "voice"
            run.setScrollMode("voice")
            self._state.statusNote = fallbackNote
            return self.consumeSnapshotLocked()
        }
        guard let (snap, seq) = attached else {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
            return
        }
        deliver(state: snap, seq: seq, cues: [])

        do {
            for try await result in transcriber.results {
                if Task.isCancelled { break }
                if isCurrentVoice(gen, voiceID: voiceID) {
                    let cutoff = lock.withLock { seekCutoffRelS }
                    let rangeEnd = result.range.end
                    var resultEndS: Double? = (rangeEnd.isNumeric && rangeEnd.seconds.isFinite) ? rangeEnd.seconds : nil
                    var heardForMatch: String?
                    if cutoff > 0 {
                        var sawTimedRun = false
                        var postCutoff = ""
                        var maxRunEnd: Double?
                        for attrRun in result.text.runs {
                            if let r = attrRun.audioTimeRange, r.end.isNumeric, r.end.seconds.isFinite {
                                sawTimedRun = true
                                let endS = r.end.seconds
                                if let cur = maxRunEnd {
                                    if endS > cur { maxRunEnd = endS }
                                } else {
                                    maxRunEnd = endS
                                }
                                if endS > cutoff {
                                    postCutoff.append(contentsOf: result.text[attrRun.range].characters)
                                }
                            } else if !postCutoff.isEmpty {
                                postCutoff.append(contentsOf: result.text[attrRun.range].characters)
                            }
                        }
                        if resultEndS == nil { resultEndS = maxRunEnd }
                        if let endS = resultEndS, endS <= cutoff {
                            heardForMatch = nil
                        } else if sawTimedRun {
                            heardForMatch = postCutoff.isEmpty ? nil : postCutoff
                        } else {
                            heardForMatch = String(result.text.characters)
                        }
                    } else {
                        heardForMatch = String(result.text.characters)
                    }
                    if let heardForMatch, !heardForMatch.isEmpty {
                        handleHeard(heardForMatch, resultEndS: resultEndS, generation: gen, voiceID: voiceID)
                    }
                }
                if result.isFinal {
                    var entries: [[String: Any]] = []
                    for attrRun in result.text.runs {
                        if let range = attrRun.audioTimeRange {
                            let startS = range.start.seconds
                            let endS = range.end.seconds
                            guard startS.isFinite, endS.isFinite else { continue }
                            let text = String(result.text[attrRun.range].characters)
                            entries.append([
                                "text": text,
                                "start": startS,
                                "end": endS,
                            ])
                        }
                    }
                    run.appendSaid(entries)
                }
            }
        } catch is CancellationError {
            // Expected on stop/restart/mode switch.
        } catch {
            AppLogger.warn("prompter", "speech analyzer stopped: \(error.localizedDescription)")
        }

        // An unexpected end is also a loss of tracking. A normal stop owns its own teardown.
        if activateAutoFallback(note: "Auto-scrolling · Voice unavailable", generation: gen, voiceID: voiceID) {
            continuation.finish()
            await analyzer.cancelAndFinishNow()
        }
    }

    private static func note(for status: AssetInventory.Status) -> String {
        switch status {
        case .downloading: return "Auto-scrolling · Downloading voice"
        case .supported: return "Auto-scrolling · Download voice in Aa"
        default: return "Auto-scrolling · Voice unavailable"
        }
    }

    // MARK: - WPM Timer & Position Tracking

    private func startWPMTimerLocked(at now: Double) {
        paceTimer?.cancel()
        paceTimer = nil
        wpmBaseProgress = _state.wordProgress
        wpmAnchorTHost = now
        guard _state.isRunning, !_state.isPaused, activeConfig.on,
              activeConfig.move == .speed || _state.isUsingAutoFallback,
              !parsed.displayWords.isEmpty else { return }

        let gen = generation
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + .milliseconds(33), repeating: .milliseconds(33), leeway: .milliseconds(8))
        timer.setEventHandler { [weak self] in self?.tickWPM(generation: gen) }
        paceTimer = timer
        timer.resume()
    }

    private func tickWPM(generation gen: UInt64) {
        let update: (PrompterState, UInt64, [String], UInt64)? = lock.withLock {
            guard generation == gen, paceTimer != nil, _state.isRunning, !_state.isPaused,
                  activeConfig.on, activeConfig.move == .speed || _state.isUsingAutoFallback else { return nil }
            let now = ClockSync.hostTimeNow()
            let elapsed = max(0, now - wpmAnchorTHost)
            let pace = activeConfig.pace
            let paceWPM = pace.isFinite ? max(20, min(400, pace)) : 140
            let end = Double(parsed.displayWords.count)
            let progress = min(end, wpmBaseProgress + elapsed * paceWPM / 60)
            let cues = Int(progress) > _state.currentWordIndex
                ? moveLocked(toDisplayIndex: Int(progress), at: now, allowBackward: false) : []
            _state.wordProgress = progress
            if progress >= end {
                paceTimer?.cancel()
                paceTimer = nil
                _state.isPaused = true
                wpmBaseProgress = progress
            }
            let (snap, seq) = consumeSnapshotLocked()
            return (snap, seq, cues, cueEpoch)
        }
        if let (snap, seq, cues, epoch) = update {
            deliver(state: snap, seq: seq, cues: cues, cueToken: (gen, epoch))
        }
    }

    private func handleHeard(_ heard: String, resultEndS: Double?, generation gen: UInt64, voiceID: UInt64) {
        let now = ClockSync.hostTimeNow()
        let update: (PrompterState, UInt64, [String], UInt64)? = lock.withLock {
            guard generation == gen,
                  voiceSessionID == voiceID,
                  _state.isRunning,
                  activeConfig.on,
                  activeConfig.move == .voice, !_state.isPaused, !_state.isUsingAutoFallback else { return nil }
            if seekCutoffRelS > 0, let resultEndS, resultEndS <= seekCutoffRelS {
                return nil
            }
            guard let nextPlain = Self.matchPosition(
                heard: heard,
                words: parsed.plainWords,
                currentIndex: currentPlainIndex
            ) else {
                return nil
            }
            let lastMatchedPlain = max(0, min(parsed.plainToDisplay.count - 1, nextPlain - 1))
            var targetDisplay = min(parsed.displayWords.count, parsed.plainToDisplay[lastMatchedPlain] + 1)
            // Skip standalone punctuation tokens (zero plain words) so trailing [cue] markers still fire.
            while targetDisplay < parsed.displayWords.count,
                  targetDisplay + 1 < parsed.displayToPlain.count,
                  parsed.displayToPlain[targetDisplay] == parsed.displayToPlain[targetDisplay + 1] {
                targetDisplay += 1
            }
            currentPlainIndex = max(currentPlainIndex, nextPlain)
            guard targetDisplay > _state.currentWordIndex else { return nil }
            let cues = moveLocked(toDisplayIndex: targetDisplay, at: now, allowBackward: false)
            // Preserve finer plain-word progress when a single display token had multiple sub-words.
            currentPlainIndex = max(currentPlainIndex, nextPlain)
            let (snap, seq) = consumeSnapshotLocked()
            return (snap, seq, cues, cueEpoch)
        }
        if let (snap, seq, cues, epoch) = update {
            deliver(state: snap, seq: seq, cues: cues, cueToken: (gen, epoch))
        }
    }

    private func updateActiveBeatLocked() {
        _state.activeBeatIndex = parsed.beats.last { $0.wordIndex <= _state.currentWordIndex }?.index
    }

    private func moveLocked(toDisplayIndex target: Int, at tHost: Double, allowBackward: Bool) -> [String] {
        let clamped = max(0, min(parsed.displayWords.count, target))
        let previous = _state.currentWordIndex
        guard clamped != previous, allowBackward || clamped > previous else { return [] }
        _state.currentWordIndex = clamped
        _state.wordProgress = Double(clamped)
        currentPlainIndex = parsed.displayToPlain[clamped]
        updateActiveBeatLocked()
        if clamped < previous {
            firedCueIndices = firedCueIndices.filter { parsed.cues[$0].wordIndex <= clamped }
            _state.pendingCue = nil
            return []
        }
        activeRun?.recordBeats(parsed.beats, through: clamped, at: tHost)
        return collectCuesLocked(upTo: clamped, at: tHost)
    }

    private func collectCuesLocked(upTo displayIndex: Int, at tHost: Double) -> [String] {
        var fired: [String] = []
        for (idx, cue) in parsed.cues.enumerated() {
            if cue.wordIndex <= displayIndex, !firedCueIndices.contains(idx) {
                firedCueIndices.insert(idx)
                fired.append(cue.name)
                _state.pendingCue = cue.name
                activeRun?.recordCue(cue.name, tHost: tHost)
            }
        }
        return fired
    }

    // MARK: - Lock & Delivery Helpers

    private struct StopSnapshot {
        let generation: UInt64
        let run: RunSession?
        let file: URL?
        let analyzer: SpeechAnalyzer?
        let feed: AsyncStream<AnalyzerInput>.Continuation?
        let work: Task<Void, Never>?
        let timer: DispatchSourceTimer?
        let snap: PrompterState
        let seq: UInt64
    }

    /// Detach a rehearsal synchronously so a delayed stop cannot cancel the next take.
    func stopRehearsal() {
        let captured: StopSnapshot? = lock.withLock {
            guard _state.isRunning, targetFile == nil else { return nil }
            return takeStopSnapshotLocked()
        }
        guard let captured else { return }
        captured.timer?.cancel()
        captured.feed?.finish()
        captured.work?.cancel()
        if let analyzer = captured.analyzer { Task { await analyzer.cancelAndFinishNow() } }
        deliver(state: captured.snap, seq: captured.seq, cues: [])
    }

    private func takeStopSnapshotLocked() -> StopSnapshot {
        let gen = generation
        let run = activeRun
        stoppedSummary = run?.summary() ?? RunSummary()
        let file = targetFile
        let a = analyzer
        let f = feed
        let w = workTask
        let t = paceTimer

        // Clear immediately before bumping generation so no late callback can touch this take.
        activeRun = nil
        targetFile = nil
        analyzer = nil
        feed = nil
        targetFormat = nil
        workTask = nil
        paceTimer = nil
        lastBufferEnd = .zero
        seekCutoffRelS = 0
        generation &+= 1
        voiceSessionID &+= 1
        cueEpoch &+= 1

        _state.isRunning = false
        _state.isPaused = false
        _state.isUsingAutoFallback = false
        _state.statusNote = nil
        _state.isListening = false
        _state.pendingCue = nil
        let (snap, seq) = consumeSnapshotLocked()
        return StopSnapshot(
            generation: gen,
            run: run,
            file: file,
            analyzer: a,
            feed: f,
            work: w,
            timer: t,
            snap: snap,
            seq: seq
        )
    }

    /// Captures `_state` with a bumped `stateSequence`. When `onState` is attached, `pendingCue`
    /// is consumed as a one-shot signal so subsequent state deliveries cannot re-fire an already
    /// delivered cue if the UI only clears its local copy.
    private func consumeSnapshotLocked() -> (PrompterState, UInt64) {
        stateSequence &+= 1
        let snap = _state
        if _onState != nil {
            _state.pendingCue = nil
        }
        return (snap, stateSequence)
    }

    private func currentAudioCutoffLocked(at now: Double) -> Double {
        let buffered = (lastBufferEnd.isNumeric && lastBufferEnd.seconds.isFinite)
            ? max(0.0, lastBufferEnd.seconds)
            : 0.0
        let wallRel = activeRun.map { max(0.0, now - $0.startedTHost) } ?? 0.0
        return max(seekCutoffRelS, max(buffered, wallRel))
    }

    private func isCurrentVoice(_ gen: UInt64, voiceID: UInt64) -> Bool {
        lock.withLock {
            generation == gen
                && voiceSessionID == voiceID
                && _state.isRunning
                && activeConfig.on
                && activeConfig.move == .voice
        }
    }

    private func activateAutoFallbackLocked(note: String) {
        _state.isListening = false
        _state.isUsingAutoFallback = true
        _state.effectiveScrollMode = "voice_fallback_auto"
        activeRun?.setScrollMode(_state.effectiveScrollMode)
        _state.statusNote = note
        startWPMTimerLocked(at: ClockSync.hostTimeNow())
    }

    @discardableResult
    private func activateAutoFallback(note: String, generation gen: UInt64, voiceID: UInt64?) -> Bool {
        let update: (PrompterState, UInt64)? = lock.withLock {
            guard generation == gen, _state.isRunning, activeConfig.on, activeConfig.move == .voice,
                  voiceID == nil || voiceSessionID == voiceID else { return nil }
            voiceSessionID &+= 1
            workTask = nil
            feed = nil
            targetFormat = nil
            analyzer = nil
            lastBufferEnd = .zero
            activateAutoFallbackLocked(note: note)
            return consumeSnapshotLocked()
        }
        guard let (snap, seq) = update else { return false }
        deliver(state: snap, seq: seq, cues: [])
        return true
    }

    private func deliver(
        state snap: PrompterState,
        seq: UInt64,
        cues: [String],
        cueToken: (generation: UInt64, epoch: UInt64)? = nil
    ) {
        let (stateCB, cueCB) = lock.withLock { (_onState, _onCue) }
        guard stateCB != nil || (cueCB != nil && !cues.isEmpty) else { return }

        let invoke: () -> Void = { [weak self] in
            guard let self else { return }
            let (shouldEmitState, shouldEmitCues) = self.lock.withLock { () -> (Bool, Bool) in
                var emitState = false
                if stateCB != nil, seq >= self.lastDeliveredSequence {
                    self.lastDeliveredSequence = seq
                    emitState = true
                }
                var emitCues = false
                if cueCB != nil, !cues.isEmpty, let token = cueToken {
                    emitCues = self.generation == token.generation
                        && self.cueEpoch == token.epoch
                        && self._state.isRunning
                }
                return (emitState, emitCues)
            }
            if shouldEmitState, let stateCB {
                stateCB(snap)
            }
            if shouldEmitCues, let cueCB {
                for cue in cues {
                    cueCB(cue)
                }
            }
        }

        if Thread.isMainThread {
            invoke()
        } else {
            DispatchQueue.main.async(execute: invoke)
        }
    }
}
