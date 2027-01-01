import SwiftUI

/// A 3:1 animated drawing of what a control or capture does, with one line of copy under it.
struct ExplainerCard: View {
    private enum Moment {
        case live, still, phase(Double)
    }

    private let explainer: Explainer
    private let customScene: ExplainerScene?
    private let showsCaption: Bool
    private var moment = Moment.live

    @State private var clock = LoopClock()
    @State private var hasAppeared = false
    @State private var isScrolledIn = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @Environment(\.explainerRearDepth) private var rearDepth

    /// `scene` replaces the explainer's own drawing where the card says something more exact.
    init(_ explainer: Explainer, scene: ExplainerScene? = nil, showsCaption: Bool = true) {
        self.explainer = explainer
        customScene = scene
        self.showsCaption = showsCaption
    }

    private var isRunning: Bool {
        guard case .live = moment else { return false }
        return hasAppeared && isScrolledIn && scenePhase == .active && !reduceMotion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            drawing
            if showsCaption {
                Text(explainer.caption)
                    .font(.footnote)
                    .foregroundStyle(WT.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(explainer.title). \(explainer.caption)")
    }

    private var drawing: some View {
        let shape = RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous)
        let scene = customScene ?? (explainer == .bothCameras && !rearDepth ? .bothCamerasFrontDepth : explainer.scene)
        // Read here, not in the closures below: SwiftUI only tracks state that `body` itself reads.
        let time = clock, displayScale = displayScale, isStill = reduceMotion
        return TimelineView(.animation(paused: !isRunning)) { timeline in
            Canvas { context, size in
                let stage = ExplainerStage(context: context, size: size, displayScale: displayScale)
                switch moment {
                case .phase(let phase):
                    scene.draw(stage, phase)
                case .live where !isStill:
                    let turns = time.seconds(at: timeline.date) / scene.seconds
                    scene.draw(stage, turns - turns.rounded(.down))
                case .live, .still:
                    scene.drawStill(stage)
                }
            }
        }
        .aspectRatio(ExplainerStage.size.width / ExplainerStage.size.height, contentMode: .fit)
        .frame(maxWidth: .infinity)
        .background(WT.canvas)
        .clipShape(shape)
        .overlay { shape.strokeBorder(WT.hairlineSoft, lineWidth: WT.hairlineWidth) }
        .onGeometryChange(for: Bool.self) { proxy in
            guard let visible = proxy.bounds(of: .scrollView) else { return true }
            return visible.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: {
            isScrolledIn = $0
        }
        .onAppear { hasAppeared = true }
        .onDisappear { hasAppeared = false }
        .onChange(of: isRunning, initial: true) { _, running in
            clock.setRunning(running)
        }
    }
}

#if DEBUG || targetEnvironment(simulator)
extension ExplainerCard {
    /// Frozen at one point of the loop (0 to 1), or on the Reduce Motion still when `phase` is nil.
    init(_ explainer: Explainer, showsCaption: Bool = true, frozenAt phase: Double?) {
        self.init(explainer, showsCaption: showsCaption)
        moment = phase.map(Moment.phase) ?? .still
    }
}
#endif

/// Time spent playing. It stops while the card is paused, so a loop resumes where it left off.
private struct LoopClock {
    private var played: TimeInterval = 0
    private var startedAt: Date?

    func seconds(at date: Date) -> TimeInterval {
        played + (startedAt.map { max(0, date.timeIntervalSince($0)) } ?? 0)
    }

    mutating func setRunning(_ running: Bool) {
        let now = Date.now
        if running {
            startedAt = startedAt ?? now
        } else {
            played = seconds(at: now)
            startedAt = nil
        }
    }
}

private struct ExplainerRearDepthKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    /// Whether this iPhone measures distance behind it. A drawing leaves out what the phone cannot do.
    var explainerRearDepth: Bool {
        get { self[ExplainerRearDepthKey.self] }
        set { self[ExplainerRearDepthKey.self] = newValue }
    }
}

extension Explainer {
    /// The drawing for each case. Grouped so lanes can fill in their own block.
    var scene: ExplainerScene {
        switch self {
        case .vfxLock: .vfxLock
        case .shutter: .shutter
        case .logAndLooks: .logAndLooks
        case .bothCameras: .bothCameras

        // Exposure and lens
        case .iso: .iso
        case .whiteBalance: .whiteBalance
        case .focus: .focus
        case .aperture: .aperture
        case .frameRate: .frameRate
        case .stabilization: .stabilization

        // Capture for VFX
        case .tracking: .tracking
        case .hdri: .hdri
        case .scan3D: .scan3D
        case .previz: .previz
        case .cleanPlate: .cleanPlate
        case .lensCalibration: .lensCalibration

        // Camera states
        case .cameraInUse: .cameraInUse
        case .heat: .heat
        case .lighterSetup: .lighterSetup(LighterSetup(secondCameraOff: true))
        }
    }
}