import SwiftUI

struct DialStop: Equatable, Sendable {
    let value: Double
    var label: String? = nil
    var isMajor = false
    /// Passing it gives a light tap.
    var clicks = true
    /// Fine steps between two ticks have none of their own.
    var isDrawn = true
}

/// Evenly spaced stops, in rising order.
struct DialScale: Equatable, Sendable {
    let stops: [DialStop]
    let spacing: CGFloat
    /// How many stops one VoiceOver swipe moves.
    var stride = 1

    var length: CGFloat { CGFloat(max(stops.count - 1, 0)) * spacing }

    /// Where a value sits, including between two stops.
    func offset(of value: Double) -> CGFloat {
        guard let first = stops.first, let last = stops.last, value.isFinite, value > first.value else { return 0 }
        guard value < last.value, let next = stops.firstIndex(where: { $0.value >= value }), next > 0 else { return length }
        let low = stops[next - 1].value, high = stops[next].value
        return (CGFloat(next - 1) + CGFloat((value - low) / (high - low))) * spacing
    }

    func index(at offset: CGFloat) -> Int {
        guard !stops.isEmpty, spacing > 0 else { return 0 }
        return min(max(Int((offset / spacing).rounded()), 0), stops.count - 1)
    }
}

/// A ruler that slides under a fixed needle. The value changes as it moves and always rests on a stop.
struct ValueDial: View {
    let scale: DialScale
    let value: Double
    /// On auto the ruler follows the camera until someone drags it.
    var isFollowing = false
    let name: String
    let spokenValue: String
    let id: String
    /// The flag is true once the ruler has come to rest.
    let onChange: (Double, Bool) -> Void

    @State private var position: ScrollPosition
    @State private var index: Int
    @State private var isHeld = false
    /// The ruler under the finger. Leaving a custom stop removes it, which must not shift the ruler mid-drag.
    @State private var heldScale: DialScale?
    @State private var hasMoved = false
    @State private var clicks = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    static let height: CGFloat = 50

    init(
        scale: DialScale, value: Double, isFollowing: Bool = false,
        name: String, spokenValue: String, id: String,
        onChange: @escaping (Double, Bool) -> Void
    ) {
        self.scale = scale
        self.value = value
        self.isFollowing = isFollowing
        self.name = name
        self.spokenValue = spokenValue
        self.id = id
        self.onChange = onChange
        let start = scale.offset(of: value)
        _position = State(initialValue: ScrollPosition(x: start))
        _index = State(initialValue: scale.index(at: start))
    }

    private var ruler: DialScale { heldScale ?? scale }

    var body: some View {
        GeometryReader { proxy in
            let half = proxy.size.width / 2
            ScrollView(.horizontal) {
                DialRuler(scale: ruler)
                    .padding(.horizontal, half - DialRuler.overhang)
                    .contentShape(Rectangle())
                    .onTapGesture { jump(to: $0.x - half) }
            }
            .scrollIndicators(.hidden)
            .scrollPosition($position)
            .scrollTargetBehavior(DialSnap(spacing: scale.spacing))
            .onScrollPhaseChange { _, phase, context in
                phaseChanged(phase, at: context.geometry.contentOffset.x)
            }
            .onScrollGeometryChange(for: CGFloat.self, of: \.contentOffset.x) { _, x in moved(to: x) }
        }
        .frame(height: Self.height)
        .opacity(isEnabled ? (isFollowing ? 0.78 : 1) : 0.35)
        .mask(EdgeFadeMask(leading: 36, trailing: 36))
        .overlay(alignment: .bottom) {
            Capsule()
                .fill(.white)
                .frame(width: 2.5, height: 27)
                .opacity(isEnabled ? 1 : 0.4)
                .allowsHitTesting(false)
        }
        .animation(.easeOut(duration: 0.15), value: isFollowing)
        .sensoryFeedback(.selection, trigger: clicks)
        .onChange(of: value) { _, next in follow(next) }
        .onChange(of: scale) { if !isHeld { position.scrollTo(x: scale.offset(of: value)) } }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(spokenValue)
        .accessibilityAdjustableAction(adjust)
        .accessibilityIdentifier(id)
    }

