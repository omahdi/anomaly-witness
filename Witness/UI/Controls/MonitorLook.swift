import SwiftUI
import simd

/// One look the picker offers. All of them change the monitor only.
enum MonitorLook: Equatable, Identifiable, Sendable {
    /// Drawn from maths. Neutral is the app's own Rec.709 look.
    case builtIn(BuiltInLook)
    /// Drawn by the viewfinder's shader.
    case shader(Setup.Screen.PreviewLook)
    case imported(LUTItem)

    static let standard: [MonitorLook] = BuiltInLook.allCases.map(MonitorLook.builtIn) + [.shader(.agx), .shader(.agxPunchy), .shader(.raw)]

    var id: String {
        switch self {
        case .builtIn(let look): look.filename
        case .shader(let look): "shader:\(look.rawValue)"
        case .imported(let item): item.filename
        }
    }

    var name: String {
        switch self {
        case .builtIn(let look): look.name
        case .shader(.raw): "Raw"
        case .shader(let look): look.label
        case .imported(let item): item.title
        }
    }

    var summary: String {
        switch self {
        case .builtIn(let look): look.summary
        case .shader(.agx): "Bright colors fade gently to white"
        case .shader(.agxPunchy): "AgX with more contrast and color"
        case .shader: "Exactly what the camera records"
        case .imported(let item): item.kind == .threeD ? "3D, \(item.size) points" : "1D, \(item.size) points"
        }
    }

    func isShown(by screen: Setup.Screen) -> Bool {
        switch self {
        case .builtIn(.neutral): screen.look == .rec709 || (screen.look == .customLUT && screen.customLUT == id)
        case .builtIn, .imported: screen.look == .customLUT && screen.customLUT == id
        case .shader(let look): screen.look == look
        }
    }
}

@MainActor
extension WitnessStore {
    /// nil until imported looks have been read, or when one was deleted outside the app.
    var monitorLook: MonitorLook? {
        (MonitorLook.standard + luts.map(MonitorLook.imported)).first { $0.isShown(by: setup.screen) }
    }

    func select(_ look: MonitorLook) {
        switch look {
        case .builtIn(.neutral): updateSetup { $0.screen.look = .rec709 }
        case .builtIn(let builtIn): backend?.selectLUT(filename: builtIn.filename)
        case .shader(let shader): updateSetup { $0.screen.look = shader }
        case .imported(let item): backend?.selectLUT(filename: item.filename)
        }
    }
}

// MARK: - Swatches

/// A grey ramp over six everyday colors, run through the look itself.
struct LookSwatch: View {
    let look: MonitorLook
    let space: ColorDescriptor.Space

    @State private var image: CGImage?

    private var key: String { LookSwatches.key(look, space) }

    var body: some View {
        ZStack {
            Color.white.opacity(0.08)
            if let image = image ?? LookSwatches.cached(key) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.none)
                    .transition(.opacity.animation(WT.reducedFade))
            }
        }
        .clipShape(.rect(cornerRadius: WT.radiusXS))
        .overlay { RoundedRectangle(cornerRadius: WT.radiusXS).strokeBorder(.white.opacity(0.12), lineWidth: WT.hairlineWidth) }
        .task(id: key) { image = await LookSwatches.shared.image(look, space) }
        .accessibilityHidden(true)
    }
}

