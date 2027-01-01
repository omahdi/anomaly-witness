import Foundation

/// Keep the two opt-in stereo flags plain JSON booleans, including in older Codable snapshots.
@propertyWrapper
struct StereoDepthFlag: Codable, Equatable, Sendable {
    var wrappedValue: Bool

    init(wrappedValue: Bool) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try Bool(from: decoder) }
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension KeyedDecodingContainer {
    func decode(_ type: StereoDepthFlag.Type, forKey key: Key) throws -> StereoDepthFlag {
        try decodeIfPresent(type, forKey: key) ?? StereoDepthFlag(wrappedValue: false)
    }
}

/// Discovered hardware capabilities of the current device (or `simulatorProfile` in Simulator).
struct Gear: Codable, Equatable, Sendable {
    struct Format: Codable, Hashable, Sendable {
        let width: Int
        let height: Int
        let least: Double
        let most: Double
        let colours: [Setup.Colour]
        let beside: Bool
        let depth: Bool
        let binned: Bool
        let stabilisations: [Int]
        var minISO: Double = 20
        var maxISO: Double = 3200
        var minExposureS: Double = 1.0 / 50_000.0
        var maxExposureS: Double = 0.5
        var supportsLowLightNR: Bool = false
    }

    struct Lens: Codable, Equatable, Sendable {
        let front: Bool
        let name: String // "ultra wide", "wide", "telephoto", "lidar", "truedepth"
        let formats: [Format]
        let straightens: Bool
        let apertures: [Double]
        let iso: [Double]
        var angle: Double = 0.0
        var focalLength35mm: Double = 0.0
        var minFocusDistanceMM: Int = 0
        var defaultAperture: Double = 1.8
    }

    let lenses: [Lens]
    let live: [Format]
    let together: [[String]]
    let proRes: Bool
    var deviceModel: String = "iPhone"
    var osVersion: String = ""
    var supportsMultiCam: Bool = true
    var supportsAppleLog2: Bool = false
    var supportsProResRAW: Bool = false
    var supportsFOA: Bool = false
    var supportsStereoAudio: Bool = true
    var supportsWindNoiseRemoval: Bool = false
    var supportsObjectCapture: Bool = false
    var supportsPhotogrammetry: Bool = false
    var supportsRoomPlan: Bool = false
    var supportsFaceTracking: Bool = false
    var supportsSceneReconstruction: Bool = false
    var supportsConstantColor: Bool = false
    var supportsProRAW: Bool = false
    var supportsExternalStorage: Bool = false
    var supportsExternalSync: Bool = false
    var supportsCameraControl: Bool = false
    var supportsSmudgeDetection: Bool = false
    @StereoDepthFlag var supportsStereoDepth: Bool = false
    var isSimulated: Bool = false

    static let rates: [Double] = [24.0, 25, 30, 48, 50, 60, 100, 120, 240]

    func lens(front: Bool, _ name: String) -> Lens? {
        lenses.first { $0.front == front && $0.name == name }
    }

    func names(front: Bool) -> [String] {
        lenses.filter {
            $0.front == front && $0.name != "lidar" &&
            !($0.front && $0.name == "wide" && lens(front: true, "truedepth") != nil)
        }.map(\.name)
    }

    var laser: Bool { lens(front: false, "lidar") != nil }
    var trueDepth: Bool { lens(front: true, "truedepth") != nil }
    var isEmpty: Bool { lenses.isEmpty }

    func deviceCapabilities() -> [String: Bool] {
        [
            "lidar": laser,
            "truedepth": trueDepth,
            "multicam": supportsMultiCam,
            "stereo_depth": supportsStereoDepth,
            "apple_log": lenses.contains { $0.formats.contains { $0.colours.contains(.log) } },
            "apple_log_2": lenses.contains { $0.formats.contains { $0.colours.contains(.log2) } },
            "variable_aperture": lenses.contains { $0.apertures.count > 1 },
        ]
    }

    func zoom(_ name: String) -> String? {
        if let f = lens(front: false, name)?.focalLength35mm, let wf = lens(front: false, "wide")?.focalLength35mm, f > 0, wf > 0 {
            let x = f / wf
            if x < 0.8 { return "0.5×" }
            if x < 1.25 { return "1×" }
            if x < 2.8 { return "\(((x * 2).rounded() / 2).formatted())×" }
            return "\(Int(x.rounded()))×"
        }
        guard let w = lens(front: false, "wide")?.angle, let a = lens(front: false, name)?.angle, w > 0, a > 0 else { return nil }
        let x = tan(w * .pi / 360) / tan(a * .pi / 360)
        return x < 0.95 ? "0.5×" : x < 2.8 ? "\(((x * 2).rounded() / 2).formatted())×" : "\(Int(x.rounded()))×"
    }

