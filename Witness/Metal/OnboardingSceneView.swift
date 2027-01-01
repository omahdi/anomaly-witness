import CoreMotion
import MetalKit
import QuartzCore
import SwiftUI
import UIKit
import simd

/// The layers of a recording, as the onboarding scene can light them.
struct OnboardingLayers: OptionSet, Equatable, Sendable {
    let rawValue: Int
    static let cameras = OnboardingLayers(rawValue: 1 << 0)
    static let depth = OnboardingLayers(rawValue: 1 << 1)
    static let frontDepth = OnboardingLayers(rawValue: 1 << 2)
    static let motion = OnboardingLayers(rawValue: 1 << 3)
    static let sound = OnboardingLayers(rawValue: 1 << 4)
    static let lens = OnboardingLayers(rawValue: 1 << 5)
}

/// What SwiftUI asks of the scene. The scene works out how to get there from wherever it is.
struct OnboardingSceneState: Equatable {
    var step: OnboardingStep = .welcome
    var layers: OnboardingLayers = []
    /// `nil` until this iPhone's hardware has been read.
    var hasLiDAR: Bool?
    /// Where the subject may sit, in points. Text owns the rest.
    var stage: CGRect = .zero
    /// The drawing fades out along this edge, in points, so text sits on black.
    var textEdge: CGFloat = 0
    var textIsBeside = false
    /// Close the shutter, then open it on whatever is underneath.
    var isReleasingShutter = false
    #if DEBUG || targetEnvironment(simulator)
    /// Holds the view turned as if by a drag, for screenshots.
    var debugLook: SIMD2<Float>?
    #endif
}

/// The onboarding set, drawn in Metal. Drag to look around; it follows the phone's tilt too.
struct OnboardingSceneView: View {
    let state: OnboardingSceneState
    /// Whether there is a picture behind the shutter to open on. Asked while it is shut.
    var isCameraLive: () -> Bool = { true }
    var onShutterClosed: () -> Void = {}
    var onShutterOpened: () -> Void = {}

    private static let hasMetal = MTLCreateSystemDefaultDevice() != nil

    @State private var isUnavailable = !Self.hasMetal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if isUnavailable {
                OnboardingStillDrawing(state: state)
                    .onChange(of: state.isReleasingShutter) { _, releasing in
                        guard releasing else { return }
                        onShutterClosed()
                        Task { @MainActor in
                            // Once the viewfinder is in place.
                            try? await Task.sleep(for: .milliseconds(50))
                            onShutterOpened()
                        }
                    }
            } else {
                OnboardingMetalView(
                    state: state,
                    reduceMotion: reduceMotion,
                    isBackgrounded: scenePhase == .background,
                    isCameraLive: isCameraLive,
                    onShutterClosed: onShutterClosed,
                    onShutterOpened: onShutterOpened,
                    onUnavailable: { isUnavailable = true }
                )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Bridge

private struct OnboardingMetalView: UIViewRepresentable {
    let state: OnboardingSceneState
    let reduceMotion: Bool
    let isBackgrounded: Bool
    let isCameraLive: () -> Bool
    let onShutterClosed: () -> Void
    let onShutterOpened: () -> Void
    let onUnavailable: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> OnboardingMTKView {
        let view = OnboardingMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.backgroundColor = .clear
        view.colorPixelFormat = .bgra8Unorm
        view.depthStencilPixelFormat = .depth32Float
        view.depthStencilStorageMode = .memoryless
        view.sampleCount = view.device?.supportsTextureSampleCount(4) == true ? 4 : 1
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.delegate = context.coordinator
        view.isAccessibilityElement = false
        view.accessibilityElementsHidden = true

        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(pan)

        let coordinator = context.coordinator
        view.onWindowChange = { [weak coordinator] in coordinator?.syncPlayback() }
        coordinator.start(view: view, onUnavailable: onUnavailable)
        return view
    }

    func updateUIView(_ view: OnboardingMTKView, context: Context) {
        context.coordinator.isCameraLive = isCameraLive
        context.coordinator.onShutterClosed = onShutterClosed
        context.coordinator.onShutterOpened = onShutterOpened
        context.coordinator.update(state: state, reduceMotion: reduceMotion, isBackgrounded: isBackgrounded)
    }

    static func dismantleUIView(_ view: OnboardingMTKView, coordinator: Coordinator) {
        view.isPaused = true
        view.delegate = nil
        view.onWindowChange = nil
        coordinator.stop()
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        var isCameraLive: () -> Bool = { true }
        var onShutterClosed: () -> Void = {}
        var onShutterOpened: () -> Void = {}

        private weak var view: OnboardingMTKView?
        private var renderer: OnboardingRenderer?
        private var director = OnboardingDirector()
        private let tilt = OnboardingTilt()
        private var reduceMotion = false
        private var isBackgrounded = false
        private var lastTime: CFTimeInterval?
        private var didReportClosed = false
        private var didReportOpened = false

        func start(view: OnboardingMTKView, onUnavailable: @escaping () -> Void) {
            self.view = view
            guard let device = view.device else { return }
            let format = view.colorPixelFormat, depth = view.depthStencilPixelFormat, samples = view.sampleCount
            // The set and its pipelines are made off the main thread, so the first frame of text never waits.
            Task { @MainActor [weak self] in
                let made = await Task.detached(priority: .userInitiated) {
                    OnboardingRenderer(device: device, colorFormat: format, depthFormat: depth, sampleCount: samples)
                }.value
                guard let self, self.view != nil else { return }
                guard let made else { return onUnavailable() }
                self.renderer = made
                self.syncPlayback()
            }
        }

        func stop() {
            tilt.stop()
            view = nil
            renderer = nil
        }

        func update(state: OnboardingSceneState, reduceMotion: Bool, isBackgrounded: Bool) {
            self.isBackgrounded = isBackgrounded
            self.reduceMotion = reduceMotion
            director.request(state, still: reduceMotion)
            syncPlayback()
        }

        /// Runs only while on screen. With Reduce Motion it runs just long enough to fade between stills.
        func syncPlayback() {
            guard let view else { return }
            let runs = renderer != nil && view.window != nil && !isBackgrounded && !director.isFinished
                && !(reduceMotion && director.isSettled)
            if let screen = view.window?.windowScene?.screen {
                let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
                view.preferredFramesPerSecond = hot ? min(60, screen.maximumFramesPerSecond) : screen.maximumFramesPerSecond
            }
            if runs, !reduceMotion { tilt.start() } else { tilt.stop() }
            guard view.isPaused == runs else { return }
            lastTime = nil
            view.isPaused = !runs
        }

        @objc func pan(_ gesture: UIPanGestureRecognizer) {
            guard !reduceMotion, let view = gesture.view else { return }
            let velocity = gesture.velocity(in: view)
            switch gesture.state {
            case .began:
                gesture.setTranslation(.zero, in: view)
                director.beginDrag()
            case .changed:
                let move = gesture.translation(in: view)
                director.drag(by: SIMD2(Float(move.x), Float(move.y)))
            default:
                director.endDrag(velocity: SIMD2(Float(velocity.x), Float(velocity.y)))
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            director.needsRedraw()
            syncPlayback()
        }

        func draw(in view: MTKView) {
            guard let renderer, view.drawableSize.width >= 1, view.bounds.width >= 1 else { return }
            let now = CACurrentMediaTime()
            let dt = lastTime.map { Float(min(max(now - $0, 0), 0.05)) } ?? 0
            lastTime = now

            director.tilt = reduceMotion ? .zero : tilt.read(dt: dt)
            director.isCameraLive = director.isShut && isCameraLive()
            director.step(dt: dt, size: view.bounds.size, path: renderer.room.cameraPath)
            if director.hasShut, view.clearColor.alpha > 0 {
                view.isOpaque = false
                view.layer.isOpaque = false
                view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            }
            renderer.render(director, in: view)

            if director.hasShut, !didReportClosed {
                didReportClosed = true
                onShutterClosed()
            }
            if director.isFinished, !didReportOpened {
                didReportOpened = true
                onShutterOpened()
            }
            if director.isFinished || (reduceMotion && director.isSettled) { syncPlayback() }
        }
    }
}

private final class OnboardingMTKView: MTKView {
    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }
}

// MARK: - Tilt

/// Small changes in how the phone is held. Whatever angle it settles at becomes the new neutral.
@MainActor
private final class OnboardingTilt {
    private let manager = CMMotionManager()
    private var rest: SIMD2<Float>?
    private var smooth = SIMD2<Float>.zero

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        rest = nil
        manager.deviceMotionUpdateInterval = 1.0 / 60
        manager.startDeviceMotionUpdates()
    }

    func stop() {
        if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates() }
    }

