import Foundation
@preconcurrency import ARKit
import RealityKit
import AVFoundation
import CoreImage
import ImageIO
import CoreMedia
import CoreVideo
import Metal
import UIKit
import simd
import os

/// Unified `ARWorldTrackingConfiguration` engine supporting three exclusive purposes:
/// - `.film`: live-tracked back-camera take (`take/back.mov`, `path.csv`, `frames.csv`, `frames_v2.csv`,
///   `drops.csv`, `room_depth.{bin,csv}` f32 + `room_depth_confidence.{bin,csv}` u8, `room.obj`, `info.json`,
///   plus optional `audio/back.wav` & `audio/info.json`).
/// - `.scan`: LiDAR room scan (`scan/room.mov`, `path.csv`, `room_depth*`, `lighting.csv`, `drops.csv`,
///   optional `face.{csv,topology.json,vertices.f32}`, cancellable/clamped `1× / 1/16× / 1/256×` lamp dips,
///   8-azimuth + zenith + nadir coverage, sharp keyframes + `keyframes.json`, depth-occluded vertex-color
///   projection -> `room.obj` + `room_colored.ply`, `hdri/probe.{exr,hdr}`, optional `world.arexperience`).
/// - `.survey`: LiDAR reticle raycasting, floor plane & `cameraHeightM`, projected `SurveyPoint`s,
///   segment/total distances, XZ shoelace polygon area, and `survey/points.{json,csv}`.
final class ARScanEngine: NSObject, ARSessionDelegate, @unchecked Sendable {
    enum Purpose: String, Equatable, Sendable {
        case film
        case scan
        case survey
    }

