import SwiftUI
import UIKit
import Metal
import QuartzCore
import CoreVideo
import CoreGraphics
import simd
import os

private let vfLog = Logger(subsystem: "anomaly.witness", category: "MetalViewfinder")

// After startup the main picture was dark for 33–100 ms and the secondary picture for 100–300 ms.
private let primaryFrameHold: TimeInterval = 0.10
private let secondaryFrameHold: TimeInterval = 0.25

// MARK: - Public SwiftUI View

struct MetalViewfinderView: UIViewRepresentable {
    let frameHub: LiveFrameHub
    let config: ViewfinderRenderConfig
    var scopeBox: ScopeDataBox? = nil
    var onFittedAspectChange: ((CGFloat) -> Void)? = nil
    var onLiveFramePresenceChange: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> UIView {
        ViewfinderMetalHostView(
            frameHub: frameHub,
            config: config,
            scopeBox: scopeBox,
            onFittedAspectChange: onFittedAspectChange,
            onLiveFramePresenceChange: onLiveFramePresenceChange
        )
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        guard let host = uiView as? ViewfinderMetalHostView else { return }
        host.apply(
            frameHub: frameHub,
            config: config,
            scopeBox: scopeBox,
            onFittedAspectChange: onFittedAspectChange,
            onLiveFramePresenceChange: onLiveFramePresenceChange
        )
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: ()) {
        (uiView as? ViewfinderMetalHostView)?.teardown()
    }
}

// MARK: - GPU Uniform Layouts (byte-for-byte match with Viewfinder.metal & Scopes.metal)

/// Matches `vf_Uniforms` in `Viewfinder.metal` (12 * 16 = 192 bytes, alignment 16).
private struct VFUniforms {
    var quadScale: SIMD4<Float>         // Offset 0:   scaleX, scaleY, offsetX, offsetY
    var formatFlags: SIMD4<UInt32>      // Offset 16:  inputKind, space, look, lutKind
    var transformFlags: SIMD4<UInt32>   // Offset 32:  sensorRotationDeg, isMirrored, cleanOnly, reduceMotion
    var overlayFlags: SIMD4<UInt32>     // Offset 48:  falseColor, zebras, zebraRGB, peaking
    var depthFlags: SIMD4<UInt32>       // Offset 64:  showConfidence, hasDepth, hasConf, hasSimDepth
    var miscFlags: SIMD4<UInt32>        // Offset 80:  peakingColor, lutSize, depthIsUpright, isSRGBTransfer
    var ycbcrScaleOffset: SIMD4<Float>  // Offset 96:  codeScale, yOffset, yRange, cOffset
    var ycbcrChroma: SIMD4<Float>       // Offset 112: cRange, Kr, Kb, reserved
    var chromaOffset: SIMD4<Float>      // Offset 128: offsetU, offsetV, reserved, reserved
    var overlayParams: SIMD4<Float>     // Offset 144: zebraThreshold, peakingSensitivity, time, depthMaxMeters
    var lutDomainMin: SIMD4<Float>      // Offset 160: domainMin.xyz, reserved
    var lutDomainMax: SIMD4<Float>      // Offset 176: domainMax.xyz, reserved
}

/// Matches `vf_SimUniforms` in `Viewfinder.metal` (9 * 16 = 144 bytes, alignment 16).
private struct VFSimUniforms {
    var viewport: SIMD4<Float>          // Offset 0:   width, height, aspect, fovYRad
    var timing: SIMD4<Float>            // Offset 16:  time, exposureGain, scanWire, reserved
    var wbScale: SIMD4<Float>           // Offset 32:  wbScale.xyz, reserved
    var probeAngles: SIMD4<Float>       // Offset 48:  azimuthDeg, elevationDeg, reserved, reserved
    var modeFlags: SIMD4<UInt32>        // Offset 64:  colorSpace, sceneMode, isFront, isSecondary
    var extraFlags: SIMD4<UInt32>       // Offset 80:  reduceMotion, isScanning, frameIndex, reserved
    var bt709ToTargetRow0: SIMD4<Float> // Offset 96:  row 0 of linear BT.709 -> target gamut
    var bt709ToTargetRow1: SIMD4<Float> // Offset 112: row 1 of linear BT.709 -> target gamut
    var bt709ToTargetRow2: SIMD4<Float> // Offset 128: row 2 of linear BT.709 -> target gamut
}

/// Matches `scope_Params` in `Scopes.metal` (16 bytes, alignment 16).
private struct ScopeParams {
    var dimsAndMode: SIMD4<UInt32>      // Offset 0:   texWidth, texHeight, mode, reserved
}

// MARK: - Pre-Resolved Config (computed only when `ViewfinderRenderConfig` changes)

private struct ResolvedConfig: Sendable {
    var simSpace: ColorDescriptor.Space
    var look: UInt32
    var peakingColor: UInt32
    var scopeMode: UInt32
    var sceneMode: UInt32
    var focalLengthMm: Float
    var exposureGain: Float
    var wbScale: SIMD4<Float>
    var scanWire: Float
    var isScanning: Bool

    static func resolve(_ config: ViewfinderRenderConfig) -> ResolvedConfig {
        let simSpace = resolveColorSpace(config.colour)
        let look = resolveLook(config.look)
        let peakingColor = resolvePeakingColor(config.peakingColor)
        let scopeMode = resolveScopeMode(config.scope)
        let sceneMode = resolveSceneMode(config)
        let focal = resolveFocalLengthMm(
            lensName: config.lensName,
            isFront: config.isFront,
            isSecondary: config.isSecondary
        )
        let exposure = resolveExposureGain(config)
        let wb = resolveWBScale(config)

        let scanWire: Float
        let isScanning: Bool
        if config.isSecondary {
            scanWire = 0.0
            isScanning = false
        } else if sceneMode == 1 {
            scanWire = config.showConfidence ? 0.92 : 0.65
            isScanning = config.showConfidence
        } else if (sceneMode == 2 || sceneMode == 3) && config.showConfidence {
            scanWire = 0.78
            isScanning = true
        } else {
            scanWire = 0.0
            isScanning = false
        }

        return ResolvedConfig(
            simSpace: simSpace,
            look: look,
            peakingColor: peakingColor,
            scopeMode: scopeMode,
            sceneMode: sceneMode,
            focalLengthMm: focal,
            exposureGain: exposure,
            wbScale: wb,
            scanWire: scanWire,
            isScanning: isScanning
        )
    }

    private static func resolveColorSpace(_ colour: Setup.Colour) -> ColorDescriptor.Space {
        switch colour {
        case .log: return .appleLog
        case .log2: return .appleLog2
        case .hlg: return .hlgBT2020
        case .normal: return .rec709
        }
    }

    private static func resolveLook(_ look: Setup.Screen.PreviewLook) -> UInt32 {
        switch look {
        case .rec709: return 0
        case .agx: return 1
        case .agxPunchy: return 2
        case .raw: return 3
        case .customLUT: return 4
        }
    }

    private static func resolvePeakingColor(_ color: Setup.Screen.PeakingColor) -> UInt32 {
        switch color {
        case .green: return 0
        case .red: return 1
        case .cyan: return 2
        case .white: return 3
        }
    }

    private static func resolveScopeMode(_ scope: Setup.Screen.Scope) -> UInt32 {
        switch scope {
        case .off: return 0
        case .histogram: return 1
        case .waveform: return 2
        case .parade: return 3
        }
    }

    private static func resolveSceneMode(_ config: ViewfinderRenderConfig) -> UInt32 {
        switch config.mode {
        case .take, .dual, .audio:
            return 0
        case .scan:
            switch config.scanSubmode {
            case .lidar: return 1
            case .object: return 2
            case .room: return 3
            case .face: return 0
            }
        case .doItAll:
            if config.showConfidence { return 1 }
            let hasAz = config.hdriAzimuthDeg.isFinite && abs(config.hdriAzimuthDeg) > 0.05
            let hasEl = config.hdriElevationDeg.isFinite && abs(config.hdriElevationDeg) > 0.05
            return (hasAz || hasEl) ? 4 : 0
        case .hdri:
            return 4
        }
    }

    private static func resolveFocalLengthMm(lensName: String, isFront: Bool, isSecondary: Bool) -> Float {
        if isFront {
            return isSecondary ? 20.0 : 23.0
        }
        let k = lensName.lowercased()
        let focal: Float
        if k.contains("ultra") || k.contains("0.5") || k.contains("13") {
            focal = 13.0
        } else if k.contains("120") || k.contains("5x") {
            focal = 120.0
        } else if k.contains("tele") || k.contains("100") || k.contains("4x") {
            focal = 100.0
        } else if k.contains("77") || k.contains("3x") {
            focal = 77.0
        } else if k.contains("48") || k.contains("2x") {
            focal = 48.0
        } else if k.contains("true") || k.contains("front") || k.contains("face")
            || k.contains("selfie") || k.contains("23") {
            focal = 23.0
        } else {
            focal = 24.0
        }
        return isSecondary ? min(focal, 20.0) : focal
    }

    private static func resolveExposureGain(_ config: ViewfinderRenderConfig) -> Float {
        if !config.manualExposure {
            let ev = config.evBias.isFinite ? min(max(config.evBias, -4.0), 4.0) : 0.0
            return exp2f(ev)
        }
        let iso = (config.iso.isFinite && config.iso > 1.0) ? config.iso : 200.0
        let shutter = (config.shutterSeconds.isFinite && config.shutterSeconds > 1e-6)
            ? config.shutterSeconds
            : (1.0 / 60.0)
        let aperture = (config.aperture.isFinite && config.aperture >= 0.7) ? config.aperture : 1.6
        let isoRatio = iso / 200.0
        let shutterRatio = shutter * 60.0
        let fRatio = 1.6 / aperture
        let gain = isoRatio * shutterRatio * (fRatio * fRatio)
        return min(max(gain, 0.03), 16.0)
    }

    /// Subtle photographic mired-domain WB multiplier relative to 5600K / tint 0, normalized to G = 1.0.
    private static func resolveWBScale(_ config: ViewfinderRenderConfig) -> SIMD4<Float> {
        guard config.manualWB else {
            return SIMD4<Float>(1.0, 1.0, 1.0, 0.0)
        }
        let rawK = (config.kelvin.isFinite && config.kelvin >= 500.0) ? config.kelvin : 5600.0
        let kelvin = min(max(rawK, 2000.0), 10000.0)
        let rawTint = config.tint.isFinite ? config.tint : 0.0
        let tint = min(max(rawTint, -150.0), 150.0)

        if abs(kelvin - 5600.0) < 0.01 && abs(tint) < 0.001 {
            return SIMD4<Float>(1.0, 1.0, 1.0, 0.0)
        }

        // Higher camera Kelvin warms the image (positive deltaMired); lower Kelvin cools it.
        let refMired: Float = 1_000_000.0 / 5600.0
        let curMired: Float = 1_000_000.0 / kelvin
        let deltaMired = refMired - curMired

        // Positive tint shifts toward magenta (boosts R and B equally relative to G = 1.0).
        let tintGain = expf((tint / 150.0) * 0.28)
        let r = min(max(expf(deltaMired * 0.0024) * tintGain, 0.40), 2.20)
        let b = min(max(expf(-deltaMired * 0.0038) * tintGain, 0.40), 2.20)
        return SIMD4<Float>(r, 1.0, b, 0.0)
    }
}

// MARK: - Per-Hub Listener Ownership Registry

private final class FrameHubListenerRegistry: @unchecked Sendable {
    static let shared = FrameHubListenerRegistry()