    func read(dt: Float) -> SIMD2<Float> {
        guard let g = manager.deviceMotion?.gravity else { return .zero }
        let now = SIMD2(Float(g.x), Float(g.z))
        let anchor = rest ?? now
        rest = simd_mix(anchor, now, SIMD2(repeating: 1 - exp(-dt / 3)))
        let offset = simd_clamp(now - anchor, SIMD2(repeating: -0.4), SIMD2(repeating: 0.4))
        smooth = simd_mix(smooth, offset, SIMD2(repeating: 1 - exp(-dt / 0.10)))
        return smooth
    }
}

// MARK: - Director

/// A value that eases to its target and keeps its speed when the target moves.
struct OnboardingSpring {
    var value: Float
    var velocity: Float = 0
    var target: Float

    init(_ value: Float) {
        self.value = value
        target = value
    }

    mutating func step(_ dt: Float, _ omega: Float) {
        let x = value - target
        let k = (velocity + omega * x) * dt
        let decay = exp(-omega * dt)
        value = target + (x + k) * decay
        velocity = (velocity - omega * k) * decay
        if abs(value - target) < 1e-4, abs(velocity) < 1e-4 { snap(target) }
    }

    mutating func snap(_ to: Float) {
        value = to
        target = to
        velocity = 0
    }

    var isResting: Bool { value == target && velocity == 0 }
}

/// Runs the scene over time: which reading owns which part of the room, where the phone is on its
/// path, where we look from, and the shutter. Everything retargets from its present value.
struct OnboardingDirector {
    typealias Reading = SIMD4<Float>
    static let picture = Reading(1, 0, 0, 0)
    static let depth = Reading(0, 1, 0, 0)
    static let points = Reading(0, 0, 1, 0)
    static let mesh = Reading(0, 0, 0.14, 1)
    static let bare = Reading(0, 0, 0, 0)
    /// Without LiDAR the space is a sparse cloud of tracked points over the drawing.
    static let sparse = Reading(0, 0, 0.5, 0)
    /// The same points where tracking finds them: in the picture, turned down so they show.
    static let tracked = Reading(0.30, 0, 0.70, 0)
    /// And with just enough of the drawing to stand the camera's path in.
    static let solved = Reading(0, 0, 0.75, 0)

    struct Front {
        var origin = SIMD3<Float>.zero
        var from: Float = 0
        var to: Float = 0
        var duration: Float = 1
        var age: Float = 0
        var reading = Reading.zero

        var radius: Float {
            let t = min(age / duration, 1)
            return from + (to - from) * t * t * (3 - 2 * t)
        }
    }

    enum Sweep {
        case fromPhone, down, across
    }

    private enum Shutter { case idle, closing, shut, opening, done }

    // Readings
    private(set) var base = Self.picture
    private(set) var fronts: [Front] = []
    private(set) var pointShare: Float = 1
    /// The first beat's sparse points are seen from close by, so they are kept whole.
    private(set) var standsPointsClear = false

    // The phone and what it shows
    private(set) var phoneAt = OnboardingSpring(0.04)
    private var phoneSpeed: Float = 1.2
    private(set) var pathFrom: Float = 0
    private(set) var pathTo: Float = 0
    private(set) var pathShown = OnboardingSpring(0)
    /// The views left behind at the keys of the path.
    private(set) var keyViews = OnboardingSpring(0)
    private(set) var phoneShown = OnboardingSpring(0)
    private(set) var filming = OnboardingSpring(0)
    private(set) var frontView = OnboardingSpring(0)
    private(set) var frontDepth = OnboardingSpring(0)
    private(set) var focus = OnboardingSpring(0)
    private(set) var sound = OnboardingSpring(0)

    // The view
    private(set) var flight = OnboardingSpring(0)
    private(set) var exposure = OnboardingSpring(0)
    private(set) var pose = OnboardingPose()
    private(set) var clock: Float = 0
    private var stages: [CGRect] = Array(repeating: .zero, count: 3)
    private var edges: [Float] = Array(repeating: 0, count: 3)
    private(set) var textEdge: Float = 0
    var textIsBeside: Bool { state.textIsBeside }

    // Looking around
    var tilt = SIMD2<Float>.zero
    private var look = SIMD2<Float>.zero
    private var lookVelocity = SIMD2<Float>.zero
    private var isDragging = false

