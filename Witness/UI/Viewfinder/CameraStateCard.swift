import SwiftUI

// MARK: - State

/// What the picture area says while there is no live picture.
enum CameraState: Equatable {
    /// A spinner, once a switch takes longer than a blink.
    case starting
    /// The spinner with a line of text.
    case slow
    /// Nothing came. Offers another try.
    case stalled
    case problem(SessionProblem)

    var name: String {
        switch self {
        case .starting: "starting"
        case .slow: "slow"
        case .stalled: "stalled"
        case .problem(let problem): problem.kind.rawValue
        }
    }

    /// The words on the card. nil while only the spinner shows.
    var card: CameraStateCard.Content? {
        switch self {
        case .starting, .slow: nil
        case .stalled:
            CameraStateCard.Content(
                name: name,
                symbol: "hourglass",
                title: "The camera is taking longer than usual",
                action: .retry
            )
        case .problem(let problem): CameraStateCard.Content(problem)
        }
    }
}

extension CameraStateCard.Content {
    init(_ problem: SessionProblem) {
        let name = problem.kind.rawValue
        switch problem.kind {
        case .microphoneInUse:
            self.init(
                name: name,
                symbol: "mic.slash",
                title: "Another app is using the microphone",
                text: "The camera comes back when it’s done."
            )
        case .cameraInUse:
            self.init(
                name: name,
                symbol: "camera.badge.clock",
                title: "Another app is using the camera",
                text: "It comes back when that app lets\u{00A0}go.",
                action: .retry,
                isActionQuiet: true,
                explainer: .cameraInUse,
                explanation: "One app at a time gets the camera."
            )
        case .multipleApps:
            self.init(
                name: name,
                symbol: "rectangle.split.2x1",
                title: "The camera is off while another app shares the screen"
            )
        case .tooHot:
            self.init(
                name: name,
                symbol: "thermometer.high",
                title: "iPhone needs to cool down",
                text: "The camera comes back by itself.",
                explainer: .heat,
                explanation: "A hot iPhone turns things off to cool down."
            )
        case .pausedBySystem:
            self.init(
                name: name,
                symbol: "pause.circle",
                title: "The camera is paused",
                text: "It usually comes back in a moment.",
                action: .retry,
                isActionQuiet: true
            )
        case .startFailed, .timedOut:
            self.init(
                name: name,
                symbol: "exclamationmark.triangle",
                title: "The camera didn’t start",
                // No detail: it is written by the engines, with their own names in it.
                text: "If it keeps happening, restart your iPhone.",
                action: .retry
            )
        case .stopped:
            self.init(
                name: name,
                symbol: "exclamationmark.triangle",
                title: "The camera stopped",
                detail: Self.systemText(problem.detail == problem.text ? nil : problem.detail),
                action: .retry
            )
        case .other:
            self.init(name: name, symbol: "exclamationmark.triangle", title: problem.text, action: .retry)
        }
    }

    /// The system's own words for why it stopped. Engines put theirs before or instead of them, and those stay in the log.
    private static func systemText(_ detail: String?) -> String? {
        guard let words = detail?.components(separatedBy: " stopped: ").last,
              !["(", "session"].contains(where: words.localizedCaseInsensitiveContains) else { return nil }
        return words
    }

    /// Opened by "Why?" on the lighter setup notice, so the drawing is there from the start.
    init(_ setup: LighterSetup, hasTwoCameras: Bool = true, frontLeads: Bool = false) {
        self.init(
            name: "lighterSetup",
            title: setup.line,
            text: setup.reason,
            action: .done,
            explainer: setup.becauseOfHeat ? .heat : .lighterSetup,
            lighterDrawing: .init(setup: setup, hasTwoCameras: hasTwoCameras || setup.secondCameraOff, frontLeads: frontLeads),
            isAlwaysExplained: true
        )
    }
}

extension LighterSetup {
    /// "Filming with one camera", "Filming in HD 30", or both in one line.
    var line: String {
        switch (secondCameraOff, format) {
        case (true, let format?): "Filming with one camera in\u{00A0}\(format.replacing(" ", with: "\u{00A0}"))"
        case (true, nil): "Filming with one camera"
        case (false, let format?): "Filming in \(format)"
        case (false, nil): ""
        }
    }

    var reason: String {
        if becauseOfHeat { return Explainer.heat.caption }
        return switch (secondCameraOff, format != nil) {
        case (true, true): "This iPhone couldn’t run both cameras at this quality, so it films with one in a lighter\u{00A0}format."
        case (true, false): "This iPhone couldn’t run both cameras at this quality, so it films with\u{00A0}one."
        case (false, _): "This iPhone couldn’t run the chosen format just now, so it films in a lighter\u{00A0}one."
        }
    }
}

// MARK: - Card

