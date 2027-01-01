import SwiftUI
import AVKit

/// Top-level coordinator switching between `WelcomeView`, `CameraRefusedView`, and `MainViewfinderView`,
/// and presenting all sheets, the portrait Controls sheet, full-screen covers, and hardware capture events.
struct RootView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter

    @AppStorage("witness_v2_started") private var hasStartedV2 = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isCameraPausedForModal = false
    @State private var showStopAudioCloseConfirm = false
    @State private var setupBeforeOnboarding: AppSetupMode?
    @State private var welcomeExit = WelcomeExit.none
    @Namespace private var libraryZoom

    private var shouldPresentPortraitControls: Bool {
        router.isControlsOpen &&
        !router.isLandscape &&
        router.activeSheet == nil &&
        router.activeCover == nil &&
        !router.isDismissing &&
        !router.showOnboarding &&
        store.permissions.camera == .granted
    }

    private var portraitControlsBinding: Binding<Bool> {
        Binding(
            get: { shouldPresentPortraitControls },
            set: { open in
                // Only close when dismissed in portrait; in landscape the same controls float as a panel.
                if !open && !router.isLandscape && router.activeSheet == nil && router.activeCover == nil {
                    router.closeControls()
                }
            }
        )
    }

    private var isAudioOnlyCaptureActive: Bool {
        store.isRecordingWildTrack ||
        store.irSnapshot.phase == .armed ||
        store.irSnapshot.phase == .capturing ||
        store.irSnapshot.phase == .analyzing
    }

    private var isObjectOrRoomPlanActive: Bool {
        switch store.objectCapture.stage {
        case .detecting, .capturing, .passDone, .reconstructing:
            return true
        default:
            break
        }
        switch store.roomPlan.stage {
        case .scanning, .processing:
            return true
        default:
            return false
        }
    }

    private var isAudioStage: Bool {
        store.mode == .audio
    }

    private var canHandleHardwareCapture: Bool {
        !router.showOnboarding &&
        store.permissions.camera == .granted &&
        !isCameraPausedForModal &&
        !router.isDismissing &&
        router.pendingPresentation == nil &&
        router.activeSheet == nil &&
        router.activeCover == nil &&
        (!store.survey.active || store.previzActive) &&
        !isAudioStage
    }

    /// Simulator-only: one new view on its own, for screenshots. Compiled out of Release.
    @ViewBuilder private var debugGalleryOverlay: some View {
        #if DEBUG || targetEnvironment(simulator)
        if let name = router.debugGallery {
            DebugGalleryView(name: name, store: store, router: router)
        }
        #endif
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()

            // Welcome's shutter opens on a viewfinder that is already running, so both are here for a moment.
            let showsWelcome = router.showOnboarding || store.permissions.camera == .undetermined || welcomeExit != .none
            if !showsWelcome || welcomeExit == .opening {
                if store.permissions.camera == .denied {
                    CameraRefusedView {
                        router.openLibrary()
                    }
                    .transition(.opacity)
                } else {
                    MainViewfinderView(store: store, router: router)
                        .transition(welcomeExit == .opening ? .identity : .opacity)
                }
            }
            if showsWelcome {
                WelcomeView(
                    store: store,
                    router: router,
                    initialStep: router.showOnboarding ? router.onboardingStep : .permissions,
                    exit: $welcomeExit
                ) {
                    if router.showOnboarding {
                        finishOnboarding()
                    } else {
                        hasStartedV2 = true
                        UserDefaults.standard.set(true, forKey: "started")
                        store.backend?.refreshPermissions()
                    }
                }
                .transition(.opacity)
            }
        }
        .overlay { debugGalleryOverlay }
        .onCameraCaptureEvent(isEnabled: canHandleHardwareCapture, action: handleCameraCaptureEvent)
        // Portrait Controls. The picture stays interactive behind the medium sheet, so tap to focus still works.
        .sheet(isPresented: portraitControlsBinding, onDismiss: {
            router.isPortraitControlsPresented = false
            router.handleSheetDismissed()
        }) {
            ProDrawerView(store: store, router: router, isDockedSideInspector: false)
                .overlay(alignment: .top) { modalToastOverlay }
                .presentationDetents([.medium, .large], selection: $router.controlsDetent)
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        // Modal sheets
        .sheet(item: $router.activeSheet, onDismiss: {
            router.isSheetPresented = (router.activeSheet != nil)
            router.handleSheetDismissed()
        }) { sheet in
            sheetContent(sheet)
                .overlay(alignment: .top) {
                    if !sheetMountsOwnToast(sheet) {
                        modalToastOverlay
                    }
                }
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        // Full-screen covers (Smart Slate, Tracking Markers, Practical Light)
        .fullScreenCover(item: $router.activeCover, onDismiss: {
            router.isCoverPresented = (router.activeCover != nil)
            router.handleSheetDismissed()
        }) { cover in
            coverContent(cover)
                .overlay(alignment: .top) { modalToastOverlay }
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
        .onChange(of: shouldPresentPortraitControls, initial: true) { _, presented in
            if presented {
                router.isPortraitControlsPresented = true
            } else if router.isPortraitControlsPresented {
                router.noteDismissalInFlight()
            }
        }
        // Pause/resume camera cleanly when browsing Library, Inspector, Export, Offload, or Settings.
        .onChange(of: router.activeSheet, initial: true) { old, next in
            if next != nil {
                router.isSheetPresented = true
            } else if old != nil && router.isSheetPresented {
                router.noteDismissalInFlight()
            }
            if let old { sheetDidClose(old, next: next) }
            syncModalCameraPause()
        }
        .onChange(of: router.activeCover, initial: true) { old, next in
            if next != nil {
                router.isCoverPresented = true
            } else if old != nil && router.isCoverPresented {
                router.noteDismissalInFlight()
            }
            syncModalCameraPause()
        }
        .onChange(of: router.pendingPresentation) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: router.isDismissing) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: isAudioOnlyCaptureActive) { _, active in
            if !active {
                showStopAudioCloseConfirm = false
            }
            syncModalCameraPause()
            presentPendingScriptImport()
        }
        .onChange(of: isObjectOrRoomPlanActive) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: store.phase.isBusy) { _, _ in
            syncModalCameraPause()
            presentPendingScriptImport()
        }
        .onChange(of: router.showOnboarding, initial: true) { _, showing in
            if showing { setupBeforeOnboarding = store.setupMode }
            syncModalCameraPause()
        }
        .onChange(of: store.sessionOwner) { _, _ in
            syncModalCameraPause()
        }
        .onChange(of: store.didDiscoverGear) { _, _ in
            syncModalCameraPause()
        }
        .task {
            syncModalCameraPause()
        }
        .onChange(of: store.prompter.pendingCue) { _, cue in
            guard let cue else { return }
            defer { store.prompter.pendingCue = nil }
            if cue == "ride" && !store.isRideActive {
                store.rideDoorsOpen = false
                store.backend?.setPracticalLightActive(true, preset: store.setup.elevator.preset)
            } else if cue == "doors" && store.isRideActive {
                store.rideDoorsOpen = true
            }
        }
    }

    // MARK: - Sheet & Cover Builders

    @ViewBuilder
    private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
        case .tools:
            AddSheet(store: store, router: router)
                .presentationDetents(addSheetDetents)
                .presentationDragIndicator(.visible)
        case .audio:
            AudioSheetView(store: store, router: router, attachTarget: store.appendTarget) {
                if isAudioOnlyCaptureActive {
                    showStopAudioCloseConfirm = true
                } else {
                    router.activeSheet = nil
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(isAudioOnlyCaptureActive ? .hidden : .visible)
            .interactiveDismissDisabled(isAudioOnlyCaptureActive)
            .confirmationDialog(
                "Stop audio capture?",
                isPresented: $showStopAudioCloseConfirm,
                titleVisibility: .visible
            ) {
                Button("Stop & Close", role: .destructive) {
                    stopActiveAudioOnlyCapture()
                    router.activeSheet = nil
                }
                Button("Keep Recording", role: .cancel) {}
            }
        case .acam:
            ACamSheetView(store: store, attachTarget: store.appendTarget) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .flicker:
            FlickerSheetView(store: store) {
                router.activeSheet = nil
            }
            .presentationDetents(halfSheetDetents)
            .presentationDragIndicator(.visible)
        case .calibration:
            CalibrationSheetView(
                store: store,
                onShowGrid: { router.openMarkers(checkerboard: true) },
                onClose: { router.activeSheet = nil }
            )
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .prompter:
            PrompterEditorSheet(store: store) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .scripts:
            scriptsStack
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        case .scriptImport(let pending):
            ScriptImportSheet(store: store, router: router, pending: pending) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        case .projects:
            ProjectSheet(store: store, router: router)
                .presentationDetents(halfSheetDetents)
                .presentationDragIndicator(.visible)
        case .library:
            libraryStack
                .presentationDetents([.large])
                .presentationDragIndicator(router.libraryPath.isEmpty ? .visible : .hidden)
                // Scrubbing a take must never pull the whole Library down.
                .interactiveDismissDisabled(!router.libraryPath.isEmpty)
        case .export(let bundle):
            exportSheet(bundle) { router.activeSheet = nil }
        case .offload(let bundle):
            offloadSheet(bundle) { router.activeSheet = nil }
        case .settings:
            SettingsSheetView(store: store, router: router) {
                router.activeSheet = nil
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
        }
    }

    @ViewBuilder
    private func coverContent(_ cover: ActiveCover) -> some View {
        switch cover {
        case .slate:
            SmartSlateView(store: store) {
                router.activeCover = nil
            }
        case .markers(let checkerboard):
            TrackingMarkersView(store: store, startInCheckerboard: checkerboard) {
                router.activeCover = nil
            }
        case .ride:
            RideOverlayView(store: store, isEmbedded: false) {
                router.activeCover = nil
            }
        }
    }

    // MARK: - Library Stack

    /// The Library owns one stack: recordings, a take, then its files. `LibraryView`, `InspectorView`
    /// and `BrowseFilesView` add titles and toolbars, never another `NavigationStack`.
    private var libraryStack: some View {
        NavigationStack(path: $router.libraryPath) {
            LibraryView(store: store, router: router)
                .navigationDestination(for: LibraryRoute.self) { route in
                    libraryDestination(route)
                }
        }
        .environment(\.libraryZoom, libraryZoom)
        .sheet(item: $router.librarySheet) { sheet in
            librarySheetContent(sheet)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
    }

    @ViewBuilder
    private func libraryDestination(_ route: LibraryRoute) -> some View {
        switch route {
        case .take(let bundle):
            InspectorView(
                store: store,
                router: router,
                bundle: latest(bundle),
                initialTab: router.requestedInspectorTab,
                onClose: { leaveTake(bundle) }
            )
            .navigationTransition(.zoom(sourceID: bundle.id, in: libraryZoom))
        case .files(let bundle):
            BrowseFilesView(store: store, bundle: latest(bundle))
        case .script(let id):
            ScriptProjectDetailView(store: store, router: router, scriptID: id)
                .overlay(alignment: .top) { LibraryToast(store: store) }
        case .project(let id):
            ProjectPage(store: store, router: router, projectID: id)
                .overlay(alignment: .top) { LibraryToast(store: store) }
        }
    }

    /// Leaves a take that is gone. The Library may have left it already, so this never pops the script
    /// underneath.
    private func leaveTake(_ bundle: RecordingBundle) {
        let index = router.libraryPath.lastIndex { route in
            if case .take(let shown) = route { return shown.id == bundle.id }
            return false
        }
        if let index { router.libraryPath = Array(router.libraryPath.prefix(index)) }
    }

    // MARK: - Scripts Stack

    /// `ScriptsListView` and `ScriptProjectDetailView` add titles and toolbars, never another `NavigationStack`.
    private var scriptsStack: some View {
        NavigationStack(path: $router.scriptsPath) {
            ScriptsListView(store: store, router: router) {
                router.activeSheet = nil
            }
            .navigationDestination(for: ScriptRoute.self) { route in
                switch route {
                case .detail(let id):
                    ScriptProjectDetailView(store: store, router: router, scriptID: id)
                }
            }
        }
        .sheet(item: $router.librarySheet) { sheet in
            librarySheetContent(sheet)
                .preferredColorScheme(.dark)
                .tint(WT.ink)
        }
    }

    /// Shows a script that arrived during a recording, once the recording is over.
    private func presentPendingScriptImport() {
        guard !store.phase.isBusy, !isAudioOnlyCaptureActive,
              let pending = store.pendingScriptImport else { return }
        store.pendingScriptImport = nil
        router.openScriptImport(pending)
    }

    @ViewBuilder
    private func librarySheetContent(_ sheet: LibrarySheet) -> some View {
        switch sheet {
        case .export(let bundle):
            exportSheet(bundle) { router.librarySheet = nil }
        case .offload(let bundle):
            offloadSheet(bundle) { router.librarySheet = nil }
        }
    }

    private func exportSheet(_ bundle: RecordingBundle, onClose: @escaping () -> Void) -> some View {
        ExportSheetView(store: store, router: router, bundle: latest(bundle), onClose: onClose)
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
    }

    private func offloadSheet(_ bundle: RecordingBundle?, onClose: @escaping () -> Void) -> some View {
        OffloadSheetView(store: store, selectedBundle: bundle.map(latest), onClose: onClose)
            .presentationDragIndicator(.visible)
    }

    /// Routes hold a copy, so look the recording up again after a rename, note or circle.
    private func latest(_ bundle: RecordingBundle) -> RecordingBundle {
        store.recordings.first { $0.id == bundle.id } ?? bundle
    }

    private var halfSheetDetents: Set<PresentationDetent> {
        #if DEBUG || targetEnvironment(simulator)
        if store.launch.tallSheet { return [.large] }
        #endif
        return [.medium, .large]
    }

    /// Tall enough to show every scan and light capture at once.
    private var addSheetDetents: Set<PresentationDetent> {
        #if DEBUG || targetEnvironment(simulator)
        if store.launch.tallSheet { return [.large] }
        #endif
        return [.fraction(0.72), .large]
    }

    // MARK: - Onboarding

    private func finishOnboarding() {
        let isFirstRun = !hasStartedV2
        hasStartedV2 = true
        UserDefaults.standard.set(true, forKey: "started")
        // Apply before the camera resumes, so the session opens once and in the right mode.
        // Replaying Welcome without changing the answer leaves the current settings alone.
        if isFirstRun || store.setupMode != setupBeforeOnboarding {
            store.backend?.applySetupMode(store.setupMode)
        }
        setupBeforeOnboarding = store.setupMode
        withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) {
            router.showOnboarding = false
        }
        store.backend?.refreshPermissions()
    }

    /// Clears what a sheet leaves behind, once it really closes.
    private func sheetDidClose(_ old: ActiveSheet, next: ActiveSheet?) {
        guard old != next else { return }
        switch old {
        case .library:
            router.librarySheet = nil
        case .scripts:
            router.scriptsPath = []
            if next != .library { router.librarySheet = nil }
        case .settings:
            router.settingsPath = []
        case .audio:
            store.appendTarget = nil
        default:
            break
        }
    }

    private func sheetMountsOwnToast(_ sheet: ActiveSheet) -> Bool {
        switch sheet {
        case .library, .export:
            true
        case .tools, .audio, .acam, .flicker, .calibration, .prompter, .scripts, .scriptImport, .projects, .offload,
             .settings:
            false
        }
    }

    @ViewBuilder
    private var modalToastOverlay: some View {
        if let toast = store.statusToast, !toast.isEmpty {
            TimedToastView(message: toast) {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    if store.statusToast == toast {
                        store.statusToast = nil
                    }
                }
            }
            .padding(.top, 52)
            .padding(.horizontal, 16)
            .transition(.opacity)
        }
    }

    // MARK: - Hardware Capture & Modal Pause

    private func stopActiveAudioOnlyCapture() {
        if store.isRecordingWildTrack {
            store.backend?.stopWildTrack()
        }
        if store.irSnapshot.phase == .armed || store.irSnapshot.phase == .capturing || store.irSnapshot.phase == .analyzing {
            store.backend?.cancelIRCapture()
        }
    }

    private func handleCameraCaptureEvent(_ event: AVCaptureEvent) {
        guard event.phase == .ended,
              canHandleHardwareCapture,
              !router.isSheetPresented,
              !router.isCoverPresented else { return }
        if router.isControlsOpen && !router.isLandscape {
            router.closeControls()
        }
        store.backend?.triggerPrimaryAction()
    }

    private func syncModalCameraPause() {
        guard let backend = store.backend else { return }
        let sheet = router.activeSheet
        let isCapturing = store.phase.isBusy || isAudioOnlyCaptureActive || isObjectOrRoomPlanActive
        let wantsPause = (sheet?.pausesCamera == true)
            || router.activeCover != nil
            || router.showOnboarding
        let shouldPause = wantsPause && !isCapturing
        let pendingPauses = (router.pendingSheet?.pausesCamera == true) || router.pendingCover != nil
        if shouldPause && !isCameraPausedForModal {
            let allowPassive = (sheet?.allowsPassiveCalibration ?? false)
                && router.activeCover == nil
                && !router.showOnboarding
            isCameraPausedForModal = true
            backend.pauseForModal(allowPassiveCalibration: allowPassive)
        } else if !shouldPause && isCameraPausedForModal && (!pendingPauses || isCapturing) {
            isCameraPausedForModal = false
            backend.resumeFromModal()
        }
    }
}