    // Shutter
    private var shutter = Shutter.idle
    private var shutterAge: Float = 0
    private var heldOpening: Float = 0
    private(set) var iris = OnboardingIris()
    /// Set while the shutter is shut, once the camera behind it has a picture.
    var isCameraLive = false

    private var state = OnboardingSceneState()
    private var pending: OnboardingSceneState?
    private var hasStarted = false
    private var isStill = false
    private var beatAge: Float = 0
    private var heroCue = 0
    /// Decided as the first cue starts, so a round never changes story part way.
    private var heroHasLiDAR = true
    private var redraws = 1

    var isShut: Bool { shutter == .shut }
    /// From the moment the shutter is shut, the scene is over and only the blades are drawn.
    var hasShut: Bool { shutter == .shut || shutter == .opening || shutter == .done }
    var isFinished: Bool { shutter == .done }
    var isSettled: Bool { redraws <= 0 && exposure.isResting && pending == nil && shutter == .idle }

    mutating func needsRedraw() { redraws = max(redraws, 2) }

    // MARK: Requests

    mutating func request(_ next: OnboardingSceneState, still: Bool) {
        guard next.stage.height > 1 else { return }
        let i = next.step.rawValue
        stages[i] = next.stage
        edges[i] = Float(next.textEdge)

        if !hasStarted || still != isStill {
            hasStarted = true
            isStill = still
            state = next
            flight.snap(Float(i))
            exposure.target = waitsForHardware ? 0 : 1
            if still { composeStill() } else { enter(next.step, first: true) }
            if !still { applyLayers(from: []) }
            needsRedraw()
            return
        }
        guard next != state else { return }
        if still {
            // Fade out, change the still, fade in.
            let changesHero = next.step == .welcome && next.hasLiDAR != state.hasLiDAR
            if next.step != state.step || next.layers != state.layers || changesHero {
                pending = next
                exposure.target = next.step != state.step ? 0 : exposure.value
            } else {
                state = next
            }
            needsRedraw()
            return
        }
        let old = state
        state = next
        if old.step != next.step {
            enter(next.step, first: false)
            applyLayers(from: [])
        } else {
            applyLayers(from: old.layers)
        }
        if next.isReleasingShutter, shutter == .idle {
            shutter = .closing
            shutterAge = 0
            heldOpening = iris.opening
        }
    }

    private mutating func enter(_ step: OnboardingStep, first: Bool) {
        beatAge = 0
        flight.target = Float(step.rawValue)
        keyViews.target = 0
        switch step {
        case .welcome:
            heroCue = 0
            let layers: [WritableKeyPath<Self, OnboardingSpring>] = [
                \.phoneShown, \.pathShown, \.filming, \.frontView, \.frontDepth, \.focus, \.sound,
            ]
            for layer in layers { self[keyPath: layer].target = 0 }
            if first { base = Self.picture } else { sweep(.fromPhone, to: Self.picture, 1.4) }
        case .records:
            if first {
                base = Self.bare
                phoneAt.snap(0.36)
            } else {
                sweep(.fromPhone, to: Self.bare, 1.15)
            }
            phoneShown.target = 1
            pathShown.target = 0
            filming.target = 0
            phoneSpeed = 1.6
            phoneAt.target = 0.36
        case .permissions:
            if first {
                base = Self.picture
                phoneAt.snap(Self.filmingSpot)
            } else {
                sweep(.fromPhone, to: Self.picture, 0.95)
            }
            phoneSpeed = 5
            phoneAt.target = Self.filmingSpot
            filming.target = 0
            frontView.target = 0
            frontDepth.target = 0
            focus.target = 0
            sound.target = 1
        }
    }

    private mutating func applyLayers(from old: OnboardingLayers) {
        guard state.step == .records else { return }
        let new = state.layers.subtracting(old)
        if new.contains(.cameras) {
            filming.target = 1
            frontView.target = 1
        }
        if new.contains(.depth) { sweep(.fromPhone, to: Self.depth, 1.6) }
        if new.contains(.frontDepth) { frontDepth.target = 1 }
        if new.contains(.motion) {
            pathFrom = phoneAt.value
            pathTo = phoneAt.value
            pathShown.snap(1)
            phoneSpeed = 1.5
            phoneAt.target = Self.recordingRest
            if state.hasLiDAR != true {
                pointShare = 0.16
                standsPointsClear = false
                sweep(.fromPhone, to: Self.sparse, 1.8)
            }
        }
        if new.contains(.sound) { sound.target = 1 }
        if new.contains(.lens) { focus.target = 1 }
    }

    /// Starts a front. Later fronts paint over earlier ones, so the oldest can go once four are running.
    private mutating func sweep(_ kind: Sweep, to reading: Reading, _ duration: Float) {
        if fronts.count == 4 {
            base = fronts[0].reading
            fronts.removeFirst()
        }
        var front = Front()
        front.duration = duration
        front.reading = reading
        switch kind {
        case .fromPhone:
            front.origin = phonePosition
            front.from = 0.001
            front.to = 6.4
        case .down:
            front.origin = SIMD3(0, 43.9, 0)
            front.from = 40
            front.to = 44
        case .across:
            // A plane that crosses the frame from the window side.
            front.origin = SIMD3(-40 * 0.79, 1, 40 * 0.61)
            front.from = 37.2
            front.to = 43.2
        }
        fronts.append(front)
    }

    // MARK: Time

    private static let filmingSpot: Float = 0.555
    /// Where the phone stops once its path is drawn. We see it from the side there, so its two views
    /// and its sound stand clear of each other, even on a small screen.
    private static let recordingRest: Float = 0.89
    private static let heroCues: [(at: Float, sweep: Sweep, reading: Reading, duration: Float)] = [
        (1.0, .fromPhone, depth, 1.9),
        (2.7, .down, points, 1.7),
        (4.3, .across, mesh, 1.8),
        (13.6, .fromPhone, picture, 1.9),
    ]
    /// Without LiDAR, at the same times: tracking finds points in the picture, the picture falls away
    /// and they stay where they are in the room, then the phone films its way through them.
    private static let trackedCues: [(at: Float, sweep: Sweep, reading: Reading, duration: Float)] = [
        (1.0, .fromPhone, tracked, 1.9),
        (2.7, .down, points, 1.7),
        (4.3, .across, solved, 1.8),
        (13.6, .fromPhone, picture, 1.9),
    ]
    private static let heroLoop: Float = 15.4

    private(set) var phonePosition = SIMD3<Float>(-1.20, 1.98, -0.95)

