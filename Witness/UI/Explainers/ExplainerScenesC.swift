import simd
import SwiftUI

// MARK: - Tracking

extension ExplainerScene {
    /// The phone films a room and leaves its path behind. Played back in the edit, that path keeps an added
    /// cube on the same floor tile from every angle.
    static let tracking = ExplainerScene(seconds: 11, still: .phase(0.61)) { stage, phase in
        let y = ExplainerStage.labelY
        let camera = TrackedRoom.camera(at: TrackedRoom.travel.value(phase))
        let reset = ExplainerEase.ramp(phase, 0.03...0.09)
        let isPlayingBack = phase > 0.4
        let landing = ExplainerEase.out((phase - 0.51) / 0.08)
        let cube = (opacity: isPlayingBack ? min(1, landing * 3) : 1 - reset, lift: isPlayingBack ? 0.5 * (1 - landing) : 0)

        let isNewTrail = !isPlayingBack && reset == 1
        TrackedRoom.drawFromOutside(
            stage, camera: camera,
            trail: isNewTrail ? TrackedRoom.travel.value(phase) : 1, trailOpacity: isPlayingBack || isNewTrail ? 1 : 1 - reset, cube: cube
        )
        stage.label("Camera path", at: CGPoint(x: 16, y: y), Ink.line)

        let frame = CGRect(x: 212, y: ExplainerStage.pictureRow.lowerBound, width: 132, height: 74)
        stage.picture(frame) { TrackedRoom.drawPicture($0, size: frame.size, camera: camera, cube: cube) }
        let filming = ExplainerEase.ramp(phase, 0.07...0.11) * (1 - ExplainerEase.ramp(phase, 0.47...0.5))
        let editing = 1 - ExplainerEase.ramp(phase, 0.03...0.07) + ExplainerEase.ramp(phase, 0.5...0.53)
        stage.faded(filming).label("Filming", at: CGPoint(x: frame.minX, y: y), Ink.line)
        stage.faded(editing).label("In the edit", at: CGPoint(x: frame.minX, y: y), Ink.line)
    }
}

private enum TrackedRoom {
    static let travel = ExplainerTrack((0, 0), (0.11, 0), (0.45, 1), (0.6, 1), (0.95, 0), (1, 0))

    private static let width = -3.0...3.0
    private static let depth = 0.0...4.5
    private static let height = 2.05
    private static let tile = 0.75
    private static let table = Box(x: 1.3...2.7, y: 0...0.75, z: 3.2...4.1)
    private static let window = Panel.back(x: -1.5 ... 0.1, y: 0.8...1.65, z: depth.upperBound)
    private static let door = Panel.right(z: 0.7...1.6, y: 0...1.8, x: width.upperBound)
    private static let path: [Point3] = (0...60).map { position(at: Double($0) / 60) }

    private static func position(at travel: Double) -> Point3 {
        let a = Point3(-2.6, 1.0, 2.7), b = Point3(-3.9, 0.95, -2.9), c = Point3(1.7, 1.15, -1.3)
        let rest = 1 - travel
        return a * (rest * rest) + b * (2 * rest * travel) + c * (travel * travel)
    }

    static func camera(at travel: Double) -> SceneCamera {
        let target = Point3(0.6, 0.6, ExplainerEase.mix(1.9, 2.6, travel))
        return SceneCamera(eye: position(at: travel), target: target, focal: 104, center: CGPoint(x: 66, y: 37))
    }

    private static func cubeBox(lift: Double) -> Box {
        Box(x: 0...tile, y: lift...(tile + lift), z: (2 * tile)...(3 * tile))
    }

    // MARK: From outside

    private static let outside = SceneCamera(
        eye: Point3(-7.8, 3.9, -7.4), target: Point3(0, 0.7, 2.0), focal: 256, center: CGPoint(x: 104, y: 50)
    )

    static func drawFromOutside(
        _ stage: ExplainerStage, camera: SceneCamera, trail: Double, trailOpacity: Double, cube: (opacity: Double, lift: Double)
    ) {
        stage.stroke(floorGrid(outside), .hair, Ink.line.opacity(0.16))
        stage.stroke(walls, .hair, Ink.line.opacity(0.5))
        stage.stroke(outside.path(window), .hair, Ink.line.opacity(0.4))
        stage.stroke(outside.path(door), .hair, Ink.line.opacity(0.4))
        table.draw(stage, outside, tones: (0.16, 0.1, 0.07), edge: 0.6)
        if cube.opacity > 0 {
            cubeBox(lift: cube.lift).draw(stage.faded(cube.opacity), outside, tones: (0.96, 0.66, 0.46), edge: 0.96)
        }

        let count = max(1, Int((trail * Double(path.count - 1)).rounded(.up)))
        var points = Array(path[..<count])
        points.append(trail < 1 ? camera.eye : path[path.count - 1])
        stage.faded(trailOpacity).stroke(outside.path(points, closed: false), .bold, Ink.camera)
        camera.drawFrustum(stage, seenBy: outside, length: 0.95)
    }

    private static let walls: Path = {
        let (l, r, f, b, h) = (width.lowerBound, width.upperBound, depth.lowerBound, depth.upperBound, height)
        var path = outside.path([Point3(l, 0, b), Point3(l, h, b), Point3(r, h, b), Point3(r, 0, b)])
        path.addPath(outside.path([Point3(r, 0, b), Point3(r, h, b), Point3(r, h, f), Point3(r, 0, f)]))
        path.addPath(outside.path([Point3(r, 0, f), Point3(l, 0, f), Point3(l, 0, b)], closed: false))
        return path
    }()

    private static func floorGrid(_ camera: SceneCamera) -> Path {
        var grid = Path()
        for x in stride(from: width.lowerBound, through: width.upperBound, by: tile) {
            grid.addPath(camera.path([Point3(x, 0, depth.lowerBound), Point3(x, 0, depth.upperBound)], closed: false))
        }
        for z in stride(from: depth.lowerBound, through: depth.upperBound, by: tile) {
            grid.addPath(camera.path([Point3(width.lowerBound, 0, z), Point3(width.upperBound, 0, z)], closed: false))
        }
        return grid
    }

    // MARK: Through the camera

    static func drawPicture(_ stage: ExplainerStage, size: CGSize, camera: SceneCamera, cube: (opacity: Double, lift: Double)) {
        let (l, r, f, b, h) = (width.lowerBound, width.upperBound, depth.lowerBound - 8, depth.upperBound, 4.0)
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.2))
        stage.fill(camera.path([Point3(l, 0, f), Point3(l, h, f), Point3(l, h, b), Point3(l, 0, b)]), Ink.tone(0.16))
        stage.fill(camera.path([Point3(r, 0, f), Point3(r, h, f), Point3(r, h, b), Point3(r, 0, b)]), Ink.tone(0.16))
        stage.fill(camera.path([Point3(l, 0, f), Point3(r, 0, f), Point3(r, 0, b), Point3(l, 0, b)]), Ink.tone(0.11))
        stage.stroke(floorGrid(camera), .hair, Ink.tone(0.3))
        stage.stroke(camera.path([Point3(l, 0, f), Point3(l, 0, b), Point3(r, 0, b), Point3(r, 0, f)], closed: false), .hair, Ink.tone(0.6))
        stage.stroke(camera.path([Point3(l, 0, b), Point3(l, h, b)], closed: false), .hair, Ink.tone(0.45))
        stage.stroke(camera.path([Point3(r, 0, b), Point3(r, h, b)], closed: false), .hair, Ink.tone(0.45))

        stage.solid(camera.path(door), 0.05)
        stage.solid(camera.path(window), 0.22)
        for column in 0..<3 {
            for row in 0..<2 {
                let pane = Panel.inset(window, across: (0.05 + 0.31 * Double(column))...(0.33 + 0.31 * Double(column)), up: (0.08 + 0.44 * Double(row))...(0.48 + 0.44 * Double(row)))
                stage.fill(camera.path(pane), Ink.tone(0.96))
            }
        }

        table.draw(stage, camera, tones: (0.4, 0.26, 0.2), edge: 0.8)
        if cube.opacity > 0 {
            cubeBox(lift: cube.lift).draw(stage.faded(cube.opacity), camera, tones: (0.96, 0.7, 0.5), edge: 0.96)
        }
    }
}

