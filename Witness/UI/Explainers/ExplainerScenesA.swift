import SwiftUI

// MARK: - Lock for VFX

extension ExplainerScene {
    /// Two cameras make the same pan past a window. The automatic one keeps changing its mind about
    /// brightness; the locked one does not. The strip under each is its brightness over the last loop.
    static let vfxLock = ExplainerScene(seconds: 8, still: .phase(0.55)) { stage, phase in
        let pan = LockPan.position.value(phase)
        let size = CGSize(width: 156, height: 74)
        for isLocked in [false, true] {
            let x: CGFloat = isLocked ? 188 : 16, y = ExplainerStage.labelY
            let light = { (phase: Double) in isLocked ? 1 : LockPan.autoLight(at: phase) }
            stage.picture(CGRect(origin: CGPoint(x: x, y: ExplainerStage.pictureRow.lowerBound), size: size)) { picture in
                LockPan.drawRoom(picture, size: size, pan: pan, light: light(phase))
            }
            stage.label(isLocked ? "Locked" : "Auto", at: CGPoint(x: x, y: y), Ink.line)

            let strip = CGRect(x: x + 54, y: y - 8, width: size.width - 54 - 2.5, height: 16)
            let level = { (phase: Double) in isLocked ? 0.5 : light(phase) - 0.15 }
            stage.plot(strip, .line, Ink.line.opacity(0.6), steps: isLocked ? 1 : 80) { level(phase - 1 + $0) }
            stage.dot(CGPoint(x: strip.maxX, y: strip.maxY - strip.height * level(phase)), radius: 2.5, Ink.camera)
        }
    }
}

private enum LockPan {
    static let position = ExplainerTrack((0, 0), (0.1, 0), (0.4, 1), (0.58, 1), (0.9, 0), (1, 0))
    private static let travel: CGFloat = 96
    private static let window = CGRect(x: 172, y: 11, width: 66, height: 37)

    static func drawRoom(_ stage: ExplainerStage, size: CGSize, pan: Double, light: Double) {
        let skirting: CGFloat = 60
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19, light: light))
        let room = stage.moved(x: -travel * pan)
        room.dots(CGRect(x: 0, y: 1, width: size.width + travel, height: 56), Ink.tone(0.46, light: light))
        room.solid(Path(CGRect(x: -10, y: skirting, width: size.width + travel + 20, height: 40)), 0.11, edge: 0.6, light: light)

        room.solid(Path(CGRect(x: 26, y: 16, width: 36, height: 26)), 0.26, light: light)
        room.solid(Path(CGRect(x: 30, y: 20, width: 28, height: 18)), 0.13, edge: 0.5, light: light)
        room.window(window, light: light)
        room.person(base: CGPoint(x: 122, y: size.height), height: 60, light: light)
    }

    /// Auto exposure as a slightly nervous spring: it chases how much window is in frame and overshoots.
    static func autoLight(at phase: Double) -> Double {
        let wrapped = phase - phase.rounded(.down)
        let position = wrapped * Double(samples.count)
        let index = Int(position) % samples.count
        return ExplainerEase.mix(samples[index], samples[(index + 1) % samples.count], position - position.rounded(.down))
    }

    private static let samples: [Double] = {
        let count = 400, step = 8.0 / Double(count), stiffness = 4.6, damping = 0.3
        var value = 1.0, speed = 0.0
        var table = [Double](repeating: 1, count: count)
        for index in 0..<(count * 4) {
            let left = travel * position.value(Double(index % count) / Double(count))
            let covered = max(0, min(window.maxX, left + 156) - window.minX) / window.width
            let target = 1 - 0.62 * covered
            speed += (stiffness * stiffness * (target - value) - 2 * damping * stiffness * speed) * step
            value += speed * step
            table[index % count] = value
        }
        return table
    }()
}

// MARK: - Shutter