    private struct Key: Hashable, Sendable {
        let hubID: ObjectIdentifier
        let isSecondary: Bool
    }

    private let lock = OSAllocatedUnfairLock(initialState: [Key: UUID]())

    func register(
        hub: LiveFrameHub,
        isSecondary: Bool,
        owner: UUID,
        handler: @escaping @Sendable () -> Void
    ) {
        let key = Key(hubID: ObjectIdentifier(hub), isSecondary: isSecondary)
        lock.withLock { map in
            map[key] = owner
            if isSecondary {
                hub.setSecondaryListener(handler)
            } else {
                hub.setPrimaryListener(handler)
            }
        }
    }

    func unregister(hub: LiveFrameHub, isSecondary: Bool, owner: UUID) {
        let key = Key(hubID: ObjectIdentifier(hub), isSecondary: isSecondary)
        lock.withLock { map in
            guard map[key] == owner else { return }
            map.removeValue(forKey: key)
            if isSecondary {
                hub.setSecondaryListener(nil)
            } else {
                hub.setPrimaryListener(nil)
            }
        }
    }
}

// MARK: - Shared Immutable Metal Pipelines & Dummy Textures

private final class ViewfinderMetalResources: @unchecked Sendable {
    static let shared: ViewfinderMetalResources? = ViewfinderMetalResources()

    let device: MTLDevice
    private let library: MTLLibrary
    let vfPipeline: MTLRenderPipelineState
    private let simPipelineLock = NSLock()
    private var cachedSimPipeline: MTLRenderPipelineState?
    private var simPipelineFailed: Bool = false
    let scopePipeline: MTLComputePipelineState?
    let supports32BitFloatFiltering: Bool

    let dummyFloat2D: MTLTexture
    let dummyLUT3D: MTLTexture
    let dummyLUT1D: MTLTexture
    let dummyDepth: MTLTexture
    let dummyConf: MTLTexture

    private init?() {
        assert(MemoryLayout<VFUniforms>.size == 192 && MemoryLayout<VFUniforms>.stride == 192 && MemoryLayout<VFUniforms>.alignment == 16)
        assert(MemoryLayout<VFSimUniforms>.size == 144 && MemoryLayout<VFSimUniforms>.stride == 144 && MemoryLayout<VFSimUniforms>.alignment == 16)
        assert(MemoryLayout<ScopeParams>.size == 16 && MemoryLayout<ScopeParams>.stride == 16 && MemoryLayout<ScopeParams>.alignment == 16)

        guard let device = MTLCreateSystemDefaultDevice() else {
            vfLog.error("Metal system default device unavailable")
            return nil
        }
        guard let library = device.makeDefaultLibrary() else {
            vfLog.error("Default Metal library unavailable")
            return nil
        }
        guard let vfVert = library.makeFunction(name: "vf_vertex"),
              let vfFrag = library.makeFunction(name: "vf_fragment") else {
            vfLog.error("Missing required Viewfinder.metal shader entry points")
            return nil
        }

        let vfDesc = MTLRenderPipelineDescriptor()
        vfDesc.label = "Witness.Viewfinder"
        vfDesc.vertexFunction = vfVert
        vfDesc.fragmentFunction = vfFrag
        vfDesc.colorAttachments[0].pixelFormat = .bgra8Unorm
        vfDesc.colorAttachments[0].isBlendingEnabled = false

        let compiledVF: MTLRenderPipelineState
        do {
            compiledVF = try device.makeRenderPipelineState(descriptor: vfDesc)
        } catch {
            vfLog.error("Failed to create viewfinder render pipeline: \(error.localizedDescription, privacy: .public)")
            return nil
        }

        var compiledScope: MTLComputePipelineState?
        if let scopeFn = library.makeFunction(name: "scope_accumulate") {
            let scopeDesc = MTLComputePipelineDescriptor()
            scopeDesc.label = "Witness.ScopeAccumulate"
            scopeDesc.computeFunction = scopeFn
            do {
                compiledScope = try device.makeComputePipelineState(descriptor: scopeDesc, options: [], reflection: nil)
            } catch {
                vfLog.error("Failed to create scope_accumulate pipeline: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            vfLog.error("Missing scope_accumulate function in default Metal library")
        }

        guard let dFloat = Self.makeDummyFloat2D(device: device),
              let dLUT3D = Self.makeDummyLUT3D(device: device),
              let dLUT1D = Self.makeDummyLUT1D(device: device),
              let dDepth = Self.makeDummyDepth(device: device),
              let dConf = Self.makeDummyConf(device: device) else {
            vfLog.error("Failed to allocate dummy placeholder Metal textures")
            return nil
        }

        self.device = device
        self.library = library
        self.vfPipeline = compiledVF
        self.scopePipeline = compiledScope
        self.supports32BitFloatFiltering = device.supports32BitFloatFiltering
        self.dummyFloat2D = dFloat
        self.dummyLUT3D = dLUT3D
        self.dummyLUT1D = dLUT1D
        self.dummyDepth = dDepth
        self.dummyConf = dConf
    }

    /// Lazily compiles the procedural simulator pipeline on `renderQueue` only when `config.isSimulated` is true.
    func simPipeline() -> MTLRenderPipelineState? {
        simPipelineLock.lock()
        defer { simPipelineLock.unlock() }
        if let cachedSimPipeline { return cachedSimPipeline }
        if simPipelineFailed { return nil }

        guard let fsVert = library.makeFunction(name: "vf_fullscreen_vertex"),
              let simFrag = library.makeFunction(name: "vf_sim_fragment") else {
            vfLog.error("Missing simulator Viewfinder.metal shader entry points")
            simPipelineFailed = true
            return nil
        }

        let simDesc = MTLRenderPipelineDescriptor()
        simDesc.label = "Witness.ViewfinderSim"
        simDesc.vertexFunction = fsVert
        simDesc.fragmentFunction = simFrag
        simDesc.colorAttachments[0].pixelFormat = .rgba16Float
        simDesc.colorAttachments[0].isBlendingEnabled = false

        do {
            let compiled = try device.makeRenderPipelineState(descriptor: simDesc)
            cachedSimPipeline = compiled
            return compiled
        } catch {
            vfLog.error("Failed to create simulator render pipeline: \(error.localizedDescription, privacy: .public)")
            simPipelineFailed = true
            return nil
        }
    }

    private static func makeDummyFloat2D(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.DummyFloat2D"
        let pixel: [UInt8] = [0, 0, 0, 255]
        pixel.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 4)
            }
        }
        return tex
    }

    private static func makeDummyLUT3D(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba16Float
        desc.width = 2
        desc.height = 2
        desc.depth = 2
        desc.mipmapLevelCount = 1
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.DummyLUT3D"
        let zero = Float16(0.0).bitPattern
        let one = Float16(1.0).bitPattern
        var words = [UInt16](repeating: 0, count: 2 * 2 * 2 * 4)
        var idx = 0
        for b in 0..<2 {
            for g in 0..<2 {
                for r in 0..<2 {
                    words[idx + 0] = r == 0 ? zero : one
                    words[idx + 1] = g == 0 ? zero : one
                    words[idx + 2] = b == 0 ? zero : one
                    words[idx + 3] = one
                    idx += 4
                }
            }
        }
        words.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake3D(0, 0, 0, 2, 2, 2),
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: base,
                    bytesPerRow: 16,
                    bytesPerImage: 32
                )
            }
        }
        return tex
    }

    private static func makeDummyLUT1D(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 2, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.DummyLUT1D"
        let zero = Float16(0.0).bitPattern
        let one = Float16(1.0).bitPattern
        let words: [UInt16] = [
            zero, zero, zero, one,
            one, one, one, one,
        ]
        words.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 16)
            }
        }
        return tex
    }

    private static func makeDummyDepth(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.DummyDepth"
        var zero: UInt16 = Float16(0.0).bitPattern
        withUnsafeBytes(of: &zero) { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 2)
            }
        }
        return tex
    }

    private static func makeDummyConf(device: MTLDevice) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Uint, width: 1, height: 1, mipmapped: false)
        desc.usage = .shaderRead
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.DummyConf"
        var zero: UInt8 = 0
        withUnsafeBytes(of: &zero) { raw in
            if let base = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: base, bytesPerRow: 1)
            }
        }
        return tex
    }
}

// MARK: - Weak DisplayLink Proxy

@MainActor
private final class DisplayLinkProxy: NSObject {
    private weak var owner: ViewfinderMetalHostView?

    init(owner: ViewfinderMetalHostView) {
        self.owner = owner
    }

    @objc func tick(_ link: CADisplayLink) {
        owner?.handleDisplayLinkTick()
    }
}

// MARK: - CAMetalLayer Host UIView

