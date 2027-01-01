import Foundation
import CoreVideo
import CoreMedia
import simd

/// Authoritative color-space transforms (Apple Log, Apple Log 2 / Apple Wide Gamut, HLG, P3-D65, BT.709, AgX)
/// and `.cube` 1D/3D LUT parsing. Shared by Engine (export/playback/tests) and Metal viewfinder.
enum ColorScience {
    // MARK: - Apple Log / Apple Log 2 transfer curve (identical curve; ACES CSC.Apple.AppleLog2_to_ACES.ctl)
    static let r0: Float = -0.05641088
    static let rt: Float = 0.01
    static let c: Float = 47.28711236
    static let beta: Float = 0.00964052
    static let gamma: Float = 0.08550479
    static let delta: Float = 0.69336945
    static let pt: Float = c * (rt - r0) * (rt - r0) // ~0.208561

    /// Decodes normalized Apple Log / Apple Log 2 signal `x` to scene-referred linear reflection.
    @inlinable
    static func appleLogToLinear(_ x: Float) -> Float {
        if x >= pt {
            return powf(2.0, (x - delta) / gamma) - beta
        } else if x >= 0.0 {
            return sqrtf(x / c) + r0
        } else {
            return r0
        }
    }

    /// Encodes scene-referred linear reflection `r` to normalized Apple Log / Apple Log 2 signal.
    @inlinable
    static func linearToAppleLog(_ r: Float) -> Float {
        if r >= rt {
            return gamma * log2f(r + beta) + delta
        } else if r >= r0 {
            let d = r - r0
            return c * d * d
        } else {
            return 0.0
        }
    }

    // MARK: - HLG (ITU-R BT.2100)
    static let hlgA: Float = 0.17883277
    static let hlgB: Float = 0.28466892 // 1 - 4a
    static let hlgC: Float = 0.55991073 // 0.5 - a * ln(4a)

    /// Inverse HLG OETF: signal in [0, 1] -> normalized scene light in [0, 1]. Clamps super-whites and negative footroom.
    @inlinable
    static func hlgToSceneLinear(_ v: Float) -> Float {
        let p = min(max(v, 0.0), 1.0)
        if p <= 0.5 {
            return (p * p) / 3.0
        } else {
            return (expf((p - hlgC) / hlgA) + hlgB) / 12.0
        }
    }

    /// Rec.709 OETF (linear [0, 1] -> encoded [0, 1]).
    @inlinable
    static func linearToRec709(_ x: Float) -> Float {
        let v = min(max(x, 0.0), 1.0)
        return v < 0.018 ? 4.5 * v : 1.099 * powf(v, 0.45) - 0.099
    }

    /// sRGB OETF (linear [0, 1] -> encoded [0, 1]).
    @inlinable
    static func linearToSRGB(_ x: Float) -> Float {
        let v = min(max(x, 0.0), 1.0)
        return v <= 0.0031308 ? 12.92 * v : 1.055 * powf(v, 1.0 / 2.4) - 0.055
    }

    /// sRGB EOTF (encoded [0, 1] -> linear [0, 1]).
    @inlinable
    static func sRGBToLinear(_ x: Float) -> Float {
        let v = min(max(x, 0.0), 1.0)
        return v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
    }

    // MARK: - Primaries (CIE 1931 xy, all D65 white 0.3127, 0.3290)
    struct Chromaticities: Codable, Equatable, Sendable {
        let rx: Float, ry: Float
        let gx: Float, gy: Float
        let bx: Float, by: Float
        let wx: Float, wy: Float
    }

    static let rec709Primaries = Chromaticities(rx: 0.640, ry: 0.330, gx: 0.300, gy: 0.600, bx: 0.150, by: 0.060, wx: 0.3127, wy: 0.3290)
    static let p3D65Primaries = Chromaticities(rx: 0.680, ry: 0.320, gx: 0.265, gy: 0.690, bx: 0.150, by: 0.060, wx: 0.3127, wy: 0.3290)
    static let bt2020Primaries = Chromaticities(rx: 0.708, ry: 0.292, gx: 0.170, gy: 0.797, bx: 0.131, by: 0.046, wx: 0.3127, wy: 0.3290)
    static let appleWideGamutPrimaries = Chromaticities(rx: 0.725, ry: 0.301, gx: 0.221, gy: 0.814, bx: 0.068, by: -0.076, wx: 0.3127, wy: 0.3290)

