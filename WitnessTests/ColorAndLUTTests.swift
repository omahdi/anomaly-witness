import Testing
import Foundation
import CoreVideo
import simd
@testable import Witness

@Suite("ColorScience, CubeLUT & VideoDeveloper")
struct ColorAndLUTTests {
    @Test("Apple Log 18% grey, 90% white, and full-range round-trip")
    func appleLogCurve() {
        let g18 = ColorScience.linearToAppleLog(0.18)
        #expect(abs(g18 - 0.4883) < 0.001)
        let w90 = ColorScience.linearToAppleLog(0.90)
        #expect(w90 > 0.65 && w90 < 0.72)
        for r: Float in [-0.04, 0.0, 0.005, 0.01, 0.05, 0.18, 0.90, 2.5, 10.0] {
            let enc = ColorScience.linearToAppleLog(r)
            let dec = ColorScience.appleLogToLinear(enc)
            #expect(abs(dec - r) < 1e-4, "Round-trip failed for \(r): got \(dec)")
        }
    }

    @Test("AWG, BT.2020 and P3 matrices preserve D65 white")
    func gamutMatricesD65() {
        let one = SIMD3<Float>(1, 1, 1)
        let mats = [
            ColorScience.appleWideGamutToBT709,
            ColorScience.appleWideGamutToP3,
            ColorScience.appleWideGamutToBT2020,
            ColorScience.bt2020ToBT709,
            ColorScience.bt2020ToP3,
            ColorScience.p3ToBT709,
        ]
        for m in mats {
            let w = m * one
            #expect(abs(w.x - 1) < 1e-4 && abs(w.y - 1) < 1e-4 && abs(w.z - 1) < 1e-4)
        }
    }

    @Test("HLG inverse OETF clamps footroom and super-whites")
    func hlgClamp() {
        #expect(ColorScience.hlgToSceneLinear(-0.2) == 0.0)
        #expect(abs(ColorScience.hlgToSceneLinear(0.5) - (1.0 / 12.0)) < 1e-5)
        #expect(abs(ColorScience.hlgToSceneLinear(1.0) - 1.0) < 1e-4)
        #expect(ColorScience.hlgToSceneLinear(1.5) == ColorScience.hlgToSceneLinear(1.0))
    }

    @Test("AgX is monotonically non-decreasing across neutral ramp")
    func agxMonotonic() {
        var prev: Float = -1
        for i in 0...60 {
            let ev = -10.0 + Float(i) * 0.25
            let x = powf(2.0, ev)
            let y = ColorScience.applyAgX(SIMD3<Float>(repeating: x), punchy: false).x
            #expect(y >= prev - 1e-6 && y >= 0 && y <= 1.0, "Non-monotonic at EV \(ev): \(y) < \(prev)")
            prev = y
        }
    }

