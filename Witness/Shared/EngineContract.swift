import Foundation
import Observation
import AVFoundation
import SwiftUI
import RealityKit
import RoomPlan
import UIKit

/// Backend contract implemented by `LiveWitnessBackend` and invoked by `WitnessStore`.
/// All methods are `@MainActor` entry points; heavy work must run off the main thread.
@MainActor
protocol WitnessBackend: AnyObject {
    // Lifecycle & permissions
    func start(launch: LaunchOptions)
    func enterForeground()
    func enterBackground()
    func pauseForModal(allowPassiveCalibration: Bool)
    func resumeFromModal()
    func reconcileSessionIfIdle()
    func retrySession()
    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation)
    func requestCorePermissions() async
    func requestOptionalPermission(_ kind: OptionalPermission) async
    func refreshPermissions()

    // Mode, camera & setup
    func selectMode(_ mode: CaptureMode)
    func selectScanSubmode(_ sub: ScanSubmode)
    func selectHDRISubmode(_ sub: HDRISubmode)
    func selectAudioSubmode(_ sub: AudioSubmode)
    func setFrontCamera(_ front: Bool)
    /// Capture, Scan or Light. Capture films with both cameras unless `store.recordBothCameras` is off.
    func selectViewfinderMode(_ mode: ViewfinderMode)
    /// Saves the preference and, in Capture, switches between one and two cameras in one session change.
    func setRecordBothCameras(_ enabled: Bool)
    /// Saves the setup, applies its defaults and opens its first mode, restarting the session at most once.
    func applySetupMode(_ mode: AppSetupMode)
    /// "Lock for VFX". Flips only what differs from `store.vfxLock`; manual values are left alone.
    func setVFXLock(_ on: Bool)
    func beginToolCapture(_ tool: ToolCapture)
    func endToolCapture()
    func selectBackLens(_ lensName: String)
    func applySetup(_ setup: Setup, previous: Setup?)
    func selectWay(_ wayID: String)
    func tapToFocus(normalizedPoint: CGPoint, lock: Bool)
    func setEVBias(_ ev: Double)
    func toggleAEAFLock()
    func toggleAWBLock()
    func seedManualFromLiveReading()

    // Primary capture actions
    func triggerPrimaryAction()
    func cancelPendingAction()
    func skipCurrentStep()
    func addVFXMarker(label: String)
    func startPostTakeScan(for bundle: RecordingBundle)
    func startAppendCapture(into bundle: RecordingBundle, mode: CaptureMode, submode: String?)

    // Do It All guided workflow
    func startDoItAll()
    func advanceDoItAll(skip: Bool)
    func finishDoItAll()
    func setDoItAllSteps(_ steps: [DoItAllStep])

    // Object Capture & RoomPlan & Face
    func objectCaptureStartDetecting()
    func objectCaptureResetDetection()
    func objectCaptureStartCapturing()
    func objectCaptureRequestShot()
    func objectCaptureBeginNewPass(flipped: Bool)
    func objectCaptureSetAuto(_ enabled: Bool)
    func objectCaptureFinish(reconstructOnDevice: Bool)
    func objectCaptureCancel()
    func roomPlanStart()
    func roomPlanFinish()
    func roomPlanCancel()
    func captureNeutralFace()

    // HDRI / Clean Plate / Chart
    func captureHDRISector()
    func captureAREnvironmentProbe()
    func finishHDRIStitch()
    func resetHDRISession()
    func captureCleanPlate()
    func captureReferenceChart(label: String)

    // Audio / Wild Track / IR
    func refreshAudioRoute()
    func setAudioDataSource(_ name: String)
    func setAudioPolarPattern(_ polar: Setup.Sound.Polar)
    func setInputGain(_ gain: Float)
    func resetClipHold()
    func showSystemMicModePicker()
    func startWildTrack(tag: String, note: String, attachTo: RecordingBundle?)
    func stopWildTrack()
    func startIRCapture(method: IRSnapshot.Method, attachTo: RecordingBundle?)
    func cancelIRCapture()

    // Supervisor tools
    func triggerSlateClap(metadata: SlateMetadata) -> SlateEvent
    func recordSlateFlashPresented(eventID: UUID, tHost: Double)
    func recordTrackingMarkerTap(normalizedPoint: CGPoint, tHost: Double)
    func setSurveyActive(_ active: Bool)
    func addSurveyPoint(kind: SurveyPoint.Kind, label: String?)
    func setSurveyFloorFromReticle()
    func removeLastSurveyPoint()
    func clearSurveyPoints()
    func saveSurvey(attachTo: RecordingBundle?)
    /// Previz: the back camera with tracking on, so markers placed in the room stay pinned and takes carry them.
    /// `store.survey` drives the overlay and the survey point methods above place and remove markers.
    func setPreviz(_ on: Bool)
    func setFlickerAnalysisActive(_ active: Bool)
    func applyFlickerShutter(denominator: Int, mainsHz: Int?)
    func runLensCalibration() async
    func saveACamMetadata(_ meta: ACamMetadata, attachTo: RecordingBundle?)
    func saveSlateMetadata(_ meta: SlateMetadata, attachTo: RecordingBundle?)

    // Prompter & Practical Light (Ride)
    func updatePrompterScript(_ script: String)
    func prompterStep(delta: Int)
    func prompterSeek(wordIndex: Int)
    func prompterReset()
    func prompterTogglePlayPause()
    func prompterSetPaused(_ paused: Bool)
    func refreshSpeechModelStatus() async
    func installSpeechModel() async
    func logRideFrame(tHost: Double, travelM: Double, speedMps: Double, doors: Double, level: Double, headroom: Double)
    func setPracticalLightActive(_ active: Bool, preset: String)

    // Saved Scripts & Script Projects
    func refreshScripts() async
    @discardableResult func saveScript(_ script: ScriptProject) async throws -> ScriptProject
    @discardableResult func importScriptDrafts(_ drafts: [ScriptDraft]) async throws -> [ScriptProject]
    func parseScriptFile(from url: URL) async throws -> [ScriptDraft]
    func setScriptArchived(id: String, archived: Bool) async
    /// Deletes only the saved script file; never deletes recorded `.witness` takes.
    func deleteScript(id: String) async
    /// Switches to Capture, applies optional camera hint & WPM, loads the script, and shows the teleprompter.
    func activateScriptForRecording(_ script: ScriptProject)
    /// Detaches the active script and hides the teleprompter.
    func deactivateScript()
    /// Assigns (or unassigns when `nil`) an existing recording to a script project and refreshes manifest entries.
    @discardableResult func assignRecording(_ bundle: RecordingBundle, to script: ScriptProject?) async -> RecordingBundle?
    /// Packages multiple script takes into a temporary shareable ZIP archive (for Export Best / Export All).
    func exportScriptTakes(_ bundles: [RecordingBundle], scriptTitle: String, label: String) async throws -> URL

    // Recording projects
    func refreshProjects() async
    func setActiveProject(id: String?)
    @discardableResult func createProject(name: String?) async -> Project?
    func renameProject(id: String, to name: String) async
    func deleteProject(id: String, deleteRecordings: Bool) async
    @discardableResult func moveRecording(_ bundle: RecordingBundle, toProject id: String?) async -> RecordingBundle?
    func setChecklistRow(_ kind: ProjectChecklistKind, skipped: Bool, inProject id: String) async
    func exportProject(id: String) async throws -> URL

    // LUT library
    func refreshLUTs()
    func importLUT(from url: URL) async throws -> LUTItem
    func deleteLUT(_ item: LUTItem)
    func selectLUT(filename: String?)

    // Library, Inspector & Media
    func refreshLibrary() async
    func importExternalBundle(from url: URL) async -> RecordingBundle?
    func deleteRecording(_ bundle: RecordingBundle) async
    func deleteEmptyRecordings() async -> Int
    func toggleFlag(_ bundle: RecordingBundle) async
    /// Writes `title` to `info.json`; an empty name removes it. Returns the updated recording.
    func renameRecording(_ bundle: RecordingBundle, to title: String) async -> RecordingBundle?
    func bundleFiles(for bundle: RecordingBundle) async -> [BundleFileGroup]
    func exportAvailability(for bundle: RecordingBundle) async -> ExportAvailability
    func updateRecordingNotes(_ bundle: RecordingBundle, notes: String, slate: SlateMetadata?) async
    func loadDetail(for bundle: RecordingBundle) async -> RecordingDetail?
    func loadThumbnail(for bundle: RecordingBundle, maxSize: CGFloat) async -> UIImage?
    func loadMesh(for detail: RecordingDetail) async -> MeshData
    func loadDepthFrame(stream: DepthStreamRef, index: Int) async -> DepthFrameData?
    func loadWaveform(track: AudioTrackRef, buckets: Int) async -> WaveformData?
    func makePlaybackComposition(for video: VideoStreamRef, look: Setup.Screen.PreviewLook) async -> AVVideoComposition?
    func verifyManifest(for bundle: RecordingBundle) async -> ManifestReport
    func generateManifest(for bundle: RecordingBundle) async -> ManifestReport

    // Export, Storage & Offload
    func startExport(bundle: RecordingBundle, format: ExportFormat, options: ExportOptions)
    func cancelExport()
    func copyBundleToStorage(bundle: RecordingBundle, targetID: String)
    func refreshStorageTargets()
    func addExternalStorageFolder(_ url: URL) async throws
    func removeExternalStorageFolder(id: String)
    func selectStorageTarget(id: String)
    func benchmarkStorageTarget(id: String) async -> Double?
    func setOffloadServer(enabled: Bool, requirePIN: Bool)
    #if DEBUG || targetEnvironment(simulator)
    func seedDemoBundlesIfNeeded(force: Bool) async
    #endif
}