extension ExplainerScene {
    /// A ball crosses four frames. While the hand is inside the open wedge the frame is recording, so the
    /// ball smears for exactly that share of the way to the next frame.
    static let shutter = ExplainerScene(seconds: 12, still: .drawing(BallExposure.drawStill)) { stage, phase in
        let angle = BallExposure.angle.value(phase)
        let share = angle / 360
        let act = phase * 3
        let clock = (act - act.rounded(.down)) * BallExposure.framesPerAct
        let ball = clock - BallExposure.firstFrame

        let dial = CGPoint(x: 52, y: 51)
        stage.dial(dial, radius: 34, open: .degrees(angle))
        let turn = clock - clock.rounded(.down)
        let tip = dial.stepped(34, toward: .degrees(turn * 360))
        stage.line(dial, tip)
        stage.dot(tip, radius: 3, turn < share ? Ink.camera : Ink.quiet)
        stage.label("\(Int(angle.rounded()))°", at: CGPoint(x: dial.x, y: ExplainerStage.labelY), anchor: .center, style: .value, Ink.line)

        for frame in 0..<BallExposure.frames {
            let start = Double(frame)
            stage.stroke(BallExposure.track(from: start, to: start + share), .hair, Ink.guide)
            let last = 1 - ExplainerEase.ramp(ball, (start - 0.95)...(start - 0.25))
            BallExposure.expose(stage.faded(last), from: start, share: share, until: 1)
            BallExposure.expose(stage, from: start, share: share, until: ball - start)
        }
        BallExposure.drawFrames(stage, recording: ball)

        let visible = ExplainerEase.ramp(ball, -0.75 ... -0.25) * (1 - ExplainerEase.ramp(ball, 4.1...4.6))
        stage.faded(visible).stroke(Path(ellipseIn: CGRect(center: BallExposure.thrown(ball), radius: BallExposure.radius)))
    }
}

private enum BallExposure {
    static let frames = 4
    static let framesPerAct = 8.0
    static let firstFrame = 1.0
    static let radius: CGFloat = 9
    static let angle = ExplainerTrack((0, 45), (0.265, 45), (0.333, 180), (0.598, 180), (0.667, 360), (0.932, 360), (1, 45))

    private static let left: CGFloat = 130
    private static let pitch: CGFloat = 51

    /// Where the ball is at a time counted in frames: level speed across, a throw's arc up and down.
    static func thrown(_ time: Double) -> CGPoint {
        let across = (time - 2) / 2
        return CGPoint(x: left + pitch * time, y: 30 + 40 * across * across)
    }

    /// The mark the ball leaves in one frame: as long as the shutter was open, and fainter the further its
    /// light is spread. The ends fall away in flat steps.
    static func expose(
        _ stage: ExplainerStage, from start: Double, share: Double, until elapsed: Double,
        path: (Double) -> CGPoint = thrown
    ) {
        let open = min(elapsed, share)
        guard open > 0 else { return }
        let steps = 4
        let strength = 0.38 + 0.56 * pow(1 - share, 1.6)
        let ink = Ink.line.opacity(1 - pow(1 - strength, 1 / Double(steps)))
        let fade = min(open * 0.4, 2 * radius / pitch)
        for step in 0..<steps {
            let inset = fade * Double(step) / Double(steps)
            stage.fill(track(from: start + inset, to: start + open - inset, path: path), ink)
        }
    }

