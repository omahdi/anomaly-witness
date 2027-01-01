import AVFoundation
import CoreAudioTypes
import CoreMedia
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Metal
import Photos
import QuickLookThumbnailing
import UIKit
import VideoToolbox
import os
import simd

/// Errors raised by `VideoDeveloper`, `WitnessVideoCompositor`, and `VideoExporter`.
enum VideoDeveloperError: LocalizedError, Equatable, Sendable {
    case metalUnavailable
    case unreadable
    case unsupportedPixelFormat(String)
    case unwritten(String?)
    case passthroughUnsupported
    case photosDenied
    case photosSaveFailed

    var errorDescription: String? {
        switch self {
        case .metalUnavailable:
            "Metal video processing is unavailable on this device."
        case .unreadable:
            "The video could not be read."
        case .unsupportedPixelFormat(let fourCC):
            "Unsupported video pixel format (\(fourCC))."
        case .unwritten(let detail):
            if let detail, !detail.isEmpty {
                "The exported video could not be written: \(detail)"
            } else {
                "The exported video could not be written."
            }
        case .passthroughUnsupported:
            "This video cannot be exported in HDR."
        case .photosDenied:
            "Allow adding to Photos in Settings."
        case .photosSaveFailed:
            "Photos could not save the exported video."
        }
    }
}

// MARK: - VideoDeveloper

/// GPU-accelerated color pipeline converting Apple Log, Apple Log 2 (AWG), HLG, PQ, P3-D65,
/// Rec.709, and Linear frames into upright Rec.709 SDR for playback, thumbnails, and export.
final class VideoDeveloper: @unchecked Sendable {
    static let shared = VideoDeveloper()

    /// Mirrors `dev_Uniforms` in `ColorPipeline.metal` (7 × 16 = 112 bytes).
    private struct DevUniforms {
        var srcRange: SIMD4<Float>
        var matrixAndDstY: SIMD4<Float>
        var dstAndLut: SIMD4<Float>
        var lutDomainMin: SIMD4<Float>
        var lutDomainMax: SIMD4<Float>
        var mode: SIMD4<UInt32>
        var layout: SIMD4<UInt32>
    }

    private enum DevFlags {
        static let dither8Bit: UInt32 = 1 << 0
        static let dst10Bit: UInt32 = 1 << 1
        static let dstFloat: UInt32 = 1 << 2
        static let linearSample: UInt32 = 1 << 3
        static let linearPriP3: UInt32 = 1 << 4
        static let linearPri2020: UInt32 = 1 << 5
    }

    private enum PixelLayout {
        case ycbcr(is10Bit: Bool, isFullRange: Bool, is422: Bool, isCompressed: Bool)
        case rgb(format: MTLPixelFormat, isFloat: Bool, isCompressed: Bool)

        var isYCbCr: Bool {
            if case .ycbcr = self { return true }
            return false
        }

        static func from(_ fmt: OSType) -> PixelLayout? {
            switch fmt {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
                .ycbcr(is10Bit: false, isFullRange: false, is422: false, isCompressed: false)
            case kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange:
                .ycbcr(is10Bit: false, isFullRange: false, is422: false, isCompressed: true)
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
                .ycbcr(is10Bit: false, isFullRange: true, is422: false, isCompressed: false)
            case kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange:
                .ycbcr(is10Bit: false, isFullRange: true, is422: false, isCompressed: true)
            case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
                .ycbcr(is10Bit: false, isFullRange: false, is422: true, isCompressed: false)
            case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
                .ycbcr(is10Bit: false, isFullRange: true, is422: true, isCompressed: false)
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
                .ycbcr(is10Bit: true, isFullRange: false, is422: false, isCompressed: false)
            case kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange:
                .ycbcr(is10Bit: true, isFullRange: false, is422: false, isCompressed: true)
            case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
                .ycbcr(is10Bit: true, isFullRange: true, is422: false, isCompressed: false)
            case kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange:
                .ycbcr(is10Bit: true, isFullRange: true, is422: false, isCompressed: true)
            case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
                .ycbcr(is10Bit: true, isFullRange: false, is422: true, isCompressed: false)
            case kCVPixelFormatType_Lossless_422YpCbCr10PackedBiPlanarVideoRange:
                .ycbcr(is10Bit: true, isFullRange: false, is422: true, isCompressed: true)
            case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
                .ycbcr(is10Bit: true, isFullRange: true, is422: true, isCompressed: false)
            case kCVPixelFormatType_32BGRA:
                .rgb(format: .bgra8Unorm, isFloat: false, isCompressed: false)
            case kCVPixelFormatType_Lossless_32BGRA:
                .rgb(format: .bgra8Unorm, isFloat: false, isCompressed: true)
            case kCVPixelFormatType_30RGBLEPackedWideGamut:
                .rgb(format: .bgr10_xr, isFloat: true, isCompressed: false)
            case kCVPixelFormatType_Lossless_30RGBLEPackedWideGamut:
                .rgb(format: .bgr10_xr, isFloat: true, isCompressed: true)
            case kCVPixelFormatType_64RGBAHalf:
                .rgb(format: .rgba16Float, isFloat: true, isCompressed: false)
            case kCVPixelFormatType_Lossless_64RGBAHalf:
                .rgb(format: .rgba16Float, isFloat: true, isCompressed: true)
            default:
                nil
            }
        }
    }

    private struct BoundPlane {
        let texture: MTLTexture
        let cvTexture: CVMetalTexture?
        let planeIndex: Int
        let needsCPUReadback: Bool
    }

    private struct CachedLUT {
        let lut: CubeLUT
        let texture: MTLTexture
    }

    private struct MetalState {
        let device: MTLDevice
        let queue: MTLCommandQueue
        let textureCache: CVMetalTextureCache
        let ycbcrToYCbCr: MTLComputePipelineState
        let ycbcrToBGRA: MTLComputePipelineState
        let rgbToYCbCr: MTLComputePipelineState
        let rgbToBGRA: MTLComputePipelineState
        let dummyLUT3D: MTLTexture
        let dummyLUT1D: MTLTexture
    }

    private static let periodicFlushInterval: UInt64 = 30
    private static let maxCachedLUTTextures = 4

    private let metal: MetalState?
    private let cacheLock = NSLock()
    private var framesSinceFlush: UInt64 = 0
    private let lutLock = NSLock()
    private var cachedLUTs: [CachedLUT] = []
    private let thumbnailCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    var device: MTLDevice? { metal?.device }
    var isAvailable: Bool { metal != nil }

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let device else {
            AppLogger.error("color", "MTLCreateSystemDefaultDevice returned nil")
            self.metal = nil
            return
        }
        guard let queue = device.makeCommandQueue() else {
            AppLogger.error("color", "Failed to create Metal command queue")
            self.metal = nil
            return
        }
        queue.label = "anomaly.witness.video-developer"

        var cache: CVMetalTextureCache?
        let cacheAttrs: [CFString: Any] = [kCVMetalTextureCacheMaximumTextureAgeKey: 1.0]
        let status = CVMetalTextureCacheCreate(nil, cacheAttrs as CFDictionary, device, nil, &cache)
        guard status == kCVReturnSuccess, let cache else {
            AppLogger.error("color", "CVMetalTextureCacheCreate failed (\(status))")
            self.metal = nil
            return
        }

        guard let library = Self.loadLibrary(device: device) else {
            AppLogger.error("color", "Failed to locate ColorPipeline Metal library")
            self.metal = nil
            return
        }

