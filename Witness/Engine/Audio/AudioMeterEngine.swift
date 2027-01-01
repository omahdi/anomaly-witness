import Accelerate
import Foundation

/// Top-level aliases matching cross-module callers using either `ChannelSpec` or `AudioMeterEngine.ChannelSpec`.
typealias ChannelSpec = AudioMeterEngine.ChannelSpec
typealias ChannelSummary = AudioMeterEngine.ChannelSummary

/// Double-precision Direct Form II Transposed biquad filter used for ITU-R BS.1770-4 K-weighting
/// and octave-band IR analysis.
struct AudioBiquad: Sendable {
    var b0: Double
    var b1: Double
    var b2: Double
    var a1: Double
    var a2: Double
    private var z1: Double = 0
    private var z2: Double = 0

    init(b0: Double, b1: Double, b2: Double, a1: Double, a2: Double) {
        self.b0 = b0
        self.b1 = b1
        self.b2 = b2
        self.a1 = a1
        self.a2 = a2
    }

    mutating func reset() {
        z1 = 0
        z2 = 0
    }

    @inline(__always)
    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + z1
        z1 = b1 * x - a1 * y + z2
        z2 = b2 * x - a2 * y
        return y
    }

    /// Exact ITU-R BS.1770-4 two-stage K-weighting filter.
    /// Uses the verbatim 48 kHz Table 1/2 coefficients at 48 kHz, and the exact bilinear-transform
    /// derivation from the BS.1770-4 analog parameters at all other sample rates.
    static func kWeighting(sampleRate: Double) -> (shelf: AudioBiquad, highPass: AudioBiquad) {
        let fs = max(1000.0, sampleRate)
        if abs(fs - 48_000.0) < 0.5 {
            let stage1 = AudioBiquad(
                b0: 1.53512485958697,
                b1: -2.69169618940638,
                b2: 1.19839281085285,
                a1: -1.69065929318241,
                a2: 0.73248077416044
            )
            let stage2 = AudioBiquad(
                b0: 1.0,
                b1: -2.0,
                b2: 1.0,
                a1: -1.99004745483398,
                a2: 0.99007225036621
            )
            return (stage1, stage2)
        }

        // Stage 1: acoustic head-related high-shelf pre-filter.
        let f0Shelf = min(1681.974450955533, fs * 0.45)
        let gShelf = 3.999843853973347
        let qShelf = 0.7071752369554196
        let k1 = tan(.pi * f0Shelf / fs)
        let vh = pow(10.0, gShelf / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let k1Sq = k1 * k1
        let a01 = 1.0 + k1 / qShelf + k1Sq
        let stage1 = AudioBiquad(
            b0: (vh + vb * k1 / qShelf + k1Sq) / a01,
            b1: 2.0 * (k1Sq - vh) / a01,
            b2: (vh - vb * k1 / qShelf + k1Sq) / a01,
            a1: 2.0 * (k1Sq - 1.0) / a01,
            a2: (1.0 - k1 / qShelf + k1Sq) / a01
        )

        // Stage 2: RLB revised low-frequency B-curve high-pass filter.
        let f0HP = min(38.13547087602444, fs * 0.45)
        let qHP = 0.5003270373238773
        let k2 = tan(.pi * f0HP / fs)
        let k2Sq = k2 * k2
        let a02 = 1.0 + k2 / qHP + k2Sq
        let stage2 = AudioBiquad(
            b0: 1.0,
            b1: -2.0,
            b2: 1.0,
            a1: 2.0 * (k2Sq - 1.0) / a02,
            a2: (1.0 - k2 / qHP + k2Sq) / a02
        )
        return (stage1, stage2)
    }

    /// RBJ 2nd-order low-pass filter (default Butterworth `Q = 1/sqrt(2)`).
    static func lowPass(fc: Double, q: Double = 0.7071067811865476, sampleRate: Double) -> AudioBiquad {
        let fs = max(100.0, sampleRate)
        let f = max(1.0, min(fc, fs * 0.48))
        let w0 = 2.0 * .pi * f / fs
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.05, q))
        let a0 = 1.0 + alpha
        let b1 = (1.0 - cosW) / a0
        let b0 = b1 * 0.5
        return AudioBiquad(
            b0: b0,
            b1: b1,
            b2: b0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    /// RBJ 2nd-order high-pass filter (default Butterworth `Q = 1/sqrt(2)`).
    static func highPass(fc: Double, q: Double = 0.7071067811865476, sampleRate: Double) -> AudioBiquad {
        let fs = max(100.0, sampleRate)
        let f = max(1.0, min(fc, fs * 0.48))
        let w0 = 2.0 * .pi * f / fs
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.05, q))
        let a0 = 1.0 + alpha
        let b0 = ((1.0 + cosW) * 0.5) / a0
        let b1 = -(1.0 + cosW) / a0
        return AudioBiquad(
            b0: b0,
            b1: b1,
            b2: b0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    /// RBJ 2nd-order constant-0-dB-peak-gain band-pass filter.
    static func bandPass(fc: Double, q: Double, sampleRate: Double) -> AudioBiquad {
        let fs = max(100.0, sampleRate)
        let f = max(1.0, min(fc, fs * 0.48))
        let w0 = 2.0 * .pi * f / fs
        let cosW = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.05, q))
        let a0 = 1.0 + alpha
        return AudioBiquad(
            b0: alpha / a0,
            b1: 0.0,
            b2: -alpha / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }
}

/// Real-time multi-channel audio metering engine (works identically during idle preview and recording).
///
/// Computes per-channel peak dBFS, 1.2 s / 18 dB/s decaying peak-hold, sticky clip-hold (`>= -0.1 dBFS`),
/// 300 ms RMS dBFS, exact ITU-R BS.1770-4 K-weighted LUFS-M (400 ms), LUFS-S (3 s), and two-stage
/// gated Integrated LUFS-I (-70 LUFS absolute, -10 LU relative, 75% overlap), plus order-independent
/// timestamp-aligned sliding cross-correlation (`±64` samples via `vDSP`) for `AudioDistinctness`.
final class AudioMeterEngine: @unchecked Sendable {
    struct ChannelSpec: Sendable, Equatable {
        var id: String
        var label: String
        var role: String
    }