    /// The outline of the ball swept from one time to another.
    static func track(from start: Double, to end: Double, path: (Double) -> CGPoint = thrown) -> Path {
        let steps = 10
        let points = (0...steps).map { path(start + (end - start) * Double($0) / Double(steps)) }
        let headings = (0...steps).map { index -> Double in
            let a = path(start + (end - start) * Double(index) / Double(steps) - 0.01)
            let b = path(start + (end - start) * Double(index) / Double(steps) + 0.01)
            return atan2(b.y - a.y, b.x - a.x)
        }
        return Path { p in
            for index in 0...steps {
                let side = headings[index] - .pi / 2
                let point = CGPoint(x: points[index].x + radius * cos(side), y: points[index].y + radius * sin(side))
                index == 0 ? p.move(to: point) : p.addLine(to: point)
            }
            p.addArc(
                center: points[steps], radius: radius,
                startAngle: .radians(headings[steps] - .pi / 2), endAngle: .radians(headings[steps] + .pi / 2), clockwise: false
            )
            for index in (0...steps).reversed() {
                let side = headings[index] + .pi / 2
                p.addLine(to: CGPoint(x: points[index].x + radius * cos(side), y: points[index].y + radius * sin(side)))
            }
            p.addArc(
                center: points[0], radius: radius,
                startAngle: .radians(headings[0] + .pi / 2), endAngle: .radians(headings[0] + .pi * 1.5), clockwise: false
            )
            p.closeSubpath()
        }
    }

    static func drawFrames(_ stage: ExplainerStage, recording ball: Double) {
        let y = ExplainerStage.labelY
        stage.label("Frame", at: CGPoint(x: left - 9, y: y), anchor: .trailing)
        for frame in 0..<frames {
            let isRecording = ball >= Double(frame) && ball < Double(frame + 1)
            let x = left + pitch * (Double(frame) + 0.5)
            stage.label("\(frame + 1)", at: CGPoint(x: x, y: y), anchor: .center, isRecording ? Ink.line : Ink.quiet)
        }
        for edge in 0...frames {
            let x = stage.snap(left + pitch * CGFloat(edge), .hair)
            stage.line(CGPoint(x: x, y: y - 4), CGPoint(x: x, y: y + 4), .hair, Ink.guide)
        }
    }

    /// The three angles side by side, each under the mark it leaves.
    static func drawStill(_ stage: ExplainerStage) {
        for (index, angle) in [45.0, 180, 360].enumerated() {
            let share = angle / 360, middle = 68 + CGFloat(index) * 112
            let level = { (time: Double) in CGPoint(x: middle + pitch * (time - share / 2), y: 28) }
            expose(stage, from: 0, share: share, until: 1, path: level)
            stage.stroke(track(from: 0, to: share, path: level), .hair, Ink.line.opacity(0.4))
            stage.dial(CGPoint(x: middle, y: 67), radius: 20, open: .degrees(angle), ticks: false)
            stage.label("\(Int(angle))°", at: CGPoint(x: middle, y: ExplainerStage.labelY), anchor: .center, style: .value, Ink.line)
        }
    }
}

// MARK: - Log and looks

extension ExplainerScene {
    /// The recording on the left never changes. Its tones go through the curve in the middle, and only the
    /// picture on the screen takes on the look.
    static let logAndLooks = ExplainerScene(seconds: 9, still: .phase(0.5)) { stage, phase in
        let look = Vista.look.value(phase)
        let top = ExplainerStage.pictureRow.lowerBound, y = ExplainerStage.labelY
        let file = CGRect(x: 16, y: top, width: 118, height: 74)
        let screen = CGRect(x: 226, y: top, width: 118, height: 74)

        stage.picture(file) { Vista.draw($0, size: file.size, graded: false) }
        stage.picture(screen) { picture in
            Vista.draw(picture, size: screen.size, graded: false)
            let edge = screen.width * look
            Vista.draw(picture.clipped(to: Path(CGRect(x: 0, y: 0, width: edge, height: screen.height))), size: screen.size, graded: true)
            if look > 0, look < 1 {
                picture.line(CGPoint(x: edge, y: 0), CGPoint(x: edge, y: screen.height), .line)
            }
        }

        let graph = CGRect(x: 150, y: top + 7, width: 60, height: 60)
        stage.axes(graph)
        stage.plot(graph, .hair, Ink.guide, steps: 1, value: Vista.flatCurve)
        let curve = { (tone: Double) in ExplainerEase.mix(Vista.flatCurve(tone), Vista.lookCurve(tone), look) }
        stage.plot(graph, .bold, value: curve)
        for tone in Vista.tones {
            stage.dot(CGPoint(x: graph.minX + graph.width * tone, y: graph.maxY - graph.height * curve(tone)), radius: 2.25)
        }

        stage.dot(CGPoint(x: file.minX + 2.5, y: y), radius: 2.5, Ink.camera)
        stage.label("File", at: CGPoint(x: file.minX + 10, y: y), Ink.line)
        stage.label("Look", at: CGPoint(x: graph.midX, y: y), anchor: .center)
        stage.label("Screen", at: CGPoint(x: screen.minX, y: y), Ink.line)
    }
}

