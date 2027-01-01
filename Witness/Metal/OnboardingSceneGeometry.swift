import Foundation
import simd

// The onboarding set: a studio corner with a tall window, a door, and a bench holding a mirror ball,
// a grey ball and a chart. Built once, off the main thread, as three buffers: triangles, points, lines.

// MARK: - GPU layouts (byte-exact with Onboarding.metal)

struct OnboardingSurfaceVertex {
    var px, py, pz: Float
    var nx, ny, nz: Float
    var bu, bv: Float
    var material: Float
    var albedo: Float
}

struct OnboardingLine {
    var ax, ay, az: Float
    var width: Float
    var bx, by, bz: Float
    var alpha: Float
    var group: Float
    var start: Float
    var end: Float
    var pad: Float = 0

    init(
        _ a: SIMD3<Float>, _ b: SIMD3<Float>,
        width: Float, alpha: Float, group: Float = 0, start: Float = 0, end: Float = 0
    ) {
        ax = a.x; ay = a.y; az = a.z
        bx = b.x; by = b.y; bz = b.z
        self.width = width
        self.alpha = alpha
        self.group = group
        self.start = start
        self.end = end
    }
}

struct OnboardingPoint {
    var px, py, pz: Float
    var nx, ny, nz: Float
    var seed: Float
    var albedo: Float
}

// MARK: - The camera path

/// A smooth curve through a few hand-placed keys, resampled so equal steps cover equal distance.
struct OnboardingCameraPath: Sendable {
    /// What the phone is pointed at.
    static let subject = SIMD3<Float>(-0.02, 1.07, 0)

    private let samples: [SIMD3<Float>]

    init() {
        let keys: [SIMD3<Float>] = [
            SIMD3(-1.20, 1.98, -0.95),
            SIMD3(-1.36, 1.72, 0.10),
            SIMD3(-1.02, 1.42, 1.12),
            SIMD3(-0.10, 1.24, 1.66),
            SIMD3(0.98, 1.36, 1.44),
            SIMD3(1.58, 1.66, 0.56),
            SIMD3(1.40, 1.88, -0.62),
        ]
        var dense: [SIMD3<Float>] = []
        for i in 0..<(keys.count - 1) {
            let p0 = keys[max(i - 1, 0)], p1 = keys[i], p2 = keys[i + 1], p3 = keys[min(i + 2, keys.count - 1)]
            for step in 0..<64 {
                let t = Float(step) / 64
                let t2 = t * t, t3 = t2 * t
                let a = p1 * 2
                let b = (p2 - p0) * t
                let c = (p0 * 2 - p1 * 5 + p2 * 4 - p3) * t2
                let d = (p1 * 3 - p0 - p2 * 3 + p3) * t3
                dense.append((a + b + c + d) * 0.5)
            }
        }
        dense.append(keys[keys.count - 1])

        var lengths: [Float] = [0]
        for i in 1..<dense.count {
            lengths.append(lengths[i - 1] + simd_distance(dense[i], dense[i - 1]))
        }
        let total = lengths[lengths.count - 1]
        var even: [SIMD3<Float>] = []
        var cursor = 0
        for i in 0...200 {
            let want = total * Float(i) / 200
            while cursor < dense.count - 2, lengths[cursor + 1] < want { cursor += 1 }
            let span = max(lengths[cursor + 1] - lengths[cursor], 1e-6)
            even.append(simd_mix(dense[cursor], dense[cursor + 1], SIMD3(repeating: (want - lengths[cursor]) / span)))
        }
        samples = even
    }

    func position(_ s: Float) -> SIMD3<Float> {
        let x = min(max(s, 0), 1) * Float(samples.count - 1)
        let i = min(Int(x), samples.count - 2)
        return simd_mix(samples[i], samples[i + 1], SIMD3(repeating: x - Float(i)))
    }
}

// MARK: - The set

struct OnboardingRoom: Sendable {
    private(set) var surfaces: [OnboardingSurfaceVertex] = []
    private(set) var points: [OnboardingPoint] = []
    /// Edges of the set, white.
    private(set) var edges: [OnboardingLine] = []
    /// The path the phone travels, its drop lines and its keys, red.
    private(set) var path: [OnboardingLine] = []
    /// The phone, its two views, focus and sound, in the phone's own space.
    private(set) var phone: [OnboardingLine] = []
    let cameraPath = OnboardingCameraPath()