/// Says why there is no picture, with one thing to do about it and a drawing of why it happens.
struct CameraStateCard: View {
    enum Action {
        case retry, done

        var title: String {
            switch self {
            case .retry: "Try Again"
            case .done: "Done"
            }
        }

        var id: String {
            switch self {
            case .retry: "vf.session_retry"
            case .done: "vf.camera_state.done"
            }
        }
    }

    /// What was turned down and on which camera, so the drawing shows this phone's case.
    struct LighterDrawing: Equatable {
        var setup: LighterSetup
        var hasTwoCameras: Bool
        var frontLeads: Bool

        var scene: ExplainerScene { .lighterSetup(setup, hasTwoCameras: hasTwoCameras, frontLeads: frontLeads) }
    }

    struct Content: Equatable {
        var name: String
        var symbol: String? = nil
        var title: String
        var text: String? = nil
        /// Technical text, kept small.
        var detail: String? = nil
        var action: Action? = nil
        /// For what ends by itself, where trying again is only an extra.
        var isActionQuiet = false
        var explainer: Explainer? = nil
        /// What opening it adds to `text`, above the drawing.
        var explanation: String? = nil
        var lighterDrawing: LighterDrawing? = nil
        var isAlwaysExplained = false
    }

    let content: Content
    /// The room between the bars. In landscape it is short, so the card lies on its side.
    let space: CGSize
    let onAction: () -> Void

    @State private var isExplained: Bool
    /// The button was pressed, so a second tap while the card fades does nothing.
    @State private var isActionTaken = false
    @AccessibilityFocusState private var isToggleFocused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let sideGap: CGFloat = 18
    private static let padding: CGFloat = 20
    private static let explanationID = "explanation"

    init(content: Content, space: CGSize, isExplained: Bool = false, onAction: @escaping () -> Void) {
        self.content = content
        self.space = space
        self.onAction = onAction
        _isExplained = State(initialValue: isExplained || content.isAlwaysExplained)
    }

    private var isShort: Bool { space.height < 340 }

    private var openExplainer: Explainer? { isExplained ? content.explainer : nil }

    /// The drawing goes beside the words, where there is no height to put it under them.
    private var hasSidePlace: Bool { isShort && space.width >= 540 && content.explainer != nil }
    private var isSideBySide: Bool { hasSidePlace && openExplainer != nil }

    /// Lying down there is width to spare, and large text needs it to keep the button in view.
    /// The same open and closed, so opening never rewraps the title.
    private var wordsWidth: CGFloat { typeSize > .xLarge && !hasSidePlace ? 440 : 330 }

    private var maxWidth: CGFloat {
        guard isShort else { return 320 }
        return isSideBySide ? 650 : wordsWidth + Self.padding * 2
    }

    /// Beside the drawing, larger text would wrap the title and push the button out of a very low space.
    private var largestText: DynamicTypeSize {
        guard isShort else { return .accessibility1 }
        return hasSidePlace && space.height < 220 ? .xLarge : .xxxLarge
    }

    var body: some View {
        ScrollViewReader { reader in
            cards
                .onChange(of: isExplained) { _, isOpen in
                    if isOpen { scrollToExplanation(reader) }
                }
        }
        .dynamicTypeSize(...largestText)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("vf.camera_state")
        .accessibilityValue(content.name)
        .task(id: content) {
            isActionTaken = false
            AccessibilityNotification.Announcement([content.title, content.text].compactMap { $0 }.joined(separator: ". ")).post()
        }
        .task(id: isActionTaken) {
            // A card that is still here by then needs its button again.
            guard isActionTaken else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { isActionTaken = false }
        }
    }

    /// Only moves when the open card is taller than its space.
    private func scrollToExplanation(_ reader: ScrollViewProxy) {
        Task {
            // The explanation has to be in the card first.
            try? await Task.sleep(for: .milliseconds(50))
            withAnimation(reduceMotion ? nil : WT.unfold) { reader.scrollTo(Self.explanationID, anchor: .bottom) }
        }
    }

    private var cards: some View {
        ZStack {
            card
                // Without movement one card fades out and then the other in. Otherwise it is one card that grows.
                .id(reduceMotion && isExplained)
                .transition(.afterRoom(0.1))
        }
        // And both stay where they are, because what holds them keeps its size.
        .frame(maxWidth: reduceMotion && hasToggle ? .infinity : nil, maxHeight: reduceMotion && hasToggle ? .infinity : nil)
    }

    private var card: some View {
        HuggingHeight {
            ScrollView { layout }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
        }
        .frame(maxWidth: maxWidth)
        .clipShape(.rect(cornerRadius: 28))
        .glassEffect(WT.chromeGlass, in: .rect(cornerRadius: 28))
    }