    // MARK: - Exact 3x3 D65 RGB->RGB Matrices (simd_float3x3 constructed from ROWS)
    static let appleWideGamutToBT709 = simd_float3x3(rows: [
        SIMD3<Float>( 1.7072804, -0.5190199, -0.1882605),
        SIMD3<Float>(-0.1250107,  1.3146624, -0.1896516),
        SIMD3<Float>(-0.0436243, -0.1912144,  1.2348387),
    ])

    static let appleWideGamutToP3 = simd_float3x3(rows: [
        SIMD3<Float>( 1.3819790, -0.1934716, -0.1885074),
        SIMD3<Float>(-0.0641893,  1.2537948, -0.1896054),
        SIMD3<Float>(-0.0196064, -0.0877925,  1.1073990),
    ])

    static let appleWideGamutToBT2020 = simd_float3x3(rows: [
        SIMD3<Float>( 1.0281009,  0.0989788, -0.1270798),
        SIMD3<Float>( 0.0025203,  1.1708496, -0.1733700),
        SIMD3<Float>(-0.0220876, -0.0640504,  1.0861380),
    ])

    static let bt2020ToBT709 = simd_float3x3(rows: [
        SIMD3<Float>( 1.6604910, -0.5876411, -0.0728499),
        SIMD3<Float>(-0.1245505,  1.1328999, -0.0083494),
        SIMD3<Float>(-0.0181508, -0.1005789,  1.1187297),
    ])

    static let bt2020ToP3 = simd_float3x3(rows: [
        SIMD3<Float>( 1.3435783, -0.2821797, -0.0613986),
        SIMD3<Float>(-0.0652975,  1.0757879, -0.0104905),
        SIMD3<Float>( 0.0028218, -0.0195985,  1.0167767),
    ])

    static let p3ToBT709 = simd_float3x3(rows: [
        SIMD3<Float>( 1.2249402, -0.2249402,  0.0000000),
        SIMD3<Float>(-0.0420570,  1.0420570,  0.0000000),
        SIMD3<Float>(-0.0196376, -0.0786360,  1.0982736),
    ])

    // MARK: - AgX (minimal Blender/Sobotka inset + 6th-order polynomial sigmoid + outset, linear BT.709 -> display-linear BT.709)
    static let agxInset = simd_float3x3(rows: [
        SIMD3<Float>(0.842479062253094, 0.0784335999999992, 0.0792237451477643),
        SIMD3<Float>(0.0423282422610123, 0.878468636469772, 0.0791661274605434),
        SIMD3<Float>(0.0423756549057051, 0.0784336,          0.879142973793104),
    ])

    static let agxOutset = simd_float3x3(rows: [
        SIMD3<Float>( 1.19687900512017,   -0.098020881148337, -0.0990297440797205),
        SIMD3<Float>(-0.0528968517574562,  1.15190312990417,  -0.0989611768448433),
        SIMD3<Float>(-0.0529716355144438, -0.0980434501171241, 1.15107367264116),
    ])

    static func agxDefaultContrastApprox(_ x: SIMD3<Float>) -> SIMD3<Float> {
        let x2 = x * x
        let x4 = x2 * x2
        return 15.5 * x4 * x2 - 40.14 * x4 * x + 31.96 * x4 - 6.868 * x2 * x + 0.4298 * x2 + 0.1191 * x - 0.00232
    }