    func focalLabel(front: Bool, _ name: String) -> String? {
        guard let f = lens(front: front, name)?.focalLength35mm, f > 0 else { return nil }
        return "\(Int(f.rounded())) mm"
    }

    func formats(_ s: Setup, _ c: KeyPath<Setup, Setup.Camera>) -> [Format] {
        if c == \Setup.back && s.live && s.back.lens == "wide" && !live.isEmpty { return live }
        return lens(front: c == \Setup.face, s[keyPath: c].lens)?.formats ?? []
    }

    static func sizes(_ f: [Format]) -> [[Int]] {
        var seen = Set<[Int]>()
        let all = f.map { [$0.width, $0.height] }.filter { $0[0] * $0[1] >= 1280 * 720 && seen.insert($0).inserted }
        return all.sorted { a, b in
            let x = a[0] * a[1], y = b[0] * b[1]
            return x == y ? a[0] > b[0] : x > y
        }
    }

    private static func fit(_ f: [Format], _ c: Setup.Camera) -> [Format] {
        f.filter { $0.width == c.width && $0.height == c.height }
    }

    static func rates(_ f: [Format], _ c: Setup.Camera) -> [Double] {
        rates.filter { r in fit(f, c).contains { $0.least <= r && $0.most >= r } }
    }

    static func colours(_ f: [Format], _ c: Setup.Camera) -> [Setup.Colour] {
        Setup.Colour.allCases.filter { k in fit(f, c).contains { $0.colours.contains(k) && $0.least <= c.fps && $0.most >= c.fps } }
    }

    static func steadying(_ f: [Format], _ c: Setup.Camera) -> [Int] {
        Array(Set(fit(f, c).filter { $0.colours.contains(c.colour) && $0.least <= c.fps && $0.most >= c.fps }.flatMap(\.stabilisations))).sorted()
    }

    static func format(_ f: [Format], _ c: Setup.Camera, beside: Bool, depth: Bool = false) -> Format? {
        fit(f, c)
            .filter { $0.least <= c.fps && $0.most >= c.fps && $0.colours.contains(c.colour) && (!beside || $0.beside) && (!depth || $0.depth) }
            .min { a, b in a.most == b.most ? !a.binned && b.binned : a.most < b.most }
    }

    enum Kept { case size, rate, colour, nothing }

    static func nearest(_ f: [Format], _ c: Setup.Camera, keep: Kept = .nothing, beside: Bool = false) -> Setup.Camera {
        var best = c, least = Double.infinity
        for x in f where x.width * x.height >= 1280 * 720 && (!beside || x.beside) {
            for r in rates where x.least <= r && x.most >= r {
                for k in x.colours {
                    var o = 0.0
                    if x.width != c.width || x.height != c.height {
                        let xAspect = Double(max(1, x.width)) / Double(max(1, x.height))
                        let cAspect = Double(max(1, c.width)) / Double(max(1, c.height))
                        o += (keep == .size ? 1000 : 20)
                            + 10 * abs(log2(Double(x.width * x.height) / Double(max(1, c.width * c.height))))
                            + 6 * abs(log2(xAspect / cAspect))
                    }
                    if r != c.fps { o += (keep == .rate ? 1000 : 4) + 4 * abs(log2(r / max(1, c.fps))) + (r > c.fps ? 1 : 0) }
                    if k != c.colour { o += (keep == .colour ? 1000 : 6) + (k == .normal || c.colour == .normal ? 3 : 0) }
                    if o < least {
                        least = o; best = c; best.width = x.width; best.height = x.height; best.fps = r; best.colour = k
                    }
                }
            }
        }
        guard least.isFinite else { return c }
        let stabPool = beside ? f.filter(\.beside) : f
        if !steadying(stabPool, best).contains(best.stabilisation) { best.stabilisation = 0 }
        return best
    }

    func cameras(_ s: Setup, front: Bool) -> [WritableKeyPath<Setup, Setup.Camera>] {
        let second = s.second(front: front)
        return [s.lead(front: front)] + (s[keyPath: second].on ? [second] : [])
    }

    func tracks(_ s: Setup, front: Bool) -> Bool {
        !s.beside && !front && s.live && s.back.lens == "wide" && !live.isEmpty
    }

    struct Clash: Sendable {
        struct Fix: Identifiable, Sendable {
            let id = UUID()
            let title: String
            let setup: Setup
        }
        let line: String
        let ways: [Fix]
    }

    /// LiDAR depth comes from the same device as the back 1× picture.
    func lidarShared(in s: Setup, front: Bool) -> Bool {
        guard s.lidar && self.laser else { return false }
        let backWide = !s.beside && !front && s.back.lens == "wide"
        let roomWide = (s.beside || (front && s.room.on)) && s.room.lens == "wide"
        return backWide || roomWide
    }

