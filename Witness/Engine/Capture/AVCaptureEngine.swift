import Foundation
@preconcurrency import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import CoreGraphics
import ImageIO
import UIKit
import simd
import os

/// Real-hardware `AVCaptureSession` / `AVCaptureMultiCamSession` capture engine for Witness v2.
///
/// Key invariants:
/// - Five dedicated serial queues: `sessionQueue`, `leadVideoQueue`, `auxVideoQueue`, `audioQueue`, `depthQueue`.
/// - All `NotificationCenter` tokens, KVO observations, output delegates, and Camera Control delegates are
///   stored and torn down on every rebuild and `close()` (zero session leaks).
/// - `softLeaf` wraps ONLY single-call Obj-C leaf invocations — never spanning `beginConfiguration`/`commitConfiguration`
///   or `lockForConfiguration`/`unlockForConfiguration`.
/// - Every video, audio, and depth PTS is converted to `CMClockGetHostTimeClock()` via `ClockSync`, and
///   sample buffers are retimed before writing so `.mov` PTS and `frames.csv` `t` share the exact host-clock domain.
/// - Zero permanent sticky `UserDefaults` kill-switches (FOA silence falls back for this session only).
final class AVCaptureEngine: NSObject, @unchecked Sendable {
    // MARK: - Public / Internal Types

    enum Role: String, CaseIterable, Sendable {
        case back, room, face

        var keyPath: WritableKeyPath<Setup, Setup.Camera> {
            switch self {
            case .back: return \.back
            case .room: return \.room
            case .face: return \.face
            }
        }

        var isFront: Bool { self == .face }
    }

    enum CaptureError: Error, LocalizedError, Sendable {
        case simulatorUnsupported
        case notReady
        case alreadyRecording
        case noCameraConfiguration(String)
        case writerCreationFailed(String)
        case sessionStartFailed(String)

        var errorDescription: String? {
            switch self {
            case .simulatorUnsupported:
                return "AVCaptureEngine requires a physical iPhone; use SimulatorEngine in Simulator."
            case .notReady:
                return "The camera session is not ready."
            case .alreadyRecording:
                return "A take is already recording."
            case .noCameraConfiguration(let detail):
                return "The camera didn't start (\(detail))."
            case .writerCreationFailed(let detail):
                return "The video writer didn't start (\(detail))."
            case .sessionStartFailed(let detail):
                return "The camera session failed to run (\(detail))."
            }
        }
    }

    struct PressureSnapshot: Equatable, Sendable {
        var level: String = "nominal"
        var factors: [String] = []
        var hardwareCost: Double = 0
        var systemPressureCost: Double = 0
        var lensSmudged: Bool = false
    }

    struct OpenResult: Equatable, Sendable {
        var isMultiCam: Bool
        var effectiveSetup: Setup
        var fallbackNote: String?
        var leadRole: String
        var hasSecondaryFeed: Bool
        var requestedDepth: CaptureDepth
        var hasFaceDepth: Bool
        var hasRoomDepth: Bool
        var previewAspect: CGFloat
        var hardwareCost: Double
        var systemPressureCost: Double
        var audioStrategy: Setup.Sound.Strategy
        var audioStrategyLabel: String
        var audioRoute: AudioRouteInfo
        var activeColor: ColorDescriptor.Space
        var supportsFOA: Bool
        var supportsStereo: Bool
        var isRunning: Bool = true
        var isInterrupted: Bool = false
        var aeafLocked: Bool = false
        var awbLocked: Bool = false
        /// The chosen setup was passed over because the phone is too hot or overloaded.
        var steppedDownForPressure: Bool = false
    }

    struct TakeResult: @unchecked Sendable {
        var info: [String: Any]
        var seconds: Double
        var streamStats: [StreamDropStats]
        var verdict: Verdict?
        var audioPeakLinear: Float
        var audioClippedSamples: Int
        var audioDistinctness: AudioDistinctness
        var exposureShifts: [ExposureShiftEvent]
        var thermalShedStreams: [String]
        var mainStream: String
        var chirps: [Double]
        var fallbackNote: String?
        var wasDaylight: Bool
        var lastReading: CameraReading
        var finalizeFailed: Bool = false
        var writeErrors: [String] = []
    }

    // MARK: - Internal Models

    private struct ReadoutInfo: Sendable {
        let seconds: Double?
        let axis: String
        let sign: Int
        let source: String
    }

    private struct Rig: Equatable, Sendable {
        let lead: Role
        let cameras: [Role: Setup.Camera]
        let lidar: Bool
        let depth: Bool
        let stereoRole: Role?
        let soundSide: Setup.Sound.Side
        let soundBoth: Bool
        let soundStrategy: Setup.Sound.Strategy
        let soundPolar: Setup.Sound.Polar
        let bluetooth: Bool
        let smudgeDetection: Bool

        init(_ s: Setup, front: Bool, gear: Gear) {
            lead = s.beside ? .room : (front ? .face : .back)
            var cams: [Role: Setup.Camera] = [lead: s[keyPath: lead.keyPath]]
            if s.beside || !front {
                if s.face.on { cams[.face] = s.face }
            } else if s.room.on {
                cams[.room] = s.room
            }
            for r in cams.keys {
                cams[r]?.megabits = 0
                cams[r]?.on = true
            }
            cameras = cams
            let hasRearCamera = cams[.back] != nil || cams[.room] != nil
            lidar = s.lidar && gear.laser && hasRearCamera
            depth = s.depth && gear.trueDepth && cams[.face] != nil
            if s.stereoDepth, gear.supportsStereoDepth, !gear.laser {
                stereoRole = cams[.back]?.lens == "wide" ? .back : (cams[.room]?.lens == "wide" ? .room : nil)
            } else {
                stereoRole = nil
            }
            soundSide = s.sound.side
            soundBoth = s.sound.both
            soundStrategy = s.sound.strategy
            soundPolar = s.sound.polar
            bluetooth = s.sound.bluetooth
            smudgeDetection = s.files.smudgeDetection
        }

        /// Role whose `wide` back camera can share `builtInLiDARDepthCamera` directly.
        var lidarSharedRole: Role? {
            guard lidar else { return nil }
            if cameras[.back]?.lens == "wide" { return .back }
            if cameras[.room]?.lens == "wide" { return .room }
            return nil
        }

        var several: Bool {
            cameras.count + (lidar && lidarSharedRole == nil ? 1 : 0) > 1
        }

        var summary: String {
            let camText = cameras
                .sorted { $0.key.rawValue < $1.key.rawValue }
                .map { "\($0.key.rawValue) \($0.value.lens) \($0.value.picture) \($0.value.colour.name)" }
                .joined(separator: ", ")
            return camText + (lidar ? ", lidar" : "") + (depth ? ", face_depth" : "")
                + (stereoRole != nil ? ", room_disparity" : "")
        }
    }

    private final class Eye: @unchecked Sendable {
        let role: Role
        let want: Setup.Camera
        let device: AVCaptureDevice
        let input: AVCaptureDeviceInput
        let videoPort: AVCaptureInput.Port
        let connection: AVCaptureConnection
        let out: AVCaptureVideoDataOutput
        let chosenColorSpace: AVCaptureColorSpace
        let colorHint: ColorDescriptor.Space
        let readout: ReadoutInfo
        let follow: ExposureController
        let lowLightNREnabled: Bool
        let appliedStabilization: Int
        let frameDurationLocked: Bool

        init(
            role: Role,
            want: Setup.Camera,
            device: AVCaptureDevice,
            input: AVCaptureDeviceInput,
            videoPort: AVCaptureInput.Port,
            connection: AVCaptureConnection,
            out: AVCaptureVideoDataOutput,
            chosenColorSpace: AVCaptureColorSpace,
            colorHint: ColorDescriptor.Space,
            readout: ReadoutInfo,
            follow: ExposureController,
            lowLightNREnabled: Bool,
            appliedStabilization: Int = 0,
            frameDurationLocked: Bool
        ) {
            self.role = role
            self.want = want
            self.device = device
            self.input = input
            self.videoPort = videoPort
            self.connection = connection
            self.out = out
            self.chosenColorSpace = chosenColorSpace
            self.colorHint = colorHint
            self.readout = readout
            self.follow = follow
            self.lowLightNREnabled = lowLightNREnabled
            self.appliedStabilization = appliedStabilization
            self.frameDurationLocked = frameDurationLocked
        }
    }

    private struct AudioRuntime: Sendable {
        var strategy: Setup.Sound.Strategy = .directional
        var label: String = "Directional"
        var hasPrimary: Bool = false
        var hasSecondary: Bool = false
        var foaSourceFacingFront: Bool = false
        var supportsFOA: Bool = false
        var supportsStereo: Bool = false
        var observedSampleRate: Double = 0
        var observedChannels: Int = 1
        var configuredMeterChannels: Int = 0
        var lastHeardHost: Double = 0
        var isDual: Bool {
            strategy == .foa || (strategy == .ports && hasPrimary && hasSecondary)
        }
    }

    private struct SyncEventRecord: Sendable {
        let kind: String
        let tHost: Double
        let outputLatencyS: Double
        let label: String

        var dictionary: [String: Any] {
            [
                "kind": kind,
                "t_host": SafeJSON.finite(tHost),
                "output_latency_s": SafeJSON.finite(outputLatencyS),
                "label": label,
            ]
        }
    }

    private final class ActiveTake: @unchecked Sendable {
        let bundleURL: URL
        let takeDir: URL
        let audioDir: URL
        let lead: Role
        let beside: Bool
        let pressedHost: Double
        let startShift: Double
        let timecodeStart: String
        let rotationSource: String
        let turns: [Role: Int]
        let movies: [Role: MovieWriter]
        let framesCSV: AsyncTableWriter
        let framesV2CSV: AsyncTableWriter
        let dropTracker: DropTracker
        let faceDepth: DepthBufferFile?
        let roomDepth: DepthBufferFile?
        let judge = JudgeEngine()
        let journal: TakeJournal?
        let audioStrategy: Setup.Sound.Strategy
        let audioStrategyLabel: String
        let audioIsDual: Bool
        let roomAudioFirst: Bool
        let hasAudio: Bool
        let audioSampleRate: Double
        let movAudioChannels: [Int]
        let saveWAVStems: Bool
        let foaFlipX: Bool
        let foaSourceFacingFront: Bool
        let foaAxisNote: String
        let windNoiseRemoval: Bool
        let microphoneDescription: String
        let routeAtStart: AudioRouteInfo
        let fallbackNote: String?
        let wasDaylight: Bool
        let exposureFollows: Bool
        let leadFPS: Double

        let foaWriter: StreamingWAVWriter?
        let frontWAV: StreamingWAVWriter?
        let backWAV: StreamingWAVWriter?
        // Accessed exclusively on `audioQueue` until drained at `stopRecording`.
        var primaryStemWriter: StreamingWAVWriter?
        var primaryStemRole: String = ""
        var foaPeakLinear: Float = 0
        var foaSumSquares: Double = 0
        var foaSampleCount: Int64 = 0
        var foaClippedSamples: Int = 0

        // Accessed exclusively on `depthQueue` (separate per-stream counters!).
        var faceDepthSeenCount: Int = 0
        var roomDepthSeenCount: Int = 0

        // Protected by `metaLock`.
        private let metaLock = NSLock()
        private var _cameras: [String: [String: Any]]
        private var _chirps: [Double] = []
        private var _syncEvents: [SyncEventRecord] = []
        private var _exposureShifts: [ExposureShiftEvent] = []
        private var _thermalShedStreams: Set<String> = []
        private var _foundAgain: [Double] = []
        private var _faceAnchor: CGRect?
        private var _isRefinding = false
        private var _lastCheckpointHost: Double = 0
        private var _observedColor: [Role: ColorDescriptor] = [:]
        private var _observedStab: [Role: Int] = [:]
        private var _observedLocks: [Role: (ae: Bool, awb: Bool, af: Bool, ap: Bool)] = [:]
        private var _loggedFirstFrame: Set<Role> = []
        private var _reportedTerminalFailure = false
        private var _terminalMovieErrors: [String] = []
        private var _extraWriteErrors: [String] = []
        private var _isStopping = false
        private var _headChirpWork: DispatchWorkItem?
        private var _skipTailChirp = false
        private var _tailChirpSleepTask: Task<Void, Never>?

        init(
            bundleURL: URL,
            takeDir: URL,
            audioDir: URL,
            lead: Role,
            beside: Bool,
            pressedHost: Double,
            startShift: Double,
            timecodeStart: String,
            rotationSource: String,
            turns: [Role: Int],
            movies: [Role: MovieWriter],
            framesCSV: AsyncTableWriter,
            framesV2CSV: AsyncTableWriter,
            dropTracker: DropTracker,
            faceDepth: DepthBufferFile?,
            roomDepth: DepthBufferFile?,
            journal: TakeJournal?,
            cameras: [String: [String: Any]],
            audioStrategy: Setup.Sound.Strategy,
            audioStrategyLabel: String,
            audioIsDual: Bool,
            roomAudioFirst: Bool,
            hasAudio: Bool,
            audioSampleRate: Double,
            movAudioChannels: [Int],
            saveWAVStems: Bool,
            foaFlipX: Bool,
            foaSourceFacingFront: Bool,
            foaAxisNote: String,
            windNoiseRemoval: Bool,
            microphoneDescription: String,
            routeAtStart: AudioRouteInfo,
            foaWriter: StreamingWAVWriter?,
            frontWAV: StreamingWAVWriter?,
            backWAV: StreamingWAVWriter?,
            primaryStemWriter: StreamingWAVWriter?,
            primaryStemRole: String,
            fallbackNote: String?,
            wasDaylight: Bool,
            exposureFollows: Bool,
            leadFPS: Double,
            initWriteErrors: [String] = []
        ) {
            self.bundleURL = bundleURL
            self.takeDir = takeDir
            self.audioDir = audioDir
            self.lead = lead
            self.beside = beside
            self.pressedHost = pressedHost
            self.startShift = startShift
            self.timecodeStart = timecodeStart
            self.rotationSource = rotationSource
            self.turns = turns
            self.movies = movies
            self.framesCSV = framesCSV
            self.framesV2CSV = framesV2CSV
            self.dropTracker = dropTracker
            self.faceDepth = faceDepth
            self.roomDepth = roomDepth
            self.journal = journal
            self._cameras = cameras
            self.audioStrategy = audioStrategy
            self.audioStrategyLabel = audioStrategyLabel
            self.audioIsDual = audioIsDual
            self.roomAudioFirst = roomAudioFirst
            self.hasAudio = hasAudio
            self.audioSampleRate = audioSampleRate
            self.movAudioChannels = movAudioChannels
            self.saveWAVStems = saveWAVStems
            self.foaFlipX = foaFlipX
            self.foaSourceFacingFront = foaSourceFacingFront
            self.foaAxisNote = foaAxisNote
            self.windNoiseRemoval = windNoiseRemoval
            self.microphoneDescription = microphoneDescription
            self.routeAtStart = routeAtStart
            self.foaWriter = foaWriter
            self.frontWAV = frontWAV
            self.backWAV = backWAV
            self.primaryStemWriter = primaryStemWriter
            self.primaryStemRole = primaryStemRole
            self.fallbackNote = fallbackNote
            self.wasDaylight = wasDaylight
            self.exposureFollows = exposureFollows
            self.leadFPS = leadFPS
            self._lastCheckpointHost = pressedHost
            self._extraWriteErrors = initWriteErrors
        }

        func recordFirstFrameIfNeeded(
            role: Role,
            color: ColorDescriptor,
            stabMode: Int,
            aeLocked: Bool,
            awbLocked: Bool,
            afLocked: Bool,
            apertureLocked: Bool
        ) -> Bool {
            metaLock.withLock {
                let inserted = _loggedFirstFrame.insert(role).inserted
                if inserted {
                    _observedColor[role] = color
                    _observedStab[role] = stabMode
                    _observedLocks[role] = (aeLocked, awbLocked, afLocked, apertureLocked)
                }
                return inserted
            }
        }

        func shouldCheckpoint(at tHost: Double) -> Bool {
            metaLock.withLock {
                guard tHost - _lastCheckpointHost >= 5.0 else { return false }
                _lastCheckpointHost = tHost
                return true
            }
        }

        func addChirp(tHost: Double, outputLatencyS: Double, label: String) {
            metaLock.withLock {
                _chirps.append(tHost)
                _syncEvents.append(SyncEventRecord(kind: "chirp", tHost: tHost, outputLatencyS: outputLatencyS, label: label))
            }
        }

        func addSyncEvent(_ ev: SyncEventRecord) {
            metaLock.withLock { _syncEvents.append(ev) }
        }

        func addExposureShift(_ ev: ExposureShiftEvent) {
            metaLock.withLock {
                if _exposureShifts.count < 1000 {
                    _exposureShifts.append(ev)
                }
            }
        }

        func markThermalShed(_ stream: String) {
            metaLock.withLock { _ = _thermalShedStreams.insert(stream) }
        }

        /// Latches a terminal `MovieWriter` failure once per take; returns `true` on the first failure only.
        func latchTerminalMovieFailure(role: Role, message: String) -> Bool {
            metaLock.withLock {
                let entry = "\(role.rawValue).mov: \(message)"
                if !_terminalMovieErrors.contains(entry) {
                    _terminalMovieErrors.append(entry)
                }
                if _reportedTerminalFailure { return false }
                _reportedTerminalFailure = true
                return true
            }
        }

        var hadTerminalMovieFailure: Bool { metaLock.withLock { _reportedTerminalFailure } }
        var terminalMovieErrors: [String] { metaLock.withLock { _terminalMovieErrors } }

        /// Records a non-terminal write/stream error (e.g. stem init failure or FOA channel mismatch) once.
        @discardableResult
        func recordExtraWriteError(_ entry: String) -> Bool {
            metaLock.withLock {
                guard !_extraWriteErrors.contains(entry) else { return false }
                _extraWriteErrors.append(entry)
                return true
            }
        }

        var extraWriteErrors: [String] { metaLock.withLock { _extraWriteErrors } }

        var isStopping: Bool { metaLock.withLock { _isStopping } }

        func setHeadChirpWork(_ work: DispatchWorkItem) -> Bool {
            metaLock.withLock {
                guard !_isStopping else { return false }
                _headChirpWork = work
                return true
            }
        }

        func cancelHeadChirpAndMarkStopping() {
            let work = metaLock.withLock { () -> DispatchWorkItem? in
                _isStopping = true
                let w = _headChirpWork
                _headChirpWork = nil
                return w
            }
            work?.cancel()
        }

        var shouldSkipTailChirp: Bool { metaLock.withLock { _skipTailChirp } }

        func cancelTailChirp() {
            let sleepTask = metaLock.withLock { () -> Task<Void, Never>? in
                _skipTailChirp = true
                return _tailChirpSleepTask
            }
            sleepTask?.cancel()
        }

        func setTailChirpSleep(_ task: Task<Void, Never>) {
            let cancelNow = metaLock.withLock { () -> Bool in
                if _skipTailChirp { return true }
                _tailChirpSleepTask = task
                return false
            }
            if cancelNow { task.cancel() }
        }

        func clearTailChirpSleep() {
            metaLock.withLock { _tailChirpSleepTask = nil }
        }

        var isRefinding: Bool {
            get { metaLock.withLock { _isRefinding } }
            set { metaLock.withLock { _isRefinding = newValue } }
        }

        func evaluateFaceRefind(face: CGRect, tHost: Double) -> Bool {
            metaLock.withLock {
                guard !_isRefinding else { return false }
                guard let anchor = _faceAnchor else {
                    _faceAnchor = face
                    return false
                }
                guard anchor.width > 1e-4, abs(log2(face.width / anchor.width)) > 0.4 else {
                    return false
                }
                _faceAnchor = face
                _isRefinding = true
                _foundAgain.append(tHost)
                return true
            }
        }

        func snapshotMetadata() -> (
            cameras: [String: [String: Any]],
            chirps: [Double],
            syncEvents: [SyncEventRecord],
            shifts: [ExposureShiftEvent],
            shedStreams: [String],
            foundAgain: [Double],
            colors: [Role: ColorDescriptor],
            stabs: [Role: Int],
            locks: [Role: (ae: Bool, awb: Bool, af: Bool, ap: Bool)]
        ) {
            metaLock.withLock {
                (
                    cameras: _cameras,
                    chirps: _chirps,
                    syncEvents: _syncEvents,
                    shifts: _exposureShifts,
                    shedStreams: _thermalShedStreams.sorted(),
                    foundAgain: _foundAgain,
                    colors: _observedColor,
                    stabs: _observedStab,
                    locks: _observedLocks
                )
            }
        }
    }

    private struct SharedState {
        var setup = Setup()
        var effectiveSetup = Setup()
        var front = false
        #if targetEnvironment(simulator)
        var gear = Gear.simulatorProfile
        #else
        var gear = Gear.empty
        #endif
        var orientation: UIInterfaceOrientation = .portrait
        var lead: Role = .back
        var eyes: [Role: Eye] = [:]
        var faceDepthOut: AVCaptureDepthDataOutput?
        var roomDepthOut: AVCaptureDepthDataOutput?
        var micPrimary: AVCaptureAudioDataOutput?
        var micSecondary: AVCaptureAudioDataOutput?
        var audio = AudioRuntime()
        var activeTake: ActiveTake?
        var inFlightStop: (take: ActiveTake, task: Task<TakeResult, Never>)?
        var isRunning = false
        var isInterrupted = false
        var sessionStartedHost: Double = 0
        var fallbackNote: String?
        var latestReading = CameraReading()
        var latestPressure = PressureSnapshot()
        var devicePressures: [String: (rank: Int, level: String, factors: Set<String>)] = [:]
        var aeafLocked = false
        var awbLocked = false
        var thermalShedLevel = 0
        var focusPoint = CGPoint(x: 0.5, y: 0.5)
        var latestFaceDepth: CVPixelBuffer?
        var latestFaceDepthHost: Double = 0
        var latestRoomDepth: CVPixelBuffer?
        var latestRoomDepthHost: Double = 0
        var lastStereoOrientation: AVAudioSession.StereoOrientation?
        var lastReadingEmitHost: Double = 0
        var lastFaceAnalyzeHost: Double = 0
        var lastCoachEmitHost: Double = 0
        var lastMeterPushHost: Double = 0
        var cachedColor: [Role: ColorDescriptor] = [:]
        var cachedFormatDesc: [Role: CMFormatDescription] = [:]
        var openGeneration: UInt64 = 0
        var openAskedHost: Double = 0
        var loggedFirstFrameGen: UInt64 = 0
        var isPrompterListening = false
    }

    private struct Callbacks {
        var onReading: (@Sendable (CameraReading) -> Void)?
        var onTrouble: (@Sendable (CaptureTrouble) -> Void)?
        var onInterruptionEnded: (@Sendable () -> Void)?
        var onAudioSample: (@Sendable (CMSampleBuffer, Double) -> Void)?
        var onDrop: (@Sendable (DropEvent) -> Void)?
        var onExposureShift: (@Sendable (ExposureShiftEvent) -> Void)?
        var onFlicker: (@Sendable (FlickerReading) -> Void)?
        var onCoachSignal: (@Sendable (CoachEngine.Signal?) -> Void)?
        var onCameraControlFullscreen: (@Sendable (Bool) -> Void)?
        var onEVBiasChanged: (@Sendable (Double) -> Void)?
        var onFocusChanged: (@Sendable (Double) -> Void)?
        var onISOChanged: (@Sendable (Double) -> Void)?
        var onSessionReopened: (@Sendable (OpenResult) -> Void)?
        var onStillFace: (@Sendable (FaceStillnessMonitor.Reading) -> Void)?
        var onPressureChanged: (@Sendable (PressureSnapshot) -> Void)?
    }

    // MARK: - Dependencies & Queues

    let frameHub: LiveFrameHub
    let meterHub: MeterHub
    let clockSync: ClockSync
    let audioMeter: AudioMeterEngine
    let syncTone: SyncTonePlayer
    let flickerAnalyzer: FlickerAnalyzer
    let exposure: ExposureController
    var sensors: SensorEngine?

    private let sessionQueue = DispatchQueue(label: "anomaly.witness.capture.session", qos: .userInitiated)
    /// Dedicated serial queue for Camera Control (`AVCaptureSessionControlsDelegate`, `AVCaptureSlider`
    /// actions, and post-`setActionQueue` `AVCaptureSlider.value` mutations). Must NEVER be `sessionQueue`,
    /// because `setControlsDelegate(_:queue:)` runs `_beginConfiguration`/`_commitConfiguration` under
    /// `AVCaptureSession`'s internal lock.
    private let controlsQueue = DispatchQueue(label: "anomaly.witness.capture.controls", qos: .userInitiated)
    private let leadVideoQueue = DispatchQueue(label: "anomaly.witness.capture.video.lead", qos: .userInteractive)
    private let auxVideoQueue = DispatchQueue(label: "anomaly.witness.capture.video.aux", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "anomaly.witness.capture.audio", qos: .userInteractive)
    private let depthQueue = DispatchQueue(label: "anomaly.witness.capture.depth", qos: .userInitiated)
    private let flickerQueue = DispatchQueue(label: "anomaly.witness.capture.flicker", qos: .userInitiated)
    private let openRequestToken = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let teardownStep = OSAllocatedUnfairLock<String>(initialState: "idle")

    private struct FlickerQueueState: Sendable {
        var inFlight: Int = 0
        var dropped: Bool = false
        var lastTHost: Double = 0
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())
    private let flickerState = OSAllocatedUnfairLock(initialState: FlickerQueueState())
    private let callbackLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let faceMonitor = FaceStillnessMonitor()
    private let pcmConverter = PCMConverter()

    // Accessed exclusively on `sessionQueue` (and `deinit`).
    private var session: AVCaptureSession?
    private var audioInput: AVCaptureDeviceInput?
    private var built: (want: Rig, real: Setup, steppedDownForPressure: Bool)?
    private var builtAudioInputUID: String?
    private var builtAudioIsExternal = false
    private var isLastResortSession = false
    private var pendingRouteRebuild: DispatchWorkItem?
    private var pendingRouteRebuildAfterTake = false
    private var notificationTokens: [NSObjectProtocol] = []
    private var kvoObservations: [NSKeyValueObservation] = []
    private var focusSlider: AVCaptureSlider?
    private var isoSlider: AVCaptureSlider?
    /// Session-only FOA fallback (never persisted to `UserDefaults`); reset on rig/route/strategy change.
    private var foaDisabledForSession = false
    private var foaDisabledRig: Rig?
    private var foaDisabledInputUID: String?
    private var foaDisabledInputExternal = false
    private var lastRequestedStrategy: Setup.Sound.Strategy = .auto
    private var runtimeErrorRetryCount = 0
    private var runtimeRecovery: (id: UUID, detail: String?)?
    private static let maxRuntimeErrorRetries = 3

    private static let cleanFaceISO: Double = 400.0
    private static let clipThresholdLinear: Float = 0.988553 // -0.1 dBFS
    private static let maxFlickerInFlight = 4
    private static let maxLiveDepthAgeSeconds: Double = 0.10

    // MARK: - Callbacks