    mutating func step(dt: Float, size: CGSize, path: OnboardingCameraPath) {
        clock += dt
        beatAge += dt
        if isStill {
            stepStill(dt)
        } else {
            if state.step == .welcome { stepHero(dt) }
            if state.step == .records, state.layers.contains(.motion), beatAge > 6 {
                phoneSpeed = 0.8
                phoneAt.target = Self.recordingRest + 0.05 * sin((beatAge - 6) * 0.42)
            }
            for i in fronts.indices { fronts[i].age += dt }
            while let last = fronts.lastIndex(where: { $0.age >= $0.duration }) {
                base = fronts[last].reading
                fronts.removeSubrange(0...last)
            }
            phoneAt.step(dt, phoneSpeed)
            phoneShown.step(dt, 7)
            pathShown.step(dt, 7)
            keyViews.step(dt, 7)
            filming.step(dt, 5)
            frontView.step(dt, 5)
            frontDepth.step(dt, 4)
            focus.step(dt, 4)
            sound.step(dt, 4)
            flight.step(dt, 4.6)
            exposure.step(dt, 5)
            pathTo = max(pathTo, phoneAt.value)
            pathFrom = min(pathFrom, phoneAt.value)
            if state.step == .records { pathFrom = max(0, pathFrom - dt * 0.5) }
            stepLook(dt)
        }
        phonePosition = path.position(phoneAt.value)
        updatePose(size: size, path: path)
        updateIris(dt, size: size)
        redraws -= 1
    }

    private mutating func stepHero(_ dt: Float) {
        if heroCue == 0 {
            // The picture is true of every iPhone, so it stays up until we know which one this is.
            if state.hasLiDAR == nil { beatAge = min(beatAge, Self.heroCues[0].at - 0.01) }
            heroHasLiDAR = state.hasLiDAR ?? false
            standsPointsClear = !heroHasLiDAR
        }
        let cues = heroHasLiDAR ? Self.heroCues : Self.trackedCues
        let before = beatAge - dt
        if before < 4.6, beatAge >= 4.6 {
            // The phone draws the path as it travels.
            phoneAt.snap(0.03)
            pathFrom = 0.03
            pathTo = 0.03
            pathShown.snap(1)
            phoneShown.target = 1
            phoneSpeed = 1.0
            phoneAt.target = 0.80
            keyViews.target = heroHasLiDAR ? 0 : 1
        }
        if beatAge > 9.5, beatAge < 14 {
            // Then eases back, clear of the balls.
            phoneSpeed = 0.7
            phoneAt.target = 0.71
        }
        if before < 5.2, beatAge >= 5.2 { filming.target = 1 }
        if before < 14.0, beatAge >= 14.0 {
            phoneShown.target = 0
            pathShown.target = 0
            keyViews.target = 0
            filming.target = 0
        }
        if !heroHasLiDAR {
            // Tracking finds more of the room as the phone moves through it.
            let found = 0.09 + 0.06 * smoothstep(4.8, 9.5, beatAge)
            pointShare += (found - pointShare) * min(dt * 6, 1)
        }
        if heroCue < cues.count, beatAge >= cues[heroCue].at {
            let cue = cues[heroCue]
            if heroHasLiDAR { pointShare = 1 }
            sweep(cue.sweep, to: cue.reading, cue.duration)
            heroCue += 1
        }
        if beatAge >= Self.heroLoop {
            beatAge -= Self.heroLoop - 0.4
            heroCue = 0
        }
    }

    // MARK: Reduce Motion

    private mutating func stepStill(_ dt: Float) {
        exposure.step(dt, 14)
        if let next = pending, abs(exposure.value - exposure.target) < 0.02 {
            state = next
            pending = nil
            flight.snap(Float(next.step.rawValue))
            composeStill()
            exposure.target = waitsForHardware ? 0 : 1
            needsRedraw()
        }
    }

    /// The first still differs between iPhones, so it fades in once we know which one this is.
    private var waitsForHardware: Bool { isStill && state.step == .welcome && state.hasLiDAR == nil }

    /// One composed frame per beat: the readings side by side, the whole recording, the lens.
    private mutating func composeStill() {
        fronts.removeAll(keepingCapacity: true)
        standsPointsClear = false
        pathFrom = 0
        clock = 2.2
        filming.snap(0)
        frontView.snap(0)
        frontDepth.snap(0)
        focus.snap(0)
        sound.snap(0)
        pathShown.snap(0)
        keyViews.snap(0)
        phoneShown.snap(0)
        switch state.step {
        case .welcome:
            var cuts = [(Self.points, Float(41.35)), (Self.depth, 40.45), (Self.picture, 39.35)]
            base = Self.mesh
            if state.hasLiDAR != true {
                cuts = [(Self.tracked, 40.85), (Self.picture, 39.7)]
                base = Self.solved
                pointShare = 0.15
                standsPointsClear = true
                keyViews.snap(1)
            }
            for (reading, cut) in cuts {
                var front = Front()
                front.origin = SIMD3(-40 * 0.79, 1, 40 * 0.61)
                front.from = cut
                front.to = cut
                front.reading = reading
                fronts.append(front)
            }
            phoneAt.snap(0.86)
            pathTo = 0.97
            pathShown.snap(1)
            phoneShown.snap(1)
        case .records:
            base = state.hasLiDAR == true && state.layers.contains(.depth) ? Self.depth : Self.bare
            phoneAt.snap(Self.recordingRest)
            phoneShown.snap(1)
            pathTo = Self.recordingRest
            if state.layers.contains(.cameras) { filming.snap(1); frontView.snap(1) }
            if state.layers.contains(.frontDepth) { frontDepth.snap(1) }
            if state.layers.contains(.motion) {
                pathShown.snap(1)
                if state.hasLiDAR != true { pointShare = 0.16; base = Self.sparse }
            }
            if state.layers.contains(.sound) { sound.snap(1) }
            if state.layers.contains(.lens) { focus.snap(1) }
        case .permissions:
            base = Self.picture
            phoneAt.snap(Self.filmingSpot)
            sound.snap(1)
        }
    }

    // MARK: Looking around

    private static let lookLimit = SIMD2<Float>(0.50, 0.22)

    mutating func beginDrag() {
        isDragging = true
        lookVelocity = .zero
        dragStart = look
    }

    private var dragStart = SIMD2<Float>.zero

    mutating func drag(by points: SIMD2<Float>) {
        let wanted = dragStart + points * SIMD2(-0.0046, 0.0034)
        // Past the limit the view follows less and less.
        let over = wanted / Self.lookLimit
        look = Self.lookLimit * SIMD2(tanh(over.x), tanh(over.y))
    }

