#if DEBUG || targetEnvironment(simulator)
import Foundation
import AVFoundation
import CoreGraphics
import CoreVideo
import UIKit
import simd

/// Fast, deterministic, crisp VFX-studio scene renderer used by `DemoBundleSeeder` and `SimulatorEngine`
/// for recorded `.mov`s, clean plates, and synthetic HDRI equirectangular maps.
enum StudioSceneRenderer {
    /// Deterministic xorshift64 PRNG for reproducible demo audio/noise.
    struct RNG {
        var state: UInt64
        init(seed: UInt64) { self.state = seed == 0 ? 0x1234_5678_9ABC_DEF0 : seed }
        mutating func nextUInt64() -> UInt64 {
            var x = state
            x ^= x << 13
            x ^= x >> 7
            x ^= x << 17
            state = x
            return x
        }
        mutating func nextFloat() -> Float {
            Float(nextUInt64() >> 40) / Float(1 << 24)
        }
        mutating func nextSigned() -> Float {
            nextFloat() * 2.0 - 1.0
        }
    }

    /// 24 classic ColorChecker sRGB patches (4 rows × 6 cols).
    private static let colorChecker: [(CGFloat, CGFloat, CGFloat)] = [
        (0.45, 0.32, 0.27), (0.76, 0.59, 0.51), (0.38, 0.48, 0.62), (0.34, 0.42, 0.26), (0.52, 0.50, 0.69), (0.40, 0.74, 0.67),
        (0.85, 0.49, 0.17), (0.31, 0.36, 0.65), (0.76, 0.35, 0.39), (0.37, 0.24, 0.42), (0.62, 0.74, 0.25), (0.88, 0.64, 0.18),
        (0.22, 0.24, 0.58), (0.27, 0.58, 0.29), (0.69, 0.21, 0.24), (0.91, 0.78, 0.12), (0.73, 0.34, 0.58), (0.03, 0.52, 0.63),
        (0.95, 0.95, 0.94), (0.78, 0.78, 0.78), (0.63, 0.63, 0.63), (0.48, 0.48, 0.48), (0.33, 0.33, 0.33), (0.19, 0.19, 0.19),
    ]

    /// Renders a reusable architectural VFX studio `CGImage` (sRGB or encoded into Apple Log / Log 2 / HLG).
    /// - `includeProps`: draws the 18% grey sphere, chrome sphere, and ColorChecker (set `false` for clean plate).
    /// - `isFrontView`: frames a slightly closer warm-keyed talent/pedestal perspective vs wide room witness view.
    static func makeStudioPlate(
        width: Int,
        height: Int,
        isFrontView: Bool,
        includeProps: Bool = true,
        encodeSpace: ColorDescriptor.Space = .rec709
    ) -> CGImage? {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        let ok: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            drawStudio(in: ctx, w: CGFloat(width), h: CGFloat(height), isFront: isFrontView, includeProps: includeProps, cs: cs)
            return true
        }
        guard ok else { return nil }

        // Optionally encode the rendered sRGB scene into true Apple Log / Apple Log 2 / HLG code values
        // so `VideoDeveloper` produces crisp Rec.709/AgX AND authentic flat Raw Log!
        if encodeSpace == .appleLog || encodeSpace == .appleLog2 || encodeSpace == .hlgBT2020 {
            let toTarget: simd_float3x3 = switch encodeSpace {
            case .appleLog2: ColorScience.appleWideGamutToBT709.inverse
            default: ColorScience.bt2020ToBT709.inverse
            }
            let count = width * height
            for i in 0..<count {
                let idx = i * 4
                let b = ColorScience.sRGBToLinear(Float(pixels[idx + 0]) / 255.0)
                let g = ColorScience.sRGBToLinear(Float(pixels[idx + 1]) / 255.0)
                let r = ColorScience.sRGBToLinear(Float(pixels[idx + 2]) / 255.0)
                // Gently expand bright highlights (> 0.7) into scene-referred HDR headroom for realistic roll-off.
                let boost: (Float) -> Float = { v in
                    if encodeSpace == .hlgBT2020 { return min(1.0, v * 0.85) }
                    let base = v * 0.9
                    return v > 0.65 ? base + (v - 0.65) * (v - 0.65) * 6.0 : base
                }
                let lin709 = SIMD3<Float>(boost(r), boost(g), boost(b))
                let lin = simd_max(toTarget * lin709, SIMD3<Float>(repeating: 0))
                let enc: SIMD3<Float>
                if encodeSpace == .hlgBT2020 {
                    // Forward OOTF (gamma 1.2) + HLG OETF so 6e7ec2f inverse OOTF restores the exact scene!
                    let ys = max(simd_dot(lin, SIMD3<Float>(0.2627, 0.6780, 0.0593)), 1e-4)
                    let e = simd_clamp(lin * powf(ys, 0.2), SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
                    enc = SIMD3<Float>(hlgOETF(e.x), hlgOETF(e.y), hlgOETF(e.z))
                } else {
                    enc = SIMD3<Float>(
                        ColorScience.linearToAppleLog(lin.x),
                        ColorScience.linearToAppleLog(lin.y),
                        ColorScience.linearToAppleLog(lin.z)
                    )
                }
                pixels[idx + 0] = UInt8(min(255, max(0, (enc.z * 255.0).rounded())))
                pixels[idx + 1] = UInt8(min(255, max(0, (enc.y * 255.0).rounded())))
                pixels[idx + 2] = UInt8(min(255, max(0, (enc.x * 255.0).rounded())))
                pixels[idx + 3] = 255
            }
        }

        let data = Data(pixels) as CFData
        guard let provider = CGDataProvider(data: data) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    @inline(__always)
    private static func hlgOETF(_ e: Float) -> Float {
        let v = min(max(e, 0), 1)
        if v <= 1.0 / 12.0 { return sqrtf(3.0 * v) }
        return ColorScience.hlgA * logf(12.0 * v - ColorScience.hlgB) + ColorScience.hlgC
    }

    private static func drawStudio(in ctx: CGContext, w: CGFloat, h: CGFloat, isFront: Bool, includeProps: Bool, cs: CGColorSpace) {
        // Flip to top-left origin for intuitive layout.
        ctx.translateBy(x: 0, y: h)
        ctx.scaleBy(x: 1, y: -1)

        func grad(_ colors: [(CGFloat, CGFloat, CGFloat, CGFloat)], locs: [CGFloat]) -> CGGradient {
            let comps = colors.flatMap { [$0.0, $0.1, $0.2, $0.3] }
            return CGGradient(colorSpace: cs, colorComponents: comps, locations: locs, count: colors.count)!
        }

        let horizon = h * (isFront ? 0.66 : 0.62)
        let wallL = w * (isFront ? 0.14 : 0.18)
        let wallR = w * (isFront ? 0.86 : 0.82)
        let ceilY = h * (isFront ? 0.08 : 0.12)

        // Back architectural concrete/plaster wall (cool left -> warm right).
        ctx.saveGState()
        ctx.addRect(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.clip()
        let wallGrad = grad([
            (0.17, 0.20, 0.25, 1),
            (0.22, 0.22, 0.23, 1),
            (0.30, 0.24, 0.19, 1),
        ], locs: [0, 0.52, 1])
        ctx.drawLinearGradient(wallGrad, start: CGPoint(x: 0, y: h * 0.2), end: CGPoint(x: w, y: h * 0.5), options: [])
        ctx.restoreGState()

        // Ceiling plane.
        let ceilPath = CGMutablePath()
        ceilPath.move(to: .zero); ceilPath.addLine(to: CGPoint(x: w, y: 0))
        ceilPath.addLine(to: CGPoint(x: wallR, y: ceilY)); ceilPath.addLine(to: CGPoint(x: wallL, y: ceilY))
        ceilPath.closeSubpath()
        ctx.setFillColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
        ctx.addPath(ceilPath); ctx.fillPath()

        // Left wall (cool daylight side).
        let leftPath = CGMutablePath()
        leftPath.move(to: .zero); leftPath.addLine(to: CGPoint(x: wallL, y: ceilY))
        leftPath.addLine(to: CGPoint(x: wallL, y: horizon)); leftPath.addLine(to: CGPoint(x: 0, y: h * 0.82))
        leftPath.closeSubpath()
        ctx.setFillColor(red: 0.16, green: 0.19, blue: 0.24, alpha: 1)
        ctx.addPath(leftPath); ctx.fillPath()

        // Right wall (warm practical side).
        let rightPath = CGMutablePath()
        rightPath.move(to: CGPoint(x: w, y: 0)); rightPath.addLine(to: CGPoint(x: wallR, y: ceilY))
        rightPath.addLine(to: CGPoint(x: wallR, y: horizon)); rightPath.addLine(to: CGPoint(x: w, y: h * 0.82))
        rightPath.closeSubpath()
        ctx.setFillColor(red: 0.20, green: 0.17, blue: 0.14, alpha: 1)
        ctx.addPath(rightPath); ctx.fillPath()

        // Subtle acoustic/architectural vertical wall seams.
        ctx.setStrokeColor(red: 0.10, green: 0.10, blue: 0.11, alpha: 0.45)
        ctx.setLineWidth(max(1, w * 0.0015))
        for i in 1..<6 {
            let x = wallL + (wallR - wallL) * CGFloat(i) / 6.0
            ctx.move(to: CGPoint(x: x, y: ceilY))
            ctx.addLine(to: CGPoint(x: x, y: horizon))
        }
        ctx.strokePath()

        // Baseboard.
        ctx.setFillColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1)
        ctx.fill(CGRect(x: wallL, y: horizon - h * 0.025, width: wallR - wallL, height: h * 0.025))

        // Cool daylight studio window on back-left.
        let winRect = CGRect(x: wallL + w * 0.06, y: ceilY + h * 0.07, width: w * 0.21, height: h * 0.34)
        ctx.setFillColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1)
        ctx.fill(winRect.insetBy(dx: -w * 0.008, dy: -w * 0.008))
        ctx.saveGState()
        ctx.addRect(winRect); ctx.clip()
        let skyGrad = grad([
            (0.62, 0.78, 0.96, 1),
            (0.82, 0.90, 0.98, 1),
            (0.72, 0.82, 0.92, 1),
        ], locs: [0, 0.65, 1])
        ctx.drawLinearGradient(skyGrad, start: CGPoint(x: winRect.midX, y: winRect.minY), end: CGPoint(x: winRect.midX, y: winRect.maxY), options: [])
        ctx.restoreGState()
        // Window mullions.
        ctx.setFillColor(red: 0.10, green: 0.11, blue: 0.13, alpha: 1)
        ctx.fill(CGRect(x: winRect.midX - w * 0.003, y: winRect.minY, width: w * 0.006, height: winRect.height))
        ctx.fill(CGRect(x: winRect.minX, y: winRect.midY - w * 0.003, width: winRect.width, height: w * 0.006))

        // Cool window spill on wall.
        let coolGlow = grad([(0.55, 0.75, 0.98, 0.22), (0.55, 0.75, 0.98, 0.0)], locs: [0, 1])
        ctx.drawRadialGradient(coolGlow, startCenter: CGPoint(x: winRect.midX, y: winRect.midY), startRadius: w * 0.02, endCenter: CGPoint(x: winRect.midX, y: winRect.midY), endRadius: w * 0.34, options: [])

        // Floor (polished dark concrete with perspective tracking lines).
        let floorPath = CGMutablePath()
        floorPath.move(to: CGPoint(x: 0, y: h * 0.82)); floorPath.addLine(to: CGPoint(x: wallL, y: horizon))
        floorPath.addLine(to: CGPoint(x: wallR, y: horizon)); floorPath.addLine(to: CGPoint(x: w, y: h * 0.82))
        floorPath.addLine(to: CGPoint(x: w, y: h)); floorPath.addLine(to: CGPoint(x: 0, y: h))
        floorPath.closeSubpath()
        ctx.saveGState()
        ctx.addPath(floorPath); ctx.clip()
        let floorGrad = grad([(0.14, 0.14, 0.15, 1), (0.21, 0.20, 0.19, 1)], locs: [0, 1])
        ctx.drawLinearGradient(floorGrad, start: CGPoint(x: w * 0.5, y: horizon), end: CGPoint(x: w * 0.5, y: h), options: [])
        // Perspective floor grid lines (great for VFX look).
        ctx.setStrokeColor(red: 0.30, green: 0.30, blue: 0.31, alpha: 0.25)
        ctx.setLineWidth(max(1, w * 0.0012))
        let vp = CGPoint(x: w * 0.5, y: horizon - h * 0.08)
        for i in -5...5 {
            let bx = w * 0.5 + CGFloat(i) * w * 0.16
            ctx.move(to: vp); ctx.addLine(to: CGPoint(x: bx, y: h))
        }
        ctx.strokePath()
        // Cool window reflection patch on floor.
        let winFloor = grad([(0.62, 0.78, 0.96, 0.20), (0.62, 0.78, 0.96, 0.0)], locs: [0, 1])
        ctx.drawRadialGradient(winFloor, startCenter: CGPoint(x: w * 0.30, y: h * 0.78), startRadius: 4, endCenter: CGPoint(x: w * 0.30, y: h * 0.78), endRadius: w * 0.22, options: [])
        ctx.restoreGState()

        // Warm practical studio floor lamp on back-right.
        let lampX = wallR - w * 0.11
        let lampY = horizon - h * 0.29
        let warmGlow = grad([(1.0, 0.76, 0.42, 0.52), (1.0, 0.62, 0.26, 0.14), (1.0, 0.55, 0.20, 0.0)], locs: [0, 0.38, 1])
        ctx.drawRadialGradient(warmGlow, startCenter: CGPoint(x: lampX, y: lampY), startRadius: w * 0.008, endCenter: CGPoint(x: lampX, y: lampY), endRadius: w * 0.34, options: [])
        // Lamp stand.
        ctx.setStrokeColor(red: 0.10, green: 0.10, blue: 0.11, alpha: 1)
        ctx.setLineWidth(max(2, w * 0.005))
        ctx.move(to: CGPoint(x: lampX, y: lampY + h * 0.04)); ctx.addLine(to: CGPoint(x: lampX, y: horizon + h * 0.02))
        ctx.strokePath()
        // Lamp shade.
        let shade = CGMutablePath()
        shade.move(to: CGPoint(x: lampX - w * 0.026, y: lampY - h * 0.045))
        shade.addLine(to: CGPoint(x: lampX + w * 0.026, y: lampY - h * 0.045))
        shade.addLine(to: CGPoint(x: lampX + w * 0.042, y: lampY + h * 0.042))
        shade.addLine(to: CGPoint(x: lampX - w * 0.042, y: lampY + h * 0.042))
        shade.closeSubpath()
        ctx.setFillColor(red: 0.99, green: 0.86, blue: 0.62, alpha: 1)
        ctx.addPath(shade); ctx.fillPath()

        // Studio oak table / pedestal in foreground center.
        let tableW = w * (isFront ? 0.58 : 0.44)
        let tableX = (w - tableW) * 0.5
        let tableY = h * (isFront ? 0.72 : 0.69)
        let tableH = h * 0.042
        // Soft contact shadow.
        ctx.setFillColor(red: 0.03, green: 0.03, blue: 0.04, alpha: 0.48)
        ctx.fillEllipse(in: CGRect(x: tableX - w * 0.02, y: tableY + h * 0.16, width: tableW + w * 0.04, height: h * 0.055))
        // Table legs.
        ctx.setFillColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1)
        ctx.fill(CGRect(x: tableX + w * 0.03, y: tableY + tableH, width: w * 0.018, height: h * 0.15))
        ctx.fill(CGRect(x: tableX + tableW - w * 0.048, y: tableY + tableH, width: w * 0.018, height: h * 0.15))
        // Table top.
        ctx.setFillColor(red: 0.42, green: 0.31, blue: 0.22, alpha: 1)
        ctx.fill(CGRect(x: tableX, y: tableY, width: tableW, height: tableH))
        ctx.setFillColor(red: 0.52, green: 0.40, blue: 0.29, alpha: 1)
        ctx.fill(CGRect(x: tableX, y: tableY, width: tableW, height: tableH * 0.28))