// MARK: - HDRI

extension ExplainerScene {
    /// The phone turns once on the spot and the room lands on the inside of a sphere. The sphere unrolls into
    /// one wide picture, and that picture is what an added ball reflects.
    static let hdri = ExplainerScene(seconds: 11, still: .phase(0.9)) { stage, phase in
        let y = ExplainerStage.labelY
        let sphere = CGPoint(x: 49, y: 51), strip = CGPoint(x: 180, y: 51), ball = CGPoint(x: 311, y: 51)
        let isFresh = phase > 0.1
        let kept = isFresh ? 1 : 1 - ExplainerEase.ramp(phase, 0.03...0.09)

        let turn = ExplainerEase.glide((phase - 0.11) / 0.33)
        let heading = isFresh ? -Double.pi + 2 * .pi * turn : .pi
        stage.stroke(Surroundings.globe(at: sphere), .hair, Ink.line.opacity(0.16))
        Surroundings.draw(stage.faded(kept), at: sphere, curl: 1, upTo: heading)
        stage.stroke(Path(ellipseIn: CGRect(center: sphere, radius: Surroundings.radius)), .line, Ink.line.opacity(0.55))
        Surroundings.phone(facing: heading).drawFrustum(stage, seenBy: Surroundings.besideSphere, length: 0.5)
        stage.label("Look around", at: CGPoint(x: sphere.x, y: y), anchor: .center, Ink.line)

        let outline = stage.snap(CGRect(x: strip.x - 66, y: strip.y - 33, width: 132, height: 66))
        let inset = stage.width(.hair) / 2
        stage.stroke(Path(outline.insetBy(dx: inset, dy: inset)), .hair, Ink.guide)
        let unrolled = isFresh ? ExplainerEase.ramp(phase, 0.46...0.64) : 1
        if unrolled > 0 {
            let center = CGPoint(x: ExplainerEase.mix(sphere.x, strip.x, unrolled), y: strip.y)
            Surroundings.draw(stage.faded(kept), at: center, curl: 1 - unrolled, upTo: .pi)
        }
        stage.label("360° picture", at: CGPoint(x: strip.x, y: y), anchor: .center, Ink.line)

        let lit = isFresh ? ExplainerEase.ramp(phase, 0.66...0.77) : 1
        let round = Path(ellipseIn: CGRect(center: ball, radius: Surroundings.radius))
        stage.fill(round, Ink.tone(0.3))
        if lit > 0 {
            let spread = Path(ellipseIn: CGRect(center: CGPoint(x: ball.x - Surroundings.radius, y: ball.y), radius: 2.05 * Surroundings.radius * lit))
            Surroundings.drawReflection(stage.faded(kept).clipped(to: round).clipped(to: spread), at: ball)
        }
        stage.stroke(round, .line, Ink.line.opacity(0.8))
        stage.label("In the edit", at: CGPoint(x: ball.x, y: y), anchor: .center, Ink.line)
    }
}

/// A room seen from its middle: daylight from a window on the left, a warm lamp on the right.
private enum Surroundings {
    static let radius: CGFloat = 33

    private struct Patch {
        /// Heading and height of each point, in radians.
        let angles: [SIMD2<Double>]
        let color: Color
        var isStroked = true
        /// How many of the points have an outline drawn through them.
        let edgeCount: Int

        init(_ corners: [Point3], _ color: Color, isStroked: Bool = true, steps: Int = 8) {
            var points: [Point3] = []
            for index in corners.indices {
                let from = corners[index], to = corners[(index + 1) % corners.count]
                for step in 0..<steps { points.append(simd_normalize(from + (to - from) * (Double(step) / Double(steps)))) }
            }
            angles = points.map { SIMD2(atan2($0.x, $0.z), asin($0.y)) }
            edgeCount = points.count
            self.color = color
            self.isStroked = isStroked
        }

        func outline(_ place: (SIMD2<Double>) -> CGPoint) -> Path {
            Path { path in
                path.addLines(angles[..<edgeCount].map(place))
                if edgeCount == angles.count { path.closeSubpath() }
            }
        }

        /// Everything above or below the line where the walls end.
        init(beyond height: Double, _ color: Color) {
            let rim = (0...72).map { step -> SIMD2<Double> in
                let heading = -Double.pi + 2 * .pi * Double(step) / 72
                let toWall = min(halfWidth / max(abs(sin(heading)), 1e-6), halfDepth / max(abs(cos(heading)), 1e-6))
                return SIMD2(heading, atan2(height, toWall))
            }
            let pole = height > 0 ? Double.pi / 2 : -.pi / 2
            let toPole = (1...8).map { rim[0].y + (pole - rim[0].y) * Double($0) / 8 }
            angles = rim + toPole.map { SIMD2(.pi, $0) } + toPole.reversed().map { SIMD2(-.pi, $0) }
            edgeCount = rim.count
            self.color = color
        }
    }

    private static let halfWidth = 1.8, halfDepth = 1.5, floor = -1.25, ceiling = 1.2
    private static let daylight = Color(hex: 0xCFE1F2), lamplight = Color(hex: 0xF2BE7A)
    private static let ahead = Ink.tone(0.32), behind = Ink.tone(0.27), edge = Ink.tone(0.55)

    private static func wall(from a: SIMD2<Double>, to b: SIMD2<Double>, _ y: ClosedRange<Double>) -> [Point3] {
        [Point3(a.x, y.lowerBound, a.y), Point3(b.x, y.lowerBound, b.y), Point3(b.x, y.upperBound, b.y), Point3(a.x, y.upperBound, a.y)]
    }

    private static let aheadWall = Patch(wall(from: [-halfWidth, halfDepth], to: [halfWidth, halfDepth], floor...ceiling), ahead)
    private static let behindWall = Patch(wall(from: [-halfWidth, -halfDepth], to: [halfWidth, -halfDepth], floor...ceiling), behind)
    private static let shared: [Patch] = {
        let w = halfWidth, d = halfDepth
        var patches = [
            Patch(wall(from: [-w, -d], to: [-w, d], floor...ceiling), Color(hex: 0x46525F)),
            Patch(wall(from: [w, d], to: [w, -d], floor...ceiling), Color(hex: 0x5F4E3A)),
            Patch(beyond: floor, Ink.tone(0.14)),
            Patch(beyond: ceiling, Ink.tone(0.21)),
            Patch(wall(from: [0.15, d], to: [0.95, d], -0.05...0.6), Ink.tone(0.12)),
            Patch(wall(from: [-1.25, d], to: [-0.2, d], floor ... -0.55), Ink.tone(0.46)),
            Patch(wall(from: [-0.3, -d], to: [-1.2, -d], floor ... -0.35), Ink.tone(0.42)),
            Patch(wall(from: [-w, -0.62], to: [-w, 1.12], -0.5...0.82), Ink.tone(0.34)),
        ]
        for column in 0..<3 {
            for row in 0..<2 {
                let z = -0.54 + 0.54 * Double(column), y = -0.42 + 0.61 * Double(row)
                patches.append(Patch(wall(from: [-w, z], to: [-w, z + 0.5], y...y + 0.55), daylight, isStroked: false, steps: 4))
            }
        }
        let lamp = Point3(1.4, 0, 0.32), across = simd_normalize(Point3(lamp.z, 0, -lamp.x))
        let pole = across * 0.02, wide = across * 0.4, narrow = across * 0.23
        patches.append(Patch([lamp - pole + Point3(0, floor, 0), lamp + pole + Point3(0, floor, 0), lamp + pole, lamp - pole], Ink.tone(0.7), isStroked: false))
        patches.append(Patch(
            [lamp - wide - Point3(0, 0.05, 0), lamp + wide - Point3(0, 0.05, 0), lamp + narrow + Point3(0, 0.55, 0), lamp - narrow + Point3(0, 0.55, 0)],
            lamplight, isStroked: false
        ))
        return patches
    }()