    struct ChannelSummary: Sendable, Equatable {
        var id: String
        var role: String
        var peakLinear: Float
        var peakDBFS: Float
        var rmsDBFS: Float
        var lufsI: Float
        var lufsMMax: Float
        var clippedSamples: Int
        var frames: Int64
    }

    static let floorDB: Float = -96.0
    static let clipThresholdDBFS: Float = -0.1
    /// `pow(10, -0.1 / 20) ≈ 0.98855309`.
    static let clipThresholdLinear: Float = Float(pow(10.0, -0.1 / 20.0))
    static let peakHoldSeconds: Double = 1.2
    static let peakDecayDBPerSecond: Double = 18.0
    static let maxCorrelationLag: Int = 64

    /// BS.1770-4 absolute gate in K-weighted mean-square units (`-70 LUFS`).
    private static let absGateMeanSq: Double = pow(10.0, (-70.0 + 0.691) / 10.0)
    /// Exact block list limit (1 hour at 10 Hz); beyond this, compacts into a 0.05 LU histogram to stay O(1).
    private static let exactBlockCap: Int = 36_000

    private let lock = NSLock()
    private var sampleRate: Double
    private var bitDepth: Int = 24
    private var strategy: String = ""
    private var wasConfigured: Bool = false
    private var channels: [ChannelState] = []
    private var channelIndexByID: [String: Int] = [:]

    // Program-level (multi-channel summed) BS.1770-4 gated LUFS-I accumulator.
    private var programGater = GatedLoudnessAccumulator()
    private static let programStallTimeoutSeconds: Double = 1.0
    private static let programBlockMatchToleranceSeconds: Double = 0.05

    // Order-independent timestamped pair correlation state (front/back, or ch0/ch1).
    private var pairIndices: (a: Int, b: Int)?
    private var pairAnchorTHost: Double?
    private var ringA: TimestampedRing
    private var ringB: TimestampedRing
    private var pairDirty: Bool = false
    private var lastEvalOverlapEnd: Int64 = Int64.min
    private var correlation: Float = 0
    private var frontBackDiffDB: Float = 0
    private var distinctness: AudioDistinctness = .unverified
    private var lastMaxAbsDiff: Float = 0
    private var lastRMSDiff: Float = 0

    // Reused scratch buffers for vDSP correlation.
    private var corrScratchA: [Float] = []
    private var corrScratchB: [Float] = []
    private var corrZeroA: [Float] = []
    private var corrZeroB: [Float] = []
    private var corrDiff: [Float] = []

    init(sampleRate: Double = 48_000) {
        let sr = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 48_000
        self.sampleRate = sr
        let ringCap = max(4096, Int((sr * 1.0).rounded()))
        self.ringA = TimestampedRing(capacity: ringCap)
        self.ringB = TimestampedRing(capacity: ringCap)
    }

    // MARK: - Configuration

    func configure(channels specs: [ChannelSpec], sampleRate: Double, bitDepth: Int = 24, strategy: String) {
        lock.lock()
        defer { lock.unlock() }
        let sr = (sampleRate.isFinite && sampleRate > 0) ? sampleRate : 48_000
        self.sampleRate = sr
        self.bitDepth = bitDepth
        self.strategy = strategy
        self.wasConfigured = true
        self.channels = specs.map { ChannelState(spec: $0, sampleRate: sr) }
        rebuildIndexAndPairLocked()
        programGater.reset()
        resetPairStateLocked(sampleRate: sr)
    }

    // MARK: - Processing

    func process(channelID: String, samples: [Float], tHost: Double, sampleRate overrideRate: Double? = nil) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        if let overrideRate, overrideRate.isFinite, overrideRate > 0, abs(overrideRate - self.sampleRate) > 1.0 {
            updateSampleRateLocked(overrideRate)
        }

        let idx: Int
        if let existing = channelIndexByID[channelID] {
            idx = existing
        } else {
            let label = channelID.isEmpty ? "\(channels.count + 1)" : String(channelID.prefix(1)).uppercased()
            let spec = ChannelSpec(id: channelID, label: label, role: channelID)
            channels.append(ChannelState(spec: spec, sampleRate: self.sampleRate))
            idx = channels.count - 1
            let firstWasBack = (channels.count == 2 && channels[0].spec.id == "back")
            rebuildIndexAndPairLocked()
            if channels.count == 2 {
                if firstWasBack && pairIndices?.a == 0 {
                    swap(&ringA, &ringB)
                }
                distinctness = .unverified
            }
        }