        guard includeProps else { return }

        let r = w * (isFront ? 0.072 : 0.052)
        // 1. 18% matte grey look-dev sphere (left of center).
        let greyC = CGPoint(x: w * (isFront ? 0.36 : 0.39), y: tableY - r + h * 0.004)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.45)
        ctx.fillEllipse(in: CGRect(x: greyC.x - r * 0.85, y: tableY - r * 0.12, width: r * 1.7, height: r * 0.28))
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: greyC.x - r, y: greyC.y - r, width: r * 2, height: r * 2))
        ctx.clip()
        let greyGrad = grad([
            (0.62, 0.67, 0.74, 1), // cool window fill
            (0.46, 0.46, 0.46, 1), // ~18% linear = 0.46 sRGB
            (0.20, 0.19, 0.18, 1),
        ], locs: [0, 0.52, 1])
        ctx.drawRadialGradient(greyGrad, startCenter: CGPoint(x: greyC.x - r * 0.38, y: greyC.y - r * 0.35), startRadius: r * 0.05, endCenter: greyC, endRadius: r * 1.15, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        let greyWarm = grad([(1.0, 0.74, 0.42, 0.36), (1.0, 0.74, 0.42, 0)], locs: [0, 1])
        ctx.drawRadialGradient(greyWarm, startCenter: CGPoint(x: greyC.x + r * 0.65, y: greyC.y - r * 0.2), startRadius: 2, endCenter: CGPoint(x: greyC.x + r * 0.65, y: greyC.y - r * 0.2), endRadius: r * 0.9, options: [.drawsBeforeStartLocation])
        ctx.restoreGState()

        // 2. Chrome mirror sphere (right of center).
        let chrC = CGPoint(x: w * (isFront ? 0.64 : 0.61), y: tableY - r + h * 0.004)
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.50)
        ctx.fillEllipse(in: CGRect(x: chrC.x - r * 0.85, y: tableY - r * 0.12, width: r * 1.7, height: r * 0.28))
        ctx.saveGState()
        ctx.addEllipse(in: CGRect(x: chrC.x - r, y: chrC.y - r, width: r * 2, height: r * 2))
        ctx.clip()
        let chrGrad = grad([
            (0.22, 0.28, 0.36, 1),
            (0.76, 0.82, 0.88, 1),
            (0.09, 0.09, 0.10, 1),
            (0.36, 0.28, 0.21, 1),
        ], locs: [0, 0.46, 0.54, 1])
        ctx.drawLinearGradient(chrGrad, start: CGPoint(x: chrC.x, y: chrC.y - r), end: CGPoint(x: chrC.x, y: chrC.y + r), options: [])
        // Reflected cool window quad & warm lamp hotspot.
        ctx.setFillColor(red: 0.86, green: 0.94, blue: 1.0, alpha: 0.95)
        ctx.fill(CGRect(x: chrC.x - r * 0.62, y: chrC.y - r * 0.48, width: r * 0.38, height: r * 0.34))
        let spec = grad([(1.0, 0.96, 0.85, 1), (1.0, 0.72, 0.35, 0.5), (1.0, 0.72, 0.35, 0)], locs: [0, 0.4, 1])
        ctx.drawRadialGradient(spec, startCenter: CGPoint(x: chrC.x + r * 0.42, y: chrC.y - r * 0.30), startRadius: 1, endCenter: CGPoint(x: chrC.x + r * 0.42, y: chrC.y - r * 0.30), endRadius: r * 0.34, options: [.drawsBeforeStartLocation])
        ctx.restoreGState()

        // 3. ColorChecker 24-patch chart standing between the two spheres.
        let cw = w * (isFront ? 0.165 : 0.125)
        let ch = cw * 0.68
        let chartRect = CGRect(x: w * 0.5 - cw * 0.5, y: tableY - ch + h * 0.002, width: cw, height: ch)
        ctx.setFillColor(red: 0.07, green: 0.07, blue: 0.08, alpha: 1)
        ctx.fill(chartRect)
        let pad = cw * 0.035
        let pw = (cw - pad * 7) / 6.0
        let ph = (ch - pad * 5) / 4.0
        for row in 0..<4 {
            for col in 0..<6 {
                let p = colorChecker[row * 6 + col]
                ctx.setFillColor(red: p.0, green: p.1, blue: p.2, alpha: 1)
                ctx.fill(CGRect(
                    x: chartRect.minX + pad + CGFloat(col) * (pw + pad),
                    y: chartRect.minY + pad + CGFloat(row) * (ph + pad),
                    width: pw, height: ph
                ))
            }
        }
    }

    /// Blits a slightly-oversized `plate` into a `32BGRA` `CVPixelBuffer` with smooth handheld pan/zoom.
    static func renderFrame(
        plate: CGImage,
        width: Int,
        height: Int,
        phase: Double,
        into pool: CVPixelBufferPool? = nil
    ) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        if let pool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        } else {
            let attrs: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferCGImageCompatibilityKey: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            ]
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        }
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: base,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bpr,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        let overscan: CGFloat = 1.06
        let dw = CGFloat(width) * overscan
        let dh = CGFloat(height) * overscan
        let dx = (CGFloat(width) - dw) * 0.5 + CGFloat(sin(phase * 1.1)) * CGFloat(width) * 0.018
        let dy = (CGFloat(height) - dh) * 0.5 + CGFloat(cos(phase * 0.8)) * CGFloat(height) * 0.014
        ctx.interpolationQuality = .low
        ctx.draw(plate, in: CGRect(x: dx, y: dy, width: dw, height: dh))
        return pb
    }

    /// Generates a physically plausible linear HDR 2:1 equirectangular studio environment map.
    static func makeStudioHDRI(width: Int = 512) -> LinearHDRImage {
        let w = max(64, width)
        let h = w / 2
        var rgb = [Float](repeating: 0, count: w * h * 3)
        let lampDir = simd_normalize(SIMD3<Float>(0.68, 0.34, -0.65))
        let winDir = simd_normalize(SIMD3<Float>(-0.72, 0.25, -0.64))
        let softboxDir = simd_normalize(SIMD3<Float>(0.05, 0.88, -0.47))

        for y in 0..<h {
            let v = (Float(y) + 0.5) / Float(h)
            let lat = (0.5 - v) * Float.pi
            let cosLat = cosf(lat)
            let sinLat = sinf(lat)
            for x in 0..<w {
                let u = (Float(x) + 0.5) / Float(w)
                let lon = (u - 0.5) * 2.0 * Float.pi
                let d = SIMD3<Float>(cosLat * sinf(lon), sinLat, -cosLat * cosf(lon))

                // Base room bounce: floor, walls, ceiling.
                var c: SIMD3<Float>
                if d.y < -0.15 {
                    c = SIMD3<Float>(0.045, 0.043, 0.040)
                } else if d.y > 0.38 {
                    c = SIMD3<Float>(0.09, 0.095, 0.11)
                } else {
                    let warm = max(0, d.x) * 0.08
                    let cool = max(0, -d.x) * 0.08
                    c = SIMD3<Float>(0.11 + warm, 0.11 + warm * 0.6 + cool * 0.7, 0.115 + cool)
                }

                // Cool 6500 K studio window (rectangular-ish angular lobe, ~5.8 linear).
                let dw = simd_dot(d, winDir)
                if dw > 0.5 {
                    let t = min(1.0, (dw - 0.5) / 0.38)
                    c += SIMD3<Float>(0.22, 0.28, 0.38) * (t * t)
                }
                if dw > 0.88 {
                    let t = min(1.0, (dw - 0.88) / 0.04)
                    c += SIMD3<Float>(4.6, 5.4, 6.8) * (t * t)
                }

                // Warm 3200 K practical lamp (sharp peak ~14.0 linear).
                let dl = simd_dot(d, lampDir)
                if dl > 0.65 {
                    let t = min(1.0, (dl - 0.65) / 0.315)
                    c += SIMD3<Float>(0.55, 0.32, 0.12) * powf(t, 3)
                }
                if dl > 0.965 {
                    let t = min(1.0, (dl - 0.965) / 0.02)
                    c += SIMD3<Float>(14.5, 9.2, 4.1) * (t * t)
                }

                // Overhead neutral softbox (~3.2 linear).
                let ds = simd_dot(d, softboxDir)
                if ds > 0.93 {
                    let t = min(1.0, (ds - 0.93) / 0.03)
                    c += SIMD3<Float>(3.0, 2.95, 2.85) * t
                }

                let i = (y * w + x) * 3
                rgb[i] = c.x; rgb[i + 1] = c.y; rgb[i + 2] = c.z
            }
        }
        return LinearHDRImage(width: w, height: h, rgb: rgb, chromaticities: ColorScience.rec709Primaries)
    }

    /// Builds a crisp architectural studio `MeshData` (floor, walls, window, door, table, pedestal)
    /// with vertex colors, normals, confidence, and `ARMeshClassification` face classes.
    static func makeArchitecturalRoomMesh() -> MeshData {
        var mesh = MeshData()

        func addQuad(
            _ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>,
            color: SIMD3<UInt8>,
            classID: UInt8,
            conf: UInt8 = 2
        ) {
            let nRaw = simd_cross(b - a, c - a)
            let len = simd_length(nRaw)
            let n = len > 1e-6 ? nRaw / len : SIMD3<Float>(0, 1, 0)
            let base = UInt32(mesh.vertices.count)
            for p in [a, b, c, d] {
                mesh.vertices.append(p)
                mesh.normals.append(n)
                // Subtle warm-right / cool-left ambient lighting bake on vertex colors.
                let warm = max(0, min(1, (p.x + 2.6) / 5.2))
                let heightShade = 0.84 + 0.16 * max(0, min(1, p.y / 2.8))
                let r = min(255, max(0, Float(color.x) * heightShade * (0.92 + 0.18 * warm)))
                let g = min(255, max(0, Float(color.y) * heightShade * (0.96 + 0.06 * warm)))
                let bl = min(255, max(0, Float(color.z) * heightShade * (1.08 - 0.14 * warm)))
                mesh.colors.append(SIMD3<UInt8>(UInt8(r), UInt8(g), UInt8(bl)))
                mesh.confidence.append(conf)
            }
            mesh.indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
            mesh.faceClasses.append(contentsOf: [classID, classID])
        }

        func addGrid(
            origin: SIMD3<Float>, u: SIMD3<Float>, v: SIMD3<Float>,
            nu: Int, nv: Int, color: SIMD3<UInt8>, classID: UInt8, conf: UInt8 = 2
        ) {
            for iu in 0..<nu {
                for iv in 0..<nv {
                    let u0 = Float(iu) / Float(nu), u1 = Float(iu + 1) / Float(nu)
                    let v0 = Float(iv) / Float(nv), v1 = Float(iv + 1) / Float(nv)
                    let p00 = origin + u * u0 + v * v0
                    let p10 = origin + u * u1 + v * v0
                    let p11 = origin + u * u1 + v * v1
                    let p01 = origin + u * u0 + v * v1
                    addQuad(p00, p10, p11, p01, color: color, classID: classID, conf: conf)
                }
            }
        }

        func addBox(min mn: SIMD3<Float>, max mx: SIMD3<Float>, color: SIMD3<UInt8>, classID: UInt8) {
            let p000 = SIMD3(mn.x, mn.y, mn.z), p100 = SIMD3(mx.x, mn.y, mn.z)
            let p110 = SIMD3(mx.x, mx.y, mn.z), p010 = SIMD3(mn.x, mx.y, mn.z)
            let p001 = SIMD3(mn.x, mn.y, mx.z), p101 = SIMD3(mx.x, mn.y, mx.z)
            let p111 = SIMD3(mx.x, mx.y, mx.z), p011 = SIMD3(mn.x, mx.y, mx.z)
            addQuad(p011, p111, p110, p010, color: color, classID: classID) // +Y top
            addQuad(p000, p100, p101, p001, color: color, classID: classID) // -Y bottom
            addQuad(p001, p101, p111, p011, color: color, classID: classID) // +Z front
            addQuad(p100, p000, p010, p110, color: color, classID: classID) // -Z back
            addQuad(p101, p100, p110, p111, color: color, classID: classID) // +X right
            addQuad(p000, p001, p011, p010, color: color, classID: classID) // -X left
        }

        let x0: Float = -2.6, x1: Float = 2.6
        let z0: Float = -2.2, z1: Float = 2.2
        let h: Float = 2.85

        // Floor (class 2 = floor), normal +Y.
        addGrid(origin: SIMD3(x0, 0, z1), u: SIMD3(x1 - x0, 0, 0), v: SIMD3(0, 0, z0 - z1), nu: 10, nv: 8, color: SIMD3(96, 94, 90), classID: 2)
        // Back wall z=z0 (class 1 = wall), normal +Z.
        addGrid(origin: SIMD3(x0, 0, z0), u: SIMD3(x1 - x0, 0, 0), v: SIMD3(0, h, 0), nu: 10, nv: 6, color: SIMD3(148, 146, 142), classID: 1)
        // Left wall x=x0, normal +X.
        addGrid(origin: SIMD3(x0, 0, z1), u: SIMD3(0, 0, z0 - z1), v: SIMD3(0, h, 0), nu: 8, nv: 6, color: SIMD3(142, 148, 156), classID: 1)
        // Right wall x=x1, normal -X.
        addGrid(origin: SIMD3(x1, 0, z0), u: SIMD3(0, 0, z1 - z0), v: SIMD3(0, h, 0), nu: 8, nv: 6, color: SIMD3(154, 144, 134), classID: 1)
        // Front wall (lower cutaway half? Keep full low-height or full wall for realistic 360 room; keep low 0.9 m curb or full wall — full wall with slightly lower confidence on corners looks authentic in SpaceView, wait: 3/4 walls + partial back wall lets 3D orbit see right inside immediately!).
        addGrid(origin: SIMD3(x1, 0, z1), u: SIMD3(x0 - x1, 0, 0), v: SIMD3(0, 0.35, 0), nu: 8, nv: 1, color: SIMD3(120, 118, 115), classID: 1, conf: 1)

        // Window on back-left wall (class 6 = window).
        addBox(min: SIMD3(-1.95, 0.95, z0 + 0.01), max: SIMD3(-0.55, 2.25, z0 + 0.07), color: SIMD3(185, 214, 244), classID: 6)
        // Window frame sill.
        addBox(min: SIMD3(-2.02, 0.90, z0 + 0.01), max: SIMD3(-0.48, 0.96, z0 + 0.14), color: SIMD3(64, 66, 72), classID: 1)

        // Door on right wall (class 7 = door).
        addBox(min: SIMD3(x1 - 0.06, 0.0, -0.45), max: SIMD3(x1 - 0.01, 2.12, 0.48), color: SIMD3(126, 92, 64), classID: 7)

        // Studio table (class 4 = table) centered at (0, 0, -0.65).
        let oak = SIMD3<UInt8>(168, 128, 90)
        let leg = SIMD3<UInt8>(58, 60, 64)
        addBox(min: SIMD3(-0.85, 0.72, -1.05), max: SIMD3(0.85, 0.78, -0.25), color: oak, classID: 4)
        for lx: Float in [-0.78, 0.72] {
            for lz: Float in [-0.98, -0.32] {
                addBox(min: SIMD3(lx, 0, lz), max: SIMD3(lx + 0.06, 0.72, lz + 0.06), color: leg, classID: 4)
            }
        }

        // VFX look-dev pedestal (class 4 = table) at (1.35, 0, -0.95).
        addBox(min: SIMD3(1.12, 0.0, -1.18), max: SIMD3(1.58, 1.05, -0.72), color: SIMD3(190, 188, 182), classID: 4)
        // Studio stool / seat (class 5 = seat) at (-1.35, 0, -0.25).
        addBox(min: SIMD3(-1.58, 0.0, -0.48), max: SIMD3(-1.12, 0.46, -0.02), color: SIMD3(78, 84, 92), classID: 5)

        return mesh
    }

    /// Generates a smooth 90-pose curved camera path inside the studio room (ARKit Y-up, camera looks -Z).
    static func makeCurvedPoses(count: Int = 90, tStart: Double = 1000.0, fps: Double = 30.0) -> [CameraPoseSample] {
        var out: [CameraPoseSample] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let u = Float(i) / Float(max(1, count - 1))
            let angle = (u - 0.5) * 1.9 // sweep ~110° arc
            let radius: Float = 1.65 + 0.18 * sinf(u * .pi * 2)
            let pos = SIMD3<Float>(sinf(angle) * radius, 1.48 + 0.08 * sinf(u * .pi * 3), 0.35 + cosf(angle) * radius * 0.75)
            let target = SIMD3<Float>(0.25 * sinf(angle * 0.6), 0.95 + 0.12 * cosf(u * .pi * 2), -0.75)
            let forward = simd_normalize(target - pos) // camera -Z
            let back = -forward
            let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
            let up = simd_cross(back, right)
            let m = simd_float4x4(columns: (
                SIMD4<Float>(right.x, right.y, right.z, 0),
                SIMD4<Float>(up.x, up.y, up.z, 0),
                SIMD4<Float>(back.x, back.y, back.z, 0),
                SIMD4<Float>(pos.x, pos.y, pos.z, 1)
            ))
            out.append(CameraPoseSample(
                frame: i,
                tHost: tStart + Double(i) / fps,
                transform: m,
                fx: 1480, fy: 1480, cx: 960, cy: 720,
                tracking: 2
            ))
        }
        return out
    }

    /// Generates a synthetic decaying room impulse response with 100 ms pre-roll and target RT60 (seconds).
    static func makeSyntheticIR(sampleRate: Double = 48_000, rt60: Double = 0.42, duration: Double = 1.3, seed: UInt64 = 42) -> [Float] {
        let n = Int(sampleRate * duration)
        let pre = Int(sampleRate * 0.10)
        var rng = RNG(seed: seed)
        var out = [Float](repeating: 0, count: n)
        // Amplitude decays by 60 dB (10^-3) in `rt60` seconds: exp(-ln(1000) * t / rt60).
        let decay = log(1000.0) / max(0.05, rt60)
        let noiseFloor: Float = 0.00018 // ~ -75 dBFS -> > 60 dB SNR
        for i in 0..<n {
            var s = rng.nextSigned() * noiseFloor
            if i == pre {
                s += 0.85
            } else if i > pre {
                let t = Double(i - pre) / sampleRate
                let env = Float(exp(-decay * t))
                // Mix crisp early reflections + diffuse noise tail.
                s += rng.nextSigned() * 0.42 * env
                if i == pre + Int(0.011 * sampleRate) { s += 0.28 }
                if i == pre + Int(0.023 * sampleRate) { s -= 0.19 }
            }
            out[i] = max(-0.99, min(0.99, s))
        }
        return out
    }

    /// Generates distinct dual-mic audio (front voice-like ~ -16 dBFS + optional chirp; back room ~ -38 dBFS).
    static func makeDualMicAudio(sampleRate: Double = 48_000, duration: Double = 3.0, chirpAtS: Double? = 0.45, seed: UInt64 = 7) -> (front: [Float], back: [Float]) {
        let n = Int(sampleRate * duration)
        var rng = RNG(seed: seed)
        var front = [Float](repeating: 0, count: n)
        var back = [Float](repeating: 0, count: n)
        var lp: Float = 0
        var phase = 0.0
        for i in 0..<n {
            let t = Double(i) / sampleRate
            // Syllable-modulated warm harmonic voice on front mic (~ -16 dBFS peak, active after 0.9 s).
            let syl = max(0.0, sin(2 * .pi * 3.2 * t) * 0.65 + 0.35 * sin(2 * .pi * 1.1 * t))
            let gate = t > 0.9 && t < duration - 0.15 ? syl : 0.0
            let f0 = 135.0 + 18.0 * sin(2 * .pi * 1.7 * t)
            let voice = Float(gate * (
                0.11 * sin(phase) +
                0.06 * sin(phase * 2.0) +
                0.03 * sin(phase * 3.0) +
                0.015 * sin(phase * 5.0)
            ))
            phase += 2 * .pi * f0 / sampleRate
            let w1 = rng.nextSigned()
            let w2 = rng.nextSigned()
            lp = lp * 0.92 + w2 * 0.08
            front[i] = voice + w1 * 0.0008
            // Back mic hears mostly independent room ambience + weak delayed bleed.
            let delayed = i >= 180 ? front[i - 180] * 0.06 : 0
            back[i] = delayed + lp * 0.009 + w2 * 0.0018
        }
        if let cAt = chirpAtS {
            let chirp = PCMConverter.makeChirpSamples(sampleRate: sampleRate, duration: 0.35, f0: 1000, f1: 6000, fadeS: 0.01, amplitude: 0.55)
            let start = max(0, Int(cAt * sampleRate))
            for k in 0..<chirp.count where start + k < n {
                front[start + k] = max(-0.98, min(0.98, front[start + k] + chirp[k]))
                if start + k + 40 < n {
                    back[start + k + 40] = max(-0.98, min(0.98, back[start + k + 40] + chirp[k] * 0.22))
                }
            }
        }
        return (front, back)
    }

    /// Converts an sRGB `CGImage` to a `LinearHDRImage`.
    static func linearImage(from cg: CGImage) -> LinearHDRImage? {
        let w = cg.width, h = cg.height
        let bpr = w * 4
        var px = [UInt8](repeating: 0, count: bpr * h)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ok = px.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3 + 0] = ColorScience.sRGBToLinear(Float(px[i * 4 + 0]) / 255.0)
            rgb[i * 3 + 1] = ColorScience.sRGBToLinear(Float(px[i * 4 + 1]) / 255.0)
            rgb[i * 3 + 2] = ColorScience.sRGBToLinear(Float(px[i * 4 + 2]) / 255.0)
        }
        return LinearHDRImage(width: w, height: h, rgb: rgb, chromaticities: ColorScience.rec709Primaries)
    }
}