    // MARK: On the sphere and unrolled

    /// `curl` is 1 for the sphere and 0 for the flat picture. The half of the sphere nearer to us stays open.
    static func draw(_ stage: ExplainerStage, at center: CGPoint, curl: Double, upTo heading: Double) {
        let curl = max(curl, 0.001)
        let limit = min(.pi, .pi / 2 / curl), from = -limit, to = min(limit, heading)
        guard to > from else { return }
        let size = ExplainerEase.mix(66 / .pi, radius, curl)
        func place(_ angle: SIMD2<Double>) -> CGPoint {
            let across = min(max(angle.x, from), to)
            return CGPoint(
                x: center.x + size * cos(curl * angle.y) * sin(curl * across) / curl,
                y: center.y - size * sin(curl * angle.y) / curl
            )
        }
        func path(_ angles: [SIMD2<Double>]) -> Path {
            Path { $0.addLines(angles.map(place)); $0.closeSubpath() }
        }

        let steps = 16
        let upright = (0...steps).map { -Double.pi / 2 + .pi * Double($0) / Double(steps) }
        let along = (0...steps).map { from + (to - from) * Double($0) / Double(steps) }
        let area = path(
            upright.map { SIMD2(from, $0) } + along.map { SIMD2($0, .pi / 2) }
                + upright.reversed().map { SIMD2(to, $0) } + along.reversed().map { SIMD2($0, -.pi / 2) }
        )
        stage.fill(area, behind)
        let inside = stage.clipped(to: area)
        for patch in [aheadWall] + shared where patch.angles.contains(where: { $0.x > from && $0.x < to }) {
            let shape = path(patch.angles)
            inside.fill(shape, patch.color)
            if patch.isStroked { inside.stroke(patch.outline(place), .hair, edge) }
        }
        stage.stroke(area, .hair, Ink.line.opacity(0.6))
    }

    static func globe(at center: CGPoint) -> Path {
        Path { path in
            for step in 1..<6 {
                let angle = Double(step) * .pi / 6 - .pi / 2
                let half = radius * abs(sin(angle)), y = center.y - radius * sin(angle), reach = radius * cos(angle)
                path.addEllipse(in: CGRect(x: center.x - half, y: center.y - radius, width: 2 * half, height: 2 * radius))
                path.move(to: CGPoint(x: center.x - reach, y: y))
                path.addLine(to: CGPoint(x: center.x + reach, y: y))
            }
        }
    }

    static let besideSphere = SceneCamera(eye: Point3(0, 2.6, -12), target: .zero, focal: 420, center: CGPoint(x: 49, y: 51))

    static func phone(facing heading: Double) -> SceneCamera {
        SceneCamera(eye: .zero, target: Point3(sin(heading), 0, cos(heading)), focal: 1, center: .zero)
    }

    // MARK: In the ball

    /// The same room in a mirrored ball: each direction lands where the surface would bounce it to us.
    static func drawReflection(_ stage: ExplainerStage, at center: CGPoint) {
        stage.fill(CGRect(center: center, radius: radius), ahead)
        let ball = stage.moved(x: center.x, y: center.y)
        for reflection in reflections {
            ball.fill(reflection.shape, reflection.patch.color)
            if reflection.patch.isStroked { ball.stroke(reflection.outline, .hair, edge) }
        }
    }

    private static let reflections: [(patch: Patch, shape: Path, outline: Path)] = ([behindWall] + shared).map { patch in
        func bounce(_ angle: SIMD2<Double>) -> CGPoint {
            let direction = Point3(cos(angle.y) * sin(angle.x), sin(angle.y), cos(angle.y) * cos(angle.x))
            let normal = simd_normalize(direction - Point3(0, 0, 1.0001))
            return CGPoint(x: radius * normal.x, y: -radius * normal.y)
        }
        return (patch, Path { $0.addLines(patch.angles.map(bounce)); $0.closeSubpath() }, patch.outline(bounce))
    }
}

// MARK: - 3D scan

extension ExplainerScene {
    /// The phone turns across a room. Points land where it looks, join into a mesh, and close into surfaces
    /// solid enough for an added ball to bounce on and cast a shadow over.
    static let scan3D = ExplainerScene(seconds: 11, still: .phase(0.4)) { stage, phase in
        let isFresh = phase > 0.1
        let kept = isFresh ? 1 : 1 - ExplainerEase.ramp(phase, 0.03...0.09)
        let sweep = ExplainerEase.glide((phase - 0.11) / 0.46)
        let front = isFresh ? ExplainerEase.mix(ScannedRoom.sweep.lowerBound, ScannedRoom.sweep.upperBound, sweep) : ScannedRoom.sweep.upperBound

        ScannedRoom.draw(stage, front: front, kept: kept)
        let bounce = isFresh ? (phase - 0.62) * 11 : .infinity
        if bounce > 0 { ScannedRoom.drawBall(stage.faded(kept * min(1, bounce / 0.2)), after: bounce) }
        let isScanning = ExplainerEase.ramp(phase, 0.05...0.1) * (1 - ExplainerEase.ramp(phase, 0.52...0.57))
        ScannedRoom.drawPhone(stage.faded(isScanning), front: front)

        let y = ExplainerStage.labelY
        let editing = 1 - ExplainerEase.ramp(phase, 0.03...0.07) + ExplainerEase.ramp(phase, 0.6...0.63)
        let scanning = ExplainerEase.ramp(phase, 0.07...0.11) * (1 - ExplainerEase.ramp(phase, 0.56...0.59))
        stage.faded(scanning).label("Scanning", at: CGPoint(x: 16, y: y), Ink.line)
        stage.faded(editing).label("In the edit", at: CGPoint(x: 16, y: y), Ink.line)
    }
}

private enum ScannedRoom {
    /// The leading edge of the scan in degrees from straight ahead. It runs on until the last surface has closed.
    static let sweep = -82.0...116.0

    private static let view = SceneCamera(eye: Point3(0, 2.3, -6.6), target: Point3(0, 2.3, 0), focal: 246, center: CGPoint(x: 180, y: 5))
    private static let width = -4.38...4.38, depth = 0.0...4.0, height = 1.9
    private static let table = Box(x: -2.5 ... -1.0, y: 0...0.75, z: 1.2...2.2)
    private static let seat = Box(x: 1.1...3.1, y: 0...0.42, z: 1.3...2.2)
    private static let backrest = Box(x: 1.1...3.1, y: 0...0.85, z: 2.2...2.5)
    private static let window = Panel.back(x: -4.0 ... -2.75, y: 0.75...1.5, z: 4)
    private static let door = Panel.back(x: 0.2...1.0, y: 0...1.6, z: 4)
    private static let phone = Point3(0, 1.0, -1.1)

    // MARK: Surfaces

    /// One part of the room, cut into narrow slices in the order the phone sees them.
    private struct Layer {
        struct Slice {
            var points = Path(), edges = Path()
            var faces: [(tone: Double, path: Path)] = []
        }

        static let sliceWidth = 8.0, sliceCount = 22
        let cover, outline: Path
        let outlineOpacity: Double
        private(set) var slices = [Slice](repeating: Slice(), count: sliceCount)

        init(_ surfaces: [Surface], cover: Path, outline: Path, outlineOpacity: Double, random: inout SeededRandom) {
            self.cover = cover
            self.outline = outline
            self.outlineOpacity = outlineOpacity
            for surface in surfaces { add(surface, random: &random) }
        }

        private static func slice(at point: Point3) -> Int {
            let heading = atan2(point.x - phone.x, point.z - phone.z) * 180 / .pi
            return min(max(Int((heading - sweep.lowerBound) / sliceWidth), 0), sliceCount - 1)
        }