    mutating func endDrag(velocity: SIMD2<Float>) {
        isDragging = false
        lookVelocity = simd_clamp(velocity * SIMD2(-0.0030, 0.0022), SIMD2(repeating: -2.4), SIMD2(repeating: 2.4))
    }

    private mutating func stepLook(_ dt: Float) {
        guard !isDragging else { return }
        #if DEBUG || targetEnvironment(simulator)
        if let held = state.debugLook { return look = held }
        #endif
        // Carries the flick on, then comes back without bouncing.
        let omega: Float = 2.6
        let k = (lookVelocity + omega * look) * dt
        let decay = exp(-omega * dt)
        look = (look + k) * decay
        lookVelocity = (lookVelocity - omega * k) * decay
    }

    // MARK: Where we look from

    private mutating func updatePose(size: CGSize, path: OnboardingCameraPath) {
        let at = min(max(flight.value, 0), 2)
        let i = min(Int(at), 1)
        let t = at - Float(i)
        let a = restPose(i, size: size, path: path), b = restPose(i + 1, size: size, path: path)
        var next = OnboardingPose.blend(a, b, t)

        // A slow drift keeps the drawing alive; it and the hand matter less once we are behind the lens.
        let give: Float = isStill ? 0 : 1 - 0.62 * smoothstep(1, 2, at)
        let settle = 0.10 * exp(-clock * 0.9)
        let yaw = give * (look.x + tilt.x * 0.34 + 0.055 * sin(clock * 0.31) + settle)
        let pitch = give * (look.y + tilt.y * 0.22 + 0.016 * sin(clock * 0.23 + 1))
        next.orbit(yaw: yaw, pitch: pitch)
        pose = next

        let ea = edges[i] > 0 ? edges[i] : edges[i + 1]
        let eb = edges[i + 1] > 0 ? edges[i + 1] : ea
        let edge = ea + (eb - ea) * t
        textEdge = textEdge == 0 || isStill ? edge : textEdge + (edge - textEdge) * 0.25
    }

    private func restPose(_ i: Int, size: CGSize, path: OnboardingCameraPath) -> OnboardingPose {
        let known = stages[i].height > 1 ? stages[i] : (stages.first { $0.height > 1 } ?? CGRect(origin: .zero, size: size))
        let centre = SIMD2(Float(known.midX), Float(known.midY))
        let w = Float(known.width), h = Float(known.height)
        switch i {
        case 0:
            return OnboardingPose(
                target: SIMD3(-0.10, 1.34, -0.25), azimuth: 0.64, elevation: 0.10, distance: 4.05,
                focal: max(h / 2 / 0.60, w / 2 / 0.60), centre: centre
            )
        case 1:
            return OnboardingPose(
                target: SIMD3(0.14, 0.98, 0.0), azimuth: 0.70, elevation: 0.40, distance: 6.6,
                focal: min(h / 2 / 0.235, w / 2 / 0.30), centre: centre
            )
        default:
            let eye = path.position(Self.filmingSpot)
            let radius = irisRadius(known)
            return OnboardingPose(eye: eye, target: OnboardingCameraPath.subject, focal: radius / 0.33, centre: centre)
        }
    }

    // MARK: The shutter

    private func irisRadius(_ stage: CGRect) -> Float {
        Float(min(stage.width * 0.36, (stage.height - 56) * 0.5))
    }

    private mutating func updateIris(_ dt: Float, size: CGSize) {
        let stage = stages[2].height > 1 ? stages[2] : stages[max(state.step.rawValue, 0)]
        let ring = irisRadius(stage)
        let screen = Float(hypot(size.width, size.height))
        let home = SIMD2(Float(stage.midX), Float(stage.midY))
        let held = ring * (0.70 + 0.016 * sin(clock * 1.3))

        // The blades come in as we reach the lens.
        let arrive = smoothstep(1.18, 1.98, flight.value)
        var next = OnboardingIris()
        next.centre = home
        next.ring = ring * (1 + 1.5 * (1 - arrive))
        next.opening = arrive <= 0 ? screen : held + (screen * 0.75 - held) * pow(1 - arrive, 2.2)
        next.turn = (next.opening / ring) * 0.55
        next.rings = arrive * arrive
        next.sound = sound.value * arrive * (isStill ? 0.75 : 1)
        next.edge = 0.95 * arrive

        if state.step == .permissions, beatAge < 1.2, flight.velocity == 0, flight.value == 2, !isStill, shutter == .idle {
            // Shown on its own: the lens opens from closed.
            let open = 1 - pow(1 - min(max((beatAge - 0.15) / 0.9, 0), 1), 4)
            next.opening = held * open
            next.turn = (next.opening / ring) * 0.55
        }

        switch shutter {
        case .idle:
            break
        case .closing:
            shutterAge += dt
            let t = min(shutterAge / 0.34, 1)
            let shut = t * t * (3 - 2 * t)
            next.opening = heldOpening * (1 - shut)
            next.turn = (next.opening / ring) * 0.55 - 0.25 * shut
            next.centre = simd_mix(home, SIMD2(Float(size.width) / 2, Float(size.height) * 0.45), SIMD2(repeating: shut))
            next.ring = ring * (1 + 0.12 * shut)
            next.sound *= 1 - shut
            if shutterAge > 0.42 {
                shutter = .shut
                shutterAge = 0
            }
        case .shut, .opening, .done:
            shutterAge += dt
            // Waits for the camera, but not for long: the viewfinder can say what is wrong itself.
            if shutter == .shut, (isCameraLive && shutterAge > 0.12) || shutterAge > 1.5 {
                shutter = .opening
                shutterAge = 0
            }
            let t = shutter == .shut ? 0 : min(shutterAge / 0.62, 1)
            let open = t * t * (3 - 2 * t) * 0.35 + (1 - pow(1 - t, 3)) * 0.65
            next.centre = SIMD2(Float(size.width) / 2, Float(size.height) * 0.45)
            next.opening = screen * 0.62 * open
            next.turn = -0.25 + 0.9 * open
            next.ring = max(ring * 1.12, next.opening * 1.2)
            next.rings = max(0, 1 - t * 4)
            next.sound = 0
            next.edge = 0.95 * (1 - t)
            if t >= 1 { shutter = .done }
        }
        next.isVisible = next.opening < screen * 0.74
        iris = next
    }
}

struct OnboardingIris {
    var centre = SIMD2<Float>.zero
    var opening: Float = 0
    var ring: Float = 1
    var turn: Float = 0
    var rings: Float = 0
    var sound: Float = 0
    var edge: Float = 0
    var isVisible = false
}

