import SwiftUI
import RealityKit
import RoomPlan

/// The camera screen: the picture, one bar above it, and the shutter below or beside it.
struct MainViewfinderView: View {
    let store: WitnessStore
    let router: WitnessRouter

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @State private var liveFrameAspect: CGFloat?
    /// A tool's own feed had that shape, so it says nothing about the camera that opens after the tool.
    @State private var isLiveAspectFromTool = false
    @State private var hasPrimaryLiveFrame: Bool = false
    /// How far the wait for a picture has come. nil for the first moment, which shows only the blur.
    @State private var waiting: CameraState?
    @State private var transitionRetryNonce: Int = 0
    /// Follows `store.sessionProblem` a moment later, so one that clears at once is never drawn.
    @State private var shownProblem: SessionProblem?
    /// News about a lighter setup, until it is read or the next recording starts.
    @State private var lighterNotice: LighterSetup?
    /// Lines already shown for the chosen setup, so flipping back to a camera says nothing twice.
    @State private var shownLighterLines: Set<String> = []
    @State private var explainedLighterSetup: LighterSetup?
    /// Still true while a closed card fades away.
    @State private var isCardOnScreen = false
    /// Still true while a message fades away.
    @State private var isMessageOnScreen = false
    @State private var pipCorner: PiPCorner = .topTrailing
    @GestureState private var pipDragOffset: CGSize = .zero
    @State private var isPhonePiPSwapped: Bool = false
    @State private var ridePresentedViaCover: Bool = false
    /// Shot count at the last automatic light shot. A failed shot leaves the count alone, which stops retries.
    @State private var lastAutoShotCount: Int = -1
    /// The Pro strip grows when a control opens, and the scope and the scrim make room for it.
    @State private var proStripHeight: CGFloat = WT.hitMin
    @State private var bannerHeight: CGFloat = 0
    @State private var rulerBarHeight: CGFloat = 0
    /// True for a few seconds after Previz turns on. Only news to someone who set up both cameras.
    @State private var showsPrevizNote = false
    @Namespace private var glass

    private enum PiPCorner: CaseIterable {
        case topLeading, topTrailing, bottomLeading, bottomTrailing
    }

    private struct CameraStageSpec {
        let frame: CGRect
        let fill: Bool
        let cornerRadius: CGFloat
        let isShrunk: Bool
        let allowFocus: Bool
        /// Room kept clear for the bars, measured from the picture's own edges.
        let chromeInsets: EdgeInsets
        /// How far each edge scrim reaches into the picture. Zero draws none.
        let scrim: EdgeInsets
    }

    private static let dockHeight: CGFloat = 94
    private static let dockGap: CGFloat = 12
    private static let columnWidth: CGFloat = 102
    private static let columnGap: CGFloat = 10
    private static let panelMargin: CGFloat = 8
    private static let stackSpacing: CGFloat = 12

    // MARK: - What Is On Screen

    private var isAudioStage: Bool {
        store.mode == .audio
    }

    /// The camera itself, with no job borrowing the viewfinder.
    private var isCamera: Bool { store.toolCapture == nil && !isAudioStage }

    /// The Ruler takes over the whole screen. Previz draws the same markers, but it stays the camera.
    private var isRulerOpen: Bool { !store.previzActive && store.survey.active }

    private var isPrevizOn: Bool { store.previzActive && isCamera && !store.isFront }

    private var isGuidedStep: (scan: Bool, light: Bool, plate: Bool) {
        guard store.mode == .doItAll, store.doItAll.active else { return (false, false, false) }
        return (store.doItAll.current == .scan, store.doItAll.current == .hdri, store.doItAll.current == .cleanPlate)
    }

    private var isCleanPlate: Bool { store.toolCapture == .cleanPlate || isGuidedStep.plate }

    private var isFullBleedMode: Bool {
        if isRulerOpen { return true }
        guard !isAudioStage else { return false }
        return store.setup.beside || store.mode == .scan || store.mode == .hdri
            || isGuidedStep.scan || isGuidedStep.light
    }

    private var isCapturing: Bool { store.vfIsCapturing }

    /// Camera Control is showing its own full-screen overlay.
    private var isChromeHidden: Bool { store.cameraControlFullscreen }

    private var isIdleChrome: Bool { !isCapturing && !isChromeHidden }

    /// Stays through the short preparing phase, so its glass can turn into the timer.
    private var showsFormatPill: Bool {
        !isChromeHidden && (!isCapturing || store.phase == .preparing) && isCamera
    }

    private var showsProStrip: Bool {
        router.isProStripOn && isCamera && !isChromeHidden && !router.isControlsOpen
    }

    /// Only the back camera can be tracked. Once on, the switch stays so it can always be turned off.
    private var showsPrevizToggle: Bool {
        isIdleChrome && isCamera && (store.previzActive || (!store.setup.beside && !store.isFront))
    }

    /// Hidden with Previz on, because only the 1× lens can be tracked.
    private var showsLensZoom: Bool {
        isIdleChrome && isCamera && !isPrevizOn
            && !store.setup.beside && !store.isFront
            && (!store.vfKnowsLenses || store.gear.names(front: false).count > 1)
    }

    private var showsBottomPills: Bool { showsPrevizToggle || showsLensZoom }

    private var showsCinemaOverlays: Bool {
        !isAudioStage && (isPrevizOn || !ViewfinderRenderConfig.suppressesCinemaOverlays(store: store))
    }

    private var showsFalseColorLegend: Bool {
        showsCinemaOverlays && store.setup.screen.falseColor
    }

    private var showsPrompter: Bool {
        store.setup.script.on && !isAudioStage && !isRulerOpen && store.vfIsFilmMode
    }

    /// The teleprompter sits by the lens. With another camera it joins the bottom stack instead.
    private var docksPrompter: Bool { showsPrompter && !store.setup.beside }

    /// Script controls and the Controls panel share the same space in landscape, so only one is ever open.
    private var prompterControls: Binding<Bool> {
        Binding(
            get: { router.showPrompterControls && !router.isControlsOpen },
            set: { isShown in
                if isShown { router.closeControls() }
                router.showPrompterControls = isShown
            }
        )
    }