    static func applyAgX(_ linearBT709: SIMD3<Float>, punchy: Bool = false) -> SIMD3<Float> {
        let minEv: Float = -12.47393
        let maxEv: Float = 4.026069
        var c = agxInset * simd_max(linearBT709, SIMD3<Float>(repeating: 0))
        c = simd_max(c, SIMD3<Float>(repeating: 1e-10))
        c = SIMD3<Float>(log2f(c.x), log2f(c.y), log2f(c.z))
        c = (c - minEv) / (maxEv - minEv)
        c = simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        c = agxDefaultContrastApprox(c)
        c = agxOutset * c
        c = simd_max(c, SIMD3<Float>(repeating: 0))
        // Convert from encoded ~2.2 curve to display-linear
        c = SIMD3<Float>(powf(c.x, 2.2), powf(c.y, 2.2), powf(c.z, 2.2))
        if punchy {
            c = SIMD3<Float>(powf(max(c.x, 0), 1.25), powf(max(c.y, 0), 1.25), powf(max(c.z, 0), 1.25))
            let luma = simd_dot(c, SIMD3<Float>(0.2126, 0.7152, 0.0722))
            c = SIMD3<Float>(repeating: luma) + 1.2 * (c - SIMD3<Float>(repeating: luma))
        }
        return simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
    }

    /// FourCC helper for readable pixel format logging.
    static func fourCC(_ type: OSType) -> String {
        let bytes: [UInt8] = [
            UInt8((type >> 24) & 0xFF),
            UInt8((type >> 16) & 0xFF),
            UInt8((type >> 8) & 0xFF),
            UInt8(type & 0xFF),
        ]
        return String(bytes: bytes.map { (32...126).contains($0) ? $0 : 63 }, encoding: .ascii) ?? "\(type)"
    }
}

/// Exact color & pixel-layout metadata extracted from a `CVPixelBuffer` or `CMFormatDescription`.
struct ColorDescriptor: Codable, Equatable, Sendable {
    enum Space: String, Codable, Sendable {
        case appleLog = "apple_log"
        case appleLog2 = "apple_log_2"
        case hlgBT2020 = "hlg_bt2020"
        case pqBT2020 = "pq_bt2020"
        case p3D65 = "p3_d65"
        case rec709 = "rec709"
        case linear = "linear"
    }
    enum Range: String, Codable, Sendable { case tv, full }
    enum Matrix: String, Codable, Sendable { case bt601, bt709, bt2020, rgb }
    enum ChromaSiting: String, Codable, Sendable { case left, topLeft, center, none }

    var space: Space
    var range: Range
    var matrix: Matrix
    var chromaSiting: ChromaSiting
    var pixelFormat: UInt32
    var pixelFormatFourCC: String
    var bitDepth: Int
    var chromaSubsampling: String // "4:2:0", "4:2:2", "4:4:4"
    var primariesTag: String
    var transferTag: String
    var logTransferTag: String
    var ycbcrMatrixTag: String

    var isLog: Bool { space == .appleLog || space == .appleLog2 }
    var isHDR: Bool { space == .hlgBT2020 || space == .pqBT2020 }

    /// Display-friendly legacy string compatible with v1 `take/info.json` `cameras.<k>.color`.
    var legacyColorName: String {
        switch space {
        case .appleLog: "Apple Log"
        case .appleLog2: "Apple Log 2"
        case .hlgBT2020: "ITU_R_2100_HLG"
        case .pqBT2020: "SMPTE_ST_2084_PQ"
        case .p3D65: "P3_D65"
        case .rec709: "ITU_R_709_2"
        case .linear: "Linear"
        }
    }

    static let rec709BGRA = ColorDescriptor(
        space: .rec709, range: .full, matrix: .rgb, chromaSiting: .none,
        pixelFormat: kCVPixelFormatType_32BGRA, pixelFormatFourCC: "BGRA",
        bitDepth: 8, chromaSubsampling: "4:4:4",
        primariesTag: "ITU_R_709_2", transferTag: "ITU_R_709_2", logTransferTag: "", ycbcrMatrixTag: ""
    )

