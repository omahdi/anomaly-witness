import SwiftUI

/// How far Welcome has got with leaving. RootView keeps it in place until this is `none` again.
enum WelcomeExit {
    case none
    /// Asking for access, then closing the shutter.
    case asking
    /// The shutter is shut, or opening on what is underneath.
    case opening
}

/// First launch, in three beats: what Witness is, what this iPhone records, then camera and microphone.
/// One Metal scene runs behind all three. Text and the Continue button sit on the black it leaves free.
struct WelcomeView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var initialStep: OnboardingStep = .welcome
    @Binding var exit: WelcomeExit
    /// Called once, when the camera can start. The shutter opens after it.
    let onFinish: () -> Void

    @State private var step: OnboardingStep
    @State private var lit: Set<RecordedLayer.ID> = []
    @State private var textFrames: [OnboardingStep: CGRect] = [:]
    @State private var isRequesting = false
    @State private var isLeaving = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    @AccessibilityFocusState private var focusedTitle: OnboardingStep?

    private static let space = "onboarding"

    init(
        store: WitnessStore,
        router: WitnessRouter? = nil,
        initialStep: OnboardingStep = .welcome,
        exit: Binding<WelcomeExit>,
        onFinish: @escaping () -> Void
    ) {
        self.store = store
        self.router = router
        self.initialStep = initialStep
        _exit = exit
        self.onFinish = onFinish
        _step = State(initialValue: initialStep)
    }

    var body: some View {
        GeometryReader { geo in
            let isWide = geo.size.width > geo.size.height
            ZStack {
                OnboardingSceneView(
                    state: sceneState(in: geo, isWide: isWide),
                    isCameraLive: { isCameraLive },
                    onShutterClosed: shutterClosed,
                    onShutterOpened: shutterOpened
                )
                .ignoresSafeArea()

                panel(maxHeight: isWide ? geo.size.height : geo.size.height * 0.72)
                    .frame(maxWidth: isWide ? 400 : 480)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isWide ? .trailing : .bottom)
                    .opacity(isLeaving ? 0 : 1)
                    .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isLeaving)
            }
            .overlay(alignment: .topLeading) { backButton }
        }
        .coordinateSpace(.named(Self.space))
        #if DEBUG || targetEnvironment(simulator)
        .modifier(PreviewSize(flags: debugFlags))
        #endif
        .preferredColorScheme(.dark)
        .tint(WT.ink)
        // The viewfinder underneath takes over as soon as it is there.
        .allowsHitTesting(exit != .opening)
        .accessibilityHidden(exit == .opening)
        .onAppear { store.backend?.refreshPermissions() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.backend?.refreshPermissions() }
        }
        .onChange(of: initialStep) { _, next in go(to: next) }
        .task(id: Reveal(step: step, knowsHardware: store.didDiscoverGear)) { await lightLayers() }
        #if DEBUG || targetEnvironment(simulator)
        .task { await runTour() }
        #endif
    }

    // MARK: - Scene

    private func sceneState(in geo: GeometryProxy, isWide: Bool) -> OnboardingSceneState {
        var state = OnboardingSceneState()
        state.step = step
        state.hasLiDAR = gear?.laser
        state.layers = layers.filter { lit.contains($0.id) }.reduce(into: []) { $0.formUnion($1.scene) }
        state.isReleasingShutter = isLeaving && !reduceMotion
        #if DEBUG || targetEnvironment(simulator)
        if debugFlags.contains("look") { state.debugLook = SIMD2(0.42, 0.16) }
        #endif
        guard let text = textFrames[step] else { return state }

        // The scene runs under the safe areas and the text does not, so measure from the scene's corner.
        let insets = geo.safeAreaInsets
        let left = text.minX + insets.leading, above = text.minY + insets.top
        if isWide {
            state.textIsBeside = true
            state.textEdge = left - 12
            state.stage = CGRect(x: 0, y: 0, width: max(left - 24, 1), height: geo.size.height + insets.top + insets.bottom)
        } else {
            let top = step == .welcome ? 0 : insets.top
            state.textEdge = above - 4
            state.stage = CGRect(x: 0, y: top, width: geo.size.width + insets.leading + insets.trailing, height: max(above - 20 - top, 1))
        }
        return state
    }

    // MARK: - Text

    private func panel(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                switch step {
                case .welcome: fitted(.welcome) { welcomeText }
                case .records: fitted(.records) { recordsText }
                case .permissions: fitted(.permissions) { permissionsText }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)

            continueButton
                .padding(.top, 28)
        }
        .frame(maxHeight: maxHeight)
        .padding(.horizontal, 24)
        .padding(.bottom, 12)
    }

    /// Scrolls only when large text needs it. Leaves at once; what replaces it enters in its own time.
    private func fitted<Content: View>(_ step: OnboardingStep, @ViewBuilder content: () -> Content) -> some View {
        let content = content()
        return ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
                .scrollIndicatorsFlash(onAppear: true)
                .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { textFrames[step] = $0 }
        .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(.easeOut(duration: 0.14))))
    }

    private var welcomeText: some View {
        VStack(alignment: .leading, spacing: 6) {
            WelcomeName()
                .accessibilityFocused($focusedTitle, equals: .welcome)
                .entrance(0)
            Text("A camera that also records the space.")
                .font(.body)
                .foregroundStyle(WT.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .entrance(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }

    private var recordsText: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("Your iPhone records", .records)
                .padding(.bottom, 14)
                .entrance(0)
            ForEach(layers) { layer in
                RecordedLayerRow(layer: layer, isLit: lit.contains(layer.id))
                    .transition(.opacity)
            }
        }
        .animation(WT.motion(WT.slow, reduce: reduceMotion), value: layers)
    }

    private var permissionsText: some View {
        VStack(alignment: .leading, spacing: 0) {
            title("Camera and microphone", .permissions)
                .padding(.bottom, 14)
                .entrance(0)
            PermissionRow(
                symbol: "camera.aperture",
                title: "Camera",
                reason: gear?.laser == true ? "Films your shot and scans the space." : "Films your shot.",
                need: "Required",
                state: permissionState(\.camera),
                settingsID: "onboarding.settings_camera"
            )
            .entrance(1)
            PermissionRow(
                symbol: "waveform",
                title: "Microphone",
                reason: "Records sound in sync with the picture.",
                need: "Recommended",
                state: permissionState(\.microphone),
                settingsID: "onboarding.settings_microphone"
            )
            .entrance(2)
        }
    }

    private func permissionState(_ which: KeyPath<PermissionsSnapshot, PermissionState>) -> PermissionState {
        #if DEBUG || targetEnvironment(simulator)
        if debugFlags.contains("denied"), which == \.microphone { return .denied }
        #endif
        return store.permissions[keyPath: which]
    }

    private func title(_ text: String, _ step: OnboardingStep) -> some View {
        Text(text)
            .font(.title.bold())
            .foregroundStyle(WT.ink)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($focusedTitle, equals: step)
    }

    // MARK: - Buttons

    private var continueButton: some View {
        Button(action: advance) {
            Text("Continue")
                .frame(maxWidth: .infinity)
                .opacity(isRequesting ? 0 : 1)
                .overlay {
                    if isRequesting { ProgressView().tint(.black) }
                }
        }
        .witnessProminent()
        .allowsHitTesting(!isRequesting && !isLeaving)
        .accessibilityIdentifier("onboarding.continue")
        .entrance(2)
    }

    @ViewBuilder private var backButton: some View {
        if step.rawValue > initialStep.rawValue, !isRequesting, !isLeaving {
            Button {
                WT.hapticLight()
                go(to: OnboardingStep(rawValue: step.rawValue - 1) ?? .welcome)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(WT.ink)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(Circle())
                    .glassEffect(WT.interactiveGlass, in: .circle)
            }
            .buttonStyle(WitnessPressStyle())
            .padding(.leading, 16)
            .accessibilityLabel("Back")
            .accessibilityIdentifier("onboarding.back")
            .transition(.opacity)
        }
    }

    // MARK: - Actions

    private func advance() {
        WT.hapticLight()
        switch step {
        case .welcome: go(to: .records)
        case .records: go(to: .permissions)
        case .permissions: requestAndLeave()
        }
    }

    private func go(to next: OnboardingStep) {
        guard step != next, !isLeaving else { return }
        withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) { step = next }
        lit = []
        if voiceOver { focusedTitle = next }
    }

    /// Asks only for what has not been answered. A refused microphone still opens the camera, and
    /// RootView shows CameraRefusedView when the camera itself is refused.
    private func requestAndLeave() {
        guard exit == .none else { return }
        exit = .asking
        let permissions = store.permissions
        guard permissions.camera == .undetermined || permissions.microphone == .undetermined else {
            leave()
            return
        }
        isRequesting = true
        Task { @MainActor in
            await store.backend?.requestCorePermissions()
            store.backend?.refreshPermissions()
            isRequesting = false
            leave()
        }
    }

    /// Closes the shutter on the scene. It opens again on the viewfinder.
    private func leave() {
        guard store.permissions.camera == .granted else {
            withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) { exit = .none }
            onFinish()
            return
        }
        guard !reduceMotion else {
            // No shutter: fades as soon as the viewfinder is in place.
            exit = .opening
            onFinish()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(50))
                shutterOpened()
            }
            return
        }
        isLeaving = true
        Task { @MainActor in
            // The shutter reports when it is shut and when it is open. Never leave anyone waiting if it cannot.
            try? await Task.sleep(for: .seconds(1.2))
            shutterClosed()
        }
    }

    private func shutterClosed() {
        guard isLeaving, exit == .asking else { return }
        WT.hapticRigid()
        exit = .opening
        onFinish()
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            shutterOpened()
        }
    }

    private func shutterOpened() {
        guard exit == .opening else { return }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { exit = .none }
    }

    /// The viewfinder has a picture to open on, or never will.
    private var isCameraLive: Bool {
        if store.sessionError != nil { return true }
        return store.isSessionReady && (store.isSimulated || store.frameHub.latestPrimary() != nil)
    }

    // MARK: - Recorded layers

    /// `nil` until this iPhone's hardware is known.
    private var gear: Gear? {
        #if DEBUG || targetEnvironment(simulator)
        if debugFlags.contains("unknown") { return nil }
        #endif
        return store.didDiscoverGear ? store.gear : nil
    }

    private var layers: [RecordedLayer] {
        RecordedLayer.all(for: gear)
    }

    private struct Reveal: Equatable {
        let step: OnboardingStep
        let knowsHardware: Bool
    }

    /// Lights one layer after another, in the list and in the scene. A layer that turns up late,
    /// because the hardware was still being read, joins in the same way.
    private func lightLayers() async {
        guard step == .records else { return }
        if reduceMotion || voiceOver {
            withAnimation(WT.reducedFade) { lit = Set(layers.map(\.id)) }
            return
        }
        if lit.isEmpty { try? await Task.sleep(for: .milliseconds(620)) }
        while !Task.isCancelled, let next = layers.first(where: { !lit.contains($0.id) }) {
            withAnimation(WT.slow) { _ = lit.insert(next.id) }
            try? await Task.sleep(for: .milliseconds(520))
        }
    }

    // MARK: - Simulator hooks

    #if DEBUG || targetEnvironment(simulator)
    /// `-tab <step>-<flag>-<flag>`: unknown, alone, denied, look, compact, large, tour.
    private var debugFlags: [String] {
        (store.launch.tab ?? "").split(separator: "-").dropFirst().map(String.init)
    }

    /// Taps through on its own, because the screenshot tool cannot tap.
    private func runTour() async {
        if debugFlags.contains("alone") {
            // As on a phone that has started before and lost its camera permission.
            try? await Task.sleep(for: .seconds(1))
            store.permissions.camera = .undetermined
            store.permissions.microphone = .undetermined
            router?.showOnboarding = false
        }
        guard debugFlags.contains("tour") else { return }
        if step == .welcome {
            try? await Task.sleep(for: .seconds(7))
            advance()
        }
        if step == .records {
            try? await Task.sleep(for: .seconds(5))
            advance()
        }
        try? await Task.sleep(for: .seconds(3))
        advance()
    }
    #endif
}