        do {
            let yy = try Self.makePipeline(device: device, library: library, name: "dev_develop_ycbcr_to_ycbcr")
            let yb = try Self.makePipeline(device: device, library: library, name: "dev_develop_ycbcr_to_bgra")
            let ry = try Self.makePipeline(device: device, library: library, name: "dev_develop_rgb_to_ycbcr")
            let rb = try Self.makePipeline(device: device, library: library, name: "dev_develop_rgb_to_bgra")
            guard let dummy3D = Self.makeDummyLUT3D(device: device),
                  let dummy1D = Self.makeDummyLUT1D(device: device) else {
                AppLogger.error("color", "Failed to allocate dummy LUT textures")
                self.metal = nil
                return
            }
            self.metal = MetalState(
                device: device,
                queue: queue,
                textureCache: cache,
                ycbcrToYCbCr: yy,
                ycbcrToBGRA: yb,
                rgbToYCbCr: ry,
                rgbToBGRA: rb,
                dummyLUT3D: dummy3D,
                dummyLUT1D: dummy1D
            )
        } catch {
            AppLogger.error("color", "Failed to build ColorPipeline compute states: \(error.localizedDescription)")
            self.metal = nil
        }
    }

    /// Flushes unused textures from the underlying `CVMetalTextureCache`.
    func flushCache() {
        guard let metal else { return }
        cacheLock.lock()
        framesSinceFlush = 0
        CVMetalTextureCacheFlush(metal.textureCache, 0)
        cacheLock.unlock()
    }

    // MARK: - Compositions

    /// Builds an `AVVideoComposition` for playback of a `VideoStreamRef`, or `nil` when native
    /// playback should run untouched (plain Rec.709 with `.rec709`/`.raw` and no missing rotation).
    func makePlaybackComposition(
        for video: VideoStreamRef,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT? = nil
    ) async -> AVVideoComposition? {
        guard isAvailable else { return nil }
        let asset = AVURLAsset(url: video.url)
        let fallbackRotation: Int? = (video.rotationInFile == nil) ? video.rotation : nil
        do {
            return try await buildComposition(
                asset: asset,
                colorHint: video.colorSpace,
                look: look,
                lut: lut,
                force: false,
                fallbackRotation: fallbackRotation
            )
        } catch {
            AppLogger.warn("color", "Playback composition failed for \(video.url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    /// Builds an `AVVideoComposition` developing `asset`'s primary video track into upright Rec.709 SDR.
    /// Returns `nil` when `asset` is plain Rec.709, `look` requires no transform, and `force == false`.
    func makeComposition(
        asset: AVAsset,
        colorHint: ColorDescriptor.Space?,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT? = nil,
        force: Bool = false,
        fallbackRotation: Int? = nil
    ) async throws -> AVVideoComposition? {
        try await buildComposition(
            asset: asset,
            colorHint: colorHint,
            look: look,
            lut: lut,
            force: force,
            fallbackRotation: fallbackRotation
        )
    }

    /// Reads legacy v1 `rotation` from a sibling `take/info.json` when `rotation_in_file` is absent.
    static func resolveFallbackRotation(forVideoURL videoURL: URL) -> Int? {
        let parent = videoURL.deletingLastPathComponent()
        guard parent.lastPathComponent == "take" else { return nil }
        let role = videoURL.deletingPathExtension().lastPathComponent
        guard let takeInfo = SafeJSON.readDictionary(from: parent.appending(path: "info.json")),
              let cameras = takeInfo["cameras"] as? [String: [String: Any]],
              let camDict = cameras[role] else {
            return nil
        }
        guard (camDict["rotation_in_file"] as? NSNumber) == nil else { return nil }
        return (camDict["rotation"] as? NSNumber)?.intValue
    }

    private func buildComposition(
        asset: AVAsset,
        colorHint: ColorDescriptor.Space?,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT?,
        force: Bool,
        fallbackRotation: Int?
    ) async throws -> AVVideoComposition? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoDeveloperError.unreadable
        }
        let (size, preferredTransform, beat, nominalRate, formats, range) = try await track.load(
            .naturalSize,
            .preferredTransform,
            .minFrameDuration,
            .nominalFrameRate,
            .formatDescriptions,
            .timeRange
        )
        let rawW = abs(size.width).rounded()
        let rawH = abs(size.height).rounded()
        guard rawW >= 1, rawH >= 1 else {
            throw VideoDeveloperError.unreadable
        }

        let space = Self.resolveTrackSpace(formatDescription: formats.first, hint: colorHint)
        let validLUT = (look == .customLUT) ? lut.flatMap { Self.isValidLUT($0) ? $0 : nil } : nil
        let effectiveLook: Setup.Screen.PreviewLook = (look == .customLUT && validLUT == nil) ? .rec709 : look

        let fileIsIdentity = Self.isIdentityRotation(preferredTransform)
        let fileTurn = Self.rotationDegrees(from: preferredTransform)
        let turn: Int
        let needsFallbackRotation: Bool
        if let fallbackRotation, fileIsIdentity {
            let normalized = Self.normalizeRotation(fallbackRotation)
            turn = normalized
            needsFallbackRotation = normalized != 0
        } else {
            turn = fileTurn
            needsFallbackRotation = false
        }

        let needsColorTransform = space != .rec709
        let needsLookTransform = effectiveLook == .agx || effectiveLook == .agxPunchy || effectiveLook == .customLUT
        guard force || needsColorTransform || needsLookTransform || needsFallbackRotation else {
            return nil
        }
        guard isAvailable else {
            throw VideoDeveloperError.metalUnavailable
        }

        // Fix v1's 240 fps bug (1/240 = 0.004167s; v1 rejected <= 0.004s which broke jittery 240+ fps).
        let frameDuration: CMTime
        if beat.isNumeric && beat.seconds >= 0.0005 && beat.seconds <= 1.0 {
            frameDuration = beat
        } else if nominalRate.isFinite && nominalRate > 0 {
            frameDuration = ClockSync.frameDuration(forFPS: Double(nominalRate))
        } else {
            frameDuration = CMTime(value: 1, timescale: 30)
        }

        let assetDuration = try await asset.load(.duration)
        let endTime: CMTime = {
            if range.end.isNumeric && assetDuration.isNumeric {
                return CMTimeMaximum(range.end, assetDuration)
            }
            if range.end.isNumeric { return range.end }
            if assetDuration.isNumeric { return assetDuration }
            return frameDuration
        }()
        let safeEnd = CMTimeCompare(endTime, .zero) > 0 ? endTime : frameDuration

        let instructionHint: ColorDescriptor.Space? = (space == .rec709) ? colorHint : space
        let instruction = WitnessDevelopInstruction(
            timeRange: CMTimeRange(start: .zero, end: safeEnd),
            trackID: track.trackID,
            rotationDeg: turn,
            colorHint: instructionHint,
            look: effectiveLook,
            lut: validLUT
        )

        var config = AVVideoComposition.Configuration()
        config.customVideoCompositorClass = WitnessVideoCompositor.self
        config.instructions = [instruction]
        config.renderSize = (turn % 180 == 0)
            ? CGSize(width: rawW, height: rawH)
            : CGSize(width: rawH, height: rawW)
        config.frameDuration = frameDuration
        config.sourceTrackIDForFrameTiming = track.trackID
        // Intentionally leave colorPrimaries, colorTransferFunction, and colorYCbCrMatrix nil (6e7ec2f):
        // setting them to Rec.709 causes AVFoundation to rewrite HLG/Log source tags without converting
        // pixel values. `develop(source:into:...)` strips attachments and tags every output buffer Rec.709.
        config.colorPrimaries = nil
        config.colorTransferFunction = nil
        config.colorYCbCrMatrix = nil
        return AVVideoComposition(configuration: config)
    }

    // MARK: - Thumbnails

    /// Loads an upright SDR thumbnail for a recording bundle's primary video (developed via
    /// `VideoDeveloper` for Log/HLG/PQ/P3), falling back to HDRI preview, clean plate, or scan keyframe.
    func loadThumbnail(for bundle: RecordingBundle, maxSize: CGFloat) async -> UIImage? {
        guard !AppForegroundGate.isBackgrounded else { return nil }
        let clampedMax = max(32, maxSize.isFinite ? maxSize : 240)
        let maxPx = Int(clampedMax.rounded())
        let fm = FileManager.default

        if let videoURL = Self.resolvePrimaryVideoURL(for: bundle, fileManager: fm) {
            let fallbackRotation = Self.resolveFallbackRotation(forVideoURL: videoURL)
            let rotTag = fallbackRotation.map { "|r\($0)" } ?? ""
            let key = Self.thumbnailCacheKey(url: videoURL, maxPx: maxPx, tag: bundle.primaryColorSpace.rawValue + rotTag)
            if let cached = thumbnailCache.object(forKey: key) {
                return cached
            }
            if let image = await generateVideoThumbnail(
                url: videoURL,
                colorHint: bundle.primaryColorSpace,
                fallbackDuration: bundle.durationSeconds,
                maxSize: clampedMax,
                fallbackRotation: fallbackRotation
            ) {
                storeThumbnail(image, forKey: key)
                return image
            }
            if Task.isCancelled || AppForegroundGate.isBackgrounded { return nil }
        }

        if let stillURL = Self.resolveFallbackStillURL(for: bundle, fileManager: fm) {
            let key = Self.thumbnailCacheKey(url: stillURL, maxPx: maxPx, tag: "still")
            if let cached = thumbnailCache.object(forKey: key) {
                return cached
            }
            if let image = Self.loadDownsampledImage(at: stillURL, maxPixelSize: maxPx) {
                storeThumbnail(image, forKey: key)
                return image
            }
        }

        // Room and Object scans have no picture of their own, so draw one from the finished model.
        guard !Task.isCancelled, !AppForegroundGate.isBackgrounded,
              let modelURL = Self.resolveModelURL(for: bundle, fileManager: fm) else { return nil }
        let key = Self.thumbnailCacheKey(url: modelURL, maxPx: maxPx, tag: "model")
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        guard let image = await Self.generateModelThumbnail(url: modelURL, maxPixelSize: maxPx) else { return nil }
        storeThumbnail(image, forKey: key)
        return image
    }

    private static func resolveModelURL(for bundle: RecordingBundle, fileManager fm: FileManager) -> URL? {
        ["scan/roomplan/room.usdz", "scan/roomplan/room_parametric.usdz", "scan/object/object.usdz", "scan/room.usdz"]
            .map { bundle.url.appending(path: $0) }
            .first { fm.fileExists(atPath: $0.path) }
    }

    private static func generateModelThumbnail(url: URL, maxPixelSize: Int) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: maxPixelSize, height: maxPixelSize),
            scale: 1,
            representationTypes: .thumbnail
        )
        do {
            return try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
        } catch {
            AppLogger.debug("color", "Model thumbnail failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private func generateVideoThumbnail(
        url: URL,
        colorHint: ColorDescriptor.Space,
        fallbackDuration: Double,
        maxSize: CGFloat,
        fallbackRotation: Int? = nil
    ) async -> UIImage? {
        guard !AppForegroundGate.isBackgrounded else { return nil }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: maxSize, height: maxSize)
        generator.appliesPreferredTrackTransform = true
        generator.dynamicRangePolicy = .forceSDR

        if isAvailable,
           let comp = try? await makeComposition(
               asset: asset,
               colorHint: colorHint,
               look: .rec709,
               fallbackRotation: fallbackRotation
           ) {
            generator.videoComposition = comp
        }
        guard !AppForegroundGate.isBackgrounded, !Task.isCancelled else { return nil }

        let loadedSeconds = (try? await asset.load(.duration))?.seconds
        guard !AppForegroundGate.isBackgrounded, !Task.isCancelled else { return nil }
        let duration = (loadedSeconds.flatMap { $0.isFinite && $0 > 0 ? $0 : nil })
            ?? (fallbackDuration.isFinite && fallbackDuration > 0 ? fallbackDuration : 0)
        let sampleSeconds = duration > 0 ? min(1.0, duration * 0.5) : 0.0
        let primaryTime = CMTime(seconds: sampleSeconds, preferredTimescale: 600)

        nonisolated(unsafe) let generatorForCancel = generator
        do {
            let cgImage = try await withTaskCancellationHandler {
                do {
                    return try await generator.image(at: primaryTime).image
                } catch {
                    guard !Task.isCancelled, !AppForegroundGate.isBackgrounded, sampleSeconds > 0 else { throw error }
                    return try await generator.image(at: .zero).image
                }
            } onCancel: {
                generatorForCancel.cancelAllCGImageGeneration()
            }
            return UIImage(cgImage: cgImage)
        } catch is CancellationError {
            return nil
        } catch {
            AppLogger.debug("color", "Thumbnail generation failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private func storeThumbnail(_ image: UIImage, forKey key: NSString) {
        let w = Int((image.size.width * image.scale).rounded())
        let h = Int((image.size.height * image.scale).rounded())
        let cost = max(1, w * h * 4)
        thumbnailCache.setObject(image, forKey: key, cost: cost)
    }

    private static func thumbnailCacheKey(url: URL, maxPx: Int, tag: String) -> NSString {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let mtime = values?.contentModificationDate?.timeIntervalSince1970.bitPattern ?? 0
        let size = values?.fileSize ?? 0
        return "\(url.standardizedFileURL.path)|\(mtime)|\(size)|\(maxPx)|\(tag)" as NSString
    }

    private static func resolvePrimaryVideoURL(for bundle: RecordingBundle, fileManager fm: FileManager) -> URL? {
        if let primary = bundle.primaryVideoURL, fm.fileExists(atPath: primary.path) {
            return primary
        }
        guard bundle.hasVideo else { return nil }
        for rel in ["take/back.mov", "take/face.mov", "take/room.mov", "scan/room.mov"] {
            let candidate = bundle.url.appending(path: rel)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    private static func resolveFallbackStillURL(for bundle: RecordingBundle, fileManager fm: FileManager) -> URL? {
        let hdriPreview = bundle.url.appending(path: "hdri/env_preview.png")
        if fm.fileExists(atPath: hdriPreview.path) {
            return hdriPreview
        }

        let platesDir = bundle.url.appending(path: "plates", directoryHint: .isDirectory)
        if let plate = firstMatchingFile(in: platesDir, fileManager: fm, where: { name in
            let lower = name.lowercased()
            return lower.hasPrefix("clean_plate_") && lower.hasSuffix(".png")
        }) {
            return plate
        }

        let keyframesDir = bundle.url.appending(path: "scan/keyframes", directoryHint: .isDirectory)
        if let jpg = firstMatchingFile(in: keyframesDir, fileManager: fm, where: { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
        }) {
            return jpg
        }
        if let png = firstMatchingFile(in: keyframesDir, fileManager: fm, where: { name in
            name.lowercased().hasSuffix(".png")
        }) {
            return png
        }

        if let chart = firstMatchingFile(in: platesDir, fileManager: fm, where: { name in
            let lower = name.lowercased()
            return lower.hasPrefix("chart_") && (lower.hasSuffix(".png") || lower.hasSuffix(".jpg") || lower.hasSuffix(".heic"))
        }) {
            return chart
        }

        let objectImagesDir = bundle.url.appending(path: "scan/object/images", directoryHint: .isDirectory)
        return firstMatchingFile(in: objectImagesDir, fileManager: fm, where: { name in
            let lower = name.lowercased()
            return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") || lower.hasSuffix(".heic") || lower.hasSuffix(".png")
        })
    }

    private static func firstMatchingFile(
        in dir: URL,
        fileManager fm: FileManager,
        where predicate: (String) -> Bool
    ) -> URL? {
        guard let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return entries
            .filter { url in
                guard predicate(url.lastPathComponent) else { return false }
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? true
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .first
    }

    private static func loadDownsampledImage(at url: URL, maxPixelSize: Int) -> UIImage? {
        let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize),
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    // MARK: - Single-Frame GPU Development

    /// Develops `source` into `destination` on the GPU, applying clockwise `rotationDeg` (0/90/180/270)
    /// and `look` (with optional `lut`), stripping all prior attachments on `destination`, and tagging
    /// it `ITU_R_709_2` primaries/transfer/matrix.
    func develop(
        source: CVPixelBuffer,
        into destination: CVPixelBuffer,
        rotationDeg: Int,
        colorHint: ColorDescriptor.Space?,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT?,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard !AppForegroundGate.isBackgrounded, let metal else {
            completion(false)
            return
        }

        let srcFmt = CVPixelBufferGetPixelFormatType(source)
        let dstFmt = CVPixelBufferGetPixelFormatType(destination)
        guard let srcLayout = PixelLayout.from(srcFmt),
              let dstLayout = PixelLayout.from(dstFmt) else {
            AppLogger.warn(
                "color",
                "Unsupported pixel format pair \(ColorScience.fourCC(srcFmt)) -> \(ColorScience.fourCC(dstFmt))"
            )
            completion(false)
            return
        }

        let srcPlanes = bindPlanes(of: source, layout: srcLayout, write: false, metal: metal)
        let dstPlanes = bindPlanes(of: destination, layout: dstLayout, write: true, metal: metal)
        guard let srcPlanes, let dstPlanes else {
            completion(false)
            return
        }

        let effectiveHint: ColorDescriptor.Space? = (colorHint == .rec709) ? nil : colorHint
        let descriptor = ColorDescriptor.inspect(pixelBuffer: source, hint: effectiveHint)
        let turn = Self.normalizeRotation(rotationDeg)
        let quarterTurns = UInt32((turn / 90) & 3)

        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let dstW = CVPixelBufferGetWidth(destination)
        let dstH = CVPixelBufferGetHeight(destination)
        guard srcW > 0, srcH > 0, dstW > 0, dstH > 0 else {
            completion(false)
            return
        }
        let rotatedSrcW = (quarterTurns & 1 == 0) ? srcW : srcH
        let rotatedSrcH = (quarterTurns & 1 == 0) ? srcH : srcW
        let needsLinearSample = (rotatedSrcW != dstW) || (rotatedSrcH != dstH)

        var activeLUTKind: UInt32 = 0
        var activeLUTSize: Float = 2
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var lut3DTex = metal.dummyLUT3D
        var lut1DTex = metal.dummyLUT1D
        var effectiveLook = look

        if look == .customLUT {
            if let lut, Self.isValidLUT(lut), let tex = texture(for: lut, device: metal.device) {
                activeLUTSize = Float(lut.size)
                domainMin = lut.domainMin
                domainMax = lut.domainMax
                if lut.kind == .threeD {
                    activeLUTKind = 2
                    lut3DTex = tex
                } else {
                    activeLUTKind = 1
                    lut1DTex = tex
                }
            } else {
                effectiveLook = .rec709
            }
        }

        var uniforms = Self.makeUniforms(
            descriptor: descriptor,
            srcLayout: srcLayout,
            dstLayout: dstLayout,
            quarterTurns: quarterTurns,
            look: effectiveLook,
            lutKind: activeLUTKind,
            lutSize: activeLUTSize,
            domainMin: domainMin,
            domainMax: domainMax,
            linearSample: needsLinearSample
        )

        guard !AppForegroundGate.isBackgrounded,
              let commandBuffer = metal.queue.makeCommandBuffer(),
              let encoder = commandBuffer.makeComputeCommandEncoder() else {
            completion(false)
            return
        }

        let pipeline: MTLComputePipelineState
        let gridW: Int
        let gridH: Int

        switch (srcLayout, dstLayout) {
        case (.ycbcr, .ycbcr(_, _, let dstIs422, _)):
            pipeline = metal.ycbcrToYCbCr
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(srcPlanes[0].texture, index: 0)
            encoder.setTexture(srcPlanes[1].texture, index: 1)
            encoder.setTexture(dstPlanes[0].texture, index: 2)
            encoder.setTexture(dstPlanes[1].texture, index: 3)
            encoder.setTexture(lut3DTex, index: 4)
            encoder.setTexture(lut1DTex, index: 5)
            let rows = dstIs422 ? 1 : 2
            gridW = max(dstPlanes[1].texture.width, (dstPlanes[0].texture.width + 1) / 2)
            gridH = max(dstPlanes[1].texture.height, (dstPlanes[0].texture.height + rows - 1) / rows)

        case (.ycbcr, .rgb):
            pipeline = metal.ycbcrToBGRA
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(srcPlanes[0].texture, index: 0)
            encoder.setTexture(srcPlanes[1].texture, index: 1)
            encoder.setTexture(dstPlanes[0].texture, index: 2)
            encoder.setTexture(lut3DTex, index: 3)
            encoder.setTexture(lut1DTex, index: 4)
            gridW = dstPlanes[0].texture.width
            gridH = dstPlanes[0].texture.height

        case (.rgb, .ycbcr(_, _, let dstIs422, _)):
            pipeline = metal.rgbToYCbCr
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(srcPlanes[0].texture, index: 0)
            encoder.setTexture(dstPlanes[0].texture, index: 1)
            encoder.setTexture(dstPlanes[1].texture, index: 2)
            encoder.setTexture(lut3DTex, index: 3)
            encoder.setTexture(lut1DTex, index: 4)
            let rows = dstIs422 ? 1 : 2
            gridW = max(dstPlanes[1].texture.width, (dstPlanes[0].texture.width + 1) / 2)
            gridH = max(dstPlanes[1].texture.height, (dstPlanes[0].texture.height + rows - 1) / rows)

        case (.rgb, .rgb):
            pipeline = metal.rgbToBGRA
            encoder.setComputePipelineState(pipeline)
            encoder.setTexture(srcPlanes[0].texture, index: 0)
            encoder.setTexture(dstPlanes[0].texture, index: 1)
            encoder.setTexture(lut3DTex, index: 2)
            encoder.setTexture(lut1DTex, index: 3)
            gridW = dstPlanes[0].texture.width
            gridH = dstPlanes[0].texture.height
        }

        encoder.setBytes(&uniforms, length: MemoryLayout<DevUniforms>.stride, index: 0)

        let execW = max(1, pipeline.threadExecutionWidth)
        let maxThreads = max(1, pipeline.maxTotalThreadsPerThreadgroup)
        let tgW = min(execW, maxThreads)
        let tgH = max(1, min(16, maxThreads / tgW))
        let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
        let threadgroups = MTLSize(
            width: (gridW + tgW - 1) / tgW,
            height: (gridH + tgH - 1) / tgH,
            depth: 1
        )
        encoder.dispatchThreadgroups(threadgroups, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()

        // Strip all HDR/Log/Dolby Vision attachments and tag output as ITU-R BT.709 SDR.
        Self.tagRec709(destination)

        let needsReadback = dstPlanes.contains(where: \.needsCPUReadback)
        nonisolated(unsafe) let retainedSource = source
        nonisolated(unsafe) let retainedDest = destination
        nonisolated(unsafe) let retainedSrcPlanes = srcPlanes
        nonisolated(unsafe) let retainedDstPlanes = dstPlanes
        nonisolated(unsafe) let retainedLUT3D = lut3DTex
        nonisolated(unsafe) let retainedLUT1D = lut1DTex

        let committed = AppForegroundGate.withForegroundCommit { () -> Bool in
            commandBuffer.addCompletedHandler { cb in
                let ok = cb.status == .completed
                if !ok, let err = cb.error {
                    AppLogger.warn("color", "Metal develop command buffer failed: \(err.localizedDescription)")
                }
                if ok && needsReadback {
                    Self.copyTexturesToCPU(planes: retainedDstPlanes, into: retainedDest)
                }
                withExtendedLifetime((retainedSource, retainedDest, retainedSrcPlanes, retainedDstPlanes, retainedLUT3D, retainedLUT1D)) {
                    completion(ok)
                }
            }
            commandBuffer.commit()
            return true
        }
        guard committed == true else {
            completion(false)
            return
        }

        cacheLock.lock()
        framesSinceFlush &+= 1
        if framesSinceFlush >= Self.periodicFlushInterval {
            framesSinceFlush = 0
            CVMetalTextureCacheFlush(metal.textureCache, 0)
        }
        cacheLock.unlock()
    }

    static func tagRec709(_ pixelBuffer: CVPixelBuffer) {
        CVBufferRemoveAllAttachments(pixelBuffer)
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
    }

    // MARK: - Texture Binding & LUT Cache

    private func bindPlanes(
        of pixelBuffer: CVPixelBuffer,
        layout: PixelLayout,
        write: Bool,
        metal: MetalState
    ) -> [BoundPlane]? {
        switch layout {
        case .ycbcr(let is10Bit, _, _, let isCompressed):
            let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
            let cFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm
            let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let cW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let cH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            guard let y = bindSinglePlane(pixelBuffer, plane: 0, width: yW, height: yH, format: yFmt, write: write, isPlanar: true, isCompressed: isCompressed, metal: metal),
                  let c = bindSinglePlane(pixelBuffer, plane: 1, width: cW, height: cH, format: cFmt, write: write, isPlanar: true, isCompressed: isCompressed, metal: metal) else {
                return nil
            }
            return [y, c]

        case .rgb(let format, _, let isCompressed):
            let w = CVPixelBufferGetWidth(pixelBuffer)
            let h = CVPixelBufferGetHeight(pixelBuffer)
            guard let p = bindSinglePlane(pixelBuffer, plane: 0, width: w, height: h, format: format, write: write, isPlanar: false, isCompressed: isCompressed, metal: metal) else {
                return nil
            }
            return [p]
        }
    }

    private func bindSinglePlane(
        _ pixelBuffer: CVPixelBuffer,
        plane: Int,
        width: Int,
        height: Int,
        format: MTLPixelFormat,
        write: Bool,
        isPlanar: Bool,
        isCompressed: Bool,
        metal: MetalState
    ) -> BoundPlane? {
        guard width > 0, height > 0 else { return nil }
        let usage: MTLTextureUsage = write ? .shaderWrite : .shaderRead
        let attrs: [CFString: Any] = [kCVMetalTextureUsage: usage.rawValue]

        var cvTex: CVMetalTexture?
        cacheLock.lock()
        let ret = CVMetalTextureCacheCreateTextureFromImage(
            nil,
            metal.textureCache,
            pixelBuffer,
            attrs as CFDictionary,
            format,
            width,
            height,
            plane,
            &cvTex
        )
        cacheLock.unlock()

        if ret == kCVReturnSuccess, let cvTex, let mtlTex = CVMetalTextureGetTexture(cvTex) {
            return BoundPlane(texture: mtlTex, cvTexture: cvTex, planeIndex: plane, needsCPUReadback: false)
        }

        // Fallback for non-IOSurface CPU-allocated CVPixelBuffers (e.g. unit tests or synthetic frames).
        guard !isCompressed, CVPixelBufferGetIOSurface(pixelBuffer) == nil else {
            AppLogger.warn("color", "CVMetalTextureCacheCreateTextureFromImage failed (\(ret)) plane=\(plane) fmt=\(format.rawValue) write=\(write)")
            return nil
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = usage
        desc.storageMode = .shared
        guard let tex = metal.device.makeTexture(descriptor: desc) else { return nil }

        if !write {
            guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
            let base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, plane) : CVPixelBufferGetBaseAddress(pixelBuffer)
            let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, plane) : CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard let base, bpr > 0 else { return nil }
            tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: base, bytesPerRow: bpr)
        }
        return BoundPlane(texture: tex, cvTexture: nil, planeIndex: plane, needsCPUReadback: write)
    }

    private static func copyTexturesToCPU(planes: [BoundPlane], into pixelBuffer: CVPixelBuffer) {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        let isPlanar = CVPixelBufferIsPlanar(pixelBuffer)
        for p in planes where p.needsCPUReadback {
            let base = isPlanar ? CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, p.planeIndex) : CVPixelBufferGetBaseAddress(pixelBuffer)
            let bpr = isPlanar ? CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, p.planeIndex) : CVPixelBufferGetBytesPerRow(pixelBuffer)
            guard let base, bpr > 0 else { continue }
            p.texture.getBytes(
                base,
                bytesPerRow: bpr,
                from: MTLRegionMake2D(0, 0, p.texture.width, p.texture.height),
                mipmapLevel: 0
            )
        }
    }

    private func texture(for lut: CubeLUT, device: MTLDevice) -> MTLTexture? {
        lutLock.lock()
        if let idx = cachedLUTs.firstIndex(where: { Self.sameLUTTable($0.lut, lut) }) {
            let hit = cachedLUTs.remove(at: idx)
            cachedLUTs.append(hit)
            lutLock.unlock()
            return hit.texture
        }
        lutLock.unlock()

        guard let uploaded = Self.uploadLUT(lut, device: device) else { return nil }

        lutLock.lock()
        if let idx = cachedLUTs.firstIndex(where: { Self.sameLUTTable($0.lut, lut) }) {
            let existing = cachedLUTs.remove(at: idx)
            cachedLUTs.append(existing)
            lutLock.unlock()
            return existing.texture
        }
        cachedLUTs.append(CachedLUT(lut: lut, texture: uploaded))
        if cachedLUTs.count > Self.maxCachedLUTTextures {
            cachedLUTs.removeFirst(cachedLUTs.count - Self.maxCachedLUTTextures)
        }
        lutLock.unlock()
        return uploaded
    }

    private static func sameLUTTable(_ a: CubeLUT, _ b: CubeLUT) -> Bool {
        guard a.kind == b.kind, a.size == b.size, a.rgb.count == b.rgb.count else { return false }
        let sameStorage = a.rgb.withUnsafeBufferPointer { ap in
            b.rgb.withUnsafeBufferPointer { bp in ap.baseAddress == bp.baseAddress }
        }
        return sameStorage || a.rgb == b.rgb
    }

    static func isValidLUT(_ lut: CubeLUT) -> Bool {
        let rangeOK = lut.kind == .threeD ? (2...65).contains(lut.size) : (2...4096).contains(lut.size)
        guard rangeOK, lut.rgb.count == lut.entryCount * 3 else { return false }
        return lut.domainMin.x < lut.domainMax.x
            && lut.domainMin.y < lut.domainMax.y
            && lut.domainMin.z < lut.domainMax.z
    }

    private static func uploadLUT(_ lut: CubeLUT, device: MTLDevice) -> MTLTexture? {
        guard isValidLUT(lut) else { return nil }
        let n = lut.size
        let rgba16 = lut.rgba16Bytes()
        let bytesPerRow = n * 4 * MemoryLayout<UInt16>.size

        let desc = MTLTextureDescriptor()
        desc.pixelFormat = .rgba16Float
        desc.mipmapLevelCount = 1
        desc.usage = .shaderRead
        desc.storageMode = .shared

        if lut.kind == .threeD {
            desc.textureType = .type3D
            desc.width = n
            desc.height = n
            desc.depth = n
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "dev_lut3d_\(lut.title)"
            rgba16.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.replace(
                    region: MTLRegionMake3D(0, 0, 0, n, n, n),
                    mipmapLevel: 0,
                    slice: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow,
                    bytesPerImage: bytesPerRow * n
                )
            }
            return tex
        } else {
            desc.textureType = .type2D
            desc.width = n
            desc.height = 1
            desc.depth = 1
            guard let tex = device.makeTexture(descriptor: desc) else { return nil }
            tex.label = "dev_lut1d_\(lut.title)"
            rgba16.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                tex.replace(
                    region: MTLRegionMake2D(0, 0, n, 1),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bytesPerRow
                )
            }
            return tex
        }
    }

    private static func makeDummyLUT3D(device: MTLDevice) -> MTLTexture? {
        let identity = CubeLUT.identity3D(size: 2, title: "dummy3d")
        return uploadLUT(identity, device: device)
    }

    private static func makeDummyLUT1D(device: MTLDevice) -> MTLTexture? {
        let identity = CubeLUT(
            title: "dummy1d",
            kind: .oneD,
            size: 2,
            domainMin: .zero,
            domainMax: .one,
            rgb: [0, 0, 0, 1, 1, 1]
        )
        return uploadLUT(identity, device: device)
    }

    private static func loadLibrary(device: MTLDevice) -> MTLLibrary? {
        if let def = device.makeDefaultLibrary(),
           def.makeFunction(name: "dev_develop_ycbcr_to_ycbcr") != nil {
            return def
        }
        if let bundled = try? device.makeDefaultLibrary(bundle: Bundle(for: VideoDeveloper.self)),
           bundled.makeFunction(name: "dev_develop_ycbcr_to_ycbcr") != nil {
            return bundled
        }
        return nil
    }

    private static func makePipeline(
        device: MTLDevice,
        library: MTLLibrary,
        name: String
    ) throws -> MTLComputePipelineState {
        guard let fn = library.makeFunction(name: name) else {
            throw VideoDeveloperError.metalUnavailable
        }
        return try device.makeComputePipelineState(function: fn)
    }

    // MARK: - Uniforms & Metadata Helpers

    private static func makeUniforms(
        descriptor: ColorDescriptor,
        srcLayout: PixelLayout,
        dstLayout: PixelLayout,
        quarterTurns: UInt32,
        look: Setup.Screen.PreviewLook,
        lutKind: UInt32,
        lutSize: Float,
        domainMin: SIMD3<Float>,
        domainMax: SIMD3<Float>,
        linearSample: Bool
    ) -> DevUniforms {
        let srcScale: Float
        let srcYOff: Float
        let srcYRng: Float
        let srcCRng: Float
        let srcIs422: UInt32
        switch srcLayout {
        case .ycbcr(let is10, let full, let is422, _):
            let top: Float = is10 ? 255.75 : 255.0
            srcScale = is10 ? (65535.0 / 256.0) : 255.0
            srcYOff = full ? 0.0 : 16.0
            srcYRng = full ? top : 219.0
            srcCRng = full ? top : 224.0
            srcIs422 = is422 ? 1 : 0
        case .rgb:
            srcScale = 1.0
            srcYOff = 0.0
            srcYRng = 1.0
            srcCRng = 1.0
            srcIs422 = 0
        }

        let (kr, kb): (Float, Float) = {
            switch descriptor.matrix {
            case .bt2020: (0.2627, 0.0593)
            case .bt601: (0.299, 0.114)
            case .bt709, .rgb: (0.2126, 0.0722)
            }
        }()

        let dstScale: Float
        let dstYOff: Float
        let dstYRng: Float
        let dstCRng: Float
        let dstIs422: UInt32
        var flags: UInt32 = 0
        switch dstLayout {
        case .ycbcr(let is10, let full, let is422, _):
            let top: Float = is10 ? 255.75 : 255.0
            dstScale = is10 ? (65535.0 / 256.0) : 255.0
            dstYOff = full ? 0.0 : 16.0
            dstYRng = full ? top : 219.0
            dstCRng = full ? top : 224.0
            dstIs422 = is422 ? 1 : 0
            flags |= is10 ? DevFlags.dst10Bit : DevFlags.dither8Bit
        case .rgb(_, let isFloat, _):
            dstScale = 1.0
            dstYOff = 0.0
            dstYRng = 1.0
            dstCRng = 1.0
            dstIs422 = 0
            flags |= isFloat ? DevFlags.dstFloat : DevFlags.dither8Bit
        }

        if linearSample { flags |= DevFlags.linearSample }
        if descriptor.space == .linear {
            if descriptor.primariesTag == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
                flags |= DevFlags.linearPri2020
            } else if descriptor.primariesTag == (kCVImageBufferColorPrimaries_P3_D65 as String) {
                flags |= DevFlags.linearPriP3
            }
        }

        let spaceCode: UInt32 = {
            switch descriptor.space {
            case .appleLog: 0
            case .appleLog2: 1
            case .hlgBT2020: 2
            case .pqBT2020: 3
            case .p3D65: 4
            case .rec709: 5
            case .linear: 6
            }
        }()

        let lookCode: UInt32 = {
            switch look {
            case .rec709: 0
            case .agx: 1
            case .agxPunchy: 2
            case .raw: 3
            case .customLUT: 4
            }
        }()

        let sitingCode: UInt32 = {
            switch descriptor.chromaSiting {
            case .left: 0
            case .topLeft: 1
            case .center: 2
            case .none: 3
            }
        }()

        let isSRGB: Float = (descriptor.transferTag == (kCVImageBufferTransferFunction_sRGB as String)) ? 1.0 : 0.0

        return DevUniforms(
            srcRange: SIMD4<Float>(srcScale, srcYOff, srcYRng, srcCRng),
            matrixAndDstY: SIMD4<Float>(kr, kb, dstYOff, dstYRng),
            dstAndLut: SIMD4<Float>(dstCRng, dstScale, lutSize, isSRGB),
            lutDomainMin: SIMD4<Float>(domainMin.x, domainMin.y, domainMin.z, 0),
            lutDomainMax: SIMD4<Float>(domainMax.x, domainMax.y, domainMax.z, 0),
            mode: SIMD4<UInt32>(spaceCode, lookCode, quarterTurns, lutKind),
            layout: SIMD4<UInt32>(sitingCode, srcIs422, dstIs422, flags)
        )
    }

    static func resolveTrackSpace(
        formatDescription fd: CMFormatDescription?,
        hint: ColorDescriptor.Space?
    ) -> ColorDescriptor.Space {
        let effectiveHint: ColorDescriptor.Space? = (hint == .rec709) ? nil : hint
        guard let fd else {
            return hint ?? .rec709
        }
        let desc = ColorDescriptor.inspect(formatDescription: fd, hint: effectiveHint)
        if desc.space != .rec709 {
            return desc.space
        }
        // Compressed track FourCCs (e.g. 'hvc1', 'apch') report bitDepth 8 in ColorDescriptor.inspect,
        // so also check BitsPerComponent for untagged 10-bit BT.2020 Apple Log files (e.g. iOS 26).
        if desc.primariesTag == (kCVImageBufferColorPrimaries_ITU_R_2020 as String),
           desc.transferTag.isEmpty,
           desc.logTransferTag.isEmpty {
            let bpc = (CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? NSNumber)?.intValue ?? 0
            let sub = CMFormatDescriptionGetMediaSubType(fd)
            let isProRes = sub == kCMVideoCodecType_AppleProRes422
                || sub == kCMVideoCodecType_AppleProRes422HQ
                || sub == kCMVideoCodecType_AppleProRes422LT
                || sub == kCMVideoCodecType_AppleProRes422Proxy
            if bpc >= 10 || isProRes {
                return .appleLog
            }
        }
        return .rec709
    }

    static func normalizeRotation(_ degrees: Int) -> Int {
        let snapped = Int((Double(degrees % 360) / 90.0).rounded()) * 90
        return ((snapped % 360) + 360) % 360
    }

    static func rotationDegrees(from transform: CGAffineTransform) -> Int {
        let angle = atan2(transform.b, transform.a) * 180.0 / .pi
        guard angle.isFinite else { return 0 }
        return normalizeRotation(Int(angle.rounded()))
    }

    static func isIdentityRotation(_ t: CGAffineTransform) -> Bool {
        abs(t.a - 1) < 1e-4 && abs(t.b) < 1e-4 && abs(t.c) < 1e-4 && abs(t.d - 1) < 1e-4
    }
}