    private var layout: some View {
        Group {
            if isShort { lying } else { standing }
        }
        .padding([.horizontal, .top], Self.padding)
        .padding(.bottom, hasToggle ? 6 : Self.padding)
    }

    private var standing: some View {
        VStack(spacing: 0) {
            if let symbol = content.symbol {
                Image(systemName: symbol)
                    .font(.system(size: 28, weight: .regular))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(.bottom, 12)
                    .accessibilityHidden(true)
            }
            words(.center)
            if content.isAlwaysExplained, let explainer = openExplainer {
                drawing(explainer)
                    .padding(.top, 14)
            }
            if let action = content.action {
                button(action)
                    .padding(.top, 18)
                    .padding(.bottom, hasToggle ? 2 : 0)
            }
            if hasToggle { toggle() }
            if hasToggle, let explainer = openExplainer { explanation(explainer, .center) }
        }
        .frame(maxWidth: .infinity)
    }

    private var lying: some View {
        HStack(alignment: .top, spacing: Self.sideGap) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let symbol = content.symbol {
                        Image(systemName: symbol)
                            .font(.headline)
                            .foregroundStyle(.white.opacity(0.75))
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 0) {
                        words(.leading)
                        // Without a button beside it, it lines up with the words.
                        if content.action == nil, hasToggle { toggle(.leading) }
                    }
                }
                if content.isAlwaysExplained, !isSideBySide, let explainer = openExplainer {
                    drawing(explainer)
                        .padding(.top, 12)
                }
                if let action = content.action {
                    HStack(spacing: 16) {
                        button(action)
                        if hasToggle { toggle() }
                    }
                    .padding(.top, 14)
                    .padding(.bottom, hasToggle ? 14 : 0)
                }
                if hasToggle, !isSideBySide, let explainer = openExplainer { explanation(explainer, .leading) }
            }
            .frame(minWidth: hasSidePlace ? min(wordsWidth, space.width - Self.padding * 2) : nil, maxWidth: wordsWidth, alignment: .leading)

            if let explainer = openExplainer, isSideBySide { sideDrawing(explainer) }
        }
    }

    private func words(_ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 5) {
            Text(content.title)
                .font(.headline)
                .foregroundStyle(.white)
            if let text = content.text {
                Text(text)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            }
            if let detail = content.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(2)
                    .padding(.top, 2)
            }
        }
        .multilineTextAlignment(alignment == .center ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("vf.camera_state.title")
    }

    /// What "Why?" unfolds. It comes last, so nothing above it has to move.
    private func explanation(_ explainer: Explainer, _ alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 10) {
            explanationText
                .multilineTextAlignment(alignment == .center ? .center : .leading)
            drawing(explainer)
        }
        .padding(.top, 2)
        .padding(.bottom, Self.padding - 6)
        .id(Self.explanationID)
        .transition(.afterRoom(0.2))
    }

    @ViewBuilder
    private var explanationText: some View {
        if let explanation = content.explanation {
            Text(explanation)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The words are already on the card, in a color that reads over the picture.
    private func drawing(_ explainer: Explainer) -> some View {
        ExplainerCard(explainer, scene: explainer == .lighterSetup ? content.lighterDrawing?.scene : nil, showsCaption: false)
            .accessibilityHidden(true)
    }

    /// Labels in a drawing keep their size at any width, so below 264 pt the whole drawing scales instead.
    private func sideDrawing(_ explainer: Explainer) -> some View {
        let width = max(1, min(space.width, maxWidth) - Self.padding * 2 - Self.sideGap - wordsWidth)
        let drawn = max(width, 264)
        return VStack(alignment: .leading, spacing: 8) {
            drawing(explainer)
                .frame(width: drawn, height: drawn / 3)
                .scaleEffect(width / drawn, anchor: .topLeading)
                .frame(width: width, height: width / 3, alignment: .topLeading)
            explanationText
        }
        .frame(width: width, alignment: .leading)
        .padding(.bottom, hasToggle ? Self.padding - 6 : 0)
        .id(Self.explanationID)
        .transition(.afterRoom(0.2))
    }

    private func button(_ action: Action) -> some View {
        let button = Button {
            guard !isActionTaken else { return }
            isActionTaken = true
            onAction()
        } label: {
            Text(action.title)
                .fontWeight(.semibold)
                .lineLimit(1)
                .padding(.horizontal, 8)
        }
        return Group {
            if content.isActionQuiet {
                // Flat, because glass on the card's own glass turns muddy.
                button.buttonStyle(.bordered).buttonBorderShape(.capsule).controlSize(.large).tint(.white)
            } else {
                button.witnessProminent()
            }
        }
        .accessibilityIdentifier(action.id)
    }

    private var hasToggle: Bool { content.explainer != nil && !content.isAlwaysExplained }

    private func toggle(_ alignment: Alignment = .center) -> some View {
        Button {
            let wasFocused = isToggleFocused
            // On closing, the card waits until the drawing has faded, so its edge never cuts through it.
            let unfold = isExplained ? WT.unfold.delay(0.08) : WT.unfold
            withAnimation(WT.motion(unfold, reduce: reduceMotion)) { isExplained.toggle() }
            // With Reduce Motion this button is replaced. VoiceOver follows once the old one is gone, and only a change
            // from false moves it.
            guard reduceMotion, wasFocused else { return }
            isToggleFocused = false
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                isToggleFocused = true
            }
        } label: {
            HStack(spacing: 5) {
                Text("Why?")
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .rotationEffect(.degrees(isExplained ? 180 : 0))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.8))
            .frame(minWidth: 64, minHeight: WT.hitMin, alignment: alignment)
            .contentShape(.rect)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("Why this happens")
        .accessibilityValue(isExplained ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("vf.camera_state.learn")
        .accessibilityFocused($isToggleFocused)
    }
}

/// As tall as its scroll view's content while that fits, and then it scrolls. One view either way, so a card that
/// grows keeps its parts and moves as a whole.
private struct HuggingHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, proposal.height ?? .infinity))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