        private mutating func add(_ surface: Surface, random: inout SeededRandom) {
            let (columns, rows) = (surface.columns, surface.rows)
            var grid: [[Point3]] = []
            for row in 0...rows {
                grid.append((0...columns).map { column in
                    let slack = 0.3
                    let across = column == 0 || column == columns ? 0 : Double.random(in: -slack...slack, using: &random)
                    let up = row == 0 || row == rows ? 0 : Double.random(in: -slack...slack, using: &random)
                    return surface.point((Double(column) + across) / Double(columns), (Double(row) + up) / Double(rows))
                })
            }
            func edge(_ a: Point3, _ b: Point3) {
                slices[Self.slice(at: (a + b) / 2)].edges.addPath(view.path([a, b], closed: false))
            }
            for row in 0...rows {
                for column in 0...columns {
                    let corner = grid[row][column]
                    if column < columns { edge(corner, grid[row][column + 1]) }
                    if row < rows { edge(corner, grid[row + 1][column]) }
                    guard column < columns, row < rows else { continue }
                    let (right, above, across) = (grid[row][column + 1], grid[row + 1][column], grid[row + 1][column + 1])
                    Bool.random(using: &random) ? edge(corner, across) : edge(right, above)

                    let slice = Self.slice(at: (corner + across) / 2)
                    let face = view.path([corner, right, across, above])
                    if let index = slices[slice].faces.firstIndex(where: { $0.tone == surface.tone }) {
                        slices[slice].faces[index].path.addPath(face)
                    } else {
                        slices[slice].faces.append((surface.tone, face))
                    }
                    for _ in 0..<7 {
                        let point = surface.point(
                            (Double(column) + Double.random(in: 0...1, using: &random)) / Double(columns),
                            (Double(row) + Double.random(in: 0...1, using: &random)) / Double(rows)
                        )
                        slices[Self.slice(at: point)].points.addEllipse(in: CGRect(center: view.project(point), radius: 0.5))
                    }
                }
            }
        }

        func draw(_ stage: ExplainerStage, front: Double, kept: Double) {
            stage.fill(cover, Ink.ground)
            for (index, slice) in slices.enumerated() {
                let passed = front - sweep.lowerBound - (Double(index) + 0.5) * Self.sliceWidth
                guard passed > 0 else { break }
                let points = ExplainerEase.ramp(passed, 0...6) * (1 - ExplainerEase.ramp(passed, 18...32))
                let edges = ExplainerEase.ramp(passed, 12...24), faces = ExplainerEase.ramp(passed, 24...40)
                if faces > 0 { for face in slice.faces { stage.fill(face.path, Ink.tone(face.tone).opacity(faces * kept)) } }
                if edges > 0 { stage.stroke(slice.edges, .hair, Ink.line.opacity((0.5 - 0.28 * faces) * edges * kept)) }
                if points > 0 { stage.fill(slice.points, Ink.line.opacity(0.9 * points * kept)) }
            }
            stage.stroke(outline, .hair, Ink.line.opacity(outlineOpacity))
        }
    }

    private struct Surface {
        let origin, across, up: Point3
        let columns, rows: Int
        let tone: Double

        func point(_ x: Double, _ y: Double) -> Point3 { origin + across * x + up * y }
    }

    private static func surfaces(of box: Box, tones: (top: Double, front: Double, side: Double)) -> [Surface] {
        let size = Point3(box.x.upperBound - box.x.lowerBound, box.y.upperBound - box.y.lowerBound, box.z.upperBound - box.z.lowerBound)
        let near = Point3(box.x.lowerBound, box.y.lowerBound, box.z.lowerBound)
        let side = Point3(near.x > 0 ? near.x : near.x + size.x, near.y, near.z)
        func count(_ length: Double) -> Int { max(1, Int((length / 0.4).rounded())) }
        let x = Point3(size.x, 0, 0), y = Point3(0, size.y, 0), z = Point3(0, 0, size.z)
        return [
            Surface(origin: near, across: x, up: y, columns: count(size.x), rows: count(size.y), tone: tones.front),
            Surface(origin: side, across: z, up: y, columns: count(size.z), rows: count(size.y), tone: tones.side),
            Surface(origin: near + y, across: x, up: z, columns: count(size.x), rows: count(size.z), tone: tones.top),
        ]
    }

    private static let layers: [Layer] = {
        var random = SeededRandom(seed: 7)
        let (l, r, f, b) = (width.lowerBound, width.upperBound, depth.lowerBound, depth.upperBound)
        let across = Point3(r - l, 0, 0), up = Point3(0, height, 0), away = Point3(0, 0, b - f)
        let shell = [
            Surface(origin: Point3(l, 0, b), across: across, up: up, columns: 18, rows: 4, tone: 0.2),
            Surface(origin: Point3(l, 0, f), across: away, up: up, columns: 8, rows: 4, tone: 0.16),
            Surface(origin: Point3(r, 0, f), across: away, up: up, columns: 8, rows: 4, tone: 0.16),
            Surface(origin: Point3(l, 0, f), across: across, up: away, columns: 18, rows: 7, tone: 0.12),
        ]
        var walls = view.path([Point3(l, 0, b), Point3(r, 0, b), Point3(r, height, b), Point3(l, height, b)])
        for x in [l, r] {
            walls.addPath(view.path([Point3(x, 0, b), Point3(x, 0, f), Point3(x, height, f), Point3(x, height, b)], closed: false))
        }
        walls.addPath(view.path([Point3(l, 0, f), Point3(r, 0, f)], closed: false))
        walls.addPath(view.path(window))
        walls.addPath(view.path(door))
        return [Layer(shell, cover: Path(), outline: walls, outlineOpacity: 0.3, random: &random)]
            + [backrest, seat, table].map { box in
                let faces = surfaces(of: box, tones: (0.36, 0.26, 0.2))
                var shape = Path()
                for face in faces {
                    shape.addPath(view.path([face.origin, face.origin + face.across, face.origin + face.across + face.up, face.origin + face.up]))
                }
                return Layer(faces, cover: shape, outline: shape, outlineOpacity: 0.5, random: &random)
            }
    }()

    static func draw(_ stage: ExplainerStage, front: Double, kept: Double) {
        for layer in layers {
            layer.draw(stage, front: front, kept: kept)
            guard layer.cover.isEmpty else { continue }
            let seen = ExplainerEase.ramp(front, -20 ... -4)
            if seen > 0 { stage.fill(daylight, Ink.tone(0.96).opacity(seen * kept)) }
        }
    }

    private static let daylight: Path = {
        var panes = Path()
        for column in 0..<3 {
            for row in 0..<2 {
                let x = 0.05 + 0.31 * Double(column), y = 0.08 + 0.44 * Double(row)
                panes.addPath(view.path(Panel.inset(window, across: x...(x + 0.28), up: y...(y + 0.4))))
            }
        }
        return panes
    }()

    static func drawPhone(_ stage: ExplainerStage, front: Double) {
        let heading = min(front, 76) * .pi / 180
        let direction = Point3(sin(heading), 0, cos(heading))
        let reach = min((width.upperBound - 0.001) / max(abs(direction.x), 1e-6), (depth.upperBound - phone.z) / max(direction.z, 1e-6))
        let foot = phone + direction * reach
        let beam = [phone, Point3(foot.x, 0, foot.z), Point3(foot.x, height, foot.z)]
        stage.fill(view.path(beam), Ink.line.opacity(0.08))
        stage.stroke(view.path([beam[1], beam[2]], closed: false), .line, Ink.line)
        stage.stroke(view.path([beam[1], beam[0], beam[2]], closed: false), .hair, Ink.line.opacity(0.5))
        SceneCamera(eye: phone, target: phone + direction, focal: 1, center: .zero).drawFrustum(stage, seenBy: view, length: 0.7)
    }

    // MARK: Ball

    private static let ballRadius = 0.27, ballDepth = 1.55