/// Evening over hills, once as a flat log recording and once graded.
private enum Vista {
    static let look = ExplainerTrack((0, 0), (0.12, 0), (0.36, 1), (0.68, 1), (0.88, 0), (1, 0))
    static let tones = [0.12, 0.34, 0.62, 0.88]

    static func flatCurve(_ tone: Double) -> Double { 0.3 + 0.4 * tone }

    static func lookCurve(_ tone: Double) -> Double {
        let bend = 1 / (1 + exp(-9 * (tone - 0.5)))
        return 0.03 + 0.94 * bend
    }

    private struct Paint {
        let sky, glow, sun, cloud, far, middle, near, cabin, lamp: Color
        let edge: Double
    }

    private static let flat = Paint(
        sky: Color(hex: 0x8E8A84), glow: Color(hex: 0x97928A), sun: Color(hex: 0xABA79F), cloud: Color(hex: 0x9F9B94),
        far: Color(hex: 0x7C7C7C), middle: Color(hex: 0x6B6D6F), near: Color(hex: 0x5B5D5F),
        cabin: Color(hex: 0x646567), lamp: Color(hex: 0xA29C92), edge: 0.12
    )
    private static let graded = Paint(
        sky: Color(hex: 0xBD8A5C), glow: Color(hex: 0xD9AC76), sun: Color(hex: 0xFFF6E4), cloud: Color(hex: 0xE6C49A),
        far: Color(hex: 0x6A6470), middle: Color(hex: 0x33404D), near: Color(hex: 0x10151B),
        cabin: Color(hex: 0x1D252D), lamp: Color(hex: 0xF5C578), edge: 0.2
    )

    static func draw(_ stage: ExplainerStage, size: CGSize, graded isGraded: Bool) {
        let paint = isGraded ? graded : flat
        stage.fill(CGRect(origin: .zero, size: size), paint.sky)
        stage.fill(CGRect(x: 0, y: 26, width: size.width, height: size.height), paint.glow)
        stage.dot(CGPoint(x: 78, y: 28), radius: 9, paint.sun)
        for (x, y, width) in [(14.0, 11.0, 34.0), (24, 14.5, 38), (84, 15, 26)] {
            stage.fill(Path(roundedRect: CGRect(x: x, y: y, width: width, height: 3.5), cornerRadius: 1.75), paint.cloud)
        }
        stage.fill(ridge([(0, 38), (18, 27), (34, 36), (52, 24), (76, 40), (96, 31), (118, 39)], size), paint.far)
        stage.fill(hill(from: 47, rise: -9, to: 43, size), paint.middle)
        let cabin = Path { p in
            p.addLines([CGPoint(x: 24, y: 66), CGPoint(x: 24, y: 48), CGPoint(x: 33, y: 41), CGPoint(x: 42, y: 48), CGPoint(x: 42, y: 66)])
            p.closeSubpath()
        }
        stage.fill(cabin, paint.cabin)
        stage.fill(CGRect(x: 30.5, y: 49, width: 5, height: 5), paint.lamp)
        stage.fill(hill(from: 57, rise: 5, to: 60, size), paint.near)
    }

