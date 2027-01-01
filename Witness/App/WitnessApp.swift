import SwiftUI
import UIKit
import AVFoundation

// MARK: - App & Scene Delegates (iOS 26/27 effectiveGeometry + Orientation Lock)

final class WitnessAppDelegate: NSObject, UIApplicationDelegate {
    @MainActor static var orientationMask: UIInterfaceOrientationMask = [
        .portrait, .landscapeLeft, .landscapeRight
    ]
    @MainActor private static var isLocked = false
    @MainActor static var pendingLaunchOrientation: UIInterfaceOrientationMask?
    @MainActor private static var pendingOrientationDeadline: ContinuousClock.Instant?
    @MainActor private static var orientationRetryTask: Task<Void, Never>?
    @MainActor private static var pendingOrientationClearTask: Task<Void, Never>?

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        config.delegateClass = WitnessSceneDelegate.self
        return config
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated {
            Self.orientationMask
        }
    }

    @MainActor
    static func setOrientationLocked(_ locked: Bool, current: UIInterfaceOrientation) {
        let target: UIInterfaceOrientationMask
        if locked {
            switch current {
            case .landscapeLeft: target = .landscapeLeft
            case .landscapeRight: target = .landscapeRight
            default: target = .portrait
            }
        } else {
            target = [.portrait, .landscapeLeft, .landscapeRight]
        }
        guard isLocked != locked || orientationMask != target else { return }
        isLocked = locked
        orientationMask = target
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        }
    }

    @MainActor
    static func mask(_ mask: UIInterfaceOrientationMask, contains orientation: UIInterfaceOrientation) -> Bool {
        switch orientation {
        case .portrait: return mask.contains(.portrait)
        case .portraitUpsideDown: return mask.contains(.portraitUpsideDown)
        case .landscapeLeft: return mask.contains(.landscapeLeft)
        case .landscapeRight: return mask.contains(.landscapeRight)
        case .unknown: return false
        @unknown default: return false
        }
    }

    /// Returns `false` while waiting for a pending programmatic orientation request to take effect,
    /// preventing `sceneDidBecomeActive` / `scenePhase == .active` from clobbering it back to portrait.
    @MainActor
    static func shouldAcceptSceneOrientation(_ orientation: UIInterfaceOrientation) -> Bool {
        guard let pending = pendingLaunchOrientation else { return true }
        if let deadline = pendingOrientationDeadline, ContinuousClock.now >= deadline {
            clearPendingOrientation()
            return true
        }
        if mask(pending, contains: orientation) {
            clearPendingOrientation()
            return true
        }
        return false
    }

    @MainActor
    private static func clearPendingOrientation() {
        pendingLaunchOrientation = nil
        pendingOrientationDeadline = nil
        pendingOrientationClearTask?.cancel()
        pendingOrientationClearTask = nil
    }

    @MainActor
    private static func clearPendingOrientationAndSync(scene: UIWindowScene? = nil) {
        clearPendingOrientation()
        if let ws = scene ?? WitnessSceneDelegate.activeScene ?? WT.activeWindowScene {
            let actual = ws.effectiveGeometry.interfaceOrientation
            if actual != .unknown {
                WitnessSceneDelegate.onOrientationChange?(actual)
            }
        }
    }

    @MainActor
    static func requestOrientation(_ mask: UIInterfaceOrientationMask) {
        orientationRetryTask?.cancel()
        orientationRetryTask = nil

        pendingLaunchOrientation = mask
        pendingOrientationDeadline = ContinuousClock.now + .seconds(2)
        pendingOrientationClearTask?.cancel()
        pendingOrientationClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            clearPendingOrientationAndSync()
        }

        if applyOrientationIfReady(mask) {
            return
        }

        orientationRetryTask = Task { @MainActor in
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                if applyOrientationIfReady(mask) {
                    orientationRetryTask = nil
                    return
                }
            }
            if let scene = WT.activeWindowScene {
                performGeometryUpdate(mask, on: scene)
            }
            orientationRetryTask = nil
        }
    }

    @MainActor
    private static func applyOrientationIfReady(_ mask: UIInterfaceOrientationMask) -> Bool {
        guard let scene = WT.activeWindowScene, scene.activationState == .foregroundActive else {
            return false
        }
        performGeometryUpdate(mask, on: scene)
        return true
    }

    @MainActor
    private static func performGeometryUpdate(_ mask: UIInterfaceOrientationMask, on scene: UIWindowScene) {
        if !isLocked {
            orientationMask = [.portrait, .landscapeLeft, .landscapeRight]
        }
        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        if Self.mask(mask, contains: scene.effectiveGeometry.interfaceOrientation) {
            clearPendingOrientation()
            return
        }
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: mask)
        scene.requestGeometryUpdate(prefs) { [weak scene] _ in
            Task { @MainActor in
                guard pendingLaunchOrientation == mask else { return }
                clearPendingOrientationAndSync(scene: scene)
            }
        }
    }
}