    private func isMultiCam(_ s: Setup, front: Bool) -> Bool {
        let used = cameras(s, front: front)
        let hasRear = used.contains(\.back) || used.contains(\.room)
        let hasLaser = s.lidar && self.laser && hasRear
        let same = lidarShared(in: s, front: front)
        return used.count + (hasLaser && !same ? 1 : 0) > 1
    }

    func clash(_ s: Setup, front: Bool) -> Clash? {
        guard !lenses.isEmpty, !tracks(s, front: front) else { return nil }
        let used = cameras(s, front: front), lead = s.lead(front: front)
        let hasRear = used.contains(\.back) || used.contains(\.room)
        let hasLaser = s.lidar && self.laser && hasRear
        let same = lidarShared(in: s, front: front)
        let several = used.count + (hasLaser && !same ? 1 : 0) > 1
        func alone(_ s: Setup) -> Setup {
            s.with {
                $0.room.on = $0.beside
                if $0.beside || !front { $0.face.on = false }
                let leadWide = $0.beside ? ($0.room.lens == "wide") : (!front && $0.back.lens == "wide")
                if !leadWide { $0.lidar = false }
            }
        }
        if several && !supportsMultiCam {
            return Clash(line: "This iPhone runs one camera at a time.", ways: [.init(title: "Use one camera", setup: alone(s))])
        }
        for k in used {
            let x = s[keyPath: k], f = formats(s, k)
            if (k == \Setup.back || k == \Setup.room), same, x.lens == "wide",
               Self.format(f, x, beside: several) != nil,
               let l = lens(front: false, "lidar")?.formats,
               Self.format(l, x, beside: several, depth: true) == nil {
                let depthFormats = l.filter(\.depth)
                let calm = Self.nearest(depthFormats, x, beside: several)
                let hasCalm = calm != x
                    && Self.format(depthFormats, calm, beside: several, depth: true) != nil
                    && (!several || Self.format(f, calm, beside: true) != nil || Self.format(f, calm, beside: false) == nil)
                var ways: [Clash.Fix] = [
                    .init(title: "\(x.picture) without LiDAR", setup: s.with { $0.lidar = false }),
                ]
                let line: String
                if hasCalm {
                    let calmLabel = calm.picture == x.picture ? "\(calm.picture) \(calm.colour.name)" : calm.picture
                    ways.append(.init(title: "\(calmLabel) with LiDAR", setup: s.with { $0[keyPath: k] = calm }))
                    line = "LiDAR depth stops at \(calmLabel)."
                } else {
                    line = several
                        ? "LiDAR depth isn't available with multiple cameras here."
                        : "LiDAR depth isn't available for \(x.picture)."
                }
                return Clash(line: line, ways: ways)
            }
            guard several, Self.format(f, x, beside: true) == nil, Self.format(f, x, beside: false) != nil else { continue }
            let calm = Self.nearest(f, x, beside: true)
            let hasCalm = calm != x && Self.format(f, calm, beside: true) != nil
            let oneSetup: Setup = {
                if k == lead {
                    let a = alone(s)
                    if a.lidar, self.laser, let l = lens(front: false, "lidar")?.formats,
                       Self.format(l, x, beside: false, depth: true) == nil {
                        return a.with { $0.lidar = false }
                    }
                    return a
                }
                return s.with { $0[keyPath: k].on = false }
            }()
            var ways: [Clash.Fix] = [
                .init(title: k == lead ? "One camera in \(x.picture)" : "Turn off second camera", setup: oneSetup),
            ]
            if hasCalm {
                let calmLabel = calm.picture == x.picture ? "\(calm.picture) \(calm.colour.name)" : calm.picture
                ways.append(.init(title: "Both in \(calmLabel)", setup: s.with { $0[keyPath: k] = calm }))
            }
            let line = hasCalm
                ? "\(x.picture) only runs with one camera."
                : "This lens only runs with one camera."
            return Clash(line: line, ways: ways)
        }
        var ids = used.map { ($0 == \Setup.face ? "front " : "back ") + s[keyPath: $0].lens }
        if hasLaser {
            ids = ids.map { same && $0 == "back wide" ? "back lidar" : $0 }
            if !same { ids.append("back lidar") }
        }
        if ids.count > 1, Set(ids).count < ids.count || !together.contains(where: { Set(ids).isSubset(of: $0) }) {
            var ways: [Clash.Fix] = []
            if hasLaser {
                ways.append(.init(title: "Without LiDAR", setup: s.with { $0.lidar = false }))
            }
            if s.room.lens != "ultra wide", !s.beside, front, s.room.on, lens(front: false, "ultra wide") != nil {
                ways.append(.init(title: "Ultra wide for room", setup: s.with {
                    $0.room.lens = "ultra wide"
                    $0.room = Self.nearest(formats($0, \.room), $0.room, beside: true)
                }))
            }
            if s[keyPath: s.second(front: front)].on {
                let one = alone(s)
                if clash(one, front: front) == nil {
                    ways.append(.init(title: "One camera", setup: one))
                } else if one.lidar {
                    ways.append(.init(title: "One camera", setup: one.with { $0.lidar = false }))
                }
            }
            return Clash(line: "These lenses can't run simultaneously.", ways: ways.filter { $0.setup != s && clash($0.setup, front: front) == nil })
        }
        return nil
    }

