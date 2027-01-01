import SwiftUI

extension WT {
    /// A panel or card opening in place.
    static let unfold: Animation = .spring(duration: 0.3, bounce: 0)
    /// A value fading in once it is known.
    static let arrive: Animation = .easeOut(duration: 0.15)
}

extension View {
    /// Swaps the placeholder for the real thing where it belongs: the new view fades in at its final place and never
    /// slides there. A placeholder that holds nothing of the new view goes at once. Others fade out under it.
    func arrives(from isLoading: Bool, keepsPlaceholder: Bool = false) -> some View {
        let fade = AnyTransition.opacity.animation(WT.arrive)
        return ZStack {
            id(isLoading)
                .transition(keepsPlaceholder ? fade : .asymmetric(insertion: fade, removal: .identity))
        }
    }

    /// For the system's switches and segments, which snap from dimmed to full. Keep the label outside, or it dips as well.
    func easesEnabled(_ isEnabled: Bool) -> some View {
        EasedEnabling(content: self, isEnabled: isEnabled)
    }
}

/// System controls ignore transitions in a form, so the full look is added unseen over the dimmed one and fades in.
/// That happens once. From then on there is one control, which a later change only disables.
private struct EasedEnabling<Content: View>: View {
    let content: Content
    let isEnabled: Bool
    @State private var shown: Bool
    @State private var settled: Bool

    init(content: Content, isEnabled: Bool) {
        self.content = content
        self.isEnabled = isEnabled
        _shown = State(initialValue: isEnabled)
        _settled = State(initialValue: isEnabled)
    }

    var body: some View {
        ZStack {
            if !settled {
                content
                    .disabled(true)
                    .animation(WT.arrive) { $0.opacity(shown ? 0 : 1) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(isEnabled)
            }
            if isEnabled || settled {
                content
                    .disabled(!isEnabled)
                    // Never fully clear, which would hide it from touch and VoiceOver as well.
                    .animation(WT.arrive) { $0.opacity(shown ? 1 : 0.02) }
            }
        }
        .task(id: isEnabled) {
            guard !settled else { return }
            shown = isEnabled
            guard isEnabled else { return }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled { settled = true }
        }
    }
}

/// The quiet "?" beside a control. It folds that control's explainer open in place.
struct HelpButton: View {
    let explainer: Explainer
    @Binding var isOpen: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            withAnimation(reduceMotion ? nil : WT.unfold) { isOpen.toggle() }
        } label: {
            Image(systemName: "questionmark")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(isOpen ? .black : .white.opacity(0.75))
                .frame(width: 20, height: 20)
                .background(.white.opacity(isOpen ? 1 : 0.12), in: .circle)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(.rect)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityLabel("What \(explainer.title) does")
        .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
        .accessibilityIdentifier("help.\(explainer.rawValue)")
    }
}

/// A sheet row: a name, an optional line of help, its control, and a "?" when there is something to show.
struct ExplainedRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var explainer: Explainer? = nil
    @ViewBuilder let control: Control

    @State private var isOpen = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let isStacked = typeSize.isAccessibilitySize
        let layout = isStacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 0))
        VStack(alignment: .leading, spacing: 0) {
            layout {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 0) {
                        Text(title)
                            .accessibilityHidden(true)
                        if let explainer {
                            HelpButton(explainer: explainer, isOpen: $isOpen)
                                .padding(.vertical, -12)
                                .padding(.leading, -2)
                        }
                    }
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityHidden(true)
                    }
                }
                if !isStacked { Spacer(minLength: 12) }
                control
                    .labelsHidden()
                    .tint(.secondary)
                    // The row sets the height, so rows with a menu match plain ones.
                    .padding(.vertical, isStacked ? 0 : -7)
                    .accessibilityHint(detail ?? "")
            }
            if let explainer, isOpen {
                ExplainerCard(explainer)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
                    .transition(.opacity.animation(WT.reducedFade))
            }
        }
    }
}

/// A section title with the same "?". The card itself is the section's first row.
struct ExplainedHeader: View {
    let title: String
    let explainer: Explainer
    @Binding var isOpen: Bool

    var body: some View {
        HStack(spacing: 0) {
            Text(title)
            HelpButton(explainer: explainer, isOpen: $isOpen)
                .padding(.vertical, -12)
                .padding(.leading, -2)
            Spacer(minLength: 0)
        }
    }
}