final class WitnessSceneDelegate: NSObject, UIWindowSceneDelegate {
    @MainActor static var onOrientationChange: ((UIInterfaceOrientation) -> Void)?
    @MainActor static weak var activeScene: UIWindowScene?

    @MainActor static var currentScreen: UIScreen? {
        activeScene?.screen ?? WT.activeScreen
    }

    @MainActor static var currentEDRHeadroom: CGFloat {
        max(1.0, currentScreen?.currentEDRHeadroom ?? 1.0)
    }

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let ws = scene as? UIWindowScene else { return }
        Self.activeScene = ws
        Self.publish(ws.effectiveGeometry.interfaceOrientation)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard let ws = scene as? UIWindowScene else { return }
        Self.activeScene = ws
        Self.publish(ws.effectiveGeometry.interfaceOrientation)
    }

    func windowScene(
        _ windowScene: UIWindowScene,
        didUpdateEffectiveGeometry previousEffectiveGeometry: UIWindowScene.Geometry
    ) {
        Self.activeScene = windowScene
        let next = windowScene.effectiveGeometry.interfaceOrientation
        if next != previousEffectiveGeometry.interfaceOrientation {
            Self.publish(next)
        }
    }

    @MainActor
    private static func publish(_ orientation: UIInterfaceOrientation) {
        guard orientation != .unknown else { return }
        guard WitnessAppDelegate.shouldAcceptSceneOrientation(orientation) else { return }
        onOrientationChange?(orientation)
    }
}

// MARK: - Witness v2 App Entry Point

@main
struct WitnessApp: App {
    @UIApplicationDelegateAdaptor(WitnessAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var store: WitnessStore
    @State private var router: WitnessRouter
    @State private var didBootstrap = false

    init() {
        let initialStore = WitnessStore()
        let initialRouter = WitnessRouter()
        #if targetEnvironment(simulator)
        initialStore.permissions.camera = initialStore.launch.refused ? .denied : .granted
        #else
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: initialStore.permissions.camera = .granted
        case .notDetermined: initialStore.permissions.camera = .undetermined
        default: initialStore.permissions.camera = .denied
        }
        #endif
        Self.configureInitialOnboarding(launch: initialStore.launch, router: initialRouter)
        #if DEBUG || targetEnvironment(simulator)
        initialStore.debugLaunchHold = initialStore.launch.launchHold
        #endif
        _store = State(initialValue: initialStore)
        _router = State(initialValue: initialRouter)
    }

    @MainActor
    private static func configureInitialOnboarding(launch: LaunchOptions, router: WitnessRouter) {
        let defaults = UserDefaults.standard
        #if DEBUG || targetEnvironment(simulator)
        if launch.fresh {
            defaults.removeObject(forKey: "witness_v2_started")
            defaults.removeObject(forKey: "started")
        }
        if let screen = launch.screen {
            let isWelcome = screen == "onboarding" || screen == "welcome"
            router.onboardingStep = OnboardingStep(launchArg: launch.tab)
            router.showOnboarding = isWelcome
            if !isWelcome { defaults.set(true, forKey: "witness_v2_started") }
            return
        }
        if launch.skipWelcome {
            defaults.set(true, forKey: "witness_v2_started")
            return
        }
        #endif
        if defaults.bool(forKey: "witness_v2_started") || defaults.bool(forKey: "started") {
            defaults.set(true, forKey: "witness_v2_started")
        } else {
            router.onboardingStep = .welcome
            router.showOnboarding = true
        }
    }