    func easier(_ s: Setup, front: Bool) -> [Setup] {
        var out: [Setup] = []
        let lead = s.lead(front: front)
        let second = s.second(front: front)
        let hasSecond = s[keyPath: second].on

        func add(_ n: Setup) {
            guard n != s, !out.contains(n), clash(n, front: front) == nil else { return }
            out.append(n)
        }

        func pool(for n: Setup, _ k: WritableKeyPath<Setup, Setup.Camera>) -> [Format] {
            if n.lidar, self.laser, (k == \Setup.back || k == \Setup.room), n[keyPath: k].lens == "wide",
               let lf = lens(front: false, "lidar")?.formats.filter(\.depth), !lf.isEmpty {
                return lf
            }
            return formats(n, k)
        }

        func snap(_ n: inout Setup, _ k: WritableKeyPath<Setup, Setup.Camera>, multi: Bool) {
            // Lead is always active regardless of its stored `.on` flag (e.g. `face.on == false`).
            guard k == lead || n[keyPath: k].on else { return }
            let f = pool(for: n, k)
            guard !f.isEmpty else { return }
            n[keyPath: k] = Self.nearest(f, n[keyPath: k], beside: multi)
        }

        func scaledDown(_ c: Setup.Camera, maxDim: Int, maxFPS: Double, formats f: [Format], multi: Bool) -> Setup.Camera {
            var r = c
            let curMax = max(r.width, r.height)
            let needsResize = curMax > maxDim && maxDim > 0 && r.width > 0 && r.height > 0
            let needsFPS = r.fps > maxFPS
            guard needsResize || needsFPS else { return r }
            if needsResize {
                // Scale the longer edge while preserving aspect ratio (handles 1:1, 4:3, 9:16 sensors).
                let scale = Double(maxDim) / Double(curMax)
                if r.width >= r.height {
                    r.width = maxDim
                    r.height = max(2, Int((Double(c.height) * scale / 2.0).rounded()) * 2)
                } else {
                    r.height = maxDim
                    r.width = max(2, Int((Double(c.width) * scale / 2.0).rounded()) * 2)
                }
            }
            r.fps = min(r.fps, maxFPS)
            r.megabits = 0
            if !f.isEmpty {
                let eligible = f.filter { $0.width * $0.height >= 1280 * 720 && (!multi || $0.beside) }
                let cappedSize = needsResize ? eligible.filter { max($0.width, $0.height) <= maxDim } : eligible
                let sizePool = cappedSize.isEmpty ? eligible : cappedSize
                let cappedRate = needsFPS ? sizePool.filter { $0.least <= maxFPS } : sizePool
                let chosenPool = cappedRate.isEmpty ? sizePool : cappedRate
                if !chosenPool.isEmpty {
                    r = Self.nearest(chosenPool, r, beside: multi)
                }
            }
            return r
        }

        /// Evaluates each step-down rung independently from `source` so 1080p60 is not skipped after 4K30.
        func addLadder(base: Setup, source: Setup.Camera, cam k: WritableKeyPath<Setup, Setup.Camera>, multi: Bool) {
            guard k == lead || base[keyPath: k].on else { return }
            let origMax = max(source.width, source.height)
            let f = pool(for: base, k)
            let rungs: [(Int, Double)] = [
                (origMax, 60),
                (origMax, 30),
                (1920, 60),
                (1920, 30),
            ]
            for (dim, fps) in rungs {
                let nextCam = scaledDown(source, maxDim: dim, maxFPS: fps, formats: f, multi: multi)
                guard nextCam != source else { continue }
                var n = base
                n[keyPath: k] = nextCam
                add(n)
            }
        }

        let origLead = s[keyPath: lead]
        let origSecond = s[keyPath: second]
        let initialMulti = isMultiCam(s, front: front)

        // 1. Keep all requested cameras/sensors; snap lead and active second with MultiCam awareness.
        var snapped = s
        snap(&snapped, lead, multi: initialMulti)
        if hasSecond { snap(&snapped, second, multi: initialMulti) }
        add(snapped)

        // 2. MultiCam resolution/fps step-downs before shedding sensors or the second camera.
        if initialMulti {
            if hasSecond {
                addLadder(base: snapped, source: origSecond, cam: second, multi: true)
            }
            addLadder(base: snapped, source: origLead, cam: lead, multi: true)
            if hasSecond {
                var calmSecond = snapped
                calmSecond[keyPath: second] = scaledDown(origSecond, maxDim: 1920, maxFPS: 30, formats: pool(for: snapped, second), multi: true)
                snap(&calmSecond, second, multi: true)
                addLadder(base: calmSecond, source: origLead, cam: lead, multi: true)
            }
        }

        // 3. Keep both cameras and shed sensors in independent branches (never leaking failed drops into step 4).
        let faceActiveInMulti = (lead == \.face) || (hasSecond && second == \.face)
        if hasSecond {
            func addDualBranch(lidar: Bool, depth: Bool) {
                var b = s
                b.lidar = lidar
                b.depth = depth
                let m = isMultiCam(b, front: front)
                snap(&b, lead, multi: m)
                snap(&b, second, multi: m)
                add(b)
                var calm = b
                calm[keyPath: second] = scaledDown(origSecond, maxDim: 1920, maxFPS: 30, formats: pool(for: b, second), multi: m)
                snap(&calm, second, multi: m)
                add(calm)
                calm[keyPath: lead] = scaledDown(origLead, maxDim: 1920, maxFPS: 30, formats: pool(for: b, lead), multi: m)
                snap(&calm, lead, multi: m)
                add(calm)
            }
            if s.lidar { addDualBranch(lidar: false, depth: s.depth) }
            if s.depth, faceActiveInMulti { addDualBranch(lidar: s.lidar, depth: false) }
            if s.lidar, s.depth, faceActiveInMulti { addDualBranch(lidar: false, depth: false) }
        }

        // 4. Disable the second camera, branched fresh from `s` so LiDAR / face depth stay preserved when supported.
        let leadIsFace = (lead == \.face)
        func addSoloBranch(lidar: Bool, depth: Bool) {
            var b = s
            b[keyPath: second].on = false
            b.lidar = lidar
            b.depth = depth
            let m = isMultiCam(b, front: front)
            snap(&b, lead, multi: m)
            add(b)
            addLadder(base: b, source: origLead, cam: lead, multi: m)
        }
        if leadIsFace {
            // Solo front has no rear camera (room is disabled), so skip redundant `lidar: true` branches.
            addSoloBranch(lidar: false, depth: s.depth)
            if s.depth {
                addSoloBranch(lidar: false, depth: false)
            }
        } else {
            addSoloBranch(lidar: s.lidar, depth: s.depth)
            if s.lidar {
                addSoloBranch(lidar: false, depth: s.depth)
            }
        }

        // 5. Guaranteed clean single-camera SDR HEVC fallback (second off, LiDAR off, face depth off when front).
        var clean = s
        clean[keyPath: second].on = false
        clean.lidar = false
        if leadIsFace { clean.depth = false }
        let cleanFormats = formats(clean, lead)
        for maxDim in [1920, 1280] {
            var safe = clean
            var c = scaledDown(origLead, maxDim: maxDim, maxFPS: 30, formats: cleanFormats, multi: false)
            c.colour = .normal
            c.codec = .hevc
            c.stabilisation = 0
            c.megabits = 0
            if !cleanFormats.isEmpty {
                let eligible = cleanFormats.filter { $0.width * $0.height >= 1280 * 720 }
                let capped = eligible.filter { max($0.width, $0.height) <= maxDim }
                let p = capped.isEmpty ? eligible : capped
                if !p.isEmpty {
                    c = Self.nearest(p, c, beside: false)
                    c.codec = .hevc
                    c.stabilisation = 0
                    c.megabits = 0
                }
            }
            safe[keyPath: lead] = c
            add(safe)
        }

        return out
    }