private func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = min(max((x - a) / (b - a), 0), 1)
    return t * t * (3 - 2 * t)
}

// MARK: - Pose

/// Where the scene is seen from, and where on screen its subject lands.
struct OnboardingPose {
    var eye = SIMD3<Float>(0, 1, 5)
    var target = SIMD3<Float>(0, 1, 0)
    /// Points on screen per unit of tangent.
    var focal: Float = 400
    /// Points.
    var centre = SIMD2<Float>.zero

    init() {}

    init(eye: SIMD3<Float>, target: SIMD3<Float>, focal: Float, centre: SIMD2<Float>) {
        self.eye = eye
        self.target = target
        self.focal = focal
        self.centre = centre
    }

    init(target: SIMD3<Float>, azimuth: Float, elevation: Float, distance: Float, focal: Float, centre: SIMD2<Float>) {
        let flat = cos(elevation)
        eye = target + distance * SIMD3(flat * sin(azimuth), sin(elevation), flat * cos(azimuth))
        self.target = target
        self.focal = focal
        self.centre = centre
    }

    static func blend(_ a: OnboardingPose, _ b: OnboardingPose, _ t: Float) -> OnboardingPose {
        if t <= 0 { return a }
        if t >= 1 { return b }
        let k = SIMD3<Float>(repeating: t)
        return OnboardingPose(
            eye: simd_mix(a.eye, b.eye, k),
            target: simd_mix(a.target, b.target, k),
            focal: exp(log(a.focal) + (log(b.focal) - log(a.focal)) * t),
            centre: simd_mix(a.centre, b.centre, SIMD2(repeating: t))
        )
    }

    mutating func orbit(yaw: Float, pitch: Float) {
        let arm = eye - target
        let distance = simd_length(arm)
        let azimuth = atan2(arm.x, arm.z) + yaw
        let elevation = min(max(asin(arm.y / distance) + pitch, 0.02), 1.2)
        let flat = cos(elevation)
        eye = target + distance * SIMD3(flat * sin(azimuth), sin(elevation), flat * cos(azimuth))
    }

    func viewProjection(size: CGSize) -> simd_float4x4 {
        let w = Float(size.width), h = Float(size.height)
        let near: Float = 0.06, far: Float = 40
        let x = 2 * focal / w, y = 2 * focal / h
        let cx = centre.x / w * 2 - 1, cy = 1 - centre.y / h * 2
        let projection = simd_float4x4(
            SIMD4(x, 0, 0, 0),
            SIMD4(0, y, 0, 0),
            SIMD4(-cx, -cy, far / (near - far), -1),
            SIMD4(0, 0, near * far / (near - far), 0)
        )
        return projection * Self.placement(at: eye, facing: target).inverse
    }

    /// Right, up and back axes for something at `position` looking at `point`.
    static func placement(at position: SIMD3<Float>, facing point: SIMD3<Float>) -> simd_float4x4 {
        let back = simd_normalize(position - point)
        let right = simd_normalize(simd_cross(SIMD3(0, 1, 0), back))
        let up = simd_cross(back, right)
        return simd_float4x4(SIMD4(right, 0), SIMD4(up, 0), SIMD4(back, 0), SIMD4(position, 1))
    }
}

// MARK: - Renderer

private struct FrameUniforms {
    var viewProj = matrix_identity_float4x4
    var phoneProj = matrix_identity_float4x4
    var eye = SIMD4<Float>.zero
    var phone = SIMD4<Float>.zero
    var viewport = SIMD4<Float>.zero
    var veil = SIMD4<Float>.zero
    var base = SIMD4<Float>.zero
    var frontPlace = (SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero)
    var frontReading = (SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero, SIMD4<Float>.zero)
    var points = SIMD4<Float>.zero
    var marks = SIMD4<Float>.zero
}

private struct LineUniforms {
    var model = matrix_identity_float4x4
    var tint = SIMD4<Float>.zero
    var trim = SIMD4<Float>.zero
    var lens = SIMD4<Float>.zero
    var groupsA = SIMD4<Float>.zero
    var groupsB = SIMD4<Float>.zero
}

private struct IrisUniforms {
    var place = SIMD4<Float>.zero
    var look = SIMD4<Float>.zero
}

/// Seven draws at most: surfaces, points, set edges, path, phone body, phone lines, shutter.
/// Without LiDAR the first beat adds a small one for each view left along the path.
private final class OnboardingRenderer: @unchecked Sendable {
    let room = OnboardingRoom()

    private let queue: MTLCommandQueue
    private let surfacePipeline: MTLRenderPipelineState
    private let bodyPipeline: MTLRenderPipelineState
    private let edgePipeline: MTLRenderPipelineState
    private let linePipeline: MTLRenderPipelineState
    private let pointPipeline: MTLRenderPipelineState
    private let irisPipeline: MTLRenderPipelineState
    private let depthWrite: MTLDepthStencilState
    private let depthRead: MTLDepthStencilState
    private let depthOff: MTLDepthStencilState
    private let surfaces: MTLBuffer
    private let points: MTLBuffer
    private let edges: MTLBuffer
    private let path: MTLBuffer
    private let phone: MTLBuffer
    /// Where the path has its keys, and which of the phone's lines are its view.
    private let keys: [OnboardingLine]
    private let viewLines: Range<Int>