        let safeTHost = tHost.isFinite ? tHost : ClockSync.hostTimeNow()
        let wallNow = ClockSync.hostTimeNow()
        channels[idx].ingest(samples, tHost: safeTHost, wallNow: wallNow)
        advanceProgramLoudnessLocked()
        ingestPairLocked(channelIndex: idx, samples: samples, tHost: safeTHost)
    }

    func process(planar: [[Float]], tHost: Double, sampleRate overrideRate: Double? = nil) {
        guard !planar.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        if let overrideRate, overrideRate.isFinite, overrideRate > 0, abs(overrideRate - self.sampleRate) > 1.0 {
            updateSampleRateLocked(overrideRate)
        }

        if channels.isEmpty {
            let defaults: [ChannelSpec]
            if planar.count == 1 {
                defaults = [ChannelSpec(id: "ch1", label: "M", role: "Mono")]
            } else if planar.count == 2 {
                defaults = [
                    ChannelSpec(id: "L", label: "L", role: "Left"),
                    ChannelSpec(id: "R", label: "R", role: "Right"),
                ]
            } else {
                defaults = (0..<planar.count).map {
                    ChannelSpec(id: "ch\($0 + 1)", label: "\($0 + 1)", role: "Channel \($0 + 1)")
                }
            }
            channels = defaults.map { ChannelState(spec: $0, sampleRate: self.sampleRate) }
            rebuildIndexAndPairLocked()
            resetPairStateLocked(sampleRate: self.sampleRate)
        }

        let safeTHost = tHost.isFinite ? tHost : ClockSync.hostTimeNow()
        let wallNow = ClockSync.hostTimeNow()
        let count = min(planar.count, channels.count)
        for i in 0..<count where !planar[i].isEmpty {
            channels[i].ingest(planar[i], tHost: safeTHost, wallNow: wallNow)
            ingestPairLocked(channelIndex: i, samples: planar[i], tHost: safeTHost)
        }
        advanceProgramLoudnessLocked()
    }

    // MARK: - Snapshots & Summaries

    func snapshot(at tHost: Double = ClockSync.hostTimeNow(), flushPair: Bool = false) -> AudioMeterSnapshot {
        lock.lock()
        defer { lock.unlock() }

        if pairDirty && (flushPair || shouldEvaluatePairLocked()) {
            evaluatePairLocked()
        }

        let wallNow = ClockSync.hostTimeNow()
        let meters = channels.map { $0.meter(at: tHost, wallNow: wallNow) }
        let integrated = computeIntegratedLUFSLocked()
        let dist: AudioDistinctness = channels.count < 2 ? (channels.isEmpty ? .unverified : .single) : distinctness

        return AudioMeterSnapshot(
            channels: meters,
            correlation: channels.count >= 2 ? correlation : 0,
            frontBackDiffDB: channels.count >= 2 ? frontBackDiffDB : 0,
            distinctness: dist,
            integratedLUFS: integrated,
            sampleRate: sampleRate,
            bitDepth: bitDepth,
            activeStrategy: strategy,
            timestamp: tHost.isFinite ? tHost : wallNow
        )
    }

    func summaries() -> [ChannelSummary] {
        lock.lock()
        defer { lock.unlock() }
        return channels.indices.map { channels[$0].summary() }
    }

    var overallPeakLinear: Float {
        lock.withLock {
            channels.reduce(Float(0)) { max($0, $1.maxPeakLinear) }
        }
    }

    var totalClippedSamples: Int {
        lock.withLock {
            channels.reduce(0) { $0 + $1.clippedSamples }
        }
    }

    /// Latest aligned pair difference diagnostics (max-abs and RMS difference).
    var pairDifference: (maxAbs: Float, rms: Float) {
        lock.withLock {
            if pairDirty { evaluatePairLocked() }
            return (lastMaxAbsDiff, lastRMSDiff)
        }
    }

    /// Clears the sticky UI clip-hold indicator without erasing per-take `clippedSamples`.
    func resetClipHold() {
        lock.lock()
        defer { lock.unlock() }
        for i in channels.indices {
            channels[i].clipped = false
            channels[i].peakHoldDBFS = channels[i].lastPeakDBFS
        }
    }

    /// Resets LUFS-I, max peak, RMS, clip counters, and distinctness accumulators (call at recording start).
    func resetAccumulators() {
        lock.lock()
        defer { lock.unlock() }
        for i in channels.indices {
            channels[i].resetAccumulators()
        }
        programGater.reset()
        resetPairStateLocked(sampleRate: sampleRate)
    }

    // MARK: - dB / LUFS Helpers

    @inline(__always)
    static func dbFromLinear(_ linear: Float) -> Float {
        guard linear.isFinite, linear > 0 else { return floorDB }
        let db = 20.0 * log10(Double(linear))
        return db.isFinite ? max(floorDB, Float(db)) : floorDB
    }

    @inline(__always)
    static func dbFromMeanSquare(_ ms: Double) -> Float {
        guard ms.isFinite, ms > 0 else { return floorDB }
        let db = 10.0 * log10(ms)
        return db.isFinite ? max(floorDB, Float(db)) : floorDB
    }

    @inline(__always)
    static func lufsFromMeanSquare(_ ms: Double) -> Float {
        guard ms.isFinite, ms > 0 else { return floorDB }
        let lufs = -0.691 + 10.0 * log10(ms)
        return lufs.isFinite ? max(floorDB, Float(lufs)) : floorDB
    }

    // MARK: - Internal Coordination

    private func rebuildIndexAndPairLocked() {
        channelIndexByID.removeAll(keepingCapacity: true)
        for (i, ch) in channels.enumerated() {
            channelIndexByID[ch.spec.id] = i
        }
        if let f = channelIndexByID["front"], let b = channelIndexByID["back"], f != b {
            pairIndices = (f, b)
        } else if channels.count >= 2 {
            pairIndices = (0, 1)
        } else {
            pairIndices = nil
        }
    }

    private func updateSampleRateLocked(_ newRate: Double) {
        sampleRate = newRate
        for i in channels.indices {
            channels[i].setSampleRate(newRate)
        }
        programGater.reset()
        resetPairStateLocked(sampleRate: newRate)
    }

    private func resetPairStateLocked(sampleRate sr: Double) {
        let cap = max(4096, Int((sr * 1.0).rounded()))
        ringA = TimestampedRing(capacity: cap)
        ringB = TimestampedRing(capacity: cap)
        pairAnchorTHost = nil
        pairDirty = false
        lastEvalOverlapEnd = Int64.min
        correlation = 0
        frontBackDiffDB = 0
        lastMaxAbsDiff = 0
        lastRMSDiff = 0
        distinctness = channels.count < 2 ? (channels.isEmpty ? .unverified : .single) : .unverified
    }

    /// Combines timestamp-aligned 400 ms K-weighted mean-square blocks across active channels
    /// (BS.1770-4 `G_i = 1.0`), excluding stalled channels so one dead/late port cannot freeze LUFS-I.
    private func advanceProgramLoudnessLocked() {
        guard channels.count >= 2 else { return }
        // Only combine channels that have actually received audio, so a single-fed test channel still reads accurately.
        let active = channels.indices.filter { channels[$0].totalFrames > 0 }
        guard active.count >= 2 else { return }

        let newestEnd = active.map { channels[$0].lastEndTHost }.max() ?? 0
        let live = active.filter { newestEnd - channels[$0].lastEndTHost <= Self.programStallTimeoutSeconds }
        let tol = Self.programBlockMatchToleranceSeconds

        while true {
            var earliest: Double?
            for idx in active {
                if let head = channels[idx].peekPending400(), head.endTHost.isFinite {
                    if let cur = earliest {
                        if head.endTHost < cur { earliest = head.endTHost }
                    } else {
                        earliest = head.endTHost
                    }
                }
            }
            guard let t0 = earliest else { break }
            let windowEnd = t0 + tol

            // Wait for every non-stalled channel to either supply a block in [t0, t0 + tol]
            // or advance past the window without one (e.g. dropped buffer or late start).
            let allLiveReady = live.allSatisfy { idx in
                if let head = channels[idx].peekPending400(), head.endTHost <= windowEnd {
                    return true
                }
                return channels[idx].lastEndTHost >= windowEnd
            }
            guard allLiveReady else { break }

            var sumZ = 0.0
            var foundAny = false
            for idx in active {
                if let head = channels[idx].peekPending400(), head.endTHost <= windowEnd {
                    _ = channels[idx].popPending400()
                    sumZ += head.z
                    foundAny = true
                }
            }
            guard foundAny else { break }
            programGater.add(meanSquare: sumZ)
        }
    }

    private func computeIntegratedLUFSLocked() -> Float {
        guard !channels.isEmpty else { return Self.floorDB }
        let active = channels.indices.filter { channels[$0].totalFrames > 0 }
        if active.isEmpty { return Self.floorDB }
        if active.count == 1 {
            return channels[active[0]].gater.integratedLUFS()
        }
        if programGater.hasBlocks {
            return programGater.integratedLUFS()
        }
        if let withBlocks = active.first(where: { channels[$0].gater.hasBlocks }) {
            return channels[withBlocks].gater.integratedLUFS()
        }
        return Self.floorDB
    }

    private func ingestPairLocked(channelIndex: Int, samples: [Float], tHost: Double) {
        let writeToA: Bool
        if let pair = pairIndices {
            if channelIndex == pair.a {
                writeToA = true
            } else if channelIndex == pair.b {
                writeToA = false
            } else {
                return
            }
        } else if !wasConfigured, channels.count == 1, channelIndex == 0 {
            // Buffer the first unconfigured channel so a subsequent second channel correlates immediately.
            writeToA = (channels[0].spec.id != "back")
        } else {
            return
        }

        let tEnd = tHost + Double(samples.count) / sampleRate
        if let anchor = pairAnchorTHost {
            let starts = [
                ringA.isEmpty ? nil : anchor + Double(ringA.startIdx) / sampleRate,
                ringB.isEmpty ? nil : anchor + Double(ringB.startIdx) / sampleRate,
            ].compactMap { $0 }
            let ends = [
                ringA.isEmpty ? nil : anchor + Double(ringA.endIdx) / sampleRate,
                ringB.isEmpty ? nil : anchor + Double(ringB.endIdx) / sampleRate,
            ].compactMap { $0 }
            if let earliest = starts.min(), let latest = ends.max(),
               tHost > latest + 2.0 || tEnd < earliest - 2.0 {
                // Large discontinuity / clock jump: re-anchor cleanly.
                ringA.clear()
                ringB.clear()
                pairAnchorTHost = tHost
                lastEvalOverlapEnd = Int64.min
            }
        } else {
            pairAnchorTHost = tHost
        }

        guard let anchor = pairAnchorTHost else { return }
        let rawOffset = (tHost - anchor) * sampleRate
        guard rawOffset.isFinite, abs(rawOffset) < Double(Int64.max / 4) else { return }
        let startIdx = Int64(rawOffset.rounded())

        if writeToA {
            ringA.write(samples, at: startIdx)
        } else {
            ringB.write(samples, at: startIdx)
        }

        let ovStart = max(ringA.startIdx, ringB.startIdx)
        let ovEnd = min(ringA.endIdx, ringB.endIdx)
        if !ringA.isEmpty, !ringB.isEmpty, ovEnd - ovStart >= 256 {
            pairDirty = true
            if shouldEvaluatePairLocked() {
                evaluatePairLocked()
            }
        }
    }

    private func shouldEvaluatePairLocked() -> Bool {
        guard pairDirty else { return false }
        if pairIndices == nil { return true }
        guard !ringA.isEmpty, !ringB.isEmpty else { return false }
        let ovStart = max(ringA.startIdx, ringB.startIdx)
        let ovEnd = min(ringA.endIdx, ringB.endIdx)
        guard ovEnd - ovStart >= 256 else { return false }
        let step = Int64(max(2048, Int((sampleRate * 0.2).rounded())))
        return lastEvalOverlapEnd == Int64.min || ovEnd - lastEvalOverlapEnd >= step
    }

    private func evaluatePairLocked() {
        pairDirty = false
        guard pairIndices != nil else {
            distinctness = channels.isEmpty ? .unverified : .single
            correlation = 0
            frontBackDiffDB = 0
            return
        }
        guard !ringA.isEmpty, !ringB.isEmpty else { return }

        let ovStart = max(ringA.startIdx, ringB.startIdx)
        let ovEnd = min(ringA.endIdx, ringB.endIdx)
        let ovLen = ovEnd - ovStart
        guard ovLen >= 256 else { return }

        lastEvalOverlapEnd = ovEnd
        let maxWin = max(4096, Int((sampleRate * 0.25).rounded()))
        let winLen = Int(min(ovLen, Int64(maxWin)))
        let sliceStart = ovEnd - Int64(winLen)

        ringA.copy(from: sliceStart, count: winLen, into: &corrScratchA)
        ringB.copy(from: sliceStart, count: winLen, into: &corrScratchB)

        let maxLag = min(Self.maxCorrelationLag, max(0, (winLen - 256) / 2))
        let n = winLen - 2 * maxLag
        guard n >= 128 else { return }

        // Remove mean for Pearson correlation so small DC offsets do not distort `r`.
        if corrZeroA.count != winLen { corrZeroA = [Float](repeating: 0, count: winLen) }
        if corrZeroB.count != winLen { corrZeroB = [Float](repeating: 0, count: winLen) }

        var meanA: Float = 0
        var meanB: Float = 0
        vDSP_meanv(corrScratchA, 1, &meanA, vDSP_Length(winLen))
        vDSP_meanv(corrScratchB, 1, &meanB, vDSP_Length(winLen))
        var negMeanA = -meanA
        var negMeanB = -meanB
        vDSP_vsadd(corrScratchA, 1, &negMeanA, &corrZeroA, 1, vDSP_Length(winLen))
        vDSP_vsadd(corrScratchB, 1, &negMeanB, &corrZeroB, 1, vDSP_Length(winLen))

        let aOff = maxLag
        let vLen = vDSP_Length(n)

        var bestLag = 0
        var bestCorr: Double = 0
        var bestAbsCorr: Double = -1

        corrZeroA.withUnsafeBufferPointer { zaBuf in
            corrZeroB.withUnsafeBufferPointer { zbBuf in
                guard let zaBase = zaBuf.baseAddress, let zbBase = zbBuf.baseAddress else { return }
                let aPtr = zaBase.advanced(by: aOff)
                var energyA: Float = 0
                vDSP_svesq(aPtr, 1, &energyA, vLen)
                guard energyA > 1e-20 else { return }

                // Evaluate lag 0 first, then outward ±1, ±2, ... so ties always prefer smallest |lag|
                // (e.g. an inverted sine stays at lag 0 with r = -1 instead of shifting half a cycle to +1).
                func test(lag: Int) {
                    let bPtr = zbBase.advanced(by: maxLag + lag)
                    var energyB: Float = 0
                    vDSP_svesq(bPtr, 1, &energyB, vLen)
                    guard energyB > 1e-20 else { return }
                    var dot: Float = 0
                    vDSP_dotpr(aPtr, 1, bPtr, 1, &dot, vLen)
                    let denom = sqrt(Double(energyA) * Double(energyB))
                    guard denom > 0 else { return }
                    let r = max(-1.0, min(1.0, Double(dot) / denom))
                    let ar = abs(r)
                    if ar > bestAbsCorr + 1e-4 {
                        bestAbsCorr = ar
                        bestCorr = r
                        bestLag = lag
                    }
                }

                test(lag: 0)
                if maxLag > 0 {
                    for d in 1...maxLag {
                        test(lag: d)
                        test(lag: -d)
                    }
                }
            }
        }

        // Compute raw (un-demeaned) RMS, max-abs-diff, and RMS diff at `bestLag`.
        if corrDiff.count != n { corrDiff = [Float](repeating: 0, count: n) }
        var rawSumSqA: Float = 0
        var rawSumSqB: Float = 0
        var maxAbsDiff: Float = 0
        var diffSumSq: Float = 0

        corrScratchA.withUnsafeBufferPointer { aBuf in
            corrScratchB.withUnsafeBufferPointer { bBuf in
                corrDiff.withUnsafeMutableBufferPointer { dBuf in
                    guard let aBase = aBuf.baseAddress,
                          let bBase = bBuf.baseAddress,
                          let dBase = dBuf.baseAddress else { return }
                    let aPtr = aBase.advanced(by: aOff)
                    let bPtr = bBase.advanced(by: maxLag + bestLag)
                    vDSP_svesq(aPtr, 1, &rawSumSqA, vLen)
                    vDSP_svesq(bPtr, 1, &rawSumSqB, vLen)
                    vDSP_vsub(bPtr, 1, aPtr, 1, dBase, 1, vLen)
                    vDSP_maxmgv(dBase, 1, &maxAbsDiff, vLen)
                    vDSP_svesq(dBase, 1, &diffSumSq, vLen)
                }
            }
        }

        let invN = 1.0 / Double(n)
        let rmsADB = Self.dbFromMeanSquare(Double(rawSumSqA) * invN)
        let rmsBDB = Self.dbFromMeanSquare(Double(rawSumSqB) * invN)
        let diffDB = max(-96.0, min(96.0, rmsADB - rmsBDB))
        let rmsDiff = Float(sqrt(max(0.0, Double(diffSumSq) * invN)))

        // If both channels are pure identical DC (zero variance), preserve r = 1 when raw energy matches.
        if bestAbsCorr < 0, rawSumSqA > 0, rawSumSqB > 0 {
            bestCorr = maxAbsDiff < 1e-4 ? 1.0 : 0.0
        }

        lastMaxAbsDiff = maxAbsDiff
        lastRMSDiff = rmsDiff
        frontBackDiffDB = diffDB

        let maxEnergyDB = max(rmsADB, rmsBDB)
        if maxEnergyDB > -60.0 {
            correlation = Float(bestCorr)
            if maxAbsDiff < 1e-4 || (bestCorr > 0.9995 && abs(diffDB) < 0.05) {
                distinctness = .identicalHWMux
            } else {
                distinctness = .distinct
            }
        } else {
            correlation = 0
            // Remain `.unverified` if never verified; preserve prior verdict across brief silence pauses.
        }
    }

    // MARK: - Per-Channel State

    private struct ChannelState {
        let spec: ChannelSpec
        var sampleRate: Double

        // K-weighting filters (Double precision).
        var shelf: AudioBiquad
        var highPass: AudioBiquad

        // 300 ms RMS using 30 × 10 ms sub-blocks (avoids running-sum cancellation drift).
        var rmsSubLen: Int
        var rmsRing = [Double](repeating: 0, count: 30)
        var rmsRingPos: Int = 0
        var rmsRingCount: Int = 0
        var rmsCurSumSq: Double = 0
        var rmsCurCount: Int = 0

        // BS.1770-4 100 ms hop sub-blocks (4 = 400 ms LUFS-M, 30 = 3 s LUFS-S).
        var hopLen: Int
        var hopRing = [Double](repeating: 0, count: 30)
        var hopRingPos: Int = 0
        var hopRingCount: Int = 0
        var hopCurSumSq: Double = 0
        var hopCurCount: Int = 0

        struct PendingBlock400 {
            let endTHost: Double
            let z: Double
        }

        // Pending 400 ms blocks for timestamp-aligned multi-channel program LUFS-I.
        var pending400Head: Int = 0
        var pending400: [PendingBlock400] = []

        // Instantaneous & hold meters.
        var lastPeakDBFS: Float = AudioMeterEngine.floorDB
        var peakHoldDBFS: Float = AudioMeterEngine.floorDB
        var peakHoldTHost: Double = 0
        var lastEndTHost: Double = 0
        var lastWallHost: Double = 0
        var hasSamples: Bool = false
        var lufsM: Float = AudioMeterEngine.floorDB
        var lufsS: Float = AudioMeterEngine.floorDB
        var clipped: Bool = false

        // Take-level accumulators (cleared by `resetAccumulators()`).
        var maxPeakLinear: Float = 0
        var totalSumSq: Double = 0
        var totalFrames: Int64 = 0
        var clippedSamples: Int = 0
        var lufsMMax: Float = AudioMeterEngine.floorDB
        var gater = GatedLoudnessAccumulator()

        init(spec: ChannelSpec, sampleRate: Double) {
            self.spec = spec
            self.sampleRate = sampleRate
            let kw = AudioBiquad.kWeighting(sampleRate: sampleRate)
            self.shelf = kw.shelf
            self.highPass = kw.highPass
            self.rmsSubLen = max(1, Int((sampleRate * 0.01).rounded()))
            self.hopLen = max(1, Int((sampleRate * 0.1).rounded()))
        }

        mutating func setSampleRate(_ sr: Double) {
            sampleRate = sr
            let kw = AudioBiquad.kWeighting(sampleRate: sr)
            shelf = kw.shelf
            highPass = kw.highPass
            rmsSubLen = max(1, Int((sr * 0.01).rounded()))
            hopLen = max(1, Int((sr * 0.1).rounded()))
            rmsRing = [Double](repeating: 0, count: 30)
            hopRing = [Double](repeating: 0, count: 30)
            resetAccumulators()
        }

        mutating func resetAccumulators() {
            shelf.reset()
            highPass.reset()
            rmsRingPos = 0
            rmsRingCount = 0
            rmsCurSumSq = 0
            rmsCurCount = 0
            hopRingPos = 0
            hopRingCount = 0
            hopCurSumSq = 0
            hopCurCount = 0
            lufsM = AudioMeterEngine.floorDB
            lufsS = AudioMeterEngine.floorDB
            hasSamples = false
            maxPeakLinear = 0
            totalSumSq = 0
            totalFrames = 0
            clippedSamples = 0
            clipped = false
            lufsMMax = AudioMeterEngine.floorDB
            lastPeakDBFS = AudioMeterEngine.floorDB
            peakHoldDBFS = AudioMeterEngine.floorDB
            lastEndTHost = 0
            gater.reset()
            pending400Head = 0
            pending400.removeAll(keepingCapacity: true)
        }

        mutating func ingest(_ samples: [Float], tHost: Double, wallNow: Double) {
            let n = samples.count
            guard n > 0 else { return }

            let clipThresh = AudioMeterEngine.clipThresholdLinear
            var blockPeak: Float = 0
            var blockClips = 0
            var blockSumSq = 0.0

            // Local copies of biquads keep the inner loop in registers.
            var s1 = shelf
            var s2 = highPass

            samples.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<n {
                    let raw = ptr[i]
                    let x = raw.isFinite ? raw : 0
                    let ax = abs(x)
                    if ax > blockPeak { blockPeak = ax }
                    if ax >= clipThresh { blockClips += 1 }

                    let xd = Double(x)
                    let xSq = xd * xd
                    blockSumSq += xSq

                    // 10 ms RMS sub-block.
                    rmsCurSumSq += xSq
                    rmsCurCount += 1
                    if rmsCurCount >= rmsSubLen {
                        rmsRing[rmsRingPos] = rmsCurSumSq / Double(rmsCurCount)
                        rmsRingPos = (rmsRingPos + 1) % 30
                        if rmsRingCount < 30 { rmsRingCount += 1 }
                        rmsCurSumSq = 0
                        rmsCurCount = 0
                    }

                    // K-weighted 100 ms hop sub-block.
                    let y = s2.process(s1.process(xd))
                    hopCurSumSq += y * y
                    hopCurCount += 1
                    if hopCurCount >= hopLen {
                        let ms100 = hopCurSumSq / Double(hopCurCount)
                        hopCurSumSq = 0
                        hopCurCount = 0
                        let hopEndTHost = tHost + Double(i + 1) / sampleRate
                        pushHopBlock(ms100, endTHost: hopEndTHost)
                    }
                }
            }

            shelf = s1
            highPass = s2

            totalSumSq += blockSumSq
            totalFrames += Int64(n)
            if blockPeak > maxPeakLinear { maxPeakLinear = blockPeak }
            if blockClips > 0 {
                clippedSamples += blockClips
                clipped = true
            }

            let tEnd = tHost + Double(n) / sampleRate
            let blockPeakDB = AudioMeterEngine.dbFromLinear(blockPeak)
            lastPeakDBFS = blockPeakDB

            let decayed = hasSamples ? decayedPeakHold(at: tEnd) : AudioMeterEngine.floorDB
            if !hasSamples || blockPeakDB >= decayed {
                peakHoldDBFS = blockPeakDB
                peakHoldTHost = tEnd
            } else {
                // Keep original hold anchor so remaining hold/decay stays exact.
                if decayed <= AudioMeterEngine.floorDB {
                    peakHoldDBFS = AudioMeterEngine.floorDB
                    peakHoldTHost = tEnd
                }
            }
            lastEndTHost = tEnd
            lastWallHost = wallNow
            hasSamples = true
        }

        private mutating func pushHopBlock(_ ms100: Double, endTHost: Double) {
            hopRing[hopRingPos] = ms100
            hopRingPos = (hopRingPos + 1) % 30
            if hopRingCount < 30 { hopRingCount += 1 }

            // LUFS-M: last 4 × 100 ms = 400 ms (or available < 4 blocks for early readout).
            let mCount = min(4, hopRingCount)
            var mSum = 0.0
            for k in 0..<mCount {
                let idx = (hopRingPos - 1 - k + 30) % 30
                mSum += hopRing[idx]
            }
            let zM = mSum / Double(mCount)
            lufsM = AudioMeterEngine.lufsFromMeanSquare(zM)

            if hopRingCount >= 4 {
                if lufsM > lufsMMax { lufsMMax = lufsM }
                gater.add(meanSquare: zM)
                pending400.append(PendingBlock400(endTHost: endTHost, z: zM))
                // Bound pending buffer if only one channel is active for a long time.
                let liveCount = pending400.count - pending400Head
                if liveCount > 1200 {
                    let drop = pending400.count - 600
                    pending400.removeFirst(drop)
                    pending400Head = 0
                }
            }

            // LUFS-S: last 30 × 100 ms = 3.0 s (or available blocks during first 3 s).
            var sSum = 0.0
            for k in 0..<hopRingCount {
                let idx = (hopRingPos - 1 - k + 30) % 30
                sSum += hopRing[idx]
            }
            lufsS = AudioMeterEngine.lufsFromMeanSquare(sSum / Double(hopRingCount))
        }

        func peekPending400() -> PendingBlock400? {
            guard pending400Head < pending400.count else { return nil }
            return pending400[pending400Head]
        }

        @discardableResult
        mutating func popPending400() -> PendingBlock400? {
            guard pending400Head < pending400.count else { return nil }
            let item = pending400[pending400Head]
            pending400Head += 1
            if pending400Head >= pending400.count {
                pending400.removeAll(keepingCapacity: true)
                pending400Head = 0
            } else if pending400Head >= 64 {
                pending400.removeFirst(pending400Head)
                pending400Head = 0
            }
            return item
        }

        private func currentRMSDBFS() -> Float {
            guard rmsRingCount > 0 || rmsCurCount > 0 else { return AudioMeterEngine.floorDB }
            var totalSq = rmsCurSumSq
            var totalN = rmsCurCount
            let useBlocks = (rmsCurCount > 0 && rmsRingCount == 30) ? 29 : rmsRingCount
            for k in 0..<useBlocks {
                let idx = (rmsRingPos - 1 - k + 30) % 30
                totalSq += rmsRing[idx] * Double(rmsSubLen)
                totalN += rmsSubLen
            }
            guard totalN > 0 else { return AudioMeterEngine.floorDB }
            return AudioMeterEngine.dbFromMeanSquare(totalSq / Double(totalN))
        }

        private func decayedPeakHold(at t: Double) -> Float {
            let dt = t - peakHoldTHost
            if dt <= AudioMeterEngine.peakHoldSeconds {
                return peakHoldDBFS
            }
            let drop = Float((dt - AudioMeterEngine.peakHoldSeconds) * AudioMeterEngine.peakDecayDBPerSecond)
            return max(AudioMeterEngine.floorDB, peakHoldDBFS - drop)
        }

        func meter(at tHost: Double, wallNow: Double) -> AudioChannelMeter {
            let holdDB: Float
            if !hasSamples {
                holdDB = AudioMeterEngine.floorDB
            } else {
                // If callers processed synthetic timestamps (e.g. tHost = 0) and called `snapshot()`
                // with default `ClockSync.hostTimeNow()`, measure decay using elapsed wall time instead
                // of wiping peak-hold across a clock-domain gap.
                let effectiveT: Double
                if abs(tHost - wallNow) < 1.0 && abs(lastEndTHost - lastWallHost) > 60.0 {
                    effectiveT = lastEndTHost + max(0.0, tHost - lastWallHost)
                } else {
                    effectiveT = tHost
                }
                holdDB = decayedPeakHold(at: effectiveT)
            }

            return AudioChannelMeter(
                id: spec.id,
                label: spec.label,
                role: spec.role,
                peakDBFS: lastPeakDBFS,
                peakHoldDBFS: holdDB,
                rmsDBFS: currentRMSDBFS(),
                lufsM: lufsM,
                lufsS: lufsS,
                clipped: clipped,
                clippedSamples: clippedSamples
            )
        }

        mutating func summary() -> ChannelSummary {
            let overallRMS = totalFrames > 0
                ? AudioMeterEngine.dbFromMeanSquare(totalSumSq / Double(totalFrames))
                : AudioMeterEngine.floorDB
            return ChannelSummary(
                id: spec.id,
                role: spec.role,
                peakLinear: maxPeakLinear,
                peakDBFS: AudioMeterEngine.dbFromLinear(maxPeakLinear),
                rmsDBFS: overallRMS,
                lufsI: gater.integratedLUFS(),
                lufsMMax: lufsMMax,
                clippedSamples: clippedSamples,
                frames: totalFrames
            )
        }
    }

    // MARK: - BS.1770-4 Two-Stage Gated Loudness Accumulator

    private struct GatedLoudnessAccumulator {
        private static let histMinLUFS: Double = -70.0
        private static let histStep: Double = 0.05
        private static let histBins: Int = 2000 // -70 to +30 LUFS

        private var exactBlocks: [Double] = []
        private var usingHistogram: Bool = false
        private var histCounts: [Int] = []
        private var histSums: [Double] = []
        private var totalSum: Double = 0
        private var totalCount: Int = 0
        private var dirty: Bool = false
        private var cached: Float = AudioMeterEngine.floorDB

        var hasBlocks: Bool { totalCount > 0 }

        mutating func reset() {
            exactBlocks.removeAll(keepingCapacity: true)
            usingHistogram = false
            histCounts.removeAll(keepingCapacity: false)
            histSums.removeAll(keepingCapacity: false)
            totalSum = 0
            totalCount = 0
            dirty = false
            cached = AudioMeterEngine.floorDB
        }

        mutating func add(meanSquare z: Double) {
            guard z.isFinite, z > AudioMeterEngine.absGateMeanSq else { return }
            totalSum += z
            totalCount += 1
            dirty = true

            if !usingHistogram {
                exactBlocks.append(z)
                if exactBlocks.count >= AudioMeterEngine.exactBlockCap {
                    promoteToHistogram()
                }
            } else {
                addToHistogram(z)
            }
        }

        mutating func integratedLUFS() -> Float {
            guard totalCount > 0 else { return AudioMeterEngine.floorDB }
            guard dirty else { return cached }
            dirty = false

            let meanAbs = totalSum / Double(totalCount)
            // Relative gate is -10 LU below the absolute-gated mean loudness => meanAbs * 10^(-10/10) = meanAbs * 0.1.
            let relThresh = max(AudioMeterEngine.absGateMeanSq, meanAbs * 0.1)

            var relSum = 0.0
            var relCount = 0
            if !usingHistogram {
                for z in exactBlocks where z > relThresh {
                    relSum += z
                    relCount += 1
                }
            } else {
                let relLUFS = -0.691 + 10.0 * log10(relThresh)
                let startBin = max(0, min(Self.histBins - 1, Int(((relLUFS - Self.histMinLUFS) / Self.histStep).rounded(.up))))
                for b in startBin..<Self.histBins {
                    let c = histCounts[b]
                    if c > 0 {
                        relSum += histSums[b]
                        relCount += c
                    }
                }
            }

            guard relCount > 0 else {
                cached = AudioMeterEngine.floorDB
                return cached
            }
            cached = AudioMeterEngine.lufsFromMeanSquare(relSum / Double(relCount))
            return cached
        }

        private mutating func promoteToHistogram() {
            histCounts = [Int](repeating: 0, count: Self.histBins)
            histSums = [Double](repeating: 0, count: Self.histBins)
            usingHistogram = true
            for z in exactBlocks {
                addToHistogram(z)
            }
            exactBlocks.removeAll(keepingCapacity: false)
        }

        private mutating func addToHistogram(_ z: Double) {
            let lufs = -0.691 + 10.0 * log10(z)
            let bin = max(0, min(Self.histBins - 1, Int((lufs - Self.histMinLUFS) / Self.histStep)))
            histCounts[bin] += 1
            histSums[bin] += z
        }
    }

    // MARK: - Timestamped Contiguous Sample Ring

    private struct TimestampedRing {
        private var storage: [Float]
        private let capacity: Int
        private(set) var startIdx: Int64 = 0
        private(set) var endIdx: Int64 = 0
        private(set) var isEmpty: Bool = true

        init(capacity: Int) {
            self.capacity = max(256, capacity)
            self.storage = [Float](repeating: 0, count: self.capacity)
        }

        mutating func clear() {
            startIdx = 0
            endIdx = 0
            isEmpty = true
        }

        mutating func write(_ samples: [Float], at requestedStart: Int64) {
            let n = samples.count
            guard n > 0 else { return }

            var idx0 = requestedStart
            if isEmpty {
                startIdx = idx0
                endIdx = idx0
                isEmpty = false
            } else if abs(idx0 - endIdx) <= 2 {
                // Absorb ±2-sample timestamp rounding jitter between adjacent buffers.
                idx0 = endIdx
            } else if idx0 > endIdx || idx0 < startIdx {
                // Gap or backward jump: start a fresh contiguous span so we never correlate across fake zeros.
                startIdx = idx0
                endIdx = idx0
            }

            let cap64 = Int64(capacity)
            let srcOffset: Int
            let writeStart: Int64
            let writeCount: Int
            if n > capacity {
                srcOffset = n - capacity
                writeStart = idx0 + Int64(srcOffset)
                writeCount = capacity
            } else {
                srcOffset = 0
                writeStart = idx0
                writeCount = n
            }

            let firstSlot = positiveMod(writeStart, cap64)
            let firstChunk = min(writeCount, capacity - firstSlot)
            samples.withUnsafeBufferPointer { src in
                storage.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    memcpy(d.advanced(by: firstSlot), s.advanced(by: srcOffset), firstChunk * MemoryLayout<Float>.size)
                    let rem = writeCount - firstChunk
                    if rem > 0 {
                        memcpy(d, s.advanced(by: srcOffset + firstChunk), rem * MemoryLayout<Float>.size)
                    }
                }
            }
            // Sanitize any non-finite samples written into the ring.
            for i in 0..<firstChunk where !storage[firstSlot + i].isFinite {
                storage[firstSlot + i] = 0
            }
            let rem = writeCount - firstChunk
            if rem > 0 {
                for i in 0..<rem where !storage[i].isFinite {
                    storage[i] = 0
                }
            }

            let newEnd = idx0 + Int64(n)
            if newEnd > endIdx { endIdx = newEnd }
            if endIdx - startIdx > cap64 {
                startIdx = endIdx - cap64
            }
        }

        func copy(from index: Int64, count: Int, into out: inout [Float]) {
            if out.count != count {
                out = [Float](repeating: 0, count: count)
            }
            guard count > 0 else { return }
            let cap64 = Int64(capacity)
            let firstSlot = positiveMod(index, cap64)
            let firstChunk = min(count, capacity - firstSlot)
            storage.withUnsafeBufferPointer { src in
                out.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    memcpy(d, s.advanced(by: firstSlot), firstChunk * MemoryLayout<Float>.size)
                    let rem = count - firstChunk
                    if rem > 0 {
                        memcpy(d.advanced(by: firstChunk), s, rem * MemoryLayout<Float>.size)
                    }
                }
            }
        }

        @inline(__always)
        private func positiveMod(_ x: Int64, _ m: Int64) -> Int {
            let r = x % m
            return Int(r >= 0 ? r : r + m)
        }
    }
}