    /// Estimated total recording throughput in MB/s (decimal) for remaining-time display.
    func estimatedMBps(_ s: Setup, front: Bool) -> Double {
        var mbps = Double(s[keyPath: s.lead(front: front)].rate)
        if !tracks(s, front: front) {
            let second = s[keyPath: s.second(front: front)]
            if second.on { mbps += Double(second.rate) }
        }
        // Depth (LZFSE ~1.8 MB/s each) + 24-bit 48 kHz WAV stems (~0.144 MB/s per ch)
        var extraMB = 0.0
        if s.lidar && laser { extraMB += 1.6 }
        if s.depth && trueDepth && cameras(s, front: front).contains(\.face) { extraMB += 1.8 }
        extraMB += s.sound.both ? (s.sound.saveRawFOA ? 0.9 : 0.3) : 0.15
        return mbps / 8.0 + extraMB
    }

    /// Empty non-simulated placeholder used on real hardware before `GearDiscovery` completes.
    static let empty = Gear(
        lenses: [],
        live: [],
        together: [],
        proRes: false,
        deviceModel: "iPhone",
        osVersion: "",
        supportsMultiCam: false,
        supportsStereoAudio: false,
        isSimulated: false
    )

    /// Realistic iPhone 18 Pro profile for iOS Simulator and previews.
    static let simulatorProfile: Gear = {
        let allC: [Setup.Colour] = [.log2, .log, .hlg, .normal]
        let stabs = [0, 1, 2, 3, 5, 6]
        func fmts(max4K: Double, maxHD: Double, depth: Bool, multi4K: Double = 30) -> [Format] {
            var list: [Format] = [
                Format(width: 3840, height: 2160, least: 24, most: multi4K, colours: allC, beside: true, depth: depth, binned: false, stabilisations: stabs, minISO: 25, maxISO: 6400, supportsLowLightNR: true),
                Format(width: 3840, height: 2160, least: 24, most: max4K, colours: allC, beside: false, depth: depth, binned: false, stabilisations: stabs, minISO: 25, maxISO: 6400, supportsLowLightNR: true),
                Format(width: 1920, height: 1080, least: 24, most: 60, colours: allC, beside: true, depth: depth, binned: false, stabilisations: stabs, minISO: 25, maxISO: 6400, supportsLowLightNR: true),
                Format(width: 1920, height: 1080, least: 24, most: maxHD, colours: allC, beside: false, depth: depth, binned: false, stabilisations: stabs, minISO: 25, maxISO: 6400, supportsLowLightNR: true),
                Format(width: 1280, height: 720, least: 24, most: 60, colours: [.normal, .hlg], beside: true, depth: depth, binned: true, stabilisations: [0, 1]),
            ]
            if !depth {
                list.append(Format(width: 4032, height: 3024, least: 24, most: 30, colours: [.log2, .log, .normal], beside: false, depth: false, binned: false, stabilisations: [0]))
            }
            return list
        }
        let lenses: [Lens] = [
            Lens(front: false, name: "ultra wide", formats: fmts(max4K: 60, maxHD: 120, depth: false), straightens: true, apertures: [], iso: [25, 4800], angle: 106.2, focalLength35mm: 13, minFocusDistanceMM: 20, defaultAperture: 2.2),
            Lens(front: false, name: "wide", formats: fmts(max4K: 120, maxHD: 240, depth: false, multi4K: 60), straightens: false, apertures: [1.6, 2.0, 2.8, 4.0], iso: [25, 6400], angle: 78.0, focalLength35mm: 24, minFocusDistanceMM: 120, defaultAperture: 1.6),
            Lens(front: false, name: "telephoto", formats: fmts(max4K: 60, maxHD: 120, depth: false), straightens: false, apertures: [], iso: [32, 6400], angle: 23.0, focalLength35mm: 100, minFocusDistanceMM: 850, defaultAperture: 2.8),
            Lens(front: false, name: "lidar", formats: fmts(max4K: 60, maxHD: 60, depth: true, multi4K: 30), straightens: false, apertures: [], iso: [25, 6400], angle: 78.0, focalLength35mm: 24, minFocusDistanceMM: 120, defaultAperture: 1.6),
            Lens(front: true, name: "truedepth", formats: fmts(max4K: 60, maxHD: 120, depth: true, multi4K: 60), straightens: false, apertures: [], iso: [25, 3200], angle: 73.2, focalLength35mm: 23, minFocusDistanceMM: 150, defaultAperture: 1.9),
        ]
        let live: [Format] = [
            Format(width: 3840, height: 2160, least: 30, most: 30, colours: [.log2, .log, .hlg, .normal], beside: false, depth: true, binned: false, stabilisations: [0]),
            Format(width: 1920, height: 1440, least: 60, most: 60, colours: [.hlg, .normal], beside: false, depth: true, binned: false, stabilisations: [0]),
            Format(width: 1920, height: 1080, least: 30, most: 60, colours: [.log, .hlg, .normal], beside: false, depth: true, binned: false, stabilisations: [0]),
        ]
        let together: [[String]] = [
            ["front truedepth", "back ultra wide", "back lidar"],
            ["front truedepth", "back wide"],
            ["front truedepth", "back telephoto"],
            ["back ultra wide", "back wide"],
            ["back ultra wide", "back lidar"],
            ["back ultra wide", "back telephoto"],
            ["back wide", "back telephoto"],
        ]
        return Gear(
            lenses: lenses, live: live, together: together, proRes: true,
            deviceModel: "iPhone 18 Pro (Sim)", osVersion: "27.2",
            supportsMultiCam: true, supportsAppleLog2: true, supportsProResRAW: true,
            supportsFOA: true, supportsStereoAudio: true, supportsWindNoiseRemoval: true,
            supportsObjectCapture: true, supportsPhotogrammetry: true, supportsRoomPlan: true,
            supportsFaceTracking: true, supportsSceneReconstruction: true,
            supportsConstantColor: true, supportsProRAW: true, supportsExternalStorage: true,
            supportsExternalSync: true, supportsCameraControl: true, supportsSmudgeDetection: true,
            isSimulated: true
        )
    }()