    /// Where the ball is, in seconds after it is let go: a drop, a bounce off the table, two off the floor,
    /// then back from the sofa to rest.
    private static func ball(after seconds: Double) -> (x: Double, y: Double) {
        let gravity = 5.5, onTable = 0.75 + ballRadius
        let hops: [(seconds: Double, from: (Double, Double), to: (Double, Double))] = [
            (0.6, (-2.05, onTable + gravity * 0.18), (-1.75, onTable)),
            (0.9, (-1.75, onTable), (-0.3, ballRadius)),
            (0.55, (-0.3, ballRadius), (0.5, ballRadius)),
            (0.28, (0.5, ballRadius), (1.1 - ballRadius, ballRadius)),
        ]
        var left = seconds
        for hop in hops {
            if left < hop.seconds {
                let share = max(0, left) / hop.seconds
                let arc = gravity * hop.seconds * hop.seconds / 2 * share * (1 - share)
                return (ExplainerEase.mix(hop.from.0, hop.to.0, share), ExplainerEase.mix(hop.from.1, hop.to.1, share) + arc)
            }
            left -= hop.seconds
        }
        return (1.1 - ballRadius - 0.42 * ExplainerEase.out(left / 1.1), ballRadius)
    }

    static func drawBall(_ stage: ExplainerStage, after seconds: Double) {
        let ball = ball(after: seconds)
        let ground = table.x.contains(ball.x) ? 0.75 : 0
        let gap = ball.y - ballRadius - ground
        let middle = Point3(ball.x + 0.2 + 0.25 * gap, ground, ballDepth - 0.1)
        let shadow = (0..<28).map { step -> Point3 in
            let angle = Double(step) / 28 * 2 * .pi
            let point = middle + Point3(1.5 * ballRadius * cos(angle), 0, 1.1 * ballRadius * sin(angle))
            return Point3(min(point.x, ground > 0 ? table.x.upperBound : seat.x.lowerBound), point.y, point.z)
        }
        stage.fill(view.path(shadow), Ink.ground.opacity(0.85 / (1 + 1.6 * max(0, gap))))
        let center = view.project(Point3(ball.x, ball.y, ballDepth)), edge = view.project(Point3(ball.x + ballRadius, ball.y, ballDepth))
        stage.ball(center, radius: edge.x - center.x, light: 1.35, litFromRight: false)
    }
}

/// The same numbers every launch.
private struct SeededRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}

// MARK: - Previz

extension ExplainerScene {
    /// Two marks are dropped on the floor and a stand-in rises on one of them. The camera then moves, on the
    /// phone and on the plan beside it, while the marks stay where they were put.
    static let previz = ExplainerScene(seconds: 11, still: .phase(0.6)) { stage, phase in
        let y = ExplainerStage.labelY, top = ExplainerStage.pictureRow.lowerBound
        let kept = phase > 0.1 ? 0 : 1 - ExplainerEase.ramp(phase, 0.03...0.09)
        let origin = max(kept, ExplainerEase.out((phase - 0.12) / 0.08))
        let mark = max(kept, ExplainerEase.out((phase - 0.2) / 0.08))
        let standIn = max(kept, ExplainerEase.out((phase - 0.27) / 0.08))
        let camera = MarkedFloor.camera(at: MarkedFloor.travel.value(phase))

        let frame = CGRect(x: 16, y: top, width: 188, height: 74)
        stage.picture(frame) { picture in
            MarkedFloor.drawPicture(picture, size: frame.size, camera: camera)
            MarkedFloor.drawOrigin(picture, camera, shown: origin, isLanding: phase > 0.1)
            MarkedFloor.drawMark(picture, camera, shown: mark, isLanding: phase > 0.1)
            MarkedFloor.drawStandIn(picture, camera, shown: standIn)
        }
        stage.label("On your phone", at: CGPoint(x: frame.minX, y: y), Ink.line)

        let plan = CGRect(x: 226, y: top, width: 118, height: 74)
        MarkedFloor.drawPlan(stage, in: plan, camera: camera, origin: origin, mark: mark, standIn: standIn)
        stage.label("From above", at: CGPoint(x: plan.minX, y: y), Ink.line)
        let distance = MarkedFloor.distance(from: camera)
        stage.faded(mark).label(String(format: "%.1f m", distance), at: CGPoint(x: plan.maxX, y: y), anchor: .trailing)
    }
}

private enum MarkedFloor {
    static let travel = ExplainerTrack((0, 0), (0.39, 0), (0.62, 1), (0.7, 1), (0.95, 0), (1, 0))
    private static let origin = Point3(-1, 0, 0), mark = Point3(1, 0, 1)
    private static let wall = 3.0
    /// Half the width of the picture, and how far behind the lens it sits.
    private static let halfPicture = 94.0, focal = 98.0

    static func camera(at travel: Double) -> SceneCamera {
        let swing = ExplainerEase.mix(-27, 27, travel) * .pi / 180, reach = ExplainerEase.mix(4.2, 3.3, travel)
        let eye = Point3(0.3 + reach * sin(swing), 1.4, 0.7 - reach * cos(swing))
        return SceneCamera(eye: eye, target: Point3(0.1, 0.72, 0.6), focal: focal, center: CGPoint(x: halfPicture, y: 37))
    }

    static func distance(from camera: SceneCamera) -> Double {
        simd_length(Point3(camera.eye.x - mark.x, 0, camera.eye.z - mark.z))
    }

    // MARK: Through the phone

    static func drawPicture(_ stage: ExplainerStage, size: CGSize, camera: SceneCamera) {
        let far = 9.0
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        stage.fill(camera.path([Point3(-far, 0, -far), Point3(far, 0, -far), Point3(far, 0, wall), Point3(-far, 0, wall)]), Ink.tone(0.1))
        var grid = Path()
        for x in stride(from: -far, through: far, by: 1) {
            grid.addPath(camera.path([Point3(x, 0, -4), Point3(x, 0, wall)], closed: false))
        }
        for z in stride(from: -4, through: wall, by: 1) {
            grid.addPath(camera.path([Point3(-far, 0, z), Point3(far, 0, z)], closed: false))
        }
        stage.stroke(grid, .hair, Ink.tone(0.3))
        stage.stroke(camera.path([Point3(-far, 0, wall), Point3(far, 0, wall)], closed: false), .hair, Ink.tone(0.6))
        stage.solid(camera.path(Panel.back(x: 2.5...3.5, y: 0...2.05, z: wall)), 0.05)
        stage.solid(camera.path(Panel.back(x: -2.4 ... -1.1, y: 0.95...1.75, z: wall)), 0.13, edge: 0.5)
    }

    private static func ring(_ camera: SceneCamera, around center: Point3, radius: Double) -> Path {
        camera.path((0..<36).map { step in
            let angle = Double(step) / 36 * 2 * .pi
            return center + Point3(radius * cos(angle), 0, radius * sin(angle))
        })
    }

    /// A ring that spreads from where a mark lands, once.
    private static func drawLanding(_ stage: ExplainerStage, _ camera: SceneCamera, at place: Point3, shown: Double, isLanding: Bool) {
        guard isLanding, shown > 0, shown < 1 else { return }
        stage.stroke(ring(camera, around: place, radius: 0.3 + 0.7 * shown), .line, Ink.line.opacity(0.8 * (1 - shown)))
    }

    static func drawOrigin(_ stage: ExplainerStage, _ camera: SceneCamera, shown: Double, isLanding: Bool) {
        guard shown > 0 else { return }
        drawLanding(stage, camera, at: origin, shown: shown, isLanding: isLanding)
        let stage = stage.faded(min(1, shown * 1.5)), base = origin + Point3(0, isLanding ? 0.6 * (1 - shown) : 0, 0)
        for axis in [Point3(0.7, 0, 0), Point3(0, 0.7, 0), Point3(0, 0, 0.7)] {
            stage.stroke(camera.path([base, base + axis], closed: false), .bold)
        }
        stage.dot(camera.project(base), radius: 2.25)
    }

