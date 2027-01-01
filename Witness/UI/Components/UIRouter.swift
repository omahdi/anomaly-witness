import SwiftUI
import UIKit
import AVFoundation
import Metal
import CoreVideo
import Observation
import os

// MARK: - Navigation & Tab Enums

/// Pages pushed inside the Controls sheet.
enum ControlsPage: String, Hashable, Sendable { case pro }

enum SettingsPage: String, Hashable, Sendable { case advanced }

enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome, records, permissions

    #if DEBUG || targetEnvironment(simulator)
    /// The step, then optional preview flags after a dash: `records-unknown`, `welcome-tour`.
    init(launchArg: String?) {
        switch launchArg?.lowercased().split(separator: "-").first {
        case "records", "1": self = .records
        case "permissions", "perms", "2": self = .permissions
        default: self = .welcome
        }
    }
    #endif
}

enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case preview, space, info

    var id: String { rawValue }
    var label: String {
        switch self {
        case .preview: "Preview"
        case .space: "3D"
        case .info: "Info"
        }
    }

    #if DEBUG || targetEnvironment(simulator)
    init?(launchArg: String?) {
        guard let raw = launchArg?.lowercased() else { return nil }
        switch raw {
        case "preview", "video", "depth", "audio", "split": self = .preview
        case "3d", "space", "mesh": self = .space
        case "info", "data": self = .info
        default: return nil
        }
    }
    #endif
}

/// The Library's two halves: projects, or every recording on its own.
enum LibrarySection: String, CaseIterable, Identifiable, Sendable {
    case projects, recordings

    var id: String { rawValue }
    var label: String {
        switch self {
        case .projects: "Projects"
        case .recordings: "All recordings"
        }
    }
}

/// Filters for All recordings.
enum LibraryFilter: String, CaseIterable, Identifiable, Sendable {
    case all, scripts, takes, scans, light

    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: "All"
        case .scripts: "Scripts"
        case .takes: "Takes"
        case .scans: "Scans"
        case .light: "Light"
        }
    }

    func matches(_ bundle: RecordingBundle) -> Bool {
        switch self {
        case .all: true
        case .scripts: bundle.scriptID != nil
        case .takes: bundle.hasVideo && !bundle.isScan
        case .scans: bundle.hasMesh || bundle.hasObjectScan || bundle.hasRoomPlan || bundle.hasFaceScan
        case .light: bundle.hasHDRI || bundle.hasCleanPlate
        }
    }
}

/// Screens pushed inside the Library sheet.
enum LibraryRoute: Hashable, Sendable {
    case take(RecordingBundle)
    case files(RecordingBundle)
    case script(String)
    case project(String)
}

/// Screens pushed inside the Scripts sheet.
enum ScriptRoute: Hashable, Sendable {
    case detail(String)
}

/// Sheets presented on top of the Library, so Export returns to the take it came from.
enum LibrarySheet: Identifiable, Equatable, Sendable {
    case export(RecordingBundle)
    case offload(RecordingBundle?)

    var id: String {
        switch self {
        case .export(let bundle): "export_\(bundle.id)"
        case .offload(let bundle): "offload_\(bundle?.id ?? "all")"
        }
    }
}

enum SpaceShadingMode: String, CaseIterable, Identifiable, Sendable {
    case clay, color, classes, wire

    var id: String { rawValue }
    var label: String {
        switch self {
        case .clay: "Clay"
        case .color: "Color"
        case .classes: "Classes"
        case .wire: "Wire"
        }
    }
}

enum ActiveSheet: Identifiable, Equatable {
    case tools
    case audio
    case acam
    case flicker
    case calibration
    case prompter
    case scripts
    case scriptImport(PendingScriptImport)
    case projects
    case library
    case export(RecordingBundle)
    case offload(RecordingBundle?)
    case settings

    var id: String {
        switch self {
        case .tools: "tools"
        case .audio: "audio"
        case .acam: "acam"
        case .flicker: "flicker"
        case .calibration: "calibration"
        case .prompter: "prompter"
        case .scripts: "scripts"
        case .scriptImport(let pending): "script_import_\(pending.id.uuidString)"
        case .projects: "projects"
        case .library: "library"
        case .export(let b): "export_\(b.id)"
        case .offload(let b): "offload_\(b?.id ?? "all")"
        case .settings: "settings"
        }
    }