    /// Moves off a scan type this iPhone cannot run, once its hardware is known.
    @MainActor
    private func settleScanType() {
        guard store.didDiscoverGear, !store.gear.supports(store.scanSubmode) else { return }
        if let scan = store.setupMode.openingScan(gear: store.gear) {
            store.backend?.selectScanSubmode(scan)
        } else if store.mode == .scan {
            store.backend?.selectViewfinderMode(.capture)
        }
    }
    var body: some Scene {
        WindowGroup {
            RootView(store: store, router: router)
                .environment(\.explainerRearDepth, !store.didDiscoverGear || store.gear.laser)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
                .onAppear {
                    bootstrapIfNeeded()
                }
                .onChange(of: scenePhase) { _, phase in
                    handleScenePhase(phase)
                }
                .onChange(of: store.didDiscoverGear) { _, _ in
                    settleScanType()
                }
                .onChange(of: store.shouldLockOrientation) { _, locked in
                    WitnessAppDelegate.setOrientationLocked(locked, current: router.interfaceOrientation)
                }
                .onChange(of: shouldDisableIdleTimer) { _, disable in
                    UIApplication.shared.isIdleTimerDisabled = disable
                }
                .onChange(of: store.phase) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: store.activeBundleName) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: isAudioOnlyCaptureActive) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: router.activeCover) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onChange(of: router.activeSheet) { _, _ in
                    UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
                }
                .onOpenURL { url in
                    handleOpenURL(url)
                }
        }
    }

    private var isAudioOnlyCaptureActive: Bool {
        store.isRecordingWildTrack
            || store.irSnapshot.phase == .armed
            || store.irSnapshot.phase == .capturing
            || store.irSnapshot.phase == .analyzing
    }

    /// Keep the display awake ONLY while actively framing, recording, showing slate/markers/light, or offloading.
    private var shouldDisableIdleTimer: Bool {
        guard scenePhase != .background else { return false }
        if store.phase.isBusy || isAudioOnlyCaptureActive { return true }
        if let export = store.exportProgress, !export.isDone, export.errorMessage == nil { return true }
        if store.offload.isRunning || store.isRideActive { return true }
        if router.activeCover != nil { return true }
        if case .offload = router.activeSheet { return true }
        if router.showOnboarding || store.permissions.camera != .granted { return false }
        if let sheet = router.activeSheet, sheet.pausesCamera { return false }
        return true
    }

    @MainActor
    private func bootstrapIfNeeded() {
        guard !didBootstrap else { return }
        didBootstrap = true

        // Wire scene orientation updates and programmatic rotation requests.
        router.onRequestOrientation = { mask in
            WitnessAppDelegate.requestOrientation(mask)
        }
        WitnessSceneDelegate.onOrientationChange = { [weak store, weak router] orientation in
            guard let store, let router else { return }
            router.interfaceOrientation = orientation
            router.isLandscape = orientation.isLandscape
            store.backend?.setInterfaceOrientation(orientation)
        }
        if let ws = WT.activeWindowScene {
            let o = ws.effectiveGeometry.interfaceOrientation
            if o != .unknown {
                router.interfaceOrientation = o
                router.isLandscape = o.isLandscape
                store.interfaceOrientation = o
            }
        }

        let launch = store.launch

        // Start the capture backend.
        let backend = makeWitnessBackend(store: store)
        store.backend = backend
        backend.start(launch: launch)
        if router.interfaceOrientation != .unknown {
            backend.setInterfaceOrientation(router.interfaceOrientation)
        }

        connectScriptIntents()

        ScreenBrightnessGuard.recoverIfNeeded()
        UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer

        #if DEBUG || targetEnvironment(simulator)
        // Apply launch options once, after the backend has started.
        Task { @MainActor in
            await applyLaunchOptions(launch, backend: backend)
        }
        #endif
    }

    @MainActor
    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            if let ws = WT.activeWindowScene {
                let o = ws.effectiveGeometry.interfaceOrientation
                if o != .unknown, WitnessAppDelegate.shouldAcceptSceneOrientation(o) {
                    router.interfaceOrientation = o
                    router.isLandscape = o.isLandscape
                    store.backend?.setInterfaceOrientation(o)
                }
            }
            ScreenBrightnessGuard.recoverIfNeeded()
            store.backend?.enterForeground()
            store.backend?.refreshPermissions()
            UIApplication.shared.isIdleTimerDisabled = shouldDisableIdleTimer
        case .inactive:
            break
        case .background:
            UIApplication.shared.isIdleTimerDisabled = false
            store.backend?.enterBackground()
        @unknown default:
            break
        }
    }

    @MainActor
    private func handleOpenURL(_ url: URL) {
        bootstrapIfNeeded()
        // Links carry their script inside them, so there is no file to unlock.
        if url.scheme?.lowercased() == "witness" {
            handleWitnessLink(url)
            return
        }
        let ext = url.pathExtension.lowercased()
        let accessing = url.startAccessingSecurityScopedResource()
        if ext == "cube" {
            Task { @MainActor in
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do {
                    if let item = try await store.backend?.importLUT(from: url) {
                        store.backend?.selectLUT(filename: item.filename)
                        WT.hapticNotify(.success)
                        store.showToast("Imported \(item.title)")
                    }
                } catch {
                    WT.hapticNotify(.error)
                    store.showToast(error.localizedDescription)
                }
            }
        } else if ext == "witness" {
            Task { @MainActor in
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                if let bundle = await store.backend?.importExternalBundle(from: url) {
                    if store.phase.isBusy || isAudioOnlyCaptureActive {
                        WT.hapticNotify(.success)
                        store.showToast("Imported \(bundle.name) to Library")
                    } else {
                        if store.permissions.camera == .granted {
                            router.showOnboarding = false
                        }
                        router.openInspector(bundle)
                    }
                } else {
                    store.showToast("Couldn't open .witness bundle")
                }
            }
        } else if ["md", "markdown", "txt"].contains(ext) {
            Task { @MainActor in
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                do {
                    if let drafts = try await store.backend?.parseScriptFile(from: url) {
                        presentOrQueueScriptImport(
                            PendingScriptImport(drafts: drafts, sourceLabel: url.lastPathComponent)
                        )
                    }
                } catch {
                    WT.hapticNotify(.error)
                    store.showToast(error.localizedDescription)
                }
            }
        } else if accessing {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Scripts

    /// Shortcuts can add or open scripts while the app is running.
    @MainActor
    private func connectScriptIntents() {
        ScriptIntentBridge.onScriptsChanged = { [weak store] in
            Task { @MainActor in await store?.backend?.refreshScripts() }
        }
        ScriptIntentBridge.onOpenScript = { id in
            Task { @MainActor in await openScript(id: id) }
        }
        if let pendingID = ScriptIntentBridge.pendingOpenScriptID {
            ScriptIntentBridge.pendingOpenScriptID = nil
            ScriptIntentBridge.onOpenScript?(pendingID)
        }
    }

    @MainActor
    private func openScript(id: String) async {
        await store.backend?.refreshScripts()
        guard !store.phase.isBusy, !isAudioOnlyCaptureActive else { return }
        if store.permissions.camera == .granted {
            router.showOnboarding = false
        }
        router.openScriptDetail(id)
    }

    /// Scripts from outside are never saved without the person's review, and never interrupt a recording.
    @MainActor
    private func presentOrQueueScriptImport(_ pending: PendingScriptImport) {
        if store.phase.isBusy || isAudioOnlyCaptureActive {
            store.pendingScriptImport = pending
            store.showToast("Script ready to review after recording")
        } else {
            if store.permissions.camera == .granted {
                router.showOnboarding = false
            }
            router.openScriptImport(pending)
        }
    }

    @MainActor
    private func handleWitnessLink(_ url: URL) {
        guard ScriptDeepLink.isScriptURL(url) else {
            store.showToast("Unsupported Witness link")
            return
        }
        do {
            presentOrQueueScriptImport(try ScriptDeepLink.parse(url))
        } catch {
            WT.hapticNotify(.error)
            store.showToast(error.localizedDescription)
        }
    }

    // MARK: - Launch Options (Debug and Simulator only)

    #if DEBUG || targetEnvironment(simulator)
    @MainActor
    private func applyLaunchOptions(_ launch: LaunchOptions, backend: any WitnessBackend) async {
        if let seconds = launch.launchHold, seconds.isFinite {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                store.debugLaunchHold = nil
            }
        }
        // Orientation first so layout settles into the requested geometry.
        if let ori = launch.orientation?.lowercased() {
            switch ori {
            case "landscapeleft", "left":
                router.interfaceOrientation = .landscapeLeft
                router.isLandscape = true
                backend.setInterfaceOrientation(.landscapeLeft)
                WitnessAppDelegate.requestOrientation(.landscapeLeft)
            case "landscaperight", "right", "landscape":
                router.interfaceOrientation = .landscapeRight
                router.isLandscape = true
                backend.setInterfaceOrientation(.landscapeRight)
                WitnessAppDelegate.requestOrientation(.landscapeRight)
            case "portrait":
                router.interfaceOrientation = .portrait
                router.isLandscape = false
                backend.setInterfaceOrientation(.portrait)
                WitnessAppDelegate.requestOrientation(.portrait)
            default:
                break
            }
        }

        if launch.refused {
            store.permissions.camera = .denied
        }

        // The setup comes first, so `-mode` and `-submode` can still override where it opens.
        if let setup = launch.setupMode {
            backend.applySetupMode(setup)
        }

        if let front = launch.front {
            backend.setFrontCamera(front)
        }

        if let mode = launch.mode {
            backend.selectMode(mode)
        }

        if let sub = launch.submode {
            applySubmode(sub, backend: backend)
        }

        // Monitoring look, frame guide, and overlays.
        if launch.lut != nil || launch.frameGuide != nil || !launch.overlays.isEmpty {
            store.updateSetup { s in
                if let lut = launch.lut { s.screen.look = lut }
                let ov = launch.overlays
                if !ov.isEmpty {
                    // Reset overlay flags first so `-overlay none` or a subsequent `-overlay pip`
                    // never leaves stale overlays enabled from an earlier launch.
                    s.screen.falseColor = false
                    s.screen.burnt = false
                    s.screen.sharp = false
                    s.screen.scope = .off
                    s.screen.frame = .none
                    s.screen.safeAreas = false
                    s.screen.grid = false
                    s.screen.crosshair = false
                    s.screen.level = false
                    s.screen.pip = false
                    s.screen.showTimecode = false
                    s.scan.showConfidence = false
                }
                if let fg = launch.frameGuide { s.screen.frame = fg }
                if !ov.isEmpty && !ov.contains("none") && !ov.contains("off") {
                    let all = ov.contains("all")
                    if all || ov.contains("falsecolor") || ov.contains("false_color") {
                        s.screen.falseColor = !all || ov.contains("falsecolor") || ov.contains("false_color")
                    }
                    if all || ov.contains("zebras") || ov.contains("zebra") || ov.contains("burnt") {
                        s.screen.burnt = true
                    }
                    if all || ov.contains("peaking") || ov.contains("sharp") {
                        s.screen.sharp = true
                    }
                    if ov.contains("histogram") || ov.contains("hist") {
                        s.screen.scope = .histogram
                    } else if ov.contains("parade") || ov.contains("rgb") {
                        s.screen.scope = .parade
                    } else if all || ov.contains("waveform") || ov.contains("wfm") {
                        s.screen.scope = .waveform
                    }
                    if all || ov.contains("guides") || ov.contains("guide") {
                        if s.screen.frame == .none { s.screen.frame = .scope }
                    }
                    if all || ov.contains("safe") || ov.contains("safeareas") { s.screen.safeAreas = true }
                    if all || ov.contains("grid") || ov.contains("thirds") { s.screen.grid = true }
                    if all || ov.contains("crosshair") { s.screen.crosshair = true }
                    if all || ov.contains("level") || ov.contains("horizon") { s.screen.level = true }
                    if all || ov.contains("pip") { s.screen.pip = true }
                    if ov.contains("timecode") || ov.contains("tc") { s.screen.showTimecode = true }
                    if ov.contains("confidence") || ov.contains("depth") { s.scan.showConfidence = true }
                }
            }
        }

        // Seed demo bundles / refresh library before opening library, inspector, or export.
        let screen = launch.screen?.lowercased()
        let scriptScreens: Set<String> = ["scripts", "script-detail", "script", "prompter", "script-import"]
        let waitsForScripts = (screen.map { scriptScreens.contains($0) } ?? false)
            || (screen == "library" && launch.tab == "scripts")
        let waitsForLibrary = screen == "library" || screen == "recordings"
            || screen == "inspector" || screen == "detail" || screen == "result"
            || screen == "export" || screen == "files" || screen == "projects" || screen == "project" || waitsForScripts
        let needsLibrary = launch.seedDemo || waitsForLibrary || screen == "offload" || screen == "wifi"
        if launch.seedDemo {
            await backend.seedDemoBundlesIfNeeded(force: false)
        }
        if needsLibrary {
            await backend.refreshLibrary()
            await backend.refreshScripts()
            if waitsForLibrary {
                for _ in 0..<40 where store.isLoadingLibrary || (launch.seedDemo && store.recordings.isEmpty) {
                    try? await Task.sleep(for: .milliseconds(150))
                    if !store.isLoadingLibrary && launch.seedDemo && store.recordings.isEmpty {
                        await backend.refreshLibrary()
                    }
                }
            }
            if waitsForScripts {
                for _ in 0..<20 where store.isLoadingScripts || (launch.seedDemo && store.scripts.isEmpty) {
                    try? await Task.sleep(for: .milliseconds(150))
                    if !store.isLoadingScripts && launch.seedDemo && store.scripts.isEmpty {
                        await backend.refreshScripts()
                    }
                }
            }
        }

        // Brief settle for window scene presentation & orientation update.
        if launch.orientation != nil || screen != nil {
            try? await Task.sleep(for: .milliseconds(180))
        }

        if let screen {
            let targetScript: ScriptProject? = {
                if let id = launch.scriptID { return store.scripts.first { $0.id == id } }
                return store.scripts.first { !$0.isArchived } ?? store.scripts.first
            }()
            let targetBundle: RecordingBundle? = {
                if let id = launch.scriptID {
                    let takes = store.takes(for: id)
                    if let take = takes.first(where: \.flagged) ?? takes.first { return take }
                }
                guard !store.recordings.isEmpty else { return nil }
                let idx = min(max(0, launch.inspectorIndex), store.recordings.count - 1)
                return store.recordings[idx]
            }()

            switch screen {
            case "main", "viewfinder", "camera":
                if launch.tab == "clean" { backend.deactivateScript() }
                router.dismissAll()
            case "onboarding", "welcome":
                router.onboardingStep = OnboardingStep(launchArg: launch.tab)
                router.showOnboarding = true
            case "controls", "pro":
                let page: ControlsPage? = (screen == "pro" || launch.tab == "pro") ? .pro : nil
                router.openControls(page, tall: launch.tallSheet)
            case "tools":
                router.openSheet(.tools)
            case "audio", "sound":
                if let t = launch.tab { applySubmode(t, backend: backend) }
                router.openSheet(.audio)
            case "slate":
                router.openCover(.slate)
            case "markers", "tracking":
                let isGrid = launch.tab == "grid" || launch.tab == "checkerboard"
                if let t = launch.tab, let st = TrackingMarkerConfig.Style(rawValue: t) {
                    store.trackingMarkers.style = st
                }
                router.openMarkers(checkerboard: isGrid)
            case "ride", "light", "practical":
                if let t = launch.tab, ["elevator", "tv", "siren", "fire", "warm", "cool"].contains(t) {
                    store.updateSetup { $0.elevator.preset = t }
                }
                router.openCover(.ride)
            case "ruler", "survey":
                backend.setSurveyActive(true)
            case "flicker":
                router.openSheet(.flicker)
            case "acam", "a-cam":
                router.openSheet(.acam)
            case "calibration", "cal", "lenses":
                router.openSheet(.calibration)
            case "scripts":
                router.openScripts(scriptID: launch.tab == "detail" ? targetScript?.id : nil)
            case "script-detail":
                router.openScripts(scriptID: targetScript?.id)
            case "prompter", "script":
                switch launch.tab {
                case "overlay", "controls":
                    router.showPrompterControls = false
                    if let targetScript {
                        backend.activateScriptForRecording(targetScript)
                    } else {
                        store.updateSetup { $0.script.on = true }
                    }
                    if let word = launch.prompterWord { backend.prompterSeek(wordIndex: word) }
                    if launch.tab == "controls" { router.showPrompterControls = true }
                case "posttake":
                    router.showPrompterControls = false
                    if let targetScript {
                        showPostTake(for: targetScript, fallback: targetBundle, backend: backend)
                    }
                case "detail":
                    router.openScripts(scriptID: targetScript?.id)
                default:
                    router.openScripts()
                }
            case "script-import":
                if let targetScript {
                    router.openScriptImport(PendingScriptImport(
                        drafts: [ScriptDraft(
                            scriptID: targetScript.id,
                            title: targetScript.title,
                            body: targetScript.body,
                            notes: targetScript.notes,
                            camera: targetScript.camera,
                            wpm: targetScript.wpm,
                            beats: targetScript.beats
                        )],
                        sourceLabel: "Link"
                    ))
                } else {
                    router.openScripts()
                }
            case "doitall":
                backend.selectMode(.doItAll)
                backend.startDoItAll()
            case "library", "recordings":
                if launch.tab == "scripts" {
                    router.openLibrary(filter: .scripts)
                } else {
                    let isList = launch.tab == "list"
                    UserDefaults.standard.set(isList, forKey: WitnessRouter.libraryListKey)
                    router.openLibrary(filter: isList || launch.tab == "all" ? .all : nil)
                    await stageProjects(launch.tab)
                }
            case "projects":
                // Set in memory, so a screenshot never changes where the next real take goes.
                let startsNew = launch.tab?.contains("new") == true
                store.activeProjectID = startsNew ? nil : ProjectPreview.project(in: store)?.id
                ProjectPreview.stage(launch.tab, in: store)
                router.openSheet(.projects)
            case "project":
                let wantsDay = launch.tab?.contains("day") == true
                let day = store.projectSummaries.first(where: \.isImplicit)
                if let summary = wantsDay ? day : ProjectPreview.project(in: store) {
                    router.openProject(summary.id)
                    await stageProjects(launch.tab)
                } else {
                    router.openLibrary()
                }
            case "inspector", "detail", "result":
                if let b = targetBundle {
                    router.openInspector(b, tab: InspectorTab(launchArg: launch.tab))
                } else {
                    router.openLibrary()
                }
            case "files":
                if let b = targetBundle {
                    router.openFiles(b)
                } else {
                    router.openLibrary()
                }
            case "export":
                router.openLibrary()
                if let b = targetBundle {
                    try? await Task.sleep(for: .milliseconds(650))
                    router.openExport(b, expanded: launch.tab == "more")
                }
            case "offload", "wifi":
                // Always the off state, presented over the Library like the real user path.
                router.openLibrary()
                try? await Task.sleep(for: .milliseconds(650))
                router.openOffload(targetBundle)
            case "settings":
                router.openSettings(launch.tab == "advanced" ? .advanced : nil)
            #if DEBUG || targetEnvironment(simulator)
            case "gallery":
                router.debugGallery = launch.tab ?? "explainers"
            #endif
            default:
                break
            }
        }

        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-previzstarting") {
            store.previzStarting = true
        } else if arguments.contains("-previz") {
            backend.setPreviz(true)
        }
        // `-look filmic` picks a built-in look the way the picker does.
        if let i = arguments.firstIndex(of: "-look"), i + 1 < arguments.count {
            backend.selectLUT(filename: "builtin:\(arguments[i + 1])")
        }
        let dial = arguments.firstIndex(of: "-prodial").flatMap { arguments.dropFirst($0 + 1).first }
        if dial != nil || arguments.contains("-prostrip") {
            router.debugDial = dial
            router.isProStripOn = true
            // Only for this launch.
            UserDefaults.standard.removeObject(forKey: WitnessRouter.proStripKey)
        }

        if let state = launch.cameraState {
            // The simulated camera starts first, so it does not undo this.
            try? await Task.sleep(for: .milliseconds(600))
            await stageCameraState(state)
        }

        if launch.startRecording && !store.phase.isActivelyRecording && !router.showOnboarding {
            try? await Task.sleep(for: .milliseconds(250))
            backend.triggerPrimaryAction()
        }
    }

    /// `-camerastate <name>`: a state of `CameraState`, `lighter-one-camera`, `lighter-format`, `lighter-both`, `lighter-heat`,
    /// `room-starting`, or `tracked-starting`, which waits for real: spinner, line, then the retry card.
    /// `lighter-back` runs lighter with the back camera only. `quick-switch` ends a problem with the picture live,
    /// then switches once for a moment. After the name, `+open` unfolds its explainer, `+take` adds the message
    /// after a take, and `+late` waits 6 seconds first.
    @MainActor
    private func stageCameraState(_ words: String) async {
        let parts = words.split(separator: "+").map(String.init)
        let name = parts.first ?? ""
        router.debugOpensExplainers = parts.contains("open")
        if parts.contains("late") { try? await Task.sleep(for: .seconds(6)) }
        if parts.contains("take"), let take = store.recordings.first {
            store.postTakeBanner = PostTakeBanner(
                recording: take,
                health: TakeHealth(grade: .warn, summary: "The camera stopped during this take", issues: []),
                expiresAt: Date().addingTimeInterval(30)
            )
        }
        if let setup = LighterSetup.sample(name) {
            store.lighterSetup = setup
        } else if name == "lighter-back" {
            hold {
                let setup = store.isFront ? nil : LighterSetup.sample("lighter-one-camera")
                if store.lighterSetup != setup { store.lighterSetup = setup }
            }
        } else if name == "quick-switch" {
            store.isTrackedPreviewStarting = true
            try? await Task.sleep(for: .seconds(1))
            store.sessionProblem = SessionProblem(.cameraInUse)
            // On a phone the session is not ready when a problem arrives, so the picture stays covered until the card.
            try? await Task.sleep(for: .milliseconds(200))
            store.isTrackedPreviewStarting = false
            try? await Task.sleep(for: .seconds(2))
            store.sessionProblem = nil
            try? await Task.sleep(for: .seconds(1))
            store.isTrackedPreviewStarting = true
            try? await Task.sleep(for: .milliseconds(300))
            store.isTrackedPreviewStarting = false
        } else if name == "room-starting" {
            store.scanSubmode = .room
            store.mode = .scan
            store.isRoomScanStarting = true
        } else if name == "tracked-starting" {
            hold {
                if !store.isTrackedPreviewStarting { store.isTrackedPreviewStarting = true }
            }
        } else if case .problem(let problem) = CameraState.sample(name) {
            store.sessionProblem = problem
        } else if let wait = CameraState.sample(name) {
            router.debugCameraState = wait
            store.isTrackedPreviewStarting = true
        }
    }

    /// Keeps a staged value, because every restart of the simulated camera undoes it.
    @MainActor
    private func hold(_ set: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            while !Task.isCancelled {
                set()
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The Library refreshes as it opens, so a staged state goes in after that.
    @MainActor
    private func stageProjects(_ words: String?) async {
        guard let words else { return }
        try? await Task.sleep(for: .milliseconds(900))
        ProjectPreview.stage(words, in: store)
    }

    /// The bar shown right after a take. Activating the script clears any bar, so this sets it last.
    @MainActor
    private func showPostTake(for script: ScriptProject, fallback: RecordingBundle?, backend: any WitnessBackend) {
        backend.activateScriptForRecording(script)
        let takes = store.takes(for: script.id)
        // The newest take nobody has circled yet, so the bar still offers Keep.
        let uncircled = takes.last(where: { !$0.flagged }) ?? takes.last ?? fallback
        let second = takes.first(where: { $0.scriptTakeNumber == 2 })
        guard let take = store.launch.inspectorIndex == 2 ? (second ?? uncircled) : uncircled else { return }
        store.postTakeBanner = PostTakeBanner(
            recording: take,
            health: TakeHealth(grade: take.health, summary: take.healthSummary, issues: []),
            offerScanAfter: false,
            expiresAt: Date().addingTimeInterval(30),
            scriptID: script.id,
            scriptTitle: script.title,
            scriptTakeNumber: take.scriptTakeNumber ?? max(1, takes.count)
        )
    }

    @MainActor
    private func applySubmode(_ raw: String, backend: any WitnessBackend) {
        if let s = ScanSubmode(rawValue: raw) { backend.selectScanSubmode(s); return }
        if let h = HDRISubmode(rawValue: raw) { backend.selectHDRISubmode(h); return }
        if let a = AudioSubmode(rawValue: raw) { backend.selectAudioSubmode(a); return }
        switch raw {
        case "cleanplate", "clean_plate", "plate": backend.selectHDRISubmode(.cleanPlate)
        case "360", "hdri": backend.selectHDRISubmode(.probe)
        case "ball", "charts": backend.selectHDRISubmode(.chart)
        case "wildtrack", "wild_track": backend.selectAudioSubmode(.wild)
        case "clap", "sweep": backend.selectAudioSubmode(.ir)
        case "mics", "mic", "mixer": backend.selectAudioSubmode(.console)
        case "roomplan": backend.selectScanSubmode(.room)
        case "mesh": backend.selectScanSubmode(.lidar)
        case "obj": backend.selectScanSubmode(.object)
        default: break
        }
    }
    #endif
}