    init?(device: MTLDevice, colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) {
        guard let queue = device.makeCommandQueue(), let library = device.makeDefaultLibrary() else { return nil }

        func pipeline(_ vertex: String, _ fragment: String, blended: Bool = true) -> MTLRenderPipelineState? {
            let d = MTLRenderPipelineDescriptor()
            d.label = fragment
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            guard d.vertexFunction != nil, d.fragmentFunction != nil else { return nil }
            d.rasterSampleCount = sampleCount
            d.depthAttachmentPixelFormat = depthFormat
            let color = d.colorAttachments[0]!
            color.pixelFormat = colorFormat
            if blended {
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .one
                color.sourceAlphaBlendFactor = .one
                color.destinationRGBBlendFactor = .oneMinusSourceAlpha
                color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try? device.makeRenderPipelineState(descriptor: d)
        }
        func depth(_ compare: MTLCompareFunction, writes: Bool) -> MTLDepthStencilState? {
            let d = MTLDepthStencilDescriptor()
            d.depthCompareFunction = compare
            d.isDepthWriteEnabled = writes
            return device.makeDepthStencilState(descriptor: d)
        }
        func buffer<T>(_ items: [T]) -> MTLBuffer? {
            items.withUnsafeBytes { raw in
                raw.baseAddress.flatMap { device.makeBuffer(bytes: $0, length: raw.count, options: .storageModeShared) }
            }
        }

        guard
            let surfacePipeline = pipeline("onb_surface_vertex", "onb_surface_fragment", blended: false),
            let bodyPipeline = pipeline("onb_body_vertex", "onb_body_fragment", blended: false),
            let edgePipeline = pipeline("onb_line_vertex", "onb_edge_fragment"),
            let linePipeline = pipeline("onb_line_vertex", "onb_line_fragment"),
            let pointPipeline = pipeline("onb_point_vertex", "onb_point_fragment"),
            let irisPipeline = pipeline("onb_iris_vertex", "onb_iris_fragment"),
            let depthWrite = depth(.less, writes: true),
            let depthRead = depth(.lessEqual, writes: false),
            let depthOff = depth(.always, writes: false),
            let surfaces = buffer(room.surfaces),
            let points = buffer(room.points),
            let edges = buffer(room.edges),
            let path = buffer(room.path),
            let phone = buffer(room.phone)
        else { return nil }

        self.queue = queue
        self.surfacePipeline = surfacePipeline
        self.bodyPipeline = bodyPipeline
        self.edgePipeline = edgePipeline
        self.linePipeline = linePipeline
        self.pointPipeline = pointPipeline
        self.irisPipeline = irisPipeline
        self.depthWrite = depthWrite
        self.depthRead = depthRead
        self.depthOff = depthOff
        self.surfaces = surfaces
        self.points = points
        self.edges = edges
        self.path = path
        self.phone = phone
        keys = room.path.filter { $0.start == $0.end && $0.width > 1 }
        let first = room.phone.firstIndex { $0.group == 1 } ?? 0
        viewLines = first..<(room.phone[first...].firstIndex { $0.group != 1 } ?? first)
    }

    private static let lens = SIMD2<Float>(0.27, 0.46)
    private static let bodyScale: Float = 1.85

    @MainActor
    func render(_ scene: OnboardingDirector, in view: MTKView) {
        guard
            UIApplication.shared.applicationState != .background,
            let pass = view.currentRenderPassDescriptor,
            let drawable = view.currentDrawable,
            let commands = queue.makeCommandBuffer(),
            let encoder = commands.makeRenderCommandEncoder(descriptor: pass)
        else { return }

        let size = view.bounds.size
        let scale = Float(view.drawableSize.width / size.width)
        var frame = frameUniforms(scene, in: view, scale: scale)
        encoder.setVertexBytes(&frame, length: MemoryLayout<FrameUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&frame, length: MemoryLayout<FrameUniforms>.stride, index: 1)

        if !scene.hasShut {
            // Behind the lens only the opening shows the set, so only the opening is shaded.
            if scene.iris.isVisible, let hole = openingRect(scene.iris, scale: scale, drawable: view.drawableSize) {
                encoder.setScissorRect(hole)
            }
            drawSet(scene, frame: &frame, encoder: encoder)
            encoder.setScissorRect(MTLScissorRect(
                x: 0, y: 0, width: Int(view.drawableSize.width), height: Int(view.drawableSize.height)
            ))
        }
        if scene.iris.isVisible || scene.hasShut {
            let iris = scene.iris
            var uniforms = IrisUniforms(
                place: SIMD4(iris.centre.x * scale, iris.centre.y * scale, iris.opening * scale, iris.ring * scale),
                look: SIMD4(iris.turn, iris.rings, iris.sound, iris.edge)
            )
            encoder.setRenderPipelineState(irisPipeline)
            encoder.setDepthStencilState(depthOff)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<IrisUniforms>.stride, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        AppForegroundGate.withForegroundCommit {
            commands.present(drawable)
            commands.commit()
        }
    }

    private func openingRect(_ iris: OnboardingIris, scale: Float, drawable: CGSize) -> MTLScissorRect? {
        let w = Float(drawable.width), h = Float(drawable.height)
        // The corners of the nine-sided opening reach a little past its edges.
        let reach = iris.opening * 1.09 * scale + 4
        let x0 = min(max(iris.centre.x * scale - reach, 0), w - 1), x1 = min(iris.centre.x * scale + reach, w)
        let y0 = min(max(iris.centre.y * scale - reach, 0), h - 1), y1 = min(iris.centre.y * scale + reach, h)
        guard x1 - x0 >= 1, y1 - y0 >= 1 else { return nil }
        return MTLScissorRect(x: Int(x0), y: Int(y0), width: Int(x1 - x0), height: Int(y1 - y0))
    }

    @MainActor
    private func frameUniforms(
        _ scene: OnboardingDirector, in view: MTKView, scale: Float
    ) -> FrameUniforms {
        let size = view.bounds.size, drawable = view.drawableSize
        var f = FrameUniforms()
        f.viewProj = scene.pose.viewProjection(size: size)
        let placement = OnboardingPose.placement(at: scene.phonePosition, facing: OnboardingCameraPath.subject)
        let lens = simd_float4x4(
            SIMD4(1 / Self.lens.x, 0, 0, 0), SIMD4(0, 1 / Self.lens.y, 0, 0), SIMD4(0, 0, -1, -1), SIMD4(0, 0, 0, 0)
        )
        f.phoneProj = lens * placement.inverse
        f.eye = SIMD4(scene.pose.eye, scene.exposure.value)
        f.phone = SIMD4(scene.phonePosition, scene.filming.value)
        f.viewport = SIMD4(Float(drawable.width), Float(drawable.height), scale, scene.clock)
        let edge = scene.textEdge * scale
        f.veil = scene.textIsBeside
            ? SIMD4(1, 0, edge - 90 * scale, edge)
            : SIMD4(0, 1, edge - 90 * scale, edge)
        f.base = scene.base
        f.points = scene.pointShare < 0.9
            ? SIMD4(scene.pointShare, 2.2, 2.2, Float(view.safeAreaInsets.top) * scale)
            : SIMD4(scene.pointShare, 1.7, 1.4, Float(view.safeAreaInsets.top) * scale)
        if scene.standsPointsClear { f.marks.x = 1 / (scene.pose.focal * scale) }
        for (i, front) in scene.fronts.enumerated() {
            let place = SIMD4(front.origin, front.radius)
            switch i {
            case 0: f.frontPlace.0 = place; f.frontReading.0 = front.reading
            case 1: f.frontPlace.1 = place; f.frontReading.1 = front.reading
            case 2: f.frontPlace.2 = place; f.frontReading.2 = front.reading
            default: f.frontPlace.3 = place; f.frontReading.3 = front.reading
            }
        }
        return f
    }

    @MainActor
    private func drawSet(_ scene: OnboardingDirector, frame: inout FrameUniforms, encoder: MTLRenderCommandEncoder) {
        encoder.setRenderPipelineState(surfacePipeline)
        encoder.setDepthStencilState(depthWrite)
        encoder.setVertexBuffer(surfaces, offset: 0, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: room.surfaces.count)

        // The phone gives way as we come up to its lens.
        let away = simd_distance(scene.pose.eye, scene.phonePosition)
        let near = min(max((away - 0.5) / 1.1, 0), 1)
        let phoneShown = scene.phoneShown.value * near
        let pathShown = scene.pathShown.value * near

        var lines = LineUniforms()
        lines.model = OnboardingPose.placement(at: scene.phonePosition, facing: OnboardingCameraPath.subject)
        lines.trim = SIMD4(0, 0, 2, Self.bodyScale)

        if phoneShown > 0.5 {
            var box = (SIMD4(OnboardingRoom.bodyCentre, 0), SIMD4(OnboardingRoom.bodyHalf, 0))
            encoder.setRenderPipelineState(bodyPipeline)
            encoder.setVertexBytes(&lines, length: MemoryLayout<LineUniforms>.stride, index: 2)
            encoder.setVertexBytes(&box, length: MemoryLayout<SIMD4<Float>>.stride * 2, index: 3)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 36)
        }

        encoder.setDepthStencilState(depthRead)
        let readsPoints = frame.base.z > 0 || scene.fronts.contains { $0.reading.z > 0 }
        if readsPoints {
            encoder.setRenderPipelineState(pointPipeline)
            encoder.setVertexBuffer(points, offset: 0, index: 0)
            encoder.drawPrimitives(type: .point, vertexStart: 0, vertexCount: room.points.count)
        }

        var set = LineUniforms()
        set.tint = SIMD4(0.949, 0.949, 0.937, 1)
        encoder.setRenderPipelineState(edgePipeline)
        draw(edges, count: room.edges.count, &set, encoder)

        encoder.setRenderPipelineState(linePipeline)
        if pathShown > 0.01 {
            var red = LineUniforms()
            red.tint = SIMD4(1, 0.271, 0.227, pathShown)
            red.trim = SIMD4(scene.pathFrom, scene.pathTo, 1, 1)
            draw(path, count: room.path.count, &red, encoder)
        }
        if scene.keyViews.value > 0.01 { drawKeyViews(scene, encoder) }
        if phoneShown > 0.01 {
            lines.tint = SIMD4(0.949, 0.949, 0.937, phoneShown)
            let reach = simd_distance(scene.phonePosition, OnboardingCameraPath.subject)
            lines.lens = SIMD4(Self.lens.x, Self.lens.y, 0.46, reach - 0.14)
            lines.groupsA = SIMD4(1, scene.filming.value, scene.frontView.value, scene.frontDepth.value)
            lines.groupsB = SIMD4(scene.focus.value, scene.sound.value, scene.filming.value, 0)
            draw(phone, count: room.phone.count, &lines, encoder)
        }
    }

    /// Where the camera was and which way it looked, at each key the phone has passed.
    @MainActor
    private func drawKeyViews(_ scene: OnboardingDirector, _ encoder: MTLRenderCommandEncoder) {
        for key in keys {
            // Opens once the phone is clear of the key, and gives way when the phone comes back to it.
            let open = smoothstep(0.03, 0.10, scene.pathTo - key.start)
                * smoothstep(0.04, 0.10, abs(scene.phoneAt.value - key.start))
            guard open > 0.01 else { continue }
            var style = LineUniforms()
            style.model = OnboardingPose.placement(at: SIMD3(key.ax, key.ay, key.az), facing: OnboardingCameraPath.subject)
            style.tint = SIMD4(1, 0.271, 0.227, scene.keyViews.value)
            style.trim = SIMD4(1, 0, 2, 1)
            style.lens = SIMD4(Self.lens.x, Self.lens.y, 0.24 * open, 0)
            style.groupsA = SIMD4(0, open, 0, 0)
            draw(phone, from: viewLines.lowerBound, count: viewLines.count, &style, encoder)
        }
    }

    private func draw(
        _ buffer: MTLBuffer, from first: Int = 0, count: Int, _ style: inout LineUniforms, _ encoder: MTLRenderCommandEncoder
    ) {
        encoder.setVertexBuffer(buffer, offset: first * MemoryLayout<OnboardingLine>.stride, index: 0)
        encoder.setVertexBytes(&style, length: MemoryLayout<LineUniforms>.stride, index: 2)
        encoder.setFragmentBytes(&style, length: MemoryLayout<LineUniforms>.stride, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count)
    }
}

// MARK: - Without Metal

/// The same set as a plain line drawing, for the rare phone state where Metal cannot start.
private struct OnboardingStillDrawing: View {
    let state: OnboardingSceneState