// MARK: - AVVideoCompositing

/// Composition instruction specifying rotation, source color hint, and output look for one video track.
final class WitnessDevelopInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let trackID: CMPersistentTrackID
    let rotationDeg: Int
    let colorHint: ColorDescriptor.Space?
    let look: Setup.Screen.PreviewLook
    let lut: CubeLUT?

    let enablePostProcessing: Bool = false
    let containsTweening: Bool = false
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let requiredSourceTrackIDs: [NSValue]?

    init(
        timeRange: CMTimeRange,
        trackID: CMPersistentTrackID,
        rotationDeg: Int,
        colorHint: ColorDescriptor.Space?,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT? = nil
    ) {
        self.timeRange = timeRange
        self.trackID = trackID
        self.rotationDeg = VideoDeveloper.normalizeRotation(rotationDeg)
        self.colorHint = colorHint
        self.look = look
        self.lut = lut
        self.requiredSourceTrackIDs = [NSNumber(value: trackID)]
        super.init()
    }
}

/// Custom `AVVideoCompositing` compositor backed by `VideoDeveloper.shared`.
final class WitnessVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    /// 10-bit bi-planar formats appear first so unlisted 10-bit sources (e.g. packed ProRes)
    /// convert without dropping to 8-bit, while native 8/10-bit YCbCr and RGB pass through directly.
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_64RGBAHalf,
        ],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]

    let supportsWideColorSourceFrames: Bool = true
    let supportsHDRSourceFrames: Bool = true

    private let condition = NSCondition()
    private var nextRequestID: UInt64 = 0
    private var contextGeneration: UInt64 = 0
    private var pending: [UInt64: AVAsynchronousVideoCompositionRequest] = [:]
    private var lastFrame: CVPixelBuffer?

    override init() {
        super.init()
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        condition.lock()
        contextGeneration &+= 1
        lastFrame = nil
        condition.unlock()
        VideoDeveloper.shared.flushCache()
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        guard let instruction = asyncVideoCompositionRequest.videoCompositionInstruction as? WitnessDevelopInstruction else {
            asyncVideoCompositionRequest.finish(with: VideoDeveloperError.unreadable)
            return
        }
        let developer = VideoDeveloper.shared
        guard developer.isAvailable else {
            asyncVideoCompositionRequest.finish(with: VideoDeveloperError.metalUnavailable)
            return
        }

        // Audio may extend slightly past the last video sample; hold the last composed frame.
        guard let source = asyncVideoCompositionRequest.sourceFrame(byTrackID: instruction.trackID) else {
            condition.lock()
            let held = lastFrame
            condition.unlock()
            if let held {
                asyncVideoCompositionRequest.finish(withComposedVideoFrame: held)
            } else {
                asyncVideoCompositionRequest.finish(with: VideoDeveloperError.unreadable)
            }
            return
        }
        guard let destination = asyncVideoCompositionRequest.renderContext.newPixelBuffer() else {
            asyncVideoCompositionRequest.finish(with: VideoDeveloperError.unwritten("Failed to allocate output pixel buffer."))
            return
        }

        condition.lock()
        nextRequestID &+= 1
        let requestID = nextRequestID
        let gen = contextGeneration
        pending[requestID] = asyncVideoCompositionRequest
        condition.unlock()

        nonisolated(unsafe) let outBuffer = destination
        developer.develop(
            source: source,
            into: destination,
            rotationDeg: instruction.rotationDeg,
            colorHint: instruction.colorHint,
            look: instruction.look,
            lut: instruction.lut
        ) { [self] ok in
            completeRequest(id: requestID, generation: gen, destination: outBuffer, succeeded: ok)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        condition.lock()
        let toCancel = Array(pending.values)
        pending.removeAll()
        condition.unlock()

        for request in toCancel {
            request.finishCancelledRequest()
        }
    }

    private func completeRequest(
        id: UInt64,
        generation: UInt64,
        destination: CVPixelBuffer,
        succeeded: Bool
    ) {
        condition.lock()
        guard let request = pending.removeValue(forKey: id) else {
            condition.unlock()
            return
        }
        if succeeded && generation == contextGeneration {
            lastFrame = destination
        }
        condition.unlock()

        if succeeded {
            request.finish(withComposedVideoFrame: destination)
        } else {
            request.finish(with: VideoDeveloperError.unreadable)
        }
    }
}