    static func inspect(
        pixelBuffer pb: CVPixelBuffer,
        hint: Space? = nil,
        formatDescription fd: CMFormatDescription? = nil
    ) -> ColorDescriptor {
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        let ext = fd.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] }
        func att(_ cvKey: CFString, _ cmKey: CFString) -> String {
            if let v = CVBufferCopyAttachment(pb, cvKey, nil) as? String, !v.isEmpty {
                return v
            }
            return (ext?[cmKey as String] as? String) ?? ""
        }
        let pri = att(kCVImageBufferColorPrimariesKey, kCMFormatDescriptionExtension_ColorPrimaries)
        // Treat transfer and log-transfer as a pair so an explicit SDR buffer tag isn't mixed with an fd log tag.
        let pbTrc = (CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String) ?? ""
        let pbLogTrc = (CVBufferCopyAttachment(pb, kCVImageBufferLogTransferFunctionKey, nil) as? String) ?? ""
        let trc: String
        let logTrc: String
        if !pbTrc.isEmpty || !pbLogTrc.isEmpty {
            trc = pbTrc
            logTrc = pbLogTrc
        } else {
            trc = (ext?[kCMFormatDescriptionExtension_TransferFunction as String] as? String) ?? ""
            logTrc = (ext?[kCMFormatDescriptionExtension_LogTransferFunction as String] as? String) ?? ""
        }
        let mat = att(kCVImageBufferYCbCrMatrixKey, kCMFormatDescriptionExtension_YCbCrMatrix)
        let loc = att(kCVImageBufferChromaLocationTopFieldKey, kCMFormatDescriptionExtension_ChromaLocationTopField)
        let bpc = (ext?[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let fullRange = (ext?[kCMFormatDescriptionExtension_FullRangeVideo as String] as? NSNumber)?.boolValue
        return resolve(
            fmt: fmt, pri: pri, trc: trc, logTrc: logTrc, mat: mat, chromaLoc: loc,
            hint: hint, bitsPerComponent: bpc, fullRangeVideo: fullRange
        )
    }

    static func inspect(formatDescription fd: CMFormatDescription, hint: Space? = nil) -> ColorDescriptor {
        let fmt = CMFormatDescriptionGetMediaSubType(fd)
        let ext = (CMFormatDescriptionGetExtensions(fd) as? [String: Any]) ?? [:]
        let pri = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String ?? ""
        let trc = ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String ?? ""
        let logTrc = ext[kCMFormatDescriptionExtension_LogTransferFunction as String] as? String ?? ""
        let mat = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String ?? ""
        let loc = ext[kCMFormatDescriptionExtension_ChromaLocationTopField as String] as? String ?? ""
        let bpc = (ext[kCMFormatDescriptionExtension_BitsPerComponent as String] as? NSNumber)?.intValue
        let fullRange = (ext[kCMFormatDescriptionExtension_FullRangeVideo as String] as? NSNumber)?.boolValue
        return resolve(
            fmt: fmt, pri: pri, trc: trc, logTrc: logTrc, mat: mat, chromaLoc: loc,
            hint: hint, bitsPerComponent: bpc, fullRangeVideo: fullRange
        )
    }

    private static func resolve(
        fmt: OSType,
        pri: String,
        trc: String,
        logTrc: String,
        mat: String,
        chromaLoc: String,
        hint: Space?,
        bitsPerComponent: Int? = nil,
        fullRangeVideo: Bool? = nil
    ) -> ColorDescriptor {
        let validBPC = bitsPerComponent.flatMap { $0 > 0 ? $0 : nil }
        let compressedRange: Range = (fullRangeVideo == true) ? .full : .tv
        let hasHDROrLogTag = !logTrc.isEmpty
            || trc == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String)
            || trc == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)

        let (bits, sub, range, isRGB): (Int, String, Range, Bool) = {
            switch fmt {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarVideoRange:
                return (8, "4:2:0", .tv, false)
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_Lossy_420YpCbCr8BiPlanarFullRange:
                return (8, "4:2:0", .full, false)
            case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
                 kCVPixelFormatType_Lossy_420YpCbCr10PackedBiPlanarVideoRange:
                return (10, "4:2:0", .tv, false)
            case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                 kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange:
                return (10, "4:2:0", .full, false)
            case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
                 kCVPixelFormatType_Lossless_422YpCbCr10PackedBiPlanarVideoRange,
                 kCVPixelFormatType_Lossy_422YpCbCr10PackedBiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr10:
                return (10, "4:2:2", .tv, false)
            case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
                return (10, "4:2:2", .full, false)
            case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
                 kCVPixelFormatType_422YpCbCr8:
                return (8, "4:2:2", .tv, false)
            case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
                return (8, "4:2:2", .full, false)
            case kCVPixelFormatType_64RGBAHalf,
                 kCVPixelFormatType_Lossless_64RGBAHalf:
                return (16, "4:4:4", .full, true)
            case kCVPixelFormatType_30RGBLEPackedWideGamut,
                 kCVPixelFormatType_Lossless_30RGBLEPackedWideGamut:
                return (10, "4:4:4", .full, true)
            case kCVPixelFormatType_32BGRA,
                 kCVPixelFormatType_32ARGB,
                 kCVPixelFormatType_32RGBA,
                 kCVPixelFormatType_Lossless_32BGRA,
                 kCVPixelFormatType_Lossy_32BGRA:
                return (8, "4:4:4", .full, true)
            case kCMVideoCodecType_HEVC,
                 kCMVideoCodecType_HEVCWithAlpha,
                 kCMVideoCodecType_DolbyVisionHEVC,
                 kCMVideoCodecType_AV1,
                 kCMVideoCodecType_VP9,
                 0x68657631: // 'hev1'
                let defaultBits = (fmt == kCMVideoCodecType_DolbyVisionHEVC || hasHDROrLogTag) ? 10 : 8
                return (validBPC ?? defaultBits, "4:2:0", compressedRange, false)
            case kCMVideoCodecType_H264:
                return (validBPC ?? 8, "4:2:0", compressedRange, false)
            case kCMVideoCodecType_AppleProRes422HQ,
                 kCMVideoCodecType_AppleProRes422,
                 kCMVideoCodecType_AppleProRes422LT,
                 kCMVideoCodecType_AppleProRes422Proxy:
                return (validBPC ?? 10, "4:2:2", compressedRange, false)
            case kCMVideoCodecType_AppleProRes4444,
                 kCMVideoCodecType_AppleProRes4444XQ:
                let isYCbCr = !mat.isEmpty
                let r: Range = fullRangeVideo.map { $0 ? .full : .tv } ?? (isYCbCr ? .tv : .full)
                return (validBPC ?? 12, "4:4:4", r, !isYCbCr)
            case kCMVideoCodecType_AppleProResRAW,
                 kCMVideoCodecType_AppleProResRAWHQ:
                return (validBPC ?? 12, "4:4:4", .full, true)
            default:
                if !mat.isEmpty {
                    return (validBPC ?? (hasHDROrLogTag ? 10 : 8), "4:2:0", compressedRange, false)
                }
                return (validBPC ?? 8, "4:4:4", fullRangeVideo.map { $0 ? .full : .tv } ?? .full, true)
            }
        }()

        let space: Space = {
            if logTrc == (kCVImageBufferLogTransferFunction_AppleLog2 as String) || logTrc.localizedCaseInsensitiveContains("AppleLog2") {
                return .appleLog2
            }
            if logTrc == (kCVImageBufferLogTransferFunction_AppleLog as String) || logTrc.localizedCaseInsensitiveContains("AppleLog") {
                return .appleLog
            }
            if trc == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) {
                return .hlgBT2020
            }
            if trc == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) {
                return .pqBT2020
            }
            if trc == (kCVImageBufferTransferFunction_Linear as String) {
                return .linear
            }
            // Honor explicit P3-D65 and SDR (Rec.709 / sRGB) attachments before falling back to `hint`.
            if pri == (kCVImageBufferColorPrimaries_P3_D65 as String) {
                return .p3D65
            }
            if trc == (kCVImageBufferTransferFunction_ITU_R_709_2 as String)
                || trc == (kCVImageBufferTransferFunction_sRGB as String) {
                return .rec709
            }
            if pri == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String), trc.isEmpty, logTrc.isEmpty {
                return .rec709
            }
            if let hint { return hint }
            if pri == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) && trc.isEmpty && bits >= 10 {
                return .appleLog
            }
            return .rec709
        }()

        let matrix: Matrix = {
            if isRGB { return .rgb }
            if mat == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) {
                return .bt2020
            }
            if mat == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) {
                return .bt709
            }
            if mat == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) {
                return .bt601
            }
            if space == .appleLog || space == .appleLog2 || space == .hlgBT2020 || space == .pqBT2020 {
                return .bt2020
            }
            return .bt709
        }()

        let siting: ChromaSiting = {
            if isRGB { return .none }
            if chromaLoc == (kCVImageBufferChromaLocation_TopLeft as String) { return .topLeft }
            if chromaLoc == (kCVImageBufferChromaLocation_Center as String) { return .center }
            if chromaLoc == (kCVImageBufferChromaLocation_Left as String) { return .left }
            return (space == .hlgBT2020 || space == .pqBT2020) ? .topLeft : .left
        }()

        return ColorDescriptor(
            space: space, range: range, matrix: matrix, chromaSiting: siting,
            pixelFormat: fmt, pixelFormatFourCC: ColorScience.fourCC(fmt),
            bitDepth: bits, chromaSubsampling: sub,
            primariesTag: pri, transferTag: trc, logTransferTag: logTrc, ycbcrMatrixTag: mat
        )
    }
}