    /// Sheets that should pause the live camera session while presented.
    var pausesCamera: Bool {
        switch self {
        case .library, .export, .offload, .settings:
            true
        case .tools, .audio, .acam, .flicker, .calibration, .prompter, .scripts, .scriptImport, .projects:
            false
        }
    }

    var allowsPassiveCalibration: Bool {
        switch self {
        case .library, .settings: true
        default: false
        }
    }
}

enum ActiveCover: Identifiable, Equatable {
    case slate
    case markers(checkerboard: Bool)
    case ride

    var id: String {
        switch self {
        case .slate: "slate"
        case .markers(let cb): cb ? "markers_grid" : "markers"
        case .ride: "ride"
        }
    }
}

/// Queued modal presentation serialized behind an in-flight sheet, portrait Pro drawer, or cover dismissal.
enum PendingPresentation: Equatable {
    case sheet(ActiveSheet)
    case cover(ActiveCover)
    case controls(ControlsPage?, tall: Bool = false)
}

/// Centralized UI navigation and presentation coordinator.
@MainActor
@Observable
final class WitnessRouter {
    /// `@AppStorage` key: true shows the Library as a list instead of posters.
    nonisolated static let libraryListKey = "witness.library.list"
    nonisolated static let proStripKey = "witness.proStrip.v1"

    /// The strip of pro controls over the picture. Stays on once turned on.
    var isProStripOn: Bool = UserDefaults.standard.bool(forKey: WitnessRouter.proStripKey) {
        didSet { UserDefaults.standard.set(isProStripOn, forKey: Self.proStripKey) }
    }
    var isControlsOpen: Bool = false
    var controlsPath: [ControlsPage] = []
    var controlsDetent: PresentationDetent = .medium
    var activeSheet: ActiveSheet?
    var activeCover: ActiveCover?
    var showOnboarding: Bool = false
    var onboardingStep: OnboardingStep = .welcome
    #if DEBUG || targetEnvironment(simulator)
    /// `-screen gallery -tab <name>[:<arg>]` shows one new view on its own for simulator screenshots.
    var debugGallery: String?
    /// `-prodial <control>[:help]` opens the Pro strip on that dial.
    var debugDial: String?
    /// `-camerastate starting|slow|stalled` holds that wait. Problems are staged in the store.
    var debugCameraState: CameraState?
    /// `-camerastate <name>+open` unfolds the explainer too.
    var debugOpensExplainers = false
    #endif
    var librarySection: LibrarySection = .projects
    var libraryFilter: LibraryFilter = .all
    var libraryPath: [LibraryRoute] = []
    var librarySheet: LibrarySheet?
    var scriptsPath: [ScriptRoute] = []
    var showPrompterControls: Bool = false
    var inspectorTab: InspectorTab = .preview
    /// Tab asked for by `openInspector`. nil lets the take choose.
    var requestedInspectorTab: InspectorTab?
    var exportExpanded: Bool = false
    var settingsPath: [SettingsPage] = []
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var isLandscape: Bool = false {
        didSet {
            // Avoid colliding a portrait Pro sheet with an open/dismissing modal when rotating from landscape.
            if oldValue && !isLandscape && isControlsOpen &&
                (activeSheet != nil || activeCover != nil || isSheetPresented || isCoverPresented || isDismissing) {
                isControlsOpen = false
            }
        }
    }
    var pendingPresentation: PendingPresentation?
    private(set) var isDismissing: Bool = false

    // Shared audio-stage state (used by AudioModeStageView & ShutterDockView).
    var audioAttachToLast: Bool = false
    var wildNoteDraft: String = ""
    var selectedIRMethod: IRSnapshot.Method = .clap

    /// Tracks whether each SwiftUI modal presenter in `RootView` is actually active so transitions
    /// never wait on an `onDismiss` that will not fire (e.g. dock-only, onboarding, or camera denied).
    @ObservationIgnored var isPortraitControlsPresented: Bool = false
    @ObservationIgnored var isSheetPresented: Bool = false
    @ObservationIgnored var isCoverPresented: Bool = false
    @ObservationIgnored private var dismissWatchdogTask: Task<Void, Never>?
    @ObservationIgnored var onRequestOrientation: ((UIInterfaceOrientationMask) -> Void)?
    @ObservationIgnored let scopeBox = ScopeDataBox()