    #if DEBUG || targetEnvironment(simulator)
    /// Fixed-aperture dual rear cameras and a TrueDepth front camera, without LiDAR.
    static let simulatorBaseProfile: Gear = {
        let colours: [Setup.Colour] = [.hlg, .normal]
        let stabs = [0, 1, 2, 3]
        func formats(maxHD: Double, depth: Bool = false) -> [Format] {
            [
                Format(width: 3840, height: 2160, least: 24, most: 30, colours: colours, beside: true, depth: depth, binned: false, stabilisations: stabs),
                Format(width: 3840, height: 2160, least: 24, most: 60, colours: colours, beside: false, depth: depth, binned: false, stabilisations: stabs),
                Format(width: 1920, height: 1080, least: 24, most: 60, colours: colours, beside: true, depth: depth, binned: false, stabilisations: stabs),
                Format(width: 1920, height: 1080, least: 24, most: maxHD, colours: colours, beside: false, depth: depth, binned: false, stabilisations: stabs),
                Format(width: 1280, height: 720, least: 24, most: 60, colours: colours, beside: true, depth: depth, binned: true, stabilisations: [0, 1]),
            ]
        }
        let lenses = [
            Lens(front: false, name: "ultra wide", formats: formats(maxHD: 120), straightens: true, apertures: [], iso: [25, 3200], angle: 106.2, focalLength35mm: 13, defaultAperture: 2.4),
            Lens(front: false, name: "wide", formats: formats(maxHD: 240), straightens: false, apertures: [], iso: [25, 3200], angle: 73.7, focalLength35mm: 26, minFocusDistanceMM: 120, defaultAperture: 1.5),
            Lens(front: true, name: "truedepth", formats: formats(maxHD: 120, depth: true), straightens: false, apertures: [], iso: [25, 3200], angle: 73.2, focalLength35mm: 23, minFocusDistanceMM: 150, defaultAperture: 1.9),
        ]
        let live = [
            Format(width: 3840, height: 2160, least: 30, most: 30, colours: colours, beside: false, depth: false, binned: false, stabilisations: [0]),
            Format(width: 1920, height: 1440, least: 60, most: 60, colours: colours, beside: false, depth: false, binned: false, stabilisations: [0]),
            Format(width: 1920, height: 1080, least: 30, most: 60, colours: colours, beside: false, depth: false, binned: false, stabilisations: [0]),
        ]
        let together = [
            ["front truedepth", "back ultra wide"],
            ["front truedepth", "back wide"],
            ["back ultra wide", "back wide"],
        ]
        return Gear(
            lenses: lenses, live: live, together: together, proRes: false,
            deviceModel: "iPhone 14 (Sim)", osVersion: "27.2",
            supportsMultiCam: true, supportsFaceTracking: true, isSimulated: true
        )
    }()
    #endif