    private static let room = OnboardingRoom()

    var body: some View {
        Canvas { context, size in
            guard state.stage.height > 1, size.width > 1 else { return }
            let pose = OnboardingPose(
                target: SIMD3(0.02, 1.2, 0), azimuth: 0.68, elevation: 0.30, distance: 6.4,
                focal: Float(min(state.stage.height / 0.66, state.stage.width / 0.62)),
                centre: SIMD2(Float(state.stage.midX), Float(state.stage.midY))
            )
            let matrix = pose.viewProjection(size: size)
            func project(_ x: Float, _ y: Float, _ z: Float) -> CGPoint? {
                let c = matrix * SIMD4(x, y, z, 1)
                guard c.w > 0.1 else { return nil }
                return CGPoint(
                    x: (CGFloat(c.x / c.w) * 0.5 + 0.5) * size.width,
                    y: (0.5 - CGFloat(c.y / c.w) * 0.5) * size.height
                )
            }
            func stroke(_ lines: [OnboardingLine], _ color: Color, _ strength: Double) {
                for line in lines where line.start != line.end || line.group == 0 {
                    guard let a = project(line.ax, line.ay, line.az), let b = project(line.bx, line.by, line.bz) else { continue }
                    var path = Path()
                    path.move(to: a)
                    path.addLine(to: b)
                    context.stroke(path, with: .color(color.opacity(Double(line.alpha) * strength)), lineWidth: CGFloat(line.width))
                }
            }
            stroke(Self.room.edges, WT.ink, 0.6)
            stroke(Self.room.path, WT.tally, 1)
        }
        .mask {
            LinearGradient(colors: [.black, .clear], startPoint: .center, endPoint: .bottom)
        }
        .background(Color.black)
    }
}