    var pendingSheet: ActiveSheet? {
        get {
            if case .sheet(let sheet) = pendingPresentation { return sheet }
            return nil
        }
        set {
            if let newValue {
                pendingPresentation = .sheet(newValue)
            } else if case .sheet = pendingPresentation {
                pendingPresentation = nil
            }
        }
    }

    var pendingCover: ActiveCover? {
        get {
            if case .cover(let cover) = pendingPresentation { return cover }
            return nil
        }
        set {
            if let newValue {
                pendingPresentation = .cover(newValue)
            } else if case .cover = pendingPresentation {
                pendingPresentation = nil
            }
        }
    }

    /// True when the phone is rotated such that the Dynamic Island sits on the right (`landscapeLeft`).
    var isLandscapeLeft: Bool {
        isLandscape && interfaceOrientation == .landscapeLeft
    }

    /// True when any modal sheet or full-screen cover is open (excluding the docked/medium ProDrawer).
    var hasBlockingModal: Bool {
        activeSheet != nil || activeCover != nil || showOnboarding
    }

    func openControls(_ page: ControlsPage? = nil, tall: Bool = false) {
        controlsPath = page.map { [$0] } ?? []
        controlsDetent = tall ? .large : .medium
        if isDismissing {
            pendingPresentation = .controls(page, tall: tall)
            return
        }
        if isSheetPresented || isCoverPresented {
            pendingPresentation = .controls(page, tall: tall)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeSheet = nil
        activeCover = nil
        isControlsOpen = true
    }

    func closeControls() {
        if case .controls = pendingPresentation {
            pendingPresentation = nil
        }
        guard isControlsOpen else { return }
        isControlsOpen = false
        if isPortraitControlsPresented {
            beginDismissing()
        }
    }

    func openSheet(_ sheet: ActiveSheet) {
        if activeSheet == sheet && !isDismissing {
            pendingPresentation = nil
            return
        }
        if !isLandscape {
            isControlsOpen = false
        }
        if isDismissing {
            pendingPresentation = .sheet(sheet)
            return
        }
        if isPortraitControlsPresented || isSheetPresented || isCoverPresented {
            pendingPresentation = .sheet(sheet)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeCover = nil
        activeSheet = sheet
    }

    func openCover(_ cover: ActiveCover) {
        if activeCover == cover && !isDismissing {
            pendingPresentation = nil
            return
        }
        isControlsOpen = false
        if isDismissing {
            pendingPresentation = .cover(cover)
            return
        }
        if isPortraitControlsPresented || isSheetPresented || isCoverPresented {
            pendingPresentation = .cover(cover)
            activeSheet = nil
            activeCover = nil
            beginDismissing()
            return
        }
        pendingPresentation = nil
        activeSheet = nil
        activeCover = cover
    }

    func noteDismissalInFlight() {
        guard isPortraitControlsPresented || isSheetPresented || isCoverPresented else { return }
        beginDismissing()
    }

    func handleSheetDismissed() {
        guard !isPortraitControlsPresented && !isSheetPresented && !isCoverPresented else {
            return
        }
        cancelDismissWatchdog()
        isDismissing = false
        guard activeSheet == nil && activeCover == nil else { return }
        guard let next = pendingPresentation else { return }
        pendingPresentation = nil
        switch next {
        case .cover(let cover):
            isControlsOpen = false
            activeCover = cover
        case .sheet(let sheet):
            if !isLandscape { isControlsOpen = false }
            activeSheet = sheet
        case .controls(let page, let tall):
            controlsPath = page.map { [$0] } ?? []
            controlsDetent = tall ? .large : .medium
            isControlsOpen = true
        }
    }

    /// Opens on Projects. Asking for a filter opens All recordings instead.
    func openLibrary(filter: LibraryFilter? = nil) {
        librarySection = filter == nil ? .projects : .recordings
        if let filter { libraryFilter = filter }
        requestedInspectorTab = nil
        libraryPath = []
        openSheet(.library)
    }

    func openScripts(scriptID: String? = nil) {
        scriptsPath = scriptID.map { [.detail($0)] } ?? []
        openSheet(.scripts)
    }

    /// Opens a script project in-place when inside Library, otherwise inside the Scripts sheet.
    func openScriptDetail(_ scriptID: String) {
        if activeSheet == .library {
            librarySheet = nil
            if libraryPath.last == .script(scriptID) { return }
            if let idx = libraryPath.lastIndex(of: .script(scriptID)) {
                libraryPath = Array(libraryPath.prefix(through: idx))
            } else {
                libraryPath.append(.script(scriptID))
            }
        } else {
            openScripts(scriptID: scriptID)
        }
    }

    /// Opens a take from a Script Project so Back returns directly to that Script Project.
    func openScriptTake(_ bundle: RecordingBundle, fromScriptID scriptID: String) {
        requestedInspectorTab = nil
        if activeSheet == .library {
            librarySheet = nil
            libraryPath.append(.take(bundle))
        } else {
            libraryPath = [.script(scriptID), .take(bundle)]
            openSheet(.library)
        }
    }

    /// Opens a project in place when inside the Library, otherwise opens the Library on it.
    func openProject(_ id: String) {
        librarySection = .projects
        if activeSheet == .library {
            librarySheet = nil
            libraryPath.append(.project(id))
        } else {
            requestedInspectorTab = nil
            libraryPath = [.project(id)]
            openSheet(.library)
        }
    }

    /// Opens a take from the camera's project sheet, so Back leads to its project.
    func openProjectTake(_ bundle: RecordingBundle, projectID: String) {
        requestedInspectorTab = nil
        librarySection = .projects
        libraryPath = [.project(projectID), .take(bundle)]
        openSheet(.library)
    }

    func openScriptImport(_ pending: PendingScriptImport) {
        openSheet(.scriptImport(pending))
    }

    /// Opens a take inside the Library, so Back always leads to every recording.
    func openInspector(_ bundle: RecordingBundle, tab: InspectorTab? = nil) {
        requestedInspectorTab = tab
        librarySection = .recordings
        libraryPath = [.take(bundle)]
        openSheet(.library)
    }

    /// Pushes a take from inside the Library. The take picks its own best tab.
    func pushTake(_ bundle: RecordingBundle) {
        requestedInspectorTab = nil
        libraryPath.append(.take(bundle))
    }

    /// Back from a take or Browse Files.
    func popLibrary() {
        if !libraryPath.isEmpty { libraryPath.removeLast() }
    }

    func openFiles(_ bundle: RecordingBundle) {
        if activeSheet == .library {
            librarySheet = nil
            libraryPath.append(.files(bundle))
        } else {
            requestedInspectorTab = nil
            libraryPath = [.take(bundle), .files(bundle)]
            openSheet(.library)
        }
    }
    func openExport(_ bundle: RecordingBundle, expanded: Bool = false) {
        exportExpanded = expanded
        if activeSheet == .library || activeSheet == .scripts { librarySheet = .export(bundle) } else { openSheet(.export(bundle)) }
    }

    func openOffload(_ bundle: RecordingBundle? = nil) {
        if activeSheet == .library || activeSheet == .scripts { librarySheet = .offload(bundle) } else { openSheet(.offload(bundle)) }
    }

    func openSettings(_ page: SettingsPage? = nil) {
        settingsPath = page.map { [$0] } ?? []
        openSheet(.settings)
    }

    func openMarkers(checkerboard: Bool = false) {
        openCover(.markers(checkerboard: checkerboard))
    }

    func dismissAll() {
        pendingPresentation = nil
        let hadPresented = isPortraitControlsPresented || isSheetPresented || isCoverPresented
        activeSheet = nil
        activeCover = nil
        isControlsOpen = false
        librarySheet = nil
        if hadPresented {
            beginDismissing()
        } else {
            cancelDismissWatchdog()
            isDismissing = false
        }
    }

    func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        onRequestOrientation?(mask)
    }

    private func beginDismissing() {
        isDismissing = true
        dismissWatchdogTask?.cancel()
        // Safety fallback in case UIKit/SwiftUI drops an `onDismiss` callback during rotation or teardown.
        dismissWatchdogTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.isDismissing else { return }
            if self.activeSheet == nil { self.isSheetPresented = false }
            if self.activeCover == nil { self.isCoverPresented = false }
            self.isPortraitControlsPresented = false
            self.handleSheetDismissed()
        }
    }