    init(
        lenses: [Lens], live: [Format], together: [[String]], proRes: Bool,
        deviceModel: String = "iPhone", osVersion: String = "",
        supportsMultiCam: Bool = true, supportsAppleLog2: Bool = false, supportsProResRAW: Bool = false,
        supportsFOA: Bool = false, supportsStereoAudio: Bool = true, supportsWindNoiseRemoval: Bool = false,
        supportsObjectCapture: Bool = false, supportsPhotogrammetry: Bool = false, supportsRoomPlan: Bool = false,
        supportsFaceTracking: Bool = false, supportsSceneReconstruction: Bool = false,
        supportsConstantColor: Bool = false, supportsProRAW: Bool = false, supportsExternalStorage: Bool = false,
        supportsExternalSync: Bool = false, supportsCameraControl: Bool = false, supportsSmudgeDetection: Bool = false,
        supportsStereoDepth: Bool = false,
        isSimulated: Bool = false
    ) {
        self.lenses = lenses; self.live = live; self.together = together; self.proRes = proRes
        self.deviceModel = deviceModel; self.osVersion = osVersion
        self.supportsMultiCam = supportsMultiCam; self.supportsAppleLog2 = supportsAppleLog2; self.supportsProResRAW = supportsProResRAW
        self.supportsFOA = supportsFOA; self.supportsStereoAudio = supportsStereoAudio; self.supportsWindNoiseRemoval = supportsWindNoiseRemoval
        self.supportsObjectCapture = supportsObjectCapture; self.supportsPhotogrammetry = supportsPhotogrammetry; self.supportsRoomPlan = supportsRoomPlan
        self.supportsFaceTracking = supportsFaceTracking; self.supportsSceneReconstruction = supportsSceneReconstruction
        self.supportsConstantColor = supportsConstantColor; self.supportsProRAW = supportsProRAW; self.supportsExternalStorage = supportsExternalStorage
        self.supportsExternalSync = supportsExternalSync; self.supportsCameraControl = supportsCameraControl; self.supportsSmudgeDetection = supportsSmudgeDetection
        self.supportsStereoDepth = supportsStereoDepth
        self.isSimulated = isSimulated
    }