// MARK: - VideoExporter

/// Cancel-safe SDR (Rec.709 / AgX / LUT) and HDR passthrough exporter with per-bundle caching
/// under `Caches/witness-exports/` (never deletes sibling exports).
enum VideoExporter {
    static func cacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appending(path: "witness-exports", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Removes finished cached exports belonging to `bundleID` from `Caches/witness-exports/`.
    static func removeCachedExports(forBundleID bundleID: String) {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appending(path: "witness-exports", directoryHint: .isDirectory)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let prefix = sanitizedBundlePrefix(bundleID) + "-"
        for fileURL in urls {
            let name = fileURL.lastPathComponent
            if name.contains(".part.") { continue }
            if name.hasPrefix(prefix) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    /// Prunes stale or oversized files in `Caches/witness-exports/`, preserving `excluding` and
    /// recent in-flight `.part.` files (younger than 1 hour).
    static func pruneCache(
        maxAge: TimeInterval = 7 * 86_400,
        maxTotalBytes: Int64 = 4 * 1024 * 1024 * 1024,
        excluding: Set<URL> = []
    ) {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appending(path: "witness-exports", directoryHint: .isDirectory)
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let excludedPaths = Set(excluding.map { $0.standardizedFileURL.path })
        let now = Date()
        var kept: [(url: URL, mtime: Date, size: Int64)] = []
        var totalBytes: Int64 = 0

        for fileURL in urls {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
                  values.isRegularFile == true else { continue }
            let mtime = values.contentModificationDate ?? .distantPast
            let size = Int64(values.fileSize ?? 0)
            let age = now.timeIntervalSince(mtime)
            let isExcluded = excludedPaths.contains(fileURL.standardizedFileURL.path)

            if fileURL.lastPathComponent.contains(".part.") {
                if !isExcluded && age > 3600 {
                    try? fm.removeItem(at: fileURL)
                }
                continue
            }
            if !isExcluded && age > maxAge {
                try? fm.removeItem(at: fileURL)
                continue
            }
            totalBytes += size
            if !isExcluded {
                kept.append((fileURL, mtime, size))
            }
        }

        if totalBytes > maxTotalBytes {
            kept.sort { $0.mtime < $1.mtime }
            for entry in kept {
                if totalBytes <= maxTotalBytes { break }
                if (try? fm.removeItem(at: entry.url)) != nil {
                    totalBytes -= entry.size
                }
            }
        }
    }

    /// Exports an upright 8-bit Rec.709 SDR MP4 (HEVC on device, H.264 on Simulator or if HEVC
    /// cannot be applied) with 48 kHz AAC audio (0, 1, or 2+ tracks mixed cleanly).
    static func exportSDR(
        from url: URL,
        bundleID: String,
        colorHint: ColorDescriptor.Space?,
        look: Setup.Screen.PreviewLook,
        lut: CubeLUT?,
        creationDate: Date?,
        fallbackRotation: Int? = nil,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw VideoDeveloperError.unreadable
        }

        let validLUT = (look == .customLUT) ? lut.flatMap { VideoDeveloper.isValidLUT($0) ? $0 : nil } : nil
        let effectiveLook: Setup.Screen.PreviewLook = (look == .customLUT && validLUT == nil) ? .rec709 : look

        let dir = cacheDirectory()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let resolvedFallbackRotation = fallbackRotation ?? VideoDeveloper.resolveFallbackRotation(forVideoURL: url)
        let rotExtra = resolvedFallbackRotation.map { "|r\($0)" } ?? ""
        let stem = cacheStem(
            bundleID: bundleID,
            sourceURL: url,
            variant: effectiveLook.rawValue,
            extra: "\(colorHint?.rawValue ?? "")|\(lutFingerprint(validLUT))|\(creationDate?.timeIntervalSince1970.bitPattern ?? 0)\(rotExtra)"
        )
        let outURL = dir.appending(path: "\(stem).mp4")
        if isNonEmptyFile(outURL) {
            progress(1.0)
            return outURL
        }

        let asset = AVURLAsset(url: url)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoDeveloperError.unreadable
        }
        guard let composition = try await VideoDeveloper.shared.makeComposition(
            asset: asset,
            colorHint: colorHint,
            look: effectiveLook,
            lut: validLUT,
            force: true,
            fallbackRotation: resolvedFallbackRotation
        ) else {
            throw VideoDeveloperError.unreadable
        }

        let (videoRange, nominalRate) = try await videoTrack.load(.timeRange, .nominalFrameRate)
        let assetDuration = try await asset.load(.duration)
        let startTime = (videoRange.start.isNumeric && CMTimeCompare(videoRange.start, .zero) > 0)
            ? videoRange.start
            : .zero
        let endTime: CMTime = {
            if videoRange.end.isNumeric && CMTimeCompare(videoRange.end, startTime) > 0 {
                return videoRange.end
            }
            if assetDuration.isNumeric && CMTimeCompare(assetDuration, startTime) > 0 {
                return assetDuration
            }
            return CMTimeAdd(startTime, composition.frameDuration)
        }()
        let readRange = CMTimeRange(start: startTime, end: endTime)
        let totalSeconds = max(readRange.duration.seconds, 0.001)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        var audioChannelCounts: [Int] = []
        audioChannelCounts.reserveCapacity(audioTracks.count)
        for track in audioTracks {
            let fds = try await track.load(.formatDescriptions)
            let ch = fds.compactMap { fd -> Int? in
                guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd) else { return nil }
                return Int(asbd.pointee.mChannelsPerFrame)
            }.first ?? 1
            audioChannelCounts.append(max(1, ch))
        }

        try Task.checkCancellation()

        let partURL = dir.appending(path: "\(stem).\(UUID().uuidString.prefix(8)).part.mp4")
        try? fm.removeItem(at: partURL)

        struct FinishState: Sendable {
            enum Phase: Sendable { case idle, finishing, done }
            var phase: Phase = .idle
            var cancelRequested = false
            var cancelDispatched = false
            var timedOut = false
            var shouldRemovePart = false
        }
        let finishState = OSAllocatedUnfairLock(initialState: FinishState())

        do {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = readRange
            let writer = try AVAssetWriter(outputURL: partURL, fileType: .mp4)

            let outW = max(2, Int(composition.renderSize.width.rounded()) & ~1)
            let outH = max(2, Int(composition.renderSize.height.rounded()) & ~1)
            let fps: Double = {
                if nominalRate.isFinite && nominalRate > 0 { return Double(nominalRate) }
                if composition.frameDuration.isNumeric && composition.frameDuration.seconds > 0 {
                    return 1.0 / composition.frameDuration.seconds
                }
                return 30.0
            }()

            let videoOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [videoTrack],
                videoSettings: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                ]
            )
            videoOutput.videoComposition = composition
            videoOutput.alwaysCopiesSampleData = false