#if DEBUG || targetEnvironment(simulator)
/// The smallest phone and very large text, for screenshots.
private struct PreviewSize: ViewModifier {
    let flags: [String]

    func body(content: Content) -> some View {
        if flags.contains("compact") {
            content
                .frame(width: 375, height: 667)
                .clipped()
                .overlay { Rectangle().strokeBorder(WT.hairline) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if flags.contains("large") {
            content.dynamicTypeSize(.accessibility3)
        } else {
            content
        }
    }
}
#endif

// MARK: - Name

/// The app's name at poster size, still following Dynamic Type.
private struct WelcomeName: View {
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 56

    var body: some View {
        Text("Witness")
            .font(.system(size: min(size, 84), weight: .bold))
            .tracking(-1.6)
            .foregroundStyle(WT.ink)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .padding(.leading, -3)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Entrance

/// Rises a little and fades in, a beat after the item before it.
private struct Entrance: ViewModifier {
    let order: Int
    @State private var isShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(isShown ? 1 : 0)
            .offset(y: isShown || reduceMotion ? 0 : 14)
            .onAppear {
                let delay = 0.12 + Double(order) * 0.07
                withAnimation(reduceMotion ? WT.reducedFade : .spring(duration: 0.55, bounce: 0).delay(delay)) {
                    isShown = true
                }
            }
    }
}

private extension View {
    func entrance(_ order: Int) -> some View { modifier(Entrance(order: order)) }
}

// MARK: - Permission row

private struct PermissionRow: View {
    let symbol: String
    let title: String
    let reason: String
    let need: String
    let state: PermissionState
    let settingsID: String

    @ScaledMetric(relativeTo: .body) private var symbolWidth: CGFloat = 28

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(WT.hairlineSoft)
                .frame(height: WT.hairlineWidth)
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Image(systemName: symbol)
                    .font(.body)
                    .foregroundStyle(WT.ink)
                    .frame(width: symbolWidth, alignment: .leading)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            name
                            Spacer(minLength: 0)
                            status
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            name
                            status
                        }
                    }
                    Text(reason)
                        .font(.subheadline)
                        .foregroundStyle(WT.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: state == .denied ? .contain : .combine)
    }

    private var name: some View {
        Text(title)
            .font(.body.weight(.semibold))
            .foregroundStyle(WT.ink)
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .granted:
            Label("Allowed", systemImage: "checkmark")
                .font(.subheadline)
                .foregroundStyle(WT.ok)
        case .undetermined:
            Text(need)
                .font(.subheadline)
                .foregroundStyle(WT.inkSecondary)
        case .denied:
            Button {
                WT.openAppSettings()
            } label: {
                Text("Open Settings")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(WT.ink)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -12)
            .accessibilityLabel("\(title) is off. Open Settings")
            .accessibilityIdentifier(settingsID)
        }
    }
}