    enum AREngineError: Error, LocalizedError {
        case unsupported
        case notOpen
        case wrongPurpose(expected: Purpose, actual: Purpose?)
        case alreadyRecording
        case notReady(String)
        case writerFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported: "ARKit world tracking is not supported on this device."
            case .notOpen: "ARKit session is not open."
            case .wrongPurpose(let expected, let actual):
                "ARKit is in \(actual?.rawValue ?? "idle") mode, expected \(expected.rawValue)."
            case .alreadyRecording: "An ARKit recording is already active."
            case .notReady(let msg): msg
            case .writerFailed(let msg): msg
            }
        }
    }

    struct OpenResult: Sendable {
        var purpose: Purpose
        /// `true` ONLY when an already-running, unpaused, un-reset `ARSession` continued without `.resetTracking`.
        var didKeepSpace: Bool
        var resolution: CGSize
        var fps: Double
        var colorSpace: ColorDescriptor.Space
        var hasMesh: Bool
        var hasClassification: Bool
        var hasDepth: Bool
        var hasFaceTracking: Bool
        var hasEnvProbe: Bool
        var fallbackNote: String?
    }

    struct FilmResult: @unchecked Sendable {
        var takeDir: URL
        var movieURL: URL
        var info: [String: Any]
        var durationSeconds: Double
        var writtenFrames: Int
        var droppedFrames: Int
        var streamStats: [StreamDropStats]
        var dropsByStream: [String: Int]
        var exposureShifts: [ExposureShiftEvent]
        var verdict: Verdict
        var colorSpace: ColorDescriptor.Space
        var actualCodecName: String
        var pathGoodFraction: Double
        var meshParts: Int
        var hasRoomOBJ: Bool
        var audioPeakLinear: Float
        var audioClippedSamples: Int
        var audioWAVURL: URL?
        var didKeepSpace: Bool
        var thermalShedStreams: [String]
        var maxDistanceFromStartM: Double
        var fallbackNote: String?
        var surveyAtStop: SurveySnapshot?
        var finalizeFailed: Bool = false
        var writeErrors: [String] = []
    }

    struct ScanResult: @unchecked Sendable {
        var scanDir: URL
        var info: [String: Any]
        var durationSeconds: Double
        var frameCount: Int
        var droppedFrames: Int
        var streamStats: [StreamDropStats]
        var dropsByStream: [String: Int]
        var faceFrameCount: Int
        var depthFrameCount: Int
        var keyframeCount: Int
        var lampBracketCount: Int
        var vertexCount: Int
        var triangleCount: Int
        var meshParts: Int
        var coverageFraction: Double
        var hasRoomOBJ: Bool
        var hasColoredPLY: Bool
        var hasWorldMap: Bool
        var probeEXRURL: URL?
        var probeHDRURL: URL?
        var probePreview: UIImage?
        var didKeepSpace: Bool
        var finalizeFailed: Bool = false
        var writeErrors: [String] = []
    }

    /// Downsampled keyframe retained for depth-occluded vertex-color projection.
    struct KeyframeSample: Sendable {
        let index: Int
        let frameIndex: Int
        let tHost: Double
        let imageWidth: Int
        let imageHeight: Int
        let intrinsics: simd_float3x3
        let cameraToWorld: simd_float4x4
        let sharpness: Double
        let rgbWidth: Int
        let rgbHeight: Int
        /// Row-major top-to-bottom sRGB `UInt8`, `count == rgbWidth * rgbHeight * 3`.
        let rgb: [UInt8]
        let depthWidth: Int
        let depthHeight: Int
        /// Row-major depth in metres (`0` = invalid), `count == depthWidth * depthHeight`.
        let depth: [Float]
        /// Optional row-major confidence `0..2`, `count == depthWidth * depthHeight`.
        let confidence: [UInt8]
    }

    // MARK: - Frozen v1 Face Blendshapes (exact 52-element order from v1 `Scan.shapes`)

    static let blendShapeLocations: [ARFaceAnchor.BlendShapeLocation] = [
        .browDownLeft, .browDownRight, .browInnerUp, .browOuterUpLeft, .browOuterUpRight,
        .cheekPuff, .cheekSquintLeft, .cheekSquintRight,
        .eyeBlinkLeft, .eyeBlinkRight, .eyeLookDownLeft, .eyeLookDownRight,
        .eyeLookInLeft, .eyeLookInRight, .eyeLookOutLeft, .eyeLookOutRight,
        .eyeLookUpLeft, .eyeLookUpRight, .eyeSquintLeft, .eyeSquintRight,
        .eyeWideLeft, .eyeWideRight,
        .jawForward, .jawLeft, .jawOpen, .jawRight,
        .mouthClose, .mouthDimpleLeft, .mouthDimpleRight, .mouthFrownLeft, .mouthFrownRight,
        .mouthFunnel, .mouthLeft, .mouthLowerDownLeft, .mouthLowerDownRight,
        .mouthPressLeft, .mouthPressRight, .mouthPucker, .mouthRight,
        .mouthRollLower, .mouthRollUpper, .mouthShrugLower, .mouthShrugUpper,
        .mouthSmileLeft, .mouthSmileRight, .mouthStretchLeft, .mouthStretchRight,
        .mouthUpperUpLeft, .mouthUpperUpRight,
        .noseSneerLeft, .noseSneerRight, .tongueOut,
    ]

    /// Frozen 73-column v1 `face.csv` header (`face,t,m00..m33,look_x,look_y,look_z,<52 blendshapes>`).
    static let faceCSVHeader: String =
        "face,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,look_x,look_y,look_z,"
        + blendShapeLocations.map(\.rawValue).joined(separator: ",")

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return ARWorldTrackingConfiguration.isSupported
        #endif
    }

    private static let lampSteps: [Double] = [16.0, 256.0]
    private static let maxLampBrackets = 40
    private static let maxInMemoryColorKeyframes = 96
    private static let maxSavedKeyframes = 240
    /// Phones without LiDAR: on the iPhone 16e, ARKit's world tracker only accepts 8-bit 4:2:0 / 4:2:2 camera
    /// buffers. A 10-bit HLG, HDR or Log tracking picture makes it fail to create its camera frame and crash
    /// inside ARKit. Other phones without LiDAR are untested, so film sessions on every phone without scene
    /// depth stay 8-bit SDR. Phones with LiDAR track 10-bit pictures and are not affected.
    private static let requiresSDRTracking: Bool = !ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)

    // MARK: - Dependencies & Queues

    private let frameHub: LiveFrameHub
    private let meterHub: MeterHub
    private let clockSync: ClockSync
    private let sensorEngine: SensorEngine
    private let exposure: ExposureController
    private let audioMeter: AudioMeterEngine
    private let pcmConverter = PCMConverter()
    private let flickerAnalyzer: FlickerAnalyzer?
    private lazy var syncTone = SyncTonePlayer()

    private let queue = DispatchQueue(label: "anomaly.witness.arscan", qos: .userInitiated)
    private let keyframeQueue = DispatchQueue(label: "anomaly.witness.arscan.keyframes", qos: .utility)
    private let depthIOQueue = DispatchQueue(label: "anomaly.witness.arscan.depthio", qos: .utility)
    private let flickerQueue = DispatchQueue(label: "anomaly.witness.arscan.flicker", qos: .utility)
    /// Dedicated queue for `ARSession.pause()` so it is never called from `session.delegateQueue` (`queue`).
    private let pauseQueue = DispatchQueue(label: "anomaly.witness.arscan.pause", qos: .userInitiated)

    /// Software renderer keeps sparse keyframe JPEG/thumbnail encoding safe during background `stopScan()` drains.
    private let ciContext = CIContext(options: [.useSoftwareRenderer: true, .cacheIntermediates: false])

    /// RealityKit preview view hosted by `WitnessStore.arPreviewView` during `.scan`.
    /// Created and detached strictly on `@MainActor`.
    @MainActor private(set) var previewView: ARView?

    // MARK: - Callbacks

    var onPreviewViewChanged: (@MainActor @Sendable (UIView?) -> Void)?
    var onFirstScanFrame: (@Sendable () -> Void)?
    var onReading: (@Sendable (CameraReading) -> Void)?
    var onScanProgress: (@Sendable (ScanProgress) -> Void)?
    var onSurveySnapshot: (@Sendable (SurveySnapshot) -> Void)?
    var onCovered: (@Sendable () -> Void)?
    var onReady: (@Sendable (Bool) -> Void)?
    var onTrouble: (@Sendable (String) -> Void)?
    var onInterruptionEnded: (@Sendable () -> Void)?
    var onAudioSample: (@Sendable (CMSampleBuffer, Double) -> Void)?
    var onDrop: (@Sendable (DropEvent) -> Void)?
    var onExposureShift: (@Sendable (ExposureShiftEvent) -> Void)?
    var onFlicker: (@Sendable (FlickerReading) -> Void)?
    var onCoachSignal: (@Sendable (CoachEngine.Signal?) -> Void)?
    var onTrackingState: (@Sendable (Int, String) -> Void)?
    var onFallbackNote: (@Sendable (String?) -> Void)?
    var onColorSpaceChanged: (@Sendable (ColorDescriptor.Space) -> Void)?
    /// Fired if an internal restart (e.g. session-only Log fallback) or interruption invalidates shared world space.
    var onSpaceReset: (@Sendable () -> Void)?

    // MARK: - Shared Thread-Safe State

    private struct SharedState {
        var purpose: Purpose?
        var isLive = false
        var isFirm = false
        var isRecording = false
        var didKeepSpace = false
        var providesAudio = false
        var hasPreviewView = false
        var setup = Setup()
        var openSetup: Setup?
        var orientation: UIInterfaceOrientation = .portrait
        var latestReading = CameraReading()
        var latestScanProgress = ScanProgress()
        var latestSurvey = SurveySnapshot()
        var latestPressure: (level: String, factors: [String]) = ("nominal", [])
        var maxDistanceM: Double = 0
        var aeAfLocked = false
        var awbLocked = false
        var fallbackNote: String?
        var focusPoint = CGPoint(x: 0.5, y: 0.5)
        var surveyViewportSize: CGSize?
        var surveyUseImperial = false
        var latestReticleHit: ReticleHit?
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())

    // MARK: - Queue-Confined State (`queue`)

    private var session = ARSession()
    private var needsSessionRecreation = false
    private var sessionRunningUnpaused = false
    private var spaceWasResetOrPaused = true
    private var providesAudio = false
    private var currentPurpose: Purpose?
    private var currentSetup = Setup()
    private var expectedSize: CGSize?
    private var configuredFPS: Double = 30
    private var configuredEnvProbe = false
    private var configuredClassification = false
    private var configuredFaceTracking = false
    private var formatDesc: CMVideoFormatDescription?
    private var latestColorDesc: ColorDescriptor = .rec709BGRA
    private var primaryLens: AVCaptureDevice?
    private var seenFrames = 0
    private var loggedFirstFrame = false
    private var lastFrameSeenHost: Double = 0
    private var openAskedHost: Double = 0
    private var triedColorRequest = false
    private var pendingColorSpace: ColorDescriptor.Space?
    private var pendingColorSpaceDeadline: Double = 0
    /// Session-only Log/HLG fallbacks (NEVER persisted to UserDefaults!).
    private var disabledLog2ForSession = ARScanEngine.requiresSDRTracking
    private var disabledLogForSession = ARScanEngine.requiresSDRTracking
    private var disabledHLGForSession = ARScanEngine.requiresSDRTracking
    private var preserveColorFallbacksAcrossClose = false
    private var openGeneration: UInt64 = 0

    // Cancellable scheduled items.
    private var dipWorkItems: [DispatchWorkItem] = []
    private var dipGeneration: UInt64 = 0
    private var chirpWorkItem: DispatchWorkItem?
    private var logWatchdogItem: DispatchWorkItem?

    // Scan lamp-dip state.
    private var scanBaseExposure: (time: Double, iso: Float)?
    private var dipping = false
    private var dipCooldownUntilHost: Double = 0
    private var lastFaceSeenHost: Double = 0
    private var lastProgressEmitHost: Double = 0
    private var lastMeshStatsHost: Double = 0
    private var cachedMeshStats: (verts: Int, tris: Int, anchors: Int, areaM2: Double) = (0, 0, 0, 0)
    private var lastReadingEmitHost: Double = 0
    private var lastTrackingEmitHost: Double = 0
    private var lastAudioMeterEmitHost: Double = 0
    private var lastSurveyEmitHost: Double = 0
    private var lastTrackingCode = -1
    private var lastTrackingReason = ""
    private var lastCoachSignal: CoachEngine.Signal?
    private var thermalLevel = 0
    private enum ARAudioClockDomain {
        case machAbsolute
        case machContinuous
    }
    private var audioClockDomain: ARAudioClockDomain?
    private var latestAROffsetS: Double = 0
    private let inFlightKeyframes = OSAllocatedUnfairLock(initialState: 0)
    private let inFlightDepth = OSAllocatedUnfairLock(initialState: 0)
    private let flickerBusy = OSAllocatedUnfairLock(initialState: false)
    private var flickerScratchBuffer: CVPixelBuffer?
    private static let maxInFlightDepth = 6

    // Active recordings (accessed on `queue`).
    private var filmRun: FilmRun?
    private var scanRun: ScanRun?
    private var inFlightStopScan: (id: UInt64, task: Task<ScanResult?, Never>)?
    private var nextStopScanID: UInt64 = 0

    // Survey state (accessed on `queue`).
    private struct ReticleHit: Sendable {
        var position: SIMD3<Float>
        var distanceM: Double
        var confidence: Int
        var isHorizontal: Bool
    }
    private var surveyPoints: [SurveyPoint] = []
    private var filmSurveyActive = false
    // Turning off the overlay can leave markers in this world until a reset or close.
    private var hasFilmSurveyState = false
    private var surveyFloorY: Float?
    private var explicitSurveyFloorY: Float?
    private var latestReticleHit: ReticleHit?
    private var latestCameraPos: SIMD3<Float>?

    // MARK: - Active Run Containers

    private final class FilmRun: @unchecked Sendable {
        let bundleURL: URL
        let takeDir: URL
        let audioDir: URL?
        let movie: MovieWriter
        let width: Int
        let height: Int
        let fps: Double
        let rotationDeg: Int
        let rotationSource: String
        let pressedHost: Double
        let follows: Bool
        let saveWAVStem: Bool
        let cameraBaseDict: [String: Any]
        let readout: LensCalibrationEngine.ReadoutProfile
        let timecodeStart: String
        let journal: TakeJournal?
        let path: AsyncTableWriter
        let frames: AsyncTableWriter
        let framesV2: AsyncTableWriter
        let depth: DepthBufferFile?
        let confidence: DepthBufferFile?
        var sceneExtras = ARSceneExtras()
        var surveyAtStop: SurveySnapshot?
        let drops: DropTracker
        let judge = JudgeEngine()
        let startShift: Double
        let didKeepSpace: Bool
        let fallbackNote: String?

        var rideLog: AsyncTableWriter?
        var wavWriter: StreamingWAVWriter?
        var wavSampleRate: Double = 48_000
        var count = 0
        var trackedCount = 0
        var colorDesc: ColorDescriptor
        var home = SIMD3<Float>.zero
        var maxDistM = 0.0
        var firstTHost: Double?
        var lastTHost: Double?
        var sparseDepth = false
        var shedStreams: Set<String> = []
        var exposureShifts: [ExposureShiftEvent] = []
        var aeLockedAtStart = false
        var awbLockedAtStart = false
        var afLockedAtStart = false
        var apertureLockedAtStart = false
        var focalLength35mm: Double = 24
        var minFocusDistanceM: Double?
        var providesAudio = false
        var hasAudio = false
        var wavInitFailed = false
        var wavInitError: String?
        var movieFailedReported = false
        var terminalMovieError: String?
        var lastCheckpointHost: Double = 0

        init(
            bundleURL: URL,
            takeDir: URL,
            audioDir: URL?,
            movie: MovieWriter,
            width: Int,
            height: Int,
            fps: Double,
            rotationDeg: Int,
            rotationSource: String,
            pressedHost: Double,
            setup: Setup,
            hasDepth: Bool,
            cameraBaseDict: [String: Any],
            readout: LensCalibrationEngine.ReadoutProfile,
            colorDesc: ColorDescriptor,
            timecodeStart: String,
            startShift: Double,
            didKeepSpace: Bool,
            fallbackNote: String?,
            journal: TakeJournal?,
            onDrop: (@Sendable (DropEvent) -> Void)?
        ) throws {
            self.bundleURL = bundleURL
            self.takeDir = takeDir
            self.audioDir = audioDir
            self.movie = movie
            self.width = width
            self.height = height
            self.fps = fps
            self.rotationDeg = rotationDeg
            self.rotationSource = rotationSource
            self.pressedHost = pressedHost
            self.follows = setup.light.way == .follow
            self.saveWAVStem = setup.sound.saveWAVStems
            self.cameraBaseDict = cameraBaseDict
            self.readout = readout
            self.colorDesc = colorDesc
            self.timecodeStart = timecodeStart
            self.startShift = startShift
            self.didKeepSpace = didKeepSpace
            self.fallbackNote = fallbackNote
            self.journal = journal

            try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)
            self.path = try AsyncTableWriter(url: takeDir.appending(path: "path.csv"), header: WitnessCSV.path)
            self.frames = try AsyncTableWriter(url: takeDir.appending(path: "frames.csv"), header: WitnessCSV.frames)
            self.framesV2 = try AsyncTableWriter(url: takeDir.appending(path: "frames_v2.csv"), header: WitnessCSV.framesV2)
            // ARKit take/room_depth stays f32 + room_depth_confidence u8 (matching v1 Scan.swift & Store.swift).
            self.depth = hasDepth ? try DepthBufferFile(directory: takeDir, name: "room_depth", forceF16Metres: false) : nil
            self.confidence = hasDepth ? try DepthBufferFile(directory: takeDir, name: "room_depth_confidence", forceF16Metres: false) : nil
            self.drops = DropTracker(csvURL: takeDir.appending(path: "drops.csv"), onDrop: onDrop)
            self.drops.register(stream: "back", nominalFPS: fps, isCFR: true)
            if hasDepth { self.drops.register(stream: "room_depth", nominalFPS: fps * 0.5, isCFR: false) }
        }
    }

    private final class ScanRun: @unchecked Sendable {
        let scanDir: URL
        let hdriDir: URL
        let keyframesDir: URL
        let playChirps: Bool
        let chirpVolume: Float
        let backRotation: Int
        let isInternalStorage: Bool
        let fps: Double
        let saveKeyframes: Bool
        let wantVertexColor: Bool
        let wantWorldMap: Bool
        let wantEnvProbe: Bool
        let classificationEnabled: Bool
        let didKeepSpace: Bool
        let journal: TakeJournal?
        let path: AsyncTableWriter
        let lighting: AsyncTableWriter
        let depth: DepthBufferFile
        let confidence: DepthBufferFile
        let drops: DropTracker
        let startedAt = Date()

        var sceneExtras = ARSceneExtras()
        var movie: MovieWriter?
        var movieCreationFailed = false
        var movieFailedReported = false
        var terminalMovieError: String?
        var movieWidth = 0
        var movieHeight = 0
        var faceTable: AsyncTableWriter?
        var faceVertices: AsyncBinaryWriter?
        var wroteFaceTopology = false
        var chirps: [Double] = []
        var stopping = false
        var frames = 0
        var faces = 0
        var firstTHost: Double?
        var lastTHost: Double?
        var sides = Set<Int>()
        var lookedUp = false
        var lookedDown = false
        var covered = false
        var lamps: [SIMD3<Float>] = []
        var highConfSum = 0.0
        var highConfSamples = 0
        var lastHighConfRatio = 0.0

        // Keyframe selector state (accessed on `queue`).
        var lastKeyframePos: SIMD3<Float>?
        var lastKeyframeFwd: SIMD3<Float>?
        var lastKeyframeHost: Double = 0
        var runningSharpness: Double = 0
        var nextKeyframeIndex = 0

        // Keyframe outputs (mutated under `kfLock` from `keyframeQueue`).
        let kfLock = NSLock()
        var keyframeMeta: [[String: Any]] = []
        var colorKeyframes: [KeyframeSample] = []

        init(
            scanDir: URL,
            hdriDir: URL,
            setup: Setup,
            fps: Double,
            playChirps: Bool,
            backRotation: Int,
            isInternalStorage: Bool,
            classificationEnabled: Bool,
            didKeepSpace: Bool,
            journal: TakeJournal?,
            onDrop: (@Sendable (DropEvent) -> Void)?
        ) throws {
            self.scanDir = scanDir
            self.hdriDir = hdriDir
            self.keyframesDir = scanDir.appending(path: "keyframes", directoryHint: .isDirectory)
            self.playChirps = playChirps
            self.chirpVolume = Float(min(max(setup.sound.volume, 0.05), 1.0))
            self.backRotation = backRotation
            self.isInternalStorage = isInternalStorage
            self.fps = fps
            self.saveKeyframes = setup.scan.saveKeyframes
            self.wantVertexColor = setup.scan.vertexColor
            self.wantWorldMap = setup.scan.saveWorldMap
            self.wantEnvProbe = setup.scan.envProbe
            self.classificationEnabled = classificationEnabled
            self.didKeepSpace = didKeepSpace
            self.journal = journal

            try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
            if saveKeyframes {
                try FileManager.default.createDirectory(at: keyframesDir, withIntermediateDirectories: true)
            }
            self.path = try AsyncTableWriter(url: scanDir.appending(path: "path.csv"), header: WitnessCSV.path)
            self.lighting = try AsyncTableWriter(url: scanDir.appending(path: "lighting.csv"), header: WitnessCSV.lighting)
            self.depth = try DepthBufferFile(directory: scanDir, name: "room_depth", forceF16Metres: false)
            self.confidence = try DepthBufferFile(directory: scanDir, name: "room_depth_confidence", forceF16Metres: false)
            self.drops = DropTracker(csvURL: scanDir.appending(path: "drops.csv"), onDrop: onDrop)
            self.drops.register(stream: "scan", nominalFPS: fps, isCFR: true)
            self.drops.register(stream: "scan_depth", nominalFPS: fps * 0.5, isCFR: false)
        }
    }

    // MARK: - Init & Accessors

    init(
        frameHub: LiveFrameHub,
        meterHub: MeterHub,
        clockSync: ClockSync,
        sensorEngine: SensorEngine,
        audioMeter: AudioMeterEngine = AudioMeterEngine(),
        exposureController: ExposureController? = nil,
        flickerAnalyzer: FlickerAnalyzer? = nil
    ) {
        self.frameHub = frameHub
        self.meterHub = meterHub
        self.clockSync = clockSync
        self.sensorEngine = sensorEngine
        self.audioMeter = audioMeter
        self.exposure = exposureController ?? ExposureController(clockSync: clockSync)
        self.flickerAnalyzer = flickerAnalyzer
        super.init()
    }

    var purpose: Purpose? { stateLock.withLockUnchecked { $0.purpose } }
    var isLive: Bool { stateLock.withLockUnchecked { $0.isLive } }
    var isRecording: Bool { stateLock.withLockUnchecked { $0.isRecording } }
    var didKeepSpace: Bool { stateLock.withLockUnchecked { $0.didKeepSpace } }
    var latestReading: CameraReading { stateLock.withLockUnchecked { $0.latestReading } }
    var latestScanProgress: ScanProgress { stateLock.withLockUnchecked { $0.latestScanProgress } }
    var latestSurvey: SurveySnapshot { stateLock.withLockUnchecked { $0.latestSurvey } }
    var latestPressure: (level: String, factors: [String]) { stateLock.withLockUnchecked { $0.latestPressure } }
    var maxDistanceFromStartM: Double { stateLock.withLockUnchecked { $0.maxDistanceM } }
    var isDaylight: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return primaryCamera.map { ExposureController.isDaylight(device: $0) } ?? false
        #endif
    }

    private var primaryCamera: AVCaptureDevice? {
        ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera
    }

    private static func wantsAudio(for purpose: Purpose) -> Bool {
        AVAudioApplication.shared.recordPermission == .granted && (purpose == .film || purpose == .scan)
    }

    // MARK: - Lifecycle

    /// Opens (or reconfigures) the `ARSession` for `purpose`.
    /// `keepSpace: true` preserves the current world coordinate origin ONLY if the session is actively
    /// running and has NOT been paused, interrupted, or reset; otherwise `OpenResult.didKeepSpace` is `false`.
    @discardableResult
    func open(
        purpose: Purpose,
        setup: Setup,
        keepSpace: Bool = false,
        orientation: UIInterfaceOrientation = .portrait,
        attachPreviewView: Bool = true,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws -> OpenResult {
        guard Self.isSupported else { throw AREngineError.unsupported }
        if Task.isCancelled || isCancelled() { throw CancellationError() }
        let openT0 = ClockSync.hostTimeNow()
        AppLogger.debug("arscan", "open enter purpose=\(purpose.rawValue) keepSpace=\(keepSpace)")

        stateLock.withLockUnchecked { s in
            s.orientation = orientation
            s.setup = setup
        }

        // Fast path: identical configuration already running — just refresh exposure/light and keep space.
        let (fastResult, existingSession, shouldRecreate): (OpenResult?, ARSession, Bool) = await withCheckedContinuation { cont in
            queue.async { [self] in
                guard keepSpace, !needsSessionRecreation,
                      sessionRunningUnpaused, !spaceWasResetOrPaused,
                      currentPurpose == purpose,
                      providesAudio == Self.wantsAudio(for: purpose),
                      currentSetup.sound.bluetooth == setup.sound.bluetooth else {
                    cont.resume(returning: (nil, session, needsSessionRecreation))
                    return
                }
                let same: Bool = switch purpose {
                case .film:
                    currentSetup.back.width == setup.back.width
                        && currentSetup.back.height == setup.back.height
                        && abs(currentSetup.back.fps - setup.back.fps) < 0.01
                        && currentSetup.back.colour == setup.back.colour
                case .scan:
                    currentSetup.scan.mesh == setup.scan.mesh
                        && currentSetup.scan.classification == setup.scan.classification
                        && currentSetup.scan.face == setup.scan.face
                        && currentSetup.scan.envProbe == setup.scan.envProbe
                case .survey:
                    true
                }
                guard same else {
                    cont.resume(returning: (nil, session, false))
                    return
                }
                setCurrentSetupOnQueue(setup)
                thermalLevel = 0
                if purpose == .film {
                    applyFilmLightOnQueue()
                }
                let res = expectedSize ?? CGSize(width: 1920, height: 1440)
                let kept = true
                let note = stateLock.withLockUnchecked { s -> String? in
                    s.openSetup = setup
                    s.didKeepSpace = kept
                    return s.fallbackNote
                }
                let result = OpenResult(
                    purpose: purpose,
                    didKeepSpace: kept,
                    resolution: res,
                    fps: configuredFPS,
                    colorSpace: latestColorDesc.space,
                    hasMesh: ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) && (purpose != .scan || setup.scan.mesh),
                    hasClassification: configuredClassification,
                    hasDepth: ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth),
                    hasFaceTracking: configuredFaceTracking,
                    hasEnvProbe: configuredEnvProbe,
                    fallbackNote: note
                )
                cont.resume(returning: (result, session, false))
            }
        }
        if let fastResult {
            if attachPreviewView {
                await syncPreviewView(for: purpose, session: existingSession)
            }
            AppLogger.info("arscan", "reused purpose=\(purpose.rawValue) in \(Int(((ClockSync.hostTimeNow() - openT0) * 1000).rounded())) ms")
            return fastResult
        }

        if Task.isCancelled || isCancelled() { throw CancellationError() }

        // An in-place transition can reach open without first closing the failed session.
        let activeSession: ARSession
        if shouldRecreate {
            await detachPreviewViewOnMain()
            let (wasRunning, wasStarting): (Bool, Bool) = try await withCheckedThrowingContinuation { cont in
                queue.async { [self] in
                    guard session === existingSession, needsSessionRecreation else {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    let detached = detachSessionOnQueue()
                    cont.resume(returning: (detached.wasRunning, detached.wasStarting))
                }
            }
            activeSession = await pauseSession(existingSession, wasRunning: wasRunning, wasStarting: wasStarting, shouldRecreate: true)
            try await ARKitHandoffGate.waitIfNeeded()
            if Task.isCancelled || isCancelled() { throw CancellationError() }
        } else {
            activeSession = existingSession
        }

        // Prepare or detach ARView on @MainActor BEFORE running the new configuration.
        // For `.film` (or headless probe opens), detach ARView (swapping its session to a dummy first so ARView.deinit cannot pause ours!).
        if attachPreviewView {
            await syncPreviewView(for: purpose, session: activeSession)
        } else {
            await detachPreviewViewOnMain()
        }

        if Task.isCancelled || isCancelled() {
            if attachPreviewView, purpose == .scan {
                await detachPreviewViewOnMain()
            }
            throw CancellationError()
        }

        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        let result: OpenResult = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async { [self] in
                    if taskCancelled.withLock({ $0 }) || isCancelled() || session !== activeSession || needsSessionRecreation {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    let res = runConfigurationOnQueue(purpose: purpose, setup: setup, keepSpace: keepSpace)
                    cont.resume(returning: res)
                }
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }

        let openMs = Int(((ClockSync.hostTimeNow() - openT0) * 1000).rounded())
        AppLogger.info("arscan", "open done purpose=\(purpose.rawValue) in \(openMs) ms")
        if purpose == .survey {
            onSurveySnapshot?(latestSurvey)
        } else if purpose == .scan {
            onScanProgress?(latestScanProgress)
        }
        return result
    }

    /// Returns `true` if applying `setup` requires reconfiguring the open `ARSession` via `open(...)`.
    func needsRebuild(for setup: Setup) -> Bool {
        let (purpose, openSetup, openProvidesAudio) = stateLock.withLockUnchecked { ($0.purpose, $0.openSetup, $0.providesAudio) }
        guard let purpose, let cur = openSetup else { return true }
        if openProvidesAudio != Self.wantsAudio(for: purpose) { return true }
        if cur.sound.bluetooth != setup.sound.bluetooth { return true }
        switch purpose {
        case .film:
            return cur.back.width != setup.back.width
                || cur.back.height != setup.back.height
                || abs(cur.back.fps - setup.back.fps) >= 0.01
                || cur.back.colour != setup.back.colour
        case .scan:
            return cur.scan.mesh != setup.scan.mesh
                || cur.scan.classification != setup.scan.classification
                || cur.scan.face != setup.scan.face
                || cur.scan.envProbe != setup.scan.envProbe
        case .survey:
            return false
        }
    }

    func updateSetup(_ setup: Setup) {
        stateLock.withLockUnchecked { $0.setup = setup }
        queue.async { [self] in
            setCurrentSetupOnQueue(setup)
            if currentPurpose == .film {
                applyFilmLightOnQueue()
            }
        }
    }

    func setShowConfidencePreview(_ enabled: Bool) {
        stateLock.withLockUnchecked { $0.setup.scan.showConfidence = enabled }
    }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        stateLock.withLockUnchecked { $0.orientation = orientation }
    }

    /// Waits until ARKit reaches `.normal` tracking and auto-exposure settles (up to `timeoutSeconds`).
    func waitUntilFirm(timeoutSeconds: Double = 3.0) async {
        #if targetEnvironment(simulator)
        return
        #else
        let deadline = ClockSync.hostTimeNow() + max(0.1, timeoutSeconds)
        while ClockSync.hostTimeNow() < deadline {
            let firm = stateLock.withLockUnchecked { $0.isFirm }
            let adjusting = primaryCamera?.isAdjustingExposure == true
            if firm && !adjusting { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        #endif
    }

    /// Resets session-only Apple Log / Log 2 / HLG fallback flags (e.g. when user explicitly opens a fresh session).
    func resetSessionColorFallbacks() {
        queue.async { [self] in resetSessionColorFallbacksOnQueue() }
    }

    private func resetSessionColorFallbacksOnQueue() {
        disabledLogForSession = Self.requiresSDRTracking
        disabledLog2ForSession = Self.requiresSDRTracking
        disabledHLGForSession = Self.requiresSDRTracking
        preserveColorFallbacksAcrossClose = false
        stateLock.withLockUnchecked { $0.fallbackNote = nil }
    }

    private func setCurrentSetupOnQueue(_ setup: Setup) {
        if currentSetup.back.colour != setup.back.colour {
            resetSessionColorFallbacksOnQueue()
        }
        currentSetup = setup
    }

    /// Pauses `ARSession`, cancels all pending lamp-dip/watchdog work items, and detaches `ARView` on `@MainActor`.
    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("arscan", "close enter")
        // Flush any still-active recording defensively before pausing (skipping tail sync chirp).
        let activeKind: (film: Bool, scan: Bool) = await withCheckedContinuation { cont in
            queue.async { [self] in
                cont.resume(returning: (filmRun != nil, scanRun != nil || inFlightStopScan != nil))
            }
        }
        if activeKind.film { _ = await stopFilm() }
        if activeKind.scan { _ = await stopScan(playTailChirp: false, pauseBeforeExport: true) }

        // Detach ARView first so RealityKit stops rendering/polling our ARSession before we pause it.
        await detachPreviewViewOnMain()

        let (wasRunning, wasStarting, sessionToPause, shouldRecreate): (Bool, Bool, ARSession, Bool) = await withCheckedContinuation { cont in
            queue.async { [self] in
                openGeneration &+= 1
                cancelScheduledWorkOnQueue()
                if flickerAnalyzer?.isActive == true {
                    applyFlickerSignalOnQueue(false)
                }
                if let d = primaryLens ?? primaryCamera {
                    exposure.release(d)
                }
                exposure.stopFollow()
                exposure.clearShiftBaseline()
                let detached = detachSessionOnQueue()
                providesAudio = false
                currentPurpose = nil
                formatDesc = nil
                primaryLens = nil
                expectedSize = nil
                seenFrames = 0
                loggedFirstFrame = false
                pendingColorSpace = nil
                pendingColorSpaceDeadline = 0
                audioClockDomain = nil
                lastAudioMeterEmitHost = 0
                flickerScratchBuffer = nil
                scanBaseExposure = nil
                dipping = false
                thermalLevel = 0
                latestReticleHit = nil
                let closingFilmSurvey = hasFilmSurveyState
                filmSurveyActive = false
                if closingFilmSurvey {
                    hasFilmSurveyState = false
                    surveyPoints.removeAll()
                    surveyFloorY = nil
                    explicitSurveyFloorY = nil
                    latestCameraPos = nil
                }
                if !preserveColorFallbacksAcrossClose {
                    resetSessionColorFallbacksOnQueue()
                }
                stateLock.withLockUnchecked { s in
                    s.purpose = nil
                    s.openSetup = nil
                    s.providesAudio = false
                    s.isLive = false
                    s.isFirm = false
                    s.isRecording = false
                    s.didKeepSpace = false
                    s.latestPressure = ("nominal", [])
                    s.latestSurvey.active = false
                    if closingFilmSurvey { s.latestSurvey = SurveySnapshot(useImperial: s.surveyUseImperial) }
                    s.latestReticleHit = nil
                    s.fallbackNote = nil
                }
                if closingFilmSurvey { onSurveySnapshot?(latestSurvey) }
                cont.resume(returning: detached)
            }
        }

        let pauseT0 = ClockSync.hostTimeNow()
        await pauseSession(sessionToPause, wasRunning: wasRunning, wasStarting: wasStarting, shouldRecreate: shouldRecreate)
        let pauseMs = Int(((ClockSync.hostTimeNow() - pauseT0) * 1000).rounded())

        frameHub.clearAll()
        onReady?(false)
        let totalMs = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
        AppLogger.info("arscan", "ARSession paused & closed in \(totalMs) ms (pause=\(pauseMs)ms, wasRunning=\(wasRunning))")
    }

    private func detachSessionOnQueue() -> (wasRunning: Bool, wasStarting: Bool, sessionToPause: ARSession, shouldRecreate: Bool) {
        let wasUnpaused = sessionRunningUnpaused
        let wasRunning = wasUnpaused || currentPurpose != nil
        let wasStarting = wasUnpaused && !loggedFirstFrame && seenFrames == 0
        session.delegate = nil
        session.delegateQueue = nil
        sessionRunningUnpaused = false
        spaceWasResetOrPaused = true
        return (wasRunning, wasStarting, session, needsSessionRecreation)
    }

    @discardableResult
    private func pauseSession(_ sessionToPause: ARSession, wasRunning: Bool, wasStarting: Bool, shouldRecreate: Bool) async -> ARSession {
        // Pause off the delegate queue so ARKit can synchronously drain in-flight callbacks.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if wasRunning { ARKitHandoffGate.beginPause(wasStarting: wasStarting) }
            pauseQueue.async {
                sessionToPause.pause()
                cont.resume()
            }
        }

        guard shouldRecreate else { return sessionToPause }
        return await withCheckedContinuation { cont in
            queue.async { [self] in
                if session === sessionToPause, needsSessionRecreation {
                    session = ARSession()
                    needsSessionRecreation = false
                    AppLogger.info("arscan", "recreated ARSession after failure")
                }
                cont.resume(returning: session)
            }
        }
    }

    @MainActor
    private func syncPreviewView(for purpose: Purpose, session: ARSession) {
        if purpose == .scan {
            if let existing = previewView {
                existing.debugOptions = [.showSceneUnderstanding]
                if existing.session !== session {
                    existing.session = session
                }
                stateLock.withLockUnchecked { $0.hasPreviewView = true }
                onPreviewViewChanged?(existing)
                return
            }
            let v = ARView(frame: .zero, cameraMode: .ar, automaticallyConfigureSession: false)
            v.session = session
            v.debugOptions = [.showSceneUnderstanding]
            v.environment.sceneUnderstanding.options = []
            v.renderOptions = [
                .disableMotionBlur,
                .disableDepthOfField,
                .disableHDR,
                .disableGroundingShadows,
                .disablePersonOcclusion,
            ]
            previewView = v
            stateLock.withLockUnchecked { $0.hasPreviewView = true }
            onPreviewViewChanged?(v)
        } else {
            // `.film` and `.survey` render via the Metal viewfinder (`LiveFrameHub`).
            detachPreviewViewOnMain()
        }
    }

    @MainActor
    private func detachPreviewViewOnMain() {
        stateLock.withLockUnchecked { $0.hasPreviewView = false }
        guard let v = previewView else {
            onPreviewViewChanged?(nil)
            return
        }
        previewView = nil
        v.debugOptions = []
        // Swap out our shared ARSession before releasing ARView so ARView.deinit cannot pause a kept-space session.
        v.session = ARSession()
        v.removeFromSuperview()
        onPreviewViewChanged?(nil)
    }

    private func runConfigurationOnQueue(purpose: Purpose, setup: Setup, keepSpace: Bool) -> OpenResult {
        openGeneration &+= 1
        cancelScheduledWorkOnQueue()
        exposure.stopFollow()
        exposure.clearShiftBaseline()

        let canKeep = keepSpace && sessionRunningUnpaused && !spaceWasResetOrPaused && currentPurpose != nil
        let wantAudio = Self.wantsAudio(for: purpose)
        if wantAudio {
            AudioToolsEngine.configureAudioSession(bluetooth: setup.sound.bluetooth)
        }

        let cfg = ARWorldTrackingConfiguration()
        cfg.worldAlignment = .gravity
        cfg.isLightEstimationEnabled = true
        cfg.isAutoFocusEnabled = (purpose == .film || purpose == .survey)
        cfg.providesAudioData = wantAudio

        let supportsMesh = ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh)
        let supportsClass = ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification)
        var hasMesh = false
        var hasClass = false
        switch purpose {
        case .scan:
            if setup.scan.mesh {
                if setup.scan.classification && supportsClass {
                    cfg.sceneReconstruction = .meshWithClassification
                    hasMesh = true
                    hasClass = true
                } else if supportsMesh {
                    cfg.sceneReconstruction = .mesh
                    hasMesh = true
                }
            }
            cfg.planeDetection = [.horizontal, .vertical]
        case .film:
            cfg.planeDetection = [.horizontal]
            if supportsMesh {
                cfg.sceneReconstruction = .mesh
                hasMesh = true
            }
        case .survey:
            if supportsMesh {
                cfg.sceneReconstruction = .mesh
                hasMesh = true
            }
            cfg.planeDetection = [.horizontal, .vertical]
        }

        let hasDepth = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        if hasDepth {
            cfg.frameSemantics.insert(.sceneDepth)
        }

        var hasEnvProbe = false
        if purpose == .scan && setup.scan.envProbe {
            cfg.environmentTexturing = .automatic
            cfg.wantsHDREnvironmentTextures = true
            hasEnvProbe = true
        } else if purpose == .survey && setup.scan.envProbe {
            cfg.environmentTexturing = .none
        }

        var hasFace = false
        if purpose == .scan && setup.scan.face && ARWorldTrackingConfiguration.supportsUserFaceTracking {
            cfg.userFaceTrackingEnabled = true
            hasFace = true
        }

        setCurrentSetupOnQueue(setup)
        var fallbackNote: String? = stateLock.withLockUnchecked { $0.fallbackNote }
        if purpose == .film, let vf = Self.selectVideoFormat(
            for: setup.back,
            allowLog2: !disabledLog2ForSession,
            allowLog: !disabledLogForSession,
            allowHLG: !disabledHLGForSession
        ) {
            cfg.videoFormat = vf
            let allHDRDisabled: Bool = switch setup.back.colour {
            case .normal: true
            case .hlg: disabledHLGForSession
            case .log: disabledLogForSession && disabledHLGForSession
            case .log2: disabledLog2ForSession && disabledLogForSession && disabledHLGForSession
            }
            // Native .HLG_BT2020 ARVideoFormats already stream 10-bit HLG (isVideoHDRSupported == false).
            cfg.videoHDRAllowed = vf.isVideoHDRSupported && !allHDRDisabled && vf.defaultColorSpace != .HLG_BT2020
            let native = vf.defaultColorSpace
            if setup.back.colour == .log2, disabledLog2ForSession, native != .appleLog2 {
                fallbackNote = native == .appleLog && !disabledLogForSession
                    ? "Live tracking fell back from Apple Log 2 to Apple Log"
                    : "Live tracking fell back from Apple Log 2 for this session"
            } else if setup.back.colour == .log, disabledLogForSession, native != .appleLog {
                fallbackNote = "Live tracking fell back from Apple Log for this session"
            } else if setup.back.colour == .hlg, disabledHLGForSession, native != .HLG_BT2020 {
                fallbackNote = "Live tracking fell back from HLG for this session"
            } else if (setup.back.colour == .log && native != .appleLog)
                || (setup.back.colour == .log2 && native != .appleLog2) {
                let actualLabel: String = switch native {
                case .appleLog2: "Apple Log 2"
                case .appleLog: "Apple Log"
                case .HLG_BT2020: "HLG"
                case .P3_D65: "Display P3"
                default: "Rec.709"
                }
                fallbackNote = "Live tracking using \(actualLabel) (\(setup.back.colour.name) unsupported by ARKit)"
            }
        } else if purpose != .film {
            fallbackNote = nil
        }

        let res = cfg.videoFormat.imageResolution
        let fps = Double(max(1, cfg.videoFormat.framesPerSecond))

        currentPurpose = purpose
        providesAudio = wantAudio
        expectedSize = (purpose == .film) ? res : nil
        configuredFPS = fps
        configuredEnvProbe = hasEnvProbe
        configuredClassification = hasClass
        configuredFaceTracking = hasFace
        formatDesc = nil
        seenFrames = 0
        loggedFirstFrame = false
        lastFrameSeenHost = ClockSync.hostTimeNow()
        openAskedHost = lastFrameSeenHost
        triedColorRequest = false
        pendingColorSpace = nil
        pendingColorSpaceDeadline = 0
        audioClockDomain = nil
        lastAudioMeterEmitHost = 0
        scanBaseExposure = nil
        dipping = false
        thermalLevel = 0
        dipCooldownUntilHost = 0
        lastFaceSeenHost = 0
        lastTrackingCode = -1
        lastTrackingReason = ""
        cachedMeshStats = (0, 0, 0, 0)
        primaryLens = primaryCamera

        if purpose == .film, wantAudio {
            audioMeter.configure(
                channels: [AudioMeterEngine.ChannelSpec(id: "back", label: "B", role: "Room (Back)")],
                sampleRate: 48_000,
                bitDepth: 24,
                strategy: "ARKit · Room (Back)"
            )
        }
        if purpose != .film, let d = primaryLens {
            exposure.release(d)
        }

        // ARKit timestamps are mapped to CMClock host time via ClockSync.observeARFrameTimestamp.
        clockSync.setSynchronizationClock(nil)
        session.delegateQueue = queue
        session.delegate = self

        let options: ARSession.RunOptions = canKeep
            ? []
            : [.resetTracking, .removeExistingAnchors, .resetSceneReconstruction]
        session.run(cfg, options: options)

        sessionRunningUnpaused = true
        spaceWasResetOrPaused = false
        primaryLens = primaryCamera
        if purpose == .film, flickerAnalyzer?.isActive == true {
            applyFlickerSignalOnQueue(true)
        }

        let initialColor: ColorDescriptor.Space = Self.mapCaptureColorSpace(cfg.videoFormat.defaultColorSpace)
        latestColorDesc = ColorDescriptor(
            space: initialColor,
            range: .tv,
            matrix: (initialColor == .appleLog || initialColor == .appleLog2 || initialColor == .hlgBT2020) ? .bt2020 : .bt709,
            chromaSiting: .left,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            pixelFormatFourCC: "420f",
            bitDepth: (initialColor == .rec709 || initialColor == .p3D65) ? 8 : 10,
            chromaSubsampling: "4:2:0",
            primariesTag: "",
            transferTag: "",
            logTransferTag: "",
            ycbcrMatrixTag: ""
        )

        let droppedFilmSurvey = !canKeep && hasFilmSurveyState && purpose != .survey
        if !canKeep || purpose != .film { filmSurveyActive = false }
        if !canKeep || purpose == .survey { hasFilmSurveyState = false }
        if !canKeep {
            surveyPoints.removeAll()
            surveyFloorY = nil
            explicitSurveyFloorY = nil
            latestReticleHit = nil
            latestCameraPos = nil
        }

        stateLock.withLockUnchecked { s in
            s.purpose = purpose
            s.openSetup = setup
            s.providesAudio = wantAudio
            s.isLive = (purpose != .film)
            s.isFirm = canKeep ? s.isFirm : false
            s.didKeepSpace = canKeep
            s.fallbackNote = fallbackNote
            s.aeAfLocked = false
            s.awbLocked = false
            if purpose == .scan {
                s.latestScanProgress = ScanProgress(trackingLabel: canKeep ? "Ready" : "Starting")
            }
            s.latestSurvey.active = (purpose == .survey || filmSurveyActive)
            if !s.latestSurvey.active || !canKeep {
                s.latestReticleHit = nil
            }
            if !canKeep {
                s.latestSurvey = SurveySnapshot(active: purpose == .survey, useImperial: s.surveyUseImperial)
            }
        }
        if droppedFilmSurvey { onSurveySnapshot?(latestSurvey) }
        onFallbackNote?(fallbackNote)
        if purpose != .film { onReady?(true) }

        AppLogger.info(
            "arscan",
            "open purpose=\(purpose.rawValue) \(Int(res.width))x\(Int(res.height))@\(Int(fps)) keepSpace=\(keepSpace) didKeep=\(canKeep) mesh=\(hasMesh) class=\(hasClass) depth=\(hasDepth) face=\(hasFace) env=\(hasEnvProbe)"
        )

        return OpenResult(
            purpose: purpose,
            didKeepSpace: canKeep,
            resolution: res,
            fps: fps,
            colorSpace: initialColor,
            hasMesh: hasMesh,
            hasClassification: hasClass,
            hasDepth: hasDepth,
            hasFaceTracking: hasFace,
            hasEnvProbe: hasEnvProbe,
            fallbackNote: fallbackNote
        )
    }

    // MARK: - Film Recording (`.film`)

    func startFilm(
        bundleURL: URL,
        takeDir: URL,
        audioDir: URL?,
        pressedHost: Double,
        backRotation: Int,
        rotationSource: String,
        journal: TakeJournal? = nil,
        isInternalStorage: Bool = true
    ) async throws {
        // Wait briefly for the first ARFrame, then up to 1.5 s for `isLive` (`seenFrames >= 3`
        // post-color-switch) before locking in `MovieWriter`'s format description and color space.
        let firstFrameDeadline = ClockSync.hostTimeNow() + 2.0
        var liveDeadline: Double?
        while true {
            try Task.checkCancellation()
            let now = ClockSync.hostTimeNow()
            let status: (hasFD: Bool, isLive: Bool, hasPendingCS: Bool, wrongPurpose: Bool) = await withCheckedContinuation { cont in
                queue.async {
                    let live = self.stateLock.withLockUnchecked { $0.isLive } && self.seenFrames >= 1
                    cont.resume(returning: (self.formatDesc != nil, live, self.pendingColorSpace != nil, self.currentPurpose != .film))
                }
            }
            if status.wrongPurpose || (status.hasFD && status.isLive && !status.hasPendingCS) { break }
            if status.hasFD {
                let dl = liveDeadline ?? (now + (status.hasPendingCS ? 0.3 : 0.2))
                liveDeadline = dl
                if now >= dl { break }
            } else if now >= firstFrameDeadline {
                break
            }
            try await Task.sleep(nanoseconds: 40_000_000)
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard currentPurpose == .film else {
                    cont.resume(throwing: AREngineError.wrongPurpose(expected: .film, actual: currentPurpose))
                    return
                }
                guard filmRun == nil, scanRun == nil else {
                    cont.resume(throwing: AREngineError.alreadyRecording)
                    return
                }
                guard let fd = formatDesc else {
                    cont.resume(throwing: AREngineError.notReady("Waiting for first ARKit camera frame."))
                    return
                }

                let dims = CMVideoFormatDescriptionGetDimensions(fd)
                let w = Int(dims.width)
                let h = Int(dims.height)
                let fps = configuredFPS > 0 ? configuredFPS : currentSetup.back.fps
                let desc = latestColorDesc
                let frag = currentSetup.files.fragmentSeconds > 0 ? min(currentSetup.files.fragmentSeconds, 2.0) : 2.0
                let movieURL = takeDir.appending(path: "back.mov")

                let mwConfig = MovieWriterConfig(
                    url: movieURL,
                    width: w,
                    height: h,
                    fps: fps,
                    codec: currentSetup.back.codec,
                    megabits: currentSetup.back.rate,
                    colorSpace: desc.space,
                    bitDepth: desc.bitDepth,
                    chromaSubsampling: desc.chromaSubsampling,
                    rotationDeg: backRotation,
                    audioTrackChannels: providesAudio ? [1] : [],
                    audioSampleRate: 48_000,
                    fragmentSeconds: frag,
                    isInternalStorage: isInternalStorage,
                    usePixelBufferAdaptor: false,
                    sourcePixelFormat: CMFormatDescriptionGetMediaSubType(fd)
                )
                guard let writer = MovieWriter.make(config: mwConfig, sourceFormatHint: fd) else {
                    cont.resume(throwing: AREngineError.writerFailed("Could not create take/back.mov writer."))
                    return
                }

                let lens = primaryLens ?? primaryCamera
                primaryLens = lens

                let lensRole = lens.map { GearDiscovery.canonicalLensName(for: $0.deviceType) } ?? "wide"
                let readout = LensCalibrationEngine.readoutProfile(role: lensRole, width: w, fps: fps)
                let camDict = lens.map { ExposureController.describe(device: $0) } ?? [:]
                let tcStart = clockSync.formattedTimecode(atHost: pressedHost, fps: fps)
                let (kept, note) = stateLock.withLockUnchecked { ($0.didKeepSpace, $0.fallbackNote) }
                let dropCB = self.onDrop

                do {
                    let run = try FilmRun(
                        bundleURL: bundleURL,
                        takeDir: takeDir,
                        audioDir: audioDir,
                        movie: writer,
                        width: w,
                        height: h,
                        fps: fps,
                        rotationDeg: backRotation,
                        rotationSource: rotationSource,
                        pressedHost: pressedHost,
                        setup: currentSetup,
                        hasDepth: session.configuration?.frameSemantics.contains(.sceneDepth) == true,
                        cameraBaseDict: camDict,
                        readout: readout,
                        colorDesc: desc,
                        timecodeStart: tcStart,
                        startShift: latestAROffsetS,
                        didKeepSpace: kept,
                        fallbackNote: note,
                        journal: journal,
                        onDrop: { ev in
                            journal?.record(.drop, tHost: ev.tHost, fields: [
                                "stream": ev.stream,
                                "kind": ev.kind.rawValue,
                                "reason": ev.reason,
                                "gap": ev.gapFrames,
                            ])
                            dropCB?(ev)
                        }
                    )
                    // Configure exposure lock/follow only after FilmRun succeeds so a throw never leaves the lens frozen.
                    exposure.slow = true
                    exposure.clearShiftBaseline()
                    if currentSetup.light.way == .held {
                        exposure.hold()
                        if let lens { exposure.freeze(lens) }
                    }
                    run.providesAudio = providesAudio
                    run.hasAudio = providesAudio && writer.activeAudioTrackCount > 0
                    if run.hasAudio {
                        run.drops.register(stream: "audio_back", nominalFPS: 0, isCFR: false)
                    }
                    run.sparseDepth = run.depth != nil && thermalLevel >= 2
                    if run.sparseDepth { run.shedStreams.insert("room_depth") }
                    if let lens {
                        run.aeLockedAtStart = lens.exposureMode == .locked || (lens.exposureMode == .custom && !exposure.isFollowing)
                        run.awbLockedAtStart = lens.whiteBalanceMode == .locked
                        run.afLockedAtStart = lens.focusMode == .locked
                        run.apertureLockedAtStart = currentSetup.light.aperture > 0
                        run.focalLength35mm = Double(lens.nominalFocalLengthIn35mmFilm)
                        if lens.minimumFocusDistance > 0 {
                            run.minFocusDistanceM = Double(lens.minimumFocusDistance) / 1000.0
                        }
                    }
                    audioMeter.resetAccumulators()
                    filmRun = run
                    stateLock.withLockUnchecked { s in
                        s.isRecording = true
                        s.maxDistanceM = 0
                    }
                    journal?.record(.partStart, tHost: pressedHost, fields: [
                        "part": "take",
                        "main": "phone back",
                        "path": "live",
                        "codec": writer.actualCodecName,
                    ])
                    AppLogger.info("arscan", "film started \(w)x\(h)@\(Int(fps)) \(desc.space.rawValue) \(writer.actualCodecName) rot=\(backRotation)")
                    cont.resume()
                } catch {
                    writer.cancelWriting()
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func stopFilm() async -> FilmResult? {
        let extracted: (
            run: FilmRun,
            mesh: MeshData,
            meshParts: Int,
            endShift: Double,
            kept: Bool,
            summaries: [AudioMeterEngine.ChannelSummary],
            peakLinear: Float,
            clippedSamples: Int
        )? = await withCheckedContinuation { cont in
            queue.async { [self] in
                guard let run = filmRun else {
                    cont.resume(returning: nil)
                    return
                }
                filmRun = nil
                if filmSurveyActive && !spaceWasResetOrPaused { run.surveyAtStop = latestSurvey }
                // Snapshot audio meter right at detach so post-stop audio during finalize/OBJ export cannot skew it.
                let summaries = audioMeter.summaries()
                let peakLinear = audioMeter.overallPeakLinear
                let clippedSamples = audioMeter.totalClippedSamples
                exposure.slow = false
                exposure.clearShiftBaseline()
                if currentSetup.light.way == .held {
                    exposure.stopFollow()
                    if let d = primaryLens { exposure.release(d) }
                }
                applyFilmLightOnQueue()

                let frameAnchors = session.currentFrame?.anchors ?? []
                run.sceneExtras.capturePlanes(from: frameAnchors)
                let anchors = frameAnchors.compactMap { $0 as? ARMeshAnchor }
                let mesh = Self.extractMesh(from: anchors)
                let kept = run.didKeepSpace && !spaceWasResetOrPaused
                stateLock.withLockUnchecked { $0.isRecording = false }
                cont.resume(returning: (run, mesh, anchors.count, latestAROffsetS, kept, summaries, peakLinear, clippedSamples))
            }
        }
        guard let (run, mesh, meshParts, endShift, kept, summaries, peakLinear, clippedSamples) = extracted else { return nil }

        // Drain queued depth I/O BEFORE stopping DropTracker and closing depth files.
        await drainDepthIOQueue()
        run.drops.stop()

        // Close movie, CSVs, depth files, drop tracker, and optional WAV stem.
        let movieOK = await run.movie.finish()
        if !movieOK {
            AppLogger.error("arscan", "take/back.mov finish failed: \(run.movie.lastError?.localizedDescription ?? "unknown")")
        }
        await run.path.close()
        await run.frames.close()
        await run.framesV2.close()
        await run.depth?.close()
        await run.confidence?.close()
        if let ride = run.rideLog { await ride.close() }
        await run.drops.close()
        if let wav = run.wavWriter { await wav.close() }

        var finalizeFailed = run.movieFailedReported
        var writeErrors: [String] = []
        func appendWriteError(_ label: String, _ message: String) {
            finalizeFailed = true
            let entry = "\(label): \(message)"
            if !writeErrors.contains(entry) { writeErrors.append(entry) }
        }
        if let termErr = run.terminalMovieError { appendWriteError("back.mov", termErr) }
        if !movieOK {
            let reason = run.movie.lastError?.localizedDescription
                ?? (run.movie.writtenFrames == 0 ? "0 frames written" : "finish failed")
            appendWriteError("back.mov", reason)
        } else if let err = run.movie.lastError {
            appendWriteError("back.mov", err.localizedDescription)
        }
        if let err = run.path.lastError { appendWriteError("path.csv", err.localizedDescription) }
        if let err = run.frames.lastError { appendWriteError("frames.csv", err.localizedDescription) }
        if let err = run.framesV2.lastError { appendWriteError("frames_v2.csv", err.localizedDescription) }
        if let err = run.depth?.lastError { appendWriteError("room_depth", err.localizedDescription) }
        if let err = run.confidence?.lastError { appendWriteError("room_depth_confidence", err.localizedDescription) }
        if let err = run.rideLog?.lastError { appendWriteError("ride.csv", err.localizedDescription) }
        if let err = run.wavWriter?.lastError { appendWriteError("back.wav", err.localizedDescription) }
        if let wavErr = run.wavInitError { appendWriteError("back.wav", wavErr) }
        writeErrors.append(contentsOf: await run.sceneExtras.write(to: run.takeDir))
        if !writeErrors.isEmpty {
            AppLogger.error("arscan", "film write errors: \(writeErrors.joined(separator: "; "))")
        }

        // Write `take/room.obj` atomically (with guaranteed trailing `\n` via `OBJExporter`).
        var hasRoomOBJ = false
        if !mesh.vertices.isEmpty {
            let objURL = run.takeDir.appending(path: "room.obj")
            let partURL = run.takeDir.appending(path: "room.obj.part")
            hasRoomOBJ = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try OBJExporter.write(mesh, to: partURL, includeNormals: false, includeColors: false, includeGroups: false)
                    Self.ensureTrailingNewline(at: partURL)
                    try? FileManager.default.removeItem(at: objURL)
                    try FileManager.default.moveItem(at: partURL, to: objURL)
                    return true
                } catch {
                    try? FileManager.default.removeItem(at: partURL)
                    AppLogger.error("arscan", "take/room.obj write failed: \(error.localizedDescription)")
                    return false
                }
            }.value
        }

        // Audio summary (snapshotted at detach) & optional `audio/info.json`.
        let backSummary = summaries.first { $0.id == "back" } ?? summaries.first
        let soundLevelsDB: [String: Double]
        if let s = backSummary, s.frames > 0 {
            soundLevelsDB = ["room": (SafeJSON.finite(Double(s.rmsDBFS), fallback: -96) * 10.0).rounded() / 10.0]
        } else {
            soundLevelsDB = [:]
        }
        let wavURL: URL? = run.wavWriter.flatMap {
            $0.framesWritten > 0 && FileManager.default.fileExists(atPath: $0.url.path) ? $0.url : nil
        }
        if let audioDir = run.audioDir, run.hasAudio || wavURL != nil {
            writeFilmAudioInfo(
                audioDir: audioDir,
                wavWriter: run.wavWriter,
                wavURL: wavURL,
                summary: backSummary,
                sampleRate: run.wavSampleRate
            )
        }

        let allStats = run.drops.allStats()
        let backStats = run.drops.stats(for: "back")
        let dropsByStream = run.drops.dropsByStream()
        let mainDropped = max(0, (backStats?.droppedFrames ?? 0) - (backStats?.thermalShed ?? 0))
        let totalDroppedAll = run.drops.totalDrops(excludingThermalShed: false)
        let totalDropped = run.drops.totalDrops(excludingThermalShed: true)
        let totalThermalShed = allStats.reduce(0) { $0 + $1.thermalShed }
        let totalBoundaryIgnored = allStats.reduce(0) { $0 + $1.boundaryIgnored }
        let verdict = run.judge.verdict()
        let pathGood = Double(run.trackedCount) / Double(max(1, run.count))
        let desc = run.colorDesc
        let shedList = run.shedStreams.sorted()

        var about = run.cameraBaseDict
        about["width"] = run.width
        about["height"] = run.height
        about["fps"] = SafeJSON.finite(run.fps)
        about["rotation"] = run.rotationDeg
        about["rotation_in_file"] = run.movie.rotationInFile
        about["color"] = desc.legacyColorName
        about["log"] = desc.isLog // true for both Apple Log and Apple Log 2 per V2_SPEC §2.7
        about["bits"] = desc.bitDepth
        about["bit_depth"] = desc.bitDepth
        about["codec"] = run.movie.actualCodecName
        about["color_space"] = desc.space.rawValue
        about["transfer"] = desc.space == .hlgBT2020
            ? "arib-std-b67"
            : (desc.logTransferTag.isEmpty ? desc.transferTag : desc.logTransferTag)
        about["primaries"] = desc.primariesTag
        about["ycbcr_matrix"] = desc.ycbcrMatrixTag
        about["range"] = desc.range.rawValue
        about["pixel_format"] = desc.pixelFormatFourCC
        about["chroma_subsampling"] = desc.chromaSubsampling
        about["active_stabilization"] = 0
        about["ois_note"] = "Managed by ARKit world tracking"
        about["focal_length_35mm"] = SafeJSON.finite(run.focalLength35mm)
        if let mfd = run.minFocusDistanceM { about["min_focus_distance_m"] = SafeJSON.finite(mfd) }
        if let rs = run.readout.seconds { about["readout_s"] = SafeJSON.finite(rs) }
        about["readout_axis"] = run.readout.axis
        about["readout_sign"] = run.readout.sign
        about["readout_source"] = run.readout.source
        about["low_light_nr"] = false
        about["aperture_locked"] = run.apertureLockedAtStart
        about["ae_locked"] = run.aeLockedAtStart
        about["awb_locked"] = run.awbLockedAtStart
        about["af_locked"] = run.afLockedAtStart
        if let t0 = run.firstTHost { about["first_pts_host"] = SafeJSON.finite(t0) }
        if let t1 = run.lastTHost { about["last_pts_host"] = SafeJSON.finite(t1) }
        about["written_frames"] = run.movie.writtenFrames
        about["expected_slots"] = backStats?.expectedSlots ?? run.movie.writtenFrames
        about["dropped_frames"] = mainDropped
        about["thermal_shed_frames"] = backStats?.thermalShed ?? 0
        if !movieOK {
            about["finalize_ok"] = false
        }

        let statsDicts = allStats.compactMap { SafeJSON.dictionary(from: $0) }
        let shiftDicts = run.exposureShifts.compactMap { SafeJSON.dictionary(from: $0) }
        let dropSummary: [String: Any] = [
            "total": totalDroppedAll,
            "excluding_thermal_shed": totalDropped,
            "non_thermal": totalDropped,
            "thermal_shed": totalThermalShed,
            "boundary_ignored": totalBoundaryIgnored,
            "main": mainDropped,
            "main_dropped": mainDropped,
            "events": run.drops.allEvents().count,
        ]

        let info: [String: Any] = [
            "kind": "take",
            "main": "phone back",
            "seconds": SafeJSON.finite(run.movie.durationSeconds),
            "dropped": totalDropped,
            "main_dropped": mainDropped,
            "back_frames": run.movie.writtenFrames,
            "chirps": [Double](),
            "camera_clock_shift": [0.0, 0.0],
            "raw_camera_clock_shift": [SafeJSON.finite(run.startShift), SafeJSON.finite(endShift)],
            "clock_domain": "host_mach_absolute",
            "drops_by_stream": dropsByStream,
            "drop_summary": dropSummary,
            "stream_stats": statsDicts,
            "exposure_shifts": shiftDicts,
            "timecode_start": run.timecodeStart,
            "cameras": ["back": about],
            "rotation_from": run.rotationSource,
            "exposure_follows": run.follows,
            "fps": SafeJSON.finite(run.fps),
            "path": "live",
            "path_good": SafeJSON.finite(pathGood),
            "mesh_parts": meshParts,
            "room_depth_frames": run.depth?.count ?? 0,
            "room_depth_type": "f32",
            "cooled": shedList,
            "microphones": run.providesAudio ? "one" : "none",
            "microphones_from": "tracking",
            "microphone": AudioToolsEngine.listeningDescription(),
            "sound_in": "take/back.mov",
            "sound_role": "room",
            "sound_label": "back",
            "sound_level_db": soundLevelsDB,
            "sound_peak": SafeJSON.finite(Double(peakLinear)),
            "sound_tracks": run.movie.activeAudioTrackCount,
            "verdict": JudgeEngine.dictionary(from: verdict),
        ]
        SafeJSON.write(info, to: run.takeDir.appending(path: "info.json"))

        run.journal?.record(.partEnd, fields: [
            "part": "take",
            "frames": run.movie.writtenFrames,
            "dropped": totalDropped,
            "seconds": SafeJSON.finite(run.movie.durationSeconds),
        ])

        AppLogger.info(
            "arscan",
            "film saved: \(run.movie.writtenFrames) frames, dropped=\(mainDropped), \(desc.space.rawValue), pathGood=\(Int(pathGood * 100))%, mesh=\(meshParts), verdict=\(verdict.grade.rawValue)"
        )

        return FilmResult(
            takeDir: run.takeDir,
            movieURL: run.movie.url,
            info: info,
            durationSeconds: run.movie.durationSeconds,
            writtenFrames: run.movie.writtenFrames,
            droppedFrames: totalDropped,
            streamStats: allStats,
            dropsByStream: dropsByStream,
            exposureShifts: run.exposureShifts,
            verdict: verdict,
            colorSpace: desc.space,
            actualCodecName: run.movie.actualCodecName,
            pathGoodFraction: pathGood,
            meshParts: meshParts,
            hasRoomOBJ: hasRoomOBJ,
            audioPeakLinear: peakLinear,
            audioClippedSamples: clippedSamples,
            audioWAVURL: wavURL,
            didKeepSpace: kept,
            thermalShedStreams: shedList,
            maxDistanceFromStartM: run.maxDistM,
            fallbackNote: run.fallbackNote,
            surveyAtStop: run.surveyAtStop,
            finalizeFailed: finalizeFailed,
            writeErrors: writeErrors
        )
    }

    func logRideFrame(tHost: Double, travelM: Double, speedMps: Double, doors: Double, level: Double, headroom: Double) {
        queue.async { [self] in
            guard let run = filmRun else { return }
            if run.rideLog == nil {
                run.rideLog = try? AsyncTableWriter(url: run.takeDir.appending(path: "ride.csv"), header: WitnessCSV.ride)
            }
            let row = [
                WitnessCSV.fmt(tHost, decimals: 6),
                WitnessCSV.fmt(travelM, decimals: 4),
                WitnessCSV.fmt(speedMps, decimals: 4),
                WitnessCSV.fmt(doors, decimals: 4),
                WitnessCSV.fmt(level, decimals: 4),
                WitnessCSV.fmt(headroom, decimals: 4),
            ]
            run.rideLog?.appendRow(row)
        }
    }

    private func writeFilmAudioInfo(
        audioDir: URL,
        wavWriter: StreamingWAVWriter?,
        wavURL: URL?,
        summary: AudioMeterEngine.ChannelSummary?,
        sampleRate: Double
    ) {
        let route = AudioToolsEngine.currentRouteInfo(supportsFOA: false, supportsStereo: false)
        let infoURL = audioDir.appending(path: "info.json")
        var channelDict: [String: Any] = [
            "id": "back",
            "role": "back",
            "label": "room",
            "file": wavURL?.lastPathComponent ?? "../take/back.mov",
            "peak_dbfs": SafeJSON.finite(Double(summary?.peakDBFS ?? -96), fallback: -96),
            "rms_dbfs": SafeJSON.finite(Double(summary?.rmsDBFS ?? -96), fallback: -96),
            "lufs_i": SafeJSON.finite(Double(summary?.lufsI ?? -96), fallback: -96),
            "lufs_m_max": SafeJSON.finite(Double(summary?.lufsMMax ?? -96), fallback: -96),
            "clipped_samples": summary?.clippedSamples ?? 0,
            "frames": wavWriter?.framesWritten ?? Int64(summary?.frames ?? 0),
        ]
        if let st = wavWriter?.startTHost {
            channelDict["start_t_host"] = SafeJSON.finite(st)
        }
        let payload: [String: Any] = [
            "schema": 1,
            "strategy": "tracking_back",
            "hardware_route": route.inputName,
            "port_type": route.portType,
            "sample_rate": SafeJSON.finite(sampleRate > 0 ? sampleRate : 48_000),
            "bit_depth": 24,
            "active_mic_mode": route.activeMicMode,
            "distinctness": AudioDistinctness.single.rawValue,
            "correlation": 0.0,
            "front_back_diff_db": 0.0,
            "foa_flip_x": false,
            "input_gain": SafeJSON.finite(Double(route.inputGain)),
            "input_gain_settable": route.isInputGainSettable,
            "input_latency_s": SafeJSON.finite(route.inputLatencyMs / 1000.0),
            "output_latency_s": SafeJSON.finite(route.outputLatencyMs / 1000.0),
            "mov_track": "take/back.mov#0:a:0",
            "mov_track_label": "room",
            "channels": [channelDict],
            "sync_events": [[String: Any]](),
        ]
        SafeJSON.write(payload, to: infoURL)
    }

    // MARK: - Room Scan Recording (`.scan`)

    func startScan(
        scanDir: URL,
        hdriDir: URL? = nil,
        playChirps: Bool = false,
        backRotation: Int = 90,
        journal: TakeJournal? = nil,
        isInternalStorage: Bool = true
    ) async throws {
        let resolvedHDRIDir = hdriDir ?? scanDir.deletingLastPathComponent().appending(path: "hdri", directoryHint: .isDirectory)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard currentPurpose == .scan else {
                    cont.resume(throwing: AREngineError.wrongPurpose(expected: .scan, actual: currentPurpose))
                    return
                }
                guard scanRun == nil, filmRun == nil else {
                    cont.resume(throwing: AREngineError.alreadyRecording)
                    return
                }
                let kept = stateLock.withLockUnchecked { $0.didKeepSpace }
                let dropCB = self.onDrop
                do {
                    let run = try ScanRun(
                        scanDir: scanDir,
                        hdriDir: resolvedHDRIDir,
                        setup: currentSetup,
                        fps: configuredFPS > 0 ? configuredFPS : 60,
                        playChirps: playChirps,
                        backRotation: backRotation,
                        isInternalStorage: isInternalStorage,
                        classificationEnabled: configuredClassification,
                        didKeepSpace: kept,
                        journal: journal,
                        onDrop: { ev in
                            journal?.record(.drop, tHost: ev.tHost, fields: [
                                "stream": ev.stream,
                                "kind": ev.kind.rawValue,
                                "reason": ev.reason,
                                "gap": ev.gapFrames,
                            ])
                            dropCB?(ev)
                        }
                    )
                    cancelDipWorkItemsOnQueue()
                    holdScanExposureOnQueue()
                    scanRun = run
                    stateLock.withLockUnchecked { s in
                        s.isRecording = true
                        s.latestScanProgress = ScanProgress(
                            trackingLabel: s.isFirm ? "Scanning" : "Starting",
                            statusNote: "Turn slowly around the room"
                        )
                    }
                    if playChirps {
                        let vol = run.chirpVolume
                        let item = DispatchWorkItem { [weak self, weak run] in
                            guard let self, let run, self.scanRun === run, !run.stopping else { return }
                            let played = self.syncTone.playChirp(volume: vol)
                            run.chirps.append(played.tHostScheduled)
                        }
                        chirpWorkItem = item
                        queue.asyncAfter(deadline: .now() + 0.6, execute: item)
                    }
                    journal?.record(.partStart, fields: ["part": "scan", "did_keep_space": kept])
                    AppLogger.info("arscan", "scan started -> \(scanDir.path) (lamps=\(currentSetup.scan.lamps), kf=\(run.saveKeyframes), vcol=\(run.wantVertexColor))")
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        onScanProgress?(latestScanProgress)
    }

    func stopScan(playTailChirp: Bool = true, pauseBeforeExport: Bool = false) async -> ScanResult? {
        let task: Task<ScanResult?, Never>? = await withCheckedContinuation { cont in
            queue.async { [self] in
                if let existing = inFlightStopScan {
                    cont.resume(returning: existing.task)
                    return
                }
                guard scanRun != nil else {
                    cont.resume(returning: nil)
                    return
                }
                nextStopScanID &+= 1
                let stopID = nextStopScanID
                let created = Task<ScanResult?, Never>(priority: .userInitiated) { [self] in
                    let result = await self.performStopScan(
                        playTailChirp: playTailChirp,
                        pauseBeforeExport: pauseBeforeExport
                    )
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        self.queue.async { [self] in
                            if self.inFlightStopScan?.id == stopID {
                                self.inFlightStopScan = nil
                            }
                            done.resume()
                        }
                    }
                    return result
                }
                inFlightStopScan = (stopID, created)
                cont.resume(returning: created)
            }
        }
        return await task?.value
    }

    private func performStopScan(playTailChirp: Bool = true, pauseBeforeExport: Bool = false) async -> ScanResult? {
        // Optional tail sync chirp before closing the scan run. Cancel any pending head chirp first
        // and guard with `run.stopping` so concurrent callers cannot emit duplicate tail chirps.
        let shouldWaitTail: Bool = await withCheckedContinuation { cont in
            queue.async { [self] in
                chirpWorkItem?.cancel()
                chirpWorkItem = nil
                guard let run = scanRun, !run.stopping else {
                    cont.resume(returning: false)
                    return
                }
                run.stopping = true
                guard playTailChirp, run.playChirps else {
                    cont.resume(returning: false)
                    return
                }
                let played = syncTone.playChirp(volume: run.chirpVolume)
                run.chirps.append(played.tHostScheduled)
                cont.resume(returning: true)
            }
        }
        if shouldWaitTail {
            try? await Task.sleep(nanoseconds: 550_000_000)
        }

        let extracted: (run: ScanRun, mesh: MeshData, meshParts: Int, probe: (texture: MTLTexture, transform: simd_float4x4)?,
                        kept: Bool, session: ARSession, wasStarting: Bool)? =
            await withCheckedContinuation { cont in
                queue.async { [self] in
                    guard let run = scanRun else {
                        cont.resume(returning: nil)
                        return
                    }
                    scanRun = nil
                    cancelDipWorkItemsOnQueue()
                    chirpWorkItem?.cancel()
                    chirpWorkItem = nil
                    scanBaseExposure = nil
                    if let d = primaryCamera {
                        exposure.release(d)
                    }

                    let frame = session.currentFrame
                    let frameAnchors = frame?.anchors ?? []
                    run.sceneExtras.capturePlanes(from: frameAnchors)
                    let meshAnchors = frameAnchors.compactMap { $0 as? ARMeshAnchor }
                    let mesh = Self.extractMesh(from: meshAnchors)
                    let probe = run.wantEnvProbe ? Self.bestProbe(from: frame) : nil
                    let kept = run.didKeepSpace && !spaceWasResetOrPaused
                    let detached = pauseBeforeExport ? detachSessionOnQueue() : nil
                    stateLock.withLockUnchecked { $0.isRecording = false }
                    cont.resume(returning: (run, mesh, meshAnchors.count, probe, kept, detached?.sessionToPause ?? session, detached?.wasStarting ?? false))
                }
            }
        guard let (run, rawMesh, meshParts, probe, kept, scanSession, wasStarting) = extracted else { return nil }

        // Kick off probe export (before any background transition skips .private cubemap blits) and
        // ARWorldMap capture concurrently while the session runs, without blocking room.mov finalization.
        let hdriDir = run.hdriDir
        let probeTask: Task<(exr: URL?, hdr: URL?, preview: UIImage?), Never>? = probe.map { p in
            Task(priority: .userInitiated) {
                await Self.writeProbeTexture(p.texture, anchorTransform: p.transform, into: hdriDir)
            }
        }
        let worldMapURL = run.scanDir.appending(path: "world.arexperience")
        let worldMapTask: Task<Bool, Never>? = (run.wantWorldMap && !pauseBeforeExport)
            ? Task(priority: .userInitiated) { await self.saveWorldMap(to: worldMapURL, session: scanSession) }
            : nil

        if pauseBeforeExport {
            // Release camera hardware before offline keyframe/OBJ/PLY/EXR export during close().
            await pauseSession(scanSession, wasRunning: true, wasStarting: wasStarting, shouldRecreate: false)
        }

        // Drain queued depth I/O BEFORE stopping DropTracker and closing depth files.
        await drainDepthIOQueue()
        run.drops.stop()

        // Wait for all queued keyframe JPEG/thumbnail jobs to drain.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            keyframeQueue.async { cont.resume() }
        }

        // Close movie & streaming writers.
        var finalizeFailed = run.movieCreationFailed || run.movieFailedReported
        var writeErrors: [String] = []
        func appendWriteError(_ label: String, _ message: String) {
            finalizeFailed = true
            let entry = "\(label): \(message)"
            if !writeErrors.contains(entry) { writeErrors.append(entry) }
        }
        if let termErr = run.terminalMovieError { appendWriteError("room.mov", termErr) }

        if let movie = run.movie {
            let ok = await movie.finish()
            if !ok {
                let reason = movie.lastError?.localizedDescription
                    ?? (movie.writtenFrames == 0 ? "0 frames written" : "finish failed")
                AppLogger.error("arscan", "scan/room.mov finish failed: \(reason)")
                appendWriteError("room.mov", reason)
            } else if let err = movie.lastError {
                appendWriteError("room.mov", err.localizedDescription)
            }
        } else {
            appendWriteError("room.mov", run.movieCreationFailed ? "could not create scan/room.mov writer" : "0 frames written")
        }
        await run.path.close()
        await run.lighting.close()
        await run.depth.close()
        await run.confidence.close()
        if let ft = run.faceTable { await ft.close() }
        if let fv = run.faceVertices { await fv.close() }
        await run.drops.close()

        if let err = run.path.lastError { appendWriteError("path.csv", err.localizedDescription) }
        if let err = run.lighting.lastError { appendWriteError("lighting.csv", err.localizedDescription) }
        if let err = run.depth.lastError { appendWriteError("room_depth", err.localizedDescription) }
        if let err = run.confidence.lastError { appendWriteError("room_depth_confidence", err.localizedDescription) }
        if let err = run.faceTable?.lastError { appendWriteError("face.csv", err.localizedDescription) }
        if let err = run.faceVertices?.lastError { appendWriteError("face_vertices.f32", err.localizedDescription) }
        writeErrors.append(contentsOf: await run.sceneExtras.write(to: run.scanDir))
        if !writeErrors.isEmpty {
            AppLogger.error("arscan", "scan write errors: \(writeErrors.joined(separator: "; "))")
        }

        let (kfMeta, colorKFs) = run.kfLock.withLock {
            (
                run.keyframeMeta.sorted { (($0["index"] as? Int) ?? 0) < (($1["index"] as? Int) ?? 0) },
                run.colorKeyframes
            )
        }
        if run.saveKeyframes {
            let kfPayload: [String: Any] = [
                "schema": 1,
                "created_at": SafeJSON.isoString(),
                "count": kfMeta.count,
                "keyframes": kfMeta,
            ]
            SafeJSON.write(kfPayload, to: run.keyframesDir.appending(path: "keyframes.json"))
        }

        // Project vertex colors & export `scan/room.obj` and `scan/room_colored.ply` off-main.
        let wantVCol = run.wantVertexColor
        let scanDir = run.scanDir
        let (finalMesh, hasOBJ, hasPLY) = await Task.detached(priority: .userInitiated) { () -> (MeshData, Bool, Bool) in
            var mesh = rawMesh
            guard !mesh.vertices.isEmpty else { return (mesh, false, false) }
            if wantVCol, !colorKFs.isEmpty {
                Self.projectVertexColors(mesh: &mesh, keyframes: colorKFs)
            } else if mesh.colors.isEmpty {
                mesh.colors = Array(repeating: SIMD3<UInt8>(160, 160, 160), count: mesh.vertices.count)
            }

            var wroteOBJ = false
            var wrotePLY = false
            let objURL = scanDir.appending(path: "room.obj")
            do {
                try OBJExporter.write(mesh, to: objURL, includeNormals: false, includeColors: false, includeGroups: false)
                Self.ensureTrailingNewline(at: objURL)
                wroteOBJ = true
            } catch {
                AppLogger.error("arscan", "scan/room.obj export failed: \(error.localizedDescription)")
            }

            let plyURL = scanDir.appending(path: "room_colored.ply")
            do {
                try PLYExporter.write(mesh, to: plyURL, ascii: false)
                wrotePLY = true
            } catch {
                AppLogger.error("arscan", "scan/room_colored.ply export failed: \(error.localizedDescription)")
            }
            return (mesh, wroteOBJ, wrotePLY)
        }.value

        // Await concurrent ARKit environment probe export and ARWorldMap archive.
        let probeOut: (exr: URL?, hdr: URL?, preview: UIImage?) = await probeTask?.value ?? (nil, nil, nil)
        let hasWorldMap = await worldMapTask?.value ?? false

        let allStats = run.drops.allStats()
        let dropsByStream = run.drops.dropsByStream()
        let dropped = run.drops.stats(for: "scan")?.droppedFrames ?? 0
        let duration: Double = {
            if let m = run.movie, m.durationSeconds > 0 { return m.durationSeconds }
            if let t0 = run.firstTHost, let t1 = run.lastTHost, t1 >= t0 { return t1 - t0 }
            return 0
        }()
        let coverage = Double(run.sides.count + (run.lookedUp ? 1 : 0) + (run.lookedDown ? 1 : 0)) / 10.0

        var info: [String: Any] = [
            "kind": "scan",
            "started_at": SafeJSON.isoString(run.startedAt),
            "completed_at": SafeJSON.isoString(),
            "clock_domain": "host_mach_absolute",
            "seconds": SafeJSON.finite(duration),
            "fps": SafeJSON.finite(run.fps),
            "width": run.movieWidth,
            "height": run.movieHeight,
            "dropped": dropped,
            "drops_by_stream": dropsByStream,
            "stream_stats": allStats.compactMap { SafeJSON.dictionary(from: $0) },
            "chirps": run.chirps.map { SafeJSON.finite($0) },
            "frames": run.frames,
            "faces": run.faces,
            "mesh_parts": meshParts,
            "vertices": finalMesh.vertices.count,
            "triangles": finalMesh.triangleCount,
            "room_depth_frames": run.depth.count,
            "room_depth_type": "f32",
            "keyframes": kfMeta.count,
            "lamps": run.lamps.map { [Double($0.x), Double($0.y), Double($0.z)] },
            "lamp_exposures": [1.0, 1.0 / Self.lampSteps[0], 1.0 / Self.lampSteps[1]],
            "sides": run.sides.count,
            "looked_up": run.lookedUp,
            "looked_down": run.lookedDown,
            "coverage_fraction": SafeJSON.finite(coverage),
            "classification_enabled": run.classificationEnabled,
            "has_room_obj": hasOBJ,
            "has_colored_ply": hasPLY,
            "has_world_map": hasWorldMap,
            "has_env_probe": probeOut.exr != nil || probeOut.hdr != nil,
            "did_keep_space": kept,
        ]
        if let t0 = run.firstTHost { info["first_t_host"] = SafeJSON.finite(t0) }
        if let t1 = run.lastTHost { info["last_t_host"] = SafeJSON.finite(t1) }
        SafeJSON.write(info, to: run.scanDir.appending(path: "info.json"))

        run.journal?.record(.partEnd, fields: [
            "part": "scan",
            "frames": run.frames,
            "vertices": finalMesh.vertices.count,
            "keyframes": kfMeta.count,
            "lamps": run.lamps.count,
        ])

        AppLogger.info(
            "arscan",
            "scan saved: \(run.frames) frames, \(finalMesh.vertices.count) verts, \(finalMesh.triangleCount) tris, \(kfMeta.count) kf, \(run.lamps.count) lamps, probe=\(probeOut.exr != nil)"
        )

        return ScanResult(
            scanDir: run.scanDir,
            info: info,
            durationSeconds: duration,
            frameCount: run.frames,
            droppedFrames: dropped,
            streamStats: allStats,
            dropsByStream: dropsByStream,
            faceFrameCount: run.faces,
            depthFrameCount: run.depth.count,
            keyframeCount: kfMeta.count,
            lampBracketCount: run.lamps.count,
            vertexCount: finalMesh.vertices.count,
            triangleCount: finalMesh.triangleCount,
            meshParts: meshParts,
            coverageFraction: coverage,
            hasRoomOBJ: hasOBJ,
            hasColoredPLY: hasPLY,
            hasWorldMap: hasWorldMap,
            probeEXRURL: probeOut.exr,
            probeHDRURL: probeOut.hdr,
            probePreview: probeOut.preview,
            didKeepSpace: kept,
            finalizeFailed: finalizeFailed,
            writeErrors: writeErrors
        )
    }

    // MARK: - Environment Probe Capture

    /// Extracts the best `AREnvironmentProbeAnchor.environmentTexture` from the active `ARSession`,
    /// converts it via `HDRIStitcher.cubemapToEquirectangular`, and writes `probe.exr` + `probe.hdr`.
    func captureEnvironmentProbe(into hdriDir: URL) async -> (exr: URL?, hdr: URL?, preview: UIImage?) {
        typealias ProbeHit = (texture: MTLTexture, transform: simd_float4x4)
        let initial: (probe: ProbeHit?, shouldPoll: Bool) = await withCheckedContinuation { cont in
            queue.async { [self] in
                guard sessionRunningUnpaused else {
                    cont.resume(returning: (nil, false))
                    return
                }
                let frame = session.currentFrame
                if let hit = Self.bestProbe(from: frame) {
                    cont.resume(returning: (hit, false))
                    return
                }
                guard configuredEnvProbe else {
                    cont.resume(returning: (nil, false))
                    return
                }
                // Seed a single world-aligned (Y-up, translation-only) global probe anchor at the camera position.
                if let frame,
                   !frame.anchors.contains(where: { ($0 as? AREnvironmentProbeAnchor)?.name == "witness_probe" }) {
                    var worldAligned = matrix_identity_float4x4
                    worldAligned.columns.3 = frame.camera.transform.columns.3
                    let anchor = AREnvironmentProbeAnchor(
                        name: "witness_probe",
                        transform: worldAligned,
                        extent: SIMD3<Float>(repeating: .infinity)
                    )
                    session.add(anchor: anchor)
                }
                cont.resume(returning: (nil, true))
            }
        }

        var probe = initial.probe
        var shouldPoll = initial.shouldPoll
        if probe == nil && shouldPoll {
            // On cold start, ARKit's first frame arrives at ~0.9–1.4 s; poll cleanly and seed
            // `witness_probe` as soon as `session.currentFrame` becomes non-nil.
            let deadline = ClockSync.hostTimeNow() + 2.8
            while probe == nil && shouldPoll && !Task.isCancelled && ClockSync.hostTimeNow() < deadline {
                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                let step: (probe: ProbeHit?, shouldPoll: Bool) = await withCheckedContinuation { cont in
                    queue.async { [self] in
                        guard sessionRunningUnpaused, configuredEnvProbe else {
                            cont.resume(returning: (nil, false))
                            return
                        }
                        let frame = session.currentFrame
                        if let hit = Self.bestProbe(from: frame) {
                            cont.resume(returning: (hit, false))
                            return
                        }
                        if let frame,
                           !frame.anchors.contains(where: { ($0 as? AREnvironmentProbeAnchor)?.name == "witness_probe" }) {
                            var worldAligned = matrix_identity_float4x4
                            worldAligned.columns.3 = frame.camera.transform.columns.3
                            let anchor = AREnvironmentProbeAnchor(
                                name: "witness_probe",
                                transform: worldAligned,
                                extent: SIMD3<Float>(repeating: .infinity)
                            )
                            session.add(anchor: anchor)
                        }
                        cont.resume(returning: (nil, true))
                    }
                }
                probe = step.probe
                shouldPoll = step.shouldPoll
            }
        }

        guard let probe else {
            AppLogger.warn("arscan", "no AREnvironmentProbeAnchor texture available")
            return (nil, nil, nil)
        }
        return await Self.writeProbeTexture(probe.texture, anchorTransform: probe.transform, into: hdriDir)
    }

    private static func bestProbe(from frame: ARFrame?) -> (texture: MTLTexture, transform: simd_float4x4)? {
        guard let frame else { return nil }
        let camCol = frame.camera.transform.columns.3
        let camPos = SIMD3<Float>(camCol.x, camCol.y, camCol.z)
        let probes = frame.anchors.compactMap { $0 as? AREnvironmentProbeAnchor }.filter {
            $0.environmentTexture?.textureType == .typeCube
        }
        guard !probes.isEmpty else { return nil }
        let best = probes.max { a, b in
            let wa = a.environmentTexture?.width ?? 0
            let wb = b.environmentTexture?.width ?? 0
            if wa != wb { return wa < wb }
            let pa = SIMD3<Float>(a.transform.columns.3.x, a.transform.columns.3.y, a.transform.columns.3.z)
            let pb = SIMD3<Float>(b.transform.columns.3.x, b.transform.columns.3.y, b.transform.columns.3.z)
            return simd_distance_squared(pa, camPos) > simd_distance_squared(pb, camPos)
        }
        guard let best, let tex = best.environmentTexture else { return nil }
        return (tex, best.transform)
    }

    private static func rotateEquirectangularToWorld(_ img: LinearHDRImage, anchorTransform: simd_float4x4) -> LinearHDRImage {
        let c0 = SIMD3<Float>(anchorTransform.columns.0.x, anchorTransform.columns.0.y, anchorTransform.columns.0.z)
        let c1 = SIMD3<Float>(anchorTransform.columns.1.x, anchorTransform.columns.1.y, anchorTransform.columns.1.z)
        let c2 = SIMD3<Float>(anchorTransform.columns.2.x, anchorTransform.columns.2.y, anchorTransform.columns.2.z)
        let l0 = simd_length(c0), l1 = simd_length(c1), l2 = simd_length(c2)
        guard l0 > 1e-4, l1 > 1e-4, l2 > 1e-4 else { return img }
        let r = simd_float3x3(c0 / l0, c1 / l1, c2 / l2)
        let isIdentity = simd_length_squared(r.columns.0 - SIMD3<Float>(1, 0, 0)) < 1e-5
            && simd_length_squared(r.columns.1 - SIMD3<Float>(0, 1, 0)) < 1e-5
            && simd_length_squared(r.columns.2 - SIMD3<Float>(0, 0, 1)) < 1e-5
        guard !isIdentity, img.width >= 2, img.height >= 1, img.rgb.count == img.width * img.height * 3 else {
            return img
        }
        let worldToLocal = r.transpose
        let w = img.width
        let h = img.height
        let wf = Float(w)
        let hf = Float(h)
        let invPi: Float = 1.0 / .pi
        var out = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            let lat = (0.5 - (Float(y) + 0.5) / hf) * .pi
            let cosLat = cosf(lat)
            let sinLat = sinf(lat)
            for x in 0..<w {
                let lon = ((Float(x) + 0.5) / wf * 2.0 - 1.0) * .pi
                let dWorld = SIMD3<Float>(sinf(lon) * cosLat, sinLat, -cosf(lon) * cosLat)
                let dLocal = worldToLocal * dWorld
                let sLat = asinf(min(max(dLocal.y, -1.0), 1.0))
                let sLon = atan2f(dLocal.x, -dLocal.z)
                let u = (sLon * invPi + 1.0) * 0.5 * wf - 0.5
                let v = min(max((0.5 - sLat * invPi) * hf - 0.5, 0.0), hf - 1.0)
                let x0f = floorf(u)
                let y0f = floorf(v)
                let fx = u - x0f
                let fy = v - y0f
                let x0 = ((Int(x0f) % w) + w) % w
                let x1 = (x0 + 1) % w
                let y0 = min(max(Int(y0f), 0), h - 1)
                let y1 = min(y0 + 1, h - 1)
                let i00 = (y0 * w + x0) * 3
                let i10 = (y0 * w + x1) * 3
                let i01 = (y1 * w + x0) * 3
                let i11 = (y1 * w + x1) * 3
                let w00 = (1 - fx) * (1 - fy)
                let w10 = fx * (1 - fy)
                let w01 = (1 - fx) * fy
                let w11 = fx * fy
                let dst = (y * w + x) * 3
                for c in 0..<3 {
                    out[dst + c] = img.rgb[i00 + c] * w00 + img.rgb[i10 + c] * w10
                        + img.rgb[i01 + c] * w01 + img.rgb[i11 + c] * w11
                }
            }
        }
        return LinearHDRImage(width: w, height: h, rgb: out, chromaticities: img.chromaticities)
    }

    private static func writeProbeTexture(
        _ texture: MTLTexture,
        anchorTransform: simd_float4x4 = matrix_identity_float4x4,
        into hdriDir: URL
    ) async -> (exr: URL?, hdr: URL?, preview: UIImage?) {
        if texture.storageMode == .private, AppForegroundGate.isBackgrounded {
            AppLogger.warn("arscan", "skipping private AREnvironmentProbeAnchor cubemap blit while backgrounded")
            return (nil, nil, nil)
        }
        return await Task.detached(priority: .userInitiated) { () -> (URL?, URL?, UIImage?) in
            if texture.storageMode == .private, AppForegroundGate.isBackgrounded {
                AppLogger.warn("arscan", "skipping private AREnvironmentProbeAnchor cubemap blit while backgrounded")
                return (nil, nil, nil)
            }
            // Bounded async Metal blit so backgrounding after commit can never block a cooperative thread.
            guard let rawEquirect = await HDRIStitcher.cubemapToEquirectangularAsync(texture: texture, width: 1024) else {
                return (nil, nil, nil)
            }
            let equirect = Self.rotateEquirectangularToWorld(rawEquirect, anchorTransform: anchorTransform)
            do {
                try FileManager.default.createDirectory(at: hdriDir, withIntermediateDirectories: true)
            } catch {
                AppLogger.error("arscan", "failed to create hdri dir: \(error.localizedDescription)")
                return (nil, nil, nil)
            }

            var exrURL: URL?
            var hdrURL: URL?
            let exrTarget = hdriDir.appending(path: "probe.exr")
            let hdrTarget = hdriDir.appending(path: "probe.hdr")
            do {
                try EXRExporter.write(equirect, to: exrTarget)
                exrURL = exrTarget
            } catch {
                AppLogger.error("arscan", "probe.exr write failed: \(error.localizedDescription)")
            }
            do {
                try HDRExporter.write(equirect, to: hdrTarget)
                hdrURL = hdrTarget
            } catch {
                AppLogger.error("arscan", "probe.hdr write failed: \(error.localizedDescription)")
            }

            var preview: UIImage?
            if let png = HDRIStitcher.renderPreviewPNG(equirect, maxWidth: 1024) {
                try? png.write(to: hdriDir.appending(path: "probe_preview.png"), options: .atomic)
                // Provide `env_preview.png` when no stitched 360° HDRI preview exists yet.
                let envPrev = hdriDir.appending(path: "env_preview.png")
                if !FileManager.default.fileExists(atPath: envPrev.path) {
                    try? png.write(to: envPrev, options: .atomic)
                }
                preview = UIImage(data: png)
            }

            let shURL = hdriDir.appending(path: "sh_lighting.json")
            if !FileManager.default.fileExists(atPath: shURL.path) {
                let stats = HDRIStitcher.computeSHAndStats(equirect)
                let shDict: [String: Any] = [
                    "schema": 1,
                    "source": "ar_environment_probe",
                    "created_at": SafeJSON.isoString(),
                    "order": 2,
                    "basis": "real_orthonormal_y_up",
                    "color_space": "linear_rec709",
                    "coefficients_rgb": stats.sh.map { $0.map { Double(SafeJSON.finite($0)) } },
                    "dynamic_range_ev": SafeJSON.finite(stats.drEV),
                    "dominant_light_kelvin": SafeJSON.finite(stats.cctK, fallback: 5600),
                    "dominant_light_direction": [Double(stats.dir.x), Double(stats.dir.y), Double(stats.dir.z)],
                ]
                SafeJSON.write(shDict, to: shURL)
            }

            AppLogger.info("arscan", "saved AR environment probe (\(equirect.width)x\(equirect.height))")
            return (exrURL, hdrURL, preview)
        }.value
    }

    private func saveWorldMap(to url: URL, session scanSession: ARSession) async -> Bool {
        let map: ARWorldMap? = await withCheckedContinuation { cont in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let timeoutTask = Task {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                let should = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if should {
                    AppLogger.warn("arscan", "getCurrentWorldMap timed out after 3.0s")
                    cont.resume(returning: nil)
                }
            }
            scanSession.getCurrentWorldMap { worldMap, error in
                if let error {
                    AppLogger.warn("arscan", "getCurrentWorldMap failed: \(error.localizedDescription)")
                }
                let should = resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                if should {
                    timeoutTask.cancel()
                    cont.resume(returning: worldMap)
                }
            }
        }
        guard let map else { return false }
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            do {
                let data = try NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true)
                try data.write(to: url, options: .atomic)
                AppLogger.info("arscan", "saved world.arexperience (\(data.count) bytes)")
                return true
            } catch {
                AppLogger.error("arscan", "world.arexperience archive failed: \(error.localizedDescription)")
                return false
            }
        }.value
    }

    // MARK: - Survey (`.survey`)

    private var filmSurveyLiveOnQueue: Bool {
        filmSurveyActive && currentPurpose == .film && sessionRunningUnpaused
    }

    private func invalidateFilmReticleOnQueue() {
        latestReticleHit = nil
        let snap = buildSurveySnapshotOnQueue(camera: session.currentFrame?.camera)
        stateLock.withLockUnchecked { s in
            s.latestReticleHit = nil
            s.latestSurvey = snap
        }
        onSurveySnapshot?(snap)
    }

    /// Enable after opening film. Starting and stopping its writers leaves the overlay live.
    func setFilmSurveyActive(_ active: Bool) {
        queue.async { [self] in
            guard !active || (currentPurpose == .film && sessionRunningUnpaused) else { return }
            guard filmSurveyActive != active else { return }
            filmSurveyActive = active
            hasFilmSurveyState = active || !surveyPoints.isEmpty || surveyFloorY != nil
            invalidateFilmReticleOnQueue()
        }
    }

    /// Confirm activation on the AR queue, after any previous film survey's stop and clear.
    func startFilmSurvey(clearPoints: Bool) async -> SurveySnapshot {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard currentPurpose == .film, sessionRunningUnpaused else {
                    cont.resume(returning: SurveySnapshot(useImperial: latestSurvey.useImperial))
                    return
                }
                if clearPoints {
                    // clearSurveyPoints() would enqueue the clear after this snapshot.
                    surveyPoints.removeAll()
                    surveyFloorY = nil
                    explicitSurveyFloorY = nil
                }
                if !filmSurveyActive || clearPoints {
                    filmSurveyActive = true
                    hasFilmSurveyState = true
                    invalidateFilmReticleOnQueue()
                }
                cont.resume(returning: latestSurvey)
            }
        }
    }

    func setSurveyViewportSize(_ size: CGSize?) {
        stateLock.withLockUnchecked { s in
            if let size, size.width > 1, size.height > 1 {
                s.surveyViewportSize = size
            } else {
                s.surveyViewportSize = nil
            }
        }
    }

    func setSurveyUseImperial(_ imperial: Bool) {
        let snap = stateLock.withLockUnchecked { s -> SurveySnapshot in
            s.surveyUseImperial = imperial
            s.latestSurvey.useImperial = imperial
            return s.latestSurvey
        }
        onSurveySnapshot?(snap)
    }

    @discardableResult
    func addSurveyPoint(kind: SurveyPoint.Kind, label: String? = nil) -> SurveyPoint? {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let (cachedHit, cachedCount) = stateLock.withLockUnchecked { ($0.latestReticleHit, $0.latestSurvey.points.count) }
        let preview: SurveyPoint? = cachedHit.map { hit in
            let finalLabel = trimmed.isEmpty ? "\(kind.label) \(cachedCount + 1)" : trimmed
            return SurveyPoint(
                label: finalLabel,
                kind: kind,
                position: hit.position,
                screenPoint: CGPoint(x: 0.5, y: 0.5),
                tHost: ClockSync.hostTimeNow(),
                confidence: hit.confidence
            )
        }
        queue.async { [self] in
            guard let hit = latestReticleHit, currentPurpose == .survey || (filmSurveyLiveOnQueue && preview != nil) else {
                onSurveySnapshot?(stateLock.withLockUnchecked { $0.latestSurvey })
                return
            }
            let finalLabel = trimmed.isEmpty ? "\(kind.label) \(surveyPoints.count + 1)" : trimmed
            let pt: SurveyPoint
            if let preview, preview.position == hit.position, preview.label == finalLabel {
                pt = preview
            } else {
                pt = SurveyPoint(
                    label: finalLabel,
                    kind: kind,
                    position: hit.position,
                    screenPoint: CGPoint(x: 0.5, y: 0.5),
                    tHost: ClockSync.hostTimeNow(),
                    confidence: hit.confidence
                )
            }
            surveyPoints.append(pt)
            if kind == .floor {
                surveyFloorY = hit.position.y
            }
            let s = buildSurveySnapshotOnQueue(camera: session.currentFrame?.camera)
            stateLock.withLockUnchecked { $0.latestSurvey = s }
            onSurveySnapshot?(s)
        }
        return preview
    }

    @discardableResult
    func setFloorFromReticle() -> Float? {
        let predictedY = stateLock.withLockUnchecked { s in
            s.latestReticleHit?.position.y ?? (s.purpose == .survey ? s.latestSurvey.floorY : nil)
        }
        queue.async { [self] in
            guard currentPurpose == .survey || (filmSurveyLiveOnQueue && predictedY != nil && latestReticleHit != nil) else { return }
            if let hit = latestReticleHit {
                surveyFloorY = hit.position.y
                explicitSurveyFloorY = hit.position.y
            } else if let frame = session.currentFrame {
                // Fallback to the lowest detected horizontal plane below the camera.
                let camY = frame.camera.transform.columns.3.y
                let planes = frame.anchors.compactMap { $0 as? ARPlaneAnchor }.filter {
                    $0.alignment == .horizontal && $0.transform.columns.3.y < camY
                }
                if let lowest = planes.min(by: { $0.transform.columns.3.y < $1.transform.columns.3.y }) {
                    surveyFloorY = lowest.transform.columns.3.y
                    explicitSurveyFloorY = lowest.transform.columns.3.y
                }
            }
            let s = buildSurveySnapshotOnQueue(camera: session.currentFrame?.camera)
            stateLock.withLockUnchecked { $0.latestSurvey = s }
            onSurveySnapshot?(s)
        }
        return predictedY
    }

    func removeLastSurveyPoint() {
        queue.async { [self] in
            if let removed = surveyPoints.popLast(), removed.kind == .floor {
                surveyFloorY = surveyPoints.last(where: { $0.kind == .floor })?.position.y ?? explicitSurveyFloorY
            }
            let s = buildSurveySnapshotOnQueue(camera: session.currentFrame?.camera)
            stateLock.withLockUnchecked { $0.latestSurvey = s }
            onSurveySnapshot?(s)
        }
    }

    func clearSurveyPoints() {
        queue.async { [self] in
            surveyPoints.removeAll()
            surveyFloorY = nil
            explicitSurveyFloorY = nil
            let s = buildSurveySnapshotOnQueue(camera: session.currentFrame?.camera)
            stateLock.withLockUnchecked { $0.latestSurvey = s }
            onSurveySnapshot?(s)
        }
    }

    /// Writes `survey/points.json` (including `camera_height_m` and `Codable`-compatible `points`)
    /// and `survey/points.csv` (8 cols `WitnessCSV.surveyPoints`, trailing `\n`).
    @discardableResult
    func saveSurvey(to bundleURL: URL) throws -> URL {
        let snap = stateLock.withLockUnchecked { $0.latestSurvey }
        let surveyDir = bundleURL.appending(path: "survey", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: surveyDir, withIntermediateDirectories: true)

        let cleanPoints: [SurveyPoint] = snap.points.map { p in
            var copy = p
            copy.screenPoint = nil
            copy.position = SIMD3<Float>(
                SafeJSON.finite(p.position.x),
                SafeJSON.finite(p.position.y),
                SafeJSON.finite(p.position.z)
            )
            copy.tHost = SafeJSON.finite(p.tHost)
            return copy
        }
        let encodedPoints = cleanPoints.compactMap { SafeJSON.dictionary(from: $0) }

        var payload: [String: Any] = [
            "schema": 1,
            "created_at": SafeJSON.isoString(),
            "coordinate_system": "arkit_y_up_metres",
            "point_count": cleanPoints.count,
            "total_path_m": SafeJSON.finite(snap.totalPathM),
            "points": encodedPoints,
        ]
        if let h = snap.cameraHeightM, h.isFinite {
            payload["camera_height_m"] = h
        }
        if let fy = snap.floorY, fy.isFinite {
            payload["floor_y"] = Double(fy)
        }
        if let seg = snap.lastSegmentM, seg.isFinite {
            payload["last_segment_m"] = seg
        }
        if let area = snap.polygonAreaM2, area.isFinite {
            payload["polygon_area_m2"] = area
        }

        let jsonURL = surveyDir.appending(path: "points.json")
        try SafeJSON.writeThrowing(payload, to: jsonURL)

        let csvURL = surveyDir.appending(path: "points.csv")
        let writer = try AsyncTableWriter(url: csvURL, header: WitnessCSV.surveyPoints)
        for p in cleanPoints {
            writer.appendRow([
                p.id.uuidString,
                p.label,
                p.kind.rawValue,
                WitnessCSV.fmt(p.position.x, decimals: 5),
                WitnessCSV.fmt(p.position.y, decimals: 5),
                WitnessCSV.fmt(p.position.z, decimals: 5),
                WitnessCSV.fmt(p.tHost, decimals: 6),
                "\(min(max(p.confidence, 0), 2))",
            ])
        }
        writer.closeSync()

        AppLogger.info("arscan", "saved survey (\(cleanPoints.count) points, camH=\(snap.cameraHeightM.map { String(format: "%.2fm", $0) } ?? "nil"))")
        return jsonURL
    }

    /// Horizontal XZ shoelace polygon area in m² (returns `nil` when fewer than 3 points).
    static func horizontalPolygonAreaM2(_ positions: [SIMD3<Float>]) -> Double? {
        guard positions.count >= 3 else { return nil }
        var sum = 0.0
        let n = positions.count
        let x0 = Double(positions[0].x)
        let z0 = Double(positions[0].z)
        for i in 0..<n {
            let j = (i + 1) % n
            let xi = Double(positions[i].x) - x0
            let zi = Double(positions[i].z) - z0
            let xj = Double(positions[j].x) - x0
            let zj = Double(positions[j].z) - z0
            sum += xi * zj - xj * zi
        }
        let area = 0.5 * abs(sum)
        return area.isFinite ? area : nil
    }

    // MARK: - Camera Controls (`.film`)

    func tapToFocus(point: CGPoint, lock shouldLock: Bool) {
        let clamped = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        stateLock.withLockUnchecked { s in
            s.focusPoint = clamped
            s.aeAfLocked = shouldLock
        }
        queue.async { [self] in
            guard let d = primaryLens ?? primaryCamera else { return }
            exposure.tapToFocus(device: d, point: clamped, light: currentSetup.light, lock: shouldLock)
            if shouldLock {
                let wb = ExposureController.temperatureAndTint(for: d).gains
                exposure.armShiftBaseline(camera: "back", iso: Double(d.iso), exposureS: d.exposureDuration.seconds, wb: wb)
            }
        }
    }

    func setEVBias(_ ev: Double) {
        queue.async { [self] in
            guard let d = primaryLens ?? primaryCamera else { return }
            exposure.setEVBias(device: d, ev: ev)
        }
    }

    @discardableResult
    func toggleAEAFLock() -> Bool {
        let next = stateLock.withLockUnchecked { s -> Bool in
            s.aeAfLocked.toggle()
            return s.aeAfLocked
        }
        queue.async { [self] in
            guard let d = primaryLens ?? primaryCamera else { return }
            exposure.setAEAFLocked(next, on: d, light: currentSetup.light, fps: configuredFPS)
            if next {
                let wb = ExposureController.temperatureAndTint(for: d).gains
                exposure.armShiftBaseline(camera: "back", iso: Double(d.iso), exposureS: d.exposureDuration.seconds, wb: wb)
            } else {
                exposure.clearShiftBaseline(camera: "back")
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
        queue.async { [self] in
            guard let d = primaryLens ?? primaryCamera else { return }
            exposure.setAWBLocked(next, on: d, light: currentSetup.light)
            let aeLocked = stateLock.withLockUnchecked { $0.aeAfLocked }
            if next || aeLocked {
                let wb = ExposureController.temperatureAndTint(for: d).gains
                exposure.armShiftBaseline(camera: "back", iso: Double(d.iso), exposureS: d.exposureDuration.seconds, wb: wb)
            } else {
                exposure.clearShiftBaseline(camera: "back")
            }
        }
        return next
    }

    func seedManualLight() async -> Setup.Light? {
        await withCheckedContinuation { cont in
            queue.async { [self] in
                guard let d = primaryLens ?? primaryCamera else {
                    cont.resume(returning: nil)
                    return
                }
                let target = currentSetup.light.seconds(configuredFPS > 0 ? configuredFPS : currentSetup.back.fps)
                cont.resume(returning: exposure.seedLight(from: d, base: currentSetup.light, targetShutter: target))
            }
        }
    }

    func applyThermalShed(level: Int) {
        queue.async { [self] in
            thermalLevel = level
            if let run = filmRun, run.depth != nil {
                let shouldSparse = level >= 2
                if shouldSparse && !run.sparseDepth {
                    run.sparseDepth = true
                    run.shedStreams.insert("room_depth")
                    AppLogger.warn("arscan", "thermal level \(level): throttling ARKit room_depth to 1/6 frames")
                } else if !shouldSparse && run.sparseDepth {
                    run.sparseDepth = false
                }
            }
        }
    }

    func setFlickerActive(_ active: Bool) {
        flickerAnalyzer?.setActive(active)
        if !active { flickerAnalyzer?.reset() }
        queue.async { [weak self] in
            self?.applyFlickerSignalOnQueue(active)
        }
    }

    private func applyFlickerSignalOnQueue(_ active: Bool) {
        guard #available(iOS 27.0, *), ShippedAPI.exposureSignals else { return }
        guard let device = primaryLens ?? primaryCamera,
              device.supportedExposureSignals.contains(.flicker),
              (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if active {
            let cleared = softLeaf("ar.flicker.autoSignalsOff", onError: { AppLogger.debug("arscan", $0) }) {
                device.automaticallyEnablesExposureSignals = false
            }
            if cleared {
                let next = device.enabledExposureSignals.union([.flicker])
                softLeaf("ar.flicker.enableSignal", onError: { AppLogger.debug("arscan", $0) }) {
                    device.enabledExposureSignals = next
                }
            }
        } else {
            softLeaf("ar.flicker.autoSignalsOn", onError: { AppLogger.debug("arscan", $0) }) {
                device.automaticallyEnablesExposureSignals = true
            }
        }
    }

    func resetClipHold() {
        audioMeter.resetClipHold()
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard session === self.session, !needsSessionRecreation else { return }
        let tCallback = ClockSync.hostTimeNow()
        let rawT = frame.timestamp
        let tHost = clockSync.observeARFrameTimestamp(rawT)
        latestAROffsetS = rawT - tHost

        guard let purpose = currentPurpose else { return }
        if !loggedFirstFrame, purpose != .film {
            loggedFirstFrame = true
            if purpose == .scan { onFirstScanFrame?() }
            let pb = frame.capturedImage
            let ms = Int(((tCallback - openAskedHost) * 1000).rounded())
            AppLogger.info("arscan", "first \(purpose.rawValue) frame in \(ms) ms: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb))")
        }
        switch purpose {
        case .film:
            handleFilmFrame(frame, tHost: tHost, rawT: rawT, tCallback: tCallback)
            if filmSurveyActive && sessionRunningUnpaused { updateSurveyOnQueue(frame, tHost: tHost) }
        case .scan:
            handleScanFrame(frame, tHost: tHost, rawT: rawT)
        case .survey:
            handleSurveyFrame(frame, tHost: tHost)
        }
    }

    func session(_ session: ARSession, didOutputAudioSampleBuffer audioSampleBuffer: CMSampleBuffer) {
        guard session === self.session, !needsSessionRecreation else { return }
        let hostNow = ClockSync.hostTimeNow()
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(audioSampleBuffer)
        let rawT: Double
        let tHost: Double
        let needsRetime: Bool
        if rawPTS.isNumeric, rawPTS.seconds.isFinite {
            let rawS = rawPTS.seconds
            rawT = rawS
            // Latch audio PTS clock domain once per session/run (reset in open()/close(), matching
            // ClockSync.observeARFrameTimestamp) so a >= 0.5 s delegate-queue stall never flips
            // audioOffset back to 0 mid-take and jumps hostPTS forward by contDelta.
            let contDelta = ClockSync.machContinuousMinusAbsoluteSeconds()
            let rawDelta = rawS - hostNow
            let domain: ARAudioClockDomain
            if let latched = audioClockDomain {
                domain = latched
            } else {
                let window = max(0.5, min(5.0, contDelta * 0.25))
                if contDelta > 1.0,
                   abs(rawDelta - contDelta) < window,
                   abs(rawDelta - contDelta) < abs(rawDelta),
                   abs(rawDelta) > 0.5 {
                    domain = .machContinuous
                } else {
                    domain = .machAbsolute
                }
                audioClockDomain = domain
            }
            let audioOffset = (domain == .machContinuous) ? contDelta : 0.0
            tHost = rawS - audioOffset
            needsRetime = abs(audioOffset) > 0.001
        } else {
            rawT = hostNow
            tHost = hostNow
            needsRetime = true
        }
        let hostPTS = CMTime(seconds: tHost, preferredTimescale: 1_000_000)
        let channelCount: Int = {
            guard let fd = CMSampleBufferGetFormatDescription(audioSampleBuffer),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return 1 }
            return max(1, Int(asbd.pointee.mChannelsPerFrame))
        }()

        let retimedSB: CMSampleBuffer? = needsRetime
            ? MovieWriter.retimedSampleBuffer(audioSampleBuffer, pts: hostPTS)
            : audioSampleBuffer

        if let sRun = scanRun {
            if let movie = sRun.movie, movie.activeAudioTrackCount > 0 {
                let movieSB: CMSampleBuffer?
                if channelCount > 1,
                   let decoded = pcmConverter.decode(audioSampleBuffer),
                   let mono = Self.mixDownToMono(channels: decoded.channels, frameCount: decoded.frameCount) {
                    let sr = decoded.sampleRate > 0 ? decoded.sampleRate : 48_000
                    movieSB = PCMConverter.makeMonoSampleBuffer(mono, sampleRate: sr, pts: hostPTS)
                } else if channelCount > 1 {
                    movieSB = nil
                } else {
                    movieSB = retimedSB
                }
                Self.appendAudioTracked(
                    movie,
                    sampleBuffer: movieSB,
                    drops: sRun.drops,
                    stream: "audio_scan",
                    pts: hostPTS,
                    tHost: tHost,
                    tRawPTS: rawT
                )
            }
            return
        }

        guard currentPurpose == .film else { return }

        let decoded = pcmConverter.decode(audioSampleBuffer)
        var monoMix: [Float]?
        var monoSampleRate: Double = 48_000
        if let decoded, let mono = Self.mixDownToMono(channels: decoded.channels, frameCount: decoded.frameCount) {
            monoMix = mono
            monoSampleRate = decoded.sampleRate > 0 ? decoded.sampleRate : 48_000
            audioMeter.process(channelID: "back", samples: mono, tHost: tHost, sampleRate: decoded.sampleRate)
            if hostNow - lastAudioMeterEmitHost >= 0.03 {
                lastAudioMeterEmitHost = hostNow
                meterHub.pushAudio(audioMeter.snapshot(at: tHost))
            }

            if let fRun = filmRun, fRun.saveWAVStem, let audioDir = fRun.audioDir {
                if fRun.wavWriter == nil, !fRun.wavInitFailed {
                    fRun.wavSampleRate = monoSampleRate
                    let wavURL = audioDir.appending(path: "back.wav")
                    do {
                        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
                        fRun.wavWriter = try StreamingWAVWriter(url: wavURL, sampleRate: monoSampleRate, channels: 1, bitDepth: 24)
                    } catch {
                        fRun.wavInitFailed = true
                        fRun.wavInitError = error.localizedDescription
                        AppLogger.error("arscan", "failed to open audio/back.wav: \(error.localizedDescription)")
                    }
                }
                fRun.wavWriter?.append(mono: mono, tHost: tHost)
            }
        }

        if let fRun = filmRun, fRun.movie.activeAudioTrackCount > 0 {
            let isMulti = (decoded?.channels.count ?? channelCount) > 1
            let movieSB: CMSampleBuffer?
            if isMulti {
                movieSB = monoMix.flatMap { PCMConverter.makeMonoSampleBuffer($0, sampleRate: monoSampleRate, pts: hostPTS) }
            } else {
                movieSB = retimedSB
            }
            Self.appendAudioTracked(
                fRun.movie,
                sampleBuffer: movieSB,
                drops: fRun.drops,
                stream: "audio_back",
                pts: hostPTS,
                tHost: tHost,
                tRawPTS: rawT
            )
        }
        onAudioSample?(retimedSB ?? audioSampleBuffer, tHost)
    }

    private static func mixDownToMono(channels: [[Float]], frameCount: Int) -> [Float]? {
        guard let ch0 = channels.first, !ch0.isEmpty else { return nil }
        if channels.count == 1 { return ch0 }
        let n = frameCount > 0 ? frameCount : ch0.count
        let inv = 1.0 / Float(channels.count)
        var mix = [Float](repeating: 0, count: n)
        for ch in channels {
            for i in 0..<min(n, ch.count) { mix[i] += ch[i] * inv }
        }
        return mix
    }

    private static func appendAudioTracked(
        _ movie: MovieWriter,
        sampleBuffer: CMSampleBuffer?,
        drops: DropTracker,
        stream: String,
        pts: CMTime,
        tHost: Double,
        tRawPTS: Double
    ) {
        guard movie.activeAudioTrackCount > 0 else { return }
        guard let firstPTS = movie.firstPTS, CMTimeCompare(pts, firstPTS) >= 0 else { return }
        guard let sampleBuffer else {
            AppLogger.warn("arscan", "failed to prepare/retime audio buffer for \(stream); dropping")
            drops.recordDrop(stream: stream, kind: .writerNotReady, tHost: tHost, tRawPTS: tRawPTS, reason: "audio_retime_failed")
            return
        }
        if movie.appendAudio(sampleBuffer, trackIndex: 0) {
            drops.recordWritten(stream: stream, tHost: tHost, tRawPTS: tRawPTS)
        } else {
            drops.recordDrop(stream: stream, kind: .writerNotReady, tHost: tHost, tRawPTS: tRawPTS, reason: "audio_append_failed")
        }
    }

    private func enqueueDepthWrite(
        depthFile: DepthBufferFile,
        confidenceFile: DepthBufferFile,
        drops: DropTracker,
        stream: String,
        depth: CVPixelBuffer,
        confidence: CVPixelBuffer?,
        tHost: Double,
        rawT: Double
    ) {
        let accepted = inFlightDepth.withLock { n -> Bool in
            guard n < Self.maxInFlightDepth else { return false }
            n += 1
            return true
        }
        guard accepted else {
            drops.recordDrop(stream: stream, kind: .ringOverflow, tHost: tHost, tRawPTS: rawT, reason: "depth_queue_full")
            return
        }
        // Copy the tiny (~256x192) depth & confidence planes synchronously on `queue` so ARKit's
        // sceneDepth CVPixelBuffer pool is never retained across LZFSE encoding or fsync.
        guard let depthSnap = Self.copyPackedDepthPlane(depth) else {
            inFlightDepth.withLock { $0 = max(0, $0 - 1) }
            drops.recordDrop(stream: stream, kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "depth_copy_failed")
            return
        }
        let confSnap = confidence.flatMap(Self.copyPackedDepthPlane)
        depthIOQueue.async { [weak self] in
            defer { self?.inFlightDepth.withLock { $0 = max(0, $0 - 1) } }
            if depthFile.appendRaw(depthSnap.data, width: depthSnap.width, height: depthSnap.height, type: depthSnap.type, tHost: tHost) {
                drops.recordWritten(stream: stream, tHost: tHost, tRawPTS: rawT)
                if let confSnap {
                    confidenceFile.appendRaw(confSnap.data, width: confSnap.width, height: confSnap.height, type: confSnap.type, tHost: tHost)
                }
            } else {
                drops.recordDrop(stream: stream, kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "depth_append_failed")
            }
        }
    }

    private func drainDepthIOQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            depthIOQueue.async { cont.resume() }
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard session === self.session else { return }
        let nsErr = error as NSError
        let underlying = (nsErr.userInfo[NSUnderlyingErrorKey] as? NSError).map { " (underlying: \($0.domain) \($0.code))" } ?? ""
        AppLogger.error("arscan", "ARSession failed (\(nsErr.domain) \(nsErr.code)): \(error.localizedDescription)\(underlying)")
        let code = nsErr.domain == ARErrorDomain ? ARError.Code(rawValue: nsErr.code) : nil
        if code != .cameraUnauthorized, code != .microphoneUnauthorized, code != .locationUnauthorized {
            needsSessionRecreation = true
        }
        let isConfigFailure = code == .unsupportedConfiguration || code == .invalidConfiguration
            || (code == .sensorFailed && seenFrames == 0)
        if currentPurpose == .film, filmRun == nil, isConfigFailure {
            disableColorSpaceForSession(pendingColorSpace ?? latestColorDesc.space)
            if disabledLog2ForSession || disabledLogForSession || disabledHLGForSession {
                preserveColorFallbacksAcrossClose = true
                AppLogger.warn("arscan", "preserving session-only color fallback across recovery (log2=\(disabledLog2ForSession), log=\(disabledLogForSession), hlg=\(disabledHLGForSession))")
            }
        }
        cancelScheduledWorkOnQueue()
        sessionRunningUnpaused = false
        spaceWasResetOrPaused = true
        stateLock.withLockUnchecked { s in
            s.didKeepSpace = false
            s.isLive = false
        }
        if filmSurveyActive { invalidateFilmReticleOnQueue() }
        onSpaceReset?()
        onTrouble?("Tracking camera stopped: \(error.localizedDescription)")
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guard session === self.session, !needsSessionRecreation else { return }
        AppLogger.warn("arscan", "ARSession interrupted")
        cancelDipWorkItemsOnQueue()
        sessionRunningUnpaused = false
        spaceWasResetOrPaused = true
        stateLock.withLockUnchecked { $0.didKeepSpace = false }
        if filmSurveyActive { invalidateFilmReticleOnQueue() }
        onSpaceReset?()
        onTrouble?("Interrupted")
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        guard session === self.session, !needsSessionRecreation else { return }
        AppLogger.info("arscan", "ARSession interruption ended")
        // Keep `spaceWasResetOrPaused = true` so a post-interruption transition never claims `didKeepSpace = true`.
        sessionRunningUnpaused = true
        onInterruptionEnded?()
    }

    // MARK: - Per-Purpose Frame Handlers

    private func handleFilmFrame(_ frame: ARFrame, tHost: Double, rawT: Double, tCallback: Double) {
        let pb = frame.capturedImage
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        if let expected = expectedSize, w != Int(expected.width) || h != Int(expected.height) {
            return
        }

        if filmRun == nil, formatDesc.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pb) }) ?? true {
            var fd: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
            formatDesc = fd
            seenFrames = 0
            stateLock.withLockUnchecked { $0.isLive = false }
            if let fd {
                latestColorDesc = ColorDescriptor.inspect(formatDescription: fd)
            }
            requestFilmColorSpaceIfNeeded()
        }

        let prevSpace = latestColorDesc.space
        let desc = ColorDescriptor.inspect(pixelBuffer: pb)
        latestColorDesc = desc
        seenFrames += 1
        lastFrameSeenHost = tCallback

        let orientation = stateLock.withLockUnchecked { $0.orientation }
        let rot = TurnMath.backRotation(interfaceOrientation: orientation)
        let depthMap = frame.sceneDepth?.depthMap
        let confMap = frame.sceneDepth?.confidenceMap
        frameHub.pushPrimary(pb, color: desc, tHost: tHost, isFront: false, sensorRotationDeg: rot, depth: depthMap, confidence: confMap)

        exposure.step(tHost: tHost)

        let (trackCode, trackReason, isBlind) = Self.describeTracking(frame.camera.trackingState)
        emitTrackingIfNeeded(code: trackCode, reason: trackReason, tHost: tHost)

        if desc.space != prevSpace || !loggedFirstFrame {
            onColorSpaceChanged?(desc.space)
        }

        // Log in 8-bit bands skies; fall back for this session only.
        if desc.isLog && desc.bitDepth < 10 {
            triggerSessionLogFallback(reason: "\(desc.space.rawValue) delivered 8-bit only", failedSpace: desc.space)
            return
        }

        // Keep the recovery fallback through cancelled opens until a usable film frame arrives.
        if seenFrames == 1 { preserveColorFallbacksAcrossClose = false }

        // Non-blocking observer for an in-flight color-space request: never gate preview or readiness!
        if let pending = pendingColorSpace {
            if desc.space == pending {
                AppLogger.info("arscan", "film frame switched to \(desc.space.rawValue) \(desc.bitDepth)-bit \(desc.pixelFormatFourCC)")
                pendingColorSpace = nil
                pendingColorSpaceDeadline = 0
            } else if tCallback >= pendingColorSpaceDeadline {
                AppLogger.info("arscan", "ARKit kept \(desc.space.rawValue) instead of requested \(pending.rawValue)")
                pendingColorSpace = nil
                pendingColorSpaceDeadline = 0
                let note = "Live tracking using \(desc.space.rawValue) (\(pending.rawValue) unsupported by ARKit)"
                stateLock.withLockUnchecked { $0.fallbackNote = note }
                onFallbackNote?(note)
            }
        }

        // Publish readiness on the VERY FIRST live frame (no 3-frame or pendingColorSpace stall).
        if !stateLock.withLockUnchecked({ $0.isLive }) {
            let ms = Int(((tCallback - openAskedHost) * 1000).rounded())
            if !loggedFirstFrame {
                loggedFirstFrame = true
                AppLogger.info(
                    "arscan",
                    "first film frame in \(ms) ms: \(w)x\(h) \(desc.space.rawValue) \(desc.bitDepth)-bit \(desc.pixelFormatFourCC)"
                )
            } else {
                AppLogger.info(
                    "arscan",
                    "live film frame \(ms) ms: \(w)x\(h) \(desc.space.rawValue) \(desc.bitDepth)-bit \(desc.pixelFormatFourCC)"
                )
            }
            stateLock.withLockUnchecked { $0.isLive = true }
            onReady?(true)
        }

        let lens = primaryLens ?? primaryCamera
        if let fa = flickerAnalyzer, fa.isActive {
            let acquired = flickerBusy.withLock { busy -> Bool in
                if busy { return false }
                busy = true
                return true
            }
            if acquired {
                // Copy luma into an app-owned reusable buffer so ARKit's CVPixelBuffer is never retained
                // across off-queue FFT analysis, and ARSession's delegateQueue is never stalled by FFT.
                if let pbCopy = Self.copyPixelBuffer(pb, reusing: flickerScratchBuffer, lumaOnly: true) {
                    flickerScratchBuffer = pbCopy
                    let lensRole = lens.map { GearDiscovery.canonicalLensName(for: $0.deviceType) } ?? "wide"
                    let ro = LensCalibrationEngine.readoutProfile(role: lensRole, width: w, fps: configuredFPS).seconds
                    var sysFlicker = false
                    if #available(iOS 27.0, *), ShippedAPI.exposureSignals, let lens {
                        sysFlicker = lens.activeExposureSignals.contains(.flicker)
                    }
                    let cb = onFlicker
                    flickerQueue.async { [weak self] in
                        defer { self?.flickerBusy.withLock { $0 = false } }
                        if let reading = fa.ingest(pixelBuffer: pbCopy, tHost: tHost, readoutSeconds: ro, systemFlickerSignal: sysFlicker) {
                            cb?(reading)
                        }
                    }
                } else {
                    flickerBusy.withLock { $0 = false }
                }
            }
        }

        if tHost - lastReadingEmitHost >= 0.2 {
            lastReadingEmitHost = tHost
            emitFilmReading(lens: lens, frame: frame, desc: desc, width: w, height: h, depthMap: depthMap)
        }

        guard let run = filmRun, let fd = formatDesc else { return }

        var activeFD = fd
        if !CMVideoFormatDescriptionMatchesImageBuffer(fd, imageBuffer: pb) {
            var newFD: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &newFD)
            let oldSub = CMFormatDescriptionGetMediaSubType(fd)
            let oldDims = CMVideoFormatDescriptionGetDimensions(fd)
            if let newFD,
               CMFormatDescriptionGetMediaSubType(newFD) == oldSub,
               CMVideoFormatDescriptionGetDimensions(newFD).width == oldDims.width,
               CMVideoFormatDescriptionGetDimensions(newFD).height == oldDims.height {
                formatDesc = newFD
                activeFD = newFD
            } else {
                run.drops.recordDrop(stream: "back", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "format_mismatch")
                if !run.movieFailedReported {
                    run.movieFailedReported = true
                    let detail = "camera format changed mid-take (\(desc.pixelFormatFourCC) \(desc.space.rawValue))"
                    run.terminalMovieError = detail
                    AppLogger.error("arscan", "take/back.mov \(detail)")
                    onTrouble?("Recording failed (back.mov): \(detail)")
                }
                return
            }
        }

        let pts = CMTime(seconds: tHost, preferredTimescale: 1_000_000)
        let dur = ClockSync.frameDuration(forFPS: run.fps)
        guard let sb = MovieWriter.makeSampleBuffer(pixelBuffer: pb, pts: pts, duration: dur, formatDescription: activeFD) else {
            run.drops.recordDrop(stream: "back", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "sample_buffer_failed")
            return
        }

        let appendRes = run.movie.appendVideo(sb)
        let writtenIdx: Int
        switch appendRes {
        case .appended(let idx):
            writtenIdx = idx
        case .notReady:
            run.drops.recordDrop(stream: "back", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "writer_not_ready")
            return
        case .failed(let msg):
            run.drops.recordDrop(stream: "back", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "append_failed", reasonInfo: msg)
            if run.movie.isTerminallyFailed, !run.movieFailedReported {
                run.movieFailedReported = true
                let detail = run.movie.lastError?.localizedDescription ?? msg
                run.terminalMovieError = detail
                AppLogger.error("arscan", "terminal writer failure on take/back.mov: \(detail)")
                onTrouble?("Recording failed (back.mov): \(detail)")
            }
            return
        }

        let (_, seq) = run.drops.recordWritten(stream: "back", tHost: tHost, tRawPTS: rawT, nominalFPS: run.fps)
        run.sceneExtras.sample(frame, index: run.count)

        let pose = frame.camera.transform
        let pos = SIMD3<Float>(pose.columns.3.x, pose.columns.3.y, pose.columns.3.z)
        if run.count == 0 {
            run.home = pos
            run.firstTHost = tHost
            run.colorDesc = desc
            AppLogger.info("arscan", "first film frame saved \(Int((tCallback - run.pressedHost) * 1000))ms after press")
        } else {
            let d = Double(simd_distance(pos, run.home))
            if d > run.maxDistM {
                run.maxDistM = d
                stateLock.withLockUnchecked { $0.maxDistanceM = d }
            }
        }
        run.lastTHost = tHost

        let k = frame.camera.intrinsics
        let fx = k.columns.0.x, fy = k.columns.1.y, cx = k.columns.2.x, cy = k.columns.2.y
        let expS = frame.camera.exposureDuration
        let evOff = frame.camera.exposureOffset
        let exifISO = Self.extractExifISO(frame)
        let isoExact = Double(exposure.iso(at: tHost) ?? lens?.iso ?? Float(exifISO))
        let isoRounded: Int = {
            if exifISO > 0 { return exifISO }
            guard isoExact.isFinite else { return 0 }
            return Int(min(max(isoExact.rounded(), 0), Double(Int32.max)))
        }()
        let lumen = Double(frame.lightEstimate?.ambientIntensity ?? 0)
        let kelvinEst = Double(frame.lightEstimate?.ambientColorTemperature ?? 0)

        // 1. take/path.csv (28 cols)
        run.path.appendRawRow(Self.pathCSVRow(
            index: writtenIdx,
            tHost: tHost,
            pose: pose,
            intrinsics: k,
            exposureS: expS,
            exposureOffset: evOff,
            tracking: trackCode,
            lumen: lumen,
            kelvin: kelvinEst,
            iso: Double(isoRounded)
        ))

        // White balance & focus metadata.
        let wbInfo = lens.map { ExposureController.temperatureAndTint(for: $0) }
            ?? (kelvin: kelvinEst > 0 ? kelvinEst : 5600.0, tint: 0.0, gains: SIMD3<Float>(1, 1, 1))
        let lensPos = lens?.lensPosition ?? 0
        let aperture = Double(lens?.lensAperture ?? 0)
        let focusPt = stateLock.withLockUnchecked { $0.focusPoint }
        let focusEst = LensCalibrationEngine.estimateFocusDistanceM(
            lensPosition: lensPos,
            minFocusDistanceMM: lens?.minimumFocusDistance ?? 0,
            depthBuffer: depthMap,
            focusPoint: focusPt
        )

        let aeLocked = lens.map { $0.exposureMode == .locked || ($0.exposureMode == .custom && !exposure.isFollowing) } ?? false
        let awbLocked = lens.map { $0.whiteBalanceMode == .locked } ?? false
        let afLocked = lens.map { $0.focusMode == .locked } ?? false

        var shifted = false
        if (aeLocked || awbLocked) && currentSetup.light.warnOnShift {
            if !exposure.hasShiftBaseline(camera: "back") {
                exposure.armShiftBaseline(camera: "back", iso: isoExact, exposureS: expS, wb: wbInfo.gains, tHost: tHost)
            } else {
                shifted = exposure.isShifted(camera: "back", iso: isoExact, exposureS: expS, wb: wbInfo.gains, aeLocked: aeLocked, awbLocked: awbLocked)
                if let ev = exposure.checkShift(camera: "back", tHost: tHost, iso: isoExact, exposureS: expS, wb: wbInfo.gains, aeLocked: aeLocked, awbLocked: awbLocked) {
                    run.exposureShifts.append(ev)
                    onExposureShift?(ev)
                }
            }
        }

        // 2. take/frames.csv (14 cols)
        run.frames.appendRawRow(
            "back,\(writtenIdx),\(WitnessCSV.fmt(tHost, decimals: 6)),\(WitnessCSV.fmt(expS, decimals: 8)),\(isoRounded),\(WitnessCSV.fmt(lensPos, decimals: 5)),\(WitnessCSV.fmt(fx, decimals: 4)),\(WitnessCSV.fmt(fy, decimals: 4)),\(WitnessCSV.fmt(cx, decimals: 4)),\(WitnessCSV.fmt(cy, decimals: 4)),\(WitnessCSV.fmt(isoExact, decimals: 3)),\(WitnessCSV.fmt(wbInfo.gains.x, decimals: 5)),\(WitnessCSV.fmt(wbInfo.gains.y, decimals: 5)),\(WitnessCSV.fmt(wbInfo.gains.z, decimals: 5))"
        )

        // 3. take/frames_v2.csv (36 cols)
        let tc = clockSync.formattedTimecode(atHost: tHost, fps: run.fps)
        run.framesV2.appendRow([
            "back",
            "\(writtenIdx)",
            "\(seq)",
            WitnessCSV.fmt(tHost, decimals: 6),
            WitnessCSV.fmt(rawT, decimals: 6),
            "\(pts.value)",
            "\(pts.timescale)",
            WitnessCSV.fmt(1.0 / max(1.0, run.fps), decimals: 6),
            WitnessCSV.fmt(tCallback, decimals: 6),
            WitnessCSV.fmt(expS, decimals: 8),
            WitnessCSV.fmt(isoExact, decimals: 3),
            WitnessCSV.fmt(aperture, decimals: 3),
            WitnessCSV.fmt(lensPos, decimals: 5),
            WitnessCSV.fmtOpt(focusEst.metres, decimals: 4),
            focusEst.source,
            WitnessCSV.fmt(wbInfo.gains.x, decimals: 5),
            WitnessCSV.fmt(wbInfo.gains.y, decimals: 5),
            WitnessCSV.fmt(wbInfo.gains.z, decimals: 5),
            WitnessCSV.fmt(wbInfo.kelvin, decimals: 1),
            WitnessCSV.fmt(wbInfo.tint, decimals: 2),
            WitnessCSV.fmt(evOff, decimals: 4),
            WitnessCSV.fmt(fx, decimals: 4),
            WitnessCSV.fmt(fy, decimals: 4),
            WitnessCSV.fmt(cx, decimals: 4),
            WitnessCSV.fmt(cy, decimals: 4),
            "0",
            aeLocked ? "1" : "0",
            awbLocked ? "1" : "0",
            afLocked ? "1" : "0",
            shifted ? "1" : "0",
            WitnessCSV.fmtOpt(run.readout.seconds, decimals: 6),
            run.readout.axis,
            "\(run.readout.sign)",
            desc.space.rawValue,
            desc.range.rawValue,
            tc,
        ])

        // 4. take/room_depth.{bin,csv} (f32) + room_depth_confidence.{bin,csv} (u8)
        let depthStride = run.sparseDepth ? 6 : 2
        if run.count % 2 == 0, let d = depthMap, let depth = run.depth, let confidence = run.confidence {
            if run.count % depthStride == 0 {
                if run.count % 10 == 0 {
                    run.judge.recordLaserReach(Self.nearFraction(d))
                }
                enqueueDepthWrite(
                    depthFile: depth,
                    confidenceFile: confidence,
                    drops: run.drops,
                    stream: "room_depth",
                    depth: d,
                    confidence: confMap,
                    tHost: tHost,
                    rawT: rawT
                )
            } else {
                run.drops.recordDrop(stream: "room_depth", kind: .thermalShed, tHost: tHost, tRawPTS: rawT, reason: "thermal_sparse")
            }
        }

        // 5. JudgeEngine with actual device maxISO and SensorEngine.turning(at: tHost).
        if trackCode == 2 { run.trackedCount += 1 }
        let maxISO = Double(lens?.activeFormat.maxISO ?? 3200)
        let underexposed: Double = {
            guard let lens else { return 0 }
            return lens.iso >= lens.activeFormat.maxISO * 0.98 ? max(0, Double(-lens.exposureTargetOffset)) : 0
        }()
        run.judge.recordFrame(
            tHost: tHost,
            turningRadS: sensorEngine.turning(at: tHost),
            exposureS: expS,
            focalPx: Double(fx),
            widthPx: Double(w),
            iso: isoExact,
            maxISO: maxISO,
            underexposedStops: underexposed,
            lost: trackCode < 2 && !isBlind,
            blind: isBlind
        )

        // Emit coach signal when fault changes.
        let sig: CoachEngine.Signal? = {
            if shifted { return .exposureShifted }
            if thermalLevel >= 2 { return .thermalWarm }
            switch run.judge.currentFault {
            case .fast: return .slower
            case .dark: return .moreLight
            case .close: return .stepBack
            case .blind: return .moreTexture
            case nil: return nil
            }
        }()
        if sig != lastCoachSignal {
            lastCoachSignal = sig
            onCoachSignal?(sig)
        }

        if tHost - run.lastCheckpointHost >= 5.0 {
            run.lastCheckpointHost = tHost
            run.journal?.record(.checkpoint, tHost: tHost, fields: ["part": "take", "frames": run.count + 1])
        }

        run.count += 1
    }

    private func handleScanFrame(_ frame: ARFrame, tHost: Double, rawT: Double) {
        let pb = frame.capturedImage
        let desc = ColorDescriptor.inspect(pixelBuffer: pb)
        latestColorDesc = desc
        let (orientation, hasPreview, showConfidence) = stateLock.withLockUnchecked {
            ($0.orientation, $0.hasPreviewView, $0.setup.scan.showConfidence)
        }
        let depthMap = frame.sceneDepth?.depthMap
        let confMap = frame.sceneDepth?.confidenceMap
        if !hasPreview || showConfidence {
            let rot = TurnMath.backRotation(interfaceOrientation: orientation)
            frameHub.pushPrimary(pb, color: desc, tHost: tHost, isFront: false, sensorRotationDeg: rot, depth: depthMap, confidence: confMap)
        }

        let (trackCode, trackReason, _) = Self.describeTracking(frame.camera.trackingState)
        emitTrackingIfNeeded(code: trackCode, reason: trackReason, tHost: tHost)

        let trackedFace = configuredFaceTracking
            ? frame.anchors.lazy.compactMap { $0 as? ARFaceAnchor }.first { $0.isTracked }
            : nil
        if trackedFace != nil {
            lastFaceSeenHost = tHost
        }
        let seesFace = !configuredFaceTracking || (lastFaceSeenHost > 0 && tHost - lastFaceSeenHost < 2.0)

        if let run = scanRun {
            if run.movie == nil, !run.movieCreationFailed {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                run.movieWidth = w
                run.movieHeight = h
                let cfg = MovieWriterConfig(
                    url: run.scanDir.appending(path: "room.mov"),
                    width: w,
                    height: h,
                    fps: run.fps,
                    codec: .hevc,
                    megabits: 60,
                    colorSpace: desc.space,
                    bitDepth: desc.bitDepth,
                    chromaSubsampling: desc.chromaSubsampling,
                    rotationDeg: run.backRotation,
                    audioTrackChannels: providesAudio ? [1] : [],
                    audioSampleRate: 48_000,
                    fragmentSeconds: 2.0,
                    isInternalStorage: run.isInternalStorage,
                    usePixelBufferAdaptor: true,
                    sourcePixelFormat: CVPixelBufferGetPixelFormatType(pb)
                )
                if let created = MovieWriter.make(config: cfg) {
                    run.movie = created
                    if providesAudio, created.activeAudioTrackCount > 0 {
                        run.drops.register(stream: "audio_scan", nominalFPS: 0, isCFR: false)
                    }
                } else {
                    run.movieCreationFailed = true
                    run.movieFailedReported = true
                    run.terminalMovieError = "could not create scan/room.mov writer"
                    AppLogger.error("arscan", "failed to create scan/room.mov writer; stopping retries")
                    onTrouble?("Scan recording failed: could not create room.mov")
                }
            }

            let pts = CMTime(seconds: tHost, preferredTimescale: 1_000_000)
            let appendRes = run.movie?.appendPixelBuffer(pb, pts: pts) ?? .failed("no_writer")
            let writtenIdx: Int?
            switch appendRes {
            case .appended(let idx):
                writtenIdx = idx
                run.drops.recordWritten(stream: "scan", tHost: tHost, tRawPTS: rawT, nominalFPS: run.fps)
            case .notReady:
                writtenIdx = nil
                run.drops.recordDrop(stream: "scan", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "writer_not_ready")
            case .failed(let msg):
                writtenIdx = nil
                run.drops.recordDrop(stream: "scan", kind: .writerNotReady, tHost: tHost, tRawPTS: rawT, reason: "append_failed", reasonInfo: msg)
                if let movie = run.movie, movie.isTerminallyFailed, !run.movieFailedReported {
                    run.movieFailedReported = true
                    let detail = movie.lastError?.localizedDescription ?? msg
                    run.terminalMovieError = detail
                    AppLogger.error("arscan", "terminal writer failure on scan/room.mov: \(detail)")
                    onTrouble?("Scan recording failed (room.mov): \(detail)")
                }
            }

            if let writtenIdx {
                run.sceneExtras.sample(frame, index: run.frames)
                if run.firstTHost == nil { run.firstTHost = tHost }
                run.lastTHost = tHost

                let light = frame.lightEstimate
                let lumen = Double(light?.ambientIntensity ?? 0)
                let kelvin = Double(light?.ambientColorTemperature ?? 0)
                let exifISO = Self.extractExifISO(frame)

                run.path.appendRawRow(Self.pathCSVRow(
                    index: writtenIdx,
                    tHost: tHost,
                    pose: frame.camera.transform,
                    intrinsics: frame.camera.intrinsics,
                    exposureS: frame.camera.exposureDuration,
                    exposureOffset: frame.camera.exposureOffset,
                    tracking: trackCode,
                    lumen: lumen,
                    kelvin: kelvin,
                    iso: Double(exifISO)
                ))

                // scan/lighting.csv (8 cols: t_host,ambient_lm,cct_k,grain_intensity,dir_x,dir_y,dir_z,dir_intensity)
                let dirEst = light as? ARDirectionalLightEstimate
                let dir = dirEst?.primaryLightDirection ?? .zero
                let dirInt = Double(dirEst?.primaryLightIntensity ?? 0)
                run.lighting.appendRawRow(
                    "\(WitnessCSV.fmt(tHost, decimals: 6)),\(WitnessCSV.fmt(lumen, decimals: 2)),\(WitnessCSV.fmt(kelvin, decimals: 1)),\(WitnessCSV.fmt(frame.cameraGrainIntensity, decimals: 5)),\(WitnessCSV.fmt(dir.x, decimals: 5)),\(WitnessCSV.fmt(dir.y, decimals: 5)),\(WitnessCSV.fmt(dir.z, decimals: 5)),\(WitnessCSV.fmt(dirInt, decimals: 2))"
                )

                // Depth + confidence (every 2nd frame, f32 + u8); confidence is written only when depth.append succeeds.
                if run.frames % 2 == 0, let d = depthMap {
                    if let c = confMap, run.frames % 10 == 0 {
                        let ratio = Self.highConfidenceRatio(c)
                        run.highConfSum += ratio
                        run.highConfSamples += 1
                        run.lastHighConfRatio = ratio
                    }
                    enqueueDepthWrite(
                        depthFile: run.depth,
                        confidenceFile: run.confidence,
                        drops: run.drops,
                        stream: "scan_depth",
                        depth: d,
                        confidence: confMap,
                        tHost: tHost,
                        rawT: rawT
                    )
                }

                // Optional user face tracking (73-col face.csv + 12 B/vertex face_vertices.f32 + face_topology.json).
                if let face = trackedFace {
                    if run.faceTable == nil {
                        run.faceTable = try? AsyncTableWriter(url: run.scanDir.appending(path: "face.csv"), header: Self.faceCSVHeader)
                        run.faceVertices = try? AsyncBinaryWriter(url: run.scanDir.appending(path: "face_vertices.f32"))
                    }
                    if !run.wroteFaceTopology {
                        Self.writeFaceTopology(face.geometry, to: run.scanDir.appending(path: "face_topology.json"))
                        run.wroteFaceTopology = true
                    }
                    if run.faceTable?.appendRawRow(Self.faceCSVRow(index: run.faces, tHost: tHost, anchor: face)) == true {
                        run.faceVertices?.append(Self.packFaceVertices(face.geometry.vertices))
                        run.faces += 1
                    }
                }

                if trackCode == 2 {
                    // Evaluate sharp keyframe BEFORE possibly triggering a lamp dip on this frame!
                    considerKeyframe(run: run, frame: frame, writtenIndex: writtenIdx, tHost: tHost, iso: exifISO)
                    updateScanCoverageAndLamps(run: run, frame: frame, tHost: tHost)
                }

                run.frames += 1
            }
        }

        // Throttled progress snapshot (~8 Hz; mesh stats ~1 Hz).
        if tHost - lastProgressEmitHost >= 0.125 {
            lastProgressEmitHost = tHost
            if tHost - lastMeshStatsHost >= 0.8 {
                lastMeshStatsHost = tHost
                cachedMeshStats = Self.quickMeshStats(from: frame.anchors)
            }
            let light = frame.lightEstimate
            let mapLabel: String = switch frame.worldMappingStatus {
            case .notAvailable: "notAvailable"
            case .limited: "limited"
            case .extending: "extending"
            case .mapped: "mapped"
            @unknown default: "notAvailable"
            }
            let label: String = dipping
                ? "Bracketing light…"
                : (trackCode == 2 ? (scanRun != nil ? "Scanning" : "Ready") : (trackReason.isEmpty ? "Starting" : trackReason))

            var bins = Array(repeating: false, count: 8)
            var up = false
            var down = false
            var elapsed = 0.0
            if let r = scanRun {
                for b in r.sides where b >= 0 && b < 8 { bins[b] = true }
                up = r.lookedUp
                down = r.lookedDown
                if let t0 = r.firstTHost { elapsed = max(0, tHost - t0) }
            }
            let cov = Double(bins.filter { $0 }.count + (up ? 1 : 0) + (down ? 1 : 0)) / 10.0
            let note: String = {
                guard let r = scanRun else { return "Press to scan the room" }
                if trackCode < 2 && !dipping { return trackReason }
                if r.sides.count < 8 { return "Turn slowly (\(r.sides.count)/8)" }
                if !r.lookedUp { return "Tilt up to capture ceiling" }
                if !r.lookedDown { return "Tilt down to capture floor" }
                return "Room covered"
            }()

            let snap = ScanProgress(
                azimuthBins: bins,
                lookedUp: up,
                lookedDown: down,
                vertexCount: cachedMeshStats.verts,
                triangleCount: cachedMeshStats.tris,
                meshAnchorCount: cachedMeshStats.anchors,
                keyframeCount: scanRun?.nextKeyframeIndex ?? 0,
                lampBracketCount: scanRun?.lamps.count ?? 0,
                depthFrameCount: scanRun?.depth.count ?? 0,
                faceFrameCount: scanRun?.faces ?? 0,
                seesFace: seesFace,
                highConfidenceRatio: scanRun?.lastHighConfRatio ?? 0,
                coverageFraction: cov,
                elapsedSeconds: elapsed,
                trackingLabel: label,
                worldMappingStatus: mapLabel,
                cameraGrainIntensity: frame.cameraGrainIntensity,
                ambientLumens: Double(light?.ambientIntensity ?? 1000),
                ambientKelvin: Double(light?.ambientColorTemperature ?? 5600),
                estimatedAreaM2: cachedMeshStats.areaM2,
                statusNote: note
            )
            let pressure = (primaryLens ?? primaryCamera).map { Self.mapSystemPressure($0.systemPressureState) }
            stateLock.withLockUnchecked { s in
                s.latestScanProgress = snap
                if let pressure { s.latestPressure = pressure }
            }
            onScanProgress?(snap)
        }
    }

    private func handleSurveyFrame(_ frame: ARFrame, tHost: Double) {
        let pb = frame.capturedImage
        let desc = ColorDescriptor.inspect(pixelBuffer: pb)
        let orientation = stateLock.withLockUnchecked { $0.orientation }
        let rot = TurnMath.backRotation(interfaceOrientation: orientation)
        frameHub.pushPrimary(
            pb,
            color: desc,
            tHost: tHost,
            isFront: false,
            sensorRotationDeg: rot,
            depth: frame.sceneDepth?.depthMap,
            confidence: frame.sceneDepth?.confidenceMap
        )

        let (trackCode, trackReason, _) = Self.describeTracking(frame.camera.trackingState)
        emitTrackingIfNeeded(code: trackCode, reason: trackReason, tHost: tHost)

        updateSurveyOnQueue(frame, tHost: tHost)
    }

    private func updateSurveyOnQueue(_ frame: ARFrame, tHost: Double) {
        let camCol = frame.camera.transform.columns.3
        let camPos = SIMD3<Float>(camCol.x, camCol.y, camCol.z)
        latestCameraPos = camPos

        guard tHost - lastSurveyEmitHost >= 0.05 else { return } // ~20 Hz
        lastSurveyEmitHost = tHost

        let hit = performCenterRaycast(frame: frame, camPos: camPos)
        latestReticleHit = hit
        let snap = buildSurveySnapshotOnQueue(camera: frame.camera)
        stateLock.withLockUnchecked { s in
            s.latestReticleHit = hit
            s.latestSurvey = snap
        }
        onSurveySnapshot?(snap)
    }

    private func performCenterRaycast(frame: ARFrame, camPos: SIMD3<Float>) -> ReticleHit? {
        let center = CGPoint(x: 0.5, y: 0.5)
        let centerConf = frame.sceneDepth?.confidenceMap.flatMap(Self.centerConfidence)

        let qExisting = frame.raycastQuery(from: center, allowing: .existingPlaneGeometry, alignment: .any)
        if let hit = session.raycast(qExisting).first {
            let c = hit.worldTransform.columns.3
            let p = SIMD3<Float>(c.x, c.y, c.z)
            return ReticleHit(
                position: p,
                distanceM: Double(simd_distance(p, camPos)),
                confidence: centerConf ?? 2,
                isHorizontal: hit.targetAlignment == .horizontal
            )
        }

        let qEstimated = frame.raycastQuery(from: center, allowing: .estimatedPlane, alignment: .any)
        if let hit = session.raycast(qEstimated).first {
            let c = hit.worldTransform.columns.3
            let p = SIMD3<Float>(c.x, c.y, c.z)
            return ReticleHit(
                position: p,
                distanceM: Double(simd_distance(p, camPos)),
                confidence: centerConf ?? 1,
                isHorizontal: hit.targetAlignment == .horizontal
            )
        }

        // Direct LiDAR center-pixel fallback when no plane is fitted yet.
        if let depthMap = frame.sceneDepth?.depthMap, let z = Self.centerDepth(depthMap), z > 0.08, z < 10.0 {
            let col2 = frame.camera.transform.columns.2
            let fwd = simd_normalize(-SIMD3<Float>(col2.x, col2.y, col2.z))
            let p = camPos + fwd * z
            return ReticleHit(
                position: p,
                distanceM: Double(z),
                confidence: centerConf ?? 1,
                isHorizontal: false
            )
        }
        return nil
    }

    private func buildSurveySnapshotOnQueue(camera: ARCamera?) -> SurveySnapshot {
        let (orientation, customViewport, imperial) = stateLock.withLockUnchecked {
            ($0.orientation, $0.surveyViewportSize, $0.surveyUseImperial)
        }

        var projected = surveyPoints
        var roomToPicture: simd_float4x4?
        if let camera {
            let rotDeg = TurnMath.backRotation(interfaceOrientation: orientation)
            let imgRes = camera.imageResolution
            let defaultVP = (rotDeg == 90 || rotDeg == 270)
                ? CGSize(width: max(1, imgRes.height), height: max(1, imgRes.width))
                : CGSize(width: max(1, imgRes.width), height: max(1, imgRes.height))
            let vp = customViewport ?? defaultVP
            let w2c = simd_inverse(camera.transform)
            if filmSurveyLiveOnQueue && surveyFloorY != nil {
                let view, projection: simd_float4x4
                if #available(iOS 27.0, *), ShippedAPI.viewRotationAngle {
                    view = camera.viewMatrix(viewRotationAngle: CGFloat(rotDeg))
                    projection = camera.projectionMatrix(viewRotationAngle: CGFloat(rotDeg), viewportSize: vp, zNear: 0.02, zFar: 0)
                } else {
                    view = camera.viewMatrix(for: orientation)
                    projection = camera.projectionMatrix(for: orientation, viewportSize: vp, zNear: 0.02, zFar: 0)
                }
                roomToPicture = ARSceneExtras.roomToPicture(view: view, projection: projection)
            }

            for i in projected.indices {
                let p = projected[i].position
                let camPt = w2c * SIMD4<Float>(p.x, p.y, p.z, 1.0)
                guard camPt.z < -0.02 else {
                    projected[i].screenPoint = nil
                    continue
                }
                let sp: CGPoint
                if #available(iOS 27.0, *), ShippedAPI.viewRotationAngle {
                    sp = camera.projectPoint(p, viewRotationAngle: CGFloat(rotDeg), viewportSize: vp)
                } else {
                    sp = camera.projectPoint(p, orientation: orientation, viewportSize: vp)
                }
                let nx = sp.x / vp.width
                let ny = sp.y / vp.height
                if nx.isFinite, ny.isFinite, nx >= 0, nx <= 1, ny >= 0, ny <= 1 {
                    projected[i].screenPoint = CGPoint(x: nx, y: ny)
                } else {
                    projected[i].screenPoint = nil
                }
            }
        }

        var total = 0.0
        var lastSeg: Double?
        if projected.count >= 2 {
            for i in 1..<projected.count {
                let d = Double(simd_distance(projected[i - 1].position, projected[i].position))
                if d.isFinite {
                    total += d
                    lastSeg = d
                }
            }
        }
        let area = Self.horizontalPolygonAreaM2(projected.map(\.position))
        let camY = camera?.transform.columns.3.y ?? latestCameraPos?.y
        let camHeight: Double? = {
            guard let fy = surveyFloorY, let cy = camY else { return nil }
            let h = Double(cy - fy)
            return h.isFinite ? h : nil
        }()

        return SurveySnapshot(
            active: currentPurpose == .survey || filmSurveyLiveOnQueue,
            points: projected,
            roomToPicture: roomToPicture,
            floorY: surveyFloorY,
            cameraHeightM: camHeight,
            reticleDistanceM: latestReticleHit?.distanceM,
            reticleHitValid: latestReticleHit != nil,
            totalPathM: total,
            lastSegmentM: lastSeg,
            polygonAreaM2: area,
            useImperial: imperial
        )
    }

    // MARK: - Scan Coverage, Cancellable Lamp Dips & Sharp Keyframes

    private func updateScanCoverageAndLamps(run: ScanRun, frame: ARFrame, tHost: Double) {
        let z = frame.camera.transform.columns.2
        let rawAhead = -SIMD3<Float>(z.x, z.y, z.z)
        let len = simd_length(rawAhead)
        guard len > 1e-4 else { return }
        let ahead = rawAhead / len
        let pitch = asinf(max(-1.0, min(1.0, ahead.y)))

        if abs(pitch) < 0.8 {
            let rawBin = Int((atan2f(ahead.x, ahead.z) + .pi) / (.pi / 4.0))
            let bin = ((rawBin % 8) + 8) % 8
            run.sides.insert(bin)
        }
        if pitch > 0.7 { run.lookedUp = true }
        if pitch < -0.7 { run.lookedDown = true }

        if currentSetup.scan.lamps,
           scanBaseExposure != nil,
           !dipping,
           tHost >= dipCooldownUntilHost,
           run.lamps.count < Self.maxLampBrackets,
           run.lamps.allSatisfy({ simd_dot($0, ahead) < 0.906 }) { // > ~25° apart
            dipping = true
            run.lamps.append(ahead)
            scheduleLampDipOnQueue(for: run)
        }

        if run.sides.count == 8, run.lookedUp, run.lookedDown, !dipping, !run.covered {
            run.covered = true
            onCovered?()
        }
    }

    private func holdScanExposureOnQueue() {
        guard let d = primaryCamera, d.isExposureModeSupported(.custom) else {
            scanBaseExposure = nil
            return
        }
        guard (try? d.lockForConfiguration()) != nil else {
            scanBaseExposure = nil
            return
        }
        defer { d.unlockForConfiguration() }

        let fmt = d.activeFormat
        guard d.exposureDuration.isNumeric,
              d.exposureDuration.seconds.isFinite,
              d.exposureDuration.seconds > 0,
              d.iso.isFinite,
              d.iso > 0,
              fmt.minExposureDuration.isNumeric,
              fmt.minExposureDuration.seconds.isFinite,
              fmt.minISO.isFinite,
              fmt.maxISO.isFinite,
              fmt.maxISO > 0 else {
            scanBaseExposure = nil
            return
        }
        let curDur = max(d.exposureDuration.seconds, fmt.minExposureDuration.seconds)
        let curISO = min(max(d.iso, fmt.minISO), fmt.maxISO)
        let light = curDur * Double(curISO)
        let maxISOD = Double(max(fmt.maxISO, 1))
        // Only shorten shutter toward 1/120 s when ISO headroom preserves total exposure (EV).
        let targetTime = min(curDur, max(1.0 / 120.0, light / maxISOD))
        var clampedDur = Self.clampDuration(targetTime, format: fmt)
        if light / max(clampedDur.seconds, 1e-9) > maxISOD {
            clampedDur = Self.clampDuration(light / maxISOD, format: fmt)
        }
        let rawISO = light / max(clampedDur.seconds, 1e-9)
        guard rawISO.isFinite else {
            scanBaseExposure = nil
            return
        }
        let clampedISO = min(max(Float(rawISO), fmt.minISO), fmt.maxISO)

        if d.isWhiteBalanceModeSupported(.locked) {
            softLeaf("ar.scanLockWB") { d.whiteBalanceMode = .locked }
        }
        let ok = softLeaf("ar.scanHoldExp") {
            d.setExposureModeCustom(duration: clampedDur, iso: clampedISO, completionHandler: nil)
        }
        scanBaseExposure = ok ? (clampedDur.seconds, clampedISO) : nil
    }

    private func scheduleLampDipOnQueue(for run: ScanRun) {
        cancelDipWorkItemsOnQueue()
        guard let base = scanBaseExposure else {
            dipping = false
            return
        }
        dipping = true
        let gen = dipGeneration
        let schedule = Self.lampSteps + [1.0] // 1/16×, 1/256×, back to 1×
        for (idx, divisor) in schedule.enumerated() {
            let item = DispatchWorkItem { [weak self, weak run] in
                guard let self, let run,
                      self.dipGeneration == gen,
                      self.scanRun === run, self.currentPurpose == .scan else { return }
                self.applyClampedExposureOnQueue(durationS: base.time / divisor, iso: base.iso)
            }
            dipWorkItems.append(item)
            queue.asyncAfter(deadline: .now() + Double(idx) * 0.06, execute: item)
        }

        let doneItem = DispatchWorkItem { [weak self] in
            guard let self, self.dipGeneration == gen else { return }
            self.dipping = false
            self.dipCooldownUntilHost = ClockSync.hostTimeNow() + 0.15
            self.dipWorkItems.removeAll()
        }
        dipWorkItems.append(doneItem)
        queue.asyncAfter(deadline: .now() + 0.50, execute: doneItem)
    }

    private func applyClampedExposureOnQueue(durationS: Double, iso: Float) {
        guard let d = primaryCamera, d.isExposureModeSupported(.custom) else { return }
        guard (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }

        let fmt = d.activeFormat
        let clampedDur = Self.clampDuration(durationS, format: fmt)
        let clampedISO = min(max(iso.isFinite ? iso : fmt.minISO, fmt.minISO), fmt.maxISO)
        softLeaf("ar.lampDip") {
            d.setExposureModeCustom(duration: clampedDur, iso: clampedISO, completionHandler: nil)
        }
    }

    private func cancelDipWorkItemsOnQueue() {
        dipGeneration &+= 1
        for item in dipWorkItems { item.cancel() }
        dipWorkItems.removeAll()
        dipping = false
    }

    private func cancelScheduledWorkOnQueue() {
        cancelDipWorkItemsOnQueue()
        chirpWorkItem?.cancel()
        chirpWorkItem = nil
        logWatchdogItem?.cancel()
        logWatchdogItem = nil
    }

    private func considerKeyframe(run: ScanRun, frame: ARFrame, writtenIndex: Int, tHost: Double, iso: Int) {
        guard run.saveKeyframes || run.wantVertexColor else { return }
        guard run.nextKeyframeIndex < Self.maxSavedKeyframes else { return }
        // Strictly skip lamp-bracketing dip frames and their settling tail.
        guard !dipping, tHost >= dipCooldownUntilHost else { return }
        // Bound retained CVPixelBuffers so ARKit's camera pool never starves.
        guard inFlightKeyframes.withLock({ $0 < 2 }) else { return }

        let c2w = frame.camera.transform
        let pos = SIMD3<Float>(c2w.columns.3.x, c2w.columns.3.y, c2w.columns.3.z)
        let fwd = simd_normalize(-SIMD3<Float>(c2w.columns.2.x, c2w.columns.2.y, c2w.columns.2.z))

        let minSpacing = max(0.02, currentSetup.scan.keyframeMinSpacingM)
        let minAngle = max(1.0, currentSetup.scan.keyframeMinAngleDeg)
        var forceAccept = false

        let turning = sensorEngine.turning(at: tHost)
        if let lastPos = run.lastKeyframePos, let lastFwd = run.lastKeyframeFwd {
            let dist = Double(simd_distance(pos, lastPos))
            let cosA = min(max(simd_dot(fwd, lastFwd), -1.0), 1.0)
            let angleDeg = Double(acosf(cosA)) * 180.0 / .pi
            guard dist >= minSpacing || angleDeg >= minAngle else { return }
            // Allow low-texture walls through once the user has moved well past the threshold.
            forceAccept = (dist >= minSpacing * 2.5) || (angleDeg >= minAngle * 2.5) || (tHost - run.lastKeyframeHost > 2.0)
        } else if let t0 = run.firstTHost, tHost - t0 >= 2.0, turning <= 1.8 {
            // Ensure dim or smooth low-texture scenes still capture an initial keyframe after a short grace period.
            forceAccept = true
        }

        // Skip rapid whips unless far past spacing.
        if !forceAccept, turning > 1.8 { return }

        let pb = frame.capturedImage
        let (luma, lw, lh) = Self.downsampleLuma(pb, maxWidth: 240)
        guard lw >= 8, lh >= 8 else { return }
        let sharpness = COLMAPExporter.laplacianVariance(luma: luma, width: lw, height: lh)

        if run.runningSharpness <= 0 {
            run.runningSharpness = sharpness
        } else {
            run.runningSharpness = run.runningSharpness * 0.85 + sharpness * 0.15
        }
        let minSharp = max(12.0, run.runningSharpness * 0.45)
        if !forceAccept, sharpness < minSharp { return }

        // Copy capturedImage into an app-owned CVPixelBuffer synchronously so ARKit's camera buffer pool
        // is never retained across software CIContext JPEG encoding and atomic disk writes.
        guard let pbCopy = Self.copyPixelBuffer(pb) else { return }

        let kfIndex = run.nextKeyframeIndex
        run.nextKeyframeIndex += 1
        run.lastKeyframePos = pos
        run.lastKeyframeFwd = fwd
        run.lastKeyframeHost = tHost

        let imgW = CVPixelBufferGetWidth(pbCopy)
        let imgH = CVPixelBufferGetHeight(pbCopy)
        let intrinsics = frame.camera.intrinsics
        let expS = frame.camera.exposureDuration
        let keepColor = run.wantVertexColor
        let saveJPEG = run.saveKeyframes
        let kfDir = run.keyframesDir

        // Copy downsampled depth + confidence synchronously (tiny ~128×96) so ARFrame is never retained.
        let depthSnap: (w: Int, h: Int, depth: [Float], conf: [UInt8]) = keepColor
            ? Self.copyDownsampledDepth(frame.sceneDepth?.depthMap, confidence: frame.sceneDepth?.confidenceMap, maxWidth: 128)
            : (0, 0, [], [])

        inFlightKeyframes.withLock { $0 += 1 }
        let ciCtx = self.ciContext
        keyframeQueue.async { [weak self, weak run] in
            defer { self?.inFlightKeyframes.withLock { $0 = max(0, $0 - 1) } }
            guard let run else { return }

            let ci = CIImage(cvPixelBuffer: pbCopy)
            let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let filename = String(format: "frame_%04d.jpg", kfIndex)

            var wroteFile = false
            if saveJPEG {
                let opts: [CIImageRepresentationOption: Any] = [
                    CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.90,
                ]
                if let jpeg = ciCtx.jpegRepresentation(of: ci, colorSpace: srgb, options: opts) {
                    do {
                        try jpeg.write(to: kfDir.appending(path: filename), options: .atomic)
                        wroteFile = true
                    } catch {
                        AppLogger.warn("arscan", "keyframe write failed (\(filename)): \(error.localizedDescription)")
                    }
                }
            }

            var sample: KeyframeSample?
            if keepColor {
                let tw = min(480, imgW)
                let th = max(1, Int((Double(imgH) * Double(tw) / Double(max(1, imgW))).rounded()))
                let scaled = ci.transformed(by: CGAffineTransform(
                    scaleX: CGFloat(tw) / CGFloat(max(1, imgW)),
                    y: CGFloat(th) / CGFloat(max(1, imgH))
                ))
                var rgba = [UInt8](repeating: 0, count: tw * th * 4)
                rgba.withUnsafeMutableBytes { raw in
                    guard let ptr = raw.baseAddress else { return }
                    ciCtx.render(
                        scaled,
                        toBitmap: ptr,
                        rowBytes: tw * 4,
                        bounds: CGRect(x: 0, y: 0, width: tw, height: th),
                        format: .RGBA8,
                        colorSpace: srgb
                    )
                }
                var rgb = [UInt8](repeating: 0, count: tw * th * 3)
                for i in 0..<(tw * th) {
                    rgb[i * 3] = rgba[i * 4]
                    rgb[i * 3 + 1] = rgba[i * 4 + 1]
                    rgb[i * 3 + 2] = rgba[i * 4 + 2]
                }
                sample = KeyframeSample(
                    index: kfIndex,
                    frameIndex: writtenIndex,
                    tHost: tHost,
                    imageWidth: imgW,
                    imageHeight: imgH,
                    intrinsics: intrinsics,
                    cameraToWorld: c2w,
                    sharpness: sharpness,
                    rgbWidth: tw,
                    rgbHeight: th,
                    rgb: rgb,
                    depthWidth: depthSnap.w,
                    depthHeight: depthSnap.h,
                    depth: depthSnap.depth,
                    confidence: depthSnap.conf
                )
            }

            let cols = [c2w.columns.0, c2w.columns.1, c2w.columns.2, c2w.columns.3]
            let xfArray: [Double] = cols.flatMap { [Double($0.x), Double($0.y), Double($0.z), Double($0.w)] }
            let meta: [String: Any] = [
                "index": kfIndex,
                "file": filename,
                "frame": writtenIndex,
                "t_host": SafeJSON.finite(tHost),
                "width": imgW,
                "height": imgH,
                "sharpness": SafeJSON.finite(sharpness),
                "exposure_s": SafeJSON.finite(expS),
                "iso": iso,
                "fx": SafeJSON.finite(Double(intrinsics.columns.0.x)),
                "fy": SafeJSON.finite(Double(intrinsics.columns.1.y)),
                "cx": SafeJSON.finite(Double(intrinsics.columns.2.x)),
                "cy": SafeJSON.finite(Double(intrinsics.columns.2.y)),
                "tracking": 2,
                "transform": xfArray,
            ]

            run.kfLock.withLock {
                if wroteFile { run.keyframeMeta.append(meta) }
                if let sample {
                    run.colorKeyframes.append(sample)
                    if run.colorKeyframes.count > Self.maxInMemoryColorKeyframes {
                        Self.evictRedundantColorKeyframe(&run.colorKeyframes)
                    }
                }
            }
        }
    }

    // MARK: - Film Color Space & Exposure (Session-Only Fallback, NO UserDefaults Kill-Switch)

    private func requestFilmColorSpaceIfNeeded() {
        guard !triedColorRequest, currentPurpose == .film else { return }
        guard let d = primaryLens ?? primaryCamera else { return }
        primaryLens = d
        triedColorRequest = true

        var didSwitchFormat = false
        defer {
            applyFilmLightOnQueue(forceReconfigureFollow: didSwitchFormat)
            if didSwitchFormat, flickerAnalyzer?.isActive == true {
                applyFlickerSignalOnQueue(true)
            }
        }

        let wanted: AVCaptureColorSpace?
        switch currentSetup.back.colour {
        case .log2:
            if !disabledLog2ForSession { wanted = .appleLog2 }
            else if !disabledLogForSession { wanted = .appleLog }
            else if !disabledHLGForSession { wanted = .HLG_BT2020 }
            else { wanted = nil }
        case .log:
            if !disabledLogForSession { wanted = .appleLog }
            else if !disabledHLGForSession { wanted = .HLG_BT2020 }
            else { wanted = nil }
        case .hlg:
            wanted = !disabledHLGForSession ? .HLG_BT2020 : nil
        case .normal:
            wanted = nil
        }
        guard let target = wanted else { return }
        let targetSpace = Self.mapCaptureColorSpace(target)
        guard latestColorDesc.space != targetSpace else { return }

        let active = d.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(active.formatDescription)
        let fps = configuredFPS > 0 ? configuredFPS : currentSetup.back.fps

        // Try exact target, preserving HLG fallback when Log 1 is disabled for this session.
        let hlgFallback: [AVCaptureColorSpace] = disabledHLGForSession ? [] : [.HLG_BT2020]
        let candidates: [AVCaptureColorSpace]
        switch target {
        case .appleLog2:
            candidates = [.appleLog2] + (disabledLogForSession ? [] : [.appleLog]) + hlgFallback
        case .appleLog:
            candidates = [.appleLog] + hlgFallback
        default:
            candidates = [target]
        }

        // Only request Apple Log / Log 2 when ARKit itself advertises it in `supportedVideoFormats`.
        // On iPhone 18 Pro (iOS 27.3), ARKit exposes only .sRGB (0) and .HLG_BT2020 (2); swapping
        // `d.activeFormat` to an x422 twin behind ARKit's back forces a disruptive sensor mode-switch
        // while ARKit still delivers hlg_bt2020.
        let arAdvertisedSpaces = Set(
            ARWorldTrackingConfiguration.supportedVideoFormats
                .filter { $0.captureDeviceType == .builtInWideAngleCamera }
                .map(\.defaultColorSpace)
        )
        var chosen: (format: AVCaptureDevice.Format, space: AVCaptureColorSpace)?
        for cs in candidates {
            if (cs == .appleLog || cs == .appleLog2), !arAdvertisedSpaces.contains(cs) {
                continue
            }
            if Self.mapCaptureColorSpace(cs) == latestColorDesc.space {
                // Already streaming the best ARKit-supported color space; skip redundant reconfiguration.
                return
            }
            if active.supportedColorSpaces.contains(cs) {
                chosen = (active, cs)
                break
            }
            if let twin = d.formats.first(where: { f in
                let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return s.width == dims.width && s.height == dims.height
                    && f.supportedColorSpaces.contains(cs)
                    && abs(f.videoFieldOfView - active.videoFieldOfView) < 0.5
                    && f.isVideoBinned == active.isVideoBinned
                    && (!active.isMultiCamSupported || f.isMultiCamSupported)
                    && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate + 0.1 >= fps && $0.minFrameRate - 0.1 <= fps }
            }) {
                chosen = (twin, cs)
                break
            }
        }

        guard let (twin, cs) = chosen else {
            AppLogger.info("arscan", "tracking camera has no \(targetSpace.rawValue) at \(dims.width)x\(dims.height)")
            return
        }
        guard (try? d.lockForConfiguration()) != nil else { return }
        func applyFrameDurations(min prevMin: CMTime, max prevMax: CMTime, format: AVCaptureDevice.Format) {
            let ranges = format.videoSupportedFrameRateRanges
            let canMin = prevMin.isNumeric && ranges.contains(where: {
                CMTimeCompare(prevMin, $0.minFrameDuration) >= 0 && CMTimeCompare(prevMin, $0.maxFrameDuration) <= 0
            })
            let canMax = prevMax.isNumeric && ranges.contains(where: {
                CMTimeCompare(prevMax, $0.minFrameDuration) >= 0 && CMTimeCompare(prevMax, $0.maxFrameDuration) <= 0
            })
            let curMax = d.activeVideoMaxFrameDuration
            // Order min/max updates so activeVideoMinFrameDuration never transiently exceeds activeVideoMaxFrameDuration.
            if canMin, canMax, CMTimeCompare(prevMin, prevMax) <= 0 {
                if curMax.isNumeric, CMTimeCompare(prevMin, curMax) > 0 {
                    softLeaf("ar.setMaxDur") { d.activeVideoMaxFrameDuration = prevMax }
                    softLeaf("ar.setMinDur") { d.activeVideoMinFrameDuration = prevMin }
                } else {
                    softLeaf("ar.setMinDur") { d.activeVideoMinFrameDuration = prevMin }
                    softLeaf("ar.setMaxDur") { d.activeVideoMaxFrameDuration = prevMax }
                }
            } else if canMin, !curMax.isNumeric || CMTimeCompare(prevMin, curMax) <= 0 {
                softLeaf("ar.setMinDur") { d.activeVideoMinFrameDuration = prevMin }
            } else if canMax {
                let curMin = d.activeVideoMinFrameDuration
                if !curMin.isNumeric || CMTimeCompare(prevMax, curMin) >= 0 {
                    softLeaf("ar.setMaxDur") { d.activeVideoMaxFrameDuration = prevMax }
                }
            }
        }
        var ok = true
        do {
            defer { d.unlockForConfiguration() }
            let prevMin = d.activeVideoMinFrameDuration
            let prevMax = d.activeVideoMaxFrameDuration
            var switched = false
            if twin != active {
                ok = softLeaf("ar.setFormat") { d.activeFormat = twin }
                if ok {
                    switched = true
                    applyFrameDurations(min: prevMin, max: prevMax, format: twin)
                }
            }
            if ok {
                ok = softLeaf("ar.setColorSpace") { d.activeColorSpace = cs }
                if !ok, switched {
                    let reverted = softLeaf("ar.revertFormat") { d.activeFormat = active }
                    if reverted {
                        applyFrameDurations(min: prevMin, max: prevMax, format: active)
                    } else {
                        didSwitchFormat = true
                    }
                } else if ok, switched {
                    didSwitchFormat = true
                }
            }
        }

        let chosenSpace = Self.mapCaptureColorSpace(cs)
        let actualCS = d.activeColorSpace
        AppLogger.info("arscan", "requested \(chosenSpace.rawValue) on tracking camera (sameFmt=\(twin == active), ok=\(ok), actual=\(actualCS.rawValue))")
        if ok, actualCS == cs, chosenSpace != latestColorDesc.space {
            pendingColorSpace = chosenSpace
            pendingColorSpaceDeadline = ClockSync.hostTimeNow() + 0.6
        }
        if ok, cs != target {
            let note = "Live tracking using \(chosenSpace.rawValue) (\(targetSpace.rawValue) unsupported here)"
            stateLock.withLockUnchecked { $0.fallbackNote = note }
            onFallbackNote?(note)
        }

        if ok && (cs == .appleLog || cs == .appleLog2 || cs == .HLG_BT2020 || twin != active) {
            let gen = openGeneration
            logWatchdogItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self,
                      self.openGeneration == gen,
                      self.currentPurpose == .film,
                      self.filmRun == nil else { return }
                if ClockSync.hostTimeNow() - self.lastFrameSeenHost > 0.7 {
                    self.triggerSessionLogFallback(reason: "no frames after switching to \(chosenSpace.rawValue)", failedSpace: chosenSpace)
                }
            }
            logWatchdogItem = item
            queue.asyncAfter(deadline: .now() + 1.0, execute: item)
        }
    }

    private func disableColorSpaceForSession(_ failedSpace: ColorDescriptor.Space) {
        switch failedSpace {
        case .appleLog2:
            disabledLog2ForSession = true
        case .appleLog:
            disabledLogForSession = true
            if currentSetup.back.colour == .log2 { disabledLog2ForSession = true }
        default:
            // An sRGB format can still have videoHDRAllowed enabled for a Log/HLG request.
            guard failedSpace == .hlgBT2020 || currentSetup.back.colour != .normal else { return }
            disabledHLGForSession = true
            if currentSetup.back.colour == .log || currentSetup.back.colour == .log2 {
                disabledLogForSession = true
            }
            if currentSetup.back.colour == .log2 { disabledLog2ForSession = true }
        }
    }

    private func triggerSessionLogFallback(reason: String, failedSpace: ColorDescriptor.Space) {
        guard currentPurpose == .film, filmRun == nil, !needsSessionRecreation else { return }
        disableColorSpaceForSession(failedSpace)
        AppLogger.warn("arscan", "session-only color fallback: \(reason)")
        // Restarting invalidates shared world space!
        sessionRunningUnpaused = false
        spaceWasResetOrPaused = true
        stateLock.withLockUnchecked { s in
            s.didKeepSpace = false
            s.isLive = false
        }
        onSpaceReset?()
        _ = runConfigurationOnQueue(purpose: .film, setup: currentSetup, keepSpace: false)
    }

    private func applyFilmLightOnQueue(forceReconfigureFollow: Bool = false) {
        guard currentPurpose == .film, filmRun == nil, let d = primaryLens ?? primaryCamera else { return }
        let l = currentSetup.light
        let fps = configuredFPS > 0 ? configuredFPS : currentSetup.back.fps
        let shutter = l.seconds(fps)
        if l.way == .hand {
            exposure.stopFollow()
        } else if forceReconfigureFollow || !exposure.fits(shortest: shutter, longest: shutter, aperture: l.aperture) {
            exposure.configureFollow(device: d, shortest: shutter, longest: shutter, aperture: l.aperture)
        }
        exposure.apply(light: l, to: d, fps: fps, controlExposure: l.way == .hand)
    }

    private func emitFilmReading(
        lens: AVCaptureDevice?,
        frame: ARFrame,
        desc: ColorDescriptor,
        width: Int,
        height: Int,
        depthMap: CVPixelBuffer?
    ) {
        let wb = lens.map { ExposureController.temperatureAndTint(for: $0) }
            ?? (kelvin: Double(frame.lightEstimate?.ambientColorTemperature ?? 5600), tint: 0, gains: SIMD3<Float>(1, 1, 1))
        let focusPt = stateLock.withLockUnchecked { $0.focusPoint }
        let focus = LensCalibrationEngine.estimateFocusDistanceM(
            lensPosition: lens?.lensPosition ?? 0,
            minFocusDistanceMM: lens?.minimumFocusDistance ?? 0,
            depthBuffer: depthMap,
            focusPoint: focusPt
        )
        let lensRole = lens.map { GearDiscovery.canonicalLensName(for: $0.deviceType) } ?? "wide"
        let ro = LensCalibrationEngine.readoutProfile(role: lensRole, width: width, fps: configuredFPS)
        let reading = CameraReading(
            iso: Double(lens?.iso ?? Float(Self.extractExifISO(frame))),
            exposureSeconds: frame.camera.exposureDuration,
            aperture: Double(lens?.lensAperture ?? 1.6),
            lensPosition: Double(lens?.lensPosition ?? 0),
            focusDistanceM: focus.metres,
            focusDistanceSource: focus.source,
            kelvin: wb.kelvin,
            tint: wb.tint,
            wbGains: wb.gains,
            evOffset: Double(frame.camera.exposureOffset),
            aeLocked: lens.map { $0.exposureMode == .locked || ($0.exposureMode == .custom && !exposure.isFollowing) } ?? false,
            awbLocked: lens.map { $0.whiteBalanceMode == .locked } ?? false,
            afLocked: lens.map { $0.focusMode == .locked } ?? false,
            focalLength35mm: Double(lens?.nominalFocalLengthIn35mmFilm ?? 24),
            activeStabilization: 0,
            resolution: CGSize(width: width, height: height),
            fps: configuredFPS,
            colorSpace: desc.space,
            range: desc.range,
            bitDepth: desc.bitDepth,
            chromaSubsampling: desc.chromaSubsampling,
            readoutMs: ro.seconds.map { $0 * 1000.0 },
            readoutAxis: ro.axis,
            readoutSource: ro.source
        )
        if let lens {
            let mapped = Self.mapSystemPressure(lens.systemPressureState)
            stateLock.withLockUnchecked { s in
                s.latestReading = reading
                s.latestPressure = mapped
            }
        } else {
            stateLock.withLockUnchecked { $0.latestReading = reading }
        }
        onReading?(reading)
    }

    private func emitTrackingIfNeeded(code: Int, reason: String, tHost: Double) {
        if code == 2 {
            stateLock.withLockUnchecked { $0.isFirm = true }
        }
        if code != lastTrackingCode || reason != lastTrackingReason || tHost - lastTrackingEmitHost > 1.0 {
            lastTrackingCode = code
            lastTrackingReason = reason
            lastTrackingEmitHost = tHost
            onTrackingState?(code, reason)
        }
    }

    // MARK: - Mesh Extraction & Depth-Occluded Vertex-Color Projection

    /// Extracts world-space vertices, normals, triangle indices (safely supporting BOTH `bytesPerIndex == 2`
    /// `UInt16` and `bytesPerIndex == 4` `UInt32`), and per-face `ARMeshClassification` from `ARMeshAnchor`s.
    static func extractMesh(from anchors: [ARMeshAnchor]) -> MeshData {
        var mesh = MeshData()
        guard !anchors.isEmpty else { return mesh }

        var totalV = 0
        var totalF = 0
        for a in anchors {
            totalV += a.geometry.vertices.count
            totalF += a.geometry.faces.count
        }
        mesh.vertices.reserveCapacity(totalV)
        mesh.normals.reserveCapacity(totalV)
        mesh.indices.reserveCapacity(totalF * 3)
        mesh.faceClasses.reserveCapacity(totalF)

        var anyClassification = false

        for anchor in anchors {
            let geom = anchor.geometry
            let vSrc = geom.vertices
            let nSrc = geom.normals
            let faces = geom.faces
            guard vSrc.count > 0, faces.indexCountPerPrimitive == 3 else { continue }
            guard faces.bytesPerIndex == 2 || faces.bytesPerIndex == 4 else {
                AppLogger.warn("arscan", "unsupported ARGeometryElement.bytesPerIndex=\(faces.bytesPerIndex)")
                continue
            }

            let vBuf = vSrc.buffer.contents()
            let vLen = vSrc.buffer.length
            let nBuf = nSrc.buffer.contents()
            let nLen = nSrc.buffer.length
            let hasNormals = nSrc.count == vSrc.count

            let xf = anchor.transform
            let rot = simd_float3x3(columns: (
                SIMD3<Float>(xf.columns.0.x, xf.columns.0.y, xf.columns.0.z),
                SIMD3<Float>(xf.columns.1.x, xf.columns.1.y, xf.columns.1.z),
                SIMD3<Float>(xf.columns.2.x, xf.columns.2.y, xf.columns.2.z)
            ))

            let baseIndex = UInt32(mesh.vertices.count)
            var addedVerts = 0
            for i in 0..<vSrc.count {
                let off = vSrc.offset + vSrc.stride * i
                guard off >= 0, off + 12 <= vLen else { break }
                let lx = vBuf.loadUnaligned(fromByteOffset: off, as: Float.self)
                let ly = vBuf.loadUnaligned(fromByteOffset: off + 4, as: Float.self)
                let lz = vBuf.loadUnaligned(fromByteOffset: off + 8, as: Float.self)
                let wp = xf * SIMD4<Float>(lx, ly, lz, 1.0)
                mesh.vertices.append(SIMD3<Float>(
                    SafeJSON.finite(wp.x),
                    SafeJSON.finite(wp.y),
                    SafeJSON.finite(wp.z)
                ))

                if hasNormals {
                    let nOff = nSrc.offset + nSrc.stride * i
                    if nOff >= 0, nOff + 12 <= nLen {
                        let nx = nBuf.loadUnaligned(fromByteOffset: nOff, as: Float.self)
                        let ny = nBuf.loadUnaligned(fromByteOffset: nOff + 4, as: Float.self)
                        let nz = nBuf.loadUnaligned(fromByteOffset: nOff + 8, as: Float.self)
                        let wn = rot * SIMD3<Float>(nx, ny, nz)
                        let l = simd_length(wn)
                        mesh.normals.append((l.isFinite && l > 1e-6) ? wn / l : SIMD3<Float>(0, 1, 0))
                    } else {
                        mesh.normals.append(SIMD3<Float>(0, 1, 0))
                    }
                } else {
                    mesh.normals.append(SIMD3<Float>(0, 1, 0))
                }
                addedVerts += 1
            }

            let fBuf = faces.buffer.contents()
            let fLen = faces.buffer.length
            let bpi = faces.bytesPerIndex
            let bytesPerFace = 3 * bpi
            let clsSrc = geom.classification
            let clsBuf = clsSrc?.buffer.contents()
            let clsLen = clsSrc?.buffer.length ?? 0
            if clsSrc != nil { anyClassification = true }

            for i in 0..<faces.count {
                let off = i * bytesPerFace
                guard off + bytesPerFace <= fLen else { break }
                let i0: UInt32
                let i1: UInt32
                let i2: UInt32
                if bpi == 2 {
                    i0 = UInt32(fBuf.loadUnaligned(fromByteOffset: off, as: UInt16.self))
                    i1 = UInt32(fBuf.loadUnaligned(fromByteOffset: off + 2, as: UInt16.self))
                    i2 = UInt32(fBuf.loadUnaligned(fromByteOffset: off + 4, as: UInt16.self))
                } else {
                    i0 = fBuf.loadUnaligned(fromByteOffset: off, as: UInt32.self)
                    i1 = fBuf.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self)
                    i2 = fBuf.loadUnaligned(fromByteOffset: off + 8, as: UInt32.self)
                }
                guard Int(i0) < addedVerts, Int(i1) < addedVerts, Int(i2) < addedVerts else { continue }
                mesh.indices.append(baseIndex + i0)
                mesh.indices.append(baseIndex + i1)
                mesh.indices.append(baseIndex + i2)

                var cls: UInt8 = 0
                if let clsSrc, let clsBuf, i < clsSrc.count {
                    let stride = max(1, clsSrc.stride)
                    let cOff = clsSrc.offset + stride * i
                    if cOff >= 0, cOff < clsLen {
                        let raw = clsBuf.load(fromByteOffset: cOff, as: UInt8.self)
                        cls = raw <= 7 ? raw : 0
                    }
                }
                mesh.faceClasses.append(cls)
            }
        }

        if !anyClassification {
            mesh.faceClasses.removeAll()
        }
        return mesh
    }

    /// Projects sRGB colors from captured keyframes onto `mesh.vertices` with a depth occlusion test
    /// and normal-facing weight `max(0, dot(n, -viewDir))`, blending in linear space.
    static func projectVertexColors(mesh: inout MeshData, keyframes: [KeyframeSample]) {
        let vCount = mesh.vertices.count
        guard vCount > 0, !keyframes.isEmpty else { return }

        // 256-entry sRGB -> linear LUT for fast, gamma-correct blending.
        var toLinear = [Float](repeating: 0, count: 256)
        for i in 0..<256 { toLinear[i] = ColorScience.sRGBToLinear(Float(i) / 255.0) }

        struct PrepKF {
            let kf: KeyframeSample
            let w2c: simd_float4x4
            let camPos: SIMD3<Float>
            let fx: Float
            let fy: Float
            let cx: Float
            let cy: Float
            let invImgW: Float
            let invImgH: Float
            let sharpW: Float
        }

        let maxSharp = max(1.0, keyframes.map(\.sharpness).max() ?? 1.0)
        let prepped: [PrepKF] = keyframes.compactMap { kf in
            guard kf.imageWidth > 0, kf.imageHeight > 0,
                  kf.rgbWidth > 0, kf.rgbHeight > 0,
                  kf.rgb.count == kf.rgbWidth * kf.rgbHeight * 3 else { return nil }
            let c = kf.cameraToWorld.columns.3
            let sw = Float(0.5 + 0.5 * min(1.0, max(0.0, kf.sharpness / maxSharp)))
            return PrepKF(
                kf: kf,
                w2c: simd_inverse(kf.cameraToWorld),
                camPos: SIMD3<Float>(c.x, c.y, c.z),
                fx: kf.intrinsics.columns.0.x,
                fy: kf.intrinsics.columns.1.y,
                cx: kf.intrinsics.columns.2.x,
                cy: kf.intrinsics.columns.2.y,
                invImgW: 1.0 / Float(kf.imageWidth),
                invImgH: 1.0 / Float(kf.imageHeight),
                sharpW: sw
            )
        }
        guard !prepped.isEmpty else { return }

        let hasNormals = mesh.normals.count == vCount
        var colors = [SIMD3<UInt8>](repeating: SIMD3<UInt8>(148, 148, 148), count: vCount)
        var confOut = [UInt8](repeating: 0, count: vCount)

        for i in 0..<vCount {
            let vw = mesh.vertices[i]
            let nw = hasNormals ? mesh.normals[i] : SIMD3<Float>(0, 1, 0)
            var accR: Float = 0
            var accG: Float = 0
            var accB: Float = 0
            var accW: Float = 0
            var bestConf: UInt8 = 0

            for p in prepped {
                let toV = vw - p.camPos
                let distSq = simd_length_squared(toV)
                if distSq < 0.0025 || distSq > 100.0 { continue }
                let viewDir = toV / sqrtf(distSq)
                let facing = max(0.0, simd_dot(nw, -viewDir))
                if facing <= 0.08 { continue }

                let vc = p.w2c * SIMD4<Float>(vw.x, vw.y, vw.z, 1.0)
                let z = -vc.z
                if z <= 0.08 { continue }
                let invZ = 1.0 / z
                let u = p.fx * (vc.x * invZ) + p.cx
                let v = p.fy * (-vc.y * invZ) + p.cy
                let un = u * p.invImgW
                let vn = v * p.invImgH
                if un < 0.01 || un >= 0.99 || vn < 0.01 || vn >= 0.99 { continue }

                // Depth occlusion test against saved/downsampled LiDAR depth map.
                var confW: Float = 1.0
                var sampleConf: UInt8 = 1
                if p.kf.depthWidth > 0, p.kf.depthHeight > 0, !p.kf.depth.isEmpty {
                    let dx = min(p.kf.depthWidth - 1, max(0, Int(un * Float(p.kf.depthWidth))))
                    let dy = min(p.kf.depthHeight - 1, max(0, Int(vn * Float(p.kf.depthHeight))))
                    let di = dy * p.kf.depthWidth + dx
                    let dMeas = p.kf.depth[di]
                    if !dMeas.isFinite || dMeas <= 0.05 { continue }
                    let tol = max(0.06, 0.04 * dMeas) + 0.03 * (1.0 - facing)
                    if z > dMeas + tol || abs(z - dMeas) > tol * 2.0 { continue }
                    if di < p.kf.confidence.count {
                        sampleConf = min(2, p.kf.confidence[di])
                        confW = sampleConf == 2 ? 1.0 : (sampleConf == 1 ? 0.5 : 0.15)
                    }
                }

                let rx = min(p.kf.rgbWidth - 1, max(0, Int(un * Float(p.kf.rgbWidth))))
                let ry = min(p.kf.rgbHeight - 1, max(0, Int(vn * Float(p.kf.rgbHeight))))
                let ro = (ry * p.kf.rgbWidth + rx) * 3

                // Soft border taper + normal-facing + confidence + sharpness + inverse distance.
                let edgeX = min(un, 1.0 - un)
                let edgeY = min(vn, 1.0 - vn)
                let borderW = min(1.0, min(edgeX, edgeY) * 10.0)
                let wt = facing * confW * p.sharpW * borderW / max(0.5, z)
                if wt <= 0 { continue }

                accR += toLinear[Int(p.kf.rgb[ro])] * wt
                accG += toLinear[Int(p.kf.rgb[ro + 1])] * wt
                accB += toLinear[Int(p.kf.rgb[ro + 2])] * wt
                accW += wt
                if sampleConf > bestConf { bestConf = sampleConf }
            }

            if accW > 0 {
                let invW = 1.0 / accW
                let r = ColorScience.linearToSRGB(accR * invW)
                let g = ColorScience.linearToSRGB(accG * invW)
                let b = ColorScience.linearToSRGB(accB * invW)
                colors[i] = SIMD3<UInt8>(
                    UInt8(min(255, max(0, Int((r * 255.0).rounded())))),
                    UInt8(min(255, max(0, Int((g * 255.0).rounded())))),
                    UInt8(min(255, max(0, Int((b * 255.0).rounded()))))
                )
                confOut[i] = bestConf
            }
        }

        mesh.colors = colors
        mesh.confidence = confOut
    }

    // MARK: - Shared Static Helpers (Face, Depth, CSV, Luma)

    /// Fraction of pixels in a `DepthFloat32` or `DepthFloat16` buffer strictly inside `(0.05, 4.9)` metres.
    static func nearFraction(_ pb: CVPixelBuffer) -> Double {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_DepthFloat16 else { return 0 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0 else { return 0 }

        let isF32 = (fmt == kCVPixelFormatType_DepthFloat32)
        var near = 0
        var total = 0
        for y in stride(from: 0, to: h, by: 8) {
            let row = base.advanced(by: y * bpr)
            if isF32 {
                let ptr = row.assumingMemoryBound(to: Float.self)
                for x in stride(from: 0, to: w, by: 8) {
                    let v = ptr[x]
                    total += 1
                    if v.isFinite, v > 0.05, v < 4.9 { near += 1 }
                }
            } else {
                let ptr = row.assumingMemoryBound(to: Float16.self)
                for x in stride(from: 0, to: w, by: 8) {
                    let v = Float(ptr[x])
                    total += 1
                    if v.isFinite, v > 0.05, v < 4.9 { near += 1 }
                }
            }
        }
        return Double(near) / Double(max(total, 1))
    }

    /// Bulk-packs `[SIMD3<Float>]` (16-byte stride) into tightly packed `3 × Float32` (12 bytes/vertex).
    static func packFaceVertices(_ vertices: [SIMD3<Float>]) -> Data {
        let count = vertices.count
        guard count > 0 else { return Data() }
        let packed = [Float](unsafeUninitializedCapacity: count * 3) { dst, initialized in
            vertices.withUnsafeBufferPointer { src in
                for i in 0..<count {
                    let p = src[i]
                    let o = i * 3
                    dst[o] = p.x.isFinite ? p.x : 0
                    dst[o + 1] = p.y.isFinite ? p.y : 0
                    dst[o + 2] = p.z.isFinite ? p.z : 0
                }
            }
            initialized = count * 3
        }
        return packed.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// Formats one 73-column `face.csv` row (finite values only, exact v1 `blendShapeLocations` order).
    static func faceCSVRow(index: Int, tHost: Double, anchor: ARFaceAnchor) -> String {
        var line = ""
        line.reserveCapacity(768)
        line.append("\(index),\(WitnessCSV.fmt(tHost, decimals: 6)),")
        line.append(matrixCSV(anchor.transform))
        let look = anchor.lookAtPoint
        line.append(",\(WitnessCSV.fmt(look.x, decimals: 6)),\(WitnessCSV.fmt(look.y, decimals: 6)),\(WitnessCSV.fmt(look.z, decimals: 6))")
        let shapes = anchor.blendShapes
        for loc in blendShapeLocations {
            let v = shapes[loc]?.floatValue ?? 0
            line.append(",")
            line.append(WitnessCSV.fmt(v, decimals: 5))
        }
        return line
    }

    /// Writes v1-compatible `face_topology.json` (`triangles`, `uv`, `vertices`, plus additive metadata).
    static func writeFaceTopology(_ geometry: ARFaceGeometry, to url: URL) {
        let payload: [String: Any] = [
            "vertices": geometry.vertices.count,
            "triangle_count": geometry.triangleCount,
            "triangles": geometry.triangleIndices.map { Int($0) },
            "uv": geometry.textureCoordinates.flatMap { [Double(SafeJSON.finite($0.x)), Double(SafeJSON.finite($0.y))] },
            "blendshapes": blendShapeLocations.map(\.rawValue),
        ]
        SafeJSON.write(payload, to: url)
    }

    /// 3×3 discrete Laplacian variance on an 8-bit grayscale image (delegates to `COLMAPExporter`).
    static func laplacianVariance(luma: [UInt8], width: Int, height: Int) -> Double {
        COLMAPExporter.laplacianVariance(luma: luma, width: width, height: height)
    }

    // MARK: - Private Utilities

    private static func selectVideoFormat(
        for cam: Setup.Camera,
        allowLog2: Bool,
        allowLog: Bool,
        allowHLG: Bool = true
    ) -> ARConfiguration.VideoFormat? {
        func score(_ f: ARConfiguration.VideoFormat) -> [Double] {
            let w = Double(f.imageResolution.width)
            let h = Double(f.imageResolution.height)
            let targetPixels = Double(max(1, cam.width * cam.height))
            let sizeCost = abs(log2((w * h) / targetPixels))
                + (abs(w * Double(cam.height) - h * Double(cam.width)) < 1.0 ? 0.0 : 1.0)
            let fpsCost = abs(Double(f.framesPerSecond) - cam.fps)
            let cs = f.defaultColorSpace
            let isLog2 = (cs == .appleLog2)
            let isLog1 = (cs == .appleLog)
            // On iPhone 18 Pro, native 10-bit HLG formats report defaultColorSpace == .HLG_BT2020
            // with isVideoHDRSupported == false, while 8-bit sRGB formats report isVideoHDRSupported == true.
            let isHLG = (cs == .HLG_BT2020)
            let isHDR = f.isVideoHDRSupported

            let colorCost: Double
            switch cam.colour {
            case .normal:
                if isLog2 || isLog1 { colorCost = 3 }
                else if isHLG { colorCost = 2 }
                else { colorCost = isHDR ? 0.5 : 0 }
            case .hlg:
                if isHLG && allowHLG { colorCost = 0 }
                else if isHDR && allowHLG && !isLog1 && !isLog2 { colorCost = 1 }
                else if !isHLG && !isLog1 && !isLog2 { colorCost = 2 }
                else if isLog2 || isLog1 { colorCost = 3 }
                else { colorCost = 4 }
            case .log:
                if isLog1 && allowLog { colorCost = 0 }
                else if isHLG && allowHLG { colorCost = 1 }
                else if isHDR && allowHLG && !isLog1 && !isLog2 { colorCost = 2 }
                else if !isHLG && !isLog1 && !isLog2 { colorCost = 3 }
                else { colorCost = 4 }
            case .log2:
                if isLog2 && allowLog2 { colorCost = 0 }
                else if isLog1 && allowLog { colorCost = 1 }
                else if isHLG && allowHLG { colorCost = 2 }
                else if isHDR && allowHLG && !isLog1 && !isLog2 { colorCost = 2.5 }
                else if !isHLG && !isLog1 && !isLog2 { colorCost = 3 }
                else { colorCost = 4 }
            }
            return [sizeCost, fpsCost, colorCost]
        }

        let wide = ARWorldTrackingConfiguration.supportedVideoFormats.filter {
            $0.captureDeviceType == .builtInWideAngleCamera
        }
        let pool = wide.isEmpty ? ARWorldTrackingConfiguration.supportedVideoFormats : wide
        let allowed = pool.filter { f in
            switch f.defaultColorSpace {
            case .appleLog2: return allowLog2
            case .appleLog: return allowLog
            case .HLG_BT2020: return allowHLG
            default: return true
            }
        }
        let candidates = allowed.isEmpty ? pool : allowed
        return candidates.min { score($0).lexicographicallyPrecedes(score($1)) }
    }

    private static func mapSystemPressure(_ ps: AVCaptureDevice.SystemPressureState) -> (level: String, factors: [String]) {
        let label: String = switch ps.level {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        case .shutdown: "shutdown"
        default: ps.level.rawValue
        }
        var factors: [String] = []
        if ps.factors.contains(.systemTemperature) { factors.append("system_temperature") }
        if ps.factors.contains(.peakPower) { factors.append("peak_power") }
        if ps.factors.contains(.depthModuleTemperature) { factors.append("depth_module_temperature") }
        if ps.factors.contains(.cameraTemperature) { factors.append("camera_temperature") }
        if #available(iOS 27.0, *), ps.factors.contains(.batteryStress) { factors.append("battery_stress") }
        return (label, factors)
    }

    /// Synchronously copies a single-plane depth or confidence `CVPixelBuffer` into packed row-major `Data`.
    private static func copyPackedDepthPlane(_ pb: CVPixelBuffer) -> (data: Data, width: Int, height: Int, type: DepthBufferFile.ElementType)? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return nil }
        let elem: DepthBufferFile.ElementType
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_OneComponent16Half:
            elem = .f16
        case kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_OneComponent32Float:
            elem = .f32
        case kCVPixelFormatType_OneComponent8:
            elem = .u8
        default:
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let rowBytes = w * elem.byteSize
        guard bpr >= rowBytes else { return nil }
        let totalBytes = rowBytes * h
        if bpr == rowBytes {
            return (Data(bytes: base, count: totalBytes), w, h, elem)
        }
        var data = Data(count: totalBytes)
        data.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            for y in 0..<h {
                memcpy(dstBase.advanced(by: y * rowBytes), base.advanced(by: y * bpr), rowBytes)
            }
        }
        return (data, w, h, elem)
    }

    /// Synchronously copies a `CVPixelBuffer` into an app-owned buffer (optionally reusing `existing`
    /// when dimensions and pixel format match) so ARKit's camera buffer pool is never retained off-queue.
    private static func copyPixelBuffer(
        _ src: CVPixelBuffer,
        reusing existing: CVPixelBuffer? = nil,
        lumaOnly: Bool = false
    ) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src)
        let h = CVPixelBufferGetHeight(src)
        let fmt = CVPixelBufferGetPixelFormatType(src)
        guard w > 0, h > 0 else { return nil }

        let dst: CVPixelBuffer
        if let existing,
           CVPixelBufferGetWidth(existing) == w,
           CVPixelBufferGetHeight(existing) == h,
           CVPixelBufferGetPixelFormatType(existing) == fmt {
            dst = existing
        } else {
            var created: CVPixelBuffer?
            let status = CVPixelBufferCreate(kCFAllocatorDefault, w, h, fmt, nil, &created)
            guard status == kCVReturnSuccess, let created else { return nil }
            dst = created
        }

        guard CVPixelBufferLockBaseAddress(src, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(src, .readOnly) }
        guard CVPixelBufferLockBaseAddress(dst, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }

        if CVPixelBufferIsPlanar(src) {
            let planeCount = CVPixelBufferGetPlaneCount(src)
            guard planeCount > 0, CVPixelBufferGetPlaneCount(dst) == planeCount else { return nil }
            let countToCopy = lumaOnly ? 1 : planeCount
            for p in 0..<countToCopy {
                guard let sBase = CVPixelBufferGetBaseAddressOfPlane(src, p),
                      let dBase = CVPixelBufferGetBaseAddressOfPlane(dst, p) else { return nil }
                let ph = CVPixelBufferGetHeightOfPlane(src, p)
                let sBPR = CVPixelBufferGetBytesPerRowOfPlane(src, p)
                let dBPR = CVPixelBufferGetBytesPerRowOfPlane(dst, p)
                let copyBytes = min(sBPR, dBPR)
                if sBPR == dBPR {
                    memcpy(dBase, sBase, sBPR * ph)
                } else {
                    for y in 0..<ph {
                        memcpy(dBase.advanced(by: y * dBPR), sBase.advanced(by: y * sBPR), copyBytes)
                    }
                }
            }
        } else {
            guard let sBase = CVPixelBufferGetBaseAddress(src),
                  let dBase = CVPixelBufferGetBaseAddress(dst) else { return nil }
            let sBPR = CVPixelBufferGetBytesPerRow(src)
            let dBPR = CVPixelBufferGetBytesPerRow(dst)
            let copyBytes = min(sBPR, dBPR)
            if sBPR == dBPR {
                memcpy(dBase, sBase, sBPR * h)
            } else {
                for y in 0..<h {
                    memcpy(dBase.advanced(by: y * dBPR), sBase.advanced(by: y * sBPR), copyBytes)
                }
            }
        }
        if !lumaOnly {
            CVBufferPropagateAttachments(src, dst)
        }
        return dst
    }

    /// Evicts the less-sharp sample from the spatially/angularly closest pair so long scans keep
    /// uniform vertex-color coverage within `maxInMemoryColorKeyframes`.
    private static func evictRedundantColorKeyframe(_ samples: inout [KeyframeSample]) {
        let n = samples.count
        guard n > 1 else { return }
        var bestI = 0
        var bestJ = 1
        var bestScore = Float.greatestFiniteMagnitude
        for i in 0..<(n - 1) {
            let ci = samples[i].cameraToWorld
            let pi = SIMD3<Float>(ci.columns.3.x, ci.columns.3.y, ci.columns.3.z)
            let fi = simd_normalize(-SIMD3<Float>(ci.columns.2.x, ci.columns.2.y, ci.columns.2.z))
            for j in (i + 1)..<n {
                let cj = samples[j].cameraToWorld
                let pj = SIMD3<Float>(cj.columns.3.x, cj.columns.3.y, cj.columns.3.z)
                let fj = simd_normalize(-SIMD3<Float>(cj.columns.2.x, cj.columns.2.y, cj.columns.2.z))
                let dist = simd_distance(pi, pj)
                let angle = acosf(min(max(simd_dot(fi, fj), -1.0), 1.0))
                let score = dist / 0.25 + angle / 0.25
                if score < bestScore {
                    bestScore = score
                    bestI = i
                    bestJ = j
                }
            }
        }
        let dropIdx = samples[bestI].sharpness <= samples[bestJ].sharpness ? bestI : bestJ
        samples.remove(at: dropIdx)
    }

    private static func mapCaptureColorSpace(_ cs: AVCaptureColorSpace) -> ColorDescriptor.Space {
        switch cs {
        case .appleLog2: .appleLog2
        case .appleLog: .appleLog
        case .HLG_BT2020: .hlgBT2020
        case .P3_D65: .p3D65
        case .sRGB: .rec709
        @unknown default: .rec709
        }
    }

    private static func clampDuration(_ seconds: Double, format: AVCaptureDevice.Format) -> CMTime {
        let minD = format.minExposureDuration
        let maxD = format.maxExposureDuration
        let safe = (seconds.isFinite && seconds > 0) ? seconds : minD.seconds
        let clampedS = min(max(safe, minD.seconds), maxD.seconds)
        var t = CMTime(seconds: clampedS, preferredTimescale: 1_000_000_000)
        if CMTimeCompare(t, minD) < 0 { t = minD }
        if CMTimeCompare(t, maxD) > 0 { t = maxD }
        return t
    }

    private static func describeTracking(_ state: ARCamera.TrackingState) -> (code: Int, reason: String, blind: Bool) {
        switch state {
        case .normal:
            return (2, "", false)
        case .notAvailable:
            return (0, "Starting", false)
        case .limited(let reason):
            switch reason {
            case .excessiveMotion:
                return (1, "Slow down", false)
            case .insufficientFeatures:
                return (1, "Too little to see here", true)
            case .initializing:
                return (1, "Move slowly to start", false)
            case .relocalizing:
                return (1, "Relocalizing", false)
            @unknown default:
                return (1, "Move slowly", false)
            }
        }
    }

    private static func extractExifISO(_ frame: ARFrame) -> Int {
        if let arr = frame.exifData["ISOSpeedRatings"] as? [NSNumber], let first = arr.first {
            return first.intValue
        }
        if let num = frame.exifData["ISOSpeedRatings"] as? NSNumber {
            return num.intValue
        }
        return 0
    }

    private static func matrixCSV(_ m: simd_float4x4) -> String {
        let c0 = m.columns.0, c1 = m.columns.1, c2 = m.columns.2, c3 = m.columns.3
        return "\(WitnessCSV.fmt(c0.x)),\(WitnessCSV.fmt(c0.y)),\(WitnessCSV.fmt(c0.z)),\(WitnessCSV.fmt(c0.w)),"
            + "\(WitnessCSV.fmt(c1.x)),\(WitnessCSV.fmt(c1.y)),\(WitnessCSV.fmt(c1.z)),\(WitnessCSV.fmt(c1.w)),"
            + "\(WitnessCSV.fmt(c2.x)),\(WitnessCSV.fmt(c2.y)),\(WitnessCSV.fmt(c2.z)),\(WitnessCSV.fmt(c2.w)),"
            + "\(WitnessCSV.fmt(c3.x)),\(WitnessCSV.fmt(c3.y)),\(WitnessCSV.fmt(c3.z)),\(WitnessCSV.fmt(c3.w))"
    }

    private static func pathCSVRow(
        index: Int,
        tHost: Double,
        pose: simd_float4x4,
        intrinsics k: simd_float3x3,
        exposureS: Double,
        exposureOffset: Float,
        tracking: Int,
        lumen: Double,
        kelvin: Double,
        iso: Double
    ) -> String {
        "\(index),\(WitnessCSV.fmt(tHost, decimals: 6)),\(matrixCSV(pose)),"
            + "\(WitnessCSV.fmt(k.columns.0.x, decimals: 4)),\(WitnessCSV.fmt(k.columns.1.y, decimals: 4)),"
            + "\(WitnessCSV.fmt(k.columns.2.x, decimals: 4)),\(WitnessCSV.fmt(k.columns.2.y, decimals: 4)),"
            + "\(WitnessCSV.fmt(exposureS, decimals: 8)),\(WitnessCSV.fmt(exposureOffset, decimals: 4)),"
            + "\(tracking),\(WitnessCSV.fmt(lumen, decimals: 2)),\(WitnessCSV.fmt(kelvin, decimals: 1)),"
            + "\(WitnessCSV.fmt(iso, decimals: 1))"
    }

    private static func downsampleLuma(_ pb: CVPixelBuffer, maxWidth: Int) -> ([UInt8], Int, Int) {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        let isPlanar = CVPixelBufferIsPlanar(pb)
        let w = isPlanar ? CVPixelBufferGetWidthOfPlane(pb, 0) : CVPixelBufferGetWidth(pb)
        let h = isPlanar ? CVPixelBufferGetHeightOfPlane(pb, 0) : CVPixelBufferGetHeight(pb)
        let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pb, 0) : CVPixelBufferGetBytesPerRow(pb)
        guard let base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pb, 0) : CVPixelBufferGetBaseAddress(pb),
              w >= 8, h >= 8 else {
            return ([], 0, 0)
        }

        let step = max(1, w / max(8, maxWidth))
        let ow = w / step
        let oh = h / step
        var out = [UInt8](repeating: 0, count: ow * oh)

        let is10Bit = fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            || fmt == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange

        if isPlanar && !is10Bit {
            for y in 0..<oh {
                let row = base.advanced(by: y * step * bpr).assumingMemoryBound(to: UInt8.self)
                let dstRow = y * ow
                for x in 0..<ow { out[dstRow + x] = row[x * step] }
            }
        } else if isPlanar && is10Bit {
            // 10-bit bi-planar stores Y in the upper 10 bits of each little-endian UInt16.
            for y in 0..<oh {
                let row = base.advanced(by: y * step * bpr).assumingMemoryBound(to: UInt16.self)
                let dstRow = y * ow
                for x in 0..<ow { out[dstRow + x] = UInt8(row[x * step] >> 8) }
            }
        } else if fmt == kCVPixelFormatType_32BGRA {
            for y in 0..<oh {
                let row = base.advanced(by: y * step * bpr).assumingMemoryBound(to: UInt8.self)
                let dstRow = y * ow
                for x in 0..<ow {
                    let o = x * step * 4
                    let yVal = (Int(row[o + 2]) * 54 + Int(row[o + 1]) * 183 + Int(row[o]) * 19) >> 8
                    out[dstRow + x] = UInt8(min(255, max(0, yVal)))
                }
            }
        } else {
            return ([], 0, 0)
        }
        return (out, ow, oh)
    }

    private static func copyDownsampledDepth(
        _ depthPB: CVPixelBuffer?,
        confidence confPB: CVPixelBuffer?,
        maxWidth: Int
    ) -> (w: Int, h: Int, depth: [Float], conf: [UInt8]) {
        guard let depthPB else { return (0, 0, [], []) }
        let fmt = CVPixelBufferGetPixelFormatType(depthPB)
        guard fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_DepthFloat16 else {
            return (0, 0, [], [])
        }
        CVPixelBufferLockBaseAddress(depthPB, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthPB, .readOnly) }
        guard let dBase = CVPixelBufferGetBaseAddress(depthPB) else { return (0, 0, [], []) }
        let w = CVPixelBufferGetWidth(depthPB)
        let h = CVPixelBufferGetHeight(depthPB)
        let bpr = CVPixelBufferGetBytesPerRow(depthPB)
        guard w > 0, h > 0 else { return (0, 0, [], []) }

        let step = max(1, w / max(1, maxWidth))
        let ow = max(1, w / step)
        let oh = max(1, h / step)
        var outD = [Float](repeating: 0, count: ow * oh)
        let isF32 = (fmt == kCVPixelFormatType_DepthFloat32)

        for y in 0..<oh {
            let sy = min(h - 1, y * step)
            let row = dBase.advanced(by: sy * bpr)
            for x in 0..<ow {
                let sx = min(w - 1, x * step)
                let v = isF32
                    ? row.assumingMemoryBound(to: Float.self)[sx]
                    : Float(row.assumingMemoryBound(to: Float16.self)[sx])
                outD[y * ow + x] = (v.isFinite && v > 0) ? v : 0
            }
        }

        var outC: [UInt8] = []
        if let confPB, CVPixelBufferGetPixelFormatType(confPB) == kCVPixelFormatType_OneComponent8 {
            CVPixelBufferLockBaseAddress(confPB, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(confPB, .readOnly) }
            if let cBase = CVPixelBufferGetBaseAddress(confPB) {
                let cw = CVPixelBufferGetWidth(confPB)
                let ch = CVPixelBufferGetHeight(confPB)
                let cbpr = CVPixelBufferGetBytesPerRow(confPB)
                if cw > 0, ch > 0 {
                    outC = [UInt8](repeating: 0, count: ow * oh)
                    for y in 0..<oh {
                        let sy = min(ch - 1, (y * ch) / oh)
                        let row = cBase.advanced(by: sy * cbpr).assumingMemoryBound(to: UInt8.self)
                        for x in 0..<ow {
                            let sx = min(cw - 1, (x * cw) / ow)
                            outC[y * ow + x] = min(2, row[sx])
                        }
                    }
                }
            }
        }
        return (ow, oh, outD, outC)
    }

    private static func highConfidenceRatio(_ pb: CVPixelBuffer) -> Double {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent8 else { return 0 }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return 0 }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        var hi = 0, total = 0
        for y in stride(from: 0, to: h, by: 4) {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: w, by: 4) {
                total += 1
                if row[x] >= 2 { hi += 1 }
            }
        }
        return Double(hi) / Double(max(1, total))
    }

    private static func centerDepth(_ pb: CVPixelBuffer) -> Float? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        guard fmt == kCVPixelFormatType_DepthFloat32 || fmt == kCVPixelFormatType_DepthFloat16 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0 else { return nil }
        let row = base.advanced(by: (h / 2) * bpr)
        let v = fmt == kCVPixelFormatType_DepthFloat32
            ? row.assumingMemoryBound(to: Float.self)[w / 2]
            : Float(row.assumingMemoryBound(to: Float16.self)[w / 2])
        return (v.isFinite && v > 0) ? v : nil
    }

    private static func centerConfidence(_ pb: CVPixelBuffer) -> Int? {
        guard CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent8 else { return nil }
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), bpr = CVPixelBufferGetBytesPerRow(pb)
        guard w > 0, h > 0 else { return nil }
        let v = base.advanced(by: (h / 2) * bpr).assumingMemoryBound(to: UInt8.self)[w / 2]
        return min(2, Int(v))
    }

    private static func quickMeshStats(from anchors: [ARAnchor]) -> (verts: Int, tris: Int, anchors: Int, areaM2: Double) {
        var verts = 0
        var tris = 0
        var count = 0
        var cells = Set<Int64>()
        for a in anchors {
            guard let ma = a as? ARMeshAnchor else { continue }
            count += 1
            let vs = ma.geometry.vertices
            verts += vs.count
            tris += ma.geometry.faces.count
            let buf = vs.buffer.contents()
            let len = vs.buffer.length
            let xf = ma.transform
            let step = max(1, vs.count / 32)
            for i in stride(from: 0, to: vs.count, by: step) {
                let off = vs.offset + vs.stride * i
                guard off >= 0, off + 12 <= len else { break }
                let lx = buf.loadUnaligned(fromByteOffset: off, as: Float.self)
                let ly = buf.loadUnaligned(fromByteOffset: off + 4, as: Float.self)
                let lz = buf.loadUnaligned(fromByteOffset: off + 8, as: Float.self)
                let wp = xf * SIMD4<Float>(lx, ly, lz, 1.0)
                if wp.x.isFinite, wp.z.isFinite, abs(wp.x) < 10_000, abs(wp.z) < 10_000 {
                    let gx = Int64(floorf(wp.x * 2.0)) // 0.5 m grid
                    let gz = Int64(floorf(wp.z * 2.0))
                    cells.insert((gx << 32) ^ (gz & 0xFFFF_FFFF))
                }
            }
        }
        return (verts, tris, count, Double(cells.count) * 0.25)
    }

    private static func ensureTrailingNewline(at url: URL) {
        guard let h = try? FileHandle(forUpdating: url) else { return }
        defer { try? h.close() }
        guard let end = try? h.seekToEnd(), end > 0 else { return }
        try? h.seek(toOffset: end - 1)
        if let last = try? h.read(upToCount: 1), last.first != 0x0A {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data([0x0A]))
        }
    }
}