    private func phaseChanged(_ phase: ScrollPhase, at x: CGFloat) {
        switch phase {
        case .tracking, .interacting, .decelerating:
            guard !isHeld else { return }
            isHeld = true
            hasMoved = false
            heldScale = scale
            index = scale.index(at: x)
        case .idle, .animating:
            guard isHeld else { return }
            isHeld = false
            let picked = ruler.stops[index].value
            heldScale = nil
            guard hasMoved else { return follow(value) }
            onChange(picked, true)
            position.scrollTo(x: scale.offset(of: picked))
        @unknown default:
            break
        }
    }

    private func moved(to x: CGFloat) {
        guard isHeld, isEnabled, !ruler.stops.isEmpty else { return }
        let next = ruler.index(at: x)
        guard next != index else { return }
        let crossed = next > index ? ruler.stops[(index + 1)...next] : ruler.stops[next..<index]
        if crossed.contains(where: \.clicks) { clicks &+= 1 }
        index = next
        hasMoved = true
        onChange(ruler.stops[next].value, false)
    }

    /// A tap near a number lands on that number, not on the tick beside it.
    private func jump(to x: CGFloat) {
        guard isEnabled, !scale.stops.isEmpty else { return }
        let reach = Int((20 / scale.spacing).rounded(.down))
        let nearest = scale.index(at: x)
        let around = max(0, nearest - reach)...min(scale.stops.count - 1, nearest + reach)
        let labelled = around.filter { scale.stops[$0].label != nil }.min { abs($0 - nearest) < abs($1 - nearest) }
        choose(labelled ?? nearest)
    }

    private func choose(_ next: Int) {
        clicks &+= 1
        index = next
        onChange(scale.stops[next].value, true)
        slide(to: CGFloat(next) * scale.spacing, WT.quick)
    }

    private func follow(_ value: Double) {
        guard !isHeld else { return }
        slide(to: scale.offset(of: value), isFollowing ? .linear(duration: 0.15) : WT.quick)
    }

    private func slide(to x: CGFloat, _ animation: Animation) {
        withAnimation(reduceMotion ? nil : animation) { position.scrollTo(x: x) }
    }

    private func adjust(_ direction: AccessibilityAdjustmentDirection) {
        guard isEnabled, !scale.stops.isEmpty else { return }
        let now = scale.index(at: scale.offset(of: value))
        let next = direction == .increment ? now + scale.stride : now - scale.stride
        choose(min(max(next, 0), scale.stops.count - 1))
    }
}

private struct DialSnap: ScrollTargetBehavior {
    let spacing: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        target.rect.origin.x = (target.rect.origin.x / spacing).rounded() * spacing
    }
}

/// Drawn once. Only its scroll position changes.
private struct DialRuler: View, Equatable {
    let scale: DialScale

    /// Room for half of the first and last number.
    static let overhang: CGFloat = 30

    var body: some View {
        Canvas { context, size in
            for (index, stop) in scale.stops.enumerated() where stop.isDrawn {
                let x = Self.overhang + CGFloat(index) * scale.spacing
                let height: CGFloat = stop.label != nil ? 15 : stop.isMajor ? 11 : 7
                let tick = CGRect(x: x - 0.75, y: size.height - height, width: 1.5, height: height)
                context.fill(
                    Path(roundedRect: tick, cornerRadius: 0.75),
                    with: .color(.white.opacity(stop.label != nil ? 0.8 : stop.isMajor ? 0.55 : 0.36))
                )
                if let label = stop.label {
                    let text = Text(label)
                        .font(.system(size: 12, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.9))
                    context.draw(text, at: CGPoint(x: x, y: 10), anchor: .center)
                }
            }
        }
        .frame(width: scale.length + Self.overhang * 2, height: ValueDial.height)
    }
}