@MainActor
private final class ViewfinderMetalHostView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    private var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    private let renderer: ViewfinderRenderer
    private var frameHub: LiveFrameHub
    private var currentConfig: ViewfinderRenderConfig
    private var currentScopeBox: ScopeDataBox?
    private var onFittedAspectChange: ((CGFloat) -> Void)?
    private var onLiveFramePresenceChange: ((Bool) -> Void)?
    private var lastReportedLivePresence: Bool?
    private static let rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709)

    private var lastSeenLUTVersion: UInt64
    private var isTornDown: Bool = false
    nonisolated(unsafe) private var displayLink: CADisplayLink?

    init(
        frameHub: LiveFrameHub,
        config: ViewfinderRenderConfig,
        scopeBox: ScopeDataBox?,
        onFittedAspectChange: ((CGFloat) -> Void)?,
        onLiveFramePresenceChange: ((Bool) -> Void)?
    ) {
        self.frameHub = frameHub
        self.currentConfig = config
        self.currentScopeBox = scopeBox
        self.onFittedAspectChange = onFittedAspectChange
        self.onLiveFramePresenceChange = onLiveFramePresenceChange
        self.lastSeenLUTVersion = frameHub.currentLUT().1
        let initiallyBackgrounded = UIApplication.shared.applicationState == .background
        self.renderer = ViewfinderRenderer(
            frameHub: frameHub,
            config: config,
            scopeBox: scopeBox,
            isBackgrounded: initiallyBackgrounded
        )

        super.init(frame: .zero)

        isOpaque = true
        backgroundColor = .black
        contentMode = .redraw
        isAccessibilityElement = false
        accessibilityIdentifier = config.isSecondary ? "viewfinder.metal.secondary" : "viewfinder.metal.primary"

        let ml = metalLayer
        ml.device = renderer.device
        ml.pixelFormat = .bgra8Unorm
        ml.framebufferOnly = true
        ml.isOpaque = true
        ml.backgroundColor = UIColor.black.cgColor
        ml.colorspace = Self.rec709ColorSpace
        ml.presentsWithTransaction = false
        ml.maximumDrawableCount = 3

        renderer.attach(layer: ml)
        renderer.setCallbacks(
            onAspectChange: { [weak self] aspect in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.isTornDown else { return }
                        self.onFittedAspectChange?(aspect)
                    }
                }
            },
            onLiveFramePresenceChange: { [weak self] in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, !self.isTornDown else { return }
                        self.updateDisplayLink()
                        self.reportLivePresenceIfNeeded()
                    }
                }
            }
        )
        if onLiveFramePresenceChange != nil {
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isTornDown else { return }
                    self.reportLivePresenceIfNeeded()
                }
            }
        }
        renderer.startListening()

        let nc = NotificationCenter.default
        nc.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        nc.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )

        _ = registerForTraitChanges([UITraitDisplayScale.self]) { (view: ViewfinderMetalHostView, _: UITraitCollection) in
            view.syncDrawableMetrics()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        displayLink?.invalidate()
        renderer.teardown()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !isTornDown else { return }
        syncDrawableMetrics()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard !isTornDown else { return }
        let inWindow = (window != nil)
        if inWindow, UIApplication.shared.applicationState != .background, renderer.isBackgrounded {
            renderer.setBackgrounded(false)
        }
        syncDrawableMetrics()
        renderer.setInWindow(inWindow)
        updateDisplayLink()
        if inWindow {
            renderer.requestRender()
        }
    }

    private func reportLivePresenceIfNeeded() {
        let present = renderer.hasLiveFrame
        guard lastReportedLivePresence != present else { return }
        lastReportedLivePresence = present
        onLiveFramePresenceChange?(present)
    }

    func apply(
        frameHub: LiveFrameHub,
        config: ViewfinderRenderConfig,
        scopeBox: ScopeDataBox?,
        onFittedAspectChange: ((CGFloat) -> Void)?,
        onLiveFramePresenceChange: ((Bool) -> Void)?
    ) {
        guard !isTornDown else { return }
        self.onFittedAspectChange = onFittedAspectChange
        self.onLiveFramePresenceChange = onLiveFramePresenceChange

        let hubChanged = (self.frameHub !== frameHub) || (self.currentConfig.isSecondary != config.isSecondary)
        let configChanged = (self.currentConfig != config)
        let scopeBoxChanged = (self.currentScopeBox !== scopeBox)
        let scopeModeChanged = (self.currentConfig.scope != config.scope)
        let wasPaused = self.currentConfig.isPaused
        let lutVersion = frameHub.currentLUT().1
        let lutChanged = (lutVersion != self.lastSeenLUTVersion)

        self.frameHub = frameHub
        self.currentConfig = config
        self.currentScopeBox = scopeBox
        self.lastSeenLUTVersion = lutVersion

        if configChanged || hubChanged || scopeBoxChanged || lutChanged {
            let resetScope = scopeModeChanged || scopeBoxChanged || lutChanged || (configChanged && config.reduceMotion)
            renderer.update(
                config: config,
                scopeBox: scopeBox,
                frameHub: frameHub,
                resetScopeThrottle: resetScope
            )
            accessibilityIdentifier = config.isSecondary ? "viewfinder.metal.secondary" : "viewfinder.metal.primary"
        } else if config.isSimulated {
            renderer.refreshLiveFramePresence()
        }

        if !wasPaused && config.isPaused {
            renderer.scheduleCacheFlush(releaseTransientTextures: false)
        }

        updateDisplayLink()

        if configChanged || hubChanged || scopeBoxChanged || lutChanged {
            renderer.requestRender()
        }
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        NotificationCenter.default.removeObserver(self)
        stopDisplayLink()
        onFittedAspectChange = nil
        onLiveFramePresenceChange = nil
        renderer.teardown()
    }

    fileprivate func handleDisplayLinkTick() {
        guard !isTornDown else { return }
        renderer.requestRender()
    }

    private func syncDrawableMetrics() {
        let rawScale = window?.windowScene?.screen.scale ?? max(1.0, traitCollection.displayScale)
        let scale = (rawScale.isFinite && rawScale > 0.0) ? rawScale : 1.0
        let ml = metalLayer
        if abs(ml.contentsScale - scale) > 0.001 {
            ml.contentsScale = scale
        }

        let bw = bounds.width
        let bh = bounds.height
        guard bw.isFinite, bh.isFinite, bw > 0.0, bh > 0.0 else {
            renderer.setDrawableSize(.zero)
            return
        }

        let pw = min(max((bw * scale).rounded(), 1.0), 4096.0)
        let ph = min(max((bh * scale).rounded(), 1.0), 4096.0)
        let newSize = CGSize(width: pw, height: ph)

        let layerChanged = ml.drawableSize != newSize
        if layerChanged {
            ml.drawableSize = newSize
        }
        let rendererChanged = renderer.setDrawableSize(newSize)
        if layerChanged || rendererChanged {
            renderer.requestRender()
        }
    }

    private func updateDisplayLink() {
        let shouldRun = !isTornDown
            && currentConfig.isSimulated
            && !renderer.hasLiveFrame
            && !currentConfig.isPaused
            && (window != nil)
            && !currentConfig.reduceMotion
            && !renderer.isBackgrounded

        guard shouldRun else {
            stopDisplayLink()
            return
        }

        let preferred: Float = currentConfig.isPiP ? 24.0 : 30.0
        let range = CAFrameRateRange(minimum: 24.0, maximum: 60.0, preferred: preferred)

        if let existing = displayLink {
            let cur = existing.preferredFrameRateRange
            if cur.preferred != range.preferred || cur.minimum != range.minimum || cur.maximum != range.maximum {
                existing.preferredFrameRateRange = range
            }
            if existing.isPaused {
                existing.isPaused = false
            }
        } else {
            let proxy = DisplayLinkProxy(owner: self)
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
            link.preferredFrameRateRange = range
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func handleDidEnterBackground() {
        guard !isTornDown else { return }
        stopDisplayLink()
        renderer.setBackgrounded(true)
    }

    @objc private func handleWillEnterForeground() {
        guard !isTornDown else { return }
        // UIKit can still report `.background` during `willEnterForegroundNotification`;
        // defer GPU submission until `didBecomeActiveNotification` when still backgrounded.
        guard UIApplication.shared.applicationState != .background else { return }
        renderer.setBackgrounded(false)
        updateDisplayLink()
        renderer.requestRender()
    }

    @objc private func handleDidBecomeActive() {
        guard !isTornDown, UIApplication.shared.applicationState != .background else { return }
        if renderer.isBackgrounded {
            renderer.setBackgrounded(false)
        }
        updateDisplayLink()
        if window != nil {
            renderer.requestRender()
        }
    }

    @objc private func handleMemoryWarning() {
        guard !isTornDown else { return }
        let releaseTransient = currentConfig.isPaused || renderer.isBackgrounded || (window == nil)
        renderer.scheduleCacheFlush(releaseTransientTextures: releaseTransient)
    }
}

// MARK: - Dedicated Serial-Queue Metal Renderer

private final class ViewfinderRenderer: @unchecked Sendable {
    // Scope buffer layout (matches Scopes.metal): 4 * 128 + 4 * 128 * 64 = 33,280 uint32s (133,120 bytes).
    private static let scopeBins = ScopeSnapshot.bins
    private static let scopeWaveCount = ScopeSnapshot.waveWidth * ScopeSnapshot.waveHeight
    private static let scopeOffsetHistR = 0
    private static let scopeOffsetHistG = 128
    private static let scopeOffsetHistB = 256
    private static let scopeOffsetHistL = 384
    private static let scopeOffsetWaveL = 512
    private static let scopeOffsetWaveR = 512 + 8192
    private static let scopeOffsetWaveG = 512 + 16384
    private static let scopeOffsetWaveB = 512 + 24576
    private static let scopeBufferUIntCount = 4 * scopeBins + 4 * scopeWaveCount
    private static let scopeBufferByteLength = scopeBufferUIntCount * MemoryLayout<UInt32>.stride
    private static let scopeMinInterval: CFTimeInterval = 0.055

    private static let globalScopeVersion = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    // Precomputed row-major linear BT.709 -> target-gamut inverse matrices from ColorScience.
    private static let bt709ToAWGRows = matrixRows(ColorScience.appleWideGamutToBT709.inverse)
    private static let bt709ToBT2020Rows = matrixRows(ColorScience.bt2020ToBT709.inverse)
    private static let bt709ToP3Rows = matrixRows(ColorScience.p3ToBT709.inverse)
    private static let identityRows = matrixRows(matrix_identity_float3x3)

    private enum FramePresence: Equatable, Sendable {
        case empty, holding(until: DispatchTime), live(after: DispatchTime)
    }

    private struct State: Sendable {
        var config: ViewfinderRenderConfig
        var resolved: ResolvedConfig
        var drawableSize: CGSize = .zero
        var scopeBox: ScopeDataBox?
        var frameHub: LiveFrameHub
        var registeredHub: LiveFrameHub
        var registeredIsSecondary: Bool
        var isListening: Bool = false
        var pendingRender: Bool = false
        var inFlightCount: Int = 0
        var needsRetryAfterInFlight: Bool = false
        var isInWindow: Bool = false
        var isBackgrounded: Bool = false
        var isTornDown: Bool = false
        var presence: FramePresence = .empty
        var hasLiveFrame: Bool {
            if case .live = presence { return true }
            return false
        }
        var needsClear: Bool = false
        var resetAspect: Bool = false
        var resetScopeThrottle: Bool = false
    }

    private struct RenderSnapshot: Sendable {
        let config: ViewfinderRenderConfig
        let resolved: ResolvedConfig
        let drawableSize: CGSize
        let scopeBox: ScopeDataBox?
        let frameHub: LiveFrameHub
        let liveFrame: LiveFrame?
        let resetAspect: Bool
        let resetScopeThrottle: Bool
        let forceClear: Bool
    }

    private struct WeakLayerBox: @unchecked Sendable {
        weak var layer: CAMetalLayer?
    }

    private struct Callbacks: Sendable {
        var onAspectChange: (@Sendable (CGFloat) -> Void)?
        var onLiveFramePresenceChange: (@Sendable () -> Void)?
    }

    private struct ScopeSlotState: Sendable {
        var busyMask: UInt8 = 0
        var nextSlot: Int = 0
        var lastPublishedVersion: UInt64 = 0
    }

    private struct DepthSlotState: Sendable {
        var busyMask: UInt8 = 0
        var nextSlot: Int = 0
    }

    private final class RetainedResources: @unchecked Sendable {
        var items: [AnyObject] = []
    }

    private final class ScopeJob: @unchecked Sendable {
        let buffer: MTLBuffer
        let mode: Setup.Screen.Scope
        let modeIndex: UInt32
        let version: UInt64
        let scopeBox: ScopeDataBox
        let slot: Int
        let slotState: OSAllocatedUnfairLock<ScopeSlotState>

        init(
            buffer: MTLBuffer,
            mode: Setup.Screen.Scope,
            modeIndex: UInt32,
            version: UInt64,
            scopeBox: ScopeDataBox,
            slot: Int,
            slotState: OSAllocatedUnfairLock<ScopeSlotState>
        ) {
            self.buffer = buffer
            self.mode = mode
            self.modeIndex = modeIndex
            self.version = version
            self.scopeBox = scopeBox
            self.slot = slot
            self.slotState = slotState
        }

        func releaseSlot() {
            let bit = UInt8(1 << slot)
            slotState.withLock { $0.busyMask &= ~bit }
        }
    }

    private struct WrappedImage {
        let tex0: MTLTexture
        let tex1: MTLTexture?
        let isBiPlanar: Bool
        let isTenBitYCbCr: Bool
        let lumaWidth: Int
        let lumaHeight: Int
        let chromaWidth: Int
        let chromaHeight: Int
    }

    private let ownerID = UUID()
    private let resources: ViewfinderMetalResources?
    private let commandQueue: MTLCommandQueue?
    private static let maxInFlightFrames = 2
    private let renderQueue = DispatchQueue(label: "anomaly.witness.vf", qos: .userInteractive)
    private let startTime: CFTimeInterval = CACurrentMediaTime()

    /// Serializes `setBackgrounded(true)` / `teardown()` with `present(drawable)` + `commit()`
    /// so no GPU command buffer can be committed after `didEnterBackground` returns.
    /// Lock order: `commitLock` -> `stateLock` (or `AppForegroundGate`); never held across `nextDrawable()`.
    private let commitLock = NSLock()
    private let stateLock: OSAllocatedUnfairLock<State>
    private let layerLock = OSAllocatedUnfairLock(initialState: WeakLayerBox())
    private let callbacksLock = OSAllocatedUnfairLock(initialState: Callbacks())
    private let scopeSlotState = OSAllocatedUnfairLock(initialState: ScopeSlotState())
    private let fallbackDepthSlotState = OSAllocatedUnfairLock(initialState: DepthSlotState())

    // Mutable GPU state accessed exclusively on `renderQueue`.
    private var textureCache: CVMetalTextureCache?
    private var liveWrapCount: UInt64 = 0
    private var lastWrappedFormat: OSType = 0
    private var lastWrappedWidth: Int = 0
    private var lastWrappedHeight: Int = 0
    private var simFrameIndex: UInt32 = 0
    private var simTexture: MTLTexture?
    private var scopeTexture: MTLTexture?
    private var scopeBuffers: [MTLBuffer?] = [nil, nil]
    private var lastScopeTime: CFTimeInterval = -1.0
    private var fallbackDepthTextures: [MTLTexture?] = [nil, nil]
    private var fallbackDepthScratch: [UInt16] = []
    private var uploadedLUTVersion: UInt64?
    private var uploadedLUTSpace: ColorDescriptor.Space?
    private var activeLUT3D: MTLTexture?
    private var activeLUT1D: MTLTexture?
    private var activeLUTKind: UInt32 = 0
    private var activeLUTSize: UInt32 = 0
    private var activeLUTDomainMin = SIMD4<Float>(0, 0, 0, 0)
    private var activeLUTDomainMax = SIMD4<Float>(1, 1, 1, 0)
    private var lastReportedLiveAspect: CGFloat?
    private var loggedUnsupportedFormats = Set<OSType>()

    var device: MTLDevice? { resources?.device }

    var hasLiveFrame: Bool {
        stateLock.withLock { $0.hasLiveFrame }
    }

    var isBackgrounded: Bool {
        stateLock.withLock { $0.isBackgrounded }
    }

    init(
        frameHub: LiveFrameHub,
        config: ViewfinderRenderConfig,
        scopeBox: ScopeDataBox?,
        isBackgrounded: Bool
    ) {
        let res = ViewfinderMetalResources.shared
        self.resources = res
        let queue = res?.device.makeCommandQueue()
        queue?.label = config.isSecondary ? "anomaly.witness.vf.queue.pip" : "anomaly.witness.vf.queue"
        self.commandQueue = queue

        self.stateLock = OSAllocatedUnfairLock(
            initialState: State(
                config: config,
                resolved: ResolvedConfig.resolve(config),
                scopeBox: scopeBox,
                frameHub: frameHub,
                registeredHub: frameHub,
                registeredIsSecondary: config.isSecondary,
                isBackgrounded: isBackgrounded
            )
        )
        stateLock.withLock { _ = syncLiveFramePresence(&$0) }
    }

    deinit {
        let reg = stateLock.withLock { s -> (LiveFrameHub, Bool)? in
            guard s.isListening else { return nil }
            return (s.registeredHub, s.registeredIsSecondary)
        }
        if let (hub, isSec) = reg {
            FrameHubListenerRegistry.shared.unregister(hub: hub, isSecondary: isSec, owner: ownerID)
        }
    }

    func attach(layer: CAMetalLayer) {
        layerLock.withLockUnchecked { $0.layer = layer }
    }

    func setCallbacks(
        onAspectChange: @escaping @Sendable (CGFloat) -> Void,
        onLiveFramePresenceChange: @escaping @Sendable () -> Void
    ) {
        callbacksLock.withLock { cb in
            cb.onAspectChange = onAspectChange
            cb.onLiveFramePresenceChange = onLiveFramePresenceChange
        }
    }

    func startListening() {
        let target = stateLock.withLock { s -> (LiveFrameHub, Bool)? in
            guard !s.isTornDown else { return nil }
            s.isListening = true
            s.registeredHub = s.frameHub
            s.registeredIsSecondary = s.config.isSecondary
            return (s.frameHub, s.config.isSecondary)
        }
        guard let (hub, isSec) = target else { return }
        FrameHubListenerRegistry.shared.register(hub: hub, isSecondary: isSec, owner: ownerID) { [weak self] in
            self?.handleIncomingLiveFrame()
        }
    }

    func setInWindow(_ inWindow: Bool) {
        stateLock.withLock { s in
            s.isInWindow = inWindow
            if !inWindow {
                s.needsRetryAfterInFlight = false
            }
        }
    }

    @discardableResult
    func setDrawableSize(_ size: CGSize) -> Bool {
        stateLock.withLock { s in
            guard s.drawableSize != size else { return false }
            s.drawableSize = size
            return true
        }
    }

    func setBackgrounded(_ backgrounded: Bool) {
        commitLock.lock()
        stateLock.withLock { s in
            s.isBackgrounded = backgrounded
            if backgrounded {
                s.needsRetryAfterInFlight = false
            }
        }
        commitLock.unlock()
        if backgrounded {
            scheduleCacheFlush(releaseTransientTextures: false)
        }
    }

    func update(
        config: ViewfinderRenderConfig,
        scopeBox: ScopeDataBox?,
        frameHub: LiveFrameHub,
        resetScopeThrottle: Bool
    ) {
        let resolved = ResolvedConfig.resolve(config)
        let (rebind, presenceChanged) = stateLock.withLock { s -> ((oldHub: LiveFrameHub, oldSec: Bool, shouldRegister: Bool)?, Bool) in
            guard !s.isTornDown else { return (nil, false) }
            let hubChanged = (s.registeredHub !== frameHub) || (s.registeredIsSecondary != config.isSecondary)
            let stoppedHolding = s.config.holdLastFrame && !config.holdLastFrame
            let oldHub = s.registeredHub
            let oldSec = s.registeredIsSecondary
            let wasListening = s.isListening
            let wasLive = s.hasLiveFrame

            s.config = config
            s.resolved = resolved
            s.scopeBox = scopeBox
            s.frameHub = frameHub
            syncLiveFramePresence(&s)
            if (wasLive || hubChanged || stoppedHolding) && s.presence == .empty {
                s.needsClear = true
            }
            let didChangePresence = wasLive != s.hasLiveFrame
            if resetScopeThrottle {
                s.resetScopeThrottle = true
            }
            if hubChanged {
                s.resetAspect = true
                s.registeredHub = frameHub
                s.registeredIsSecondary = config.isSecondary
                return ((oldHub, oldSec, wasListening), didChangePresence)
            }
            return (nil, didChangePresence)
        }

        if let rebind, rebind.shouldRegister {
            FrameHubListenerRegistry.shared.unregister(hub: rebind.oldHub, isSecondary: rebind.oldSec, owner: ownerID)
            FrameHubListenerRegistry.shared.register(hub: frameHub, isSecondary: config.isSecondary, owner: ownerID) { [weak self] in
                self?.handleIncomingLiveFrame()
            }
        }
        if presenceChanged {
            callbacksLock.withLock { $0.onLiveFramePresenceChange }?()
        }
    }

    func refreshLiveFramePresence() {
        stateLock.withLock { s in
            let wasLive = s.hasLiveFrame
            syncLiveFramePresence(&s)
            if wasLive && s.presence == .empty {
                s.needsClear = true
            }
        }
    }

    func scheduleCacheFlush(releaseTransientTextures: Bool) {
        renderQueue.async { [weak self] in
            self?.flushTextureCache(releaseTransientTextures: releaseTransientTextures)
        }
    }

    func teardown() {
        commitLock.lock()
        let reg = stateLock.withLock { s -> (LiveFrameHub, Bool)? in
            let wasListening = s.isListening
            s.isTornDown = true
            s.isListening = false
            s.isInWindow = false
            s.pendingRender = false
            s.needsClear = false
            s.needsRetryAfterInFlight = false
            s.scopeBox = nil
            return wasListening ? (s.registeredHub, s.registeredIsSecondary) : nil
        }
        commitLock.unlock()
        if let (hub, isSec) = reg {
            FrameHubListenerRegistry.shared.unregister(hub: hub, isSecondary: isSec, owner: ownerID)
        }
        callbacksLock.withLock { cb in
            cb.onAspectChange = nil
            cb.onLiveFramePresenceChange = nil
        }
        layerLock.withLockUnchecked { $0.layer = nil }
        renderQueue.async { [weak self] in
            guard let self else { return }
            self.flushTextureCache(releaseTransientTextures: true)
            self.activeLUT3D = nil
            self.activeLUT1D = nil
            self.activeLUTKind = 0
            self.activeLUTSize = 0
            self.uploadedLUTVersion = nil
            self.scopeBuffers = [nil, nil]
        }
    }

    func requestRender() {
        let shouldEnqueue = stateLock.withLock { s -> Bool in
            guard !s.isTornDown,
                  s.isInWindow,
                  !s.isBackgrounded,
                  (!s.config.isPaused || s.needsClear),
                  s.drawableSize.width >= 2.0,
                  s.drawableSize.height >= 2.0 else {
                return false
            }
            if s.pendingRender {
                return false
            }
            s.pendingRender = true
            return true
        }
        guard shouldEnqueue else { return }
        renderQueue.async { [weak self] in
            self?.renderOnce()
        }
    }

    // Called under stateLock. The hub releases its lock before calling its listeners.
    @discardableResult
    private func syncLiveFramePresence(_ s: inout State, expiredDeadline: DispatchTime? = nil) -> LiveFrame? {
        guard let feed = s.frameHub.latestFeed(isSecondary: s.config.isSecondary) else {
            s.presence = .empty
            return nil
        }
        let hold = s.config.isSecondary ? secondaryFrameHold : primaryFrameHold
        let deadline = s.config.isSimulated ? feed.firstArrival : feed.firstArrival + hold
        // A matching timer releases this feed even if the next render reads the clock early.
        if s.presence == .live(after: deadline) || expiredDeadline == deadline || DispatchTime.now() >= deadline {
            s.presence = .live(after: deadline)
            return feed.frame
        }
        if s.presence != .holding(until: deadline) {
            s.presence = .holding(until: deadline)
            // A late-mounted view waits only for the remainder, even if no more frames arrive.
            renderQueue.asyncAfter(deadline: deadline) { [weak self] in
                self?.handleIncomingLiveFrame(expiring: deadline)
            }
        }
        return nil
    }

    private func handleIncomingLiveFrame(expiring deadline: DispatchTime? = nil) {
        let result = stateLock.withLock { s -> (notify: Bool, presence: FramePresence)? in
            guard !s.isTornDown else { return nil }
            if let deadline, s.presence != .holding(until: deadline) { return nil }
            let wasLive = s.hasLiveFrame
            syncLiveFramePresence(&s, expiredDeadline: deadline)
            if s.presence == .empty {
                s.needsClear = true
            }
            return (wasLive != s.hasLiveFrame, s.presence)
        }
        guard let result else { return }
        if result.notify {
            callbacksLock.withLock { $0.onLiveFramePresenceChange }?()
        }
        if case .holding = result.presence { return }
        if result.presence == .empty {
            scheduleCacheFlush(releaseTransientTextures: false)
        }
        requestRender()
    }

    private func isBlocked(allowClear: Bool = false) -> Bool {
        stateLock.withLock { s in
            s.isTornDown || s.isBackgrounded || !s.isInWindow || (s.config.isPaused && !allowClear)
        }
    }

    private func isBackgroundedOrTornDown() -> Bool {
        stateLock.withLock { s in
            s.isTornDown || s.isBackgrounded
        }
    }

    // MARK: - Frame Encoding (renderQueue only)

    private func renderOnce() {
        autoreleasepool {
            guard let snap = beginRenderSnapshot() else { return }

            if snap.resetAspect {
                lastReportedLiveAspect = nil
            }
            if snap.resetScopeThrottle {
                lastScopeTime = -1.0
            }

            guard let resources, let commandQueue else { return }
            guard let layer = layerLock.withLockUnchecked({ $0.layer }) else { return }

            let allowClear = snap.forceClear
            let acquiredSlot = stateLock.withLock { s -> Bool in
                guard !s.isTornDown && !s.isBackgrounded && (!s.config.isPaused || allowClear) && s.isInWindow else {
                    if allowClear && !s.isTornDown && s.presence == .empty {
                        s.needsClear = true
                    }
                    return false
                }
                guard s.inFlightCount < Self.maxInFlightFrames else {
                    if allowClear { s.needsClear = true }
                    s.needsRetryAfterInFlight = true
                    return false
                }
                s.inFlightCount += 1
                return true
            }
            guard acquiredSlot else { return }

            var signaledByGPU = false
            var heldLastFrame = false
            var scopeJob: ScopeJob?
            var acquiredDepthSlot: Int?
            defer {
                if !signaledByGPU {
                    scopeJob?.releaseSlot()
                    if let slot = acquiredDepthSlot {
                        releaseFallbackDepthSlot(slot)
                    }
                    if allowClear && !heldLastFrame {
                        stateLock.withLock { s in
                            if !s.isTornDown && s.presence == .empty {
                                s.needsClear = true
                            }
                        }
                    }
                    releaseInFlightSlot()
                }
            }

            let config = snap.config
            let resolved = snap.resolved
            let clearOnly = config.isPaused && allowClear
            let liveFrame = snap.liveFrame
            if !clearOnly {
                syncLUT(from: snap.frameHub, space: liveFrame?.color.space ?? resolved.simSpace, device: resources.device)
            }

            if liveFrame == nil, lastWrappedFormat != 0 {
                lastWrappedFormat = 0
                lastWrappedWidth = 0
                lastWrappedHeight = 0
                if let cache = textureCache {
                    CVMetalTextureCacheFlush(cache, 0)
                }
            }

            if liveFrame == nil && config.holdLastFrame && !config.isSimulated && !clearOnly {
                // Keep the last presented CAMetalLayer drawable visible (with CVPixelBuffer already
                // released and texture cache flushed) so SwiftUI can softly blur it during a switch.
                heldLastFrame = true
                return
            }

            let simPipeline: MTLRenderPipelineState?
            if !clearOnly && liveFrame == nil && config.isSimulated {
                guard let compiled = resources.simPipeline() else { return }
                simPipeline = compiled
            } else {
                simPipeline = nil
            }

            guard !isBlocked(allowClear: allowClear),
                  snap.drawableSize.width >= 2.0,
                  snap.drawableSize.height >= 2.0 else {
                return
            }

            guard let drawable = layer.nextDrawable() else { return }
            let drawableTex = drawable.texture
            let actualSize = CGSize(width: drawableTex.width, height: drawableTex.height)
            guard actualSize.width >= 2.0, actualSize.height >= 2.0 else { return }

            guard !isBackgroundedOrTornDown(),
                  let commandBuffer = commandQueue.makeCommandBuffer() else {
                return
            }
            commandBuffer.label = config.isSecondary ? "Witness.VF.Secondary" : "Witness.VF.Primary"

            let now = CACurrentMediaTime()
            let elapsed: Float = config.reduceMotion
                ? 0.0
                : Float(max(0.0, now - startTime).truncatingRemainder(dividingBy: 3600.0))

            let retained = RetainedResources()
            var shouldFlushCache = false

            let zebraThresh = config.zebraThreshold.isFinite ? min(max(config.zebraThreshold, 0.05), 1.0) : 0.95
            let peakSens = config.peakingSensitivity.isFinite ? min(max(config.peakingSensitivity, 0.1), 1.0) : 0.5
            let effectiveLUTKind: UInt32 = (resolved.look == 4) ? activeLUTKind : 0
            let effectiveLUTSize: UInt32 = (resolved.look == 4) ? activeLUTSize : 0

            var drawTex0: MTLTexture?
            var drawTex1: MTLTexture?
            var drawDepth: MTLTexture?
            var drawConf: MTLTexture?
            var drawUniforms: VFUniforms?
            var contentAspect: CGFloat = 16.0 / 9.0

            if let frame = liveFrame, let cache = ensureTextureCache(device: resources.device) {
                let pbFormat = CVPixelBufferGetPixelFormatType(frame.pixelBuffer)
                let pbWidth = CVPixelBufferGetWidth(frame.pixelBuffer)
                let pbHeight = CVPixelBufferGetHeight(frame.pixelBuffer)
                if lastWrappedFormat != 0,
                   (lastWrappedFormat != pbFormat || lastWrappedWidth != pbWidth || lastWrappedHeight != pbHeight) {
                    shouldFlushCache = true
                }
                if let wrapped = wrapPixelBuffer(frame.pixelBuffer, cache: cache, retained: retained) {
                    lastWrappedFormat = pbFormat
                    lastWrappedWidth = pbWidth
                    lastWrappedHeight = pbHeight
                    liveWrapCount &+= 1
                    if liveWrapCount % 60 == 0 {
                        shouldFlushCache = true
                    }

                    let normRot = ((frame.sensorRotationDeg % 360) + 360) % 360
                    let rotSteps = ((normRot + 45) / 90) & 3
                    let rotDeg = UInt32(rotSteps * 90)
                    let uprightW = (rotSteps & 1) == 1 ? wrapped.lumaHeight : wrapped.lumaWidth
                    let uprightH = (rotSteps & 1) == 1 ? wrapped.lumaWidth : wrapped.lumaHeight
                    contentAspect = CGFloat(uprightW) / CGFloat(max(uprightH, 1))
                    reportLiveAspectIfNeeded(contentAspect)

                    var depthIsUpright: UInt32 = 0
                    if config.showConfidence {
                        if let depthPB = frame.depthBuffer,
                           let wrappedDepth = wrapDepthBuffer(
                               depthPB,
                               device: resources.device,
                               supportsFloat32Filter: resources.supports32BitFloatFiltering,
                               cache: cache,
                               retained: retained
                           ) {
                            drawDepth = wrappedDepth.texture
                            acquiredDepthSlot = wrappedDepth.fallbackSlot
                        }
                        if let confPB = frame.confidenceBuffer {
                            drawConf = wrapConfidenceBuffer(confPB, cache: cache, retained: retained)
                        }
                        if let dt = drawDepth, (rotSteps & 1) == 1,
                           dt.width != dt.height, wrapped.lumaWidth != wrapped.lumaHeight {
                            let rawIsLandscape = wrapped.lumaWidth > wrapped.lumaHeight
                            let depthIsLandscape = dt.width > dt.height
                            if rawIsLandscape != depthIsLandscape {
                                depthIsUpright = 1
                            }
                        }
                    }

                    let (scaleOffset, chromaParams, chromaOff) = Self.ycbcrParameters(
                        color: frame.color,
                        wrapped: wrapped
                    )
                    let fitted = ViewfinderGeometry.fittedRect(
                        in: actualSize,
                        aspect: contentAspect,
                        fill: config.contentMode == .fill
                    )
                    let quadScale = SIMD4<Float>(
                        Float(fitted.width / actualSize.width),
                        Float(fitted.height / actualSize.height),
                        0.0,
                        0.0
                    )

                    drawTex0 = wrapped.tex0
                    drawTex1 = wrapped.tex1
                    drawUniforms = VFUniforms(
                        quadScale: quadScale,
                        formatFlags: SIMD4<UInt32>(
                            wrapped.isBiPlanar ? 0 : 1,
                            Self.spaceIndex(frame.color.space),
                            resolved.look,
                            effectiveLUTKind
                        ),
                        transformFlags: SIMD4<UInt32>(
                            rotDeg,
                            frame.isMirrored ? 1 : 0,
                            0,
                            config.reduceMotion ? 1 : 0
                        ),
                        overlayFlags: SIMD4<UInt32>(
                            config.falseColor ? 1 : 0,
                            config.zebras ? 1 : 0,
                            config.zebraRGB ? 1 : 0,
                            config.peaking ? 1 : 0
                        ),
                        depthFlags: SIMD4<UInt32>(
                            config.showConfidence ? 1 : 0,
                            drawDepth != nil ? 1 : 0,
                            drawConf != nil ? 1 : 0,
                            0
                        ),
                        miscFlags: SIMD4<UInt32>(
                            resolved.peakingColor,
                            effectiveLUTSize,
                            depthIsUpright,
                            (frame.color.transferTag == (kCVImageBufferTransferFunction_sRGB as String)) ? 1 : 0
                        ),
                        ycbcrScaleOffset: scaleOffset,
                        ycbcrChroma: chromaParams,
                        chromaOffset: chromaOff,
                        overlayParams: SIMD4<Float>(zebraThresh, peakSens, elapsed, 5.0),
                        lutDomainMin: activeLUTDomainMin,
                        lutDomainMax: activeLUTDomainMax
                    )
                }
            } else if config.isSimulated, let simPipeline {
                let isLandscape = Self.resolveIsLandscape(
                    drawableSize: actualSize,
                    orientation: config.interfaceOrientation
                )
                let simAspect = ViewfinderGeometry.displayAspect(
                    rawAspect: config.activePreviewAspect,
                    isLandscape: isLandscape
                )
                let fitted = ViewfinderGeometry.fittedRect(
                    in: actualSize,
                    aspect: simAspect,
                    fill: config.contentMode == .fill
                )
                let maxLong: CGFloat = config.isPiP ? 480.0 : 1440.0
                let longSide = max(fitted.width, fitted.height)
                let scale = longSide > maxLong ? (maxLong / longSide) : 1.0
                let simW = max(2, min(Int(maxLong), Int((fitted.width * scale).rounded())))
                let simH = max(2, min(Int(maxLong), Int((fitted.height * scale).rounded())))

                guard let simTex = ensureSimTexture(device: resources.device, width: simW, height: simH) else {
                    return
                }

                if !config.reduceMotion {
                    simFrameIndex &+= 1
                    if simFrameIndex == 0 { simFrameIndex = 1 }
                }

                let simAspectFloat = Float(simW) / Float(simH)
                let fovY = Self.fovYRad(focalLengthMm: resolved.focalLengthMm, aspect: simAspectFloat)
                let spaceIdx = Self.spaceIndex(resolved.simSpace)
                let rows = Self.bt709ToTargetRows(for: resolved.simSpace)
                let az = config.hdriAzimuthDeg.isFinite ? config.hdriAzimuthDeg : 0.0
                let el = config.hdriElevationDeg.isFinite ? config.hdriElevationDeg : 0.0

                var simUniforms = VFSimUniforms(
                    viewport: SIMD4<Float>(Float(simW), Float(simH), simAspectFloat, fovY),
                    timing: SIMD4<Float>(elapsed, resolved.exposureGain, resolved.scanWire, 0.0),
                    wbScale: resolved.wbScale,
                    probeAngles: SIMD4<Float>(az, el, 0.0, 0.0),
                    modeFlags: SIMD4<UInt32>(
                        spaceIdx,
                        resolved.sceneMode,
                        config.isFront ? 1 : 0,
                        config.isSecondary ? 1 : 0
                    ),
                    extraFlags: SIMD4<UInt32>(
                        config.reduceMotion ? 1 : 0,
                        resolved.isScanning ? 1 : 0,
                        config.reduceMotion ? 0 : simFrameIndex,
                        0
                    ),
                    bt709ToTargetRow0: rows.0,
                    bt709ToTargetRow1: rows.1,
                    bt709ToTargetRow2: rows.2
                )

                let simRPD = MTLRenderPassDescriptor()
                simRPD.colorAttachments[0].texture = simTex
                simRPD.colorAttachments[0].loadAction = .dontCare
                simRPD.colorAttachments[0].storeAction = .store
                guard let simEnc = commandBuffer.makeRenderCommandEncoder(descriptor: simRPD) else {
                    return
                }
                simEnc.label = "Witness.VF.SimScene"
                simEnc.setRenderPipelineState(simPipeline)
                simEnc.setCullMode(.none)
                simEnc.setViewport(
                    MTLViewport(originX: 0, originY: 0, width: Double(simW), height: Double(simH), znear: 0, zfar: 1)
                )
                simEnc.setFragmentBytes(&simUniforms, length: MemoryLayout<VFSimUniforms>.stride, index: 0)
                simEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                simEnc.endEncoding()

                let quadScale = SIMD4<Float>(
                    Float(fitted.width / actualSize.width),
                    Float(fitted.height / actualSize.height),
                    0.0,
                    0.0
                )

                contentAspect = simAspect
                drawTex0 = simTex
                drawUniforms = VFUniforms(
                    quadScale: quadScale,
                    formatFlags: SIMD4<UInt32>(1, spaceIdx, resolved.look, effectiveLUTKind),
                    transformFlags: SIMD4<UInt32>(0, 0, 0, config.reduceMotion ? 1 : 0),
                    overlayFlags: SIMD4<UInt32>(
                        config.falseColor ? 1 : 0,
                        config.zebras ? 1 : 0,
                        config.zebraRGB ? 1 : 0,
                        config.peaking ? 1 : 0
                    ),
                    depthFlags: SIMD4<UInt32>(config.showConfidence ? 1 : 0, 0, 0, 1),
                    miscFlags: SIMD4<UInt32>(
                        resolved.peakingColor,
                        effectiveLUTSize,
                        0,
                        resolved.simSpace == .p3D65 ? 1 : 0
                    ),
                    ycbcrScaleOffset: SIMD4<Float>(255.0, 0.0, 255.0, 128.0),
                    ycbcrChroma: SIMD4<Float>(255.0, 0.2126, 0.0722, 0.0),
                    chromaOffset: .zero,
                    overlayParams: SIMD4<Float>(zebraThresh, peakSens, elapsed, 5.0),
                    lutDomainMin: activeLUTDomainMin,
                    lutDomainMax: activeLUTDomainMax
                )
            }

            // Encode drawable pass (clears letterbox/pillarbox or empty frame to pure black).
            let rpd = MTLRenderPassDescriptor()
            rpd.colorAttachments[0].texture = drawableTex
            rpd.colorAttachments[0].loadAction = .clear
            rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rpd.colorAttachments[0].storeAction = .store

            guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else {
                return
            }
            enc.label = "Witness.VF.Display"

            if let tex0 = drawTex0, var uniforms = drawUniforms {
                let boundTex1 = drawTex1 ?? resources.dummyFloat2D
                let boundLUT3D = activeLUT3D ?? resources.dummyLUT3D
                let boundLUT1D = activeLUT1D ?? resources.dummyLUT1D
                let boundDepth = drawDepth ?? resources.dummyDepth
                let boundConf = drawConf ?? resources.dummyConf

                enc.setRenderPipelineState(resources.vfPipeline)
                enc.setCullMode(.none)
                enc.setViewport(
                    MTLViewport(
                        originX: 0,
                        originY: 0,
                        width: Double(drawableTex.width),
                        height: Double(drawableTex.height),
                        znear: 0,
                        zfar: 1
                    )
                )
                enc.setVertexBytes(&uniforms, length: MemoryLayout<VFUniforms>.stride, index: 0)
                enc.setFragmentBytes(&uniforms, length: MemoryLayout<VFUniforms>.stride, index: 0)
                enc.setFragmentTexture(tex0, index: 0)
                enc.setFragmentTexture(boundTex1, index: 1)
                enc.setFragmentTexture(boundLUT3D, index: 2)
                enc.setFragmentTexture(boundLUT1D, index: 3)
                enc.setFragmentTexture(boundDepth, index: 4)
                enc.setFragmentTexture(boundConf, index: 5)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                enc.endEncoding()

                // Optional ~18 Hz GPU scope accumulation pass on clean post-LUT pixels.
                if config.scope != .off,
                   resolved.scopeMode != 0,
                   let scopeBox = snap.scopeBox,
                   let scopePipeline = resources.scopePipeline,
                   (now - lastScopeTime) >= Self.scopeMinInterval {
                    scopeJob = encodeScopePass(
                        commandBuffer: commandBuffer,
                        resources: resources,
                        scopePipeline: scopePipeline,
                        baseUniforms: uniforms,
                        tex0: tex0,
                        tex1: boundTex1,
                        lut3D: boundLUT3D,
                        lut1D: boundLUT1D,
                        isPortrait: contentAspect < 1.0,
                        scope: config.scope,
                        scopeModeIndex: resolved.scopeMode,
                        scopeBox: scopeBox
                    )
                }
            } else {
                enc.endEncoding()
            }

            let retainedResources = retained
            let completedScopeJob = scopeJob
            let completedDepthSlot = acquiredDepthSlot
            let depthSlotLock = fallbackDepthSlotState

            commitLock.lock()
            let committed: Bool = {
                guard !isBackgroundedOrTornDown() else { return false }
                return AppForegroundGate.withForegroundCommit {
                    commandBuffer.present(drawable)
                    commandBuffer.addCompletedHandler { [weak self] cb in
                        withExtendedLifetime(retainedResources) {}
                        if let completedScopeJob {
                            if cb.status == .completed {
                                Self.publishScopeSnapshot(job: completedScopeJob)
                            }
                            completedScopeJob.releaseSlot()
                        }
                        if let completedDepthSlot {
                            let bit = UInt8(1 << completedDepthSlot)
                            depthSlotLock.withLock { $0.busyMask &= ~bit }
                        }
                        self?.releaseInFlightSlot()
                    }
                    commandBuffer.commit()
                    return true
                } ?? false
            }()
            commitLock.unlock()

            guard committed else {
                return
            }

            signaledByGPU = true
            if scopeJob != nil {
                lastScopeTime = now
            }

            if shouldFlushCache, let cache = textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }
    }

    private func releaseFallbackDepthSlot(_ slot: Int) {
        let bit = UInt8(1 << slot)
        fallbackDepthSlotState.withLock { $0.busyMask &= ~bit }
    }

    private func releaseInFlightSlot() {
        let retry = stateLock.withLock { s -> Bool in
            if s.inFlightCount > 0 {
                s.inFlightCount -= 1
            }
            guard s.needsRetryAfterInFlight,
                  s.inFlightCount < Self.maxInFlightFrames,
                  !s.isTornDown,
                  !s.isBackgrounded,
                  (!s.config.isPaused || s.needsClear),
                  s.isInWindow else {
                return false
            }
            s.needsRetryAfterInFlight = false
            return true
        }
        if retry {
            requestRender()
        }
    }

    private func beginRenderSnapshot() -> RenderSnapshot? {
        let (snapshot, changed) = stateLock.withLock { s -> (RenderSnapshot?, Bool) in
            s.pendingRender = false
            guard !s.isTornDown,
                  s.isInWindow,
                  !s.isBackgrounded,
                  (!s.config.isPaused || s.needsClear),
                  s.drawableSize.width >= 2.0,
                  s.drawableSize.height >= 2.0 else {
                return (nil, false)
            }
            let wasLive = s.hasLiveFrame
            let frame = s.config.isPaused ? nil : syncLiveFramePresence(&s)
            // Leave the drawable and any pending clear alone until the feed is ready.
            if case .holding = s.presence { return (nil, wasLive) }
            let resetAspect = s.resetAspect
            let resetScope = s.resetScopeThrottle
            let forceClear = s.needsClear
            s.resetAspect = false
            s.resetScopeThrottle = false
            s.needsClear = false
            let snapshot = RenderSnapshot(
                config: s.config,
                resolved: s.resolved,
                drawableSize: s.drawableSize,
                scopeBox: s.scopeBox,
                frameHub: s.frameHub,
                liveFrame: frame,
                resetAspect: resetAspect,
                resetScopeThrottle: resetScope,
                forceClear: forceClear
            )
            return (snapshot, wasLive != s.hasLiveFrame)
        }
        if changed {
            callbacksLock.withLock { $0.onLiveFramePresenceChange }?()
        }
        return snapshot
    }

    private func reportLiveAspectIfNeeded(_ aspect: CGFloat) {
        guard aspect.isFinite, aspect > 0.05, aspect < 20.0 else { return }
        if let prev = lastReportedLiveAspect, abs(aspect - prev) <= 0.01 {
            return
        }
        lastReportedLiveAspect = aspect
        callbacksLock.withLock { $0.onAspectChange }?(aspect)
    }

    // MARK: - Scope Pass

    private func encodeScopePass(
        commandBuffer: MTLCommandBuffer,
        resources: ViewfinderMetalResources,
        scopePipeline: MTLComputePipelineState,
        baseUniforms: VFUniforms,
        tex0: MTLTexture,
        tex1: MTLTexture,
        lut3D: MTLTexture,
        lut1D: MTLTexture,
        isPortrait: Bool,
        scope: Setup.Screen.Scope,
        scopeModeIndex: UInt32,
        scopeBox: ScopeDataBox
    ) -> ScopeJob? {
        guard let slot = acquireScopeSlot() else { return nil }
        var committedSlot = false
        defer {
            if !committedSlot {
                let bit = UInt8(1 << slot)
                scopeSlotState.withLock { $0.busyMask &= ~bit }
            }
        }

        let scopeW = isPortrait ? 128 : 256
        let scopeH = isPortrait ? 224 : 144
        guard let scopeTex = ensureScopeTexture(device: resources.device, width: scopeW, height: scopeH),
              let scopeBuf = ensureScopeBuffer(device: resources.device, slot: slot) else {
            return nil
        }

        var scopeUniforms = baseUniforms
        scopeUniforms.quadScale = SIMD4<Float>(1.0, 1.0, 0.0, 0.0)
        scopeUniforms.transformFlags.z = 1
        scopeUniforms.overlayFlags = .zero
        scopeUniforms.depthFlags = .zero

        let srpd = MTLRenderPassDescriptor()
        srpd.colorAttachments[0].texture = scopeTex
        srpd.colorAttachments[0].loadAction = .dontCare
        srpd.colorAttachments[0].storeAction = .store
        guard let rEnc = commandBuffer.makeRenderCommandEncoder(descriptor: srpd) else {
            return nil
        }
        rEnc.label = "Witness.VF.ScopeSource"
        rEnc.setRenderPipelineState(resources.vfPipeline)
        rEnc.setCullMode(.none)
        rEnc.setViewport(
            MTLViewport(originX: 0, originY: 0, width: Double(scopeW), height: Double(scopeH), znear: 0, zfar: 1)
        )
        rEnc.setVertexBytes(&scopeUniforms, length: MemoryLayout<VFUniforms>.stride, index: 0)
        rEnc.setFragmentBytes(&scopeUniforms, length: MemoryLayout<VFUniforms>.stride, index: 0)
        rEnc.setFragmentTexture(tex0, index: 0)
        rEnc.setFragmentTexture(tex1, index: 1)
        rEnc.setFragmentTexture(lut3D, index: 2)
        rEnc.setFragmentTexture(lut1D, index: 3)
        rEnc.setFragmentTexture(resources.dummyDepth, index: 4)
        rEnc.setFragmentTexture(resources.dummyConf, index: 5)
        rEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        rEnc.endEncoding()

        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            return nil
        }
        blit.label = "Witness.VF.ScopeClear"
        blit.fill(buffer: scopeBuf, range: 0..<Self.scopeBufferByteLength, value: 0)
        blit.endEncoding()

        guard let cEnc = commandBuffer.makeComputeCommandEncoder() else {
            return nil
        }
        cEnc.label = "Witness.VF.ScopeAccumulate"
        cEnc.setComputePipelineState(scopePipeline)
        cEnc.setTexture(scopeTex, index: 0)
        cEnc.setBuffer(scopeBuf, offset: 0, index: 0)
        var params = ScopeParams(dimsAndMode: SIMD4<UInt32>(UInt32(scopeW), UInt32(scopeH), scopeModeIndex, 0))
        cEnc.setBytes(&params, length: MemoryLayout<ScopeParams>.stride, index: 1)

        let tgSide = scopePipeline.maxTotalThreadsPerThreadgroup >= 256 ? 16 : 8
        let threadsPerGroup = MTLSize(width: tgSide, height: tgSide, depth: 1)
        let groups = MTLSize(
            width: (scopeW + tgSide - 1) / tgSide,
            height: (scopeH + tgSide - 1) / tgSide,
            depth: 1
        )
        cEnc.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
        cEnc.endEncoding()

        let version = Self.globalScopeVersion.withLock { v -> UInt64 in
            v &+= 1
            return v
        }
        committedSlot = true
        return ScopeJob(
            buffer: scopeBuf,
            mode: scope,
            modeIndex: scopeModeIndex,
            version: version,
            scopeBox: scopeBox,
            slot: slot,
            slotState: scopeSlotState
        )
    }

    private func acquireScopeSlot() -> Int? {
        scopeSlotState.withLock { st in
            let first = st.nextSlot & 1
            let second = first ^ 1
            let firstBit = UInt8(1 << first)
            if (st.busyMask & firstBit) == 0 {
                st.busyMask |= firstBit
                st.nextSlot = second
                return first
            }
            let secondBit = UInt8(1 << second)
            if (st.busyMask & secondBit) == 0 {
                st.busyMask |= secondBit
                st.nextSlot = first
                return second
            }
            return nil
        }
    }

    private static func publishScopeSnapshot(job: ScopeJob) {
        let base = job.buffer.contents().bindMemory(to: UInt32.self, capacity: scopeBufferUIntCount)
        let readPtr = UnsafePointer<UInt32>(base)

        var snap = ScopeSnapshot()
        snap.version = job.version
        snap.mode = job.mode

        var maxHist: UInt32 = 1
        var maxWave: UInt16 = 1

        switch job.modeIndex {
        case 1:
            snap.histR = copyHist(from: readPtr, offset: scopeOffsetHistR, maxOut: &maxHist)
            snap.histG = copyHist(from: readPtr, offset: scopeOffsetHistG, maxOut: &maxHist)
            snap.histB = copyHist(from: readPtr, offset: scopeOffsetHistB, maxOut: &maxHist)
            snap.histL = copyHist(from: readPtr, offset: scopeOffsetHistL, maxOut: &maxHist)
        case 2:
            snap.waveL = copyWave(from: readPtr, offset: scopeOffsetWaveL, maxOut: &maxWave)
            snap.histL = copyHist(from: readPtr, offset: scopeOffsetHistL, maxOut: &maxHist)
        case 3:
            snap.waveR = copyWave(from: readPtr, offset: scopeOffsetWaveR, maxOut: &maxWave)
            snap.waveG = copyWave(from: readPtr, offset: scopeOffsetWaveG, maxOut: &maxWave)
            snap.waveB = copyWave(from: readPtr, offset: scopeOffsetWaveB, maxOut: &maxWave)
        default:
            return
        }

        snap.maxHist = max(1, maxHist)
        snap.maxWave = max(1, maxWave)

        let shouldPush = job.slotState.withLock { st -> Bool in
            guard job.version > st.lastPublishedVersion else { return false }
            st.lastPublishedVersion = job.version
            return true
        }
        if shouldPush {
            job.scopeBox.push(snap)
        }
    }

    private static func copyHist(from base: UnsafePointer<UInt32>, offset: Int, maxOut: inout UInt32) -> [UInt32] {
        let src = base.advanced(by: offset)
        var out = [UInt32](repeating: 0, count: scopeBins)
        var localMax = maxOut
        out.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            for i in 0..<scopeBins {
                let v = src[i]
                d[i] = v
                if v > localMax { localMax = v }
            }
        }
        maxOut = localMax
        return out
    }

    private static func copyWave(from base: UnsafePointer<UInt32>, offset: Int, maxOut: inout UInt16) -> [UInt16] {
        let src = base.advanced(by: offset)
        var out = [UInt16](repeating: 0, count: scopeWaveCount)
        var localMax = maxOut
        let cap = UInt32(UInt16.max)
        out.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            for i in 0..<scopeWaveCount {
                let raw = src[i]
                let v = UInt16(raw > cap ? cap : raw)
                d[i] = v
                if v > localMax { localMax = v }
            }
        }
        maxOut = localMax
        return out
    }

    // MARK: - Reusable Texture / Buffer Allocation (renderQueue only)

    private func ensureTextureCache(device: MTLDevice) -> CVMetalTextureCache? {
        if let textureCache { return textureCache }
        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            vfLog.error("CVMetalTextureCacheCreate failed with status \(status)")
            return nil
        }
        textureCache = cache
        return cache
    }

    private func flushTextureCache(releaseTransientTextures: Bool) {
        lastWrappedFormat = 0
        lastWrappedWidth = 0
        lastWrappedHeight = 0
        if let textureCache {
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        if releaseTransientTextures {
            simTexture = nil
            scopeTexture = nil
            fallbackDepthTextures = [nil, nil]
            fallbackDepthScratch.removeAll(keepingCapacity: false)
        }
    }

    private func ensureSimTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        if let existing = simTexture, existing.width == width, existing.height == height {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.SimTex"
        simTexture = tex
        return tex
    }

    private func ensureScopeTexture(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        if let existing = scopeTexture, existing.width == width, existing.height == height {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.renderTarget, .shaderRead]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        tex.label = "Witness.VF.ScopeTex"
        scopeTexture = tex
        return tex
    }

    private func ensureScopeBuffer(device: MTLDevice, slot: Int) -> MTLBuffer? {
        if let existing = scopeBuffers[slot] {
            return existing
        }
        guard let buf = device.makeBuffer(length: Self.scopeBufferByteLength, options: .storageModeShared) else {
            return nil
        }
        buf.label = "Witness.VF.ScopeBuf.\(slot)"
        scopeBuffers[slot] = buf
        return buf
    }

    // MARK: - Custom .cube LUT Upload (renderQueue only)

    private func syncLUT(from hub: LiveFrameHub, space: ColorDescriptor.Space, device: MTLDevice) {
        let version = hub.currentLUT().1
        guard version != uploadedLUTVersion || space != uploadedLUTSpace else { return }
        uploadedLUTVersion = version
        uploadedLUTSpace = space
        let lut = hub.monitorLUT(for: space)

        activeLUT3D = nil
        activeLUT1D = nil
        activeLUTKind = 0
        activeLUTSize = 0
        activeLUTDomainMin = SIMD4<Float>(0, 0, 0, 0)
        activeLUTDomainMax = SIMD4<Float>(1, 1, 1, 0)

        guard let lut, lut.size >= 2, lut.rgb.count == lut.entryCount * 3 else { return }
        let halfWords = lut.rgba16Bytes()

        switch lut.kind {
        case .threeD:
            guard lut.size <= 65 else { return }
            let desc = MTLTextureDescriptor()
            desc.textureType = .type3D
            desc.pixelFormat = .rgba16Float
            desc.width = lut.size
            desc.height = lut.size
            desc.depth = lut.size
            desc.mipmapLevelCount = 1
            desc.usage = .shaderRead
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return }
            tex.label = "Witness.VF.LUT3D"
            let bytesPerRow = lut.size * 8
            let bytesPerImage = lut.size * lut.size * 8
            halfWords.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    tex.replace(
                        region: MTLRegionMake3D(0, 0, 0, lut.size, lut.size, lut.size),
                        mipmapLevel: 0,
                        slice: 0,
                        withBytes: base,
                        bytesPerRow: bytesPerRow,
                        bytesPerImage: bytesPerImage
                    )
                }
            }
            activeLUT3D = tex
            activeLUTKind = 2
            activeLUTSize = UInt32(lut.size)

        case .oneD:
            guard lut.size <= 4096 else { return }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: lut.size,
                height: 1,
                mipmapped: false
            )
            desc.usage = .shaderRead
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else { return }
            tex.label = "Witness.VF.LUT1D"
            let bytesPerRow = lut.size * 8
            halfWords.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    tex.replace(
                        region: MTLRegionMake2D(0, 0, lut.size, 1),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: bytesPerRow
                    )
                }
            }
            activeLUT1D = tex
            activeLUTKind = 1
            activeLUTSize = UInt32(lut.size)
        }

        activeLUTDomainMin = SIMD4<Float>(lut.domainMin.x, lut.domainMin.y, lut.domainMin.z, 0.0)
        activeLUTDomainMax = SIMD4<Float>(lut.domainMax.x, lut.domainMax.y, lut.domainMax.z, 0.0)
    }

    // MARK: - Zero-Copy CVPixelBuffer Wrapping (renderQueue only)

    private func wrapPixelBuffer(
        _ pb: CVPixelBuffer,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> WrappedImage? {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        switch fmt {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange:
            return wrapBiPlanar(pb, yFormat: .r8Unorm, cFormat: .rg8Unorm, isTenBit: false, cache: cache, retained: retained)

        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_Lossless_422YpCbCr10PackedBiPlanarVideoRange:
            return wrapBiPlanar(pb, yFormat: .r16Unorm, cFormat: .rg16Unorm, isTenBit: true, cache: cache, retained: retained)

        case kCVPixelFormatType_32BGRA,
             kCVPixelFormatType_Lossless_32BGRA:
            return wrapSinglePlane(pb, format: .bgra8Unorm, cache: cache, retained: retained)

        case kCVPixelFormatType_64RGBAHalf,
             kCVPixelFormatType_Lossless_64RGBAHalf:
            return wrapSinglePlane(pb, format: .rgba16Float, cache: cache, retained: retained)

        case kCVPixelFormatType_30RGBLEPackedWideGamut,
             kCVPixelFormatType_Lossless_30RGBLEPackedWideGamut:
            return wrapSinglePlane(pb, format: .bgr10_xr, cache: cache, retained: retained)

        default:
            if loggedUnsupportedFormats.insert(fmt).inserted {
                let fcc = ColorScience.fourCC(fmt)
                vfLog.warning("Unsupported live viewfinder pixel format: \(fcc, privacy: .public)")
            }
            return nil
        }
    }

    private func wrapBiPlanar(
        _ pb: CVPixelBuffer,
        yFormat: MTLPixelFormat,
        cFormat: MTLPixelFormat,
        isTenBit: Bool,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> WrappedImage? {
        guard CVPixelBufferGetPlaneCount(pb) >= 2 else { return nil }
        let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
        let cW = CVPixelBufferGetWidthOfPlane(pb, 1)
        let cH = CVPixelBufferGetHeightOfPlane(pb, 1)
        guard yW > 0, yH > 0, cW > 0, cH > 0 else { return nil }

        guard let yTex = makeCVTexture(from: pb, plane: 0, width: yW, height: yH, pixelFormat: yFormat, cache: cache, retained: retained),
              let cTex = makeCVTexture(from: pb, plane: 1, width: cW, height: cH, pixelFormat: cFormat, cache: cache, retained: retained) else {
            return nil
        }
        retained.items.append(pb)
        return WrappedImage(
            tex0: yTex,
            tex1: cTex,
            isBiPlanar: true,
            isTenBitYCbCr: isTenBit,
            lumaWidth: yW,
            lumaHeight: yH,
            chromaWidth: cW,
            chromaHeight: cH
        )
    }

    private func wrapSinglePlane(
        _ pb: CVPixelBuffer,
        format: MTLPixelFormat,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> WrappedImage? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0,
              let tex = makeCVTexture(from: pb, plane: 0, width: w, height: h, pixelFormat: format, cache: cache, retained: retained) else {
            return nil
        }
        retained.items.append(pb)
        return WrappedImage(
            tex0: tex,
            tex1: nil,
            isBiPlanar: false,
            isTenBitYCbCr: false,
            lumaWidth: w,
            lumaHeight: h,
            chromaWidth: w,
            chromaHeight: h
        )
    }

    private func wrapDepthBuffer(
        _ pb: CVPixelBuffer,
        device: MTLDevice,
        supportsFloat32Filter: Bool,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> (texture: MTLTexture, fallbackSlot: Int?)? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return nil }
        switch CVPixelBufferGetPixelFormatType(pb) {
        case kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_OneComponent16Half:
            if let tex = makeCVTexture(from: pb, plane: 0, width: w, height: h, pixelFormat: .r16Float, cache: cache, retained: retained) {
                retained.items.append(pb)
                return (tex, nil)
            }
            return uploadDepthAsHalf(pb, device: device, width: w, height: h, isFloat16: true, isDisparity: false, retained: retained)

        case kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_OneComponent32Float:
            if supportsFloat32Filter,
               let tex = makeCVTexture(from: pb, plane: 0, width: w, height: h, pixelFormat: .r32Float, cache: cache, retained: retained) {
                retained.items.append(pb)
                return (tex, nil)
            }
            // Fallback for non-IOSurface buffers or GPUs without r32Float filtering.
            return uploadDepthAsHalf(pb, device: device, width: w, height: h, isFloat16: false, isDisparity: false, retained: retained)

        case kCVPixelFormatType_DisparityFloat16:
            // Convert AVDepthData disparity (1/m) to metric depth (m) for the live overlay.
            return uploadDepthAsHalf(pb, device: device, width: w, height: h, isFloat16: true, isDisparity: true, retained: retained)

        case kCVPixelFormatType_DisparityFloat32:
            return uploadDepthAsHalf(pb, device: device, width: w, height: h, isFloat16: false, isDisparity: true, retained: retained)

        default:
            return nil
        }
    }

    private func uploadDepthAsHalf(
        _ pb: CVPixelBuffer,
        device: MTLDevice,
        width: Int,
        height: Int,
        isFloat16: Bool,
        isDisparity: Bool,
        retained: RetainedResources
    ) -> (texture: MTLTexture, fallbackSlot: Int?)? {
        guard width <= 2048, height <= 2048 else { return nil }
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let srcBPR = CVPixelBufferGetBytesPerRow(pb)
        let elemStride = isFloat16 ? MemoryLayout<UInt16>.stride : MemoryLayout<Float>.stride
        let alignMask = elemStride - 1
        guard srcBPR >= width * elemStride,
              (Int(bitPattern: base) & alignMask) == 0,
              (srcBPR & alignMask) == 0 else {
            return nil
        }

        let acquiredSlot: Int? = fallbackDepthSlotState.withLock { s in
            for offset in 0..<2 {
                let candidate = (s.nextSlot + offset) & 1
                let bit = UInt8(1 << candidate)
                if (s.busyMask & bit) == 0 {
                    s.busyMask |= bit
                    s.nextSlot = candidate ^ 1
                    return candidate
                }
            }
            return nil
        }
        guard let slot = acquiredSlot else { return nil }

        let tex: MTLTexture
        if let existing = fallbackDepthTextures[slot], existing.width == width, existing.height == height {
            tex = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r16Float,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = .shaderRead
            desc.storageMode = .shared
            guard let created = device.makeTexture(descriptor: desc) else {
                releaseFallbackDepthSlot(slot)
                return nil
            }
            created.label = "Witness.VF.DepthHalf.\(slot)"
            fallbackDepthTextures[slot] = created
            tex = created
        }

        let count = width * height
        if fallbackDepthScratch.count != count {
            fallbackDepthScratch = [UInt16](repeating: 0, count: count)
        }
        fallbackDepthScratch.withUnsafeMutableBufferPointer { dst in
            guard let d = dst.baseAddress else { return }
            if isFloat16 {
                for y in 0..<height {
                    let row = base.advanced(by: y * srcBPR).assumingMemoryBound(to: UInt16.self)
                    let outRow = d.advanced(by: y * width)
                    for x in 0..<width {
                        let raw = Float(Float16(bitPattern: row[x]))
                        let v: Float = isDisparity
                            ? ((raw.isFinite && raw > 0.001) ? (1.0 / raw) : 0.0)
                            : raw
                        outRow[x] = v.isFinite ? Float16(min(max(v, 0.0), 64.0)).bitPattern : 0
                    }
                }
            } else {
                for y in 0..<height {
                    let row = base.advanced(by: y * srcBPR).assumingMemoryBound(to: Float.self)
                    let outRow = d.advanced(by: y * width)
                    for x in 0..<width {
                        let raw = row[x]
                        let v: Float = isDisparity
                            ? ((raw.isFinite && raw > 0.001) ? (1.0 / raw) : 0.0)
                            : raw
                        outRow[x] = v.isFinite ? Float16(min(max(v, 0.0), 64.0)).bitPattern : 0
                    }
                }
            }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: d,
                bytesPerRow: width * 2
            )
        }
        retained.items.append(tex)
        return (tex, slot)
    }

    private func wrapConfidenceBuffer(
        _ pb: CVPixelBuffer,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> MTLTexture? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0,
              CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_OneComponent8,
              let tex = makeCVTexture(from: pb, plane: 0, width: w, height: h, pixelFormat: .r8Uint, cache: cache, retained: retained) else {
            return nil
        }
        retained.items.append(pb)
        return tex
    }

    private func makeCVTexture(
        from pb: CVPixelBuffer,
        plane: Int,
        width: Int,
        height: Int,
        pixelFormat: MTLPixelFormat,
        cache: CVMetalTextureCache,
        retained: RetainedResources
    ) -> MTLTexture? {
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            cache,
            pb,
            nil,
            pixelFormat,
            width,
            height,
            plane,
            &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        retained.items.append(cvTex)
        return mtlTex
    }

    // MARK: - Color, Matrix & Optics Helpers

    private static func matrixRows(_ m: simd_float3x3) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        (
            SIMD4<Float>(m.columns.0[0], m.columns.1[0], m.columns.2[0], 0.0),
            SIMD4<Float>(m.columns.0[1], m.columns.1[1], m.columns.2[1], 0.0),
            SIMD4<Float>(m.columns.0[2], m.columns.1[2], m.columns.2[2], 0.0)
        )
    }

    private static func bt709ToTargetRows(
        for space: ColorDescriptor.Space
    ) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        switch space {
        case .appleLog2:
            return bt709ToAWGRows
        case .appleLog, .hlgBT2020, .pqBT2020:
            return bt709ToBT2020Rows
        case .p3D65:
            return bt709ToP3Rows
        case .rec709, .linear:
            return identityRows
        }
    }

    private static func spaceIndex(_ space: ColorDescriptor.Space) -> UInt32 {
        switch space {
        case .appleLog: return 0
        case .appleLog2: return 1
        case .hlgBT2020: return 2
        case .pqBT2020: return 3
        case .p3D65: return 4
        case .rec709: return 5
        case .linear: return 6
        }
    }

    private static func ycbcrParameters(
        color: ColorDescriptor,
        wrapped: WrappedImage
    ) -> (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>) {
        guard wrapped.isBiPlanar else {
            return (
                SIMD4<Float>(255.0, 0.0, 255.0, 128.0),
                SIMD4<Float>(255.0, 0.2126, 0.0722, 0.0),
                .zero
            )
        }

        let isTV = (color.range == .tv)
        let scaleOffset: SIMD4<Float>
        let cRange: Float
        if wrapped.isTenBitYCbCr {
            let codeScale: Float = 65535.0 / 64.0
            if isTV {
                scaleOffset = SIMD4<Float>(codeScale, 64.0, 876.0, 512.0)
                cRange = 896.0
            } else {
                scaleOffset = SIMD4<Float>(codeScale, 0.0, 1023.0, 512.0)
                cRange = 1023.0
            }
        } else {
            if isTV {
                scaleOffset = SIMD4<Float>(255.0, 16.0, 219.0, 128.0)
                cRange = 224.0
            } else {
                scaleOffset = SIMD4<Float>(255.0, 0.0, 255.0, 128.0)
                cRange = 255.0
            }
        }

        let kr: Float
        let kb: Float
        switch color.matrix {
        case .bt601:
            kr = 0.299
            kb = 0.114
        case .bt2020:
            kr = 0.2627
            kb = 0.0593
        case .bt709, .rgb:
            kr = 0.2126
            kb = 0.0722
        }

        let horizSub = wrapped.chromaWidth < wrapped.lumaWidth
        let vertSub = wrapped.chromaHeight < wrapped.lumaHeight
        let offU: Float
        let offV: Float
        switch color.chromaSiting {
        case .left:
            offU = horizSub ? (0.5 / Float(max(wrapped.lumaWidth, 1))) : 0.0
            offV = 0.0
        case .topLeft:
            offU = horizSub ? (0.5 / Float(max(wrapped.lumaWidth, 1))) : 0.0
            offV = vertSub ? (0.5 / Float(max(wrapped.lumaHeight, 1))) : 0.0
        case .center, .none:
            offU = 0.0
            offV = 0.0
        }

        return (
            scaleOffset,
            SIMD4<Float>(cRange, kr, kb, 0.0),
            SIMD4<Float>(offU, offV, 0.0, 0.0)
        )
    }

    private static func resolveIsLandscape(drawableSize: CGSize, orientation: UIInterfaceOrientation) -> Bool {
        if drawableSize.width > drawableSize.height * 1.15 {
            return true
        }
        if drawableSize.height > drawableSize.width * 1.15 {
            return false
        }
        if orientation != .unknown {
            return orientation.isLandscape
        }
        return drawableSize.width >= drawableSize.height
    }

    /// Computes vertical FOV from a 36 mm full-frame-equivalent long edge.
    /// On 24 mm `wide`, 16:9 landscape yields ~73.7° H / ~45.8° V and 9:16 portrait yields ~45.8° H / ~73.7° V.
    private static func fovYRad(focalLengthMm: Float, aspect: Float) -> Float {
        let safeFocal = max(focalLengthMm, 8.0)
        let safeAspect = (aspect.isFinite && aspect > 0.05) ? aspect : (16.0 / 9.0)
        let halfLong: Float = 18.0 / safeFocal
        let tanHalfY: Float = safeAspect >= 1.0 ? (halfLong / safeAspect) : halfLong
        return min(max(2.0 * atanf(tanHalfY), 0.14), 2.15)
    }
}