    static func drawMark(_ stage: ExplainerStage, _ camera: SceneCamera, shown: Double, isLanding: Bool) {
        guard shown > 0 else { return }
        drawLanding(stage, camera, at: mark, shown: shown, isLanding: isLanding)
        let stage = stage.faded(min(1, shown * 1.5)), base = mark + Point3(0, isLanding ? 0.6 * (1 - shown) : 0, 0)
        stage.fill(ring(camera, around: base, radius: 0.36), Ink.line.opacity(0.22))
        stage.stroke(ring(camera, around: base, radius: 0.36), .bold)
    }

    /// A person of average height, life size wherever the camera goes.
    static func drawStandIn(_ stage: ExplainerStage, _ camera: SceneCamera, shown: Double) {
        guard shown > 0 else { return }
        let feet = camera.project(mark), head = camera.project(mark + Point3(0, 1.78, 0))
        let unit = (feet.y - head.y) / 100 * (0.88 + 0.12 * shown)
        let body = figure.applying(CGAffineTransform(translationX: feet.x, y: feet.y).scaledBy(x: unit, y: unit))
        let risen = stage.faded(min(1, shown * 1.5))
        risen.fill(body, Ink.tone(0.62))
        risen.stroke(body, .line)
    }

    /// A standing figure 100 units tall with its feet at zero.
    private static let figure = Path { p in
        p.addEllipse(in: CGRect(x: -6.5, y: -100, width: 13, height: 15.5))
        p.move(to: CGPoint(x: -5, y: -82))
        p.addCurve(to: CGPoint(x: -15, y: -70), control1: CGPoint(x: -12, y: -81), control2: CGPoint(x: -14.5, y: -78))
        p.addLine(to: CGPoint(x: -16.5, y: -44))
        p.addLine(to: CGPoint(x: -11.5, y: -43))
        p.addLine(to: CGPoint(x: -9.5, y: -62))
        p.addLine(to: CGPoint(x: -10, y: 0))
        p.addLine(to: CGPoint(x: -2, y: 0))
        p.addLine(to: CGPoint(x: 0, y: -40))
        p.addLine(to: CGPoint(x: 2, y: 0))
        p.addLine(to: CGPoint(x: 10, y: 0))
        p.addLine(to: CGPoint(x: 9.5, y: -62))
        p.addLine(to: CGPoint(x: 11.5, y: -43))
        p.addLine(to: CGPoint(x: 16.5, y: -44))
        p.addLine(to: CGPoint(x: 15, y: -70))
        p.addCurve(to: CGPoint(x: 5, y: -82), control1: CGPoint(x: 14.5, y: -78), control2: CGPoint(x: 12, y: -81))
        p.closeSubpath()
    }

    // MARK: From above

    static func drawPlan(_ stage: ExplainerStage, in rect: CGRect, camera: SceneCamera, origin originShown: Double, mark markShown: Double, standIn: Double) {
        let scale: CGFloat = 13, level = rect.minY + 24
        func place(_ point: Point3) -> CGPoint {
            CGPoint(x: rect.midX + point.x * scale, y: level - point.z * scale)
        }
        let area = stage.clipped(to: Path(rect))
        var grid = Path()
        for x in -4...4 {
            let across = stage.snap(rect.midX + CGFloat(x) * scale, .hair)
            grid.move(to: CGPoint(x: across, y: rect.minY)); grid.addLine(to: CGPoint(x: across, y: rect.maxY))
        }
        for z in -4...1 {
            let up = stage.snap(level - CGFloat(z) * scale, .hair)
            grid.move(to: CGPoint(x: rect.minX, y: up)); grid.addLine(to: CGPoint(x: rect.maxX, y: up))
        }
        area.stroke(grid, .hair, Ink.line.opacity(0.18))

        let lens = place(camera.eye), aim = camera.level
        func reach(_ side: Double) -> CGPoint {
            let half = atan(halfPicture / focal), length = 12.0
            let direction = SIMD2(aim.x * cos(half) + aim.y * sin(half) * side, aim.y * cos(half) - aim.x * sin(half) * side)
            return CGPoint(x: lens.x + direction.x * length * scale, y: lens.y - direction.y * length * scale)
        }
        area.viewCone(from: lens, to: reach(-1), reach(1), fill: 0.1)
        let start = place(origin), stand = place(mark)
        let axes = stage.faded(originShown)
        axes.line(start, CGPoint(x: start.x + 9, y: start.y), .bold)
        axes.line(start, CGPoint(x: start.x, y: start.y - 9), .bold)
        axes.dot(start, radius: 2.25)
        stage.faded(markShown).line(lens, stand, .line, Ink.line.opacity(0.8))
        let ring = Path(ellipseIn: CGRect(center: stand, radius: 5))
        stage.faded(markShown).fill(ring, Ink.ground)
        stage.faded(standIn).fill(ring, Ink.tone(0.62))
        stage.faded(markShown).stroke(ring, .bold)
        stage.dot(lens, radius: 2.75, Ink.camera)
    }
}

// MARK: - Clean plate

extension ExplainerScene {
    /// The take, then the same shot after the person has walked out. In the edit the plate is wiped over the
    /// take: the person goes and the wall behind them comes back.
    static let cleanPlate = ExplainerScene(seconds: 10, still: .phase(0.665)) { stage, phase in
        let y = ExplainerStage.labelY, top = ExplainerStage.pictureRow.lowerBound
        let size = CGSize(width: 100, height: 74)
        let isFresh = phase > 0.1
        let kept = isFresh ? 0 : 1 - ExplainerEase.ramp(phase, 0.03...0.09)

        let take = CGRect(origin: CGPoint(x: 16, y: top), size: size)
        stage.picture(take) { PlateRoom.draw($0, size: size, person: PlateRoom.standing) }
        stage.label("Take", at: CGPoint(x: take.minX, y: y), Ink.line)

        let plate = CGRect(origin: CGPoint(x: 130, y: top), size: size)
        let filmed = max(kept, ExplainerEase.ramp(phase, 0.22...0.27))
        stage.picture(plate, border: Ink.line.opacity(0.24 + 0.31 * filmed)) { picture in
            guard filmed > 0 else { return }
            PlateRoom.draw(picture.faded(filmed), size: size, person: isFresh ? PlateRoom.walk.value(phase) : nil)
        }
        stage.label("Clean plate", at: CGPoint(x: plate.minX, y: y), Ink.line)

        let edit = CGRect(origin: CGPoint(x: 244, y: top), size: size)
        let wipe = isFresh ? ExplainerEase.ramp(phase, 0.55...0.78) : 1
        stage.picture(edit) { picture in
            PlateRoom.draw(picture, size: size, person: PlateRoom.standing)
            let edge = size.width * wipe
            PlateRoom.draw(picture.clipped(to: Path(CGRect(x: 0, y: 0, width: edge, height: size.height))).faded(isFresh ? 1 : kept), size: size, person: nil)
            if isFresh, wipe > 0, wipe < 1 {
                picture.line(CGPoint(x: edge, y: 0), CGPoint(x: edge, y: size.height), .bold)
            }
        }
        stage.label("In the edit", at: CGPoint(x: edit.minX, y: y), Ink.line)

        for (frame, range) in [(take, 0.1...0.21), (plate, 0.23...0.51)] {
            let isFilming = ExplainerEase.ramp(phase, range.lowerBound...(range.lowerBound + 0.02)) * (1 - ExplainerEase.ramp(phase, (range.upperBound - 0.02)...range.upperBound))
            stage.faded(isFilming).dot(CGPoint(x: frame.maxX - 2.5, y: y), radius: 2.5, Ink.camera)
        }
    }
}

private enum PlateRoom {
    static let standing: Double = 47
    static let walk = ExplainerTrack((0, 47), (0.28, 47), (0.46, 134), (1, 134))