/// Draws one swatch at a time, off the main thread, and keeps every one it has drawn.
actor LookSwatches {
    static let shared = LookSwatches()

    static let width = 66
    static let height = 44
    private static let cache = NSCache<NSString, CGImage>()

    static func key(_ look: MonitorLook, _ space: ColorDescriptor.Space) -> String {
        switch look {
        // These always show their standard-color version, so they compare like for like.
        case .builtIn, .shader(.agx), .shader(.agxPunchy): look.id
        case .shader, .imported: "\(look.id)|\(space.rawValue)"
        }
    }

    static func cached(_ key: String) -> CGImage? { cache.object(forKey: key as NSString) }

    static func forget(_ item: LUTItem) {
        for space in [ColorDescriptor.Space.appleLog, .appleLog2, .hlgBT2020, .pqBT2020, .p3D65, .rec709, .linear] {
            cache.removeObject(forKey: key(.imported(item), space) as NSString)
        }
    }

    func image(_ look: MonitorLook, _ space: ColorDescriptor.Space) -> CGImage? {
        let key = Self.key(look, space)
        if let done = Self.cached(key) { return done }
        guard !Task.isCancelled, let image = Self.draw(look, space) else { return nil }
        Self.cache.setObject(image, forKey: key as NSString)
        return image
    }

    // MARK: Drawing

    /// Skin, deep skin, leaves, sky, red and yellow in linear Rec.709 light.
    private static let patches: [SIMD3<Float>] = [
        [0.54, 0.31, 0.22], [0.17, 0.085, 0.058], [0.095, 0.15, 0.056],
        [0.12, 0.20, 0.34], [0.43, 0.037, 0.045], [0.80, 0.57, 0.014],
    ]

    private static func draw(_ look: MonitorLook, _ space: ColorDescriptor.Space) -> CGImage? {
        let show: (SIMD3<Float>) -> SIMD3<Float>
        // Log and HDR hold light far above white, so their ramp runs further.
        var isWide = false
        switch look {
        case .builtIn(let builtIn):
            let cube = builtIn.cube(for: .rec709)
            show = { cube.sample(encode($0, .rec709)) }
        case .shader(.raw):
            isWide = space != .rec709 && space != .p3D65
            show = { encode($0, space) }
        case .shader(let shader):
            show = { encode(ColorScience.applyAgX($0, punchy: shader == .agxPunchy), .rec709) }
        case .imported(let item):
            guard let data = try? Data(contentsOf: item.url), let cube = try? CubeLUT.parse(data: data) else { return nil }
            isWide = space != .rec709 && space != .p3D65
            show = { cube.sample(encode($0, space)) }
        }

        let ramp = (0..<width).map { x -> SIMD3<Float> in
            let t = Float(x) / Float(width - 1)
            return show(SIMD3(repeating: isWide ? 0.18 * exp2(-7 + 12 * t) : pow(t, 1 / 0.45)))
        }
        let colors = patches.map(show)

        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let color = y < height / 2 ? ramp[x] : colors[x * colors.count / width]
                let bytes = simd_clamp(color, .zero, .one) * 255
                let at = (y * width + x) * 4
                pixels[at] = UInt8(bytes.x.rounded())
                pixels[at + 1] = UInt8(bytes.y.rounded())
                pixels[at + 2] = UInt8(bytes.z.rounded())
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData), let rec709 = CGColorSpace(name: CGColorSpace.itur_709) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: rec709, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    /// Linear Rec.709 light as the camera would store it.
    private static func encode(_ light: SIMD3<Float>, _ space: ColorDescriptor.Space) -> SIMD3<Float> {
        func each(_ color: SIMD3<Float>, _ curve: (Float) -> Float) -> SIMD3<Float> {
            SIMD3(curve(color.x), curve(color.y), curve(color.z))
        }
        switch space {
        case .appleLog:
            return each(ColorScience.bt2020ToBT709.inverse * light, ColorScience.linearToAppleLog)
        case .appleLog2:
            return each(ColorScience.appleWideGamutToBT709.inverse * light, ColorScience.linearToAppleLog)
        case .hlgBT2020, .pqBT2020:
            let wide = ColorScience.bt2020ToBT709.inverse * light
            // Undoes the viewfinder's HLG system gamma of 1.2.
            let luma = max(simd_dot(wide, SIMD3(0.2627, 0.6780, 0.0593)), 1e-4)
            return each(wide * pow(luma, 0.2)) { value in
                let light = min(max(value, 0), 1)
                return light <= 1 / 12 ? sqrt(3 * light) : ColorScience.hlgA * log(12 * light - ColorScience.hlgB) + ColorScience.hlgC
            }
        case .p3D65:
            return each(ColorScience.p3ToBT709.inverse * light, ColorScience.linearToRec709)
        case .rec709:
            return each(light, ColorScience.linearToRec709)
        case .linear:
            return light
        }
    }
}