    var onReading: (@Sendable (CameraReading) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onReading } }
        set { callbackLock.withLockUnchecked { $0.onReading = newValue } }
    }
    var onTrouble: (@Sendable (CaptureTrouble) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onTrouble } }
        set { callbackLock.withLockUnchecked { $0.onTrouble = newValue } }
    }
    var onInterruptionEnded: (@Sendable () -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onInterruptionEnded } }
        set { callbackLock.withLockUnchecked { $0.onInterruptionEnded = newValue } }
    }
    /// Set to `true` when the voice teleprompter is listening outside an active take so FOA
    /// allocates mono `CMSampleBuffer`s for `onAudioSample` (otherwise skipped during idle).
    var isPrompterListening: Bool {
        get { stateLock.withLockUnchecked { $0.isPrompterListening } }
        set { stateLock.withLockUnchecked { $0.isPrompterListening = newValue } }
    }
    var onAudioSample: (@Sendable (CMSampleBuffer, Double) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onAudioSample } }
        set { callbackLock.withLockUnchecked { $0.onAudioSample = newValue } }
    }
    var onDrop: (@Sendable (DropEvent) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onDrop } }
        set { callbackLock.withLockUnchecked { $0.onDrop = newValue } }
    }
    var onExposureShift: (@Sendable (ExposureShiftEvent) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onExposureShift } }
        set { callbackLock.withLockUnchecked { $0.onExposureShift = newValue } }
    }
    var onFlicker: (@Sendable (FlickerReading) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onFlicker } }
        set { callbackLock.withLockUnchecked { $0.onFlicker = newValue } }
    }
    var onCoachSignal: (@Sendable (CoachEngine.Signal?) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onCoachSignal } }
        set { callbackLock.withLockUnchecked { $0.onCoachSignal = newValue } }
    }
    var onCameraControlFullscreen: (@Sendable (Bool) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onCameraControlFullscreen } }
        set { callbackLock.withLockUnchecked { $0.onCameraControlFullscreen = newValue } }
    }
    var onEVBiasChanged: (@Sendable (Double) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onEVBiasChanged } }
        set { callbackLock.withLockUnchecked { $0.onEVBiasChanged = newValue } }
    }
    var onFocusChanged: (@Sendable (Double) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onFocusChanged } }
        set { callbackLock.withLockUnchecked { $0.onFocusChanged = newValue } }
    }
    var onISOChanged: (@Sendable (Double) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onISOChanged } }
        set { callbackLock.withLockUnchecked { $0.onISOChanged = newValue } }
    }
    var onSessionReopened: (@Sendable (OpenResult) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onSessionReopened } }
        set { callbackLock.withLockUnchecked { $0.onSessionReopened = newValue } }
    }
    var onStillFace: (@Sendable (FaceStillnessMonitor.Reading) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onStillFace } }
        set { callbackLock.withLockUnchecked { $0.onStillFace = newValue } }
    }
    var onPressureChanged: (@Sendable (PressureSnapshot) -> Void)? {
        get { callbackLock.withLockUnchecked { $0.onPressureChanged } }
        set { callbackLock.withLockUnchecked { $0.onPressureChanged = newValue } }
    }

    // MARK: - Readable State

    var latestReading: CameraReading { stateLock.withLockUnchecked { $0.latestReading } }
    var latestPressure: PressureSnapshot { stateLock.withLockUnchecked { $0.latestPressure } }
    var isRecording: Bool { stateLock.withLockUnchecked { $0.activeTake != nil } }
    var isRunning: Bool { stateLock.withLockUnchecked { $0.isRunning } }
    var isInterrupted: Bool { stateLock.withLockUnchecked { $0.isInterrupted } }
    var activeAudioStrategy: Setup.Sound.Strategy { stateLock.withLockUnchecked { $0.audio.strategy } }
    var hasSecondaryFeed: Bool { stateLock.withLockUnchecked { $0.eyes.count > 1 } }
    var activeSetup: Setup { stateLock.withLockUnchecked { $0.effectiveSetup } }
    var isDaylight: Bool {
        let dev = stateLock.withLockUnchecked { $0.eyes[$0.lead]?.device }
        return dev.map(ExposureController.isDaylight(device:)) ?? false
    }
    var activePreviewAspect: CGFloat {
        stateLock.withLockUnchecked { s in
            let primaryRole = Self.primaryPreviewRole(lead: s.lead, setup: s.setup, eyes: s.eyes)
            guard let eye = s.eyes[primaryRole] else { return 16.0 / 9.0 }
            let w = CGFloat(max(1, eye.want.width))
            let h = CGFloat(max(1, eye.want.height))
            return w / h
        }
    }

    // MARK: - Init / Deinit

    init(
        frameHub: LiveFrameHub = LiveFrameHub(),
        meterHub: MeterHub = MeterHub(),
        clockSync: ClockSync = ClockSync(),
        sensors: SensorEngine? = nil,
        audioMeter: AudioMeterEngine = AudioMeterEngine(sampleRate: 48_000),
        syncTone: SyncTonePlayer = SyncTonePlayer(),
        flickerAnalyzer: FlickerAnalyzer = FlickerAnalyzer()
    ) {
        self.frameHub = frameHub
        self.meterHub = meterHub
        self.clockSync = clockSync
        self.sensors = sensors
        self.audioMeter = audioMeter
        self.syncTone = syncTone
        self.flickerAnalyzer = flickerAnalyzer
        self.exposure = ExposureController(
            clockSync: clockSync,
            shiftCooldownSeconds: 2.0,
            shiftDebounceFrames: 3,
            controlQueue: sessionQueue
        )
        super.init()
    }

    deinit {
        pendingRouteRebuild?.cancel()
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        for obs in kvoObservations {
            obs.invalidate()
        }
        if let s = session {
            // Always stop before clearing controls; `controlsDelegate` is held weakly by AVFoundation.
            if s.isRunning {
                s.stopRunning()
            }
            if s.supportsControls, !s.isRunning {
                s.beginConfiguration()
                for ctrl in s.controls { s.removeControl(ctrl) }
                s.setControlsDelegate(nil, queue: nil)
                s.commitConfiguration()
            }
        }
    }

    // MARK: - Session Lifecycle

    /// Opens (or reuses if the hardware `Rig` is unchanged) the `AVCaptureSession` / `AVCaptureMultiCamSession`.
    func open(
        setup: Setup,
        front: Bool,
        gear: Gear,
        orientation: UIInterfaceOrientation = .portrait,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> OpenResult {
        let myToken = openRequestToken.withLock { v -> UInt64 in
            v &+= 1
            return v
        }
        let taskCancelled = OSAllocatedUnfairLock(initialState: Task.isCancelled)
        let shouldAbort: @Sendable () -> Bool = { [openRequestToken] in
            taskCancelled.withLock { $0 }
                || openRequestToken.withLock { $0 } != myToken
                || isCancelled()
        }
        if shouldAbort() { throw CancellationError() }
        let enqueuedAt = ClockSync.hostTimeNow()
        return try await withTaskCancellationHandler {
            try await runOnSessionQueue {
                let waitMs = Int(((ClockSync.hostTimeNow() - enqueuedAt) * 1000).rounded())
                if waitMs > 50 {
                    AppLogger.debug("capture", "open waited \(waitMs) ms for sessionQueue")
                }
                if shouldAbort() {
                    AppLogger.debug("capture", "open cancelled before starting on sessionQueue")
                    throw CancellationError()
                }
                return try self.openOnQueue(
                    setup: setup,
                    front: front,
                    gear: gear,
                    orientation: orientation,
                    isCancelled: shouldAbort
                )
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
    }

    /// Stops any active recording (without tail chirp) and cleanly releases the capture session and all observers.
    func close() async {
        let t0 = ClockSync.hostTimeNow()
        // Immediately invalidate any queued or in-flight openOnQueue() so it aborts between steps.
        openRequestToken.withLock { $0 &+= 1 }
        AppLogger.info("capture", "close enter")
        AppLogger.shared.flushAsync()
        if stateLock.withLockUnchecked({ $0.activeTake != nil || $0.inFlightStop != nil }) {
            let recT0 = ClockSync.hostTimeNow()
            _ = await stopRecording(playTailChirp: false)
            AppLogger.info("capture", "close stopped active recording in \(Int(((ClockSync.hostTimeNow() - recT0) * 1000).rounded())) ms")
        }
        // Stop exposure-follow and bump openGeneration before waiting on sessionQueue so queued
        // follow updates and live frame callbacks bail out immediately instead of piling ahead.
        let eyesToStop = stateLock.withLockUnchecked { s -> [Eye] in
            s.openGeneration &+= 1
            return Array(s.eyes.values)
        }
        for eye in eyesToStop {
            eye.follow.stopFollow()
        }

        teardownStep.withLock { $0 = "waiting_for_sessionQueue" }
        let stepBox = teardownStep
        let doneBox = OSAllocatedUnfairLock(initialState: false)
        let warnWork = DispatchWorkItem {
            guard !doneBox.withLock({ $0 }) else { return }
            let step = stepBox.withLock { $0 }
            AppLogger.warn("capture", "close() still waiting after 1.5s (step=\(step))")
            AppLogger.shared.flushAsync()
        }
        let errWork = DispatchWorkItem {
            guard !doneBox.withLock({ $0 }) else { return }
            let step = stepBox.withLock { $0 }
            AppLogger.error("capture", "close() stalled after 4.0s (step=\(step))")
            AppLogger.shared.flushAsync()
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5, execute: warnWork)
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 4.0, execute: errWork)

        let qT0 = ClockSync.hostTimeNow()
        await runOnSessionQueueVoid {
            let qWaitMs = Int(((ClockSync.hostTimeNow() - qT0) * 1000).rounded())
            if qWaitMs > 25 {
                AppLogger.debug("capture", "close entered sessionQueue after \(qWaitMs) ms")
            }
            self.teardownSessionOnQueue(clearPreview: true)
            self.foaDisabledForSession = false
            self.foaDisabledRig = nil
            self.foaDisabledInputUID = nil
            self.foaDisabledInputExternal = false
        }
        doneBox.withLock { $0 = true }
        warnWork.cancel()
        errWork.cancel()
        teardownStep.withLock { $0 = "drain_capture_queues" }
        let drainT0 = ClockSync.hostTimeNow()
        await drainCaptureQueues(timeoutSeconds: 1.5)
        let drainMs = Int(((ClockSync.hostTimeNow() - drainT0) * 1000).rounded())
        teardownStep.withLock { $0 = "idle" }
        let totalMs = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
        AppLogger.info("capture", "close done in \(totalMs) ms (drain=\(drainMs) ms)")
    }

    /// Only the original picture gets a stereo attempt. Retry unchanged without it before Gear.easier.
    static func initialCameraCandidates(_ setup: Setup, front: Bool, gear: Gear, skipStereo: Bool = false) -> [Setup] {
        let standard = setup.with { $0.stereoDepth = false }
        guard setup.stereoDepth, !skipStereo, Rig(setup, front: front, gear: gear).stereoRole != nil else {
            return [standard]
        }
        return [setup, standard]
    }

    /// Returns `true` when two `(setup, front)` pairs map to the exact same hardware `Rig`.
    static func isSameRig(_ a: Setup, frontA: Bool, _ b: Setup, frontB: Bool, gear: Gear) -> Bool {
        Rig(a, front: frontA, gear: gear)
            == Rig(b, front: frontB, gear: gear)
    }

    /// Returns `true` if applying `(setup, front)` requires rebuilding the `AVCaptureSession` via `open(...)`.
    func needsRebuild(for setup: Setup, front: Bool) -> Bool {
        let (gear, running, curSetup, curFront) = stateLock.withLockUnchecked {
            ($0.gear, $0.isRunning, $0.setup, $0.front)
        }
        guard running else { return true }
        let want = Rig(setup, front: front, gear: gear)
        let have = Rig(curSetup, front: curFront, gear: gear)
        return want != have
    }

    /// Applies live non-rig configuration changes (exposure/WB/focus, EV bias, input gain, wind NR,
    /// `foaFlipX`, `screen.me`, timecode) without tearing down the running session.
    func updateSetup(_ setup: Setup, front: Bool) {
        let lightChanged = stateLock.withLockUnchecked { s -> Bool in
            let changed = s.setup.light != setup.light || s.setup.shutter != setup.shutter
            s.setup = setup
            s.front = front
            return changed
        }
        sessionQueue.async { [weak self] in
            guard let self, self.session != nil else { return }
            let (leadFPS, leadRole) = self.stateLock.withLockUnchecked { s in
                (s.eyes[s.lead]?.want.fps ?? setup[keyPath: setup.lead(front: front)].fps, s.lead.rawValue)
            }
            self.clockSync.configureTimecode(source: setup.files.timecode, fps: leadFPS)
            if let ai = self.audioInput, ai.isWindNoiseRemovalSupported,
               ai.isWindNoiseRemovalEnabled != setup.sound.windNoiseRemoval {
                softLeaf("mic.windNR.update", onError: { AppLogger.warn("capture", $0) }) {
                    ai.isWindNoiseRemovalEnabled = setup.sound.windNoiseRemoval
                }
            }
            self.applyInputGain(setup.sound.inputGain)
            if lightChanged {
                if !self.isRecording {
                    self.dressOnQueue()
                } else if setup.light.way == .hand {
                    // Allow deliberate manual adjustments while rolling and re-arm shift baseline.
                    self.dressOnQueue()
                    if setup.light.lockSecondary {
                        self.exposure.clearShiftBaseline(camera: leadRole)
                    } else {
                        self.exposure.clearShiftBaseline()
                    }
                }
            }
        }
    }

    /// Re-runs `AVAudioSession` configuration and post-start route preferences on `sessionQueue`
    /// when a capture session is currently open.
    func reapplyAudioSession() {
        sessionQueue.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.reapplyAudioSessionOnQueue()
        }
    }

    private func reapplyAudioSessionOnQueue() {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
        let (setup, eff, front, gear, orientation, strategy) = stateLock.withLockUnchecked {
            ($0.setup, $0.effectiveSetup, $0.front, $0.gear, $0.orientation, $0.audio.strategy)
        }
        let rig = Rig(eff, front: front, gear: gear)
        let sessionManagesAudio = session?.automaticallyConfiguresApplicationAudioSession == true
        if !sessionManagesAudio {
            AudioToolsEngine.configureAudioSession(
                bluetooth: rig.bluetooth && strategy != .foa,
                measurement: false,
                preferSpeaker: eff.beside
            )
        }
        applyPostStartAudioPreferences(
            strategy: strategy,
            rig: rig,
            beside: eff.beside,
            orientation: orientation,
            inputGain: setup.sound.inputGain,
            isReapply: true
        )
    }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        let changed = stateLock.withLockUnchecked { s -> Bool in
            guard s.orientation != orientation else { return false }
            s.orientation = orientation
            return true
        }
        guard changed else { return }
        sessionQueue.async { [weak self] in
            guard let self, self.session != nil else { return }
            self.applyStereoInputOrientationOnQueue(backRotation: self.resolvedBackRotation(fallback: orientation))
        }
    }

    // MARK: - Live Camera Controls

    func tapToFocus(point: CGPoint, lock shouldLock: Bool = false) {
        let lockChanged = stateLock.withLockUnchecked { s -> Bool in
            s.focusPoint = CGPoint(
                x: min(1, max(0, point.x.isFinite ? point.x : 0.5)),
                y: min(1, max(0, point.y.isFinite ? point.y : 0.5))
            )
            let prev = s.aeafLocked
            if shouldLock { s.aeafLocked = true }
            else if s.aeafLocked { s.aeafLocked = false }
            return s.aeafLocked != prev
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let (lead, eyes, setup, keepAWB, isLocked) = self.stateLock.withLockUnchecked {
                ($0.lead, $0.eyes, $0.setup, $0.awbLocked, $0.aeafLocked)
            }
            guard let eye = eyes[lead] else { return }
            eye.follow.tapToFocus(device: eye.device, point: point, light: setup.light, lock: shouldLock)
            self.exposure.clearShiftBaseline(camera: eye.role.rawValue)
            if shouldLock {
                // Re-arm after one-shot AE/AF settles.
                self.sessionQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                    self?.armBaselineIfLocked(for: eye)
                }
            }
            if lockChanged, setup.light.lockSecondary {
                for (role, secEye) in eyes where role != lead {
                    secEye.follow.setAEAFLocked(isLocked, on: secEye.device, light: setup.light, fps: secEye.want.fps)
                    if !isLocked, keepAWB {
                        self.exposure.setAWBLocked(true, on: secEye.device, light: setup.light)
                    }
                    if isLocked {
                        self.armBaselineIfLocked(for: secEye)
                    } else if !keepAWB {
                        self.exposure.clearShiftBaseline(camera: role.rawValue)
                    }
                }
            }
        }
    }

    func setEVBias(_ ev: Double) {
        guard ev.isFinite else { return }
        stateLock.withLockUnchecked { $0.setup.light.evBias = ev }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let eye = self.stateLock.withLockUnchecked { $0.eyes[$0.lead] }
            guard let eye else { return }
            self.exposure.setEVBias(device: eye.device, ev: ev)
            self.exposure.clearShiftBaseline(camera: eye.role.rawValue)
        }
    }

    @discardableResult
    func toggleAEAFLock() -> Bool {
        let next = stateLock.withLockUnchecked { s -> Bool in
            s.aeafLocked.toggle()
            return s.aeafLocked
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let (lead, eyes, setup, keepAWB) = self.stateLock.withLockUnchecked { ($0.lead, $0.eyes, $0.setup, $0.awbLocked) }
            guard let leadEye = eyes[lead] else { return }
            leadEye.follow.setAEAFLocked(next, on: leadEye.device, light: setup.light, fps: leadEye.want.fps)
            if !next, keepAWB {
                self.exposure.setAWBLocked(true, on: leadEye.device, light: setup.light)
            }
            if next {
                self.armBaselineIfLocked(for: leadEye)
            } else if !keepAWB {
                self.exposure.clearShiftBaseline(camera: leadEye.role.rawValue)
            }
            if setup.light.lockSecondary {
                for (role, eye) in eyes where role != lead {
                    eye.follow.setAEAFLocked(next, on: eye.device, light: setup.light, fps: eye.want.fps)
                    if !next, keepAWB {
                        self.exposure.setAWBLocked(true, on: eye.device, light: setup.light)
                    }
                    if next {
                        self.armBaselineIfLocked(for: eye)
                    } else if !keepAWB {
                        self.exposure.clearShiftBaseline(camera: role.rawValue)
                    }
                }
            }
        }
        return next
    }

    @discardableResult
    func toggleAWBLock() -> Bool {
        let next = stateLock.withLockUnchecked { s -> Bool in
            s.awbLocked.toggle()
            return s.awbLocked
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let (lead, eyes, setup) = self.stateLock.withLockUnchecked { ($0.lead, $0.eyes, $0.setup) }
            guard let leadEye = eyes[lead] else { return }
            self.exposure.setAWBLocked(next, on: leadEye.device, light: setup.light)
            if next {
                self.armBaselineIfLocked(for: leadEye)
            } else if !self.stateLock.withLockUnchecked({ $0.aeafLocked }) {
                self.exposure.clearShiftBaseline(camera: leadEye.role.rawValue)
            }
            if setup.light.lockSecondary {
                for (role, eye) in eyes where role != lead {
                    self.exposure.setAWBLocked(next, on: eye.device, light: setup.light)
                    if next {
                        self.armBaselineIfLocked(for: eye)
                    } else if !self.stateLock.withLockUnchecked({ $0.aeafLocked }) {
                        self.exposure.clearShiftBaseline(camera: role.rawValue)
                    }
                }
            }
        }
        return next
    }

    func seedManualLight() async -> Setup.Light? {
        await runOnSessionQueueValue {
            let (eye, setup) = self.stateLock.withLockUnchecked { ($0.eyes[$0.lead], $0.setup) }
            guard let eye else { return nil }
            let target = setup.light.seconds(eye.want.fps)
            return self.exposure.seedLight(from: eye.device, base: setup.light, targetShutter: target)
        }
    }

    /// Sets thermal shedding level (0 nominal, 1 fair, 2 serious, 3 critical).
    /// Level 2 sheds auxiliary video and halves depth; level 3 sheds auxiliary video and all depth.
    /// The lead video stream is NEVER shed.
    func applyThermalShed(level: Int) {
        let clamped = min(3, max(0, level))
        let (changed, take) = stateLock.withLockUnchecked { s -> (Bool, ActiveTake?) in
            let didChange = s.thermalShedLevel != clamped
            s.thermalShedLevel = clamped
            return (didChange, s.activeTake)
        }
        guard changed else { return }
        AppLogger.info("capture", "thermal shed level -> \(clamped)")
        if clamped >= 2 {
            take?.journal?.record(.checkpoint, tHost: ClockSync.hostTimeNow(), fields: [
                "reason": "thermal_shed",
                "level": clamped,
            ])
            onCoachSignal?(.thermalWarm)
        }
    }

    func setFlickerActive(_ active: Bool) {
        flickerAnalyzer.setActive(active)
        if !active { flickerAnalyzer.reset() }
        flickerState.withLock {
            $0.dropped = false
            $0.lastTHost = 0
        }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard #available(iOS 27.0, *), ShippedAPI.exposureSignals else { return }
            guard let device = self.stateLock.withLockUnchecked({ $0.eyes[$0.lead]?.device }),
                  device.supportedExposureSignals.contains(.flicker),
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if active {
                let cleared = softLeaf("flicker.autoSignalsOff", onError: { AppLogger.debug("capture", $0) }) {
                    device.automaticallyEnablesExposureSignals = false
                }
                if cleared {
                    let next = device.enabledExposureSignals.union([.flicker])
                    softLeaf("flicker.enableSignal", onError: { AppLogger.debug("capture", $0) }) {
                        device.enabledExposureSignals = next
                    }
                }
            } else {
                softLeaf("flicker.autoSignalsOn", onError: { AppLogger.debug("capture", $0) }) {
                    device.automaticallyEnablesExposureSignals = true
                }
            }
        }
    }

    func resetClipHold() {
        audioMeter.resetClipHold()
    }

    /// Appends an external sync event (e.g. slate clap/pop) to the active take's `audio/info.json`.
    func recordSyncEvent(kind: String, tHost: Double, outputLatencyS: Double = 0, label: String = "") {
        let take = stateLock.withLockUnchecked { $0.activeTake }
        take?.addSyncEvent(SyncEventRecord(kind: kind, tHost: tHost, outputLatencyS: outputLatencyS, label: label))
    }

    // MARK: - Recording

    func startRecording(
        bundleURL: URL,
        takeDir: URL,
        audioDir: URL,
        pressedHost: Double = ClockSync.hostTimeNow(),
        backRotation: Int,
        rotationSource: String = "gravity",
        journal: TakeJournal? = nil,
        isInternalStorage: Bool = true
    ) async throws {
        #if targetEnvironment(simulator)
        throw CaptureError.simulatorUnsupported
        #else
        let initial = stateLock.withLockUnchecked {
            (running: $0.isRunning, recording: $0.activeTake != nil || $0.inFlightStop != nil)
        }
        guard initial.running else { throw CaptureError.notReady }
        guard !initial.recording else { throw CaptureError.alreadyRecording }

        // Ensure FOA is actually delivering audio; if silent, fall back for THIS SESSION ONLY (never UserDefaults).
        try await verifyFOAOrFallbackForSession()

        // Settle & lock exposure/WB/focus when configured for `.held` (or lock secondary in `.hand`).
        await prepareExposureForTake()

        try await runOnSessionQueue {
            try self.beginTakeOnQueue(
                bundleURL: bundleURL,
                takeDir: takeDir,
                audioDir: audioDir,
                pressedHost: pressedHost,
                backRotation: backRotation,
                rotationSource: rotationSource,
                journal: journal,
                isInternalStorage: isInternalStorage
            )
        }
        #endif
    }

    func stopRecording(playTailChirp: Bool = true) async -> TakeResult {
        enum StopAction {
            case join(task: Task<TakeResult, Never>, take: ActiveTake, cancelTailChirp: Bool)
            case empty(lead: String, lastReading: CameraReading)
        }
        let action = stateLock.withLockUnchecked { s -> StopAction in
            if let existing = s.inFlightStop {
                return .join(task: existing.task, take: existing.take, cancelTailChirp: !playTailChirp)
            }
            guard let take = s.activeTake else {
                return .empty(lead: s.lead.rawValue, lastReading: s.latestReading)
            }
            let setup = s.setup
            let task = Task<TakeResult, Never> { [self] in
                await self.performStopRecording(take: take, setup: setup, playTailChirp: playTailChirp)
            }
            s.inFlightStop = (take: take, task: task)
            return .join(task: task, take: take, cancelTailChirp: !playTailChirp)
        }

        switch action {
        case .empty(let lead, let lastReading):
            return TakeResult(
                info: [:],
                seconds: 0,
                streamStats: [],
                verdict: nil,
                audioPeakLinear: 0,
                audioClippedSamples: 0,
                audioDistinctness: .unverified,
                exposureShifts: [],
                thermalShedStreams: [],
                mainStream: lead,
                chirps: [],
                fallbackNote: nil,
                wasDaylight: isDaylight,
                lastReading: lastReading
            )
        case .join(let task, let take, let cancelTailChirp):
            take.cancelHeadChirpAndMarkStopping()
            if cancelTailChirp {
                take.cancelTailChirp()
            }
            return await task.value
        }
    }

    private func performStopRecording(
        take: ActiveTake,
        setup: Setup,
        playTailChirp: Bool
    ) async -> TakeResult {
        defer {
            stateLock.withLockUnchecked { s in
                if s.inFlightStop?.take === take {
                    s.inFlightStop = nil
                }
            }
        }

        // Cancel any pending delayed head chirp before playing the tail chirp so it cannot cut it off.
        take.cancelHeadChirpAndMarkStopping()

        if playTailChirp, take.beside, setup.sound.beep, !take.shouldSkipTailChirp {
            let played = syncTone.playChirp(volume: Float(min(1, max(0, setup.sound.volume))))
            take.addChirp(tHost: played.tHostScheduled, outputLatencyS: played.outputLatencyS, label: "tail")
            let sleepTask = Task<Void, Never> {
                try? await Task.sleep(nanoseconds: 700_000_000)
            }
            take.setTailChirpSleep(sleepTask)
            await sleepTask.value
            take.clearTailChirpSleep()
        }

        // Capture end clock shift and anchor before detaching the take.
        _ = clockSync.recordAnchorIfDue(force: true)
        let endShift = clockSync.currentRawShiftSeconds()

        // Detach atomically so no new callbacks enter `take`.
        let detached = stateLock.withLockUnchecked { s -> ActiveTake? in
            guard s.activeTake === take else { return nil }
            s.activeTake = nil
            return take
        }
        guard detached != nil else {
            return TakeResult(
                info: [:],
                seconds: 0,
                streamStats: [],
                verdict: nil,
                audioPeakLinear: 0,
                audioClippedSamples: 0,
                audioDistinctness: .unverified,
                exposureShifts: [],
                thermalShedStreams: [],
                mainStream: take.lead.rawValue,
                chirps: [],
                fallbackNote: take.fallbackNote,
                wasDaylight: take.wasDaylight,
                lastReading: self.latestReading
            )
        }

        // Drain in-flight media callbacks before closing their writers.
        await drainCaptureQueues()

        // Snapshot audio meter stats immediately after draining queues so post-stop idle audio cannot skew them.
        let meterSnap = audioMeter.snapshot(at: ClockSync.hostTimeNow())
        let audioPeak = audioMeter.overallPeakLinear
        let audioClipped = audioMeter.totalClippedSamples
        let audioSummaries = audioMeter.summaries()
        let distinctness: AudioDistinctness = take.hasAudio
            ? (take.audioIsDual ? meterSnap.distinctness : .single)
            : .unverified

        // Close CSV, depth, and audio stem writers concurrently, and finalize all `.mov`s in parallel.
        async let framesClosed: Void = take.framesCSV.close()
        async let framesV2Closed: Void = take.framesV2CSV.close()
        async let faceDepthClosed: Void = closeDepth(take.faceDepth)
        async let roomDepthClosed: Void = closeDepth(take.roomDepth)
        async let foaClosed: Void = closeWAV(take.foaWriter)
        async let frontClosed: Void = closeWAV(take.frontWAV)
        async let backClosed: Void = closeWAV(take.backWAV)
        async let stemClosed: Void = closeWAV(take.primaryStemWriter)

        let movieOK: [Role: Bool] = await withTaskGroup(of: (Role, Bool).self) { group in
            for (role, movie) in take.movies {
                group.addTask { (role, await movie.finish()) }
            }
            var results: [Role: Bool] = [:]
            for await (role, ok) in group {
                results[role] = ok
            }
            return results
        }
        _ = await (framesClosed, framesV2Closed, faceDepthClosed, roomDepthClosed, foaClosed, frontClosed, backClosed, stemClosed)

        // Depth completions still report writes and drops until both depth queues have drained.
        take.dropTracker.stop()
        await take.dropTracker.close()

        // Write `audio/info.json`.
        let audioInfo = buildAudioInfo(
            take: take,
            meterSnap: meterSnap,
            distinctness: distinctness,
            summaries: audioSummaries
        )
        if take.hasAudio {
            SafeJSON.write(audioInfo, to: take.audioDir.appending(path: "info.json"))
        }

        // Assemble and write `take/info.json` (preserving v1 schema + all additive v2.1 keys).
        let streamStats = take.dropTracker.allStats()
        let statsByStream = Dictionary(streamStats.map { ($0.stream, $0) }, uniquingKeysWith: { _, latest in latest })
        let dropsByStream = take.dropTracker.dropsByStream()
        let meta = take.snapshotMetadata()

        var finalizeFailed = take.hadTerminalMovieFailure
        var writeErrors: [String] = take.terminalMovieErrors
        func appendWriteError(_ label: String, _ message: String) {
            finalizeFailed = true
            let entry = "\(label): \(message)"
            if !writeErrors.contains(entry) {
                writeErrors.append(entry)
            }
        }

        var camerasDict = meta.cameras
        for (role, movie) in take.movies.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            var cam = camerasDict[role.rawValue] ?? [:]
            let st = statsByStream[role.rawValue]
            if let desc = meta.colors[role] {
                Self.applyColorMetadata(desc, into: &cam)
            }
            if let stab = meta.stabs[role] {
                cam["active_stabilization"] = stab
                cam["ois_note"] = Self.oisNote(forStabilization: stab)
            }
            if let lk = meta.locks[role] {
                cam["ae_locked"] = lk.ae
                cam["awb_locked"] = lk.awb
                cam["af_locked"] = lk.af
                cam["aperture_locked"] = lk.ap
            }
            cam["codec"] = movie.actualCodecName
            cam["rotation_in_file"] = movie.rotationInFile
            if let first = movie.firstPTS, first.isNumeric {
                cam["first_pts_host"] = SafeJSON.finite(first.seconds)
            }
            if let last = movie.lastPTS, last.isNumeric {
                cam["last_pts_host"] = SafeJSON.finite(last.seconds)
            }
            cam["written_frames"] = movie.writtenFrames
            cam["expected_slots"] = st?.expectedSlots ?? movie.writtenFrames
            cam["dropped_frames"] = st?.droppedFrames ?? 0
            cam["thermal_shed_frames"] = st?.thermalShed ?? 0
            if let cursors = movie.canProvideSampleCursors {
                cam["can_provide_sample_cursors"] = cursors
            }
            if movieOK[role] == false {
                let shedFromStart = role != take.lead
                    && movie.writtenFrames == 0
                    && ((st?.thermalShed ?? 0) > 0 || meta.shedStreams.contains(role.rawValue))
                if shedFromStart {
                    cam["thermal_shed_complete"] = true
                    try? FileManager.default.removeItem(at: movie.url)
                    AppLogger.warn("capture", "\(role.rawValue).mov shed from frame 0 due to thermal pressure; removed empty file")
                } else {
                    cam["finalize_ok"] = false
                    let reason = movie.lastError?.localizedDescription
                        ?? (movie.writtenFrames == 0 ? "0 frames written" : "finish failed")
                    appendWriteError("\(role.rawValue).mov", reason)
                }
            } else if let err = movie.lastError {
                appendWriteError("\(role.rawValue).mov", err.localizedDescription)
            }
            camerasDict[role.rawValue] = cam
        }

        if let err = take.framesCSV.lastError { appendWriteError("frames.csv", err.localizedDescription) }
        if let err = take.framesV2CSV.lastError { appendWriteError("frames_v2.csv", err.localizedDescription) }
        if let err = take.faceDepth?.lastError { appendWriteError("face_depth", err.localizedDescription) }
        if let room = take.roomDepth, let err = room.lastError { appendWriteError(room.name, err.localizedDescription) }
        if let err = take.foaWriter?.lastError { appendWriteError("foa_4ch.caf", err.localizedDescription) }
        if let err = take.frontWAV?.lastError { appendWriteError("front.wav", err.localizedDescription) }
        if let err = take.backWAV?.lastError { appendWriteError("back.wav", err.localizedDescription) }
        if let stem = take.primaryStemWriter, let err = stem.lastError {
            appendWriteError(stem.url.lastPathComponent, err.localizedDescription)
        }
        for entry in take.extraWriteErrors {
            finalizeFailed = true
            if !writeErrors.contains(entry) {
                writeErrors.append(entry)
            }
        }
        if !writeErrors.isEmpty {
            AppLogger.error("capture", "take write errors: \(writeErrors.joined(separator: "; "))")
        }

        let mainMovie = take.movies[take.lead]
        if mainMovie == nil {
            appendWriteError("\(take.lead.rawValue).mov", "missing lead movie writer")
        }
        let seconds = mainMovie?.durationSeconds ?? 0
        let mainStat = statsByStream[take.lead.rawValue]
        let mainDropped = max(0, (mainStat?.droppedFrames ?? 0) - (mainStat?.thermalShed ?? 0))
        let totalDropsAll = take.dropTracker.totalDrops(excludingThermalShed: false)
        let totalDropsNonThermal = take.dropTracker.totalDrops(excludingThermalShed: true)
        let totalThermalShed = streamStats.reduce(0) { $0 + $1.thermalShed }
        let totalBoundaryIgnored = streamStats.reduce(0) { $0 + $1.boundaryIgnored }

        var shedSet = Set(meta.shedStreams)
        for st in streamStats where st.thermalShed > 0 { shedSet.insert(st.stream) }
        let shedStreams = shedSet.sorted()

        var soundLevelDB: [String: Double] = [:]
        for s in audioSummaries where s.frames > 0 {
            let key = s.id == "back" ? "room" : (s.id == "front" ? "face" : s.id)
            soundLevelDB[key] = (Double(SafeJSON.finite(s.rmsDBFS, fallback: -96)) * 10.0).rounded() / 10.0
        }

        let microphonesField: String = {
            guard take.hasAudio else { return "none" }
            guard take.audioIsDual else { return "one" }
            if distinctness == .identicalHWMux { return "same" }
            return take.roomAudioFirst ? "room, face" : "face, room"
        }()
        let microphonesFrom: String = {
            switch take.audioStrategy {
            case .foa: return "all sides"
            case .ports: return "ports"
            case .stereo: return "stereo"
            case .directional: return "directional"
            case .external: return "external"
            case .auto: return "auto"
            }
        }()

        let writtenAudioTracks = mainMovie?.audioSamplesWritten.filter { $0 > 0 }.count ?? 0
        let mainKind = take.beside ? "other camera" : (take.lead == .face ? "phone front" : "phone back")

        let dropSummary: [String: Any] = [
            "total": totalDropsAll,
            "excluding_thermal_shed": totalDropsNonThermal,
            "thermal_shed": totalThermalShed,
            "boundary_ignored": totalBoundaryIgnored,
            "main_dropped": mainDropped,
        ]

        var info: [String: Any] = [
            "kind": "take",
            "seconds": SafeJSON.finite(seconds),
            "fps": SafeJSON.finite(take.leadFPS),
            "dropped": totalDropsNonThermal,
            "main_dropped": mainDropped,
            "chirps": meta.chirps.map { SafeJSON.finite($0) },
            // All timestamps in frames.csv, frames_v2.csv, *_depth.csv, and .mov are already in host clock.
            "camera_clock_shift": [0.0, 0.0],
            "raw_camera_clock_shift": [SafeJSON.finite(take.startShift), SafeJSON.finite(endShift)],
            "clock_domain": "host_mach_absolute",
            "timecode_start": take.timecodeStart,
            "cameras": camerasDict,
            "room_frames": take.movies[.room]?.writtenFrames ?? 0,
            "face_frames": take.movies[.face]?.writtenFrames ?? 0,
            "face_depth_frames": take.faceDepth?.count ?? 0,
            "room_depth_frames": take.roomDepth?.isStereoDisparity == true ? 0 : (take.roomDepth?.count ?? 0),
            "rotation_from": take.rotationSource,
            "main": mainKind,
            "microphones": microphonesField,
            "microphones_from": microphonesFrom,
            "microphone": take.microphoneDescription,
            "sound_in": "take/\(take.lead.rawValue).mov",
            "sound_level_db": soundLevelDB,
            "sound_peak": SafeJSON.finite(Double(audioPeak)),
            "sound_tracks": writtenAudioTracks,
            "audio_strategy": take.audioStrategy.rawValue,
            "audio_distinctness": distinctness.rawValue,
            "audio_clipped_samples": audioClipped,
            "drops_by_stream": dropsByStream,
            "drop_summary": dropSummary,
            "stream_stats": streamStats.compactMap { SafeJSON.dictionary(from: $0) },
            "exposure_shifts": meta.shifts.compactMap { SafeJSON.dictionary(from: $0) },
        ]

        if let room = take.roomDepth, room.isStereoDisparity {
            info["room_disparity_frames"] = room.count
        }
        if take.lead == .back {
            info["back_frames"] = mainMovie?.writtenFrames ?? 0
            info["path"] = "none"
        }

        let verdict: Verdict?
        if !take.beside {
            let v = take.judge.verdict()
            verdict = v
            info["found_again"] = meta.foundAgain.map { SafeJSON.finite($0) }
            info["exposure_follows"] = take.exposureFollows
            info["verdict"] = JudgeEngine.dictionary(from: v)
            AppLogger.info("capture", "verdict: \(v.grade.rawValue) \(v.why ?? "")")
        } else {
            verdict = nil
        }

        if !shedStreams.isEmpty {
            info["cooled"] = shedStreams
            info["thermal_shed_streams"] = shedStreams
        }

        SafeJSON.write(info, to: take.takeDir.appending(path: "info.json"))

        await take.journal?.recordAndSync(.partEnd, tHost: ClockSync.hostTimeNow(), fields: [
            "part": "take",
            "seconds": SafeJSON.finite(seconds),
            "main_frames": mainMovie?.writtenFrames ?? 0,
            "drops": totalDropsNonThermal,
            "thermal_shed": totalThermalShed,
        ])

        // Restore preview exposure/follow speed and clear take-scoped shift baselines.
        await runOnSessionQueueVoid {
            self.exposure.clearShiftBaseline()
            let (lead, eyes) = self.stateLock.withLockUnchecked { ($0.lead, $0.eyes) }
            for (role, eye) in eyes {
                eye.follow.slow = false
                if !eye.connection.isEnabled {
                    softLeaf("conn.reenable.\(role.rawValue)") { eye.connection.isEnabled = true }
                }
                if role != lead, !eye.follow.isFollowing, !self.stateLock.withLockUnchecked({ $0.aeafLocked }) {
                    self.exposure.release(eye.device)
                }
            }
            self.dressOnQueue()
            if self.pendingRouteRebuildAfterTake {
                self.pendingRouteRebuildAfterTake = false
                self.scheduleAudioRouteRebuildOnQueue(delay: 0.1)
            }
        }

        let summary = take.movies
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.value.writtenFrames) \($0.key.rawValue) (\($0.value.actualCodecName), drops=\(dropsByStream[$0.key.rawValue] ?? 0))" }
            .joined(separator: ", ")
        AppLogger.info(
            "capture",
            "take saved: \(summary), audio=\(take.audioStrategy.rawValue) (\(distinctness.rawValue)), peak=\(String(format: "%.4f", audioPeak)), shifts=\(meta.shifts.count)"
        )

        return TakeResult(
            info: info,
            seconds: seconds,
            streamStats: streamStats,
            verdict: verdict,
            audioPeakLinear: audioPeak,
            audioClippedSamples: audioClipped,
            audioDistinctness: distinctness,
            exposureShifts: meta.shifts,
            thermalShedStreams: shedStreams,
            mainStream: take.lead.rawValue,
            chirps: meta.chirps,
            fallbackNote: take.fallbackNote,
            wasDaylight: take.wasDaylight,
            lastReading: self.latestReading,
            finalizeFailed: finalizeFailed,
            writeErrors: writeErrors
        )
    }

    // MARK: - Session Build (sessionQueue)

    private func openOnQueue(
        setup: Setup,
        front: Bool,
        gear: Gear,
        orientation: UIInterfaceOrientation,
        preserveLocks: (aeaf: Bool, awb: Bool)? = nil,
        skipStereo: Bool = false,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> OpenResult {
        #if targetEnvironment(simulator)
        _ = (setup, front, gear, orientation, preserveLocks, isCancelled)
        throw CaptureError.simulatorUnsupported
        #else
        if isCancelled() { throw CancellationError() }
        let want = Rig(setup, front: front, gear: gear)
        let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let preSig = micAuthorized ? Self.currentAudioInputSignature() : (uid: nil, isExternal: false)

        if setup.sound.strategy != lastRequestedStrategy {
            if setup.sound.strategy == .foa || setup.sound.strategy == .auto {
                // User switched back to FOA or Auto: give FOA a fresh try.
                foaDisabledForSession = false
                foaDisabledRig = nil
            }
            lastRequestedStrategy = setup.sound.strategy
        }
        if foaDisabledForSession {
            let rigChanged = foaDisabledRig.map { $0 != want } ?? false
            let routeChanged = micAuthorized
                && (foaDisabledInputUID != preSig.uid || foaDisabledInputExternal != preSig.isExternal)
            if rigChanged || routeChanged {
                foaDisabledForSession = false
                foaDisabledRig = nil
            }
        }

        stateLock.withLockUnchecked { s in
            s.setup = setup
            s.front = front
            s.gear = gear
            s.orientation = orientation
        }

        let routeMatches = !micAuthorized
            || (preSig.uid == builtAudioInputUID && preSig.isExternal == builtAudioIsExternal)
        if let existing = session, existing.isRunning, let built, built.want == want, routeMatches {
            let reuseT0 = ClockSync.hostTimeNow()
            // Snapshot AVCaptureSession properties outside stateLock to avoid lock-order inversion
            // with `queue: nil` notifications and KVO callbacks.
            let existingRunning = existing.isRunning
            let existingInterrupted = existing.isInterrupted
            stateLock.withLockUnchecked {
                $0.thermalShedLevel = 0
                $0.isRunning = existingRunning
                $0.isInterrupted = existingInterrupted
            }
            if let ai = audioInput, ai.isWindNoiseRemovalSupported,
               ai.isWindNoiseRemovalEnabled != setup.sound.windNoiseRemoval {
                softLeaf("mic.windNR.open", onError: { AppLogger.warn("capture", $0) }) {
                    ai.isWindNoiseRemovalEnabled = setup.sound.windNoiseRemoval
                }
            }
            dressOnQueue()
            applyInputGain(setup.sound.inputGain)
            clockSync.setSynchronizationClock(existing.synchronizationClock)
            let leadFPS = stateLock.withLockUnchecked { $0.eyes[$0.lead]?.want.fps ?? 30 }
            clockSync.configureTimecode(source: setup.files.timecode, fps: leadFPS)
            AppLogger.info("capture", "reused running session in \(Int(((ClockSync.hostTimeNow() - reuseT0) * 1000).rounded())) ms: \(want.summary)")
            return makeOpenResult(session: existing, effectiveSetup: built.real)
        }

        if session != nil {
            teardownSessionOnQueue(clearPreview: false)
        }
        if isCancelled() { throw CancellationError() }
        let startedAt = ClockSync.hostTimeNow()
        AppLogger.info("capture", "opening: \(want.summary)")

        var didConfigureManualAudioSession = false
        let audioPrepT0 = ClockSync.hostTimeNow()
        if micAuthorized {
            let audioSession = AVAudioSession.sharedInstance()
            // Ensure `.playAndRecord` is selected before inspecting `availableInputs` (without
            // redundantly calling `setActive(true)` or knocking `AVAudioSessionModeSpatialCapture`
            // back to `.videoRecording` right before an FOA/stereo/ports session auto-configures it).
            if audioSession.category != .playAndRecord {
                AudioToolsEngine.configureAudioSession(
                    bluetooth: want.bluetooth,
                    measurement: false,
                    preferSpeaker: setup.beside,
                    activate: false
                )
            } else if want.bluetooth {
                AudioToolsEngine.configureAudioSession(
                    bluetooth: true,
                    measurement: false,
                    preferSpeaker: setup.beside,
                    activate: false
                )
            }
            // Clear any stale built-in mic pin before reading the active route so external/BT
            // mics can route under .auto/.external or when Bluetooth HQ Input is enabled.
            if want.soundStrategy == .auto || want.soundStrategy == .external || want.bluetooth {
                if audioSession.preferredInput?.portType == .builtInMic {
                    try? audioSession.setPreferredInput(nil)
                }
            }
            if foaDisabledForSession {
                let postSig = Self.currentAudioInputSignature()
                if foaDisabledInputUID != postSig.uid || foaDisabledInputExternal != postSig.isExternal {
                    foaDisabledForSession = false
                    foaDisabledRig = nil
                }
            }
        }
        let audioPrepMs = Int(((ClockSync.hostTimeNow() - audioPrepT0) * 1000).rounded())

        let initialRoute = AudioToolsEngine.currentRouteInfo(
            supportsFOA: gear.supportsFOA,
            supportsStereo: gear.supportsStereoAudio
        )
        // Reuse GearDiscovery's already-probed capabilities instead of allocating a throwaway
        // AVCaptureDeviceInput; configureAudio() still verifies support on the real input.
        let hwSupportsFOA = micAuthorized && gear.supportsFOA
        let hwSupportsStereo = micAuthorized && gear.supportsStereoAudio

        var candidates = Self.initialCameraCandidates(setup, front: front, gear: gear, skipStereo: skipStereo)
        var triedSetups: [Setup] = []
        var triedRigs: [Rig] = []
        var expandedEasier = false
        var multiCamPressureBlocked = false
        var lastFailure = "no supported camera format"

        func enqueueWithoutLiDAR(_ base: Setup) {
            guard base.lidar else { return }
            var noLidar = base
            noLidar.lidar = false
            let noLidarRig = Rig(noLidar, front: front, gear: gear)
            if !triedSetups.contains(noLidar), !triedRigs.contains(noLidarRig), !candidates.contains(noLidar) {
                candidates.insert(noLidar, at: 0)
            }
        }

        func expandEasierIfNeeded() {
            if candidates.isEmpty, !expandedEasier {
                expandedEasier = true
                candidates = gear.easier(setup.with { $0.stereoDepth = false }, front: front).filter { !triedSetups.contains($0) }
            }
        }

        while !candidates.isEmpty {
            if isCancelled() {
                AppLogger.debug("capture", "open cancelled between candidates")
                throw CancellationError()
            }
            let candidateSetup = candidates.removeFirst()
            if triedSetups.contains(candidateSetup) {
                expandEasierIfNeeded()
                continue
            }
            triedSetups.append(candidateSetup)

            let rig = Rig(candidateSetup, front: front, gear: gear)
            if triedRigs.contains(rig) {
                expandEasierIfNeeded()
                continue
            }
            triedRigs.append(rig)

            if rig.several, (!AVCaptureMultiCamSession.isMultiCamSupported || multiCamPressureBlocked) {
                lastFailure = multiCamPressureBlocked ? "multi-cam blocked by system pressure" : "multi-cam unsupported"
                if rig.lidar, rig.lidarSharedRole == nil, rig.cameras.count == 1 {
                    enqueueWithoutLiDAR(candidateSetup)
                }
                expandEasierIfNeeded()
                continue
            }

            let audioCandidates = micAuthorized
                ? resolveAudioCandidates(
                    rig: rig,
                    isExternal: initialRoute.isExternal,
                    canFOA: hwSupportsFOA && !foaDisabledForSession,
                    canStereo: hwSupportsStereo
                )
                : [.directional]

            var standaloneLiDARTouchedSession = false
            var strategies = audioCandidates.prefix(rig.stereoRole == nil ? audioCandidates.count : 1)
            var canRetryStart = triedRigs.count == 1 && rig == want
            audioLoop: while let strategy = strategies.popFirst() {
                defer { canRetryStart = false }
                func retryStartIfNeeded(_ transient: Bool) {
                    guard canRetryStart, transient, !isCancelled() else { return }
                    AppLogger.warn("capture", "retrying requested rig after transient start failure")
                    Thread.sleep(forTimeInterval: 0.15)
                    strategies.insert(strategy, at: strategies.startIndex)
                }
                if isCancelled() {
                    AppLogger.debug("capture", "open cancelled before building candidate (\(strategy.rawValue))")
                    throw CancellationError()
                }
                let sessionManagesAudio = (strategy == .foa || strategy == .stereo || strategy == .ports)
                if micAuthorized, !sessionManagesAudio, !didConfigureManualAudioSession {
                    AudioToolsEngine.configureAudioSession(
                        bluetooth: want.bluetooth && strategy != .foa,
                        measurement: false,
                        preferSpeaker: setup.beside
                    )
                    didConfigureManualAudioSession = true
                }
                let buildT0 = ClockSync.hostTimeNow()
                let buildOutcome = autoreleasepool {
                    buildSessionCandidate(
                        rig: rig,
                        gear: gear,
                        audioStrategy: strategy,
                        windNoiseRemoval: setup.sound.windNoiseRemoval,
                        micAuthorized: micAuthorized,
                        hwSupportsFOA: hwSupportsFOA,
                        hwSupportsStereo: hwSupportsStereo,
                        orientation: orientation
                    )
                }
                let buildMs = Int(((ClockSync.hostTimeNow() - buildT0) * 1000).rounded())
                guard let builtSession = buildOutcome.session else {
                    lastFailure = buildOutcome.reason
                    AppLogger.info("capture", "candidate refused (\(rig.summary), audio=\(strategy.rawValue)): \(buildOutcome.reason) cost=\(String(format: "%.2f", buildOutcome.hardwareCost))")
                    if !buildOutcome.retryOtherAudio { break }
                    continue
                }
                if isCancelled() {
                    rejectCandidateSession(builtSession, outcome: buildOutcome)
                    AppLogger.debug("capture", "open cancelled after build (\(buildMs) ms)")
                    throw CancellationError()
                }

                var effectiveCandidate = candidateSetup
                var lidarStatus = "off"
                let lidarT0 = ClockSync.hostTimeNow()
                if rig.lidar {
                    if rig.lidarSharedRole != nil {
                        lidarStatus = buildOutcome.roomDepthOut.connection(with: .depthData) != nil ? "shared" : "no_depth"
                        if lidarStatus == "no_depth" {
                            effectiveCandidate.lidar = false
                        }
                    } else {
                        lidarStatus = attachStandaloneLiDAR(to: builtSession, output: buildOutcome.roomDepthOut, gear: gear)
                        if lidarStatus == "ok" {
                            standaloneLiDARTouchedSession = true
                        } else {
                            AppLogger.warn("capture", "standalone LiDAR dropped (\(lidarStatus)) for \(rig.summary)")
                            let dirtyCommit = (lidarStatus == "commit_failed" || lidarStatus == "commit_failed_dirty")
                            if dirtyCommit {
                                standaloneLiDARTouchedSession = true
                            }
                            if dirtyCommit || rig.cameras.count == 1 {
                                // Drop back to a clean single-cam (or freshly committed) session without LiDAR.
                                rejectCandidateSession(builtSession, outcome: buildOutcome, stripGraph: !dirtyCommit)
                                enqueueWithoutLiDAR(candidateSetup)
                                lastFailure = "standalone LiDAR failed (\(lidarStatus))"
                                break
                            }
                            effectiveCandidate.lidar = false
                        }
                    }
                }
                let lidarMs = Int(((ClockSync.hostTimeNow() - lidarT0) * 1000).rounded())
                if rig.depth, buildOutcome.faceDepthOut.connection(with: .depthData) == nil {
                    AppLogger.warn("capture", "TrueDepth face depth unavailable for \(rig.summary)")
                    effectiveCandidate.depth = false
                }

                // Re-assert Apple Log / Log 2 AFTER commitConfiguration() (and LiDAR attach) while
                // the session is still STOPPED, avoiding a disruptive ~800 ms live pipeline restart
                // after startRunning() (per AVCaptureDevice.h activeColorSpace).
                let preCST0 = ClockSync.hostTimeNow()
                for eye in buildOutcome.eyes.values {
                    keepColorSpace(eye, stage: "pre-start")
                }
                let preCSMs = Int(((ClockSync.hostTimeNow() - preCST0) * 1000).rounded())

                if isCancelled() {
                    rejectCandidateSession(builtSession, outcome: buildOutcome)
                    AppLogger.debug("capture", "open cancelled before startRunning")
                    throw CancellationError()
                }

                AppLogger.debug("capture", "config done (audioPrep=\(audioPrepMs)ms build=\(buildMs)ms lidar=\(lidarMs)ms preCS=\(preCSMs)ms); calling startRunning")
                let startT0 = ClockSync.hostTimeNow()
                let startResult = startCandidateSession(
                    builtSession,
                    outcome: buildOutcome,
                    rejectSystemPressureMultiCam: rig.several
                )
                let startMs = Int(((ClockSync.hostTimeNow() - startT0) * 1000).rounded())
                guard let probeHandle = startResult.handle else {
                    lastFailure = startResult.failure ?? "startRunning failed"
                    AppLogger.warn("capture", "candidate failed to start in \(startMs) ms (\(rig.summary), audio=\(strategy.rawValue)): \(lastFailure)")
                    if startResult.systemPressureBlocked {
                        multiCamPressureBlocked = rig.stereoRole == nil
                        break
                    }
                    if !startResult.retryOtherAudio { break }
                    retryStartIfNeeded(startResult.retryStart)
                    continue
                }
                AppLogger.debug("capture", "startRunning done in \(startMs) ms (running=\(builtSession.isRunning))")
                if isCancelled() {
                    probeHandle.remove()
                    rejectCandidateSession(builtSession, outcome: buildOutcome)
                    AppLogger.debug("capture", "open cancelled right after startRunning (\(startMs) ms)")
                    throw CancellationError()
                }

                // Reflect actual activeFormat dimensions, color space, stabilization, and low-light NR.
                var extraNotes: [String] = []
                for (role, eye) in buildOutcome.eyes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                    let asked = setup[keyPath: role.keyPath]
                    let actualColour = Self.setupColour(for: eye.chosenColorSpace)
                    effectiveCandidate[keyPath: role.keyPath].width = eye.want.width
                    effectiveCandidate[keyPath: role.keyPath].height = eye.want.height
                    effectiveCandidate[keyPath: role.keyPath].colour = actualColour
                    if asked.colour == .normal, actualColour == .hlg {
                        AppLogger.warn("capture", "\(role.rawValue) requested Normal (SDR) but fell back to HLG")
                    }
                    if role != rig.lead, asked.colour != actualColour {
                        extraNotes.append("second camera in \(actualColour.name)")
                    }
                    if asked.stabilisation != 0, eye.appliedStabilization != asked.stabilisation {
                        effectiveCandidate[keyPath: role.keyPath].stabilisation = eye.appliedStabilization
                        extraNotes.append(role == rig.lead ? "without stabilization" : "second camera without stabilization")
                    }
                    if asked.lowLightNR, !eye.lowLightNREnabled {
                        effectiveCandidate[keyPath: role.keyPath].lowLightNR = false
                        extraNotes.append(role == rig.lead ? "without low-light NR" : "second camera without low-light NR")
                    }
                }

                var noteParts: [String] = []
                if effectiveCandidate != setup {
                    let loss = setup.loss(to: effectiveCandidate, front: front)
                    if !loss.isEmpty { noteParts.append(loss) }
                }
                for note in extraNotes where !noteParts.contains(note) {
                    noteParts.append(note)
                }
                if rig.lidar, !effectiveCandidate.lidar, !noteParts.joined(separator: ", ").contains("LiDAR") {
                    noteParts.append("without LiDAR")
                }
                if rig.depth, !effectiveCandidate.depth, !noteParts.joined(separator: ", ").contains("face depth") {
                    noteParts.append("without face depth")
                }
                if want.stereoRole != nil, rig.stereoRole == nil {
                    noteParts.append("without stereo disparity")
                }
                if foaDisabledForSession, micAuthorized, !initialRoute.isExternal, !want.bluetooth,
                   hwSupportsFOA, buildOutcome.audio.strategy != .foa,
                   (setup.sound.strategy == .foa || (setup.sound.strategy == .auto && setup.sound.both)) {
                    noteParts.append("without FOA (\(buildOutcome.audio.label))")
                }
                let fallbackNote = noteParts.isEmpty ? nil : noteParts.joined(separator: ", ")

                let commitOutcome = commitOpenedSession(
                    builtSession,
                    outcome: buildOutcome,
                    probeHandle: probeHandle,
                    want: want,
                    rig: rig,
                    requestedSetup: setup,
                    effectiveSetup: effectiveCandidate,
                    fallbackNote: fallbackNote,
                    lidarStatus: lidarStatus,
                    micAuthorized: micAuthorized,
                    orientation: orientation,
                    startedAt: startedAt,
                    preserveLocks: preserveLocks,
                    steppedDownForPressure: multiCamPressureBlocked && want.several,
                    isCancelled: isCancelled
                )
                switch commitOutcome {
                case .opened(let result):
                    return result
                case .rejected(let reason, let retryOtherAudio, let systemPressureBlocked, let retryStart):
                    lastFailure = reason
                    AppLogger.warn("capture", "candidate failed after start (\(rig.summary), audio=\(strategy.rawValue)): \(reason)")
                    if systemPressureBlocked {
                        multiCamPressureBlocked = rig.stereoRole == nil
                        break audioLoop
                    }
                    if !retryOtherAudio { break audioLoop }
                    retryStartIfNeeded(retryStart)
                    continue audioLoop
                }
            }

            if rig.lidar, rig.lidarSharedRole == nil, (rig.cameras.count == 1 || standaloneLiDARTouchedSession) {
                enqueueWithoutLiDAR(candidateSetup)
            }
            expandEasierIfNeeded()
        }

        if isCancelled() {
            AppLogger.debug("capture", "open cancelled before last-resort fallback")
            throw CancellationError()
        }
        // Ironclad last-resort fallback: minimal single-camera AVCaptureSession so flipping cameras
        // (e.g. front camera on iPhone 17/18 Pro) never leaves a dead/black/frozen screen.
        if let fallbackResult = openLastResortSingleCameraOnQueue(
            setup: setup,
            front: front,
            want: want,
            micAuthorized: micAuthorized,
            hwSupportsFOA: hwSupportsFOA,
            hwSupportsStereo: hwSupportsStereo,
            orientation: orientation,
            startedAt: startedAt,
            previousFailure: lastFailure,
            preserveLocks: preserveLocks,
            steppedDownForPressure: multiCamPressureBlocked && want.several,
            isCancelled: isCancelled
        ) {
            return fallbackResult
        }
        if isCancelled() {
            throw CancellationError()
        }

        AppLogger.error("capture", "no camera configuration succeeded: \(lastFailure)")
        throw CaptureError.noCameraConfiguration(lastFailure)
        #endif
    }

    private struct StartProbeState: @unchecked Sendable {
        var runtimeError: String?
        var runtimeErrorDomain: String?
        var runtimeErrorCode: Int?
        var interrupted = false
        var interruptionReason: AVCaptureSession.InterruptionReason?
        var sawSystemPressure = false

        var allowsStartRetry: Bool {
            !sawSystemPressure
                && !AVCaptureEngine.isNonRetryableRuntimeError(domain: runtimeErrorDomain, code: runtimeErrorCode)
        }
    }

    private struct StartCandidateResult {
        let handle: StartProbeHandle?
        let failure: String?
        let retryOtherAudio: Bool
        let systemPressureBlocked: Bool
        var retryStart = false
    }

    private enum CommitOutcome {
        case opened(OpenResult)
        case rejected(reason: String, retryOtherAudio: Bool, systemPressureBlocked: Bool, retryStart: Bool = false)
    }

    private struct StartProbeHandle {
        let state: OSAllocatedUnfairLock<StartProbeState>
        let tokens: [NSObjectProtocol]

        func remove() {
            let nc = NotificationCenter.default
            for token in tokens {
                nc.removeObserver(token)
            }
        }
    }

    private func stripSessionGraph(_ s: AVCaptureSession, alreadyConfiguring: Bool) {
        let outputs = s.outputs
        let inputs = s.inputs
        let hasControls = s.supportsControls && (!s.controls.isEmpty || s.controlsDelegate != nil)
        guard !outputs.isEmpty || !inputs.isEmpty || hasControls else { return }
        if !alreadyConfiguring {
            s.beginConfiguration()
        }
        if hasControls {
            for ctrl in s.controls {
                softLeaf("session.strip.rmControl", onError: { AppLogger.warn("capture", $0) }) {
                    s.removeControl(ctrl)
                }
            }
            if s.controlsDelegate != nil {
                softLeaf("session.strip.clearControlsDelegate", onError: { AppLogger.warn("capture", $0) }) {
                    s.setControlsDelegate(nil, queue: nil)
                }
            }
        }
        for out in outputs {
            softLeaf("session.strip.rmOutput", onError: { AppLogger.warn("capture", $0) }) { s.removeOutput(out) }
        }
        for input in inputs {
            softLeaf("session.strip.rmInput", onError: { AppLogger.warn("capture", $0) }) { s.removeInput(input) }
        }
        if !alreadyConfiguring {
            _ = softLeaf("session.strip.commit", onError: { AppLogger.warn("capture", $0) }) {
                s.commitConfiguration()
            }
        }
    }

    private func rejectCandidateSession(_ s: AVCaptureSession, outcome: CandidateOutcome, stripGraph: Bool = true) {
        // Always stop BEFORE clearing controls/delegates: `setControlsDelegate(nil, queue: nil)`
        // invokes `_beginConfiguration`/`_commitConfiguration` -> `_buildAndRunGraph:` internally.
        if s.isRunning {
            softLeaf("session.stopFailedStart", onError: { AppLogger.warn("capture", $0) }) { s.stopRunning() }
        }
        clearCandidateDelegates(outcome)
        if stripGraph {
            stripSessionGraph(s, alreadyConfiguring: false)
        }
    }

    /// Attaches runtime-error and interruption observers BEFORE `startRunning()`, verifying that
    /// the session actually started without a synchronous runtime error. On success, returns the
    /// live probe handle so `commitOpenedSession` can remove it only after permanent observers attach.
    private func startCandidateSession(
        _ builtSession: AVCaptureSession,
        outcome: CandidateOutcome,
        rejectSystemPressureMultiCam: Bool
    ) -> StartCandidateResult {
        let probe = OSAllocatedUnfairLock(initialState: StartProbeState())
        let nc = NotificationCenter.default
        let errTok = nc.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: builtSession,
            queue: nil
        ) { note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            probe.withLockUnchecked {
                $0.runtimeError = err?.localizedDescription ?? "unknown runtime error"
                $0.runtimeErrorDomain = err?.domain
                $0.runtimeErrorCode = err?.code
            }
        }
        let intTok = nc.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: builtSession,
            queue: nil
        ) { note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
            probe.withLockUnchecked {
                $0.interrupted = true
                $0.interruptionReason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                if $0.interruptionReason == .videoDeviceNotAvailableDueToSystemPressure { $0.sawSystemPressure = true }
            }
        }
        let intEndTok = nc.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: builtSession,
            queue: nil
        ) { _ in
            probe.withLockUnchecked {
                $0.interrupted = false
                $0.interruptionReason = nil
            }
        }
        let handle = StartProbeHandle(state: probe, tokens: [errTok, intTok, intEndTok])

        let started = softLeaf("session.startRunning", onError: { AppLogger.error("capture", $0) }) {
            builtSession.startRunning()
        }
        let snap = probe.withLockUnchecked { $0 }
        let runningNow = builtSession.isRunning
        let interruptedNow = builtSession.isInterrupted || snap.interrupted
        let pressureBlockedMulti = rejectSystemPressureMultiCam
            && interruptedNow
            && snap.interruptionReason == .videoDeviceNotAvailableDueToSystemPressure

        if !started || snap.runtimeError != nil || (!runningNow && !interruptedNow) || pressureBlockedMulti {
            handle.remove()
            rejectCandidateSession(builtSession, outcome: outcome)
            let reason: String
            var retryOtherAudio = true
            var systemPressureBlocked = false
            if !started {
                reason = "startRunning threw"
            } else if let errMsg = snap.runtimeError {
                reason = "runtime error: \(errMsg) (\(snap.runtimeErrorCode ?? 0))"
                retryOtherAudio = !Self.isNonRetryableRuntimeError(domain: snap.runtimeErrorDomain, code: snap.runtimeErrorCode)
            } else if pressureBlockedMulti {
                reason = "interrupted due to system pressure"
                retryOtherAudio = false
                systemPressureBlocked = true
            } else {
                reason = "startRunning left session stopped"
            }
            return StartCandidateResult(
                handle: nil,
                failure: reason,
                retryOtherAudio: retryOtherAudio,
                systemPressureBlocked: systemPressureBlocked,
                retryStart: (!started || !runningNow) && snap.allowsStartRetry
            )
        }
        return StartCandidateResult(handle: handle, failure: nil, retryOtherAudio: true, systemPressureBlocked: false)
    }

    private static func probeRejection(
        _ probe: StartProbeState,
        session: AVCaptureSession,
        rejectSystemPressureMultiCam: Bool
    ) -> (reason: String, retryOtherAudio: Bool, systemPressureBlocked: Bool)? {
        if let errMsg = probe.runtimeError {
            return (
                "runtime error: \(errMsg) (\(probe.runtimeErrorCode ?? 0))",
                !isNonRetryableRuntimeError(domain: probe.runtimeErrorDomain, code: probe.runtimeErrorCode),
                false
            )
        }
        let interrupted = session.isInterrupted || probe.interrupted
        if rejectSystemPressureMultiCam
            && interrupted
            && probe.interruptionReason == .videoDeviceNotAvailableDueToSystemPressure {
            return ("interrupted due to system pressure", false, true)
        }
        return nil
    }

    private func commitOpenedSession(
        _ builtSession: AVCaptureSession,
        outcome: CandidateOutcome,
        probeHandle: StartProbeHandle,
        want: Rig,
        rig: Rig,
        requestedSetup: Setup,
        effectiveSetup: Setup,
        fallbackNote: String?,
        lidarStatus: String,
        micAuthorized: Bool,
        orientation: UIInterfaceOrientation,
        startedAt: Double,
        preserveLocks: (aeaf: Bool, awb: Bool)?,
        steppedDownForPressure: Bool,
        isCancelled: @Sendable () -> Bool,
        isLastResort: Bool = false
    ) -> CommitOutcome {
        // Post-start audio route preferences (speaker for A-cam sync chirp, directional polar, gain).
        if micAuthorized, outcome.audio.hasPrimary {
            applyPostStartAudioPreferences(
                strategy: outcome.audio.strategy,
                rig: rig,
                beside: effectiveSetup.beside,
                orientation: orientation,
                inputGain: requestedSetup.sound.inputGain
            )
        }

        // Safety net: only re-assert Apple Log / Log 2 post-start if pre-start didn't stick.
        for eye in outcome.eyes.values {
            keepColorSpace(eye, stage: "post-start")
            eye.follow.setDeviceClock(eye.videoPort.clock)
        }

        let initialProbe = probeHandle.state.withLockUnchecked { $0 }
        if let rej = Self.probeRejection(initialProbe, session: builtSession, rejectSystemPressureMultiCam: rig.several) {
            let retryStart = !builtSession.isRunning && initialProbe.allowsStartRetry
            probeHandle.remove()
            rejectCandidateSession(builtSession, outcome: outcome)
            return .rejected(reason: rej.reason, retryOtherAudio: rej.retryOtherAudio, systemPressureBlocked: rej.systemPressureBlocked, retryStart: retryStart)
        }

        if let role = rig.stereoRole, !Self.stereoReady(role: role, rig: rig, outcome: outcome) {
            probeHandle.remove()
            rejectCandidateSession(builtSession, outcome: outcome)
            return .rejected(reason: "stereo disparity unavailable with requested cameras", retryOtherAudio: false, systemPressureBlocked: false)
        }

        self.session = builtSession
        self.audioInput = outcome.audioInput
        self.built = (want, effectiveSetup, steppedDownForPressure)
        self.isLastResortSession = isLastResort
        let activeSig = micAuthorized ? Self.currentAudioInputSignature() : (uid: nil, isExternal: false)
        self.builtAudioInputUID = activeSig.uid
        self.builtAudioIsExternal = activeSig.isExternal
        self.focusSlider = outcome.focusSlider
        self.isoSlider = outcome.isoSlider
        self.runtimeErrorRetryCount = 0
        self.runtimeRecovery = nil

        let hwCost = Double(builtSession.hardwareCost)
        let spCost = Double((builtSession as? AVCaptureMultiCamSession)?.systemPressureCost ?? 0)
        let nowHost = ClockSync.hostTimeNow()
        let keepAEAF = preserveLocks?.aeaf ?? false
        let keepAWB = preserveLocks?.awb ?? false
        let initialRunning = builtSession.isRunning

        stateLock.withLockUnchecked { s in
            s.effectiveSetup = effectiveSetup
            s.lead = rig.lead
            s.eyes = outcome.eyes
            s.faceDepthOut = outcome.faceDepthOut
            s.roomDepthOut = outcome.roomDepthOut
            s.micPrimary = outcome.micPrimary
            s.micSecondary = outcome.micSecondary
            s.audio = outcome.audio
            s.isRunning = initialRunning
            // An interruption still on after the observers attach is latched below; one that ended before must not stick.
            s.isInterrupted = false
            s.sessionStartedHost = nowHost
            s.fallbackNote = fallbackNote
            s.latestFaceDepth = nil
            s.latestFaceDepthHost = 0
            s.latestRoomDepth = nil
            s.latestRoomDepthHost = 0
            s.cachedColor.removeAll()
            s.cachedFormatDesc.removeAll()
            s.openGeneration &+= 1
            s.openAskedHost = startedAt
            s.thermalShedLevel = 0
            s.devicePressures.removeAll()
            s.latestPressure = PressureSnapshot(
                level: "nominal",
                factors: [],
                hardwareCost: hwCost,
                systemPressureCost: spCost,
                lensSmudged: false
            )
            s.aeafLocked = keepAEAF
            s.awbLocked = keepAWB
        }

        if outcome.eyes.count <= 1 {
            frameHub.clearSecondary()
        }

        configureAudioMeter(for: outcome.audio, side: rig.soundSide)
        attachObservers(
            session: builtSession,
            eyes: outcome.eyes,
            lead: rig.lead,
            smudgeDetection: rig.smudgeDetection
        )
        // Remove temporary pre-start observers only after permanent observers are live.
        let postProbe = probeHandle.state.withLockUnchecked { $0 }
        probeHandle.remove()

        if let rej = Self.probeRejection(postProbe, session: builtSession, rejectSystemPressureMultiCam: rig.several) {
            let retryStart = !builtSession.isRunning && postProbe.allowsStartRetry
            teardownSessionOnQueue(clearPreview: false)
            stripSessionGraph(builtSession, alreadyConfiguring: false)
            return .rejected(reason: rej.reason, retryOtherAudio: rej.retryOtherAudio, systemPressureBlocked: rej.systemPressureBlocked, retryStart: retryStart)
        }

        let finalRunning = builtSession.isRunning
        let finalInterrupted = builtSession.isInterrupted || postProbe.interrupted
        if !finalRunning && !finalInterrupted {
            teardownSessionOnQueue(clearPreview: false)
            stripSessionGraph(builtSession, alreadyConfiguring: false)
            return .rejected(reason: "session stopped after startRunning", retryOtherAudio: true, systemPressureBlocked: false, retryStart: postProbe.allowsStartRetry)
        }
        stateLock.withLockUnchecked {
            $0.isRunning = finalRunning
            $0.isInterrupted = $0.isInterrupted || finalInterrupted
        }

        clockSync.setSynchronizationClock(builtSession.synchronizationClock)
        let leadFPS = outcome.eyes[rig.lead]?.want.fps ?? 30
        clockSync.configureTimecode(source: requestedSetup.files.timecode, fps: leadFPS)

        exposure.clearShiftBaseline()
        dressOnQueue()
        if (keepAEAF || keepAWB), requestedSetup.light.lockSecondary {
            for (role, eye) in outcome.eyes where role != rig.lead {
                if keepAEAF {
                    eye.follow.setAEAFLocked(true, on: eye.device, light: requestedSetup.light, fps: eye.want.fps)
                }
                if keepAWB {
                    exposure.setAWBLocked(true, on: eye.device, light: requestedSetup.light)
                }
            }
        }
        faceMonitor.reset()

        let elapsedMs = Int((ClockSync.hostTimeNow() - startedAt) * 1000)
        AppLogger.info(
            "capture",
            "ready in \(elapsedMs) ms: \(rig.summary), running=\(finalRunning), interrupted=\(finalInterrupted), lidar=\(lidarStatus), faceDepth=\(outcome.faceDepthOut.connection(with: .depthData) != nil), hwCost=\(String(format: "%.2f", hwCost)), spCost=\(String(format: "%.2f", spCost)), audio=\(outcome.audio.strategy.rawValue)"
        )
        if let fallbackNote {
            AppLogger.warn("capture", "stepped down: \(fallbackNote)")
        }
        if finalInterrupted, session === builtSession, !isCancelled() {
            onTrouble?(.interrupted(Self.interruption(for: postProbe.interruptionReason)))
        }

        return .opened(makeOpenResult(session: builtSession, effectiveSetup: effectiveSetup))
    }

    /// Minimal guaranteed single-camera `AVCaptureSession` fallback (no room, no LiDAR, no depth,
    /// no MultiCam, no Camera Control, no locked frame duration). Tries explicit ~1080p30 SDR
    /// (handling non-16:9 front sensors) then bare session preset, with simple default audio then video-only.
    private func openLastResortSingleCameraOnQueue(
        setup: Setup,
        front: Bool,
        want: Rig,
        micAuthorized: Bool,
        hwSupportsFOA: Bool,
        hwSupportsStereo: Bool,
        orientation: UIInterfaceOrientation,
        startedAt: Double,
        previousFailure: String,
        preserveLocks: (aeaf: Bool, awb: Bool)?,
        steppedDownForPressure: Bool = false,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> OpenResult? {
        if isCancelled() { return nil }
        let leadRole: Role = setup.beside ? .room : (front ? .face : .back)
        let pos: AVCaptureDevice.Position = leadRole.isFront ? .front : .back
        let preferredTypes: [AVCaptureDevice.DeviceType] = leadRole.isFront
            ? [.builtInTrueDepthCamera, .builtInWideAngleCamera, .builtInUltraWideCamera]
            : [.builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera]

        var devices: [AVCaptureDevice] = []
        var seenIDs = Set<String>()
        for type in preferredTypes {
            if let d = AVCaptureDevice.default(type, for: .video, position: pos),
               seenIDs.insert(d.uniqueID).inserted {
                devices.append(d)
            }
        }
        if devices.isEmpty {
            let discovered = AVCaptureDevice.DiscoverySession(
                deviceTypes: preferredTypes,
                mediaType: .video,
                position: pos
            ).devices
            for d in discovered where seenIDs.insert(d.uniqueID).inserted {
                devices.append(d)
            }
        }
        guard !devices.isEmpty else {
            AppLogger.error("capture", "last-resort fallback found no \(leadRole.isFront ? "front" : "back") camera device")
            return nil
        }

        AppLogger.warn("capture", "entering last-resort single-camera fallback for \(leadRole.rawValue) after: \(previousFailure)")
        let audioModes: [Bool] = micAuthorized ? [true, false] : [false]

        for device in devices {
            for presetOnly in [false, true] {
                var triedVideoOnly = false
                for withAudio in audioModes {
                    if isCancelled() {
                        AppLogger.debug("capture", "last-resort fallback cancelled")
                        return nil
                    }
                    if !withAudio, triedVideoOnly { continue }
                    let outcome = autoreleasepool {
                        buildLastResortCandidate(
                            device: device,
                            leadRole: leadRole,
                            presetOnly: presetOnly,
                            withAudio: withAudio,
                            hwSupportsFOA: hwSupportsFOA,
                            hwSupportsStereo: hwSupportsStereo
                        )
                    }
                    if !outcome.audio.hasPrimary { triedVideoOnly = true }
                    guard let builtSession = outcome.session else {
                        AppLogger.warn("capture", "last-resort refused (\(device.deviceType.rawValue), presetOnly=\(presetOnly), audio=\(withAudio)): \(outcome.reason)")
                        continue
                    }
                    if isCancelled() {
                        rejectCandidateSession(builtSession, outcome: outcome)
                        AppLogger.debug("capture", "last-resort fallback cancelled before startRunning")
                        return nil
                    }
                    let startResult = startCandidateSession(
                        builtSession,
                        outcome: outcome,
                        rejectSystemPressureMultiCam: false
                    )
                    if isCancelled() {
                        if let h = startResult.handle {
                            h.remove()
                            rejectCandidateSession(builtSession, outcome: outcome)
                        }
                        AppLogger.debug("capture", "last-resort fallback cancelled after startRunning")
                        return nil
                    }
                    guard let probeHandle = startResult.handle, let leadEye = outcome.eyes[leadRole] else {
                        if let h = startResult.handle {
                            h.remove()
                            rejectCandidateSession(builtSession, outcome: outcome)
                        }
                        AppLogger.warn("capture", "last-resort failed to start (\(device.deviceType.rawValue), presetOnly=\(presetOnly), audio=\(withAudio)): \(startResult.failure ?? "no lead eye")")
                        continue
                    }

                    var eff = setup
                    eff.lidar = false
                    eff.depth = false
                    eff.stereoDepth = false
                    if eff.beside || !front {
                        eff.face.on = false
                    } else {
                        eff.room.on = false
                    }
                    eff[keyPath: leadRole.keyPath] = leadEye.want
                    let effRig = Rig(eff, front: front, gear: .empty)
                    let cam = leadEye.want
                    let sideLabel = leadRole.isFront ? "front" : "back"
                    let colourLabel = cam.colour == .normal ? "SDR" : cam.colour.name
                    let audioSuffix = outcome.audio.hasPrimary ? "" : ", video only"
                    let note = "Safe fallback: \(sideLabel) \(cam.width)×\(cam.height) \(Int(cam.fps.rounded()))fps \(colourLabel)\(audioSuffix)"

                    switch commitOpenedSession(
                        builtSession,
                        outcome: outcome,
                        probeHandle: probeHandle,
                        want: want,
                        rig: effRig,
                        requestedSetup: setup,
                        effectiveSetup: eff,
                        fallbackNote: note,
                        lidarStatus: "off",
                        micAuthorized: micAuthorized,
                        orientation: orientation,
                        startedAt: startedAt,
                        preserveLocks: preserveLocks,
                        steppedDownForPressure: steppedDownForPressure,
                        isCancelled: isCancelled,
                        isLastResort: true
                    ) {
                    case .opened(let result):
                        return result
                    case .rejected(let reason, _, _, _):
                        AppLogger.warn("capture", "last-resort failed after start (\(device.deviceType.rawValue), presetOnly=\(presetOnly), audio=\(withAudio)): \(reason)")
                        continue
                    }
                }
            }
        }
        return nil
    }

    private func buildLastResortCandidate(
        device: AVCaptureDevice,
        leadRole: Role,
        presetOnly: Bool,
        withAudio: Bool,
        hwSupportsFOA: Bool,
        hwSupportsStereo: Bool
    ) -> CandidateOutcome {
        let s = AVCaptureSession()
        s.automaticallyConfiguresCaptureDeviceForWideColor = false
        s.automaticallyConfiguresApplicationAudioSession = withAudio

        var outcome = CandidateOutcome(session: nil, reason: "init", hardwareCost: 0)
        s.beginConfiguration()
        var committed = false
        defer {
            if !committed {
                stripSessionGraph(s, alreadyConfiguring: true)
                _ = softLeaf("lastResort.commit.defer", onError: { AppLogger.warn("capture", $0) }) {
                    s.commitConfiguration()
                }
            }
        }

        if presetOnly {
            if device.supportsSessionPreset(.hd1920x1080), s.canSetSessionPreset(.hd1920x1080) {
                softLeaf("lastResort.preset.1080p") { s.sessionPreset = .hd1920x1080 }
            } else if device.supportsSessionPreset(.hd1280x720), s.canSetSessionPreset(.hd1280x720) {
                softLeaf("lastResort.preset.720p") { s.sessionPreset = .hd1280x720 }
            } else if device.supportsSessionPreset(.high), s.canSetSessionPreset(.high) {
                softLeaf("lastResort.preset.high") { s.sessionPreset = .high }
            } else if device.supportsSessionPreset(.medium), s.canSetSessionPreset(.medium) {
                softLeaf("lastResort.preset.medium") { s.sessionPreset = .medium }
            }
        } else if s.canSetSessionPreset(.inputPriority) {
            softLeaf("lastResort.preset.inputPriority") { s.sessionPreset = .inputPriority }
        }

        guard let input = try? AVCaptureDeviceInput(device: device), s.canAddInput(input),
              softLeaf("lastResort.addInput", onError: { AppLogger.warn("capture", $0) }, {
                  s.addInputWithNoConnections(input)
              }) else {
            outcome.reason = "cannot add input"
            return outcome
        }

        var chosenColorSpace: AVCaptureColorSpace = device.activeColorSpace
        if !presetOnly {
            guard let (fmt, cs, targetFPS) = Self.selectLastResortFormat(device: device) else {
                outcome.reason = "no supported fallback format"
                return outcome
            }
            guard (try? device.lockForConfiguration()) != nil else {
                outcome.reason = "lockForConfiguration failed"
                return outcome
            }
            let fmtApplied: Bool
            do {
                defer { device.unlockForConfiguration() }
                let ok = softLeaf("lastResort.activeFormat", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeFormat = fmt
                }
                fmtApplied = ok && device.activeFormat == fmt
                if fmtApplied {
                    if device.activeDepthDataFormat != nil {
                        softLeaf("lastResort.clearDepthFmt", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeDepthDataFormat = nil
                        }
                    }
                    if device.activeFormat.isAutoVideoFrameRateSupported {
                        softLeaf("lastResort.autoFPS", onError: { AppLogger.warn("capture", $0) }) {
                            device.isAutoVideoFrameRateEnabled = false
                        }
                    }
                    let dur = Self.clampedFrameDuration(forFPS: targetFPS, format: device.activeFormat)
                    if device.activeVideoMaxFrameDuration.isNumeric,
                       CMTimeCompare(dur, device.activeVideoMaxFrameDuration) > 0 {
                        softLeaf("lastResort.maxFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeVideoMaxFrameDuration = dur
                        }
                        softLeaf("lastResort.minFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeVideoMinFrameDuration = dur
                        }
                    } else {
                        softLeaf("lastResort.minFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeVideoMinFrameDuration = dur
                        }
                        softLeaf("lastResort.maxFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeVideoMaxFrameDuration = dur
                        }
                    }
                    if device.activeFormat.supportedColorSpaces.contains(cs) {
                        softLeaf("lastResort.colorSpace", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeColorSpace = cs
                        }
                    }
                    chosenColorSpace = device.activeColorSpace
                }
            }
            guard fmtApplied else {
                outcome.reason = "activeFormat failed"
                return outcome
            }
        }

        let pos: AVCaptureDevice.Position = leadRole.isFront ? .front : .back
        let out = AVCaptureVideoDataOutput()
        guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: pos).first
                ?? input.ports.first(where: { $0.mediaType == .video && $0.sourceDevicePosition == pos })
                ?? input.ports.first(where: { $0.mediaType == .video }),
              s.canAddOutput(out),
              softLeaf("lastResort.addOutput", onError: { AppLogger.warn("capture", $0) }, {
                  s.addOutputWithNoConnections(out)
              }) else {
            outcome.reason = "no video port/output"
            return outcome
        }

        let conn = AVCaptureConnection(inputPorts: [port], output: out)
        guard s.canAddConnection(conn),
              softLeaf("lastResort.addConn", onError: { AppLogger.warn("capture", $0) }, {
                  s.addConnection(conn)
              }) else {
            outcome.reason = "no video connection"
            return outcome
        }

        if conn.isVideoMirroringSupported {
            softLeaf("lastResort.autoMirror") { conn.automaticallyAdjustsVideoMirroring = false }
            softLeaf("lastResort.mirrorOff") { conn.isVideoMirrored = false }
        }
        if conn.isCameraIntrinsicMatrixDeliverySupported {
            softLeaf("lastResort.intrinsics") { conn.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }

        let isSDR = presetOnly || chosenColorSpace == .sRGB || chosenColorSpace == .P3_D65
        let preferredPF: [OSType] = isSDR
            ? [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, kCVPixelFormatType_32BGRA]
            : [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]
        let availablePF = out.availableVideoPixelFormatTypes
        if let pf = preferredPF.first(where: { availablePF.contains($0) }) {
            softLeaf("lastResort.videoSettings") {
                out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pf]
            }
        }
        out.alwaysDiscardsLateVideoFrames = false
        out.setSampleBufferDelegate(self, queue: leadVideoQueue)

        var audioRuntime = AudioRuntime(
            strategy: .directional,
            label: Self.audioStrategyLabel(.directional),
            supportsFOA: hwSupportsFOA,
            supportsStereo: hwSupportsStereo
        )
        if withAudio,
           let mic = AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified)
                ?? AVCaptureDevice.default(for: .audio),
           let ai = try? AVCaptureDeviceInput(device: mic),
           s.canAddInput(ai),
           softLeaf("lastResort.addAudioInput", { s.addInputWithNoConnections(ai) }) {
            if ai.isMultichannelAudioModeSupported(.none) {
                softLeaf("lastResort.mic.none") { ai.multichannelAudioMode = .none }
            }
            if let aPort = ai.ports.first(where: { $0.mediaType == .audio }),
               s.canAddOutput(outcome.micPrimary),
               softLeaf("lastResort.addAudioOut", { s.addOutputWithNoConnections(outcome.micPrimary) }) {
                let aConn = AVCaptureConnection(inputPorts: [aPort], output: outcome.micPrimary)
                if s.canAddConnection(aConn), softLeaf("lastResort.addAudioConn", { s.addConnection(aConn) }) {
                    outcome.micPrimary.setSampleBufferDelegate(self, queue: audioQueue)
                    outcome.audioInput = ai
                    audioRuntime.hasPrimary = true
                    audioRuntime.observedChannels = 1
                } else {
                    softLeaf("lastResort.rmAudioOut") { s.removeOutput(outcome.micPrimary) }
                    softLeaf("lastResort.rmAudioIn") { s.removeInput(ai) }
                }
            } else {
                softLeaf("lastResort.rmAudioIn") { s.removeInput(ai) }
            }
        }
        if !audioRuntime.hasPrimary {
            s.automaticallyConfiguresApplicationAudioSession = false
        }
        outcome.audio = audioRuntime

        committed = true
        var commitErr: String?
        let commitOK = softLeaf("lastResort.commit", onError: {
            commitErr = $0
            AppLogger.warn("capture", $0)
        }) {
            s.commitConfiguration()
        }
        guard commitOK else {
            out.setSampleBufferDelegate(nil, queue: nil)
            clearCandidateDelegates(outcome)
            outcome.reason = "commitConfiguration threw: \(commitErr ?? "exception")"
            return outcome
        }
        exposure.release(device)

        let activeFmt = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(activeFmt.formatDescription)
        let w = dims.width > 0 ? Int(dims.width) : 1920
        let h = dims.height > 0 ? Int(dims.height) : 1080
        let minDur = device.activeVideoMinFrameDuration
        let actualFPS: Double = {
            if minDur.isNumeric, minDur.seconds > 0 {
                let f = 1.0 / minDur.seconds
                if f.isFinite, f >= 1, f <= 240 { return f.rounded() }
            }
            return 30.0
        }()
        chosenColorSpace = device.activeColorSpace
        let lensName: String = {
            switch device.deviceType {
            case .builtInTrueDepthCamera: return "truedepth"
            case .builtInUltraWideCamera: return "ultra wide"
            case .builtInTelephotoCamera: return "telephoto"
            default: return "wide"
            }
        }()
        let camWant = Setup.Camera(
            lens: lensName,
            on: true,
            width: w,
            height: h,
            fps: actualFPS,
            colour: Self.setupColour(for: chosenColorSpace),
            codec: .hevc,
            megabits: 0,
            stabilisation: 0,
            straightened: false,
            lowLightNR: false,
            lockFrameDuration: false
        )
        let rp = LensCalibrationEngine.readoutProfile(
            model: LensCalibrationEngine.deviceModel,
            role: leadRole.isFront ? "truedepth" : lensName,
            width: w,
            fps: actualFPS
        )
        let eyeFollow = ExposureController(
            clockSync: clockSync,
            shiftCooldownSeconds: 2.0,
            shiftDebounceFrames: 3,
            controlQueue: sessionQueue
        )
        eyeFollow.setDeviceClock(port.clock)
        outcome.eyes[leadRole] = Eye(
            role: leadRole,
            want: camWant,
            device: device,
            input: input,
            videoPort: port,
            connection: conn,
            out: out,
            chosenColorSpace: chosenColorSpace,
            colorHint: Self.colorDescriptorSpace(for: chosenColorSpace),
            readout: ReadoutInfo(seconds: rp.seconds, axis: rp.axis, sign: rp.sign, source: rp.source),
            follow: eyeFollow,
            lowLightNREnabled: false,
            frameDurationLocked: false
        )
        outcome.hardwareCost = Double(s.hardwareCost)
        outcome.session = s
        outcome.reason = "ok"
        return outcome
    }

    private struct CandidateOutcome {
        var session: AVCaptureSession?
        var reason: String
        var hardwareCost: Double
        var retryOtherAudio: Bool = false
        var eyes: [Role: Eye] = [:]
        var faceDepthOut = AVCaptureDepthDataOutput()
        var roomDepthOut = AVCaptureDepthDataOutput()
        var micPrimary = AVCaptureAudioDataOutput()
        var micSecondary = AVCaptureAudioDataOutput()
        var audioInput: AVCaptureDeviceInput?
        var audio = AudioRuntime()
        var focusSlider: AVCaptureSlider?
        var isoSlider: AVCaptureSlider?
    }

    private static func validateMultiCamDeviceSet(_ devices: [AVCaptureDevice], gear: Gear) -> String? {
        guard devices.count > 1 else { return nil }
        var seenUniqueIDs = Set<String>()
        var seenPhysicalIDs = Set<String>()
        for device in devices {
            guard seenUniqueIDs.insert(device.uniqueID).inserted else {
                return "duplicate camera device (\(device.localizedName))"
            }
            var physical = Set<String>([device.uniqueID])
            for constituent in device.constituentDevices {
                physical.insert(constituent.uniqueID)
            }
            if !seenPhysicalIDs.isDisjoint(with: physical) {
                return "overlapping constituent camera (\(device.localizedName))"
            }
            seenPhysicalIDs.formUnion(physical)
        }
        if !gear.isSimulated, !gear.together.isEmpty || devices.contains(where: { $0.deviceType == .builtInDualWideCamera }) {
            let ids = devices.map { d in
                (d.position == .front ? "front " : "back ") + GearDiscovery.canonicalLensName(for: d.deviceType)
            }
            let idSet = Set(ids)
            if idSet.count < ids.count || !gear.together.contains(where: { idSet.isSubset(of: $0) }) {
                return "unsupported multi-cam device set (\(ids.joined(separator: " + ")))"
            }
        }
        return nil
    }

    private func buildSessionCandidate(
        rig: Rig,
        gear: Gear,
        audioStrategy: Setup.Sound.Strategy,
        windNoiseRemoval: Bool,
        micAuthorized: Bool,
        hwSupportsFOA: Bool,
        hwSupportsStereo: Bool,
        orientation: UIInterfaceOrientation
    ) -> CandidateOutcome {
        var outcome = CandidateOutcome(session: nil, reason: "init", hardwareCost: 0)

        // Pre-resolve and validate the video device set before allocating/configuring a session.
        let orderedRoles: [Role] = [rig.lead] + Role.allCases.filter { $0 != rig.lead }
        var resolvedDevices: [Role: AVCaptureDevice] = [:]
        var resolvedList: [AVCaptureDevice] = []
        for role in orderedRoles {
            guard let want = rig.cameras[role] else { continue }
            let sharesLiDAR = (rig.lidarSharedRole == role)
            guard let device = Self.resolveDevice(role: role, camera: want, useLiDAR: sharesLiDAR, useStereo: rig.stereoRole == role) else {
                outcome.reason = "no device for \(role.rawValue)"
                return outcome
            }
            resolvedDevices[role] = device
            resolvedList.append(device)
        }
        if let setError = Self.validateMultiCamDeviceSet(resolvedList, gear: gear) {
            outcome.reason = setError
            return outcome
        }

        let multi = rig.several
        let s: AVCaptureSession = multi ? AVCaptureMultiCamSession() : AVCaptureSession()
        s.automaticallyConfiguresCaptureDeviceForWideColor = false
        s.configuresApplicationAudioSessionForBluetoothHighQualityRecording = rig.bluetooth && audioStrategy != .foa
        s.automaticallyConfiguresApplicationAudioSession =
            audioStrategy == .foa || audioStrategy == .stereo || audioStrategy == .ports

        let model = LensCalibrationEngine.deviceModel

        s.beginConfiguration()
        var committed = false
        defer {
            if !committed {
                stripSessionGraph(s, alreadyConfiguring: true)
                _ = softLeaf("session.commit.\(audioStrategy.rawValue).defer", onError: { AppLogger.warn("capture", $0) }) {
                    s.commitConfiguration()
                }
            }
        }

        if !multi, s.canSetSessionPreset(.inputPriority) {
            softLeaf("session.preset.inputPriority") { s.sessionPreset = .inputPriority }
        }

        // Configure video cameras (lead first so it gets priority on shared resources).
        for role in orderedRoles {
            guard let want = rig.cameras[role], let device = resolvedDevices[role] else { continue }
            let isLead = (role == rig.lead)
            let sharesLiDAR = (rig.lidarSharedRole == role)
            let wantsDepth = (role == .face && rig.depth) || sharesLiDAR || rig.stereoRole == role

            if role == .face {
                softLeaf("centerStage.mode", onError: { AppLogger.warn("capture", $0) }) {
                    AVCaptureDevice.centerStageControlMode = .app
                }
                softLeaf("centerStage.disable", onError: { AppLogger.warn("capture", $0) }) {
                    AVCaptureDevice.isCenterStageEnabled = false
                }
            }

            guard let (format, colorSpace) = Self.selectFormat(
                device: device,
                want: want,
                multiCam: multi,
                preferDepth: wantsDepth
            ) else {
                outcome.reason = "no format for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            guard let input = try? AVCaptureDeviceInput(device: device), s.canAddInput(input) else {
                outcome.reason = "cannot add input for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            guard softLeaf("session.addInput.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }, {
                s.addInputWithNoConnections(input)
            }) else {
                outcome.reason = "addInput threw for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            let frameDur = Self.clampedFrameDuration(forFPS: want.fps, format: format)
            let setupLight = stateLock.withLockUnchecked { $0.setup.light }
            guard tuneDevice(
                device,
                format: format,
                frameDuration: frameDur,
                colorSpace: colorSpace,
                want: want,
                isLead: isLead,
                smudgeDetection: rig.smudgeDetection,
                light: setupLight
            ) else {
                if s.inputs.contains(input) {
                    softLeaf("session.rmInput.\(role.rawValue)") { s.removeInput(input) }
                }
                outcome.reason = "tuneDevice failed for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            let activeFormat = device.activeFormat
            let activeDims = CMVideoFormatDescriptionGetDimensions(activeFormat.formatDescription)
            var effectiveWant = want
            if activeDims.width > 0, activeDims.height > 0 {
                effectiveWant.width = Int(activeDims.width)
                effectiveWant.height = Int(activeDims.height)
            }

            softLeaf("input.minFrameDurOverride.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                input.videoMinFrameDurationOverride = frameDur
            }

            let pos: AVCaptureDevice.Position = role.isFront ? .front : .back
            let out = AVCaptureVideoDataOutput()
            guard let port = input.ports(for: .video, sourceDeviceType: device.deviceType, sourceDevicePosition: pos).first
                    ?? input.ports.first(where: { $0.mediaType == .video && $0.sourceDevicePosition == pos })
                    ?? input.ports.first(where: { $0.mediaType == .video }),
                  s.canAddOutput(out) else {
                outcome.reason = "no video port/output for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }
            guard softLeaf("session.addOutput.\(role.rawValue)", { s.addOutputWithNoConnections(out) }) else {
                outcome.reason = "addOutput threw for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            let conn = AVCaptureConnection(inputPorts: [port], output: out)
            guard s.canAddConnection(conn),
                  softLeaf("session.addConn.\(role.rawValue)", { s.addConnection(conn) }) else {
                outcome.reason = "no video connection for \(role.rawValue)"
                clearCandidateDelegates(outcome)
                return outcome
            }

            let connCfg = configureVideoConnection(conn, want: effectiveWant, format: activeFormat)
            configurePixelFormat(out, want: want, colorSpace: colorSpace)
            // Re-apply Apple Log / Log 2 once the 10-bit video output & connection are attached
            // (still inside beginConfiguration) if tuneDevice saw it deferred to HLG.
            if (colorSpace == .appleLog || colorSpace == .appleLog2),
               device.activeColorSpace != colorSpace,
               device.activeFormat.supportedColorSpaces.contains(colorSpace),
               (try? device.lockForConfiguration()) != nil {
                defer { device.unlockForConfiguration() }
                softLeaf("device.colorSpace.postConn.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeColorSpace = colorSpace
                }
            }
            out.alwaysDiscardsLateVideoFrames = false
            out.setSampleBufferDelegate(self, queue: isLead ? leadVideoQueue : auxVideoQueue)

            // iOS 26 locked video frame duration: ONLY on lead input!
            var lockedDur = false
            if isLead, want.lockFrameDuration, input.isLockedVideoFrameDurationSupported {
                let minLocked = device.minSupportedLockedVideoFrameDuration
                if minLocked.isValid, minLocked.isNumeric, CMTimeCompare(frameDur, minLocked) >= 0 {
                    lockedDur = softLeaf("input.activeLockedVideoFrameDuration", onError: { AppLogger.warn("capture", $0) }) {
                        input.activeLockedVideoFrameDuration = frameDur
                    }
                }
            }

            // Attach TrueDepth (face), shared LiDAR or dual-wide disparity (back/room).
            if wantsDepth {
                let depthOut = role == .face ? outcome.faceDepthOut : outcome.roomDepthOut
                if let depthPort = input.ports(for: .depthData, sourceDeviceType: device.deviceType, sourceDevicePosition: pos).first,
                   let depthFmt = Self.selectDepthFormat(for: activeFormat, isFace: role == .face, stereo: rig.stereoRole == role),
                   s.canAddOutput(depthOut) {
                    var depthFmtApplied = false
                    do {
                        try device.lockForConfiguration()
                        defer { device.unlockForConfiguration() }
                        let ok = softLeaf("device.activeDepthFormat.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeDepthDataFormat = depthFmt
                        }
                        depthFmtApplied = ok && device.activeDepthDataFormat == depthFmt
                        if depthFmtApplied, !depthFmt.videoSupportedFrameRateRanges.isEmpty {
                            let depthDur = Self.clampedFrameDuration(forFPS: min(30.0, effectiveWant.fps), format: depthFmt)
                            softLeaf("device.activeDepthMinDur.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                                device.activeDepthDataMinFrameDuration = depthDur
                            }
                        }
                    } catch {
                        AppLogger.warn("capture", "depth lockForConfiguration failed for \(role.rawValue): \(error.localizedDescription)")
                    }
                    var depthConnected = false
                    if depthFmtApplied, softLeaf("session.addDepthOut.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }, { s.addOutputWithNoConnections(depthOut) }) {
                        let dc = AVCaptureConnection(inputPorts: [depthPort], output: depthOut)
                        if s.canAddConnection(dc), softLeaf("session.addDepthConn.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }, { s.addConnection(dc) }) {
                            depthOut.isFilteringEnabled = false
                            depthOut.alwaysDiscardsLateDepthData = true
                            depthOut.setDelegate(self, callbackQueue: depthQueue)
                            depthConnected = true
                        } else {
                            softLeaf("session.rmDepthOut.\(role.rawValue)") { s.removeOutput(depthOut) }
                        }
                    }
                    if depthFmtApplied, !depthConnected, (try? device.lockForConfiguration()) != nil {
                        defer { device.unlockForConfiguration() }
                        softLeaf("device.clearDepthFormat.\(role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                            device.activeDepthDataFormat = nil
                        }
                    }
                }
            }

            let rp = LensCalibrationEngine.readoutProfile(
                model: model,
                role: role.isFront ? "truedepth" : effectiveWant.lens,
                width: effectiveWant.width,
                fps: effectiveWant.fps
            )
            let readout = ReadoutInfo(seconds: rp.seconds, axis: rp.axis, sign: rp.sign, source: rp.source)
            let eyeFollow = ExposureController(
                clockSync: clockSync,
                shiftCooldownSeconds: 2.0,
                shiftDebounceFrames: 3,
                controlQueue: sessionQueue
            )
            eyeFollow.setDeviceClock(port.clock)

            outcome.eyes[role] = Eye(
                role: role,
                want: effectiveWant,
                device: device,
                input: input,
                videoPort: port,
                connection: conn,
                out: out,
                chosenColorSpace: colorSpace,
                colorHint: Self.colorDescriptorSpace(for: colorSpace),
                readout: readout,
                follow: eyeFollow,
                lowLightNREnabled: connCfg.lowLightNR,
                appliedStabilization: connCfg.stabilization,
                frameDurationLocked: lockedDur
            )
        }

        // Configure audio input & outputs according to `audioStrategy`.
        var audioRuntime = AudioRuntime(
            strategy: audioStrategy,
            label: Self.audioStrategyLabel(audioStrategy),
            supportsFOA: hwSupportsFOA,
            supportsStereo: hwSupportsStereo
        )
        if micAuthorized,
           let mic = AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified)
                ?? AVCaptureDevice.default(for: .audio),
           let ai = try? AVCaptureDeviceInput(device: mic),
           s.canAddInput(ai),
           softLeaf("session.addAudioInput", { s.addInputWithNoConnections(ai) }) {
            outcome.audioInput = ai
            let ok = configureAudio(
                session: s,
                mic: mic,
                input: ai,
                primary: outcome.micPrimary,
                secondary: outcome.micSecondary,
                rig: rig,
                windNoiseRemoval: windNoiseRemoval,
                multi: multi,
                strategy: audioStrategy,
                runtime: &audioRuntime
            )
            if !ok {
                if ai.multichannelAudioMode != .none, ai.isMultichannelAudioModeSupported(.none) {
                    softLeaf("mic.mode.resetNone") { ai.multichannelAudioMode = .none }
                }
                if s.inputs.contains(ai) {
                    softLeaf("session.rmAudioInput") { s.removeInput(ai) }
                }
                outcome.audioInput = nil
                outcome.reason = "audio strategy \(audioStrategy.rawValue) could not connect"
                outcome.retryOtherAudio = true
                clearCandidateDelegates(outcome)
                return outcome
            }
        } else if micAuthorized, audioStrategy == .foa || audioStrategy == .ports {
            outcome.reason = "no microphone input for \(audioStrategy.rawValue)"
            outcome.retryOtherAudio = true
            clearCandidateDelegates(outcome)
            return outcome
        }
        outcome.audio = audioRuntime

        // Configure Camera Control (iOS 18+ hardware button) when supported.
        if s.supportsControls, let leadEye = outcome.eyes[rig.lead] {
            let controls = configureCameraControls(session: s, leadDevice: leadEye.device)
            outcome.focusSlider = controls.focus
            outcome.isoSlider = controls.iso
        }

        _ = orientation
        // Single-call leaf around commitConfiguration() only: AVFoundation may throw
        // NSInvalidArgumentException / NSGenericException for invalid graphs under any strategy.
        committed = true
        var commitErr: String?
        let commitOK = softLeaf("session.commit.\(audioStrategy.rawValue)", onError: {
            commitErr = $0
            AppLogger.warn("capture", $0)
        }) {
            s.commitConfiguration()
        }
        guard commitOK else {
            outcome.reason = "commitConfiguration threw for \(audioStrategy.rawValue): \(commitErr ?? "exception")"
            outcome.retryOtherAudio = micAuthorized
            rejectCandidateSession(s, outcome: outcome, stripGraph: false)
            return outcome
        }

        if rig.stereoRole != nil, outcome.roomDepthOut.connection(with: .depthData) == nil
            || (rig.depth && outcome.faceDepthOut.connection(with: .depthData) == nil) {
            outcome.reason = "missing depth connection with stereo disparity"
            rejectCandidateSession(s, outcome: outcome)
            return outcome
        }
        let cost = Double(s.hardwareCost)
        outcome.hardwareCost = cost
        guard cost <= 1.0 else {
            outcome.reason = "hardwareCost \(String(format: "%.2f", cost)) > 1.0"
            rejectCandidateSession(s, outcome: outcome)
            return outcome
        }
        if let mc = s as? AVCaptureMultiCamSession {
            let spCost = Double(mc.systemPressureCost)
            guard spCost <= 1.0 else {
                outcome.reason = "systemPressureCost \(String(format: "%.2f", spCost)) > 1.0"
                rejectCandidateSession(s, outcome: outcome)
                return outcome
            }
        }

        outcome.session = s
        outcome.reason = "ok"
        return outcome
    }

    private func attachStandaloneLiDAR(
        to session: AVCaptureSession,
        output: AVCaptureDepthDataOutput,
        gear: Gear
    ) -> String {
        guard let multi = session as? AVCaptureMultiCamSession,
              let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
            return "unavailable"
        }
        let existingVideo = multi.inputs
            .compactMap { $0 as? AVCaptureDeviceInput }
            .map(\.device)
            .filter { $0.hasMediaType(.video) }
        if let setError = Self.validateMultiCamDeviceSet(existingVideo + [device], gear: gear) {
            AppLogger.info("capture", "standalone LiDAR skipped: \(setError)")
            return "incompatible_device_set"
        }
        guard let input = try? AVCaptureDeviceInput(device: device) else {
            return "unavailable"
        }
        let fits = device.formats
            .filter { $0.isMultiCamSupported && !$0.supportedDepthDataFormats.isEmpty }
            .sorted {
                CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                    < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
            }
        guard let format = fits.first,
              Self.selectDepthFormat(for: format, isFace: false) != nil else {
            return "no_format"
        }

        let prevFormat = device.activeFormat
        let prevDepthFormat = device.activeDepthDataFormat
        var mutatedFormat = false
        var addedInput = false
        var addedOutput = false
        var tuned = false

        multi.beginConfiguration()
        if multi.canAddInput(input) {
            addedInput = softLeaf("lidar.addInput", onError: { AppLogger.warn("capture", $0) }) {
                multi.addInputWithNoConnections(input)
            }
            if addedInput {
                do {
                    try device.lockForConfiguration()
                    defer { device.unlockForConfiguration() }
                    let fmtOK = softLeaf("lidar.activeFormat", onError: { AppLogger.warn("capture", $0) }) {
                        device.activeFormat = format
                    }
                    if fmtOK, device.activeFormat == format {
                        mutatedFormat = (prevFormat != format)
                        if let depthFormat = Self.selectDepthFormat(for: device.activeFormat, isFace: false) {
                            let depthOK = softLeaf("lidar.activeDepthFormat", onError: { AppLogger.warn("capture", $0) }) {
                                device.activeDepthDataFormat = depthFormat
                            }
                            if depthOK, device.activeDepthDataFormat == depthFormat {
                                mutatedFormat = true
                                tuned = true
                                if !depthFormat.videoSupportedFrameRateRanges.isEmpty {
                                    let depthDur = Self.clampedFrameDuration(forFPS: 30, format: depthFormat)
                                    softLeaf("lidar.activeDepthMinDur", onError: { AppLogger.warn("capture", $0) }) {
                                        device.activeDepthDataMinFrameDuration = depthDur
                                    }
                                }
                            }
                        }
                        if device.activeFormat.isAutoVideoFrameRateSupported {
                            softLeaf("lidar.autoFPS", onError: { AppLogger.warn("capture", $0) }) {
                                device.isAutoVideoFrameRateEnabled = false
                            }
                        }
                        // Always keep geometric distortion correction disabled on LiDAR for raw VFX calibration.
                        if device.isGeometricDistortionCorrectionSupported {
                            softLeaf("lidar.gdcOff", onError: { AppLogger.warn("capture", $0) }) {
                                device.isGeometricDistortionCorrectionEnabled = false
                            }
                        }
                    } else {
                        AppLogger.warn("capture", "standalone LiDAR activeFormat did not apply")
                    }
                } catch {
                    AppLogger.warn("capture", "standalone LiDAR lockForConfiguration failed: \(error.localizedDescription)")
                }

                if tuned {
                    exposure.release(device)
                    let dur = Self.clampedFrameDuration(forFPS: 30, format: device.activeFormat)
                    softLeaf("lidar.minFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                        input.videoMinFrameDurationOverride = dur
                    }
                    if let port = input.ports(for: .depthData, sourceDeviceType: device.deviceType, sourceDevicePosition: .back).first,
                       multi.canAddOutput(output),
                       softLeaf("lidar.addOutput", onError: { AppLogger.warn("capture", $0) }, {
                           multi.addOutputWithNoConnections(output)
                       }) {
                        addedOutput = true
                        let conn = AVCaptureConnection(inputPorts: [port], output: output)
                        if multi.canAddConnection(conn),
                           softLeaf("lidar.addConn", onError: { AppLogger.warn("capture", $0) }, {
                               multi.addConnection(conn)
                           }) {
                            output.isFilteringEnabled = false
                            output.alwaysDiscardsLateDepthData = true
                            output.setDelegate(self, callbackQueue: depthQueue)
                        }
                    }
                }
            }
        }
        let commitOK = softLeaf("lidar.commit", onError: { AppLogger.warn("capture", $0) }) {
            multi.commitConfiguration()
        }

        let cost = multi.hardwareCost
        let spCost = multi.systemPressureCost
        if commitOK, addedInput, tuned, cost <= 1.0, spCost <= 1.0, output.connection(with: .depthData) != nil {
            return "ok"
        }
        output.setDelegate(nil, callbackQueue: nil)
        multi.beginConfiguration()
        if addedOutput, multi.outputs.contains(output) {
            softLeaf("lidar.rmOutput", onError: { AppLogger.warn("capture", $0) }) { multi.removeOutput(output) }
        }
        if addedInput, multi.inputs.contains(input) {
            softLeaf("lidar.rmInput", onError: { AppLogger.warn("capture", $0) }) { multi.removeInput(input) }
        }
        let rollbackOK = softLeaf("lidar.rollbackCommit", onError: { AppLogger.warn("capture", $0) }) {
            multi.commitConfiguration()
        }
        if mutatedFormat, (try? device.lockForConfiguration()) != nil {
            defer { device.unlockForConfiguration() }
            if device.activeFormat != prevFormat {
                softLeaf("lidar.restoreFormat", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeFormat = prevFormat
                }
            }
            if let prevDepthFormat {
                if device.activeFormat.supportedDepthDataFormats.contains(prevDepthFormat),
                   device.activeDepthDataFormat != prevDepthFormat {
                    softLeaf("lidar.restoreDepthFormat", onError: { AppLogger.warn("capture", $0) }) {
                        device.activeDepthDataFormat = prevDepthFormat
                    }
                }
            } else if device.activeDepthDataFormat != nil {
                softLeaf("lidar.clearDepthFormat", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeDepthDataFormat = nil
                }
            }
        }
        if !rollbackOK { return "commit_failed_dirty" }
        if !commitOK { return "commit_failed" }
        if !addedInput { return "busy" }
        if !tuned { return "tune_failed" }
        return "over_budget(hw=\(String(format: "%.2f", cost)),sp=\(String(format: "%.2f", spCost)))"
    }

    private func tuneDevice(
        _ device: AVCaptureDevice,
        format: AVCaptureDevice.Format,
        frameDuration: CMTime,
        colorSpace: AVCaptureColorSpace,
        want: Setup.Camera,
        isLead: Bool,
        smudgeDetection: Bool,
        light: Setup.Light
    ) -> Bool {
        do {
            try device.lockForConfiguration()
        } catch {
            AppLogger.warn("capture", "lockForConfiguration failed on \(device.localizedName): \(error.localizedDescription)")
            return false
        }
        do {
            defer { device.unlockForConfiguration() }

            let fmtOK = softLeaf("device.activeFormat", onError: { AppLogger.warn("capture", $0) }) {
                device.activeFormat = format
            }
            guard fmtOK, device.activeFormat == format else {
                AppLogger.warn("capture", "activeFormat did not apply on \(device.localizedName)")
                return false
            }
            if device.deviceType == .builtInDualWideCamera, !Self.setStereoZoomLocked(device) { return false }
            if device.activeFormat.isAutoVideoFrameRateSupported {
                softLeaf("device.autoVideoFrameRate", onError: { AppLogger.warn("capture", $0) }) {
                    device.isAutoVideoFrameRateEnabled = false
                }
            }
            // Order min/max updates so min <= max always holds.
            let minOK: Bool
            let maxOK: Bool
            if device.activeVideoMaxFrameDuration.isNumeric,
               CMTimeCompare(frameDuration, device.activeVideoMaxFrameDuration) > 0 {
                maxOK = softLeaf("device.maxFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeVideoMaxFrameDuration = frameDuration
                }
                minOK = softLeaf("device.minFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeVideoMinFrameDuration = frameDuration
                }
            } else {
                minOK = softLeaf("device.minFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeVideoMinFrameDuration = frameDuration
                }
                maxOK = softLeaf("device.maxFrameDur", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeVideoMaxFrameDuration = frameDuration
                }
            }
            guard minOK, maxOK else {
                AppLogger.warn("capture", "frame duration failed to apply on \(device.localizedName)")
                return false
            }

            // Disable auto/video HDR BEFORE setting activeColorSpace so it cannot pull a shared
            // x422 (log/log2/hlg) format back to HLG_BT2020.
            if device.activeFormat.isVideoHDRSupported {
                softLeaf("device.autoHDR", onError: { AppLogger.warn("capture", $0) }) {
                    device.automaticallyAdjustsVideoHDREnabled = false
                }
                softLeaf("device.hdrOff", onError: { AppLogger.warn("capture", $0) }) {
                    device.isVideoHDREnabled = false
                }
            }
            let supportedSpaces = device.activeFormat.supportedColorSpaces
            if supportedSpaces.isEmpty {
                guard colorSpace == .sRGB || colorSpace == .P3_D65 else {
                    AppLogger.warn("capture", "activeFormat on \(device.localizedName) reports empty supportedColorSpaces for \(colorSpace.rawValue)")
                    return false
                }
            } else {
                guard supportedSpaces.contains(colorSpace) else {
                    AppLogger.warn("capture", "activeFormat on \(device.localizedName) does not support colorSpace \(colorSpace.rawValue)")
                    return false
                }
                let csOK = softLeaf("device.colorSpace", onError: { AppLogger.warn("capture", $0) }) {
                    device.activeColorSpace = colorSpace
                }
                guard csOK else {
                    return false
                }
                if device.activeColorSpace != colorSpace {
                    AppLogger.debug("capture", "activeColorSpace \(colorSpace.rawValue) deferred to \(device.activeColorSpace.rawValue) on \(device.localizedName) (will re-assert pre-start)")
                }
            }
            if device.isGeometricDistortionCorrectionSupported {
                softLeaf("device.gdc", onError: { AppLogger.warn("capture", $0) }) {
                    device.isGeometricDistortionCorrectionEnabled = want.straightened
                }
            }
            if device.isLowLightBoostSupported {
                softLeaf("device.lowLightBoostOff", onError: { AppLogger.warn("capture", $0) }) {
                    device.automaticallyEnablesLowLightBoostWhenAvailable = false
                }
            }
            if isLead, device.activeFormat.isCameraLensSmudgeDetectionSupported {
                let interval = CMTime(seconds: 30, preferredTimescale: 1)
                softLeaf("device.smudgeDetection", onError: { AppLogger.warn("capture", $0) }) {
                    device.setCameraLensSmudgeDetectionEnabled(smudgeDetection, detectionInterval: interval)
                }
            }
            if isLead, device.position == .front {
                setMaxExposureLocked(device, seconds: light.seconds(want.fps))
                if light.way != .hand, !device.isFaceDrivenAutoExposureEnabled {
                    softLeaf("device.autoFaceAE") { device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false }
                    softLeaf("device.faceAE") { device.isFaceDrivenAutoExposureEnabled = true }
                }
                if light.focus == .auto, device.isFocusModeSupported(.continuousAutoFocus), !device.isFaceDrivenAutoFocusEnabled {
                    softLeaf("device.autoFaceAF") { device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false }
                    softLeaf("device.faceAF") { device.isFaceDrivenAutoFocusEnabled = true }
                }
            }
        }
        exposure.release(device)
        return true
    }

    private func setMaxExposureLocked(_ device: AVCaptureDevice, seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        let clamped = ExposureController.clampDuration(
            CMTime(seconds: seconds, preferredTimescale: 1_000_000),
            to: device.activeFormat
        )
        if !device.activeMaxExposureDuration.isNumeric
            || abs(device.activeMaxExposureDuration.seconds - clamped.seconds) >= 1e-5 {
            softLeaf("device.activeMaxExposureDuration") {
                device.activeMaxExposureDuration = clamped
            }
        }
    }

    private func keepColorSpace(_ eye: Eye, stage: String = "reapply") {
        let desired = eye.chosenColorSpace
        guard desired == .appleLog || desired == .appleLog2 else { return }
        let d = eye.device
        guard d.activeFormat.supportedColorSpaces.contains(desired),
              d.activeColorSpace != desired,
              (try? d.lockForConfiguration()) != nil else { return }
        let t0 = ClockSync.hostTimeNow()
        let ok: Bool
        let actual: AVCaptureColorSpace
        do {
            defer { d.unlockForConfiguration() }
            ok = softLeaf("device.keepColorSpace.\(eye.role.rawValue)", onError: { AppLogger.warn("capture", $0) }) {
                d.activeColorSpace = desired
            }
            actual = d.activeColorSpace
        }
        let ms = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
        if ok, actual == desired {
            AppLogger.info("capture", "re-applied \(desired.rawValue) color space (\(stage)) on \(d.localizedName) in \(ms) ms")
        } else if ok {
            AppLogger.warn("capture", "color space \(desired.rawValue) (\(stage)) stayed \(actual.rawValue) on \(d.localizedName) (\(ms) ms)")
        }
    }

    private func configureVideoConnection(
        _ conn: AVCaptureConnection,
        want: Setup.Camera,
        format: AVCaptureDevice.Format
    ) -> (lowLightNR: Bool, stabilization: Int) {
        var appliedStab = 0
        if conn.isVideoStabilizationSupported {
            let requested = AVCaptureVideoStabilizationMode(rawValue: want.stabilisation) ?? .off
            let mode = (requested == .off || format.isVideoStabilizationModeSupported(requested)) ? requested : .off
            if softLeaf("conn.stabilization", onError: { AppLogger.warn("capture", $0) }, {
                conn.preferredVideoStabilizationMode = mode
            }) {
                appliedStab = mode.rawValue
            }
        }
        if conn.isCameraIntrinsicMatrixDeliverySupported {
            softLeaf("conn.intrinsics") { conn.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        if conn.isVideoMirroringSupported {
            softLeaf("conn.autoMirror") { conn.automaticallyAdjustsVideoMirroring = false }
            softLeaf("conn.mirrorOff") { conn.isVideoMirrored = false }
        }
        var llnrActive = false
        if #available(iOS 27.0, *), ShippedAPI.lowLightNoiseReduction {
            // MUST set automaticallyEnablesLowLightVideoNoiseReduction = false BEFORE setting isLowLightVideoNoiseReductionEnabled.
            let cleared = softLeaf("conn.autoLowLightNR", onError: { AppLogger.warn("capture", $0) }) {
                conn.automaticallyEnablesLowLightVideoNoiseReduction = false
            }
            if cleared, conn.isLowLightVideoNoiseReductionSupported {
                let applied = softLeaf("conn.lowLightNR", onError: { AppLogger.warn("capture", $0) }) {
                    conn.isLowLightVideoNoiseReductionEnabled = want.lowLightNR
                }
                llnrActive = applied && want.lowLightNR
            }
        }
        return (lowLightNR: llnrActive, stabilization: appliedStab)
    }

    private func configurePixelFormat(
        _ out: AVCaptureVideoDataOutput,
        want: Setup.Camera,
        colorSpace: AVCaptureColorSpace
    ) {
        let p420_10 = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        let p422_10 = kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
        let p420_8 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let isSDR = (colorSpace == .sRGB || colorSpace == .P3_D65)
        let preferred: [OSType]
        if isSDR {
            preferred = [p420_8]
        } else if want.codec == .hevc {
            preferred = [p420_10, p422_10]
        } else {
            preferred = [p422_10, p420_10]
        }
        let available = out.availableVideoPixelFormatTypes
        if let chosen = preferred.first(where: { available.contains($0) }) {
            softLeaf("output.videoSettings") {
                out.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: chosen]
            }
        }
    }

    // MARK: - Audio Configuration

    private func resolveAudioCandidates(
        rig: Rig,
        isExternal: Bool,
        canFOA: Bool,
        canStereo: Bool
    ) -> [Setup.Sound.Strategy] {
        let multi = rig.several
        var list: [Setup.Sound.Strategy] = []
        func add(_ s: Setup.Sound.Strategy) {
            if !list.contains(s) { list.append(s) }
        }

        switch rig.soundStrategy {
        case .auto:
            if isExternal {
                add(.external)
                add(.directional)
            } else if rig.soundBoth {
                // Keep BT HQ recording available when enabled by not auto-selecting FOA.
                if canFOA, !rig.bluetooth { add(.foa) }
                if multi { add(.ports) }
                if canStereo { add(.stereo) }
                add(.directional)
            } else {
                add(.directional)
            }
        case .foa:
            if !isExternal, canFOA { add(.foa) }
            if !isExternal, multi, rig.soundBoth { add(.ports) }
            if !isExternal, canStereo { add(.stereo) }
            if isExternal { add(.external) }
            add(.directional)
        case .ports:
            if !isExternal, multi { add(.ports) }
            if !isExternal, canFOA, rig.soundBoth, !rig.bluetooth { add(.foa) }
            if isExternal { add(.external) }
            add(.directional)
        case .stereo:
            if !isExternal, canStereo { add(.stereo) }
            if isExternal { add(.external) }
            add(.directional)
        case .directional:
            add(.directional)
        case .external:
            add(.external)
            add(.directional)
        }
        return list
    }

    private func configureAudio(
        session: AVCaptureSession,
        mic: AVCaptureDevice,
        input: AVCaptureDeviceInput,
        primary: AVCaptureAudioDataOutput,
        secondary: AVCaptureAudioDataOutput,
        rig: Rig,
        windNoiseRemoval: Bool,
        multi: Bool,
        strategy: Setup.Sound.Strategy,
        runtime: inout AudioRuntime
    ) -> Bool {
        func port(_ pos: AVCaptureDevice.Position) -> AVCaptureInput.Port? {
            input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: pos).first
        }
        let anyPort = input.ports.first { $0.mediaType == .audio }

        func connect(_ out: AVCaptureAudioDataOutput, candidates: [(AVCaptureInput.Port?, AVCaptureDevice.Position)]) -> AVCaptureDevice.Position? {
            guard session.canAddOutput(out),
                  softLeaf("audio.addOutput", { session.addOutputWithNoConnections(out) }) else {
                return nil
            }
            for (maybePort, pos) in candidates {
                guard let p = maybePort else { continue }
                let conn = AVCaptureConnection(inputPorts: [p], output: out)
                if session.canAddConnection(conn), softLeaf("audio.addConn", { session.addConnection(conn) }) {
                    out.setSampleBufferDelegate(self, queue: audioQueue)
                    return pos
                }
            }
            softLeaf("audio.rmOutput") { session.removeOutput(out) }
            return nil
        }

        if input.isWindNoiseRemovalSupported {
            softLeaf("mic.windNR", onError: { AppLogger.warn("capture", $0) }) {
                input.isWindNoiseRemovalEnabled = windNoiseRemoval
            }
        }

        switch strategy {
        case .foa:
            guard input.isMultichannelAudioModeSupported(.firstOrderAmbisonics) else { return false }
            guard softLeaf("mic.mode.foa", onError: { AppLogger.warn("capture", $0) }, {
                input.multichannelAudioMode = .firstOrderAmbisonics
            }) else { return false }
            let rollbackFOA = {
                if input.isMultichannelAudioModeSupported(.none) {
                    softLeaf("mic.mode.foaRollback") { input.multichannelAudioMode = .none }
                }
                if session.inputs.contains(input) {
                    softLeaf("session.rmAudioInput.foa") { session.removeInput(input) }
                }
            }
            guard softLeaf("mic.foa.layoutTag", onError: { AppLogger.warn("capture", $0) }, {
                primary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_HOA_ACN_SN3D | 4
            }) else {
                rollbackFOA()
                return false
            }
            if #available(iOS 26.4, *), ShippedAPI.audioZoom, input.isAudioZoomSupported {
                softLeaf("mic.audioZoomOff", onError: { AppLogger.warn("capture", $0) }) {
                    input.isAudioZoomEnabled = false
                }
            }
            // FOA allows ONLY ONE sourceDevicePosition. Prefer `.back` when a back camera runs.
            let hasBackCam = rig.cameras[.back] != nil || rig.cameras[.room] != nil
            let anyPos: AVCaptureDevice.Position = {
                if let p = anyPort?.sourceDevicePosition, p == .front || p == .back {
                    return p
                }
                return hasBackCam ? .back : .front
            }()
            let candidates: [(AVCaptureInput.Port?, AVCaptureDevice.Position)] = hasBackCam
                ? [(port(.back), .back), (port(.front), .front), (anyPort, anyPos)]
                : [(port(.front), .front), (port(.back), .back), (anyPort, anyPos)]
            guard let connectedPos = connect(primary, candidates: candidates) else {
                rollbackFOA()
                return false
            }
            runtime.hasPrimary = true
            runtime.hasSecondary = false
            runtime.foaSourceFacingFront = (connectedPos == .front)
            runtime.observedChannels = 4
            return true

        case .ports:
            guard multi else { return false }
            if input.isMultichannelAudioModeSupported(.none) {
                softLeaf("mic.mode.none") { input.multichannelAudioMode = .none }
            }
            softLeaf("mic.primary.layoutUnknown") { primary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown }
            softLeaf("mic.secondary.layoutUnknown") { secondary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown }
            guard let backPort = port(.back),
                  let frontPort = port(.front),
                  backPort !== frontPort else {
                return false
            }
            let backPos = connect(primary, candidates: [(backPort, .back)])
            let frontPos = connect(secondary, candidates: [(frontPort, .front)])
            guard backPos != nil, frontPos != nil else {
                if backPos != nil {
                    primary.setSampleBufferDelegate(nil, queue: nil)
                    softLeaf("audio.rmPrimary.ports") { session.removeOutput(primary) }
                }
                if frontPos != nil {
                    secondary.setSampleBufferDelegate(nil, queue: nil)
                    softLeaf("audio.rmSecondary.ports") { session.removeOutput(secondary) }
                }
                return false
            }
            runtime.hasPrimary = true
            runtime.hasSecondary = true
            runtime.observedChannels = 1
            return true

        case .stereo:
            guard input.isMultichannelAudioModeSupported(.stereo) else { return false }
            guard softLeaf("mic.mode.stereo", onError: { AppLogger.warn("capture", $0) }, {
                input.multichannelAudioMode = .stereo
            }) else { return false }
            softLeaf("mic.stereo.layoutUnknown") { primary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown }
            if #available(iOS 26.4, *), ShippedAPI.audioZoom, input.isAudioZoomSupported {
                softLeaf("mic.audioZoomOff") { input.isAudioZoomEnabled = false }
            }
            let preferFront = rig.soundSide == .me
            let candidates: [(AVCaptureInput.Port?, AVCaptureDevice.Position)] = preferFront
                ? [(port(.front), .front), (anyPort, .unspecified), (port(.back), .back)]
                : [(port(.back), .back), (anyPort, .unspecified), (port(.front), .front)]
            guard connect(primary, candidates: candidates) != nil else { return false }
            runtime.hasPrimary = true
            runtime.hasSecondary = false
            runtime.observedChannels = 2
            return true

        case .directional, .auto:
            if input.isMultichannelAudioModeSupported(.none) {
                softLeaf("mic.mode.none") { input.multichannelAudioMode = .none }
            }
            softLeaf("mic.dir.layoutUnknown") { primary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown }
            let candidates: [(AVCaptureInput.Port?, AVCaptureDevice.Position)]
            switch rig.soundSide {
            case .around, .bottom:
                candidates = [(anyPort, .unspecified), (port(.front), .front), (port(.back), .back)]
            case .me:
                candidates = multi
                    ? [(port(.front), .front), (anyPort, .unspecified)]
                    : [(anyPort, .unspecified), (port(.front), .front)]
            case .room:
                candidates = multi
                    ? [(port(.back), .back), (anyPort, .unspecified)]
                    : [(anyPort, .unspecified), (port(.back), .back)]
            }
            let pos = connect(primary, candidates: candidates)
            runtime.strategy = .directional
            runtime.label = Self.audioStrategyLabel(.directional)
            runtime.hasPrimary = (pos != nil)
            runtime.hasSecondary = false
            runtime.observedChannels = (rig.soundPolar == .stereo) ? 2 : 1
            return pos != nil

        case .external:
            if input.isMultichannelAudioModeSupported(.none) {
                softLeaf("mic.mode.none") { input.multichannelAudioMode = .none }
            }
            softLeaf("mic.ext.layoutUnknown") { primary.spatialAudioChannelLayoutTag = kAudioChannelLayoutTag_Unknown }
            let pos = connect(primary, candidates: [(anyPort, .unspecified), (port(.front), .front), (port(.back), .back)])
            runtime.hasPrimary = (pos != nil)
            runtime.hasSecondary = false
            runtime.observedChannels = max(1, AVAudioSession.sharedInstance().inputNumberOfChannels)
            return pos != nil
        }
    }

    private func applyPostStartAudioPreferences(
        strategy: Setup.Sound.Strategy,
        rig: Rig,
        beside: Bool,
        orientation: UIInterfaceOrientation,
        inputGain: Double,
        isReapply: Bool = false
    ) {
        let audioSession = AVAudioSession.sharedInstance()
        let outputs = audioSession.currentRoute.outputs
        if beside, !outputs.isEmpty, outputs.allSatisfy({ $0.portType == .builtInReceiver }) {
            try? audioSession.overrideOutputAudioPort(.speaker)
        }
        let currentIsExternal = audioSession.currentRoute.inputs.contains { $0.portType != .builtInMic }
        let preferredIsExternal = audioSession.preferredInput.map { $0.portType != .builtInMic } ?? false
        if strategy == .external {
            // Preserve the user's current/preferred external mic (e.g. chosen via AVInputPickerInteraction).
            if !currentIsExternal, !preferredIsExternal,
               let ext = audioSession.availableInputs?.first(where: { $0.portType != .builtInMic }) {
                try? audioSession.setPreferredInput(ext)
            }
        } else if strategy == .directional || strategy == .foa || strategy == .stereo {
            if let builtIn = audioSession.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                let explicitBuiltIn = rig.soundStrategy == .directional
                    || rig.soundStrategy == .foa
                    || rig.soundStrategy == .stereo
                    || rig.soundStrategy == .ports
                var pinnedBuiltIn = false
                // Only pin builtInMic for explicit built-in strategies overriding an external input/preference;
                // never pin under .auto, while BT HQ is enabled, or on reapply (which would revert picker choices).
                if explicitBuiltIn, !rig.bluetooth, !isReapply, (currentIsExternal || preferredIsExternal) {
                    try? audioSession.setPreferredInput(builtIn)
                    pinnedBuiltIn = true
                }
                if strategy == .directional, (!currentIsExternal || pinnedBuiltIn) {
                    let desiredOrientation: AVAudioSession.Orientation? = {
                        switch rig.soundSide {
                        case .me: return .front
                        case .room: return .back
                        case .bottom: return .bottom
                        case .around: return nil
                        }
                    }()
                    if let ds = desiredOrientation.flatMap({ ori in builtIn.dataSources?.first { $0.orientation == ori } })
                        ?? builtIn.selectedDataSource {
                        let pattern = Self.avPolarPattern(rig.soundPolar)
                        if ds.supportedPolarPatterns?.contains(pattern) == true {
                            try? ds.setPreferredPolarPattern(pattern)
                        }
                        try? builtIn.setPreferredDataSource(ds)
                        if pattern == .stereo {
                            let desired = Self.stereoOrientation(forBackRotation: resolvedBackRotation(fallback: orientation))
                            try? audioSession.setPreferredInputOrientation(desired)
                            stateLock.withLockUnchecked { $0.lastStereoOrientation = desired }
                        }
                    }
                }
            }
        }
        applyInputGain(inputGain)
    }

    private func resolvedBackRotation(fallback orientation: UIInterfaceOrientation) -> Int {
        if let g = sensors?.gravity, let rot = TurnMath.backRotation(gravity: g) {
            return rot
        }
        return TurnMath.backRotation(interfaceOrientation: orientation)
    }

    private func applyStereoInputOrientationOnQueue(backRotation: Int, force: Bool = false) {
        guard session != nil else { return }
        let (strategy, polar, prev) = stateLock.withLockUnchecked {
            ($0.audio.strategy, $0.setup.sound.polar, $0.lastStereoOrientation)
        }
        guard strategy == .directional, polar == .stereo else { return }
        let desired = Self.stereoOrientation(forBackRotation: backRotation)
        guard force || prev != desired else { return }
        try? AVAudioSession.sharedInstance().setPreferredInputOrientation(desired)
        stateLock.withLockUnchecked { $0.lastStereoOrientation = desired }
    }

    private func applyInputGain(_ gain: Double) {
        guard gain.isFinite, gain >= 0, gain <= 1 else { return }
        let s = AVAudioSession.sharedInstance()
        guard s.isInputGainSettable else { return }
        try? s.setInputGain(Float(gain))
    }

    private func configureAudioMeter(for audio: AudioRuntime, side: Setup.Sound.Side) {
        let sessionSR = AVAudioSession.sharedInstance().sampleRate
        let sr: Double = (audio.observedSampleRate.isFinite && audio.observedSampleRate > 0)
            ? audio.observedSampleRate
            : ((sessionSR.isFinite && sessionSR > 0) ? sessionSR : 48_000)
        switch audio.strategy {
        case .foa, .ports:
            audioMeter.configure(
                channels: [
                    .init(id: "front", label: "F", role: "Talent (Front)"),
                    .init(id: "back", label: "B", role: "Room (Back)"),
                ],
                sampleRate: sr,
                bitDepth: 24,
                strategy: audio.label
            )
            stateLock.withLockUnchecked { $0.audio.configuredMeterChannels = 2 }
        case .stereo:
            audioMeter.configure(
                channels: [
                    .init(id: "L", label: "L", role: "Left"),
                    .init(id: "R", label: "R", role: "Right"),
                ],
                sampleRate: sr,
                bitDepth: 24,
                strategy: audio.label
            )
            stateLock.withLockUnchecked { $0.audio.configuredMeterChannels = 2 }
        case .directional, .auto:
            if audio.observedChannels == 2 {
                audioMeter.configure(
                    channels: [
                        .init(id: "L", label: "L", role: "Left"),
                        .init(id: "R", label: "R", role: "Right"),
                    ],
                    sampleRate: sr,
                    bitDepth: 24,
                    strategy: audio.label
                )
                stateLock.withLockUnchecked { $0.audio.configuredMeterChannels = 2 }
            } else {
                let isRoom = side == .room
                audioMeter.configure(
                    channels: [
                        .init(
                            id: isRoom ? "back" : "front",
                            label: isRoom ? "B" : "F",
                            role: isRoom ? "Room (Back)" : "Talent (Front)"
                        ),
                    ],
                    sampleRate: sr,
                    bitDepth: 24,
                    strategy: audio.label
                )
                stateLock.withLockUnchecked { $0.audio.configuredMeterChannels = 1 }
            }
        case .external:
            let n = max(1, min(16, audio.observedChannels))
            audioMeter.configure(
                channels: (0..<n).map {
                    .init(id: "ch\($0 + 1)", label: "\($0 + 1)", role: "External \($0 + 1)")
                },
                sampleRate: sr,
                bitDepth: 24,
                strategy: audio.label
            )
            stateLock.withLockUnchecked { $0.audio.configuredMeterChannels = n }
        }
    }

    // MARK: - Camera Control

    private func configureCameraControls(
        session: AVCaptureSession,
        leadDevice: AVCaptureDevice
    ) -> (focus: AVCaptureSlider?, iso: AVCaptureSlider?) {
        guard session.supportsControls else { return (nil, nil) }
        softLeaf("controls.setDelegate", onError: { AppLogger.warn("capture", $0) }) {
            session.setControlsDelegate(self, queue: controlsQueue)
        }

        if leadDevice.minExposureTargetBias < leadDevice.maxExposureTargetBias,
           session.controls.count < session.maxControlsCount {
            var evSlider: AVCaptureSystemExposureBiasSlider?
            softLeaf("controls.ev.init", onError: { AppLogger.warn("capture", $0) }) {
                evSlider = AVCaptureSystemExposureBiasSlider(device: leadDevice) { [weak self, weak session] bias in
                    guard let self else { return }
                    self.sessionQueue.async { [weak self, weak session] in
                        guard let self, let session, self.session === session else { return }
                        self.handleCameraControlEVBias(Double(bias))
                    }
                }
            }
            if let evSlider, session.canAddControl(evSlider) {
                softLeaf("controls.ev.add", onError: { AppLogger.warn("capture", $0) }) {
                    session.addControl(evSlider)
                }
            }
        }

        var addedFocus: AVCaptureSlider?
        if leadDevice.isLockingFocusWithCustomLensPositionSupported,
           session.controls.count < session.maxControlsCount {
            let slider = AVCaptureSlider("Focus", symbolName: "scope", in: 0.0...1.0, step: 0.01)
            // Seed initial value before `setActionQueue`; once set, `setValue:` asserts `controlsQueue`.
            slider.value = min(1.0, max(0.0, leadDevice.lensPosition.isFinite ? leadDevice.lensPosition : 0.6))
            slider.setActionQueue(controlsQueue) { [weak self, weak session] value in
                guard let self else { return }
                self.sessionQueue.async { [weak self, weak session] in
                    guard let self, let session, self.session === session else { return }
                    self.handleCameraControlFocus(value)
                }
            }
            if session.canAddControl(slider),
               softLeaf("controls.focus.add", onError: { AppLogger.warn("capture", $0) }, { session.addControl(slider) }) {
                addedFocus = slider
            }
        }

        var addedISO: AVCaptureSlider?
        let minISO = leadDevice.activeFormat.minISO
        let maxISO = leadDevice.activeFormat.maxISO
        if leadDevice.isExposureModeSupported(.custom),
           minISO.isFinite, maxISO.isFinite, maxISO > minISO,
           session.controls.count < session.maxControlsCount {
            let slider = AVCaptureSlider("ISO", symbolName: "sun.max", in: minISO...maxISO)
            // Seed initial value before `setActionQueue`; once set, `setValue:` asserts `controlsQueue`.
            slider.value = min(maxISO, max(minISO, leadDevice.iso.isFinite ? leadDevice.iso : minISO))
            slider.setActionQueue(controlsQueue) { [weak self, weak session] value in
                guard let self else { return }
                self.sessionQueue.async { [weak self, weak session] in
                    guard let self, let session, self.session === session else { return }
                    self.handleCameraControlISO(value)
                }
            }
            if session.canAddControl(slider),
               softLeaf("controls.iso.add", onError: { AppLogger.warn("capture", $0) }, { session.addControl(slider) }) {
                addedISO = slider
            }
        }

        return (addedFocus, addedISO)
    }

    private func handleCameraControlEVBias(_ ev: Double) {
        guard ev.isFinite else { return }
        let leadRole = stateLock.withLockUnchecked { s -> String in
            s.setup.light.evBias = ev
            return s.lead.rawValue
        }
        exposure.clearShiftBaseline(camera: leadRole)
        onEVBiasChanged?(ev)
    }

    private func handleCameraControlFocus(_ value: Float) {
        guard let eye = stateLock.withLockUnchecked({ $0.eyes[$0.lead] }),
              eye.device.isLockingFocusWithCustomLensPositionSupported,
              (try? eye.device.lockForConfiguration()) != nil else { return }
        let clamped = min(Float(1.0), max(Float(0.0), value.isFinite ? value : 0.6))
        let applied: Bool
        do {
            defer { eye.device.unlockForConfiguration() }
            applied = softLeaf("controls.focus.apply", onError: { AppLogger.warn("capture", $0) }) {
                eye.device.setFocusModeLocked(lensPosition: clamped, completionHandler: nil)
            }
        }
        guard applied else { return }
        let distance = Double(clamped)
        stateLock.withLockUnchecked { s in
            s.setup.light.focus = .fixed
            s.setup.light.distance = distance
        }
        onFocusChanged?(distance)
    }

    private func handleCameraControlISO(_ value: Float) {
        let (maybeEye, aperture) = stateLock.withLockUnchecked { ($0.eyes[$0.lead], $0.setup.light.aperture) }
        guard let eye = maybeEye,
              eye.device.isExposureModeSupported(.custom) else { return }
        eye.follow.stopFollow()
        let f = eye.device.activeFormat
        let isoVal = ExposureController.clampISO(value, to: f)
        let maxFrameDur = eye.device.activeVideoMaxFrameDuration
        let dur = ExposureController.clampDuration(
            eye.device.exposureDuration,
            to: f,
            maxFrameDuration: maxFrameDur.isNumeric ? maxFrameDur : nil
        )
        guard (try? eye.device.lockForConfiguration()) != nil else { return }
        let applied: Bool
        do {
            defer { eye.device.unlockForConfiguration() }
            applied = ExposureController.setCustomExposureLocked(
                on: eye.device,
                format: f,
                duration: dur,
                iso: isoVal,
                aperture: aperture,
                label: "controls.iso.apply",
                completion: nil
            )
        }
        guard applied else { return }
        let isoDouble = Double(isoVal)
        stateLock.withLockUnchecked { s in
            s.setup.light.way = .hand
            s.setup.light.iso = isoDouble
        }
        exposure.clearShiftBaseline(camera: eye.role.rawValue)
        onISOChanged?(isoDouble)
    }

    private func syncCameraControlSlidersOnQueue(preferManualSetup: Bool = false) {
        let (maybeEye, light, expectedGen) = stateLock.withLockUnchecked {
            ($0.eyes[$0.lead], $0.setup.light, $0.openGeneration)
        }
        guard let eye = maybeEye else { return }
        let focus = focusSlider
        let iso = isoSlider
        var nextFocus: Float?
        if focus != nil {
            let raw: Float = (preferManualSetup && light.focus == .fixed && light.distance.isFinite)
                ? Float(light.distance)
                : eye.device.lensPosition
            if raw.isFinite {
                nextFocus = min(1.0, max(0.0, raw))
            }
        }
        var nextISO: Float?
        if iso != nil {
            let f = eye.device.activeFormat
            if f.minISO.isFinite, f.maxISO.isFinite, f.maxISO >= f.minISO {
                let raw: Float = (preferManualSetup && light.way == .hand && light.iso.isFinite)
                    ? Float(light.iso)
                    : eye.device.iso
                if raw.isFinite {
                    nextISO = min(f.maxISO, max(f.minISO, raw))
                }
            }
        }
        guard nextFocus != nil || nextISO != nil else { return }
        // `AVCaptureSlider.value` calls `dispatch_assert_queue(actionQueue)` once `setActionQueue`
        // has been called (here `controlsQueue`). Hop async — never `sync` across `sessionQueue` and
        // `controlsQueue` — and guard against teardown/replacement with `openGeneration` + weak refs.
        controlsQueue.async { [weak self, weak focus, weak iso] in
            guard let self,
                  self.stateLock.withLockUnchecked({ $0.openGeneration }) == expectedGen else { return }
            if let focus, let nextFocus {
                softLeaf("controls.focus.setValue", onError: { AppLogger.warn("capture", $0) }) {
                    focus.value = nextFocus
                }
            }
            if let iso, let nextISO {
                softLeaf("controls.iso.setValue", onError: { AppLogger.warn("capture", $0) }) {
                    iso.value = nextISO
                }
            }
        }
    }

    // MARK: - Observers & Teardown

    private func isCurrentSession(_ s: AVCaptureSession, generation: UInt64) -> Bool {
        session === s && stateLock.withLockUnchecked { $0.openGeneration == generation }
    }

    // An internal rebuild changes the session and its generation, but keeps the open request.
    private func rebuildCancellation() -> @Sendable () -> Bool {
        let request = openRequestToken.withLock { $0 }
        let cancelled = OSAllocatedUnfairLock(initialState: AppForegroundGate.isBackgrounded)
        return { [openRequestToken] in
            let cancelNow = openRequestToken.withLock { $0 } != request || AppForegroundGate.isBackgrounded
            return cancelled.withLock {
                $0 = $0 || cancelNow
                return $0
            }
        }
    }

    private func attachObservers(
        session s: AVCaptureSession,
        eyes: [Role: Eye],
        lead: Role,
        smudgeDetection: Bool
    ) {
        let nc = NotificationCenter.default
        let attachedGen = stateLock.withLockUnchecked { $0.openGeneration }

        notificationTokens.append(
            nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: s, queue: nil) { [weak self, weak s] note in
                guard let self else { return }
                let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                let isCurrent = self.stateLock.withLockUnchecked { st -> Bool in
                    guard st.openGeneration == attachedGen else { return false }
                    st.isRunning = false
                    return true
                }
                guard isCurrent else { return }
                AppLogger.error("capture", "runtime error: \(err?.localizedDescription ?? "unknown") (\(err?.code ?? 0))")
                let isCancelled = self.rebuildCancellation()
                self.sessionQueue.async { [weak self, weak s] in
                    guard let self, let s, self.isCurrentSession(s, generation: attachedGen) else { return }
                    let runningNow = s.isRunning
                    let interruptedNow = s.isInterrupted
                    let detail = err?.localizedDescription ?? self.runtimeRecovery?.detail
                    guard self.isCurrentSession(s, generation: attachedGen) else { return }
                    guard !isCancelled() else {
                        if Self.isNonRetryableRuntimeError(err) { self.built = nil }
                        return
                    }
                    let wasInterrupted = self.stateLock.withLockUnchecked {
                        let previous = $0.isInterrupted
                        $0.isRunning = runningNow
                        $0.isInterrupted = previous || interruptedNow
                        return previous
                    }
                    let effectiveInterrupted = wasInterrupted || interruptedNow
                    if effectiveInterrupted {
                        self.endRecoveryForInterruption(s, generation: attachedGen, wasInterrupted: wasInterrupted)
                    }
                    if Self.isNonRetryableRuntimeError(err) {
                        if !self.isRecording,
                           !self.isLastResortSession,
                           Self.isConfigOrCostRuntimeError(domain: err?.domain, code: err?.code) {
                            if self.runtimeRecovery == nil, !effectiveInterrupted, !isCancelled(), !s.isInterrupted, !self.isInterrupted {
                                self.onTrouble?(.recovering)
                            }
                            let (setup, front, gear, orientation, aeaf, awb) = self.stateLock.withLockUnchecked {
                                ($0.setup, $0.front, $0.gear, $0.orientation, $0.aeafLocked, $0.awbLocked)
                            }
                            let want = self.built?.want ?? Rig(setup, front: front, gear: gear)
                            let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
                            let startedAt = ClockSync.hostTimeNow()
                            let failureDesc = "async runtime error: \(err?.localizedDescription ?? "unknown") (\(err?.code ?? 0))"
                            if self.built?.real.stereoDepth == true {
                                self.teardownSessionOnQueue(clearPreview: false)
                                if let recovered = try? self.openOnQueue(
                                    setup: setup, front: front, gear: gear, orientation: orientation,
                                    preserveLocks: (aeaf: aeaf, awb: awb), skipStereo: true,
                                    isCancelled: isCancelled
                                ) {
                                    guard !isCancelled() else { return }
                                    self.onSessionReopened?(recovered)
                                    return
                                }
                                // openOnQueue already tried the last-resort single camera.
                                guard !isCancelled() else { return }
                                AppLogger.error("capture", "last-resort recovery failed after \(failureDesc)")
                                self.built = nil
                                self.onTrouble?(.stopped(detail: detail))
                                return
                            }
                            AppLogger.warn("capture", "attempting last-resort single-camera recovery after \(failureDesc)")
                            self.teardownSessionOnQueue(clearPreview: false)
                            let probeMicInput: AVCaptureDeviceInput? = micAuthorized
                                ? (AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified)
                                    ?? AVCaptureDevice.default(for: .audio))
                                    .flatMap { try? AVCaptureDeviceInput(device: $0) }
                                : nil
                            let hwSupportsFOA = probeMicInput?.isMultichannelAudioModeSupported(.firstOrderAmbisonics) ?? false
                            let hwSupportsStereo = probeMicInput?.isMultichannelAudioModeSupported(.stereo) ?? false
                            if let recovered = self.openLastResortSingleCameraOnQueue(
                                setup: setup,
                                front: front,
                                want: want,
                                micAuthorized: micAuthorized,
                                hwSupportsFOA: hwSupportsFOA,
                                hwSupportsStereo: hwSupportsStereo,
                                orientation: orientation,
                                startedAt: startedAt,
                                previousFailure: failureDesc,
                                preserveLocks: (aeaf: aeaf, awb: awb),
                                isCancelled: isCancelled
                            ) {
                                guard !isCancelled() else { return }
                                self.onSessionReopened?(recovered)
                                return
                            }
                            guard !isCancelled() else { return }
                            AppLogger.error("capture", "last-resort recovery failed after \(failureDesc)")
                            self.built = nil
                            self.onTrouble?(.stopped(detail: detail))
                            return
                        }
                        AppLogger.error("capture", "skipping blind restart for non-retryable runtime error (\(err?.code ?? 0))")
                        self.built = nil
                        self.reportSessionStopped(s, generation: attachedGen, detail: detail)
                        return
                    }
                    if runningNow, !effectiveInterrupted {
                        self.reportSessionRunning(s, generation: attachedGen)
                        return
                    }
                    self.runtimeRecovery?.detail = detail
                    guard !effectiveInterrupted, self.runtimeRecovery == nil,
                          self.runtimeErrorRetryCount < Self.maxRuntimeErrorRetries else { return }
                    let recoveryID = UUID()
                    guard !isCancelled(), !s.isInterrupted, !self.isInterrupted else { return }
                    self.runtimeRecovery = (recoveryID, detail)
                    self.onTrouble?(.recovering)
                    self.scheduleRuntimeErrorRestart(for: s, generation: attachedGen, recoveryID: recoveryID, deferralCount: 0)
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: s, queue: nil) { [weak self, weak s] note in
                guard let self else { return }
                let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                let reason = raw.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                let runningNow = s?.isRunning ?? false
                let isCurrent = self.stateLock.withLockUnchecked { st -> Bool in
                    guard st.openGeneration == attachedGen else { return false }
                    st.isInterrupted = true
                    st.isRunning = runningNow
                    return true
                }
                guard isCurrent else { return }
                AppLogger.warn("capture", "interrupted: reason=\(raw ?? -1)")
                guard self.stateLock.withLockUnchecked({ $0.openGeneration == attachedGen }) else { return }
                self.onTrouble?(.interrupted(Self.interruption(for: reason)))
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: s, queue: nil) { [weak self, weak s] _ in
                guard let self else { return }
                AppLogger.info("capture", "interruption ended")
                self.sessionQueue.async { [weak self, weak s] in
                    guard let self, let s, self.isCurrentSession(s, generation: attachedGen) else { return }
                    if self.isInterrupted {
                        self.endRecoveryForInterruption(s, generation: attachedGen, wasInterrupted: true)
                    }
                    if !s.isRunning {
                        AppLogger.info("capture", "restarting stopped session after interruption ended")
                        let started = softLeaf("session.restartAfterInterruption", onError: { AppLogger.warn("capture", $0) }) {
                            s.startRunning()
                        }
                        if !started {
                            AppLogger.error("capture", "startRunning threw after interruption ended")
                        }
                    }
                    let running = s.isRunning
                    let interrupted = s.isInterrupted
                    guard self.isCurrentSession(s, generation: attachedGen) else { return }
                    self.stateLock.withLockUnchecked {
                        $0.isRunning = running
                        $0.isInterrupted = interrupted
                    }
                    guard running, !interrupted else {
                        if !running, !interrupted {
                            // A runtime error from startRunning may already be queued with a cause or a new retry.
                            let recoveryID = self.runtimeRecovery?.id
                            self.sessionQueue.async { [weak self, weak s] in
                                guard let self, let s, self.isCurrentSession(s, generation: attachedGen),
                                      self.built != nil, self.runtimeRecovery?.id == recoveryID,
                                      !s.isRunning, !s.isInterrupted else { return }
                                self.reportSessionStopped(s, generation: attachedGen)
                            }
                        }
                        return
                    }
                    self.clockSync.setSynchronizationClock(s.synchronizationClock)
                    self.reapplyAudioSessionOnQueue()
                    for eye in self.stateLock.withLockUnchecked({ Array($0.eyes.values) }) {
                        self.keepColorSpace(eye)
                    }
                    self.reportSessionRunning(s, generation: attachedGen)
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVCaptureSession.didStartRunningNotification, object: s, queue: nil) { [weak self, weak s] _ in
                guard let self, let s else { return }
                self.sessionQueue.async { [weak self, weak s] in
                    guard let self, let s, self.isCurrentSession(s, generation: attachedGen) else { return }
                    let running = s.isRunning
                    let interrupted = s.isInterrupted
                    let (wasRunning, wasInterrupted, startedHost) = self.stateLock.withLockUnchecked { st in
                        let prev = (st.isRunning, st.isInterrupted, st.sessionStartedHost)
                        st.isRunning = running
                        st.isInterrupted = interrupted
                        return prev
                    }
                    if interrupted {
                        self.endRecoveryForInterruption(s, generation: attachedGen, wasInterrupted: wasInterrupted)
                    }
                    guard running else { return }
                    self.clockSync.setSynchronizationClock(s.synchronizationClock)
                    let justOpened = wasRunning && (ClockSync.hostTimeNow() - startedHost) < 0.5
                    if !justOpened {
                        self.reapplyAudioSessionOnQueue()
                        for eye in self.stateLock.withLockUnchecked({ Array($0.eyes.values) }) {
                            self.keepColorSpace(eye, stage: "didStart")
                        }
                    }
                    if !interrupted {
                        self.reportSessionRunning(s, generation: attachedGen)
                    }
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVCaptureSession.didStopRunningNotification, object: s, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.stateLock.withLockUnchecked { st in
                    guard st.openGeneration == attachedGen else { return }
                    st.isRunning = false
                }
            }
        )

        notificationTokens.append(
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance(), queue: nil) { [weak self, weak s] _ in
                guard let self else { return }
                self.sessionQueue.async { [weak self, weak s] in
                    guard let self, let s, self.isCurrentSession(s, generation: attachedGen) else { return }
                    AppLogger.info("capture", "audio route changed: \(AudioToolsEngine.listeningDescription())")
                    self.scheduleAudioRouteRebuildOnQueue(delay: 0.25)
                }
            }
        )

        for (role, eye) in eyes {
            let key = role.rawValue
            let obs = eye.device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] device, _ in
                self?.updateDevicePressure(key: key, state: device.systemPressureState)
            }
            kvoObservations.append(obs)
        }

        if smudgeDetection, let leadEye = eyes[lead], leadEye.device.activeFormat.isCameraLensSmudgeDetectionSupported {
            let leadRoleName = leadEye.role.rawValue
            let obs = leadEye.device.observe(\.cameraLensSmudgeDetectionStatus, options: [.initial, .new]) { [weak self] device, _ in
                guard let self else { return }
                let rawSmudged = (device.cameraLensSmudgeDetectionStatus == .smudged)
                let update = self.stateLock.withLockUnchecked { st -> (snap: PressureSnapshot, changed: Bool, wasSmudged: Bool, smudged: Bool)? in
                    guard st.openGeneration == attachedGen else { return nil }
                    let smudged = st.setup.files.smudgeDetection && rawSmudged
                    let prev = st.latestPressure.lensSmudged
                    st.latestPressure.lensSmudged = smudged
                    return (st.latestPressure, prev != smudged, prev, smudged)
                }
                guard let update else { return }
                if update.changed {
                    self.onPressureChanged?(update.snap)
                }
                if update.smudged, !update.wasSmudged {
                    // LiveWitnessBackend derives .lensSmudged directly from telemetry.lensSmudged;
                    // avoid latching a sticky lastCoachSignal here.
                    AppLogger.warn("capture", "lens smudge detected on \(leadRoleName)")
                } else if !update.smudged, update.wasSmudged {
                    AppLogger.info("capture", "lens smudge cleared on \(leadRoleName)")
                    self.onCoachSignal?(nil)
                }
            }
            kvoObservations.append(obs)
        }

        if let multi = s as? AVCaptureMultiCamSession {
            kvoObservations.append(
                multi.observe(\.systemPressureCost, options: [.initial, .new]) { [weak self] m, _ in
                    guard let self else { return }
                    let snap = self.stateLock.withLockUnchecked { st -> PressureSnapshot in
                        st.latestPressure.systemPressureCost = Double(m.systemPressureCost)
                        return st.latestPressure
                    }
                    self.onPressureChanged?(snap)
                }
            )
            kvoObservations.append(
                multi.observe(\.hardwareCost, options: [.initial, .new]) { [weak self] m, _ in
                    guard let self else { return }
                    let snap = self.stateLock.withLockUnchecked { st -> PressureSnapshot in
                        st.latestPressure.hardwareCost = Double(m.hardwareCost)
                        return st.latestPressure
                    }
                    self.onPressureChanged?(snap)
                }
            )
        }
    }

    private func reportSessionRunning(_ s: AVCaptureSession, generation: UInt64) {
        guard isCurrentSession(s, generation: generation), s.isRunning, !s.isInterrupted else { return }
        runtimeErrorRetryCount = 0
        runtimeRecovery = nil
        if !AppForegroundGate.isBackgrounded { onInterruptionEnded?() }
    }

    private func endRecoveryForInterruption(_ s: AVCaptureSession, generation: UInt64, wasInterrupted: Bool) {
        guard runtimeRecovery != nil, isCurrentSession(s, generation: generation) else { return }
        runtimeRecovery = nil
        if !wasInterrupted, !AppForegroundGate.isBackgrounded { onTrouble?(.interrupted(.unknown)) }
    }

    private func reportSessionStopped(_ s: AVCaptureSession, generation: UInt64, detail: String? = nil) {
        guard isCurrentSession(s, generation: generation) else { return }
        let failure = detail ?? runtimeRecovery?.detail
        runtimeRecovery = nil
        if !AppForegroundGate.isBackgrounded { onTrouble?(.stopped(detail: failure)) }
    }

    private func scheduleRuntimeErrorRestart(for s: AVCaptureSession, generation: UInt64, recoveryID: UUID, deferralCount: Int) {
        guard isCurrentSession(s, generation: generation), runtimeRecovery?.id == recoveryID else { return }
        if AppForegroundGate.isBackgrounded {
            AppLogger.info("capture", "deferring runtime error restart while backgrounded")
            runtimeRecovery = nil
            return
        }
        let running = s.isRunning
        let interrupted = s.isInterrupted
        let wasInterrupted = stateLock.withLockUnchecked {
            let previous = $0.isInterrupted
            $0.isRunning = running
            $0.isInterrupted = previous || interrupted
            return previous
        }
        // During an interruption, interruptionEnded owns the restart and its outcome.
        if interrupted || wasInterrupted {
            endRecoveryForInterruption(s, generation: generation, wasInterrupted: wasInterrupted)
            return
        }
        if running {
            reportSessionRunning(s, generation: generation)
            return
        }
        guard runtimeErrorRetryCount < Self.maxRuntimeErrorRetries else {
            AppLogger.error("capture", "runtime error restart limit (\(Self.maxRuntimeErrorRetries)) reached")
            reportSessionStopped(s, generation: generation)
            return
        }
        let waitingForTake = isRecording
        if waitingForTake, deferralCount >= 20 {
            AppLogger.warn("capture", "runtime error restart deferred too long waiting for recording to stop")
            reportSessionStopped(s, generation: generation)
            return
        }
        let delay = waitingForTake ? 0.35 : pow(2.0, Double(runtimeErrorRetryCount))
        sessionQueue.asyncAfter(deadline: .now() + delay) { [weak self, weak s] in
            guard let self, let s, self.isCurrentSession(s, generation: generation),
                  self.runtimeRecovery?.id == recoveryID else { return }
            if waitingForTake || self.isRecording || s.isRunning || s.isInterrupted || self.isInterrupted || AppForegroundGate.isBackgrounded {
                self.scheduleRuntimeErrorRestart(
                    for: s, generation: generation, recoveryID: recoveryID,
                    deferralCount: deferralCount + (waitingForTake ? 1 : 0)
                )
                return
            }
            self.runtimeErrorRetryCount += 1
            let attempt = self.runtimeErrorRetryCount
            AppLogger.info("capture", "restarting session after runtime error (attempt \(attempt)/\(Self.maxRuntimeErrorRetries))")
            softLeaf("session.restart", onError: { AppLogger.warn("capture", $0) }) {
                s.startRunning()
            }
            // Let notifications queued by startRunning resolve the attempt first, then check for a silent failure.
            self.sessionQueue.async { [weak self, weak s] in
                guard let self, let s else { return }
                self.scheduleRuntimeErrorRestart(for: s, generation: generation, recoveryID: recoveryID, deferralCount: 0)
            }
        }
    }

    private static func isConfigOrCostRuntimeError(domain: String?, code: Int?) -> Bool {
        guard domain == AVFoundationErrorDomain,
              let raw = code,
              let avCode = AVError.Code(rawValue: raw) else {
            return false
        }
        switch avCode {
        case .sessionHardwareCostOverage,
             .unsupportedDeviceActiveFormat,
             .unsupportedOutputSettings,
             .formatUnsupported,
             .operationNotSupportedForPreset:
            return true
        default:
            return false
        }
    }

    private static func isNonRetryableRuntimeError(domain: String?, code: Int?) -> Bool {
        if isConfigOrCostRuntimeError(domain: domain, code: code) {
            return true
        }
        guard domain == AVFoundationErrorDomain,
              let raw = code,
              let avCode = AVError.Code(rawValue: raw) else {
            return false
        }
        switch avCode {
        case .applicationIsNotAuthorized,
             .applicationIsNotAuthorizedToUseDevice,
             .deviceNotConnected,
             .deviceWasDisconnected:
            return true
        default:
            return false
        }
    }

    private static func isNonRetryableRuntimeError(_ error: NSError?) -> Bool {
        isNonRetryableRuntimeError(domain: error?.domain, code: error?.code)
    }

    private static func interruption(for reason: AVCaptureSession.InterruptionReason?) -> CaptureInterruption {
        switch reason {
        case .videoDeviceNotAvailableInBackground:
            return .background
        case .audioDeviceInUseByAnotherClient:
            return .microphoneInUse
        case .videoDeviceInUseByAnotherClient:
            return .cameraInUse
        case .videoDeviceNotAvailableWithMultipleForegroundApps:
            return .multipleApps
        case .videoDeviceNotAvailableDueToSystemPressure:
            return .systemPressure
        case .sensitiveContentMitigationActivated:
            return .pausedBySystem
        default:
            return .unknown
        }
    }

    private static func currentAudioInputSignature() -> (uid: String?, isExternal: Bool) {
        let input = AVAudioSession.sharedInstance().currentRoute.inputs.first
        return (input?.uid, input.map { $0.portType != .builtInMic } ?? false)
    }

    private func scheduleAudioRouteRebuildOnQueue(delay: TimeInterval) {
        pendingRouteRebuild?.cancel()
        guard let s = session else { return }
        let generation = stateLock.withLockUnchecked { $0.openGeneration }
        let isCancelled = rebuildCancellation()
        let work = DispatchWorkItem { [weak self, weak s] in
            guard let self, let s, self.isCurrentSession(s, generation: generation) else { return }
            self.pendingRouteRebuild = nil
            guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            let sig = Self.currentAudioInputSignature()
            // Ignore transient empty input routes mid-audiomxd transition; a follow-up notification
            // arrives once the replacement port (e.g. built-in mic) attaches.
            if sig.uid == nil, self.builtAudioInputUID != nil {
                AppLogger.debug("capture", "ignoring transient empty audio input route")
                return
            }
            guard sig.uid != self.builtAudioInputUID || sig.isExternal != self.builtAudioIsExternal else {
                return
            }
            self.foaDisabledForSession = false
            self.foaDisabledRig = nil
            if self.isRecording {
                AppLogger.warn(
                    "capture",
                    "audio input route changed mid-take (uid=\(sig.uid ?? "none"), external=\(sig.isExternal)); deferring rebuild until stop"
                )
                self.pendingRouteRebuildAfterTake = true
                return
            }
            if AppForegroundGate.isBackgrounded {
                self.built = nil
                return
            }
            guard !isCancelled() else { return }
            let (setup, front, gear, orientation) = self.stateLock.withLockUnchecked {
                ($0.setup, $0.front, $0.gear, $0.orientation)
            }
            AppLogger.info(
                "capture",
                "rebuilding session for audio input route change (uid=\(sig.uid ?? "none"), external=\(sig.isExternal))"
            )
            self.built = nil
            do {
                let result = try self.openOnQueue(
                    setup: setup, front: front, gear: gear, orientation: orientation, isCancelled: isCancelled
                )
                guard !isCancelled() else { return }
                self.onSessionReopened?(result)
            } catch {
                guard !(error is CancellationError), !isCancelled() else { return }
                AppLogger.error("capture", "audio route rebuild failed: \(error.localizedDescription)")
                self.onTrouble?(.stopped(detail: error.localizedDescription))
            }
        }
        pendingRouteRebuild = work
        sessionQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func updateDevicePressure(key: String, state: AVCaptureDevice.SystemPressureState) {
        let (rank, label): (Int, String) = {
            switch state.level {
            case .nominal: return (0, "nominal")
            case .fair: return (1, "fair")
            case .serious: return (2, "serious")
            case .critical: return (3, "critical")
            case .shutdown: return (4, "shutdown")
            default: return (1, state.level.rawValue)
            }
        }()
        var factors = Set<String>()
        let f = state.factors
        if f.contains(.systemTemperature) { factors.insert("system_temperature") }
        if f.contains(.peakPower) { factors.insert("peak_power") }
        if f.contains(.depthModuleTemperature) { factors.insert("depth_module_temperature") }
        if f.contains(.cameraTemperature) { factors.insert("camera_temperature") }
        if #available(iOS 27.0, *), f.contains(.batteryStress) {
            factors.insert("battery_stress")
        }

        let (snap, changed) = stateLock.withLockUnchecked { st -> (PressureSnapshot, Bool) in
            st.devicePressures[key] = (rank, label, factors)
            var worstRank = 0
            var worstLabel = "nominal"
            var union = Set<String>()
            for entry in st.devicePressures.values {
                if entry.rank >= worstRank {
                    worstRank = entry.rank
                    worstLabel = entry.level
                }
                union.formUnion(entry.factors)
            }
            let prev = st.latestPressure
            st.latestPressure.level = worstLabel
            st.latestPressure.factors = union.sorted()
            return (st.latestPressure, prev != st.latestPressure)
        }
        if changed {
            onPressureChanged?(snap)
        }
    }

    private func clearCandidateDelegates(_ outcome: CandidateOutcome) {
        for eye in outcome.eyes.values {
            eye.out.setSampleBufferDelegate(nil, queue: nil)
        }
        outcome.micPrimary.setSampleBufferDelegate(nil, queue: nil)
        outcome.micSecondary.setSampleBufferDelegate(nil, queue: nil)
        outcome.faceDepthOut.setDelegate(nil, callbackQueue: nil)
        outcome.roomDepthOut.setDelegate(nil, callbackQueue: nil)
    }

    private func teardownSessionOnQueue(clearPreview: Bool) {
        let t0 = ClockSync.hostTimeNow()
        let activeSession = session
        let wasRunning = activeSession?.isRunning ?? false
        let wasInterrupted = activeSession?.isInterrupted ?? false
        let controlCount = (activeSession?.supportsControls == true) ? (activeSession?.controls.count ?? 0) : 0
        if activeSession != nil {
            AppLogger.info("capture", "teardown enter (running=\(wasRunning), interrupted=\(wasInterrupted), controls=\(controlCount))")
        }
        teardownStep.withLock { $0 = "remove_observers" }
        pendingRouteRebuild?.cancel()
        pendingRouteRebuild = nil
        pendingRouteRebuildAfterTake = false
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        notificationTokens.removeAll()

        for obs in kvoObservations {
            obs.invalidate()
        }
        kvoObservations.removeAll()
        teardownStep.withLock { $0 = "clear_state" }

        let old = stateLock.withLockUnchecked { s -> (
            eyes: [Eye],
            faceDepth: AVCaptureDepthDataOutput?,
            roomDepth: AVCaptureDepthDataOutput?,
            micP: AVCaptureAudioDataOutput?,
            micS: AVCaptureAudioDataOutput?,
            wasSmudged: Bool,
            clearedPressure: PressureSnapshot
        ) in
            let wasSmudged = s.latestPressure.lensSmudged
            s.latestPressure.lensSmudged = false
            let res = (
                Array(s.eyes.values),
                s.faceDepthOut,
                s.roomDepthOut,
                s.micPrimary,
                s.micSecondary,
                wasSmudged,
                s.latestPressure
            )
            s.eyes.removeAll()
            s.faceDepthOut = nil
            s.roomDepthOut = nil
            s.micPrimary = nil
            s.micSecondary = nil
            s.isRunning = false
            s.isInterrupted = false
            s.latestFaceDepth = nil
            s.latestFaceDepthHost = 0
            s.latestRoomDepth = nil
            s.latestRoomDepthHost = 0
            s.cachedColor.removeAll()
            s.cachedFormatDesc.removeAll()
            s.openGeneration &+= 1
            s.lastStereoOrientation = nil
            s.thermalShedLevel = 0
            s.devicePressures.removeAll()
            return res
        }
        flickerState.withLock {
            $0.dropped = false
            $0.lastTHost = 0
        }
        runtimeErrorRetryCount = 0
        runtimeRecovery = nil

        for eye in old.eyes {
            eye.follow.stopFollow()
        }

        focusSlider = nil
        isoSlider = nil
        audioInput = nil
        built = nil
        builtAudioInputUID = nil
        builtAudioIsExternal = false
        isLastResortSession = false

        // Detach `self.session` first so any in-flight controls/notification callback is ignored.
        let s = session
        session = nil

        // CRITICAL: stopRunning() MUST run BEFORE setControlsDelegate(nil, queue: nil) and before
        // stripping controls. In AVFCapture, `-[AVCaptureSession setControlsDelegate:queue:]` acquires
        // `@synchronized(_internal)` and runs `_beginConfiguration`/`_commitConfiguration` ->
        // `_buildAndRunGraph:` (which calls `_updateControlsOverlay` + `_startFigCaptureSession` +
        // `waitUntilDate:inMode:` when `isRunning == true`, hanging Multi-Cam teardown on iPhone 18 Pro).
        var stopMs = 0
        if let s {
            if s.isRunning {
                teardownStep.withLock { $0 = "stopRunning" }
                AppLogger.info("capture", "stopping session")
                let stopT0 = ClockSync.hostTimeNow()
                softLeaf("session.stopRunning", onError: { AppLogger.warn("capture", $0) }) {
                    s.stopRunning()
                }
                stopMs = Int(((ClockSync.hostTimeNow() - stopT0) * 1000).rounded())
                AppLogger.info("capture", "stopped session in \(stopMs) ms")
            } else {
                AppLogger.debug("capture", "session already stopped (skipping stopRunning)")
            }
        }

        teardownStep.withLock { $0 = "clear_output_delegates" }
        let cleanupT0 = ClockSync.hostTimeNow()
        for eye in old.eyes {
            eye.out.setSampleBufferDelegate(nil, queue: nil)
        }
        old.faceDepth?.setDelegate(nil, callbackQueue: nil)
        old.roomDepth?.setDelegate(nil, callbackQueue: nil)
        old.micP?.setSampleBufferDelegate(nil, queue: nil)
        old.micS?.setSampleBufferDelegate(nil, queue: nil)

        if let s, s.supportsControls, (!s.controls.isEmpty || s.controlsDelegate != nil) {
            teardownStep.withLock { $0 = "clear_controls" }
            s.beginConfiguration()
            for ctrl in s.controls {
                softLeaf("controls.remove", onError: { AppLogger.warn("capture", $0) }) {
                    s.removeControl(ctrl)
                }
            }
            if s.controlsDelegate != nil {
                softLeaf("controls.clearDelegate", onError: { AppLogger.warn("capture", $0) }) {
                    s.setControlsDelegate(nil, queue: nil)
                }
            }
            _ = softLeaf("controls.clearCommit", onError: { AppLogger.warn("capture", $0) }) {
                s.commitConfiguration()
            }
        }
        let cleanupMs = Int(((ClockSync.hostTimeNow() - cleanupT0) * 1000).rounded())

        teardownStep.withLock { $0 = "post_teardown" }
        onCameraControlFullscreen?(false)
        if old.wasSmudged {
            onPressureChanged?(old.clearedPressure)
            onCoachSignal?(nil)
        }

        clockSync.setSynchronizationClock(nil)
        exposure.clearShiftBaseline()
        faceMonitor.reset()
        if clearPreview {
            frameHub.clearAll()
        }
        if s != nil {
            let totalMs = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
            AppLogger.info("capture", "teardown done in \(totalMs) ms (stop=\(stopMs)ms cleanup=\(cleanupMs)ms)")
        }
    }

    // MARK: - Exposure Dressing & Take Prep

    private func dressOnQueue() {
        let (lead, eyes, setup, aeafLocked, awbLocked) = stateLock.withLockUnchecked {
            ($0.lead, $0.eyes, $0.setup, $0.aeafLocked, $0.awbLocked)
        }
        guard let main = eyes[lead] else { return }
        let light = setup.light
        let beside = (lead == .room)
        let targetSec = light.seconds(main.want.fps)

        let canFollow = light.way == .follow && main.device.isExposureModeSupported(.custom)
        if canFollow {
            let short = (lead == .face) ? light.short(main.want.fps) : nil
            let lo = short ?? targetSec
            if !main.follow.fits(shortest: lo, longest: targetSec, aperture: light.aperture) {
                main.follow.configureFollow(
                    device: main.device,
                    shortest: lo,
                    longest: targetSec,
                    calmISO: Self.cleanFaceISO,
                    stepped: short != nil,
                    aperture: light.aperture,
                    deviceClock: main.videoPort.clock
                )
            }
        } else {
            main.follow.stopFollow()
        }

        if lead == .face, (try? main.device.lockForConfiguration()) != nil {
            defer { main.device.unlockForConfiguration() }
            setMaxExposureLocked(main.device, seconds: targetSec)
        }

        exposure.apply(light: light, to: main.device, fps: main.want.fps, controlExposure: !canFollow)
        if aeafLocked {
            main.follow.setAEAFLocked(true, on: main.device, light: light, fps: main.want.fps)
        }
        if awbLocked {
            exposure.setAWBLocked(true, on: main.device, light: light)
        }

        // Secondary room camera (when filming with phone front/back).
        if !beside, let room = eyes[.room] {
            let short = setup.shutter > 0 ? (1.0 / setup.shutter) : (1.0 / 240.0)
            let long = setup.shutter > 0 ? short : (1.0 / 120.0)
            if light.way == .follow, room.device.isExposureModeSupported(.custom) {
                if !room.follow.fits(shortest: short, longest: long) {
                    room.follow.configureFollow(
                        device: room.device,
                        shortest: short,
                        longest: long,
                        calmISO: 1200,
                        stepped: false,
                        aperture: 0,
                        deviceClock: room.videoPort.clock
                    )
                }
            } else {
                room.follow.stopFollow()
                let keepSecondaryLocked = (aeafLocked || isRecording) && light.lockSecondary
                if !keepSecondaryLocked {
                    exposure.release(room.device)
                }
            }
        }
        syncCameraControlSlidersOnQueue(preferManualSetup: true)
    }

    private func verifyFOAOrFallbackForSession() async throws {
        let isCancelled = rebuildCancellation()
        let initial = stateLock.withLockUnchecked {
            (
                strategy: $0.audio.strategy,
                hasPrimary: $0.audio.hasPrimary,
                heard: $0.audio.lastHeardHost,
                started: $0.sessionStartedHost,
                gen: $0.openGeneration,
                interrupted: $0.isInterrupted
            )
        }
        guard initial.strategy == .foa, initial.hasPrimary, !initial.interrupted else { return }

        // If the session just started, give FOA up to 0.6 s to deliver its first buffer.
        for _ in 0..<6 {
            let snap = stateLock.withLockUnchecked {
                ($0.audio.lastHeardHost, $0.sessionStartedHost, $0.openGeneration, $0.isInterrupted)
            }
            if snap.2 != initial.gen || snap.3 { return }
            let now = ClockSync.hostTimeNow()
            if snap.0 > 0, (now - snap.0) <= 0.5 { return }
            if (now - snap.1) > 0.8, snap.0 == 0 || (now - snap.0) > 0.5 { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        let (lastHeard, curGen, curInterrupted) = stateLock.withLockUnchecked {
            ($0.audio.lastHeardHost, $0.openGeneration, $0.isInterrupted)
        }
        guard curGen == initial.gen, !curInterrupted else { return }
        guard lastHeard == 0 || (ClockSync.hostTimeNow() - lastHeard) > 0.5 else { return }

        let expectedGen = initial.gen
        try await runOnSessionQueue {
            guard let activeSession = self.session else {
                AppLogger.info("capture", "skipping FOA fallback reopen; session closed")
                return
            }
            let snap = self.stateLock.withLockUnchecked {
                (
                    gen: $0.openGeneration,
                    interrupted: $0.isInterrupted,
                    hasActiveTake: $0.activeTake != nil || $0.inFlightStop != nil,
                    strategy: $0.audio.strategy,
                    hasPrimary: $0.audio.hasPrimary,
                    lastHeard: $0.audio.lastHeardHost,
                    setup: $0.setup,
                    front: $0.front,
                    gear: $0.gear,
                    orientation: $0.orientation,
                    aeaf: $0.aeafLocked,
                    awb: $0.awbLocked
                )
            }
            guard snap.gen == expectedGen, !isCancelled(), self.runtimeRecovery == nil,
                  !snap.interrupted,
                  !activeSession.isInterrupted,
                  !snap.hasActiveTake,
                  snap.strategy == .foa,
                  snap.hasPrimary,
                  snap.lastHeard == 0 || (ClockSync.hostTimeNow() - snap.lastHeard) > 0.5 else {
                AppLogger.info("capture", "skipping FOA fallback reopen; session changed, interrupted, recording, or FOA recovered")
                return
            }
            AppLogger.warn("capture", "FOA delivered no audio; falling back to non-FOA audio for this rig/route")
            let sig = Self.currentAudioInputSignature()
            self.foaDisabledForSession = true
            self.foaDisabledRig = Rig(snap.setup, front: snap.front, gear: snap.gear)
            self.foaDisabledInputUID = sig.uid
            self.foaDisabledInputExternal = sig.isExternal
            self.built = nil
            let reopened = try self.openOnQueue(
                setup: snap.setup,
                front: snap.front,
                gear: snap.gear,
                orientation: snap.orientation,
                preserveLocks: (aeaf: snap.aeaf, awb: snap.awb),
                isCancelled: isCancelled
            )
            guard !isCancelled() else { throw CancellationError() }
            self.onSessionReopened?(reopened)
        }
    }

    private func prepareExposureForTake() async {
        let (lead, eyes, setup, aeafLocked, expectedGen) = stateLock.withLockUnchecked {
            ($0.lead, $0.eyes, $0.setup, $0.aeafLocked, $0.openGeneration)
        }
        guard let main = eyes[lead] else { return }
        let beside = (lead == .room)

        if setup.light.way == .held, !aeafLocked {
            await settleDevice(
                main.device,
                waitForFocus: !beside && setup.light.focus == .auto,
                expectedGeneration: expectedGen
            )
            guard stateLock.withLockUnchecked({ $0.openGeneration }) == expectedGen else { return }
            let mainShutter = beside
                ? (setup.shutter > 0 ? 1.0 / setup.shutter : Self.sharpShutter(main.device))
                : leadTargetShutter(main, light: setup.light)
            await lockDeviceAsync(
                main.device,
                targetShutter: mainShutter,
                aperture: setup.light.aperture,
                expectedGeneration: expectedGen
            )
            guard stateLock.withLockUnchecked({ $0.openGeneration }) == expectedGen else { return }

            if setup.light.lockSecondary {
                if beside || lead == .back {
                    let secondary = eyes.filter { $0.key != lead }.map(\.value.device)
                    await freezeDevicesAsync(secondary, expectedGeneration: expectedGen)
                } else if let room = eyes[.room] {
                    let roomShutter = setup.shutter > 0 ? 1.0 / setup.shutter : Self.sharpShutter(room.device)
                    await lockDeviceAsync(
                        room.device,
                        targetShutter: roomShutter,
                        aperture: 0,
                        expectedGeneration: expectedGen
                    )
                }
            }
        } else if setup.light.way == .hand, setup.light.lockSecondary {
            if beside || lead == .back {
                let secondary = eyes.filter { $0.key != lead }.map(\.value.device)
                await freezeDevicesAsync(secondary, expectedGeneration: expectedGen)
            } else if let room = eyes[.room] {
                let roomShutter = setup.shutter > 0 ? 1.0 / setup.shutter : Self.sharpShutter(room.device)
                await lockDeviceAsync(
                    room.device,
                    targetShutter: roomShutter,
                    aperture: 0,
                    expectedGeneration: expectedGen
                )
            }
        }
    }

    private func freezeDevicesAsync(_ devices: [AVCaptureDevice], expectedGeneration: UInt64) async {
        guard !devices.isEmpty else { return }
        await runOnSessionQueueVoid { [weak self] in
            guard let self, self.session != nil,
                  self.stateLock.withLockUnchecked({ $0.openGeneration }) == expectedGeneration else {
                return
            }
            for device in devices {
                self.exposure.freeze(device)
            }
        }
    }

    private func settleDevice(
        _ device: AVCaptureDevice,
        waitForFocus: Bool,
        expectedGeneration: UInt64? = nil,
        minAttempts: Int = 0
    ) async {
        for attempt in 0..<15 {
            if Task.isCancelled { return }
            if let expectedGeneration,
               stateLock.withLockUnchecked({ $0.openGeneration }) != expectedGeneration {
                return
            }
            if attempt >= minAttempts,
               !device.isAdjustingExposure,
               !device.isAdjustingWhiteBalance,
               !(waitForFocus && device.isAdjustingFocus) {
                return
            }
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return
            }
        }
    }

    private func lockDeviceAsync(
        _ device: AVCaptureDevice,
        targetShutter: Double,
        aperture: Double,
        onlyForTake take: ActiveTake? = nil,
        expectedGeneration: UInt64? = nil
    ) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.sessionQueue.async { [weak self] in
                guard let self, self.session != nil else { cont.resume(); return }
                if let expectedGeneration,
                   self.stateLock.withLockUnchecked({ $0.openGeneration }) != expectedGeneration {
                    cont.resume()
                    return
                }
                if let take, self.stateLock.withLockUnchecked({ $0.activeTake !== take }) {
                    cont.resume()
                    return
                }
                self.exposure.lockForTake(device: device, targetShutter: targetShutter, aperture: aperture) {
                    cont.resume()
                }
            }
        }
    }

    private func leadTargetShutter(_ eye: Eye, light: Setup.Light) -> Double {
        let long = light.seconds(eye.want.fps)
        guard eye.role == .face, let short = light.short(eye.want.fps) else { return long }
        let expS = eye.device.exposureDuration.isNumeric ? eye.device.exposureDuration.seconds : long
        let neededISO = expS * Double(eye.device.iso) / max(short, 1e-6)
        return neededISO <= Self.cleanFaceISO ? short : long
    }

    private static func sharpShutter(_ device: AVCaptureDevice) -> Double {
        let expS = device.exposureDuration.isNumeric ? device.exposureDuration.seconds : (1.0 / 120.0)
        return expS * Double(device.iso) * 240.0 > 1200.0 ? (1.0 / 120.0) : (1.0 / 240.0)
    }

    private func armBaselineIfLocked(for eye: Eye) {
        let d = eye.device
        let aeLocked = d.exposureMode == .locked || (d.exposureMode == .custom && !eye.follow.isFollowing)
        let awbLocked = d.whiteBalanceMode == .locked
        guard aeLocked || awbLocked else { return }
        let wb = ExposureController.temperatureAndTint(for: d).gains
        let expS = d.exposureDuration.isNumeric ? d.exposureDuration.seconds : 0
        exposure.armShiftBaseline(
            camera: eye.role.rawValue,
            iso: Double(d.iso),
            exposureS: expS,
            wb: wb,
            tHost: ClockSync.hostTimeNow()
        )
    }

    // MARK: - Begin Take (sessionQueue)

    private func beginTakeOnQueue(
        bundleURL: URL,
        takeDir: URL,
        audioDir: URL,
        pressedHost: Double,
        backRotation: Int,
        rotationSource: String,
        journal: TakeJournal?,
        isInternalStorage: Bool
    ) throws {
        guard let s = session, s.isRunning else { throw CaptureError.notReady }
        let snap = stateLock.withLockUnchecked { $0 }
        guard snap.activeTake == nil, snap.inFlightStop == nil else { throw CaptureError.alreadyRecording }
        guard let leadEye = snap.eyes[snap.lead] else { throw CaptureError.notReady }

        clockSync.setSynchronizationClock(s.synchronizationClock)
        _ = clockSync.recordAnchorIfDue(force: true)
        let startShift = clockSync.currentRawShiftSeconds()
        let tcStart = clockSync.formattedTimecode(atHost: pressedHost, fps: leadEye.want.fps)

        let fm = FileManager.default
        try fm.createDirectory(at: takeDir, withIntermediateDirectories: true)

        let normBack = ((backRotation % 360) + 360) % 360
        let normFront = TurnMath.frontRotation(fromBack: normBack)
        let turns: [Role: Int] = [.room: normBack, .back: normBack, .face: normFront]
        let beside = (snap.lead == .room)
        applyStereoInputOrientationOnQueue(backRotation: normBack, force: true)

        let hasAudio = snap.audio.hasPrimary
        let audioIsDual = snap.audio.isDual
        let roomAudioFirst = beside || snap.setup.sound.side == .room
        let sessionSR = AVAudioSession.sharedInstance().sampleRate
        let observedSR: Double = {
            if snap.audio.observedSampleRate.isFinite, snap.audio.observedSampleRate > 0 {
                return snap.audio.observedSampleRate
            }
            if sessionSR.isFinite, sessionSR > 0 {
                return sessionSR
            }
            return 48_000
        }()

        let movAudioChannels: [Int] = {
            guard hasAudio else { return [] }
            switch snap.audio.strategy {
            case .foa: return [1, 1]
            case .ports: return audioIsDual ? [1, 1] : [1]
            case .stereo: return [2]
            case .directional, .auto: return [snap.audio.observedChannels == 2 ? 2 : 1]
            case .external: return [min(2, max(1, snap.audio.observedChannels))]
            }
        }()

        // Create MovieWriters for every active camera (all with 2 s default fragments & accurate preferredTransform).
        var movies: [Role: MovieWriter] = [:]
        var failedSecondaryRoles: [Role] = []
        var codecFallbackNote: String?
        let orderedTakeRoles = [snap.lead] + Role.allCases.filter { $0 != snap.lead }
        for role in orderedTakeRoles {
            guard let eye = snap.eyes[role] else { continue }
            let fd = eye.device.activeFormat.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(fd)
            let w = Int(dims.width)
            let h = Int(dims.height)
            let asked = snap.setup[keyPath: role.keyPath]
            var camCfg = eye.want
            if camCfg.picture == asked.picture {
                camCfg.megabits = asked.megabits
            }
            let desc = snap.cachedColor[role] ?? ColorDescriptor.inspect(formatDescription: fd, hint: eye.colorHint)
            let codecType = camCfg.codec.avCodecType
            let (recSettings, recMeta) = Self.recommendedWriterParams(output: eye.out, codecType: codecType)
            let rot = turns[role] ?? 0
            let writerCfg = MovieWriterConfig(
                url: takeDir.appending(path: "\(role.rawValue).mov"),
                width: w,
                height: h,
                fps: camCfg.fps,
                codec: camCfg.codec,
                megabits: camCfg.rate,
                colorSpace: desc.space,
                bitDepth: desc.bitDepth,
                chromaSubsampling: desc.chromaSubsampling,
                rotationDeg: rot,
                audioTrackChannels: role == snap.lead ? movAudioChannels : [],
                // Preserve 0:a:0 48 kHz LPCM invariant in take/room.mov (AVAssetWriterInput resamples);
                // match observedSR for other lead movies so .mov, stems, and audio/info.json agree.
                audioSampleRate: role == .room ? 48_000 : observedSR,
                fragmentSeconds: snap.setup.files.fragmentSeconds,
                isInternalStorage: isInternalStorage,
                usePixelBufferAdaptor: false,
                sourcePixelFormat: nil,
                metadata: recMeta
            )
            let configuredPF = (eye.out.videoSettings?[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)
                .map { OSType($0.uint32Value) }
            let sourceHint: CMFormatDescription?
            if let obsFD = snap.cachedFormatDesc[role],
               CMVideoFormatDescriptionGetDimensions(obsFD).width == dims.width,
               CMVideoFormatDescriptionGetDimensions(obsFD).height == dims.height,
               configuredPF == nil || CMFormatDescriptionGetMediaSubType(obsFD) == configuredPF {
                sourceHint = obsFD
            } else if let configuredPF, configuredPF != CMFormatDescriptionGetMediaSubType(fd) {
                sourceHint = nil
            } else {
                sourceHint = fd
            }
            if let mw = MovieWriter.make(config: writerCfg, sourceFormatHint: sourceHint, recommendedSettings: recSettings) {
                movies[role] = mw
                if role == snap.lead, mw.actualCodecType != codecType {
                    codecFallbackNote = "in \(mw.actualCodecName)"
                }
            } else {
                AppLogger.error("capture", "failed to create MovieWriter for \(role.rawValue)")
                if role != snap.lead {
                    failedSecondaryRoles.append(role)
                }
            }
        }

        guard movies[snap.lead] != nil else {
            for m in movies.values { m.cancelWriting() }
            throw CaptureError.writerCreationFailed("lead \(snap.lead.rawValue).mov")
        }
        if !failedSecondaryRoles.isEmpty {
            for m in movies.values { m.cancelWriting() }
            let names = failedSecondaryRoles.map { "\($0.rawValue).mov" }.joined(separator: ", ")
            throw CaptureError.writerCreationFailed("secondary \(names)")
        }

        let framesCSV: AsyncTableWriter
        let framesV2CSV: AsyncTableWriter
        do {
            let f1 = try AsyncTableWriter(url: takeDir.appending(path: "frames.csv"), header: WitnessCSV.frames, append: false)
            do {
                framesV2CSV = try AsyncTableWriter(url: takeDir.appending(path: "frames_v2.csv"), header: WitnessCSV.framesV2, append: false)
            } catch {
                f1.closeSync()
                throw error
            }
            framesCSV = f1
        } catch {
            for m in movies.values { m.cancelWriting() }
            throw error
        }

        let dropTracker = DropTracker(csvURL: takeDir.appending(path: "drops.csv")) { [weak self] ev in
            journal?.record(.drop, tHost: ev.tHost, fields: [
                "stream": ev.stream,
                "kind": ev.kind.rawValue,
                "reason": ev.reason,
                "gap": ev.gapFrames,
            ])
            self?.onDrop?(ev)
        }
        for (role, eye) in snap.eyes where movies[role] != nil {
            dropTracker.register(stream: role.rawValue, nominalFPS: eye.want.fps, isCFR: true)
        }

        var initWriteErrors: [String] = []
        let hasFaceDepth = snap.faceDepthOut?.connection(with: .depthData) != nil
        let roomDepthConnection = snap.roomDepthOut?.connection(with: .depthData)
        let roomSource: DepthBufferFile.CaptureSource = snap.effectiveSetup.stereoDepth ? .stereo : .lidar
        let hasRoomDepth = roomDepthConnection != nil && roomSource == .lidar
        let faceDepth: DepthBufferFile? = {
            guard hasFaceDepth else { return nil }
            do {
                return try DepthBufferFile(directory: takeDir, name: "face_depth", forceF16Metres: true)
            } catch {
                let msg = error.localizedDescription
                AppLogger.error("capture", "failed to open face_depth writer: \(msg)")
                initWriteErrors.append("face_depth: \(msg)")
                return nil
            }
        }()
        let roomDepth: DepthBufferFile? = {
            guard roomDepthConnection != nil else { return nil }
            do {
                return try DepthBufferFile(directory: takeDir, name: roomSource.rawValue, forceF16Metres: roomSource == .lidar)
            } catch {
                let msg = error.localizedDescription
                AppLogger.error("capture", "failed to open \(roomSource.rawValue) writer: \(msg)")
                initWriteErrors.append("\(roomSource.rawValue): \(msg)")
                return nil
            }
        }()
        // Standalone rear depth syncs to its own device's video clock.
        func depthFPS(_ connection: AVCaptureConnection?) -> Double {
            guard let input = connection?.inputPorts.first?.input as? AVCaptureDeviceInput else { return 0 }
            return HealthEvaluator.configuredDepthFPS(
                videoDuration: input.device.activeVideoMinFrameDuration.seconds,
                depthDuration: input.device.activeDepthDataMinFrameDuration.seconds
            )
        }
        if faceDepth != nil {
            let connection = snap.faceDepthOut?.connection(with: .depthData)
            dropTracker.register(stream: "face_depth", nominalFPS: depthFPS(connection), isCFR: false)
        }
        if let roomDepth {
            dropTracker.register(stream: roomDepth.name, nominalFPS: depthFPS(roomDepthConnection), isCFR: false)
        }

        // Open uncompressed 24-bit WAV/CAF audio stems in `audio/`.
        var foaWriter: StreamingWAVWriter?
        var frontWAV: StreamingWAVWriter?
        var backWAV: StreamingWAVWriter?
        var primaryStemWriter: StreamingWAVWriter?
        var primaryStemRole = ""
        let saveWAV = snap.setup.sound.saveWAVStems
        let saveRawFOA = snap.setup.sound.saveRawFOA

        if hasAudio {
            do {
                try fm.createDirectory(at: audioDir, withIntermediateDirectories: true)
            } catch {
                framesCSV.closeSync()
                framesV2CSV.closeSync()
                dropTracker.closeSync()
                let fd = faceDepth
                let rd = roomDepth
                if fd != nil || rd != nil {
                    Task.detached(priority: .utility) {
                        await fd?.close()
                        await rd?.close()
                    }
                }
                for m in movies.values { m.cancelWriting() }
                throw error
            }
            func openStem(_ name: String, channels: Int, isFOA: Bool = false) -> StreamingWAVWriter? {
                do {
                    return try StreamingWAVWriter(
                        url: audioDir.appending(path: name),
                        sampleRate: observedSR,
                        channels: channels,
                        bitDepth: 24,
                        isFOA: isFOA
                    )
                } catch {
                    let msg = error.localizedDescription
                    AppLogger.error("capture", "failed to open audio stem \(name): \(msg)")
                    initWriteErrors.append("\(name): \(msg)")
                    return nil
                }
            }
            switch snap.audio.strategy {
            case .foa:
                if saveRawFOA {
                    foaWriter = openStem("foa_4ch.caf", channels: 4, isFOA: true)
                }
                if saveWAV {
                    frontWAV = openStem("front.wav", channels: 1)
                    backWAV = openStem("back.wav", channels: 1)
                }
            case .ports:
                if saveWAV {
                    backWAV = openStem("back.wav", channels: 1)
                    if snap.audio.hasSecondary {
                        frontWAV = openStem("front.wav", channels: 1)
                    }
                }
            case .stereo:
                if saveWAV {
                    primaryStemRole = "stereo"
                    primaryStemWriter = openStem("stereo.wav", channels: 2)
                }
            case .directional, .auto:
                if saveWAV {
                    let ch = snap.audio.observedChannels == 2 ? 2 : 1
                    let name = ch == 2 ? "stereo.wav" : (snap.setup.sound.side == .room ? "back.wav" : "front.wav")
                    primaryStemRole = ch == 2 ? "stereo" : (snap.setup.sound.side == .room ? "back" : "front")
                    primaryStemWriter = openStem(name, channels: ch)
                }
            case .external:
                if saveWAV {
                    let ch = max(1, snap.audio.observedChannels)
                    let name = ch > 2 ? "external.caf" : "external.wav"
                    primaryStemRole = "external"
                    primaryStemWriter = openStem(name, channels: ch)
                }
            }
        }

        // Build initial `cameras.<k>` metadata (v1 + additive v2.1 fields).
        var camerasDict: [String: [String: Any]] = [:]
        for (role, eye) in snap.eyes where movies[role] != nil {
            var cam = ExposureController.describe(device: eye.device)
            let desc = snap.cachedColor[role] ?? ColorDescriptor.inspect(
                formatDescription: eye.device.activeFormat.formatDescription,
                hint: eye.colorHint
            )
            Self.applyColorMetadata(desc, into: &cam)
            cam["fps"] = SafeJSON.finite(eye.want.fps)
            cam["rotation"] = turns[role] ?? 0
            if let mw = movies[role] {
                cam["rotation_in_file"] = mw.rotationInFile
                cam["codec"] = mw.actualCodecName
            }
            let stab = eye.connection.activeVideoStabilizationMode.rawValue
            cam["active_stabilization"] = stab
            cam["ois_note"] = Self.oisNote(forStabilization: stab)
            cam.merge(Self.lensFacts(for: eye.device)) { existing, _ in existing }
            if let rs = eye.readout.seconds, rs.isFinite {
                cam["readout_s"] = rs
            }
            cam["readout_axis"] = eye.readout.axis
            cam["readout_sign"] = eye.readout.sign
            cam["readout_source"] = eye.readout.source
            cam["low_light_nr"] = eye.lowLightNREnabled
            cam["frame_duration_locked"] = eye.frameDurationLocked
            let locks = currentLockFlags(for: eye)
            cam["ae_locked"] = locks.ae
            cam["awb_locked"] = locks.awb
            cam["af_locked"] = locks.af
            cam["aperture_locked"] = locks.ap
            camerasDict[role.rawValue] = cam
        }
        // Preserve v1 room rotation slot when room_depth runs without a separate `room` video stream.
        if camerasDict[Role.room.rawValue] == nil, hasRoomDepth {
            camerasDict[Role.room.rawValue] = ["rotation": normBack]
        }

        // Factory extrinsic matrix from `room` to other active cameras (when iOS knows it).
        if (movies[.room] != nil || hasRoomDepth), let roomDev = snap.eyes[.room]?.device {
            for (role, eye) in snap.eyes where role != .room {
                var matrixData: Data?
                softLeaf("device.extrinsic.\(role.rawValue)") {
                    matrixData = AVCaptureDevice.extrinsicMatrix(from: roomDev, to: eye.device)
                }
                if let data = matrixData, data.count >= MemoryLayout<matrix_float4x3>.size {
                    var m = matrix_float4x3()
                    _ = withUnsafeMutableBytes(of: &m) { data.copyBytes(to: $0) }
                    camerasDict[role.rawValue]?["extrinsic_from_room"] = [
                        [Double(m.columns.0.x), Double(m.columns.0.y), Double(m.columns.0.z)],
                        [Double(m.columns.1.x), Double(m.columns.1.y), Double(m.columns.1.z)],
                        [Double(m.columns.2.x), Double(m.columns.2.y), Double(m.columns.2.z)],
                        [Double(m.columns.3.x), Double(m.columns.3.y), Double(m.columns.3.z)],
                    ]
                }
            }
        }

        if hasRoomDepth,
           let rgb = snap.eyes[.room] ?? snap.eyes[.back],
           rgb.device.deviceType != .builtInLiDARDepthCamera,
           let depthDevice = (roomDepthConnection?.inputPorts.first?.input as? AVCaptureDeviceInput)?.device,
           depthDevice.deviceType == .builtInLiDARDepthCamera,
           depthDevice.uniqueID != rgb.device.uniqueID {
            // LiDAR depth is aligned to its paired video camera. Only physical cameras report extrinsics.
            let lidarDev = depthDevice.activePrimaryConstituent
                ?? depthDevice.constituentDevices.first(where: { $0.deviceType == .builtInWideAngleCamera })
                ?? depthDevice
            var matrixData: Data?
            if lidarDev.uniqueID != rgb.device.uniqueID {
                softLeaf("device.extrinsic.\(rgb.role.rawValue)_lidar") {
                    matrixData = AVCaptureDevice.extrinsicMatrix(from: rgb.device, to: lidarDev)
                }
            }
            if let data = matrixData, data.count >= MemoryLayout<matrix_float4x3>.size {
                var m = matrix_float4x3()
                _ = withUnsafeMutableBytes(of: &m) { data.copyBytes(to: $0) }
                let cols = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
                if cols.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) {
                    camerasDict[rgb.role.rawValue]?["extrinsic_to_lidar"] = cols.map {
                        [Double($0.x), Double($0.y), Double($0.z)]
                    }
                }
            }
        }

        let foaFlipX = snap.setup.sound.foaFlipX
        let foaFront = snap.audio.foaSourceFacingFront
        let foaSign = (foaFlipX != foaFront) ? -1 : 1
        let foaAxisNote = snap.audio.strategy == .foa
            ? "ACN/SN3D [W,Y,Z,X]; source_position=\(foaFront ? "front" : "back"); back=(W+s*X)/2, front=(W-s*X)/2, s=\(foaSign)"
            : ""

        let combinedFallback = [snap.fallbackNote, codecFallbackNote]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
        let routeInfo = AudioToolsEngine.currentRouteInfo(
            supportsFOA: snap.audio.supportsFOA,
            supportsStereo: snap.audio.supportsStereo
        )
        let micDesc = AudioToolsEngine.listeningDescription()
        let daylight = ExposureController.isDaylight(device: leadEye.device)

        let take = ActiveTake(
            bundleURL: bundleURL,
            takeDir: takeDir,
            audioDir: audioDir,
            lead: snap.lead,
            beside: beside,
            pressedHost: pressedHost,
            startShift: startShift,
            timecodeStart: tcStart,
            rotationSource: rotationSource,
            turns: turns,
            movies: movies,
            framesCSV: framesCSV,
            framesV2CSV: framesV2CSV,
            dropTracker: dropTracker,
            faceDepth: faceDepth,
            roomDepth: roomDepth,
            journal: journal,
            cameras: camerasDict,
            audioStrategy: snap.audio.strategy,
            audioStrategyLabel: snap.audio.label,
            audioIsDual: audioIsDual,
            roomAudioFirst: roomAudioFirst,
            hasAudio: hasAudio,
            audioSampleRate: observedSR,
            movAudioChannels: movAudioChannels,
            saveWAVStems: saveWAV,
            foaFlipX: foaFlipX,
            foaSourceFacingFront: foaFront,
            foaAxisNote: foaAxisNote,
            windNoiseRemoval: snap.setup.sound.windNoiseRemoval,
            microphoneDescription: micDesc,
            routeAtStart: routeInfo,
            foaWriter: foaWriter,
            frontWAV: frontWAV,
            backWAV: backWAV,
            primaryStemWriter: primaryStemWriter,
            primaryStemRole: primaryStemRole,
            fallbackNote: combinedFallback.isEmpty ? nil : combinedFallback,
            wasDaylight: daylight,
            exposureFollows: snap.setup.light.way == .follow,
            leadFPS: leadEye.want.fps,
            initWriteErrors: initWriteErrors
        )

        // Reset audio accumulators and shift baselines for a clean take.
        audioMeter.resetAccumulators()
        exposure.clearShiftBaseline()
        for eye in snap.eyes.values {
            eye.follow.slow = true
        }

        journal?.record(.partStart, tHost: pressedHost, fields: [
            "part": "take",
            "lead": snap.lead.rawValue,
            "audio_strategy": snap.audio.strategy.rawValue,
            "back_rotation": normBack,
            "rotation_from": rotationSource,
        ])

        stateLock.withLockUnchecked { $0.activeTake = take }

        if beside, snap.setup.sound.beep {
            let vol = Float(min(1, max(0, snap.setup.sound.volume)))
            let work = DispatchWorkItem { [weak self, weak take] in
                guard let self, let take, !take.isStopping,
                      self.stateLock.withLockUnchecked({ $0.activeTake === take }) else { return }
                let played = self.syncTone.playChirp(volume: vol)
                take.addChirp(tHost: played.tHostScheduled, outputLatencyS: played.outputLatencyS, label: "head")
            }
            if take.setHeadChirpWork(work) {
                sessionQueue.asyncAfter(deadline: .now() + 0.6, execute: work)
            }
        }

        AppLogger.info(
            "capture",
            "take started: lead=\(snap.lead.rawValue), rot=\(normBack)/\(normFront) (\(rotationSource)), audio=\(snap.audio.strategy.rawValue), mic=\(micDesc)"
        )
    }

    // MARK: - Media Callback Handlers

    private func handleVideoSampleBuffer(_ sb: CMSampleBuffer, from output: AVCaptureOutput, connection: AVCaptureConnection) {
        let tCallbackHost = ClockSync.hostTimeNow()
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sb)
        guard rawPTS.isNumeric else { return }

        let snap = stateLock.withLockUnchecked { s -> (
            eye: Eye?,
            lead: Role,
            primaryRole: Role,
            hasMultiple: Bool,
            setup: Setup,
            orientation: UIInterfaceOrientation,
            take: ActiveTake?,
            shedLevel: Int,
            focusPoint: CGPoint,
            faceDepth: CVPixelBuffer?,
            roomDepth: CVPixelBuffer?,
            lensSmudged: Bool,
            gen: UInt64,
            audioStrategy: Setup.Sound.Strategy,
            lastStereo: AVAudioSession.StereoOrientation?
        ) in
            let found = s.eyes.values.first { $0.out === output }
            let primary = Self.primaryPreviewRole(lead: s.lead, setup: s.setup, eyes: s.eyes)
            let faceAge = tCallbackHost - s.latestFaceDepthHost
            let freshFace = (s.latestFaceDepthHost > 0 && faceAge >= -0.05 && faceAge <= Self.maxLiveDepthAgeSeconds)
                ? s.latestFaceDepth
                : nil
            let roomAge = tCallbackHost - s.latestRoomDepthHost
            let freshRoom = (s.latestRoomDepthHost > 0 && roomAge >= -0.05 && roomAge <= Self.maxLiveDepthAgeSeconds)
                ? s.latestRoomDepth
                : nil
            return (
                found, s.lead, primary, s.eyes.count > 1, s.setup, s.orientation,
                s.activeTake, s.thermalShedLevel, s.focusPoint,
                freshFace, freshRoom, s.latestPressure.lensSmudged,
                s.openGeneration, s.audio.strategy, s.lastStereoOrientation
            )
        }
        guard let eye = snap.eye else { return }
        let role = eye.role
        let isLead = (role == snap.lead)
        let beside = (snap.lead == .room)

        let hostPTS = clockSync.convertToHost(rawPTS)
        let hostPTSMicro = CMTimeConvertScale(hostPTS, timescale: 1_000_000, method: .roundHalfAwayFromZero)
        let tHost = hostPTSMicro.seconds
        let tRawPTS = rawPTS.seconds
        guard tHost.isFinite else { return }

        if isLead {
            _ = clockSync.recordAnchorIfDue()
        }

        let pb = CMSampleBufferGetImageBuffer(sb)
        let observedFD = CMSampleBufferGetFormatDescription(sb)
        let colorDesc: ColorDescriptor = {
            if let pb {
                return ColorDescriptor.inspect(pixelBuffer: pb, hint: eye.colorHint, formatDescription: observedFD)
            }
            if let observedFD {
                return ColorDescriptor.inspect(formatDescription: observedFD, hint: eye.colorHint)
            }
            return .rec709BGRA
        }()
        let stillCurrent = stateLock.withLockUnchecked { s -> Bool in
            guard s.openGeneration == snap.gen else { return false }
            s.cachedColor[role] = colorDesc
            if let observedFD { s.cachedFormatDesc[role] = observedFD }
            return true
        }
        guard stillCurrent else { return }

        // Zero-copy push to LiveFrameHub (respects `beside && setup.screen.me`).
        let backRot = TurnMath.backRotation(interfaceOrientation: snap.orientation)
        let displayRot = role.isFront ? TurnMath.frontRotation(fromBack: backRot) : backRot
        // Only attach LiDAR depth when the eye shares `builtInLiDARDepthCamera` (matching FOV/UVs).
        let matchingDepth: CVPixelBuffer? = role.isFront
            ? snap.faceDepth
            : (eye.device.deviceType == .builtInLiDARDepthCamera ? snap.roomDepth : nil)
        if let pb, stateLock.withLockUnchecked({ $0.openGeneration == snap.gen }) {
            if role == snap.primaryRole {
                let firstFrameAsked: Double? = stateLock.withLockUnchecked { s in
                    guard s.openGeneration == snap.gen, s.loggedFirstFrameGen != snap.gen else { return nil }
                    s.loggedFirstFrameGen = snap.gen
                    return s.openAskedHost > 0 ? s.openAskedHost : nil
                }
                if let asked = firstFrameAsked {
                    let ms = Int(((tCallbackHost - asked) * 1000).rounded())
                    AppLogger.info(
                        "capture",
                        "first frame in \(ms) ms (\(role.rawValue)): \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) \(colorDesc.space.rawValue) \(colorDesc.bitDepth)-bit \(colorDesc.pixelFormatFourCC)"
                    )
                }
                frameHub.pushPrimary(
                    pb,
                    color: colorDesc,
                    tHost: tHost,
                    isFront: role.isFront,
                    sensorRotationDeg: displayRot,
                    depth: matchingDepth,
                    confidence: nil
                )
            } else if snap.hasMultiple, snap.shedLevel < 3 {
                frameHub.pushSecondary(
                    pb,
                    color: colorDesc,
                    tHost: tHost,
                    isFront: role.isFront,
                    sensorRotationDeg: displayRot
                )
            }
        }

        // Smooth exposure follow step in unified host clock.
        eye.follow.step(tHost: tHost)

        // Optional live flicker analysis on lead camera on a dedicated .userInitiated serial queue.
        // Allows a small bounded backlog so periodic ~10 Hz FFT emits don't drop adjacent 240 fps
        // frames (preserving uniform-grid phase) while capping retained CVPixelBuffers.
        if isLead, flickerAnalyzer.isActive, let pb {
            let nominalFPS = eye.want.fps
            let ticket = flickerState.withLock { st -> (enqueued: Bool, resetBeforeIngest: Bool) in
                guard st.inFlight < Self.maxFlickerInFlight else {
                    st.dropped = true
                    return (false, false)
                }
                let gapReset = nominalFPS >= 100
                    && st.lastTHost > 0
                    && (tHost - st.lastTHost) > (1.5 / nominalFPS)
                let needsReset = st.dropped || gapReset
                st.dropped = false
                st.lastTHost = tHost
                st.inFlight += 1
                return (true, needsReset)
            }
            if ticket.enqueued {
                var sysFlicker = false
                if #available(iOS 27.0, *), ShippedAPI.exposureSignals {
                    sysFlicker = eye.device.activeExposureSignals.contains(.flicker)
                }
                let sysFlickerFlag = sysFlicker
                let readoutS = eye.readout.seconds
                let resetBefore = ticket.resetBeforeIngest
                let fa = flickerAnalyzer
                flickerQueue.async { [weak self] in
                    defer {
                        self?.flickerState.withLock { $0.inFlight = max(0, $0.inFlight - 1) }
                    }
                    guard fa.isActive else { return }
                    if resetBefore {
                        fa.reset()
                    }
                    if let reading = fa.ingest(
                        pixelBuffer: pb,
                        tHost: tHost,
                        readoutSeconds: readoutS,
                        systemFlickerSignal: sysFlickerFlag
                    ) {
                        self?.onFlicker?(reading)
                    }
                }
            }
        }

        // Throttled face stillness analysis (front camera); use gravity so orientation lock works.
        if role == .face, isLead, let pb {
            let minInterval = snap.take == nil ? 0.2 : 0.5
            let shouldAnalyze = stateLock.withLockUnchecked { s -> Bool in
                guard s.openGeneration == snap.gen,
                      tHost - s.lastFaceAnalyzeHost >= minInterval else { return false }
                s.lastFaceAnalyzeHost = tHost
                return true
            }
            if shouldAnalyze {
                let faceRot = TurnMath.frontRotation(fromBack: resolvedBackRotation(fallback: snap.orientation))
                faceMonitor.analyze(pb, at: tHost, rotationDeg: faceRot) { [weak self] reading in
                    self?.handleFaceReading(reading, at: tHost)
                }
            }
        }

        // Write frame & CSVs when recording.
        var didShiftThisFrame = false
        if let take = snap.take, let movie = take.movies[role] {
            if !isLead, snap.shedLevel >= 2 {
                take.markThermalShed(role.rawValue)
                take.dropTracker.recordDrop(
                    stream: role.rawValue,
                    kind: .thermalShed,
                    tHost: tHost,
                    tRawPTS: tRawPTS,
                    reason: "thermal_shed",
                    reasonInfo: "level=\(snap.shedLevel)"
                )
            } else if let writeSB = MovieWriter.retimedSampleBuffer(sb, pts: hostPTSMicro) {
                switch movie.appendVideo(writeSB) {
                case .appended(let frameIndex):
                    let (_, seq) = take.dropTracker.recordWritten(
                        stream: role.rawValue,
                        tHost: tHost,
                        tRawPTS: tRawPTS,
                        nominalFPS: eye.want.fps
                    )
                    didShiftThisFrame = recordFrameMetadata(
                        take: take,
                        eye: eye,
                        sb: sb,
                        connection: connection,
                        colorDesc: colorDesc,
                        frameIndex: frameIndex,
                        seq: seq,
                        rawPTS: rawPTS,
                        tHost: tHost,
                        tRawPTS: tRawPTS,
                        tCallbackHost: tCallbackHost,
                        depthBuffer: matchingDepth,
                        focusPoint: snap.focusPoint,
                        warnOnShift: snap.setup.light.warnOnShift
                    )
                    if isLead, take.shouldCheckpoint(at: tHost) {
                        take.journal?.record(.checkpoint, tHost: tHost, fields: [
                            "part": "take",
                            "frames": frameIndex + 1,
                        ])
                    }
                case .notReady:
                    take.dropTracker.recordDrop(
                        stream: role.rawValue,
                        kind: .writerNotReady,
                        tHost: tHost,
                        tRawPTS: tRawPTS,
                        reason: "writer_not_ready"
                    )
                case .failed(let msg):
                    take.dropTracker.recordDrop(
                        stream: role.rawValue,
                        kind: .writerNotReady,
                        tHost: tHost,
                        tRawPTS: tRawPTS,
                        reason: "append_failed",
                        reasonInfo: msg
                    )
                    if movie.isTerminallyFailed {
                        let detail = movie.lastError?.localizedDescription ?? msg
                        if take.latchTerminalMovieFailure(role: role, message: detail) {
                            AppLogger.error("capture", "terminal writer failure on \(role.rawValue).mov: \(detail)")
                            onTrouble?(.recordingFailed(detail: "Recording failed (\(role.rawValue).mov): \(detail)"))
                        }
                    }
                }
            } else {
                AppLogger.warn("capture", "retimedSampleBuffer returned nil for \(role.rawValue); dropping frame")
                take.dropTracker.recordDrop(
                    stream: role.rawValue,
                    kind: .writerNotReady,
                    tHost: tHost,
                    tRawPTS: tRawPTS,
                    reason: "retime_failed"
                )
            }
        }

        // Throttled ~6 Hz `CameraReading` emission for lead camera.
        if isLead {
            let shouldEmit = stateLock.withLockUnchecked { s -> Bool in
                guard s.openGeneration == snap.gen,
                      tCallbackHost - s.lastReadingEmitHost >= 0.16 else { return false }
                s.lastReadingEmitHost = tCallbackHost
                return true
            }
            if shouldEmit {
                let reading = buildCameraReading(
                    eye: eye,
                    connection: connection,
                    colorDesc: colorDesc,
                    tHost: tHost,
                    depthBuffer: matchingDepth,
                    focusPoint: snap.focusPoint
                )
                let stored = stateLock.withLockUnchecked { s -> Bool in
                    guard s.openGeneration == snap.gen else { return false }
                    s.latestReading = reading
                    return true
                }
                if stored {
                    onReading?(reading)
                }
                if stored, snap.take == nil,
                   snap.audioStrategy == .directional,
                   snap.setup.sound.polar == .stereo {
                    let gravBackRot = resolvedBackRotation(fallback: snap.orientation)
                    if Self.stereoOrientation(forBackRotation: gravBackRot) != snap.lastStereo {
                        sessionQueue.async { [weak self] in
                            guard let self, !self.isRecording else { return }
                            self.applyStereoInputOrientationOnQueue(backRotation: gravBackRot)
                        }
                    }
                }
            }

            // Throttled ~4 Hz live coach signal during recording.
            if let take = snap.take, !beside {
                let emitCoach = stateLock.withLockUnchecked { s -> Bool in
                    guard tCallbackHost - s.lastCoachEmitHost >= 0.25 else { return false }
                    s.lastCoachEmitHost = tCallbackHost
                    return true
                }
                if emitCoach {
                    let sig: CoachEngine.Signal?
                    if didShiftThisFrame, snap.setup.light.warnOnShift {
                        sig = .exposureShifted
                    } else if snap.shedLevel >= 2 {
                        sig = .thermalWarm
                    } else if snap.lensSmudged {
                        sig = .lensSmudged
                    } else {
                        switch take.judge.currentFault {
                        case .fast: sig = .slower
                        case .dark: sig = .moreLight
                        case .close: sig = .stepBack
                        case .blind: sig = .moreTexture
                        case nil: sig = nil
                        }
                    }
                    onCoachSignal?(sig)
                }
            }
        }
    }

    private func recordFrameMetadata(
        take: ActiveTake,
        eye: Eye,
        sb: CMSampleBuffer,
        connection: AVCaptureConnection,
        colorDesc: ColorDescriptor,
        frameIndex: Int,
        seq: Int,
        rawPTS: CMTime,
        tHost: Double,
        tRawPTS: Double,
        tCallbackHost: Double,
        depthBuffer: CVPixelBuffer?,
        focusPoint: CGPoint,
        warnOnShift: Bool
    ) -> Bool {
        let d = eye.device
        let role = eye.role
        let exif = CMGetAttachment(sb, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil) as? [String: Any]
        let exifExp = (exif?["ExposureTime"] as? NSNumber)?.doubleValue
        let exifISO = (exif?["ISOSpeedRatings"] as? [NSNumber])?.first?.doubleValue

        let devExp = d.exposureDuration.isNumeric ? d.exposureDuration.seconds : 0
        let exposureS = (exifExp.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? devExp
        let exactISO = Double(eye.follow.iso(at: tHost) ?? d.iso)
        let isoForV1 = (exifISO.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? exactISO

        var intrinsics = matrix_float3x3()
        if let data = CMGetAttachment(sb, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            _ = withUnsafeMutableBytes(of: &intrinsics) { data.copyBytes(to: $0) }
        }
        let fx = Double(intrinsics.columns.0.x)
        let fy = Double(intrinsics.columns.1.y)
        let cx = Double(intrinsics.columns.2.x)
        let cy = Double(intrinsics.columns.2.y)

        let lensPos = d.lensPosition
        let aperture = Double(d.lensAperture)
        let evOffset = Double(d.exposureTargetOffset)
        let wbInfo = ExposureController.temperatureAndTint(for: d)
        let wb = wbInfo.gains
        let stabMode = connection.activeVideoStabilizationMode.rawValue
        let locks = currentLockFlags(for: eye)

        if take.recordFirstFrameIfNeeded(
            role: role,
            color: colorDesc,
            stabMode: stabMode,
            aeLocked: locks.ae,
            awbLocked: locks.awb,
            afLocked: locks.af,
            apertureLocked: locks.ap
        ), role == take.lead {
            let latencyMs = Int((tCallbackHost - take.pressedHost) * 1000)
            AppLogger.info("capture", "first \(role.rawValue) frame saved \(latencyMs) ms after press (\(colorDesc.space.rawValue), \(colorDesc.pixelFormatFourCC))")
        }

        // Exposure-shift detection while locked (suppressed during intentional face re-find).
        var expShifted = false
        if (locks.ae || locks.awb), !take.isRefinding {
            if !exposure.hasShiftBaseline(camera: role.rawValue) {
                exposure.armShiftBaseline(camera: role.rawValue, iso: exactISO, exposureS: exposureS, wb: wb, tHost: tHost)
            } else {
                expShifted = exposure.isShifted(
                    camera: role.rawValue,
                    iso: exactISO,
                    exposureS: exposureS,
                    wb: wb,
                    aeLocked: locks.ae,
                    awbLocked: locks.awb
                )
                if let ev = exposure.checkShift(
                    camera: role.rawValue,
                    tHost: tHost,
                    iso: exactISO,
                    exposureS: exposureS,
                    wb: wb,
                    aeLocked: locks.ae,
                    awbLocked: locks.awb
                ) {
                    take.addExposureShift(ev)
                    AppLogger.warn("capture", "exposure shift on \(ev.camera): \(ev.detail)")
                    if warnOnShift {
                        onExposureShift?(ev)
                        onCoachSignal?(.exposureShifted)
                    }
                }
            }
        }

        // 1) Frozen v1 `take/frames.csv` — exact 14 columns (`WitnessCSV.frames`).
        take.framesCSV.appendRow([
            role.rawValue,
            "\(frameIndex)",
            WitnessCSV.fmt(tHost, decimals: 6),
            WitnessCSV.fmt(exposureS, decimals: 8),
            WitnessCSV.fmt(isoForV1, decimals: 2),
            WitnessCSV.fmt(lensPos, decimals: 5),
            WitnessCSV.fmt(fx, decimals: 4),
            WitnessCSV.fmt(fy, decimals: 4),
            WitnessCSV.fmt(cx, decimals: 4),
            WitnessCSV.fmt(cy, decimals: 4),
            WitnessCSV.fmt(exactISO, decimals: 3),
            WitnessCSV.fmt(wb.x, decimals: 5),
            WitnessCSV.fmt(wb.y, decimals: 5),
            WitnessCSV.fmt(wb.z, decimals: 5),
        ])

        // 2) Additive v2.1 `take/frames_v2.csv` — exact 36 columns (`WitnessCSV.framesV2`).
        let rawDur = CMSampleBufferGetDuration(sb)
        let durS = (rawDur.isNumeric && rawDur.seconds > 0) ? rawDur.seconds : (1.0 / max(1.0, eye.want.fps))
        let focusEst = LensCalibrationEngine.estimateFocusDistanceM(
            lensPosition: lensPos,
            minFocusDistanceMM: max(0, d.minimumFocusDistance),
            depthBuffer: depthBuffer,
            focusPoint: focusPoint
        )
        let tc = clockSync.formattedTimecode(atHost: tHost, fps: eye.want.fps)
        take.framesV2CSV.appendRow([
            role.rawValue,
            "\(frameIndex)",
            "\(seq)",
            WitnessCSV.fmt(tHost, decimals: 6),
            WitnessCSV.fmt(tRawPTS, decimals: 6),
            "\(rawPTS.value)",
            "\(rawPTS.timescale)",
            WitnessCSV.fmt(durS, decimals: 6),
            WitnessCSV.fmt(tCallbackHost, decimals: 6),
            WitnessCSV.fmt(exposureS, decimals: 8),
            WitnessCSV.fmt(exactISO, decimals: 3),
            WitnessCSV.fmt(aperture, decimals: 3),
            WitnessCSV.fmt(lensPos, decimals: 5),
            WitnessCSV.fmtOpt(focusEst.metres, decimals: 4),
            focusEst.source,
            WitnessCSV.fmt(wb.x, decimals: 5),
            WitnessCSV.fmt(wb.y, decimals: 5),
            WitnessCSV.fmt(wb.z, decimals: 5),
            WitnessCSV.fmt(wbInfo.kelvin, decimals: 1),
            WitnessCSV.fmt(wbInfo.tint, decimals: 2),
            WitnessCSV.fmt(evOffset, decimals: 3),
            WitnessCSV.fmt(fx, decimals: 4),
            WitnessCSV.fmt(fy, decimals: 4),
            WitnessCSV.fmt(cx, decimals: 4),
            WitnessCSV.fmt(cy, decimals: 4),
            "\(stabMode)",
            locks.ae ? "1" : "0",
            locks.awb ? "1" : "0",
            locks.af ? "1" : "0",
            expShifted ? "1" : "0",
            WitnessCSV.fmtOpt(eye.readout.seconds, decimals: 6),
            eye.readout.axis,
            "\(eye.readout.sign)",
            colorDesc.space.rawValue,
            colorDesc.range.rawValue,
            tc,
        ])

        // 3) Live take-quality judge on lead camera (phone front/back).
        if role == take.lead, !take.beside {
            let dims = CMSampleBufferGetFormatDescription(sb).map(CMVideoFormatDescriptionGetDimensions)
            let widthPx = Double(dims?.width ?? Int32(eye.want.width))
            let maxISO = Double(d.activeFormat.maxISO)
            let underStops = (d.iso >= d.activeFormat.maxISO * 0.98) ? max(0, -evOffset) : 0
            let turning = sensors?.turning(at: tHost) ?? 0
            take.judge.recordFrame(
                tHost: tHost,
                turningRadS: turning,
                exposureS: exposureS,
                focalPx: fx,
                widthPx: widthPx,
                iso: exactISO,
                maxISO: maxISO,
                underexposedStops: underStops,
                lost: false,
                blind: false
            )
        }

        return expShifted
    }

    private func handleAudioSampleBuffer(_ sb: CMSampleBuffer, isSecondary: Bool) {
        let tCallbackHost = ClockSync.hostTimeNow()
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sb)
        guard rawPTS.isNumeric else { return }
        let hostPTS = clockSync.convertToHost(rawPTS)
        let tHost = hostPTS.seconds
        guard tHost.isFinite else { return }

        guard let decoded = pcmConverter.decode(sb), decoded.frameCount > 0, decoded.channelCount > 0 else {
            return
        }

        let snap = stateLock.withLockUnchecked { s -> (
            audio: AudioRuntime,
            setup: Setup,
            take: ActiveTake?,
            needsMeterReconfig: Bool,
            prompterListening: Bool
        ) in
            if s.audio.strategy != .foa || decoded.channelCount >= 4 {
                s.audio.lastHeardHost = tCallbackHost
            }
            if decoded.sampleRate.isFinite, decoded.sampleRate > 0 {
                s.audio.observedSampleRate = decoded.sampleRate
            }
            var reconfig = false
            if !isSecondary {
                s.audio.observedChannels = decoded.channelCount
                if s.activeTake == nil {
                    let targetChannels: Int?
                    switch s.audio.strategy {
                    case .directional:
                        targetChannels = (decoded.channelCount == 2) ? 2 : 1
                    case .external:
                        targetChannels = max(1, min(16, decoded.channelCount))
                    default:
                        targetChannels = nil
                    }
                    if let targetChannels, s.audio.configuredMeterChannels != targetChannels {
                        reconfig = true
                    }
                }
            }
            return (s.audio, s.setup, s.activeTake, reconfig, s.isPrompterListening)
        }

        if snap.needsMeterReconfig {
            configureAudioMeter(for: snap.audio, side: snap.setup.sound.side)
        }

        let audioCB = onAudioSample
        let take = snap.take
        let leadMovie = take.flatMap { $0.movies[$0.lead] }

        switch snap.audio.strategy {
        case .foa:
            guard !isSecondary else { return }
            if decoded.channelCount < 4 {
                // Route switched to a mono/stereo input while configured for FOA: keep metering
                // and write a mono/stereo fallback during an active take, while recording drops
                // and flagging the take instead of silently losing audio.
                guard let frontFallback = decoded.channels.first else { return }
                let backFallback = decoded.channels.count >= 2 ? decoded.channels[1] : frontFallback
                audioMeter.process(
                    planar: [frontFallback, backFallback],
                    tHost: tHost,
                    sampleRate: decoded.sampleRate
                )
                pushAudioMeterIfDue(at: tHost, now: tCallbackHost)

                let wantAudioCB = audioCB != nil && (take != nil || snap.prompterListening)
                let frontSB = (take != nil || wantAudioCB)
                    ? PCMConverter.makeMonoSampleBuffer(frontFallback, sampleRate: decoded.sampleRate, pts: hostPTS)
                    : nil
                if let frontSB, let audioCB, wantAudioCB {
                    audioCB(frontSB, tHost)
                }

                if let take {
                    let tRaw = rawPTS.seconds
                    take.dropTracker.recordDrop(
                        stream: "audio_foa",
                        kind: .captureDrop,
                        tHost: tHost,
                        tRawPTS: tRaw,
                        reason: "foa_channel_mismatch",
                        reasonInfo: "channels=\(decoded.channelCount)"
                    )
                    let msg = "foa_4ch: received \(decoded.channelCount)-channel audio during FOA capture; wrote mono/stereo fallback"
                    if take.recordExtraWriteError(msg) {
                        AppLogger.warn("capture", msg)
                    }
                    if Self.checkTakeAudioSampleRate(decoded.sampleRate, take: take, stream: "audio_foa", tHost: tHost, tRawPTS: tRaw) {
                        take.frontWAV?.append(mono: frontFallback, tHost: tHost)
                        take.backWAV?.append(mono: backFallback, tHost: tHost)
                        if let leadMovie {
                            let backSB = decoded.channels.count >= 2
                                ? PCMConverter.makeMonoSampleBuffer(backFallback, sampleRate: decoded.sampleRate, pts: hostPTS)
                                : frontSB
                            let frontTrack = take.roomAudioFirst ? 1 : 0
                            let backTrack = take.roomAudioFirst ? 0 : 1
                            Self.appendAudioTracked(leadMovie, sb: backSB, trackIndex: backTrack, stream: "audio_back", take: take, pts: hostPTS, tHost: tHost, tRawPTS: tRaw)
                            Self.appendAudioTracked(leadMovie, sb: frontSB, trackIndex: frontTrack, stream: "audio_front", take: take, pts: hostPTS, tHost: tHost, tRawPTS: tRaw)
                        }
                    }
                }
                return
            }
            let flipX = take?.foaFlipX ?? snap.setup.sound.foaFlipX
            let facingFront = take?.foaSourceFacingFront ?? snap.audio.foaSourceFacingFront
            // Decode virtual cardioids during IDLE preview too so the live FOA meter is always alive!
            guard let cardioids = PCMConverter.decodeFOACardioids(
                channels: decoded.channels,
                flipX: flipX,
                sourceFacingFront: facingFront
            ) else { return }

            audioMeter.process(
                planar: [cardioids.front, cardioids.back],
                tHost: tHost,
                sampleRate: decoded.sampleRate
            )
            pushAudioMeterIfDue(at: tHost, now: tCallbackHost)

            let wantAudioCB = audioCB != nil && (take != nil || snap.prompterListening)
            let frontSB = (take != nil || wantAudioCB)
                ? PCMConverter.makeMonoSampleBuffer(cardioids.front, sampleRate: decoded.sampleRate, pts: hostPTS)
                : nil
            if let frontSB, let audioCB, wantAudioCB {
                audioCB(frontSB, tHost)
            }

            if let take,
               Self.checkTakeAudioSampleRate(decoded.sampleRate, take: take, stream: "audio_foa", tHost: tHost, tRawPTS: rawPTS.seconds) {
                if let foaWriter = take.foaWriter {
                    let four = decoded.channelCount == 4 ? decoded.channels : Array(decoded.channels.prefix(4))
                    foaWriter.append(planar: four, tHost: tHost)
                    accumulateFOAStats(four, into: take)
                }
                take.frontWAV?.append(mono: cardioids.front, tHost: tHost)
                take.backWAV?.append(mono: cardioids.back, tHost: tHost)

                if let leadMovie {
                    let backSB = PCMConverter.makeMonoSampleBuffer(cardioids.back, sampleRate: decoded.sampleRate, pts: hostPTS)
                    let frontTrack = take.roomAudioFirst ? 1 : 0
                    let backTrack = take.roomAudioFirst ? 0 : 1
                    let tRaw = rawPTS.seconds
                    Self.appendAudioTracked(leadMovie, sb: backSB, trackIndex: backTrack, stream: "audio_back", take: take, pts: hostPTS, tHost: tHost, tRawPTS: tRaw)
                    Self.appendAudioTracked(leadMovie, sb: frontSB, trackIndex: frontTrack, stream: "audio_front", take: take, pts: hostPTS, tHost: tHost, tRawPTS: tRaw)
                }
            }

        case .ports:
            let isRoom = !isSecondary
            let mono = decoded.channels[0]
            audioMeter.process(
                channelID: isRoom ? "back" : "front",
                samples: mono,
                tHost: tHost,
                sampleRate: decoded.sampleRate
            )
            pushAudioMeterIfDue(at: tHost, now: tCallbackHost)

            if !isRoom || !snap.audio.hasSecondary {
                audioCB?(sb, tHost)
            }

            if let take,
               Self.checkTakeAudioSampleRate(
                   decoded.sampleRate,
                   take: take,
                   stream: isRoom ? "audio_back" : "audio_front",
                   tHost: tHost,
                   tRawPTS: rawPTS.seconds
               ) {
                if isRoom {
                    take.backWAV?.append(mono: mono, tHost: tHost)
                } else {
                    take.frontWAV?.append(mono: mono, tHost: tHost)
                }
                if let leadMovie {
                    let trackIdx = !take.audioIsDual ? 0 : (isRoom == take.roomAudioFirst ? 0 : 1)
                    let outSB = makeFittedAudioBuffer(sb: sb, decoded: decoded.channels, sampleRate: decoded.sampleRate, pts: hostPTS, targetChannels: 1)
                    Self.appendAudioTracked(
                        leadMovie,
                        sb: outSB,
                        trackIndex: trackIdx,
                        stream: isRoom ? "audio_back" : "audio_front",
                        take: take,
                        pts: hostPTS,
                        tHost: tHost,
                        tRawPTS: rawPTS.seconds
                    )
                }
            }

        case .stereo, .directional, .external, .auto:
            guard !isSecondary else { return }
            audioMeter.process(planar: decoded.channels, tHost: tHost, sampleRate: decoded.sampleRate)
            pushAudioMeterIfDue(at: tHost, now: tCallbackHost)
            audioCB?(sb, tHost)

            if let take,
               Self.checkTakeAudioSampleRate(decoded.sampleRate, take: take, stream: "audio_main", tHost: tHost, tRawPTS: rawPTS.seconds) {
                if let stem = take.primaryStemWriter {
                    if decoded.channels.count == stem.channels {
                        stem.append(planar: decoded.channels, tHost: tHost)
                    } else if let first = decoded.channels.first {
                        var fitted = Array(decoded.channels.prefix(stem.channels))
                        while fitted.count < stem.channels { fitted.append(first) }
                        stem.append(planar: fitted, tHost: tHost)
                    }
                }
                if let leadMovie, let targetCh = take.movAudioChannels.first, targetCh > 0 {
                    let outSB = makeFittedAudioBuffer(
                        sb: sb,
                        decoded: decoded.channels,
                        sampleRate: decoded.sampleRate,
                        pts: hostPTS,
                        targetChannels: targetCh
                    )
                    Self.appendAudioTracked(
                        leadMovie,
                        sb: outSB,
                        trackIndex: 0,
                        stream: "audio_main",
                        take: take,
                        pts: hostPTS,
                        tHost: tHost,
                        tRawPTS: rawPTS.seconds
                    )
                }
            }
        }
    }

    private static func checkTakeAudioSampleRate(
        _ sampleRate: Double,
        take: ActiveTake,
        stream: String,
        tHost: Double,
        tRawPTS: Double
    ) -> Bool {
        if sampleRate.isFinite, sampleRate > 0, abs(sampleRate - take.audioSampleRate) < 1.0 {
            return true
        }
        let gotLabel = (sampleRate.isFinite && sampleRate > 0) ? "\(Int(sampleRate.rounded()))" : "invalid"
        let expectedLabel = "\(Int(take.audioSampleRate.rounded()))"
        take.dropTracker.recordDrop(
            stream: stream,
            kind: .captureDrop,
            tHost: tHost,
            tRawPTS: tRawPTS,
            reason: "audio_sample_rate_mismatch",
            reasonInfo: "got=\(gotLabel),expected=\(expectedLabel)"
        )
        let msg = "\(stream): sample rate changed mid-take (\(expectedLabel) Hz -> \(gotLabel) Hz); skipped mismatched buffers to avoid corrupting stems or .mov"
        if take.recordExtraWriteError(msg) {
            AppLogger.warn("capture", msg)
        }
        return false
    }

    private static func appendAudioTracked(
        _ movie: MovieWriter,
        sb: CMSampleBuffer?,
        trackIndex: Int,
        stream: String,
        take: ActiveTake,
        pts: CMTime,
        tHost: Double,
        tRawPTS: Double
    ) {
        guard let firstPTS = movie.firstPTS, CMTimeCompare(pts, firstPTS) >= 0 else { return }
        guard let sb else {
            take.dropTracker.recordDrop(
                stream: stream,
                kind: .writerNotReady,
                tHost: tHost,
                tRawPTS: tRawPTS,
                reason: "audio_retime_failed"
            )
            return
        }
        if movie.appendAudio(sb, trackIndex: trackIndex) {
            take.dropTracker.recordWritten(stream: stream, tHost: tHost, tRawPTS: tRawPTS)
        } else {
            take.dropTracker.recordDrop(
                stream: stream,
                kind: .writerNotReady,
                tHost: tHost,
                tRawPTS: tRawPTS,
                reason: "audio_append_failed"
            )
        }
    }

    private func makeFittedAudioBuffer(
        sb: CMSampleBuffer,
        decoded: [[Float]],
        sampleRate: Double,
        pts: CMTime,
        targetChannels: Int
    ) -> CMSampleBuffer? {
        if decoded.count == targetChannels {
            guard let retimed = MovieWriter.retimedSampleBuffer(sb, pts: pts) else {
                AppLogger.warn("capture", "retimedSampleBuffer returned nil for audio; dropping buffer")
                return nil
            }
            return retimed
        }
        if targetChannels == 1, let first = decoded.first {
            return PCMConverter.makeMonoSampleBuffer(first, sampleRate: sampleRate, pts: pts)
        }
        guard !decoded.isEmpty else { return nil }
        var fitted = Array(decoded.prefix(targetChannels))
        while fitted.count < targetChannels {
            fitted.append(decoded[0])
        }
        return PCMConverter.makeSampleBuffer(channels: fitted, sampleRate: sampleRate, pts: pts, as24BitInt: false)
    }

    private func accumulateFOAStats(_ channels: [[Float]], into take: ActiveTake) {
        var peak = take.foaPeakLinear
        var sumSq = take.foaSumSquares
        var count = take.foaSampleCount
        var clipped = take.foaClippedSamples
        let thresh = Self.clipThresholdLinear
        for ch in channels {
            for v in ch {
                let a = abs(v)
                if a > peak { peak = a }
                if a >= thresh { clipped += 1 }
                sumSq += Double(v) * Double(v)
            }
            count += Int64(ch.count)
        }
        take.foaPeakLinear = peak
        take.foaSumSquares = sumSq
        take.foaSampleCount = count
        take.foaClippedSamples = clipped
    }

    private func pushAudioMeterIfDue(at tHost: Double, now: Double) {
        let should = stateLock.withLockUnchecked { s -> Bool in
            guard now - s.lastMeterPushHost >= 0.03 else { return false }
            s.lastMeterPushHost = now
            return true
        }
        if should {
            meterHub.pushAudio(audioMeter.snapshot(at: tHost))
        }
    }

    private func handleFaceReading(_ reading: FaceStillnessMonitor.Reading, at tHost: Double) {
        onStillFace?(reading)

        let snap = stateLock.withLockUnchecked {
            (take: $0.activeTake, setup: $0.setup, leadEye: $0.eyes[$0.lead], aeafLocked: $0.aeafLocked, smudged: $0.latestPressure.lensSmudged)
        }

        if let take = snap.take {
            take.judge.setFaceWidth(reading.faceRect.map { Double($0.width) } ?? 0)
            guard snap.setup.light.way == .held,
                  snap.setup.light.focus == .auto,
                  !snap.aeafLocked,
                  let face = reading.faceRect,
                  reading.stillSeconds >= 1.0,
                  let leadEye = snap.leadEye,
                  leadEye.role == .face,
                  take.evaluateFaceRefind(face: face, tHost: tHost) else {
                return
            }
            let elapsed = take.movies[take.lead]?.durationSeconds ?? 0
            let refindAll = elapsed < 20.0
            AppLogger.info("capture", "subject moved to new distance; re-finding \(refindAll ? "exposure+focus" : "focus")")
            Task { [weak self, weak take] in
                guard let self, let take else { return }
                defer { take.isRefinding = false }
                let isStillActive: () -> Bool = {
                    self.session != nil && self.stateLock.withLockUnchecked { $0.activeTake === take }
                }
                if refindAll {
                    let started = await self.runOnSessionQueueValue { () -> Bool in
                        guard isStillActive() else { return false }
                        self.exposure.apply(light: snap.setup.light, to: leadEye.device, fps: leadEye.want.fps, controlExposure: true)
                        return true
                    }
                    guard started else { return }
                    let refindGen = self.stateLock.withLockUnchecked { $0.openGeneration }
                    await self.settleDevice(leadEye.device, waitForFocus: true, expectedGeneration: refindGen, minAttempts: 3)
                    guard self.stateLock.withLockUnchecked({ $0.activeTake === take }) else { return }
                    let target = self.leadTargetShutter(leadEye, light: snap.setup.light)
                    await self.lockDeviceAsync(leadEye.device, targetShutter: target, aperture: snap.setup.light.aperture, onlyForTake: take)
                    await self.runOnSessionQueueVoid {
                        guard isStillActive() else { return }
                        self.exposure.clearShiftBaseline(camera: leadEye.role.rawValue)
                    }
                } else {
                    let started = await self.runOnSessionQueueValue { () -> Bool in
                        guard isStillActive(),
                              leadEye.device.isFocusModeSupported(.continuousAutoFocus),
                              (try? leadEye.device.lockForConfiguration()) != nil else { return false }
                        defer { leadEye.device.unlockForConfiguration() }
                        softLeaf("refind.af.continuous") { leadEye.device.focusMode = .continuousAutoFocus }
                        return true
                    }
                    guard started else { return }
                    let refindGen = self.stateLock.withLockUnchecked { $0.openGeneration }
                    await self.settleDevice(leadEye.device, waitForFocus: true, expectedGeneration: refindGen, minAttempts: 3)
                    await self.runOnSessionQueueVoid {
                        guard isStillActive(),
                              leadEye.device.isFocusModeSupported(.locked),
                              (try? leadEye.device.lockForConfiguration()) != nil else { return }
                        defer { leadEye.device.unlockForConfiguration() }
                        softLeaf("refind.af.lock") { leadEye.device.focusMode = .locked }
                    }
                }
            }
            return
        }

        // Idle framing/lighting coach hint.
        var isDark = false
        if let eye = snap.leadEye, !eye.device.isAdjustingExposure {
            let d = eye.device
            let expS = d.exposureDuration.isNumeric ? d.exposureDuration.seconds : 0
            let target = max(1e-6, snap.setup.light.seconds(eye.want.fps))
            let off = min(0.0, Double(d.exposureTargetOffset.isFinite ? d.exposureTargetOffset : 0))
            let needed = Double(d.iso) * expS / target * pow(2.0, -off)
            isDark = needed > min(1600.0, Double(d.activeFormat.maxISO))
        }
        let sig: CoachEngine.Signal?
        if snap.smudged {
            sig = .lensSmudged
        } else if isDark {
            sig = .moreLight
        } else if let face = reading.faceRect, face.width > 0.6 {
            sig = .stepBack
        } else {
            sig = nil
        }
        onCoachSignal?(sig)
    }

    // MARK: - Metadata Builders

    private func buildCameraReading(
        eye: Eye,
        connection: AVCaptureConnection,
        colorDesc: ColorDescriptor,
        tHost: Double,
        depthBuffer: CVPixelBuffer?,
        focusPoint: CGPoint
    ) -> CameraReading {
        let d = eye.device
        let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
        let wb = ExposureController.temperatureAndTint(for: d)
        let locks = currentLockFlags(for: eye)
        let focusEst = LensCalibrationEngine.estimateFocusDistanceM(
            lensPosition: d.lensPosition,
            minFocusDistanceMM: max(0, d.minimumFocusDistance),
            depthBuffer: depthBuffer,
            focusPoint: focusPoint
        )
        let iso = Double(eye.follow.iso(at: tHost) ?? d.iso)
        let expS = d.exposureDuration.isNumeric ? d.exposureDuration.seconds : (1.0 / max(1, eye.want.fps))
        let focal = Double(d.nominalFocalLengthIn35mmFilm)
        return CameraReading(
            iso: SafeJSON.finite(iso, fallback: 100),
            exposureSeconds: SafeJSON.finite(expS, fallback: 1.0 / 60.0),
            aperture: SafeJSON.finite(Double(d.lensAperture), fallback: 1.8),
            lensPosition: SafeJSON.finite(Double(d.lensPosition), fallback: 0.5),
            focusDistanceM: focusEst.metres,
            focusDistanceSource: focusEst.source,
            kelvin: SafeJSON.finite(wb.kelvin, fallback: 5600),
            tint: SafeJSON.finite(wb.tint),
            wbGains: wb.gains,
            evOffset: SafeJSON.finite(Double(d.exposureTargetOffset)),
            aeLocked: locks.ae,
            awbLocked: locks.awb,
            afLocked: locks.af,
            focalLength35mm: (focal.isFinite && focal > 0) ? focal : 24,
            activeStabilization: connection.activeVideoStabilizationMode.rawValue,
            resolution: CGSize(width: Int(dims.width), height: Int(dims.height)),
            fps: eye.want.fps,
            colorSpace: colorDesc.space,
            range: colorDesc.range,
            bitDepth: colorDesc.bitDepth,
            chromaSubsampling: colorDesc.chromaSubsampling,
            readoutMs: eye.readout.seconds.map { $0 * 1000.0 },
            readoutAxis: eye.readout.axis,
            readoutSource: eye.readout.source
        )
    }

    private func buildAudioInfo(
        take: ActiveTake,
        meterSnap: AudioMeterSnapshot,
        distinctness: AudioDistinctness,
        summaries typed: [AudioMeterEngine.ChannelSummary]
    ) -> [String: Any] {
        let byID = Dictionary(typed.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let route = take.routeAtStart

        var channels: [[String: Any]] = []
        func appendMono(id: String, role: String, writer: StreamingWAVWriter?) {
            let s = byID[id]
            guard writer != nil || (s?.frames ?? 0) > 0 else { return }
            var entry: [String: Any] = [
                "role": role,
                "file": writer?.url.lastPathComponent ?? "",
                "peak_dbfs": SafeJSON.finite(Double(s?.peakDBFS ?? -96), fallback: -96),
                "rms_dbfs": SafeJSON.finite(Double(s?.rmsDBFS ?? -96), fallback: -96),
                "lufs_i": SafeJSON.finite(Double(s?.lufsI ?? -96), fallback: -96),
                "lufs_m_max": SafeJSON.finite(Double(s?.lufsMMax ?? -96), fallback: -96),
                "clipped_samples": s?.clippedSamples ?? 0,
                "frames": writer?.framesWritten ?? s?.frames ?? 0,
            ]
            if let st = writer?.startTHost, st.isFinite {
                entry["start_t_host"] = st
            }
            channels.append(entry)
        }

        switch take.audioStrategy {
        case .foa:
            appendMono(id: "front", role: "front", writer: take.frontWAV)
            appendMono(id: "back", role: "back", writer: take.backWAV)
            if let foa = take.foaWriter {
                let peakDB = take.foaPeakLinear > 1e-6 ? 20.0 * log10(Double(take.foaPeakLinear)) : -96.0
                let rmsLin = take.foaSampleCount > 0 ? sqrt(take.foaSumSquares / Double(take.foaSampleCount)) : 0
                let rmsDB = rmsLin > 1e-6 ? 20.0 * log10(rmsLin) : -96.0
                var entry: [String: Any] = [
                    "role": "foa",
                    "file": foa.url.lastPathComponent,
                    "peak_dbfs": SafeJSON.finite(max(-96, peakDB), fallback: -96),
                    "rms_dbfs": SafeJSON.finite(max(-96, rmsDB), fallback: -96),
                    "lufs_i": SafeJSON.finite(Double(meterSnap.integratedLUFS), fallback: -96),
                    "lufs_m_max": SafeJSON.finite(Double(typed.map(\.lufsMMax).max() ?? -96), fallback: -96),
                    "clipped_samples": take.foaClippedSamples,
                    "frames": foa.framesWritten,
                ]
                if let st = foa.startTHost, st.isFinite {
                    entry["start_t_host"] = st
                }
                channels.append(entry)
            }
        case .ports:
            appendMono(id: "front", role: "front", writer: take.frontWAV)
            appendMono(id: "back", role: "back", writer: take.backWAV)
        case .stereo, .directional, .external, .auto:
            let writer = take.primaryStemWriter
            let role = take.primaryStemRole.isEmpty ? take.audioStrategy.rawValue : take.primaryStemRole
            let peakDB = typed.map(\.peakDBFS).max() ?? -96
            let rmsDB: Double = {
                guard !typed.isEmpty else { return -96 }
                let meanPow = typed.reduce(0.0) { $0 + pow(10.0, Double(max(-96, $1.rmsDBFS)) / 10.0) } / Double(typed.count)
                return meanPow > 1e-10 ? 10.0 * log10(meanPow) : -96
            }()
            var entry: [String: Any] = [
                "role": role,
                "file": writer?.url.lastPathComponent ?? "",
                "peak_dbfs": SafeJSON.finite(Double(peakDB), fallback: -96),
                "rms_dbfs": SafeJSON.finite(rmsDB, fallback: -96),
                "lufs_i": SafeJSON.finite(Double(meterSnap.integratedLUFS), fallback: -96),
                "lufs_m_max": SafeJSON.finite(Double(typed.map(\.lufsMMax).max() ?? -96), fallback: -96),
                "clipped_samples": typed.reduce(0) { $0 + $1.clippedSamples },
                "frames": writer?.framesWritten ?? typed.first?.frames ?? 0,
            ]
            if let st = writer?.startTHost, st.isFinite {
                entry["start_t_host"] = st
            }
            channels.append(entry)
        }

        let syncEvents = take.snapshotMetadata().syncEvents.map(\.dictionary)
        let hardwareRoute: [String: Any] = [
            "input_name": route.inputName,
            "port_type": route.portType,
            "is_external": route.isExternal,
            "data_source": route.selectedDataSource,
            "polar_pattern": route.selectedPolarPattern.rawValue,
            "description": take.microphoneDescription,
        ]
        let movTracks = take.movies[take.lead]?.audioSamplesWritten.filter { $0 > 0 }.count ?? 0

        return [
            "strategy": take.audioStrategy.rawValue,
            "strategy_label": take.audioStrategyLabel,
            "hardware_route": hardwareRoute,
            "sample_rate": SafeJSON.finite(take.audioSampleRate, fallback: 48_000),
            "bit_depth": 24,
            "active_mic_mode": route.activeMicMode,
            "distinctness": distinctness.rawValue,
            "correlation": SafeJSON.finite(Double(meterSnap.correlation)),
            "front_back_diff_db": SafeJSON.finite(Double(meterSnap.frontBackDiffDB)),
            "foa_axis_note": take.foaAxisNote,
            "foa_flip_x": take.foaFlipX,
            "wind_noise_removal": take.windNoiseRemoval,
            "input_gain": SafeJSON.finite(Double(route.inputGain)),
            "input_gain_settable": route.isInputGainSettable,
            "input_latency_s": SafeJSON.finite(route.inputLatencyMs / 1000.0),
            "output_latency_s": SafeJSON.finite(route.outputLatencyMs / 1000.0),
            "mov_audio_in": "take/\(take.lead.rawValue).mov",
            "mov_audio_tracks": movTracks,
            "channels": channels,
            "sync_events": syncEvents,
        ]
    }

    private func makeOpenResult(session s: AVCaptureSession, effectiveSetup: Setup) -> OpenResult {
        let snap = stateLock.withLockUnchecked { $0 }
        let primaryRole = Self.primaryPreviewRole(lead: snap.lead, setup: snap.setup, eyes: snap.eyes)
        let primaryEye = snap.eyes[primaryRole] ?? snap.eyes[snap.lead]
        let aspect: CGFloat = primaryEye.map { CGFloat(max(1, $0.want.width)) / CGFloat(max(1, $0.want.height)) } ?? (16.0 / 9.0)
        let activeColor = snap.eyes[snap.lead]?.colorHint ?? .rec709
        let route = AudioToolsEngine.currentRouteInfo(
            supportsFOA: snap.audio.supportsFOA,
            supportsStereo: snap.audio.supportsStereo
        )
        return OpenResult(
            isMultiCam: s is AVCaptureMultiCamSession,
            effectiveSetup: effectiveSetup,
            fallbackNote: snap.fallbackNote,
            leadRole: snap.lead.rawValue,
            hasSecondaryFeed: snap.eyes.count > 1,
            requestedDepth: CaptureDepth(room: built?.want.lidar == true, face: built?.want.depth == true),
            hasFaceDepth: snap.faceDepthOut?.connection(with: .depthData) != nil,
            hasRoomDepth: !snap.effectiveSetup.stereoDepth && snap.roomDepthOut?.connection(with: .depthData) != nil,
            previewAspect: aspect,
            hardwareCost: Double(s.hardwareCost),
            systemPressureCost: Double((s as? AVCaptureMultiCamSession)?.systemPressureCost ?? 0),
            audioStrategy: snap.audio.strategy,
            audioStrategyLabel: snap.audio.label,
            audioRoute: route,
            activeColor: activeColor,
            supportsFOA: snap.audio.supportsFOA,
            supportsStereo: snap.audio.supportsStereo,
            isRunning: snap.isRunning,
            isInterrupted: snap.isInterrupted,
            aeafLocked: snap.aeafLocked,
            awbLocked: snap.awbLocked,
            steppedDownForPressure: built?.steppedDownForPressure ?? false
        )
    }

    private func currentLockFlags(for eye: Eye) -> (ae: Bool, awb: Bool, af: Bool, ap: Bool) {
        let d = eye.device
        let ae = d.exposureMode == .locked || (d.exposureMode == .custom && !eye.follow.isFollowing)
        let awb = d.whiteBalanceMode == .locked
        let af = d.focusMode == .locked
        let ap: Bool
        if #available(iOS 27.0, *), ShippedAPI.lensAperture {
            ap = !d.automaticallyAdjustsLensAperture
        } else {
            ap = true
        }
        return (ae, awb, af, ap)
    }

    // MARK: - Static Helpers

    private static func primaryPreviewRole(lead: Role, setup: Setup, eyes: [Role: Eye]) -> Role {
        if lead == .room, setup.screen.me, eyes[.face] != nil {
            return .face
        }
        return lead
    }

    private static func resolveDevice(role: Role, camera: Setup.Camera, useLiDAR: Bool, useStereo: Bool) -> AVCaptureDevice? {
        if useStereo { return AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back) }
        let isFront = role.isFront
        let pos: AVCaptureDevice.Position = isFront ? .front : .back
        let type: AVCaptureDevice.DeviceType
        switch camera.lens {
        case "truedepth": type = .builtInTrueDepthCamera
        case "ultra wide": type = .builtInUltraWideCamera
        case "telephoto": type = .builtInTelephotoCamera
        default: type = (useLiDAR && !isFront) ? .builtInLiDARDepthCamera : .builtInWideAngleCamera
        }
        return AVCaptureDevice.default(type, for: .video, position: pos)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos)
    }

    /// A dual-wide's first switch-over matches the physical wide's full field of view.
    static func stereoWideZoom(_ switchOver: Double?, ranges: [ClosedRange<CGFloat>]) -> CGFloat? {
        guard let switchOver, switchOver.isFinite, switchOver >= 1 else { return nil }
        let zoom = CGFloat(switchOver)
        return ranges.contains { $0.contains(zoom) } ? zoom : nil
    }

    private static func setStereoZoomLocked(_ device: AVCaptureDevice) -> Bool {
        guard let zoom = stereoWideZoom(
            device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue,
            ranges: device.activeFormat.supportedVideoZoomRangesForDepthDataDelivery
        ), zoom >= device.minAvailableVideoZoomFactor, zoom <= device.maxAvailableVideoZoomFactor else { return false }
        return softLeaf("device.stereoZoom") { device.videoZoomFactor = zoom }
    }

    private static func stereoReady(role: Role, rig: Rig, outcome: CandidateOutcome) -> Bool {
        guard let eye = outcome.eyes[role], let want = rig.cameras[role],
              outcome.eyes.count == rig.cameras.count, outcome.eyes.values.allSatisfy({ $0.connection.isActive }),
              outcome.roomDepthOut.connection(with: .depthData)?.isActive == true, !outcome.roomDepthOut.isFilteringEnabled,
              !rig.depth || outcome.faceDepthOut.connection(with: .depthData)?.isActive == true,
              let depth = eye.device.activeDepthDataFormat,
              CMFormatDescriptionGetMediaSubType(depth.formatDescription) == kCVPixelFormatType_DisparityFloat16,
              let zoom = stereoWideZoom(
                eye.device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue,
                ranges: eye.device.activeFormat.supportedVideoZoomRangesForDepthDataDelivery
              ) else { return false }
        let dims = CMVideoFormatDescriptionGetDimensions(eye.device.activeFormat.formatDescription)
        return abs(eye.device.videoZoomFactor - zoom) <= 1e-3 && Int(dims.width) == want.width && Int(dims.height) == want.height
            && setupColour(for: eye.device.activeColorSpace) == want.colour
            && (want.stabilisation == 0 || eye.connection.activeVideoStabilizationMode.rawValue == want.stabilisation)
            && eye.lowLightNREnabled == want.lowLightNR
            && abs(1 / eye.device.activeVideoMinFrameDuration.seconds - want.fps) <= 0.05
            && abs(1 / eye.device.activeVideoMaxFrameDuration.seconds - want.fps) <= 0.05
    }

    private static let bayerPixelFormats: Set<OSType> = [
        kCVPixelFormatType_96VersatileBayerPacked12,
        kCVPixelFormatType_16VersatileBayer,
        kCVPixelFormatType_14Bayer_GRBG,
        kCVPixelFormatType_14Bayer_RGGB,
        kCVPixelFormatType_14Bayer_BGGR,
        kCVPixelFormatType_14Bayer_GBRG,
    ]

    private static let eightBitYUVFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8,
        kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
    ]

    private static func selectFormat(
        device: AVCaptureDevice,
        want: Setup.Camera,
        multiCam: Bool,
        preferDepth: Bool
    ) -> (AVCaptureDevice.Format, AVCaptureColorSpace)? {
        let stereo = device.deviceType == .builtInDualWideCamera
        let switchOver = stereo ? device.virtualDeviceSwitchOverVideoZoomFactors.first?.doubleValue : nil
        let basePool = device.formats.filter { f in
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            guard !bayerPixelFormats.contains(sub),
                  !multiCam || f.isMultiCamSupported else {
                return false
            }
            if stereo {
                guard stereoWideZoom(switchOver, ranges: f.supportedVideoZoomRangesForDepthDataDelivery) != nil,
                      selectDepthFormat(for: f, isFace: false, stereo: true) != nil else { return false }
            }
            return f.videoSupportedFrameRateRanges.contains {
                $0.minFrameRate <= want.fps + 0.05 && $0.maxFrameRate >= want.fps - 0.05
            }
        }
        guard !basePool.isEmpty else { return nil }

        let exactFits = basePool.filter { f in
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return Int(dims.width) == want.width && Int(dims.height) == want.height
        }

        let fits: [AVCaptureDevice.Format]
        if !exactFits.isEmpty {
            fits = exactFits
        } else if device.position == .front, want.width > 0, want.height > 0 {
            // Handle non-16:9 / square / portrait-oriented front sensor formats (e.g. iPhone 17/18 Pro)
            // without short-circuiting Gear.easier's MultiCam step-down when the exact size exists in single-cam.
            let transposed = basePool.filter { f in
                let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return Int(dims.width) == want.height && Int(dims.height) == want.width
            }
            let wantMax = max(want.width, want.height)
            let wantAspect = Double(want.width) / Double(want.height)
            func dimDistance(_ f: AVCaptureDevice.Format) -> Double {
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let w = max(1, Int(d.width))
                let h = max(1, Int(d.height))
                let m = max(w, h)
                let a = Double(w) / Double(h)
                return abs(log2(Double(m) / Double(wantMax))) * 2.0 + abs(log2(a / wantAspect))
            }
            func sameDims(as ref: AVCaptureDevice.Format, in pool: [AVCaptureDevice.Format]) -> [AVCaptureDevice.Format] {
                let rd = CMVideoFormatDescriptionGetDimensions(ref.formatDescription)
                return pool.filter {
                    let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                    return d.width == rd.width && d.height == rd.height
                }
            }
            let sameLongEdge = basePool.filter { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return max(Int(d.width), Int(d.height)) == wantMax
            }
            let exactExistsAnywhere = device.formats.contains { f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
                return !bayerPixelFormats.contains(sub)
                    && Int(d.width) == want.width
                    && Int(d.height) == want.height
            }
            if !transposed.isEmpty {
                fits = transposed
            } else if let bestSameEdge = sameLongEdge.min(by: { dimDistance($0) < dimDistance($1) }) {
                fits = sameDims(as: bestSameEdge, in: sameLongEdge)
            } else if !multiCam, !exactExistsAnywhere,
                      let closest = basePool.min(by: { dimDistance($0) < dimDistance($1) }) {
                fits = sameDims(as: closest, in: basePool)
            } else {
                return nil
            }
        } else {
            return nil
        }

        let requestedStab: AVCaptureVideoStabilizationMode? = want.stabilisation != 0
            ? AVCaptureVideoStabilizationMode(rawValue: want.stabilisation)
            : nil
        let wantsProRes = (want.codec != .hevc)

        func score(_ f: AVCaptureDevice.Format) -> Double {
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let stabPenalty: Double
            if let req = requestedStab, req != .off, !f.isVideoStabilizationModeSupported(req) {
                stabPenalty = 10_000
            } else {
                stabPenalty = 0
            }
            var llnrPenalty: Double = 0
            if #available(iOS 27.0, *), ShippedAPI.lowLightNoiseReduction, want.lowLightNR, !f.isLowLightVideoNoiseReductionSupported {
                llnrPenalty = 5_000
            }
            let fullRangePenalty: Double = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                || sub == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                || sub == kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
                || sub == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
                || sub == kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange) ? 500 : 0
            let is422_10 = (sub == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                || sub == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange)
            let is420_10 = (sub == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || sub == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            let chromaPenalty: Double = wantsProRes ? (is420_10 ? 300 : 0) : (is422_10 ? 300 : 0)
            let compressedPenalty: Double = (sub == kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange
                || sub == kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange) ? 250 : 0
            let maxFPS = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return stabPenalty + llnrPenalty + (f.isVideoBinned ? 1000 : 0)
                + fullRangePenalty + chromaPenalty + compressedPenalty
                + maxFPS - Double(f.videoFieldOfView) / 100.0
        }

        func isEightBit(_ f: AVCaptureDevice.Format) -> Bool {
            eightBitYUVFormats.contains(CMFormatDescriptionGetMediaSubType(f.formatDescription))
        }

        // No sticky UserDefaults `plainColor` kill-switch: always try the requested color space first.
        let order: [Setup.Colour] = {
            switch want.colour {
            case .log2: return [.log2, .log, .hlg, .normal]
            case .log: return [.log, .hlg, .normal]
            case .hlg: return [.hlg, .normal]
            case .normal: return [.normal, .hlg]
            }
        }()

        func spaces(for colour: Setup.Colour) -> [AVCaptureColorSpace] {
            switch colour {
            case .log2: return [.appleLog2]
            case .log: return [.appleLog]
            case .hlg: return [.HLG_BT2020]
            case .normal: return [.sRGB, .P3_D65]
            }
        }

        for strictBitDepth in [true, false] {
            for colour in order {
                if stereo, !strictBitDepth || colour != want.colour { continue }
                for space in spaces(for: colour) {
                    let matching = fits.filter { f in
                        guard f.supportedColorSpaces.contains(space) else { return false }
                        guard strictBitDepth else { return true }
                        return colour == .normal ? isEightBit(f) : !isEightBit(f)
                    }
                    if preferDepth,
                       let withDepth = matching.filter({ !$0.supportedDepthDataFormats.isEmpty }).min(by: { score($0) < score($1) }) {
                        return (withDepth, space)
                    }
                    if let best = matching.min(by: { score($0) < score($1) }) {
                        return (best, space)
                    }
                }
                if colour == .normal {
                    // Match GearDiscovery, which advertises `.normal` when `supportedColorSpaces` is empty.
                    let emptySpace = fits.filter { f in
                        guard f.supportedColorSpaces.isEmpty else { return false }
                        return !strictBitDepth || isEightBit(f)
                    }
                    if preferDepth,
                       let withDepth = emptySpace.filter({ !$0.supportedDepthDataFormats.isEmpty }).min(by: { score($0) < score($1) }) {
                        return (withDepth, .sRGB)
                    }
                    if let best = emptySpace.min(by: { score($0) < score($1) }) {
                        return (best, .sRGB)
                    }
                }
            }
        }
        return nil
    }

    /// Picks a conservative, broadly supported single-camera format near 1080p @ 30 fps SDR
    /// (supporting 16:9, 4:3, 1:1, and portrait front sensor formats).
    private static func selectLastResortFormat(
        device: AVCaptureDevice
    ) -> (AVCaptureDevice.Format, AVCaptureColorSpace, Double)? {
        let pool = device.formats.filter { f in
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return !bayerPixelFormats.contains(sub) && d.width > 0 && d.height > 0 && !f.videoSupportedFrameRateRanges.isEmpty
        }
        guard !pool.isEmpty else { return nil }

        let targetFPS = 30.0
        func supports30(_ f: AVCaptureDevice.Format) -> Bool {
            f.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30.05 && $0.maxFrameRate >= 29.95 }
        }
        func bestSpace(_ f: AVCaptureDevice.Format) -> AVCaptureColorSpace {
            for cs: AVCaptureColorSpace in [.sRGB, .P3_D65, .HLG_BT2020] {
                if f.supportedColorSpaces.contains(cs) { return cs }
            }
            return f.supportedColorSpaces.first ?? .sRGB
        }
        func rank(_ f: AVCaptureDevice.Format) -> Double {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let w = Double(d.width)
            let h = Double(d.height)
            let maxDim = max(w, h)
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let cs = bestSpace(f)
            let fpsPenalty: Double = supports30(f) ? 0 : 10_000
            let sdrPenalty: Double = (cs == .sRGB ? 0 : (cs == .P3_D65 ? 50 : 2_000))
            let bitPenalty: Double = eightBitYUVFormats.contains(sub) ? 0 : 500
            let rangePenalty: Double = (sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) ? 0 : 100
            let sizePenalty = abs(log2(maxDim / 1920.0)) * 400.0 + (maxDim > 2560 ? 600.0 : 0.0)
            let aspectPenalty = abs(log2((w / h) / (16.0 / 9.0))) * 80.0
            let maxFPS = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 30
            return fpsPenalty + sdrPenalty + bitPenalty + rangePenalty + sizePenalty + aspectPenalty + maxFPS * 0.5
        }

        guard let chosen = pool.min(by: { rank($0) < rank($1) }) else { return nil }
        let fps: Double = {
            if supports30(chosen) { return targetFPS }
            let range = chosen.videoSupportedFrameRateRanges.min {
                abs($0.maxFrameRate - targetFPS) < abs($1.maxFrameRate - targetFPS)
            }
            guard let range else { return targetFPS }
            return max(1.0, max(range.minFrameRate, min(targetFPS, range.maxFrameRate)))
        }()
        return (chosen, bestSpace(chosen), fps)
    }

    private static func selectDepthFormat(for videoFormat: AVCaptureDevice.Format, isFace: Bool, stereo: Bool = false) -> AVCaptureDevice.Format? {
        let preferredTypes: [OSType] = stereo ? [kCVPixelFormatType_DisparityFloat16] : [
            kCVPixelFormatType_DepthFloat16,
            kCVPixelFormatType_DepthFloat32,
            kCVPixelFormatType_DisparityFloat16,
            kCVPixelFormatType_DisparityFloat32,
        ]
        var pool: [AVCaptureDevice.Format] = []
        for subtype in preferredTypes {
            let matches = videoFormat.supportedDepthDataFormats.filter {
                CMFormatDescriptionGetMediaSubType($0.formatDescription) == subtype
            }
            if !matches.isEmpty {
                pool = matches
                break
            }
        }
        guard !pool.isEmpty else { return nil }
        if isFace {
            // V2_SPEC: 320x180 default for `face_depth` when offered.
            if let exact = pool.first(where: {
                let d = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return d.width == 320 && d.height == 180
            }) {
                return exact
            }
        }
        return pool.max {
            CMVideoFormatDescriptionGetDimensions($0.formatDescription).width
                < CMVideoFormatDescriptionGetDimensions($1.formatDescription).width
        }
    }

    private static func clampedFrameDuration(forFPS fps: Double, format: AVCaptureDevice.Format) -> CMTime {
        let target = ClockSync.frameDuration(forFPS: fps)
        let ranges = format.videoSupportedFrameRateRanges
        guard let range = ranges.first(where: { $0.minFrameRate <= fps + 0.05 && $0.maxFrameRate >= fps - 0.05 })
            ?? ranges.min(by: { abs($0.maxFrameRate - fps) < abs($1.maxFrameRate - fps) }) else {
            return target
        }
        if range.minFrameDuration.isNumeric, CMTimeCompare(target, range.minFrameDuration) < 0 {
            return range.minFrameDuration
        }
        if range.maxFrameDuration.isNumeric, CMTimeCompare(target, range.maxFrameDuration) > 0 {
            return range.maxFrameDuration
        }
        return target
    }

    private static func recommendedWriterParams(
        output: AVCaptureVideoDataOutput,
        codecType: AVVideoCodecType
    ) -> (settings: [String: Any], metadata: [AVMetadataItem]) {
        var available: [AVVideoCodecType] = []
        softLeaf("output.availableCodecs") {
            available = output.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
        }
        guard available.contains(codecType) else { return ([:], []) }
        var settings: [String: Any] = [:]
        softLeaf("output.recommendedSettings.\(codecType.rawValue)", onError: { AppLogger.debug("capture", $0) }) {
            settings = output.recommendedVideoSettings(forVideoCodecType: codecType, assetWriterOutputFileType: .mov) ?? [:]
        }
        var metadata: [AVMetadataItem] = []
        softLeaf("output.recommendedMetadata.\(codecType.rawValue)", onError: { AppLogger.debug("capture", $0) }) {
            metadata = output.recommendedMovieMetadata(forVideoCodecType: codecType, assetWriterOutputFileType: .mov) ?? []
        }
        return (settings, metadata)
    }

    private static func setupColour(for space: AVCaptureColorSpace) -> Setup.Colour {
        switch space {
        case .appleLog2: return .log2
        case .appleLog: return .log
        case .HLG_BT2020: return .hlg
        default: return .normal
        }
    }

    private static func colorDescriptorSpace(for space: AVCaptureColorSpace) -> ColorDescriptor.Space {
        switch space {
        case .appleLog2: return .appleLog2
        case .appleLog: return .appleLog
        case .HLG_BT2020: return .hlgBT2020
        case .P3_D65: return .p3D65
        default: return .rec709
        }
    }

    private static func lensFacts(for device: AVCaptureDevice) -> [String: Any] {
        let lens: AVCaptureDevice
        if device.isVirtualDevice {
            let constituents = device.constituentDevices
            lens = device.activePrimaryConstituent
                ?? constituents.first(where: { $0.deviceType == .builtInWideAngleCamera })
                ?? constituents.first
                ?? device
        } else {
            lens = device
        }
        var bounds: (Double, Double)?
        if #available(iOS 27.0, *), ShippedAPI.lensAperture {
            let format = lens.activeFormat
            bounds = (Double(format.minLensAperture), Double(format.maxLensAperture))
        }
        return lensFacts(
            focal35: Double(lens.nominalFocalLengthIn35mmFilm),
            fov: Double(device.activeFormat.videoFieldOfView), zoom: Double(device.videoZoomFactor),
            minFocusMM: lens.minimumFocusDistance, aperture: Double(lens.lensAperture), bounds: bounds
        )
    }

    static func lensFacts(
        focal35: Double, fov: Double, zoom: Double = 1, minFocusMM: Int, aperture: Double, bounds: (Double, Double)?
    ) -> [String: Any] {
        var facts: [String: Any] = [:]
        if focal35.isFinite, focal35 > 0 {
            facts["focal_length_35mm"] = focal35
            facts["focal_35mm"] = focal35
        }
        if fov.isFinite, fov > 0, zoom.isFinite, zoom >= 1 {
            let degrees = zoom > 1 ? atan(tan(fov * .pi / 360) / zoom) * 360 / .pi : fov
            if degrees.isFinite, degrees > 0 { facts["fov_deg"] = degrees }
        }
        if minFocusMM > 0 {
            facts["min_focus_distance_m"] = Double(minFocusMM) / 1000.0
            facts["min_focus_mm"] = minFocusMM
        }
        let (lo, hi) = bounds ?? (aperture, aperture)
        guard lo.isFinite, hi.isFinite else { return facts }
        if lo > 0, lo < hi {
            facts["aperture_min"] = lo
            facts["aperture_max"] = hi
        } else if lo == hi, aperture.isFinite, aperture > 0 {
            facts["aperture_min"] = aperture
            facts["aperture_max"] = aperture
        }
        return facts
    }

    private static func applyColorMetadata(_ desc: ColorDescriptor, into cam: inout [String: Any]) {
        // Keep `log: true` for BOTH Apple Log and Apple Log 2 (v1/v2 bundle compatibility).
        cam["log"] = desc.isLog
        cam["color"] = desc.legacyColorName
        cam["color_space"] = desc.space.rawValue
        let transfer: String = {
            if desc.space == .hlgBT2020 { return "arib-std-b67" }
            if !desc.logTransferTag.isEmpty { return desc.logTransferTag }
            if !desc.transferTag.isEmpty { return desc.transferTag }
            switch desc.space {
            case .appleLog: return "AppleLog"
            case .appleLog2: return "AppleLog2"
            case .pqBT2020: return "SMPTE_ST_2084_PQ"
            case .linear: return "Linear"
            default: return "ITU_R_709_2"
            }
        }()
        let primaries: String = {
            if !desc.primariesTag.isEmpty { return desc.primariesTag }
            switch desc.space {
            case .appleLog, .hlgBT2020, .pqBT2020: return "ITU_R_2020"
            case .appleLog2: return "Apple_Wide_Gamut"
            case .p3D65: return "P3_D65"
            default: return "ITU_R_709_2"
            }
        }()
        let matrix: String = {
            if !desc.ycbcrMatrixTag.isEmpty { return desc.ycbcrMatrixTag }
            switch desc.matrix {
            case .bt2020: return "ITU_R_2020"
            case .bt601: return "ITU_R_601_4"
            case .bt709: return "ITU_R_709_2"
            case .rgb: return "RGB"
            }
        }()
        cam["transfer"] = transfer
        cam["primaries"] = primaries
        cam["ycbcr_matrix"] = matrix
        cam["range"] = desc.range.rawValue
        cam["pixel_format"] = desc.pixelFormatFourCC
        cam["chroma_subsampling"] = desc.chromaSubsampling
        cam["bit_depth"] = desc.bitDepth
    }

    private static func oisNote(forStabilization mode: Int) -> String {
        mode == 0
            ? "Video stabilization off; iOS does not expose a separate hardware OIS lock API."
            : "Video stabilization active (mode \(mode)); iOS does not expose a separate hardware OIS lock API."
    }

    private static func audioStrategyLabel(_ strategy: Setup.Sound.Strategy) -> String {
        switch strategy {
        case .auto: return "Auto"
        case .foa: return "FOA → Front/Back"
        case .ports: return "MultiCam Ports"
        case .stereo: return "Stereo"
        case .directional: return "Directional"
        case .external: return "External"
        }
    }

    private static func avPolarPattern(_ polar: Setup.Sound.Polar) -> AVAudioSession.PolarPattern {
        switch polar {
        case .cardioid: return .cardioid
        case .subcardioid: return .subcardioid
        case .omnidirectional: return .omnidirectional
        case .stereo: return .stereo
        }
    }

    private static func stereoOrientation(forBackRotation backRotation: Int) -> AVAudioSession.StereoOrientation {
        switch ((backRotation % 360) + 360) % 360 {
        case 0: return .landscapeRight
        case 180: return .landscapeLeft
        case 270: return .portraitUpsideDown
        default: return .portrait
        }
    }

    /// Fraction of sampled depth pixels inside LiDAR's reliable indoor reach `(0.05, 4.9)` m.
    private static func nearFraction(of pb: CVPixelBuffer) -> Double {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let isDisparity = (fmt == kCVPixelFormatType_DisparityFloat16 || fmt == kCVPixelFormatType_DisparityFloat32)
        let isF32 = (fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_DisparityFloat32)
        let isF16 = (fmt == kCVPixelFormatType_DepthFloat16 || fmt == kCVPixelFormatType_DisparityFloat16)
        guard isF32 || isF16 else { return 0 }

        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0 else { return 0 }

        var near = 0
        var total = 0
        for y in stride(from: 0, to: h, by: 8) {
            let row = base.advanced(by: y * bpr)
            if isF32 {
                let ptr = row.assumingMemoryBound(to: Float.self)
                for x in stride(from: 0, to: w, by: 8) {
                    let raw = ptr[x]
                    let m = isDisparity ? (raw > 1e-4 ? 1.0 / raw : 0) : raw
                    total += 1
                    if m.isFinite, m > 0.05, m < 4.9 { near += 1 }
                }
            } else {
                let ptr = row.assumingMemoryBound(to: UInt16.self)
                for x in stride(from: 0, to: w, by: 8) {
                    let raw = Float(Float16(bitPattern: ptr[x]))
                    let m = isDisparity ? (raw > 1e-4 ? 1.0 / raw : 0) : raw
                    total += 1
                    if m.isFinite, m > 0.05, m < 4.9 { near += 1 }
                }
            }
        }
        return Double(near) / Double(max(1, total))
    }

    // MARK: - Queue Helpers

    private func runOnSessionQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async {
                do {
                    cont.resume(returning: try work())
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func runOnSessionQueueValue<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { cont in
            sessionQueue.async {
                cont.resume(returning: work())
            }
        }
    }

    private func runOnSessionQueueVoid(_ work: @escaping () -> Void) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                work()
                cont.resume()
            }
        }
    }

    private func drainCaptureQueues(timeoutSeconds: Double = 1.5) async {
        let queues = [leadVideoQueue, auxVideoQueue, audioQueue, depthQueue]
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let state = OSAllocatedUnfairLock(initialState: (remaining: queues.count, done: false))
            let timeoutWork = DispatchWorkItem {
                let shouldResume = state.withLock { s -> Bool in
                    guard !s.done else { return false }
                    s.done = true
                    return true
                }
                if shouldResume {
                    AppLogger.warn("capture", "drainCaptureQueues timed out after \(String(format: "%.1f", timeoutSeconds))s")
                    cont.resume()
                }
            }
            let timeoutBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: timeoutWork)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + max(0.1, timeoutSeconds),
                execute: timeoutWork
            )
            for q in queues {
                q.async {
                    let shouldResume = state.withLock { s -> Bool in
                        guard !s.done else { return false }
                        s.remaining -= 1
                        if s.remaining == 0 {
                            s.done = true
                            return true
                        }
                        return false
                    }
                    if shouldResume {
                        timeoutBox.withLockUnchecked { $0 }?.cancel()
                        cont.resume()
                    }
                }
            }
        }
    }

    private func closeDepth(_ file: DepthBufferFile?) async {
        await file?.close()
    }

    private func closeWAV(_ writer: StreamingWAVWriter?) async {
        await writer?.close()
    }
}