    private static func ridge(_ points: [(CGFloat, CGFloat)], _ size: CGSize) -> Path {
        Path { p in
            p.move(to: CGPoint(x: 0, y: size.height))
            for (x, y) in points { p.addLine(to: CGPoint(x: x, y: y)) }
            p.addLine(to: CGPoint(x: size.width, y: size.height))
        }
    }

    private static func hill(from left: CGFloat, rise: CGFloat, to right: CGFloat, _ size: CGSize) -> Path {
        Path { p in
            p.move(to: CGPoint(x: 0, y: size.height))
            p.addLine(to: CGPoint(x: 0, y: left))
            p.addCurve(
                to: CGPoint(x: size.width, y: right),
                control1: CGPoint(x: size.width * 0.35, y: left + rise), control2: CGPoint(x: size.width * 0.7, y: right - rise)
            )
            p.addLine(to: CGPoint(x: size.width, y: size.height))
        }
    }
}

// MARK: - Both cameras

extension ExplainerScene {
    /// The phone from above, filming both ways. A pulse leaves each camera, and each picture turns into dots
    /// that are larger where things are nearer.
    static let bothCameras = bothCameras(rearDepth: true)
    /// For an iPhone that measures distance only in front: the back stays a picture.
    static let bothCamerasFrontDepth = bothCameras(rearDepth: false)

    private static func bothCameras(rearDepth: Bool) -> ExplainerScene {
        ExplainerScene(seconds: 9, still: .phase(0.298)) { stage, phase in
            let top = ExplainerStage.pictureRow.lowerBound, y = ExplainerStage.labelY
            let phone = CGPoint(x: 180, y: 51)
            let reach = 172.0
            let measured = reach * ExplainerEase.ramp(phase, 0.12...0.44)
            let cleared = reach * ExplainerEase.ramp(phase, 0.64...0.96)

            for view in DepthView.all {
                let lens = CGPoint(x: phone.x + (view.isBack ? -3.5 : 3.5), y: phone.y)
                let frame = CGRect(x: view.isBack ? 16 : 248, y: top, width: 96, height: 74)
                let inner = view.isBack ? frame.maxX : frame.minX
                stage.viewCone(from: lens, to: CGPoint(x: inner, y: frame.minY + 1), CGPoint(x: inner, y: frame.maxY - 1))

                let measures = rearDepth || !view.isBack
                let sweep = measures ? measured : 0, clear = measures ? cleared : 0
                let near = Path(ellipseIn: CGRect(center: lens, radius: clear))
                let far = Path(ellipseIn: CGRect(center: lens, radius: sweep))
                stage.picture(frame) { picture in
                    let offset = CGAffineTransform(translationX: -frame.minX, y: -frame.minY)
                    let nearHere = near.applying(offset), farHere = far.applying(offset)
                    view.draw(picture.clipped(to: nearHere), frame.size)
                    view.draw(picture.clipped(to: farHere, inverse: true), frame.size)
                    if sweep > clear {
                        view.drawDepth(picture.clipped(to: farHere).clipped(to: nearHere, inverse: true))
                    }
                }
                for pulse in [sweep, clear] where pulse > 4 && pulse < reach - 4 {
                    let cone = Path { p in
                        p.addLines([lens, CGPoint(x: inner, y: frame.minY), CGPoint(x: inner, y: frame.maxY)])
                        p.closeSubpath()
                    }
                    let ring = stage.clipped(to: Path { $0.addPath(cone); $0.addRect(frame) })
                    ring.stroke(Path(ellipseIn: CGRect(center: lens, radius: pulse)), .line)
                }

                let reading = ExplainerEase.ramp(phase, 0.2...0.29) * (1 - ExplainerEase.ramp(phase, 0.72...0.81))
                stage.label(view.isBack ? "Back" : "Front", at: CGPoint(x: frame.minX, y: y), Ink.line)
                if measures {
                    stage.faded(reading).label(view.distance, at: CGPoint(x: frame.maxX, y: y), anchor: .trailing)
                }
            }

            stage.phoneEdge(center: phone)
            stage.label("iPhone", at: CGPoint(x: phone.x, y: y), anchor: .center)
            stage.dot(CGPoint(x: phone.x - 3.5, y: phone.y), radius: 2.75, Ink.camera)
            stage.dot(CGPoint(x: phone.x + 3.5, y: phone.y), radius: 2.75, Ink.camera)
        }
    }
}

