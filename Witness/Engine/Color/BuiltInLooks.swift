import Foundation
import os
import simd

/// Monitoring looks generated mathematically at run time into 3D `.cube` LUTs.
///
/// Each look is a pure function of scene-linear Rec.709 light, composed with the
/// active camera space's inverse transfer function, gamut conversion into linear
/// Rec.709, and the viewfinder's Rec.709 display transform so the same look stays
/// consistent across Apple Log, Apple Log 2, HLG, PQ, P3-D65, Rec.709, and Linear.
enum BuiltInLook: String, CaseIterable, Identifiable, Sendable {
    case neutral, filmic, punch, soft, warm, cool, mono, bleach

    var id: String { rawValue }

    var name: String {
        switch self {
        case .neutral: "Neutral"
        case .filmic: "Filmic"
        case .punch: "Punch"
        case .soft: "Soft"
        case .warm: "Warm"
        case .cool: "Cool"
        case .mono: "Mono"
        case .bleach: "Bleach"
        }
    }

    var summary: String {
        switch self {
        case .neutral: "Natural color and contrast"
        case .filmic: "Soft highlights that fade to white"
        case .punch: "Crisp mid-tone contrast with steady color"
        case .soft: "Lifted shadows and low contrast for checking exposure"
        case .warm: "Warmer white balance with golden highlights"
        case .cool: "Cooler white balance with crisp shadows"
        case .mono: "Black and white with gentle contrast"
        case .bleach: "Muted color and firm contrast"
        }
    }

    static let filenamePrefix = "builtin:"

    var filename: String { Self.filenamePrefix + rawValue }

    init?(filename: String) {
        guard filename.hasPrefix(Self.filenamePrefix) else { return nil }
        let raw = String(filename.dropFirst(Self.filenamePrefix.count))
        self.init(rawValue: raw)
    }

    /// A 3D cube that maps the camera's encoded RGB, as the viewfinder samples it, to display Rec.709.
    func cube(for space: ColorDescriptor.Space, size: Int = 33) -> CubeLUT {
        let clampedSize = max(2, min(65, size))
        let key = CacheKey(look: self, space: space, size: clampedSize)
        if let cached = Self.cachedCube(for: key) {
            return cached
        }
        let generated = buildCube(for: space, size: clampedSize)
        Self.storeCube(generated, for: key)
        return generated
    }