/// Parsed Adobe/Resolve `.cube` 1D or 3D LUT (red varies fastest in 3D, matching Metal `texture3d` `[r, g, b]`).
struct CubeLUT: Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case oneD, threeD }
    enum ParseError: Error, LocalizedError, Equatable {
        case invalidEncoding
        case missingSize
        case invalidSize(Int)
        case invalidDomain
        case malformedLine(Int, String)
        case wrongEntryCount(expected: Int, actual: Int)
        case nonFiniteValue(Int)

        var errorDescription: String? {
            switch self {
            case .invalidEncoding: "LUT file is not valid UTF-8 text."
            case .missingSize: "Missing LUT_3D_SIZE or LUT_1D_SIZE header."
            case .invalidSize(let n): "Unsupported LUT size \(n) (expected 2–65 for 3D, 2–4096 for 1D)."
            case .invalidDomain: "DOMAIN_MIN must be strictly less than DOMAIN_MAX."
            case .malformedLine(let line, let text): "Malformed LUT line \(line): \(text.prefix(120))"
            case .wrongEntryCount(let e, let a): "Expected \(e) RGB entries, found \(a)."
            case .nonFiniteValue(let line): "Non-finite number on line \(line)."
            }
        }
    }

    let title: String
    let kind: Kind
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// Flat RGB triplets (`count == entryCount * 3`), R fastest for 3D.
    let rgb: [Float]

    var entryCount: Int { kind == .threeD ? size * size * size : size }

    /// RGBA `Float` buffer ready to upload to a Metal `rgba32Float` (or convert to `rgba16Float`) texture.
    func rgba16Bytes() -> [UInt16] {
        var out = [UInt16](repeating: 0, count: entryCount * 4)
        let one = Float16(1.0).bitPattern
        let limit = Float(Float16.greatestFiniteMagnitude)
        for i in 0..<entryCount {
            let r = min(max(rgb[i * 3 + 0], -limit), limit)
            let g = min(max(rgb[i * 3 + 1], -limit), limit)
            let b = min(max(rgb[i * 3 + 2], -limit), limit)
            out[i * 4 + 0] = Float16(r).bitPattern
            out[i * 4 + 1] = Float16(g).bitPattern
            out[i * 4 + 2] = Float16(b).bitPattern
            out[i * 4 + 3] = one
        }
        return out
    }

    static func decodeText(_ data: Data) throws -> String {
        guard let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1) else {
            throw ParseError.invalidEncoding
        }
        return text
    }

    static func parse(data: Data, fallbackTitle: String = "Custom LUT") throws -> CubeLUT {
        try parse(string: decodeText(data), fallbackTitle: fallbackTitle)
    }

    static func excerpt(_ text: Substring) -> String {
        // Even one character can contain an unbounded run of combining marks.
        String(text.prefix(120).unicodeScalars.prefix(512))
    }

    static func parse(string: String, fallbackTitle: String = "Custom LUT") throws -> CubeLUT {
        var title = excerpt(fallbackTitle[...])
        var kind: Kind?
        var size = 0
        var dMin = SIMD3<Float>(0, 0, 0)
        var dMax = SIMD3<Float>(1, 1, 1)
        var values: [Float] = []

        // Until a size header arrives, no supported LUT can hold more than 65³ entries.
        var expected = 65 * 65 * 65
        var cursor = string.startIndex
        if string.hasPrefix("\u{FEFF}") { string.formIndex(after: &cursor) }
        let spaces = CharacterSet.whitespaces
        let scalars = string.unicodeScalars
        var lineNo = 0
        while cursor < string.endIndex {
            lineNo += 1
            if string[cursor].isNewline {
                string.formIndex(after: &cursor)
                continue
            }
            while cursor < string.endIndex, spaces.contains(scalars[cursor]) {
                scalars.formIndex(after: &cursor)
            }

            // Keep comments and titles out of the data limit. Never copy a whole long line.
            let start = cursor
            let isTitle = string[start...].hasPrefix("TITLE")
            let limit = string.utf8.index(start, offsetBy: 64 * 1024, limitedBy: string.endIndex) ?? string.endIndex
            while cursor < string.endIndex {
                let c = string[cursor]
                if c.isNewline || (!isTitle && c == "#") { break }
                string.formIndex(after: &cursor)
                if !isTitle && cursor > limit {
                    throw ParseError.malformedLine(lineNo, "Line exceeds 64 KiB.")
                }
            }
            let line = string[start..<cursor]
            if cursor < string.endIndex, string[cursor] == "#" {
                cursor = string[cursor...].firstIndex(where: \.isNewline) ?? string.endIndex
            }
            if cursor < string.endIndex { string.formIndex(after: &cursor) }
            if line.isEmpty { continue }

            if isTitle {
                var content = line.dropFirst(5).unicodeScalars.drop(while: spaces.contains)
                while let last = content.last, spaces.contains(last) { content.removeLast() }
                let rest = string[content.startIndex..<content.endIndex]
                if rest.hasPrefix("\""), let end = rest.dropFirst().firstIndex(of: "\"") {
                    title = excerpt(rest.dropFirst()[..<end])
                } else if !rest.isEmpty {
                    title = excerpt(rest)
                }
                continue
            }

            let noComment = line.trimmingCharacters(in: .whitespaces)
            if noComment.isEmpty { continue }
            let parts = noComment.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let head = parts.first else { continue }
            func malformedLine() -> ParseError {
                .malformedLine(lineNo, excerpt(noComment[...]))
            }

            switch head {
            case "LUT_3D_SIZE", "LUT_1D_SIZE":
                let is3D = head == "LUT_3D_SIZE"
                let sizes = is3D ? 2...65 : 2...4096
                guard parts.count == 2, let n = Int(parts[1]), sizes.contains(n) else {
                    throw ParseError.invalidSize(parts.count == 2 ? (Int(parts[1]) ?? -1) : -1)
                }
                kind = is3D ? .threeD : .oneD
                size = n
                expected = is3D ? n * n * n : n
                guard values.count <= expected * 3 else {
                    throw ParseError.wrongEntryCount(expected: expected, actual: values.count / 3)
                }
                values.reserveCapacity(expected * 3)
            case "DOMAIN_MIN":
                guard parts.count == 4, let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw malformedLine()
                }
                dMin = SIMD3<Float>(r, g, b)
            case "DOMAIN_MAX":
                guard parts.count == 4, let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw malformedLine()
                }
                dMax = SIMD3<Float>(r, g, b)
            case "LUT_1D_INPUT_RANGE", "LUT_3D_INPUT_RANGE":
                guard parts.count == 3, let lo = Float(parts[1]), let hi = Float(parts[2]), lo.isFinite, hi.isFinite else {
                    throw malformedLine()
                }
                dMin = SIMD3<Float>(repeating: lo)
                dMax = SIMD3<Float>(repeating: hi)
            default:
                guard parts.count == 3, let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                    throw malformedLine()
                }
                guard r.isFinite, g.isFinite, b.isFinite else {
                    throw ParseError.nonFiniteValue(lineNo)
                }
                if values.count >= expected * 3 {
                    guard kind != nil else { throw ParseError.missingSize }
                    throw ParseError.wrongEntryCount(expected: expected, actual: values.count / 3 + 1)
                }
                values.append(r); values.append(g); values.append(b)
            }
        }

        guard let resolvedKind = kind else { throw ParseError.missingSize }
        guard dMin.x < dMax.x, dMin.y < dMax.y, dMin.z < dMax.z else { throw ParseError.invalidDomain }
        let actual = values.count / 3
        guard actual == expected else { throw ParseError.wrongEntryCount(expected: expected, actual: actual) }
        return CubeLUT(title: title, kind: resolvedKind, size: size, domainMin: dMin, domainMax: dMax, rgb: values)
    }

    /// CPU linear (1D) or trilinear (3D) evaluation for testing and CPU previews.
    func sample(_ input: SIMD3<Float>) -> SIMD3<Float> {
        let u = simd_clamp((input - domainMin) / (domainMax - domainMin), SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1))
        let n = Float(size - 1)
        if kind == .oneD {
            func ch(_ t: Float, _ c: Int) -> Float {
                let p = t * n, i0 = min(Int(p), size - 1), i1 = min(i0 + 1, size - 1), f = p - Float(i0)
                return rgb[i0 * 3 + c] * (1 - f) + rgb[i1 * 3 + c] * f
            }
            return SIMD3<Float>(ch(u.x, 0), ch(u.y, 1), ch(u.z, 2))
        }
        let p = u * n
        let x0 = min(Int(p.x), size - 1), x1 = min(x0 + 1, size - 1)
        let y0 = min(Int(p.y), size - 1), y1 = min(y0 + 1, size - 1)
        let z0 = min(Int(p.z), size - 1), z1 = min(z0 + 1, size - 1)
        let fx = p.x - Float(x0), fy = p.y - Float(y0), fz = p.z - Float(z0)
        func at(_ x: Int, _ y: Int, _ z: Int) -> SIMD3<Float> {
            let i = ((z * size + y) * size + x) * 3
            return SIMD3<Float>(rgb[i], rgb[i + 1], rgb[i + 2])
        }
        let c00 = simd_mix(at(x0, y0, z0), at(x1, y0, z0), SIMD3<Float>(repeating: fx))
        let c10 = simd_mix(at(x0, y1, z0), at(x1, y1, z0), SIMD3<Float>(repeating: fx))
        let c01 = simd_mix(at(x0, y0, z1), at(x1, y0, z1), SIMD3<Float>(repeating: fx))
        let c11 = simd_mix(at(x0, y1, z1), at(x1, y1, z1), SIMD3<Float>(repeating: fx))
        let c0 = simd_mix(c00, c10, SIMD3<Float>(repeating: fy))
        let c1 = simd_mix(c01, c11, SIMD3<Float>(repeating: fy))
        return simd_mix(c0, c1, SIMD3<Float>(repeating: fz))
    }

    static func identity3D(size: Int = 17, title: String = "Identity") -> CubeLUT {
        let s = max(2, min(65, size))
        var v: [Float] = []
        v.reserveCapacity(s * s * s * 3)
        let d = Float(s - 1)
        for b in 0..<s { for g in 0..<s { for r in 0..<s {
            v.append(Float(r) / d); v.append(Float(g) / d); v.append(Float(b) / d)
        }}}
        return CubeLUT(title: title, kind: .threeD, size: s, domainMin: .zero, domainMax: .one, rgb: v)
    }
}