enum OptionalPermission: String, Sendable {
    case location, motion, speech, photos, externalStorage
}

/// The depth streams requested by a camera rig or missing from the opened session.
struct CaptureDepth: Equatable, Sendable {
    var room = false
    var face = false

    func missing(hasRoomDepth: Bool, hasFaceDepth: Bool) -> Self {
        Self(room: room && !hasRoomDepth, face: face && !hasFaceDepth)
    }

    var streamKeys: [String] {
        [room ? "room_depth" : nil, face ? "face_depth" : nil].compactMap { $0 }
    }

    var toast: String? {
        switch (room, face) {
        case (true, true): "LiDAR and face depth off for this camera setup"
        case (true, false): "LiDAR off for this camera setup"
        case (false, true): "Face depth off for this camera setup"
        case (false, false): nil
        }
    }
}

/// Observable state shared by the capture engine and the UI.
/// High-frequency video frames & audio/IMU samples bypass SwiftUI via `frameHub` and `meterHub`.
@MainActor
@Observable
final class WitnessStore {
    @ObservationIgnored var backend: (any WitnessBackend)?
    @ObservationIgnored let frameHub = LiveFrameHub()
    @ObservationIgnored let meterHub = MeterHub()

    // Core configuration & hardware
    var ways = Ways()
    /// On real hardware, starts as `Gear.empty` until `GearDiscovery` finishes so sessions
    /// never open against fake simulator capabilities.
    var gear: Gear = {
        #if targetEnvironment(simulator)
        return .simulatorProfile
        #else
        return .empty
        #endif
    }() {
        didSet {
            if !gear.isEmpty || gear.isSimulated {
                didDiscoverGear = true
            }
        }
    }
    /// `true` once initial `GearDiscovery` has populated `gear` (always `true` in Simulator).
    var didDiscoverGear: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }()
    var isSimulated: Bool = {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }()
    var permissions = PermissionsSnapshot()
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var shouldLockOrientation: Bool {
        if case .between = phase, isFront && !setup.beside { return false }
        return phase.isActivelyRecording || phase == .saving(label: "Saving") || phase.isWaiting
    }

    /// The onboarding choice. Change it with `backend.applySetupMode(_:)`.
    var setupMode: AppSetupMode = AppSetupMode.saved() {
        didSet { setupMode.save() }
    }

    /// Capture records the front and back cameras together. Change it with `backend.setRecordBothCameras(_:)`.
    var recordBothCameras: Bool = BothCamerasPreference.saved() {
        didSet { UserDefaults.standard.set(recordBothCameras, forKey: BothCamerasPreference.defaultsKey) }
    }

    // Active mode & session
    var mode: CaptureMode = .take {
        didSet {
            guard appendTarget != nil, !Self.keepsAppendTarget(from: oldValue, to: mode) else { return }
            if oldValue == .hdri && !doItAll.active { backend?.resetHDRISession() } // Guided Set resets on entry.
            appendTarget = nil
        }
    }

    nonisolated static func keepsAppendTarget(from: CaptureMode, to: CaptureMode) -> Bool {
        from == to || ((from == .take || from == .dual) && (to == .take || to == .dual))
    }

    var scanSubmode: ScanSubmode = .lidar
    var hdriSubmode: HDRISubmode = .probe
    var audioSubmode: AudioSubmode = .wild
    var isFront: Bool = false
    var sessionOwner: SessionOwner = .none
    var isSessionReady: Bool = false
    /// What is wrong with the camera, or nil. Expected pauses (a sheet, the background) are never problems.
    var sessionProblem: SessionProblem?
    /// The plain text of `sessionProblem`. Setting a string stores it as a problem with no kind of its own.
    var sessionError: String? {
        get { sessionProblem?.text }
        set {
            guard let newValue else {
                sessionProblem = nil
                return
            }
            if sessionProblem?.text != newValue {
                sessionProblem = SessionProblem(.other, detail: newValue)
            }
        }
    }
    /// What the running camera lacks compared with the chosen setup, or nil when it runs as chosen.
    var lighterSetup: LighterSetup?
    /// An object scan is opening its camera.
    var isObjectScanStarting: Bool = false
    /// A tracked (ARKit) preview is on screen and has not drawn its first frame yet.
    var isTrackedPreviewStarting: Bool = false
    var phase: CapturePhase = .idle
    var elapsedSeconds: Double = 0
    var activeBundleName: String?
    var appendTarget: RecordingBundle?
    var doItAll = DoItAllState()
    var liveMarkers: [VFXMarker] = []
    var cameraControlFullscreen: Bool = false

    // Live readings & telemetry (updated ~2–10 Hz by the capture engine)
    var reading = CameraReading() {
        didSet {
            let locks = reading.locks
            if locks != readingLocks { readingLocks = locks }
            guard !hasReading else { return }
            // The locks can be set before the camera reports.
            var untouched = CameraReading()
            untouched.aeLocked = reading.aeLocked
            untouched.awbLocked = reading.awbLocked
            untouched.afLocked = reading.afLocked
            if reading != untouched { hasReading = true }
        }
    }
    /// Turns true at the first real reading of a launch and stays true, so a restart keeps the last values.
    private(set) var hasReading = false
    /// The lock flags of `reading`, for views that must not be rebuilt by every reading.
    private(set) var readingLocks = CameraReading.Locks()
    let telemetry = LiveTelemetry()
    var audioRoute = AudioRouteInfo()
    var audioSummary = AudioMeterSnapshot()
    var sun: SunPositionInfo?
    var coachHint: CoachHint?
    var postTakeBanner: PostTakeBanner?
    var focusPoint: CGPoint?
    var focusLocked: Bool = false
    var whiteBalanceLocked: Bool = false
    var hasSecondaryFeed: Bool = false
    private(set) var lastDepthStepDown = CaptureDepth()
    var activePreviewAspect: CGFloat = 16.0 / 9.0
    var statusToast: String?

    // Mode-specific snapshots
    var scanProgress = ScanProgress()
    var objectCapture = ObjectCaptureSnapshot()
    var roomPlan = RoomPlanSnapshot()
    var hdriProgress = HDRIProgress()
    var irSnapshot = IRSnapshot()
    var isRecordingWildTrack: Bool = false
    var wildTrackElapsed: Double = 0
    var wildTrackTag: String = "Dialogue"
    var recentWildTracks: [WildTrackInfo] = []
    var survey = SurveySnapshot()
    /// Previz is on: the viewfinder is the tracked back camera and `survey` holds its markers.
    var previzActive = false
    var previzStarting = false
    var flicker = FlickerReading()
    var calibrations: [LensCalibrationSummary] = []
    var isCalibrating: Bool = false
    var calibrationNote: String?

    // Supervisor metadata & tools
    var slate = SlateMetadata()
    var lastSlateEvent: SlateEvent?
    var acam = ACamMetadata()
    var trackingMarkers = TrackingMarkerConfig()
    var prompter = PrompterState()
    var scripts: [ScriptProject] = []
    var isLoadingScripts: Bool = false
    var activeScriptID: String?
    /// Queued script import waiting for an active recording to finish before presenting confirmation.
    var pendingScriptImport: PendingScriptImport?
    var isRideActive: Bool = false
    var rideDoorsOpen: Bool = false
    var luts: [LUTItem] = []

    // Native framework preview hosts (populated by the capture engine on real hardware when active)
    var objectCaptureSession: ObjectCaptureSession?
    var roomCaptureView: RoomCaptureView?
    /// True while Room prepares its view and starts the capture session.
    var isRoomScanStarting = false
    var arPreviewView: UIView?

    // Library, storage, export, offload, recovery
    var recordings: [RecordingBundle] = []
    var projects: [Project] = []
    var projectSummaries: [ProjectSummary] = []
    /// Nil means the next new recording starts a project.
    var activeProjectID: String?
    var didRestoreProject = false
    var activeProject: ProjectSummary? {
        guard let activeProjectID else { return nil }
        return projectSummaries.first { $0.id == activeProjectID }
    }
    var isLoadingLibrary: Bool = false
    var latestThumbnail: UIImage?
    /// The first library scan and any thumbnail lookup have finished, even if there was no picture.
    var didLoadLibrary = false
    var autoSaveProgress: Double? // observable (fixes v1 Saver bug!)
    var exportProgress: ExportProgress?
    var storageTargets: [StorageTarget] = []
    var offload = OffloadStatus()
    var recoveries: [RecoveryReport] = []
    var manifestProgress: [String: ManifestReport] = [:]

    // Launch options
    var launch = LaunchOptions.current()
    #if DEBUG || targetEnvironment(simulator)
    /// Stages a launch where the camera screen knows nothing yet: for good when infinite, else for that many seconds.
    var debugLaunchHold: Double?
    #endif

    var setup: Setup {
        get { ways.setup }
        set {
            let old = ways.setup
            guard old != newValue else { return }
            ways.setup = newValue
            backend?.applySetup(newValue, previous: old)
        }
    }

    var activeCamera: Setup.Camera {
        // Slate sync, timecode and matched exposure all need the actual lens and frame rate.
        if previzActive { return PrevizState.trackedSetup(setup, gear: gear).back }
        return setup[keyPath: setup.lead(front: isFront)]
    }

    var currentClash: Gear.Clash? {
        guard didDiscoverGear, mode == .take || mode == .dual || mode == .doItAll else { return nil }
        let effective = effectiveSetup()
        return gear.clash(effective, front: effectiveIsFront(for: effective))
    }

    var activeStorageTarget: StorageTarget? {
        storageTargets.first { $0.id == setup.files.storageTargetID } ?? storageTargets.first
    }

    var lastRecording: RecordingBundle? { recordings.first }

    var activeScript: ScriptProject? {
        guard let activeScriptID else { return nil }
        return scripts.first { $0.id == activeScriptID }
    }

    var activeScriptNextTakeNumber: Int {
        guard let activeScriptID else { return 1 }
        return ScriptTakeHelper.nextTakeNumber(for: activeScriptID, in: recordings)
    }

    func takes(for scriptID: String) -> [RecordingBundle] {
        ScriptTakeHelper.takes(for: scriptID, in: recordings)
    }

    func nextTakeNumber(for scriptID: String) -> Int {
        ScriptTakeHelper.nextTakeNumber(for: scriptID, in: recordings)
    }

    func updateSetup(_ mutate: (inout Setup) -> Void) {
        var copy = setup
        mutate(&copy)
        setup = copy
    }

    func showToast(_ message: String) {
        statusToast = message
    }

    // Keep the last camera result across pauses and mode changes so returning doesn't repeat the toast.
    var hasActiveDepthStepDown: Bool {
        guard case .avCapture = sessionOwner else { return false }
        return lastDepthStepDown.room || lastDepthStepDown.face
    }

    func updateDepthStepDown(_ dropped: CaptureDepth) {
        guard dropped != lastDepthStepDown else { return }
        dismissDepthToast()
        lastDepthStepDown = dropped
        if case .countdown = phase { return }
        if !phase.isActivelyRecording, !phase.isWaiting, let message = dropped.toast {
            showToast(message)
        }
    }

    func dismissDepthToast() {
        if let message = lastDepthStepDown.toast, statusToast == message { statusToast = nil }
    }

    func hostTimeNow() -> Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }
}