    static func draw(_ stage: ExplainerStage, size: CGSize, person: Double?) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: 56), Ink.tone(0.46))
        stage.solid(Path(CGRect(x: -2, y: 60, width: size.width + 4, height: 40)), 0.11, edge: 0.6)

        let art = CGRect(x: 22, y: 11, width: 50, height: 33)
        stage.solid(Path(art), 0.26)
        let sheet = art.insetBy(dx: 4, dy: 4)
        stage.solid(Path(sheet), 0.4, edge: 0.5)
        let view = stage.clipped(to: Path(sheet))
        view.dot(CGPoint(x: sheet.midX + 8, y: sheet.minY + 9), radius: 4.5, Ink.tone(0.86))
        view.fill(Path { $0.addLines([
            CGPoint(x: sheet.minX, y: sheet.maxY), CGPoint(x: sheet.minX, y: sheet.maxY - 8), CGPoint(x: sheet.minX + 12, y: sheet.maxY - 17),
            CGPoint(x: sheet.minX + 23, y: sheet.maxY - 6), CGPoint(x: sheet.minX + 31, y: sheet.maxY - 11), CGPoint(x: sheet.maxX, y: sheet.maxY - 4),
            CGPoint(x: sheet.maxX, y: sheet.maxY),
        ]) }, Ink.tone(0.18))

        let lamp: CGFloat = 86
        stage.line(CGPoint(x: stage.snap(lamp, .line), y: 34), CGPoint(x: stage.snap(lamp, .line), y: 66), .line, Ink.tone(0.7))
        stage.solid(Path(CGRect(x: lamp - 5, y: 65.5, width: 10, height: 2)), 0.5)
        stage.solid(Path { p in
            p.addLines([CGPoint(x: lamp - 4.5, y: 22), CGPoint(x: lamp + 4.5, y: 22), CGPoint(x: lamp + 8, y: 35), CGPoint(x: lamp - 8, y: 35)])
            p.closeSubpath()
        }, 0.72, edge: 0.95)

        if let person { stage.person(base: CGPoint(x: person, y: size.height), height: 60) }
    }
}

// MARK: - Lens calibration

extension ExplainerScene {
    /// Through the lens a checkered chart bows, and so does everything else. Lines traced along the chart
    /// measure the bow; undoing it straightens the chart and the shot, and the 3D outline finally fits.
    static let lensCalibration = ExplainerScene(seconds: 10, still: .drawing(BentLens.drawStill)) { stage, phase in
        let isFresh = phase > 0.16
        let bend = isFresh ? 1 - ExplainerEase.ramp(phase, 0.5...0.68) : ExplainerEase.ramp(phase, 0.05...0.15)
        let traced = isFresh ? (phase - 0.19) / 0.24 : 0
        let tracing = isFresh ? 1 - ExplainerEase.ramp(phase, 0.76...0.84) : 0
        BentLens.draw(stage, chartBend: bend, shotBend: bend, traced: traced, tracing: tracing)
        BentLens.labels(stage, bent: ExplainerEase.ramp(phase, 0.08...0.13) * (1 - ExplainerEase.ramp(phase, 0.55...0.59)),
                        straight: 1 - ExplainerEase.ramp(phase, 0.05...0.08) + ExplainerEase.ramp(phase, 0.59...0.63))
    }
}

private enum BentLens {
    private static let size = CGSize(width: 154, height: 74)
    private static let chartFrame = CGRect(origin: CGPoint(x: 16, y: ExplainerStage.pictureRow.lowerBound), size: size)
    private static let shotFrame = CGRect(origin: CGPoint(x: 190, y: ExplainerStage.pictureRow.lowerBound), size: size)

    /// Pulls the corners of a picture in, as a wide lens does.
    private static func bent(_ point: CGPoint, by amount: Double) -> CGPoint {
        let half = size.width / 2, center = CGPoint(x: half, y: size.height / 2)
        let x = (point.x - center.x) / half, y = (point.y - center.y) / half
        let scale = (1 + 0.085 * amount) * (1 - 0.15 * amount * min(x * x + y * y, 2.2))
        return CGPoint(x: center.x + x * half * scale, y: center.y + y * half * scale)
    }

    /// The same for a path of straight edges, cut short enough to bow.
    private static func bent(_ path: Path, by amount: Double) -> Path {
        guard amount > 0.001 else { return path }
        func place(_ point: CGPoint) -> CGPoint { bent(point, by: amount) }
        return Path { bent in
            var start = CGPoint.zero, last = CGPoint.zero
            func run(to end: CGPoint) {
                let steps = max(1, Int(hypot(end.x - last.x, end.y - last.y) / 8))
                for step in 1...steps {
                    let share = Double(step) / Double(steps)
                    bent.addLine(to: place(CGPoint(x: last.x + (end.x - last.x) * share, y: last.y + (end.y - last.y) * share)))
                }
                last = end
            }
            path.forEach { element in
                switch element {
                case .move(let point): bent.move(to: place(point)); start = point; last = point
                case .line(let point), .quadCurve(let point, _), .curve(let point, _, _): run(to: point)
                case .closeSubpath: run(to: start); bent.closeSubpath()
                }
            }
        }
    }

    static func draw(_ stage: ExplainerStage, chartBend: Double, shotBend: Double, traced: Double, tracing: Double) {
        stage.picture(chartFrame) { drawChart($0, bend: chartBend, traced: traced, tracing: tracing) }
        stage.picture(shotFrame) { drawShot($0, bend: shotBend) }
    }

    static func labels(_ stage: ExplainerStage, bent: Double, straight: Double) {
        let y = ExplainerStage.labelY
        stage.faded(bent).label("Through the lens", at: CGPoint(x: chartFrame.minX, y: y), Ink.line)
        stage.faded(straight).label("Straightened", at: CGPoint(x: chartFrame.minX, y: y), Ink.line)
        stage.label("In the edit", at: CGPoint(x: shotFrame.minX, y: y), Ink.line)
    }

    /// The chart as the lens saw it, traced, beside a shot that has already been straightened.
    static func drawStill(_ stage: ExplainerStage) {
        draw(stage, chartBend: 1, shotBend: 0, traced: 2, tracing: 1)
        labels(stage, bent: 1, straight: 0)
    }

    // MARK: Chart

    private static let cell: CGFloat = 12, columns = 10, rows = 5
    private static let board = CGRect(
        x: size.width / 2 - cell * CGFloat(columns) / 2, y: size.height / 2 - cell * CGFloat(rows) / 2,
        width: cell * CGFloat(columns), height: cell * CGFloat(rows)
    )
    private static let squares = Path { path in
        for row in 0..<rows {
            for column in 0..<columns where (row + column).isMultiple(of: 2) {
                path.addRect(CGRect(x: board.minX + CGFloat(column) * cell, y: board.minY + CGFloat(row) * cell, width: cell, height: cell))
            }
        }
    }