            guard let videoSettings = selectVideoOutputSettings(writer: writer, width: outW, height: outH, fps: fps) else {
                throw VideoDeveloperError.unwritten("No supported SDR video encoder settings.")
            }
            let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            videoInput.expectsMediaDataInRealTime = false

            guard reader.canAdd(videoOutput), writer.canAdd(videoInput) else {
                throw VideoDeveloperError.unwritten("Could not attach video reader/writer pipeline.")
            }
            reader.add(videoOutput)
            writer.add(videoInput)

            var audioPair: (AVAssetReaderOutput, AVAssetWriterInput)?
            if !audioTracks.isEmpty,
               let pair = makeAudioPipeline(
                tracks: audioTracks,
                channelCounts: audioChannelCounts,
                reader: reader,
                writer: writer
               ) {
                reader.add(pair.0)
                writer.add(pair.1)
                audioPair = pair
            }

            if let creationDate {
                let item = AVMutableMetadataItem()
                item.identifier = .commonIdentifierCreationDate
                item.value = creationDate.ISO8601Format() as NSString
                writer.metadata = [item]
            }

            try Task.checkCancellation()

            guard reader.startReading() else {
                throw reader.error ?? VideoDeveloperError.unreadable
            }
            guard writer.startWriting() else {
                reader.cancelReading()
                throw writer.error ?? VideoDeveloperError.unwritten(nil)
            }
            writer.startSession(atSourceTime: startTime)