// MARK: - Spinner

struct CameraWaitingView: View {
    let state: CameraState
    /// Off when another line on the screen already says what is starting.
    var showsLine = true

    var body: some View {
        ProgressView()
            .tint(.white)
            // Hung below it, so the spinner stays where it is when the line arrives.
            .overlay(alignment: .top) {
                if state == .slow, showsLine {
                    Text("Starting the camera")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                        .fixedSize()
                        .padding(.top, 32)
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("vf.camera_state")
            .accessibilityValue(state.name)
    }
}

// MARK: - Transition

/// One whole state replacing another: a fade with a little scale and blur.
struct SoftReplace: Transition {
    static let properties = TransitionProperties(hasMotion: true)
    let reduceMotion: Bool

    func body(content: Content, phase: TransitionPhase) -> some View {
        let isSoft = !phase.isIdentity && !reduceMotion
        content
            .scaleEffect(isSoft ? 0.96 : 1)
            .blur(radius: isSoft ? 4 : 0)
            .opacity(phase.isIdentity ? 1 : 0)
    }
}

extension AnyTransition {
    /// Fades in once there is room for it, and is gone before that room closes.
    static func afterRoom(_ delay: Double) -> AnyTransition {
        .asymmetric(
            insertion: .opacity.animation(.easeOut(duration: 0.15).delay(delay)),
            removal: .opacity.animation(.easeOut(duration: 0.1))
        )
    }

    static func softReplace(reduceMotion: Bool) -> AnyTransition {
        let soft = AnyTransition(SoftReplace(reduceMotion: reduceMotion))
        return .asymmetric(
            // The second picture fades out first, as it can reach under the card.
            insertion: soft.animation(WT.motion(WT.unfold, reduce: reduceMotion).delay(0.12)),
            removal: soft.animation(WT.motion(WT.quick, reduce: reduceMotion))
        )
    }
}

// MARK: - Staging

#if DEBUG || targetEnvironment(simulator)
extension CameraState {
    /// Every state once, with sample details where the engines would send some.
    static let samples: [CameraState] = [.starting, .slow, .stalled] + [
        SessionProblem(.microphoneInUse),
        SessionProblem(.cameraInUse),
        SessionProblem(.multipleApps),
        SessionProblem(.tooHot),
        SessionProblem(.pausedBySystem),
        SessionProblem(.startFailed, detail: "The camera didn't start (multi-cam unsupported)."),
        SessionProblem(.timedOut, detail: "Camera timed out starting ARKit (film)."),
        SessionProblem(.stopped, detail: "Tracking camera stopped: Required sensor failed."),
        SessionProblem(.other, detail: "The camera needs a moment"),
    ].map(CameraState.problem)

    static func sample(_ name: String) -> CameraState? {
        samples.first { $0.name.lowercased() == name.lowercased() }
    }
}

extension LighterSetup {
    static func sample(_ name: String) -> LighterSetup? {
        switch name.lowercased() {
        case "lighter-one-camera": LighterSetup(secondCameraOff: true)
        case "lighter-format": LighterSetup(format: loweredFormat)
        case "lighter-both": LighterSetup(secondCameraOff: true, format: loweredFormat)
        case "lighter-heat": LighterSetup(secondCameraOff: true, format: loweredFormat, becauseOfHeat: true)
        default: nil
        }
    }

    /// 1080p 30 in the words the engine uses.
    private static let loweredFormat = "\(Setup.Camera.size(1920, 1080)) \(Setup.Camera.formatFPS(30))"
}
#endif