    private static func drawChart(_ stage: ExplainerStage, bend: Double, traced: Double, tracing: Double) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.14))
        stage.solid(bent(Path(board.insetBy(dx: -3, dy: -3)), by: bend), 0.62)
        stage.fill(bent(squares, by: bend), Ink.tone(0.1))
        guard tracing > 0, traced > 0 else { return }

        let trace = stage.faded(tracing)
        var lines = Path(), corners: [CGPoint] = []
        for row in 0...rows {
            let share = ExplainerEase.inOut(traced * 1.5 - Double(row) * 0.1)
            guard share > 0 else { continue }
            let y = board.minY + CGFloat(row) * cell
            lines.move(to: CGPoint(x: board.minX, y: y))
            lines.addLine(to: CGPoint(x: board.minX + board.width * share, y: y))
            for column in 0...columns where Double(column) / Double(columns) <= share {
                corners.append(CGPoint(x: board.minX + CGFloat(column) * cell, y: y))
            }
        }
        trace.stroke(bent(lines, by: bend), .bold)
        for corner in corners { trace.dot(bent(corner, by: bend), radius: 1.75) }
    }

    // MARK: Shot

    private static let camera = SceneCamera(eye: Point3(0, 1.3, -4.2), target: Point3(0, 1.3, 0), focal: 112, center: CGPoint(x: 77, y: 38))
    private static let shelf = Box(x: -2.75 ... -1.15, y: 0...2.25, z: 0.3...0.9)
    private static let wall = 1.2
    private static let door = Panel.back(x: 1.5...2.75, y: 0...2.1, z: wall)

    /// The room as the lens drew it, with the 3D outline of the shelf and the door laid over it.
    private static func drawShot(_ stage: ExplainerStage, bend: Double) {
        func solid(_ corners: [Point3], _ tone: Double, edge: Double = 0.7) { stage.solid(bent(camera.path(corners), by: bend), tone, edge: edge) }
        let far = 9.0
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        solid([Point3(-far, 0, wall), Point3(far, 0, wall), Point3(far, 0, -3.4), Point3(-far, 0, -3.4)], 0.11, edge: 0.6)
        solid(door, 0.05)
        solid(Panel.back(x: -0.5...0.8, y: 1.15...1.95, z: wall), 0.13, edge: 0.5)

        let faces = shelf.faces(toward: camera)
        for face in faces { solid(face.corners, face.isTop ? 0.4 : face.isSide ? 0.2 : 0.3) }
        for level in 0..<3 {
            let base = 0.12 + 0.7 * Double(level)
            solid(Panel.back(x: -2.65 ... -1.25, y: base...(base + 0.6), z: 0.3), 0.08, edge: 0.5)
        }
        for corners in [door] + faces.map(\.corners) { stage.stroke(camera.path(corners), .bold) }
    }
}

// MARK: - Simple 3D

/// Meters, with x to the right, y up and z away from the viewer.
private typealias Point3 = SIMD3<Double>

/// A pinhole camera that turns points in a small room into points on the stage.
private struct SceneCamera {
    let eye: Point3
    private let right, up, forward: Point3
    private let focal: Double
    private let center: CGPoint
    private static let near = 0.1

    init(eye: Point3, target: Point3, focal: Double, center: CGPoint) {
        self.eye = eye
        self.focal = focal
        self.center = center
        forward = simd_normalize(target - eye)
        right = simd_normalize(simd_cross(Point3(0, 1, 0), forward))
        up = simd_cross(forward, right)
    }

    /// Which way it points on a plan of the floor.
    var level: SIMD2<Double> { simd_normalize(SIMD2(forward.x, forward.z)) }

    private func depth(_ point: Point3) -> Double { simd_dot(point - eye, forward) }

    func project(_ point: Point3) -> CGPoint {
        let offset = point - eye, scale = focal / simd_dot(offset, forward)
        return CGPoint(x: center.x + simd_dot(offset, right) * scale, y: center.y - simd_dot(offset, up) * scale)
    }

    /// The outline of a flat shape, cut where it passes behind the camera.
    func path(_ points: [Point3], closed: Bool = true) -> Path {
        Path { path in
            var isDrawing = false
            func add(_ point: Point3) {
                let place = project(point)
                isDrawing ? path.addLine(to: place) : path.move(to: place)
                isDrawing = true
            }
            for index in points.indices {
                let point = points[index], isAhead = depth(point) >= Self.near
                if isAhead { add(point) }
                guard index + 1 < points.count || closed else { break }
                let next = points[(index + 1) % points.count], isNextAhead = depth(next) >= Self.near
                if isAhead != isNextAhead {
                    let share = (Self.near - depth(point)) / (depth(next) - depth(point))
                    if isNextAhead, !closed { isDrawing = false }
                    add(point + (next - point) * share)
                }
            }
            if closed, isDrawing { path.closeSubpath() }
        }
    }

    /// This camera as another one sees it: a red lens and the four rays of its picture.
    func drawFrustum(_ stage: ExplainerStage, seenBy viewer: SceneCamera, length: Double) {
        let wide = 0.5 * length, high = 0.31 * length
        let corners = [(-wide, high), (wide, high), (wide, -high), (-wide, -high)].map { across, rise in
            viewer.project(eye + forward * length + right * across + up * rise)
        }
        let lens = viewer.project(eye)
        stage.fill(Path { $0.addLines(corners); $0.closeSubpath() }, Ink.line.opacity(0.12))
        stage.stroke(Path { path in
            for corner in corners { path.move(to: lens); path.addLine(to: corner) }
            path.addLines(corners)
            path.closeSubpath()
        })
        stage.dot(lens, radius: 2.75, Ink.camera)
    }
}

/// Flat rectangles on the walls, from the lower left corner around.
private enum Panel {
    static func back(x: ClosedRange<Double>, y: ClosedRange<Double>, z: Double) -> [Point3] {
        [Point3(x.lowerBound, y.lowerBound, z), Point3(x.upperBound, y.lowerBound, z), Point3(x.upperBound, y.upperBound, z), Point3(x.lowerBound, y.upperBound, z)]
    }

    static func right(z: ClosedRange<Double>, y: ClosedRange<Double>, x: Double) -> [Point3] {
        [Point3(x, y.lowerBound, z.upperBound), Point3(x, y.lowerBound, z.lowerBound), Point3(x, y.upperBound, z.lowerBound), Point3(x, y.upperBound, z.upperBound)]
    }

    /// Part of a panel, in shares of its width and height.
    static func inset(_ panel: [Point3], across: ClosedRange<Double>, up: ClosedRange<Double>) -> [Point3] {
        let origin = panel[0], width = panel[1] - panel[0], height = panel[3] - panel[0]
        return [(across.lowerBound, up.lowerBound), (across.upperBound, up.lowerBound), (across.upperBound, up.upperBound), (across.lowerBound, up.upperBound)]
            .map { origin + width * $0 + height * $1 }
    }
}

/// A box standing square to the room.
private struct Box {
    let x, y, z: ClosedRange<Double>

    struct Face {
        let corners: [Point3]
        var isTop = false, isSide = false
    }

    /// The faces turned toward the camera: one side, the front or back, and the top.
    func faces(toward camera: SceneCamera) -> [Face] {
        let (x0, x1, y0, y1, z0, z1) = (x.lowerBound, x.upperBound, y.lowerBound, y.upperBound, z.lowerBound, z.upperBound)
        var faces: [Face] = []
        if camera.eye.x < x0 || camera.eye.x > x1 {
            let x = camera.eye.x < x0 ? x0 : x1
            faces.append(Face(corners: [Point3(x, y0, z0), Point3(x, y1, z0), Point3(x, y1, z1), Point3(x, y0, z1)], isSide: true))
        }
        if camera.eye.z < z0 || camera.eye.z > z1 {
            let z = camera.eye.z < z0 ? z0 : z1
            faces.append(Face(corners: [Point3(x0, y0, z), Point3(x0, y1, z), Point3(x1, y1, z), Point3(x1, y0, z)]))
        }
        if camera.eye.y > y1 {
            faces.append(Face(corners: [Point3(x0, y1, z0), Point3(x1, y1, z0), Point3(x1, y1, z1), Point3(x0, y1, z1)], isTop: true))
        }
        return faces
    }

    func draw(_ stage: ExplainerStage, _ camera: SceneCamera, tones: (top: Double, front: Double, side: Double), edge: Double) {
        for face in faces(toward: camera) {
            stage.solid(camera.path(face.corners), face.isTop ? tones.top : face.isSide ? tones.side : tones.front, edge: edge)
        }
    }
}

private extension ExplainerEase {
    /// Level speed with soft ends, for someone turning on the spot.
    static func glide(_ x: Double) -> Double {
        let x = min(max(x, 0), 1), soft = 0.15, speed = 1 / (1 - soft)
        if x < soft { return speed * x * x / (2 * soft) }
        if x > 1 - soft { return 1 - speed * (1 - x) * (1 - x) / (2 * soft) }
        return speed * (x - soft / 2)
    }
}