/// Seeds 3 genuine, schema-valid `.witness` v2.2 demo bundles in Simulator `Documents/`.
/// Fast (< 3 s total) and idempotent (skips existing complete demo bundles unless `force == true`).
actor DemoBundleSeeder {
    static let shared = DemoBundleSeeder()

    static let demo1Name = "2026-12-23 14.22.08.witness" // SC04-A T2 (CLEAN, flagged, Do It All)
    static let demo2Name = "2026-12-23 13.50.41.witness" // SC04-B T1 (WARN, Other camera)
    static let demo3Name = "2026-12-23 11.14.19.witness" // SC03-C T4 (DROPS, Dual)

    private var inFlightTask: Task<Void, Never>?

    func seedIfNeeded(in root: URL, force: Bool = false, onlyWhenEmpty: Bool = false) async {
        while let active = inFlightTask {
            await active.value
            if inFlightTask == active {
                inFlightTask = nil
            }
        }
        let task = Task {
            await Self.performSeed(in: root, force: force, onlyWhenEmpty: onlyWhenEmpty)
        }
        inFlightTask = task
        await task.value
        if inFlightTask == task {
            inFlightTask = nil
        }
    }

    private var inFlightScriptsTask: Task<Void, Never>?

    func seedDemoScriptsIfNeeded(in root: URL, includeScriptTakes: Bool = true, force: Bool = false) async {
        while let active = inFlightScriptsTask {
            await active.value
            if inFlightScriptsTask == active { inFlightScriptsTask = nil }
        }
        let task = Task {
            await Self.performScriptSeed(in: root, includeScriptTakes: includeScriptTakes, force: force)
        }
        inFlightScriptsTask = task
        await task.value
        if inFlightScriptsTask == task { inFlightScriptsTask = nil }
    }

    private static func performScriptSeed(in root: URL, includeScriptTakes: Bool, force: Bool) async {
        let store = ScriptStore(documentsRoot: root)
        let now = Date.now
        let created = now.addingTimeInterval(-172_800)
        let backgrounds = ScriptProject(
            id: "why-fake-backgrounds-look-fake", title: "Why Fake Backgrounds Look Fake",
            body: """
            ## Hook
            Look at the gap under this door. That strip is pure black, and nothing else in the shot is.
            [Cut to raw plate]

            ## Black Levels
            We shot the actor on a stage and added the hallway later. Look at the shadows in his jacket. Even the darkest folds have a little blue in them. I’ll lift the blacks in the hallway and cool them down until they match.

            ## Edge Light
            [Hold up chrome ball]
            See that white rectangle in the ball? That’s our softbox. It’s catching his left shoulder, so I’m putting a window on that side of the hallway.

            ## Wrap
            [Split screen: before and after]
            The blacks match now, and the light on his shoulder comes from the window.
            """,
            notes: "Hold up the grey and chrome ball during the lighting beat.",
            camera: .front, wpm: 145, createdAt: created, updatedAt: now.addingTimeInterval(-600)
        )
        let hologram = ScriptProject(
            id: "forty-cent-hologram-prop", title: "The $0.40 Hologram Prop",
            body: """
            ## Hook
            That little spinning planet above my hand cost forty cents. That’s what I paid for this scrap of acrylic.

            ## The Trick
            [Tilt clear acrylic sheet]
            My phone is lying flat on the table, playing the animation against black. Tip the acrylic halfway toward the camera and the reflection stands straight up. The camera can see straight through the rest.

            ## On Camera
            [Dim desk lamp]
            I’m cutting the light on the table so you lose the edges of the plastic. Now I can slide my hand right under the planet.
            """,
            notes: "Angle the clear acrylic sheet 45° away from the window.",
            camera: .both, wpm: 140, createdAt: created, updatedAt: now.addingTimeInterval(-7_200)
        )
        let handheld = ScriptProject(
            id: "matching-handheld-lens-shake", title: "Matching Handheld Lens Shake",
            body: """
            ## Hook
            Watch the corner of this sign when I pick up the camera. It slips off the wall for two frames, then pops right back into place.

            ## Rolling Shutter
            [Show tracked wireframe]
            The track is solid. But the phone reads the top of the frame before the bottom, so the doorframe leans as I pan.

            ## Fix
            I’ll skew the sign until its edge follows the doorframe. Then I’ll scrub back through the shake to check that it stays on the wall.
            """,
            notes: "Start with the phone on the desk, then pick it up.",
            camera: .front, wpm: 135, createdAt: created, updatedAt: now.addingTimeInterval(-86_400)
        )
        for script in [backgrounds, hologram, handheld] where force || store.script(id: script.id) == nil {
            _ = try? store.save(script)
        }
        guard includeScriptTakes else { return }
        let takes: [(name: String, script: ScriptProject, number: Int, seconds: Double, flagged: Bool)] = [
            ("2026-12-28 15.10.12.witness", backgrounds, 1, 41, false),
            ("2026-12-28 15.12.04.witness", backgrounds, 2, 46, true),
            ("2026-12-28 15.14.29.witness", backgrounds, 3, 44, false),
            ("2026-12-28 13.40.18.witness", hologram, 1, 34, false),
        ]
        for take in takes {
            let dest = root.appending(path: take.name, directoryHint: .isDirectory)
            // A real recording could have the same timestamp, even during a forced demo reset.
            if FileManager.default.fileExists(atPath: dest.path) {
                guard force || !isComplete(dest),
                      let info = SafeJSON.readDictionary(from: dest.appending(path: "info.json")),
                      info["is_simulated"] as? Bool == true, info["script_id"] as? String == take.script.id else { continue }
            }
            await buildStaged(at: dest, in: root) { dir in
                await buildScriptTake(at: dir, script: take.script, number: take.number, seconds: take.seconds, flagged: take.flagged)
            }
        }
    }

    private static func buildScriptTake(at dir: URL, script: ScriptProject, number: Int, seconds: Double, flagged: Bool) async {
        let take = dir.appending(path: "take")
        let movie = take.appending(path: "face.mov")
        let date = SafeJSON.parseBundleDate(from: dir.lastPathComponent) ?? .now
        let start = 12_000.0 + Double(number) * 180
        let fps = 30.0
        let width = 480, height = 270
        let tc = String(dir.lastPathComponent.dropFirst(11).prefix(8)).replacingOccurrences(of: ".", with: ":") + ":00"
        do {
            try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
            let plate = StudioSceneRenderer.makeStudioPlate(
                width: 528, height: 297, isFrontView: true, includeProps: number != 1, encodeSpace: .appleLog2
            )
            let encoded = await encodeMovie(
                url: movie, plate: plate, width: width, height: height, fps: fps, slotIndices: Array(0..<12),
                tStart: start, colorSpace: .appleLog2, rotationDeg: 0, audioTracks: []
            )
            guard !encoded.writtenSlots.isEmpty, (try movie.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else { return }
            let face = camDict(
                type: "AVCaptureDeviceTypeBuiltInTrueDepthCamera", w: width, h: height, fps: fps, codec: encoded.codec,
                space: .appleLog2, iso: 200, exp: 1.0 / 60, fstop: 1.9, fl35: 23, rot: 0,
                frames: encoded.writtenSlots.count, dropped: 0, tStart: start, readoutS: nil,
                axis: "left_to_right", source: "unmeasured"
            )
            let takeInfo: [String: Any] = [
                "kind": "take", "main": "phone front", "seconds": seconds, "fps": fps, "dropped": 0,
                "main_dropped": 0, "face_frames": encoded.writtenSlots.count, "rotation_from": "gravity",
                "clock_domain": "host_mach_absolute", "timecode_start": tc, "cameras": ["face": face],
            ]
            try SafeJSON.writeThrowing(takeInfo, to: take.appending(path: "info.json"))

            let doc = script.parsed
            let timestamps = doc.beats.map { beat in
                let offset = seconds * Double(beat.wordIndex) / Double(max(1, doc.displayWords.count))
                return ScriptBeatTimestamp(index: beat.index, title: beat.title, wordIndex: beat.wordIndex,
                                           tHost: start + offset, elapsedSeconds: offset)
            }
            let snapshot = ScriptSnapshot(script: script, takeNumber: number, scrollMode: "voice",
                                          beatTimestamps: timestamps, capturedAt: date)
            try BundleLibrary.writeScriptSnapshot(snapshot, in: dir)
            var info: [String: Any] = [
                "format": "witness", "version": 2, "schema_minor": BundleLibrary.schemaMinor, "app_version": "2.0",
                "device_capabilities": Gear.simulatorProfile.deviceCapabilities(),
                "bundle_id": UUID().uuidString, "date": SafeJSON.isoString(date), "mode": "Take",
                "main": "phone front", "main_video": "take/face.mov", "parts": ["take"],
                "seconds": seconds, "take_seconds": seconds, "health": "CLEAN",
                "health_summary": "Good take. No problems found.", "health_issues": [[String: Any]](),
                "dropped": 0, "drops_by_stream": [String: Int](), "unfinished": false, "recovered": false,
                "flagged": flagged, "notes": flagged ? "Best pacing on the black-levels beat." : "",
                "storage_kind": "internal", "is_simulated": true,
            ]
            BundleLibrary.applyScriptLink(to: &info, snapshot: snapshot)
            try SafeJSON.writeThrowing(info, to: dir.appending(path: "info.json"))
            writeClockSync(to: dir, tStart: start, duration: seconds, date: date, tcStart: tc)
            _ = await ManifestEngine.generate(for: dir)
        } catch {
            AppLogger.warn("seeder", "Could not prepare a sample script take.")
        }
    }

    private static func isComplete(_ u: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: u.appending(path: "info.json").path) &&
            fm.fileExists(atPath: u.appending(path: ManifestEngine.filename).path)
    }

    private static func buildStaged(at dest: URL, in root: URL, build: @Sendable (URL) async -> Void) async {
        let fm = FileManager.default
        let stagingParent = root.appending(path: ".witness-seed-\(UUID().uuidString)", directoryHint: .isDirectory)
        let staged = stagingParent.appending(path: dest.lastPathComponent, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: stagingParent) }
        await build(staged)
        guard isComplete(staged) else { return }
        try? fm.removeItem(at: dest)
        do {
            try fm.moveItem(at: staged, to: dest)
        } catch {
            AppLogger.warn("seeder", "failed to move staged \(dest.lastPathComponent): \(error.localizedDescription)")
        }
    }

    private static func performSeed(in root: URL, force: Bool, onlyWhenEmpty: Bool) async {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)

        let existing = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in existing where entry.lastPathComponent.hasPrefix(".witness-seed-") {
            try? fm.removeItem(at: entry)
        }

        if onlyWhenEmpty && !force {
            let demoNames: Set<String> = [demo1Name, demo2Name, demo3Name]
            let hasBundle = existing.contains { url in
                guard url.pathExtension.lowercased() == "witness" else { return false }
                return demoNames.contains(url.lastPathComponent) ? isComplete(url) : true
            }
            if hasBundle { return }
        }

        let u1 = root.appending(path: demo1Name, directoryHint: .isDirectory)
        let u2 = root.appending(path: demo2Name, directoryHint: .isDirectory)
        let u3 = root.appending(path: demo3Name, directoryHint: .isDirectory)
        let need1 = force || !isComplete(u1)
        let need2 = force || !isComplete(u2)
        let need3 = force || !isComplete(u3)
        guard need1 || need2 || need3 else { return }

        let projects = ProjectStore(documentsRoot: root)
        let id = "44444444-0400-4000-8000-000000000004"
        let saved = projects.list().first { $0.id == id }
        let scene = saved ?? Project(
            id: id, name: "Scene 4", createdAt: SafeJSON.parseBundleDate(from: demo2Name) ?? .now,
            updatedAt: SafeJSON.parseBundleDate(from: demo1Name) ?? .now
        )
        if saved == nil, need1 || need2 {
            do { try projects.save(scene) }
            catch { AppLogger.warn("seeder", "Could not save the sample project.") }
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        await withTaskGroup(of: Void.self) { group in
            if need1 {
                group.addTask { await buildStaged(at: u1, in: root) { await buildSC04AT2(at: $0, project: scene) } }
            }
            if need2 {
                group.addTask { await buildStaged(at: u2, in: root) { await buildSC04BT1(at: $0, project: scene) } }
            }
            if need3 {
                group.addTask { await buildStaged(at: u3, in: root) { await buildSC03CT4(at: $0) } }
            }
        }
        AppLogger.info("seeder", String(format: "demo bundles ready in %.2f s", CFAbsoluteTimeGetCurrent() - t0))
    }

    // MARK: - Bundle 1: SC04-A T2 (CLEAN, flagged, 4K 30 · Log 2, full Do-It-All)

    private static func buildSC04AT2(at dir: URL, project: Project) async {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let takeDir = dir.appending(path: "take")
        let scanDir = dir.appending(path: "scan")
        let audioDir = dir.appending(path: "audio")
        let hdriDir = dir.appending(path: "hdri")
        let platesDir = dir.appending(path: "plates")
        let surveyDir = dir.appending(path: "survey")
        let slateDir = dir.appending(path: "slate")
        let metaDir = dir.appending(path: "metadata")
        for d in [takeDir, scanDir, audioDir, hdriDir, platesDir, surveyDir, slateDir, metaDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let journal = try? TakeJournal(bundleURL: dir, append: false)
        let bundleID = "11111111-0401-4002-8000-000000000001"
        let tScan = 10_200.0
        let tTake = 10_240.0
        let fps = 30.0
        let frameCount = 90 // 3.0 s
        let w = 640, h = 360
        let date = SafeJSON.parseBundleDate(from: demo1Name) ?? .now
        journal?.record(.begin, tHost: tScan, fields: ["bundle_id": bundleID, "mode": "Do It All", "main": "phone front"])

        // Audio: front (with 1->6 kHz chirp at 0.45 s) + back + ir_clap_01.
        let (frontPCM, backPCM) = StudioSceneRenderer.makeDualMicAudio(sampleRate: 48_000, duration: 3.0, chirpAtS: 0.45, seed: 101)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "front.wav"), planar: [frontPCM], sampleRate: 48_000, bitDepth: 24)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "back.wav"), planar: [backPCM], sampleRate: 48_000, bitDepth: 24)

        let irPCM = StudioSceneRenderer.makeSyntheticIR(sampleRate: 48_000, rt60: 0.42, duration: 1.3, seed: 303)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "ir_clap_01.wav"), planar: [irPCM], sampleRate: 48_000, bitDepth: 24)
        var irSnap = IRAnalyzer.analyze(samples: irPCM, sampleRate: 48_000, method: .clap, impulseTHost: tTake + 8.5)
        irSnap.savedPath = "audio/ir_clap_01.wav"
        try? SafeJSON.writeEncodable(irSnap, to: audioDir.appending(path: "ir_clap_01.json"))

        let meter = AudioMeterEngine(sampleRate: 48_000)
        meter.configure(channels: [
            .init(id: "front", label: "F", role: "Talent (Front)"),
            .init(id: "back", label: "B", role: "Room (Back)"),
        ], sampleRate: 48_000, bitDepth: 24, strategy: "FOA → Front/Back")
        meter.process(planar: [frontPCM, backPCM], tHost: tTake)
        let mSnap = meter.snapshot(at: tTake + 3.0)
        let mSums = meter.summaries()
        writeAudioInfo(to: audioDir.appending(path: "info.json"), strategy: "foa", snap: mSnap, summaries: mSums, startTHost: tTake, chirps: [tTake + 0.45])

        // Movies: real 3 s face.mov (with 0:a:0 front + 0:a:1 back) & room.mov.
        journal?.record(.partStart, tHost: tTake, fields: ["part": "take"])
        let facePlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: true, includeProps: true, encodeSpace: .appleLog2)
        let roomPlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: false, includeProps: true, encodeSpace: .appleLog2)
        let faceEnc = await encodeMovie(
            url: takeDir.appending(path: "face.mov"), plate: facePlate, width: w, height: h,
            fps: fps, slotIndices: Array(0..<frameCount), tStart: tTake,
            colorSpace: .appleLog2, rotationDeg: 0, audioTracks: [frontPCM, backPCM]
        )
        let roomEnc = await encodeMovie(
            url: takeDir.appending(path: "room.mov"), plate: roomPlate, width: w, height: h,
            fps: fps, slotIndices: Array(0..<frameCount), tStart: tTake,
            colorSpace: .appleLog2, rotationDeg: 0, audioTracks: []
        )

        // frames.csv, frames_v2.csv, drops.csv (0 drops!).
        let tracker = DropTracker(csvURL: takeDir.appending(path: "drops.csv"))
        tracker.register(stream: "face", nominalFPS: fps)
        tracker.register(stream: "room", nominalFPS: fps)
        tracker.register(stream: "face_depth", nominalFPS: 15, isCFR: false)
        await writeFrameCSVs(
            takeDir: takeDir, tracker: tracker,
            streams: [
                ("face", fps, faceEnc.writtenSlots, [], .appleLog2, 200, 1.0 / 60.0, 1.9, "left_to_right", nil, w, h, []),
                ("room", fps, roomEnc.writtenSlots, [], .appleLog2, 320, 1.0 / 120.0, 2.2, "top_to_bottom", 0.0093, w, h, []),
            ],
            tStart: tTake
        )

        // Real LZFSE depth: take/face_depth.bin (320x180 f16) + scan/room_depth.bin (256x192 f32) + confidence (u8).
        let faceDepthCount = await writeSyntheticFaceDepth(dir: takeDir, frames: 12, tStart: tTake, tracker: tracker, dropIndex: nil)
        let scanDepthCount = await writeSyntheticRoomDepth(dir: scanDir, frames: 10, tStart: tScan)
        await tracker.close()
        let stats = tracker.allStats()

        // Architectural 3D scan: room.obj + room_colored.ply + 90-pose path.csv + lighting.csv + scan/info.json.
        let mesh = StudioSceneRenderer.makeArchitecturalRoomMesh()
        try? OBJExporter.write(mesh, to: scanDir.appending(path: "room.obj"), includeNormals: false, includeColors: false, includeGroups: false)
        try? PLYExporter.write(mesh, to: scanDir.appending(path: "room_colored.ply"), ascii: false)
        let poses = StudioSceneRenderer.makeCurvedPoses(count: 90, tStart: tScan, fps: 30)
        await writePathCSV(to: scanDir.appending(path: "path.csv"), poses: poses)
        if let lw = try? AsyncTableWriter(url: scanDir.appending(path: "lighting.csv"), header: WitnessCSV.lighting) {
            for i in stride(from: 0, to: 90, by: 10) {
                lw.appendRawRow("\(WitnessCSV.fmt(tScan + Double(i) / 30.0)),1080.0,5150.0,0.012,0.68,0.34,-0.65,1.4")
            }
            await lw.close()
        }
        SafeJSON.write([
            "kind": "scan", "seconds": 3.0, "dropped": 0, "frames": 90, "faces": 0,
            "mesh_parts": 6, "room_depth_frames": scanDepthCount, "sides": 8, "looked_up": true,
            "vertices": mesh.vertices.count, "triangles": mesh.triangleCount,
            "chirps": [Double](), "lamps": [[0.68, 0.34, -0.65]], "lamp_exposures": [1.0, 1.0 / 16.0, 1.0 / 256.0],
        ], to: scanDir.appending(path: "info.json"))

        writeRoomPlan(to: scanDir.appending(path: "roomplan/room.json"), date: date)

        // Real HDRI: env.exr + env.hdr + env_preview.png + coverage.json + sh_lighting.json.
        let hdriImg = StudioSceneRenderer.makeStudioHDRI(width: 512)
        let hdriStats = HDRIStitcher.computeSHAndStats(hdriImg)
        let allSectors = HDRIProgress.defaultSectors.map { HDRISector(id: $0.id, azimuthDeg: $0.azimuthDeg, elevationDeg: $0.elevationDeg, captured: true) }
        let stitchRes = HDRIStitchResult(
            image: hdriImg, coverageFraction: 1.0,
            dynamicRangeEV: hdriStats.drEV, dominantLightKelvin: hdriStats.cctK,
            dominantLightDirection: hdriStats.dir, shCoefficientsRGB: hdriStats.sh
        )
        _ = try? HDRIStitcher.writeOutputs(stitchRes, to: hdriDir, writeEXR: true, writeHDR: true, sectors: allSectors)

        // Clean plate: clean_plate_01.png + .exr + .json.
        if let cleanCG = StudioSceneRenderer.makeStudioPlate(width: 512, height: 288, isFrontView: true, includeProps: false, encodeSpace: .rec709) {
            if let png = UIImage(cgImage: cleanCG).pngData() {
                try? png.write(to: platesDir.appending(path: "clean_plate_01.png"), options: .atomic)
            }
            if let lin = StudioSceneRenderer.linearImage(from: cleanCG) {
                try? EXRExporter.write(lin, to: platesDir.appending(path: "clean_plate_01.exr"))
            }
            SafeJSON.write([
                "index": 1, "frames_stacked": 5, "method": "temporal_median",
                "exposure_s": 1.0 / 60.0, "iso": 200, "kelvin": 5200, "lens": "wide",
                "matched_take": "SC04-A T2", "t_host": tTake + 5.2,
            ], to: platesDir.appending(path: "clean_plate_01.json"))
        }

        // Survey points.
        let sPts: [SurveyPoint] = [
            SurveyPoint(label: "Origin", kind: .origin, position: SIMD3(0, 0, 0), tHost: tScan + 0.5, confidence: 2),
            SurveyPoint(label: "A-Cam", kind: .aCam, position: SIMD3(0.0, 1.48, 1.55), tHost: tScan + 1.0, confidence: 2),
            SurveyPoint(label: "Table L", kind: .prop, position: SIMD3(-0.85, 0.78, -0.65), tHost: tScan + 1.5, confidence: 2),
            SurveyPoint(label: "Table R", kind: .prop, position: SIMD3(0.85, 0.78, -0.65), tHost: tScan + 2.0, confidence: 2),
            SurveyPoint(label: "Pedestal", kind: .actor, position: SIMD3(1.35, 0.0, -0.95), tHost: tScan + 2.5, confidence: 2),
        ]
        try? await BundleLibrary.writeSurvey(points: sPts, cameraHeightM: 1.48, to: surveyDir)

        // Slate, A-Cam (Sony a6700), Sun, Flicker, ClockSync, Lenses, IMU, Events.
        let slate = SlateMetadata(
            production: "WITNESS DEMO", roll: "A004", scene: "04", shot: "A", take: 2,
            cameraLabel: "W", director: "A. Rivera", dp: "M. Chen", vfxSup: "S. Patel",
            filter: "Clear", notes: "Grey and chrome balls are on the table as a light reference.",
            isTailSlate: false, isMOS: false, useChirp: true, showColorStrip: true,
            shotUUID: "A004-SC04A-T02"
        )
        try? SafeJSON.writeEncodable(slate, to: slateDir.appending(path: "slate.json"))
        if let sw = try? AsyncTableWriter(url: slateDir.appending(path: "events.csv"), header: WitnessCSV.slateEvents) {
            sw.appendRow([WitnessCSV.fmt(tTake + 0.45), WitnessCSV.fmt(tTake + 0.458), WitnessCSV.fmt(tTake + 0.462), "0.012000", "head_clap", "14:22:08:13", "04", "A", "2"])
            await sw.close()
        }

        var acam = ACamMetadata()
        acam.body = "Sony a6700"; acam.sensorWidthMM = 23.3; acam.sensorHeightMM = 15.5
        acam.lensModel = "Sigma 18-50mm f/2.8 DC DN"; acam.focalLengthMM = 24; acam.tStop = 2.8
        acam.focusDistanceM = 2.15; acam.fps = 29.97; acam.shutterAngleDeg = 180; acam.iso = 800
        acam.kelvin = 5200; acam.colorSpace = "S-Log3 / S-Gamut3.Cine"; acam.codec = "XAVC S-I 4K"
        acam.cameraHeightM = 1.48; acam.vfxTags = ["Matchmove", "Relight", "CG Char"]
        try? SafeJSON.writeEncodable(acam, to: metaDir.appending(path: "acam.json"))

        let sun = SunPosition.compute(date: date, latitude: 35, longitude: -120, altitudeM: 5, trueHeadingDeg: 142)
        try? SafeJSON.writeEncodable(sun, to: metaDir.appending(path: "sun.json"))

        let flicker = FlickerReading(
            isAnalyzing: false, detectedHz: 120.0, mainsHz: 60, modulationPercent: 3.4,
            severity: "low", systemFlickerSignal: false, recommendedShutters: [30, 60, 120],
            spectrum: (0..<72).map { i in let f = Double(40 + i * 5); return Float(exp(-pow((f - 120) / 9, 2)) * 0.85 + 0.04) },
            note: "120 Hz (60 Hz mains) · 1/60 s clean"
        )
        try? SafeJSON.writeEncodable(flicker, to: metaDir.appending(path: "flicker.json"))

        writeClockSync(to: dir, tStart: tTake, duration: 3.0, date: date, tcStart: "14:22:08:00")
        SafeJSON.write(LensCalibrationEngine.simulatorLensesJSON(), to: dir.appending(path: "lenses.json"))
        await writeMotionCSVs(to: dir, tStart: tTake, duration: 3.0)

        if let ew = try? AsyncTableWriter(url: dir.appending(path: "events.csv"), header: WitnessCSV.events) {
            ew.appendRow([WitnessCSV.fmt(tTake + 0.95), "marker", "CG sphere handoff", "1"])
            ew.appendRow([WitnessCSV.fmt(tTake + 2.15), "marker", "Key light flare peak", "2"])
            await ew.close()
        }

        let verdict = Verdict(grade: .good, why: nil, atSeconds: nil, smearUsual: 0.0032, smearWorst: 0.0089, darkShare: 0, lostShare: 0, laserReach: 0.86, inside: true)
        let health = HealthEvaluator.evaluate(.init(streamStats: stats, mainStream: "face", audioExpected: true, audioPeakLinear: 0.55, audioDistinctness: .distinct, verdict: verdict))

        let takeInfo: [String: Any] = [
            "kind": "take", "main": "phone front", "seconds": 3.0, "fps": fps,
            "dropped": 0, "main_dropped": 0, "face_frames": faceEnc.writtenSlots.count, "room_frames": roomEnc.writtenSlots.count,
            "face_depth_frames": faceDepthCount, "room_depth_frames": 0,
            "chirps": [tTake + 0.45], "camera_clock_shift": [0.0, 0.0], "raw_camera_clock_shift": [0.00012, 0.00013],
            "clock_domain": "host_mach_absolute", "rotation_from": "gravity", "exposure_follows": false,
            "timecode_start": "14:22:08:00",
            "microphones": "face, room", "microphones_from": "all sides", "microphone": "iPhone Microphone (FOA)",
            "sound_in": "take/face.mov", "sound_peak": 0.55, "sound_tracks": 2,
            "drops_by_stream": ["face": 0, "room": 0, "face_depth": 0],
            "stream_stats": stats.compactMap(SafeJSON.dictionary(from:)),
            "exposure_shifts": [[String: Any]](),
            "verdict": JudgeEngine.dictionary(from: verdict),
            "cameras": [
                "face": camDict(type: "AVCaptureDeviceTypeBuiltInTrueDepthCamera", w: w, h: h, fps: fps, codec: faceEnc.codec, space: .appleLog2, iso: 200, exp: 1.0 / 60.0, fstop: 1.9, fl35: 23, rot: 0, frames: faceEnc.writtenSlots.count, dropped: 0, tStart: tTake, readoutS: nil, axis: "left_to_right", source: "unmeasured"),
                "room": camDict(type: "AVCaptureDeviceTypeBuiltInUltraWideCamera", w: w, h: h, fps: fps, codec: roomEnc.codec, space: .appleLog2, iso: 320, exp: 1.0 / 120.0, fstop: 2.2, fl35: 13, rot: 0, frames: roomEnc.writtenSlots.count, dropped: 0, tStart: tTake, readoutS: 0.0093, axis: "top_to_bottom", source: "measured_profile"),
            ],
        ]
        SafeJSON.write(takeInfo, to: takeDir.appending(path: "info.json"))

        let rootInfo: [String: Any] = [
            "format": "witness", "version": 2, "schema_minor": BundleLibrary.schemaMinor, "app_version": "2.0",
            "device_capabilities": Gear.simulatorProfile.deviceCapabilities(),
            "monitor_look": Setup.Screen(look: .customLUT, customLUT: BuiltInLook.filmic.filename).monitorLook(),
            "project_id": project.id, "project_name": project.name,
            "bundle_id": bundleID, "main": "phone front", "main_video": "take/face.mov",
            "main_camera": "iPhone 18 Pro front camera", "main_lens": "",
            "mode": "Do It All", "wanted": "take", "format_summary": "4K 30 · Log 2",
            "parts": ["scan", "hdri", "take", "audio"], "scan": "before", "scan_shares_space": false,
            "seconds": 6.0, "take_seconds": 3.0, "dropped": 0,
            "drops_by_stream": ["face": 0, "room": 0, "face_depth": 0],
            "health": health.grade.rawValue, "health_summary": health.summary, "health_issues": [[String: Any]](),
            "verdict": JudgeEngine.dictionary(from: verdict),
            "phone": "iPhone 18 Pro", "system": "27.2", "heat": 0,
            "date": SafeJSON.isoString(date), "clock_offset_to_unix": date.timeIntervalSince1970 - tTake,
            "storage_kind": "internal", "is_simulated": true, "recovered": false, "unfinished": false,
            "flagged": true, "notes": "Best take. Has room scan, light map and clean plate.",
            "has_hdri": true, "has_ir": true, "has_clean_plate": true,
            "has_survey": true, "has_object_scan": false, "has_room_plan": true, "has_face_scan": false,
            "slate": ["short_code": slate.shortCode, "scene": slate.scene, "shot": slate.shot, "take": slate.take, "roll": slate.roll],
            "sun": ["azimuth_deg": sun.azimuthDeg, "elevation_deg": sun.elevationDeg, "phase": sun.phase],
        ]
        SafeJSON.write(rootInfo, to: dir.appending(path: "info.json"))
        journal?.record(.partEnd, tHost: tTake + 3.0, fields: ["part": "take"])
        await journal?.commitAndClose(fields: ["health": "CLEAN"])
        _ = await ManifestEngine.generate(for: dir)
    }

    /// Writes a Room scan's room.json for the room drawn by makeArchitecturalRoomMesh: 5.2 × 4.4 m, 2.85 m high.
    /// Same layout as RoomPlanEngine: our summary, plus the encoded CapturedRoom. Transforms are column-major.
    private static func writeRoomPlan(to url: URL, date: Date) {
        typealias V = SIMD3<Double>
        func id(_ n: Int) -> String { String(format: "11111111-0401-4002-9000-%012d", n) }
        func transform(right: V = V(1, 0, 0), up: V = V(0, 1, 0), at p: V) -> [Double] {
            let out = simd_cross(right, up)
            return [right.x, right.y, right.z, 0, up.x, up.y, up.z, 0, out.x, out.y, out.z, 0, p.x, p.y, p.z, 1]
        }
        func element(_ n: Int, _ category: String, size: V, transform: [Double], parent: Int? = nil) -> [String: Any] {
            var e: [String: Any] = [
                "identifier": id(n), "story": 0,
                "category": [category: category == "door" ? ["isOpen": false] : [String: Any]()],
                "confidence": ["high": [String: Any]()],
                "dimensions": [size.x, size.y, size.z], "transform": transform,
            ]
            if let parent { e["parentIdentifier"] = id(parent) }
            return e
        }
        func surface(_ n: Int, _ category: String, size: V, transform: [Double], parent: Int? = nil) -> [String: Any] {
            element(n, category, size: size, transform: transform, parent: parent)
                .merging(["completedEdges": [Any](), "polygonCorners": [Any]()]) { a, _ in a }
        }

        let w = 5.2, d = 4.4, h = 2.85
        let walls = [
            surface(1, "wall", size: V(w, h, 0), transform: transform(at: V(0, h / 2, -d / 2))),
            surface(2, "wall", size: V(d, h, 0), transform: transform(right: V(0, 0, 1), at: V(w / 2, h / 2, 0))),
            surface(3, "wall", size: V(w, h, 0), transform: transform(right: V(-1, 0, 0), at: V(0, h / 2, d / 2))),
            surface(4, "wall", size: V(d, h, 0), transform: transform(right: V(0, 0, -1), at: V(-w / 2, h / 2, 0))),
        ]
        let doors = [
            surface(5, "door", size: V(0.93, 2.12, 0), transform: transform(right: V(0, 0, 1), at: V(w / 2, 1.06, 0.015)), parent: 2),
        ]
        let windows = [
            surface(6, "window", size: V(1.4, 1.3, 0), transform: transform(at: V(-1.25, 1.6, -d / 2)), parent: 1),
        ]
        let floors = [
            surface(7, "floor", size: V(w, d, 0), transform: transform(up: V(0, 0, -1), at: V(0, 0, 0))),
        ]
        let objects = [
            element(8, "table", size: V(1.7, 0.78, 0.8), transform: transform(at: V(0, 0.39, -0.65))),
            element(9, "chair", size: V(0.46, 0.46, 0.46), transform: transform(at: V(-1.35, 0.23, -0.25))),
            element(10, "storage", size: V(0.46, 1.05, 0.46), transform: transform(at: V(1.35, 0.525, -0.95))),
        ]
        SafeJSON.write([
            "kind": "roomplan", "schema": 1, "created_at": SafeJSON.isoString(date),
            "summary": [
                "walls": walls.count, "doors": doors.count, "windows": windows.count,
                "objects": objects.count, "floors": floors.count,
                "floor_area_m2": w * d, "ceiling_height_m": h,
            ],
            "files": ["mesh_usdz": "", "parametric_usdz": ""],
            "captured_room": [
                "identifier": id(0), "story": 0, "version": 2,
                "walls": walls, "doors": doors, "windows": windows, "openings": [Any](),
                "objects": objects, "floors": floors, "sections": [Any](),
            ],
        ], to: url)
    }

    // MARK: - Bundle 2: SC04-B T1 (WARN, Other camera, 4K 30 · Log, 1 exp shift + 1 room-tone spike)

    private static func buildSC04BT1(at dir: URL, project: Project) async {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let takeDir = dir.appending(path: "take")
        let audioDir = dir.appending(path: "audio")
        let slateDir = dir.appending(path: "slate")
        let metaDir = dir.appending(path: "metadata")
        for d in [takeDir, audioDir, slateDir, metaDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let journal = try? TakeJournal(bundleURL: dir, append: false)
        let bundleID = "11111111-0402-4001-8000-000000000002"
        let tTake = 8_400.0
        let fps = 30.0
        let frameCount = 60 // 2.0 s
        let w = 640, h = 360
        let date = SafeJSON.parseBundleDate(from: demo2Name) ?? .now
        journal?.record(.begin, tHost: tTake, fields: ["bundle_id": bundleID, "mode": "Other camera", "main": "other camera"])

        let (frontPCM, backPCM) = StudioSceneRenderer.makeDualMicAudio(sampleRate: 48_000, duration: 2.0, chirpAtS: 0.35, seed: 404)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "back.wav"), planar: [backPCM], sampleRate: 48_000, bitDepth: 24)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "front.wav"), planar: [frontPCM], sampleRate: 48_000, bitDepth: 24)

        // Room tone was written by earlier versions; kept so old recordings stay covered.
        var rng = StudioSceneRenderer.RNG(seed: 505)
        var lp: Float = 0
        var rtPCM = [Float](repeating: 0, count: 120_000)
        for i in rtPCM.indices {
            let t = Double(i) / 48_000
            let white = rng.nextSigned()
            lp = lp * 0.94 + white * 0.06
            rtPCM[i] = lp * 0.0045 + white * 0.00045 + Float(sin(2 * .pi * 60 * t)) * 0.0003
            if abs(t - 1.2) < 0.06 {
                rtPCM[i] += white * 0.035 * Float(exp(-pow((t - 1.2) / 0.02, 2)))
            }
        }
        let rtSnap = RoomToneSnapshot(
            phase: .done, elapsedSeconds: 2.5, noiseFloorDBFS: -64.1, currentRMSDBFS: -63.9, peakDBFS: -28.9,
            spikes: [RoomToneSpike(atSeconds: 1.2, peakDBFS: -28.9, deltaAboveFloorDB: 21.7)],
            historyDB: [
                -63.7, -64.1, -63.8, -63.6, -64.1, -63.9, -64, -64.4, -64.1, -63.5, -64, -42.5, -42.4,
                -63.6, -64.3, -64.1, -63.6, -63.5, -63.9, -64.5, -64, -64.1, -63.8, -63.5, -63.9
            ],
            savedPath: "audio/room_tone.wav"
        )
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "room_tone.wav"), planar: [rtPCM], sampleRate: 48_000, bitDepth: 24)
        try? SafeJSON.writeEncodable(rtSnap, to: audioDir.appending(path: "room_tone.json"))

        // Audio at 0:a:0 in take/room.mov for `other camera`!
        let roomPlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: false, includeProps: true, encodeSpace: .appleLog)
        let roomEnc = await encodeMovie(
            url: takeDir.appending(path: "room.mov"), plate: roomPlate, width: w, height: h,
            fps: fps, slotIndices: Array(0..<frameCount), tStart: tTake,
            colorSpace: .appleLog, rotationDeg: 0, audioTracks: [backPCM, frontPCM]
        )

        let tracker = DropTracker(csvURL: takeDir.appending(path: "drops.csv"))
        tracker.register(stream: "room", nominalFPS: fps)
        await writeFrameCSVs(
            takeDir: takeDir, tracker: tracker,
            streams: [
                ("room", fps, roomEnc.writtenSlots, [], .appleLog, 400, 1.0 / 240.0, 2.2, "top_to_bottom", 0.0093, w, h, [32]),
            ],
            tStart: tTake
        )
        await tracker.close()
        let stats = tracker.allStats()

        let shift = ExposureShiftEvent(tHost: tTake + 32.0 / fps, camera: "room", field: "iso", baseline: 400, observed: 485, detail: "ISO drifted 400 → 485 (+0.28 EV) while AE locked")
        let health = HealthEvaluator.evaluate(.init(
            streamStats: stats, mainStream: "room", audioExpected: true, audioPeakLinear: 0.52,
            audioDistinctness: .distinct, exposureShiftCount: 1, firstExposureShiftS: 32.0 / fps,
            roomToneSpikes: 1
        ))

        let slate = SlateMetadata(production: "WITNESS DEMO", roll: "A004", scene: "04", shot: "B", take: 1, cameraLabel: "A", notes: "iPhone mounted on top of the Sony a6700.")
        try? SafeJSON.writeEncodable(slate, to: slateDir.appending(path: "slate.json"))
        var acam = ACamMetadata(); acam.body = "Sony a6700"; acam.lensModel = "Sony 15mm f/1.4 G"; acam.focalLengthMM = 15
        try? SafeJSON.writeEncodable(acam, to: metaDir.appending(path: "acam.json"))
        writeClockSync(to: dir, tStart: tTake, duration: 2.0, date: date, tcStart: "13:50:41:00")
        SafeJSON.write(LensCalibrationEngine.simulatorLensesJSON(), to: dir.appending(path: "lenses.json"))
        await writeMotionCSVs(to: dir, tStart: tTake, duration: 2.0)

        if let ew = try? AsyncTableWriter(url: dir.appending(path: "events.csv"), header: WitnessCSV.events) {
            ew.appendRow([WitnessCSV.fmt(tTake + 32.0 / fps), "exposure_shift", "ISO 400 → 485", "0.28"])
            await ew.close()
        }

        let meter = AudioMeterEngine(sampleRate: 48_000)
        meter.configure(channels: [.init(id: "front", label: "F", role: "Talent (Front)"), .init(id: "back", label: "B", role: "Room (Back)")], sampleRate: 48_000, bitDepth: 24, strategy: "FOA → Front/Back")
        meter.process(planar: [frontPCM, backPCM], tHost: tTake)
        writeAudioInfo(to: audioDir.appending(path: "info.json"), strategy: "foa", snap: meter.snapshot(at: tTake + 2), summaries: meter.summaries(), startTHost: tTake, chirps: [tTake + 0.35])

        SafeJSON.write([
            "kind": "take", "main": "other camera", "seconds": 2.0, "fps": fps,
            "dropped": 0, "main_dropped": 0, "room_frames": roomEnc.writtenSlots.count, "face_frames": 0,
            "chirps": [tTake + 0.35], "camera_clock_shift": [0.0, 0.0], "raw_camera_clock_shift": [0.00008, 0.00009],
            "clock_domain": "host_mach_absolute", "rotation_from": "gravity", "exposure_follows": false,
            "microphones": "room, face", "microphones_from": "all sides", "sound_in": "take/room.mov", "sound_peak": 0.52, "sound_tracks": 2,
            "drops_by_stream": ["room": 0],
            "stream_stats": stats.compactMap(SafeJSON.dictionary(from:)),
            "exposure_shifts": [SafeJSON.dictionary(from: shift) ?? [:]],
            "cameras": [
                "room": camDict(type: "AVCaptureDeviceTypeBuiltInUltraWideCamera", w: w, h: h, fps: fps, codec: roomEnc.codec, space: .appleLog, iso: 400, exp: 1.0 / 240.0, fstop: 2.2, fl35: 13, rot: 0, frames: roomEnc.writtenSlots.count, dropped: 0, tStart: tTake, readoutS: 0.0093, axis: "top_to_bottom", source: "measured_profile"),
            ],
        ], to: takeDir.appending(path: "info.json"))

        SafeJSON.write([
            "format": "witness", "version": 2, "schema_minor": BundleLibrary.schemaMinor, "app_version": "2.0",
            "device_capabilities": Gear.simulatorProfile.deviceCapabilities(),
            "project_id": project.id, "project_name": project.name,
            "bundle_id": bundleID, "main": "other camera",
            "main_camera": "Sony a6700", "main_lens": "Sony 15mm f/1.4 G",
            "mode": "Other camera", "wanted": "take", "format_summary": "4K 30 · Log",
            "parts": ["take", "audio"], "scan": "none",
            "seconds": 2.0, "take_seconds": 2.0, "dropped": 0, "drops_by_stream": ["room": 0],
            "health": health.grade.rawValue, "health_summary": health.summary,
            "health_issues": health.issues.compactMap(SafeJSON.dictionary(from:)),
            "phone": "iPhone 18 Pro", "system": "27.2", "heat": 1,
            "date": SafeJSON.isoString(date), "clock_offset_to_unix": date.timeIntervalSince1970 - tTake,
            "storage_kind": "internal", "is_simulated": true, "recovered": false, "unfinished": false,
            "flagged": false, "notes": "A door closed during the room tone, and the picture got brighter partway through.",
            "has_hdri": false, "has_room_tone": true, "has_ir": false, "has_clean_plate": false,
            "has_survey": false, "has_object_scan": false, "has_room_plan": false, "has_face_scan": false,
            "slate": ["short_code": slate.shortCode, "scene": slate.scene, "shot": slate.shot, "take": slate.take, "roll": slate.roll],
        ], to: dir.appending(path: "info.json"))

        await journal?.commitAndClose(fields: ["health": "WARN"])
        _ = await ManifestEngine.generate(for: dir)
    }

    // MARK: - Bundle 3: SC03-C T4 (DROPS, Dual, 4K 60 · HLG, face=0, room=4, face_depth=1)

    private static func buildSC03CT4(at dir: URL) async {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        let takeDir = dir.appending(path: "take")
        let audioDir = dir.appending(path: "audio")
        let slateDir = dir.appending(path: "slate")
        for d in [takeDir, audioDir, slateDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        let journal = try? TakeJournal(bundleURL: dir, append: false)
        let bundleID = "11111111-0303-4004-8000-000000000003"
        let tTake = 5_100.0
        let fps = 60.0
        let totalSlots = 60 // 1.0 s @ 60 fps
        let roomDroppedSlots: Set<Int> = [14, 15, 37, 49] // exactly 4 drops!
        let roomSlots = (0..<totalSlots).filter { !roomDroppedSlots.contains($0) }
        let w = 640, h = 360
        let date = SafeJSON.parseBundleDate(from: demo3Name) ?? .now
        journal?.record(.begin, tHost: tTake, fields: ["bundle_id": bundleID, "mode": "Dual", "main": "phone front"])

        let (frontPCM, backPCM) = StudioSceneRenderer.makeDualMicAudio(sampleRate: 48_000, duration: 1.0, chirpAtS: nil, seed: 606)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "front.wav"), planar: [frontPCM], sampleRate: 48_000, bitDepth: 24)
        try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "back.wav"), planar: [backPCM], sampleRate: 48_000, bitDepth: 24)

        let facePlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: true, includeProps: true, encodeSpace: .hlgBT2020)
        let roomPlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: false, includeProps: true, encodeSpace: .hlgBT2020)
        let faceEnc = await encodeMovie(
            url: takeDir.appending(path: "face.mov"), plate: facePlate, width: w, height: h,
            fps: fps, slotIndices: Array(0..<totalSlots), tStart: tTake,
            colorSpace: .hlgBT2020, rotationDeg: 0, audioTracks: [frontPCM, backPCM]
        )
        let roomEnc = await encodeMovie(
            url: takeDir.appending(path: "room.mov"), plate: roomPlate, width: w, height: h,
            fps: fps, slotIndices: roomSlots, tStart: tTake,
            colorSpace: .hlgBT2020, rotationDeg: 0, audioTracks: []
        )

        let tracker = DropTracker(csvURL: takeDir.appending(path: "drops.csv"))
        tracker.register(stream: "face", nominalFPS: fps)
        tracker.register(stream: "room", nominalFPS: fps)
        tracker.register(stream: "face_depth", nominalFPS: 15, isCFR: false)
        await writeFrameCSVs(
            takeDir: takeDir, tracker: tracker,
            streams: [
                ("face", fps, faceEnc.writtenSlots, [], .hlgBT2020, 250, 1.0 / 120.0, 1.9, "left_to_right", nil, w, h, []),
                ("room", fps, roomEnc.writtenSlots, [14, 15, 37, 49], .hlgBT2020, 500, 1.0 / 240.0, 2.2, "top_to_bottom", 0.0059, w, h, []),
            ],
            tStart: tTake
        )
        let faceDepthCount = await writeSyntheticFaceDepth(dir: takeDir, frames: 8, tStart: tTake, tracker: tracker, dropIndex: 4)
        await tracker.close()
        let stats = tracker.allStats()
        let dropsBy = tracker.dropsByStream() // face: 0, room: 4, face_depth: 1

        let health = HealthEvaluator.evaluate(.init(
            streamStats: stats, mainStream: "face", audioExpected: true, audioPeakLinear: 0.18,
            audioDistinctness: .distinct
        ))
        let slate = SlateMetadata(production: "WITNESS DEMO", roll: "A003", scene: "03", shot: "C", take: 4, cameraLabel: "W", notes: "Front camera is the main picture.")
        try? SafeJSON.writeEncodable(slate, to: slateDir.appending(path: "slate.json"))
        writeClockSync(to: dir, tStart: tTake, duration: 1.0, date: date, tcStart: "11:14:19:00")
        SafeJSON.write(LensCalibrationEngine.simulatorLensesJSON(), to: dir.appending(path: "lenses.json"))
        await writeMotionCSVs(to: dir, tStart: tTake, duration: 1.0)

        let meter = AudioMeterEngine(sampleRate: 48_000)
        meter.configure(channels: [
            .init(id: "front", label: "F", role: "Talent (Front)"),
            .init(id: "back", label: "B", role: "Room (Back)"),
        ], sampleRate: 48_000, bitDepth: 24, strategy: "FOA → Front/Back")
        meter.process(planar: [frontPCM, backPCM], tHost: tTake)
        writeAudioInfo(to: audioDir.appending(path: "info.json"), strategy: "foa", snap: meter.snapshot(at: tTake + 1.0), summaries: meter.summaries(), startTHost: tTake, chirps: [])

        SafeJSON.write([
            "kind": "take", "main": "phone front", "seconds": 1.0, "fps": fps,
            "dropped": 5, "main_dropped": 0, "face_frames": faceEnc.writtenSlots.count, "room_frames": roomEnc.writtenSlots.count,
            "face_depth_frames": faceDepthCount, "room_depth_frames": 0,
            "chirps": [Double](), "camera_clock_shift": [0.0, 0.0], "raw_camera_clock_shift": [0.0, 0.0],
            "clock_domain": "host_mach_absolute", "rotation_from": "gravity", "exposure_follows": true,
            "microphones": "face, room", "microphones_from": "all sides", "sound_in": "take/face.mov", "sound_peak": 0.18, "sound_tracks": 2,
            "drops_by_stream": dropsBy,
            "stream_stats": stats.compactMap(SafeJSON.dictionary(from:)),
            "cameras": [
                "face": camDict(type: "AVCaptureDeviceTypeBuiltInTrueDepthCamera", w: w, h: h, fps: fps, codec: faceEnc.codec, space: .hlgBT2020, iso: 250, exp: 1.0 / 120.0, fstop: 1.9, fl35: 23, rot: 0, frames: faceEnc.writtenSlots.count, dropped: 0, tStart: tTake, readoutS: nil, axis: "left_to_right", source: "unmeasured"),
                "room": camDict(type: "AVCaptureDeviceTypeBuiltInUltraWideCamera", w: w, h: h, fps: fps, codec: roomEnc.codec, space: .hlgBT2020, iso: 500, exp: 1.0 / 240.0, fstop: 2.2, fl35: 13, rot: 0, frames: roomEnc.writtenSlots.count, dropped: 4, tStart: tTake, readoutS: 0.0059, axis: "top_to_bottom", source: "measured_profile"),
            ],
        ], to: takeDir.appending(path: "info.json"))

        SafeJSON.write([
            "format": "witness", "version": 2, "schema_minor": BundleLibrary.schemaMinor, "app_version": "2.0",
            "device_capabilities": Gear.simulatorProfile.deviceCapabilities(),
            "bundle_id": bundleID, "main": "phone front", "main_video": "take/face.mov",
            "main_camera": "iPhone 18 Pro front camera", "main_lens": "",
            "mode": "Dual", "wanted": "take", "format_summary": "4K 60 · HLG",
            "parts": ["take", "audio"], "scan": "none",
            "seconds": 1.0, "take_seconds": 1.0, "dropped": 5, "drops_by_stream": dropsBy,
            "health": health.grade.rawValue, "health_summary": health.summary,
            "health_issues": health.issues.compactMap(SafeJSON.dictionary(from:)),
            "phone": "iPhone 18 Pro", "system": "27.2", "heat": 2,
            "date": SafeJSON.isoString(date), "clock_offset_to_unix": date.timeIntervalSince1970 - tTake,
            "storage_kind": "internal", "is_simulated": true, "recovered": false, "unfinished": false,
            "flagged": false, "notes": "The front camera is complete. The room camera missed a few frames.",
            "has_hdri": false, "has_ir": false, "has_clean_plate": false,
            "has_survey": false, "has_object_scan": false, "has_room_plan": false, "has_face_scan": false,
            "slate": ["short_code": slate.shortCode, "scene": slate.scene, "shot": slate.shot, "take": slate.take, "roll": slate.roll],
        ], to: dir.appending(path: "info.json"))

        await journal?.commitAndClose(fields: ["health": "DROPS"])
        _ = await ManifestEngine.generate(for: dir)
    }

    // MARK: - Shared Helpers

    private static func encodeMovie(
        url: URL,
        plate: CGImage?,
        width: Int,
        height: Int,
        fps: Double,
        slotIndices: [Int],
        tStart: Double,
        colorSpace: ColorDescriptor.Space,
        rotationDeg: Int,
        audioTracks: [[Float]]
    ) async -> (codec: String, writtenSlots: [Int]) {
        guard let plate else { return ("H.264", []) }
        #if targetEnvironment(simulator)
        let writerColorSpace = colorSpace
        #else
        // Avoid passing HDR / Log output color properties with untagged 8-bit 32BGRA
        // on hardware encoders; `take/info.json` still records the color space hint for `VideoDeveloper`.
        let writerColorSpace: ColorDescriptor.Space
        switch colorSpace {
        case .appleLog, .appleLog2, .hlgBT2020, .pqBT2020:
            writerColorSpace = .rec709
        case .p3D65, .rec709, .linear:
            writerColorSpace = colorSpace
        }
        #endif
        let cfg = MovieWriterConfig(
            url: url, width: width, height: height, fps: fps,
            codec: .hevc, megabits: 6, colorSpace: writerColorSpace,
            bitDepth: 8, chromaSubsampling: "4:2:0", rotationDeg: rotationDeg,
            audioTrackChannels: audioTracks.map { _ in 1 }, audioSampleRate: 48_000,
            fragmentSeconds: 2.0, isInternalStorage: true,
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA,
            metadata: []
        )
        guard let writer = MovieWriter.make(config: cfg) else { return ("H.264", []) }

        var pool: CVPixelBufferPool?
        let pbAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        CVPixelBufferPoolCreate(nil, nil, pbAttrs as CFDictionary, &pool)

        // Pre-render 12 subtle-motion keyframes and cycle/index smoothly for < 0.2 s encoding!
        let ringCount = 12
        var cached: [CVPixelBuffer] = []
        for k in 0..<ringCount {
            if let pb = StudioSceneRenderer.renderFrame(plate: plate, width: width, height: height, phase: Double(k) * 0.52, into: pool) {
                cached.append(pb)
            }
        }
        guard !cached.isEmpty else { _ = await writer.finish(); return (writer.actualCodecName, []) }

        let audioChunk = 1600
        let firstSlot = slotIndices.first ?? 0
        let initialAudioSample = max(0, Int(((Double(firstSlot) / fps) * 48_000.0).rounded(.up)))
        var audioPos = [Int](repeating: initialAudioSample, count: audioTracks.count)
        var audioFailed = [Bool](repeating: false, count: audioTracks.count)
        var wroteAnyVideo = false
        var videoFailed = false

        func pumpAudio(upToSample limit: Int?, maxSpins: Int, failOnTimeout: Bool) async {
            guard wroteAnyVideo, !audioTracks.isEmpty, writer.activeAudioTrackCount > 0 else { return }
            for (ti, samples) in audioTracks.enumerated() where !audioFailed[ti] && ti < writer.activeAudioTrackCount {
                let target = min(samples.count, limit ?? samples.count)
                while audioPos[ti] < target {
                    let pos = audioPos[ti]
                    let end = min(target, pos + audioChunk)
                    let slice = Array(samples[pos..<end])
                    let aPTS = CMTime(seconds: tStart + Double(pos) / 48_000.0, preferredTimescale: 1_000_000)
                    guard let sb = PCMConverter.makeMonoSampleBuffer(slice, sampleRate: 48_000, pts: aPTS) else {
                        audioFailed[ti] = true
                        break
                    }
                    var appended = false
                    var spins = 0
                    while spins < maxSpins {
                        if writer.appendAudio(sb, trackIndex: ti) {
                            appended = true
                            break
                        }
                        if writer.lastError != nil {
                            audioFailed[ti] = true
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(2))
                        spins += 1
                    }
                    if appended {
                        audioPos[ti] = end
                    } else {
                        if failOnTimeout || audioFailed[ti] {
                            audioFailed[ti] = true
                            AppLogger.warn("demo", "appendAudio failed on track \(ti) at sample \(pos) for \(url.lastPathComponent)")
                        }
                        break
                    }
                }
            }
        }

        var writtenSlots: [Int] = []
        writtenSlots.reserveCapacity(slotIndices.count)
        for slot in slotIndices {
            let t = tStart + Double(slot) / fps
            let pts = CMTime(seconds: t, preferredTimescale: 1_000_000)
            let pb = cached[slot % cached.count]
            let targetSample = Int(((Double(slot + 1) / fps) * 48_000.0).rounded(.up))
            var spins = 0
            var appended = false
            while spins < 500 {
                if writer.isReadyForVideo {
                    switch writer.appendPixelBuffer(pb, pts: pts) {
                    case .appended:
                        appended = true
                        wroteAnyVideo = true
                        writtenSlots.append(slot)
                    case .notReady:
                        break
                    case .failed(let msg):
                        AppLogger.warn("demo", "appendPixelBuffer failed for \(url.lastPathComponent): \(msg)")
                        videoFailed = true
                    }
                    if appended || videoFailed { break }
                } else if writer.lastError != nil {
                    videoFailed = true
                    break
                } else {
                    await pumpAudio(upToSample: targetSample, maxSpins: 5, failOnTimeout: false)
                }
                try? await Task.sleep(for: .milliseconds(2))
                spins += 1
            }
            if videoFailed || !appended {
                if !videoFailed {
                    AppLogger.warn("demo", "appendPixelBuffer timed out at slot \(slot) for \(url.lastPathComponent)")
                }
                break
            }

            // Pace audio alongside video frames so AVAssetWriter interleaving never drops chunks.
            await pumpAudio(upToSample: targetSample, maxSpins: 50, failOnTimeout: false)
        }
        if wroteAnyVideo && !videoFailed {
            await pumpAudio(upToSample: nil, maxSpins: 250, failOnTimeout: true)
        }
        _ = await writer.finish()
        return (writer.actualCodecName, writtenSlots)
    }

    private typealias StreamSpec = (
        role: String, fps: Double, writtenSlots: [Int], droppedSlots: [Int],
        space: ColorDescriptor.Space, iso: Double, exp: Double, aperture: Double,
        axis: String, readoutS: Double?, w: Int, h: Int, shiftedSlots: Set<Int>
    )

    private static func writeFrameCSVs(takeDir: URL, tracker: DropTracker, streams: [StreamSpec], tStart: Double) async {
        guard let f1 = try? AsyncTableWriter(url: takeDir.appending(path: "frames.csv"), header: WitnessCSV.frames),
              let f2 = try? AsyncTableWriter(url: takeDir.appending(path: "frames_v2.csv"), header: WitnessCSV.framesV2) else { return }
        for s in streams {
            let fx = Double(s.w) * (s.role == "room" ? 0.52 : 0.78)
            let fy = fx
            let cx = Double(s.w) * 0.5, cy = Double(s.h) * 0.5
            let droppedSet = Set(s.droppedSlots)
            let maxSlot = max(s.writtenSlots.last ?? 0, s.droppedSlots.last ?? 0)
            let writtenSet = Set(s.writtenSlots)
            for slot in 0...maxSlot {
                let t = tStart + Double(slot) / s.fps
                if droppedSet.contains(slot) {
                    let kind: DropEvent.Kind = slot == 37 ? .writerNotReady : .captureDrop
                    let reason = slot == 37 ? "writer_not_ready" : "FrameWasLate"
                    tracker.recordDrop(stream: s.role, kind: kind, tHost: t, tRawPTS: t, reason: reason)
                    continue
                }
                guard writtenSet.contains(slot) else { continue }
                let (wIdx, seq) = tracker.recordWritten(stream: s.role, tHost: t, tRawPTS: t, nominalFPS: s.fps)
                let shifted = s.shiftedSlots.contains(slot)
                let iso = shifted ? s.iso * 1.2125 : s.iso
                let ptsVal = Int64((t * 1_000_000).rounded())
                let tc = ClockSync.formatSeconds(Double(slot) / s.fps, fps: Int(s.fps.rounded()))
                f1.appendRow([
                    s.role, "\(wIdx)", WitnessCSV.fmt(t), WitnessCSV.fmt(s.exp),
                    "\(Int(iso.rounded()))", "0.620000",
                    WitnessCSV.fmt(fx, decimals: 2), WitnessCSV.fmt(fy, decimals: 2),
                    WitnessCSV.fmt(cx, decimals: 2), WitnessCSV.fmt(cy, decimals: 2),
                    WitnessCSV.fmt(iso, decimals: 2), "1.9200", "1.0000", "1.6100",
                ])
                f2.appendRow([
                    s.role, "\(wIdx)", "\(seq)", WitnessCSV.fmt(t), WitnessCSV.fmt(t),
                    "\(ptsVal)", "1000000", WitnessCSV.fmt(1.0 / s.fps), WitnessCSV.fmt(t + 0.004),
                    WitnessCSV.fmt(s.exp), WitnessCSV.fmt(iso, decimals: 2), WitnessCSV.fmt(s.aperture, decimals: 2),
                    "0.6200", "1.850", "depth",
                    "1.9200", "1.0000", "1.6100", "5200", "2", "0.00",
                    WitnessCSV.fmt(fx, decimals: 2), WitnessCSV.fmt(fy, decimals: 2),
                    WitnessCSV.fmt(cx, decimals: 2), WitnessCSV.fmt(cy, decimals: 2),
                    "0", "1", "1", "1", shifted ? "1" : "0",
                    WitnessCSV.fmtOpt(s.readoutS, decimals: 6), s.axis, "1",
                    s.space.rawValue, "tv", tc,
                ])
            }
        }
        await f1.close()
        await f2.close()
    }

    private static func writeSyntheticFaceDepth(dir: URL, frames: Int, tStart: Double, tracker: DropTracker, dropIndex: Int?) async -> Int {
        guard let df = try? DepthBufferFile(directory: dir, name: "face_depth", forceF16Metres: true) else { return 0 }
        let w = 320, h = 180
        var buf = [UInt16](repeating: 0, count: w * h)
        for f in 0..<frames {
            let t = tStart + Double(f) / 15.0
            if f == dropIndex {
                tracker.recordDrop(stream: "face_depth", kind: .captureDrop, tHost: t, reason: "LateData")
                continue
            }
            let cx = Float(w) * 0.5 + sinf(Float(f) * 0.3) * 6.0
            let cy = Float(h) * 0.52
            for y in 0..<h {
                let dy = (Float(y) - cy) / 48.0
                for x in 0..<w {
                    let dx = (Float(x) - cx) / 36.0
                    let r2 = dx * dx + dy * dy
                    let z: Float = r2 < 1.0 ? (0.68 - 0.14 * sqrtf(1.0 - r2)) : (2.65 + 0.15 * Float(x) / Float(w))
                    buf[y * w + x] = Float16(z).bitPattern
                }
            }
            let data = buf.withUnsafeBytes { Data($0) }
            if df.appendRaw(data, width: w, height: h, type: .f16, tHost: t) {
                tracker.recordWritten(stream: "face_depth", tHost: t)
            }
        }
        let n = df.count
        await df.close()
        return n
    }

    private static func writeSyntheticRoomDepth(dir: URL, frames: Int, tStart: Double) async -> Int {
        guard let df = try? DepthBufferFile(directory: dir, name: "room_depth", forceF16Metres: false),
              let cf = try? DepthBufferFile(directory: dir, name: "room_depth_confidence", forceF16Metres: false) else { return 0 }
        let w = 256, h = 192
        var zBuf = [Float](repeating: 0, count: w * h)
        var cBuf = [UInt8](repeating: 2, count: w * h)
        for f in 0..<frames {
            let t = tStart + Double(f) * 0.3
            let shift = sinf(Float(f) * 0.4) * 0.25
            for y in 0..<h {
                let vf = Float(y) / Float(h)
                for x in 0..<w {
                    let uf = Float(x) / Float(w)
                    let wall: Float = 3.2 + 0.6 * abs(uf - 0.5) + shift
                    let floor: Float = vf > 0.62 ? max(1.1, 3.2 - (vf - 0.62) * 5.0) : wall
                    let onTable = uf > 0.32 && uf < 0.68 && vf > 0.52 && vf < 0.72
                    let z: Float = onTable ? 1.85 + shift * 0.4 : floor
                    zBuf[y * w + x] = z
                    cBuf[y * w + x] = (uf < 0.22 && vf < 0.45) ? 1 : 2
                }
            }
            df.appendRaw(zBuf.withUnsafeBytes { Data($0) }, width: w, height: h, type: .f32, tHost: t)
            cf.appendRaw(Data(cBuf), width: w, height: h, type: .u8, tHost: t)
        }
        let n = df.count
        await df.close()
        await cf.close()
        return n
    }

    static func writePathCSV(to url: URL, poses: [CameraPoseSample]) async {
        guard let pw = try? AsyncTableWriter(url: url, header: WitnessCSV.path) else { return }
        for p in poses {
            let m = p.transform
            let cols = [m.columns.0, m.columns.1, m.columns.2, m.columns.3]
                .flatMap { [WitnessCSV.fmt($0.x), WitnessCSV.fmt($0.y), WitnessCSV.fmt($0.z), WitnessCSV.fmt($0.w)] }
            let row = ["\(p.frame)", WitnessCSV.fmt(p.tHost)] + cols + [
                WitnessCSV.fmt(p.fx, decimals: 2), WitnessCSV.fmt(p.fy, decimals: 2),
                WitnessCSV.fmt(p.cx, decimals: 2), WitnessCSV.fmt(p.cy, decimals: 2),
                "0.008333", "0.0", "\(p.tracking)", "1080.0", "5150.0", "200",
            ]
            pw.appendRow(row)
        }
        await pw.close()
    }

    private static func writeMotionCSVs(to dir: URL, tStart: Double, duration: Double) async {
        guard let att = try? AsyncTableWriter(url: dir.appending(path: "attitude.csv"), header: WitnessCSV.attitude),
              let imu = try? AsyncTableWriter(url: dir.appending(path: "imu.csv"), header: WitnessCSV.imu),
              let hgt = try? AsyncTableWriter(url: dir.appending(path: "height.csv"), header: WitnessCSV.height) else { return }
        let n = Int(duration * 100)
        for i in 0..<n {
            let dt = Double(i) * 0.01
            let t = tStart + dt
            let rx = 0.015 * sin(dt * 2.1), ry = 0.02 * cos(dt * 1.4), rz = 0.008 * sin(dt * 0.9)
            att.appendRawRow("\(WitnessCSV.fmt(t)),1.0,0.0,0.0,0.0,-0.998,0.012,-0.060,0.001,-0.002,0.001,\(WitnessCSV.fmt(rx)),\(WitnessCSV.fmt(ry)),\(WitnessCSV.fmt(rz))")
            imu.appendRawRow("\(WitnessCSV.fmt(t)),g,\(WitnessCSV.fmt(rx)),\(WitnessCSV.fmt(ry)),\(WitnessCSV.fmt(rz))")
            imu.appendRawRow("\(WitnessCSV.fmt(t)),a,-0.998,0.012,-0.060")
        }
        let hn = max(1, Int(duration))
        for i in 0...hn {
            hgt.appendRawRow("\(WitnessCSV.fmt(tStart + Double(i))),0.000,101.325")
        }
        await att.close(); await imu.close(); await hgt.close()
    }

    private static func writeClockSync(to dir: URL, tStart: Double, duration: Double, date: Date, tcStart: String) {
        var anchors: [ClockSyncReport.Anchor] = []
        let steps = max(2, Int(duration.rounded(.up)) + 1)
        for i in 0..<steps {
            let th = tStart + Double(i)
            let off = 0.00012 + Double(i) * 0.0000015
            anchors.append(.init(tHost: th, tSync: th - off, offsetS: off, relativeRate: 1.0000015))
        }
        let r = ClockSyncReport(
            canonicalClock: "mach_absolute_time_cmclock_host",
            machContinuousMinusAbsoluteS: 142.381,
            wallClockUnixStartS: date.timeIntervalSince1970,
            wallClockHostStartS: tStart,
            wallClockBracketS: 0.000018,
            arMinusHostS: -0.018,
            ntp: .init(server: "time.apple.com", offsetS: -0.0024, rttS: 0.019, stratum: 1, queriedAtUnixS: date.timeIntervalSince1970),
            timecodeStart: tcStart,
            timecodeSource: "RTC",
            anchors: anchors
        )
        ClockSync.writeReport(r, to: dir.appending(path: "clock_sync.json"))
    }

    private static func writeAudioInfo(to url: URL, strategy: String, snap: AudioMeterSnapshot, summaries: [AudioMeterEngine.ChannelSummary], startTHost: Double, chirps: [Double]) {
        let chs: [[String: Any]] = summaries.map { s in
            [
                "role": s.id, "file": "\(s.id).wav",
                "peak_dbfs": s.peakDBFS, "rms_dbfs": s.rmsDBFS,
                "lufs_i": s.lufsI, "lufs_m_max": s.lufsMMax,
                "clipped_samples": s.clippedSamples,
                "start_t_host": startTHost, "frames": s.frames,
            ]
        }
        SafeJSON.write([
            "strategy": strategy,
            "hardware_route": "iPhone Microphone (BuiltInMic)",
            "sample_rate": 48_000, "bit_depth": 24,
            "active_mic_mode": "standard",
            "distinctness": AudioDistinctness.distinct.rawValue,
            "correlation": snap.correlation,
            "front_back_diff_db": snap.frontBackDiffDB,
            "foa_axis_note": "ACN/SN3D [W,Y,Z,X]; back=(W+X)/2, front=(W-X)/2 (simulated).",
            "foa_flip_x": false,
            "input_gain": 0.5, "input_gain_settable": false,
            "input_latency_s": 0.008, "output_latency_s": 0.012,
            "channels": chs,
            "sync_events": chirps.map { ["t_host": $0, "kind": "chirp_1_6khz"] },
        ], to: url)
    }

    private static func camDict(
        type: String, w: Int, h: Int, fps: Double, codec: String,
        space: ColorDescriptor.Space, iso: Double, exp: Double, fstop: Double,
        fl35: Double, rot: Int, frames: Int, dropped: Int, tStart: Double,
        readoutS: Double?, axis: String, source: String
    ) -> [String: Any] {
        var d: [String: Any] = [
            "type": type, "width": w, "height": h, "fps": fps, "codec": codec,
            "fstop": fstop, "exposure": exp, "iso": iso, "lens_position": 0.62,
            "kelvin": 5200, "tint": 2, "wb_gains": [1.92, 1.0, 1.61],
            "log": space == .appleLog || space == .appleLog2,
            "color": space == .appleLog2 ? "Apple Log 2" : space == .appleLog ? "Apple Log" : space == .hlgBT2020 ? "ITU_R_2100_HLG" : "ITU_R_709_2",
            "color_space": space.rawValue,
            "range": "tv", "pixel_format": "BGRA", "chroma_subsampling": "4:2:0",
            "bit_depth": space == .rec709 ? 8 : 10,
            "distortion_corrected": false, "active_stabilization": 0,
            "ois_note": "Hardware OIS cannot be disabled via public iOS API.",
            "focal_length_35mm": fl35, "min_focus_distance_m": fl35 < 20 ? 0.02 : 0.15,
            "readout_axis": axis, "readout_sign": 1, "readout_source": source,
            "low_light_nr": false, "aperture_locked": true,
            "ae_locked": true, "awb_locked": true, "af_locked": true,
            "rotation": rot, "rotation_in_file": rot,
            "first_pts_host": tStart, "last_pts_host": tStart + Double(max(0, frames + dropped - 1)) / fps,
            "written_frames": frames, "expected_slots": frames + dropped, "dropped_frames": dropped,
        ]
        if let readoutS { d["readout_s"] = readoutS }
        return d
    }
}
#endif