    /// Room the teleprompter takes beside the lens. Zero without a script, so nothing else moves.
    private func prompterInsets(isLandscape: Bool) -> EdgeInsets {
        guard docksPrompter, isLandscape || !router.isControlsOpen else { return EdgeInsets() }
        if isLandscape {
            let width = PrompterOverlay.landscapeCardWidth + 14
            return router.isLandscapeLeft
                ? EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: width)
                : EdgeInsets(top: 0, leading: width, bottom: 0, trailing: 0)
        }
        let height = PrompterOverlay.cardHeight(textSize: store.setup.script.size, isLandscape: false)
        return EdgeInsets(top: height + 8, leading: 0, bottom: 0, trailing: 0)
    }

    private var isPreviewPaused: Bool {
        if store.isRideActive { return true }
        if let sheet = router.activeSheet, sheet.pausesCamera { return true }
        if router.activeCover != nil { return true }
        return router.showOnboarding
    }

    /// A sheet stops the camera, which is enough. Pausing the view too would clear the last frame, and that is what
    /// shows, blurred, when the sheet closes.
    private var isDrawingPaused: Bool {
        guard isPreviewPaused else { return false }
        return store.isSimulated || store.isRideActive || router.activeCover != nil || router.showOnboarding
    }

    /// Stopped on purpose, behind a sheet or while sound or lens measuring has the phone to itself.
    private var isCameraAway: Bool { isPreviewPaused || isLentOut }

    private var isLentOut: Bool {
        store.isCalibrating || (store.sessionOwner == .audioOnly && (router.activeSheet != nil || store.vfIsAudioCaptureActive))
    }

    private var isOverlayPaused: Bool {
        store.isRideActive || router.activeSheet != nil || router.activeCover != nil || scenePhase != .active
    }

    private var showPiP: Bool {
        guard !isAudioStage, !isRulerOpen, !isPrevizOn, store.vfIsFilmMode, store.setup.screen.pip else { return false }
        guard store.hasSecondaryFeed || store.isSimulated else { return false }
        return store.hasSecondaryFeed || store.captureCameras == .both
    }

    private var isPhonePiPFeedSwapped: Bool {
        isPhonePiPSwapped && showPiP && !store.setup.beside
    }

    private func effectiveAspect(isLandscape: Bool) -> CGFloat {
        if let live = liveFrameAspect, !store.isSimulated, live > 0.1, live < 10,
           !isLiveAspectFromTool || store.toolCapture != nil {
            return live
        }
        return ViewfinderGeometry.displayAspect(
            rawAspect: store.activePreviewAspect,
            isLandscape: isLandscape,
            camera: store.vfLeadCamera
        )
    }

    /// The camera's own picture is showing, but it has not reported a shape, which it only does for a new one.
    private var isCameraBackFromTool: Bool {
        isLiveAspectFromTool && store.toolCapture == nil && store.isSessionReady && hasPrimaryLiveFrame
    }

    /// No report means the camera has the tool's shape, so the measured one is right again.
    private func trustLiveAspect() async {
        guard isCameraBackFromTool else { return }
        // A report for a different shape comes with the first frame.
        try? await Task.sleep(for: .milliseconds(300))
        if !Task.isCancelled { isLiveAspectFromTool = false }
    }

    // MARK: - Body

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let safe = geo.safeAreaInsets
            let isLandscape = size.width > size.height
            let shutterOnLeft = isLandscape && router.interfaceOrientation == .landscapeLeft

            ZStack(alignment: .topLeading) {
                WT.canvas.ignoresSafeArea()

                // One persistent stage, so rotation, mode changes and Controls move the Metal view
                // instead of recreating it. The overlay keeps a full-screen picture from growing the ZStack.
                if !isAudioStage || isRulerOpen {
                    let spec = cameraStageSpec(
                        size: size,
                        safe: safe,
                        isLandscape: isLandscape,
                        shutterOnLeft: shutterOnLeft
                    )
                    Color.clear
                        .overlay(alignment: .topLeading) {
                            cameraStage(spec, isLandscape: isLandscape)
                                .frame(width: spec.frame.width, height: spec.frame.height)
                                .padding(.leading, max(0, spec.frame.minX))
                                .padding(.top, max(0, spec.frame.minY))
                        }
                        .ignoresSafeArea()
                }

                Group {
                    if isRulerOpen {
                        SurveyOverlayView(store: store, isPictureReady: !isPictureCovered, bottomBarHeight: $rulerBarHeight) {
                            store.backend?.setSurveyActive(false)
                        }
                    } else if isLandscape {
                        landscapeLayout(size: size, shutterOnLeft: shutterOnLeft)
                    } else {
                        portraitLayout(size: size)
                    }
                }
                .frame(width: size.width, height: size.height)

                // Practical light during a recording. A .ride cover shows its own copy, and
                // ridePresentedViaCover stops a second one flashing while that cover closes.
                if store.isRideActive && router.activeCover != .ride && !ridePresentedViaCover {
                    RideOverlayView(store: store, isEmbedded: true) {
                        store.backend?.setPracticalLightActive(false, preset: store.setup.elevator.preset)
                    }
                    .frame(width: size.width, height: size.height)
                    .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height)
            .onAppear {
                router.isLandscape = isLandscape
                ridePresentedViaCover = (router.activeCover == .ride)
            }
            .onChange(of: isLandscape) { _, next in
                router.isLandscape = next
            }
            .onChange(of: router.activeCover) { old, next in
                if next == .ride {
                    ridePresentedViaCover = true
                } else if old == .ride {
                    if store.isRideActive {
                        if let backend = store.backend {
                            backend.setPracticalLightActive(false, preset: store.setup.elevator.preset)
                        } else {
                            store.isRideActive = false
                        }
                    }
                    ridePresentedViaCover = false
                }
            }
            .onChange(of: store.isRideActive) { _, active in
                if !active && router.activeCover != .ride {
                    ridePresentedViaCover = false
                }
            }
            .onChange(of: showPiP) { _, visible in
                if !visible { isPhonePiPSwapped = false }
            }
            .onChange(of: store.setup.beside) { _, _ in
                isPhonePiPSwapped = false
            }
            .onChange(of: store.isFront) { _, _ in
                isPhonePiPSwapped = false
            }
            .animation(WT.motion(WT.medium, reduce: reduceMotion), value: router.isControlsOpen)
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: store.mode)
            .animation(WT.motion(WT.spring, reduce: reduceMotion), value: isCapturing)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: showsProStrip)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isPrevizOn)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: message)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.postTakeBanner)
        }
        .task(id: autoShot) { await shootWhenAligned(autoShot) }
        .task(id: store.sessionProblem) { await followProblem(store.sessionProblem) }
        .task(id: isCardOpen) { await followCard(isOpen: isCardOpen) }
        .task(id: isCameraBackFromTool) { await trustLiveAspect() }
        .task(id: message != nil) { await followMessage(isShown: message != nil) }
        .onChange(of: cameraState?.name) { _, name in
            if name != nil { explainedLighterSetup = nil }
        }
        .onChange(of: chosenSetup) { shownLighterLines = [] }
        .onChange(of: runningLighterLine, initial: true) { _, line in noteLighterSetup(line) }
        .onChange(of: isCapturing) { _, capturing in
            guard capturing else { return }
            lighterNotice = nil
            explainedLighterSetup = nil
        }
        .onChange(of: store.previzActive) { _, isOn in
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                showsPrevizNote = isOn && store.recordsBothCameras
            }
        }
        .task(id: showsPrevizNote) { await retirePrevizNote() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.root")
    }

    // MARK: - Stage Geometry

    /// Space a bar needs from the slot's edge: beside the picture when the black gap has room for it,
    /// otherwise just inside the picture.
    private func barPadding(gap: CGFloat) -> CGFloat {
        gap >= 56 ? gap - 50 : gap + 10
    }

    private func pictureGap(slot: CGSize, inner: CGSize, isLandscape: Bool) -> (x: CGFloat, y: CGFloat) {
        let fitted = ViewfinderGeometry.fittedRect(in: inner, aspect: effectiveAspect(isLandscape: isLandscape))
        return (max(0, (slot.width - fitted.width) / 2), max(0, (slot.height - fitted.height) / 2))
    }

    private func portraitSlotHeight(_ size: CGSize) -> CGFloat {
        max(200, size.height - Self.dockHeight - Self.dockGap - 4)
    }

    /// Height of the controls stacked at the bottom of the picture.
    private var bottomStackHeight: CGFloat {
        var rows: [CGFloat] = []
        if showsFalseColorLegend { rows.append(28) }
        if isCapturing {
            if store.phase == .scanning || store.vfIsNativeScanActive { rows.append(60) }
            if store.vfIsLightSessionOpen { rows.append(WT.hitMin) }
        } else if !isChromeHidden {
            if quietLine != nil { rows.append(20) }
            if showsBottomPills { rows.append(WT.hitMin) }
        }
        if showsProStrip { rows.append(proStripHeight) }
        return rows.reduce(0, +) + CGFloat(max(0, rows.count - 1)) * Self.stackSpacing
    }

    /// The Ruler has bars of its own, and no shutter.
    private func rulerInsets(_ safe: EdgeInsets) -> EdgeInsets {
        EdgeInsets(
            top: safe.top + 8 + WT.hitMin + 10,
            leading: safe.leading + 16,
            bottom: safe.bottom + rulerBarHeight + 10,
            trailing: safe.trailing + 16
        )
    }

    private func cameraStageSpec(
        size: CGSize,
        safe: EdgeInsets,
        isLandscape: Bool,
        shutterOnLeft: Bool
    ) -> CameraStageSpec {
        let screen = CGSize(
            width: size.width + safe.leading + safe.trailing,
            height: size.height + safe.top + safe.bottom
        )
        // Keep the live viewfinder full-bleed so the Liquid Glass Controls sheet refracts it.
        let fullBleed = isFullBleedMode
        let canFocus = !isRulerOpen && store.mode != .scan && !isGuidedStep.scan
        let bottomStack = bottomStackHeight

        if isLandscape {
            let column = Self.columnWidth + Self.columnGap
            let panel = router.isControlsOpen ? WT.sideInspectorWidth + Self.panelMargin * 2 : 14
            if fullBleed {
                return CameraStageSpec(
                    frame: CGRect(origin: .zero, size: screen),
                    fill: true,
                    cornerRadius: 0,
                    isShrunk: false,
                    allowFocus: canFocus,
                    chromeInsets: isRulerOpen ? rulerInsets(safe) : EdgeInsets(
                        top: safe.top + 66,
                        leading: safe.leading + (shutterOnLeft ? column : panel),
                        bottom: safe.bottom + bottomStack + 20,
                        trailing: safe.trailing + (shutterOnLeft ? panel : column)
                    ),
                    scrim: EdgeInsets(
                        top: safe.top + 100,
                        leading: shutterOnLeft ? safe.leading + column + 40 : 0,
                        bottom: safe.bottom + 100,
                        trailing: shutterOnLeft ? 0 : safe.trailing + column + 40
                    )
                )
            }
            let slot = CGSize(width: max(180, size.width - column), height: size.height)
            let inner = CGSize(width: max(120, slot.width - 12), height: max(120, slot.height - 12))
            let gap = pictureGap(slot: slot, inner: inner, isLandscape: true)
            let bar = barPadding(gap: gap.y)
            return CameraStageSpec(
                frame: CGRect(
                    x: safe.leading + (shutterOnLeft ? column : 0) + (slot.width - inner.width) / 2,
                    y: safe.top + (slot.height - inner.height) / 2,
                    width: inner.width,
                    height: inner.height
                ),
                fill: false,
                cornerRadius: 18,
                isShrunk: false,
                allowFocus: canFocus,
                chromeInsets: EdgeInsets(
                    top: max(12, bar + WT.hitMin + 12 - gap.y),
                    leading: shutterOnLeft ? 14 : max(14, panel - gap.x),
                    bottom: max(12, bar + bottomStack + 10 - gap.y),
                    trailing: shutterOnLeft ? max(14, panel - gap.x) : 14
                ),
                scrim: EdgeInsets(top: 100, leading: 0, bottom: 100, trailing: 0)
            )
        }

        if fullBleed {
            return CameraStageSpec(
                frame: CGRect(origin: .zero, size: screen),
                fill: true,
                cornerRadius: 0,
                isShrunk: false,
                allowFocus: canFocus,
                chromeInsets: isRulerOpen ? rulerInsets(safe) : EdgeInsets(
                    top: safe.top + 66,
                    leading: safe.leading + 16,
                    bottom: safe.bottom + Self.dockHeight + Self.dockGap + bottomStack + 26,
                    trailing: safe.trailing + 16
                ),
                scrim: EdgeInsets(
                    top: safe.top + 110,
                    leading: 0,
                    bottom: safe.bottom + Self.dockHeight + bottomStack + 90,
                    trailing: 0
                )
            )
        }


        let slot = CGSize(width: size.width, height: portraitSlotHeight(size))
        let inner = CGSize(width: max(120, size.width - 12), height: slot.height)
        let gap = pictureGap(slot: slot, inner: inner, isLandscape: false)
        let bar = barPadding(gap: gap.y)
        return CameraStageSpec(
            frame: CGRect(
                x: safe.leading + (size.width - inner.width) / 2,
                y: safe.top,
                width: inner.width,
                height: inner.height
            ),
            fill: false,
            cornerRadius: 20,
            isShrunk: false,
            allowFocus: canFocus,
            chromeInsets: EdgeInsets(
                top: max(12, bar + WT.hitMin + 12 - gap.y),
                leading: 12,
                bottom: max(12, bar + bottomStack + 10 - gap.y),
                trailing: 12
            ),
            scrim: EdgeInsets(top: 110, leading: 0, bottom: bottomStack + 90, trailing: 0)
        )
    }

    // MARK: - Portrait

    private func portraitLayout(size: CGSize) -> some View {
        let slot = CGSize(width: size.width, height: portraitSlotHeight(size))
        let gap = isFullBleedMode || isAudioStage
            ? (x: CGFloat(0), y: CGFloat(0))
            : pictureGap(
                slot: slot,
                inner: CGSize(width: max(120, size.width - 12), height: slot.height),
                isLandscape: false
            )
        let bar = barPadding(gap: gap.y)
        let side = max(16, min(gap.x, 24) + 10)

        return VStack(spacing: 0) {
            if router.isControlsOpen {
                // Controls covers the lower half. The picture above it still takes taps to focus.
                topBar
                    .padding(.horizontal, side)
                    .padding(.top, bar)
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 0) {
                    topBar
                    messageSlot
                        .padding(.top, 8)
                    if docksPrompter {
                        // An empty message slot already leaves 8 pt under the top bar.
                        prompter(isLandscape: false, isLandscapeLeft: false)
                            .padding(.top, isMessageSlotEmpty ? 0 : 8)
                            .layoutPriority(1)
                    }
                    if isAudioStage {
                        audioStage
                            .padding(.horizontal, -side)
                            .padding(.top, 6)
                    } else {
                        Spacer(minLength: 8)
                    }
                    bottomStack(isLandscape: false)
                }
                .padding(.horizontal, side)
                .padding(.top, bar)
                .padding(.bottom, bar)
                .frame(width: slot.width, height: slot.height)

                Spacer(minLength: Self.dockGap)

                if !isChromeHidden {
                    ShutterDockView(
                        store: store,
                        router: router,
                        isVertical: false,
                        isCameraDown: problem != nil,
                        pictureWait: pictureWait,
                        onToggleRide: toggleRide
                    )
                    .frame(height: Self.dockHeight)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    // MARK: - Landscape

    private func landscapeLayout(size: CGSize, shutterOnLeft: Bool) -> some View {
        let slot = CGSize(width: max(180, size.width - Self.columnWidth - Self.columnGap), height: size.height)
        let gap = isFullBleedMode || isAudioStage
            ? (x: CGFloat(0), y: CGFloat(0))
            : pictureGap(
                slot: slot,
                inner: CGSize(width: max(120, slot.width - 12), height: max(120, slot.height - 12)),
                isLandscape: true
            )
        let bar = barPadding(gap: gap.y)
        let side = max(14, min(gap.x, 24) + 12)
        // Bars slide out from under the panel. The picture itself never moves.
        let panelSide = router.isControlsOpen ? WT.sideInspectorWidth + Self.panelMargin * 2 : side

        return HStack(spacing: Self.columnGap) {
            if shutterOnLeft { landscapeColumn }

            VStack(spacing: 0) {
                topBar
                messageSlot
                    .padding(.top, 6)
                if docksPrompter {
                    landscapePrompterRow(lensOnRight: shutterOnLeft)
                        .padding(.top, isMessageSlotEmpty ? 0 : 6)
                } else {
                    if isAudioStage {
                        audioStage
                            .padding(.top, 4)
                    } else {
                        Spacer(minLength: 6)
                    }
                    bottomStack(isLandscape: true)
                }
            }
            .padding(.leading, shutterOnLeft ? side : panelSide)
            .padding(.trailing, shutterOnLeft ? panelSide : side)
            .padding(.vertical, bar)
            .frame(width: slot.width, height: slot.height)

            if !shutterOnLeft { landscapeColumn }
        }
        .overlay(alignment: shutterOnLeft ? .trailing : .leading) {
            if router.isControlsOpen {
                ProDrawerView(store: store, router: router, isDockedSideInspector: true)
                    .frame(width: WT.sideInspectorWidth)
                    .frame(maxHeight: .infinity)
                    .clipShape(.rect(cornerRadius: 28))
                    .background(.black.opacity(0.48), in: .rect(cornerRadius: 28))
                    .glassEffect(.regular, in: .rect(cornerRadius: 28))
                    .padding(Self.panelMargin)
                    .transition(reduceMotion ? .opacity : .move(edge: shutterOnLeft ? .trailing : .leading))
            }
        }
    }

    /// The teleprompter by the lens and the bottom stack beside it, so the two can never overlap.
    private func landscapePrompterRow(lensOnRight: Bool) -> some View {
        HStack(alignment: .top, spacing: Self.stackSpacing) {
            if !lensOnRight {
                prompter(isLandscape: true, isLandscapeLeft: false)
                    .layoutPriority(1)
            }
            if router.isControlsOpen || prompterControls.wrappedValue {
                Spacer(minLength: 0)
            } else {
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    bottomStack(isLandscape: true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if lensOnRight {
                prompter(isLandscape: true, isLandscapeLeft: true)
                    .layoutPriority(1)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var landscapeColumn: some View {
        Group {
            if isChromeHidden {
                Color.clear
            } else {
                ShutterDockView(
                    store: store,
                    router: router,
                    isVertical: true,
                    isCameraDown: problem != nil,
                    pictureWait: pictureWait,
                    onToggleRide: toggleRide
                )
            }
        }
        .frame(width: Self.columnWidth)
    }

    // MARK: - Top Bar

    private var topBar: some View {
        GlassEffectContainer(spacing: 8) {
            ZStack {
                HStack(spacing: 8) {
                    topBarLeading
                    Spacer(minLength: 0)
                    topBarTrailing
                }
                topBarCenter
            }
            .frame(minHeight: WT.hitMin)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    @ViewBuilder
    private var topBarLeading: some View {
        if let job = store.toolCapture {
            if isIdleChrome { JobTitle(title: job.title) }
        } else if isIdleChrome, isCamera {
            ProjectPill(isKnown: store.vfKnowsProject, name: store.activeProject?.project.name) { router.openSheet(.projects) }
                .glassEffectID("project", in: glass)
        }
    }

    @ViewBuilder
    private var topBarCenter: some View {
        if store.phase == .recording {
            // The format pill's glass turns into the timer. Solid red covers it: recording is a signal.
            RecordingTimer(store: store)
                .glassEffect(WT.chromeGlass, in: .capsule)
                .glassEffectID("status", in: glass)
        } else if let label = workingLabel {
            WorkingPill(label: label)
        }
    }

    @ViewBuilder
    private var topBarTrailing: some View {
        if store.phase == .recording {
            if !isChromeHidden { meter }
        } else if store.toolCapture != nil {
            if isIdleChrome {
                GlassTextButton(title: "Done", id: "vf.tool_done") { store.backend?.endToolCapture() }
            }
        } else if showsFormatPill {
            if store.permissions.microphone == .denied, isIdleChrome, !router.isControlsOpen {
                // Only the symbol, so the project keeps its name.
                GlassCircleButton(symbol: "mic.slash.fill", label: "Microphone off", id: "vf.mic_off", badge: WT.warn) {
                    WT.hapticLight()
                    router.openSheet(.audio)
                }
            }
            if !(router.isLandscape && router.isControlsOpen) {
                FormatPill(store: store, isOn: showsProStrip) {
                    if router.isControlsOpen { router.closeControls() } else { router.isProStripOn.toggle() }
                }
                .glassEffectID("status", in: glass)
                .allowsHitTesting(store.phase == .idle)
            }
            if isIdleChrome, router.isLandscape || !router.isControlsOpen {
                GlassCircleButton(symbol: "plus", label: "Add", id: "vf.add") {
                    WT.hapticLight()
                    router.openSheet(.tools)
                }
                .accessibilityHint("Scans, light, measuring and on-set tools")
                .glassEffectID("add", in: glass)
            }
        }
    }

    private var meter: some View {
        CompactAudioMeterButton(
            meterHub: store.meterHub,
            fallback: { store.audioSummary },
            micDenied: store.permissions.microphone == .denied
        ) {
            if store.phase.isActivelyRecording {
                store.backend?.resetClipHold()
            } else {
                router.openSheet(.audio)
            }
        }
    }

    private var workingLabel: String? {
        guard case .processing = store.phase else {
            if case .saving = store.phase { return "Saving" }
            return nil
        }
        return store.vfIsLightProbe ? "Building the light map" : "Finishing up"
    }

    // MARK: - Message Slot

    /// One line at a time: errors, then news about what just happened, then warnings, then hints.
    private var message: ViewfinderMessage? {
        if let captureMessage { return captureMessage }
        // RootView shows toasts over sheets, so this one waits its turn.
        if let toast = store.statusToast, !toast.isEmpty, router.activeSheet == nil, router.activeCover == nil {
            return ViewfinderMessage(id: "toast_\(toast)", text: toast, isTemporary: true)
        }
        if let lighterMessage { return lighterMessage }
        if let warning { return warning }
        guard !isChromeHidden else { return nil }
        if case .between(let prompt) = store.phase, !prompt.isEmpty {
            return ViewfinderMessage(id: "between", text: prompt)
        }
        if let hint = store.coachHint, !router.isControlsOpen, store.appendTarget == nil {
            return ViewfinderMessage(
                id: "hint_\(hint.id)",
                text: hint.text,
                tone: hint.tone == .warn || hint.tone == .alert ? .warning : .plain,
                actionLabel: hint.actionLabel,
                actionID: hint.actionID
            )
        }
        return nil
    }

    private var captureMessage: ViewfinderMessage? {
        guard store.mode == .scan else { return nil }
        let (text, isSaved): (String?, Bool) = switch store.scanSubmode {
        case .room: (store.roomPlan.errorMessage, store.roomPlan.stage == .completed)
        case .object: (store.objectCapture.errorMessage, store.objectCapture.stage == .completed)
        case .lidar, .face: (nil, false)
        }
        guard let text, !text.isEmpty else { return nil }
        // A finished scan is saved. What it says then is a note about how.
        return ViewfinderMessage(id: "capture", text: text, tone: isSaved ? .warning : .error)
    }

    private var lighterMessage: ViewfinderMessage? {
        guard let lighterNotice, lighterNotice.line == store.lighterSetup?.line, store.vfIsFilmMode, !isCapturing,
              problem == nil, explainedLighterSetup == nil,
              router.activeSheet == nil, router.activeCover == nil else { return nil }
        return ViewfinderMessage(
            id: Self.lighterMessageID,
            text: lighterNotice.line,
            actionLabel: "Why?",
            actionID: Self.lighterMessageID,
            isTemporary: true,
            seconds: 8
        )
    }

    private var warning: ViewfinderMessage? {
        let telemetry = store.telemetry
        if telemetry.thermalLevel >= 3, problem?.kind != .tooHot {
            return ViewfinderMessage(id: "hot", text: "iPhone is too hot. Recording may stop.", tone: .warning)
        }
        if store.phase == .recording, telemetry.liveMainDrops > 0 {
            let count = telemetry.liveMainDrops
            return ViewfinderMessage(
                id: "drops",
                text: count == 1 ? "1 frame was dropped" : "\(count) frames were dropped",
                tone: .warning
            )
        }
        if telemetry.exposureShifted, store.setup.light.warnOnShift {
            return ViewfinderMessage(id: "exposure", text: "Exposure changed while locked", tone: .warning)
        }
        return nil
    }

    private var isMessageSlotEmpty: Bool {
        message == nil && !(isIdleChrome && (store.mode == .doItAll || store.appendTarget != nil))
    }

    @ViewBuilder
    private var messageSlot: some View {
        VStack(spacing: 8) {
            if store.mode == .doItAll, isIdleChrome {
                GuidedStepsView(
                    state: store.doItAll,
                    onSkip: { store.backend?.advanceDoItAll(skip: true) },
                    onFinish: { store.backend?.finishDoItAll() }
                )
            }
            if let message {
                MessagePill(message: message, onAction: handleMessageAction) {
                    if message.id == Self.lighterMessageID {
                        lighterNotice = nil
                    } else if store.statusToast == message.text {
                        store.statusToast = nil
                    }
                }
            } else if let target = store.appendTarget, isIdleChrome {
                AppendTargetChip(title: target.displayTitle(for: store.setupMode)) {
                    store.appendTarget = nil
                }
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    // MARK: - Bottom Stack

    private static let previzNote = "Previz films the back camera only"

    /// Landscape is short, so there the note sits beside the switch, which already says Previz.
    /// Larger text would wrap there and lift the buttons, so it takes the line above them instead.
    private var previzLine: String? {
        guard showsPrevizNote, isPrevizOn, router.isLandscape, dynamicTypeSize <= .large else { return nil }
        return "Back camera only"
    }

    private func retirePrevizNote() async {
        guard showsPrevizNote else { return }
        AccessibilityNotification.Announcement(Self.previzNote).post()
        // Leaving the screen ends the wait early, so coming back never shows or speaks it again.
        try? await Task.sleep(for: .seconds(4))
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { showsPrevizNote = false }
    }

    /// The plain sentence for the current mode, when nothing is running.
    private var quietLine: String? {
        // A card over the picture already says what matters.
        guard isIdleChrome, cameraState?.card == nil else { return nil }
        if isPrevizOn { return showsPrevizNote && previzLine == nil ? Self.previzNote : nil }
        if store.mode == .scan {
            if store.scanSubmode == .room {
                if store.isRoomScanStarting { return "Starting the room scan" }
                if store.roomCaptureView == nil, store.gear.supports(.room) { return "Press record to scan the room" }
            }
            return store.scanSubmode.viewfinderLine
        }
        guard store.mode == .hdri else { return nil }
        let progress = store.hdriProgress
        switch store.hdriSubmode {
        case .probe:
            return progress.alignedToTarget ? "Press the shutter to start" : "Aim at the dot to start"
        case .cleanPlate:
            return progress.cleanPlateCount > 0
                ? "Clear the frame and hold steady · \(progress.cleanPlateCount) saved"
                : "Clear the frame and hold steady"
        case .chart:
            return progress.chartCount > 0
                ? "Line up the chart or balls · \(progress.chartCount) saved"
                : "Line up the chart or balls"
        }
    }

    @ViewBuilder
    private func bottomStack(isLandscape: Bool) -> some View {
        VStack(spacing: Self.stackSpacing) {
            ScanProgressCard(store: store)

            if store.vfIsLightSessionOpen, !store.hdriProgress.isStitching {
                LightProgressPill(progress: store.hdriProgress, isShooting: store.phase != .idle)
            }

            if let banner = store.postTakeBanner, isIdleChrome, !isBannerHeld {
                let liveRecording = store.recordings.first { $0.id == banner.recording.id } ?? banner.recording
                PostTakeToast(
                    banner: banner,
                    title: banner.recording.displayTitle(for: store.setupMode),
                    isKept: liveRecording.flagged,
                    onView: {
                        store.postTakeBanner = nil
                        router.openInspector(liveRecording)
                    },
                    onAddScan: {
                        store.postTakeBanner = nil
                        store.backend?.startPostTakeScan(for: banner.recording)
                    },
                    onToggleKeep: {
                        WT.hapticSelect()
                        Task { await store.backend?.toggleFlag(liveRecording) }
                    },
                    onNextTake: { startNextTake(after: banner) },
                    onDismiss: {
                        if store.postTakeBanner?.id == banner.id { store.postTakeBanner = nil }
                    }
                )
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bannerHeight = $0 }
            }

            if showsFalseColorLegend {
                FalseColorLegendView()
            }

            if showsPrompter && store.setup.beside {
                prompter(isLandscape: isLandscape, isLandscapeLeft: false)
            }

            if let quietLine {
                QuietLine(text: quietLine)
            }

            if showsProStrip {
                ProStripView(store: store, router: router)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { proStripHeight = $0 }
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 10)))
            }

            if showsBottomPills { bottomPills }
        }
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isBannerHeld)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        // An open dial is offered all the height the top bar leaves, and fits itself to it.
        .layoutPriority(1)
    }

    /// Landscape has no room for it and a card, so it comes once the card goes.
    private var isBannerHeld: Bool {
        router.isLandscape && isCardOpen
    }

    /// Previz on the left and the lens in the centre. With Previz on, adding a marker takes the lens's place.
    private var bottomPills: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 10) {
                    if showsPrevizToggle {
                        PrevizToggle(
                            isOn: store.previzActive,
                            isStarting: store.previzStarting,
                            isAvailable: canTogglePreviz
                        ) {
                            store.backend?.setPreviz(!store.previzActive)
                        }
                        .layoutPriority(1)
                    }
                    if router.isLandscape, let previzLine { QuietLine(text: previzLine) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isPrevizOn {
                    AddMarkerButton(store: store)
                } else if showsLensZoom {
                    LensSwitcherPill(isKnown: store.vfKnowsLenses, gear: store.gear, activeLens: store.setup.back.lens) {
                        store.backend?.selectBackLens($0)
                    }
                }

                HStack(spacing: 0) {
                    if isPrevizOn, !store.survey.points.isEmpty {
                        GlassCircleButton(symbol: "arrow.uturn.backward", label: "Remove last marker", id: "previz.undo") {
                            WT.hapticLight()
                            store.backend?.removeLastSurveyPoint()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }

    private func prompter(isLandscape: Bool, isLandscapeLeft: Bool) -> some View {
        PrompterOverlay(
            store: store,
            showControls: prompterControls,
            isOtherCameraMode: store.setup.beside,
            isLandscape: isLandscape,
            isLandscapeLeft: isLandscapeLeft,
            onOpenScript: { router.openScripts(scriptID: store.activeScriptID) },
            onClose: {
                router.showPrompterControls = false
                store.backend?.deactivateScript()
            }
        )
    }

    private func startNextTake(after banner: PostTakeBanner) {
        WT.hapticLight()
        store.postTakeBanner = nil
        router.showPrompterControls = false
        // The script may have been closed since. Without this the next take would lose its link to it.
        if let id = banner.scriptID, !store.setup.script.on || store.activeScriptID != id,
           let script = store.scripts.first(where: { $0.id == id }) {
            store.backend?.activateScriptForRecording(script)
        }
        store.backend?.prompterReset()
        store.backend?.triggerPrimaryAction()
    }

    private var audioStage: some View {
        AudioModeStageView(
            store: store,
            router: router,
            attachTarget: store.appendTarget
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Light: Automatic Shots

    private struct AutoShot: Equatable {
        var isReady: Bool
        var target: Int?
        var count: Int
    }

    /// Ready once the person has taken the first shot and the next target is lined up.
    private var autoShot: AutoShot {
        let progress = store.hdriProgress
        let count = progress.capturedCount
        let isOpen = store.vfIsLightProbe && count > 0 && count < progress.sectors.count
        return AutoShot(
            isReady: isOpen && progress.alignedToTarget && !progress.isStitching && store.phase == .idle
                && !isOverlayPaused && !router.isControlsOpen && !isRulerOpen,
            target: isOpen ? progress.nearestSectorID : nil,
            count: store.vfIsLightProbe ? count : 0
        )
    }

    private func shootWhenAligned(_ shot: AutoShot) async {
        if shot.count == 0 { lastAutoShotCount = -1 }
        guard shot.isReady, shot.count != lastAutoShotCount else { return }
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled, autoShot == shot else { return }
        lastAutoShotCount = shot.count
        WT.hapticMedium()
        store.backend?.captureHDRISector()
    }

    // MARK: - Camera Stage

    private func cameraStage(_ spec: CameraStageSpec, isLandscape: Bool) -> some View {
        let container = spec.frame.size
        let insets = spec.chromeInsets
        let aspect = effectiveAspect(isLandscape: isLandscape)
        let fitted = spec.fill
            ? CGRect(origin: .zero, size: container)
            : ViewfinderGeometry.fittedRect(in: container, aspect: aspect, fill: false)
        let imageRect = spec.fill
            ? ViewfinderGeometry.fittedRect(in: container, aspect: aspect, fill: true)
            : CGRect(origin: .zero, size: fitted.size)
        let swapPhonePiP = isPhonePiPFeedSwapped
        var cfg = ViewfinderRenderConfig.from(
            store: store,
            isSecondary: swapPhonePiP,
            contentMode: spec.fill ? .fill : .fit,
            reduceMotion: reduceMotion,
            isPaused: isDrawingPaused
        )
        if (swapPhonePiP || isPrevizOn) && showsCinemaOverlays {
            let sc = store.setup.screen
            cfg.falseColor = sc.falseColor
            cfg.zebras = sc.burnt
            cfg.peaking = sc.sharp
            cfg.scope = sc.scope
        }
        let scopeActive = showsCinemaOverlays && !spec.isShrunk && !isOverlayPaused && cfg.scope != .off
        if !scopeActive {
            cfg.scope = .off
        }
        cfg.holdLastFrame = !store.isSimulated && !isDrawingPaused && expectsMetalLiveFrame
        let isCovered = isPictureCovered
        let state = cameraState
        let hasCard = state?.card != nil
        let script = prompterInsets(isLandscape: isLandscape)

        return ZStack {
            // Sized to the picture itself, so overlays and tap to focus line up with it exactly.
            ZStack {
                ZStack {
                    activePreviewSurface(config: cfg, enableScope: scopeActive)
                        .overlay { Color.black.opacity(isCovered ? coverDim(for: state) : 0) }

                    if isCleanPlate && !isRulerOpen && !isCovered {
                        LastTakeOnionSkin(store: store)
                            .frame(width: imageRect.width, height: imageRect.height)
                            .position(x: imageRect.midX, y: imageRect.midY)
                    }

                    edgeScrims(spec.scrim)

                    if showsCinemaOverlays && store.vfIsFilmMode {
                        let sc = store.setup.screen
                        if sc.frame != .none || sc.safeAreas || sc.grid || sc.crosshair {
                            FrameGuideOverlay(
                                frame: sc.frame,
                                matteOpacity: sc.matteOpacity,
                                safeAreas: sc.safeAreas,
                                grid: sc.grid,
                                crosshair: sc.crosshair
                            )
                            .frame(width: imageRect.width, height: imageRect.height)
                            .position(x: imageRect.midX, y: imageRect.midY)
                        }
                    }

                    if isPrevizOn && !isCovered {
                        PrevizOverlay(survey: store.survey, showsReticle: isIdleChrome)
                            .frame(width: imageRect.width, height: imageRect.height)
                            .position(x: imageRect.midX, y: imageRect.midY)
                            .transition(.opacity)
                    }

                    // The Previz crosshair uses the same spot.
                    if store.setup.screen.level && state == nil && !spec.isShrunk && !isRulerOpen
                        && !(isPrevizOn && isIdleChrome) {
                        HorizonLevelOverlay(
                            meterHub: store.meterHub,
                            fallbackPitch: store.telemetry.pitchDeg,
                            fallbackRoll: store.telemetry.rollDeg,
                            isPaused: isOverlayPaused,
                            suppressHaptics: store.phase.isActivelyRecording
                        )
                    }

                    if spec.allowFocus && !isUsingNativeARHost && store.phase != .scanning && store.isSessionReady && !isCovered
                        // A second tap on a button of the fading card is not for the picture.
                        && !isCardOnScreen {
                        focusOverlay(imageRect: imageRect, visibleSize: fitted.size)
                    }
                }
                .frame(width: fitted.width, height: fitted.height)
                .animation(WT.motion(.easeOut(duration: 0.14), reduce: reduceMotion), value: isCovered)
                .animation(WT.motion(.easeOut(duration: 0.16), reduce: reduceMotion), value: state?.name)
                .task(id: pictureWait) { await watchTransition() }

                if !spec.isShrunk && !isRulerOpen && !hasCard {
                    if store.vfIsLightProbe {
                        // Centred on the picture itself; the insets only mark where dots would hide under a bar.
                        HDRIGuideOverlay(progress: store.hdriProgress, insets: insets)
                    } else {
                        captureGuides
                            .padding(insets)
                    }
                }

                if showsCinemaOverlays && store.setup.screen.scope != .off && !spec.isShrunk && !hasCard {
                    ScopeOverlayView(
                        scopeBox: router.scopeBox,
                        mode: store.setup.screen.scope,
                        onCycle: cycleScope,
                        availableSize: CGSize(
                            width: max(0, fitted.width - insets.leading - insets.trailing),
                            height: max(0, fitted.height - insets.top - insets.bottom)
                        ),
                        isPaused: isOverlayPaused
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(insets)
                }

                if showPiP && !spec.isShrunk
                    && !(showsPrompter && prompterControls.wrappedValue) {
                    let pip = isLandscape ? CGSize(width: 136, height: 78) : CGSize(width: 96, height: 148)
                    // The transient post-take toast isn't included in bottomStackHeight.
                    let toastHeight: CGFloat = showsPrompter && isIdleChrome && store.postTakeBanner != nil ? 100 : 0
                    let pipInsets = EdgeInsets(
                        top: insets.top + (message == nil && !isMessageOnScreen ? 0 : WT.hitMin + 8) + script.top,
                        leading: insets.leading + script.leading,
                        bottom: insets.bottom + toastHeight,
                        trailing: insets.trailing + script.trailing
                    )
                    if !showsPrompter || (
                        fitted.width - pipInsets.leading - pipInsets.trailing >= pip.width &&
                        fitted.height - pipInsets.top - pipInsets.bottom >= pip.height
                    ) {
                        SecondPicture(
                            isSimulated: store.isSimulated && !store.vfIsLaunchStaged,
                            isCovered: isCardOpen || isCardOnScreen || state == .slow
                        ) { onPicture in
                            pipOverlay(in: fitted.size, size: pip, insets: pipInsets, onPicture: onPicture)
                        }
                        .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.15))))
                    }
                }

                if case .countdown(let n) = store.phase {
                    Text("\(n)")
                        .font(.system(size: 84, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText(countsDown: true))
                        .frame(width: 148, height: 148)
                        .glassEffect(WT.chromeGlass, in: .circle)
                        .offset(x: (script.leading - script.trailing) / 2, y: script.top / 2)
                        .allowsHitTesting(false)
                        .accessibilityLabel("Countdown \(n)")
                        .accessibilityIdentifier("vf.countdown")
                }
            }
            .frame(width: fitted.width, height: fitted.height)
            .clipShape(.rect(cornerRadius: spec.cornerRadius, style: .continuous))
            .position(x: fitted.midX, y: fitted.midY)
        }
        .frame(width: container.width, height: container.height)
        .overlay {
            let area = stateArea(in: container, picture: fitted, insets: insets, script: script, isLandscape: isLandscape)
            stateLayer(state, space: area.size)
                .frame(width: area.width, height: area.height)
                .position(x: area.midX, y: area.midY)
        }
    }

    /// Soft black at the picture's edges, so white text and clear glass read over a bright window.
    private func edgeScrims(_ reach: EdgeInsets) -> some View {
        let edge = reduceTransparency ? 0.70 : 0.35
        let shade = Gradient(stops: [
            .init(color: .black.opacity(edge), location: 0),
            .init(color: .black.opacity(edge * 0.72), location: 0.45),
            .init(color: .black.opacity(edge * 0.26), location: 0.78),
            .init(color: .clear, location: 1),
        ])
        return ZStack {
            LinearGradient(gradient: shade, startPoint: .top, endPoint: .bottom)
                .frame(height: reach.top)
                .frame(maxHeight: .infinity, alignment: .top)
            LinearGradient(gradient: shade, startPoint: .bottom, endPoint: .top)
                .frame(height: reach.bottom)
                .frame(maxHeight: .infinity, alignment: .bottom)
            LinearGradient(gradient: shade, startPoint: .leading, endPoint: .trailing)
                .frame(width: reach.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            LinearGradient(gradient: shade, startPoint: .trailing, endPoint: .leading)
                .frame(width: reach.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The part of the stage that no bar or panel covers.
    private func stateArea(
        in container: CGSize,
        picture: CGRect,
        insets: EdgeInsets,
        script: EdgeInsets,
        isLandscape: Bool
    ) -> CGRect {
        // Without a panel, the black beside a narrow picture is free too.
        let reach = router.isControlsOpen ? 0 : max(0, picture.minX)
        let left = picture.minX - reach + insets.leading + script.leading
        let right = picture.maxX + reach - insets.trailing - script.trailing
        // Landscape has no height to spare, so the card starts below the message there.
        let top = picture.minY + insets.top + script.top + (isLandscape && !isMessageSlotEmpty ? WT.hitMin + 8 : 0)
        var bottom = picture.maxY - insets.bottom
        // Portrait Controls is a sheet over the lower half.
        if router.isControlsOpen, !isLandscape { bottom = min(bottom, container.height * 0.5) }
        if store.postTakeBanner != nil, isIdleChrome, !isLandscape, !isRulerOpen, !router.isControlsOpen {
            bottom -= bannerHeight + Self.stackSpacing
        }
        return CGRect(x: left, y: top, width: max(160, right - left), height: max(140, bottom - top))
    }

    private func stateLayer(_ state: CameraState?, space: CGSize) -> some View {
        ZStack {
            if let card = state?.card {
                CameraStateCard(content: card, space: space, isExplained: opensExplainers, onAction: retryCamera)
                    .id(card.name)
                    .transition(.softReplace(reduceMotion: reduceMotion))
            } else if let state {
                CameraWaitingView(state: state, showsLine: !store.isRoomScanStarting)
                    .transition(.opacity)
            } else if let explainedLighterSetup {
                // The picture is live here, so a tap beside the card only closes it.
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { closeLighterSetup() }
                    .accessibilityHidden(true)
                let content = CameraStateCard.Content(
                    explainedLighterSetup,
                    hasTwoCameras: store.captureCameras == .both,
                    frontLeads: store.effectiveIsFront(for: store.setup)
                )
                CameraStateCard(content: content, space: space, onAction: closeLighterSetup)
                    // Nothing dims a live picture behind it.
                    .background(.black.opacity(0.55), in: .rect(cornerRadius: 28))
                    .transition(.softReplace(reduceMotion: reduceMotion))
            }
        }
        .animation(WT.motion(WT.unfold, reduce: reduceMotion), value: state)
        .animation(WT.motion(WT.unfold, reduce: reduceMotion), value: explainedLighterSetup)
    }

    /// Dark enough for white text when there is text, and a light touch for a quick switch.
    private func coverDim(for state: CameraState?) -> Double {
        // The system's own scan views cannot be blurred.
        if isUsingNativeARHost { return 0.7 }
        return state == nil || state == .starting ? 0.24 : 0.5
    }

    private func retryCamera() {
        #if DEBUG || targetEnvironment(simulator)
        endStagedWait()
        #endif
        waiting = .starting
        transitionRetryNonce &+= 1
        store.backend?.retrySession()
    }

    /// Another camera, mode or tool is a new start, and so is coming back to the camera, so its wait begins again.
    struct PictureWait: Equatable {
        /// In the background, behind a sheet or lent out. That time is no wait.
        var isAway: Bool
        var isExpected: Bool
        var hasProblem: Bool
        var retry: Int
        var isFront: Bool
        var cameras: CaptureCameraChoice
        var lens: String
        var mode: CaptureMode
        var scan: ScanSubmode
        var light: HDRISubmode
        var isGuidedScan: Bool
        var isRulerOpen: Bool
        var isPrevizOn: Bool
    }

    private var pictureWait: PictureWait {
        PictureWait(
            isAway: isCameraAway || scenePhase != .active,
            isExpected: isPictureExpected,
            hasProblem: store.sessionProblem != nil,
            retry: transitionRetryNonce,
            isFront: store.isFront,
            cameras: store.captureCameras,
            lens: store.setup.back.lens,
            mode: store.mode,
            scan: store.scanSubmode,
            light: store.hdriSubmode,
            isGuidedScan: isGuidedStep.scan,
            isRulerOpen: isRulerOpen,
            isPrevizOn: store.previzActive
        )
    }

    /// Quick switches show only the blur. A spinner follows, then a line of text, then a way to retry.
    private func watchTransition() async {
        guard isPictureExpected else {
            // A spinner on screen stays until the card takes its place, and comes back when the card goes.
            waiting = store.sessionProblem != nil && waiting != nil ? .starting : nil
            return
        }
        // A new start after a long wait keeps the spinner, but not the line or the card.
        if waiting != nil { waiting = .starting }
        let steps: [(pause: Double, next: CameraState)] = [
            (1.25, .starting),
            (1.25, .slow),
            // The session reports its own timeout first. This is for a stall it never notices.
            (SessionCoordinator.defaultWatchdogTimeoutSeconds + 5 - 2.5, .stalled),
        ]
        for step in steps {
            try? await Task.sleep(for: .seconds(step.pause))
            // Also covers a sleep that ends just before its cancellation arrives.
            guard !Task.isCancelled, isPictureExpected else { return }
            waiting = step.next
        }
    }

    private func followProblem(_ problem: SessionProblem?) async {
        if problem != nil, shownProblem == nil {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
        }
        shownProblem = problem
    }

    /// A state's card, or the one a lighter setup's notice opens.
    private var isCardOpen: Bool { cameraState?.card != nil || explainedLighterSetup != nil }

    /// The second picture comes back once the card has faded, so the two never overlap.
    private func followCard(isOpen: Bool) async {
        if !isOpen {
            guard isCardOnScreen else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
        }
        isCardOnScreen = isOpen
    }

    /// The second picture moves up once the message above it has faded, not underneath it.
    private func followMessage(isShown: Bool) async {
        if !isShown {
            guard isMessageOnScreen else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
        }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { isMessageOnScreen = isShown }
    }

    // MARK: - Lighter Setup

    private static let lighterMessageID = "lighter_setup"

    /// What a running camera films with when it is lighter than chosen. Empty when it runs as chosen, and nil
    /// while it starts or does another job, so coming back to the same setup is not news.
    private var runningLighterLine: String? {
        guard store.isSessionReady, store.vfIsFilmMode, !store.previzActive, !store.survey.active else { return nil }
        return store.lighterSetup?.line ?? ""
    }

    /// What decides whether a setup runs as chosen. Changing it makes an old notice news again.
    private var chosenSetup: [String] {
        let setup = store.setup
        return [setup.back.picture, setup.back.codec.name, setup.face.picture, setup.face.codec.name, "\(store.recordsBothCameras)"]
    }

    private func noteLighterSetup(_ line: String?) {
        // An open card goes with the setup it explains.
        explainedLighterSetup = nil
        guard let line else { return }
        if lighterNotice?.line != line { lighterNotice = nil }
        guard !line.isEmpty, shownLighterLines.insert(line).inserted else { return }
        lighterNotice = store.lighterSetup
        if opensExplainers { explainedLighterSetup = lighterNotice }
    }

    /// Only ever true while a screenshot is staged.
    private var opensExplainers: Bool {
        #if DEBUG || targetEnvironment(simulator)
        router.debugOpensExplainers
        #else
        false
        #endif
    }

    private func closeLighterSetup() {
        explainedLighterSetup = nil
    }

    private func focusOverlay(imageRect: CGRect, visibleSize: CGSize) -> some View {
        FocusReticleOverlay(
            normalizedPoint: store.focusPoint.flatMap {
                Self.mapImagePointToVisible($0, imageRect: imageRect, visibleSize: visibleSize)
            },
            isLocked: store.focusLocked || (store.readingLocks.exposure && store.readingLocks.focus),
            lockLabel: store.readingLocks.badge,
            evBias: store.setup.light.evBias,
            onTap: { point in
                guard let mapped = Self.mapVisiblePointToImage(point, imageRect: imageRect, visibleSize: visibleSize) else { return }
                store.focusLocked = false
                store.backend?.tapToFocus(normalizedPoint: mapped, lock: false)
            },
            onLongPress: { point in
                guard let mapped = Self.mapVisiblePointToImage(point, imageRect: imageRect, visibleSize: visibleSize) else { return }
                store.backend?.tapToFocus(normalizedPoint: mapped, lock: true)
            },
            onEVChange: { store.backend?.setEVBias($0) }
        )
    }

    /// Aiming help drawn on the picture. Words live in the bottom stack.
    @ViewBuilder
    private var captureGuides: some View {
        if store.mode == .scan && store.scanSubmode == .face {
            FaceGuideOverlay(seesFace: store.scanProgress.seesFace)
        } else if store.toolCapture == .chart {
            ChartGuideOverlay(isCleanPlate: false)
        } else if isCleanPlate {
            ChartGuideOverlay(isCleanPlate: true)
        }
    }

    private static func mapVisiblePointToImage(_ visible: CGPoint, imageRect: CGRect, visibleSize: CGSize) -> CGPoint? {
        guard visible.x.isFinite, visible.y.isFinite,
              visibleSize.width > 1, visibleSize.height > 1,
              imageRect.width > 1, imageRect.height > 1 else { return nil }
        let loc = CGPoint(x: visible.x * visibleSize.width, y: visible.y * visibleSize.height)
        let nx = (loc.x - imageRect.minX) / imageRect.width
        let ny = (loc.y - imageRect.minY) / imageRect.height
        return CGPoint(x: min(max(nx, 0), 1), y: min(max(ny, 0), 1))
    }

    private static func mapImagePointToVisible(_ image: CGPoint, imageRect: CGRect, visibleSize: CGSize) -> CGPoint? {
        guard image.x.isFinite, image.y.isFinite,
              visibleSize.width > 1, visibleSize.height > 1,
              imageRect.width > 1, imageRect.height > 1 else { return nil }
        let vx = (imageRect.minX + image.x * imageRect.width) / visibleSize.width
        let vy = (imageRect.minY + image.y * imageRect.height) / visibleSize.height
        return CGPoint(x: min(max(vx, 0), 1), y: min(max(vy, 0), 1))
    }

    private var isARScanContext: Bool {
        store.mode == .scan ||
        isGuidedStep.scan ||
        isRulerOpen ||
        store.phase == .scanning ||
        (store.mode == .take && store.setup.what == .scan)
    }

    private var shouldHostNativeARPreview: Bool {
        guard !store.isSimulated, store.arPreviewView != nil, isARScanContext else { return false }
        let isFaceScan = store.mode == .scan && store.scanSubmode == .face
        if !isRulerOpen && !isFaceScan && store.setup.scan.showConfidence {
            // Confidence overlay is rendered by MetalViewfinderView; skip ARView host when enabled.
            return false
        }
        return true
    }

    private var isUsingNativeARHost: Bool {
        if !isRulerOpen && store.mode == .scan && store.scanSubmode == .object && store.objectCaptureSession != nil { return true }
        if !isRulerOpen && store.mode == .scan && store.scanSubmode == .room && store.roomCaptureView != nil { return true }
        if shouldHostNativeARPreview { return true }
        return false
    }

    private var expectsMetalLiveFrame: Bool {
        if isRulerOpen { return true }
        if isAudioStage || isUsingNativeARHost { return false }
        if store.mode == .scan {
            switch store.scanSubmode {
            case .object, .room: return false
            case .lidar, .face: return true
            }
        }
        return true
    }

    /// The camera is meant to run and there is no live picture from it yet.
    private var isPreviewTransitioning: Bool {
        // These previews are on screen, black, before their first frame.
        if store.isTrackedPreviewStarting || (store.isObjectScanStarting && !hasObjectPicture) { return true }
        #if DEBUG || targetEnvironment(simulator)
        if let seconds = store.debugLaunchHold, seconds.isFinite { return true }
        #endif
        // A scan view that failed stays dimmed until its card comes. Other pictures do because the session is not ready.
        if isUsingNativeARHost, store.sessionProblem != nil { return true }
        guard !store.isSimulated, !isAudioStage, !isUsingNativeARHost else { return false }
        if !store.isSessionReady { return true }
        return expectsMetalLiveFrame && !hasPrimaryLiveFrame
    }

    /// An object scan shows its picture before record is pressed, and pressing it counts as starting too.
    private var hasObjectPicture: Bool {
        store.objectCaptureSession != nil && store.objectCapture.stage != .idle
    }

    /// False while the camera is stopped on purpose, so that time never counts as a stall.
    private var isPictureExpected: Bool {
        isPreviewTransitioning && !isCameraAway && scenePhase == .active && store.sessionProblem == nil
    }

    /// Goes the moment the store's problem does.
    private var problem: SessionProblem? { store.sessionProblem == nil ? nil : shownProblem }

    private var isPictureCovered: Bool { isPreviewTransitioning || problem != nil }

    /// What the picture area says in place of a live picture. nil while the picture is fine, or only blurred.
    private var cameraState: CameraState? {
        guard !isLentOut else { return nil }
        if let problem { return .problem(problem) }
        #if DEBUG || targetEnvironment(simulator)
        if let staged = router.debugCameraState { return staged }
        #endif
        guard isPreviewTransitioning, !isPreviewPaused, scenePhase == .active else { return nil }
        return waiting
    }

    #if DEBUG || targetEnvironment(simulator)
    private func endStagedWait() {
        guard router.debugCameraState != nil else { return }
        router.debugCameraState = nil
        store.isTrackedPreviewStarting = false
    }
    #endif

    /// The switch does nothing until the camera runs. Once on, it can be turned off over a problem too.
    private var canTogglePreviz: Bool {
        if store.previzStarting || store.previzActive { return true }
        return store.isSessionReady && problem == nil && !isPreviewTransitioning
    }

    @ViewBuilder
    private func activePreviewSurface(config: ViewfinderRenderConfig, enableScope: Bool) -> some View {
        if !isRulerOpen && store.mode == .scan && store.scanSubmode == .object, let session = store.objectCaptureSession {
            ObjectCaptureView(session: session)
                .id(session.id)
                .transition(.identity)
        } else if !isRulerOpen && store.mode == .scan && store.scanSubmode == .room, let rcv = store.roomCaptureView {
            HostedUIView(view: rcv)
                .transition(.identity)
        } else if shouldHostNativeARPreview, let arv = store.arPreviewView {
            HostedUIView(view: arv)
                .transition(.identity)
        } else {
            MetalViewfinderView(
                frameHub: store.frameHub,
                config: config,
                scopeBox: enableScope ? router.scopeBox : nil,
                onFittedAspectChange: { newAspect in
                    liveFrameAspect = newAspect
                    isLiveAspectFromTool = store.toolCapture != nil
                },
                onLiveFramePresenceChange: { present in
                    hasPrimaryLiveFrame = present
                }
            )
            // While cameras switch, the last frame stays on screen, blurred.
            .blur(radius: isPictureCovered ? 24 : 0, opaque: true)
            .accessibilityHidden(true)
        }
    }

    // MARK: - Second Camera

    private func pipOverlay(
        in bounds: CGSize,
        size pip: CGSize,
        insets: EdgeInsets,
        onPicture: @escaping (Bool) -> Void
    ) -> some View {
        let left = insets.leading + pip.width / 2
        let right = max(left, bounds.width - insets.trailing - pip.width / 2)
        let top = insets.top + pip.height / 2
        let bottom = max(top, bounds.height - insets.bottom - pip.height / 2)
        let anchor: CGPoint = switch pipCorner {
        case .topLeading: CGPoint(x: left, y: top)
        case .topTrailing: CGPoint(x: right, y: top)
        case .bottomLeading: CGPoint(x: left, y: bottom)
        case .bottomTrailing: CGPoint(x: right, y: bottom)
        }

        let isSwapped = isPhonePiPFeedSwapped
        var config = ViewfinderRenderConfig.from(
            store: store,
            isSecondary: !isSwapped,
            contentMode: .fill,
            reduceMotion: reduceMotion,
            isPaused: isDrawingPaused
        )
        config.isPiP = true
        // It fades out with its last frame in it, not black.
        config.holdLastFrame = !store.isSimulated && !isDrawingPaused
        if isSwapped {
            config.falseColor = false
            config.zebras = false
            config.peaking = false
            config.scope = .off
            config.showConfidence = false
        }
        let minX = min(bounds.width / 2, pip.width / 2 + 4)
        let minY = min(bounds.height / 2, pip.height / 2 + 4)
        let x = min(max(anchor.x + pipDragOffset.width, minX), max(minX, bounds.width - pip.width / 2 - 4))
        let y = min(max(anchor.y + pipDragOffset.height, minY), max(minY, bounds.height - pip.height / 2 - 4))
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)

        let showsFront: Bool = if store.setup.beside {
            !store.setup.screen.me
        } else {
            isSwapped == store.isFront
        }

        return MetalViewfinderView(frameHub: store.frameHub, config: config, onLiveFramePresenceChange: onPicture)
            .allowsHitTesting(false)
            .frame(width: pip.width, height: pip.height)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(Color.white.opacity(0.22), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .contentShape(shape)
            .onTapGesture { swapCameras() }
            .position(x: x, y: y)
            .gesture(
                DragGesture(minimumDistance: 6)
                    .updating($pipDragOffset) { value, state, _ in
                        state = value.translation
                    }
                    .onEnded { value in
                        let isRight = anchor.x + value.predictedEndTranslation.width >= bounds.width / 2
                        let isBottom = anchor.y + value.predictedEndTranslation.height >= bounds.height / 2
                        withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) {
                            pipCorner = isBottom
                                ? (isRight ? .bottomTrailing : .bottomLeading)
                                : (isRight ? .topTrailing : .topLeading)
                        }
                        WT.hapticSelect()
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(showsFront ? "Front camera" : "Back camera")
            .accessibilityHint("Swaps the two pictures. Drag to move it to another corner")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { swapCameras() }
            .accessibilityIdentifier("vf.pip")
    }

    private func swapCameras() {
        WT.hapticLight()
        if store.setup.beside {
            store.updateSetup { $0.screen.me.toggle() }
        } else {
            isPhonePiPSwapped.toggle()
        }
    }

    // MARK: - Actions

    private func cycleScope() {
        let order: [Setup.Screen.Scope] = [.histogram, .waveform, .parade]
        let current = store.setup.screen.scope
        let next = order.firstIndex(of: current).map { order[($0 + 1) % order.count] } ?? .histogram
        store.updateSetup { $0.screen.scope = next }
    }

    private func toggleRide() {
        if store.isRideActive {
            if store.setup.elevator.preset == "elevator" && !store.rideDoorsOpen {
                store.rideDoorsOpen = true
            } else {
                store.backend?.setPracticalLightActive(false, preset: store.setup.elevator.preset)
            }
        } else {
            ridePresentedViaCover = false
            store.rideDoorsOpen = false
            store.backend?.setPracticalLightActive(true, preset: store.setup.elevator.preset)
        }
    }

    private func handleMessageAction(_ id: String) {
        switch id.lowercased() {
        case Self.lighterMessageID:
            explainedLighterSetup = lighterNotice
            lighterNotice = nil
        case "settings", "open_settings": WT.openAppSettings()
        case "audio", "mic": router.openSheet(.audio)
        case "flicker": router.openSheet(.flicker)
        case "script", "prompter": router.openScripts(scriptID: store.activeScriptID)
        case "calibration": router.openSheet(.calibration)
        case "storage": router.openSettings()
        case "mic_modes": store.backend?.showSystemMicModePicker()
        default: router.openControls()
        }
    }
}

/// The second camera's box. It fades in each time it comes, and not before its first frame, so it never shows
/// black. The state goes with the box, so the next one waits for its own frame.
private struct SecondPicture<Content: View>: View {
    /// The simulator draws its picture without any frames.
    let isSimulated: Bool
    /// Out of the way of a card or a line of text, but still running, so it comes back with its picture.
    let isCovered: Bool
    @ViewBuilder let content: (_ onPicture: @escaping (Bool) -> Void) -> Content

    @State private var hasPicture = false
    @State private var hasAppeared = false

    var body: some View {
        content { hasPicture = $0 }
            .appears(when: hasAppeared && !isCovered && (isSimulated || hasPicture))
            .onAppear { hasAppeared = true }
    }
}