    init?(phone: URL, tracking: URL?) {
        guard let p = (try? Data(contentsOf: phone)).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
              let cams = p["cameras"] as? [[String: Any]] else { return nil }
        func short(_ n: String) -> String {
            let l = n.lowercased()
            return l.contains("ultra") ? "ultra wide" : l.contains("tele") ? "telephoto" : l.contains("lidar") ? "lidar" : l.contains("truedepth") ? "truedepth" : "wide"
        }
        func parseFormat(_ t: String) -> Format? {
            let w = t.split(separator: " ")
            guard w.count > 2 else { return nil }
            let s = w[0].split(separator: "x").compactMap { Int($0) }
            guard s.count == 2, w[1] != "btp2", let most = Double(w[2].dropLast(3)) else { return nil }
            return Format(width: s[0], height: s[1], least: 1, most: most,
                          colours: w.contains("log") ? [.log] : w[1].hasPrefix("x4") ? [.hlg] : [.normal],
                          beside: w.contains("multi"), depth: w.contains("depth"), binned: w.contains("binned"), stabilisations: [0, 1, 2])
        }
        lenses = cams.map { c in
            let n = c["name"] as? String ?? ""
            let fs = (c["formats"] as? [String] ?? [])
            return Lens(front: n.hasPrefix("Front"), name: short(n), formats: fs.compactMap(parseFormat),
                        straightens: n.lowercased().contains("ultra"), apertures: [], iso: [20, 3200],
                        angle: fs.compactMap { t in t.split(separator: " ").first { $0.hasPrefix("fov") }.flatMap { Double($0.dropFirst(3)) } }.max() ?? 0)
        }
        together = (p["together"] as? [String] ?? []).map {
            $0.components(separatedBy: " + ").map { ($0.lowercased().contains("front") ? "front " : "back ") + short($0) }
        }
        proRes = true
        deviceModel = p["model"] as? String ?? "iPhone"
        osVersion = p["system"] as? String ?? ""
        let t = tracking.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["formats"] as? [String] ?? []
        live = Array(Set(t.compactMap { x in
            let w = x.split(separator: " ")
            guard w.count >= 2 else { return nil }
            let s = w[0].split(separator: "x").compactMap { Int($0) }
            guard s.count == 2, let r = Double(w[1]) else { return nil }
            return Format(width: s[0], height: s[1], least: r, most: r,
                          colours: s[0] > 1920 ? [.log, .hlg, .normal] : [.normal],
                          beside: false, depth: true, binned: false, stabilisations: [0])
        }))
    }
}

extension Setup {
    /// The camera that can film next to the main one: the front with any back lead, the back with the front.
    func second(front: Bool) -> WritableKeyPath<Setup, Camera> { beside || !front ? \.face : \.room }

    /// Human-readable summary of what was stepped down from `self` to `s`.
    func loss(to s: Setup, front: Bool) -> String {
        let l = lead(front: front), a = self[keyPath: l], b = s[keyPath: l]
        let x = second(front: front)
        var d: [String] = []
        if a.picture != b.picture || a.colour != b.colour {
            d.append("in \(b.picture)\(a.colour == b.colour ? "" : " \(b.colour.name)")")
        }
        if a.codec != b.codec { d.append(b.codec.shortTag) }
        if self[keyPath: x].on, !s[keyPath: x].on {
            d.append("without second camera")
        } else if self[keyPath: x].on, self[keyPath: x].picture != s[keyPath: x].picture {
            d.append("second camera in \(s[keyPath: x].picture)")
        }
        if lidar, !s.lidar { d.append("without LiDAR") }
        if depth, !s.depth { d.append("without face depth") }
        return d.joined(separator: ", ")
    }
}