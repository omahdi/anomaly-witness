import Foundation
@preconcurrency import AVFoundation
@preconcurrency import ARKit
import CoreLocation
import CoreMotion
import Photos
import UIKit
import SwiftUI
import RealityKit
import RoomPlan
import simd
import os

/// Complete, non-blocking `@MainActor` implementation of `WitnessBackend`.
/// Coordinates all hardware engines via `SessionCoordinator` (strict exclusivity),
/// routes cleanly to `SimulatorEngine` under `#if targetEnvironment(simulator)`,
/// and never blocks the main thread (`q.sync` from `@MainActor` is forbidden).
@MainActor
final class LiveWitnessBackend: WitnessBackend {
    // MARK: - Active Bundle Context

    private final class ActiveBundle {
        let url: URL
        let bundleID: String
        let isExternal: Bool
        let isAppend: Bool
        let startedAt: Date
        let startedHost: Double
        var journal: TakeJournal?
        var eventsWriter: AsyncTableWriter?
        var rideWriter: AsyncTableWriter?
        var parts: [String]
        var mainKind: String
        var modeName: String
        var wanted: String
        var scanPosition: String // "none", "before", "after"
        var scanSharesSpace: Bool
        var arSessionResetSinceScan: Bool
        var didCompleteSharedSpaceTake: Bool = false
        var initialTrueHeadingDeg: Double?
        var initialSun: SunPositionInfo?
        var totalSeconds: Double
        var takeSeconds: Double
        var streamStats: [StreamDropStats] = []
        var verdict: Verdict?
        var audioPeakLinear: Float?
        var audioClippedSamples: Int = 0
        var audioDistinctness: AudioDistinctness = .unverified
        var exposureShifts: [ExposureShiftEvent] = []
        var thermalShedStreams: [String] = []
        var fallbackNote: String?
        var missingDepthStreams: [String] = []
        var endedBy: String?
        var hasHDRI: Bool
        var hasIR: Bool
        var hasCleanPlate: Bool
        var hasSurvey: Bool
        var hasObjectScan: Bool
        var hasRoomPlan: Bool
        var hasFaceScan: Bool
        var slateEvents: [SlateEvent] = []
        var practicalLightUsed: Bool = false
        var practicalLightPreset: String = "elevator"
        var practicalLightStartHost: Double?
        var practicalLightEndHost: Double?
        var lastMeasuredBytes: Int64 = 0
        var lastMeasuredTime: Double = 0
        var scriptSnapshot: ScriptSnapshot? = nil
        var existingInfo: [String: Any]
        var deviceCapabilities: [String: Bool]?
        var monitorLook: [String: Any]?
        var wasDaylight: Bool = false
        var mainStream: String?
        var takeStartHost: Double?
        var scanStartHost: Double?
        var finalizeFailed: Bool = false
        var mainWrittenFrames: Int? = nil
        var writeErrors: [String] = []

        init(
            url: URL,
            bundleID: String,
            isExternal: Bool,
            isAppend: Bool,
            mainKind: String,
            modeName: String,
            wanted: String,
            existingInfo: [String: Any] = [:]
        ) {
            self.url = url
            self.bundleID = bundleID
            self.isExternal = isExternal
            self.isAppend = isAppend
            self.startedAt = .now
            self.startedHost = ClockSync.hostTimeNow()
            self.parts = existingInfo["parts"] as? [String] ?? []
            self.mainKind = (existingInfo["main"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? mainKind
            self.modeName = (existingInfo["mode"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? modeName
            self.wanted = existingInfo["wanted"] as? String ?? wanted
            self.scanPosition = existingInfo["scan"] as? String ?? "none"
            // Appending to an existing bundle always starts with a paused/reset ARKit session.
            self.scanSharesSpace = isAppend ? false : (existingInfo["scan_shares_space"] as? Bool ?? false)
            self.arSessionResetSinceScan = isAppend
            self.totalSeconds = (existingInfo["seconds"] as? NSNumber)?.doubleValue ?? 0
            self.takeSeconds = (existingInfo["take_seconds"] as? NSNumber)?.doubleValue ?? 0
            self.hasHDRI = existingInfo["has_hdri"] as? Bool ?? false
            self.hasIR = existingInfo["has_ir"] as? Bool ?? false
            self.hasCleanPlate = existingInfo["has_clean_plate"] as? Bool ?? false
            self.hasSurvey = existingInfo["has_survey"] as? Bool ?? false
            self.hasObjectScan = existingInfo["has_object_scan"] as? Bool ?? false
            self.hasRoomPlan = existingInfo["has_room_plan"] as? Bool ?? false
            self.hasFaceScan = existingInfo["has_face_scan"] as? Bool ?? false
            self.existingInfo = existingInfo
        }

        func addPart(_ name: String) {
            if !parts.contains(name) { parts.append(name) }
        }
    }

    // MARK: - Subsystems

    unowned let store: WitnessStore
    private let clockSync = ClockSync()
    private let coordinator = SessionCoordinator()
    private let storage: StorageManager
    var projectState: ProjectState
    private let lutLibrary = LUTLibrary()
    private let coach = CoachEngine()
    private let syncTone = SyncTonePlayer()
    private let flickerAnalyzer = FlickerAnalyzer()
    private let sensors: SensorEngine
    private let audioTools: AudioToolsEngine
    private let prompter = PrompterEngine()
    private let scriptStore: ScriptStore
    private var isInstallingSpeechModel = false
    private var scriptRefreshGeneration: UInt64 = 0
    private let avCapture: AVCaptureEngine
    let arScan: ARScanEngine
    var previz = PrevizState() {
        didSet {
            if previz.isStarting != oldValue.isStarting { store.previzStarting = previz.isStarting }
        }
    }
    private let faceScan: FaceScanEngine
    private let objectCapture = ObjectCaptureEngine()
    private let roomPlan = RoomPlanEngine()
    private let hdriEngine: HDRIEngine
    private let offloadServer: OffloadServer
    #if targetEnvironment(simulator)
    let simulator: SimulatorEngine
    #endif

    // MARK: - Session Queue Types

    private struct QueuedSessionOp {
        let seq: UInt64
        let target: SessionOwner
        let forceRestart: Bool
        let keepARSpace: Bool
        var allowInPlace: Bool = false
        let start: @Sendable () async throws -> (@Sendable () async -> Void)
        let onComplete: (@Sendable (Result<SessionOwner, Error>) -> Void)?
        let onSettled: (@Sendable (SessionOwner) -> Void)?
    }

    private struct SessionRollback: Sendable {
        let front: Bool?
        let setup: Setup?
        let wayID: String?
        var mode: CaptureMode? = nil
        let label: String
    }

    /// What the cameras were doing before a change that is published in one go.
    private struct CaptureSnapshot {
        let setup: Setup
        let front: Bool
        let mode: CaptureMode
        let fps: Double
    }

    /// Where to return when a job opened from Tools ends.
    private struct ToolOrigin {
        var scan: ScanSubmode
        var isFront: Bool
    }

    private struct AudioOpenConfig: Equatable, Sendable {
        let bluetooth: Bool
        let side: Setup.Sound.Side
        let polar: Setup.Sound.Polar
    }

    // MARK: - State

    private var started = false
    private var isBackgrounded = false
    // Every activation invalidates a background stop. Only entering background cancels acquisition.
    private var lifecycleGeneration: UInt64 = 0
    private var backgroundGeneration: UInt64 = 0
    private var backgroundStopTask: Task<Void, Never>?
    private var backgroundStopTaskID: UInt64 = 0
    private var modalPauseDepth: Int = 0
    private var modalGeneration: UInt64 = 0
    private var pendingModalPauseAllowPassive: Bool?
    private var isModalPaused: Bool { modalPauseDepth > 0 }
    // An opening session can lose the picture before the coordinator publishes its owner.
    // Keep that distinct from a visible problem during grace and engine-led recovery.
    private var sessionTrouble: CaptureTrouble?
    // A reused AR or photo session can still be open during an interruption or runtime
    // failure. Remember the engine signal before the MainActor hop, across request changes.
    private let unresolvedEngineTrouble = OSAllocatedUnfairLock(initialState: [CaptureSource: CaptureTrouble]())
    private var interruptionGrace: Task<Void, Never>?
    private var retryWhenIdle = false
    private var strandedRestartSeq: UInt64?
    private var isDiscoveringGear = false
    private var needsGearRediscovery = false
    private var gearDiscoveryTask: Task<Gear, Never>?
    private var isRequestingCorePermissions = false
    private var lastSyncedOrientation: UIInterfaceOrientation = .unknown
    private var isStopping = false {
        didSet { if oldValue && !isStopping { updateStorageTelemetry(force: true) } }
    }
    private var stopTask: Task<Void, Never>?
    private var prepareCaptureTask: Task<Void, Never>?
    private var prepareCaptureTaskID: UInt64 = 0
    private var isFinalizingBundle = false
    private var isFinishingDoItAll = false
    private var isAdvancingDoItAll = false
    private var doItAllGeneration: UInt64 = 0
    private var needsThumbnailRefresh = false
    private var isHDRICaptureInFlight = false
    private var hdriCaptureTask: Task<Void, Never>?
    private var hdriCaptureTaskID: UInt64 = 0
    private var preservedARProbe: (hasProbe: Bool, preview: UIImage?)?
    private var preservedHDRIPreview: UIImage?
    private var lastAppliedThermalShedLevel: Int = 0
    private var didAttemptPassiveCalibration = false
    private var launchRefused = false
    private var launchGearPath: String?

    // Serialized @MainActor -> SessionCoordinator submission & generation tracking
    private var sessionRequestSeq: UInt64 = 0
    private let latestRequestSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var lastCompletedRequestSeq: UInt64 = 0
    private var inFlightSessionTarget: SessionOwner = .none
    private var pendingReconcile: (seq: UInt64, rollback: SessionRollback?)?
    private var lastRequestedAVConfig: (setup: Setup, front: Bool)?
    private var sessionSubmitQueue: [QueuedSessionOp] = []
    private static let modeSwitchDebounceNs: UInt64 = 200_000_000
    private static let objectCaptureDebounceNs: UInt64 = 300_000_000
    private var modeReconcileTask: Task<Void, Never>?
    private var pendingModeForceRestart = false
    private var isDrainingSessionSubmit = false
    private var didInstallCoordinatorHandler = false
    private var lastAppliedStateSeq: UInt64 = 0
    private let coordinatorStateSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let activeStartSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var storageRefreshTask: Task<Void, Never>?
    private var storageRefreshPending = false

    private func nextSessionRequestSeq() -> UInt64 {
        sessionRequestSeq &+= 1
        let seq = sessionRequestSeq
        latestRequestSeq.withLock { $0 = seq }
        return seq
    }
    private let activeCaptureToken = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private var nextCaptureToken: UInt64 = 0
    private let activeBundleURLBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
    private let offloadScriptsChangedBox = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let offloadStatusHandlerBox = OSAllocatedUnfairLock<(@Sendable (OffloadStatus) -> Void)?>(initialState: nil)
    private var lastAudioOpenConfig: AudioOpenConfig?

    private var savedTakeWayID: String?
    private var suppressApplySetup = false
    private var toolOrigin: ToolOrigin?
    /// A setup chosen before this iPhone's hardware was known.
    private var pendingSetupMode: AppSetupMode?
    /// Keep only the latest tool request, including its destination when adding to a take.
    private var pendingToolOpen: (@MainActor () -> Void)?
    /// Keep the app's lock observable even when the camera reports a different mode.
    private var isAWBLockOn: Bool {
        get { store.whiteBalanceLocked }
        set { store.whiteBalanceLocked = newValue }
    }

    // Active capture state
    private var activeBundle: ActiveBundle? {
        didSet {
            let url = activeBundle?.url
            activeBundleURLBox.withLock { $0 = url }
        }
    }
    private var activePartKind: String? // "take_av", "take_ar", "take_sim", "scan_ar", "scan_face", "scan_sim", "scan_face_sim"
    private var isScanFirstFlow = false
    private var activeScanAddedPart = false
    private var activeScanHadExistingBundle = false
    private var activeScanPrevPosition = "none"
    private var activeScanPrevHasFace = false
    private var activeScanPrevStartHost: Double?
    private var activeScanPreexistingFiles: Set<String> = []
    private var countdownTask: Task<Void, Never>?
    private var pendingAutoStartOnStill = false
    private var lastMatchedExposure: HDRIEngine.MatchedExposure?
    private var standaloneSlateEvents: [SlateEvent] = []
    private var standaloneMarkerTaps: [(tHost: Double, value: String)] = []
    private let markerTapQueue = DispatchQueue(label: "anomaly.witness.marker-taps", qos: .utility)
    private var completedTakeCount: Int = UserDefaults.standard.integer(forKey: "witness.completedTakes.v2")
    private var lastThermalLevel: Int = 0
    private var lastCoachSignal: CoachEngine.Signal?
    private var welcomePending = false
    private var activeAudioTargetBundleURL: URL? {
        didSet { if oldValue != nil && activeAudioTargetBundleURL == nil { updateStorageTelemetry(force: true) } }
    }
    private var activeAudioTargetIsNew = false
    private var isStartingAudioTool = false
    private var isStoppingAudioTool = false
    private var audioToolGeneration: UInt64 = 0
    private var audioToolStartTask: Task<Void, Never>?
    private var audioToolStopTask: Task<Void, Never>?
    private var audioToolStopTaskID: UInt64 = 0
    private var didHandleIRDone = false
    private var activeHDRIBundleURL: URL? {
        didSet { if oldValue != nil && activeHDRIBundleURL == nil { updateStorageTelemetry(force: true) } }
    }
    private var activeHDRIBundleIsNew = false
    private var activeObjectBundleURL: URL? {
        didSet { if oldValue != nil && activeObjectBundleURL == nil { updateStorageTelemetry(force: true) } }
    }
    private var activeObjectBundleIsNew = false
    private var activeObjectStagingDir: URL?
    private var isStartingObjectCapture = false {
        didSet {
            if store.isObjectScanStarting != isStartingObjectCapture { store.isObjectScanStarting = isStartingObjectCapture }
        }
    }
    private var objectCaptureStartGeneration: UInt64 = 0
    private var activeRoomPlanBundleURL: URL? {
        didSet { if oldValue != nil && activeRoomPlanBundleURL == nil { updateStorageTelemetry(force: true) } }
    }
    private var activeRoomPlanBundleIsNew = false
    private var isStartingRoomPlan = false {
        didSet {
            if store.isRoomScanStarting != isStartingRoomPlan { store.isRoomScanStarting = isStartingRoomPlan }
        }
    }
    private var roomPlanStartGeneration: UInt64 = 0
    private var roomPlanStartTask: Task<Void, Never>?
    private var lastARSessionActive = false
    private var arSessionStartTrueHeadingDeg: Double?

    // Open WAL journals for standalone and attached side-captures (keyed by normalized bundle path).
    private var sideCaptureJournals: [String: (journal: TakeJournal?, count: Int, isNew: Bool)] = [:]

    // Live orphan-recovery tracking
    private var finalizingBundlePaths: Set<String> = []
    private var recoveringBundlePaths: Set<String> = []
    private var scannedRecoveryRootPaths: Set<String> = []

    // Timers, observers & off-main telemetry guards
    nonisolated(unsafe) private var fastTimer: Timer?
    nonisolated(unsafe) private var slowTimer: Timer?
    nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundTaskNextToken: UInt64 = 0
    private var activeBackgroundTokens: Set<UInt64> = []
    private var isSamplingStorageTelemetry = false
    private var storageInvalidatedAt = 0.0
    private var cachedStorageCapacity: (path: String, sample: StorageManager.CapacitySample)?
    private var isMeasuringBundleSize = false
    private var isAutoStoppingAuxCapture = false

    // Export, Offload, LUT, Library & Auto-Save-to-Photos queue
    private var exportTask: Task<Void, Never>?
    private var exportGeneration: UInt64 = 0
    private var exportBundleURL: URL?
    private var exportTargetID: String?
    private var manifestGenerations: [String: UInt64] = [:]
    private var offloadGeneration: UInt64 = 0
    private var offloadDesiredEnabled = false
    private var offloadDesiredRequirePIN = true
    private var offloadResumeConfig: (requirePIN: Bool, pin: String?)?
    private var offloadStartTask: Task<Void, Never>?
    private var offloadStopTask: Task<Void, Never>?
    private var lutRefreshGeneration: UInt64 = 0
    private var lutLoadGeneration: UInt64 = 0
    private var libraryRefreshGeneration: UInt64 = 0
    private var autoSaveQueue: [RecordingBundle] = []
    private var autoSaveTask: Task<Void, Never>?
    private var autoSaveCurrent: RecordingBundle?
    private var autoSaveGeneration: UInt64 = 0
    private var autoSaveDidSaveCurrent = false
    private var didWarnAutoSavePhotosDenied = false

    private var isAudioToolActive: Bool {
        store.isRecordingWildTrack
            || store.irSnapshot.phase == .armed
            || store.irSnapshot.phase == .capturing
            || store.irSnapshot.phase == .analyzing
    }

    private var isObjectCaptureActive: Bool {
        switch store.objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing: true
        default: false
        }
    }

    private var isRoomPlanActive: Bool {
        switch store.roomPlan.stage {
        case .scanning, .processing: true
        default: false
        }
    }

    private var isObjectOrRoomPlanActive: Bool {
        isObjectCaptureActive || isRoomPlanActive
    }

    private var canAutoReconcile: Bool {
        #if targetEnvironment(simulator)
        return started
        #else
        return started && store.didDiscoverGear && !isDiscoveringGear && !isRequestingCorePermissions
        #endif
    }

    private func cancelCountdownIfActive(restoreBetween: Bool = false) {
        countdownTask?.cancel()
        countdownTask = nil
        pendingAutoStartOnStill = false
        if case .countdown = store.phase {
            store.phase = (restoreBetween && isScanFirstFlow) ? .between(prompt: "Ready for take") : .idle
        }
    }

    private func resetLockUIState() {
        store.focusLocked = false
        store.reading.aeLocked = false
        store.reading.afLocked = false
        store.reading.awbLocked = false
        isAWBLockOn = false
    }

    private func showBlockedTransitionToast(action: String) {
        if isObjectOrRoomPlanActive {
            store.showToast("Finish or cancel the scan before \(action)")
        } else if isAudioToolActive || isStartingAudioTool || isStoppingAudioTool {
            store.showToast("Stop audio capture before \(action)")
        } else if isFinalizingBundle || isFinishingDoItAll || stopTask != nil {
            store.showToast("Finishing save before \(action)")
        } else if store.phase == .recording || store.phase == .scanning {
            store.showToast("Stop recording before \(action)")
        } else if previz.opening != nil || isStartingRoomPlan || isStartingObjectCapture || store.phase == .preparing {
            store.showToast("The camera is still starting")
        } else {
            store.showToast("Wait for this to finish")
        }
    }

    private func clearAudioMeters() {
        let empty = AudioMeterSnapshot()
        store.meterHub.pushAudio(empty)
        store.audioSummary = empty
    }

    @discardableResult
    private func beginCaptureToken() -> UInt64 {
        nextCaptureToken &+= 1
        if nextCaptureToken == 0 { nextCaptureToken = 1 }
        let tok = nextCaptureToken
        activeCaptureToken.withLock { $0 = tok }
        return tok
    }

    private func endCaptureToken() {
        activeCaptureToken.withLock { $0 = 0 }
        resetCoaching()
    }

    private func resetCoaching() {
        lastCoachSignal = nil
        coach.reset()
        store.coachHint = nil
        store.telemetry.exposureShifted = false
        store.telemetry.lensSmudged = false
    }

    private func clearCameraFeedback() {
        resetCoaching()
        store.lighterSetup = nil
        store.isTrackedPreviewStarting = false
    }

    private func currentValidTrueHeadingDeg() -> Double? {
        guard let h = sensors.latestHeading, h.headingAccuracy >= 0, h.trueHeading >= 0, h.trueHeading.isFinite else {
            return nil
        }
        return h.trueHeading
    }

    private func canTransitionSession(allowCancelCountdown: Bool = false, allowBetween: Bool = false) -> Bool {
        let otherBusy = previz.opening != nil || activePartKind != nil
            || stopTask != nil
            || isFinalizingBundle
            || isFinishingDoItAll
            || isAudioToolActive
            || isStartingAudioTool
            || isStoppingAudioTool
            || isObjectOrRoomPlanActive
            || isStartingObjectCapture
            || isStartingRoomPlan
            || isHDRICaptureInFlight
        guard !otherBusy else { return false }
        if allowCancelCountdown, case .countdown = store.phase {
            if isScanFirstFlow && !allowBetween { return false }
            cancelCountdownIfActive(restoreBetween: true)
        }
        switch store.phase {
        case .idle:
            return true
        case .between:
            return allowBetween
        default:
            return false
        }
    }

    private static let completedTakesKey = "witness.completedTakes.v2"
    private static let acamDefaultsKey = "witness.acam.v2"
    private static let activeScriptDefaultsKey = "witness.activeScriptID.v1"
    private static let slateDefaultsKey = "witness.slate.v2"
    private static let storageFloorBytes: Int64 = 500_000_000 // 500 MB
    private static let storageFloorSeconds: Double = 20.0

    // MARK: - Init / Deinit

    init(store: WitnessStore, storage: StorageManager = StorageManager(), projectDefaults: UserDefaults = .standard) {
        self.store = store
        self.storage = storage
        self.projectState = ProjectState(files: ProjectStore(documentsRoot: storage.internalRoot), defaults: projectDefaults)
        let sensors = SensorEngine(meterHub: store.meterHub)
        self.sensors = sensors
        self.audioTools = AudioToolsEngine(meterHub: store.meterHub)
        self.avCapture = AVCaptureEngine(
            frameHub: store.frameHub,
            meterHub: store.meterHub,
            clockSync: clockSync,
            sensors: sensors,
            syncTone: syncTone,
            flickerAnalyzer: flickerAnalyzer
        )
        self.arScan = ARScanEngine(
            frameHub: store.frameHub,
            meterHub: store.meterHub,
            clockSync: clockSync,
            sensorEngine: sensors,
            flickerAnalyzer: flickerAnalyzer
        )
        self.faceScan = FaceScanEngine(frameHub: store.frameHub, clockSync: clockSync)
        self.hdriEngine = HDRIEngine(frameHub: store.frameHub, clockSync: clockSync, sensorEngine: sensors)
        let sm = self.storage
        let activeURLBox = self.activeBundleURLBox
        let offloadBox = self.offloadStatusHandlerBox
        let scriptsBox = self.offloadScriptsChangedBox
        self.scriptStore = ScriptStore(documentsRoot: self.storage.internalRoot)
        self.offloadServer = OffloadServer(
            rootsProvider: {
                sm.connectedRoots().map(\.url)
            },
            activeBundleProvider: {
                activeURLBox.withLock { $0 }
            },
            scriptStore: self.scriptStore,
            onScriptsChanged: { scriptsBox.withLock { $0 }?() },
            onStatus: { status in
                offloadBox.withLock { $0 }?(status)
            }
        )
        #if targetEnvironment(simulator)
        self.simulator = SimulatorEngine(store: store, clockSync: clockSync)
        #endif
    }

    deinit {
        for tok in observerTokens { NotificationCenter.default.removeObserver(tok) }
        fastTimer?.invalidate()
        slowTimer?.invalidate()
    }

    // MARK: - Lifecycle & Permissions

    func start(launch: LaunchOptions) {
        guard !started else { return }
        started = true
        AppLogger.shared.start()
        UIDevice.current.isBatteryMonitoringEnabled = true
        launchRefused = launch.refused
        launchGearPath = launch.gearPath

        if launch.fresh {
            UserDefaults.standard.removeObject(forKey: Self.completedTakesKey)
            UserDefaults.standard.removeObject(forKey: Self.acamDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.slateDefaultsKey)
            UserDefaults.standard.removeObject(forKey: Self.activeScriptDefaultsKey)
            projectState.defaults.removeObject(forKey: Self.activeProjectDefaultsKey)
            UserDefaults.standard.removeObject(forKey: BothCamerasPreference.defaultsKey)
            store.recordBothCameras = BothCamerasPreference.saved()
            store.activeScriptID = nil
            completedTakeCount = 0
        } else {
            restorePersistedMetadata()
        }

        wireCallbacks()
        installSystemObservers()
        ARKitHandoffGate.installObserversIfNeeded()
        syncRestoredPreset()
        #if DEBUG || targetEnvironment(simulator)
        applyLaunchOptions(launch)
        #endif

        store.doItAll.steps = store.setup.doItAllSteps.compactMap(DoItAllStep.init(rawValue:))
        if store.doItAll.steps.isEmpty { store.doItAll.steps = DoItAllStep.allCases }

        if !launch.fresh, store.setup.script.on {
            store.activeScriptID = UserDefaults.standard.string(forKey: Self.activeScriptDefaultsKey)
        }
        store.prompter = prompter.state
        refreshLUTs()
        if !store.setup.screen.customLUT.isEmpty {
            loadAndApplyLUTAsync(filename: store.setup.screen.customLUT, updateLook: false)
        }
        refreshStorageTargets()
        refreshPermissions()
        clockSync.configureTimecode(source: store.setup.files.timecode, fps: store.activeCamera.fps)
        let tone = syncTone
        Task.detached(priority: .utility) { tone.prepare() }

        #if targetEnvironment(simulator)
        simulator.configureReplay(reelPath: launch.reelPath, spacePath: launch.spacePath)
        store.calibrations = LensCalibrationEngine.simulatorSummaries()
        #else
        if store.interfaceOrientation != .unknown {
            sensors.setInterfaceOrientation(store.interfaceOrientation)
        }
        sensors.wake()
        audioTools.startObservingRoute()
        store.calibrations = LensCalibrationEngine.loadSummaries()
        #endif

        startTimers()
        updateSlowTelemetry()

        // Mark gear discovery active synchronously so an immediate `enterForeground()` cannot
        // open a capture session with placeholder gear concurrently with `GearDiscovery`'s probe.
        #if !targetEnvironment(simulator)
        isDiscoveringGear = true
        #endif

        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.performGearDiscovery(gearPath: launch.gearPath)

            // Open the camera as soon as real gear is known (restarting if anything opened early),
            // so launch preview and early camera flips don't wait on library/recovery scans.
            self.refreshAudioRoute()
            if !self.isBackgrounded && !self.isModalPaused && self.canAutoReconcile
                && self.canTransitionSession() && self.prepareCaptureTask == nil {
                let coordOwner = await self.coordinator.currentOwner
                let hadOpenSession = self.store.sessionOwner != .none || coordOwner != .none
                if !self.isBackgrounded && !self.isModalPaused && self.canAutoReconcile
                    && self.canTransitionSession() && self.prepareCaptureTask == nil {
                    self.reconcileSession(forceRestart: hadOpenSession)
                }
            }

            // Crash-safe orphan recovery across internal + connected external roots.
            let roots = self.storage.connectedRoots().map(\.url)
            await self.runOrphanRecovery(in: roots, refreshLibraryIfRecovered: false)

            #if targetEnvironment(simulator)
            if launch.seedDemo {
                await DemoBundleSeeder.shared.seedIfNeeded(in: self.storage.internalRoot, force: false, onlyWhenEmpty: false)
                await DemoBundleSeeder.shared.seedDemoScriptsIfNeeded(
                    in: self.storage.internalRoot, includeScriptTakes: true, force: false
                )
            } else if !launch.fresh {
                await DemoBundleSeeder.shared.seedIfNeeded(in: self.storage.internalRoot, force: false, onlyWhenEmpty: true)
            }
            #endif

            await self.refreshScripts()
            Task { @MainActor [weak self] in await self?.refreshSpeechModelStatus() }
            await self.refreshLibrary()
            self.refreshAudioRoute()
            self.reconcileIfStranded()

            #if DEBUG || targetEnvironment(simulator)
            if launch.screen == "ruler" || launch.screen == "survey" {
                self.setSurveyActive(true)
            } else if launch.screen == "flicker" {
                self.setFlickerAnalysisActive(true)
            }
            if launch.startRecording {
                try? await Task.sleep(for: .milliseconds(400))
                if self.store.phase == .idle {
                    self.triggerPrimaryAction()
                }
                return
            }
            #endif
            self.welcomePending = self.completedTakeCount == 0
        }
    }

    @discardableResult
    private func performGearDiscovery(gearPath: String?) async -> Gear {
        if let existing = gearDiscoveryTask {
            return await existing.value
        }
        isDiscoveringGear = true
        let task = Task { @MainActor [weak self] () -> Gear in
            let gear = await GearDiscovery.discover(gearPath: gearPath)
            guard let self else { return gear }
            self.store.gear = gear
            self.rebuildProjectSummaries()
            self.store.didDiscoverGear = true
            self.isDiscoveringGear = false
            self.gearDiscoveryTask = nil
            self.audioTools.updateCapabilities(supportsFOA: gear.supportsFOA, supportsStereo: gear.supportsStereoAudio)
            if self.store.mode == .scan, !self.canOpenScan(self.store.scanSubmode) {
                self.returnFromTool(to: self.toolOrigin ?? self.defaultToolOrigin())
            }
            self.settleCaptureMode()
            if let pending = self.pendingSetupMode {
                // Every caller reconciles after discovery, so the cameras still open only once.
                self.pendingSetupMode = nil
                self.adoptSetupMode(pending)
            }
            let eff = self.effectiveSetup()
            self.store.telemetry.estimatedMBps = gear.estimatedMBps(eff, front: self.effectiveIsFront(for: eff))
            if let sample = self.cachedStorageCapacity?.sample, sample.total > 0 {
                self.updateRemainingSeconds(from: sample)
            }
            if self.store.mode == .scan && self.store.scanSubmode == .object && !self.isObjectCaptureActive {
                self.store.objectCapture.stage = gear.supportsObjectCapture || self.store.isSimulated ? .ready : .unsupported
            }
            if self.store.mode == .scan && self.store.scanSubmode == .room && !self.isRoomPlanActive {
                self.store.roomPlan.stage = gear.supportsRoomPlan || self.store.isSimulated ? .idle : .unsupported
            }
            if let open = self.pendingToolOpen {
                self.pendingToolOpen = nil
                open()
            }
            #if !targetEnvironment(simulator)
            GearDiscovery.writeReportsAsync(documentsURL: self.storage.internalRoot, gear: gear)
            #endif
            return gear
        }
        gearDiscoveryTask = task
        return await task.value
    }

    nonisolated private static func normalizedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    func isBundleExcludedFromRecovery(_ url: URL) -> Bool {
        let liveURLs: [URL?] = [
            activeBundle?.url,
            activeAudioTargetBundleURL,
            activeHDRIBundleURL,
            activeObjectBundleURL,
            activeRoomPlanBundleURL,
            store.appendTarget?.url,
        ]
        // Selecting a day can check many recordings; avoid resolving their paths on an idle camera.
        if finalizingBundlePaths.isEmpty, recoveringBundlePaths.isEmpty, sideCaptureJournals.isEmpty,
           liveURLs.allSatisfy({ $0 == nil }) { return false }
        let p = Self.normalizedPath(url)
        if finalizingBundlePaths.contains(p) || recoveringBundlePaths.contains(p) || sideCaptureJournals[p] != nil {
            return true
        }
        for candidate in liveURLs {
            if let candidate, Self.normalizedPath(candidate) == p { return true }
        }
        return false
    }

    private func pruneAndFindUnscannedRecoveryRoots() -> [URL] {
        let connected = storage.connectedRoots().map(\.url)
        let connectedPaths = Set(connected.map(Self.normalizedPath))
        scannedRecoveryRootPaths.formIntersection(connectedPaths)
        return connected.filter { !scannedRecoveryRootPaths.contains(Self.normalizedPath($0)) }
    }

    /// Scans `roots` for orphan `.witness` bundles off the main actor, re-checking the live
    /// active/finalizing bundle exclusion set on `@MainActor` immediately before repairing each candidate.
    private func runOrphanRecovery(in roots: [URL], refreshLibraryIfRecovered: Bool) async {
        guard !roots.isEmpty else { return }
        for root in roots {
            scannedRecoveryRootPaths.insert(Self.normalizedPath(root))
        }
        let candidates = await Task.detached(priority: .utility) { () -> [URL] in
            let fm = FileManager.default
            var seen = Set<String>()
            var found: [URL] = []
            for root in roots {
                guard let items = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for url in items where url.pathExtension.lowercased() == "witness" {
                    let std = url.standardizedFileURL.resolvingSymlinksInPath().path
                    guard seen.insert(std).inserted else { continue }
                    guard (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                    if TakeRecovery.needsRecovery(bundleURL: url) {
                        found.append(url)
                    }
                }
            }
            found.sort { $0.lastPathComponent < $1.lastPathComponent }
            return found
        }.value

        var recovered: [RecoveryReport] = []
        for url in candidates {
            guard !isBundleExcludedFromRecovery(url) else { continue }
            let key = Self.normalizedPath(url)
            recoveringBundlePaths.insert(key)
            let report = await TakeRecovery.recoverBundle(at: url)
            recoveringBundlePaths.remove(key)
            if let report {
                recovered.append(report)
            }
        }
        if !recovered.isEmpty {
            var existing = store.recoveries
            for report in recovered where !existing.contains(where: { $0.bundleName == report.bundleName }) {
                existing.append(report)
            }
            store.recoveries = existing
            if refreshLibraryIfRecovered {
                await refreshLibrary()
            }
        }
    }

    private func needsForegroundRestart() -> Bool {
        if store.sessionError != nil { return true }
        #if targetEnvironment(simulator)
        return false
        #else
        switch store.sessionOwner {
        case .avCapture:
            let eff = effectiveSetup()
            return !store.isSessionReady || !avCapture.isRunning || avCapture.needsRebuild(for: eff, front: effectiveIsFront(for: eff))
        case .arWorld:
            return !store.isSessionReady || arScan.purpose == nil
        case .arFace:
            return !store.isSessionReady || !faceScan.isOpen
        case .avPhoto:
            return !store.isSessionReady || !hdriEngine.isOpen
        case .audioOnly:
            return !store.isSessionReady || !audioTools.isRunning
        case .transitioning:
            return false
        case .objectCapture:
            return !store.isSessionReady || (ObjectCaptureEngine.isSupported && store.objectCaptureSession == nil && !isObjectCaptureActive)
        case .roomPlan:
            return !store.isSessionReady
        case .lensCalibration:
            return !store.isCalibrating
        default:
            return false
        }
        #endif
    }

    func enterForeground() {
        Task { @MainActor [weak self] in await self?.refreshScripts() }
        AppForegroundGate.setBackgrounded(false)
        let wasBackgrounded = isBackgrounded
        isBackgrounded = false
        AppLogger.info("app", "enterForeground owner=\(store.sessionOwner.label) mode=\(store.mode.rawValue)")
        lifecycleGeneration &+= 1
        clockSync.refreshWallClockAnchorIfIdle()
        let prevCam = store.permissions.camera
        let prevMic = store.permissions.microphone
        refreshPermissions()
        let permsChanged = prevCam != store.permissions.camera || prevMic != store.permissions.microphone
        if wasBackgrounded || storageRefreshTask == nil { refreshStorageAfterChange() }
        #if !targetEnvironment(simulator)
        if store.interfaceOrientation != .unknown {
            sensors.setInterfaceOrientation(store.interfaceOrientation)
        }
        sensors.wake()
        #endif

        // Recover orphans on any newly connected/reconnected external storage root.
        if started && !scannedRecoveryRootPaths.isEmpty {
            let newRoots = pruneAndFindUnscannedRecoveryRoots()
            if !newRoots.isEmpty {
                Task { @MainActor [weak self] in
                    await self?.runOrphanRecovery(in: newRoots, refreshLibraryIfRecovered: true)
                }
            }
        }

        // Resume or refresh Wi-Fi offload server if it was active before backgrounding.
        offloadStopTask?.cancel()
        offloadStopTask = nil
        if let resume = offloadResumeConfig {
            offloadResumeConfig = nil
            if offloadDesiredEnabled {
                let st = offloadServer.status
                if st.isRunning && st.activeConnections > 0 {
                    store.offload = st
                } else {
                    startOffloadServer(requirePIN: resume.requirePIN, pin: resume.pin)
                }
            }
        } else if store.offload.isRunning {
            store.offload = offloadServer.status
        }

        #if !targetEnvironment(simulator)
        if needsGearRediscovery && !isRequestingCorePermissions && !isDiscoveringGear && backgroundStopTask == nil {
            needsGearRediscovery = false
            Task { @MainActor [weak self] in
                guard let self, !self.isBackgrounded else { return }
                if self.canTransitionSession() {
                    await self.stopSessionAll()
                    guard !self.isBackgrounded else { self.needsGearRediscovery = true; return }
                    _ = await self.performGearDiscovery(gearPath: self.launchGearPath)
                    self.refreshAudioRoute()
                    if !self.isBackgrounded && !self.isModalPaused && self.canAutoReconcile
                        && self.canTransitionSession() && self.prepareCaptureTask == nil {
                        self.reconcileSession(forceRestart: true)
                    }
                } else {
                    self.needsGearRediscovery = true
                }
            }
        } else if !isModalPaused && canAutoReconcile && backgroundStopTask == nil
                    && !isStopping && stopTask == nil && activePartKind == nil && !store.phase.isActivelyRecording {
            reconcileIfNeeded(permissionsChanged: permsChanged)
        }
        #else
        if !isModalPaused && canAutoReconcile && backgroundStopTask == nil {
            reconcileIfNeeded(permissionsChanged: permsChanged)
        }
        #endif

        if needsThumbnailRefresh, let first = store.recordings.first {
            Task { @MainActor [weak self] in
                guard let self, !self.isBackgrounded, !AppForegroundGate.isBackgrounded else { return }
                let thumb = await VideoDeveloper.shared.loadThumbnail(for: first, maxSize: 160)
                guard !self.isBackgrounded, !AppForegroundGate.isBackgrounded else { return }
                if self.store.recordings.first?.id == first.id {
                    self.store.latestThumbnail = thumb
                    self.store.didLoadLibrary = true
                    self.needsThumbnailRefresh = false
                }
            }
        }
        pumpAutoSaveQueue()
    }

    func enterBackground() {
        AppForegroundGate.setBackgrounded(true)
        isBackgrounded = true
        pendingToolOpen = nil
        clearSessionTrouble()
        clearCameraFeedback()
        store.isSessionReady = false
        if previz.opening != nil { previz.opening = .cancelled }
        cancelPendingModeReconcile()
        AppLogger.info("app", "enterBackground owner=\(store.sessionOwner.label) mode=\(store.mode.rawValue)")
        store.cameraControlFullscreen = false
        lifecycleGeneration &+= 1
        backgroundGeneration &+= 1
        let bgGen = lifecycleGeneration
        countdownTask?.cancel()
        countdownTask = nil
        var cancelledScanFirstCountdown = false
        if case .countdown = store.phase {
            cancelledScanFirstCountdown = isScanFirstFlow && activeBundle != nil
            store.phase = .idle
        }
        pendingAutoStartOnStill = false
        if store.phase == .idle { leavePreviz() }
        pauseAutoSaveForRecording()
        if exportTask != nil {
            cancelExport()
        }
        suspendOffloadForBackground()
        AppLogger.shared.flushAsync()

        // Detach hosted spatial-capture views synchronously before async engine close so
        // SwiftUI's `HostedUIView.updateUIView` cannot re-attach a closing view.
        let hasActiveSpatialScan = isObjectOrRoomPlanActive
        #if !targetEnvironment(simulator)
        if store.objectCaptureSession != nil {
            store.objectCaptureSession = nil
        }
        if store.roomCaptureView != nil {
            store.roomCaptureView = nil
        }
        #endif

        let hasActiveCapture = store.phase.isActivelyRecording
            || activePartKind != nil
            || stopTask != nil
            || cancelledScanFirstCountdown
            || isHDRICaptureInFlight
        let hasWaitingWork = store.phase.isWaiting
            || prepareCaptureTask != nil
            || hdriCaptureTask != nil
            || isFinalizingBundle
            || isFinishingDoItAll
        roomPlanStartGeneration &+= 1
        roomPlanStartTask?.cancel()
        roomPlanStartTask = nil
        isStartingRoomPlan = false
        objectCaptureStartGeneration &+= 1
        isStartingObjectCapture = false

        let hasActiveAudioTool = isAudioToolActive || isStartingAudioTool || isStoppingAudioTool || audioToolStopTask != nil
        let needsGuard = hasActiveCapture || hasWaitingWork || hasActiveSpatialScan || hasActiveAudioTool

        let previousBgTask = backgroundStopTask
        backgroundStopTaskID = bgGen

        if needsGuard {
            let bgToken = beginBackgroundGuard(reason: "finalize-on-background")
            if hasActiveCapture {
                activeBundle?.endedBy = activeBundle?.endedBy ?? "App moved to background"
            }
            backgroundStopTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.backgroundStopTaskID == bgGen {
                        self.backgroundStopTask = nil
                    }
                    self.endBackgroundGuard(bgToken)
                }
                if let previousBgTask { await previousBgTask.value }
                if let prep = self.prepareCaptureTask {
                    prep.cancel()
                    await prep.value
                }
                if hasActiveCapture
                    || self.store.phase.isActivelyRecording
                    || self.activePartKind != nil
                    || self.stopTask != nil
                    || self.isHDRICaptureInFlight
                    || self.hdriCaptureTask != nil {
                    await self.stopActiveCaptureAndFinalize(reason: "App moved to background", forceCloseBundle: true)
                }
                if self.isAudioToolActive || self.isStartingAudioTool || self.isStoppingAudioTool || self.audioToolStopTask != nil {
                    await self.stopActiveAudioTools(forBackground: true)
                }
                self.leavePreviz()
                guard self.isBackgrounded, self.lifecycleGeneration == bgGen else {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: true)
                    return
                }
                await self.stopSessionAll()
                guard self.isBackgrounded, self.lifecycleGeneration == bgGen else {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: true)
                    return
                }
                #if !targetEnvironment(simulator)
                self.sensors.sleep()
                #endif
                await AppLogger.shared.flush()
                if !self.isBackgrounded || self.lifecycleGeneration != bgGen {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: true)
                }
            }
        } else {
            lastARSessionActive = false
            activeBundle?.arSessionResetSinceScan = true
            let bgToken = beginBackgroundGuard(reason: "stop-on-background")
            backgroundStopTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.backgroundStopTaskID == bgGen {
                        self.backgroundStopTask = nil
                    }
                    self.endBackgroundGuard(bgToken)
                }
                if let previousBgTask { await previousBgTask.value }
                guard self.isBackgrounded, self.lifecycleGeneration == bgGen else {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: self.needsForegroundRestart())
                    return
                }
                await self.stopSessionAll()
                guard self.isBackgrounded, self.lifecycleGeneration == bgGen else {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: true)
                    return
                }
                #if !targetEnvironment(simulator)
                self.sensors.sleep()
                #endif
                await AppLogger.shared.flush()
                if !self.isBackgrounded || self.lifecycleGeneration != bgGen {
                    self.reconcileAfterBackgroundTaskIfForeground(bgGen: bgGen, forceRestart: true)
                }
            }
        }
    }

    private func reconcileAfterBackgroundTaskIfForeground(bgGen: UInt64, forceRestart: Bool) {
        guard backgroundStopTaskID == bgGen else { return }
        backgroundStopTask = nil
        guard !isBackgrounded, !isModalPaused, previz.opening == nil else { return }
        #if !targetEnvironment(simulator)
        if needsGearRediscovery && !isRequestingCorePermissions && !isDiscoveringGear {
            enterForeground()
            return
        }
        #endif
        if canAutoReconcile && !isStopping && stopTask == nil && activePartKind == nil && !store.phase.isActivelyRecording {
            reconcileSession(forceRestart: forceRestart)
        }
    }

    private func suspendOffloadForBackground() {
        let st = offloadServer.status
        guard st.isRunning || offloadDesiredEnabled else { return }
        offloadResumeConfig = (
            requirePIN: st.isRunning ? st.requirePIN : offloadDesiredRequirePIN,
            pin: st.pin.isEmpty ? nil : st.pin
        )
        offloadGeneration &+= 1
        offloadStartTask?.cancel()
        offloadStartTask = nil
        offloadStopTask?.cancel()
        offloadStopTask = nil
        guard st.isRunning else { return }
        if st.activeConnections > 0 {
            let bgToken = beginBackgroundGuard(reason: "offload-drain")
            offloadStopTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.offloadStopTask = nil
                    self.endBackgroundGuard(bgToken)
                }
                for _ in 0..<20 {
                    guard self.isBackgrounded, !Task.isCancelled, self.offloadServer.status.activeConnections > 0 else { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                guard self.isBackgrounded, !Task.isCancelled else { return }
                self.offloadServer.stop()
                self.store.offload = self.offloadServer.status
            }
        } else {
            offloadServer.stop()
            store.offload = offloadServer.status
        }
    }

    private func stopActiveAudioTools(forBackground: Bool) async {
        audioToolGeneration &+= 1
        if let pending = audioToolStartTask {
            pending.cancel()
            audioToolStartTask = nil
            await pending.value
        }
        isStartingAudioTool = false
        while let inFlightStop = audioToolStopTask {
            let waitedID = audioToolStopTaskID
            await inFlightStop.value
            if audioToolStopTaskID == waitedID {
                audioToolStopTask = nil
                break
            }
        }
        isStoppingAudioTool = true
        defer { isStoppingAudioTool = false }
        #if targetEnvironment(simulator)
        if store.isRecordingWildTrack {
            simulator.stopWildTrack()
        }
        if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing || store.irSnapshot.phase == .analyzing {
            let targetURL = activeAudioTargetBundleURL
            let targetIsNew = activeAudioTargetIsNew
            activeAudioTargetBundleURL = nil
            activeAudioTargetIsNew = false
            simulator.cancelIRCapture()
            if let targetURL {
                await finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
        isStoppingAudioTool = false
        if forBackground && store.doItAll.active && !isFinishingDoItAll {
            await finishDoItAllAsync(reconcileAfter: false)
        }
        #else
        if store.isRecordingWildTrack {
            let targetURL = activeAudioTargetBundleURL
            let targetIsNew = activeAudioTargetIsNew
            let info = await audioTools.stopWildTrack(discard: false)
            store.isRecordingWildTrack = false
            if let targetURL, activeAudioTargetBundleURL.map({ Self.sameBundleURL($0, targetURL) }) == true {
                activeAudioTargetBundleURL = nil
                activeAudioTargetIsNew = false
            }
            if let info {
                insertRecentWildTrack(info)
                if let targetURL {
                    await finishSideCapture(
                        at: targetURL,
                        succeeded: true,
                        isNew: targetIsNew,
                        relPaths: ["audio/\(info.filename)", "audio/wild_tracks.json"]
                    )
                }
            } else if let targetURL {
                await finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
        if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing || store.irSnapshot.phase == .analyzing {
            let method = store.irSnapshot.method
            let targetURL = activeAudioTargetBundleURL
            let targetIsNew = activeAudioTargetIsNew
            activeAudioTargetBundleURL = nil
            activeAudioTargetIsNew = false
            audioTools.cancelIRCapture()
            store.irSnapshot = IRSnapshot(phase: .idle, method: method)
            if let targetURL {
                await finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
        isStoppingAudioTool = false
        if forBackground && store.doItAll.active && !isFinishingDoItAll {
            await finishDoItAllAsync(reconcileAfter: false)
        }
        #endif
    }

    func pauseForModal(allowPassiveCalibration: Bool) {
        store.cameraControlFullscreen = false
        if previz.opening != nil { previz.opening = .cancelled }
        guard canTransitionSession() else {
            pendingModalPauseAllowPassive = (pendingModalPauseAllowPassive ?? false) || allowPassiveCalibration
            return
        }
        pendingModalPauseAllowPassive = nil
        modalPauseDepth += 1
        guard modalPauseDepth == 1 else { return }
        pendingToolOpen = nil
        clearSessionTrouble()
        clearCameraFeedback()
        store.isSessionReady = false
        leavePreviz()
        cancelPendingModeReconcile()
        modalGeneration &+= 1
        lastARSessionActive = false
        activeBundle?.arSessionResetSinceScan = true

        #if !targetEnvironment(simulator)
        let mGen = modalGeneration
        if allowPassiveCalibration,
           isModalPaused,
           !isBackgrounded,
           canAutoReconcile,
           !didAttemptPassiveCalibration,
           store.permissions.camera == .granted,
           store.calibrations.isEmpty,
           !store.isCalibrating {
            didAttemptPassiveCalibration = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard self.isModalPaused, self.modalGeneration == mGen else { return }
                guard !self.isBackgrounded else {
                    await self.stopSessionAll()
                    return
                }
                await self.runLensCalibrationInternal(resumeAfter: false, requireModalPaused: true, modalGen: mGen)
            }
            return
        }
        #endif

        enqueueSessionStop()
    }

    private func applyPendingModalPauseIfNeeded() {
        if store.isSessionReady { retryWhenIdle = false }
        if retryWhenIdle, pendingModalPauseAllowPassive == nil { reconcileIfStranded() }
        guard let allowPassive = pendingModalPauseAllowPassive, canTransitionSession() else { return }
        pendingModalPauseAllowPassive = nil
        pauseForModal(allowPassiveCalibration: allowPassive)
    }

    func resumeFromModal() {
        pendingModalPauseAllowPassive = nil
        guard modalPauseDepth > 0 else { return }
        modalPauseDepth = max(0, modalPauseDepth - 1)
        guard modalPauseDepth == 0 else { return }
        modalGeneration &+= 1
        guard !isBackgrounded else { return }
        #if !targetEnvironment(simulator)
        avCapture.reapplyAudioSession()
        #endif
        if canAutoReconcile {
            reconcileSession(forceRestart: true)
        }
    }

    func reconcileSessionIfIdle() {
        applyPendingModalPauseIfNeeded()
        guard !isBackgrounded, !isModalPaused, canAutoReconcile, canTransitionSession() else { return }
        reconcileIfNeeded(permissionsChanged: false)
    }

    private func reconcileIfStranded() {
        guard !store.isSessionReady, store.sessionProblem == nil, sessionTrouble == nil,
              sessionRequestSeq != strandedRestartSeq,
              !isSessionTransitioningOrQueued, modeReconcileTask == nil, prepareCaptureTask == nil,
              !isStopping, !store.isCalibrating, pendingModalPauseAllowPassive == nil,
              sessionIsForeground, canAutoReconcile, canTransitionSession(allowBetween: true),
              desiredOwner() != .none else { return }
        AppLogger.info("backend", "restarting idle camera after stop or cancellation")
        reconcileSession(forceRestart: true)
        // An engine that repeatedly cancels its own open must not cause an endless start loop.
        strandedRestartSeq = sessionRequestSeq
    }

    /// Reconciles without bumping `sessionRequestSeq` and tearing down an already-starting or
    /// healthy session for the same target (e.g. when returning to `.active` after dismissing a
    /// system permission alert).
    private func reconcileIfNeeded(permissionsChanged: Bool) {
        guard previz.opening == nil else { return }
        if modeReconcileTask != nil && !permissionsChanged { return }
        if !permissionsChanged, interruptionGrace != nil || sessionTrouble == .recovering { return }
        let target = desiredOwner()
        if isSessionTransitioningOrQueued {
            if permissionsChanged || inFlightSessionTarget != target {
                reconcileSession(forceRestart: permissionsChanged)
            } else {
                AppLogger.debug("session", "reconcileIfNeeded: joined in-flight \(target.label)")
            }
            return
        }
        let force = permissionsChanged || needsForegroundRestart()
        if store.sessionOwner != target || force {
            reconcileSession(forceRestart: force)
        }
    }

    func retrySession() {
        guard sessionIsForeground, canAutoReconcile, previz.opening == nil else {
            AppLogger.info("backend", "camera retry deferred until the camera resumes")
            return
        }
        guard canTransitionSession(allowCancelCountdown: true, allowBetween: true) else {
            guard !isSessionTransitioningOrQueued else {
                AppLogger.info("backend", "camera already starting")
                return
            }
            strandedRestartSeq = nil
            clearSessionTrouble()
            retryWhenIdle = true
            AppLogger.info("backend", "camera retry deferred until capture finishes")
            return
        }
        // A forced submission cancels the old start and waits behind any teardown. Never
        // cancel a start before we know we can replace it (e.g. while preparing a take).
        strandedRestartSeq = nil
        AppLogger.info("backend", "camera retry requested")
        let keepTimeout = isSessionTransitioningOrQueued && store.sessionProblem?.kind == .timedOut
        reconcileSession(forceRestart: true, preservingProblem: keepTimeout)
    }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        guard orientation != .unknown else { return }
        guard store.interfaceOrientation != orientation || lastSyncedOrientation != orientation else { return }
        store.interfaceOrientation = orientation
        lastSyncedOrientation = orientation
        avCapture.setInterfaceOrientation(orientation)
        arScan.setInterfaceOrientation(orientation)
        faceScan.setInterfaceOrientation(orientation)
        hdriEngine.setInterfaceOrientation(orientation)
        audioTools.setInterfaceOrientation(orientation)
        sensors.setInterfaceOrientation(orientation)
    }

    func requestCorePermissions() async {
        #if targetEnvironment(simulator)
        launchRefused = false
        refreshPermissions()
        reconcileSession()
        #else
        guard !isRequestingCorePermissions else { return }
        isRequestingCorePermissions = true
        let prevCam = store.permissions.camera
        let prevMic = store.permissions.microphone
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        if AVAudioApplication.shared.recordPermission == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
        }
        refreshPermissions()
        let permissionsChanged = prevCam != store.permissions.camera || prevMic != store.permissions.microphone

        // Wait for any in-flight startup discovery so two `.photo` probe sessions never overlap.
        if let existing = gearDiscoveryTask {
            _ = await existing.value
        }

        // Re-run GearDiscovery now that camera/mic TCC is resolved so FOA/ProRAW/ConstantColor
        // probe accurately, stopping any premature session (e.g. opened without mic) first.
        var didStopOwner = false
        if permissionsChanged || !store.didDiscoverGear || store.gear.isEmpty {
            if isBackgrounded {
                needsGearRediscovery = true
            } else if canTransitionSession() && prepareCaptureTask == nil {
                let coordOwner = await coordinator.currentOwner
                if store.sessionOwner != .none || coordOwner != .none {
                    await stopSessionAll()
                    didStopOwner = true
                }
                if !isBackgrounded {
                    _ = await performGearDiscovery(gearPath: launchGearPath)
                } else {
                    needsGearRediscovery = true
                }
            } else {
                needsGearRediscovery = true
            }
        }

        isRequestingCorePermissions = false
        refreshAudioRoute()
        if !isBackgrounded && !isModalPaused && canAutoReconcile
            && canTransitionSession() && prepareCaptureTask == nil {
            let shouldForce = permissionsChanged || didStopOwner || store.sessionOwner != .none || store.sessionError != nil
            reconcileSession(forceRestart: shouldForce)
        }
        #endif
    }

    func requestOptionalPermission(_ kind: OptionalPermission) async {
        #if targetEnvironment(simulator)
        switch kind {
        case .location: store.permissions.location = .granted
        case .motion: store.permissions.motion = .granted
        case .speech: store.permissions.speech = .granted
        case .photos: store.permissions.photos = .granted
        case .externalStorage: break
        }
        #else
        switch kind {
        case .location:
            sensors.requestLocationPermission()
        case .motion:
            sensors.requestMotionPermission()
        case .speech:
            _ = await PrompterEngine.requestSpeechPermission()
        case .photos:
            _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        case .externalStorage:
            _ = await StorageManager.requestExternalStorageAccess()
            refreshStorageTargets()
        }
        refreshPermissions()
        #endif
        if case .speech = kind { await refreshSpeechModelStatus() }
    }

    func refreshPermissions() {
        #if targetEnvironment(simulator)
        store.permissions = PermissionsSnapshot(
            camera: launchRefused ? .denied : .granted,
            microphone: .granted,
            location: .granted,
            motion: .granted,
            speech: .granted,
            photos: .granted
        )
        #else
        let cam: PermissionState = switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .notDetermined: .undetermined
        default: .denied
        }
        let mic: PermissionState = switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .undetermined: .undetermined
        default: .denied
        }
        let photos: PermissionState = switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: .granted
        case .notDetermined: .undetermined
        default: .denied
        }
        store.permissions = PermissionsSnapshot(
            camera: cam,
            microphone: mic,
            location: sensors.locationPermissionState(),
            motion: sensors.motionPermissionState(),
            speech: PrompterEngine.speechPermissionState(),
            photos: photos
        )
        #endif
    }

    // MARK: - Mode, Camera & Setup

    @discardableResult
    private func cancelPendingModeReconcile() -> Bool {
        modeReconcileTask?.cancel()
        modeReconcileTask = nil
        let force = pendingModeForceRestart
        pendingModeForceRestart = false
        return force
    }

    private func canSwitchInPlace(to target: SessionOwner, forceRestart: Bool) -> Bool {
        guard !forceRestart else { return false }
        if case .arWorld = store.sessionOwner, case .arWorld = target { return true }
        if case .avPhoto = store.sessionOwner, case .avPhoto = target { return true }
        return false
    }

    private func scheduleModeReconcile(forceRestart: Bool) {
        let force = pendingModeForceRestart || forceRestart || sessionTrouble != nil
        clearSessionTrouble()
        if force || desiredOwner() != store.sessionOwner {
            resetCoaching()
            store.isSessionReady = false
        }
        modeReconcileTask?.cancel()
        modeReconcileTask = nil
        guard !isBackgrounded, !isModalPaused else {
            pendingModeForceRestart = false
            return
        }
        pendingModeForceRestart = force
        let delayNs = desiredOwner() == .objectCapture ? Self.objectCaptureDebounceNs : Self.modeSwitchDebounceNs
        modeReconcileTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: delayNs) } catch { return }
            guard let self, !Task.isCancelled else { return }
            let shouldForce = self.pendingModeForceRestart
            self.pendingModeForceRestart = false
            self.modeReconcileTask = nil
            guard !self.isBackgrounded, !self.isModalPaused else { return }
            let target = self.desiredOwner()
            #if !targetEnvironment(simulator)
            // A quick round trip may have detached only the view, leaving the staging session live.
            if !shouldForce, target == .objectCapture, self.store.sessionOwner == .objectCapture,
               !self.isSessionTransitioningOrQueued, self.store.sessionError == nil,
               self.store.objectCaptureSession == nil {
                if self.objectCapture.session != nil {
                    self.startObjectCaptureStagingPreview()
                    self.sessionDidSettle(target, seq: self.sessionRequestSeq)
                } else {
                    self.reconcileSession(forceRestart: true)
                }
                return
            }
            #endif
            // Object startup can reject a stale selection before the request sequence changes.
            if !shouldForce, target != .none, target != .objectCapture, self.store.sessionError == nil,
               self.isSessionTransitioningOrQueued, self.inFlightSessionTarget == target { return }
            let allowInPlace = self.canSwitchInPlace(to: target, forceRestart: shouldForce)
            self.reconcileSession(forceRestart: shouldForce, allowInPlace: allowInPlace)
        }
    }

    private func cancelStartingScan() {
        if isStartingRoomPlan {
            AppLogger.info("roomplan", "cancelled room scan startup to leave the tool")
            roomPlanCancel()
        }
        if isStartingObjectCapture {
            AppLogger.info("session", "cancelled object scan startup to leave the tool")
            objectCaptureCancel()
        }
    }

    private func detachLeavingSpatialPreviews(fromMode: CaptureMode, fromScan: ScanSubmode) {
        #if !targetEnvironment(simulator)
        guard fromMode == .scan else { return }
        if fromScan == .object && !(store.mode == .scan && store.scanSubmode == .object && !store.survey.active) {
            objectCaptureStartGeneration &+= 1
            store.objectCaptureSession = nil
        }
        if fromScan == .room && !(store.mode == .scan && store.scanSubmode == .room && !store.survey.active) {
            store.roomCaptureView = nil
        }
        #endif
    }

    /// `.take` and `.dual` both mean Capture; `store.captureMode` decides how many cameras film.
    func selectMode(_ requested: CaptureMode) {
        pendingToolOpen = nil
        let mode = requested == .take || requested == .dual ? store.captureMode : requested
        if mode != store.mode { cancelStartingScan() }
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "switching modes")
            return
        }
        if mode == .scan, store.didDiscoverGear, !canOpenScan(store.scanSubmode) { return }
        if store.previzActive {
            guard mode != .take && mode != .dual else { return }
            leavePreviz()
        }
        let prev = store.mode
        guard prev != mode else { return }

        // Never leave a Do It All run silently open (with `activeBundle` hijacking standalone captures).
        if store.doItAll.active && mode != .doItAll {
            if prev == .doItAll {
                store.showToast("End Guided Set Capture first")
                return
            }
            finishDoItAll()
            return
        }

        let oldSetup = store.setup
        let oldFront = effectiveIsFront(for: effectiveSetup(from: oldSetup))

        if mode == .take {
            if let saved = savedTakeWayID {
                store.ways.select(saved)
                savedTakeWayID = nil
            }
            if store.setup.what == .scan && store.isFront && !store.doItAll.active {
                store.isFront = false
            }
        }

        if store.survey.active && mode != .scan {
            store.survey.active = false
        }
        store.mode = mode
        if store.toolCapture != nil { store.postTakeBanner = nil }
        detachLeavingSpatialPreviews(fromMode: prev, fromScan: store.scanSubmode)
        store.telemetry.activeFallbackNote = nil
        refreshScanStage()

        let eff = effectiveSetup()
        let newFront = effectiveIsFront(for: eff)
        if store.setup != oldSetup {
            applySetupSideEffects(store.setup, previous: oldSetup, frontOverride: newFront)
        } else if oldFront != newFront {
            let oldFPS = oldSetup[keyPath: oldSetup.lead(front: oldFront)].fps
            let newFPS = eff[keyPath: eff.lead(front: newFront)].fps
            if oldFPS != newFPS {
                clockSync.configureTimecode(source: eff.files.timecode, fps: newFPS)
            }
        }
        publishSetupEstimates(eff, front: newFront)

        let target = desiredOwner()
        let hadError = (store.sessionError != nil)
        var forceRestart = hadError
        #if !targetEnvironment(simulator)
        if !forceRestart, case .avCapture = target {
            switch store.sessionOwner {
            case .avCapture:
                if avCapture.needsRebuild(for: eff, front: newFront) {
                    forceRestart = true
                }
            case .transitioning:
                if case .avCapture = inFlightSessionTarget {
                    if let last = lastRequestedAVConfig {
                        if !AVCaptureEngine.isSameRig(last.setup, frontA: last.front, eff, frontB: newFront, gear: store.gear) {
                            forceRestart = true
                        }
                    } else {
                        forceRestart = true
                    }
                }
            default:
                break
            }
        } else if !forceRestart, case .arWorld = target, case .arWorld = store.sessionOwner, target == store.sessionOwner {
            if arScan.needsRebuild(for: eff) {
                forceRestart = true
            }
        }
        #endif

        // 0 ms fast path: switching Take <-> Dual <-> Do It All when the hardware Rig (or ARKit owner)
        // is identical reuses the live session without tearing down, clearing preview, or flashing.
        if !forceRestart, !pendingModeForceRestart,
           target != .none,
           target == store.sessionOwner,
           (target != .objectCapture || store.objectCaptureSession != nil),
           store.isSessionReady,
           sessionSubmitQueue.isEmpty,
           inFlightSessionTarget == target {
            cancelPendingModeReconcile()
            #if !targetEnvironment(simulator)
            if case .avCapture = target {
                avCapture.updateSetup(eff, front: newFront)
            } else if case .arWorld = target, !arScan.needsRebuild(for: eff) {
                arScan.updateSetup(eff)
            }
            #endif
            AppLogger.info("session", "selectMode \(prev.rawValue) -> \(mode.rawValue): reused \(target.label) (0 ms)")
            return
        }

        // If the exact same target/rig is already starting, join it instead of bumping seq and aborting it.
        if !forceRestart, !pendingModeForceRestart,
           !hadError,
           target != .none, target != .objectCapture,
           case .transitioning = store.sessionOwner,
           inFlightSessionTarget == target {
            cancelPendingModeReconcile()
            AppLogger.info("session", "selectMode \(prev.rawValue) -> \(mode.rawValue): joined in-flight \(target.label)")
            return
        }

        let allowInPlace = canSwitchInPlace(to: target, forceRestart: forceRestart || pendingModeForceRestart)
        store.sessionError = nil
        if forceRestart || target != store.sessionOwner {
            store.focusPoint = nil
            resetLockUIState()
            if !allowInPlace {
                store.frameHub.clearAll()
            }
        }
        AppLogger.info("session", "selectMode \(prev.rawValue) -> \(mode.rawValue) target=\(target.label) force=\(forceRestart) inPlace=\(allowInPlace)")
        scheduleModeReconcile(forceRestart: forceRestart)
    }

    private func refreshScanStage() {
        guard store.mode == .scan, store.didDiscoverGear else { return }
        if store.scanSubmode == .object {
            store.objectCapture.stage = store.gear.supportsObjectCapture || store.isSimulated ? .ready : .unsupported
        }
        if store.scanSubmode == .room {
            store.roomPlan = RoomPlanSnapshot(stage: store.gear.supportsRoomPlan || store.isSimulated ? .idle : .unsupported)
        }
    }

    private func canOpenScan(_ sub: ScanSubmode) -> Bool {
        guard store.didDiscoverGear else { return false }
        guard store.gear.supports(sub) else {
            store.showToast("\(ToolCapture.scan(sub).title) isn't available on this iPhone")
            return false
        }
        return true
    }

    func selectScanSubmode(_ sub: ScanSubmode) {
        pendingToolOpen = nil
        if store.didDiscoverGear, !canOpenScan(sub) { return }
        if sub != store.scanSubmode { cancelStartingScan() }
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "switching scan modes")
            return
        }
        let prevSub = store.scanSubmode
        guard prevSub != sub else { return }
        let hadError = (store.sessionError != nil)
        store.scanSubmode = sub
        store.scanProgress = ScanProgress()
        store.sessionError = nil
        if store.mode == .scan {
            detachLeavingSpatialPreviews(fromMode: store.mode, fromScan: prevSub)
            refreshScanStage()
            store.focusPoint = nil
            resetLockUIState()
            store.frameHub.clearAll()
            AppLogger.info("session", "selectScanSubmode -> \(sub.rawValue) force=\(hadError)")
            scheduleModeReconcile(forceRestart: hadError)
        }
    }

    func selectHDRISubmode(_ sub: HDRISubmode) {
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "switching HDRI modes")
            return
        }
        guard store.hdriSubmode != sub else { return }
        let hadError = (store.sessionError != nil)
        store.hdriSubmode = sub
        store.sessionError = nil
        if store.mode == .hdri {
            store.focusPoint = nil
            AppLogger.info("session", "selectHDRISubmode -> \(sub.rawValue) force=\(hadError)")
            // Reconfigure HDRIEngine's existing AVCaptureSession in place when healthy.
            scheduleModeReconcile(forceRestart: hadError)
        }
    }

    func selectAudioSubmode(_ sub: AudioSubmode) {
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "switching audio modes")
            return
        }
        guard store.audioSubmode != sub else { return }
        store.audioSubmode = sub
        guard store.mode == .audio else { return }
        if store.sessionError != nil {
            store.sessionError = nil
            reconcileSession(forceRestart: true)
        } else if (store.sessionOwner == .audioOnly && store.isSessionReady) || inFlightSessionTarget == .audioOnly {
            // All audio submodes share `.audioOnly`; never abort an in-flight audioTools.openAsync().
            return
        } else {
            reconcileSession()
        }
    }

    // MARK: Viewfinder modes, cameras, setup and tools

    func selectViewfinderMode(_ mode: ViewfinderMode) {
        switch mode {
        case .capture:
            pendingToolOpen = nil
            if store.toolCapture != nil { endToolCapture(); return }
            guard store.mode != .take, store.mode != .dual else { return }
            selectMode(store.captureMode)
        case .scan:
            beginToolCapture(.scan(store.scanSubmode))
        case .light:
            beginToolCapture(.hdri)
        }
    }

    private func enterScan(_ sub: ScanSubmode) {
        guard canOpenScan(sub) else { return }
        if store.mode == .scan {
            selectScanSubmode(sub)
        } else {
            store.scanSubmode = sub
            store.scanProgress = ScanProgress()
            selectMode(.scan)
        }
    }

    private func captureSnapshot() -> CaptureSnapshot {
        let eff = effectiveSetup()
        let front = effectiveIsFront(for: eff)
        return CaptureSnapshot(setup: store.setup, front: store.isFront, mode: store.mode, fps: eff[keyPath: eff.lead(front: front)].fps)
    }

    /// Publishes mode, camera and preset changes already written to the store, without touching the session.
    private func publishCaptureChange(from old: CaptureSnapshot) {
        store.focusPoint = nil
        resetLockUIState()
        store.frameHub.clearAll()
        store.telemetry.activeFallbackNote = nil
        store.sessionError = nil
        refreshScanStage()

        let eff = effectiveSetup()
        let front = effectiveIsFront(for: eff)
        if store.isFront != front { store.isFront = front }
        if case .between = store.phase {
            pendingAutoStartOnStill = !eff.beside && front
        }
        if store.setup != old.setup {
            applySetupSideEffects(store.setup, previous: old.setup, frontOverride: front)
        }
        let fps = eff[keyPath: eff.lead(front: front)].fps
        if store.setup != old.setup || fps != old.fps {
            clockSync.configureTimecode(source: eff.files.timecode, fps: fps)
        }
        #if targetEnvironment(simulator)
        simulator.updateSecondaryFeedFlag()
        simulator.updateReading()
        #endif
        publishSetupEstimates(eff, front: front)
    }

    /// Use the same fitted setup as makeSessionStart. The controls return before the camera opens.
    private func publishSetupEstimates(_ eff: Setup, front: Bool, opening: Bool = true) {
        store.telemetry.estimatedMBps = store.gear.estimatedMBps(eff, front: front)
        guard opening, store.mode == .take || store.mode == .dual, eff.what != .scan,
              !wantsPrevizFilm, !store.survey.active, !store.phase.isActivelyRecording,
              !isAudioToolActive, !isStartingAudioTool, !isStoppingAudioTool else { return }

        if store.telemetry.isRemainingTimeKnown {
            // Telemetry already follows the selected drive, even while the cache holds the previous one.
            updateRemainingSeconds(from: .init(
                free: store.telemetry.freeBytes, total: store.telemetry.totalBytes, source: .fallback
            ))
        }

        let camera = eff.beside && eff.screen.me && eff.face.on
            ? eff.face : eff[keyPath: eff.lead(front: front)]
        if camera.width > 0, camera.height > 0 {
            store.activePreviewAspect = CGFloat(camera.width) / CGFloat(camera.height)
        }
    }

    /// One restart for everything published. While a sheet has the camera paused, closing it does this instead.
    private func restartForCaptureChange(rollback: SessionRollback? = nil) {
        guard !isBackgrounded, !isModalPaused else { return }
        reconcileSession(forceRestart: true, rollback: rollback)
    }

    func setRecordBothCameras(_ enabled: Bool) {
        setCaptureCameras(both: enabled, front: store.isFront)
    }

    /// Which cameras film and which one is in focus, in one session change.
    private func setCaptureCameras(both: Bool, front: Bool) {
        guard store.gear.supportsMultiCam || !both else { return }
        let front = !store.setup.beside && front
        guard store.recordsBothCameras != both || store.recordBothCameras != both || store.isFront != front else { return }
        guard canTransitionSession(allowCancelCountdown: true, allowBetween: true) else {
            showBlockedTransitionToast(action: "switching cameras")
            return
        }

        leavePreviz()
        let old = captureSnapshot()
        let gear = store.gear
        let leavesSmoothMotion = both && store.videoQuality == .smoothMotion
        store.recordBothCameras = both
        let edit: (inout Setup) -> Void = { setup in
            if setup.beside {
                setup.face.on = both
            } else if both {
                setup.what = .take
            }
            // Smooth Motion is one camera without depth, so two cameras start from the default quality.
            if leavesSmoothMotion { VideoQualityPreset.bestForVFX.apply(to: &setup, gear: gear) }
        }
        // Outside Capture this only changes what Capture opens with next.
        guard store.mode == .take || store.mode == .dual else {
            store.isFront = front
            store.updateSetup(edit)
            return
        }

        store.survey.active = false
        suppressApplySetup = true
        store.updateSetup(edit)
        suppressApplySetup = false
        store.mode = store.captureMode
        store.isFront = front

        publishCaptureChange(from: old)
        AppLogger.info("session", "setCaptureCameras both=\(both) front=\(front) (\(old.mode.rawValue) -> \(store.mode.rawValue))")
        restartForCaptureChange(rollback: SessionRollback(
            front: old.front,
            setup: store.setup != old.setup ? old.setup : nil,
            wayID: nil,
            mode: old.mode,
            label: both ? "both cameras" : "one camera"
        ))
    }

    func applySetupMode(_ mode: AppSetupMode) {
        guard !store.doItAll.active else {
            store.showToast("End Guided Set Capture first")
            return
        }
        cancelStartingScan()
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "changing setup")
            return
        }
        let mode: AppSetupMode = mode == .scan ? .solo : mode
        pendingToolOpen = nil
        leavePreviz()
        store.setupMode = mode
        guard store.didDiscoverGear else {
            pendingSetupMode = mode
            return
        }
        pendingSetupMode = nil
        adoptSetupMode(mode)
        restartForCaptureChange()
    }

    /// Moves to the setup's preset and first mode. The caller restarts the session.
    private func adoptSetupMode(_ mode: AppSetupMode) {
        let gear = store.gear
        let old = captureSnapshot()
        let oldQuality = store.videoQuality
        suppressApplySetup = true
        store.ways.select(mode.wayID)
        store.updateSetup { s in
            s.adoptPreferences(from: old.setup)
            mode.apply(to: &s, gear: gear, bothCameras: store.recordBothCameras)
            if !s.beside, s.back.lens != "wide" {
                s.back.lens = "wide"
                let formats = gear.formats(s, \.back)
                if !formats.isEmpty { s.back = Gear.nearest(formats, s.back) }
            }
            // Last, because Smooth Motion turns the ARKit path off and the setup's defaults turn it on.
            oldQuality?.apply(to: &s, gear: gear)
        }
        suppressApplySetup = false

        savedTakeWayID = nil
        toolOrigin = nil
        store.survey.active = false
        store.hdriSubmode = .probe
        let scan = mode.openingScan(gear: gear)
        if let scan { store.scanSubmode = scan }
        store.scanProgress = ScanProgress()
        store.mode = store.captureMode
        store.isFront = false
        publishCaptureChange(from: old)
        AppLogger.info("session", "setup -> \(mode.rawValue) (mode=\(store.mode.rawValue), preset=\(mode.wayID))")
    }

    func beginToolCapture(_ tool: ToolCapture) {
        guard store.didDiscoverGear else {
            AppLogger.info("session", "waiting for camera discovery before opening the tool")
            pendingToolOpen = { [weak self] in self?.beginToolCapture(tool) }
            return
        }
        if store.toolCapture == tool, tool != .guidedSet || store.doItAll.active { return }
        guard !store.doItAll.active else {
            store.showToast("End Guided Set Capture first")
            return
        }
        if isStartingRoomPlan || isStartingObjectCapture {
            if let sub = ScanSubmode.allCases.first(where: { ToolCapture.scan($0) == tool }), !canOpenScan(sub) { return }
            cancelStartingScan()
        }
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "opening \(tool.title)")
            return
        }
        // Going from one tool to another still returns to where the first one started.
        let origin = toolOrigin ?? defaultToolOrigin()
        switch tool {
        case .guidedSet:
            startDoItAll()
        case .roomScan: enterScan(.room)
        case .spaceScan: enterScan(.lidar)
        case .objectScan: enterScan(.object)
        case .faceScan: enterScan(.face)
        case .hdri, .cleanPlate, .chart:
            let sub: HDRISubmode = tool == .hdri ? .probe : (tool == .chart ? .chart : .cleanPlate)
            if store.mode == .hdri {
                selectHDRISubmode(sub)
            } else {
                store.hdriSubmode = sub
                selectMode(.hdri)
            }
        }
        guard store.toolCapture == tool else { return }
        toolOrigin = origin
        store.postTakeBanner = nil
        // RoomPlan has no picture until it scans, so Room opens scanning.
        if tool == .roomScan { roomPlanStart() }
    }

    func endToolCapture() {
        pendingToolOpen = nil
        guard store.toolCapture != nil else {
            toolOrigin = nil
            return
        }
        if store.doItAll.active {
            // Saving takes a moment; finishDoItAllAsync returns to the origin once it is done.
            if toolOrigin == nil { toolOrigin = defaultToolOrigin() }
            finishDoItAll()
            return
        }
        cancelStartingScan()
        guard canTransitionSession(allowCancelCountdown: true) else {
            showBlockedTransitionToast(action: "closing this tool")
            return
        }
        returnFromTool(to: toolOrigin ?? defaultToolOrigin())
        restartForCaptureChange()
    }

    private func defaultToolOrigin() -> ToolOrigin {
        ToolOrigin(scan: store.scanSubmode, isFront: store.previzActive ? previz.wasFront : store.isFront)
    }

    /// Puts the mode, scan type and cameras back. The caller restarts the session.
    private func returnFromTool(to origin: ToolOrigin) {
        let old = captureSnapshot()
        let previousScan = store.scanSubmode
        if activeHDRIBundleURL != nil || store.mode == .hdri { resetHDRISession() }
        toolOrigin = nil
        store.appendTarget = nil
        store.scanSubmode = origin.scan
        store.hdriSubmode = .probe
        restoreCameraPreset()
        store.isFront = store.setup.beside ? false : origin.isFront
        // Record Both Cameras may have changed while the tool was open.
        store.mode = store.captureMode
        detachLeavingSpatialPreviews(fromMode: old.mode, fromScan: previousScan)
        publishCaptureChange(from: old)
    }

    func setFrontCamera(_ front: Bool) {
        guard canTransitionSession(allowCancelCountdown: true, allowBetween: true) else {
            showBlockedTransitionToast(action: "switching cameras")
            return
        }
        if store.setup.beside {
            if front {
                store.showToast("Switch off Other camera preset to flip")
            }
            return
        }

        if front { leavePreviz(restoreFront: false) }
        let prevFront = store.isFront
        let prevSetup = store.setup
        let prevWayID = store.ways.chosen

        // In Take mode with a scan-only preset (e.g. switched back from Scan with "room"),
        // flipping to front would otherwise keep forcing back-camera ARKit scan.
        var didChangeWay = false
        if front && store.mode == .take && store.setup.what == .scan && !store.doItAll.active {
            if store.ways.chosen == "room", store.ways.all.contains(where: { $0.id == "go" }) {
                store.ways.select("go")
                didChangeWay = true
            } else {
                suppressApplySetup = true
                store.updateSetup { $0.what = .take }
                suppressApplySetup = false
            }
        }

        let setupChanged = store.setup != prevSetup || didChangeWay
        if prevFront == front && !setupChanged {
            if store.sessionError != nil || (store.sessionOwner == .none && canAutoReconcile) {
                reconcileSession(forceRestart: true)
            }
            return
        }

        pendingToolOpen = nil
        store.isFront = front
        store.focusPoint = nil
        resetLockUIState()
        store.frameHub.clearAll()

        let eff = effectiveSetup()
        let effFront = effectiveIsFront(for: eff)
        if store.isFront != effFront {
            store.isFront = effFront
        }
        if case .between = store.phase {
            pendingAutoStartOnStill = !eff.beside && effFront
        }
        if setupChanged {
            applySetupSideEffects(store.setup, previous: prevSetup, frontOverride: effFront)
        } else {
            let oldCam = prevSetup[keyPath: prevSetup.lead(front: prevFront)]
            let newCam = eff[keyPath: eff.lead(front: effFront)]
            if oldCam.fps != newCam.fps {
                clockSync.configureTimecode(source: eff.files.timecode, fps: newCam.fps)
            }
        }
        #if targetEnvironment(simulator)
        simulator.updateSecondaryFeedFlag()
        simulator.updateReading()
        #endif
        publishSetupEstimates(eff, front: effFront)

        let rollback = SessionRollback(
            front: prevFront,
            setup: (!didChangeWay && store.setup != prevSetup) ? prevSetup : nil,
            wayID: didChangeWay ? prevWayID : nil,
            label: effFront ? "front camera" : "back camera"
        )
        reconcileSession(forceRestart: true, rollback: rollback)
    }

    func selectBackLens(_ lensName: String) {
        guard canTransitionSession(allowCancelCountdown: true, allowBetween: true) else {
            showBlockedTransitionToast(action: "switching lenses")
            return
        }
        if store.previzActive && lensName == "wide" { return }
        pendingToolOpen = nil
        leavePreviz()
        let wasFront = store.isFront
        let old = store.setup
        store.isFront = false
        store.focusPoint = nil
        // Suppress `applySetup`'s internal reconcile so a single `forceRestart: true` runs (and isn't clobbered).
        suppressApplySetup = true
        store.updateSetup {
            $0.back.lens = lensName
            let backFormats = store.gear.formats($0, \.back)
            if !backFormats.isEmpty {
                $0.back = Gear.nearest(backFormats, $0.back)
            }
        }
        suppressApplySetup = false
        let updated = store.setup
        let eff = effectiveSetup(from: updated)
        let effFront = effectiveIsFront(for: eff)
        if case .between = store.phase {
            pendingAutoStartOnStill = !eff.beside && effFront
        }
        let changedSetup = updated != old
        if wasFront != effFront || changedSetup {
            resetLockUIState()
            store.frameHub.clearAll()
            let oldCam = old[keyPath: old.lead(front: wasFront)]
            let newCam = updated[keyPath: updated.lead(front: effFront)]
            if oldCam.fps != newCam.fps {
                clockSync.configureTimecode(source: updated.files.timecode, fps: newCam.fps)
            }
            #if targetEnvironment(simulator)
            simulator.updateSecondaryFeedFlag()
            simulator.updateReading()
            #endif
            publishSetupEstimates(eff, front: effFront)
            let rollback = SessionRollback(
                front: wasFront,
                setup: changedSetup ? old : nil,
                wayID: nil,
                label: "\(lensName) lens"
            )
            reconcileSession(forceRestart: true, rollback: rollback)
        } else {
            reconcileSession(forceRestart: store.sessionError != nil)
        }
    }

    private func applySetupSideEffects(_ setup: Setup, previous: Setup?, frontOverride: Bool? = nil) {
        let effFront = frontOverride ?? effectiveIsFront(for: effectiveSetup(from: setup))
        let leadKP = setup.lead(front: effFront)
        let cam = setup[keyPath: leadKP]
        let prevFPS = previous.map { $0[keyPath: $0.lead(front: effFront)].fps }
        if previous?.files.timecode != setup.files.timecode || prevFPS != cam.fps {
            clockSync.configureTimecode(source: setup.files.timecode, fps: cam.fps)
        }
        if previous?.script != setup.script {
            prompter.updateConfig(setup.script)
        }
        if previous?.screen.customLUT != setup.screen.customLUT {
            loadAndApplyLUTAsync(filename: setup.screen.customLUT, updateLook: false)
        }
        if previous?.doItAllSteps != setup.doItAllSteps, !store.doItAll.active {
            let parsed = setup.doItAllSteps.compactMap(DoItAllStep.init(rawValue:))
            if !parsed.isEmpty { store.doItAll.steps = parsed }
        }
        if previous?.files.storageTargetID != setup.files.storageTargetID {
            updateSlowTelemetry(forceStorage: true)
        }
    }

    func applySetup(_ setup: Setup, previous: Setup?) {
        guard !suppressApplySetup else { return }
        if store.mode == .take && setup.what == .scan && previous?.what != .scan && !store.doItAll.active && store.isFront {
            store.isFront = false
        }
        let eff = effectiveSetup(from: setup)
        let effFront = effectiveIsFront(for: eff)
        if store.isFront != effFront && (eff.beside || store.mode == .dual) {
            store.isFront = effFront
        }
        applySetupSideEffects(setup, previous: previous, frontOverride: effFront)

        let requestBeforeEdit = sessionRequestSeq
        #if targetEnvironment(simulator)
        simulator.updateSecondaryFeedFlag()
        simulator.updateReading()
        #else
        let canReconcile = canAutoReconcile && previz.opening == nil
            && !isBackgrounded
            && !isModalPaused
            && !store.phase.isActivelyRecording
            && !store.phase.isWaiting
            && activePartKind == nil
            && stopTask == nil
            && !isFinalizingBundle
            && !isFinishingDoItAll
            && !isAudioToolActive
            && !isObjectOrRoomPlanActive
            && !isStartingRoomPlan && !isStartingObjectCapture
            && !isHDRICaptureInFlight
        let desired = desiredOwner()
        if case .avCapture = store.sessionOwner {
            let wantTracks = shouldUseARFilm(setup: eff)
            if desired != store.sessionOwner || wantTracks || avCapture.needsRebuild(for: eff, front: effFront) {
                if canReconcile {
                    reconcileSession(forceRestart: true)
                }
            } else {
                avCapture.updateSetup(eff, front: effFront)
            }
        } else if case .arWorld = store.sessionOwner {
            if canReconcile {
                if desired != store.sessionOwner {
                    reconcileSession()
                } else if arScan.needsRebuild(for: eff) {
                    reconcileSession(forceRestart: true)
                } else {
                    arScan.updateSetup(eff)
                }
            } else if !arScan.needsRebuild(for: eff) {
                // Forward non-rebuild exposure/WB/focus and preview-overlay edits while rolling.
                arScan.updateSetup(eff)
            } else if previous?.scan.showConfidence != setup.scan.showConfidence {
                arScan.setShowConfidencePreview(eff.scan.showConfidence)
            }
        } else if case .audioOnly = store.sessionOwner {
            let audioChanged = previous?.sound.bluetooth != setup.sound.bluetooth
                || previous?.sound.side != setup.sound.side
            if canReconcile {
                if desired != store.sessionOwner {
                    reconcileSession()
                } else if audioChanged {
                    reconcileSession(forceRestart: true)
                }
            }
        } else if case .transitioning = store.sessionOwner {
            if canReconcile {
                let ownerChanged = desired != inFlightSessionTarget
                let rigChanged: Bool
                if let previous {
                    rigChanged = didRigChange(from: effectiveSetup(from: previous), to: eff, target: desired)
                } else {
                    rigChanged = true
                }
                if ownerChanged || rigChanged {
                    reconcileSession(forceRestart: true)
                }
            }
        } else if case .avPhoto = store.sessionOwner {
            if canReconcile && desired != store.sessionOwner {
                reconcileSession()
            } else {
                hdriEngine.updateSetup(eff)
            }
        } else if case .none = store.sessionOwner {
            if canReconcile && desired != .none {
                reconcileSession(forceRestart: true)
            }
        }
        #endif
        let opening = isModalPaused || (sessionRequestSeq != requestBeforeEdit && inFlightSessionTarget != .none)
        publishSetupEstimates(eff, front: effFront, opening: opening)
    }

    func selectWay(_ wayID: String) {
        guard canTransitionSession(allowCancelCountdown: true) else { return }
        pendingToolOpen = nil
        if store.ways.all.first(where: { $0.id == wayID })?.setup.what == .scan {
            guard store.didDiscoverGear else {
                pendingToolOpen = { [weak self] in self?.selectWay(wayID) }
                return
            }
            guard canOpenScan(.lidar) else { return }
        }
        leavePreviz()
        let old = store.setup
        store.ways.select(wayID)
        if store.setup.beside {
            store.isFront = false
        } else if wayID == "talk" {
            store.isFront = true
        }
        if store.mode == .take || store.mode == .dual {
            savedTakeWayID = nil
            store.mode = store.captureMode
        }
        if store.setup.what == .scan && store.mode == .take {
            store.postTakeBanner = nil
            store.mode = .scan
            store.scanSubmode = .lidar
        }
        let eff = effectiveSetup()
        let effFront = effectiveIsFront(for: eff)
        if store.isFront != effFront && (eff.beside || store.mode == .dual) {
            store.isFront = effFront
        }
        store.focusPoint = nil
        resetLockUIState()
        store.frameHub.clearAll()
        applySetupSideEffects(store.setup, previous: old, frontOverride: effFront)
        #if targetEnvironment(simulator)
        simulator.updateSecondaryFeedFlag()
        simulator.updateReading()
        #endif
        publishSetupEstimates(eff, front: effFront)
        reconcileSession(forceRestart: true)
    }

    /// Converts an upright, optionally front-mirrored preview UV in `[0, 1]^2` into raw
    /// landscape-right sensor POI coordinates, matching `Viewfinder.metal`'s `vf_upright_to_raw`.
    private func uprightToRawSensorPoint(_ point: CGPoint, leadIsFront: Bool) -> CGPoint {
        let clampedX = min(1.0, max(0.0, point.x.isFinite ? point.x : 0.5))
        let clampedY = min(1.0, max(0.0, point.y.isFinite ? point.y : 0.5))
        let isMirrored: Bool
        let rotDeg: Int
        if let frame = store.frameHub.latestPrimary(), frame.isFront == leadIsFront {
            isMirrored = frame.isFront
            rotDeg = frame.sensorRotationDeg
        } else {
            isMirrored = leadIsFront
            let backRot = TurnMath.backRotation(interfaceOrientation: store.interfaceOrientation)
            rotDeg = leadIsFront ? TurnMath.frontRotation(fromBack: backRot) : backRot
        }
        let qx = isMirrored ? (1.0 - clampedX) : clampedX
        let qy = clampedY
        let normDeg = ((rotDeg % 360) + 360) % 360
        let rotSteps = ((normDeg + 45) / 90) & 3
        let raw: CGPoint = switch rotSteps {
        case 1: CGPoint(x: qy, y: 1.0 - qx)       // 90 deg CW
        case 2: CGPoint(x: 1.0 - qx, y: 1.0 - qy) // 180 deg CW
        case 3: CGPoint(x: 1.0 - qy, y: qx)       // 270 deg CW
        default: CGPoint(x: qx, y: qy)            // 0 deg
        }
        return CGPoint(x: min(1.0, max(0.0, raw.x)), y: min(1.0, max(0.0, raw.y)))
    }

    func tapToFocus(normalizedPoint: CGPoint, lock: Bool) {
        guard store.isSessionReady, sessionIsForeground, !isSessionTransitioningOrQueued,
              modeReconcileTask == nil, !store.isTrackedPreviewStarting, !previz.isStarting else { return }
        switch store.sessionOwner {
        case .avCapture:
            guard avCapture.isRunning, !avCapture.isInterrupted else { return }
            let leadFront = effectiveIsFront(for: effectiveSetup())
            avCapture.tapToFocus(point: uprightToRawSensorPoint(normalizedPoint, leadIsFront: leadFront), lock: lock)
        case .arWorld(let purpose):
            guard purpose != "hdri", arScan.isLive else { return }
            arScan.tapToFocus(point: uprightToRawSensorPoint(normalizedPoint, leadIsFront: false), lock: lock)
        case .avPhoto:
            guard hdriEngine.isOpen, !isHDRICaptureInFlight else { return }
            let photoFront = store.frameHub.latestPrimary()?.isFront ?? false
            hdriEngine.tapToFocus(point: uprightToRawSensorPoint(normalizedPoint, leadIsFront: photoFront), lock: lock)
        case .simulator:
            guard store.mode == .take || store.mode == .dual || store.mode == .hdri else { return }
        default: return
        }
        store.focusPoint = normalizedPoint
        store.focusLocked = lock
        store.reading.aeLocked = lock
        store.reading.afLocked = lock
    }

    func setEVBias(_ ev: Double) {
        let clamped = max(-4.0, min(4.0, ev))
        suppressApplySetup = true
        store.ways.setup = store.setup.with { $0.light.evBias = clamped }
        suppressApplySetup = false
        #if targetEnvironment(simulator)
        simulator.updateReading()
        #else
        if case .avCapture = store.sessionOwner {
            avCapture.setEVBias(clamped)
        } else if case .arWorld = store.sessionOwner {
            arScan.setEVBias(clamped)
        }
        #endif
    }

    func toggleAEAFLock() {
        #if targetEnvironment(simulator)
        simulator.toggleAEAFLock()
        #else
        if case .avCapture = store.sessionOwner {
            let locked = avCapture.toggleAEAFLock()
            store.reading.aeLocked = locked
            store.reading.afLocked = locked
            store.focusLocked = locked
        } else if case .arWorld = store.sessionOwner {
            let locked = arScan.toggleAEAFLock()
            store.reading.aeLocked = locked
            store.reading.afLocked = locked
            store.focusLocked = locked
        }
        #endif
    }

    func toggleAWBLock() {
        #if targetEnvironment(simulator)
        simulator.toggleAWBLock()
        #else
        if case .avCapture = store.sessionOwner {
            isAWBLockOn = avCapture.toggleAWBLock()
            store.reading.awbLocked = isAWBLockOn
        } else if case .arWorld = store.sessionOwner {
            isAWBLockOn = arScan.toggleAWBLock()
            store.reading.awbLocked = isAWBLockOn
        }
        #endif
    }

    func setVFXLock(_ on: Bool) {
        // Both calls flip, so decide from the state before either one changes it.
        let toggles = store.vfxLock.toggles(for: on)
        if toggles.exposureFocus { toggleAEAFLock() }
        if toggles.whiteBalance { toggleAWBLock() }
    }

    func seedManualFromLiveReading() {
        let r = store.reading
        #if targetEnvironment(simulator)
        store.updateSetup { s in
            s.light.way = .hand
            s.light.iso = r.iso.rounded()
            s.light.kelvin = min(10_000, max(2500, (r.kelvin / 50).rounded() * 50))
            s.light.tint = min(100, max(-100, r.tint.rounded()))
            s.light.distance = min(1, max(0, r.lensPosition))
            if r.exposureSeconds > 0 { s.light.speed = (1.0 / r.exposureSeconds).rounded() }
        }
        #else
        Task { @MainActor [weak self] in
            guard let self else { return }
            let seeded: Setup.Light?
            var usedFallback = false
            if case .avCapture = self.store.sessionOwner {
                seeded = await self.avCapture.seedManualLight()
            } else if case .arWorld = self.store.sessionOwner {
                seeded = await self.arScan.seedManualLight()
            } else {
                usedFallback = true
                var l = self.store.setup.light
                l.iso = r.iso.rounded()
                l.kelvin = min(10_000, max(2500, (r.kelvin / 50).rounded() * 50))
                l.tint = min(100, max(-100, r.tint.rounded()))
                l.distance = min(1, max(0, r.lensPosition))
                if r.exposureSeconds > 0 { l.speed = (1.0 / r.exposureSeconds).rounded() }
                seeded = l
            }
            if let seeded {
                self.store.updateSetup { s in
                    // Matched values only take effect in Manual, so switch to it.
                    s.light.way = .hand
                    s.light.iso = seeded.iso
                    s.light.kelvin = seeded.kelvin
                    s.light.tint = seeded.tint
                    s.light.distance = seeded.distance
                    s.light.evBias = seeded.evBias
                    s.light.aperture = seeded.aperture
                    if usedFallback, r.exposureSeconds > 0 {
                        s.light.speed = seeded.speed
                    }
                }
            }
        }
        #endif
    }

    /// Returns `true` when `prev -> next` changes a field that requires reopening `target`,
    /// avoiding redundant force-restarts on live-only `light`/`screen`/`script` edits mid-transition.
    private func didRigChange(from prev: Setup, to next: Setup, target: SessionOwner) -> Bool {
        if prev.main != next.main || prev.what != next.what || prev.live != next.live { return true }
        switch target {
        case .avCapture:
            func stripBitrate(_ c: Setup.Camera) -> Setup.Camera {
                var copy = c; copy.megabits = 0; return copy
            }
            return stripBitrate(prev.face) != stripBitrate(next.face)
                || stripBitrate(prev.back) != stripBitrate(next.back)
                || stripBitrate(prev.room) != stripBitrate(next.room)
                || prev.lidar != next.lidar
                || prev.depth != next.depth
                || prev.sound.side != next.sound.side
                || prev.sound.both != next.sound.both
                || prev.sound.strategy != next.sound.strategy
                || prev.sound.polar != next.sound.polar
                || prev.sound.bluetooth != next.sound.bluetooth
                || prev.files.smudgeDetection != next.files.smudgeDetection
        case .arWorld(let purpose):
            if prev.sound.bluetooth != next.sound.bluetooth { return true }
            if purpose == "film" {
                return prev.back.width != next.back.width
                    || prev.back.height != next.back.height
                    || abs(prev.back.fps - next.back.fps) >= 0.01
                    || prev.back.colour != next.back.colour
            } else if purpose == "scan" {
                return prev.scan.mesh != next.scan.mesh
                    || prev.scan.classification != next.scan.classification
                    || prev.scan.face != next.scan.face
                    || prev.scan.envProbe != next.scan.envProbe
            }
            return false
        case .audioOnly:
            return prev.sound.bluetooth != next.sound.bluetooth
                || prev.sound.side != next.sound.side
                || prev.sound.polar != next.sound.polar
        default:
            return false
        }
    }

    // MARK: - Effective Setup & Session Reconciliation

    private func effectiveSetup(from base: Setup? = nil) -> Setup {
        if wantsPrevizFilm { return PrevizState.trackedSetup(base ?? store.setup, gear: store.gear) }
        return store.effectiveSetup(from: base)
    }

    private func effectiveIsFront(for s: Setup) -> Bool {
        store.effectiveIsFront(for: s)
    }

    private func avCaptureOwner(for eff: Setup, front: Bool) -> SessionOwner {
        let hasSecond = eff[keyPath: eff.second(front: front)].on
        let multi = hasSecond || (!eff.beside && !front && eff.lidar && store.gear.laser && eff.back.lens != "wide")
        return .avCapture(multiCam: multi)
    }

    private nonisolated static func audioDataSourceName(for side: Setup.Sound.Side) -> String? {
        switch side {
        case .me: "Front"
        case .room: "Back"
        case .bottom: "Bottom"
        case .around: "Back"
        }
    }

    private nonisolated static func audioPolar(for sound: Setup.Sound) -> Setup.Sound.Polar {
        if sound.side == .around && sound.polar != .stereo {
            return .omnidirectional
        }
        return sound.polar
    }

    private func shouldUseARFilm(setup: Setup) -> Bool {
        guard store.mode != .dual else { return false }
        return store.gear.tracks(setup, front: effectiveIsFront(for: setup))
    }

    private func activeLogicalMode() -> (mode: CaptureMode, scan: ScanSubmode, hdri: HDRISubmode, audio: AudioSubmode) {
        if store.mode == .doItAll, store.doItAll.active, let step = store.doItAll.current {
            switch step {
            case .scan: return (.scan, .lidar, store.hdriSubmode, store.audioSubmode)
            case .hdri: return (.hdri, store.scanSubmode, .probe, store.audioSubmode)
            case .take: return (.take, store.scanSubmode, store.hdriSubmode, store.audioSubmode)
            case .cleanPlate: return (.hdri, store.scanSubmode, .cleanPlate, store.audioSubmode)
            }
        }
        return (store.mode, store.scanSubmode, store.hdriSubmode, store.audioSubmode)
    }

    private func desiredOwner() -> SessionOwner {
        guard !isBackgrounded, !isModalPaused else { return .none }
        let logical = activeLogicalMode()
        #if targetEnvironment(simulator)
        if store.permissions.camera == .denied && logical.mode != .audio { return .none }
        return .simulator(store.survey.active && !store.previzActive ? "survey" : logical.mode.rawValue)
        #else
        guard store.didDiscoverGear, !isDiscoveringGear, !isRequestingCorePermissions else { return .none }
        if store.survey.active && !store.previzActive {
            return store.permissions.camera == .granted ? .arWorld(purpose: "survey") : .none
        }
        switch logical.mode {
        case .audio:
            return store.permissions.microphone == .granted ? .audioOnly : .none
        case .hdri:
            return store.permissions.camera == .granted ? .avPhoto(logical.hdri) : .none
        case .scan:
            guard store.permissions.camera == .granted else { return .none }
            switch logical.scan {
            case .lidar: return .arWorld(purpose: "scan")
            case .face: return .arFace
            case .object: return .objectCapture
            case .room: return .roomPlan
            }
        case .take, .dual, .doItAll:
            guard store.permissions.camera == .granted else { return .none }
            let eff = effectiveSetup()
            if logical.mode == .take && eff.what == .scan && !store.doItAll.active {
                return .arWorld(purpose: "scan")
            }
            if logical.mode != .dual && isScanFirstFlow && store.phase == .scanning {
                return .arWorld(purpose: "scan")
            }
            if shouldUseARFilm(setup: eff) {
                return .arWorld(purpose: "film")
            }
            return avCaptureOwner(for: eff, front: effectiveIsFront(for: eff))
        }
        #endif
    }

    // MARK: - Serialized SessionCoordinator Submission

    private var sessionIsForeground: Bool {
        !isBackgrounded && !AppForegroundGate.isBackgrounded && backgroundStopTask == nil && !isModalPaused
    }

    private func isCurrentSessionRequest(_ seq: UInt64) -> Bool {
        seq == sessionRequestSeq && modeReconcileTask == nil && sessionIsForeground
    }

    private func enqueueSessionOp(_ op: QueuedSessionOp, preservingProblem: Bool = false) {
        clearSessionTrouble(preservingProblem: preservingProblem)
        if op.forceRestart || op.target != inFlightSessionTarget || op.target == .none {
            clearCameraFeedback()
        }
        // A reused owner has no start callback. Otherwise leave the old engine's callbacks
        // stamped with the old sequence until teardown finishes and the new start begins.
        if !op.forceRestart, op.target == store.sessionOwner, store.isSessionReady {
            activeStartSeq.withLock { $0 = op.seq }
        }
        inFlightSessionTarget = op.target
        sessionSubmitQueue.append(op)
        guard !isDrainingSessionSubmit else { return }
        isDrainingSessionSubmit = true
        // Keep the backend alive to submit every waiter. A final stop can outlive its store.
        Task { @MainActor [weak store] in
            await self.drainSessionSubmitQueue()
            guard self.inFlightSessionTarget != .none, let store, store.sessionOwner == .none else { return }
            self.reconcileIfStranded()
        }
    }

    private func drainSessionSubmitQueue() async {
        if !didInstallCoordinatorHandler {
            await installCoordinatorStateHandler()
            didInstallCoordinatorHandler = true
        }
        while !sessionSubmitQueue.isEmpty {
            let op = sessionSubmitQueue.removeFirst()
            let gen = await coordinator.enqueue(
                to: op.target,
                requestSeq: op.seq,
                forceRestart: op.forceRestart,
                keepExistingIfARWorld: op.keepARSpace,
                allowInPlaceReconfigure: op.allowInPlace,
                start: { [weak self] in
                    guard let self else { throw SessionSupersededError() }
                    return try await self.startSession(op)
                },
                onComplete: op.onComplete
            )
            if let onSettled = op.onSettled {
                // Await settlement outside the submit loop so newer superseding/stop ops enter
                // `SessionCoordinator.pending` immediately instead of stalling behind this transition.
                let coordinator = self.coordinator
                Task {
                    let settled = await coordinator.wait(for: gen)
                    onSettled(settled)
                }
            }
        }
        isDrainingSessionSubmit = false
    }

    // Keep both attempts inside the same cancellable coordinator task and watchdog. This
    // also keeps record/scan waiters attached until the request actually succeeds or fails.
    private func startSession(_ op: QueuedSessionOp) async throws -> (@Sendable () async -> Void) {
        guard op.seq == sessionRequestSeq else { throw SessionSupersededError() }
        let backgroundGen = backgroundGeneration
        func startAttempt() async throws -> (@Sendable () async -> Void) {
            // Only an actual open, never a same-owner enqueue, replaces the old engine state.
            unresolvedEngineTrouble.withLock { $0.removeAll() }
            activeStartSeq.withLock { $0 = op.seq }
            return try await op.start()
        }
        do {
            return try await startAttempt()
        } catch {
            guard backgroundGen == backgroundGeneration else { throw SessionSupersededError() }
            guard !Task.isCancelled, !(error is CancellationError), !(error is SessionSupersededError),
                  previz.opening == nil,
                  isCurrentSessionRequest(op.seq), mayRetryStart(op.target, error: error) else { throw error }
            activeStartSeq.withLock { $0 = 0 }
            clearSessionTrouble()
            store.isSessionReady = false
            try await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, backgroundGen == backgroundGeneration, isCurrentSessionRequest(op.seq),
                  mayRetryStart(op.target, error: error) else {
                throw SessionSupersededError()
            }
            AppLogger.info("backend", "automatic camera retry started")
            do {
                let teardown = try await startAttempt()
                AppLogger.info("backend", "automatic camera retry succeeded")
                return teardown
            } catch {
                if Task.isCancelled || error is CancellationError || error is SessionSupersededError
                    || backgroundGen != backgroundGeneration || !isCurrentSessionRequest(op.seq) {
                    AppLogger.info("backend", "automatic camera retry cancelled")
                    throw SessionSupersededError()
                } else {
                    AppLogger.warn("backend", "automatic camera retry failed")
                }
                throw error
            }
        }
    }

    private func mayRetryStart(_ target: SessionOwner, error: Error) -> Bool {
        let failure = error as NSError
        if failure.domain == AVFoundationErrorDomain, let code = AVError.Code(rawValue: failure.code),
           code == .applicationIsNotAuthorized || code == .applicationIsNotAuthorizedToUseDevice { return false }
        if failure.domain == ARErrorDomain, let code = ARError.Code(rawValue: failure.code),
           code == .cameraUnauthorized || code == .microphoneUnauthorized || code == .locationUnauthorized { return false }
        switch target {
        case .audioOnly: return store.permissions.microphone == .granted && AVAudioApplication.shared.recordPermission == .granted
        case .avCapture, .avPhoto, .arWorld, .arFace, .objectCapture, .roomPlan:
            return store.permissions.camera == .granted && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        default: return false
        }
    }

    private func sessionDidSettle(_ owner: SessionOwner, seq: UInt64) {
        // A watchdog can wake a waiter while still transitioning. Only the actual result
        // settles the request; failures and cancellations arrive through the state handler.
        guard seq == sessionRequestSeq, owner == inFlightSessionTarget else { return }
        pendingReconcile = nil
        lastCompletedRequestSeq = seq
        store.sessionOwner = owner
        guard owner != .none else { return }
        strandedRestartSeq = nil
        // The coordinator may have reused an owner that finished opening just before enqueue.
        activeStartSeq.withLock { $0 = seq }
        guard isCurrentSessionRequest(seq), store.sessionProblem == nil else { return }
        store.isSessionReady = pictureIsAvailable(for: owner, seq: seq)
        if store.isSessionReady { retryWhenIdle = false }
        if store.isSessionReady && store.flicker.isAnalyzing && !flickerAnalyzer.isActive { setFlickerAnalysisActive(true) }
    }

    private func pictureIsAvailable(for owner: SessionOwner, seq: UInt64) -> Bool {
        guard sessionTrouble == nil else { return false }
        // A same-owner request can settle without opening the engine or replaying its callbacks.
        func available(_ source: CaptureSource, running: Bool) -> Bool {
            let reported = unresolvedEngineTrouble.withLock { $0[source] }
            guard !running || reported != nil else { return true }
            handleEngineTrouble(reported ?? .stopped(detail: nil), from: source, seq: seq)
            return false
        }
        switch owner {
        case .avCapture where avCapture.isInterrupted:
            handleEngineTrouble(.interrupted(.unknown), from: .avCapture, seq: seq)
            return false
        case .avCapture where !avCapture.isRunning:
            handleEngineTrouble(.stopped(detail: nil), from: .avCapture, seq: seq)
            return false
        #if !targetEnvironment(simulator)
        case .arFace:
            return available(.arFace, running: faceScan.isOpen)
        case .avPhoto:
            return available(.avPhoto, running: hdriEngine.isOpen)
        case .arWorld:
            // Film waits for usable frames before setting isLive. Its failure and interruption
            // callbacks still mark it unavailable even when ARKit retains the film purpose.
            let purpose = arScan.purpose
            return available(.arWorld, running: purpose != nil && (purpose == .film || arScan.isLive))
        case .audioOnly where !audioTools.isRunning:
            store.sessionProblem = SessionProblem(.stopped)
            clearAudioMeters()
            return false
        #endif
        default:
            return true
        }
    }

    private func enqueueAndAwaitSessionOp(
        seq: UInt64,
        target: SessionOwner,
        forceRestart: Bool,
        keepARSpace: Bool,
        allowInPlace: Bool = false,
        start: @escaping @Sendable () async throws -> (@Sendable () async -> Void)
    ) async -> SessionOwner {
        let fallbackOwner = store.sessionOwner
        let resumeBox = OSAllocatedUnfairLock<CheckedContinuation<SessionOwner, Never>?>(initialState: nil)
        let cancelledBox = OSAllocatedUnfairLock(initialState: false)
        let finishOnce: @Sendable (SessionOwner) -> Void = { owner in
            let cont = resumeBox.withLock { slot -> CheckedContinuation<SessionOwner, Never>? in
                let c = slot
                slot = nil
                return c
            }
            cont?.resume(returning: owner)
        }
        // Cancelling the waiter leaves the coordinator operation running.
        let onSettled: @Sendable (SessionOwner) -> Void = { [weak self] settled in
            Task { @MainActor [weak self] in
                guard let self, seq == self.sessionRequestSeq else { return finishOnce(.none) }
                self.sessionDidSettle(settled, seq: seq)
                finishOnce(settled)
            }
        }
        let settled = await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<SessionOwner, Never>) in
                resumeBox.withLock { $0 = cont }
                let cancelled = Task.isCancelled || cancelledBox.withLock({ $0 })
                // Once we have advanced the sequence, the old owner's callbacks are invalid.
                // Always submit this replacement, even if its waiter just cancelled.
                enqueueSessionOp(QueuedSessionOp(
                    seq: seq,
                    target: target,
                    forceRestart: forceRestart,
                    keepARSpace: keepARSpace,
                    allowInPlace: allowInPlace,
                    start: start,
                    onComplete: nil,
                    onSettled: onSettled
                ))
                if cancelled { finishOnce(fallbackOwner) }
            }
        } onCancel: {
            cancelledBox.withLock { $0 = true }
            finishOnce(fallbackOwner)
        }
        return seq == sessionRequestSeq ? settled : .none
    }

    private func enqueueSessionStop() {
        cancelPendingModeReconcile()
        let seq = nextSessionRequestSeq()
        lastRequestedAVConfig = nil
        store.isSessionReady = false
        enqueueSessionOp(QueuedSessionOp(
            seq: seq,
            target: .none,
            forceRestart: true,
            keepARSpace: false,
            start: { {} },
            onComplete: { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastCompletedRequestSeq = max(self.lastCompletedRequestSeq, seq)
                }
            },
            onSettled: nil
        ))
    }

    private func stopSessionAll() async {
        _ = await awaitSessionTransition(to: .none, forceRestart: true, keepARSpace: false) { _ in {} }
    }

    private func stopSessionIfOwned(by expected: SessionOwner) async {
        guard sessionSubmitQueue.isEmpty, inFlightSessionTarget == expected || store.sessionOwner == expected else {
            return
        }
        let seqBefore = sessionRequestSeq
        guard await coordinator.currentOwner == expected else { return }
        guard sessionRequestSeq == seqBefore, sessionSubmitQueue.isEmpty else { return }
        clearSessionTrouble()
        await coordinator.stopIfOwned(by: expected)
    }

    @discardableResult
    private func awaitSessionTransition(
        to target: SessionOwner,
        forceRestart: Bool = false,
        keepARSpace: Bool = false,
        start: @escaping @Sendable (UInt64) async throws -> (@Sendable () async -> Void)
    ) async -> SessionOwner {
        if Task.isCancelled {
            if target == .none { enqueueSessionStop() }
            return store.sessionOwner
        }
        let pendingForce = cancelPendingModeReconcile()
        let seq = nextSessionRequestSeq()
        if case .avCapture = target {} else { lastRequestedAVConfig = nil }
        let effectiveForce = forceRestart || (target != .none && pendingForce)
            || ((store.sessionProblem != nil || sessionTrouble != nil) && target == store.sessionOwner && target != .none)
        if effectiveForce || target != store.sessionOwner || store.sessionError != nil || target == .none {
            store.isSessionReady = false
        }
        return await enqueueAndAwaitSessionOp(
            seq: seq,
            target: target,
            forceRestart: effectiveForce,
            keepARSpace: keepARSpace,
            start: { try await start(seq) }
        )
    }

    #if !targetEnvironment(simulator)
    /// Waits for any in-flight `GearDiscovery` so capture never opens with `Gear.empty` or overlaps
    /// the discovery probe session. Returns `true` when hardware capture sessions may open.
    private func awaitGearReadyForCapture() async -> Bool {
        guard started else { return false }
        if let task = gearDiscoveryTask {
            _ = await task.value
        } else if (!store.didDiscoverGear || isDiscoveringGear) && !isRequestingCorePermissions && !isBackgrounded {
            _ = await performGearDiscovery(gearPath: launchGearPath)
        }
        return canAutoReconcile && !isBackgrounded && !isModalPaused
    }

    @discardableResult
    func ensureSessionOwner(
        _ target: SessionOwner,
        forceRestart: Bool = false,
        keepARSpace: Bool = false
    ) async -> SessionOwner {
        if Task.isCancelled {
            if target == .none { enqueueSessionStop() }
            return store.sessionOwner
        }
        let pendingForce = cancelPendingModeReconcile()
        if target != .none {
            let seqBeforeDiscovery = sessionRequestSeq
            let gearReady = await awaitGearReadyForCapture()
            if Task.isCancelled {
                if pendingForce && gearReady && sessionRequestSeq == seqBeforeDiscovery {
                    scheduleModeReconcile(forceRestart: true)
                }
                return store.sessionOwner
            }
            guard gearReady else { return .none }
        }
        let forceDuringDiscovery = cancelPendingModeReconcile()
        let seq = nextSessionRequestSeq()
        if case .avCapture = target {
            let eff = effectiveSetup()
            lastRequestedAVConfig = (eff, effectiveIsFront(for: eff))
        } else {
            lastRequestedAVConfig = nil
        }
        let effectiveForce = forceRestart || (target != .none && (pendingForce || forceDuringDiscovery))
            || ((store.sessionProblem != nil || sessionTrouble != nil) && target == store.sessionOwner && target != .none)
        if effectiveForce || target != store.sessionOwner || store.sessionError != nil || target == .none {
            store.isSessionReady = false
        }
        if case .arWorld = target {} else if lastARSessionActive {
            lastARSessionActive = false
            activeBundle?.arSessionResetSinceScan = true
        }
        let startClosure = makeSessionStart(for: target, seq: seq, keepARSpace: keepARSpace, allowInPlace: keepARSpace)
        return await enqueueAndAwaitSessionOp(
            seq: seq,
            target: target,
            forceRestart: effectiveForce,
            keepARSpace: keepARSpace,
            allowInPlace: keepARSpace,
            start: startClosure
        )
    }

    private struct SessionOpenSnapshot: Sendable {
        let eff: Setup
        let front: Bool
        let gear: Gear
        let orientation: UIInterfaceOrientation
        let matched: HDRIEngine.MatchedExposure?
    }

    private func publishOpenedAspect(_ aspect: CGFloat, for target: SessionOwner) {
        // A tool can finish opening during selectMode's debounce, before the request number changes.
        if modeReconcileTask != nil, store.mode == .take || store.mode == .dual, target != desiredOwner() { return }
        store.activePreviewAspect = aspect
    }

    private func makeSessionStart(
        for target: SessionOwner,
        seq: UInt64,
        keepARSpace: Bool,
        allowInPlace: Bool = false
    ) -> @Sendable () async throws -> (@Sendable () async -> Void) {
        let latestSeqBox = self.latestRequestSeq
        let isSuperseded: @Sendable () -> Bool = { latestSeqBox.withLock { $0 } != seq }
        let avCapture = self.avCapture
        let arScan = self.arScan
        let faceScan = self.faceScan
        let objectCapture = self.objectCapture
        let roomPlan = self.roomPlan
        let hdriEngine = self.hdriEngine
        let audioTools = self.audioTools

        return { [weak self] in
            if Task.isCancelled || isSuperseded() {
                throw SessionSupersededError()
            }
            guard let snap: SessionOpenSnapshot = await MainActor.run(body: { [weak self] in
                guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else {
                    return nil
                }
                let eff = self.effectiveSetup()
                let front = self.effectiveIsFront(for: eff)
                if !keepARSpace && !allowInPlace {
                    self.store.frameHub.clearAll()
                }
                return SessionOpenSnapshot(
                    eff: eff,
                    front: front,
                    gear: self.store.gear,
                    orientation: self.store.interfaceOrientation,
                    matched: self.lastMatchedExposure
                )
            }) else {
                throw SessionSupersededError()
            }

            switch target {
            case .none, .transitioning, .simulator, .lensCalibration:
                return {}

            case .avCapture:
                try await ARKitHandoffGate.waitIfNeeded()
                if isSuperseded() { throw SessionSupersededError() }
                let res = try await avCapture.open(
                    setup: snap.eff,
                    front: snap.front,
                    gear: snap.gear,
                    orientation: snap.orientation,
                    isCancelled: isSuperseded
                )
                let teardown: @Sendable () async -> Void = { [weak self] in
                    await avCapture.close()
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.clearCameraFeedback()
                        self.lastAppliedThermalShedLevel = 0
                        self.store.cameraControlFullscreen = false
                        self.clearAudioMeters()
                    }
                }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    let latestOri = self.store.interfaceOrientation
                    if latestOri != .unknown && latestOri != snap.orientation {
                        avCapture.setInterfaceOrientation(latestOri)
                    }
                    guard self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.store.arPreviewView = nil
                    self.lastAppliedThermalShedLevel = 0
                    self.applyAVCaptureOpenResult(res, openSeq: seq, requested: snap.eff)
                    let latestEff = self.effectiveSetup()
                    let latestFront = self.effectiveIsFront(for: latestEff)
                    if latestEff != snap.eff && !avCapture.needsRebuild(for: latestEff, front: latestFront) {
                        avCapture.updateSetup(latestEff, front: latestFront)
                    }
                    if self.store.phase.isActivelyRecording {
                        self.syncThermalShedForActiveCapture()
                    }
                    return true
                }
                guard stillCurrent else {
                    await teardown()
                    throw SessionSupersededError()
                }
                return teardown

            case .arWorld(let purpose):
                if arScan.purpose == nil {
                    try await ARKitHandoffGate.waitIfNeeded()
                }
                if isSuperseded() { throw SessionSupersededError() }
                let p: ARScanEngine.Purpose = purpose == "film" ? .film : (purpose == "survey" ? .survey : .scan)
                let openRes = try await arScan.open(
                    purpose: p,
                    setup: snap.eff,
                    keepSpace: keepARSpace,
                    orientation: snap.orientation,
                    isCancelled: isSuperseded
                )
                let teardown: @Sendable () async -> Void = { [weak self] in
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.store.arPreviewView = nil
                        self.clearCameraFeedback()
                        self.lastARSessionActive = false
                        self.lastAppliedThermalShedLevel = 0
                    }
                    await arScan.close()
                    await MainActor.run { [weak self] in
                        self?.clearAudioMeters()
                    }
                }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    let latestOri = self.store.interfaceOrientation
                    if latestOri != .unknown && latestOri != snap.orientation {
                        arScan.setInterfaceOrientation(latestOri)
                    }
                    if !openRes.didKeepSpace && (p == .film || keepARSpace) {
                        self.activeBundle?.arSessionResetSinceScan = true
                    }
                    guard self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.lastARSessionActive = true
                    if !openRes.didKeepSpace {
                        self.arSessionStartTrueHeadingDeg = self.currentValidTrueHeadingDeg()
                    }
                    self.store.hasSecondaryFeed = false
                    self.store.frameHub.clearSecondary()
                    if openRes.resolution.width > 0, openRes.resolution.height > 0 {
                        self.publishOpenedAspect(openRes.resolution.width / openRes.resolution.height, for: target)
                    }
                    self.store.telemetry.activeColor = openRes.colorSpace
                    self.store.telemetry.activeFallbackNote = openRes.fallbackNote
                    self.store.arPreviewView = purpose == "scan" ? arScan.previewView : nil
                    self.lastAppliedThermalShedLevel = 0
                    if p != .film { self.clearAudioMeters() }
                    if !keepARSpace { self.resetLockUIState() }
                    let latestEff = self.effectiveSetup()
                    if latestEff != snap.eff && !arScan.needsRebuild(for: latestEff) {
                        arScan.updateSetup(latestEff)
                    } else if latestEff.scan.showConfidence != snap.eff.scan.showConfidence {
                        arScan.setShowConfidencePreview(latestEff.scan.showConfidence)
                    }
                    if self.store.phase.isActivelyRecording {
                        self.syncThermalShedForActiveCapture()
                    }
                    return true
                }
                guard stillCurrent else {
                    await teardown()
                    throw SessionSupersededError()
                }
                return teardown

            case .arFace:
                try await ARKitHandoffGate.waitIfNeeded()
                if isSuperseded() { throw SessionSupersededError() }
                try await faceScan.open(orientation: snap.orientation, isCancelled: isSuperseded)
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    let latestOri = self.store.interfaceOrientation
                    if latestOri != .unknown && latestOri != snap.orientation {
                        faceScan.setInterfaceOrientation(latestOri)
                    }
                    guard self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.store.hasSecondaryFeed = false
                    self.store.frameHub.clearSecondary()
                    if let res = ARFaceTrackingConfiguration.supportedVideoFormats.first?.imageResolution,
                       res.width > 0, res.height > 0 {
                        self.publishOpenedAspect(res.width / res.height, for: target)
                    } else {
                        self.publishOpenedAspect(4.0 / 3.0, for: target)
                    }
                    self.store.arPreviewView = nil
                    self.clearAudioMeters()
                    self.resetLockUIState()
                    return true
                }
                guard stillCurrent else {
                    await faceScan.close()
                    throw SessionSupersededError()
                }
                return { await faceScan.close() }

            case .objectCapture:
                try await ARKitHandoffGate.waitIfNeeded()
                if isSuperseded() { throw SessionSupersededError() }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused,
                          self.store.mode == .scan, self.store.scanSubmode == .object, !self.store.survey.active else { return false }
                    self.store.hasSecondaryFeed = false
                    self.store.arPreviewView = nil
                    self.clearAudioMeters()
                    self.startObjectCaptureStagingPreview()
                    return true
                }
                guard stillCurrent else {
                    throw SessionSupersededError()
                }
                return { [weak self] in
                    let teardownInfo: (stage: URL?, bundle: URL?, isNew: Bool)? = await MainActor.run { [weak self] in
                        guard let self else { return nil }
                        self.objectCaptureStartGeneration &+= 1
                        self.isStartingObjectCapture = false
                        self.store.objectCaptureSession = nil
                        let bURL = self.activeObjectBundleURL
                        let bNew = self.activeObjectBundleIsNew
                        self.activeObjectBundleURL = nil
                        self.activeObjectBundleIsNew = false
                        let dir = self.activeObjectStagingDir
                        self.activeObjectStagingDir = nil
                        self.store.objectCapture = ObjectCaptureSnapshot(
                            stage: ObjectCaptureEngine.isSupported ? .ready : .unsupported
                        )
                        return (dir, bURL, bNew)
                    }
                    await objectCapture.close()
                    if let staleStage = teardownInfo?.stage {
                        Task.detached(priority: .utility) {
                            try? FileManager.default.removeItem(at: staleStage)
                        }
                    }
                    if let bURL = teardownInfo?.bundle, let bNew = teardownInfo?.isNew {
                        await self?.finishSideCapture(at: bURL, succeeded: false, isNew: bNew)
                    }
                }

            case .roomPlan:
                try await ARKitHandoffGate.waitIfNeeded()
                if isSuperseded() { throw SessionSupersededError() }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.store.hasSecondaryFeed = false
                    self.store.arPreviewView = nil
                    self.clearAudioMeters()
                    self.store.roomPlan = RoomPlanSnapshot(stage: RoomPlanEngine.isSupported ? .idle : .unsupported)
                    return true
                }
                guard stillCurrent else {
                    throw SessionSupersededError()
                }
                return { [weak self] in
                    let teardownInfo: (bundle: URL?, isNew: Bool)? = await MainActor.run { [weak self] in
                        guard let self else { return nil }
                        self.roomPlanStartGeneration &+= 1
                        self.roomPlanStartTask?.cancel()
                        self.roomPlanStartTask = nil
                        self.isStartingRoomPlan = false
                        self.store.roomCaptureView = nil
                        let bURL = self.activeRoomPlanBundleURL
                        let bNew = self.activeRoomPlanBundleIsNew
                        self.activeRoomPlanBundleURL = nil
                        self.activeRoomPlanBundleIsNew = false
                        self.store.roomPlan = RoomPlanSnapshot(stage: RoomPlanEngine.isSupported ? .idle : .unsupported)
                        return (bURL, bNew)
                    }
                    await roomPlan.close()
                    if let bURL = teardownInfo?.bundle, let bNew = teardownInfo?.isNew {
                        await self?.finishSideCapture(at: bURL, succeeded: false, isNew: bNew)
                    }
                }

            case .avPhoto(let sub):
                if !hdriEngine.isOpen {
                    try await ARKitHandoffGate.waitIfNeeded()
                }
                if isSuperseded() { throw SessionSupersededError() }
                try await hdriEngine.open(
                    submode: sub,
                    setup: snap.eff,
                    matchedExposure: snap.matched,
                    orientation: snap.orientation,
                    isCancelled: isSuperseded
                )
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    let latestOri = self.store.interfaceOrientation
                    if latestOri != .unknown && latestOri != snap.orientation {
                        hdriEngine.setInterfaceOrientation(latestOri)
                    }
                    guard self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.store.hasSecondaryFeed = false
                    self.store.frameHub.clearSecondary()
                    self.publishOpenedAspect(4.0 / 3.0, for: target)
                    self.store.arPreviewView = nil
                    self.clearAudioMeters()
                    self.resetLockUIState()
                    let latestEff = self.effectiveSetup()
                    if latestEff != snap.eff {
                        hdriEngine.updateSetup(latestEff)
                    }
                    return true
                }
                guard stillCurrent else {
                    await hdriEngine.close()
                    throw SessionSupersededError()
                }
                return { await hdriEngine.close() }

            case .audioOnly:
                let sound = snap.eff.sound
                let dataSource = Self.audioDataSourceName(for: sound.side)
                let polar = Self.audioPolar(for: sound)
                let ori = snap.orientation
                let openedRoute = try await audioTools.openAsync(
                    bluetooth: sound.bluetooth,
                    polar: polar,
                    dataSource: dataSource,
                    inputGain: sound.inputGain,
                    orientation: ori,
                    isCancelled: isSuperseded
                )
                let teardown: @Sendable () async -> Void = { [weak self] in
                    await audioTools.close()
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.lastAudioOpenConfig = nil
                        self.clearAudioMeters()
                    }
                }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    let latestOri = self.store.interfaceOrientation
                    if latestOri != .unknown && latestOri != ori {
                        audioTools.setInterfaceOrientation(latestOri)
                    }
                    guard self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.lastAudioOpenConfig = AudioOpenConfig(bluetooth: sound.bluetooth, side: sound.side, polar: sound.polar)
                    self.store.hasSecondaryFeed = false
                    self.store.arPreviewView = nil
                    self.store.audioRoute = openedRoute
                    return true
                }
                guard stillCurrent else {
                    await teardown()
                    throw SessionSupersededError()
                }
                return teardown
            }
        }
    }
    #endif

    private func handleReconcileFailure(_ problem: SessionProblem, target: SessionOwner, rollback: SessionRollback?) {
        store.frameHub.clearAll()

        if let rollback {
            let currentSetup = store.setup
            let currentFront = store.isFront
            let currentMode = store.mode
            var didRevert = false
            if let prevMode = rollback.mode, store.mode != prevMode {
                store.mode = prevMode
                store.recordBothCameras = prevMode == .dual
                didRevert = true
            }
            if let wayID = rollback.wayID, store.ways.chosen != wayID {
                store.ways.select(wayID)
                didRevert = true
            } else if let prevSetup = rollback.setup, store.setup != prevSetup {
                suppressApplySetup = true
                store.ways.setup = prevSetup
                suppressApplySetup = false
                didRevert = true
            }
            if let prevFront = rollback.front, store.isFront != prevFront {
                store.isFront = prevFront
                didRevert = true
            }
            if didRevert {
                store.showToast("Could not switch to \(rollback.label)")
                let eff = effectiveSetup()
                let effFront = effectiveIsFront(for: eff)
                store.isFront = effFront
                if case .between = store.phase {
                    pendingAutoStartOnStill = !eff.beside && effFront
                }
                if store.setup != currentSetup {
                    applySetupSideEffects(store.setup, previous: currentSetup, frontOverride: effFront)
                } else if currentFront != effFront || currentMode != store.mode {
                    let fps = eff[keyPath: eff.lead(front: effFront)].fps
                    clockSync.configureTimecode(source: eff.files.timecode, fps: fps)
                }
                publishSetupEstimates(eff, front: effFront)
                switch target {
                case .avCapture, .avPhoto, .arWorld, .arFace, .objectCapture, .roomPlan:
                    ARKitHandoffGate.markPaused(settleSeconds: ARKitHandoffGate.rollbackSettleSeconds)
                default:
                    break
                }
                // Stay in the waiting state. The previous rig gets its own start and retry.
                reconcileSession(forceRestart: true)
                return
            }
        }
        store.sessionProblem = problem
    }

    private func reconcileSession(
        forceRestart: Bool = false,
        keepARSpace: Bool = false,
        allowInPlace: Bool = false,
        rollback: SessionRollback? = nil,
        preservingProblem: Bool = false,
        recoverPrevizPreview: Bool = false
    ) {
        let pendingForce = cancelPendingModeReconcile()
        if store.previzActive && (forceRestart || pendingForce || store.sessionError != nil) {
            guard canTransitionSession(allowCancelCountdown: true) else { return }
            leavePreviz()
        }
        #if !targetEnvironment(simulator)
        // Wait for initial GearDiscovery and any in-flight core permission prompt before opening
        // hardware; both callers trigger `reconcileSession` with the latest state when finished.
        if !isBackgrounded && !isModalPaused && !canAutoReconcile {
            return
        }
        #endif
        // Recover just this preview. Record always chooses its own owner from the normal setup.
        let desired = desiredOwner()
        let target = recoverPrevizPreview && desired == .arWorld(purpose: "film")
            ? avCaptureOwner(for: effectiveSetup(), front: false) : desired
        let effectiveForce = forceRestart || (target != .none && pendingForce)
            || ((store.sessionProblem != nil || sessionTrouble != nil) && target == store.sessionOwner && target != .none)
        if case .avCapture = target {
            let eff = effectiveSetup()
            lastRequestedAVConfig = (eff, effectiveIsFront(for: eff))
        } else {
            lastRequestedAVConfig = nil
        }
        let seq = nextSessionRequestSeq()
        pendingReconcile = (seq, rollback)
        let willChange = effectiveForce || target != store.sessionOwner || store.sessionError != nil || target == .none || !sessionSubmitQueue.isEmpty
        if willChange {
            // Sound can hand back the camera without changing mode or selecting a setup.
            if target != .none, store.mode == .take || store.mode == .dual,
               store.sessionOwner == .audioOnly || inFlightSessionTarget == .audioOnly {
                let eff = lastRequestedAVConfig?.setup ?? effectiveSetup()
                publishSetupEstimates(eff, front: effectiveIsFront(for: eff))
            }
            store.isSessionReady = false
            if !keepARSpace && target != .none {
                resetLockUIState()
            }
        }

        let onComplete: @Sendable (Result<SessionOwner, Error>) -> Void = { [weak self] result in
            // A same-owner success may have no state event. Failures always have one.
            guard case .success(let owner) = result else { return }
            Task { @MainActor [weak self] in self?.sessionDidSettle(owner, seq: seq) }
        }

        #if targetEnvironment(simulator)
        enqueueSessionOp(QueuedSessionOp(
            seq: seq,
            target: target,
            forceRestart: effectiveForce,
            keepARSpace: false,
            allowInPlace: false,
            start: { [weak self] in
                guard case .simulator(let label) = target else { return {} }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return false }
                    self.simulator.start(label: label)
                    self.simulator.updateSecondaryFeedFlag()
                    self.simulator.updateReading()
                    return true
                }
                guard stillCurrent else {
                    throw SessionSupersededError()
                }
                return { [weak self] in
                    await MainActor.run { [weak self] in self?.simulator.stop() }
                }
            },
            onComplete: onComplete,
            onSettled: nil
        ), preservingProblem: preservingProblem)
        #else
        if case .arWorld = target {} else if lastARSessionActive {
            lastARSessionActive = false
            activeBundle?.arSessionResetSinceScan = true
        }
        let effectiveInPlace = (allowInPlace || keepARSpace) && !effectiveForce
        // Route all transitions (including in-place ARKit & HDRI submode reconfigures) in strict FIFO
        // order through `SessionCoordinator` so `currentOwner` stays accurate and never races `stopAll()`.
        enqueueSessionOp(QueuedSessionOp(
            seq: seq,
            target: target,
            forceRestart: effectiveForce,
            keepARSpace: keepARSpace,
            allowInPlace: effectiveInPlace,
            start: makeSessionStart(for: target, seq: seq, keepARSpace: keepARSpace, allowInPlace: effectiveInPlace),
            onComplete: onComplete,
            onSettled: nil
        ), preservingProblem: preservingProblem)
        #endif
    }

    // MARK: - Primary Capture Actions

    func triggerPrimaryAction() {
        pendingToolOpen = nil
        guard previz.opening == nil else { return }
        coach.userPressedRecord()
        store.coachHint = nil
        store.postTakeBanner = nil

        if case .countdown = store.phase {
            cancelPendingAction()
            return
        }
        if case .between = store.phase {
            pendingAutoStartOnStill = false
            startTakeWithOptionalCountdown()
            return
        }
        if store.phase == .recording || store.phase == .scanning {
            Task { @MainActor [weak self] in
                await self?.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false)
            }
            return
        }
        guard store.phase == .idle, !isFinalizingBundle, !isFinishingDoItAll, !store.isCalibrating else { return }
        #if !targetEnvironment(simulator)
        guard !isRequestingCorePermissions else { return }
        #endif

        if store.mode == .doItAll && !store.doItAll.active {
            startDoItAll()
            return
        }

        let logical = activeLogicalMode()
        switch logical.mode {
        case .take, .dual, .doItAll:
            let eff = effectiveSetup()
            if logical.mode == .take && eff.what == .scan && !store.doItAll.active {
                startScanCapture(isFace: false, scanFirst: false)
            } else if (logical.mode == .take || (logical.mode == .dual && eff.beside)) && eff.what == .both && !store.doItAll.active && store.appendTarget == nil {
                startScanCapture(isFace: false, scanFirst: true)
            } else {
                startTakeWithOptionalCountdown()
            }
        case .scan:
            switch logical.scan {
            case .lidar:
                startScanCapture(isFace: false, scanFirst: false)
            case .face:
                startScanCapture(isFace: true, scanFirst: false)
            case .object:
                switch store.objectCapture.stage {
                case .idle, .ready, .completed, .failed:
                    objectCaptureStartDetecting()
                case .detecting:
                    objectCaptureStartCapturing()
                case .capturing:
                    objectCaptureRequestShot()
                case .passDone:
                    objectCaptureFinish(reconstructOnDevice: true)
                case .reconstructing, .unsupported:
                    return
                }
            case .room:
                switch store.roomPlan.stage {
                case .scanning:
                    roomPlanFinish()
                case .processing, .unsupported:
                    return
                case .idle, .completed, .failed:
                    roomPlanStart()
                }
            }
        case .hdri:
            switch logical.hdri {
            case .probe:
                if store.hdriProgress.capturedCount >= store.hdriProgress.sectors.count {
                    finishHDRIStitch()
                } else {
                    captureHDRISector()
                }
            case .cleanPlate:
                captureCleanPlate()
            case .chart:
                captureReferenceChart(label: "ColorChecker")
            }
        case .audio:
            switch logical.audio {
            case .wild:
                if store.isRecordingWildTrack {
                    stopWildTrack()
                } else {
                    startWildTrack(tag: store.wildTrackTag, note: "", attachTo: store.appendTarget)
                }
            case .ir:
                switch store.irSnapshot.phase {
                case .armed, .capturing:
                    cancelIRCapture()
                case .analyzing:
                    return
                case .idle, .done, .failed:
                    startIRCapture(method: store.irSnapshot.method, attachTo: store.appendTarget)
                }
            case .console:
                if store.isRecordingWildTrack { stopWildTrack() }
                else { startWildTrack(tag: "Console", note: "", attachTo: store.appendTarget) }
            }
        }
    }

    func cancelPendingAction() {
        countdownTask?.cancel()
        countdownTask = nil
        pendingAutoStartOnStill = false
        if case .countdown = store.phase {
            store.phase = isScanFirstFlow ? .between(prompt: "Ready for take") : .idle
            return
        }
        if case .between = store.phase {
            isScanFirstFlow = false
            store.phase = .saving(label: "Saving")
            Task { @MainActor [weak self] in
                await self?.finalizeActiveBundle(showBanner: true)
            }
            return
        }
        if store.phase == .scanning {
            guard !isStopping, stopTask == nil else { return }
            store.phase = .saving(label: "Cancelling")
            let task = Task<Void, Never> { @MainActor [weak self] in
                guard let self else { return }
                await self.cancelActiveScanAndDiscard()
            }
            stopTask = task
            return
        }
        if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing {
            cancelIRCapture()
        }
    }

    private func cancelActiveScanAndDiscard() async {
        guard !isStopping else { return }
        isStopping = true
        let bgToken = beginBackgroundGuard(reason: "cancel-scan")
        defer {
            isStopping = false
            stopTask = nil
            applyPendingModalPauseIfNeeded()
            reconcileIfStranded()
            endBackgroundGuard(bgToken)
        }
        let part = activePartKind
        activePartKind = nil
        endCaptureToken()
        let bundle = activeBundle
        let isFace = (part == "scan_face" || part == "scan_face_sim")
        let addedPart = activeScanAddedPart
        let hadExisting = activeScanHadExistingBundle
        let prevPos = activeScanPrevPosition
        let prevHasFace = activeScanPrevHasFace
        let prevStartHost = activeScanPrevStartHost
        let preexisting = activeScanPreexistingFiles
        let wasScanFirst = isScanFirstFlow
        isScanFirstFlow = false

        switch part {
        #if targetEnvironment(simulator)
        case "scan_sim", "scan_face_sim":
            _ = await simulator.stopScan()
        #endif
        case "scan_ar":
            _ = await arScan.stopScan()
        case "scan_face":
            _ = await faceScan.stopRecording()
        default:
            break
        }

        await cleanupFailedPartStart(
            bundle: bundle,
            partName: "scan",
            addedPart: addedPart,
            hadExistingBundle: hadExisting,
            startedSensors: part == "scan_ar" || part == "scan_face",
            scan: isFace ? .face : .mesh,
            preexistingFiles: preexisting
        ) { b in
            b.scanPosition = prevPos
            b.hasFaceScan = prevHasFace
            b.scanStartHost = prevStartHost
        }

        store.scanProgress = ScanProgress()
        store.telemetry.liveDropsTotal = 0
        store.telemetry.liveMainDrops = 0
        store.telemetry.liveDropsByStream = [:]
        store.phase = .idle
        if !isBackgrounded {
            store.showToast("Scan cancelled")
            if wasScanFirst && !isModalPaused && canAutoReconcile {
                reconcileSession(forceRestart: true)
            }
            pumpAutoSaveQueue()
        }
    }

    func skipCurrentStep() {
        if store.doItAll.active {
            advanceDoItAll(skip: true)
            return
        }
        if isScanFirstFlow {
            if store.phase == .scanning {
                Task { @MainActor [weak self] in
                    await self?.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false)
                }
            } else if case .between = store.phase {
                pendingAutoStartOnStill = false
                startTakeWithOptionalCountdown()
            }
        }
    }

    func addVFXMarker(label: String) {
        let t = ClockSync.hostTimeNow()
        let clean = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = clean.isEmpty ? "Marker \(store.liveMarkers.count + 1)" : clean
        let origin = activeBundle?.takeStartHost ?? activeBundle?.startedHost ?? t
        let marker = VFXMarker(tHost: t, relativeSeconds: max(0, t - origin), kind: "marker", label: text)
        store.liveMarkers.append(marker)
        activeBundle?.eventsWriter?.appendRow([WitnessCSV.fmt(t), "marker", text, "\(store.liveMarkers.count)"])
        activeBundle?.journal?.record(.marker, tHost: t, fields: ["label": text])
    }

    func startPostTakeScan(for bundle: RecordingBundle) {
        startAppendCapture(into: bundle, mode: .scan, submode: ScanSubmode.lidar.rawValue)
    }

    func startAppendCapture(into bundle: RecordingBundle, mode: CaptureMode, submode: String?) {
        if !store.didDiscoverGear, mode == .scan || mode == .hdri {
            pendingToolOpen = { [weak self] in self?.startAppendCapture(into: bundle, mode: mode, submode: submode) }
            return
        }
        pendingToolOpen = nil
        cancelStartingScan()
        guard canTransitionSession() else {
            showBlockedTransitionToast(action: "adding to a recording")
            return
        }
        guard !store.doItAll.active else {
            store.showToast("End Guided Set Capture first")
            return
        }
        guard FileManager.default.fileExists(atPath: bundle.url.path) else {
            store.showToast("That recording is no longer available")
            return
        }
        let sub = submode?.lowercased()
        if mode == .scan || mode == .hdri {
            let scan = sub.flatMap(ScanSubmode.init(rawValue:)) ?? store.scanSubmode
            let hdri = sub.flatMap(HDRISubmode.init(rawValue:)) ?? .probe
            guard let job = ToolCapture.current(mode: mode, scan: scan, hdri: hdri) else { return }
            beginToolCapture(job)
            guard store.toolCapture == job else { return }
            if let current = activeHDRIBundleURL, !Self.sameBundleURL(current, bundle.url) { resetHDRISession() }
        } else {
            if mode == .audio, let sub, let audio = AudioSubmode(rawValue: sub) { store.audioSubmode = audio }
            let appendingTake = store.previzActive && (mode == .take || mode == .dual)
            if appendingTake { leavePreviz() }
            if store.mode == mode || appendingTake {
                reconcileSession(forceRestart: true)
            } else {
                selectMode(mode)
            }
        }
        guard WitnessStore.keepsAppendTarget(from: mode, to: store.mode) else { return }
        store.appendTarget = bundle
        store.postTakeBanner = nil
        // Ensure any existing `scan_shares_space` is cleared once a new scan/take is appended after pause/reset.
        lastARSessionActive = false
        store.showToast("Adding to \(bundle.slateCode ?? bundle.name)")
    }

    // MARK: - Guided Do It All

    func setDoItAllSteps(_ steps: [DoItAllStep]) {
        let filtered = steps.isEmpty ? [DoItAllStep.take] : steps
        store.doItAll.steps = filtered
        store.updateSetup { $0.doItAllSteps = filtered.map(\.rawValue) }
    }

    func startDoItAll() {
        guard !store.doItAll.active, !isFinishingDoItAll, !isFinalizingBundle,
              activeBundle == nil, canTransitionSession() else {
            if isFinishingDoItAll || isFinalizingBundle {
                store.showToast("Finishing previous save…")
            }
            return
        }
        let forceNew = store.mode != .doItAll || store.appendTarget == nil
        guard preflightCanRecord(forceNew: forceNew) else { return }
        let wasPreviz = store.previzActive
        leavePreviz()
        let steps = store.doItAll.availableSteps(for: store.gear)
        do {
            let b = try openOrReuseBundle(modeName: "Do It All", wanted: "take", forceNew: forceNew)
            if !b.isAppend { writeBundleInfo(b, unfinished: true) }
            doItAllGeneration &+= 1
            lastMatchedExposure = nil
            hdriEngine.setMatchedExposure(nil)
            store.doItAll = DoItAllState(
                active: true, steps: steps, currentIndex: 0,
                completed: [], skipped: [],
                bundleURL: b.url, bundleName: b.url.deletingPathExtension().lastPathComponent
            )
            store.mode = .doItAll
            resetHDRISession()
            reconcileSession(forceRestart: true)
        } catch {
            if wasPreviz { restartForCaptureChange() }
            store.showToast("Could not create bundle: \(error.localizedDescription)")
        }
    }

    func advanceDoItAll(skip: Bool) {
        guard store.doItAll.active, !isFinishingDoItAll, !isAdvancingDoItAll else { return }
        cancelCountdownIfActive()
        let hasBusyWork = store.phase.isActivelyRecording
            || store.phase.isWaiting
            || activePartKind != nil
            || stopTask != nil
            || prepareCaptureTask != nil
            || isHDRICaptureInFlight
            || hdriCaptureTask != nil
            || isAudioToolActive
            || isStartingAudioTool
            || isStoppingAudioTool
            || audioToolStopTask != nil
        if hasBusyWork {
            isAdvancingDoItAll = true
            let stepBefore = store.doItAll.currentIndex
            doItAllGeneration &+= 1
            let gen = doItAllGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                let bgToken = self.beginBackgroundGuard(reason: "advance-do-it-all")
                defer {
                    self.isAdvancingDoItAll = false
                    self.endBackgroundGuard(bgToken)
                }
                if let prep = self.prepareCaptureTask {
                    prep.cancel()
                    await prep.value
                }
                if self.isHDRICaptureInFlight || self.hdriCaptureTask != nil {
                    if skip {
                        self.hdriCaptureTask?.cancel()
                        #if !targetEnvironment(simulator)
                        await self.hdriEngine.cancelInFlightCaptures()
                        #endif
                    }
                    if let ht = self.hdriCaptureTask {
                        await ht.value
                    }
                }
                if self.store.phase.isActivelyRecording || self.activePartKind != nil || self.stopTask != nil {
                    await self.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false, autoAdvanceDoItAll: false)
                }
                if self.isAudioToolActive || self.isStartingAudioTool || self.isStoppingAudioTool || self.audioToolStopTask != nil {
                    await self.stopActiveAudioTools(forBackground: false)
                }
                guard self.store.doItAll.active,
                      !self.isFinishingDoItAll,
                      !self.isBackgrounded,
                      self.doItAllGeneration == gen,
                      self.store.doItAll.currentIndex == stepBefore else { return }
                self.isAdvancingDoItAll = false
                self.performAdvanceDoItAllStep(skip: skip)
            }
            return
        }
        performAdvanceDoItAllStep(skip: skip)
    }

    private func performAdvanceDoItAllStep(skip: Bool) {
        guard store.doItAll.active, !isFinishingDoItAll else { return }
        doItAllGeneration &+= 1
        if let cur = store.doItAll.current {
            if skip {
                store.doItAll.skipped.insert(cur)
                store.doItAll.completed.remove(cur)
            } else {
                store.doItAll.completed.insert(cur)
                store.doItAll.skipped.remove(cur)
            }
        }
        let nextIdx = store.doItAll.currentIndex + 1
        store.doItAll.currentIndex = nextIdx
        if nextIdx >= store.doItAll.steps.count {
            finishDoItAll()
        } else {
            let prevWasScan = store.doItAll.steps[nextIdx - 1] == .scan
            let nextIsTake = store.doItAll.steps[nextIdx] == .take
            let keepSpace = prevWasScan && nextIsTake && shouldUseARFilm(setup: effectiveSetup())
            if !keepSpace { activeBundle?.arSessionResetSinceScan = true }
            reconcileSession(forceRestart: !keepSpace, keepARSpace: keepSpace)
        }
    }

    func finishDoItAll() {
        guard store.doItAll.active, !isFinishingDoItAll else { return }
        isFinishingDoItAll = true
        doItAllGeneration &+= 1
        cancelCountdownIfActive()
        store.doItAll.active = false
        if store.phase == .idle {
            store.phase = .saving(label: "Saving")
        }
        Task { @MainActor [weak self] in
            await self?.finishDoItAllAsync(reconcileAfter: true, alreadyMarked: true)
        }
    }

    private func finishDoItAllAsync(reconcileAfter: Bool, alreadyMarked: Bool = false) async {
        if !alreadyMarked {
            guard !isFinishingDoItAll else { return }
            isFinishingDoItAll = true
            doItAllGeneration &+= 1
            cancelCountdownIfActive()
            store.doItAll.active = false
            if store.phase == .idle {
                store.phase = .saving(label: "Saving")
            }
        }
        let bgToken = beginBackgroundGuard(reason: "finish-do-it-all")
        defer {
            isFinishingDoItAll = false
            applyPendingModalPauseIfNeeded()
            reconcileIfStranded()
            endBackgroundGuard(bgToken)
        }
        if let prep = prepareCaptureTask {
            prep.cancel()
            await prep.value
        }
        if isAudioToolActive || isStartingAudioTool || isStoppingAudioTool || audioToolStopTask != nil {
            await stopActiveAudioTools(forBackground: false)
        }
        if store.phase.isActivelyRecording || activePartKind != nil || stopTask != nil
            || isHDRICaptureInFlight || hdriCaptureTask != nil {
            await stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: true)
        } else {
            let hadTake = activeBundle?.parts.contains("take") == true
            await finalizeActiveBundle(showBanner: !isBackgrounded, finishedTake: hadTake)
        }
        resetHDRISession()
        if let origin = toolOrigin, store.mode == .doItAll {
            returnFromTool(to: origin)
        }
        if reconcileAfter && !isBackgrounded && !isModalPaused && pendingModalPauseAllowPassive == nil && !store.phase.isBusy && canAutoReconcile {
            reconcileSession(forceRestart: true)
        }
    }

    // MARK: - Take & Scan Execution

    private func preflightCanRecord(estimatedMBpsOverride: Double? = nil, targetURLOverride: URL? = nil, forceNew: Bool = false) -> Bool {
        if store.isCalibrating {
            store.showToast("Wait for lens calibration to finish")
            return false
        }
        if ProcessInfo.processInfo.thermalState == .critical {
            store.showToast("iPhone is too hot to record")
            return false
        }
        if let overrideURL = targetURLOverride, !FileManager.default.fileExists(atPath: overrideURL.path) {
            store.showToast("That recording is no longer available")
            return false
        }
        let append = forceNew ? nil : store.appendTarget
        if targetURLOverride == nil, activeBundle == nil, let append,
           !FileManager.default.fileExists(atPath: append.url.path) {
            cleanupStateForRemovedBundle(id: append.id, url: append.url)
            store.showToast("That recording is no longer available")
            return false
        }
        let resolved = storage.resolveActiveRoot(preferredID: store.setup.files.storageTargetID)
        if resolved.didFallback && targetURLOverride == nil && activeBundle == nil && append == nil {
            store.showToast("External drive unplugged · recording to iPhone")
        }
        let capacityURL = targetURLOverride ?? activeBundle?.url ?? append?.url ?? resolved.url
        let cap = StorageManager.capacity(of: capacityURL)
        if cap.total <= 0 {
            let mustExist = targetURLOverride != nil
                || activeBundle?.isExternal == true
                || append != nil
                || !FileManager.default.fileExists(atPath: capacityURL.path)
            if mustExist {
                store.showToast("Storage drive is unavailable")
                return false
            }
        }
        let eff = effectiveSetup()
        let estMBps = estimatedMBpsOverride ?? store.gear.estimatedMBps(eff, front: effectiveIsFront(for: eff))
        let rateBytes = Int64(max(estimatedMBpsOverride != nil ? 0.25 : 1.0, estMBps) * 1_000_000.0)
        let needed = Self.storageFloorBytes + Int64(Self.storageFloorSeconds) * rateBytes
        if cap.total > 0 && cap.free < needed {
            store.showToast("Not enough free storage to record")
            return false
        }
        // An attachment or pending append can preflight a take while telemetry still samples the root.
        if cap.total > 0, capacityURL == (activeBundle?.url ?? cachedActiveStorageInfo().url) {
            cachedStorageCapacity = (Self.normalizedPath(capacityURL), cap)
        }
        return true
    }

    private func startTakeWithOptionalCountdown() {
        guard preflightCanRecord() else { leavePreviz(resumeCamera: true); return }
        let baseSecs = store.setup.screen.countdown
        let secs = baseSecs > 0 ? baseSecs : ((store.setup.script.on && store.setup.script.countdown && store.vfIsFilmMode) ? 3 : 0)
        guard secs > 0 else {
            startTakeNow()
            return
        }
        countdownTask?.cancel()
        countdownTask = Task { @MainActor [weak self] in
            for n in stride(from: secs, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                if n == secs { self.store.dismissDepthToast() }
                self.store.phase = .countdown(n)
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled else { return }
            self.countdownTask = nil
            self.startTakeNow()
        }
    }

    private var isSessionTransitioningOrQueued: Bool {
        if !sessionSubmitQueue.isEmpty || isDrainingSessionSubmit { return true }
        if lastCompletedRequestSeq < sessionRequestSeq { return true }
        if case .transitioning = store.sessionOwner { return true }
        return false
    }

    private func startTakeNow() {
        guard !isBackgrounded, !isModalPaused, !isFinalizingBundle, !isFinishingDoItAll,
              !isAudioToolActive, !isObjectOrRoomPlanActive, !isHDRICaptureInFlight else {
            store.phase = (activeBundle != nil && isScanFirstFlow) ? .between(prompt: "Ready for take") : .idle
            return
        }
        #if !targetEnvironment(simulator)
        guard !isRequestingCorePermissions else {
            store.phase = (activeBundle != nil && isScanFirstFlow) ? .between(prompt: "Ready for take") : .idle
            return
        }
        #endif
        guard preflightCanRecord() else {
            store.phase = (activeBundle != nil && isScanFirstFlow) ? .between(prompt: "Ready for take") : .idle
            leavePreviz(resumeCamera: true)
            return
        }
        pauseAutoSaveForRecording()
        prompter.stopRehearsal()
        let pressed = ClockSync.hostTimeNow()
        let modeLabel = store.doItAll.active ? "Do It All" : (store.mode == .dual ? "Dual" : store.ways.now.name)
        let diaGen = doItAllGeneration
        let backgroundGen = backgroundGeneration
        store.dismissDepthToast()
        store.phase = .preparing
        store.liveMarkers = []
        store.elapsedSeconds = 0
        store.telemetry.liveDropsTotal = 0
        store.telemetry.liveMainDrops = 0
        store.telemetry.liveDropsByStream = [:]
        store.telemetry.exposureShifted = false

        prepareCaptureTaskID &+= 1
        let prepID = prepareCaptureTaskID
        prepareCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.prepareCaptureTaskID == prepID {
                    self.prepareCaptureTask = nil
                    self.applyPendingModalPauseIfNeeded()
                    self.reconcileIfStranded()
                }
            }
            let hadExistingBundle = self.activeBundle != nil
            var openedBundle: ActiveBundle?
            var addedPart = false
            var preexistingFiles: Set<String> = []
            #if targetEnvironment(simulator)
            let startedSensors = false
            #else
            var startedSensors = false
            #endif
            var prevTakeStartHost: Double?
            var prevScriptSnapshot: ScriptSnapshot?
            var prevMainKind = ""
            var prevMainStream: String?
            var prevMissingDepthStreams: [String] = []
            var prevScanPosition = "none"
            var prevPracticalUsed = false
            var prevPracticalStart: Double?
            var prevSharedSpaceDone = false
            do {
                guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                    throw CancellationError()
                }
                #if !targetEnvironment(simulator)
                guard await self.awaitGearReadyForCapture(),
                      !Task.isCancelled, self.doItAllGeneration == diaGen else {
                    throw CancellationError()
                }
                #endif
                let eff = self.effectiveSetup()
                let front = self.effectiveIsFront(for: eff)
                #if !targetEnvironment(simulator)
                // Previz settled film before placing any pins. Never reopen or switch to AV beneath them.
                let useARFilm = self.shouldUseARFilm(setup: eff)
                if self.store.previzActive && (!useARFilm || self.isSessionTransitioningOrQueued
                    || self.previz.spaceReset || self.arScan.purpose != .film || self.store.sessionError != nil) {
                    throw NSError(domain: "WitnessCapture", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: self.store.sessionError ?? "Tracking is unavailable."
                    ])
                }
                if useARFilm {
                    let keepSpace = self.activeBundle.map { !$0.arSessionResetSinceScan } ?? false
                    let settled = self.store.previzActive ? self.store.sessionOwner : await self.ensureSessionOwner(
                        .arWorld(purpose: "film"),
                        forceRestart: !self.isSessionTransitioningOrQueued && self.store.sessionError != nil,
                        keepARSpace: keepSpace
                    )
                    guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                        throw CancellationError()
                    }
                    // A failed acquisition already has a session problem; a superseded one is silent.
                    guard settled == .arWorld(purpose: "film"), self.backgroundGeneration == backgroundGen,
                          self.sessionTrouble == nil else { throw CancellationError() }
                } else {
                    let targetOwner = self.avCaptureOwner(for: eff, front: front)
                    let busy = self.isSessionTransitioningOrQueued
                    let initialForce = !busy && (
                        !self.avCapture.isRunning
                        || self.avCapture.needsRebuild(for: eff, front: front)
                        || self.store.sessionError != nil
                    )
                    var settled = await self.ensureSessionOwner(targetOwner, forceRestart: initialForce)
                    guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                        throw CancellationError()
                    }
                    // A stopped session can still settle on the requested owner. Give Record
                    // its one forced reopen without competing with iOS or engine-led recovery.
                    guard settled == targetOwner, self.backgroundGeneration == backgroundGen,
                          !self.avCapture.isInterrupted else { throw CancellationError() }
                    let stopped = !self.avCapture.isRunning
                    if let trouble = self.sessionTrouble {
                        guard stopped, case .stopped = trouble else { throw CancellationError() }
                    }
                    if stopped || self.avCapture.needsRebuild(for: eff, front: front) {
                        settled = await self.ensureSessionOwner(targetOwner, forceRestart: true)
                        guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                            throw CancellationError()
                        }
                    }
                    guard settled == targetOwner, self.backgroundGeneration == backgroundGen,
                          self.sessionTrouble == nil else { throw CancellationError() }
                    guard self.avCapture.isRunning else {
                        throw NSError(
                            domain: "WitnessCapture",
                            code: 3,
                            userInfo: [NSLocalizedDescriptionKey: self.store.sessionError ?? "Could not acquire camera session."]
                        )
                    }
                }
                #endif

                let bundle = try self.openOrReuseBundle(modeName: modeLabel, wanted: "take", forceNew: false, output: .video)
                openedBundle = bundle
                if bundle.isAppend {
                    preexistingFiles = Self.snapshotPartSidecarFiles(in: bundle.url)
                }
                prevTakeStartHost = bundle.takeStartHost
                prevScriptSnapshot = bundle.scriptSnapshot
                prevMainKind = bundle.mainKind
                prevMainStream = bundle.mainStream
                prevMissingDepthStreams = bundle.missingDepthStreams
                prevScanPosition = bundle.scanPosition
                prevPracticalUsed = bundle.practicalLightUsed
                prevPracticalStart = bundle.practicalLightStartHost
                prevSharedSpaceDone = bundle.didCompleteSharedSpaceTake

                let takeDir = bundle.url.appending(path: "take")
                let audioDir = bundle.url.appending(path: "audio")
                try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

                addedPart = !bundle.parts.contains("take")
                bundle.addPart("take")
                bundle.takeStartHost = pressed
                bundle.mainKind = eff.beside ? "other camera" : (front ? "phone front" : "phone back")
                bundle.mainStream = eff.beside ? "room" : (front ? "face" : "back")
                if bundle.parts.contains("scan") && bundle.scanPosition == "none" {
                    bundle.scanPosition = "before"
                }
                if self.store.isRideActive {
                    bundle.rideWriter = try? AsyncTableWriter(url: takeDir.appending(path: "ride.csv"), header: WitnessCSV.ride, append: true)
                    bundle.practicalLightUsed = true
                    bundle.practicalLightPreset = eff.elevator.preset
                    if bundle.practicalLightStartHost == nil {
                        bundle.practicalLightStartHost = pressed
                    }
                }
                if bundle.initialTrueHeadingDeg == nil {
                    #if targetEnvironment(simulator)
                    bundle.initialTrueHeadingDeg = self.currentValidTrueHeadingDeg()
                    #else
                    bundle.initialTrueHeadingDeg = useARFilm
                        ? (self.arSessionStartTrueHeadingDeg ?? self.currentValidTrueHeadingDeg())
                        : self.currentValidTrueHeadingDeg()
                    #endif
                }

                // Write unfinished info.json + WAL immediately for ALL modes (including other camera!).
                bundle.journal?.record(.partStart, tHost: pressed, fields: ["part": "take", "main": bundle.mainKind])
                if (!bundle.isAppend || bundle.existingInfo["script_id"] == nil), let script = self.store.activeScript {
                    let otherRecordings = self.store.recordings.filter {
                        $0.url.standardizedFileURL.path != bundle.url.standardizedFileURL.path
                    }
                    let number = ScriptTakeHelper.nextTakeNumber(for: script.id, in: otherRecordings)
                    let initialMode: String? = eff.script.on
                        ? (eff.script.move == .voice ? "voice" : (eff.script.move == .speed ? "auto" : "tap"))
                        : nil
                    bundle.scriptSnapshot = ScriptSnapshot(
                        script: script, takeNumber: number, scrollMode: initialMode, capturedAt: bundle.startedAt
                    )
                }
                bundle.missingDepthStreams = self.store.hasActiveDepthStepDown ? self.store.lastDepthStepDown.streamKeys : []
                self.writeBundleInfo(bundle, unfinished: true, openingNote: self.store.telemetry.activeFallbackNote)
                self.writeMetadataSidecars(into: bundle)

                self.beginCaptureToken()
                #if targetEnvironment(simulator)
                try await self.simulator.startTake(
                    bundleURL: bundle.url, takeDir: takeDir, audioDir: audioDir,
                    setup: eff, isFront: front
                )
                self.activePartKind = "take_sim"
                #else
                let (backRot, rotSrc) = self.currentBackRotation()
                self.sensors.startRecording(in: bundle.url, append: true)
                startedSensors = true
                if useARFilm {
                    try await self.arScan.startFilm(
                        bundleURL: bundle.url, takeDir: takeDir, audioDir: audioDir,
                        pressedHost: pressed, backRotation: backRot, rotationSource: rotSrc,
                        journal: bundle.journal, isInternalStorage: !bundle.isExternal
                    )
                    bundle.didCompleteSharedSpaceTake = false
                    bundle.scanSharesSpace = bundle.parts.contains("scan") && !bundle.arSessionResetSinceScan && !bundle.isAppend
                    self.activePartKind = "take_ar"
                } else {
                    bundle.didCompleteSharedSpaceTake = false
                    bundle.scanSharesSpace = false
                    bundle.arSessionResetSinceScan = true
                    try await self.avCapture.startRecording(
                        bundleURL: bundle.url, takeDir: takeDir, audioDir: audioDir,
                        pressedHost: pressed, backRotation: backRot, rotationSource: rotSrc,
                        journal: bundle.journal, isInternalStorage: !bundle.isExternal
                    )
                    // Starting can reopen the session. Keep the result with this take through later mode changes.
                    bundle.missingDepthStreams = self.store.lastDepthStepDown.streamKeys
                    self.activePartKind = "take_av"
                }
                #endif

                if self.isBackgrounded {
                    await self.abortStartedCaptureForBackground()
                    return
                }
                if Task.isCancelled || self.doItAllGeneration != diaGen {
                    await self.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false, autoAdvanceDoItAll: false)
                    return
                }

                // Start prompter only after capture actually starts so a failed start never writes `take/said.json`.
                if eff.script.on {
                    self.prompter.start(script: self.store.prompter.script, config: eff.script, saveDirectory: takeDir)
                }

                self.store.phase = .recording
                self.store.activeBundleName = bundle.url.deletingPathExtension().lastPathComponent
                self.syncThermalShedForActiveCapture()
                AppLogger.info("backend", "take started in \(bundle.url.lastPathComponent) (\(self.activePartKind ?? ""))")
            } catch {
                self.endCaptureToken()
                let isCancel = error is CancellationError
                if !isCancel {
                    AppLogger.error("backend", "startTake failed: \(error.localizedDescription)")
                }
                await self.cleanupFailedPartStart(
                    bundle: openedBundle,
                    partName: "take",
                    addedPart: addedPart,
                    hadExistingBundle: hadExistingBundle,
                    startedSensors: startedSensors,
                    preexistingFiles: preexistingFiles
                ) { b in
                    b.takeStartHost = prevTakeStartHost
                    if b.scriptSnapshot != nil, hadExistingBundle || self.store.doItAll.active {
                        if let previous = prevScriptSnapshot {
                            try? BundleLibrary.writeScriptSnapshot(previous, in: b.url)
                        } else if !preexistingFiles.contains(ScriptSnapshot.relativePath) {
                            try? FileManager.default.removeItem(at: b.url.appending(path: ScriptSnapshot.relativePath))
                        }
                    }
                    b.scriptSnapshot = prevScriptSnapshot
                    b.mainKind = prevMainKind
                    b.mainStream = prevMainStream
                    b.missingDepthStreams = prevMissingDepthStreams
                    b.scanPosition = prevScanPosition
                    b.practicalLightUsed = prevPracticalUsed
                    b.practicalLightStartHost = prevPracticalStart
                    b.didCompleteSharedSpaceTake = prevSharedSpaceDone
                }
                self.activePartKind = nil
                // Leaving Previz can apply a queued modal pause synchronously. Judge the
                // recording failure before that pause changes the camera's foreground state.
                let reportFailure = !isCancel && !Task.isCancelled
                    && self.backgroundGeneration == backgroundGen && self.sessionIsForeground
                if self.store.previzActive {
                    // Previz cannot be between scan-first steps. Honor a queued modal before reopening.
                    self.store.phase = .idle
                    self.previz.useAVFallback = !isCancel || self.previz.useAVFallback
                    self.leavePreviz(resumeCamera: true)
                }
                if self.isBackgrounded {
                    if self.activeBundle != nil, self.isScanFirstFlow {
                        self.isScanFirstFlow = false
                        self.store.doItAll.active = false
                        await self.finalizeActiveBundle(showBanner: false, finishedTake: self.activeBundle?.parts.contains("take") == true)
                    } else {
                        self.store.phase = .idle
                    }
                    if self.isBackgrounded {
                        await self.stopSessionAll()
                    }
                    if self.isBackgrounded {
                        #if !targetEnvironment(simulator)
                        self.sensors.sleep()
                        #endif
                    }
                } else {
                    self.store.phase = (hadExistingBundle && self.isScanFirstFlow) ? .between(prompt: "Ready for take") : .idle
                    if reportFailure {
                        self.store.showToast("Could not start recording: \(error.localizedDescription)")
                    }
                    self.pumpAutoSaveQueue()
                }
            }
        }
    }

    private func startScanCapture(isFace: Bool, scanFirst: Bool) {
        guard !isBackgrounded, !isModalPaused, !isFinalizingBundle, !isFinishingDoItAll,
              !isAudioToolActive, !isObjectOrRoomPlanActive, !isHDRICaptureInFlight else { return }
        #if !targetEnvironment(simulator)
        guard !isRequestingCorePermissions else { return }
        if isFace && !FaceScanEngine.isSupported {
            store.showToast("TrueDepth face tracking is not supported on this iPhone")
            return
        }
        #endif
        guard preflightCanRecord() else { return }
        pauseAutoSaveForRecording()
        isScanFirstFlow = scanFirst
        let modeLabel = store.doItAll.active ? "Do It All" : (scanFirst ? store.ways.now.name : (isFace ? "Face Scan" : "3D Scan"))
        let wanted = scanFirst || store.doItAll.active ? "take" : "scan"
        let diaGen = doItAllGeneration
        let backgroundGen = backgroundGeneration
        store.dismissDepthToast()
        store.phase = .preparing
        store.elapsedSeconds = 0
        store.telemetry.liveDropsTotal = 0
        store.telemetry.liveMainDrops = 0
        store.telemetry.liveDropsByStream = [:]

        prepareCaptureTaskID &+= 1
        let prepID = prepareCaptureTaskID
        prepareCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.prepareCaptureTaskID == prepID {
                    self.prepareCaptureTask = nil
                    self.applyPendingModalPauseIfNeeded()
                    self.reconcileIfStranded()
                }
            }
            let hadExistingBundle = self.activeBundle != nil
            var openedBundle: ActiveBundle?
            var addedPart = false
            var preexistingFiles: Set<String> = []
            #if targetEnvironment(simulator)
            let startedSensors = false
            #else
            var startedSensors = false
            #endif
            var prevScanPosition = "none"
            var prevHasFaceScan = false
            var prevScanStartHost: Double?
            var prevSharedSpaceDone = false
            do {
                guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                    throw CancellationError()
                }
                #if !targetEnvironment(simulator)
                guard await self.awaitGearReadyForCapture(),
                      !Task.isCancelled, self.doItAllGeneration == diaGen else {
                    throw CancellationError()
                }
                if isFace {
                    let initialForce = !self.isSessionTransitioningOrQueued && (!self.faceScan.isOpen || self.store.sessionError != nil)
                    var settled = await self.ensureSessionOwner(.arFace, forceRestart: initialForce)
                    guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                        throw CancellationError()
                    }
                    guard settled == .arFace, self.backgroundGeneration == backgroundGen,
                          self.sessionTrouble == nil else { throw CancellationError() }
                    if !self.faceScan.isOpen {
                        settled = await self.ensureSessionOwner(.arFace, forceRestart: true)
                        guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                            throw CancellationError()
                        }
                    }
                    guard settled == .arFace, self.backgroundGeneration == backgroundGen,
                          self.sessionTrouble == nil else { throw CancellationError() }
                    guard self.faceScan.isOpen else {
                        throw NSError(
                            domain: "WitnessCapture",
                            code: 4,
                            userInfo: [NSLocalizedDescriptionKey: self.store.sessionError ?? "Could not acquire TrueDepth face session."]
                        )
                    }
                } else {
                    let initialForce = !self.isSessionTransitioningOrQueued && self.store.sessionError != nil
                    let settled = await self.ensureSessionOwner(.arWorld(purpose: "scan"), forceRestart: initialForce)
                    guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.doItAllGeneration == diaGen else {
                        throw CancellationError()
                    }
                    guard settled == .arWorld(purpose: "scan"), self.backgroundGeneration == backgroundGen,
                          self.sessionTrouble == nil else { throw CancellationError() }
                }
                #endif

                let bundle = try self.openOrReuseBundle(modeName: modeLabel, wanted: wanted, forceNew: false, output: isFace ? .face : .mesh)
                openedBundle = bundle
                if bundle.isAppend || hadExistingBundle {
                    preexistingFiles = Self.snapshotPartSidecarFiles(in: bundle.url, scan: isFace ? .face : .mesh)
                }
                prevScanPosition = bundle.scanPosition
                prevHasFaceScan = bundle.hasFaceScan
                prevScanStartHost = bundle.scanStartHost
                prevSharedSpaceDone = bundle.didCompleteSharedSpaceTake

                let scanDir = bundle.url.appending(path: "scan")
                let faceDir = scanDir.appending(path: "face")
                try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
                let hadTake = bundle.parts.contains("take")
                addedPart = !bundle.parts.contains("scan")
                bundle.addPart("scan")
                if !isFace {
                    bundle.scanPosition = hadTake ? "after" : "before"
                    if hadTake {
                        // Post-take scan after ARKit pause/reset never shares space unless explicitly uninterrupted.
                        bundle.scanSharesSpace = false
                        bundle.didCompleteSharedSpaceTake = false
                        bundle.arSessionResetSinceScan = true
                    } else {
                        bundle.arSessionResetSinceScan = false
                    }
                    if bundle.initialTrueHeadingDeg == nil {
                        bundle.initialTrueHeadingDeg = self.arSessionStartTrueHeadingDeg ?? self.currentValidTrueHeadingDeg()
                    }
                }
                // Note: `bundle.hasFaceScan` is set on completion only when frames or neutral.obj were written.
                let now = ClockSync.hostTimeNow()
                bundle.scanStartHost = now
                bundle.journal?.record(.partStart, tHost: now, fields: ["part": isFace ? "face_scan" : "scan"])
                self.writeBundleInfo(bundle, unfinished: true)

                self.activeScanAddedPart = addedPart
                self.activeScanHadExistingBundle = hadExistingBundle
                self.activeScanPrevPosition = prevScanPosition
                self.activeScanPrevHasFace = prevHasFaceScan
                self.activeScanPrevStartHost = prevScanStartHost
                self.activeScanPreexistingFiles = preexistingFiles

                self.beginCaptureToken()
                #if targetEnvironment(simulator)
                self.simulator.startScan(scanDir: scanDir, isFace: isFace)
                self.activePartKind = isFace ? "scan_face_sim" : "scan_sim"
                #else
                self.sensors.startRecording(in: bundle.url, append: true)
                startedSensors = true
                if isFace {
                    try await self.faceScan.startRecording(in: faceDir)
                    self.activePartKind = "scan_face"
                } else {
                    let eff = self.effectiveSetup()
                    let (backRot, _) = self.currentBackRotation()
                    try await self.arScan.startScan(
                        scanDir: scanDir,
                        hdriDir: bundle.url.appending(path: "hdri"),
                        playChirps: eff.beside && eff.sound.beep,
                        backRotation: backRot,
                        journal: bundle.journal,
                        isInternalStorage: !bundle.isExternal
                    )
                    self.activePartKind = "scan_ar"
                }
                #endif

                if self.isBackgrounded {
                    await self.abortStartedCaptureForBackground()
                    return
                }
                if Task.isCancelled || self.doItAllGeneration != diaGen {
                    await self.cancelActiveScanAndDiscard()
                    return
                }

                bundle.scanStartHost = ClockSync.hostTimeNow()
                self.store.phase = .scanning
                self.store.activeBundleName = bundle.url.deletingPathExtension().lastPathComponent
                self.syncThermalShedForActiveCapture()
            } catch {
                self.endCaptureToken()
                let isCancel = error is CancellationError
                if !isCancel {
                    AppLogger.error("backend", "startScan failed: \(error.localizedDescription)")
                }
                await self.cleanupFailedPartStart(
                    bundle: openedBundle,
                    partName: "scan",
                    addedPart: addedPart,
                    hadExistingBundle: hadExistingBundle,
                    startedSensors: startedSensors,
                    scan: isFace ? .face : .mesh,
                    preexistingFiles: preexistingFiles
                ) { b in
                    b.scanPosition = prevScanPosition
                    b.hasFaceScan = prevHasFaceScan
                    b.scanStartHost = prevScanStartHost
                    b.didCompleteSharedSpaceTake = prevSharedSpaceDone
                }
                self.isScanFirstFlow = false
                self.activePartKind = nil
                self.store.phase = .idle
                if self.isBackgrounded {
                    await self.stopSessionAll()
                    if self.isBackgrounded {
                        #if !targetEnvironment(simulator)
                        self.sensors.sleep()
                        #endif
                    }
                } else {
                    if !isCancel, !Task.isCancelled, self.backgroundGeneration == backgroundGen, self.sessionIsForeground {
                        self.store.showToast("Could not start scan: \(error.localizedDescription)")
                    }
                    self.pumpAutoSaveQueue()
                }
            }
        }
    }

    private func abortStartedCaptureForBackground() async {
        let bgToken = beginBackgroundGuard(reason: "abort-start-on-background")
        defer { endBackgroundGuard(bgToken) }
        await stopActiveCaptureAndFinalize(reason: "App moved to background", forceCloseBundle: true)
        guard isBackgrounded else { return }
        await stopSessionAll()
        guard isBackgrounded else { return }
        #if !targetEnvironment(simulator)
        sensors.sleep()
        #endif
    }

    private static let fixedPartSidecarRelPaths: [String] = [
        "imu.csv",
        "attitude.csv",
        "height.csv",
        "slate/slate.json",
        ScriptSnapshot.relativePath,
        "slate/events.csv",
        "metadata/acam.json",
        "metadata/sun.json",
        "metadata/flicker.json",
        "take/ride.csv",
        "take/said.json",
        "take/practical_light.json",
        "take/feature_points.ply",
        "take/planes.json",
        "scan/feature_points.ply",
        "scan/planes.json",
        "take/room_disparity.bin",
        "take/room_disparity.csv",
        "take/room_disparity_camera.json",
    ]

    private static func snapshotPartSidecarFiles(in bundleURL: URL, scan: BundleLibrary.CaptureOutput? = nil) -> Set<String> {
        let fm = FileManager.default
        var found = Set<String>()
        for rel in fixedPartSidecarRelPaths where fm.fileExists(atPath: bundleURL.appending(path: rel).path) {
            found.insert(rel)
        }
        let sensorsDir = bundleURL.appending(path: "sensors")
        if let items = try? fm.contentsOfDirectory(atPath: sensorsDir.path) {
            for name in items { found.insert("sensors/\(name)") }
        }
        if let scan {
            for folder in scan.scanFolders {
                let dir = bundleURL.appending(path: folder)
                guard BundleFile.isDirectory(dir) else { break }
                found.insert(folder)
                for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] { found.insert("\(folder)/\(name)") }
            }
        }
        return found
    }

    private func cleanupFailedPartStart(
        bundle: ActiveBundle?,
        partName: String,
        addedPart: Bool,
        hadExistingBundle: Bool,
        startedSensors: Bool,
        scan: BundleLibrary.CaptureOutput? = nil,
        preexistingFiles: Set<String> = [],
        restoreFields: (ActiveBundle) -> Void
    ) async {
        #if !targetEnvironment(simulator)
        if startedSensors {
            await sensors.stopAndFlush()
        }
        #endif
        guard let b = bundle else { return }
        if let rw = b.rideWriter {
            b.rideWriter = nil
            await rw.close()
        }
        if let scan, hadExistingBundle || b.isAppend {
            let current = Self.snapshotPartSidecarFiles(in: b.url, scan: scan)
            for path in scan.addedScanPaths(before: preexistingFiles, after: current) {
                // POSIX remove only accepts files and empty directories.
                _ = Darwin.remove(b.url.appending(path: path).path)
            }
        }
        if hadExistingBundle || store.doItAll.active {
            if addedPart {
                b.parts.removeAll { $0 == partName }
            }
            restoreFields(b)
            writeBundleInfo(b, unfinished: true)
        } else if b.isAppend {
            if addedPart {
                b.parts.removeAll { $0 == partName }
            }
            restoreFields(b)
            await b.eventsWriter?.close()
            b.eventsWriter = nil
            await b.journal?.commitAndClose(fields: ["aborted": true, "part": partName])
            b.journal = nil
            _ = clockSync.endSession()
            if !b.existingInfo.isEmpty {
                SafeJSON.write(b.existingInfo, to: b.url.appending(path: "info.json"))
            }
            let fm = FileManager.default
            let currentSidecars = Self.snapshotPartSidecarFiles(in: b.url)
            for rel in currentSidecars.subtracting(preexistingFiles) {
                try? fm.removeItem(at: b.url.appending(path: rel))
            }
            if activeBundle === b {
                activeBundle = nil
                store.activeBundleName = nil
            }
            var touched = Set(["info.json", "journal.jsonl", "events.csv"])
            touched.formUnion(currentSidecars)
            touched.formUnion(preexistingFiles.filter { $0 != "scan" && !$0.hasPrefix("scan/") })
            await syncManifestAfterMutation(for: b.url, relPaths: Array(touched).sorted())
        } else {
            await b.eventsWriter?.close()
            b.eventsWriter = nil
            await b.journal?.closeWithoutCommit()
            b.journal = nil
            _ = clockSync.endSession()
            if activeBundle === b {
                activeBundle = nil
                store.activeBundleName = nil
            }
            await discardNewBundle(at: b.url)
        }
    }

    private func stopActiveCaptureAndFinalize(
        reason: String?,
        forceCloseBundle: Bool,
        autoAdvanceDoItAll: Bool = true,
        showStopToast: Bool = true
    ) async {
        if let existing = stopTask {
            if let reason {
                activeBundle?.endedBy = activeBundle?.endedBy ?? reason
            }
            await existing.value
            if forceCloseBundle, activeBundle != nil, activePartKind == nil, !isStopping {
                store.doItAll.active = false
                isScanFirstFlow = false
                let hadTake = activeBundle?.parts.contains("take") == true
                await finalizeActiveBundle(showBanner: !isBackgrounded, finishedTake: hadTake)
            }
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performStopActiveCaptureAndFinalize(
                reason: reason,
                forceCloseBundle: forceCloseBundle,
                autoAdvanceDoItAll: autoAdvanceDoItAll,
                showStopToast: showStopToast
            )
        }
        stopTask = task
        await task.value
        if stopTask == task {
            stopTask = nil
        }
    }

    private func performStopActiveCaptureAndFinalize(
        reason: String?,
        forceCloseBundle: Bool,
        autoAdvanceDoItAll: Bool,
        showStopToast: Bool
    ) async {
        guard !isStopping else { return }
        isStopping = true
        let bgToken = beginBackgroundGuard(reason: "stop-capture")
        defer {
            isStopping = false
            stopTask = nil
            applyPendingModalPauseIfNeeded()
            reconcileIfStranded()
            endBackgroundGuard(bgToken)
        }

        let wasCapturingPhoto: Bool
        if case .capturingPhoto = store.phase { wasCapturingPhoto = true } else { wasCapturingPhoto = false }
        let part = activePartKind
        activePartKind = nil
        endCaptureToken()
        let stopHost = ClockSync.hostTimeNow()
        store.phase = .saving(label: "Saving")
        if let reason {
            activeBundle?.endedBy = reason
            if showStopToast, !store.previzActive || !previz.spaceReset { store.showToast("Stopped: \(reason)") }
        }

        let bundle = activeBundle
        var finishedTake = false
        var finishedScan = false
        var surveyAtStop: SurveySnapshot?

        // Stop video/audio capture BEFORE awaiting `prompter.stop()` so writers stop immediately.
        switch part {
        #if targetEnvironment(simulator)
        case "take_sim":
            if store.previzActive && !previz.spaceReset { surveyAtStop = store.survey }
            if let res = await simulator.stopTake(), let b = bundle {
                b.takeSeconds = res.seconds
                b.totalSeconds += res.seconds
                b.streamStats.append(contentsOf: res.streamStats)
                b.verdict = res.verdict
                b.audioPeakLinear = res.audioPeakLinear
                b.audioDistinctness = res.audioDistinctness
                b.mainStream = res.mainStream
                let written = res.streamStats.first(where: { $0.stream == res.mainStream })?.writtenFrames ?? 0
                b.mainWrittenFrames = written
                b.journal?.record(.partEnd, fields: ["part": "take", "seconds": res.seconds])
                recordMatchedExposure(from: store.reading, takeName: store.slate.shortCode)
                finishedTake = true
            } else if let b = bundle {
                b.finalizeFailed = true
                b.mainWrittenFrames = 0
            }
        #endif
        case "take_av":
            let res = await avCapture.stopRecording(playTailChirp: reason == nil)
            if let b = bundle {
                b.takeSeconds = res.seconds
                b.totalSeconds += res.seconds
                b.streamStats.append(contentsOf: res.streamStats)
                b.verdict = res.verdict
                b.audioPeakLinear = res.audioPeakLinear
                b.audioClippedSamples = res.audioClippedSamples
                b.audioDistinctness = res.audioDistinctness
                b.exposureShifts.append(contentsOf: res.exposureShifts)
                b.thermalShedStreams.append(contentsOf: res.thermalShedStreams)
                b.mainStream = res.mainStream
                b.fallbackNote = res.fallbackNote
                b.wasDaylight = res.wasDaylight
                b.finalizeFailed = b.finalizeFailed || res.finalizeFailed
                b.writeErrors.append(contentsOf: res.writeErrors)
                let written = res.streamStats.first(where: { $0.stream == res.mainStream })?.writtenFrames ?? 0
                b.mainWrittenFrames = written
                b.journal?.record(.partEnd, fields: ["part": "take", "seconds": res.seconds])
                recordMatchedExposure(from: res.lastReading, takeName: store.slate.shortCode)
                finishedTake = true
            }
        case "take_ar":
            if let res = await arScan.stopFilm(), let b = bundle {
                surveyAtStop = res.surveyAtStop
                b.takeSeconds = res.durationSeconds
                b.totalSeconds += res.durationSeconds
                b.streamStats.append(contentsOf: res.streamStats)
                b.verdict = res.verdict
                b.audioPeakLinear = res.audioPeakLinear
                b.audioClippedSamples = res.audioClippedSamples
                b.audioDistinctness = .single
                b.exposureShifts.append(contentsOf: res.exposureShifts)
                b.thermalShedStreams.append(contentsOf: res.thermalShedStreams)
                b.mainStream = "back"
                b.fallbackNote = res.fallbackNote
                b.finalizeFailed = b.finalizeFailed || res.finalizeFailed
                b.writeErrors.append(contentsOf: res.writeErrors)
                b.mainWrittenFrames = res.writtenFrames
                if !res.didKeepSpace {
                    b.arSessionResetSinceScan = true
                    b.scanSharesSpace = false
                    b.didCompleteSharedSpaceTake = false
                } else if b.scanSharesSpace && !b.arSessionResetSinceScan && !b.isAppend {
                    b.didCompleteSharedSpaceTake = true
                }
                b.wasDaylight = arScan.isDaylight
                b.journal?.record(.partEnd, fields: ["part": "take", "seconds": res.durationSeconds])
                recordMatchedExposure(from: arScan.latestReading, takeName: store.slate.shortCode)
                finishedTake = true
            } else if let b = bundle {
                b.finalizeFailed = true
                b.mainWrittenFrames = 0
            }
        #if targetEnvironment(simulator)
        case "scan_sim", "scan_face_sim":
            let res = await simulator.stopScan()
            if let b = bundle {
                b.totalSeconds += res.seconds
                b.streamStats.append(contentsOf: res.streamStats)
                if res.hasHDRIProbe { b.hasHDRI = true }
                if res.hasFaceScan { b.hasFaceScan = true }
                b.journal?.record(.partEnd, fields: ["part": res.hasFaceScan ? "face_scan" : "scan", "seconds": res.seconds])
                finishedScan = !res.hasFaceScan
            }
        #endif
        case "scan_ar":
            if let res = await arScan.stopScan(), let b = bundle {
                b.totalSeconds += res.durationSeconds
                b.streamStats.append(contentsOf: res.streamStats)
                if res.probeEXRURL != nil || res.probeHDRURL != nil { b.hasHDRI = true }
                b.finalizeFailed = b.finalizeFailed || res.finalizeFailed
                b.writeErrors.append(contentsOf: res.writeErrors)
                if res.frameCount == 0 && !b.parts.contains("take") {
                    b.mainWrittenFrames = 0
                } else if b.mainWrittenFrames == nil {
                    b.mainWrittenFrames = res.frameCount
                }
                b.journal?.record(.partEnd, fields: ["part": "scan", "seconds": res.durationSeconds])
                finishedScan = true
            } else if let b = bundle {
                b.finalizeFailed = true
            }
        case "scan_face":
            if let res = await faceScan.stopRecording(), let b = bundle {
                b.totalSeconds += res.durationSeconds
                b.hasFaceScan = b.hasFaceScan || res.frameCount > 0 || res.hasNeutralOBJ
                b.finalizeFailed = b.finalizeFailed || res.finalizeFailed
                b.writeErrors.append(contentsOf: res.writeErrors)
                if res.frameCount == 0 && !b.parts.contains("take") {
                    b.mainWrittenFrames = 0
                } else if b.mainWrittenFrames == nil {
                    b.mainWrittenFrames = res.frameCount
                }
                b.journal?.record(.partEnd, fields: ["part": "face_scan", "seconds": res.durationSeconds, "frames": res.frameCount])
            } else if let b = bundle {
                b.finalizeFailed = true
            }
        default:
            if wasCapturingPhoto || isHDRICaptureInFlight || hdriCaptureTask != nil {
                let pendingHDRI = hdriCaptureTask
                pendingHDRI?.cancel()
                #if !targetEnvironment(simulator)
                // Keep SessionCoordinator as sole owner of hdriEngine.open()/close() so foreground
                // interruptions/auto-stops never leave HDRI mode with a dead black preview.
                await hdriEngine.cancelInFlightCaptures()
                #endif
                if let pendingHDRI {
                    await pendingHDRI.value
                }
            }
        }

        #if !targetEnvironment(simulator)
        if part != nil {
            await sensors.stopAndFlush()
        }
        #endif

        if part == "take_av" || part == "take_ar" || part == "take_sim" {
            if store.previzActive, finishedTake, let bundle,
               await writePrevizMarkers(surveyAtStop, into: bundle.url) {
                bundle.hasSurvey = true
            }
            await prompter.stop()
            let summary = prompter.lastRunSummary()
            if bundle?.scriptSnapshot != nil {
                if let mode = summary.scrollMode { bundle?.scriptSnapshot?.scrollMode = mode }
                if !summary.beatTimestamps.isEmpty {
                    bundle?.scriptSnapshot?.beatTimestamps = summary.beatTimestamps
                }
                prompter.reset()
                // A Files or offload edit during the take must only affect the next read.
                if store.activeScript?.body != prompter.script {
                    await refreshScripts()
                }
            }
        }
        if let rw = bundle?.rideWriter {
            bundle?.rideWriter = nil
            await rw.close()
        }
        if let b = bundle, b.practicalLightUsed {
            if b.practicalLightEndHost == nil || store.isRideActive {
                b.practicalLightEndHost = stopHost
            }
            writePracticalLightJSON(into: b)
        }

        let shouldForceClose = forceCloseBundle || isBackgrounded
        if shouldForceClose {
            store.doItAll.active = false
        }

        // Scan-first flow transitions to `.between` and keeps the same bundle open!
        if finishedScan && isScanFirstFlow && !shouldForceClose && reason == nil {
            if let b = bundle { writeBundleInfo(b, unfinished: true) }
            let eff = effectiveSetup()
            let keepSpace = shouldUseARFilm(setup: eff)
            if !keepSpace { bundle?.arSessionResetSinceScan = true }
            store.phase = .between(prompt: eff.beside ? "Press to record" : "Frame your shot and press to film")
            pendingAutoStartOnStill = !eff.beside && effectiveIsFront(for: eff)
            reconcileSession(forceRestart: !keepSpace, keepARSpace: keepSpace)
            return
        }

        // Guided Do It All stays in the same bundle until `finishDoItAll()`!
        if store.doItAll.active && store.mode == .doItAll && !shouldForceClose && reason == nil {
            if let b = bundle { writeBundleInfo(b, unfinished: true) }
            store.phase = .idle
            if autoAdvanceDoItAll && (finishedTake || finishedScan) {
                isStopping = false
                stopTask = nil
                advanceDoItAll(skip: false)
            }
            return
        }

        store.doItAll.active = false
        isScanFirstFlow = false
        await finalizeActiveBundle(showBanner: !isBackgrounded, finishedTake: finishedTake)
        if store.previzActive && (shouldForceClose || reason != nil || previz.useAVFallback
            || lastAppliedThermalShedLevel > 0 || bundle?.finalizeFailed == true) {
            leavePreviz(resumeCamera: true)
        }
    }

    // MARK: - Bundle Open / Info / Finalize

    private func openOrReuseBundle(modeName: String, wanted: String, forceNew: Bool,
                                   output: BundleLibrary.CaptureOutput? = nil) throws -> ActiveBundle {
        if !forceNew, let output, let url = activeBundle?.url ?? store.appendTarget?.url, output.wouldOverwrite(in: url) {
            store.showToast("Already saved in this take")
            throw CancellationError()
        }
        if !forceNew, let existing = activeBundle {
            return existing
        }
        let eff = effectiveSetup()
        let front = effectiveIsFront(for: eff)
        let mainKind = eff.beside ? "other camera" : (front ? "phone front" : "phone back")

        if !forceNew, let append = store.appendTarget {
            guard FileManager.default.fileExists(atPath: append.url.path) else {
                cleanupStateForRemovedBundle(id: append.id, url: append.url)
                throw NSError(
                    domain: "WitnessStorage",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "That recording is no longer available."]
                )
            }
            let infoURL = append.url.appending(path: "info.json")
            let existingInfo = SafeJSON.readDictionary(from: infoURL) ?? [:]
            let bid = existingInfo["bundle_id"] as? String ?? UUID().uuidString
            let b = ActiveBundle(
                url: append.url, bundleID: bid, isExternal: append.isExternal,
                isAppend: true, mainKind: wanted == "scan" ? "" : mainKind, modeName: modeName,
                wanted: wanted, existingInfo: existingInfo
            )
            // Mark reopened committed bundle unfinished for WAL/crash recovery (keeping `existingInfo` intact for rollback).
            var reopenedInfo = existingInfo
            reopenedInfo["unfinished"] = true
            SafeJSON.write(reopenedInfo, to: infoURL)
            b.journal = try? TakeJournal(bundleURL: append.url, append: true)
            b.journal?.record(.begin, fields: ["bundle_id": bid, "append": true, "mode": modeName])
            b.eventsWriter = try? AsyncTableWriter(url: append.url.appending(path: "events.csv"), header: WitnessCSV.events, append: true)
            b.initialSun = store.sun ?? sensors.latestSun
            clockSync.beginSession(fps: store.activeCamera.fps, queryNTP: store.setup.files.ntpSync)
            activeBundle = b
            return b
        }

        let resolved = storage.resolveActiveRoot(preferredID: store.setup.files.storageTargetID)
        let url = try SafeJSON.createBundleFolder(in: resolved.url)
        let bid = UUID().uuidString
        let b = ActiveBundle(
            url: url, bundleID: bid, isExternal: resolved.isExternal,
            isAppend: false, mainKind: wanted == "scan" ? "" : mainKind,
            modeName: modeName, wanted: wanted
        )
        stampProject(in: &b.existingInfo, at: url)
        b.journal = try? TakeJournal(bundleURL: url, append: false)
        b.journal?.record(.begin, fields: ["bundle_id": bid, "mode": modeName, "main": b.mainKind])
        b.eventsWriter = try? AsyncTableWriter(url: url.appending(path: "events.csv"), header: WitnessCSV.events, append: false)
        b.initialSun = store.sun ?? sensors.latestSun
        if !standaloneSlateEvents.isEmpty {
            b.slateEvents = standaloneSlateEvents
            standaloneSlateEvents.removeAll()
        }
        if !standaloneMarkerTaps.isEmpty {
            for tap in standaloneMarkerTaps {
                b.eventsWriter?.appendRow([WitnessCSV.fmt(tap.tHost), "marker_tap", "Actor tap", tap.value])
            }
            standaloneMarkerTaps.removeAll()
        }
        clockSync.beginSession(fps: store.activeCamera.fps, queryNTP: store.setup.files.ntpSync)
        LensCalibrationEngine.copyIntoBundle(url, model: LensCalibrationEngine.deviceModel, roomWidth: eff.room.width)
        activeBundle = b
        return b
    }

    private static func sameBundleURL(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func healthRank(_ grade: HealthGrade) -> Int {
        switch grade {
        case .clean: 0
        case .warn: 1
        case .drops: 2
        }
    }

    private static func worseHealthGrade(_ a: HealthGrade, _ b: HealthGrade) -> HealthGrade {
        healthRank(a) >= healthRank(b) ? a : b
    }

    private func beginSideCaptureJournal(at url: URL, isNew: Bool, modeName: String, part: String, bundleID: String? = nil) {
        if let ab = activeBundle, Self.sameBundleURL(ab.url, url) { return }
        let key = Self.normalizedPath(url)
        if var existing = sideCaptureJournals[key] {
            existing.count += 1
            sideCaptureJournals[key] = existing
            existing.journal?.record(.partStart, fields: ["mode": modeName, "part": part])
            return
        }
        let infoURL = url.appending(path: "info.json")
        var info = SafeJSON.readDictionary(from: infoURL) ?? [:]
        let bid = bundleID ?? (info["bundle_id"] as? String) ?? UUID().uuidString
        if !isNew {
            info["unfinished"] = true
            SafeJSON.write(info, to: infoURL)
        }
        let j = try? TakeJournal(bundleURL: url, append: !isNew)
        j?.record(.begin, fields: ["bundle_id": bid, "append": !isNew, "mode": modeName, "part": part])
        sideCaptureJournals[key] = (journal: j, count: 1, isNew: isNew)
    }

    private func ensureSideCaptureJournalOpen(at url: URL, isNew: Bool, modeName: String, part: String) {
        if let ab = activeBundle, Self.sameBundleURL(ab.url, url) { return }
        let key = Self.normalizedPath(url)
        if sideCaptureJournals[key] == nil {
            beginSideCaptureJournal(at: url, isNew: isNew, modeName: modeName, part: part)
        }
    }

    nonisolated private static func isStandaloneBundleEmpty(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return false }
        let audioDir = url.appending(path: "audio")
        if let items = try? fm.contentsOfDirectory(atPath: audioDir.path),
           items.contains(where: { !$0.hasPrefix(".") }) {
            return false
        }
        let platesDir = url.appending(path: "plates")
        if let items = try? fm.contentsOfDirectory(atPath: platesDir.path),
           items.contains(where: { !$0.hasPrefix(".") }) {
            return false
        }
        let surveyDir = url.appending(path: "survey")
        if let items = try? fm.contentsOfDirectory(atPath: surveyDir.path),
           items.contains(where: { !$0.hasPrefix(".") }) {
            return false
        }
        if let b = BundleLibrary.readBundleSync(at: url) {
            return BundleLibrary.isEmptyBundle(b)
        }
        guard let e = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return false
        }
        let allowed: Set<String> = ["info.json", "journal.jsonl", "events.csv"]
        for case let u as URL in e {
            if (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                if !allowed.contains(u.lastPathComponent) { return false }
            }
        }
        return true
    }

    /// Commits (or discards, removing empty new standalone bundles) a side-capture WAL journal
    /// and awaits manifest generation/refresh AFTER `commitAndClose()` completes.
    private func finishSideCapture(
        at url: URL,
        succeeded: Bool,
        isNew: Bool,
        relPaths: [String]? = nil,
        mutateInfo: ((inout [String: Any]) -> Void)? = nil
    ) async {
        if let ab = activeBundle, Self.sameBundleURL(ab.url, url) {
            if succeeded, let mutateInfo {
                touchBundleFlags(at: url, syncManifest: false, mutate: mutateInfo)
            }
            return
        }
        let key = Self.normalizedPath(url)
        var closingJournal: TakeJournal?
        var shouldClose = true
        var effectiveIsNew = isNew
        if var entry = sideCaptureJournals[key] {
            effectiveIsNew = entry.isNew || isNew
            entry.count -= 1
            if entry.count <= 0 {
                sideCaptureJournals.removeValue(forKey: key)
                closingJournal = entry.journal
                shouldClose = true
            } else {
                sideCaptureJournals[key] = entry
                shouldClose = false
            }
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            await closingJournal?.closeWithoutCommit()
            if effectiveIsNew && shouldClose { await discardNewBundle(at: url) }
            return
        }
        if !succeeded && effectiveIsNew && shouldClose {
            let isEmpty = await Task.detached(priority: .utility) {
                Self.isStandaloneBundleEmpty(url)
            }.value
            if isEmpty {
                await closingJournal?.closeWithoutCommit()
                await discardNewBundle(at: url)
                return
            }
        }
        if (succeeded && mutateInfo != nil) || shouldClose {
            touchBundleFlags(at: url, syncManifest: false) { info in
                if succeeded { mutateInfo?(&info) }
                if shouldClose { info["unfinished"] = false }
            }
        }
        if shouldClose, let closingJournal {
            await closingJournal.commitAndClose(fields: [
                "standalone": effectiveIsNew,
                "aborted": !succeeded,
            ])
        }
        guard shouldClose else { return }
        if effectiveIsNew { confirmProjectRecording(at: url) }
        let hasManifest = FileManager.default.fileExists(atPath: url.appending(path: ManifestEngine.filename).path)
        let pathsToSync: [String]? = relPaths.map { Array(Set($0 + ["info.json", "journal.jsonl"])).sorted() }
        if succeeded {
            await syncManifestAfterMutation(for: url, relPaths: hasManifest ? pathsToSync : nil, forceGenerate: !hasManifest)
        } else if hasManifest || !store.setup.files.computeManifest {
            await syncManifestAfterMutation(for: url, relPaths: pathsToSync ?? ["info.json", "journal.jsonl"], forceGenerate: false)
        }
    }

    private func resolveStandaloneOrAttachedBundle(attachTo: RecordingBundle?, modeName: String, part: String) throws -> (url: URL, isNew: Bool) {
        if let t = attachTo {
            if let ab = activeBundle, Self.sameBundleURL(ab.url, t.url) {
                ab.addPart(part)
                return (t.url, false)
            }
            guard FileManager.default.fileExists(atPath: t.url.path) else {
                cleanupStateForRemovedBundle(id: t.id, url: t.url)
                throw NSError(
                    domain: "WitnessStorage",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "That recording is no longer available."]
                )
            }
            beginSideCaptureJournal(at: t.url, isNew: false, modeName: modeName, part: part)
            return (t.url, false)
        }
        if let ab = activeBundle {
            ab.addPart(part)
            return (ab.url, false)
        }
        if let t = store.appendTarget {
            guard FileManager.default.fileExists(atPath: t.url.path) else {
                cleanupStateForRemovedBundle(id: t.id, url: t.url)
                throw NSError(
                    domain: "WitnessStorage",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "That recording is no longer available."]
                )
            }
            beginSideCaptureJournal(at: t.url, isNew: false, modeName: modeName, part: part)
            return (t.url, false)
        }
        let resolved = storage.resolveActiveRoot(preferredID: store.setup.files.storageTargetID)
        let url = try SafeJSON.createBundleFolder(in: resolved.url)
        let bid = UUID().uuidString
        var info: [String: Any] = [
            "format": "witness", "version": 2, "schema_minor": BundleLibrary.schemaMinor, "app_version": "2.0",
            "device_capabilities": store.gear.deviceCapabilities(),
            "bundle_id": bid, "main": "", "mode": modeName, "wanted": part,
            "parts": [part], "scan": "none", "seconds": 0.0, "dropped": 0,
            "health": HealthGrade.clean.rawValue, "health_issues": [[String: Any]](),
            "phone": LensCalibrationEngine.deviceModel, "system": UIDevice.current.systemVersion,
            "date": SafeJSON.isoString(), "storage_kind": resolved.isExternal ? "external" : "internal",
            "recovered": false, "unfinished": true, "flagged": false, "notes": "",
        ]
        stampProject(in: &info, at: url)
        #if targetEnvironment(simulator)
        info["is_simulated"] = true
        #endif
        SafeJSON.write(info, to: url.appending(path: "info.json"))
        beginSideCaptureJournal(at: url, isNew: true, modeName: modeName, part: part, bundleID: bid)
        return (url, true)
    }

    /// Serializes manifest updates or invalidation per bundle URL, skipping `activeBundle`
    /// (whose manifest is generated once on finalize).
    private func syncManifestAfterMutation(
        for url: URL,
        relPaths: [String]? = nil,
        forceGenerate: Bool = false
    ) async {
        if let ab = activeBundle, Self.sameBundleURL(ab.url, url) { return }
        if !store.setup.files.computeManifest {
            await ManifestEngine.remove(for: url)
            return
        }
        let hasManifest = FileManager.default.fileExists(atPath: url.appending(path: ManifestEngine.filename).path)
        if let relPaths, !forceGenerate, hasManifest {
            await ManifestEngine.withSerializedAccess(for: url) {
                BundleLibrary.refreshManifestEntries(in: url, relPaths: relPaths)
            }
        } else if forceGenerate || hasManifest {
            _ = await ManifestEngine.generate(for: url)
        }
    }

    private func touchBundleFlags(at url: URL, syncManifest: Bool = true, forceGenerate: Bool = false, mutate: (inout [String: Any]) -> Void) {
        let infoURL = url.appending(path: "info.json")
        var info = SafeJSON.readDictionary(from: infoURL) ?? ["format": "witness", "version": 2, "app_version": "2.0"]
        info["schema_minor"] = BundleLibrary.schemaMinor
        if info["device_capabilities"] == nil { info["device_capabilities"] = store.gear.deviceCapabilities() }
        mutate(&info)
        SafeJSON.write(info, to: infoURL)
        guard syncManifest else { return }
        if let ab = activeBundle, Self.sameBundleURL(ab.url, url) { return }
        let compute = store.setup.files.computeManifest
        Task { @MainActor [weak self] in
            if let self {
                await self.syncManifestAfterMutation(for: url, forceGenerate: forceGenerate)
            } else if !compute {
                await ManifestEngine.remove(for: url)
            } else if forceGenerate || FileManager.default.fileExists(atPath: url.appending(path: ManifestEngine.filename).path) {
                _ = await ManifestEngine.generate(for: url)
            }
        }
    }

    private func bundleSunInfo(for b: ActiveBundle) -> SunPositionInfo? {
        if let hdg = b.initialTrueHeadingDeg, let loc = sensors.latestLocation {
            return SunPosition.compute(
                date: b.startedAt,
                latitude: loc.coordinate.latitude,
                longitude: loc.coordinate.longitude,
                altitudeM: loc.altitude,
                trueHeadingDeg: hdg
            )
        }
        return b.initialSun ?? store.sun ?? sensors.latestSun
    }

    private func writeMetadataSidecars(into b: ActiveBundle) {
        if let snapshot = b.scriptSnapshot {
            try? BundleLibrary.writeScriptSnapshot(snapshot, in: b.url)
        }
        let fm = FileManager.default
        let slateDir = b.url.appending(path: "slate")
        let metaDir = b.url.appending(path: "metadata")
        let slateURL = slateDir.appending(path: "slate.json")
        if !b.isAppend || !fm.fileExists(atPath: slateURL.path) {
            try? SafeJSON.writeEncodable(store.slate, to: slateURL)
        }
        if !b.slateEvents.isEmpty {
            writeSlateEventsCSV(b.slateEvents, to: slateDir.appending(path: "events.csv"))
        }
        let acamURL = metaDir.appending(path: "acam.json")
        if (!store.acam.body.isEmpty || !store.acam.lensModel.isEmpty || store.setup.beside),
           (!b.isAppend || !fm.fileExists(atPath: acamURL.path)) {
            try? SafeJSON.writeEncodable(store.acam, to: acamURL)
        }
        let sunURL = metaDir.appending(path: "sun.json")
        if let sun = bundleSunInfo(for: b),
           (!b.isAppend || !fm.fileExists(atPath: sunURL.path)) {
            try? SafeJSON.writeEncodable(sun, to: sunURL)
        }
        let flickerURL = metaDir.appending(path: "flicker.json")
        if (store.flicker.detectedHz != nil || store.flicker.systemFlickerSignal),
           (!b.isAppend || !fm.fileExists(atPath: flickerURL.path)) {
            try? SafeJSON.writeEncodable(store.flicker, to: flickerURL)
        }
    }

    private func writeSlateEventsCSV(_ events: [SlateEvent], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var text = WitnessCSV.slateEvents + "\n"
        for e in events {
            let row = [
                WitnessCSV.fmt(e.tHostScheduled),
                WitnessCSV.fmtOpt(e.tHostFlashPresented),
                WitnessCSV.fmtOpt(e.tHostAudioPeak),
                WitnessCSV.fmt(e.outputLatencyS),
                Formatters.csvSafe(e.kind),
                Formatters.csvSafe(e.timecode),
                Formatters.csvSafe(e.scene),
                Formatters.csvSafe(e.shot),
                "\(e.take)",
            ].joined(separator: ",")
            text += row + "\n"
        }
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    private func writePracticalLightJSON(into b: ActiveBundle) {
        let el = store.setup.elevator
        var dict: [String: Any] = [
            "preset": b.practicalLightPreset,
            "brightness": el.brightness,
            "configured_seconds": el.seconds,
        ]
        if let s = b.practicalLightStartHost { dict["start_t_host"] = s }
        if let e = b.practicalLightEndHost { dict["end_t_host"] = e }
        SafeJSON.write(dict, to: b.url.appending(path: "take/practical_light.json"))
    }

    @discardableResult
    private func writeBundleInfo(_ b: ActiveBundle, unfinished: Bool, openingNote: String? = nil) -> TakeHealth {
        var info = b.existingInfo
        let s = effectiveSetup()
        let model = LensCalibrationEngine.deviceModel
        let stored = Self.storedDrops(in: b.existingInfo)
        let hadPriorDropsByStream = stored.byStream != nil
        let priorLegacyDrops = (b.isAppend && !hadPriorDropsByStream) ? stored.legacyTotal : 0
        let dropsByStream: [String: Int] = {
            var map = stored.byStream ?? [:]
            // Exclude intentional thermal shedding to match `take/info.json` and `HealthEvaluator`.
            for st in b.streamStats { map[st.stream] = max(0, st.droppedFrames - st.thermalShed) }
            return map
        }()
        let totalDrops = SafeNumber.add(priorLegacyDrops, SafeNumber.sum(dropsByStream.values))
        let evaluated = HealthEvaluator.evaluate(HealthEvaluator.Input(
            streamStats: b.streamStats,
            mainStream: b.mainStream,
            audioExpected: b.parts.contains("take") && store.permissions.microphone == .granted,
            audioPeakLinear: b.audioPeakLinear,
            audioClippedSamples: b.audioClippedSamples,
            audioDistinctness: b.audioDistinctness,
            exposureShiftCount: b.exposureShifts.count,
            firstExposureShiftS: b.exposureShifts.first.map { max(0, $0.tHost - (b.takeStartHost ?? b.startedHost)) },
            verdict: b.verdict,
            thermalShedStreams: Array(Set(b.thermalShedStreams)).sorted(),
            recovered: info["recovered"] as? Bool ?? false,
            unfinished: unfinished,
            finalizeFailed: b.finalizeFailed,
            mainWrittenFrames: b.mainWrittenFrames,
            writeErrors: b.writeErrors,
            missingDepthStreams: b.missingDepthStreams
        ))
        let health: TakeHealth
        if b.isAppend {
            let (priorGrade, derivedPriorSummary) = Self.resolvePriorHealth(existingInfo: b.existingInfo, bundleURL: b.url)
            let priorIssues: [HealthIssue] = {
                guard let arr = b.existingInfo["health_issues"] as? [[String: Any]],
                      let data = try? JSONSerialization.data(withJSONObject: arr),
                      let decoded = try? JSONDecoder().decode([HealthIssue].self, from: data) else { return [] }
                return decoded
            }()
            var merged = priorIssues
            var seenIDs = Set(merged.map(\.id))
            for issue in evaluated.issues {
                if seenIDs.insert(issue.id).inserted {
                    merged.append(issue)
                } else if let idx = merged.firstIndex(where: { $0.id == issue.id }) {
                    merged[idx] = issue
                }
            }
            let worst = Self.worseHealthGrade(priorGrade, evaluated.grade)
            let summary: String
            if worst == evaluated.grade && evaluated.grade != .clean {
                summary = evaluated.summary
            } else if worst == priorGrade,
                      let priorSummary = (b.existingInfo["health_summary"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? derivedPriorSummary {
                summary = HealthEvaluator.plainSummary(priorSummary)
            } else if worst == .drops {
                summary = totalDrops > 0
                    ? (totalDrops == 1 ? "1 dropped frame" : "\(totalDrops) dropped frames")
                    : (merged.first?.title ?? "Drops detected")
            } else if !merged.isEmpty {
                summary = merged.count == 1 ? merged[0].title : "\(merged.count) warnings"
            } else {
                summary = evaluated.summary
            }
            health = TakeHealth(grade: worst, summary: summary, issues: merged, manifestVerified: evaluated.manifestVerified)
        } else {
            health = evaluated
        }

        info["format"] = "witness"
        info["version"] = 2
        info["schema_minor"] = BundleLibrary.schemaMinor
        if info["device_capabilities"] == nil {
            b.deviceCapabilities = b.deviceCapabilities ?? store.gear.deviceCapabilities()
            info["device_capabilities"] = b.deviceCapabilities
        }
        info["app_version"] = "2.0"
        info["bundle_id"] = b.bundleID
        info["main"] = b.mainKind
        info["mode"] = b.modeName
        info["wanted"] = b.wanted
        info["parts"] = b.parts
        info["scan"] = b.parts.contains("scan") ? (b.scanPosition == "none" ? "before" : b.scanPosition) : "none"
        if b.parts.contains("scan") && b.parts.contains("take") {
            info["scan_shares_space"] = !b.isAppend && (b.didCompleteSharedSpaceTake || (b.scanSharesSpace && !b.arSessionResetSinceScan))
        }
        info["seconds"] = b.totalSeconds
        if b.takeSeconds > 0 { info["take_seconds"] = b.takeSeconds }
        info["dropped"] = totalDrops
        info["drops_by_stream"] = dropsByStream
        info["phone"] = info["phone"] ?? model
        info["system"] = info["system"] ?? UIDevice.current.systemVersion
        info["heat"] = ProcessInfo.processInfo.thermalState.rawValue
        info["date"] = info["date"] ?? SafeJSON.isoString(b.startedAt)
        if !b.isAppend || info["clock_offset_to_unix"] == nil {
            info["clock_offset_to_unix"] = Date.now.timeIntervalSince1970 - ClockSync.hostTimeNow()
        }
        if !b.isAppend || info["main_camera"] == nil {
            info["main_camera"] = b.mainKind == "phone front" ? "\(model) front camera"
                : b.mainKind == "phone back" ? "\(model) back camera"
                : (s.files.camera.isEmpty ? store.acam.body : s.files.camera)
        }
        if !b.isAppend || info["main_lens"] == nil {
            info["main_lens"] = b.mainKind == "other camera" ? (s.files.lens.isEmpty ? store.acam.lensModel : s.files.lens) : ""
        }
        // Snapshot at take start. A scan or sound append keeps the original take's look.
        if b.takeStartHost != nil {
            b.monitorLook = b.monitorLook ?? s.screen.monitorLook(lutTitle: store.frameHub.currentLUT().0?.title)
            info["monitor_look"] = b.monitorLook
        } else {
            b.monitorLook = nil
        }
        if b.parts.contains("take") {
            if b.mainKind == "phone front" { info["main_video"] = "take/face.mov" }
            else if b.mainKind == "phone back" { info["main_video"] = "take/back.mov" }
        }
        if !b.isAppend || info["setup"] == nil, let sd = s.dictionary {
            info["setup"] = sd
        }
        if let fb = openingNote ?? b.fallbackNote { info["lighter_than_chosen"] = fb }
        if let v = b.verdict { info["verdict"] = JudgeEngine.dictionary(from: v) }
        if let ended = b.endedBy { info["ended_by"] = ended }
        if (!b.isAppend || info["place"] == nil), let loc = sensors.latestLocation {
            info["place"] = ["latitude": loc.coordinate.latitude, "longitude": loc.coordinate.longitude, "altitude": loc.altitude, "accuracy": loc.horizontalAccuracy]
        }
        if (!b.isAppend || info["compass"] == nil), let hdg = sensors.latestHeading {
            info["compass"] = ["true": hdg.trueHeading, "magnetic": hdg.magneticHeading, "accuracy": hdg.headingAccuracy]
        }
        if (!b.isAppend || info["sun"] == nil), let sun = bundleSunInfo(for: b) {
            info["sun"] = ["azimuth_deg": sun.azimuthDeg, "elevation_deg": sun.elevationDeg, "phase": sun.phase]
        }
        if !b.isAppend || info["slate"] == nil {
            info["slate"] = [
                "short_code": store.slate.shortCode,
                "scene": store.slate.scene,
                "shot": store.slate.shot,
                "take": store.slate.take,
                "roll": store.slate.roll,
            ]
        }
        info["storage_kind"] = b.isExternal ? "external" : "internal"
        info["health"] = health.grade.rawValue
        info["health_summary"] = health.summary
        info["health_issues"] = health.issues.compactMap(SafeJSON.dictionary(from:))
        info["recovered"] = info["recovered"] as? Bool ?? false
        info["unfinished"] = unfinished
        info["has_hdri"] = b.hasHDRI
        info["has_ir"] = b.hasIR
        info["has_clean_plate"] = b.hasCleanPlate
        info["has_survey"] = b.hasSurvey
        info["has_object_scan"] = b.hasObjectScan
        info["has_room_plan"] = b.hasRoomPlan
        info["has_face_scan"] = b.hasFaceScan
        info["flagged"] = info["flagged"] as? Bool ?? false
        info["notes"] = info["notes"] as? String ?? store.slate.notes
        if let snapshot = b.scriptSnapshot {
            BundleLibrary.applyScriptLink(to: &info, snapshot: snapshot)
        }
        #if targetEnvironment(simulator)
        info["is_simulated"] = true
        #endif

        SafeJSON.write(info, to: b.url.appending(path: "info.json"))
        return health
    }

    /// Drop counts already stored in a take. An implausible number counts as missing, so adding to them cannot trap.
    static func storedDrops(in info: [String: Any]) -> (byStream: [String: Int]?, legacyTotal: Int) {
        let raw = info["drops_by_stream"] as? [String: Int]
        let plausible = raw?.filter { SafeNumber.countRange.contains($0.value) }
        // Like the Library reader: a map with no plausible count says nothing, so the stored total is used instead.
        let byStream = (plausible?.isEmpty == false || raw?.isEmpty == true) ? plausible : nil
        let legacy = SafeNumber.int((info["dropped"] as? NSNumber)?.intValue ?? 0, in: SafeNumber.countRange) ?? 0
        return (byStream, legacy)
    }

    /// Mirrors `BundleLibrary.resolveHealthSummary` for legacy v1 bundles lacking `info["health"]`.
    private static func resolvePriorHealth(existingInfo: [String: Any], bundleURL: URL) -> (HealthGrade, String?) {
        if let raw = existingInfo["health"] as? String, let grade = HealthGrade(rawValue: raw) {
            return (grade, nil)
        }
        let priorDrops: Int = {
            let stored = storedDrops(in: existingInfo)
            if let map = stored.byStream { return SafeNumber.sum(map.values) }
            return stored.legacyTotal
        }()
        if priorDrops > 0 {
            return (.drops, priorDrops == 1 ? "1 dropped frame" : "\(priorDrops) dropped frames")
        }
        if (existingInfo["unfinished"] as? Bool) == true {
            return (.warn, "Unfinished recording")
        }
        if (existingInfo["recovered"] as? Bool) == true {
            return (.warn, "Recovered after an interruption")
        }
        if let takeInfo = SafeJSON.readDictionary(from: bundleURL.appending(path: "take/info.json")) {
            if let peak = (takeInfo["sound_peak"] as? NSNumber)?.doubleValue, peak < 0.002 {
                return (.warn, "No sound recorded")
            }
            if (takeInfo["microphones"] as? String) == "same" {
                return (.warn, "Front and back mics recorded the same sound")
            }
        }
        return (.clean, nil)
    }

    private func finalizeActiveBundle(showBanner: Bool, finishedTake: Bool = false) async {
        guard let b = activeBundle else {
            if !isFinalizingBundle && activePartKind == nil {
                store.phase = .idle
            }
            return
        }
        let bgToken = beginBackgroundGuard(reason: "finalize-bundle")
        let bundleKey = Self.normalizedPath(b.url)
        isFinalizingBundle = true
        finalizingBundlePaths.insert(bundleKey)
        store.phase = .saving(label: "Saving")
        endCaptureToken()
        activeBundle = nil
        store.activeBundleName = nil
        store.appendTarget = nil
        defer {
            finalizingBundlePaths.remove(bundleKey)
            isFinalizingBundle = false
            applyPendingModalPauseIfNeeded()
            reconcileIfStranded()
            endBackgroundGuard(bgToken)
        }

        b.journal?.record(.finalizeStart)
        await b.eventsWriter?.close()
        await b.rideWriter?.close()
        _ = clockSync.endSession()
        if !b.isAppend, b.parts.isEmpty,
           await Task.detached(priority: .utility, operation: { [url = b.url] in Self.isStandaloneBundleEmpty(url) }).value {
            await b.journal?.closeWithoutCommit()
            await discardNewBundle(at: b.url)
            store.phase = .idle
            return
        }
        if !b.isAppend { confirmProjectRecording(at: b.url) }
        let clockSyncURL = b.url.appending(path: "clock_sync.json")
        if !b.isAppend || !FileManager.default.fileExists(atPath: clockSyncURL.path) {
            clockSync.writeReport(to: b.url)
        }
        writeMetadataSidecars(into: b)
        let health = writeBundleInfo(b, unfinished: false)
        await b.journal?.commitAndClose(fields: ["health": health.grade.rawValue, "seconds": b.totalSeconds])

        let shouldGenerateManifest = store.setup.files.computeManifest
        let manifestBundleURL = b.url
        if !shouldGenerateManifest {
            await ManifestEngine.remove(for: manifestBundleURL)
        } else {
            // Hash asynchronously with a background guard so large 4K/ProRes takes return to `.idle`
            // promptly; ManifestEngine.UpdateQueue serializes with any subsequent verify/copy/edit.
            let mfToken = beginBackgroundGuard(reason: "manifest-hash")
            Task(priority: .utility) { [weak self] in
                _ = await ManifestEngine.generate(for: manifestBundleURL)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.endBackgroundGuard(mfToken)
                }
            }
        }

        await refreshLibrary()
        let saved = await BundleLibrary.readBundle(at: b.url, isExternal: b.isExternal)
        store.telemetry.liveDropsTotal = 0
        store.telemetry.liveMainDrops = 0
        store.telemetry.liveDropsByStream = [:]
        if activeBundle == nil && activePartKind == nil {
            store.phase = .idle
        }

        if finishedTake {
            completedTakeCount += 1
            UserDefaults.standard.set(completedTakeCount, forKey: Self.completedTakesKey)
            store.slate.take += 1
            persistSlateMetadata(store.slate)
            // Deferred optional permissions (never mid-take or while backgrounded!).
            #if !targetEnvironment(simulator)
            if !isBackgrounded && !AppForegroundGate.isBackgrounded {
                if b.wasDaylight && store.permissions.location == .undetermined {
                    sensors.requestLocationPermission()
                } else if completedTakeCount >= 2 && store.permissions.motion == .undetermined {
                    sensors.requestMotionPermission()
                }
            }
            #endif
        }

        if let saved {
            if showBanner {
                store.postTakeBanner = PostTakeBanner(
                    recording: saved,
                    health: health,
                    verdict: b.verdict,
                    offerScanAfter: b.scriptSnapshot == nil && finishedTake && !saved.hasMesh && (b.verdict?.inside ?? true)
                        && store.gear.supports(.lidar) && !BundleLibrary.CaptureOutput.mesh.wouldOverwrite(in: saved.url),
                    expiresAt: Date().addingTimeInterval(saved.scriptID != nil ? 10 : 8),
                    scriptID: saved.scriptID ?? b.scriptSnapshot?.scriptID,
                    scriptTitle: saved.scriptTitle ?? b.scriptSnapshot?.scriptTitle,
                    scriptTakeNumber: saved.scriptTakeNumber ?? b.scriptSnapshot?.takeNumber
                )
            }
            if finishedTake && store.setup.files.photos && saved.hasVideo {
                enqueueAutoSave(saved)
            }
        }
        pumpAutoSaveQueue()
    }

    private func recordMatchedExposure(from r: CameraReading, takeName: String) {
        lastMatchedExposure = HDRIEngine.MatchedExposure(
            lens: store.activeCamera.lens,
            exposureS: r.exposureSeconds,
            iso: r.iso,
            wbGains: r.wbGains,
            lensPosition: r.lensPosition,
            aperture: r.aperture,
            takeName: takeName
        )
        hdriEngine.setMatchedExposure(lastMatchedExposure)
    }

    private func currentBackRotation() -> (Int, String) {
        #if !targetEnvironment(simulator)
        if let g = sensors.gravity, let rot = TurnMath.backRotation(gravity: g) {
            return (rot, "gravity")
        }
        #endif
        return (TurnMath.backRotation(interfaceOrientation: store.interfaceOrientation), "screen")
    }

    // MARK: - Object Capture, RoomPlan & Face

    #if !targetEnvironment(simulator)
    /// Starts `ObjectCaptureSession` into a temporary staging directory on entering `.objectCapture`
    /// so `ObjectCaptureView` renders a live preview in `.ready` without creating an orphan bundle
    /// or triggering detection before the user taps Detect Object.
    private func startObjectCaptureStagingPreview() {
        guard ObjectCaptureEngine.isSupported else {
            store.objectCaptureSession = nil
            store.objectCapture = ObjectCaptureSnapshot(stage: .unsupported)
            return
        }
        if let existing = objectCapture.session, activeObjectStagingDir != nil || activeObjectBundleURL != nil {
            store.objectCaptureSession = existing
            return
        }
        if let stale = activeObjectStagingDir {
            activeObjectStagingDir = nil
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stale) }
        }
        let stageDir = FileManager.default.temporaryDirectory.appending(
            path: "witness-object-stage-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        activeObjectStagingDir = stageDir
        objectCapture.start(objectDir: stageDir)
        store.objectCaptureSession = objectCapture.session
    }
    #endif

    func objectCaptureStartDetecting() {
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil,
              !isFinalizingBundle, !isFinishingDoItAll,
              !isStartingObjectCapture, !store.phase.isBusy, activePartKind == nil, !isAudioToolActive else { return }
        guard store.objectCapture.stage != .reconstructing, store.objectCapture.stage != .unsupported else { return }
        #if targetEnvironment(simulator)
        guard preflightCanRecord(estimatedMBpsOverride: 4.0) else { return }
        do {
            if activeObjectBundleURL == nil {
                let (u, isNew) = try resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "Object Scan", part: "scan")
                activeObjectBundleURL = u
                activeObjectBundleIsNew = isNew
                simulator.objectPrepare(objectDir: u.appending(path: "scan/object"))
            }
            simulator.objectStartDetecting()
        } catch {
            store.showToast(error.localizedDescription)
        }
        #else
        guard ObjectCaptureEngine.isSupported else {
            store.objectCapture.stage = .unsupported
            store.showToast("Object Capture is not supported on this iPhone")
            return
        }
        guard preflightCanRecord(estimatedMBpsOverride: 4.0) else { return }
        // Preview staging and ObjectCaptureEngine's checkpoint directory both live on internal
        // temporary storage, even when recordings are saved to an external drive.
        let internalCap = StorageManager.capacity(of: storage.internalRoot)
        let internalNeeded = Self.storageFloorBytes + Int64(Self.storageFloorSeconds) * 4_000_000
        if internalCap.total > 0 && internalCap.free < internalNeeded {
            store.showToast("Not enough free iPhone storage for object scan")
            return
        }
        isStartingObjectCapture = true
        objectCaptureStartGeneration &+= 1
        let gen = objectCaptureStartGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.objectCaptureStartGeneration == gen {
                    self.isStartingObjectCapture = false
                }
                self.applyPendingModalPauseIfNeeded()
            }
            guard self.objectCaptureStartGeneration == gen,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil else { return }
            let settled = await self.ensureSessionOwner(.objectCapture, forceRestart: false)
            guard self.objectCaptureStartGeneration == gen,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                  settled == .objectCapture, self.inFlightSessionTarget == .objectCapture,
                  self.store.mode == .scan, self.store.scanSubmode == .object, !self.store.survey.active else { return }
            if self.objectCapture.session == nil {
                do { try await ARKitHandoffGate.waitIfNeeded() } catch { return }
                guard self.objectCaptureStartGeneration == gen, !Task.isCancelled,
                      !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                      self.inFlightSessionTarget == .objectCapture,
                      self.store.mode == .scan, self.store.scanSubmode == .object, !self.store.survey.active else { return }
            } else if self.store.objectCaptureSession == nil {
                self.store.objectCaptureSession = self.objectCapture.session
            }
            do {
                if self.activeObjectBundleURL == nil {
                    let (u, isNew) = try self.resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "Object Scan", part: "scan")
                    self.activeObjectBundleURL = u
                    self.activeObjectBundleIsNew = isNew
                }
                if self.objectCapture.session == nil, let u = self.activeObjectBundleURL {
                    if let stale = self.activeObjectStagingDir {
                        self.activeObjectStagingDir = nil
                        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stale) }
                    }
                    self.objectCapture.start(objectDir: u.appending(path: "scan/object"))
                    self.store.objectCaptureSession = self.objectCapture.session
                }
                self.objectCapture.startDetecting()
            } catch {
                self.store.showToast(error.localizedDescription)
            }
        }
        #endif
    }

    func objectCaptureResetDetection() {
        #if targetEnvironment(simulator)
        simulator.objectResetDetection()
        #else
        objectCapture.resetDetection()
        #endif
    }

    func objectCaptureStartCapturing() {
        #if targetEnvironment(simulator)
        simulator.objectStartCapturing()
        #else
        objectCapture.startCapturing()
        #endif
    }

    func objectCaptureRequestShot() {
        #if targetEnvironment(simulator)
        simulator.objectRequestShot()
        #else
        objectCapture.requestShot()
        #endif
    }

    func objectCaptureBeginNewPass(flipped: Bool) {
        #if targetEnvironment(simulator)
        simulator.objectBeginNewPass(flipped: flipped)
        #else
        objectCapture.beginNewPass(flipped: flipped)
        #endif
    }

    func objectCaptureSetAuto(_ enabled: Bool) {
        #if targetEnvironment(simulator)
        simulator.objectSetAuto(enabled)
        #else
        objectCapture.setAutoCapture(enabled)
        #endif
    }

    func objectCaptureFinish(reconstructOnDevice: Bool) {
        #if targetEnvironment(simulator)
        simulator.objectFinish(reconstructOnDevice: reconstructOnDevice)
        #else
        objectCapture.finish(reconstructOnDevice: reconstructOnDevice)
        #endif
    }

    func objectCaptureCancel() {
        defer { applyPendingModalPauseIfNeeded() }
        objectCaptureStartGeneration &+= 1
        isStartingObjectCapture = false
        let bURL = activeObjectBundleURL
        let bNew = activeObjectBundleIsNew
        let stageDir = activeObjectStagingDir
        activeObjectBundleURL = nil
        activeObjectBundleIsNew = false
        activeObjectStagingDir = nil
        #if targetEnvironment(simulator)
        simulator.objectCancel()
        #else
        store.objectCaptureSession = nil
        objectCapture.cancel()
        if let stageDir {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stageDir) }
        }
        if store.sessionOwner == .objectCapture && !isBackgrounded && !isModalPaused
            && store.mode == .scan && store.scanSubmode == .object {
            let gen = objectCaptureStartGeneration
            Task { @MainActor [weak self] in
                do {
                    try await ARKitHandoffGate.waitIfNeeded(settleSeconds: ARKitHandoffGate.midStartupSettleSeconds)
                } catch { return }
                guard let self, self.objectCaptureStartGeneration == gen,
                      !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                      self.inFlightSessionTarget == .objectCapture,
                      self.store.mode == .scan, self.store.scanSubmode == .object, !self.store.survey.active,
                      self.objectCapture.session == nil, !self.isStartingObjectCapture else { return }
                self.startObjectCaptureStagingPreview()
            }
        }
        #endif
        if let bURL {
            Task { @MainActor [weak self] in
                await self?.finishSideCapture(at: bURL, succeeded: false, isNew: bNew)
            }
        }
    }

    func roomPlanStart() {
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil,
              !isFinalizingBundle, !isFinishingDoItAll,
              !isStartingRoomPlan, !store.phase.isBusy, activePartKind == nil, !isAudioToolActive else { return }
        switch store.roomPlan.stage {
        case .scanning, .processing, .unsupported:
            return
        case .idle, .completed, .failed:
            break
        }
        #if targetEnvironment(simulator)
        guard preflightCanRecord(estimatedMBpsOverride: 2.0) else { return }
        do {
            let (u, isNew) = try resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "RoomPlan", part: "scan")
            activeRoomPlanBundleURL = u
            activeRoomPlanBundleIsNew = isNew
            simulator.roomPlanStart(roomPlanDir: u.appending(path: "scan/roomplan"))
        } catch {
            store.showToast(error.localizedDescription)
        }
        #else
        guard RoomPlanEngine.isSupported else {
            store.roomPlan.stage = .unsupported
            store.showToast("RoomPlan is not supported on this iPhone")
            return
        }
        guard preflightCanRecord(estimatedMBpsOverride: 2.0) else { return }
        isStartingRoomPlan = true
        roomPlanStartGeneration &+= 1
        let gen = roomPlanStartGeneration
        roomPlanStartTask?.cancel()
        roomPlanStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.roomPlanStartGeneration == gen {
                    self.isStartingRoomPlan = false
                    self.roomPlanStartTask = nil
                }
                self.applyPendingModalPauseIfNeeded()
            }
            guard !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil else { return }
            let settled = await self.ensureSessionOwner(.roomPlan, forceRestart: false)
            guard self.roomPlanStartGeneration == gen,
                  !Task.isCancelled,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                  settled == .roomPlan, self.inFlightSessionTarget == .roomPlan,
                  self.store.mode == .scan, self.store.scanSubmode == .room,
                  self.store.roomPlan.stage != .scanning,
                  self.store.roomPlan.stage != .processing else { return }
            self.store.roomCaptureView = nil
            self.roomPlan.releaseCaptureView()
            do {
                try await ARKitHandoffGate.waitIfNeeded()
                // Give SwiftUI time to draw the starting state before the first RoomCaptureView blocks main.
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
            guard self.roomPlanStartGeneration == gen,
                  !Task.isCancelled,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                  self.inFlightSessionTarget == .roomPlan,
                  self.store.mode == .scan, self.store.scanSubmode == .room,
                  self.store.roomPlan.stage != .scanning,
                  self.store.roomPlan.stage != .processing else { return }
            do {
                let (u, isNew) = try self.resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "RoomPlan", part: "scan")
                self.activeRoomPlanBundleURL = u
                self.activeRoomPlanBundleIsNew = isNew
                let view = self.roomPlan.prepare(roomPlanDir: u.appending(path: "scan/roomplan"))
                self.store.roomCaptureView = self.roomPlan.view
                guard let view else { return }

                // RoomPlan draws no camera picture if its session starts before the view is on screen.
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(1)
                while !Task.isCancelled, view.window == nil || view.bounds.isEmpty {
                    let now = clock.now
                    guard now < deadline else { break }
                    try? await clock.sleep(until: min(deadline, now + .milliseconds(16)))
                }
                guard self.roomPlanStartGeneration == gen,
                      !Task.isCancelled,
                      !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                      self.inFlightSessionTarget == .roomPlan,
                      self.store.mode == .scan, self.store.scanSubmode == .room,
                      self.store.roomPlan.stage != .scanning, self.store.roomPlan.stage != .processing,
                      self.roomPlan.view === view else {
                    // Whoever took over normally cleans up; an unchanged folder URL means nobody did.
                    if self.activeRoomPlanBundleURL == u { self.roomPlanCancel() }
                    return
                }
                if view.window == nil || view.bounds.isEmpty {
                    AppLogger.warn("roomplan", "Timed out waiting 1 s for RoomCaptureView to attach and lay out; starting capture")
                }
                self.roomPlan.run()
            } catch {
                self.store.showToast(error.localizedDescription)
            }
        }
        #endif
    }

    func roomPlanFinish() {
        #if targetEnvironment(simulator)
        simulator.roomPlanFinish()
        #else
        roomPlan.finish()
        #endif
    }

    func roomPlanCancel() {
        defer { applyPendingModalPauseIfNeeded() }
        roomPlanStartGeneration &+= 1
        roomPlanStartTask?.cancel()
        roomPlanStartTask = nil
        isStartingRoomPlan = false
        let bURL = activeRoomPlanBundleURL
        let bNew = activeRoomPlanBundleIsNew
        activeRoomPlanBundleURL = nil
        activeRoomPlanBundleIsNew = false
        #if targetEnvironment(simulator)
        simulator.roomPlanCancel()
        #else
        store.roomCaptureView = nil
        roomPlan.cancel()
        #endif
        if let bURL {
            Task { @MainActor [weak self] in
                await self?.finishSideCapture(at: bURL, succeeded: false, isNew: bNew)
            }
        }
    }

    func captureNeutralFace() {
        #if targetEnvironment(simulator)
        simulator.captureNeutralFace()
        store.showToast("Neutral face captured")
        #else
        guard FaceScanEngine.isSupported else {
            store.showToast("TrueDepth face tracking is not supported on this iPhone")
            return
        }
        let ok = faceScan.captureNeutralFace()
        store.showToast(ok ? "Neutral face captured" : "No face tracked")
        #endif
    }

    // MARK: - HDRI / Clean Plate / Chart

    private func ensureHDRIBundle() throws -> (url: URL, isNew: Bool) {
        if let ab = activeBundle {
            ab.addPart("hdri")
            return (ab.url, false)
        }
        if let existing = activeHDRIBundleURL {
            if FileManager.default.fileExists(atPath: existing.path) {
                ensureSideCaptureJournalOpen(at: existing, isNew: false, modeName: "HDRI", part: "hdri")
                return (existing, activeHDRIBundleIsNew)
            }
            activeHDRIBundleURL = nil
            activeHDRIBundleIsNew = false
        }
        let (u, isNew) = try resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "HDRI", part: "hdri")
        activeHDRIBundleURL = u
        activeHDRIBundleIsNew = isNew
        return (u, isNew)
    }

    private func resetHDRIPhaseIfOwned() {
        switch store.phase {
        case .capturingPhoto, .processing:
            store.phase = .idle
        default:
            break
        }
    }

    private func canBeginHDRIOperation() -> Bool {
        !isHDRICaptureInFlight
            && store.phase == .idle
            && !isBackgrounded
            && !isModalPaused
            && !isFinalizingBundle
            && !isFinishingDoItAll
            && activePartKind == nil
            && !isAudioToolActive
    }

    private func cleanupEmptyHDRIBundleIfNeeded(_ url: URL, isNew: Bool) async {
        guard isNew, activeBundle.map({ !Self.sameBundleURL($0.url, url) }) ?? true else { return }
        let isEmpty = await Task.detached(priority: .utility) { Self.isStandaloneBundleEmpty(url) }.value
        guard isEmpty else { return }
        if activeHDRIBundleURL.map({ Self.sameBundleURL($0, url) }) == true {
            activeHDRIBundleURL = nil
            activeHDRIBundleIsNew = false
        }
        await finishSideCapture(at: url, succeeded: false, isNew: true)
    }

    func captureHDRISector() {
        guard canBeginHDRIOperation() else { return }
        guard preflightCanRecord(estimatedMBpsOverride: 4.0) else { return }
        preservedHDRIPreview = nil
        #if targetEnvironment(simulator)
        simulator.captureHDRISector()
        #else
        isHDRICaptureInFlight = true
        store.phase = .capturingPhoto(progress: 0.2, label: "Capturing bracket")
        hdriCaptureTaskID &+= 1
        let taskID = hdriCaptureTaskID
        hdriCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.hdriCaptureTaskID == taskID {
                    self.isHDRICaptureInFlight = false
                    self.hdriCaptureTask = nil
                    self.applyPendingModalPauseIfNeeded()
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.ensureHDRIBundle()
                opened = target
                try Task.checkCancellation()
                _ = try await self.hdriEngine.captureSector(into: target.url.appending(path: "hdri"))
                self.resetHDRIPhaseIfOwned()
            } catch {
                if let opened {
                    await self.cleanupEmptyHDRIBundleIfNeeded(opened.url, isNew: opened.isNew)
                }
                self.resetHDRIPhaseIfOwned()
                if !(error is CancellationError) && !self.isBackgrounded {
                    self.store.showToast("Bracket failed: \(error.localizedDescription)")
                }
            }
        }
        #endif
    }

    func captureAREnvironmentProbe() {
        guard canBeginHDRIOperation() else { return }
        guard preflightCanRecord(estimatedMBpsOverride: 2.0) else { return }
        isHDRICaptureInFlight = true
        store.phase = .processing(progress: 0.3, label: "Capturing AR probe")
        let diaGen = doItAllGeneration
        hdriCaptureTaskID &+= 1
        let taskID = hdriCaptureTaskID
        hdriCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var shouldAdvance = false
            defer {
                if self.hdriCaptureTaskID == taskID {
                    self.isHDRICaptureInFlight = false
                    self.hdriCaptureTask = nil
                }
                if shouldAdvance && self.doItAllGeneration == diaGen && !self.isBackgrounded
                    && self.store.doItAll.active && self.store.doItAll.current == .hdri {
                    self.advanceDoItAll(skip: false)
                }
                if self.hdriCaptureTaskID == taskID {
                    self.applyPendingModalPauseIfNeeded()
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.ensureHDRIBundle()
                opened = target
                let bURL = target.url
                let hdriDir = bURL.appending(path: "hdri")
                let gotHDRI: Bool
                #if targetEnvironment(simulator)
                let preview = await self.simulator.captureARProbe(into: hdriDir)
                gotHDRI = preview != nil
                #else
                let probeOwner = SessionOwner.arWorld(purpose: "hdri")
                let wasProbeCapableAR = self.store.sessionOwner == .arWorld(purpose: "scan")
                    && self.effectiveSetup().scan.envProbe
                if !wasProbeCapableAR {
                    let arScan = self.arScan
                    let latestSeqBox = self.latestRequestSeq
                    let settled = await self.awaitSessionTransition(to: probeOwner, forceRestart: true) { [weak self] seq in
                        let isSuperseded: @Sendable () -> Bool = { latestSeqBox.withLock { $0 } != seq }
                        guard let snap: (Setup, UIInterfaceOrientation) = await MainActor.run(body: { [weak self] in
                            guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded, !self.isModalPaused else { return nil }
                            var eff = self.effectiveSetup()
                            eff.scan.envProbe = true
                            eff.scan.mesh = false
                            eff.scan.classification = false
                            eff.scan.face = false
                            return (eff, self.store.interfaceOrientation)
                        }) else {
                            throw SessionSupersededError()
                        }
                        try await ARKitHandoffGate.waitIfNeeded()
                        let canOpen = await MainActor.run { [weak self] () -> Bool in
                            guard let self else { return false }
                            return self.sessionRequestSeq == seq && !self.isBackgrounded && !self.isModalPaused
                        }
                        guard canOpen, !Task.isCancelled else { throw SessionSupersededError() }
                        _ = try await arScan.open(
                            purpose: .scan,
                            setup: snap.0,
                            keepSpace: false,
                            orientation: snap.1,
                            attachPreviewView: false,
                            isCancelled: isSuperseded
                        )
                        let teardown: @Sendable () async -> Void = { [weak self] in
                            await MainActor.run { [weak self] in
                                self?.store.arPreviewView = nil
                                self?.lastARSessionActive = false
                                self?.lastAppliedThermalShedLevel = 0
                            }
                            await arScan.close()
                            await MainActor.run { [weak self] in self?.clearAudioMeters() }
                        }
                        let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                            guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded,
                                  !self.isModalPaused, !Task.isCancelled else { return false }
                            let latestOri = self.store.interfaceOrientation
                            if latestOri != .unknown && latestOri != snap.1 {
                                arScan.setInterfaceOrientation(latestOri)
                            }
                            self.lastARSessionActive = true
                            self.arSessionStartTrueHeadingDeg = self.currentValidTrueHeadingDeg()
                            self.lastAppliedThermalShedLevel = 0
                            return true
                        }
                        guard stillCurrent, !Task.isCancelled else {
                            await teardown()
                            throw SessionSupersededError()
                        }
                        return teardown
                    }
                    guard settled == probeOwner, !Task.isCancelled, !self.isBackgrounded, !self.isModalPaused else {
                        await self.cleanupEmptyHDRIBundleIfNeeded(bURL, isNew: target.isNew)
                        self.resetHDRIPhaseIfOwned()
                        if self.isBackgrounded || self.isModalPaused {
                            if settled == probeOwner { await self.stopSessionIfOwned(by: probeOwner) }
                        } else {
                            if !Task.isCancelled {
                                self.store.showToast("Could not start AR environment probe")
                            }
                            self.reconcileSession(forceRestart: true)
                        }
                        return
                    }
                }
                // captureEnvironmentProbe polls and seeds `witness_probe` as soon as the first ARFrame arrives.
                let res = await self.arScan.captureEnvironmentProbe(into: hdriDir)
                gotHDRI = res.exr != nil || res.hdr != nil
                if gotHDRI {
                    self.preservedARProbe = (hasProbe: true, preview: res.preview ?? self.store.hdriProgress.lastPreviewImage)
                    self.store.hdriProgress.hasARProbe = true
                    if let img = res.preview { self.store.hdriProgress.lastPreviewImage = img }
                }
                if !wasProbeCapableAR {
                    if self.isBackgrounded || self.isModalPaused {
                        await self.stopSessionIfOwned(by: probeOwner)
                    } else {
                        self.reconcileSession(forceRestart: true)
                    }
                }
                #endif
                if gotHDRI {
                    if let ab = self.activeBundle, Self.sameBundleURL(ab.url, bURL) {
                        ab.hasHDRI = true
                        self.touchBundleFlags(at: bURL, syncManifest: false) { $0["has_hdri"] = true }
                    } else {
                        await self.finishSideCapture(at: bURL, succeeded: true, isNew: target.isNew) {
                            $0["has_hdri"] = true
                        }
                        self.activeHDRIBundleIsNew = false
                    }
                } else {
                    await self.cleanupEmptyHDRIBundleIfNeeded(bURL, isNew: target.isNew)
                    if !self.isBackgrounded && !Task.isCancelled {
                        self.store.showToast("Pan around briefly and try again")
                    }
                }
                self.resetHDRIPhaseIfOwned()
                if gotHDRI { await self.refreshLibrary() }
                shouldAdvance = gotHDRI && !Task.isCancelled
            } catch {
                if let opened {
                    await self.cleanupEmptyHDRIBundleIfNeeded(opened.url, isNew: opened.isNew)
                }
                self.resetHDRIPhaseIfOwned()
                if !(error is CancellationError) && !self.isBackgrounded {
                    self.store.showToast(error.localizedDescription)
                }
            }
        }
    }

    func finishHDRIStitch() {
        guard canBeginHDRIOperation(), !store.hdriProgress.isStitching else { return }
        guard preflightCanRecord(estimatedMBpsOverride: 2.0) else { return }
        isHDRICaptureInFlight = true
        store.phase = .processing(progress: 0.2, label: "Stitching HDRI")
        let diaGen = doItAllGeneration
        hdriCaptureTaskID &+= 1
        let taskID = hdriCaptureTaskID
        hdriCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var shouldAdvance = false
            defer {
                if self.hdriCaptureTaskID == taskID {
                    self.isHDRICaptureInFlight = false
                    self.hdriCaptureTask = nil
                }
                if shouldAdvance && self.doItAllGeneration == diaGen && !self.isBackgrounded
                    && self.store.doItAll.active && self.store.doItAll.current == .hdri {
                    self.advanceDoItAll(skip: false)
                }
                if self.hdriCaptureTaskID == taskID {
                    self.applyPendingModalPauseIfNeeded()
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.ensureHDRIBundle()
                opened = target
                let bURL = target.url
                let hdriDir = bURL.appending(path: "hdri")
                try Task.checkCancellation()
                #if targetEnvironment(simulator)
                _ = await self.simulator.finishHDRIStitch(into: hdriDir, writeEXR: self.store.setup.hdri.writeEXR, writeHDR: self.store.setup.hdri.writeHDR)
                #else
                _ = try await self.hdriEngine.finishStitch(into: hdriDir)
                #endif
                let fm = FileManager.default
                let wroteHDRI = fm.fileExists(atPath: hdriDir.appending(path: "env.exr").path)
                    || fm.fileExists(atPath: hdriDir.appending(path: "env.hdr").path)
                let isStandalone = self.activeBundle.map { !Self.sameBundleURL($0.url, bURL) } ?? true
                if !isStandalone {
                    if wroteHDRI {
                        self.activeBundle?.hasHDRI = true
                        self.touchBundleFlags(at: bURL, syncManifest: false) { $0["has_hdri"] = true }
                    }
                } else {
                    await self.finishSideCapture(at: bURL, succeeded: wroteHDRI, isNew: target.isNew) { info in
                        if wroteHDRI { info["has_hdri"] = true }
                    }
                    self.activeHDRIBundleURL = nil
                    self.activeHDRIBundleIsNew = false
                    // Reset captured sectors/bracket records so the next HDRI bundle cannot inherit
                    // dangling bracket filenames from this finalized bundle, while keeping the preview.
                    let preview = self.store.hdriProgress.lastPreviewImage
                    self.preservedARProbe = nil
                    self.preservedHDRIPreview = preview
                    #if targetEnvironment(simulator)
                    self.simulator.resetHDRI()
                    #else
                    self.hdriEngine.resetSession()
                    #endif
                    if let preview {
                        self.store.hdriProgress.lastPreviewImage = preview
                    }
                }
                self.resetHDRIPhaseIfOwned()
                await self.refreshLibrary()
                shouldAdvance = wroteHDRI && !Task.isCancelled
            } catch {
                if let opened {
                    await self.cleanupEmptyHDRIBundleIfNeeded(opened.url, isNew: opened.isNew)
                }
                self.resetHDRIPhaseIfOwned()
                if !(error is CancellationError) && !self.isBackgrounded {
                    self.store.showToast("HDRI stitch failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func resetHDRISession() {
        let prevURL = activeHDRIBundleURL
        let prevIsNew = activeHDRIBundleIsNew
        activeHDRIBundleURL = nil
        activeHDRIBundleIsNew = false
        preservedARProbe = nil
        preservedHDRIPreview = nil
        #if targetEnvironment(simulator)
        simulator.resetHDRI()
        #else
        hdriEngine.resetSession()
        #endif
        if let prevURL {
            Task { @MainActor [weak self] in
                await self?.finishSideCapture(at: prevURL, succeeded: false, isNew: prevIsNew)
            }
        }
    }

    func captureCleanPlate() {
        guard canBeginHDRIOperation() else { return }
        guard preflightCanRecord(estimatedMBpsOverride: 4.0) else { return }
        isHDRICaptureInFlight = true
        store.phase = .capturingPhoto(progress: 0.25, label: "Stacking clean plate")
        let diaGen = doItAllGeneration
        hdriCaptureTaskID &+= 1
        let taskID = hdriCaptureTaskID
        hdriCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var shouldAdvance = false
            defer {
                if self.hdriCaptureTaskID == taskID {
                    self.isHDRICaptureInFlight = false
                    self.hdriCaptureTask = nil
                }
                if shouldAdvance && self.doItAllGeneration == diaGen && !self.isBackgrounded
                    && self.store.doItAll.active && self.store.doItAll.current == .cleanPlate {
                    self.advanceDoItAll(skip: false)
                }
                if self.hdriCaptureTaskID == taskID {
                    self.applyPendingModalPauseIfNeeded()
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "Clean Plate", part: "hdri")
                opened = target
                let bURL = target.url
                let platesDir = bURL.appending(path: "plates")
                try Task.checkCancellation()
                #if targetEnvironment(simulator)
                guard await self.simulator.captureCleanPlate(
                    into: platesDir,
                    matchedName: self.lastMatchedExposure?.takeName ?? self.store.appendTarget?.slateCode
                ) != nil else {
                    await self.finishSideCapture(at: bURL, succeeded: false, isNew: target.isNew)
                    self.resetHDRIPhaseIfOwned()
                    return
                }
                #else
                _ = try await self.hdriEngine.captureCleanPlate(into: platesDir, matched: self.lastMatchedExposure)
                #endif
                if let ab = self.activeBundle, Self.sameBundleURL(ab.url, bURL) {
                    ab.hasCleanPlate = true
                }
                await self.finishSideCapture(at: bURL, succeeded: true, isNew: target.isNew) {
                    $0["has_clean_plate"] = true
                }
                self.resetHDRIPhaseIfOwned()
                await self.refreshLibrary()
                shouldAdvance = !Task.isCancelled
            } catch {
                if let opened {
                    await self.finishSideCapture(at: opened.url, succeeded: false, isNew: opened.isNew)
                }
                self.resetHDRIPhaseIfOwned()
                if !(error is CancellationError) && !self.isBackgrounded {
                    self.store.showToast("Clean plate failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func captureReferenceChart(label: String) {
        guard canBeginHDRIOperation() else { return }
        guard preflightCanRecord(estimatedMBpsOverride: 4.0) else { return }
        isHDRICaptureInFlight = true
        store.phase = .capturingPhoto(progress: 0.3, label: "Capturing \(label)")
        hdriCaptureTaskID &+= 1
        let taskID = hdriCaptureTaskID
        hdriCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.hdriCaptureTaskID == taskID {
                    self.isHDRICaptureInFlight = false
                    self.hdriCaptureTask = nil
                    self.applyPendingModalPauseIfNeeded()
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "Chart", part: "hdri")
                opened = target
                let bURL = target.url
                let platesDir = bURL.appending(path: "plates")
                try Task.checkCancellation()
                #if targetEnvironment(simulator)
                guard await self.simulator.captureChart(into: platesDir, label: label) != nil else {
                    await self.finishSideCapture(at: bURL, succeeded: false, isNew: target.isNew)
                    self.resetHDRIPhaseIfOwned()
                    return
                }
                #else
                _ = try await self.hdriEngine.captureReferenceChart(label: label, into: platesDir)
                #endif
                if let ab = self.activeBundle, Self.sameBundleURL(ab.url, bURL) {
                    ab.hasCleanPlate = true
                }
                await self.finishSideCapture(at: bURL, succeeded: true, isNew: target.isNew) {
                    $0["has_clean_plate"] = true
                }
                self.resetHDRIPhaseIfOwned()
                await self.refreshLibrary()
            } catch {
                if let opened {
                    await self.finishSideCapture(at: opened.url, succeeded: false, isNew: opened.isNew)
                }
                self.resetHDRIPhaseIfOwned()
                if !(error is CancellationError) && !self.isBackgrounded {
                    self.store.showToast("Chart capture failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Audio / Wild Track / IR

    func refreshAudioRoute() {
        #if targetEnvironment(simulator)
        simulator.refreshAudioRoute()
        #else
        audioTools.refreshRouteAsync()
        #endif
    }

    func setAudioDataSource(_ name: String) {
        #if targetEnvironment(simulator)
        simulator.setAudioDataSource(name)
        #else
        audioTools.setDataSourceAsync(name)
        #endif
    }

    func setAudioPolarPattern(_ polar: Setup.Sound.Polar) {
        store.updateSetup { $0.sound.polar = polar }
        #if targetEnvironment(simulator)
        simulator.setAudioPolarPattern(polar)
        #else
        audioTools.setPolarPatternAsync(polar) { [weak self] ok in
            guard ok else { return }
            Task { @MainActor [weak self] in
                guard let self, let cfg = self.lastAudioOpenConfig else { return }
                self.lastAudioOpenConfig = AudioOpenConfig(bluetooth: cfg.bluetooth, side: cfg.side, polar: polar)
            }
        }
        #endif
    }

    func setInputGain(_ gain: Float) {
        let clamped = max(0, min(1, gain))
        store.updateSetup { $0.sound.inputGain = Double(clamped) }
        #if targetEnvironment(simulator)
        simulator.setInputGain(clamped)
        #else
        audioTools.setInputGainAsync(clamped)
        #endif
    }

    func resetClipHold() {
        #if targetEnvironment(simulator)
        simulator.resetClipHold()
        #else
        avCapture.resetClipHold()
        arScan.resetClipHold()
        audioTools.resetClipHold()
        #endif
    }

    func showSystemMicModePicker() {
        #if !targetEnvironment(simulator)
        audioTools.showSystemMicModePicker()
        #else
        store.showToast("Mic mode picker is available on iPhone")
        #endif
    }

    /// Restores the camera/AR session after an AudioSheet-initiated audio tool finishes, stops,
    /// cancels, or fails while the user is in a non-audio mode.
    private func restoreSessionAfterAudioToolIfNeeded() {
        applyPendingModalPauseIfNeeded()
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil,
              !isAudioToolActive, !isStartingAudioTool, !isStoppingAudioTool,
              !isFinishingDoItAll, !isFinalizingBundle,
              activePartKind == nil, !store.phase.isActivelyRecording,
              activeLogicalMode().mode != .audio,
              canAutoReconcile else { return }
        #if !targetEnvironment(simulator)
        if store.sessionOwner == .audioOnly || desiredOwner() != store.sessionOwner {
            reconcileSession()
        }
        #endif
    }

    private func canBeginAudioTool(attachTo: RecordingBundle?) -> Bool {
        guard previz.opening == nil, !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil,
              !isStartingAudioTool, !isStoppingAudioTool, !isAudioToolActive,
              !isFinalizingBundle, !isFinishingDoItAll else { return false }
        guard !store.phase.isBusy, activePartKind == nil, !isObjectOrRoomPlanActive, !isHDRICaptureInFlight else {
            showBlockedTransitionToast(action: "starting audio capture")
            return false
        }
        guard preflightCanRecord(estimatedMBpsOverride: 0.5, targetURLOverride: attachTo?.url) else { return false }
        leavePreviz()
        return true
    }

    #if !targetEnvironment(simulator)
    private func ensureAudioOnlyOwner() async -> Bool {
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil, !store.phase.isBusy,
              activePartKind == nil, !isObjectOrRoomPlanActive, !isHDRICaptureInFlight else {
            if !isBackgrounded && !isModalPaused && pendingModalPauseAllowPassive == nil {
                showBlockedTransitionToast(action: "starting audio capture")
            }
            return false
        }
        refreshPermissions()
        if store.permissions.microphone == .undetermined {
            _ = await AVAudioApplication.requestRecordPermission()
            refreshPermissions()
        }
        guard store.permissions.microphone == .granted else {
            if !isBackgrounded {
                store.showToast("Allow microphone access in Settings")
            }
            return false
        }
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil, !Task.isCancelled else { return false }
        let sound = effectiveSetup().sound
        let desiredCfg = AudioOpenConfig(bluetooth: sound.bluetooth, side: sound.side, polar: sound.polar)
        let force: Bool
        if case .audioOnly = store.sessionOwner, !isSessionTransitioningOrQueued {
            force = lastAudioOpenConfig != desiredCfg || !audioTools.isRunning || store.sessionError != nil
        } else {
            force = false
        }
        var settled = await ensureSessionOwner(.audioOnly, forceRestart: force)
        if settled == .audioOnly, !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil, !Task.isCancelled,
           (!audioTools.isRunning || lastAudioOpenConfig != desiredCfg) {
            settled = await ensureSessionOwner(.audioOnly, forceRestart: true)
        }
        if settled == .audioOnly && (isBackgrounded || isModalPaused || pendingModalPauseAllowPassive != nil) {
            await stopSessionIfOwned(by: .audioOnly)
            return false
        }
        guard settled == .audioOnly, !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil else {
            if !isBackgrounded && !isModalPaused && pendingModalPauseAllowPassive == nil && !Task.isCancelled {
                store.showToast(store.sessionError ?? "Could not start audio input")
            }
            return false
        }
        return true
    }
    #endif

    private func insertRecentWildTrack(_ info: WildTrackInfo) {
        store.recentWildTracks.removeAll { $0.id == info.id }
        store.recentWildTracks.insert(info, at: 0)
    }

    func startWildTrack(tag: String, note: String, attachTo: RecordingBundle?) {
        guard canBeginAudioTool(attachTo: attachTo) else { return }
        #if targetEnvironment(simulator)
        do {
            let (bURL, isNew) = try resolveStandaloneOrAttachedBundle(attachTo: attachTo, modeName: "Wild Track", part: "audio")
            activeAudioTargetBundleURL = bURL
            activeAudioTargetIsNew = isNew
            simulator.startWildTrack(tag: tag, note: note, audioDir: bURL.appending(path: "audio"))
        } catch {
            store.showToast(error.localizedDescription)
        }
        #else
        isStartingAudioTool = true
        audioToolGeneration &+= 1
        let gen = audioToolGeneration
        audioToolStartTask?.cancel()
        audioToolStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                    self.audioToolStartTask = nil
                }
                self.applyPendingModalPauseIfNeeded()
            }
            guard await self.ensureAudioOnlyOwner() else {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                    self.restoreSessionAfterAudioToolIfNeeded()
                }
                return
            }
            guard self.audioToolGeneration == gen, !Task.isCancelled,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                  !self.isAudioToolActive else {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                }
                self.restoreSessionAfterAudioToolIfNeeded()
                return
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.resolveStandaloneOrAttachedBundle(attachTo: attachTo, modeName: "Wild Track", part: "audio")
                opened = target
                _ = try self.audioTools.startWildTrack(tag: tag, note: note, audioDirectory: target.url.appending(path: "audio"))
                self.activeAudioTargetBundleURL = target.url
                self.activeAudioTargetIsNew = target.isNew
                self.store.isRecordingWildTrack = true
                self.store.wildTrackTag = tag
            } catch {
                if let opened {
                    await self.finishSideCapture(at: opened.url, succeeded: false, isNew: opened.isNew)
                }
                self.isStartingAudioTool = false
                self.store.showToast(error.localizedDescription)
                self.restoreSessionAfterAudioToolIfNeeded()
            }
        }
        #endif
    }

    func stopWildTrack() {
        audioToolGeneration &+= 1
        if let pending = audioToolStartTask {
            pending.cancel()
            audioToolStartTask = nil
        }
        let wasStarting = isStartingAudioTool
        isStartingAudioTool = false
        #if targetEnvironment(simulator)
        simulator.stopWildTrack()
        #else
        guard store.isRecordingWildTrack else {
            if wasStarting { restoreSessionAfterAudioToolIfNeeded() }
            return
        }
        guard !isStoppingAudioTool else { return }
        isStoppingAudioTool = true
        let targetURL = activeAudioTargetBundleURL
        let targetIsNew = activeAudioTargetIsNew
        let bgToken = beginBackgroundGuard(reason: "stop-wild-track")
        audioToolStopTaskID &+= 1
        let stopID = audioToolStopTaskID
        audioToolStopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.audioToolStopTaskID == stopID {
                    self.audioToolStopTask = nil
                }
                self.endBackgroundGuard(bgToken)
            }
            let info = await self.audioTools.stopWildTrack(discard: false)
            // Clear recording state before slow manifest/library awaits so a subsequent capture isn't clobbered.
            self.store.isRecordingWildTrack = false
            if let targetURL, self.activeAudioTargetBundleURL.map({ Self.sameBundleURL($0, targetURL) }) == true {
                self.activeAudioTargetBundleURL = nil
                self.activeAudioTargetIsNew = false
            }
            self.isStoppingAudioTool = false
            self.restoreSessionAfterAudioToolIfNeeded()
            if let info {
                self.insertRecentWildTrack(info)
                if let targetURL {
                    await self.finishSideCapture(
                        at: targetURL,
                        succeeded: true,
                        isNew: targetIsNew,
                        relPaths: ["audio/\(info.filename)", "audio/wild_tracks.json"]
                    )
                }
                await self.refreshLibrary()
            } else if let targetURL {
                await self.finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
        #endif
    }

    func startIRCapture(method: IRSnapshot.Method, attachTo: RecordingBundle?) {
        guard canBeginAudioTool(attachTo: attachTo) else { return }
        #if targetEnvironment(simulator)
        do {
            let (bURL, isNew) = try resolveStandaloneOrAttachedBundle(attachTo: attachTo, modeName: "Clap IR", part: "audio")
            activeAudioTargetBundleURL = bURL
            activeAudioTargetIsNew = isNew
            didHandleIRDone = false
            simulator.startIRCapture(method: method, audioDir: bURL.appending(path: "audio"))
        } catch {
            store.showToast(error.localizedDescription)
        }
        #else
        isStartingAudioTool = true
        audioToolGeneration &+= 1
        let gen = audioToolGeneration
        audioToolStartTask?.cancel()
        audioToolStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                    self.audioToolStartTask = nil
                }
                self.applyPendingModalPauseIfNeeded()
            }
            guard await self.ensureAudioOnlyOwner() else {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                    self.restoreSessionAfterAudioToolIfNeeded()
                }
                return
            }
            guard self.audioToolGeneration == gen, !Task.isCancelled,
                  !self.isBackgrounded, !self.isModalPaused, self.pendingModalPauseAllowPassive == nil,
                  !self.isAudioToolActive else {
                if self.audioToolGeneration == gen {
                    self.isStartingAudioTool = false
                }
                self.restoreSessionAfterAudioToolIfNeeded()
                return
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try self.resolveStandaloneOrAttachedBundle(attachTo: attachTo, modeName: "Clap IR", part: "audio")
                opened = target
                self.activeAudioTargetBundleURL = target.url
                self.activeAudioTargetIsNew = target.isNew
                self.didHandleIRDone = false
                self.store.irSnapshot = IRSnapshot(phase: .armed, method: method)
                self.audioTools.startIRCapture(method: method, audioDirectory: target.url.appending(path: "audio"))
            } catch {
                if let opened {
                    self.activeAudioTargetBundleURL = nil
                    self.activeAudioTargetIsNew = false
                    await self.finishSideCapture(at: opened.url, succeeded: false, isNew: opened.isNew)
                }
                self.isStartingAudioTool = false
                self.store.showToast(error.localizedDescription)
                self.restoreSessionAfterAudioToolIfNeeded()
            }
        }
        #endif
    }

    func cancelIRCapture() {
        audioToolGeneration &+= 1
        if let pending = audioToolStartTask {
            pending.cancel()
            audioToolStartTask = nil
        }
        isStartingAudioTool = false
        let targetURL = activeAudioTargetBundleURL
        let targetIsNew = activeAudioTargetIsNew
        let wasIR = store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing || store.irSnapshot.phase == .analyzing
        if wasIR {
            activeAudioTargetBundleURL = nil
            activeAudioTargetIsNew = false
        }
        #if targetEnvironment(simulator)
        simulator.cancelIRCapture()
        #else
        let method = store.irSnapshot.method
        audioTools.cancelIRCapture()
        if wasIR {
            store.irSnapshot = IRSnapshot(phase: .idle, method: method)
        }
        restoreSessionAfterAudioToolIfNeeded()
        #endif
        if wasIR, let targetURL {
            Task { @MainActor [weak self] in
                await self?.finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
    }

    // MARK: - Supervisor Tools

    func triggerSlateClap(metadata: SlateMetadata) -> SlateEvent {
        store.slate = metadata
        persistSlateMetadata(metadata)
        let vol = Float(max(0, min(1, store.setup.sound.volume)))
        let played: (tHostScheduled: Double, outputLatencyS: Double)
        let allowReset = (store.sessionOwner == .none)
        if metadata.isMOS {
            played = (ClockSync.hostTimeNow(), 0)
        } else if metadata.useChirp {
            played = syncTone.playChirpAsync(volume: vol, allowPlaybackReset: allowReset)
        } else {
            played = syncTone.playPopAsync(fps: store.activeCamera.fps, volume: vol, allowPlaybackReset: allowReset)
        }
        let kind = metadata.isTailSlate ? "tail_clap" : "head_clap"
        let tc = clockSync.formattedTimecode(atHost: played.tHostScheduled, fps: store.activeCamera.fps)
        let ev = SlateEvent(
            tHostScheduled: played.tHostScheduled,
            tHostFlashPresented: nil,
            tHostAudioPeak: nil,
            outputLatencyS: played.outputLatencyS,
            kind: kind,
            timecode: tc,
            scene: metadata.scene,
            shot: metadata.shot,
            take: metadata.take
        )
        store.lastSlateEvent = ev
        if let b = activeBundle {
            b.slateEvents.append(ev)
            writeSlateEventsCSV(b.slateEvents, to: b.url.appending(path: "slate/events.csv"))
            try? SafeJSON.writeEncodable(metadata, to: b.url.appending(path: "slate/slate.json"))
            b.eventsWriter?.appendRow([WitnessCSV.fmt(ev.tHostScheduled), "slate", metadata.shortCode, kind])
            if !metadata.isMOS {
                avCapture.recordSyncEvent(kind: metadata.useChirp ? "chirp" : "pop", tHost: ev.tHostScheduled, outputLatencyS: ev.outputLatencyS, label: metadata.shortCode)
            }
        } else {
            standaloneSlateEvents.append(ev)
            if standaloneSlateEvents.count > 32 { standaloneSlateEvents.removeFirst() }
        }
        return ev
    }

    func recordSlateFlashPresented(eventID: UUID, tHost: Double) {
        if store.lastSlateEvent?.id == eventID {
            store.lastSlateEvent?.tHostFlashPresented = tHost
        }
        if let b = activeBundle, let i = b.slateEvents.firstIndex(where: { $0.id == eventID }) {
            b.slateEvents[i].tHostFlashPresented = tHost
            writeSlateEventsCSV(b.slateEvents, to: b.url.appending(path: "slate/events.csv"))
        } else if let i = standaloneSlateEvents.firstIndex(where: { $0.id == eventID }) {
            standaloneSlateEvents[i].tHostFlashPresented = tHost
        }
    }

    func recordTrackingMarkerTap(normalizedPoint: CGPoint, tHost: Double) {
        guard store.trackingMarkers.logActorTaps else { return }
        let val = String(format: "%.4f;%.4f", normalizedPoint.x, normalizedPoint.y)
        if let writer = activeBundle?.eventsWriter {
            writer.appendRow([WitnessCSV.fmt(tHost), "marker_tap", "Actor tap", val])
            return
        }
        // Buffer standalone taps for the next opened bundle AND persist them to a standalone CSV
        // so taps recorded while the phone acts as a non-recording tracking prop are never lost.
        standaloneMarkerTaps.append((tHost: tHost, value: val))
        if standaloneMarkerTaps.count > 2048 {
            standaloneMarkerTaps.removeFirst(standaloneMarkerTaps.count - 2048)
        }
        let csvURL = storage.internalRoot.appending(path: "tracking_marker_taps.csv")
        let line = "\(WitnessCSV.fmt(tHost)),marker_tap,Actor tap,\(val)\n"
        let header = WitnessCSV.events + "\n"
        markerTapQueue.async {
            let fm = FileManager.default
            if !fm.fileExists(atPath: csvURL.path) {
                try? Data((header + line).utf8).write(to: csvURL, options: .atomic)
                return
            }
            if let fh = try? FileHandle(forWritingTo: csvURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: Data(line.utf8))
            }
        }
    }

    func setPreviz(_ on: Bool) {
        if !store.didDiscoverGear {
            pendingToolOpen = nil
            if on { pendingToolOpen = { [weak self] in self?.setPreviz(true) } }
            return
        }
        if !on, previz.opening != nil { previz.opening = .cancelled; return }
        guard store.previzActive != on, !isBackgrounded, !isModalPaused, backgroundStopTask == nil else { return }
        let busy = isSessionTransitioningOrQueued || modeReconcileTask != nil || store.isCalibrating
            || pendingModalPauseAllowPassive != nil
        let idle = canTransitionSession() && countdownTask == nil && prepareCaptureTask == nil
        if !on {
            if idle && !busy { leavePreviz(resumeCamera: true) }
            return
        }
        guard PrevizState.canEnter(
            mode: store.mode, idle: idle, hasJob: activeBundle != nil || store.appendTarget != nil,
            guided: store.doItAll.active, ruler: store.survey.active, transitioning: busy
        ) else { return }
        #if !targetEnvironment(simulator)
        guard canAutoReconcile else { return }
        #endif
        if isCurrentlySeriousHeat(thermal: ProcessInfo.processInfo.thermalState.rawValue) {
            store.showToast("iPhone is too hot for tracking")
            return
        }
        if store.telemetry.totalBytes > 0 && store.telemetry.freeBytes < Self.storageFloorBytes {
            store.showToast("Storage nearly full")
            return
        }
        openPreviz()
    }

    func updatePrevizCamera(resume: Bool = false, recoverPreview: Bool = false) {
        let eff = effectiveSetup()
        let front = effectiveIsFront(for: eff)
        resetCoaching()
        store.focusPoint = nil
        resetLockUIState()
        clockSync.configureTimecode(source: eff.files.timecode, fps: eff[keyPath: eff.lead(front: front)].fps)
        #if targetEnvironment(simulator)
        simulator.updateSecondaryFeedFlag()
        simulator.updateReading()
        #endif
        publishSetupEstimates(eff, front: front)
        guard resume else { return }
        applyPendingModalPauseIfNeeded()
        guard !isBackgrounded, !isModalPaused, pendingModalPauseAllowPassive == nil,
              backgroundStopTask == nil, canAutoReconcile else { return }
        let restart = recoverPreview || store.sessionError != nil
        #if !targetEnvironment(simulator)
        if !restart, shouldUseARFilm(setup: eff), store.sessionOwner == .arWorld(purpose: "film") {
            if arScan.needsRebuild(for: eff) {
                reconcileSession(forceRestart: true)
                return
            }
            arScan.updateSetup(eff)
        }
        #endif
        reconcileSession(forceRestart: restart, recoverPrevizPreview: recoverPreview)
    }

    func setSurveyActive(_ active: Bool) {
        if active {
            pendingToolOpen = nil
            cancelStartingScan()
        }
        if store.previzActive {
            guard active, canTransitionSession() else { return }
            leavePreviz()
        }
        #if targetEnvironment(simulator)
        if active { store.postTakeBanner = nil }
        simulator.setSurveyActive(active)
        #else
        guard store.survey.active != active else { return }
        guard canTransitionSession() else { return }
        if active {
            store.postTakeBanner = nil
            arScan.setSurveyUseImperial(store.survey.useImperial)
        }
        let hadError = (store.sessionError != nil)
        store.sessionError = nil
        store.survey.active = active
        if active {
            detachLeavingSpatialPreviews(fromMode: store.mode, fromScan: store.scanSubmode)
        }
        reconcileSession(forceRestart: hadError, allowInPlace: true)
        #endif
    }

    func addSurveyPoint(kind: SurveyPoint.Kind, label: String?) {
        #if targetEnvironment(simulator)
        simulator.addSurveyPoint(kind: kind, label: label)
        #else
        _ = arScan.addSurveyPoint(kind: kind, label: label)
        #endif
    }

    func setSurveyFloorFromReticle() {
        #if targetEnvironment(simulator)
        simulator.setSurveyFloor()
        #else
        _ = arScan.setFloorFromReticle()
        #endif
    }

    func removeLastSurveyPoint() {
        #if targetEnvironment(simulator)
        simulator.removeLastSurveyPoint()
        #else
        arScan.removeLastSurveyPoint()
        #endif
    }

    func clearSurveyPoints() {
        #if targetEnvironment(simulator)
        simulator.clearSurveyPoints()
        #else
        arScan.clearSurveyPoints()
        #endif
    }

    func saveSurvey(attachTo: RecordingBundle?) {
        saveSurvey(attachTo: attachTo, automatic: false)
    }

    func saveSurvey(attachTo: RecordingBundle?, automatic: Bool) {
        // Only stopFilm's snapshot may attach markers to a tracked take.
        if store.previzActive && (activeBundle != nil || store.appendTarget != nil || attachTo != nil) { return }
        let pts = store.survey.points
        let camH = store.survey.cameraHeightM
        guard !pts.isEmpty else {
            store.showToast("Add at least one survey point first")
            return
        }
        // Reserve the project and destination before a job can set appendTarget or open its own bundle.
        let reserved = store.previzActive ? Result {
            try resolveStandaloneOrAttachedBundle(attachTo: nil, modeName: "Survey", part: "scan")
        } : nil
        let token = store.previzActive ? beginBackgroundGuard(reason: "save-survey") : nil
        // Exit can run before the write finishes. Reserve this snapshot until it succeeds or fails.
        if let token, !automatic { previz.manualSave = (token, store.survey) }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if let token {
                    if self.previz.manualSave?.token == token { self.previz.manualSave = nil }
                    self.endBackgroundGuard(token)
                }
            }
            var opened: (url: URL, isNew: Bool)?
            do {
                let target = try reserved?.get()
                    ?? self.resolveStandaloneOrAttachedBundle(attachTo: attachTo, modeName: "Survey", part: "scan")
                opened = target
                let bURL = target.url
                let isNew = target.isNew
                try await BundleLibrary.writeSurvey(points: pts, cameraHeightM: camH, to: bURL.appending(path: "survey"))
                if let ab = self.activeBundle, Self.sameBundleURL(ab.url, bURL) {
                    ab.hasSurvey = true
                }
                await self.finishSideCapture(at: bURL, succeeded: true, isNew: isNew) {
                    $0["has_survey"] = true
                }
                if let pending = self.previz.manualSave, pending.token == token {
                    self.previz.saved = pending.survey
                }
                if !automatic {
                    WT.hapticNotify(.success)
                    self.store.showToast("Saved \(pts.count) survey points")
                }
                await self.refreshLibrary()
            } catch {
                if let opened {
                    await self.finishSideCapture(at: opened.url, succeeded: false, isNew: opened.isNew)
                }
                WT.hapticNotify(.error)
                self.store.showToast(error.localizedDescription)
            }
        }
    }

    private var isFlickerSupportedByCurrentOwner: Bool {
        let owner: SessionOwner
        if store.isSessionReady { owner = store.sessionOwner }
        else if modeReconcileTask != nil { owner = desiredOwner() }
        else { owner = inFlightSessionTarget }
        switch owner {
        case .avCapture:
            return true
        case .arWorld(let purpose):
            return purpose == "film"
        case .none:
            // Discovery, a permission prompt or backgrounding can precede the next request.
            guard store.permissions.camera != .denied else { return false }
            let mode = activeLogicalMode().mode
            return (mode == .take || mode == .dual) && store.setup.what != .scan
                && (!store.survey.active || store.previzActive)
        case .simulator:
            return true
        default:
            return false
        }
    }

    func setFlickerAnalysisActive(_ active: Bool) {
        #if targetEnvironment(simulator)
        simulator.setFlickerActive(active)
        #else
        if active && !isFlickerSupportedByCurrentOwner {
            store.flicker.isAnalyzing = false
            store.flicker.note = "Switch to Capture to check for flicker."
            avCapture.setFlickerActive(false)
            arScan.setFlickerActive(false)
            flickerAnalyzer.setActive(false)
            return
        }
        if active && !store.flicker.isAnalyzing {
            store.flicker.note = FlickerReading().note
            if !store.isSessionReady { AppLogger.info("session", "flicker check waiting for the camera") }
        }
        store.flicker.isAnalyzing = active
        let run = active && store.isSessionReady
        avCapture.setFlickerActive(run)
        arScan.setFlickerActive(run)
        #endif
    }

    func applyFlickerShutter(denominator: Int, mainsHz: Int?) {
        let d = max(1, denominator)
        let reading = store.reading
        var switchedToManual = false
        store.updateSetup { s in
            s.light.speed = Double(d)
            s.light.degrees = 0
            if s.beside {
                s.shutter = Double(d)
            }
            if let m = mainsHz, m == 50 || m == 60 {
                s.light.mains = m
            } else if mainsHz == nil, s.light.mains > 0, (2 * s.light.mains) % d != 0 {
                // Prevent mains-blink quantization from silently overriding a non-mains PWM shutter.
                s.light.mains = 0
            }
            if s.light.way == .held {
                // `.held` keeps preview in continuous AE; switch to `.hand` with an exposure-matched
                // ISO so the chosen flicker-safe shutter applies immediately to the live preview.
                s.light.way = .hand
                if reading.exposureSeconds > 0, reading.iso > 0,
                   reading.exposureSeconds.isFinite, reading.iso.isFinite {
                    let equivISO = reading.exposureSeconds * reading.iso * Double(d)
                    s.light.iso = max(25.0, equivISO.rounded())
                }
                switchedToManual = true
            }
        }
        store.showToast(switchedToManual ? "Shutter set to 1/\(d) s (Manual)" : "Shutter set to 1/\(d) s")
    }

    func runLensCalibration() async {
        await runLensCalibrationInternal(resumeAfter: !isModalPaused && !isBackgrounded)
    }

    #if !targetEnvironment(simulator)
    /// Checks whether shutter-sound suppression is allowed in the current jurisdiction without
    /// starting capture or taking a photo (avoids audible passive calibration in JP/KR).
    nonisolated private static func supportsSilentShutter() -> Bool {
        let output = AVCapturePhotoOutput()
        let session = AVCaptureSession()
        if let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let input = try? AVCaptureDeviceInput(device: dev),
           session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canAddOutput(output) {
            session.addOutput(output)
        }
        return output.isShutterSoundSuppressionSupported
    }
    #endif

    private func runLensCalibrationInternal(
        resumeAfter: Bool,
        requireModalPaused: Bool = false,
        modalGen: UInt64? = nil
    ) async {
        let modalMatches: () -> Bool = {
            !requireModalPaused || (self.isModalPaused && (modalGen == nil || self.modalGeneration == modalGen))
        }
        guard !store.isCalibrating else {
            if requireModalPaused && modalMatches() { await stopSessionAll() }
            return
        }
        guard !isBackgrounded, modalMatches() else {
            if requireModalPaused && isModalPaused && (modalGen == nil || modalGeneration == modalGen) {
                await stopSessionAll()
            }
            return
        }
        guard canTransitionSession() else {
            if requireModalPaused {
                if modalMatches() { await stopSessionAll() }
            } else {
                store.calibrationNote = "Stop capture before calibrating lenses."
                showBlockedTransitionToast(action: "calibrating lenses")
            }
            return
        }
        leavePreviz()
        store.isCalibrating = true
        store.calibrationNote = "Measuring lenses…"
        #if targetEnvironment(simulator)
        let res = await LensCalibrationEngine.runCalibration(documentsURL: storage.internalRoot)
        store.calibrations = res.summaries
        rebuildProjectSummaries()
        store.calibrationNote = res.note
        store.isCalibrating = false
        #else
        let docs = storage.internalRoot
        let requireSilent = requireModalPaused
        typealias CalResult = (summaries: [LensCalibrationSummary], note: String)
        let taskBox = OSAllocatedUnfairLock<Task<CalResult, Never>?>(uncheckedState: nil)
        let skippedSilentBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        let abandonedBox = OSAllocatedUnfairLock<Bool>(initialState: false)
        // Spawn `runCalibration` inside `start` (after prior owner teardown) and bind its `Task`
        // directly to the returned teardown closure to eliminate the TOCTOU gap before
        // `LensCalibrationEngine.acquireRunToken()`.
        let settled = await awaitSessionTransition(to: .lensCalibration, forceRestart: true) { [weak self] seq in
            let allowed = await MainActor.run { [weak self] () -> Bool in
                guard let self, self.sessionRequestSeq == seq, !self.isBackgrounded,
                      !abandonedBox.withLock({ $0 }) else { return false }
                if requireModalPaused {
                    return self.isModalPaused && (modalGen == nil || self.modalGeneration == modalGen)
                }
                return true
            }
            guard allowed else { throw SessionSupersededError() }
            if requireSilent && !Self.supportsSilentShutter() {
                skippedSilentBox.withLock { $0 = true }
                AppLogger.info("calibration", "skipping passive calibration: shutter-sound suppression unsupported")
                throw SessionSupersededError()
            }
            let runTask = try taskBox.withLockUnchecked { slot -> Task<CalResult, Never> in
                guard !Task.isCancelled, !abandonedBox.withLock({ $0 }) else { throw SessionSupersededError() }
                let task = Task<CalResult, Never> {
                    await LensCalibrationEngine.runCalibration(documentsURL: docs)
                }
                slot = task
                return task
            }
            return {
                runTask.cancel()
                await LensCalibrationEngine.cancelAndWait()
                _ = await runTask.value
            }
        }
        let runTask = taskBox.withLockUnchecked { $0 }
        guard settled == .lensCalibration, let runTask, !Task.isCancelled, !isBackgrounded, modalMatches() else {
            abandonedBox.withLock { $0 = true }
            // The start may have published its task after the first read.
            let abandonedTask = taskBox.withLockUnchecked { $0 }
            abandonedTask?.cancel()
            store.isCalibrating = false
            store.calibrationNote = nil
            if inFlightSessionTarget == .lensCalibration,
               settled == .lensCalibration || Task.isCancelled || abandonedTask != nil {
                if !isModalPaused && !isBackgrounded && canTransitionSession() && canAutoReconcile {
                    reconcileSession(forceRestart: true)
                } else {
                    await stopSessionIfOwned(by: .lensCalibration)
                }
            } else if skippedSilentBox.withLock({ $0 }) && !isModalPaused && !isBackgrounded && canTransitionSession() && canAutoReconcile {
                reconcileSession(forceRestart: true)
            }
            reconcileIfStranded()
            return
        }
        let res = await runTask.value
        store.calibrations = res.summaries
        rebuildProjectSummaries()
        store.calibrationNote = res.note
        store.isCalibrating = false
        guard await coordinator.currentOwner == .lensCalibration else { return }
        if !isModalPaused && !isBackgrounded {
            if (resumeAfter || requireModalPaused) && canTransitionSession() && canAutoReconcile {
                reconcileSession(forceRestart: true)
            } else {
                await stopSessionIfOwned(by: .lensCalibration)
            }
        } else {
            await stopSessionIfOwned(by: .lensCalibration)
        }
        #endif
    }

    private func persistACamMetadata(_ meta: ACamMetadata) {
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: Self.acamDefaultsKey)
        }
    }

    private func persistSlateMetadata(_ meta: SlateMetadata) {
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: Self.slateDefaultsKey)
        }
    }

    private func restorePersistedMetadata() {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: Self.acamDefaultsKey),
           let decoded = try? JSONDecoder().decode(ACamMetadata.self, from: data) {
            store.acam = decoded
        } else if !store.setup.files.camera.isEmpty || !store.setup.files.lens.isEmpty {
            store.acam.body = store.setup.files.camera
            store.acam.lensModel = store.setup.files.lens
        }
        if let data = defaults.data(forKey: Self.slateDefaultsKey),
           let decoded = try? JSONDecoder().decode(SlateMetadata.self, from: data) {
            store.slate = decoded
        }
    }

    func saveACamMetadata(_ meta: ACamMetadata, attachTo: RecordingBundle?) {
        store.acam = meta
        persistACamMetadata(meta)
        store.updateSetup { s in
            if !meta.body.isEmpty { s.files.camera = meta.body }
            if !meta.lensModel.isEmpty { s.files.lens = meta.lensModel }
        }
        // Only write into a bundle when the caller explicitly passes `attachTo` (respecting the "Attach to" toggle).
        guard let targetURL = attachTo?.url else { return }
        let isActive = activeBundle.map { Self.sameBundleURL($0.url, targetURL) } ?? false
        if isActive {
            // Write synchronously on @MainActor so it cannot land after `finalizeActiveBundle`'s manifest hash.
            try? SafeJSON.writeEncodable(meta, to: targetURL.appending(path: "metadata/acam.json"))
            return
        }
        let computeManifest = store.setup.files.computeManifest
        Task.detached(priority: .utility) {
            await ManifestEngine.withSerializedAccess(for: targetURL) {
                try? SafeJSON.writeEncodable(meta, to: targetURL.appending(path: "metadata/acam.json"))
                if computeManifest {
                    BundleLibrary.refreshManifestEntries(in: targetURL, relPaths: ["metadata/acam.json"])
                }
            }
            if !computeManifest {
                await ManifestEngine.remove(for: targetURL)
            }
        }
    }

    func saveSlateMetadata(_ meta: SlateMetadata, attachTo: RecordingBundle?) {
        store.slate = meta
        persistSlateMetadata(meta)
        if let target = attachTo {
            if let b = activeBundle, Self.sameBundleURL(b.url, target.url) {
                try? SafeJSON.writeEncodable(meta, to: b.url.appending(path: "slate/slate.json"))
            } else {
                Task { @MainActor [weak self] in
                    await BundleLibrary.updateNotes(target, notes: target.notes, slate: meta)
                    await self?.refreshLibrary()
                }
            }
        } else if let b = activeBundle {
            try? SafeJSON.writeEncodable(meta, to: b.url.appending(path: "slate/slate.json"))
        } else if let target = store.appendTarget {
            Task { @MainActor [weak self] in
                await BundleLibrary.updateNotes(target, notes: target.notes, slate: meta)
                await self?.refreshLibrary()
            }
        }
    }

    // MARK: - Prompter & Practical Light (Ride)

    func updatePrompterScript(_ script: String) {
        prompter.updateScript(script)
        store.prompter = prompter.state
    }

    func prompterStep(delta: Int) {
        prompter.step(delta: delta)
    }

    func prompterReset() {
        prompter.reset()
    }

    func prompterSeek(wordIndex: Int) {
        prompter.seek(toWordIndex: wordIndex)
    }

    func prompterTogglePlayPause() {
        prompter.togglePlayPause(config: store.setup.script)
    }

    func prompterSetPaused(_ paused: Bool) {
        prompter.setPaused(paused)
    }

    func refreshSpeechModelStatus() async {
        guard !isInstallingSpeechModel else { return }
        let status = await PrompterEngine.speechModelStatus()
        guard !isInstallingSpeechModel else { return }
        prompter.setSpeechModelState(PrompterEngine.uiState(from: status))
    }

    func installSpeechModel() async {
        guard !store.phase.isActivelyRecording, !isInstallingSpeechModel else { return }
        if case .downloading = prompter.state.speechModel { return }
        isInstallingSpeechModel = true
        let localeID = Locale.current.identifier(.bcp47)
        prompter.setSpeechModelState(.downloading(localeID: localeID, fraction: 0))
        let progressBox = OSAllocatedUnfairLock<Progress?>(initialState: nil)
        let poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if let progress = progressBox.withLock({ $0 }) {
                    let fraction = progress.fractionCompleted
                    if fraction.isFinite {
                        self.prompter.setSpeechModelState(.downloading(localeID: localeID, fraction: min(1, max(0, fraction))))
                    }
                }
            }
        }
        defer {
            poll.cancel()
            isInstallingSpeechModel = false
        }
        do {
            let status = try await PrompterEngine.installSpeechModel { progress in
                progressBox.withLock { $0 = progress }
            }
            prompter.setSpeechModelState(PrompterEngine.uiState(from: status))
        } catch {
            prompter.setSpeechModelState(.failed(message: "Download failed. Try again."))
        }
    }

    // MARK: - Script projects

    func refreshScripts() async {
        scriptRefreshGeneration &+= 1
        let generation = scriptRefreshGeneration
        store.isLoadingScripts = true
        let scripts = await Task.detached(priority: .userInitiated) { [scriptStore] in
            scriptStore.refresh()
        }.value
        guard generation == scriptRefreshGeneration else { return }
        let previousBody = store.activeScript?.body
        store.scripts = scripts
        store.isLoadingScripts = false
        guard store.activeScriptID != nil, !store.phase.isActivelyRecording else { return }
        guard let active = store.activeScript else {
            store.activeScriptID = nil
            UserDefaults.standard.removeObject(forKey: Self.activeScriptDefaultsKey)
            return
        }
        let current = prompter.state
        if current.script != active.body, !current.isRunning || current.script == previousBody {
            prompter.updateScript(active.body)
        }
    }

    @discardableResult
    func saveScript(_ script: ScriptProject) async throws -> ScriptProject {
        let saved = try await Task.detached(priority: .userInitiated) { [scriptStore] in
            try scriptStore.save(script)
        }.value
        await refreshScripts()
        if store.activeScriptID == saved.id, !store.phase.isActivelyRecording, prompter.script != saved.body {
            prompter.updateScript(saved.body)
        }
        return saved
    }

    @discardableResult
    func importScriptDrafts(_ drafts: [ScriptDraft]) async throws -> [ScriptProject] {
        let saved = try await Task.detached(priority: .userInitiated) { [scriptStore] in
            try scriptStore.upsertBatch(drafts)
        }.value
        await refreshScripts()
        return saved
    }

    func parseScriptFile(from url: URL) async throws -> [ScriptDraft] {
        try await Task.detached(priority: .userInitiated) {
            try ScriptStore.parseFile(at: url)
        }.value
    }

    func setScriptArchived(id: String, archived: Bool) async {
        _ = await Task.detached(priority: .userInitiated) { [scriptStore] in
            try? scriptStore.setArchived(id: id, archived: archived)
        }.value
        await refreshScripts()
    }

    func deleteScript(id: String) async {
        let deleted = await Task.detached(priority: .userInitiated) { [scriptStore] in
            (try? scriptStore.delete(id: id)) != nil
        }.value
        if deleted, store.activeScriptID == id, !store.phase.isActivelyRecording { deactivateScript() }
        await refreshScripts()
    }

    func activateScriptForRecording(_ script: ScriptProject) {
        guard !store.phase.isActivelyRecording else { return }
        prompter.stopRehearsal()
        if store.toolCapture != nil { endToolCapture() }
        if store.viewfinderMode != .capture { selectViewfinderMode(.capture) }
        switch script.camera?.captureChoice {
        case .both: setCaptureCameras(both: true, front: true)
        case .front where !store.setup.beside: setFrontCamera(true)
        case .back where !store.setup.beside: setFrontCamera(false)
        default: break
        }
        store.activeScriptID = script.id
        UserDefaults.standard.set(script.id, forKey: Self.activeScriptDefaultsKey)
        store.postTakeBanner = nil
        store.updateSetup { setup in
            setup.script.on = true
            if let wpm = script.wpm { setup.script.pace = Double(ScriptProject.clampWPM(wpm)) }
            if setup.script.move == .tap { setup.script.move = .speed }
        }
        prompter.updateScript(script.body)
        prompter.reset()
        Task { @MainActor [weak self] in await self?.refreshSpeechModelStatus() }
    }

    func deactivateScript() {
        guard !store.phase.isActivelyRecording else { return }
        store.activeScriptID = nil
        UserDefaults.standard.removeObject(forKey: Self.activeScriptDefaultsKey)
        store.updateSetup { $0.script.on = false }
        prompter.stopRehearsal()
        prompter.reset()
    }

    @discardableResult
    func assignRecording(_ bundle: RecordingBundle, to script: ScriptProject?) async -> RecordingBundle? {
        let takeNumber = script.map { project in
            if bundle.scriptID == project.id { return bundle.scriptTakeNumber ?? 1 }
            return ScriptTakeHelper.nextTakeNumber(for: project.id, in: store.recordings.filter { $0.id != bundle.id })
        }
        guard await BundleLibrary.assignScript(bundle, script: script, takeNumber: takeNumber) else { return nil }
        await refreshLibrary()
        return await BundleLibrary.readBundle(at: bundle.url, isExternal: bundle.isExternal)
    }

    func exportScriptTakes(_ bundles: [RecordingBundle], scriptTitle: String, label: String) async throws -> URL {
        guard !bundles.isEmpty else { throw ZipArchiveError.nothingToExport }
        let entries = try await Task.detached(priority: .userInitiated) {
            var entries: [ZipArchiveWriter.Entry] = []
            var folders = Set<String>()
            for bundle in bundles {
                // Internal and external drives can have recordings with identical timestamps.
                let name = bundle.url.lastPathComponent
                var folder = name
                var suffix = 2
                while !folders.insert(folder).inserted {
                    folder = "\(bundle.url.deletingPathExtension().lastPathComponent) \(suffix).witness"
                    suffix += 1
                }
                entries += try AppPackExporter.rawEntries(bundleURL: bundle.url, folder: folder, includeLocation: false)
            }
            return entries
        }.value
        let filename = "\(ScriptDocumentParser.slugify(scriptTitle))-\(ScriptDocumentParser.slugify(label)).zip"
        let outURL = FileManager.default.temporaryDirectory.appending(path: filename)
        if FileManager.default.fileExists(atPath: outURL.path) { try FileManager.default.removeItem(at: outURL) }
        return try await ZipArchiveWriter.write(entries, to: outURL) { _ in }
    }

    // MARK: - Practical light

    func logRideFrame(tHost: Double, travelM: Double, speedMps: Double, doors: Double, level: Double, headroom: Double) {
        guard let b = activeBundle else { return }
        switch store.phase {
        case .recording:
            if b.rideWriter == nil {
                guard activePartKind == "take_av" || activePartKind == "take_ar" || activePartKind == "take_sim" else { return }
                b.rideWriter = try? AsyncTableWriter(url: b.url.appending(path: "take/ride.csv"), header: WitnessCSV.ride, append: true)
            }
        case .saving:
            guard b.rideWriter != nil else { return }
        default:
            return
        }
        guard let writer = b.rideWriter else { return }
        b.practicalLightUsed = true
        // Exact 6 frozen columns: t,travel_m,speed_mps,doors,level,headroom
        writer.appendRow([
            WitnessCSV.fmt(tHost),
            WitnessCSV.fmt(travelM, decimals: 4),
            WitnessCSV.fmt(speedMps, decimals: 4),
            WitnessCSV.fmt(doors, decimals: 4),
            WitnessCSV.fmt(level, decimals: 4),
            WitnessCSV.fmt(headroom, decimals: 4),
        ])
    }

    func setPracticalLightActive(_ active: Bool, preset: String) {
        if active == store.isRideActive {
            if !active { return }
            if let b = activeBundle {
                if b.practicalLightUsed && b.practicalLightPreset == preset { return }
            } else {
                return
            }
        }
        store.isRideActive = active
        if !active { store.rideDoorsOpen = false }
        if let b = activeBundle {
            let now = ClockSync.hostTimeNow()
            if active {
                b.practicalLightUsed = true
                b.practicalLightPreset = preset
                if b.practicalLightStartHost == nil { b.practicalLightStartHost = now }
                b.eventsWriter?.appendRow([WitnessCSV.fmt(now), "cue", "practical_light_on", preset])
            } else if b.practicalLightUsed {
                b.practicalLightEndHost = now
                writePracticalLightJSON(into: b)
                b.eventsWriter?.appendRow([WitnessCSV.fmt(now), "cue", "practical_light_off", preset])
            }
        }
    }

    // MARK: - LUT Library

    func refreshLUTs() {
        lutRefreshGeneration &+= 1
        let gen = lutRefreshGeneration
        let lib = lutLibrary
        Task.detached(priority: .utility) { [weak self] in
            let items = lib.list()
            await MainActor.run { [weak self] in
                guard let self, self.lutRefreshGeneration == gen else { return }
                self.store.luts = items
            }
        }
    }

    private func refreshLUTsAsync() async {
        lutRefreshGeneration &+= 1
        let gen = lutRefreshGeneration
        let lib = lutLibrary
        let items = await Task.detached(priority: .utility) {
            lib.list()
        }.value
        if lutRefreshGeneration == gen {
            store.luts = items
        }
    }

    func importLUT(from url: URL) async throws -> LUTItem {
        let lib = lutLibrary
        let item = try await Task.detached(priority: .userInitiated) {
            try lib.importLUT(from: url)
        }.value
        await refreshLUTsAsync()
        return item
    }

    func deleteLUT(_ item: LUTItem) {
        lutLibrary.delete(item)
        if store.setup.screen.customLUT == item.filename {
            selectLUT(filename: nil)
        }
        refreshLUTs()
    }

    private func loadAndApplyLUTAsync(filename: String, updateLook: Bool) {
        lutLoadGeneration &+= 1
        let gen = lutLoadGeneration
        if filename.isEmpty {
            store.frameHub.setMonitorLUT(nil)
            if updateLook {
                suppressApplySetup = true
                store.updateSetup { s in
                    s.screen.customLUT = ""
                    if s.screen.look == .customLUT { s.screen.look = .rec709 }
                }
                suppressApplySetup = false
            }
            return
        }
        let lib = lutLibrary
        let source = LUTLibrary.resolve(filename: filename)
        let space = monitorSpace
        Task.detached(priority: .userInitiated) { [weak self] in
            let lut: CubeLUT? = switch source {
            case .builtIn(let look): look.cube(for: space)
            case .imported(let file): lib.load(filename: file)
            case .missing: nil
            }
            await MainActor.run { [weak self] in
                guard let self, self.lutLoadGeneration == gen else { return }
                if !updateLook && self.store.setup.screen.customLUT != filename { return }
                self.store.frameHub.setMonitorLUT(lut, source: source)
                if updateLook {
                    self.suppressApplySetup = true
                    self.store.updateSetup { s in
                        s.screen.customLUT = lut != nil ? filename : ""
                        if lut != nil {
                            s.screen.look = .customLUT
                        } else if s.screen.look == .customLUT {
                            s.screen.look = .rec709
                        }
                    }
                    self.suppressApplySetup = false
                    if lut == nil {
                        self.store.showToast("Could not load LUT \(filename)")
                    }
                }
            }
        }
    }

    func selectLUT(filename: String?) {
        loadAndApplyLUTAsync(filename: filename ?? "", updateLook: true)
    }

    // MARK: - Library, Inspector & Media

    private func cleanupStateForRemovedBundle(id: String?, url: URL) {
        if let append = store.appendTarget, (id != nil && append.id == id) || Self.sameBundleURL(append.url, url) {
            store.appendTarget = nil
        }
        if let banner = store.postTakeBanner,
           (id != nil && banner.recording.id == id) || Self.sameBundleURL(banner.recording.url, url) {
            store.postTakeBanner = nil
        }
        if let id {
            manifestGenerations[id] = (manifestGenerations[id] ?? 0) &+ 1
            store.manifestProgress.removeValue(forKey: id)
        }
        if let expURL = exportBundleURL, Self.sameBundleURL(expURL, url) {
            cancelExport()
        }
        autoSaveQueue.removeAll { (id != nil && $0.id == id) || Self.sameBundleURL($0.url, url) }
        if let cur = autoSaveCurrent, (id != nil && cur.id == id) || Self.sameBundleURL(cur.url, url) {
            autoSaveGeneration &+= 1
            autoSaveTask?.cancel()
            autoSaveTask = nil
            autoSaveCurrent = nil
            autoSaveDidSaveCurrent = false
            store.autoSaveProgress = nil
            pumpAutoSaveQueue()
        }
    }

    private func pruneMissingBundleState(knownRecordings: [RecordingBundle]? = nil) {
        let fm = FileManager.default
        if let append = store.appendTarget, !fm.fileExists(atPath: append.url.path) {
            cleanupStateForRemovedBundle(id: append.id, url: append.url)
        }
        if let banner = store.postTakeBanner, !fm.fileExists(atPath: banner.recording.url.path) {
            store.postTakeBanner = nil
        }
        if let expURL = exportBundleURL, !fm.fileExists(atPath: expURL.path) {
            cancelExport()
        }
        autoSaveQueue.removeAll { !fm.fileExists(atPath: $0.url.path) }
        if let cur = autoSaveCurrent, !fm.fileExists(atPath: cur.url.path) {
            cleanupStateForRemovedBundle(id: cur.id, url: cur.url)
        }
        if let knownRecordings {
            let validIDs = Set(knownRecordings.map(\.id))
            for key in Array(store.manifestProgress.keys) where !validIDs.contains(key) {
                manifestGenerations[key] = (manifestGenerations[key] ?? 0) &+ 1
                store.manifestProgress.removeValue(forKey: key)
            }
        }
    }

    func refreshLibrary() async {
        libraryRefreshGeneration &+= 1
        let gen = libraryRefreshGeneration
        store.isLoadingLibrary = true
        _ = await projectState.write?.result
        let roots = storage.connectedRoots()
        let list = await BundleLibrary.scan(roots: roots, excluding: activeBundle?.url)
        guard libraryRefreshGeneration == gen else { return }
        let projects = await readProjectFiles()
        guard libraryRefreshGeneration == gen else { return }
        store.recordings = list
        rebuildProjectSummaries(projects: projects)
        restoreActiveProjectIfNeeded()
        store.isLoadingLibrary = false
        pruneMissingBundleState(knownRecordings: list)
        if let first = list.first {
            if isBackgrounded || AppForegroundGate.isBackgrounded {
                needsThumbnailRefresh = true
            } else {
                let thumb = await VideoDeveloper.shared.loadThumbnail(for: first, maxSize: 160)
                guard libraryRefreshGeneration == gen else { return }
                if !isBackgrounded, !AppForegroundGate.isBackgrounded {
                    if store.recordings.first?.id == first.id {
                        store.latestThumbnail = thumb
                        store.didLoadLibrary = true
                        needsThumbnailRefresh = false
                    }
                } else {
                    needsThumbnailRefresh = true
                }
            }
        } else {
            store.latestThumbnail = nil
            store.didLoadLibrary = true
            needsThumbnailRefresh = false
        }
    }

    func importExternalBundle(from url: URL) async -> RecordingBundle? {
        let imported = await BundleLibrary.importExternalBundle(from: url, into: storage.internalRoot)
        if imported != nil { await refreshLibrary() }
        return imported
    }

    func deleteRecording(_ bundle: RecordingBundle) async {
        if await removeRecording(bundle) { await refreshLibrary() }
    }

    /// Project deletion shares the capture guards and does one library refresh for the whole group.
    func removeRecording(_ bundle: RecordingBundle) async -> Bool {
        if let ab = activeBundle, Self.sameBundleURL(ab.url, bundle.url) {
            store.showToast("Stop recording before deleting this take")
            return false
        }
        let normPath = Self.normalizedPath(bundle.url)
        let isLiveSideCapture = finalizingBundlePaths.contains(normPath)
            || recoveringBundlePaths.contains(normPath)
            || sideCaptureJournals[normPath] != nil
            || [activeAudioTargetBundleURL, activeHDRIBundleURL, activeObjectBundleURL, activeRoomPlanBundleURL]
                .compactMap { $0 }
                .contains { Self.sameBundleURL($0, bundle.url) }
        if isLiveSideCapture {
            store.showToast("Wait for capture to finish before deleting this take")
            return false
        }
        if let expURL = exportBundleURL, Self.sameBundleURL(expURL, bundle.url) {
            cancelExport()
        }
        let targetURL = bundle.url
        let deleteError: Error? = await Task.detached(priority: .userInitiated) {
            guard FileManager.default.fileExists(atPath: targetURL.path) else { return nil }
            do {
                try FileManager.default.removeItem(at: targetURL)
                return nil
            } catch {
                return error
            }
        }.value
        if let deleteError {
            AppLogger.error("library", "delete failed for \(bundle.name): \(deleteError.localizedDescription)")
            store.showToast("Could not delete \(bundle.name): \(deleteError.localizedDescription)")
            return false
        }
        cleanupStateForRemovedBundle(id: bundle.id, url: bundle.url)
        refreshStorageAfterChange()
        return true
    }

    func deleteEmptyRecordings() async -> Int {
        let eligible = store.recordings.filter { b in
            let p = Self.normalizedPath(b.url)
            if finalizingBundlePaths.contains(p) || recoveringBundlePaths.contains(p) || sideCaptureJournals[p] != nil {
                return false
            }
            if let ab = activeBundle, Self.sameBundleURL(ab.url, b.url) { return false }
            return true
        }
        let removed = await BundleLibrary.deleteEmpty(in: eligible)
        if removed > 0 {
            refreshStorageAfterChange()
            await refreshLibrary()
        }
        return removed
    }

    func toggleFlag(_ bundle: RecordingBundle) async {
        let next = await BundleLibrary.toggleFlag(bundle)
        if store.postTakeBanner?.recording.id == bundle.id {
            store.postTakeBanner?.recording.flagged = next
        }
        await refreshLibrary()
    }

    func updateRecordingNotes(_ bundle: RecordingBundle, notes: String, slate: SlateMetadata?) async {
        await BundleLibrary.updateNotes(bundle, notes: notes, slate: slate)
        await refreshLibrary()
    }

    func renameRecording(_ bundle: RecordingBundle, to title: String) async -> RecordingBundle? {
        guard await BundleLibrary.rename(bundle, to: title) else { return nil }
        await refreshLibrary()
        // A newer refresh may have replaced this one, so read the recording itself.
        return await BundleLibrary.readBundle(at: bundle.url, isExternal: bundle.isExternal)
    }

    func bundleFiles(for bundle: RecordingBundle) async -> [BundleFileGroup] {
        await BundleLibrary.fileGroups(for: bundle)
    }

    func exportAvailability(for bundle: RecordingBundle) async -> ExportAvailability {
        await BundleLibrary.exportAvailability(for: bundle)
    }

    func loadDetail(for bundle: RecordingBundle) async -> RecordingDetail? {
        await BundleLibrary.loadDetail(for: bundle)
    }

    func loadThumbnail(for bundle: RecordingBundle, maxSize: CGFloat) async -> UIImage? {
        guard !isBackgrounded, !AppForegroundGate.isBackgrounded else { return nil }
        return await VideoDeveloper.shared.loadThumbnail(for: bundle, maxSize: maxSize)
    }

    func loadMesh(for detail: RecordingDetail) async -> MeshData {
        await BundleLibrary.loadMesh(for: detail)
    }

    func loadDepthFrame(stream: DepthStreamRef, index: Int) async -> DepthFrameData? {
        await Task.detached(priority: .userInitiated) {
            DepthBufferReader.loadFrame(stream: stream, index: index)
        }.value
    }

    func loadWaveform(track: AudioTrackRef, buckets: Int) async -> WaveformData? {
        await WaveformAnalyzer.analyze(track: track, buckets: max(16, buckets))
    }

    func makePlaybackComposition(for video: VideoStreamRef, look: Setup.Screen.PreviewLook) async -> AVVideoComposition? {
        let lut: CubeLUT?
        if look == .customLUT, case .builtIn(let builtIn) = LUTLibrary.resolve(filename: store.setup.screen.customLUT) {
            lut = await Task.detached(priority: .userInitiated) { builtIn.cube(for: video.colorSpace) }.value
        } else {
            lut = look == .customLUT ? store.frameHub.currentLUT().0 : nil
        }
        return await VideoDeveloper.shared.makePlaybackComposition(for: video, look: look, lut: lut)
    }

    func verifyManifest(for bundle: RecordingBundle) async -> ManifestReport {
        let id = bundle.id
        let gen = (manifestGenerations[id] ?? 0) &+ 1
        manifestGenerations[id] = gen
        store.manifestProgress[id] = ManifestReport(state: .verifying)
        let rep = await ManifestEngine.verify(for: bundle.url) { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self, self.manifestGenerations[id] == gen else { return }
                self.store.manifestProgress[id] = p
            }
        }
        if manifestGenerations[id] == gen {
            manifestGenerations[id] = gen &+ 1
            store.manifestProgress[id] = rep
        }
        return rep
    }

    func generateManifest(for bundle: RecordingBundle) async -> ManifestReport {
        let id = bundle.id
        let gen = (manifestGenerations[id] ?? 0) &+ 1
        manifestGenerations[id] = gen
        store.manifestProgress[id] = ManifestReport(state: .verifying)
        let rep = await ManifestEngine.generate(for: bundle.url) { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self, self.manifestGenerations[id] == gen else { return }
                self.store.manifestProgress[id] = p
            }
        }
        if manifestGenerations[id] == gen {
            manifestGenerations[id] = gen &+ 1
            store.manifestProgress[id] = rep
        }
        await refreshLibrary()
        return rep
    }

    // MARK: - Export, Storage & Offload

    func startExport(bundle: RecordingBundle, format: ExportFormat, options: ExportOptions) {
        exportTask?.cancel()
        if let targetID = options.copyToStorageTargetID, format == .witnessBundle {
            copyBundleToStorage(bundle: bundle, targetID: targetID)
            return
        }
        exportGeneration &+= 1
        let gen = exportGeneration
        exportBundleURL = bundle.url
        exportTargetID = nil
        store.exportProgress = ExportProgress(format: format, fraction: 0.02, label: "Preparing…")
        let lut = store.frameHub.currentLUT().0

        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.exportGeneration == gen {
                    self.exportTask = nil
                    self.exportBundleURL = nil
                    self.exportTargetID = nil
                }
            }
            let outDir = VideoExporter.cacheDirectory()
            try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let safeStem = bundle.name.replacingOccurrences(of: "/", with: "-")
            let report: @Sendable (Double, String) -> Void = { [weak self] frac, label in
                Task { @MainActor [weak self] in
                    guard let self, self.exportGeneration == gen, self.store.exportProgress?.isDone != true else { return }
                    self.store.exportProgress = ExportProgress(format: format, fraction: min(0.99, max(0, frac)), label: label)
                }
            }
            let finish: @MainActor (ExportProgress) -> Void = { [weak self] progress in
                guard let self, self.exportGeneration == gen else { return }
                self.store.exportProgress = progress
            }
            do {
                switch format {
                case .witnessBundle:
                    var shared = bundle.url
                    if !options.includeLocation {
                        let source = bundle.url
                        let copy = Task.detached(priority: .userInitiated) { () throws -> URL? in
                            guard LocationScrubber.hasLocation(in: source) else { return nil }
                            return try Self.copyWithoutLocation(source, into: outDir, progress: report)
                        }
                        let cleaned = try await withTaskCancellationHandler {
                            try await copy.value
                        } onCancel: {
                            copy.cancel()
                        }
                        shared = cleaned ?? shared
                    }
                    try Task.checkCancellation()
                    finish(ExportProgress(format: format, fraction: 1, label: "Ready to share", outputURL: shared, isDone: true))

                case .rawZip, .blenderZip, .afterEffectsZip, .premiereZip, .houdiniZip,
                     .resolveZip, .finalCutZip, .openUSDZip, .nukeZip:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle) else { throw VideoDeveloperError.unreadable }
                    try Task.checkCancellation()
                    // Raw Data streams the files as they are, so it never needs the mesh in memory.
                    let mesh = format == .rawZip ? MeshData() : await BundleLibrary.loadMesh(for: detail)
                    try Task.checkCancellation()
                    let zip = try await AppPackExporter.export(
                        format, bundle: bundle, detail: detail, mesh: mesh,
                        options: options, outputDir: outDir, progress: report
                    )
                    finish(ExportProgress(format: format, fraction: 1, label: "\(format.label) ready", outputURL: zip, isDone: true))

                case .floorPlanPDF, .floorPlanSVG:
                    report(0.2, "Drawing floor plan…")
                    var plan = await Task.detached(priority: .userInitiated) {
                        BundleLibrary.measuredPlan(in: bundle.url)
                    }.value
                    if plan == nil, let detail = await BundleLibrary.loadDetail(for: bundle) {
                        let mesh = await BundleLibrary.loadMesh(for: detail)
                        plan = await Task.detached(priority: .userInitiated) { FloorPlanExporter.slice(mesh) }.value
                    }
                    try Task.checkCancellation()
                    guard let plan else { throw Self.exportError("This recording has no room to draw.") }
                    let title = bundle.displayTitle(for: self.store.setupMode)
                    let isPDF = format == .floorPlanPDF
                    let out = try await Self.writeExport(to: outDir.appending(path: "\(safeStem)-floor-plan.\(isPDF ? "pdf" : "svg")")) {
                        isPDF ? FloorPlanExporter.pdf(plan, title: title) : FloorPlanExporter.svg(plan, title: title)
                    }
                    finish(ExportProgress(format: format, fraction: 1, label: plan.isSlice ? "LiDAR slice ready" : "Floor plan ready", outputURL: out, isDone: true))

                case .setReportPDF, .setReportCSV:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle) else { throw VideoDeveloperError.unreadable }
                    report(0.4, "Writing set report…")
                    let isPDF = format == .setReportPDF
                    let includeLocation = options.includeLocation
                    let out = try await Self.writeExport(to: outDir.appending(path: "\(safeStem)-set-report.\(isPDF ? "pdf" : "csv")")) {
                        let sheet = try SetReport.make(bundle: bundle, detail: detail, includeLocation: includeLocation)
                        return isPDF ? sheet.pdf() : sheet.csv()
                    }
                    try Task.checkCancellation()
                    finish(ExportProgress(format: format, fraction: 1, label: "Set report ready", outputURL: out, isDone: true))

                case .liveLinkFaceCSV:
                    report(0.2, "Writing face animation…")
                    let out = try await Self.writeExport(to: outDir.appending(path: "\(safeStem)-livelink-face.csv")) {
                        guard let faceCSV = BundleLibrary.faceCSV(in: bundle.url) else {
                            throw Self.exportError("This recording has no face capture.")
                        }
                        let info = SafeJSON.readDictionary(from: bundle.url.appending(path: "info.json"))
                        return try AppPackExporter.liveLinkFaceCSV(
                            faceCSV: faceCSV,
                            clockOffsetToUnix: (info?["clock_offset_to_unix"] as? NSNumber)?.doubleValue ?? 0,
                            fps: BundleLibrary.faceFPS(of: faceCSV)
                        )
                    }
                    try Task.checkCancellation()
                    finish(ExportProgress(format: format, fraction: 1, label: "Face animation ready", outputURL: out, isDone: true))

                case .photosRec709, .photosAgX:
                    guard let vURL = bundle.primaryVideoURL else { throw VideoDeveloperError.unreadable }
                    let look: Setup.Screen.PreviewLook = format == .photosAgX ? .agx : .rec709
                    let mp4 = try await VideoExporter.exportSDR(
                        from: vURL, bundleID: safeStem, colorHint: bundle.primaryColorSpace,
                        look: look, lut: lut, creationDate: bundle.date
                    ) { p in report(p * 0.9, "Preparing video…") }
                    try Task.checkCancellation()
                    report(0.95, "Saving to Photos…")
                    try await VideoExporter.saveToPhotos(videoURL: mp4)
                    finish(ExportProgress(format: format, fraction: 1, label: "Saved to Photos", outputURL: mp4, savedToPhotos: true, isDone: true))

                case .photosHDR:
                    guard let vURL = bundle.primaryVideoURL else { throw VideoDeveloperError.unreadable }
                    let out = try await VideoExporter.exportHDRPassthrough(from: vURL, bundleID: safeStem) { p in
                        report(p * 0.9, "Preparing HDR…")
                    }
                    try Task.checkCancellation()
                    report(0.95, "Saving to Photos…")
                    try await VideoExporter.saveToPhotos(videoURL: out)
                    finish(ExportProgress(format: format, fraction: 1, label: "Saved to Photos", outputURL: out, savedToPhotos: true, isDone: true))

                case .vfxPackZip:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle),
                          let vURL = bundle.primaryVideoURL else { throw VideoDeveloperError.unreadable }
                    let mp4 = try await VideoExporter.exportSDR(
                        from: vURL, bundleID: safeStem, colorHint: bundle.primaryColorSpace,
                        look: .rec709, lut: nil, creationDate: bundle.date
                    ) { p in report(p * 0.55, "Preparing video…") }
                    try Task.checkCancellation()
                    let mesh = await BundleLibrary.loadMesh(for: detail)
                    let zip = try await ParcelExporter.exportVFXPack(
                        bundle: bundle, detail: detail, mesh: mesh,
                        developedVideoURL: mp4, outputDir: outDir, includeLocation: options.includeLocation
                    ) { p, lbl in report(0.55 + p * 0.44, lbl) }
                    finish(ExportProgress(format: format, fraction: 1, label: "VFX Pack ready", outputURL: zip, isDone: true))

                case .meshUSDZ, .meshGLB, .meshPLY, .meshOBJ:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle) else { throw VideoDeveloperError.unreadable }
                    report(0.2, "Loading mesh…")
                    let mesh = await BundleLibrary.loadMesh(for: detail)
                    let out: URL = try await Task.detached(priority: .userInitiated) {
                        switch format {
                        case .meshUSDZ:
                            let u = outDir.appending(path: "\(safeStem).usdz")
                            if mesh.vertices.isEmpty || mesh.indices.isEmpty {
                                let fm = FileManager.default
                                let existingUSDZ = BundleLibrary.usdzCandidates
                                    .map { bundle.url.appending(path: $0) }
                                    .first { fm.fileExists(atPath: $0.path) }
                                if let existingUSDZ {
                                    if fm.fileExists(atPath: u.path) {
                                        try? fm.removeItem(at: u)
                                    }
                                    try fm.copyItem(at: existingUSDZ, to: u)
                                    return u
                                }
                            }
                            try USDZExporter.write(mesh, to: u); return u
                        case .meshGLB:
                            let u = outDir.appending(path: "\(safeStem).glb")
                            try GLBExporter.write(mesh, to: u, includeCameras: true); return u
                        case .meshPLY:
                            let u = outDir.appending(path: "\(safeStem).ply")
                            try PLYExporter.write(mesh, to: u, ascii: options.plyASCII); return u
                        default:
                            let u = outDir.appending(path: "\(safeStem).obj")
                            try OBJExporter.write(mesh, to: u, includeNormals: true, includeColors: mesh.hasColors, includeGroups: mesh.hasClasses); return u
                        }
                    }.value
                    finish(ExportProgress(format: format, fraction: 1, label: "Mesh ready", outputURL: out, isDone: true))

                case .colmap3DGS:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle) else { throw VideoDeveloperError.unreadable }
                    let mesh = await BundleLibrary.loadMesh(for: detail)
                    let out = try await COLMAPExporter.export(
                        bundleURL: bundle.url, detail: detail, mesh: mesh,
                        options: options, outputDir: outDir, progress: report
                    )
                    finish(ExportProgress(format: format, fraction: 1, label: "COLMAP pack ready", outputURL: out, isDone: true))

                case .hdriEXR:
                    let src = [bundle.url.appending(path: "hdri/env.exr"), bundle.url.appending(path: "hdri/probe.exr")]
                        .first { FileManager.default.fileExists(atPath: $0.path) }
                    guard let src else { throw NSError(domain: "WitnessExport", code: 404, userInfo: [NSLocalizedDescriptionKey: "No .exr HDRI in this bundle."]) }
                    finish(ExportProgress(format: format, fraction: 1, label: "EXR ready", outputURL: src, isDone: true))

                case .hdriHDR:
                    let src = [bundle.url.appending(path: "hdri/env.hdr"), bundle.url.appending(path: "hdri/probe.hdr")]
                        .first { FileManager.default.fileExists(atPath: $0.path) }
                    guard let src else { throw NSError(domain: "WitnessExport", code: 404, userInfo: [NSLocalizedDescriptionKey: "No .hdr HDRI in this bundle."]) }
                    finish(ExportProgress(format: format, fraction: 1, label: "HDR ready", outputURL: src, isDone: true))

                case .audioStems:
                    guard let detail = await BundleLibrary.loadDetail(for: bundle) else { throw VideoDeveloperError.unreadable }
                    let zip = try await ParcelExporter.exportAudioStems(bundle: bundle, detail: detail, outputDir: outDir, progress: report)
                    finish(ExportProgress(format: format, fraction: 1, label: "Audio stems ready", outputURL: zip, isDone: true))
                }
            } catch is CancellationError {
                if self.exportGeneration == gen {
                    self.store.exportProgress = nil
                }
            } catch {
                finish(ExportProgress(format: format, fraction: 0, label: "Failed", errorMessage: error.localizedDescription, isDone: true))
            }
        }
    }

    private nonisolated static func exportError(_ message: String) -> NSError {
        NSError(domain: "WitnessExport", code: 404, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Builds a small export off the main thread and writes it in one step.
    private nonisolated static func writeExport(to url: URL, make: @escaping @Sendable () throws -> Data) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let data = try make()
            guard !data.isEmpty else { throw exportError("This export came out empty.") }
            try data.write(to: url, options: .atomic)
            return url
        }.value
    }

    /// Copies a recording with its coordinates removed. The files are clones, so on this iPhone the copy takes
    /// almost no space, and the recording itself is only read.
    private nonisolated static func copyWithoutLocation(
        _ source: URL,
        into outDir: URL,
        progress: @Sendable (Double, String) -> Void
    ) throws -> URL {
        let fm = FileManager.default
        var files = try ManifestEngine.eligibleFiles(in: source)
        let edits = try LocationScrubber.edits(for: source)
        // Earlier copies go first. Each export has its own folder, so a cancelled one can't delete the next.
        let shelf = outDir.appending(path: "Without Location", directoryHint: .isDirectory)
        try? fm.removeItem(at: shelf)
        let holder = shelf.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let copy = holder.appending(path: source.lastPathComponent, directoryHint: .isDirectory)
        do {
            let manifest = source.appending(path: ManifestEngine.filename)
            if BundleFile.isRegular(manifest) {
                files.append((relPath: ManifestEngine.filename, url: manifest, size: nil))
            }
            let total = Double(max(1, files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }))
            var done: Int64 = 0
            for file in files where !edits.omitting.contains(file.relPath) {
                try Task.checkCancellation()
                let target = copy.appending(path: file.relPath)
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = edits.replacing[file.relPath] {
                    try data.write(to: target, options: .atomic)
                } else {
                    try fm.copyItem(at: file.url, to: target)
                }
                done += file.size ?? 0
                progress(Double(done) / total, "Removing location…")
            }
            return copy
        } catch {
            try? fm.removeItem(at: holder)
            throw error
        }
    }

    func cancelExport() {
        exportGeneration &+= 1
        exportTask?.cancel()
        exportTask = nil
        exportBundleURL = nil
        exportTargetID = nil
        store.exportProgress = nil
    }

    func copyBundleToStorage(bundle: RecordingBundle, targetID: String) {
        exportTask?.cancel()
        exportGeneration &+= 1
        let gen = exportGeneration
        exportBundleURL = bundle.url
        exportTargetID = targetID
        store.exportProgress = ExportProgress(format: .witnessBundle, fraction: 0.01, label: "Copying…")
        exportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.exportGeneration == gen {
                    self.exportTask = nil
                    self.exportBundleURL = nil
                    self.exportTargetID = nil
                }
            }
            do {
                let dst = try await self.storage.copyBundle(bundle.url, to: targetID) { [weak self] frac, label in
                    Task { @MainActor [weak self] in
                        guard let self, self.exportGeneration == gen, self.store.exportProgress?.isDone != true else { return }
                        self.store.exportProgress = ExportProgress(format: .witnessBundle, fraction: frac, label: label)
                    }
                }
                if self.exportGeneration == gen {
                    self.store.exportProgress = ExportProgress(format: .witnessBundle, fraction: 1, label: "Copied and verified", outputURL: dst, isDone: true)
                }
                await self.refreshLibrary()
            } catch is CancellationError {
                if self.exportGeneration == gen {
                    self.store.exportProgress = nil
                }
            } catch {
                if self.exportGeneration == gen {
                    self.store.exportProgress = ExportProgress(format: .witnessBundle, fraction: 0, label: "Copy failed", errorMessage: error.localizedDescription, isDone: true)
                }
            }
        }
    }

    /// Invalidate any work started before the event. The target scan also supplies
    /// the exact idle internal reading; an open bundle or SSD needs its own URL.
    private func refreshStorageAfterChange() {
        storageInvalidatedAt = ClockSync.hostTimeNow()
        refreshStorageTargets()
        if activeBundle != nil || cachedActiveStorageInfo().isExternal {
            updateStorageTelemetry(force: true)
        }
    }

    func refreshStorageTargets() {
        if storageRefreshTask != nil {
            storageRefreshPending = true
            return
        }
        let sm = storage
        storageRefreshTask = Task { @MainActor [weak self] in
            defer {
                if let self {
                    self.storageRefreshTask = nil
                    if self.storageRefreshPending {
                        self.storageRefreshPending = false
                        self.refreshStorageTargets()
                    }
                }
            }
            let result = await Task.detached(priority: .userInitiated) {
                sm.refreshTargetsAndCapacity()
            }.value
            guard let self else { return }
            let previousURL = self.cachedActiveStorageInfo().url
            self.store.storageTargets = result.targets
            if self.activeBundle == nil {
                let target = self.cachedActiveStorageInfo()
                if !target.isExternal {
                    self.publishStorageCapacity(result.internalCapacity, path: Self.normalizedPath(target.url))
                } else if target.url != previousURL {
                    self.updateStorageTelemetry(force: true)
                }
            }
        }
    }

    func addExternalStorageFolder(_ url: URL) async throws {
        let sm = storage
        let target = try await Task.detached(priority: .userInitiated) {
            try sm.addExternalFolder(url)
        }.value
        refreshStorageTargets()
        store.updateSetup { $0.files.storageTargetID = target.id }
        if let rootURL = target.url {
            await runOrphanRecovery(in: [rootURL], refreshLibraryIfRecovered: false)
        }
        await refreshLibrary()
    }

    nonisolated private static func isPath(_ path: String, insideFolder folderPath: String) -> Bool {
        if path == folderPath { return true }
        let prefix = folderPath.hasSuffix("/") ? folderPath : folderPath + "/"
        return path.hasPrefix(prefix)
    }

    func removeExternalStorageFolder(id: String) {
        if exportTargetID == id {
            store.showToast("Wait for the copy to finish before removing this drive")
            return
        }
        if let folderURL = store.storageTargets.first(where: { $0.id == id })?.url {
            let folderPath = Self.normalizedPath(folderURL)
            let activeURLs: [URL?] = [
                activeBundle?.url,
                activeAudioTargetBundleURL,
                activeHDRIBundleURL,
                activeObjectBundleURL,
                activeRoomPlanBundleURL,
                exportBundleURL,
                autoSaveCurrent?.url,
            ]
            let hasActiveURL = activeURLs.compactMap { $0 }.contains {
                Self.isPath(Self.normalizedPath($0), insideFolder: folderPath)
            }
            let hasActivePath = finalizingBundlePaths.contains(where: { Self.isPath($0, insideFolder: folderPath) })
                || recoveringBundlePaths.contains(where: { Self.isPath($0, insideFolder: folderPath) })
                || sideCaptureJournals.keys.contains(where: { Self.isPath($0, insideFolder: folderPath) })
            if hasActiveURL || hasActivePath {
                store.showToast("Finish recording or exporting before removing this drive")
                return
            }
            if let append = store.appendTarget, Self.isPath(Self.normalizedPath(append.url), insideFolder: folderPath) {
                store.appendTarget = nil
            }
            if let banner = store.postTakeBanner, Self.isPath(Self.normalizedPath(banner.recording.url), insideFolder: folderPath) {
                store.postTakeBanner = nil
            }
            autoSaveQueue.removeAll { Self.isPath(Self.normalizedPath($0.url), insideFolder: folderPath) }
            scannedRecoveryRootPaths.remove(folderPath)
        }
        storage.removeExternalFolder(id: id)
        if store.setup.files.storageTargetID == id {
            store.updateSetup { $0.files.storageTargetID = StorageManager.internalID }
        }
        refreshStorageTargets()
        Task { @MainActor [weak self] in
            await self?.refreshLibrary()
        }
    }

    func selectStorageTarget(id: String) {
        guard !store.phase.isActivelyRecording, !isAudioToolActive else {
            store.showToast("Stop recording before switching storage")
            return
        }
        guard let t = store.storageTargets.first(where: { $0.id == id }), t.url != nil, t.isConnected else {
            store.showToast("Choose a connected folder on this drive first")
            return
        }
        store.updateSetup { $0.files.storageTargetID = id }
        updateSlowTelemetry()
    }

    func benchmarkStorageTarget(id: String) async -> Double? {
        do {
            let mbps = try await storage.benchmark(targetID: id)
            refreshStorageTargets()
            return mbps
        } catch {
            store.showToast(error.localizedDescription)
            return nil
        }
    }

    func setOffloadServer(enabled: Bool, requirePIN: Bool) {
        offloadDesiredEnabled = enabled
        offloadDesiredRequirePIN = requirePIN
        offloadStopTask?.cancel()
        offloadStopTask = nil
        if !enabled {
            offloadResumeConfig = nil
            offloadGeneration &+= 1
            offloadStartTask?.cancel()
            offloadStartTask = nil
            offloadServer.stop()
            store.offload = offloadServer.status
            return
        }
        startOffloadServer(requirePIN: requirePIN, pin: nil)
    }

    private func startOffloadServer(requirePIN: Bool, pin: String?) {
        offloadGeneration &+= 1
        let gen = offloadGeneration
        offloadStartTask?.cancel()
        offloadStartTask = nil
        if isBackgrounded || AppForegroundGate.isBackgrounded {
            offloadResumeConfig = (requirePIN: requirePIN, pin: pin)
            return
        }
        offloadStartTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.offloadGeneration == gen {
                    self.offloadStartTask = nil
                }
            }
            guard self.offloadGeneration == gen, self.offloadDesiredEnabled, !self.isBackgrounded, !Task.isCancelled else {
                return
            }
            do {
                let st = try await self.offloadServer.start(port: 0, requirePIN: requirePIN, pin: pin)
                guard self.offloadGeneration == gen, self.offloadDesiredEnabled, !self.isBackgrounded, !Task.isCancelled else {
                    if !self.offloadDesiredEnabled || self.isBackgrounded {
                        self.offloadServer.stop()
                        self.store.offload = self.offloadServer.status
                    }
                    return
                }
                self.store.offload = st
            } catch let err as OffloadError where err == .cancelled {
                if !self.offloadDesiredEnabled || self.isBackgrounded {
                    self.offloadServer.stop()
                    self.store.offload = self.offloadServer.status
                }
            } catch is CancellationError {
                if !self.offloadDesiredEnabled || self.isBackgrounded {
                    self.offloadServer.stop()
                    self.store.offload = self.offloadServer.status
                }
            } catch {
                guard self.offloadGeneration == gen else { return }
                var st = OffloadStatus()
                st.errorMessage = error.localizedDescription
                self.store.offload = st
            }
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    func seedDemoBundlesIfNeeded(force: Bool) async {
        await DemoBundleSeeder.shared.seedIfNeeded(in: storage.internalRoot, force: force, onlyWhenEmpty: false)
        await DemoBundleSeeder.shared.seedDemoScriptsIfNeeded(in: storage.internalRoot, includeScriptTakes: true, force: force)
        await refreshScripts()
        await refreshLibrary()
    }
    #endif

    // MARK: - Auto-Save-to-Photos Queue (pauses during recording!)

    private func enqueueAutoSave(_ bundle: RecordingBundle) {
        guard autoSaveCurrent?.id != bundle.id,
              !autoSaveQueue.contains(where: { $0.id == bundle.id }) else { return }
        autoSaveQueue.append(bundle)
        pumpAutoSaveQueue()
    }

    private func pauseAutoSaveForRecording() {
        guard let task = autoSaveTask else { return }
        autoSaveGeneration &+= 1
        task.cancel()
        autoSaveTask = nil
        if let cur = autoSaveCurrent, !autoSaveDidSaveCurrent,
           !autoSaveQueue.contains(where: { $0.id == cur.id }) {
            autoSaveQueue.insert(cur, at: 0)
        }
        autoSaveCurrent = nil
        autoSaveDidSaveCurrent = false
        store.autoSaveProgress = nil
    }

    private func pumpAutoSaveQueue() {
        guard autoSaveTask == nil,
              !store.phase.isActivelyRecording,
              !store.phase.isWaiting,
              !isBackgrounded,
              !AppForegroundGate.isBackgrounded,
              !autoSaveQueue.isEmpty else {
            if autoSaveQueue.isEmpty && autoSaveTask == nil { store.autoSaveProgress = nil }
            return
        }
        let next = autoSaveQueue.removeFirst()
        autoSaveGeneration &+= 1
        let gen = autoSaveGeneration
        autoSaveCurrent = next
        autoSaveDidSaveCurrent = false
        store.autoSaveProgress = 0.01
        autoSaveTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.autoSaveGeneration == gen {
                    self.autoSaveTask = nil
                    self.autoSaveCurrent = nil
                    self.autoSaveDidSaveCurrent = false
                    if self.autoSaveQueue.isEmpty { self.store.autoSaveProgress = nil }
                    else { self.pumpAutoSaveQueue() }
                }
            }
            guard let vURL = next.primaryVideoURL, FileManager.default.fileExists(atPath: vURL.path) else { return }
            #if !targetEnvironment(simulator)
            var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if status == .notDetermined {
                status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                self.refreshPermissions()
                guard self.autoSaveGeneration == gen, !Task.isCancelled,
                      !self.isBackgrounded, !AppForegroundGate.isBackgrounded else { return }
            }
            if status != .authorized && status != .limited {
                self.refreshPermissions()
                if !self.didWarnAutoSavePhotosDenied && !self.isBackgrounded {
                    self.didWarnAutoSavePhotosDenied = true
                    self.store.showToast("Allow Photos access in Settings to auto-save takes")
                }
                AppLogger.warn("autosave", "skipping \(next.name): Photos permission denied")
                return
            }
            self.didWarnAutoSavePhotosDenied = false
            #endif
            do {
                let mp4 = try await VideoExporter.exportSDR(
                    from: vURL, bundleID: next.name, colorHint: next.primaryColorSpace,
                    look: .rec709, lut: nil, creationDate: next.date
                ) { [weak self] p in
                    Task { @MainActor [weak self] in
                        guard let self, self.autoSaveGeneration == gen else { return }
                        self.store.autoSaveProgress = min(0.95, max(0.01, p * 0.95))
                    }
                }
                try Task.checkCancellation()
                guard self.autoSaveGeneration == gen else { return }
                try await VideoExporter.saveToPhotos(videoURL: mp4)
                if self.autoSaveGeneration == gen {
                    self.autoSaveDidSaveCurrent = true
                    self.store.autoSaveProgress = 1.0
                } else {
                    // Already persisted before cancellation took effect; drop any re-queued duplicate.
                    self.autoSaveQueue.removeAll { $0.id == next.id }
                }
                AppLogger.info("autosave", "saved \(next.name) to Photos")
            } catch is CancellationError {
                // Re-queued by `pauseAutoSaveForRecording()` if not yet saved.
            } catch let err as VideoDeveloperError where err == .photosDenied {
                self.refreshPermissions()
                if !self.didWarnAutoSavePhotosDenied && !self.isBackgrounded {
                    self.didWarnAutoSavePhotosDenied = true
                    self.store.showToast("Allow Photos access in Settings to auto-save takes")
                }
                AppLogger.warn("autosave", "Photos permission denied for \(next.name)")
            } catch {
                AppLogger.warn("autosave", "failed for \(next.name): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Telemetry & Auto-Stop

    private func startTimers() {
        fastTimer?.invalidate()
        slowTimer?.invalidate()
        fastTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateFastTelemetry() }
        }
        slowTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateSlowTelemetry(timer: true) }
        }
    }

    private func updateFastTelemetry() {
        let now = ClockSync.hostTimeNow()
        let tc = clockSync.timecodeStatus(fps: store.activeCamera.fps)
        store.telemetry.timecode = tc.formatted
        store.telemetry.timecodeLocked = tc.locked
        store.telemetry.timecodeSourceName = tc.sourceName
        store.telemetry.externalSyncActive = tc.externalSyncActive

        if store.phase == .recording || store.phase == .scanning, let b = activeBundle {
            let origin = store.phase == .recording
                ? (b.takeStartHost ?? b.startedHost)
                : (b.scanStartHost ?? b.startedHost)
            store.elapsedSeconds = max(0, now - origin)
        }
        #if !targetEnvironment(simulator)
        let m = store.meterHub.latestMotion()
        store.telemetry.pitchDeg = m.pitchDeg
        store.telemetry.rollDeg = m.rollDeg
        store.telemetry.yawDeg = m.yawDeg
        if let h = sensors.latestHeading, h.headingAccuracy >= 0 {
            store.telemetry.headingDeg = h.trueHeading >= 0 ? h.trueHeading : h.magneticHeading
        }
        store.audioSummary = store.meterHub.latestAudio()
        if store.isRecordingWildTrack {
            store.wildTrackElapsed = audioTools.wildTrackElapsed
        }
        #endif

        updateCoach(at: now)
        if store.offload.isRunning {
            store.offload = offloadServer.status
        }
    }

    private func updateCoach(at now: Double) {
        let canWelcome = store.isSessionReady && store.phase == .idle
            && (store.mode == .take || store.mode == .dual) && store.setup.what == .take
            && store.toolCapture == nil && !store.survey.active && !wantsPrevizFilm
            && !isScanFirstFlow && store.appendTarget == nil
        if !canWelcome, store.coachHint?.id == CoachEngine.Signal.pressToFilm.id {
            coach.reset()
            store.coachHint = nil
        }
        guard store.isSessionReady, store.phase == .idle || store.phase == .recording else { return }
        // Both engines also signal heat for work other than pausing a second movie.
        // Use the same cutoff as the AV writer, and only for a real two-camera take.
        let signal: CoachEngine.Signal? = {
            if store.phase == .recording, store.telemetry.exposureShifted { return .exposureShifted }
            if store.telemetry.lensSmudged { return .lensSmudged }
            if store.phase == .recording, activePartKind == "take_av", !wantsPrevizFilm,
               lastAppliedThermalShedLevel >= 2, case .avCapture = store.sessionOwner,
               store.hasSecondaryFeed, avCapture.isRecording, avCapture.hasSecondaryFeed { return .thermalWarm }
            return lastCoachSignal
        }()
        if welcomePending, canWelcome, completedTakeCount == 0 {
            welcomePending = false
            if signal == nil, store.coachHint == nil, let welcome = coach.showWelcomeIfNeeded(at: now) {
                store.coachHint = welcome
                return
            }
        }
        store.coachHint = coach.update(signal: signal, at: now)
    }

    @discardableResult
    private func updateStorageTelemetry(force: Bool = false, coalesce: Bool = false) -> StorageManager.CapacitySample {
        // Read the cached storage target on @MainActor (never resolve SSD bookmarks synchronously at 1 Hz).
        let cachedTarget = cachedActiveStorageInfo()
        let sampleURL: URL
        let activeExternalURL: URL?
        if let b = activeBundle {
            sampleURL = b.url
            activeExternalURL = b.isExternal ? b.url : nil
            store.telemetry.storageIsExternal = b.isExternal
            if b.isExternal {
                let bPath = Self.normalizedPath(b.url)
                let matchName = store.storageTargets.first { t in
                    guard let u = t.url else { return false }
                    return Self.isPath(bPath, insideFolder: Self.normalizedPath(u))
                }?.name
                store.telemetry.storageName = matchName ?? "External drive"
            } else {
                store.telemetry.storageName = "iPhone"
            }
        } else {
            sampleURL = cachedTarget.url
            activeExternalURL = nil
            store.telemetry.storageIsExternal = cachedTarget.isExternal
            store.telemetry.storageName = cachedTarget.name
        }

        let samplePath = Self.normalizedPath(sampleURL)
        let cached = cachedStorageCapacity.flatMap { entry -> StorageManager.CapacitySample? in
            // A newly created take can use the exact preflight of its containing folder.
            if entry.path == samplePath || (activeBundle != nil && Self.isPath(samplePath, insideFolder: entry.path)) {
                return entry.sample
            }
            return nil
        }
        let cap = cached ?? StorageManager.CapacitySample(
            free: cachedTarget.freeBytes, total: cachedTarget.totalBytes, source: .fallback
        )
        store.telemetry.freeBytes = cap.free
        store.telemetry.totalBytes = cap.total

        // One read at a time. A burst of invalidations requests a single follow-up.
        let requestedAt = ClockSync.hostTimeNow()
        if force { storageInvalidatedAt = requestedAt }
        guard !isSamplingStorageTelemetry else { return cap }
        let external = store.telemetry.storageIsExternal
        let policy = storageCapacityPolicy
        let rateChanged = cap.estimatedStandard.map { !policy.allowsEstimate(free: cap.free, standard: $0) } ?? false
        let needsExact = force || external || rateChanged || cap.sampledAt < storageInvalidatedAt
        if coalesce && !needsExact {
            if let cached, requestedAt - cached.sampledAt < 0.75 { return cap }
            // Launch already has an internal volume read in flight. Timer ticks never wait for it.
            if cached == nil, activeBundle == nil, storageRefreshTask != nil { return cap }
        }

        let previous = needsExact ? nil : cached
        isSamplingStorageTelemetry = true
        // A stop requests one last reading. Its cleanup can keep the backend alive past the store.
        Task.detached(priority: .utility) { [weak self, weak store] in
            let fresh = StorageManager.telemetryCapacity(of: sampleURL, previous: previous, policy: policy)
            let externalMissing = activeExternalURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
            await MainActor.run { [weak self, weak store] in
                guard let self, store != nil else { return }
                self.isSamplingStorageTelemetry = false
                if externalMissing, let extURL = activeExternalURL,
                   let cur = self.activeBundle, cur.isExternal, Self.sameBundleURL(cur.url, extURL),
                   !self.isStopping {
                    Task { @MainActor [weak self, weak store] in
                        guard store != nil else { return }
                        await self?.stopActiveCaptureAndFinalize(reason: "External drive disconnected", forceCloseBundle: true)
                    }
                    return
                }
                let currentURL = self.activeBundle?.url ?? self.cachedActiveStorageInfo().url
                if requestedAt < self.storageInvalidatedAt || Self.normalizedPath(currentURL) != samplePath {
                    self.updateStorageTelemetry(force: true)
                    return
                }
                self.publishStorageCapacity(fresh, path: samplePath)
            }
        }
        return cap
    }

    private func publishStorageCapacity(_ sample: StorageManager.CapacitySample, path: String) {
        guard sample.sampledAt >= storageInvalidatedAt else { return }
        if let cached = cachedStorageCapacity, cached.path == path, cached.sample.sampledAt > sample.sampledAt { return }
        // The throughput task can raise the stop threshold while the volume read is in flight.
        if let standard = sample.estimatedStandard, !storageCapacityPolicy.allowsEstimate(free: sample.free, standard: standard) {
            updateStorageTelemetry(force: true)
            return
        }
        cachedStorageCapacity = (path, sample)
        store.telemetry.freeBytes = sample.free
        store.telemetry.totalBytes = sample.total
        updateRemainingSeconds(from: sample)
        evaluateThermalAndStorageAutoStop(thermal: ProcessInfo.processInfo.thermalState.rawValue, capacity: sample)
    }

    private func updateSlowTelemetry(timer: Bool = false, forceStorage: Bool = false) {
        let now = ClockSync.hostTimeNow()
        _ = clockSync.recordAnchorIfDue(force: false)

        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        store.telemetry.thermalLevel = thermal
        if thermal != lastThermalLevel {
            activeBundle?.eventsWriter?.appendRow([WitnessCSV.fmt(now), "thermal", "level_\(thermal)", "\(thermal)"])
            lastThermalLevel = thermal
        }

        let bat = UIDevice.current.batteryLevel
        store.telemetry.batteryLevel = bat >= 0 ? bat : 1.0
        store.telemetry.batteryCharging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full

        let eff = effectiveSetup()
        let estMBps = store.gear.estimatedMBps(eff, front: effectiveIsFront(for: eff))
        store.telemetry.estimatedMBps = estMBps
        let cap = updateStorageTelemetry(force: forceStorage, coalesce: !timer)

        #if !targetEnvironment(simulator)
        if #available(iOS 27.0, *), AVProVideoStorage.isSupported, let pvs = AVProVideoStorage.shared {
            store.telemetry.proVideoStorageRemainingBytes = Int64(max(0, pvs.remainingCapacity))
        }
        if case .avCapture = store.sessionOwner {
            let p = avCapture.latestPressure
            store.telemetry.pressureLevel = p.level
            store.telemetry.pressureFactors = p.factors
            store.telemetry.hardwareCost = p.hardwareCost
            store.telemetry.systemPressureCost = p.systemPressureCost
            store.telemetry.lensSmudged = p.lensSmudged
        } else if case .arWorld = store.sessionOwner {
            let p = arScan.latestPressure
            store.telemetry.pressureLevel = p.level
            store.telemetry.pressureFactors = p.factors
            store.telemetry.hardwareCost = 0
            store.telemetry.systemPressureCost = 0
            store.telemetry.lensSmudged = false
        } else {
            resetStaleTelemetryForOwner(store.sessionOwner)
        }
        #endif

        // Measure actual write throughput while recording (serialized off main thread, EMA-smoothed).
        if let b = activeBundle, store.phase.isActivelyRecording {
            if !isMeasuringBundleSize && (b.lastMeasuredTime == 0 || now - b.lastMeasuredTime >= 0.75) {
                isMeasuringBundleSize = true
                let bURL = b.url
                let bID = b.bundleID
                Task.detached(priority: .utility) { [weak self] in
                    let sz = Self.directorySize(bURL)
                    let sampleTime = ClockSync.hostTimeNow()
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.isMeasuringBundleSize = false
                        guard let cur = self.activeBundle, cur.bundleID == bID, Self.sameBundleURL(cur.url, bURL) else { return }
                        guard sampleTime > cur.lastMeasuredTime else { return }
                        if cur.lastMeasuredTime > 0 {
                            let dt = sampleTime - cur.lastMeasuredTime
                            guard dt >= 0.75 else { return }
                            let delta = max(Int64(0), sz - cur.lastMeasuredBytes)
                            let instant = Double(delta) / (dt * 1_000_000.0)
                            let prev = self.store.telemetry.writeSpeedMBps
                            let alpha = 0.3
                            self.store.telemetry.writeSpeedMBps = prev > 0 ? (prev * (1.0 - alpha) + instant * alpha) : instant
                        }
                        cur.lastMeasuredBytes = sz
                        cur.lastMeasuredTime = sampleTime
                    }
                }
            }
            b.journal?.record(.checkpoint, tHost: now, fields: ["free_bytes": cap.free, "thermal": thermal])
            #if !targetEnvironment(simulator)
            sensors.logTelemetry(store.telemetry, tHost: now)
            #endif
        } else {
            store.telemetry.writeSpeedMBps = 0
        }

        updateRemainingSeconds(from: cap)
        evaluateThermalAndStorageAutoStop(thermal: thermal, capacity: cap)
    }

    private func cachedActiveStorageInfo() -> (url: URL, isExternal: Bool, name: String, freeBytes: Int64, totalBytes: Int64) {
        let preferredID = store.setup.files.storageTargetID
        if preferredID != StorageManager.internalID,
           let t = store.storageTargets.first(where: { $0.id == preferredID }),
           t.kind == .externalFolder, t.isConnected, let u = t.url {
            return (u, true, t.name, t.freeBytes, t.totalBytes)
        }
        if let internalTarget = store.storageTargets.first(where: { $0.id == StorageManager.internalID }) {
            return (storage.internalRoot, false, internalTarget.name, internalTarget.freeBytes, internalTarget.totalBytes)
        }
        return (storage.internalRoot, false, "iPhone", store.telemetry.freeBytes, store.telemetry.totalBytes)
    }

    private func applyAVCaptureOpenResult(_ res: AVCaptureEngine.OpenResult, openSeq: UInt64?, requested: Setup) {
        if openSeq == nil { resetCoaching() }
        store.hasSecondaryFeed = res.hasSecondaryFeed
        if !res.hasSecondaryFeed { store.frameHub.clearSecondary() }
        // Compare the lead with the gear-fitted request, including the two-camera limits.
        let front = res.leadRole == "face"
        let lead = requested.lead(front: front)
        let chosen = requested[keyPath: lead]
        let running = res.effectiveSetup[keyPath: lead]
        let smaller = SafeNumber.multiply(running.width, running.height) < SafeNumber.multiply(chosen.width, chosen.height)
        let lighter = LighterSetup(
            secondCameraOff: requested[keyPath: requested.second(front: front)].on && !res.hasSecondaryFeed,
            format: smaller || running.fps < chosen.fps ? running.picture : nil,
            becauseOfHeat: res.steppedDownForPressure
        )
        store.lighterSetup = lighter.isEmpty ? nil : lighter
        if !lighter.isEmpty {
            AppLogger.info("capture", "lighter setup: second camera off=\(lighter.secondCameraOff), format=\(lighter.format ?? "unchanged"), heat=\(lighter.becauseOfHeat)")
        }
        store.activePreviewAspect = res.previewAspect
        store.telemetry.hardwareCost = res.hardwareCost
        store.telemetry.systemPressureCost = res.systemPressureCost
        store.telemetry.activeColor = res.activeColor
        var fallback = res.fallbackNote
        if res.effectiveSetup.depth && !res.hasFaceDepth
            && (res.leadRole == "face" || res.effectiveSetup.face.on)
            && store.gear.supportsFaceTracking
            && !(fallback?.localizedCaseInsensitiveContains("face depth") ?? false) {
            fallback = [fallback, "without face depth"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        if res.effectiveSetup.lidar && !res.hasRoomDepth
            && (res.leadRole == "room" || res.leadRole == "back" || res.effectiveSetup.room.on)
            && store.gear.supportsSceneReconstruction
            && !(fallback?.localizedCaseInsensitiveContains("LiDAR") ?? false) {
            fallback = [fallback, "without LiDAR"].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        }
        store.telemetry.activeFallbackNote = fallback
        store.updateDepthStepDown(res.requestedDepth.missing(
            hasRoomDepth: res.hasRoomDepth, hasFaceDepth: res.hasFaceDepth
        ))
        store.audioRoute = res.audioRoute
        store.focusLocked = res.aeafLocked
        store.reading.aeLocked = res.aeafLocked
        store.reading.afLocked = res.aeafLocked
        store.reading.awbLocked = res.awbLocked
        isAWBLockOn = res.awbLocked
        // An interruption can end (or begin) between the open snapshot and this main-actor hop.
        // Give a stopped open the same grace: a racing .recovering can still take over.
        // The live flags at expiry distinguish a stop from an ongoing interruption.
        let interrupted = avCapture.isInterrupted
        if interrupted || !avCapture.isRunning {
            if sessionTrouble == nil || (openSeq == nil && sessionTrouble == .recovering) {
                let trouble: CaptureTrouble = interrupted ? .interrupted(.unknown) : .stopped(detail: nil)
                handleEngineTrouble(trouble, from: .avCapture, seq: openSeq ?? sessionRequestSeq, fromOpen: true)
            }
        } else if openSeq == nil {
            interruptionEnded(from: .avCapture, seq: sessionRequestSeq)
        } else if case .interrupted = sessionTrouble {
            clearSessionTrouble()
        }
    }

    private func resetStaleTelemetryForOwner(_ owner: SessionOwner) {
        switch owner {
        case .avCapture:
            break
        case .arWorld:
            store.telemetry.hardwareCost = 0
            store.telemetry.systemPressureCost = 0
            store.telemetry.lensSmudged = false
            store.cameraControlFullscreen = false
        case .transitioning:
            store.telemetry.pressureLevel = "nominal"
            store.telemetry.pressureFactors = []
            store.telemetry.hardwareCost = 0
            store.telemetry.systemPressureCost = 0
            store.telemetry.lensSmudged = false
            store.cameraControlFullscreen = false
        default:
            store.telemetry.pressureLevel = "nominal"
            store.telemetry.pressureFactors = []
            store.telemetry.hardwareCost = 0
            store.telemetry.systemPressureCost = 0
            store.telemetry.lensSmudged = false
            store.cameraControlFullscreen = false
        }
    }

    private var storageBytesPerSecond: Double {
        let rate = store.phase.isActivelyRecording && store.telemetry.writeSpeedMBps > 1.0
            ? store.telemetry.writeSpeedMBps
            : max(0.5, store.telemetry.estimatedMBps)
        return rate * 1_000_000.0
    }

    private var storageCapacityPolicy: StorageManager.CapacityPolicy {
        let rate = storageBytesPerSecond
        return .init(bytesPerSecond: rate, stopBytes: Double(Self.storageFloorBytes) + Self.storageFloorSeconds * rate)
    }

    private func updateRemainingSeconds(from sample: StorageManager.CapacitySample) {
        let usableBytes = max(Int64(0), sample.free - Self.storageFloorBytes)
        store.telemetry.remainingSeconds = Double(usableBytes) / storageBytesPerSecond
        // Before the first volume read, the timer's fallback can contain the store's defaults.
        if case .fallback = sample.source { return }
        if !store.telemetry.isRemainingTimeKnown, store.didDiscoverGear, sample.total > 0 {
            store.telemetry.isRemainingTimeKnown = true
        }
    }

    private func isCurrentlySeriousHeat(thermal: Int) -> Bool {
        let pLevel = store.telemetry.pressureLevel.lowercased()
        return thermal >= ProcessInfo.ThermalState.serious.rawValue
            || pLevel == "serious" || pLevel == "critical" || pLevel == "shutdown"
    }

    private func syncThermalShedForActiveCapture() {
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let targetShed = isCurrentlySeriousHeat(thermal: thermal) ? 2 : 0
        lastAppliedThermalShedLevel = targetShed
        #if !targetEnvironment(simulator)
        avCapture.applyThermalShed(level: targetShed)
        arScan.applyThermalShed(level: targetShed)
        #endif
    }

    private func evaluateThermalAndStorageAutoStop(thermal: Int, capacity: StorageManager.CapacitySample) {
        // The target list can be stale while the first reading for a new path is in flight.
        let hasExactCapacity = capacity.canTriggerStorageStop
        let lowDisk = hasExactCapacity && capacity.free < Self.storageFloorBytes
        let pLevel = store.telemetry.pressureLevel.lowercased()
        let isCriticalHeat = thermal >= ProcessInfo.ThermalState.critical.rawValue
            || pLevel == "critical" || pLevel == "shutdown"
        let isSeriousHeat = isCurrentlySeriousHeat(thermal: thermal)
        if store.previzActive && (isSeriousHeat || lowDisk) {
            if isSeriousHeat { previz.useAVFallback = true }
            if canTransitionSession(allowCancelCountdown: true) {
                leavePreviz(resumeCamera: true)
                store.showToast(isSeriousHeat ? "iPhone is too hot for tracking" : "Storage nearly full")
            }
        }
        if store.phase.isActivelyRecording && !isStopping {
            if isCriticalHeat {
                Task { @MainActor [weak self] in
                    await self?.stopActiveCaptureAndFinalize(reason: "iPhone overheated", forceCloseBundle: true)
                }
            } else if lowDisk || (hasExactCapacity && store.telemetry.remainingSeconds <= Self.storageFloorSeconds) {
                Task { @MainActor [weak self] in
                    await self?.stopActiveCaptureAndFinalize(reason: "Storage nearly full", forceCloseBundle: true)
                }
            } else {
                let targetShed = isSeriousHeat ? 2 : 0
                if targetShed != lastAppliedThermalShedLevel {
                    lastAppliedThermalShedLevel = targetShed
                    #if !targetEnvironment(simulator)
                    avCapture.applyThermalShed(level: targetShed)
                    arScan.applyThermalShed(level: targetShed)
                    #endif
                    if targetShed < 2 { updateCoach(at: ClockSync.hostTimeNow()) }
                }
            }
        } else if !isSeriousHeat && lastAppliedThermalShedLevel != 0 {
            lastAppliedThermalShedLevel = 0
            #if !targetEnvironment(simulator)
            avCapture.applyThermalShed(level: 0)
            arScan.applyThermalShed(level: 0)
            #endif
        }

        // Also protect audio tools, Object Capture, and RoomPlan (which leave `store.phase == .idle`).
        if (isCriticalHeat || lowDisk), !isAutoStoppingAuxCapture,
           (isAudioToolActive || isObjectOrRoomPlanActive) {
            isAutoStoppingAuxCapture = true
            let reason = isCriticalHeat ? "iPhone overheated" : "Storage nearly full"
            store.showToast("Stopped: \(reason)")
            if isObjectCaptureActive {
                if (store.objectCapture.stage == .capturing || store.objectCapture.stage == .passDone),
                   store.objectCapture.shotsTaken > 0, !lowDisk {
                    objectCaptureFinish(reconstructOnDevice: false)
                } else {
                    objectCaptureCancel()
                }
            }
            if isRoomPlanActive {
                if store.roomPlan.stage == .scanning && !lowDisk {
                    roomPlanFinish()
                } else {
                    roomPlanCancel()
                }
            }
            if isAudioToolActive {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer { self.isAutoStoppingAuxCapture = false }
                    await self.stopActiveAudioTools(forBackground: false)
                    self.restoreSessionAfterAudioToolIfNeeded()
                }
            } else {
                isAutoStoppingAuxCapture = false
            }
        }
    }

    nonisolated private static func directorySize(_ url: URL) -> Int64 {
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in e {
            if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                total += Int64(v.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: - Callback Wiring & Observers

    private func installCoordinatorStateHandler() async {
        let stateSeqBox = self.coordinatorStateSeq
        await coordinator.setStateChangeHandler { [weak self] owner, ready, problem, seq in
            let sSeq = stateSeqBox.withLock { v -> UInt64 in
                v &+= 1
                return v
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard sSeq > self.lastAppliedStateSeq else { return }
                self.lastAppliedStateSeq = sSeq
                let current = self.isCurrentSessionRequest(seq)
                if problem != nil && !current { self.logIgnoredTrouble() }
                guard seq == self.sessionRequestSeq else { return }
                self.store.sessionOwner = owner
                let reconcile = self.pendingReconcile
                // A watchdog may have already released the only waiter during teardown.
                // The actual owner still settles the request when that teardown finally ends.
                if ready || owner == .none {
                    self.pendingReconcile = nil
                    self.lastCompletedRequestSeq = seq
                    if ready { self.strandedRestartSeq = nil }
                }
                if owner == .none { self.activeStartSeq.withLock { $0 = 0 } }
                self.store.isSessionReady = ready && current && self.pictureIsAvailable(for: owner, seq: seq)
                if self.store.isSessionReady { self.retryWhenIdle = false }
                if owner == .none || (current && problem != nil) {
                    self.clearSessionTrouble()
                    self.clearCameraFeedback()
                    self.store.hasSecondaryFeed = false
                    self.store.frameHub.clearSecondary()
                    self.clearAudioMeters()
                }
                self.resetStaleTelemetryForOwner(owner)
                if current, let problem {
                    // The coordinator emits the failure before completion. Decide whether to
                    // roll back here so a recoverable switch never publishes a problem.
                    if owner == .none, let reconcile, reconcile.seq == seq {
                        self.handleReconcileFailure(problem, target: self.inFlightSessionTarget, rollback: reconcile.rollback)
                    } else {
                        self.store.sessionProblem = problem
                    }
                } else if self.store.isSessionReady || (problem == nil && self.store.sessionProblem?.kind == .timedOut) {
                    // The stalled teardown has finished or the camera is running again.
                    self.store.sessionProblem = nil
                }
                if current, owner == .none, problem == nil, self.inFlightSessionTarget != .none {
                    self.reconcileIfStranded()
                }
                #if !targetEnvironment(simulator)
                if self.store.flicker.isAnalyzing { self.setFlickerAnalysisActive(true) }
                #endif
            }
        }
    }

    private func wireCallbacks() {
        Task { @MainActor [weak self] in
            guard let self, !self.didInstallCoordinatorHandler else { return }
            await self.installCoordinatorStateHandler()
            self.didInstallCoordinatorHandler = true
        }

        offloadScriptsChangedBox.withLock { box in
            box = { [weak self] in
                Task { @MainActor [weak self] in await self?.refreshScripts() }
            }
        }
        offloadStatusHandlerBox.withLock { box in
            box = { [weak self] status in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if status.isRunning && (!self.offloadDesiredEnabled || (self.isBackgrounded && self.offloadStopTask == nil)) {
                        self.offloadServer.stop()
                        self.store.offload = self.offloadServer.status
                    } else {
                        self.store.offload = status
                    }
                }
            }
        }

        storage.onTargetsChanged = { [weak self] targets in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.storageTargets = targets
                self.cachedStorageCapacity = nil
                if let b = self.activeBundle, b.isExternal, !FileManager.default.fileExists(atPath: b.url.path) {
                    await self.stopActiveCaptureAndFinalize(reason: "External drive disconnected", forceCloseBundle: true)
                } else {
                    self.updateStorageTelemetry(force: true)
                }
                self.pruneMissingBundleState()
                if self.started && !self.scannedRecoveryRootPaths.isEmpty {
                    let newRoots = self.pruneAndFindUnscannedRecoveryRoots()
                    if !newRoots.isEmpty {
                        await self.runOrphanRecovery(in: newRoots, refreshLibraryIfRecovered: false)
                    }
                }
                await self.refreshLibrary()
            }
        }

        sensors.onSunUpdate = { [weak self] sun in
            Task { @MainActor [weak self] in self?.store.sun = sun }
        }
        sensors.onAuthorizationChange = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshPermissions()
                if self.store.permissions.location != .granted {
                    self.store.sun = nil
                }
            }
        }

        avCapture.onReading = { [weak self] r in
            Task { @MainActor [weak self] in self?.store.reading = r }
        }
        let captureTokenBox = self.activeCaptureToken
        let startSeqBox = self.activeStartSeq
        let coachSignal: @Sendable (CaptureSource, CoachEngine.Signal?) -> Void = { [weak self] source, signal in
            let seq = startSeqBox.withLock { $0 }
            let token = captureTokenBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsEngineEvent(from: source, seq: seq),
                      self.activeCaptureToken.withLock({ $0 }) == token,
                      token != 0 || (source == .avCapture && self.store.phase == .idle && self.store.isFront) else { return }
                // Exposure, lens and heat have authoritative live state; never latch them here.
                switch signal {
                case .thermalWarm, .lensSmudged, .exposureShifted: self.lastCoachSignal = nil
                default: self.lastCoachSignal = signal
                }
            }
        }
        avCapture.onTrouble = { [weak self] trouble in
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.handleEngineTrouble(trouble, from: .avCapture, seq: seq)
            }
        }
        avCapture.onInterruptionEnded = { [weak self] in
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.interruptionEnded(from: .avCapture, seq: seq)
            }
        }
        let prompterRef = self.prompter
        avCapture.onAudioSample = { sb, tHost in
            prompterRef.feedAudio(sb, tHost: tHost)
        }
        avCapture.onDrop = { [weak self] ev in
            let tok = captureTokenBox.withLock { $0 }
            Task { @MainActor [weak self] in self?.handleLiveDrop(ev, token: tok) }
        }
        avCapture.onExposureShift = { [weak self] ev in
            let seq = startSeqBox.withLock { $0 }
            let token = captureTokenBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if token != 0, self.activeCaptureToken.withLock({ $0 }) == token,
                   self.acceptsEngineEvent(from: .avCapture, seq: seq) {
                    self.store.telemetry.exposureShifted = true
                }
                self.activeBundle?.eventsWriter?.appendRow([WitnessCSV.fmt(ev.tHost), "exposure_shift", ev.detail, ev.field])
            }
        }
        avCapture.onFlicker = { [weak self] f in
            Task { @MainActor [weak self] in
                guard let self, self.flickerAnalyzer.isActive, self.isFlickerSupportedByCurrentOwner else { return }
                self.store.flicker = f
            }
        }
        avCapture.onCoachSignal = { coachSignal(.avCapture, $0) }
        avCapture.onCameraControlFullscreen = { [weak self] fs in
            Task { @MainActor [weak self] in self?.store.cameraControlFullscreen = fs }
        }
        avCapture.onEVBiasChanged = { [weak self] ev in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.suppressApplySetup = true
                self.store.ways.setup = self.store.setup.with { $0.light.evBias = Double(ev) }
                self.suppressApplySetup = false
            }
        }
        avCapture.onFocusChanged = { [weak self] distance in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.suppressApplySetup = true
                self.store.ways.setup = self.store.setup.with {
                    $0.light.focus = .fixed
                    $0.light.distance = distance
                }
                self.suppressApplySetup = false
            }
        }
        avCapture.onISOChanged = { [weak self] iso in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.suppressApplySetup = true
                self.store.ways.setup = self.store.setup.with {
                    $0.light.way = .hand
                    $0.light.iso = iso
                }
                self.suppressApplySetup = false
            }
        }
        avCapture.onSessionReopened = { [weak self] res in
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, self.acceptsEngineEvent(from: .avCapture, seq: seq) else { return }
                self.applyAVCaptureOpenResult(res, openSeq: nil, requested: self.effectiveSetup())
            }
        }
        avCapture.onStillFace = { [weak self] reading in
            Task { @MainActor [weak self] in
                guard let self, self.pendingAutoStartOnStill, reading.stillSeconds >= 1.0 else { return }
                if case .between = self.store.phase {
                    self.pendingAutoStartOnStill = false
                    self.startTakeWithOptionalCountdown()
                }
            }
        }
        avCapture.onPressureChanged = { [weak self] p in
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, case .avCapture = self.store.sessionOwner else { return }
                if p.level != self.store.telemetry.pressureLevel || p.factors != self.store.telemetry.pressureFactors {
                    AppLogger.info("capture", "system pressure \(p.level) [\(p.factors.joined(separator: ","))]")
                }
                self.store.telemetry.pressureLevel = p.level
                self.store.telemetry.pressureFactors = p.factors
                if self.acceptsEngineEvent(from: .avCapture, seq: seq) {
                    self.store.telemetry.lensSmudged = p.lensSmudged
                }
            }
        }

        // A second request can reuse the same scan before its first frame. Track the view
        // attachment across that handoff, and ignore a queued frame from a detached view.
        let previewGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
        arScan.onPreviewViewChanged = { [weak self] v in
            guard let self else { return }
            // A kept scan republishes its existing view without another first frame.
            if let v, v === self.store.arPreviewView { return }
            previewGeneration.withLock { $0 &+= 1 }
            self.store.arPreviewView = v
            // Only a scan mounts a native AR view. Film, survey and headless probes don't.
            self.store.isTrackedPreviewStarting = v != nil && self.sessionIsForeground
                && self.inFlightSessionTarget == .arWorld(purpose: "scan")
        }
        arScan.onFirstScanFrame = { [weak self] in
            let generation = previewGeneration.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, previewGeneration.withLock({ $0 }) == generation,
                      self.store.isTrackedPreviewStarting else { return }
                self.store.isTrackedPreviewStarting = false
                AppLogger.info("arscan", "tracked preview has its first picture")
            }
        }
        arScan.onScanProgress = { [weak self] p in
            Task { @MainActor [weak self] in self?.store.scanProgress = p }
        }
        arScan.onReading = { [weak self] r in
            Task { @MainActor [weak self] in self?.store.reading = r }
        }
        arScan.onSurveySnapshot = { [weak self] s in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var updated = s
                if self.store.previzActive {
                    guard self.sessionIsForeground else { return }
                    updated = self.arScan.latestSurvey
                    guard updated.active else { return }
                    // A resumed survey can have a new coordinate space.
                    if self.previz.spaceReset { self.showPrevizResetIfIdle() }
                    self.previz.spaceReset = false
                }
                updated.active = self.store.survey.active
                updated.useImperial = self.store.survey.useImperial
                self.store.survey = updated
                self.store.telemetry.cameraHeightM = updated.cameraHeightM
            }
        }
        arScan.onTrackingState = { [weak self] state, reason in
            Task { @MainActor [weak self] in
                self?.store.telemetry.trackingState = state
                self?.store.telemetry.trackingReason = reason
            }
        }
        arScan.onExposureShift = { [weak self] ev in
            let seq = startSeqBox.withLock { $0 }
            let token = captureTokenBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if token != 0, self.activeCaptureToken.withLock({ $0 }) == token,
                   self.acceptsEngineEvent(from: .arWorld, seq: seq) {
                    self.store.telemetry.exposureShifted = true
                }
                self.activeBundle?.eventsWriter?.appendRow([WitnessCSV.fmt(ev.tHost), "exposure_shift", ev.detail, ev.field])
            }
        }
        arScan.onFlicker = { [weak self] f in
            Task { @MainActor [weak self] in
                guard let self, self.flickerAnalyzer.isActive, self.isFlickerSupportedByCurrentOwner else { return }
                self.store.flicker = f
            }
        }
        arScan.onCoachSignal = { coachSignal(.arWorld, $0) }
        arScan.onFallbackNote = { [weak self] note in
            Task { @MainActor [weak self] in self?.store.telemetry.activeFallbackNote = note }
        }
        arScan.onColorSpaceChanged = { [weak self] space in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if case .arWorld = self.store.sessionOwner {
                    self.store.telemetry.activeColor = space
                } else if case .transitioning = self.store.sessionOwner,
                          case .arWorld = self.inFlightSessionTarget {
                    self.store.telemetry.activeColor = space
                }
            }
        }
        arScan.onSpaceReset = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.inFlightSessionTarget == .arWorld(purpose: "film") { self.previzSpaceReset() }
                self.arSessionStartTrueHeadingDeg = self.currentValidTrueHeadingDeg()
                if let b = self.activeBundle {
                    b.arSessionResetSinceScan = true
                    if !b.didCompleteSharedSpaceTake {
                        b.scanSharesSpace = false
                    }
                }
            }
        }
        let unresolved = self.unresolvedEngineTrouble
        let noteTrouble: @Sendable (CaptureSource, String) -> CaptureTrouble = { source, message in
            let trouble = Self.captureTrouble(message)
            switch trouble {
            case .interrupted, .stopped: unresolved.withLock { $0[source] = trouble }
            case .recordingFailed, .recovering: break
            }
            return trouble
        }
        arScan.onTrouble = { [weak self] msg in
            let trouble = noteTrouble(.arWorld, msg)
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.previz.opening != nil || self.store.previzActive {
                    guard self.wantsPrevizFilm, self.acceptsEngineEvent(from: .arWorld, seq: seq) else {
                        self.logIgnoredTrouble()
                        return
                    }
                    // A running writer still stops on interruption. Only the preview can wait.
                    if case .interrupted = trouble, !self.store.phase.isActivelyRecording {
                        self.handleEngineTrouble(trouble, from: .arWorld, seq: seq)
                    } else {
                        self.clearSessionTrouble()
                        await self.handlePrevizFailure(msg)
                    }
                    return
                }
                self.handleEngineTrouble(trouble, from: .arWorld, seq: seq)
            }
        }
        arScan.onInterruptionEnded = { [weak self] in
            unresolved.withLock { $0[.arWorld] = nil }
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.interruptionEnded(from: .arWorld, seq: seq)
            }
        }
        arScan.onAudioSample = { sb, tHost in
            prompterRef.feedAudio(sb, tHost: tHost)
        }
        arScan.onDrop = { [weak self] ev in
            let tok = captureTokenBox.withLock { $0 }
            Task { @MainActor [weak self] in self?.handleLiveDrop(ev, token: tok) }
        }
        arScan.onCovered = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isScanFirstFlow, self.store.setup.scan.goesOn, self.store.phase == .scanning else { return }
                await self.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false)
            }
        }

        faceScan.onProgress = { [weak self] p in
            Task { @MainActor [weak self] in self?.store.scanProgress = p }
        }
        faceScan.onTrouble = { [weak self] msg in
            let trouble = noteTrouble(.arFace, msg)
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.handleEngineTrouble(trouble, from: .arFace, seq: seq, stopReason: msg)
            }
        }
        faceScan.onInterruptionEnded = { [weak self] in
            unresolved.withLock { $0[.arFace] = nil }
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.interruptionEnded(from: .arFace, seq: seq)
            }
        }

        objectCapture.onSnapshot = { [weak self] snap in
            guard let self else { return }
            self.store.objectCapture = snap
            if self.objectCapture.session == nil {
                self.store.objectCaptureSession = nil
            }
        }
        objectCapture.onCompleted = { [weak self] url in self?.handleObjectCaptureDone(outputURL: url) }
        roomPlan.onSnapshot = { [weak self] snap in self?.store.roomPlan = snap }
        roomPlan.onCompleted = { [weak self] url in self?.handleRoomPlanDone(outputURL: url) }

        hdriEngine.onProgress = { [weak self] p in
            Task { @MainActor [weak self] in
                guard let self else { return }
                var merged = p
                if let saved = self.preservedARProbe, saved.hasProbe {
                    merged.hasARProbe = true
                    if merged.lastPreviewImage == nil {
                        merged.lastPreviewImage = saved.preview
                    }
                }
                if merged.lastPreviewImage == nil, let preview = self.preservedHDRIPreview {
                    merged.lastPreviewImage = preview
                }
                self.store.hdriProgress = merged
            }
        }
        hdriEngine.onReading = { [weak self] r in
            Task { @MainActor [weak self] in self?.store.reading = r }
        }
        hdriEngine.onTrouble = { [weak self] msg in
            let trouble = noteTrouble(.avPhoto, msg)
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.handleEngineTrouble(trouble, from: .avPhoto, seq: seq, stopReason: msg)
            }
        }
        hdriEngine.onInterruptionEnded = { [weak self] in
            unresolved.withLock { $0[.avPhoto] = nil }
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                self?.interruptionEnded(from: .avPhoto, seq: seq)
            }
        }
        hdriEngine.onCaptureProgress = { [weak self] frac, label in
            Task { @MainActor [weak self] in
                guard let self, self.isHDRICaptureInFlight else { return }
                switch self.store.phase {
                case .capturingPhoto:
                    self.store.phase = .capturingPhoto(progress: frac, label: label)
                case .processing:
                    self.store.phase = .processing(progress: frac, label: label)
                default:
                    break
                }
            }
        }

        audioTools.onRouteChange = { [weak self] r in
            Task { @MainActor [weak self] in self?.store.audioRoute = r }
        }
        audioTools.onWildTrack = { [weak self] rec, elapsed, info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasRec = self.store.isRecordingWildTrack
                self.store.isRecordingWildTrack = rec
                self.store.wildTrackElapsed = elapsed
                if let info { self.insertRecentWildTrack(info) }
                if wasRec && !rec && !self.isStoppingAudioTool {
                    let u = self.activeAudioTargetBundleURL
                    let isNew = self.activeAudioTargetIsNew
                    self.activeAudioTargetBundleURL = nil
                    self.activeAudioTargetIsNew = false
                    self.restoreSessionAfterAudioToolIfNeeded()
                    if let u {
                        if let info {
                            await self.finishSideCapture(
                                at: u,
                                succeeded: true,
                                isNew: isNew,
                                relPaths: ["audio/\(info.filename)", "audio/wild_tracks.json"]
                            )
                            await self.refreshLibrary()
                        } else {
                            await self.finishSideCapture(at: u, succeeded: false, isNew: isNew)
                        }
                    }
                }
            }
        }
        audioTools.onIR = { [weak self] snap in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.store.irSnapshot = snap
                if snap.phase == .done {
                    self.handleIRDone(snap, bundleURL: self.activeAudioTargetBundleURL)
                } else if snap.phase == .failed {
                    let u = self.activeAudioTargetBundleURL
                    let isNew = self.activeAudioTargetIsNew
                    self.activeAudioTargetBundleURL = nil
                    self.activeAudioTargetIsNew = false
                    self.restoreSessionAfterAudioToolIfNeeded()
                    if let u {
                        await self.finishSideCapture(at: u, succeeded: false, isNew: isNew)
                    }
                }
            }
        }
        audioTools.onError = { [weak self] msg in
            Task { @MainActor [weak self] in self?.store.showToast(msg) }
        }
        audioTools.onEngineStopped = { [weak self] msg in
            let seq = startSeqBox.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, self.store.sessionOwner == .audioOnly, self.inFlightSessionTarget == .audioOnly,
                      self.isCurrentSessionRequest(seq) else { return }
                AppLogger.warn("backend", "audio engine stopped: \(msg)")
                self.store.isSessionReady = false
                self.store.sessionProblem = SessionProblem(.other, detail: msg)
                self.clearAudioMeters()
            }
        }

        prompter.onState = { [weak self] st in
            guard let self else { return }
            self.store.prompter = st
            #if !targetEnvironment(simulator)
            self.avCapture.isPrompterListening = st.isListening && !st.isPaused
            #endif
        }
        prompter.onCue = { [weak self] cue in
            guard let self else { return }
            let now = ClockSync.hostTimeNow()
            self.activeBundle?.eventsWriter?.appendRow([WitnessCSV.fmt(now), "cue", Formatters.csvSafe(cue), ""])
            if cue == "ride" { self.setPracticalLightActive(true, preset: self.store.setup.elevator.preset) }
            else if cue == "doors" { self.store.rideDoorsOpen = true }
        }

        #if targetEnvironment(simulator)
        simulator.onScanCovered = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isScanFirstFlow, self.store.setup.scan.goesOn, self.store.phase == .scanning else { return }
                await self.stopActiveCaptureAndFinalize(reason: nil, forceCloseBundle: false)
            }
        }
        simulator.onWildTrackFinished = { [weak self] info, u in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.insertRecentWildTrack(info)
                let targetURL = u ?? self.activeAudioTargetBundleURL
                let isNew = self.activeAudioTargetIsNew
                if let targetURL, self.activeAudioTargetBundleURL.map({ Self.sameBundleURL($0, targetURL) }) == true {
                    self.activeAudioTargetBundleURL = nil
                    self.activeAudioTargetIsNew = false
                }
                if let targetURL {
                    await self.finishSideCapture(
                        at: targetURL,
                        succeeded: true,
                        isNew: isNew,
                        relPaths: ["audio/\(info.filename)", "audio/wild_tracks.json"]
                    )
                }
                await self.refreshLibrary()
            }
        }
        simulator.onIRFinished = { [weak self] snap, u in self?.handleIRDone(snap, bundleURL: u) }
        simulator.onObjectCaptureFinished = { [weak self] url in self?.handleObjectCaptureDone(outputURL: url) }
        simulator.onRoomPlanFinished = { [weak self] url in self?.handleRoomPlanDone(outputURL: url) }
        #endif
    }

    private func handleLiveDrop(_ ev: DropEvent, token: UInt64) {
        guard ev.kind != .ignoredBoundary else { return }
        guard token != 0,
              token == activeCaptureToken.withLock({ $0 }),
              let b = activeBundle,
              store.phase.isActivelyRecording else { return }
        store.telemetry.liveDropsTotal += ev.gapFrames
        store.telemetry.liveDropsByStream[ev.stream, default: 0] += ev.gapFrames
        if ev.stream == b.mainStream {
            store.telemetry.liveMainDrops += ev.gapFrames
        }
        // Note: `AVCaptureEngine` and `ARScanEngine` already record `.drop` with reason to `TakeJournal`.
    }

    private enum CaptureSource {
        case avCapture, arWorld, arFace, avPhoto

        func owns(_ owner: SessionOwner) -> Bool {
            switch (self, owner) {
            case (.avCapture, .avCapture), (.arWorld, .arWorld), (.arFace, .arFace), (.avPhoto, .avPhoto): true
            default: false
            }
        }
    }

    nonisolated private static func captureTrouble(_ message: String) -> CaptureTrouble {
        switch message {
        case "Interrupted", "Face tracking interrupted", "Camera interrupted":
            return .interrupted(.unknown)
        default:
            if message.hasPrefix("Recording failed") || message.hasPrefix("Scan recording failed")
                || message.hasPrefix("Face scan write failed") {
                return .recordingFailed(detail: message)
            }
            return .stopped(detail: message)
        }
    }

    private func acceptsEngineEvent(from source: CaptureSource, seq: UInt64) -> Bool {
        seq != 0 && isCurrentSessionRequest(seq) && activeStartSeq.withLock { $0 == seq }
            && source.owns(inFlightSessionTarget)
    }

    private func logIgnoredTrouble() {
        let reason = isBackgrounded || AppForegroundGate.isBackgrounded ? "background" : (isModalPaused ? "paused" : "stale")
        AppLogger.info("backend", "camera trouble ignored: \(reason)")
    }

    private func clearSessionTrouble(preservingProblem: Bool = false) {
        retryWhenIdle = false
        if let interruptionGrace {
            interruptionGrace.cancel()
            self.interruptionGrace = nil
            AppLogger.info("backend", "interruption grace cancelled")
        }
        sessionTrouble = nil
        if !preservingProblem { store.sessionProblem = nil }
    }

    private func interruptionEnded(from source: CaptureSource, seq: UInt64) {
        guard acceptsEngineEvent(from: source, seq: seq) else { return }
        if source == .avCapture, !avCapture.isRunning || avCapture.isInterrupted { return }
        clearSessionTrouble()
        guard store.sessionOwner == inFlightSessionTarget, sessionSubmitQueue.isEmpty else { return }
        if source == .avPhoto && !hdriEngine.isOpen {
            if canAutoReconcile { reconcileSession(forceRestart: true) }
        } else if source == .arFace && !faceScan.isOpen {
            reconcileIfStranded()
        } else {
            store.isSessionReady = pictureIsAvailable(for: store.sessionOwner, seq: seq)
            if store.isSessionReady && store.flicker.isAnalyzing && !flickerAnalyzer.isActive { setFlickerAnalysisActive(true) }
        }
    }

    private func handlePrevizFailure(_ message: String) async {
        if previz.isStarting {
            previz.opening = .failed
            return
        }
        guard store.previzActive else { return }
        AppLogger.info("previz", "tracking stopped, returning to the camera")
        previz.useAVFallback = true
        if store.phase == .preparing { prepareCaptureTask?.cancel() }
        if store.phase.isActivelyRecording {
            await stopActiveCaptureAndFinalize(reason: message, forceCloseBundle: true)
        } else if canTransitionSession(allowCancelCountdown: true) {
            leavePreviz(resumeCamera: true)
            store.showToast("Tracking stopped. Previz was turned off.")
        }
    }

    private func handleEngineTrouble(
        _ trouble: CaptureTrouble, from source: CaptureSource, seq: UInt64,
        stopReason: String? = nil, fromOpen: Bool = false
    ) {
        let event = switch trouble {
        case .interrupted: "interrupted: \(trouble.text)"
        case .recovering: "recovering"
        case .stopped: "stopped"
        case .recordingFailed: "recording failed"
        }
        AppLogger.warn("backend", "engine trouble: \(event)")
        let current = acceptsEngineEvent(from: source, seq: seq)
        let stoppingTake = store.phase.isActivelyRecording && source.owns(store.sessionOwner)
            && activeStartSeq.withLock { $0 == seq }
        if stoppingTake {
            let token = activeCaptureToken.withLock { $0 }
            Task { @MainActor [weak self] in
                guard let self, self.activeCaptureToken.withLock({ $0 }) == token else { return }
                await self.stopActiveCaptureAndFinalize(
                    reason: stopReason ?? trouble.text, forceCloseBundle: true,
                    showStopToast: current && trouble != .interrupted(.background) && self.isCurrentSessionRequest(seq)
                )
            }
        }
        guard current else {
            logIgnoredTrouble()
            return
        }
        if case .recordingFailed(let detail) = trouble {
            if !stoppingTake { store.showToast(detail) }
            return
        }
        if case .interrupted = trouble, source == .avCapture, avCapture.isRunning, !avCapture.isInterrupted {
            AppLogger.info("backend", "camera trouble ignored: interruption already ended")
            interruptionEnded(from: source, seq: seq)
            return
        }
        if case .interrupted(let kind) = trouble, kind != .background {
            // A reason arriving just after an interrupted open refines the same interruption.
            if interruptionGrace != nil {
                sessionTrouble = trouble
                return
            }
            if sessionTrouble == trouble, store.sessionProblem != nil { return }
        }
        clearSessionTrouble()
        sessionTrouble = trouble
        resetCoaching()
        store.isSessionReady = false
        switch trouble {
        case .interrupted(.background):
            AppLogger.info("backend", "camera trouble ignored: background")
        case .recovering, .recordingFailed:
            break
        case .stopped(let detail) where !fromOpen:
            store.isTrackedPreviewStarting = false
            store.sessionProblem = SessionProblem(.stopped, detail: detail)
        case .interrupted, .stopped:
            let target = inFlightSessionTarget
            AppLogger.info("backend", "interruption grace started")
            interruptionGrace = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.interruptionGrace = nil
                guard self.acceptsEngineEvent(from: source, seq: seq), self.inFlightSessionTarget == target else {
                    AppLogger.info("backend", "interruption grace cancelled")
                    return
                }
                let kind: CaptureInterruption
                switch self.sessionTrouble {
                case .interrupted(let reason): kind = reason
                case .stopped where fromOpen: kind = .unknown
                default: return
                }
                if source == .avCapture, self.avCapture.isRunning, !self.avCapture.isInterrupted {
                    AppLogger.info("backend", "interruption grace cancelled")
                    self.interruptionEnded(from: source, seq: seq)
                    return
                }
                AppLogger.info("backend", "interruption grace expired")
                if source == .arWorld && self.wantsPrevizFilm {
                    await self.handlePrevizFailure("Interrupted")
                    return
                }
                self.store.isTrackedPreviewStarting = false
                if source == .avCapture, !self.avCapture.isInterrupted, !self.avCapture.isRunning {
                    self.sessionTrouble = .stopped(detail: nil)
                    self.store.sessionProblem = SessionProblem(.stopped)
                } else {
                    self.store.sessionProblem = SessionProblem.interruption(kind)
                }
            }
        }
    }

    private func handleIRDone(_ snap: IRSnapshot, bundleURL: URL?) {
        _ = snap
        guard !didHandleIRDone else {
            restoreSessionAfterAudioToolIfNeeded()
            return
        }
        didHandleIRDone = true
        let isNew = activeAudioTargetIsNew
        if let u = bundleURL, activeAudioTargetBundleURL.map({ Self.sameBundleURL($0, u) }) == true {
            activeAudioTargetBundleURL = nil
            activeAudioTargetIsNew = false
        }
        if let ab = activeBundle, bundleURL.map({ Self.sameBundleURL(ab.url, $0) }) ?? true {
            ab.hasIR = true
        }
        restoreSessionAfterAudioToolIfNeeded()
        let bgToken = beginBackgroundGuard(reason: "ir-done")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endBackgroundGuard(bgToken) }
            if let u = bundleURL {
                await self.finishSideCapture(at: u, succeeded: true, isNew: isNew) {
                    $0["has_ir"] = true
                }
            }
            await self.refreshLibrary()
        }
    }

    struct ObjectCaptureRelocationResult: Sendable {
        let wasInStage: Bool
        let relocatedOutputURL: URL?
        let hasArtifacts: Bool
        let errors: [String]
        let preservedURL: URL?
        let preservedInRecoveryRoot: Bool
    }

    nonisolated private static func nonEmptyRegularFile(_ url: URL) -> URL? {
        guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              vals.isRegularFile == true,
              (vals.fileSize ?? 0) > 0 else { return nil }
        return url
    }

    /// True when `objectDir` holds at least one real Object Capture artifact (`object.usdz` or a
    /// non-empty file inside `images/`). `info.json` alone does not count.
    nonisolated static func hasObjectScanArtifacts(in objectDir: URL) -> Bool {
        if nonEmptyRegularFile(objectDir.appending(path: "object.usdz")) != nil {
            return true
        }
        let imagesDir = objectDir.appending(path: "images", directoryHint: .isDirectory)
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: imagesDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return false }
        return items.contains { nonEmptyRegularFile($0) != nil }
    }

    /// Moves a staged Object Capture folder into `destDir` without discarding data on error.
    /// Existing destination entries are moved aside until the replacement succeeds, `info.json`
    /// moves last (and stays with the staged scan if no real artifact landed in `destDir`), and
    /// `stageDir` is removed only when every item moved cleanly. On failure, a `stageDir` inside
    /// `temporaryRoot` is moved into `recoveryRoot/Recovered Object Scans` so iOS will not purge it.
    nonisolated static func relocateStagedObjectCapture(
        from stageDir: URL,
        to destDir: URL,
        hasContent: Bool,
        outputURL: URL?,
        recoveryRoot: URL?,
        temporaryRoot: URL = FileManager.default.temporaryDirectory
    ) -> ObjectCaptureRelocationResult {
        let fm = FileManager.default
        let stagePath = normalizedPath(stageDir)
        let wasInStage = outputURL.map { isPath(normalizedPath($0), insideFolder: stagePath) } ?? false

        var movedNames = Set<String>()
        func resolvedOutput() -> URL? {
            if wasInStage {
                guard let name = outputURL?.lastPathComponent, !name.isEmpty, movedNames.contains(name) else { return nil }
                return nonEmptyRegularFile(destDir.appending(path: name))
            }
            return outputURL.flatMap(nonEmptyRegularFile)
        }

        guard fm.fileExists(atPath: stageDir.path) else {
            return ObjectCaptureRelocationResult(
                wasInStage: wasInStage,
                relocatedOutputURL: resolvedOutput(),
                hasArtifacts: hasObjectScanArtifacts(in: destDir),
                errors: [],
                preservedURL: nil,
                preservedInRecoveryRoot: false
            )
        }

        guard hasContent || hasObjectScanArtifacts(in: stageDir) else {
            try? fm.removeItem(at: stageDir)
            return ObjectCaptureRelocationResult(
                wasInStage: wasInStage,
                relocatedOutputURL: resolvedOutput(),
                hasArtifacts: hasObjectScanArtifacts(in: destDir),
                errors: [],
                preservedURL: nil,
                preservedInRecoveryRoot: false
            )
        }

        var errors: [String] = []
        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
            let rawItems = try fm.contentsOfDirectory(atPath: stageDir.path)
            let items = rawItems.sorted { ($0 == "info.json" ? 1 : 0, $0) < ($1 == "info.json" ? 1 : 0, $1) }
            for name in items {
                if name == "info.json", !errors.isEmpty, !hasObjectScanArtifacts(in: destDir) {
                    continue
                }
                let src = stageDir.appending(path: name)
                let dst = destDir.appending(path: name)
                if fm.fileExists(atPath: dst.path) {
                    let backup = destDir.appending(path: ".\(name).prev-\(UUID().uuidString)")
                    do {
                        try fm.moveItem(at: dst, to: backup)
                    } catch {
                        errors.append("\(name): \(error.localizedDescription)")
                        continue
                    }
                    do {
                        try fm.moveItem(at: src, to: dst)
                        movedNames.insert(name)
                        try? fm.removeItem(at: backup)
                    } catch {
                        errors.append("\(name): \(error.localizedDescription)")
                        if !fm.fileExists(atPath: dst.path) {
                            try? fm.moveItem(at: backup, to: dst)
                        }
                    }
                } else {
                    do {
                        try fm.moveItem(at: src, to: dst)
                        movedNames.insert(name)
                    } catch {
                        errors.append("\(name): \(error.localizedDescription)")
                    }
                }
            }
        } catch {
            errors.append(error.localizedDescription)
        }

        var preservedURL: URL?
        var preservedInRecoveryRoot = false
        if errors.isEmpty {
            try? fm.removeItem(at: stageDir)
        } else {
            let remaining = (try? fm.contentsOfDirectory(atPath: stageDir.path)) ?? ["?"]
            if remaining.isEmpty {
                try? fm.removeItem(at: stageDir)
            } else if let recoveryRoot, isPath(stagePath, insideFolder: normalizedPath(temporaryRoot)) {
                let recDir = recoveryRoot.appending(path: "Recovered Object Scans", directoryHint: .isDirectory)
                var recDest = recDir.appending(path: stageDir.lastPathComponent, directoryHint: .isDirectory)
                if fm.fileExists(atPath: recDest.path) {
                    recDest = recDir.appending(path: "\(stageDir.lastPathComponent)-\(UUID().uuidString)", directoryHint: .isDirectory)
                }
                do {
                    try fm.createDirectory(at: recDir, withIntermediateDirectories: true)
                    try fm.moveItem(at: stageDir, to: recDest)
                    preservedURL = recDest
                    preservedInRecoveryRoot = true
                } catch {
                    preservedURL = stageDir
                }
            } else {
                preservedURL = stageDir
            }
        }

        return ObjectCaptureRelocationResult(
            wasInStage: wasInStage,
            relocatedOutputURL: resolvedOutput(),
            hasArtifacts: hasObjectScanArtifacts(in: destDir),
            errors: errors,
            preservedURL: preservedURL,
            preservedInRecoveryRoot: preservedInRecoveryRoot
        )
    }

    private func handleObjectCaptureDone(outputURL: URL?) {
        defer { applyPendingModalPauseIfNeeded() }
        store.objectCaptureSession = nil
        let targetURL = activeObjectBundleURL
        let targetIsNew = activeObjectBundleIsNew
        let stageDir = activeObjectStagingDir
        activeObjectBundleURL = nil
        activeObjectBundleIsNew = false
        activeObjectStagingDir = nil
        guard let targetURL else {
            if let stageDir {
                Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: stageDir) }
            }
            return
        }
        let hasContent = outputURL != nil || store.objectCapture.shotsTaken > 0
        let recoveryRoot = storage.internalRoot
        let bgToken = beginBackgroundGuard(reason: "object-capture-done")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endBackgroundGuard(bgToken) }
            let destDir = targetURL.appending(path: "scan/object", directoryHint: .isDirectory)
            let succeeded: Bool
            if let stageDir {
                let result = await Task.detached(priority: .userInitiated) {
                    Self.relocateStagedObjectCapture(
                        from: stageDir,
                        to: destDir,
                        hasContent: hasContent,
                        outputURL: outputURL,
                        recoveryRoot: recoveryRoot
                    )
                }.value
                if result.wasInStage, self.store.objectCapture.outputURL == outputURL {
                    self.store.objectCapture.outputURL = result.relocatedOutputURL
                }
                succeeded = result.hasArtifacts || result.relocatedOutputURL != nil
                if !result.errors.isEmpty {
                    AppLogger.error(
                        "object",
                        "failed to move staged scan (\(result.errors.count) error(s)): \(result.errors.joined(separator: "; ")); preserved=\(result.preservedURL?.path ?? "none")"
                    )
                    let msg = result.preservedInRecoveryRoot
                        ? "Couldn't move object scan to storage. Kept in Files under Witness."
                        : "Couldn't move object scan to storage. Check free space."
                    self.store.objectCapture.errorMessage = msg
                    if !succeeded {
                        self.store.objectCapture.stage = .failed
                    }
                    self.store.showToast(msg)
                }
            } else {
                #if targetEnvironment(simulator)
                succeeded = hasContent || outputURL != nil
                #else
                let verified = await Task.detached(priority: .userInitiated) {
                    (out: outputURL.flatMap(Self.nonEmptyRegularFile), hasArtifacts: Self.hasObjectScanArtifacts(in: destDir))
                }.value
                if outputURL != nil, verified.out == nil, self.store.objectCapture.outputURL == outputURL {
                    self.store.objectCapture.outputURL = nil
                }
                succeeded = verified.hasArtifacts || verified.out != nil
                #endif
            }
            if succeeded {
                if let ab = self.activeBundle, Self.sameBundleURL(ab.url, targetURL) {
                    ab.hasObjectScan = true
                }
                await self.finishSideCapture(at: targetURL, succeeded: true, isNew: targetIsNew) {
                    $0["has_object_scan"] = true
                }
                await self.refreshLibrary()
            } else {
                await self.finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
    }

    private func handleRoomPlanDone(outputURL: URL?) {
        defer { applyPendingModalPauseIfNeeded() }
        let targetURL = activeRoomPlanBundleURL
        let targetIsNew = activeRoomPlanBundleIsNew
        activeRoomPlanBundleURL = nil
        activeRoomPlanBundleIsNew = false
        guard let targetURL else { return }
        let succeeded = outputURL != nil
        if succeeded, let ab = activeBundle, Self.sameBundleURL(ab.url, targetURL) {
            ab.hasRoomPlan = true
        }
        let bgToken = beginBackgroundGuard(reason: "roomplan-done")
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.endBackgroundGuard(bgToken) }
            if succeeded {
                await self.finishSideCapture(at: targetURL, succeeded: true, isNew: targetIsNew) {
                    $0["has_room_plan"] = true
                }
                await self.refreshLibrary()
            } else {
                await self.finishSideCapture(at: targetURL, succeeded: false, isNew: targetIsNew)
            }
        }
    }

    private func installSystemObservers() {
        let nc = NotificationCenter.default
        observerTokens.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            AppForegroundGate.setBackgrounded(true)
            AppLogger.shared.flushAsync()
        })
        // Clear the Metal foreground gate only once active (not on `willEnterForeground`, where
        // `applicationState` can still be `.background` and a Metal commit can crash).
        observerTokens.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            AppForegroundGate.setBackgrounded(false)
        })
        observerTokens.append(nc.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateSlowTelemetry() }
        })
        observerTokens.append(nc.addObserver(forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateSlowTelemetry() }
        })
        observerTokens.append(nc.addObserver(forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.updateSlowTelemetry() }
        })
    }

    /// Legacy room-only presets would make even the camera shutter start a scan.
    private func restoreCameraPreset() {
        guard store.setup.what == .scan else { return }
        store.ways.select(store.setupMode.wayID)
        if store.setup.what == .scan { store.ways.setup.what = .take }
    }

    private func syncRestoredPreset() {
        restoreCameraPreset()
        if store.setup.beside {
            store.isFront = false
        } else if store.ways.chosen == "talk" {
            store.isFront = true
        }
        settleCaptureMode()
    }

    /// Capture opens with both cameras, until this iPhone turns out to run only one at a time.
    private func settleCaptureMode() {
        guard store.phase == .idle, store.mode == .take || store.mode == .dual else { return }
        // Someone who already chose Smooth Motion keeps 4K 60, which only runs with one camera.
        if store.didDiscoverGear, !BothCamerasPreference.isSaved(), store.videoQuality == .smoothMotion {
            store.recordBothCameras = false
        }
        store.mode = store.captureMode
    }

    #if DEBUG || targetEnvironment(simulator)
    private func applyLaunchOptions(_ launch: LaunchOptions) {
        if let f = launch.front {
            store.isFront = store.setup.beside ? false : f
        }
        if let m = launch.mode {
            if m == .dual { store.recordBothCameras = true }
            store.mode = m == .take ? store.captureMode : m
        }
        if store.mode == .take && store.setup.what == .scan && launch.front == nil {
            store.isFront = false
        }
        if let sub = launch.submode {
            if let s = ScanSubmode(rawValue: sub) { store.scanSubmode = s }
            if let h = HDRISubmode(rawValue: sub) { store.hdriSubmode = h }
            if let a = AudioSubmode(rawValue: sub) { store.audioSubmode = a }
        }
        if let o = launch.orientation {
            switch o {
            case "landscapeRight": store.interfaceOrientation = .landscapeRight
            case "landscapeLeft": store.interfaceOrientation = .landscapeLeft
            default: store.interfaceOrientation = .portrait
            }
        }
        if launch.lut != nil || launch.frameGuide != nil || !launch.overlays.isEmpty {
            suppressApplySetup = true
            store.ways.setup = store.setup.with { s in
                if let l = launch.lut { s.screen.look = l }
                if let fg = launch.frameGuide { s.screen.frame = fg }
                let all = launch.overlays.contains("all")
                if all || launch.overlays.contains("falsecolor") { s.screen.falseColor = true }
                if all || launch.overlays.contains("zebras") { s.screen.burnt = true }
                if all || launch.overlays.contains("peaking") { s.screen.sharp = true }
                if all || launch.overlays.contains("level") { s.screen.level = true }
                if all || launch.overlays.contains("grid") { s.screen.grid = true }
                if all || launch.overlays.contains("safe") { s.screen.safeAreas = true }
                if all || launch.overlays.contains("pip") { s.screen.pip = true }
                if launch.overlays.contains("guides") && s.screen.frame == .none { s.screen.frame = .scope }
                if launch.overlays.contains("waveform") { s.screen.scope = .waveform }
                else if launch.overlays.contains("histogram") { s.screen.scope = .histogram }
                else if launch.overlays.contains("parade") { s.screen.scope = .parade }
            }
            suppressApplySetup = false
        }
    }
    #endif

    // MARK: - Background Task Guard

    /// Acquires (or joins) the shared `UIBackgroundTaskIdentifier` and returns an epoch-scoped token.
    /// If the OS expires the task, all active tokens are cleared so a late `endBackgroundGuard(_:)`
    /// cannot prematurely end a newer background task.
    @discardableResult
    private func beginBackgroundGuard(reason: String) -> UInt64 {
        backgroundTaskNextToken &+= 1
        if backgroundTaskNextToken == 0 { backgroundTaskNextToken = 1 }
        let token = backgroundTaskNextToken
        activeBackgroundTokens.insert(token)
        guard backgroundTaskID == .invalid else { return token }
        let idBox = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid.rawValue)
        let id = UIApplication.shared.beginBackgroundTask(withName: "witness.\(reason)") { [weak self] in
            AppLogger.warn("backend", "background task expiring (\(reason))")
            AppLogger.shared.flushAsync()
            MainActor.assumeIsolated {
                let capturedRaw = idBox.withLock { v -> Int in
                    let cur = v
                    v = UIBackgroundTaskIdentifier.invalid.rawValue
                    return cur
                }
                let captured = UIBackgroundTaskIdentifier(rawValue: capturedRaw)
                let idToEnd: UIBackgroundTaskIdentifier
                if let self {
                    if captured != .invalid {
                        if self.backgroundTaskID == captured {
                            self.activeBackgroundTokens.removeAll()
                            self.backgroundTaskID = .invalid
                            idToEnd = captured
                        } else {
                            idToEnd = .invalid
                        }
                    } else {
                        idToEnd = self.backgroundTaskID
                        self.activeBackgroundTokens.removeAll()
                        self.backgroundTaskID = .invalid
                    }
                } else {
                    idToEnd = captured
                }
                if idToEnd != .invalid {
                    UIApplication.shared.endBackgroundTask(idToEnd)
                }
            }
        }
        idBox.withLock { $0 = id.rawValue }
        backgroundTaskID = id
        if id == .invalid {
            activeBackgroundTokens.removeAll()
            return 0
        }
        return token
    }

    private func endBackgroundGuard(_ token: UInt64) {
        guard token != 0, activeBackgroundTokens.remove(token) != nil else { return }
        guard activeBackgroundTokens.isEmpty, backgroundTaskID != .invalid else { return }
        let id = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
}