    /// Phone body centre and half size, metres, with the back lens at the origin.
    static let bodyCentre = SIMD3<Float>(0.022, -0.052, 0.007)
    static let bodyHalf = SIMD3<Float>(0.0375, 0.078, 0.0045)

    private var random = Noise()

    private enum Material: Float {
        case plain, floor, glass, chrome, matteBall, bars
    }

    /// Small repeatable generator, so the set looks the same on every launch.
    private struct Noise {
        private var state: UInt32 = 0x2F6E2B1
        mutating func next() -> Float {
            state ^= state << 13
            state ^= state >> 17
            state ^= state << 5
            return Float(state >> 8) / 16_777_216
        }
        mutating func signed() -> Float { next() * 2 - 1 }
    }

    init() {
        surfaces.reserveCapacity(60_000)
        points.reserveCapacity(26_000)
        buildShell()
        buildWindow()
        buildDoor()
        buildBench()
        buildPath()
        buildPhone()
    }

    // MARK: Walls and floor

    private static let wall: Float = -1.9
    private static let wallEnd: Float = 2.4
    private static let height: Float = 3.8
    private static let thickness: Float = 0.12

    private mutating func buildShell() {
        let w = Self.wall, e = Self.wallEnd, h = Self.height, t = Self.thickness
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)

        quad(SIMD3(w, 0, w), x * (e - w), z * (e - w), normal: y, albedo: 0.36, material: .floor, cell: 0.24, density: 260)

        // Left wall, around the window.
        let wz0: Float = -1.30, wz1: Float = 1.10, wy0: Float = 0.88, wy1: Float = 3.20
        quad(SIMD3(w, 0, w), z * (e - w), y * wy0, normal: x, albedo: 0.60, cell: 0.21, density: 330)
        quad(SIMD3(w, wy1, w), z * (e - w), y * (h - wy1), normal: x, albedo: 0.60, cell: 0.21, density: 330)
        quad(SIMD3(w, wy0, w), z * (wz0 - w), y * (wy1 - wy0), normal: x, albedo: 0.60, cell: 0.21, density: 330)
        quad(SIMD3(w, wy0, wz1), z * (e - wz1), y * (wy1 - wy0), normal: x, albedo: 0.60, cell: 0.21, density: 330)

        // Back wall, around the door.
        let dx0: Float = 0.62, dx1: Float = 1.50, dh: Float = 2.10
        quad(SIMD3(w, dh, w), x * (e - w), y * (h - dh), normal: z, albedo: 0.60, cell: 0.21, density: 330)
        quad(SIMD3(w, 0, w), x * (dx0 - w), y * dh, normal: z, albedo: 0.60, cell: 0.21, density: 330)
        quad(SIMD3(dx1, 0, w), x * (e - dx1), y * dh, normal: z, albedo: 0.60, cell: 0.21, density: 330)

        // Cut faces along the top and the two open ends.
        quad(SIMD3(w - t, h, w - t), x * (e - w + t), z * t, normal: y, albedo: 0.42, cell: 3, density: 0)
        quad(SIMD3(w - t, h, w), x * t, z * (e - w), normal: y, albedo: 0.42, cell: 3, density: 0)
        quad(SIMD3(e, 0, w - t), z * t, y * h, normal: x, albedo: 0.30, cell: 3, density: 0)
        quad(SIMD3(w - t, 0, e), x * t, y * h, normal: z, albedo: 0.30, cell: 3, density: 0)
        // Outer faces, so nothing shows through the set from behind.
        quad(SIMD3(w - t, 0, w - t), x * (e - w + t), y * h, normal: -z, albedo: 0.10, cell: 3, density: 0)
        quad(SIMD3(w - t, 0, w - t), z * (e - w + t), y * h, normal: -x, albedo: 0.10, cell: 3, density: 0)