            let coordinator = ExportCoordinator()
            let startSeconds = startTime.seconds
            let lastProgress = OSAllocatedUnfairLock(initialState: 0.0)

            var pumps: [ExportPump] = [
                ExportPump(
                    label: "anomaly.witness.export.video",
                    reader: reader,
                    writer: writer,
                    output: videoOutput,
                    input: videoInput,
                    coordinator: coordinator,
                    onSample: { pts in
                        guard pts.isNumeric else { return }
                        let frac = min(max((pts.seconds - startSeconds) / totalSeconds, 0.0), 0.99)
                        let shouldEmit = lastProgress.withLock { prev -> Bool in
                            if frac - prev >= 0.005 {
                                prev = frac
                                return true
                            }
                            return false
                        }
                        if shouldEmit { progress(frac) }
                    }
                ),
            ]
            if let (ao, ai) = audioPair {
                pumps.append(
                    ExportPump(
                        label: "anomaly.witness.export.audio",
                        reader: reader,
                        writer: writer,
                        output: ao,
                        input: ai,
                        coordinator: coordinator,
                        onSample: nil
                    )
                )
            }
            coordinator.register(pumps)
            defer { coordinator.clear() }

            let activePumps = pumps
            await withTaskCancellationHandler {
                await withTaskGroup(of: Void.self) { group in
                    for pump in activePumps {
                        group.addTask {
                            await pump.run()
                        }
                    }
                }
            } onCancel: {
                // Never call reader.cancelReading() concurrently with copyNextSampleBuffer();
                // signal pumps to stop on their serial queues and cancel the reader once drained.
                coordinator.cancel()
            }