// MARK: - AVCapture Sample Buffer, Depth & Controls Delegates

extension AVCaptureEngine:
    AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureDepthDataOutputDelegate,
    AVCaptureSessionControlsDelegate
{
    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let (micP, micS) = stateLock.withLockUnchecked { ($0.micPrimary, $0.micSecondary) }
        if output === micP {
            handleAudioSampleBuffer(sampleBuffer, isSecondary: false)
            return
        }
        if output === micS {
            handleAudioSampleBuffer(sampleBuffer, isSecondary: true)
            return
        }
        handleVideoSampleBuffer(sampleBuffer, from: output, connection: connection)
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didDrop sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let (role, take) = stateLock.withLockUnchecked { s -> (Role?, ActiveTake?) in
            let r = s.eyes.values.first { $0.out === output }?.role
            return (r, s.activeTake)
        }
        guard let role, let take else { return }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tHost = rawPTS.isNumeric ? clockSync.convertToHostSeconds(rawPTS) : ClockSync.hostTimeNow()
        take.dropTracker.recordCaptureDrop(stream: role.rawValue, sampleBuffer: sampleBuffer, tHost: tHost)
    }

    func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didOutput depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection
    ) {
        let (owned, stereo) = stateLock.withLockUnchecked { s in
            let room = output === s.roomDepthOut
            return (room || output === s.faceDepthOut, room && s.effectiveSetup.stereoDepth)
        }
        guard owned else { return }

        // Convert disparity to DepthFloat16 outside `stateLock` so the live Metal depth overlay
        // receives metric depth (and reuse the converted buffer for `DepthBufferFile` below).
        let isDisparity = depthData.depthDataType == kCVPixelFormatType_DisparityFloat16
            || depthData.depthDataType == kCVPixelFormatType_DisparityFloat32
        var metricDepth = depthData
        if !stereo, isDisparity, depthData.availableDepthDataTypes.contains(kCVPixelFormatType_DepthFloat16) {
            softLeaf("depth.convertDisparityToF16", onError: { AppLogger.warn("capture", $0) }) {
                metricDepth = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
            }
        }
        let previewMap: CVPixelBuffer? = !stereo && (metricDepth.depthDataType == kCVPixelFormatType_DepthFloat16
            || metricDepth.depthDataType == kCVPixelFormatType_DepthFloat32)
            ? metricDepth.depthDataMap
            : nil
        let nowHost = ClockSync.hostTimeNow()

        let (isRoom, isFace, take, shedLevel) = stateLock.withLockUnchecked { s -> (Bool, Bool, ActiveTake?, Int) in
            let room = (output === s.roomDepthOut)
            let face = (output === s.faceDepthOut)
            if room {
                s.latestRoomDepth = previewMap
                s.latestRoomDepthHost = previewMap != nil ? nowHost : 0
            }
            if face {
                s.latestFaceDepth = previewMap
                s.latestFaceDepthHost = previewMap != nil ? nowHost : 0
            }
            return (room, face, s.activeTake, s.thermalShedLevel)
        }
        guard isRoom || isFace, let take else { return }
        guard let file = isRoom ? take.roomDepth : take.faceDepth, file.isStereoDisparity == stereo else { return }
        let streamName = file.name

        let rawPTS = timestamp.isNumeric ? timestamp.seconds : ClockSync.hostTimeNow()
        let tHost = timestamp.isNumeric ? clockSync.convertToHostSeconds(timestamp) : rawPTS

        // Separate per-stream counter so interleaved face/room depth never starve one stream.
        let seenIndex: Int
        if isRoom {
            take.roomDepthSeenCount += 1
            seenIndex = take.roomDepthSeenCount
        } else {
            take.faceDepthSeenCount += 1
            seenIndex = take.faceDepthSeenCount
        }

        if !stereo, seenIndex == 1 {
            file.noteFirstFrame(accuracy: depthData.depthDataAccuracy, quality: depthData.depthDataQuality, filtered: depthData.isDepthDataFiltered)
        }
        if shedLevel >= 3 || (shedLevel == 2 && seenIndex % 2 == 0) {
            take.markThermalShed(streamName)
            take.dropTracker.recordDrop(
                stream: streamName,
                kind: .thermalShed,
                tHost: tHost,
                tRawPTS: rawPTS,
                reason: "thermal_shed",
                reasonInfo: "level=\(shedLevel)"
            )
            return
        }

        let drops = take.dropTracker
        let ok = file.append(
            depthData: stereo ? depthData : metricDepth,
            tHost: tHost,
            calibrationCard: { LensCalibrationEngine.card(from: $0) }
        ) { succeeded in
            if succeeded {
                drops.recordWritten(stream: streamName, tHost: tHost, tRawPTS: rawPTS)
            } else {
                drops.recordDrop(
                    stream: streamName,
                    kind: .writerNotReady,
                    tHost: tHost,
                    tRawPTS: rawPTS,
                    reason: "depth_write_failed"
                )
            }
        }
        if ok {
            if isRoom, !stereo, file.count % 10 == 1 {
                take.judge.recordLaserReach(Self.nearFraction(of: metricDepth.depthDataMap))
            }
        } else {
            take.dropTracker.recordDrop(
                stream: streamName,
                kind: .writerNotReady,
                tHost: tHost,
                tRawPTS: rawPTS,
                reason: "depth_write_failed"
            )
        }
    }

    func depthDataOutput(
        _ output: AVCaptureDepthDataOutput,
        didDrop depthData: AVDepthData,
        timestamp: CMTime,
        connection: AVCaptureConnection,
        reason: AVCaptureOutput.DataDroppedReason
    ) {
        let (streamName, take) = stateLock.withLockUnchecked { s -> (String?, ActiveTake?) in
            if output === s.roomDepthOut { return (s.activeTake?.roomDepth?.name, s.activeTake) }
            if output === s.faceDepthOut { return ("face_depth", s.activeTake) }
            return (nil, nil)
        }
        guard let streamName, let take else { return }
        let rawPTS = timestamp.isNumeric ? timestamp.seconds : ClockSync.hostTimeNow()
        let tHost = timestamp.isNumeric ? clockSync.convertToHostSeconds(timestamp) : rawPTS
        take.dropTracker.recordDepthDrop(stream: streamName, reason: reason, tHost: tHost, tRawPTS: rawPTS)
    }

    // MARK: AVCaptureSessionControlsDelegate (all 4 required methods)

    func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {
        sessionQueue.async { [weak self, weak session] in
            guard let self, let session, session === self.session else { return }
            self.syncCameraControlSlidersOnQueue()
        }
    }

    func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {
        sessionQueue.async { [weak self, weak session] in
            guard let self, let session, session === self.session else { return }
            self.syncCameraControlSlidersOnQueue()
            self.onCameraControlFullscreen?(true)
        }
    }

    func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {
        sessionQueue.async { [weak self, weak session] in
            guard let self, let session, session === self.session else { return }
            self.onCameraControlFullscreen?(false)
        }
    }

    func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {
        sessionQueue.async { [weak self, weak session] in
            guard let self, let session, session === self.session else { return }
            self.onCameraControlFullscreen?(false)
        }
    }
}