    private func cancelDismissWatchdog() {
        dismissWatchdogTask?.cancel()
        dismissWatchdogTask = nil
    }
}

// MARK: - GPU Scope Data Mailbox (zero CPU pixel readback; compact histogram/waveform bins)

struct ScopeSnapshot: Sendable {
    static let bins = 128
    static let waveWidth = 128
    static let waveHeight = 64

    var version: UInt64 = 0
    var mode: Setup.Screen.Scope = .off
    /// 128 bins each (R, G, B, Luma).
    var histR: [UInt32] = []
    var histG: [UInt32] = []
    var histB: [UInt32] = []
    var histL: [UInt32] = []
    /// Row-major `waveWidth * waveHeight` (y = 0 is 0 IRE bottom, y = 63 is 100 IRE top).
    var waveL: [UInt16] = []
    var waveR: [UInt16] = []
    var waveG: [UInt16] = []
    var waveB: [UInt16] = []
    var maxHist: UInt32 = 1
    var maxWave: UInt16 = 1
}

final class ScopeDataBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: ScopeSnapshot())
    func push(_ snapshot: ScopeSnapshot) {
        lock.withLock {
            guard snapshot.version > $0.version else { return }
            $0 = snapshot
        }
    }
    func latest() -> ScopeSnapshot {
        lock.withLock { $0 }
    }
    func clear() {
        lock.withLock {
            var empty = ScopeSnapshot()
            empty.version = $0.version
            empty.mode = .off
            $0 = empty
        }
    }
}