            if coordinator.isCancelled || Task.isCancelled {
                if reader.status == .reading { reader.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
                try? fm.removeItem(at: partURL)
                throw CancellationError()
            }

            guard !coordinator.isFailed, reader.status == .completed, writer.status == .writing else {
                let underlying = reader.error ?? writer.error
                if reader.status == .reading { reader.cancelReading() }
                if writer.status == .writing { writer.cancelWriting() }
                try? fm.removeItem(at: partURL)
                throw underlying ?? VideoDeveloperError.unwritten("Export stopped before completion.")
            }

            let writerBox = OSAllocatedUnfairLock<AVAssetWriter>(uncheckedState: writer)
            let cancelQueue = DispatchQueue(label: "anomaly.witness.export.cancel", qos: .utility)
            let scheduleCancelAndCleanup: @Sendable () -> Void = {
                let shouldDispatch = finishState.withLock { s -> Bool in
                    guard !s.cancelDispatched else { return false }
                    s.cancelDispatched = true
                    s.shouldRemovePart = true
                    return true
                }
                guard shouldDispatch else { return }
                cancelQueue.async {
                    let w = writerBox.withLockUnchecked { $0 }
                    if w.status == .writing {
                        softLeaf("AVAssetWriter.cancelWriting", onError: { AppLogger.warn("color", $0) }) {
                            w.cancelWriting()
                        }
                    }
                    try? FileManager.default.removeItem(at: partURL)
                }
            }
            let finishTimedOut: Bool = await withTaskCancellationHandler {
                await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                    let resolve: @Sendable (Bool) -> Void = { timedOut in
                        let shouldResume = finishState.withLock { s -> Bool in
                            guard s.phase != .done else { return false }
                            s.phase = .done
                            s.timedOut = timedOut
                            return true
                        }
                        guard shouldResume else { return }
                        if timedOut {
                            AppLogger.warn("color", "SDR export finishWriting timed out after 15s")
                        }
                        cont.resume(returning: timedOut)
                    }
                    let shouldFinish = finishState.withLock { s -> Bool in
                        guard !s.cancelRequested, !Task.isCancelled else {
                            s.cancelRequested = true
                            return false
                        }
                        s.phase = .finishing
                        return true
                    }
                    guard shouldFinish else {
                        scheduleCancelAndCleanup()
                        resolve(false)
                        return
                    }
                    let timer = DispatchWorkItem { resolve(true) }
                    let timerBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: timer)
                    let finishDone: @Sendable () -> Void = {
                        timerBox.withLockUnchecked { $0 }?.cancel()
                        resolve(false)
                    }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 15.0, execute: timer)
                    guard !finishState.withLock({ $0.cancelRequested || $0.timedOut }), writer.status == .writing else {
                        finishDone()
                        return
                    }
                    let started = softLeaf("AVAssetWriter.finishWriting", onError: { AppLogger.warn("color", $0) }) {
                        writer.finishWriting { finishDone() }
                    }
                    if !started { finishDone() }
                }
            } onCancel: {
                let shouldCancel = finishState.withLock { s -> Bool in
                    guard s.phase != .done else { return false }
                    s.cancelRequested = true
                    return s.phase == .finishing
                }
                if shouldCancel { scheduleCancelAndCleanup() }
            }
            if finishTimedOut {
                scheduleCancelAndCleanup()
                throw VideoDeveloperError.unwritten("Export timed out while finalizing.")
            }
            if Task.isCancelled || finishState.withLock({ $0.cancelRequested }) {
                scheduleCancelAndCleanup()
                throw CancellationError()
            }
            guard writer.status == .completed else {
                throw writer.error ?? VideoDeveloperError.unwritten(nil)
            }

            try promotePartFile(partURL, to: outURL, fileManager: fm)
            pruneCache(excluding: [outURL])
            progress(1.0)
            AppLogger.info("color", "Exported SDR video \(outURL.lastPathComponent)")
            return outURL
        } catch {
            // The cancel queue owns cleanup until cancelWriting() returns.
            if !finishState.withLock({ $0.shouldRemovePart }) {
                try? fm.removeItem(at: partURL)
            }
            throw error
        }
    }

    /// Exports an HDR/original video without re-encoding via `AVAssetExportPresetPassthrough`
    /// (using async `export(to:as:)`), or returns `url` directly when already compatible and
    /// passthrough remuxing is unavailable.
    static func exportHDRPassthrough(
        from url: URL,
        bundleID: String,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw VideoDeveloperError.unreadable
        }

        let asset = AVURLAsset(url: url)
        guard !(try await asset.loadTracks(withMediaType: .video)).isEmpty else {
            throw VideoDeveloperError.unreadable
        }

        let srcExt = url.pathExtension.lowercased()
        let preferredTypes: [(AVFileType, String)] = (srcExt == "mp4")
            ? [(.mp4, "mp4"), (.mov, "mov")]
            : [(.mov, "mov"), (.mp4, "mp4")]

        let isPresetCompatible = await AVAssetExportSession.compatibility(
            ofExportPreset: AVAssetExportPresetPassthrough,
            with: asset,
            outputFileType: nil
        )

        guard isPresetCompatible,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            if await isDirectlyCompatible(asset: asset, ext: srcExt) {
                progress(1.0)
                return url
            }
            throw VideoDeveloperError.passthroughUnsupported
        }

        let compatibleTypes = await session.compatibleFileTypes
        guard let (fileType, outExt) = preferredTypes.first(where: { compatibleTypes.contains($0.0) }) else {
            if await isDirectlyCompatible(asset: asset, ext: srcExt) {
                progress(1.0)
                return url
            }
            throw VideoDeveloperError.passthroughUnsupported
        }

        let dir = cacheDirectory()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let stem = cacheStem(bundleID: bundleID, sourceURL: url, variant: "hdr-passthrough", extra: outExt)
        let outURL = dir.appending(path: "\(stem).\(outExt)")
        if isNonEmptyFile(outURL) {
            progress(1.0)
            return outURL
        }

        let partURL = dir.appending(path: "\(stem).\(UUID().uuidString.prefix(8)).part.\(outExt)")
        try? fm.removeItem(at: partURL)

        let states = session.states(updateInterval: 0.1)
        let progressDone = OSAllocatedUnfairLock(initialState: false)
        let progressTask = Task {
            for await state in states {
                if Task.isCancelled || progressDone.withLock({ $0 }) { break }
                if case .exporting(let p) = state {
                    let frac = min(max(p.fractionCompleted, 0.0), 0.99)
                    if frac.isFinite {
                        progressDone.withLock { done in
                            if !done && !Task.isCancelled {
                                progress(frac)
                            }
                        }
                    }
                }
            }
        }
        defer {
            progressDone.withLock { $0 = true }
            progressTask.cancel()
        }

        do {
            try await withTaskCancellationHandler {
                try await session.export(to: partURL, as: fileType)
            } onCancel: {
                session.cancelExport()
            }
            try Task.checkCancellation()
            try promotePartFile(partURL, to: outURL, fileManager: fm)
            pruneCache(excluding: [outURL])
            progressDone.withLock { $0 = true }
            progressTask.cancel()
            progress(1.0)
            AppLogger.info("color", "Exported HDR passthrough \(outURL.lastPathComponent)")
            return outURL
        } catch {
            progressDone.withLock { $0 = true }
            progressTask.cancel()
            try? fm.removeItem(at: partURL)
            throw error
        }
    }

    /// Requests `.addOnly` Photos authorization if needed and saves `videoURL` to the Photos library.
    static func saveToPhotos(videoURL: URL) async throws {
        guard FileManager.default.fileExists(atPath: videoURL.path) else {
            throw VideoDeveloperError.unreadable
        }
        let existing = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        let status: PHAuthorizationStatus
        if existing == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        } else {
            status = existing
        }
        guard status == .authorized || status == .limited else {
            throw VideoDeveloperError.photosDenied
        }

        let didCreate = OSAllocatedUnfairLock(initialState: false)
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            if PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL) != nil {
                didCreate.withLock { $0 = true }
            }
        }
        guard didCreate.withLock({ $0 }) else {
            throw VideoDeveloperError.photosSaveFailed
        }
        AppLogger.info("color", "Saved video to Photos: \(videoURL.lastPathComponent)")
    }

    // MARK: - Encoder & Audio Helpers

    private static func selectVideoOutputSettings(
        writer: AVAssetWriter,
        width: Int,
        height: Int,
        fps: Double
    ) -> [String: Any]? {
        let clampedFPS = min(max(fps, 1.0), 240.0)
        let maxDim = max(width, height)
        let baseMbps: Double = maxDim >= 3840 ? 60 : (maxDim >= 1920 ? 20 : 10)
        let rateScale: Double = clampedFPS > 100 ? 2.5 : (clampedFPS > 40 ? 1.5 : 1.0)
        let hevcBitRate = Int(baseMbps * rateScale * 1_000_000)
        let h264BitRate = Int(baseMbps * rateScale * 1.25 * 1_000_000)

        let colorProps: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ]

        let hevcSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProps,
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                AVVideoAverageBitRateKey: hevcBitRate,
                AVVideoExpectedSourceFrameRateKey: clampedFPS,
                AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
            ] as [String: Any],
        ]

        let h264Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProps,
            AVVideoCompressionPropertiesKey: [
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoAverageBitRateKey: h264BitRate,
                AVVideoExpectedSourceFrameRateKey: clampedFPS,
                AVVideoMaxKeyFrameIntervalDurationKey: 1.0,
            ] as [String: Any],
        ]

        let h264Minimal: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProps,
        ]

        #if targetEnvironment(simulator)
        let candidates = [h264Settings, h264Minimal, hevcSettings]
        #else
        let candidates = [hevcSettings, h264Settings, h264Minimal]
        #endif

        return candidates.first { writer.canApply(outputSettings: $0, forMediaType: .video) }
    }

    private static func makeAudioPipeline(
        tracks: [AVAssetTrack],
        channelCounts: [Int],
        reader: AVAssetReader,
        writer: AVAssetWriter
    ) -> (AVAssetReaderOutput, AVAssetWriterInput)? {
        let maxChannels = channelCounts.max() ?? 1
        let outChannels = maxChannels >= 2 ? 2 : 1
        let needsMix = tracks.count > 1 || maxChannels > 2
        let layoutData = channelLayoutData(channels: outChannels)

        var pcmSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: outChannels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        if maxChannels > 2 {
            pcmSettings[AVChannelLayoutKey] = layoutData
        }

        let output: AVAssetReaderOutput
        if needsMix {
            let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcmSettings)
            if tracks.count > 1 {
                // Equal-gain scaling prevents clipping even on correlated/identical dual-mic stems.
                let gain = 1.0 / Float(tracks.count)
                let mix = AVMutableAudioMix()
                mix.inputParameters = tracks.map { track in
                    let params = AVMutableAudioMixInputParameters(track: track)
                    params.setVolume(gain, at: .zero)
                    return params
                }
                mixOutput.audioMix = mix
            }
            output = mixOutput
        } else {
            output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: pcmSettings)
        }
        output.alwaysCopiesSampleData = false

        let bitRate = outChannels == 1 ? 192_000 : 256_000
        let aacWithLayout: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: outChannels,
            AVEncoderBitRateKey: bitRate,
            AVChannelLayoutKey: layoutData,
        ]
        let aacPlain: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: outChannels,
            AVEncoderBitRateKey: bitRate,
        ]
        let aacFallback: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: outChannels,
            AVEncoderBitRateKey: outChannels == 1 ? 128_000 : 192_000,
        ]

        guard let aacSettings = [aacWithLayout, aacPlain, aacFallback].first(where: {
            writer.canApply(outputSettings: $0, forMediaType: .audio)
        }) else {
            AppLogger.warn("color", "No compatible AAC output settings for \(outChannels) ch; exporting video only")
            return nil
        }

        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        input.expectsMediaDataInRealTime = false
        guard reader.canAdd(output), writer.canAdd(input) else {
            AppLogger.warn("color", "Could not attach audio reader/writer pair; exporting video only")
            return nil
        }
        return (output, input)
    }

    private static func channelLayoutData(channels: Int) -> Data {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels >= 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_Mono
        return withUnsafeBytes(of: &layout) { Data($0) }
    }

    private static func isDirectlyCompatible(asset: AVAsset, ext: String) async -> Bool {
        guard ext == "mov" || ext == "mp4" || ext == "m4v" else { return false }
        return (try? await asset.load(.isCompatibleWithSavedPhotosAlbum)) ?? false
    }

    // MARK: - Cache Naming & File Promotion

    private static func sanitizedBundlePrefix(_ bundleID: String) -> String {
        let trimmedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawComponent = trimmedID.isEmpty ? "" : URL(fileURLWithPath: trimmedID).deletingPathExtension().lastPathComponent
        let baseSource = rawComponent.isEmpty ? trimmedID : rawComponent
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        var sanitized = String(baseSource.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
            .trimmingCharacters(in: CharacterSet(charactersIn: "._-"))
        if sanitized.isEmpty { sanitized = "bundle" }
        if sanitized.count > 48 { sanitized = String(sanitized.prefix(48)) }
        return sanitized
    }

    private static func cacheStem(bundleID: String, sourceURL: URL, variant: String, extra: String) -> String {
        let sanitized = sanitizedBundlePrefix(bundleID)

        let values = try? sourceURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? 0
        let mtime = values?.contentModificationDate?.timeIntervalSince1970.bitPattern ?? 0
        let key = "\(bundleID)|\(sourceURL.standardizedFileURL.path)|\(size)|\(mtime)|\(variant)|\(extra)"
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(sanitized)-\(variant)-\(hex)"
    }

    private static func lutFingerprint(_ lut: CubeLUT?) -> String {
        guard let lut else { return "none" }
        var hasher = SHA256()
        let header = "\(lut.kind.rawValue)|\(lut.size)|\(lut.domainMin.x),\(lut.domainMin.y),\(lut.domainMin.z)|\(lut.domainMax.x),\(lut.domainMax.y),\(lut.domainMax.z)"
        hasher.update(data: Data(header.utf8))
        lut.rgb.withUnsafeBytes { hasher.update(bufferPointer: $0) }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return false
        }
        return size > 0
    }

    private static func promotePartFile(_ partURL: URL, to outURL: URL, fileManager fm: FileManager) throws {
        do {
            try fm.moveItem(at: partURL, to: outURL)
        } catch let err as CocoaError where err.code == .fileWriteFileExists {
            _ = try fm.replaceItemAt(outURL, withItemAt: partURL)
        }
    }
}