private extension ARSceneExtras {
    mutating func sample(_ frame: ARFrame, index: Int) {
        guard index.isMultiple(of: 3), let cloud = frame.rawFeaturePoints else { return }
        accumulate(identifiers: cloud.identifiers, positions: cloud.points)
    }

    mutating func capturePlanes(from anchors: [ARAnchor]) {
        planes = anchors.compactMap { anchor in
            guard let plane = anchor as? ARPlaneAnchor else { return nil }
            let alignment: Plane.Alignment
            switch plane.alignment {
            case .horizontal: alignment = .horizontal
            case .vertical: alignment = .vertical
            @unknown default: return nil
            }
            let extent = plane.planeExtent
            return Plane(
                id: plane.identifier, alignment: alignment, classification: Self.classification(of: plane),
                transform: plane.transform, center: plane.center, width: extent.width, height: extent.height,
                rotationY: extent.rotationOnYAxis
            )
        }
    }

    private static func classification(of plane: ARPlaneAnchor) -> Plane.Classification? {
        guard ARPlaneAnchor.isClassificationSupported else { return nil }
        switch plane.classification {
        case .floor: return .floor
        case .wall: return .wall
        case .ceiling: return .ceiling
        case .table: return .table
        case .seat: return .seat
        case .window: return .window
        case .door: return .door
        case .none: return .unclassified
        @unknown default: return .unclassified
        }
    }
}