// MARK: - Live Synced Video Frame for 3D Camera Frustum

final class SpaceVideoGlimpse: @unchecked Sendable {
    struct FrameLease: @unchecked Sendable {
        let texture: MTLTexture
        let cvTexture: CVMetalTexture
        let pixelBuffer: CVPixelBuffer
    }

    let output: AVPlayerItemVideoOutput
    private let lock = NSLock()
    private var _isComposedUpright: Bool = false
    private var _texture: MTLTexture?
    private var _textureSize: CGSize = .zero
    private var _generation: UInt64 = 0
    private var cache: CVMetalTextureCache?
    private var keptLease: FrameLease?
    private var framesSinceFlush: Int = 0

    /// True when the `AVPlayerItem` has a `videoComposition` that already rotates frames upright.
    var isComposedUpright: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isComposedUpright
        }
        set {
            lock.lock()
            _isComposedUpright = newValue
            lock.unlock()
        }
    }

    var texture: MTLTexture? {
        lock.lock()
        defer { lock.unlock() }
        return _texture
    }

    var textureSize: CGSize {
        lock.lock()
        defer { lock.unlock() }
        return _textureSize
    }

    /// Monotonic counter incremented on every `reset()` so `SpaceView` detects look/item swaps while paused.
    var generation: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _generation
    }

    init() {
        output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
    }

    func reset() {
        lock.lock()
        keptLease = nil
        _texture = nil
        _textureSize = .zero
        _generation &+= 1
        framesSinceFlush = 0
        if let cache {
            CVMetalTextureCacheFlush(cache, 0)
        }
        lock.unlock()
    }

    /// Pulls the latest decoded frame for the current host time (or explicit `itemTime` while scrubbing).
    @discardableResult
    func refresh(device: MTLDevice, explicitTime: CMTime? = nil) -> MTLTexture? {
        refreshLease(device: device, explicitTime: explicitTime)?.texture
    }

    func refreshLease(device: MTLDevice, explicitTime: CMTime? = nil) -> FrameLease? {
        lock.lock()
        defer { lock.unlock() }
        let t = explicitTime ?? output.itemTime(forHostTime: CACurrentMediaTime())
        guard t.isValid, t.isNumeric else { return keptLease }
        if output.hasNewPixelBuffer(forItemTime: t),
           let pb = output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
            if cache == nil {
                CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
            }
            if let cache {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                var cvTex: CVMetalTexture?
                if CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .bgra8Unorm, w, h, 0, &cvTex) == kCVReturnSuccess,
                   let cvTex,
                   let mtl = CVMetalTextureGetTexture(cvTex) {
                    keptLease = FrameLease(texture: mtl, cvTexture: cvTex, pixelBuffer: pb)
                    _texture = mtl
                    _textureSize = CGSize(width: w, height: h)
                    framesSinceFlush += 1
                    if framesSinceFlush >= 60 {
                        framesSinceFlush = 0
                        CVMetalTextureCacheFlush(cache, 0)
                    }
                }
            }
        }
        return keptLease
    }
}

