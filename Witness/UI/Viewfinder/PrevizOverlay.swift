import SwiftUI
import simd

// MARK: - Overlay

/// Markers pinned over the picture, the floor once it is set, and the crosshair that places the next marker.
/// The frame must be the picture itself, so markers line up with it.
struct PrevizOverlay: View {
    let survey: SurveySnapshot
    /// Off while recording, when nobody is placing markers.
    let showsReticle: Bool

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @AppStorage(WitnessRouter.proStripKey) private var isProStripOn = false

    var body: some View {
        ZStack {
            if let floorY = survey.floorY, let camera = survey.roomToPicture {
                PrevizFloorGrid(floorY: floorY, start: gridStart, camera: camera)
                    .transition(.opacity)
            }
            SurveyMarkersView(survey: survey, imperial: survey.useImperial)
                .accessibilityHidden(true)
            if showsReticle {
                // The Pro strip can reach up to the crosshair: always in landscape, and in portrait once a dial is open.
                SurveyReticle(
                    survey: survey,
                    imperial: survey.useImperial,
                    isDistanceAbove: verticalSizeClass == .compact || isProStripOn
                )
                .transition(.opacity)
            }
        }
        .allowsHitTesting(false)
        .accessibilityIdentifier("previz.overlay")
    }

    /// Lines cross at the origin marker, so squares can be counted from it.
    private var gridStart: SIMD2<Float> {
        let marker = survey.points.last { $0.kind == .origin } ?? survey.points.last { $0.kind == .floor }
        return marker.map { SIMD2($0.position.x, $0.position.z) } ?? .zero
    }
}

/// One-metre squares on the floor, fading out with distance from where they start.
private struct PrevizFloorGrid: View {
    let floorY: Float
    let start: SIMD2<Float>
    let camera: simd_float4x4

    private static let reach = 6

    var body: some View {
        Canvas { ctx, size in
            // One path per metre of distance, so each fades as a whole.
            var rings = [Path](repeating: Path(), count: Self.reach)
            for line in -Self.reach...Self.reach {
                for step in -Self.reach..<Self.reach {
                    let across = Float(line), along = Float(step)
                    let ring = Int(hypot(across, along + 0.5))
                    guard ring < Self.reach else { continue }
                    add(SIMD2(across, along), SIMD2(across, along + 1), to: &rings[ring], size: size)
                    add(SIMD2(along, across), SIMD2(along + 1, across), to: &rings[ring], size: size)
                }
            }
            for (distance, path) in rings.enumerated() {
                let strength = 1 - Double(distance) / Double(Self.reach)
                ctx.stroke(path, with: .color(.black.opacity(0.22 * strength)), lineWidth: 2.2)
                ctx.stroke(path, with: .color(.white.opacity(0.55 * strength)), lineWidth: 1)
            }
        }
        .accessibilityHidden(true)
    }

    private func add(_ from: SIMD2<Float>, _ to: SIMD2<Float>, to path: inout Path, size: CGSize) {
        let near: Float = 0.1
        var a = project(from), b = project(to)
        guard a.w > near || b.w > near else { return }
        // Cut the line where it passes behind the camera.
        if a.w < near { a += (b - a) * ((near - a.w) / (b.w - a.w)) }
        if b.w < near { b += (a - b) * ((near - b.w) / (a.w - b.w)) }
        path.move(to: point(a, size))
        path.addLine(to: point(b, size))
    }

    private func project(_ offset: SIMD2<Float>) -> SIMD4<Float> {
        camera * SIMD4(start.x + offset.x, floorY, start.y + offset.y, 1)
    }

    private func point(_ p: SIMD4<Float>, _ size: CGSize) -> CGPoint {
        CGPoint(x: CGFloat(p.x / p.w) * size.width, y: CGFloat(p.y / p.w) * size.height)
    }
}

// MARK: - Controls

/// Glass when off, solid when on. The word goes first when there is no room.
struct PrevizToggle: View {
    let isOn: Bool
    let isStarting: Bool
    let isAvailable: Bool
    let action: () -> Void

    var body: some View {
        Button {
            guard !isStarting else { return }
            WT.hapticSelect()
            action()
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    symbol
                    Text("Previz")
                        .lineLimit(1)
                }
                .fixedSize()
                .padding(.horizontal, 12)
                symbol
                    .frame(width: 36)
            }
            .font(.footnote.weight(.semibold))
            // Not the primary style, which would skip the fade on glass.
            .foregroundStyle(isOn ? WT.base : .white)
            // On the label, because a glass container draws its glass at full strength whatever the button's opacity.
            .animation(.easeOut(duration: 0.15)) { $0.opacity(isAvailable ? 1 : 0.4) }
            .frame(minHeight: 36)
            .glassEffect(isOn ? .regular.tint(WT.ink).interactive() : WT.interactiveGlass, in: .capsule)
            .frame(minWidth: WT.hitMin, minHeight: WT.hitMin, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .accessibilityLabel("Previz")
        .accessibilityValue(isStarting ? "Starting" : (isOn ? "On" : "Off"))
        .accessibilityHint("Pins markers in the room, over the picture")
        .accessibilityAddTraits(.isToggle)
        .accessibilityShowsLargeContentViewer { Label("Previz", systemImage: "mappin") }
        .accessibilityIdentifier("vf.previz")
    }

    private var symbol: some View {
        Image(systemName: "mappin")
            .opacity(isStarting ? 0 : 1)
            .overlay {
                if isStarting {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.primary)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// Pick a kind and it lands under the crosshair.
struct AddMarkerButton: View {
    let store: WitnessStore

    private static let kinds: [SurveyPoint.Kind] = [.floor, .origin, .prop, .actor, .aCam, .point]

    var body: some View {
        let count = store.survey.points.count
        Menu {
            Section {
                ForEach(Self.kinds, id: \.self) { kind in
                    Button(kind.label, systemImage: Self.symbol(for: kind)) { add(kind) }
                }
            }
            if count > 0 {
                Button("Remove All Markers", systemImage: "trash", role: .destructive) {
                    WT.hapticMedium()
                    store.backend?.clearSurveyPoints()
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                Text("Add Marker")
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize()
            .padding(.horizontal, 16)
            .frame(minHeight: WT.hitMin)
            .contentShape(Capsule())
            .glassEffect(WT.interactiveGlass, in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add Marker")
        .accessibilityValue(count == 0 ? "None yet" : "\(count) placed")
        .accessibilityHint("Places it under the crosshair")
        .accessibilityIdentifier("previz.add")
    }

    private func add(_ kind: SurveyPoint.Kind) {
        guard store.survey.reticleHitValid else {
            store.showToast("Aim at a surface to place a marker")
            return
        }
        WT.hapticMedium()
        store.backend?.addSurveyPoint(kind: kind, label: nil)
    }

    private static func symbol(for kind: SurveyPoint.Kind) -> String {
        switch kind {
        case .floor: "squareshape.split.3x3"
        case .origin: "scope"
        case .prop: "shippingbox"
        case .actor: "figure.stand"
        case .aCam: "video"
        case .point: "mappin"
        }
    }
}