    /// The same cube serialized as standard `.cube` text (`TITLE`, `LUT_3D_SIZE`, rows R-fastest), for sharing.
    func cubeFileText(for space: ColorDescriptor.Space, size: Int = 33) -> String {
        let lut = cube(for: space, size: size)
        var bytes: [UInt8] = []
        // Header + ~28 bytes per "0.123456 0.123456 0.123456\n" row.
        bytes.reserveCapacity(128 + lut.entryCount * 28)
        bytes.append(contentsOf: "TITLE \"\(lut.title)\"\n".utf8)
        bytes.append(contentsOf: "LUT_3D_SIZE \(lut.size)\n".utf8)
        bytes.append(contentsOf: "DOMAIN_MIN 0.0 0.0 0.0\n".utf8)
        bytes.append(contentsOf: "DOMAIN_MAX 1.0 1.0 1.0\n".utf8)

        let rgb = lut.rgb
        for offset in stride(from: 0, to: rgb.count, by: 3) {
            Self.appendFixed6(rgb[offset], to: &bytes)
            bytes.append(0x20) // ' '
            Self.appendFixed6(rgb[offset + 1], to: &bytes)
            bytes.append(0x20) // ' '
            Self.appendFixed6(rgb[offset + 2], to: &bytes)
            bytes.append(0x0A) // '\n'
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    // MARK: - Cube Construction

    private func buildCube(for space: ColorDescriptor.Space, size: Int) -> CubeLUT {
        let count = size * size * size
        var rgb = [Float](repeating: 0, count: count * 3)
        let denom = Float(size - 1)

        // Exact identity fast path for Neutral on SDR Rec.709 (matches Viewfinder.metal).
        if self == .neutral && space == .rec709 {
            var idx = 0
            for b in 0..<size {
                let fb = Float(b) / denom
                for g in 0..<size {
                    let fg = Float(g) / denom
                    for r in 0..<size {
                        rgb[idx] = Float(r) / denom
                        rgb[idx + 1] = fg
                        rgb[idx + 2] = fb
                        idx += 3
                    }
                }
            }
            return CubeLUT(title: name, kind: .threeD, size: size, domainMin: .zero, domainMax: .one, rgb: rgb)
        }

        // Precompute the 1D inverse transfer function along the lattice axis.
        var decodedAxis = [Float](repeating: 0, count: size)
        for i in 0..<size {
            let t = Float(i) / denom
            decodedAxis[i] = Self.decodeChannel(t, for: space)
        }

        var idx = 0
        for b in 0..<size {
            let db = decodedAxis[b]
            for g in 0..<size {
                let dg = decodedAxis[g]
                for r in 0..<size {
                    let decoded = SIMD3<Float>(decodedAxis[r], dg, db)
                    let lin709 = Self.toLinearRec709(decoded, from: space)
                    let graded = applyToLinearRec709(lin709)
                    var out = Self.encodeDisplay(graded, for: space)
                    if self == .mono {
                        let v = out.x
                        out = SIMD3<Float>(v, v, v)
                    }
                    rgb[idx] = Self.sanitizeUnit(out.x)
                    rgb[idx + 1] = Self.sanitizeUnit(out.y)
                    rgb[idx + 2] = Self.sanitizeUnit(out.z)
                    idx += 3
                }
            }
        }
        return CubeLUT(title: name, kind: .threeD, size: size, domainMin: .zero, domainMax: .one, rgb: rgb)
    }

    // MARK: - Scene-Linear Look Functions (Linear BT.709 -> Linear BT.709)

    /// Pure scene-linear Rec.709 look operator.
    private func applyToLinearRec709(_ linearBT709: SIMD3<Float>) -> SIMD3<Float> {
        switch self {
        case .neutral:
            return linearBT709

        case .filmic:
            // Smooth rational toe + generalized hyperbolic shoulder on luminance-preserving RGB,
            // with shoulder-driven highlight desaturation toward white.
            let c = simd_max(linearBT709, .zero)
            let y = simd_dot(c, Self.luma709)
            guard y > 1e-8 else { return .zero }
            let (yOut, compression) = Self.filmicCurve.evaluate(y)
            let scaled = c * (yOut / y)
            let sat = 1.0 - Self.filmicDesatStrength * compression
            return SIMD3<Float>(repeating: yOut) + (scaled - SIMD3<Float>(repeating: yOut)) * sat

        case .punch:
            // C-infinity log-exposure S-curve around 18% grey (contrast 1.25, black=0, white=1),
            // applied luminance-preserving so mid-tone saturation stays unchanged.
            let c = simd_max(linearBT709, .zero)
            let y = simd_dot(c, Self.luma709)
            guard y > 1e-8 else { return .zero }
            let yOut = Self.punchCurve.evaluate(y)
            return c * (yOut / y)

        case .soft:
            // Lifted shadows and concave 0.80 mid-grey curve applied per channel so highlights
            // never exceed neutral's clip boundary anywhere in the cube.
            let c = simd_max(linearBT709, .zero)
            return SIMD3<Float>(
                Self.softCurve.evaluate(c.x),
                Self.softCurve.evaluate(c.y),
                Self.softCurve.evaluate(c.z)
            )

        case .warm:
            // Bradford -600 K chromatic adaptation blended stronger in highlights (0.85 shadows,
            // 1.00 mid-grey, ~1.19 highlights) with smooth specular ease-back for monotonic clip.
            let y = simd_dot(simd_max(linearBT709, .zero), Self.luma709)
            let sp = y / 7.5
            let weight = (0.85 + 0.38 * (1.0 - expf(-y / 0.35))) / (1.0 + sp * sp)
            let adapted = Self.warmAdaptationMatrix * linearBT709
            return linearBT709 + (adapted - linearBT709) * weight

        case .cool:
            // Bradford +700 K chromatic adaptation blended stronger in shadows (1.20 shadows,
            // 1.00 mid-grey, 0.80-0.86 highlights).
            let y = simd_dot(simd_max(linearBT709, .zero), Self.luma709)
            let weight = 0.80 + 0.40 * (Self.midGrey / (y + Self.midGrey))
            let adapted = Self.coolAdaptationMatrix * linearBT709
            return linearBT709 + (adapted - linearBT709) * weight

        case .mono:
            // Linear Rec.709 luminance with a gentle S-curve (contrast 1.12 at mid-grey).
            let y = max(simd_dot(linearBT709, Self.luma709), 0.0)
            let yOut = Self.monoCurve.evaluate(y)
            return SIMD3<Float>(repeating: yOut)

        case .bleach:
            // Linear saturation 0.45 with firm luminance-preserving S-curve (contrast 1.30,
            // black and white points preserved).
            let c = simd_max(linearBT709, .zero)
            let y = simd_dot(c, Self.luma709)
            guard y > 1e-8 else { return .zero }
            let yOut = Self.bleachCurve.evaluate(y)
            let scaled = c * (yOut / y)
            return SIMD3<Float>(repeating: yOut) + (scaled - SIMD3<Float>(repeating: yOut)) * Self.bleachSaturation
        }
    }

    // MARK: - Camera Space Decoding & Display Encoding (Matching Viewfinder.metal)

    private static let luma709 = SIMD3<Float>(0.2126, 0.7152, 0.0722)
    private static let luma2020 = SIMD3<Float>(0.2627, 0.6780, 0.0593)
    private static let midGrey: Float = 0.18
    private static let filmicDesatStrength: Float = 0.70
    private static let bleachSaturation: Float = 0.45

    // SMPTE ST 2084 PQ constants (same published values as Viewfinder.metal / ColorPipeline.metal).
    private static let pqM1: Float = 0.1593017578125
    private static let pqM2: Float = 78.84375
    private static let pqC1: Float = 0.8359375
    private static let pqC2: Float = 18.8515625
    private static let pqC3: Float = 18.6875
    private static let pqSDRWhiteScale: Float = 10000.0 / 203.0

    private static func decodeChannel(_ x: Float, for space: ColorDescriptor.Space) -> Float {
        switch space {
        case .appleLog, .appleLog2:
            return ColorScience.appleLogToLinear(x)
        case .hlgBT2020:
            return ColorScience.hlgToSceneLinear(x)
        case .pqBT2020:
            return pqToLinear(x) * pqSDRWhiteScale
        case .p3D65, .rec709:
            return rec709ToLinear(x)
        case .linear:
            return max(x, 0.0)
        }
    }

    private static func toLinearRec709(_ decoded: SIMD3<Float>, from space: ColorDescriptor.Space) -> SIMD3<Float> {
        switch space {
        case .appleLog, .pqBT2020:
            return ColorScience.bt2020ToBT709 * decoded
        case .appleLog2:
            return ColorScience.appleWideGamutToBT709 * decoded
        case .hlgBT2020:
            // Matches Viewfinder.metal `vf_decode_rec709_look` HLG inverse OOTF (gamma 1.2 -> SDR).
            let ys = max(simd_dot(decoded, luma2020), 1e-4)
            let scaled = decoded * powf(ys, (1.0 / 1.2) - 1.0)
            return ColorScience.bt2020ToBT709 * scaled
        case .p3D65:
            return ColorScience.p3ToBT709 * decoded
        case .rec709, .linear:
            return decoded
        }
    }

    private static func encodeDisplay(_ linearBT709: SIMD3<Float>, for space: ColorDescriptor.Space) -> SIMD3<Float> {
        let displayLinear: SIMD3<Float>
        switch space {
        case .appleLog, .appleLog2, .pqBT2020:
            displayLinear = applyAppleRec709Linear(linearBT709)
        case .hlgBT2020, .p3D65, .rec709, .linear:
            displayLinear = simd_clamp(desatHighlights(linearBT709), .zero, .one)
        }
        return SIMD3<Float>(
            ColorScience.linearToRec709(displayLinear.x),
            ColorScience.linearToRec709(displayLinear.y),
            ColorScience.linearToRec709(displayLinear.z)
        )
    }

    private static func pqToLinear(_ v: Float) -> Float {
        let p = min(max(v, 0.0), 1.0)
        guard p > 0.0 else { return 0.0 }
        let vp = powf(p, 1.0 / pqM2)
        let num = max(vp - pqC1, 0.0)
        guard num > 0.0 else { return 0.0 }
        let den = max(pqC2 - pqC3 * vp, 1e-6)
        return powf(num / den, 1.0 / pqM1)
    }

    /// C1-continuous ITU-R BT.709 / BT.2020 inverse OETF (strictly monotonic across the linear/power join).
    private static func rec709ToLinear(_ v: Float) -> Float {
        let x = min(max(v, 0.0), 1.0)
        let alpha: Float = 1.09929682680944
        let beta: Float = 0.018053968510807
        let threshold: Float = 4.5 * beta
        return x < threshold ? (x / 4.5) : powf((x + (alpha - 1.0)) / alpha, 1.0 / 0.45)
    }

    /// Exact CPU match of `vf_apple_tone` in Viewfinder.metal.
    private static func appleTone(_ x: Float) -> Float {
        let xp = max(x, 0.0)
        let num = xp * (3.53968 * xp + 0.14854)
        let den = xp * (3.36558 * xp + 1.34773) + 0.13676
        return min(num / max(den, 1e-6), 1.0)
    }

    /// Exact CPU match of `vf_desat_highlights` in Viewfinder.metal.
    private static func desatHighlights(_ o: SIMD3<Float>) -> SIMD3<Float> {
        let m = max(o.x, max(o.y, o.z))
        if m > 1.0 {
            let l = min(max(simd_dot(o, luma709), 0.0), 1.0)
            let k = min(max((1.0 - l) / max(m - l, 1e-6), 0.0), 1.0)
            return SIMD3<Float>(repeating: l) + (o - SIMD3<Float>(repeating: l)) * k
        }
        return o
    }

    /// Exact CPU match of `vf_apply_apple_rec709_linear` in Viewfinder.metal.
    private static func applyAppleRec709Linear(_ lin709: SIMD3<Float>) -> SIMD3<Float> {
        let m = max(lin709.x, max(lin709.y, lin709.z))
        let lum = simd_dot(lin709, luma709)
        let n = max(m + (lum - m) * 0.426, 1e-6)
        var o = lin709 * (appleTone(n) / n)
        let l = simd_dot(o, luma709)
        o = SIMD3<Float>(repeating: l) + (o - SIMD3<Float>(repeating: l)) * 1.068
        return simd_clamp(desatHighlights(o), .zero, .one)
    }

    // MARK: - Parametric Curve Models

    /// Smooth C-infinity S-curve in linear light:
    /// `f(x) = m * u^k * ((1 + a) / (1 + a * u^2))^q`, `u = x / m`,
    /// solved so `f(0) = 0`, `f(m) = m`, `f'(m) = midContrast`, `f(1) = 1`,
    /// and asymptotic high-end log-slope is `highSlope` (`0 < highSlope < 1`).
    private struct SCurveParams: Sendable {
        let a: Float
        let k: Float
        let q: Float

        func evaluate(_ x: Float) -> Float {
            guard x > 0.0 else { return 0.0 }
            let u = x / BuiltInLook.midGrey
            return BuiltInLook.midGrey * powf(u, k) * powf((1.0 + a) / (1.0 + a * u * u), q)
        }

        static func solve(midContrast: Double, highSlope: Double = 0.80) -> SCurveParams {
            let m = Double(BuiltInLook.midGrey)
            let u1 = 1.0 / m
            let u1Sq = u1 * u1
            func valueAtOne(_ a: Double) -> Double {
                let k = midContrast + (midContrast - highSlope) * a
                let q = (midContrast - highSlope) * (1.0 + a) * 0.5
                return m * pow(u1, k) * pow((1.0 + a) / (1.0 + a * u1Sq), q)
            }
            var lo = 1e-5
            var hi = 100.0
            let signLo = valueAtOne(lo) - 1.0
            for _ in 0..<80 {
                let mid = 0.5 * (lo + hi)
                if (valueAtOne(mid) - 1.0) * signLo > 0.0 {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let a = 0.5 * (lo + hi)
            let k = midContrast + (midContrast - highSlope) * a
            let q = (midContrast - highSlope) * (1.0 + a) * 0.5
            return SCurveParams(a: Float(a), k: Float(k), q: Float(q))
        }
    }

    /// Parametric filmic curve:
    /// - Smooth rational toe: `t(x) = x * (x + a) / (x + b)`
    /// - Generalized hyperbolic shoulder: `r(x) = L * t / (L^q + t^q)^(1/q)`
    /// - Anchored at 18% grey (`g(0.18) = 0.18`) with `L` solved so `g(xClip * 2^2.5) = xClip`,
    ///   extending highlight roll-off by 2.5 stops past neutral's clip point.
    private struct FilmicParams: Sendable {
        let toeA: Float
        let toeB: Float
        let shoulderL: Float
        let shoulderQ: Float
        let shoulderLPowQ: Float
        let invQ: Float
        let scale: Float

        func evaluate(_ x: Float) -> (y: Float, compression: Float) {
            guard x > 0.0 else { return (0.0, 0.0) }
            let t = x * (x + toeA) / (x + toeB)
            let tPowQ = powf(t, shoulderQ)
            let denom = powf(shoulderLPowQ + tPowQ, invQ)
            let y = scale * shoulderL * t / denom
            let compression = 1.0 - powf(1.0 + tPowQ / shoulderLPowQ, -invQ)
            return (y, compression)
        }

        static func solve(extraStops: Double = 2.5) -> FilmicParams {
            let toeA = 0.003
            let toeB = 0.015
            let q = 0.85
            let m = Double(BuiltInLook.midGrey)
            // Neutral `appleTone(x)` reaches 1.0 at the positive root of
            // 3.53968 x^2 + 0.14854 x = 3.36558 x^2 + 1.34773 x + 0.13676 (~7.0002).
            let qa = 3.53968 - 3.36558
            let qb = 0.14854 - 1.34773
            let qc = -0.13676
            let neutralClipX = (-qb + sqrt(qb * qb - 4.0 * qa * qc)) / (2.0 * qa)
            let targetClipX = neutralClipX * pow(2.0, extraStops)

            func raw(_ x: Double, _ L: Double) -> Double {
                let t = x * (x + toeA) / (x + toeB)
                return L * t / pow(pow(L, q) + pow(t, q), 1.0 / q)
            }
            var lo = 4.0
            var hi = 40.0
            for _ in 0..<80 {
                let mid = 0.5 * (lo + hi)
                let s = m / raw(m, mid)
                if raw(targetClipX, mid) * s < neutralClipX {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let L = 0.5 * (lo + hi)
            let s = m / raw(m, L)
            return FilmicParams(
                toeA: Float(toeA),
                toeB: Float(toeB),
                shoulderL: Float(L),
                shoulderQ: Float(q),
                shoulderLPowQ: Float(pow(L, q)),
                invQ: Float(1.0 / q),
                scale: Float(s)
            )
        }
    }

    /// Smooth concave exposure-checking curve:
    /// `f(x) = lift + A * ((x + e)^p - e^p)`, solved so `f(0.18) = 0.18` and `f'(0.18) = 0.80`.
    private struct SoftParams: Sendable {
        let lift: Float
        let offset: Float
        let power: Float
        let offsetPow: Float
        let scale: Float

        func evaluate(_ x: Float) -> Float {
            let xp = max(x, 0.0)
            return lift + scale * (powf(xp + offset, power) - offsetPow)
        }

        static func solve(lift: Double = 0.012, offset: Double = 0.025, midContrast: Double = 0.80) -> SoftParams {
            let m = Double(BuiltInLook.midGrey)
            func slopeAtMid(_ p: Double) -> Double {
                let a = (m - lift) / (pow(m + offset, p) - pow(offset, p))
                return a * p * pow(m + offset, p - 1.0)
            }
            var lo = 0.1
            var hi = 0.999
            let signLo = slopeAtMid(lo) - midContrast
            for _ in 0..<80 {
                let mid = 0.5 * (lo + hi)
                if (slopeAtMid(mid) - midContrast) * signLo > 0.0 {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let p = 0.5 * (lo + hi)
            let a = (m - lift) / (pow(m + offset, p) - pow(offset, p))
            return SoftParams(
                lift: Float(lift),
                offset: Float(offset),
                power: Float(p),
                offsetPow: Float(pow(offset, p)),
                scale: Float(a)
            )
        }
    }

    private static let filmicCurve = FilmicParams.solve(extraStops: 2.5)
    private static let punchCurve = SCurveParams.solve(midContrast: 1.25)
    private static let softCurve = SoftParams.solve(lift: 0.012, offset: 0.025, midContrast: 0.80)
    private static let monoCurve = SCurveParams.solve(midContrast: 1.12)
    private static let bleachCurve = SCurveParams.solve(midContrast: 1.30)

    // MARK: - Bradford Chromatic Adaptation (Derived From CIE Chromaticities)

    private static let warmAdaptationMatrix: simd_float3x3 = bradfordAdaptationMatrix(deltaKelvin: -600.0)
    private static let coolAdaptationMatrix: simd_float3x3 = bradfordAdaptationMatrix(deltaKelvin: +700.0)

    /// Computes a linear Rec.709 Bradford chromatic adaptation matrix shifting D65 (6504 K)
    /// to `6504 + deltaKelvin` along the CIE 1964 daylight locus, using `ColorScience.rec709Primaries`.
    private static func bradfordAdaptationMatrix(deltaKelvin: Double) -> simd_float3x3 {
        let p = ColorScience.rec709Primaries
        let srcWhite = xyToXYZ(Double(p.wx), Double(p.wy))
        let dstXY = daylightChromaticity(kelvin: 6504.0 + deltaKelvin)
        let dstWhite = xyToXYZ(dstXY.x, dstXY.y)

        // Derive linear Rec.709 -> CIE XYZ directly from `ColorScience.rec709Primaries`.
        let primariesMatrix = simd_double3x3(columns: (
            xyToXYZ(Double(p.rx), Double(p.ry)),
            xyToXYZ(Double(p.gx), Double(p.gy)),
            xyToXYZ(Double(p.bx), Double(p.by))
        ))
        let whiteScale = primariesMatrix.inverse * srcWhite
        let rgbToXYZ = simd_double3x3(columns: (
            primariesMatrix.columns.0 * whiteScale.x,
            primariesMatrix.columns.1 * whiteScale.y,
            primariesMatrix.columns.2 * whiteScale.z
        ))
        let xyzToRGB = rgbToXYZ.inverse

        // Published Bradford cone-response matrix.
        let bradford = simd_double3x3(rows: [
            SIMD3<Double>( 0.8951,  0.2664, -0.1614),
            SIMD3<Double>(-0.7502,  1.7135,  0.0367),
            SIMD3<Double>( 0.0389, -0.0685,  1.0296),
        ])
        let srcLMS = bradford * srcWhite
        let dstLMS = bradford * dstWhite
        let gain = simd_double3x3(diagonal: dstLMS / srcLMS)
        let adaptXYZ = bradford.inverse * gain * bradford
        let adaptRGB = xyzToRGB * adaptXYZ * rgbToXYZ

        return simd_float3x3(columns: (
            SIMD3<Float>(Float(adaptRGB.columns.0.x), Float(adaptRGB.columns.0.y), Float(adaptRGB.columns.0.z)),
            SIMD3<Float>(Float(adaptRGB.columns.1.x), Float(adaptRGB.columns.1.y), Float(adaptRGB.columns.1.z)),
            SIMD3<Float>(Float(adaptRGB.columns.2.x), Float(adaptRGB.columns.2.y), Float(adaptRGB.columns.2.z))
        ))
    }

    private static func xyToXYZ(_ x: Double, _ y: Double) -> SIMD3<Double> {
        SIMD3<Double>(x / y, 1.0, (1.0 - x - y) / y)
    }

    /// CIE 1964 daylight locus chromaticity `(x, y)` for correlated colour temperature `T` (4000–25000 K).
    private static func daylightChromaticity(kelvin t: Double) -> (x: Double, y: Double) {
        let t2 = t * t
        let t3 = t2 * t
        let x: Double
        if t <= 7000.0 {
            x = -4.6070e9 / t3 + 2.9678e6 / t2 + 0.09911e3 / t + 0.244063
        } else {
            x = -2.0064e9 / t3 + 1.9018e6 / t2 + 0.24748e3 / t + 0.237040
        }
        let y = -3.000 * x * x + 2.870 * x - 0.275
        return (x, y)
    }

    // MARK: - Formatting & Sanitization

    @inline(__always)
    private static func sanitizeUnit(_ x: Float) -> Float {
        x.isFinite ? min(max(x, 0.0), 1.0) : 0.0
    }

    /// Appends a unit-range float formatted to 6 fixed ASCII decimal places (`0.000000`...`1.000000`).
    private static func appendFixed6(_ value: Float, to bytes: inout [UInt8]) {
        let clamped = sanitizeUnit(value)
        let scaled = Int((Double(clamped) * 1_000_000.0).rounded())
        if scaled <= 0 {
            bytes.append(contentsOf: "0.000000".utf8)
            return
        }
        if scaled >= 1_000_000 {
            bytes.append(contentsOf: "1.000000".utf8)
            return
        }
        bytes.append(0x30) // '0'
        bytes.append(0x2E) // '.'
        var divisor = 100_000
        var rem = scaled
        for _ in 0..<6 {
            let digit = rem / divisor
            bytes.append(UInt8(0x30 + digit))
            rem -= digit * divisor
            divisor /= 10
        }
    }

    // MARK: - Thread-Safe In-Memory Cache

    private struct CacheKey: Hashable, Sendable {
        let look: BuiltInLook
        let space: ColorDescriptor.Space
        let size: Int
    }

    private struct CacheEntry: Sendable {
        let lut: CubeLUT
        var lastAccess: UInt64
    }

    private struct CacheState: Sendable {
        var entries: [CacheKey: CacheEntry] = [:]
        var clock: UInt64 = 0
    }

    private static let maxCachedCubes = 32
    private static let cache = OSAllocatedUnfairLock(initialState: CacheState())

    private static func cachedCube(for key: CacheKey) -> CubeLUT? {
        cache.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.clock &+= 1
            entry.lastAccess = state.clock
            state.entries[key] = entry
            return entry.lut
        }
    }

    private static func storeCube(_ lut: CubeLUT, for key: CacheKey) {
        cache.withLock { state in
            state.clock &+= 1
            state.entries[key] = CacheEntry(lut: lut, lastAccess: state.clock)
            while state.entries.count > maxCachedCubes {
                guard let oldest = state.entries.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { break }
                state.entries.removeValue(forKey: oldest.key)
            }
        }
    }
}