// MARK: - Cancel-Safe Reader/Writer Pump

private final class ExportCoordinator: @unchecked Sendable {
    private struct State {
        var cancelled = false
        var failed = false
        var pumps: [ExportPump] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    var isCancelled: Bool { lock.withLockUnchecked { $0.cancelled } }
    var isFailed: Bool { lock.withLockUnchecked { $0.failed } }
    var shouldStop: Bool { lock.withLockUnchecked { $0.cancelled || $0.failed } }

    func register(_ pumps: [ExportPump]) {
        let stopNow = lock.withLockUnchecked { s -> Bool in
            s.pumps = pumps
            return s.cancelled || s.failed
        }
        if stopNow {
            for pump in pumps { pump.requestStop() }
        }
    }

    func cancel() {
        let pumps = lock.withLockUnchecked { s -> [ExportPump] in
            guard !s.cancelled else { return [] }
            s.cancelled = true
            return s.pumps
        }
        for pump in pumps { pump.requestStop() }
    }

    func fail() {
        let pumps = lock.withLockUnchecked { s -> [ExportPump] in
            guard !s.failed else { return [] }
            s.failed = true
            return s.pumps
        }
        for pump in pumps { pump.requestStop() }
    }

    func clear() {
        lock.withLockUnchecked { $0.pumps.removeAll() }
    }
}

private final class ExportPump: @unchecked Sendable {
    private let queue: DispatchQueue
    private let reader: AVAssetReader
    private let writer: AVAssetWriter
    private let output: AVAssetReaderOutput
    private let input: AVAssetWriterInput
    private let coordinator: ExportCoordinator
    private let onSample: (@Sendable (CMTime) -> Void)?

    // Accessed strictly on `queue`.
    private var finished = false
    private var continuation: CheckedContinuation<Void, Never>?
    private var watchdog: DispatchSourceTimer?
    private var lastProgressHost: Double = 0
    private static let stallTimeoutSeconds: Double = 30.0

    init(
        label: String,
        reader: AVAssetReader,
        writer: AVAssetWriter,
        output: AVAssetReaderOutput,
        input: AVAssetWriterInput,
        coordinator: ExportCoordinator,
        onSample: (@Sendable (CMTime) -> Void)?
    ) {
        self.queue = DispatchQueue(label: label, qos: .userInitiated)
        self.reader = reader
        self.writer = writer
        self.output = output
        self.input = input
        self.coordinator = coordinator
        self.onSample = onSample
    }

    func run() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                continuation = cont
                if coordinator.shouldStop || finished || writer.status != .writing {
                    if writer.status != .writing && !coordinator.isCancelled {
                        coordinator.fail()
                    }
                    finishOnQueue()
                    return
                }
                lastProgressHost = ClockSync.hostTimeNow()
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
                timer.setEventHandler { [weak self] in
                    guard let self, !self.finished else { return }
                    if self.coordinator.shouldStop || self.writer.status != .writing {
                        if self.writer.status != .writing && !self.coordinator.isCancelled {
                            self.coordinator.fail()
                        }
                        self.finishOnQueue()
                    } else if ClockSync.hostTimeNow() - self.lastProgressHost > Self.stallTimeoutSeconds {
                        AppLogger.warn("color", "ExportPump stalled for \(Int(Self.stallTimeoutSeconds))s; aborting")
                        self.coordinator.fail()
                        self.finishOnQueue()
                    }
                }
                watchdog = timer
                timer.resume()

                let started = softLeaf("ExportPump.requestMediaDataWhenReady", onError: { AppLogger.warn("color", $0) }) {
                    input.requestMediaDataWhenReady(on: queue) { [weak self] in
                        self?.drainOnQueue()
                    }
                }
                if !started {
                    coordinator.fail()
                    finishOnQueue()
                }
            }
        }
    }

    func requestStop() {
        queue.async { [self] in
            finishOnQueue()
        }
    }

    private func drainOnQueue() {
        if !finished, (coordinator.shouldStop || writer.status != .writing) {
            if writer.status != .writing && !coordinator.isCancelled {
                coordinator.fail()
            }
            finishOnQueue()
            return
        }
        while !finished && input.isReadyForMoreMediaData {
            if coordinator.shouldStop || writer.status != .writing {
                if writer.status != .writing && !coordinator.isCancelled {
                    coordinator.fail()
                }
                finishOnQueue()
                return
            }
            guard reader.status == .reading, let sample = output.copyNextSampleBuffer() else {
                if reader.status == .failed {
                    coordinator.fail()
                }
                finishOnQueue()
                return
            }
            if coordinator.shouldStop || writer.status != .writing {
                if writer.status != .writing && !coordinator.isCancelled {
                    coordinator.fail()
                }
                finishOnQueue()
                return
            }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard input.append(sample) else {
                coordinator.fail()
                finishOnQueue()
                return
            }
            lastProgressHost = ClockSync.hostTimeNow()
            onSample?(pts)
        }
        if !finished, (coordinator.shouldStop || writer.status != .writing) {
            if writer.status != .writing && !coordinator.isCancelled {
                coordinator.fail()
            }
            finishOnQueue()
        }
    }

    private func finishOnQueue() {
        watchdog?.cancel()
        watchdog = nil
        if !finished {
            finished = true
            if writer.status == .writing {
                softLeaf("AVAssetWriterInput.markAsFinished") {
                    input.markAsFinished()
                }
            }
        }
        if let cont = continuation {
            continuation = nil
            cont.resume()
        }
    }
}