// MARK: - Viewfinder Render Config & Aspect-Fit Geometry

struct ViewfinderRenderConfig: Equatable, Sendable {
    enum ContentMode: Equatable, Sendable { case fit, fill }

    var isSecondary: Bool = false
    var isPiP: Bool = false
    var isSimulated: Bool = false
    var contentMode: ContentMode = .fit
    var mode: CaptureMode = .take
    var scanSubmode: ScanSubmode = .lidar
    var hdriSubmode: HDRISubmode = .probe
    var isFront: Bool = false
    var colour: Setup.Colour = .log2
    var look: Setup.Screen.PreviewLook = .rec709
    var falseColor: Bool = false
    var zebras: Bool = false
    var zebraThreshold: Float = 0.95
    var zebraRGB: Bool = true
    var peaking: Bool = false
    var peakingSensitivity: Float = 0.5
    var peakingColor: Setup.Screen.PeakingColor = .green
    var showConfidence: Bool = false
    var scope: Setup.Screen.Scope = .off
    var evBias: Float = 0
    var iso: Float = 200
    var shutterSeconds: Float = 1.0 / 60.0
    var kelvin: Float = 5600
    var tint: Float = 0
    var aperture: Float = 1.6
    var manualExposure: Bool = false
    var manualWB: Bool = false
    var lensName: String = "wide"
    var hdriAzimuthDeg: Float = 0
    var hdriElevationDeg: Float = 0
    var reduceMotion: Bool = false
    var activePreviewAspect: CGFloat = 16.0 / 9.0
    var interfaceOrientation: UIInterfaceOrientation = .portrait
    var isPaused: Bool = false
    /// Keeps the last presented CAMetalLayer drawable on screen (without retaining any CVPixelBuffer)
    /// while a mode/camera switch is in flight so SwiftUI can blur it instead of flashing black.
    var holdLastFrame: Bool = false

    /// Cinema monitoring overlays (false color, zebras, peaking, frame guides, safe areas, scopes)
    /// are suppressed in Scan, HDRI, and AR Survey modes so they never collide with capture guides.
    @MainActor
    static func suppressesCinemaOverlays(store: WitnessStore) -> Bool {
        if store.survey.active { return true }
        if store.mode == .scan || store.mode == .hdri { return true }
        if store.mode == .doItAll, store.doItAll.active,
           store.doItAll.current == .scan || store.doItAll.current == .hdri {
            return true
        }
        return false
    }

    @MainActor
    static func from(
        store: WitnessStore,
        isSecondary: Bool = false,
        contentMode: ContentMode = .fit,
        reduceMotion: Bool,
        isPaused: Bool = false
    ) -> ViewfinderRenderConfig {
        let s = store.setup
        let cam = isSecondary ? s[keyPath: s.second(front: store.isFront)] : store.activeCamera
        // Populate exposure/WB/HDRI-angle fields only when simulated (and manual when applicable)
        // so real-hardware auto-exposure telemetry never triggers redundant `configChanged` renders.
        let isSim = store.isSimulated
        let manualExp = isSim && s.light.way == .hand
        let manualWB = isSim && s.light.whiteByHand
        let evBias: Float = (isSim && !manualExp) ? Float(s.light.evBias) : 0
        let shutter: Float = manualExp ? Float(s.light.seconds(cam.fps)) : (1.0 / 60.0)
        let iso: Float = manualExp ? Float(s.light.iso) : 200
        let aperture: Float = manualExp ? Float(s.light.aperture > 0 ? s.light.aperture : store.reading.aperture) : 1.6
        let kelvin: Float = manualWB ? Float(s.light.kelvin) : 5600
        let tint: Float = manualWB ? Float(s.light.tint) : 0
        let hdriAz: Float = isSim ? Float(store.hdriProgress.currentAzimuthDeg) : 0
        let hdriEl: Float = isSim ? Float(store.hdriProgress.currentElevationDeg) : 0
        let previewAspect: CGFloat = (!isSecondary && cam.width > 0 && cam.height > 0 && cam.width < cam.height && store.activePreviewAspect >= 1.0)
            ? (CGFloat(cam.width) / CGFloat(cam.height))
            : store.activePreviewAspect
        let showScanDepth = !isSecondary && (
            (store.phase == .scanning && !(store.mode == .scan && store.scanSubmode == .face)) ||
            (store.mode == .take && s.what == .scan && s.scan.showConfidence) ||
            (store.mode == .scan && store.scanSubmode == .lidar && s.scan.showConfidence) ||
            (store.mode == .doItAll && store.doItAll.active && store.doItAll.current == .scan && s.scan.showConfidence)
        )
        let suppressCinema = isSecondary || suppressesCinemaOverlays(store: store)
        return ViewfinderRenderConfig(
            isSecondary: isSecondary,
            isSimulated: isSim,
            contentMode: contentMode,
            mode: store.mode,
            scanSubmode: store.scanSubmode,
            hdriSubmode: store.hdriSubmode,
            isFront: isSecondary ? (s.beside ? !s.screen.me : !store.isFront) : (s.beside ? s.screen.me : store.isFront),
            colour: cam.colour,
            look: s.screen.look,
            falseColor: suppressCinema ? false : s.screen.falseColor,
            zebras: suppressCinema ? false : s.screen.burnt,
            zebraThreshold: Float(s.screen.zebraThreshold),
            zebraRGB: s.screen.zebraRGB,
            peaking: suppressCinema ? false : s.screen.sharp,
            peakingSensitivity: Float(s.screen.peakingSensitivity),
            peakingColor: s.screen.peakingColor,
            showConfidence: showScanDepth,
            scope: suppressCinema ? .off : s.screen.scope,
            evBias: evBias,
            iso: iso,
            shutterSeconds: shutter,
            kelvin: kelvin,
            tint: tint,
            aperture: aperture,
            manualExposure: manualExp,
            manualWB: manualWB,
            lensName: cam.lens,
            hdriAzimuthDeg: hdriAz,
            hdriElevationDeg: hdriEl,
            reduceMotion: reduceMotion,
            activePreviewAspect: previewAspect,
            interfaceOrientation: store.interfaceOrientation,
            isPaused: isPaused
        )
    }
}