        // Skirting.
        let sk: Float = 0.11, sd: Float = 0.018
        box(SIMD3(w, 0, w), SIMD3(w + sd, sk, e), albedo: 0.46, density: 0, outline: 0)
        box(SIMD3(w, 0, w), SIMD3(dx0 - 0.07, sk, w + sd), albedo: 0.46, density: 0, outline: 0)
        box(SIMD3(dx1 + 0.07, 0, w), SIMD3(e, sk, w + sd), albedo: 0.46, density: 0, outline: 0)
        edge(SIMD3(w + sd, sk, w + sd), SIMD3(w + sd, sk, e), 0.34)
        edge(SIMD3(w + sd, sk, w + sd), SIMD3(dx0 - 0.07, sk, w + sd), 0.34)
        edge(SIMD3(dx1 + 0.07, sk, w + sd), SIMD3(e, sk, w + sd), 0.34)
        edge(SIMD3(w + sd, 0, w + sd), SIMD3(w + sd, 0, e), 0.55)
        edge(SIMD3(w + sd, 0, w + sd), SIMD3(dx0 - 0.07, 0, w + sd), 0.55)
        edge(SIMD3(dx1 + 0.07, 0, w + sd), SIMD3(e, 0, w + sd), 0.55)

        // The section cut reads brightest, as it would on a drawing.
        edge(SIMD3(w, h, w), SIMD3(e, h, w), 0.95, 1.0)
        edge(SIMD3(w, h, w), SIMD3(w, h, e), 0.95, 1.0)
        edge(SIMD3(w - t, h, w - t), SIMD3(e, h, w - t), 0.60)
        edge(SIMD3(w - t, h, w - t), SIMD3(w - t, h, e), 0.60)
        edge(SIMD3(e, h, w), SIMD3(e, h, w - t), 0.60)
        edge(SIMD3(w, h, e), SIMD3(w - t, h, e), 0.60)
        edge(SIMD3(e, 0, w), SIMD3(e, h, w), 0.80, 1.0)
        edge(SIMD3(e, 0, w - t), SIMD3(e, h, w - t), 0.50)
        edge(SIMD3(w, 0, e), SIMD3(w, h, e), 0.80, 1.0)
        edge(SIMD3(w - t, 0, e), SIMD3(w - t, h, e), 0.50)
        edge(SIMD3(w, sk, w), SIMD3(w, h, w), 0.70)
    }

    // MARK: Window

    private mutating func buildWindow() {
        let w = Self.wall
        let z0: Float = -1.30, z1: Float = 1.10, y0: Float = 0.88, y1: Float = 3.20
        let deep = w - 0.09
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)

        quad(SIMD3(deep, y0, z0), z * (z1 - z0), y * (y1 - y0), normal: x, albedo: 1, material: .glass, cell: 4, density: 0)
        // Reveals.
        quad(SIMD3(deep, y0, z0), x * 0.09, z * (z1 - z0), normal: y, albedo: 0.7, cell: 0.3, density: 260)
        quad(SIMD3(deep, y1, z0), x * 0.09, z * (z1 - z0), normal: -y, albedo: 0.4, cell: 0.3, density: 0)
        quad(SIMD3(deep, y0, z0), x * 0.09, y * (y1 - y0), normal: z, albedo: 0.6, cell: 0.3, density: 260)
        quad(SIMD3(deep, y0, z1), x * 0.09, y * (y1 - y0), normal: -z, albedo: 0.6, cell: 0.3, density: 260)

        let bar: Float = 0.017, front = w - 0.045
        for i in 0...4 {
            let at = z0 + (z1 - z0) * Float(i) / 4
            let half = i == 0 || i == 4 ? bar * 1.6 : bar
            box(SIMD3(deep, y0, max(at - half, z0)), SIMD3(front, y1, min(at + half, z1)), albedo: 0.05, density: 900, outline: 0, material: .bars)
            edge(SIMD3(front, y0, at), SIMD3(front, y1, at), i == 0 || i == 4 ? 0.85 : 0.60)
        }
        for i in 0...5 {
            let at = y0 + (y1 - y0) * Float(i) / 5
            let half = i == 0 || i == 5 ? bar * 1.6 : bar
            box(SIMD3(deep, max(at - half, y0), z0), SIMD3(front, min(at + half, y1), z1), albedo: 0.05, density: 900, outline: 0, material: .bars)
            edge(SIMD3(front, at, z0), SIMD3(front, at, z1), i == 0 || i == 5 ? 0.85 : 0.60)
        }
        box(SIMD3(w - 0.02, y0 - 0.045, z0 - 0.06), SIMD3(w + 0.07, y0, z1 + 0.06), albedo: 0.62, density: 700, outline: 0.62)
        for (at, a) in [(z0, y0), (z1, y0), (z0, y1), (z1, y1)] {
            edge(SIMD3(w, a, at), SIMD3(front, a, at), 0.5)
        }
        edge(SIMD3(w, y1, z0), SIMD3(w, y1, z1), 0.75)
        edge(SIMD3(w, y0, z0), SIMD3(w, y1, z0), 0.75)
        edge(SIMD3(w, y0, z1), SIMD3(w, y1, z1), 0.75)
    }

    // MARK: Door

    private mutating func buildDoor() {
        let w = Self.wall
        let x0: Float = 0.62, x1: Float = 1.50, h: Float = 2.10
        let leaf = w - 0.05
        let x = SIMD3<Float>(1, 0, 0), y = SIMD3<Float>(0, 1, 0), z = SIMD3<Float>(0, 0, 1)

        quad(SIMD3(x0, 0, leaf), x * (x1 - x0), y * h, normal: z, albedo: 0.17, cell: 0.21, density: 330)
        quad(SIMD3(x0, 0, leaf), z * 0.05, y * h, normal: x, albedo: 0.3, cell: 0.3, density: 0)
        quad(SIMD3(x1, 0, leaf), z * 0.05, y * h, normal: -x, albedo: 0.3, cell: 0.3, density: 0)
        quad(SIMD3(x0, h, leaf), z * 0.05, x * (x1 - x0), normal: -y, albedo: 0.3, cell: 0.3, density: 0)

        let c: Float = 0.07, d: Float = 0.02
        box(SIMD3(x0 - c, 0, w), SIMD3(x0, h, w + d), albedo: 0.52, density: 700, outline: 0)
        box(SIMD3(x1, 0, w), SIMD3(x1 + c, h, w + d), albedo: 0.52, density: 700, outline: 0)
        box(SIMD3(x0 - c, h, w), SIMD3(x1 + c, h + c, w + d), albedo: 0.52, density: 700, outline: 0)
        let f = w + d
        edge(SIMD3(x0 - c, 0, f), SIMD3(x0 - c, h + c, f), 0.62)
        edge(SIMD3(x1 + c, 0, f), SIMD3(x1 + c, h + c, f), 0.62)
        edge(SIMD3(x0 - c, h + c, f), SIMD3(x1 + c, h + c, f), 0.62)
        edge(SIMD3(x0, 0, f), SIMD3(x0, h, f), 0.80)
        edge(SIMD3(x1, 0, f), SIMD3(x1, h, f), 0.80)
        edge(SIMD3(x0, h, f), SIMD3(x1, h, f), 0.80)
        for (low, high) in [(Float(0.22), Float(0.94)), (Float(1.10), Float(1.92))] {
            rectangle(SIMD3(x0 + 0.13, low, leaf + 0.002), x * (x1 - x0 - 0.26), y * (high - low), 0.42)
        }
        box(SIMD3(x0 + 0.05, 1.00, leaf), SIMD3(x0 + 0.17, 1.025, leaf + 0.045), albedo: 0.7, density: 0, outline: 0.8)
    }

    // MARK: Bench, balls and chart

    private mutating func buildBench() {
        box(SIMD3(-0.58, 0, -0.32), SIMD3(0.58, 0.865, 0.32), albedo: 0.13, density: 1500, outline: 0.72, cell: 0.13, floor: false)
        box(SIMD3(-0.61, 0.865, -0.35), SIMD3(0.61, 0.91, 0.35), albedo: 0.44, density: 2600, outline: 1.0, cell: 0.10)

        let ballRadius: Float = 0.135
        for (centre, material, albedo) in [
            (SIMD3<Float>(-0.30, 1.14, 0.00), Material.chrome, Float(0.6)),
            (SIMD3<Float>(0.29, 1.14, -0.06), Material.matteBall, Float(0.46)),
        ] {
            sphere(centre, ballRadius, material: material, albedo: albedo)
            stand(SIMD3(centre.x, 0.91, centre.z), top: centre.y - ballRadius + 0.004)
        }
        buildChart()
    }

    private mutating func stand(_ foot: SIMD3<Float>, top: Float) {
        let sides = 18
        func ring(_ i: Int, _ r: Float, _ y: Float) -> SIMD3<Float> {
            let a = Float(i) / Float(sides) * 2 * .pi
            return SIMD3(foot.x + cos(a) * r, y, foot.z + sin(a) * r)
        }
        let base: Float = 0.055, stem: Float = 0.011, rise = foot.y + 0.012
        for i in 0..<sides {
            let a = Float(i) / Float(sides) * 2 * Float.pi + .pi / Float(sides)
            let out = SIMD3<Float>(cos(a), 0, sin(a))
            face(ring(i, base, foot.y), ring(i + 1, base, foot.y), ring(i + 1, base, rise), ring(i, base, rise), normal: out, albedo: 0.06)
            face(ring(i, stem, rise), ring(i + 1, stem, rise), ring(i + 1, stem, top), ring(i, stem, top), normal: out, albedo: 0.06)
            triangle(ring(i, base, rise), ring(i + 1, base, rise), SIMD3(foot.x, rise, foot.z), normal: SIMD3(0, 1, 0), albedo: 0.06)
            edge(ring(i, base, rise), ring(i + 1, base, rise), 0.6)
        }
        edge(SIMD3(foot.x, rise, foot.z), SIMD3(foot.x, top, foot.z), 0.6)
    }

    private mutating func buildChart() {
        let turn: Float = 0.10, lean: Float = 0.30
        let right = SIMD3<Float>(cos(turn), 0, -sin(turn))
        let toward = SIMD3<Float>(sin(turn), 0, cos(turn))
        let up = SIMD3<Float>(0, cos(lean), 0) - toward * sin(lean)
        let normal = simd_normalize(simd_cross(right, up))
        let size = SIMD2<Float>(0.31, 0.215)
        let corner = SIMD3<Float>(0.0, 0.912, 0.215) - right * (size.x / 2)
        quad(corner, right * size.x, up * size.y, normal: normal, albedo: 0.04, cell: 0.06, density: 0)
        quad(corner - normal * 0.006, right * size.x, up * size.y, normal: -normal, albedo: 0.04, cell: 1, density: 0)

        // Four rows of six, light to dark along the bottom row as on a real chart.
        let tones: [[Float]] = [
            [0.90, 0.58, 0.36, 0.19, 0.09, 0.03],
            [0.06, 0.24, 0.12, 0.60, 0.19, 0.20],
            [0.35, 0.12, 0.19, 0.06, 0.36, 0.43],
            [0.10, 0.36, 0.19, 0.14, 0.24, 0.43],
        ]
        let gap: Float = 0.0075
        let cell = SIMD2<Float>((size.x - gap * 7) / 6, (size.y - gap * 5) / 4)
        for row in 0..<4 {
            for column in 0..<6 {
                let o = corner + normal * 0.0015
                    + right * (gap + (cell.x + gap) * Float(column))
                    + up * (gap + (cell.y + gap) * Float(row))
                quad(o, right * cell.x, up * cell.y, normal: normal, albedo: tones[row][column], cell: 1, density: 9000)
            }
        }
        rectangle(corner + normal * 0.002, right * size.x, up * size.y, 1.0)
        for i in 1..<6 {
            let o = corner + normal * 0.002 + right * (size.x * Float(i) / 6)
            edge(o, o + up * size.y, 0.55)
        }
        for i in 1..<4 {
            let o = corner + normal * 0.002 + up * (size.y * Float(i) / 4)
            edge(o, o + right * size.x, 0.55)
        }
    }

    // MARK: Path and phone

    private mutating func buildPath() {
        let count = 160
        for i in 0..<count {
            let s0 = Float(i) / Float(count), s1 = Float(i + 1) / Float(count)
            let a = cameraPath.position(s0), b = cameraPath.position(s1)
            path.append(OnboardingLine(a, b, width: 2.0, alpha: 1, start: s0, end: s1))
            path.append(OnboardingLine(SIMD3(a.x, 0.004, a.z), SIMD3(b.x, 0.004, b.z), width: 0.8, alpha: 0.42, start: s0, end: s1))
        }
        for i in 0...8 {
            let s = 0.03 + 0.94 * Float(i) / 8
            let p = cameraPath.position(s)
            path.append(OnboardingLine(p, SIMD3(p.x, 0.004, p.z), width: 0.6, alpha: 0.36, start: s, end: s))
            path.append(OnboardingLine(p, p, width: 5.0, alpha: 1, start: s, end: s))
        }
    }

    private mutating func buildPhone() {
        // Body: two rounded outlines and the lens block.
        let c = Self.bodyCentre, h = Self.bodyHalf
        let corner: Float = 0.013
        var outline: [SIMD2<Float>] = []
        for (sx, sy, from) in [(Float(1), Float(1), Float(0)), (-1, 1, 1), (-1, -1, 2), (1, -1, 3)] {
            for k in 0...5 {
                let a = (from + Float(k) / 5) * .pi / 2
                outline.append(SIMD2(sx * (h.x - corner) + cos(a) * corner, sy * (h.y - corner) + sin(a) * corner))
            }
        }
        for i in outline.indices {
            let a = outline[i], b = outline[(i + 1) % outline.count]
            for z in [-h.z, h.z] {
                phone.append(OnboardingLine(c + SIMD3(a.x, a.y, z), c + SIMD3(b.x, b.y, z), width: 1.1, alpha: z < 0 ? 0.8 : 1))
            }
        }
        for sx in [Float(-1), 1] {
            for sy in [Float(-1), 1] {
                let p = SIMD2(sx * h.x, sy * (h.y - corner))
                phone.append(OnboardingLine(c + SIMD3(p.x, p.y, -h.z), c + SIMD3(p.x, p.y, h.z), width: 0.7, alpha: 0.7))
            }
        }
        for (o, r) in [(SIMD2<Float>(0, 0), Float(0.0085)), (SIMD2(0, 0), 0.004), (SIMD2(0, -0.021), 0.0085), (SIMD2(0.020, -0.0105), 0.0085)] {
            for k in 0..<14 {
                let a = Float(k) / 14 * 2 * .pi, b = Float(k + 1) / 14 * 2 * .pi
                phone.append(OnboardingLine(
                    SIMD3(o.x + cos(a) * r, o.y + sin(a) * r, c.z - h.z - 0.001),
                    SIMD3(o.x + cos(b) * r, o.y + sin(b) * r, c.z - h.z - 0.001),
                    width: 0.7, alpha: 0.8
                ))
            }
        }

        // The two views. Unit pyramids: xy spans the lens, z is the distance.
        let corners: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, 1)]
        for group in [Float(1), 2] {
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) % 4]
                phone.append(OnboardingLine(.zero, SIMD3(a.x, a.y, 1), width: 0.8, alpha: 0.75, group: group))
                phone.append(OnboardingLine(SIMD3(a.x, a.y, 1), SIMD3(b.x, b.y, 1), width: 1.1, alpha: 1, group: group))
            }
        }
        // Depth steps inside the front view.
        for step in [Float(0.52), 0.68, 0.84] {
            for i in 0..<4 {
                let a = corners[i], b = corners[(i + 1) % 4]
                phone.append(OnboardingLine(SIMD3(a.x, a.y, step), SIMD3(b.x, b.y, step), width: 0.8, alpha: 0.8, group: 3))
            }
        }
        // Focus: the optical axis with a tick every tenth, and brackets round what is in focus. Metres across.
        phone.append(OnboardingLine(.zero, SIMD3(0, 0, 1), width: 0.8, alpha: 0.9, group: 4))
        for i in 1..<10 {
            let z = Float(i) / 10, half: Float = i == 5 ? 0.034 : 0.017
            phone.append(OnboardingLine(SIMD3(-half, 0, z), SIMD3(half, 0, z), width: 0.8, alpha: 0.9, group: 4))
        }
        let bracket = SIMD2<Float>(0.54, 0.27), arm: Float = 0.10
        for c in corners {
            let p = SIMD3(c.x * bracket.x, c.y * bracket.y, 1)
            phone.append(OnboardingLine(p, p - SIMD3(c.x * arm, 0, 0), width: 1.5, alpha: 1, group: 4))
            phone.append(OnboardingLine(p, p - SIMD3(0, c.y * arm, 0), width: 1.5, alpha: 1, group: 4))
        }
        // Sound: a ring of ticks around the phone.
        for i in 0..<144 {
            let s = Float(i) / 144, a = s * 2 * .pi
            let p = SIMD3<Float>(sin(a), cos(a), 0)
            phone.append(OnboardingLine(p, p, width: 1.0, alpha: i % 12 == 0 ? 1 : 0.8, group: 5, start: s, end: s))
        }
        // From the lens to the corners of what it films.
        for c in corners {
            phone.append(OnboardingLine(SIMD3(c.x * 0.09, c.y * 0.09, 0.09), SIMD3(c.x, c.y, 1), width: 0.6, alpha: 0.30, group: 6))
        }
    }

    // MARK: Primitives

    private mutating func edge(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ alpha: Float, _ width: Float = 0.7) {
        edges.append(OnboardingLine(a, b, width: width, alpha: alpha))
    }

    private mutating func rectangle(_ o: SIMD3<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>, _ alpha: Float) {
        edge(o, o + u, alpha)
        edge(o + u, o + u + v, alpha)
        edge(o + u + v, o + v, alpha)
        edge(o + v, o, alpha)
    }

    private mutating func vertex(
        _ p: SIMD3<Float>, _ n: SIMD3<Float>, _ bary: SIMD2<Float>, _ albedo: Float, _ material: Material
    ) {
        surfaces.append(OnboardingSurfaceVertex(
            px: p.x, py: p.y, pz: p.z, nx: n.x, ny: n.y, nz: n.z,
            bu: bary.x, bv: bary.y, material: material.rawValue, albedo: albedo
        ))
    }

    private mutating func triangle(
        _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>,
        normal: SIMD3<Float>, albedo: Float, material: Material = .plain
    ) {
        vertex(a, normal, SIMD2(1, 0), albedo, material)
        vertex(b, normal, SIMD2(0, 1), albedo, material)
        vertex(c, normal, SIMD2(0, 0), albedo, material)
    }

    private mutating func face(
        _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>,
        normal: SIMD3<Float>, albedo: Float
    ) {
        triangle(a, b, c, normal: normal, albedo: albedo)
        triangle(a, c, d, normal: normal, albedo: albedo)
    }

    /// A flat patch cut into uneven triangles, the way a scan meshes a wall, plus its share of points.
    private mutating func quad(
        _ o: SIMD3<Float>, _ u: SIMD3<Float>, _ v: SIMD3<Float>, normal: SIMD3<Float>,
        albedo: Float, material: Material = .plain, cell: Float, density: Float
    ) {
        let lu = simd_length(u), lv = simd_length(v)
        let nu = max(1, Int((lu / cell).rounded())), nv = max(1, Int((lv / cell).rounded()))
        var grid: [SIMD3<Float>] = []
        grid.reserveCapacity((nu + 1) * (nv + 1))
        for j in 0...nv {
            for i in 0...nu {
                var s = Float(i), t = Float(j)
                if i > 0 && i < nu { s += random.signed() * 0.30 }
                if j > 0 && j < nv { t += random.signed() * 0.30 }
                grid.append(o + u * (s / Float(nu)) + v * (t / Float(nv)))
            }
        }
        for j in 0..<nv {
            for i in 0..<nu {
                let a = grid[j * (nu + 1) + i], b = grid[j * (nu + 1) + i + 1]
                let d = grid[(j + 1) * (nu + 1) + i], c = grid[(j + 1) * (nu + 1) + i + 1]
                if random.next() < 0.5 {
                    triangle(a, b, c, normal: normal, albedo: albedo, material: material)
                    triangle(a, c, d, normal: normal, albedo: albedo, material: material)
                } else {
                    triangle(a, b, d, normal: normal, albedo: albedo, material: material)
                    triangle(b, c, d, normal: normal, albedo: albedo, material: material)
                }
            }
        }

        guard density > 0 else { return }
        let spacing = 1 / density.squareRoot()
        let pu = max(1, Int((lu / spacing).rounded())), pv = max(1, Int((lv / spacing).rounded()))
        for j in 0..<pv {
            for i in 0..<pu {
                let s = (Float(i) + 0.5 + random.signed() * 0.34) / Float(pu)
                let t = (Float(j) + 0.5 + random.signed() * 0.34) / Float(pv)
                point(o + u * s + v * t, normal, albedo)
            }
        }
    }

    private mutating func point(_ p: SIMD3<Float>, _ n: SIMD3<Float>, _ albedo: Float) {
        points.append(OnboardingPoint(
            px: p.x, py: p.y, pz: p.z, nx: n.x, ny: n.y, nz: n.z, seed: random.next() * 0.97, albedo: albedo
        ))
    }

    private mutating func box(
        _ low: SIMD3<Float>, _ high: SIMD3<Float>, albedo: Float, density: Float, outline: Float,
        cell: Float = 4, floor: Bool = true, material: Material = .plain
    ) {
        let d = high - low
        let x = SIMD3<Float>(d.x, 0, 0), y = SIMD3<Float>(0, d.y, 0), z = SIMD3<Float>(0, 0, d.z)
        quad(low + z, x, y, normal: SIMD3(0, 0, 1), albedo: albedo, material: material, cell: cell, density: density)
        quad(low + x, z, y, normal: SIMD3(1, 0, 0), albedo: albedo, material: material, cell: cell, density: density)
        quad(low + y, x, z, normal: SIMD3(0, 1, 0), albedo: albedo, material: material, cell: cell, density: density)
        quad(low, x, y, normal: SIMD3(0, 0, -1), albedo: albedo, material: material, cell: cell, density: 0)
        quad(low, z, y, normal: SIMD3(-1, 0, 0), albedo: albedo, material: material, cell: cell, density: density)
        if floor { quad(low, x, z, normal: SIMD3(0, -1, 0), albedo: albedo, material: material, cell: cell, density: 0) }

        guard outline > 0 else { return }
        rectangle(low, x, z, outline * 0.8)
        rectangle(low + y, x, z, outline)
        for corner in [low, low + x, low + z, low + x + z] { edge(corner, corner + y, outline) }
    }

    /// A ball meshed from an icosahedron: smooth in outline, with the coarser scan triangles drawn on it.
    private mutating func sphere(_ centre: SIMD3<Float>, _ radius: Float, material: Material, albedo: Float) {
        let g: Float = (1 + Float(5).squareRoot()) / 2
        let corners: [SIMD3<Float>] = [
            SIMD3(-1, g, 0), SIMD3(1, g, 0), SIMD3(-1, -g, 0), SIMD3(1, -g, 0),
            SIMD3(0, -1, g), SIMD3(0, 1, g), SIMD3(0, -1, -g), SIMD3(0, 1, -g),
            SIMD3(g, 0, -1), SIMD3(g, 0, 1), SIMD3(-g, 0, -1), SIMD3(-g, 0, 1),
        ].map(simd_normalize)
        let faces: [(Int, Int, Int)] = [
            (0, 11, 5), (0, 5, 1), (0, 1, 7), (0, 7, 10), (0, 10, 11),
            (1, 5, 9), (5, 11, 4), (11, 10, 2), (10, 7, 6), (7, 1, 8),
            (3, 9, 4), (3, 4, 2), (3, 2, 6), (3, 6, 8), (3, 8, 9),
            (4, 9, 5), (2, 4, 11), (6, 2, 10), (8, 6, 7), (9, 8, 1),
        ]
        let coarse = 4, fine = 4

        func split(
            _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, into n: Int,
            _ emit: (SIMD3<Float>, SIMD3<Float>, SIMD3<Float>) -> Void
        ) {
            // Weights of a, b, c for every small triangle.
            for j in 0..<n {
                for i in 0..<(n - j) {
                    let x = Float(i) / Float(n), y = Float(j) / Float(n), step = 1 / Float(n)
                    let p = SIMD3(1 - x - y, x, y)
                    let q = SIMD3(1 - x - step - y, x + step, y)
                    let r = SIMD3(1 - x - y - step, x, y + step)
                    emit(p, q, r)
                    if i < n - j - 1 {
                        emit(q, SIMD3(1 - x - y - 2 * step, x + step, y + step), r)
                    }
                }
            }
        }

        var out: [(SIMD3<Float>, SIMD2<Float>)] = []
        out.reserveCapacity(20 * coarse * coarse * fine * fine * 3)
        for (ia, ib, ic) in faces {
            let a = corners[ia], b = corners[ib], c = corners[ic]
            split(a, b, c, into: coarse) { wp, wq, wr in
                let p = simd_normalize(a * wp.x + b * wp.y + c * wp.z)
                let q = simd_normalize(a * wq.x + b * wq.y + c * wq.z)
                let r = simd_normalize(a * wr.x + b * wr.y + c * wr.z)
                split(p, q, r, into: fine) { w1, w2, w3 in
                    for w in [w1, w2, w3] {
                        out.append((simd_normalize(p * w.x + q * w.y + r * w.z), SIMD2(w.x, w.y)))
                    }
                }
            }
        }
        for (n, bary) in out { vertex(centre + n * radius, n, bary, albedo, material) }

        // Points on an even spiral.
        let count = 760
        for i in 0..<count {
            let y = 1 - 2 * (Float(i) + 0.5) / Float(count)
            let r = (1 - y * y).squareRoot()
            let a = Float(i) * 2.3999632
            let n = SIMD3(cos(a) * r, y, sin(a) * r)
            point(centre + n * radius, n, albedo)
        }
    }
}