/// What one camera sees, as a picture and as distances.
private struct DepthView {
    let isBack: Bool
    let distance: String
    let draw: (ExplainerStage, CGSize) -> Void
    /// Dots grouped by brightness, built once.
    private let dots: [(path: Path, opacity: Double)]

    static let all = [back, front]

    func drawDepth(_ stage: ExplainerStage) {
        for group in dots { stage.fill(group.path, Ink.line.opacity(group.opacity)) }
    }

    private init(isBack: Bool, distance: String, draw: @escaping (ExplainerStage, CGSize) -> Void, nearness: (CGPoint) -> Double) {
        self.isBack = isBack
        self.distance = distance
        self.draw = draw
        let pitch: CGFloat = 4, groups = 5
        var paths = [Path](repeating: Path(), count: groups)
        for column in 0..<24 {
            for row in 0..<19 {
                let point = CGPoint(x: (CGFloat(column) + 0.5) * pitch, y: (CGFloat(row) + 0.25) * pitch)
                let near = min(max(nearness(point), 0), 1)
                let group = min(groups - 1, Int(near * Double(groups)))
                paths[group].addEllipse(in: CGRect(center: point, radius: 0.4 + 1.35 * near))
            }
        }
        dots = paths.enumerated().map { ($1, 0.35 + 0.6 * Double($0) / Double(groups - 1)) }
    }

    private static let ball = (center: CGPoint(x: 28, y: 37), radius: CGFloat(10))
    private static let cube = CGRect(x: 44, y: 35, width: 12, height: 12)
    private static let table = CGRect(x: 12, y: 47, width: 50, height: 5)
    private static let base = CGRect(x: 18, y: 52, width: 38, height: 30)
    private static let door = CGRect(x: 70, y: 13, width: 18, height: 41)

    private static let back = DepthView(isBack: true, distance: "2.4 m") { stage, size in
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: 50), Ink.tone(0.46))
        stage.solid(Path(CGRect(x: -2, y: 54, width: size.width + 4, height: 40)), 0.11, edge: 0.6)
        stage.solid(Path(door), 0.04)
        stage.solid(Path(base), 0.22)
        stage.solid(Path(table), 0.4)
        stage.solid(Path(cube), 0.55)
        stage.ball(ball.center, radius: ball.radius)
    } nearness: { point in
        let toBall = hypot(point.x - ball.center.x, point.y - ball.center.y) / ball.radius
        if toBall < 1 { return 0.72 + 0.28 * (1 - toBall * toBall).squareRoot() }
        if cube.contains(point) { return 0.8 }
        if table.contains(point) { return 0.7 }
        if base.contains(point) { return 0.56 }
        if door.contains(point) { return 0 }
        return point.y > 54 ? 0.24 + 0.2 * (point.y - 54) / 20 : 0.16
    }

    private static let front = DepthView(isBack: false, distance: "0.5 m") { stage, size in
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: size.height), Ink.tone(0.46))
        stage.person(base: CGPoint(x: 48, y: size.height), height: 66)
    } nearness: { point in
        let u = 66.0 / 60, x = (point.x - 48) / u, y = (point.y - 74) / u
        let head = pow(x / 10.5, 2) + pow((y + 46) / 14.5, 2)
        if head < 1 { return 0.72 + 0.28 * (1 - head).squareRoot() }
        if abs(x) < 5, y > -34, y < -20 { return 0.6 }
        let shoulders = pow(abs(x) / 27, 3) + pow(max(0, -y) / 21.5, 3)
        return shoulders < 1 ? 0.66 : 0.12
    }
}