    @Test("CubeLUT parses 1D and 3D with BOM, CRLF, comments, custom domain, trilinear sampling, and rejects errors")
    func cubeLUTParsing() throws {
        // 3D 2x2x2 with BOM, CRLF, comments, and custom domain [0, 2]
        let cube3D = "\u{FEFF}# Comment header\r\nTITLE \"Test 3D\"\r\nDOMAIN_MIN 0.0 0.0 0.0\r\nDOMAIN_MAX 2.0 2.0 2.0\r\nLUT_3D_SIZE 2\r\n" +
            "0 0 0 # black\r\n1 0 0\r\n0 1 0\r\n1 1 0\r\n0 0 1\r\n1 0 1\r\n0 1 1\r\n1 1 1\r\n"
        let lut3 = try CubeLUT.parse(data: Data(cube3D.utf8))
        #expect(lut3.title == "Test 3D")
        #expect(lut3.kind == .threeD && lut3.size == 2)
        let mid = lut3.sample(SIMD3<Float>(1.0, 0.5, 1.5)) // normalized (0.5, 0.25, 0.75)
        #expect(abs(mid.x - 0.5) < 1e-5 && abs(mid.y - 0.25) < 1e-5 && abs(mid.z - 0.75) < 1e-5)

        // 1D LUT
        let cube1D = "TITLE \"Invert\"\nLUT_1D_SIZE 3\n1 1 1\n0.5 0.5 0.5\n0 0 0\n"
        let lut1 = try CubeLUT.parse(string: cube1D)
        #expect(lut1.kind == .oneD && lut1.size == 3)
        let s1 = lut1.sample(SIMD3<Float>(0.25, 0.5, 1.0))
        #expect(abs(s1.x - 0.75) < 1e-5 && abs(s1.y - 0.5) < 1e-5 && abs(s1.z - 0.0) < 1e-5)

        // Error cases
        #expect(throws: CubeLUT.ParseError.missingSize) { try CubeLUT.parse(string: "0 0 0\n") }
        #expect(throws: CubeLUT.ParseError.invalidSize(1)) { try CubeLUT.parse(string: "LUT_3D_SIZE 1\n0 0 0\n") }
        #expect(throws: CubeLUT.ParseError.invalidDomain) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\nDOMAIN_MIN 1 0 0\nDOMAIN_MAX 0 1 1\n0 0 0\n1 1 1\n")
        }
        #expect(throws: CubeLUT.ParseError.wrongEntryCount(expected: 8, actual: 1)) {
            try CubeLUT.parse(string: "LUT_3D_SIZE 2\n0 0 0\n")
        }
        #expect(throws: CubeLUT.ParseError.self) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\nnan 0 0\n1 1 1\n")
        }
    }

    @Test("Cube rows round-trip bit for bit with long titles and comments")
    func cubeRoundTrip() throws {
        let comment = String(repeating: "comment ", count: 1_024)
        let title = String(repeating: "Film #2 ", count: 256)
        let original = CubeLUT.identity3D(size: 4, title: String(title.prefix(120)))
        var lines = ["\u{FEFF}  # \(comment)", "LUT_3D_SIZE 4 # \(comment)"]
        for offset in stride(from: 0, to: original.rgb.count, by: 3) {
            let row = original.rgb[offset..<(offset + 3)].map { String($0) }.joined(separator: "\t")
            lines.append(row + (offset == 0 ? " # \(comment)" : ""))
        }
        lines.append("TITLE \"\(title)\" # ignored")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        let parsed = try CubeLUT.parse(data: data)
        #expect(parsed == original)
        #expect(parsed.rgb.map(\.bitPattern) == original.rgb.map(\.bitPattern))
    }

    @Test("Cube parsing rejects oversized input with short diagnostics and stops at the first extra row")
    func cubeInputBounds() throws {
        for data in [Data(repeating: 0x0A, count: 5 * 1_024 * 1_024),
                     Data(repeating: 0x78, count: 2 * 1_024 * 1_024),
                     Data(repeating: 0x78, count: 900)] {
            let start = ContinuousClock.now
            do {
                _ = try CubeLUT.parse(data: data)
                Issue.record("Invalid LUT was accepted")
            } catch let error as CubeLUT.ParseError {
                #expect(error.localizedDescription.count < 160)
                if case .malformedLine(_, let text) = error { #expect(text.count <= 120) }
            }
            #expect(start.duration(to: .now) < .seconds(60))
        }
        #expect(throws: CubeLUT.ParseError.wrongEntryCount(expected: 2, actual: 3)) {
            try CubeLUT.parse(string: "LUT_1D_SIZE 2\n0 0 0\n1 1 1\n2 2 2\nbad row")
        }
    }

    @Test("LUTLibrary imports, lists, loads, and deletes .cube files")
    func lutLibraryRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-lut-\(UUID().uuidString)")
        let srcDir = dir.appending(path: "src")
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = srcDir.appending(path: "Film.cube")
        try "TITLE \"Film\"\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n".write(to: src, atomically: true, encoding: .utf8)
        let lib = LUTLibrary(directory: dir.appending(path: "LUTs"))
        let item = try lib.importLUT(from: src)
        #expect(lib.list().count == 1)
        #expect(lib.load(filename: item.filename)?.title == "Film")
        lib.delete(item)
        #expect(lib.list().isEmpty)
    }

    @Test("A LUT with a Latin-1 header stays listed after reopening the library")
    func lutLibraryHeaderEncoding() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-lut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let src = dir.appending(path: "Film.cube")
        var bytes = Data("# caf".utf8)
        bytes.append(0xE9)
        bytes.append(contentsOf: "\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n".utf8)
        try bytes.write(to: src)

        let folder = dir.appending(path: "LUTs")
        let library = LUTLibrary(directory: folder)
        let item = try library.importLUT(from: src)
        #expect(library.list().map(\.filename) == [item.filename])
        let reopened = LUTLibrary(directory: folder)
        #expect(reopened.list().map(\.filename) == [item.filename])
    }

    @Test("VideoDeveloper develops BGRA frame via precompiled Metal shader and tags Rec.709")
    func videoDeveloperSmoke() async throws {
        guard VideoDeveloper.shared.isAvailable else { return }
        var src: CVPixelBuffer?, dst: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &src)
        CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &dst)
        let s = try #require(src), d = try #require(dst)
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            VideoDeveloper.shared.develop(source: s, into: d, rotationDeg: 90, colorHint: .appleLog2, look: .rec709, lut: nil) { cont.resume(returning: $0) }
        }
        #expect(ok)
        let trc = CVBufferCopyAttachment(d, kCVImageBufferTransferFunctionKey, nil) as? String
        #expect(trc == (kCVImageBufferTransferFunction_ITU_R_709_2 as String))
    }

    // MARK: - Built-in Monitoring Looks

    private static let allColorSpaces: [ColorDescriptor.Space] = [
        .appleLog, .appleLog2, .hlgBT2020, .pqBT2020, .p3D65, .rec709, .linear,
    ]

    /// CPU reference matching `vf_decode_rec709_look` in Viewfinder.metal for Apple Log, Apple Log 2, and HLG.
    private static func referenceRec709Look(_ encoded: SIMD3<Float>, space: ColorDescriptor.Space) -> SIMD3<Float> {
        let luma709 = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let luma2020 = SIMD3<Float>(0.2627, 0.6780, 0.0593)

        func desatHighlights(_ o: SIMD3<Float>) -> SIMD3<Float> {
            let m = max(o.x, max(o.y, o.z))
            if m > 1.0 {
                let l = min(max(simd_dot(o, luma709), 0.0), 1.0)
                let k = min(max((1.0 - l) / max(m - l, 1e-6), 0.0), 1.0)
                return SIMD3<Float>(repeating: l) + (o - SIMD3<Float>(repeating: l)) * k
            }
            return o
        }

        func applyAppleRec709(_ lin709: SIMD3<Float>) -> SIMD3<Float> {
            let m = max(lin709.x, max(lin709.y, lin709.z))
            let lum = simd_dot(lin709, luma709)
            let n = max(m + (lum - m) * 0.426, 1e-6)
            let xp = max(n, 0.0)
            let tone = min((xp * (3.53968 * xp + 0.14854)) / max(xp * (3.36558 * xp + 1.34773) + 0.13676, 1e-6), 1.0)
            var o = lin709 * (tone / n)
            let l = simd_dot(o, luma709)
            o = SIMD3<Float>(repeating: l) + (o - SIMD3<Float>(repeating: l)) * 1.068
            return simd_clamp(desatHighlights(o), .zero, .one)
        }

        func encode709(_ c: SIMD3<Float>) -> SIMD3<Float> {
            SIMD3<Float>(
                ColorScience.linearToRec709(c.x),
                ColorScience.linearToRec709(c.y),
                ColorScience.linearToRec709(c.z)
            )
        }

        switch space {
        case .appleLog:
            let lin2020 = SIMD3<Float>(
                ColorScience.appleLogToLinear(encoded.x),
                ColorScience.appleLogToLinear(encoded.y),
                ColorScience.appleLogToLinear(encoded.z)
            )
            return encode709(applyAppleRec709(ColorScience.bt2020ToBT709 * lin2020))
        case .appleLog2:
            let linAWG = SIMD3<Float>(
                ColorScience.appleLogToLinear(encoded.x),
                ColorScience.appleLogToLinear(encoded.y),
                ColorScience.appleLogToLinear(encoded.z)
            )
            return encode709(applyAppleRec709(ColorScience.appleWideGamutToBT709 * linAWG))
        case .hlgBT2020:
            let e = SIMD3<Float>(
                ColorScience.hlgToSceneLinear(encoded.x),
                ColorScience.hlgToSceneLinear(encoded.y),
                ColorScience.hlgToSceneLinear(encoded.z)
            )
            let ys = max(simd_dot(e, luma2020), 1e-4)
            let scaled = e * powf(ys, (1.0 / 1.2) - 1.0)
            let o = simd_clamp(desatHighlights(ColorScience.bt2020ToBT709 * scaled), .zero, .one)
            return encode709(o)
        default:
            return simd_clamp(encoded, .zero, .one)
        }
    }

    private static func testRec709ToLinear(_ v: Float) -> Float {
        let x = min(max(v, 0.0), 1.0)
        let alpha: Float = 1.09929682680944
        let beta: Float = 0.018053968510807
        return x < 4.5 * beta ? (x / 4.5) : powf((x + (alpha - 1.0)) / alpha, 1.0 / 0.45)
    }

    private static func testRec709ToLinear(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(testRec709ToLinear(v.x), testRec709ToLinear(v.y), testRec709ToLinear(v.z))
    }

    private static func testLinearToPQ(_ linear: Float) -> Float {
        let y = min(max(linear * (203.0 / 10000.0), 0.0), 1.0)
        guard y > 0.0 else { return 0.0 }
        let m1: Float = 0.1593017578125
        let m2: Float = 78.84375
        let c1: Float = 0.8359375
        let c2: Float = 18.8515625
        let c3: Float = 18.6875
        let ym = powf(y, m1)
        return powf((c1 + c2 * ym) / (1.0 + c3 * ym), m2)
    }

    @Test("Every built-in look across every color space is finite, bounded, sized correctly, deterministic, and monotonic on grey")
    func builtInLooksBoundsAndMonotonicity() {
        let luma709 = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let size = 33
        let expectedEntries = size * size * size

        for space in Self.allColorSpaces {
            for look in BuiltInLook.allCases {
                let lut = look.cube(for: space, size: size)
                #expect(lut.kind == .threeD)
                #expect(lut.size == size)
                #expect(lut.title == look.name)
                #expect(lut.entryCount == expectedEntries)
                #expect(lut.rgb.count == expectedEntries * 3)

                // Determinism & cache hit check
                let cached = look.cube(for: space, size: size)
                #expect(cached == lut)

                var allValid = true
                for v in lut.rgb {
                    if !v.isFinite || v < 0.0 || v > 1.0 {
                        allValid = false
                        break
                    }
                }
                #expect(allValid, "Out-of-range or non-finite value in \(look.rawValue) / \(space.rawValue)")

                // Check monotonicity along the cube's neutral diagonal (tetrahedral grey axis,
                // unaffected by trilinear 8-corner blending with saturated off-diagonal highlight nodes).
                var prevLuma: Float = -1.0
                for step in 0..<size {
                    let i = ((step * size + step) * size + step) * 3
                    let out = SIMD3<Float>(lut.rgb[i], lut.rgb[i + 1], lut.rgb[i + 2])
                    let luma = simd_dot(out, luma709)
                    #expect(
                        luma >= prevLuma - 1e-5,
                        "Non-monotonic grey ramp for \(look.rawValue)/\(space.rawValue) at node \(step): \(luma) < \(prevLuma)"
                    )
                    prevLuma = luma
                }

                // For display-range spaces (and mono in all spaces), trilinear sampling across
                // half-grid midpoints is also strictly non-decreasing.
                if look == .mono || space == .rec709 || space == .p3D65 || space == .hlgBT2020 || space == .linear {
                    var prevTrilinear: Float = -1.0
                    for step in 0...64 {
                        let t = Float(step) / 64.0
                        let luma = simd_dot(lut.sample(SIMD3<Float>(repeating: t)), luma709)
                        #expect(
                            luma >= prevTrilinear - 1e-5,
                            "Non-monotonic trilinear grey ramp for \(look.rawValue)/\(space.rawValue) at \(t): \(luma) < \(prevTrilinear)"
                        )
                        prevTrilinear = luma
                    }
                }
            }
        }
    }

    /// Evaluates a 3D LUT along the neutral diagonal `r == g == b == t` using 1D linear interpolation
    /// between adjacent diagonal nodes `(k,k,k)` and `(k+1,k+1,k+1)` (identical to tetrahedral
    /// interpolation on the grey axis, isolating the curve from trilinear off-diagonal corners).
    private static func sampleGreyDiagonal(_ lut: CubeLUT, at t: Float) -> SIMD3<Float> {
        let u = min(max(t, 0.0), 1.0)
        let n = lut.size
        let p = u * Float(n - 1)
        let i0 = min(Int(p), n - 1)
        let i1 = min(i0 + 1, n - 1)
        let f = p - Float(i0)
        func diag(_ k: Int) -> SIMD3<Float> {
            let idx = ((k * n + k) * n + k) * 3
            return SIMD3<Float>(lut.rgb[idx], lut.rgb[idx + 1], lut.rgb[idx + 2])
        }
        return simd_mix(diag(i0), diag(i1), SIMD3<Float>(repeating: f))
    }

    @Test("Neutral built-in look matches SDR identity and Viewfinder Rec.709 reference for Apple Log, Apple Log 2, and HLG")
    func builtInNeutralMatchesReference() {
        // SDR Rec.709 identity within 1e-4 across lattice and interior off-lattice points
        let sdrLUT = BuiltInLook.neutral.cube(for: .rec709, size: 33)
        let coords: [Float] = [0.0, 0.13, 0.409, 0.71, 1.0]
        for r in coords {
            for g in coords {
                for b in coords {
                    let input = SIMD3<Float>(r, g, b)
                    let out = sdrLUT.sample(input)
                    let err = max(abs(out.x - input.x), max(abs(out.y - input.y), abs(out.z - input.z)))
                    #expect(err < 1e-4, "SDR Neutral deviated from identity at \(input): got \(out)")
                }
            }
        }

        // Apple Log, Apple Log 2, and HLG against CPU reference of Viewfinder.metal `vf_decode_rec709_look`
        let latticeCoords: [Float] = [0.0, 4.0 / 32.0, 10.0 / 32.0, 16.0 / 32.0, 24.0 / 32.0, 30.0 / 32.0, 1.0]
        let interiorGreyCoords: [Float] = [0.25, 0.4883, 0.68, 0.85]
        let interiorChromaticSamples: [SIMD3<Float>] = [
            SIMD3<Float>(0.55, 0.45, 0.40),
            SIMD3<Float>(0.35, 0.58, 0.42),
            SIMD3<Float>(0.40, 0.46, 0.62),
        ]

        for space: ColorDescriptor.Space in [.appleLog, .appleLog2, .hlgBT2020] {
            let lut = BuiltInLook.neutral.cube(for: space, size: 33)

            // Exact lattice nodes (neutral and chromatic) match CPU reference to Float32 precision (1e-5).
            for r in latticeCoords {
                for g in latticeCoords {
                    let input = SIMD3<Float>(r, g, 0.5)
                    let out = lut.sample(input)
                    let ref = Self.referenceRec709Look(input, space: space)
                    let err = max(abs(out.x - ref.x), max(abs(out.y - ref.y), abs(out.z - ref.z)))
                    #expect(err < 1e-5, "Lattice mismatch for \(space.rawValue) at \(input): got \(out), ref \(ref)")
                }
            }

            // Off-lattice grey points along the diagonal (tetrahedral axis) match within 5e-3 (33-point curvature).
            for g in interiorGreyCoords {
                let out = Self.sampleGreyDiagonal(lut, at: g)
                let ref = Self.referenceRec709Look(SIMD3<Float>(repeating: g), space: space)
                let err = max(abs(out.x - ref.x), max(abs(out.y - ref.y), abs(out.z - ref.z)))
                #expect(err < 5e-3, "Diagonal mismatch for \(space.rawValue) at \(g): got \(out), ref \(ref)")
            }

            // Off-lattice chromatic points via trilinear CubeLUT.sample stay within 3e-2 (bounded by
            // 33^3 trilinear interpolation across Rec.709 gamut clip boundaries).
            for sample in interiorChromaticSamples {
                let out = lut.sample(sample)
                let ref = Self.referenceRec709Look(sample, space: space)
                let err = max(abs(out.x - ref.x), max(abs(out.y - ref.y), abs(out.z - ref.z)))
                #expect(err < 3e-2, "Trilinear chromatic mismatch for \(space.rawValue) at \(sample): got \(out), ref \(ref)")
            }
        }
    }

    @Test("Per-look numeric properties hold for Filmic, Punch, Soft, Warm, Cool, Mono, and Bleach")
    func builtInLookNumericProperties() {
        let luma709 = SIMD3<Float>(0.2126, 0.7152, 0.0722)
        let midSDR = ColorScience.linearToRec709(0.18)
        let midLog = ColorScience.linearToAppleLog(0.18)

        func greyContrastRatio(look: BuiltInLook, space: ColorDescriptor.Space, midEncoded: Float) -> Float {
            let eps: Float = 0.02
            let lut = look.cube(for: space, size: 33)
            let ref = BuiltInLook.neutral.cube(for: space, size: 33)
            let lLo = simd_dot(Self.sampleGreyDiagonal(lut, at: midEncoded - eps), luma709)
            let lHi = simd_dot(Self.sampleGreyDiagonal(lut, at: midEncoded + eps), luma709)
            let nLo = simd_dot(Self.sampleGreyDiagonal(ref, at: midEncoded - eps), luma709)
            let nHi = simd_dot(Self.sampleGreyDiagonal(ref, at: midEncoded + eps), luma709)
            return (lHi - lLo) / (nHi - nLo)
        }

        func hsvSat(_ v: SIMD3<Float>) -> Float {
            let mx = max(v.x, max(v.y, v.z))
            let mn = min(v.x, min(v.y, v.z))
            return mx > 1e-6 ? (mx - mn) / mx : 0.0
        }

        func chroma(_ v: SIMD3<Float>) -> Float {
            max(v.x, max(v.y, v.z)) - min(v.x, min(v.y, v.z))
        }

        // 1. Filmic: mid-grey within 2% of neutral, ~2.5 extra highlight stops before clipping, shoulder desaturation.
        for (space, mid) in [
            (ColorDescriptor.Space.appleLog, midLog),
            (ColorDescriptor.Space.appleLog2, midLog),
            (ColorDescriptor.Space.rec709, midSDR),
        ] {
            let nMid = Self.sampleGreyDiagonal(BuiltInLook.neutral.cube(for: space), at: mid).x
            let fMid = Self.sampleGreyDiagonal(BuiltInLook.filmic.cube(for: space), at: mid).x
            let relDiff = abs(fMid - nMid) / nMid
            #expect(relDiff < 0.02, "Filmic 18% grey drifted \(relDiff) on \(space.rawValue)")
        }

        // On Apple Log, neutral clips by x=7.0 while filmic keeps rolling off past x=12.0 (code 1.0).
        let alNeutral = BuiltInLook.neutral.cube(for: .appleLog)
        let alFilmic = BuiltInLook.filmic.cube(for: .appleLog)
        #expect(Self.sampleGreyDiagonal(alNeutral, at: ColorScience.linearToAppleLog(7.5)).x >= 0.999)
        #expect(Self.sampleGreyDiagonal(alFilmic, at: 1.0).x < 0.995)

        // On PQ (0..49.26 linear), measure exact clip headroom between neutral and filmic (~2.5 stops).
        let pqNeutral = BuiltInLook.neutral.cube(for: .pqBT2020, size: 65)
        let pqFilmic = BuiltInLook.filmic.cube(for: .pqBT2020, size: 65)
        func findClipLinear(_ lut: CubeLUT) -> Float {
            var lo: Float = 1.0
            var hi: Float = 49.0
            for _ in 0..<40 {
                let mid = 0.5 * (lo + hi)
                let code = Self.testLinearToPQ(mid)
                if Self.sampleGreyDiagonal(lut, at: code).x >= 0.999 {
                    hi = mid
                } else {
                    lo = mid
                }
            }
            return 0.5 * (lo + hi)
        }
        let extraStops = log2f(findClipLinear(pqFilmic) / findClipLinear(pqNeutral))
        #expect(extraStops > 2.1 && extraStops < 2.9, "Filmic extra highlight stops = \(extraStops), expected ~2.5")

        // Filmic shoulder eases saturation toward white as highlights compress.
        let baseTint = SIMD3<Float>(1.4, 0.9, 0.6)
        func filmicSatAtGain(_ gain: Float) -> Float {
            let lin = baseTint * gain
            let enc = SIMD3<Float>(
                ColorScience.linearToAppleLog(lin.x),
                ColorScience.linearToAppleLog(lin.y),
                ColorScience.linearToAppleLog(lin.z)
            )
            return hsvSat(alFilmic.sample(enc))
        }
        #expect(filmicSatAtGain(4.0) < filmicSatAtGain(0.18))
        #expect(filmicSatAtGain(10.0) < filmicSatAtGain(4.0))

        // 2. Punch: ~1.25 contrast at mid-grey, black stays black, saturation within 3% for mid-tones.
        let punchContrastSDR = greyContrastRatio(look: .punch, space: .rec709, midEncoded: midSDR)
        let punchContrastLog = greyContrastRatio(look: .punch, space: .appleLog, midEncoded: midLog)
        #expect(punchContrastSDR > 1.20 && punchContrastSDR < 1.30, "Punch SDR contrast \(punchContrastSDR)")
        #expect(punchContrastLog > 1.20 && punchContrastLog < 1.30, "Punch Log contrast \(punchContrastLog)")
        #expect(BuiltInLook.punch.cube(for: .rec709).sample(.zero) == .zero)
        #expect(BuiltInLook.punch.cube(for: .appleLog).sample(.zero) == .zero)

        let midToneLinearColors: [SIMD3<Float>] = [
            SIMD3<Float>(0.32, 0.14, 0.14),
            SIMD3<Float>(0.12, 0.21, 0.12),
            SIMD3<Float>(0.16, 0.16, 0.40),
            SIMD3<Float>(0.26, 0.16, 0.12),
            SIMD3<Float>(0.10, 0.20, 0.24),
        ]
        let sdrNeutral = BuiltInLook.neutral.cube(for: .rec709)
        let sdrPunch = BuiltInLook.punch.cube(for: .rec709)
        let alPunch = BuiltInLook.punch.cube(for: .appleLog)
        for lin in midToneLinearColors {
            let encSDR = SIMD3<Float>(
                ColorScience.linearToRec709(lin.x),
                ColorScience.linearToRec709(lin.y),
                ColorScience.linearToRec709(lin.z)
            )
            let satNSDR = hsvSat(sdrNeutral.sample(encSDR))
            let satPSDR = hsvSat(sdrPunch.sample(encSDR))
            #expect(abs(satPSDR / satNSDR - 1.0) < 0.03, "Punch SDR saturation drift on \(lin)")

            let encLog = SIMD3<Float>(
                ColorScience.linearToAppleLog(lin.x),
                ColorScience.linearToAppleLog(lin.y),
                ColorScience.linearToAppleLog(lin.z)
            )
            let satNLog = hsvSat(alNeutral.sample(encLog))
            let satPLog = hsvSat(alPunch.sample(encLog))
            #expect(abs(satPLog / satNLog - 1.0) < 0.03, "Punch Log saturation drift on \(lin)")
        }

        // 3. Soft: lifted shadows, ~0.80 contrast at mid-grey, nothing clips that neutral does not clip.
        let softContrastSDR = greyContrastRatio(look: .soft, space: .rec709, midEncoded: midSDR)
        let softContrastLog = greyContrastRatio(look: .soft, space: .appleLog, midEncoded: midLog)
        #expect(softContrastSDR > 0.75 && softContrastSDR < 0.85, "Soft SDR contrast \(softContrastSDR)")
        #expect(softContrastLog > 0.75 && softContrastLog < 0.85, "Soft Log contrast \(softContrastLog)")
        #expect(BuiltInLook.soft.cube(for: .rec709).sample(.zero).x > 0.03)
        #expect(BuiltInLook.soft.cube(for: .appleLog).sample(.zero).x > 0.03)
        for space: ColorDescriptor.Space in [.rec709, .appleLog, .appleLog2, .hlgBT2020] {
            let nLUT = BuiltInLook.neutral.cube(for: space, size: 33)
            let sLUT = BuiltInLook.soft.cube(for: space, size: 33)
            var clippedViolation = false
            for offset in stride(from: 0, to: nLUT.rgb.count, by: 3) {
                let nMax = max(nLUT.rgb[offset], max(nLUT.rgb[offset + 1], nLUT.rgb[offset + 2]))
                let sMax = max(sLUT.rgb[offset], max(sLUT.rgb[offset + 1], sLUT.rgb[offset + 2]))
                if nMax < 0.999 && sMax >= 0.999 {
                    clippedViolation = true
                    break
                }
            }
            #expect(!clippedViolation, "Soft clipped where Neutral did not in \(space.rawValue)")
        }

        // 4. Warm: R > G > B on neutral grey, blended stronger in highlights than shadows.
        for (space, mid, lo, hi) in [
            (ColorDescriptor.Space.rec709, midSDR, ColorScience.linearToRec709(0.05), ColorScience.linearToRec709(0.65)),
            (ColorDescriptor.Space.appleLog, midLog, ColorScience.linearToAppleLog(0.05), ColorScience.linearToAppleLog(0.65)),
        ] {
            let warmLUT = BuiltInLook.warm.cube(for: space)
            let gMid = warmLUT.sample(SIMD3<Float>(repeating: mid))
            #expect(gMid.x > gMid.y && gMid.y > gMid.z, "Warm grey order failed in \(space.rawValue): \(gMid)")
            let linLo = Self.testRec709ToLinear(warmLUT.sample(SIMD3<Float>(repeating: lo)))
            let linHi = Self.testRec709ToLinear(warmLUT.sample(SIMD3<Float>(repeating: hi)))
            #expect((linHi.x / linHi.z) > (linLo.x / linLo.z), "Warm should strengthen in highlights on \(space.rawValue)")
        }

        // 5. Cool: B > G > R on neutral grey, blended stronger in shadows than highlights.
        for (space, mid, lo, hi) in [
            (ColorDescriptor.Space.rec709, midSDR, ColorScience.linearToRec709(0.05), ColorScience.linearToRec709(0.65)),
            (ColorDescriptor.Space.appleLog, midLog, ColorScience.linearToAppleLog(0.05), ColorScience.linearToAppleLog(0.65)),
        ] {
            let coolLUT = BuiltInLook.cool.cube(for: space)
            let gMid = coolLUT.sample(SIMD3<Float>(repeating: mid))
            #expect(gMid.z > gMid.y && gMid.y > gMid.x, "Cool grey order failed in \(space.rawValue): \(gMid)")
            let linLo = Self.testRec709ToLinear(coolLUT.sample(SIMD3<Float>(repeating: lo)))
            let linHi = Self.testRec709ToLinear(coolLUT.sample(SIMD3<Float>(repeating: hi)))
            #expect((linLo.z / linLo.x) > (linHi.z / linHi.x), "Cool should strengthen in shadows on \(space.rawValue)")
        }

        // 6. Mono: R == G == B exactly everywhere, Rec.709 luma ordering, gentle contrast.
        for space: ColorDescriptor.Space in [.rec709, .appleLog, .appleLog2, .hlgBT2020] {
            let monoLUT = BuiltInLook.mono.cube(for: space)
            var channelsEqual = true
            for offset in stride(from: 0, to: monoLUT.rgb.count, by: 3) {
                if monoLUT.rgb[offset] != monoLUT.rgb[offset + 1] || monoLUT.rgb[offset + 1] != monoLUT.rgb[offset + 2] {
                    channelsEqual = false
                    break
                }
            }
            #expect(channelsEqual, "Mono channels differed in \(space.rawValue)")
        }
        let sdrMono = BuiltInLook.mono.cube(for: .rec709)
        let mG = sdrMono.sample(SIMD3<Float>(0.0, 0.6, 0.0)).x
        let mR = sdrMono.sample(SIMD3<Float>(0.6, 0.0, 0.0)).x
        let mB = sdrMono.sample(SIMD3<Float>(0.0, 0.0, 0.6)).x
        #expect(mG > mR && mR > mB)
        let monoContrast = greyContrastRatio(look: .mono, space: .rec709, midEncoded: midSDR)
        #expect(monoContrast > 1.05 && monoContrast < 1.20, "Mono contrast \(monoContrast)")

        // 7. Bleach: ~0.45 saturation, ~1.30 contrast at mid-grey, black and white points preserved.
        let bleachContrastSDR = greyContrastRatio(look: .bleach, space: .rec709, midEncoded: midSDR)
        let bleachContrastLog = greyContrastRatio(look: .bleach, space: .appleLog, midEncoded: midLog)
        #expect(bleachContrastSDR > 1.25 && bleachContrastSDR < 1.35, "Bleach SDR contrast \(bleachContrastSDR)")
        #expect(bleachContrastLog > 1.25 && bleachContrastLog < 1.35, "Bleach Log contrast \(bleachContrastLog)")

        let sdrBleach = BuiltInLook.bleach.cube(for: .rec709)
        for lin in midToneLinearColors {
            let enc = SIMD3<Float>(
                ColorScience.linearToRec709(lin.x),
                ColorScience.linearToRec709(lin.y),
                ColorScience.linearToRec709(lin.z)
            )
            let linNeutral = Self.testRec709ToLinear(sdrNeutral.sample(enc))
            let linBleach = Self.testRec709ToLinear(sdrBleach.sample(enc))
            let ratio = chroma(linBleach) / chroma(linNeutral)
            #expect(ratio > 0.40 && ratio < 0.50, "Bleach linear chroma ratio \(ratio) on \(lin)")
        }
        for space: ColorDescriptor.Space in [.rec709, .appleLog, .appleLog2, .hlgBT2020] {
            let bLUT = BuiltInLook.bleach.cube(for: space)
            #expect(bLUT.sample(.zero) == .zero, "Bleach shifted black on \(space.rawValue)")
            let white = bLUT.sample(.one)
            #expect(abs(white.x - 1.0) < 1e-4 && abs(white.y - 1.0) < 1e-4 && abs(white.z - 1.0) < 1e-4, "Bleach shifted white on \(space.rawValue): \(white)")
        }
    }

    @Test("BuiltInLook cubeFileText round-trips through CubeLUT.parse with matching TITLE and values")
    func builtInLookCubeFileTextRoundTrip() throws {
        for look in BuiltInLook.allCases {
            let expected = look.cube(for: .appleLog, size: 9)
            let text = look.cubeFileText(for: .appleLog, size: 9)
            let parsed = try CubeLUT.parse(string: text)
            #expect(parsed.title == look.name)
            #expect(parsed.kind == .threeD)
            #expect(parsed.size == 9)
            #expect(parsed.rgb.count == expected.rgb.count)
            var maxErr: Float = 0.0
            for i in 0..<expected.rgb.count {
                maxErr = max(maxErr, abs(parsed.rgb[i] - expected.rgb[i]))
            }
            #expect(maxErr < 1e-5, "cubeFileText round-trip error \(maxErr) for \(look.rawValue)")
        }

        // Full 33^3 export round-trip check
        let fullExpected = BuiltInLook.filmic.cube(for: .appleLog2, size: 33)
        let fullParsed = try CubeLUT.parse(string: BuiltInLook.filmic.cubeFileText(for: .appleLog2, size: 33))
        #expect(fullParsed.title == BuiltInLook.filmic.name)
        #expect(fullParsed.size == 33)
        var maxFullErr: Float = 0.0
        for i in 0..<fullExpected.rgb.count {
            maxFullErr = max(maxFullErr, abs(fullParsed.rgb[i] - fullExpected.rgb[i]))
        }
        #expect(maxFullErr < 1e-5)
    }

    @Test("BuiltInLook filename initializer round-trips valid ids and rejects other strings")
    func builtInLookFilenameRoundTrip() {
        #expect(BuiltInLook.allCases.count == 8)
        for look in BuiltInLook.allCases {
            #expect(!look.name.isEmpty)
            #expect(!look.summary.isEmpty)
            #expect(look.id == look.rawValue)
            #expect(look.filename.hasPrefix(BuiltInLook.filenamePrefix))
            #expect(BuiltInLook(filename: look.filename) == look)
        }

        let invalid = [
            "",
            "neutral",
            "filmic",
            "builtin:",
            "builtin:unknown",
            "builtin:neutral.cube",
            "builtin:Neutral",
            "builtin:neutral ",
            " builtin:neutral",
            "builtin:foo/bar",
            "Film.cube",
        ]
        for candidate in invalid {
            #expect(BuiltInLook(filename: candidate) == nil, "Expected nil for \(candidate)")
        }
    }

    @Test("Stored LUT identifiers distinguish generated looks, imported files and missing looks")
    func storedLUTSources() {
        for look in BuiltInLook.allCases {
            #expect(LUTLibrary.resolve(filename: look.filename) == .builtIn(look))
        }
        for name in ["Filmic.cube", "builtin_filmic.cube", "builtin:filmic.cube", "Film.CUBE"] {
            #expect(LUTLibrary.resolve(filename: name) == .imported(name))
        }
        for name in ["", "builtin:", "builtin:nope", "filmic", "../Film.cube"] {
            #expect(LUTLibrary.resolve(filename: name) == .missing)
        }
    }

    @Test("Each feed resolves its own encoding and a file title cannot select a generated look")
    func monitorFeedEncodings() throws {
        let hub = LiveFrameHub()
        let look = BuiltInLook.filmic
        hub.setMonitorLUT(look.cube(for: .appleLog), source: .builtIn(look))
        for space: ColorDescriptor.Space in [.rec709, .hlgBT2020, .appleLog, .appleLog2, .rec709] {
            #expect(hub.monitorLUT(for: space) == look.cube(for: space))
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-lut-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "builtin:filmic.cube")
        try Data("TITLE \"builtin:filmic\"\nLUT_1D_SIZE 2\n0 0 0\n1 1 1\n".utf8).write(to: url)
        let library = LUTLibrary(directory: dir.appending(path: "LUTs"))
        let item = try library.importLUT(from: url)
        #expect(!item.filename.contains(":"))
        let file = try #require(library.load(filename: item.filename))
        #expect(file.title == look.filename)
        hub.setMonitorLUT(file, source: LUTLibrary.resolve(filename: item.filename))
        #expect(hub.monitorLUT(for: .appleLog2) == file)
        library.delete(item)
        #expect(library.load(filename: item.filename) == nil)
        hub.setMonitorLUT(nil)
        #expect(hub.monitorLUT(for: .rec709) == nil)
    }

    #if targetEnvironment(simulator)
    @Test("A selected built-in survives preset storage, reloads through applySetup and clears like a file")
    @MainActor
    func selectBuiltInLook() async throws {
        let suite = "witness-looks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WitnessStore()
        store.ways = Ways(defaults: defaults)
        store.ways.setup.files.ntpSync = false
        let backend = LiveWitnessBackend(store: store, projectDefaults: defaults)
        store.backend = backend
        let deadline = ContinuousClock.now + .seconds(10)
        backend.selectLUT(filename: "builtin:filmic")
        while store.setup.screen.look != .customLUT && .now < deadline { await Task.yield() }
        let restored = Ways(defaults: defaults).setup
        #expect(restored.screen.look == .customLUT)
        #expect(restored.screen.customLUT == "builtin:filmic")
        #expect(store.frameHub.currentLUT().0?.title == "Filmic")
        backend.selectLUT(filename: nil)
        #expect(store.setup.screen.look == .rec709 && store.setup.screen.customLUT.isEmpty)
        #expect(store.frameHub.currentLUT().0 == nil)
        store.setup = restored
        while store.frameHub.currentLUT().0 == nil && .now < deadline { await Task.yield() }
        #expect(store.frameHub.currentLUT().0?.title == "Filmic")
        backend.selectLUT(filename: "builtin:nope")
        while store.setup.screen.look == .customLUT && .now < deadline { await Task.yield() }
        #expect(store.setup.screen.look == .rec709 && store.setup.screen.customLUT.isEmpty)
        #expect(store.frameHub.currentLUT().0 == nil)
    }
    #endif
}
