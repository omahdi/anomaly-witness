import SwiftUI

/// One line of "Your iPhone records", and the part of the scene that lights up with it.
struct RecordedLayer: Identifiable, Equatable {
    enum ID: Hashable { case cameras, depth, motion, sound, lens }

    let id: ID
    let title: String
    let detail: String?
    let scene: OnboardingLayers

    /// What this iPhone records. Without `gear` (still being read) only what every iPhone does.
    static func all(for gear: Gear?) -> [RecordedLayer] {
        var layers: [RecordedLayer] = []
        if let gear {
            layers.append(gear.supportsMultiCam
                ? RecordedLayer(id: .cameras, title: "Both cameras", detail: "At once", scene: .cameras)
                : RecordedLayer(id: .cameras, title: "Camera", detail: "Back or front", scene: .cameras))
            if gear.laser {
                layers.append(RecordedLayer(id: .depth, title: "Depth", detail: "LiDAR", scene: .depth))
            } else if gear.trueDepth {
                layers.append(RecordedLayer(id: .depth, title: "Front depth", detail: "TrueDepth", scene: .frontDepth))
            }
        }
        layers.append(RecordedLayer(id: .motion, title: "Camera motion", detail: "200 times a second", scene: .motion))
        layers.append(RecordedLayer(id: .sound, title: "Sound", detail: soundDetail(gear), scene: .sound))
        layers.append(RecordedLayer(id: .lens, title: "Lens data", detail: "Every frame", scene: .lens))
        return layers
    }

    private static func soundDetail(_ gear: Gear?) -> String? {
        guard let gear else { return nil }
        if gear.supportsFOA { return "Every direction" }
        return gear.supportsStereoAudio ? "Stereo" : nil
    }
}

/// A row reads like the key of a technical drawing: how the layer is drawn above, its name, its source.
struct RecordedLayerRow: View {
    let layer: RecordedLayer
    let isLit: Bool

    @ScaledMetric(relativeTo: .body) private var keyWidth: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(WT.hairlineStrong)
                .frame(height: WT.hairlineWidth)
                .scaleEffect(x: isLit || reduceMotion ? 1 : 0, anchor: .leading)
            HStack(spacing: 14) {
                LayerKey(id: layer.id)
                    .trim(from: 0, to: isLit || reduceMotion ? 1 : 0)
                    .stroke(layer.id == .motion ? WT.tally : WT.ink, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                    .frame(width: min(keyWidth, 42), height: min(keyWidth, 42) * 20 / 28)
                    .accessibilityHidden(true)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        name
                        Spacer(minLength: 0)
                        detail
                    }
                    .lineLimit(1)
                    VStack(alignment: .leading, spacing: 2) {
                        name
                        detail
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .offset(y: isLit || reduceMotion ? 0 : 6)
            }
            .padding(.vertical, 12)
        }
        .opacity(isLit ? 1 : 0)
        .accessibilityElement(children: .combine)
    }

    private var name: some View {
        Text(layer.title)
            .font(.body.weight(.semibold))
            .foregroundStyle(WT.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var detail: some View {
        if let text = layer.detail {
            Text(text)
                .font(.subheadline)
                .foregroundStyle(WT.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A small sample of each layer's line work, drawn in one stroke so it can trace itself in.
private struct LayerKey: Shape {
    let id: RecordedLayer.ID

    func path(in rect: CGRect) -> Path {
        let r = CGRect(x: 0, y: 0, width: 28, height: 20)
        var p = Path()
        switch id {
        case .cameras:
            p.addRoundedRect(in: CGRect(x: r.minX + 5, y: r.minY, width: 12, height: 20), cornerSize: CGSize(width: 2, height: 2))
            p.addRoundedRect(in: CGRect(x: r.minX + 20.5, y: r.minY + 9, width: 6.5, height: 11), cornerSize: CGSize(width: 1.5, height: 1.5))
        case .depth:
            for radius in [6.0, 12.5, 19.0] {
                p.move(to: CGPoint(x: r.minX + 4 + radius, y: r.maxY))
                p.addArc(center: CGPoint(x: r.minX + 4, y: r.maxY), radius: radius, startAngle: .zero, endAngle: .degrees(-90), clockwise: true)
            }
        case .motion:
            p.move(to: CGPoint(x: r.minX + 3, y: r.maxY - 2))
            p.addCurve(
                to: CGPoint(x: r.maxX - 3, y: r.minY + 3),
                control1: CGPoint(x: r.minX + 16, y: r.maxY + 5),
                control2: CGPoint(x: r.minX + 10, y: r.minY - 3)
            )
        case .sound:
            for (i, h) in [5.0, 12, 20, 9, 16, 7].enumerated() {
                let x = r.minX + 3 + CGFloat(i) * 4.4
                p.move(to: CGPoint(x: x, y: r.midY - h / 2))
                p.addLine(to: CGPoint(x: x, y: r.midY + h / 2))
            }
        case .lens:
            p.move(to: CGPoint(x: r.minX + 2, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX - 4, y: r.midY))
            for i in 1..<4 {
                let x = r.minX + 2 + CGFloat(i) * 5.5
                p.move(to: CGPoint(x: x, y: r.midY - 3))
                p.addLine(to: CGPoint(x: x, y: r.midY + 3))
            }
            p.move(to: CGPoint(x: r.maxX - 8, y: r.minY + 1))
            p.addLine(to: CGPoint(x: r.maxX - 4, y: r.minY + 1))
            p.addLine(to: CGPoint(x: r.maxX - 4, y: r.maxY - 1))
            p.addLine(to: CGPoint(x: r.maxX - 8, y: r.maxY - 1))
        }
        return p.applying(CGAffineTransform(scaleX: rect.width / r.width, y: rect.height / r.height))
    }
}