enum ViewfinderGeometry {
    /// Returns the upright width/height aspect ratio for the current UI orientation.
    /// Respects explicit portrait formats (e.g. `w < h`) as well as rotated landscape sensors (16:9, 4:3).
    static func displayAspect(rawAspect: CGFloat, isLandscape: Bool, camera: Setup.Camera? = nil) -> CGFloat {
        if let camera, camera.width > 0, camera.height > 0, camera.width < camera.height {
            if rawAspect.isFinite, rawAspect > 0.1, rawAspect < 1.0 {
                return rawAspect
            }
            return CGFloat(camera.width) / CGFloat(camera.height)
        }
        let base: CGFloat
        if rawAspect.isFinite, rawAspect > 0.1, rawAspect < 10.0 {
            base = rawAspect
        } else if let camera, camera.width > 0, camera.height > 0 {
            base = CGFloat(camera.width) / CGFloat(camera.height)
        } else {
            base = 16.0 / 9.0
        }
        // Preserve explicit portrait formats (w < h); rotate landscape sensor aspects with the UI.
        if base < 1.0 {
            return base
        }
        return isLandscape ? base : (1.0 / base)
    }

    /// Computes exact aspect-fit (or aspect-fill) rect centered inside `container`.
    static func fittedRect(in container: CGSize, aspect: CGFloat, fill: Bool = false) -> CGRect {
        guard container.width > 1, container.height > 1, aspect.isFinite, aspect > 0.05 else {
            return CGRect(origin: .zero, size: container)
        }
        let containerAspect = container.width / container.height
        let w: CGFloat
        let h: CGFloat
        if fill ? (containerAspect > aspect) : (containerAspect < aspect) {
            w = container.width
            h = container.width / aspect
        } else {
            h = container.height
            w = container.height * aspect
        }
        return CGRect(
            x: (container.width - w) * 0.5,
            y: (container.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    /// Maps a tap point in `container` coordinates into normalized `0...1` inside `fittedRect`.
    /// Returns `nil` if the tap landed outside the active picture (in letterbox/pillarbox bars).
    static func normalizedPoint(for location: CGPoint, in fittedRect: CGRect) -> CGPoint? {
        guard fittedRect.width > 1, fittedRect.height > 1, fittedRect.contains(location) else {
            return nil
        }
        let nx = (location.x - fittedRect.minX) / fittedRect.width
        let ny = (location.y - fittedRect.minY) / fittedRect.height
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }
}
