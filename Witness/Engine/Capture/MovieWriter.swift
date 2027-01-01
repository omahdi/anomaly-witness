import Foundation
import AVFoundation
import AudioToolbox
import CoreMedia
import CoreVideo
import VideoToolbox
import os

extension Setup.Codec {
    /// Corresponding `AVVideoCodecType` for QuickTime `.mov` writing.
    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .proResHQ: return .proRes422HQ
        case .proRes: return .proRes422
        case .proResLT: return .proRes422LT
        case .proResProxy: return .proRes422Proxy
        }
    }
}

/// Configuration for `MovieWriter` (`.mov` fragmented QuickTime writer).
struct MovieWriterConfig: @unchecked Sendable {
    var url: URL
    var width: Int
    var height: Int
    var fps: Double
    var codec: Setup.Codec
    var megabits: Int
    var colorSpace: ColorDescriptor.Space
    var bitDepth: Int
    var chromaSubsampling: String
    var rotationDeg: Int
    var audioTrackChannels: [Int]
    var audioSampleRate: Double
    var fragmentSeconds: Double
    var isInternalStorage: Bool
    var usePixelBufferAdaptor: Bool
    var sourcePixelFormat: OSType?
    var metadata: [AVMetadataItem]

    init(
        url: URL,
        width: Int,
        height: Int,
        fps: Double = 30.0,
        codec: Setup.Codec = .hevc,
        megabits: Int = 0,
        colorSpace: ColorDescriptor.Space = .rec709,
        bitDepth: Int = 8,
        chromaSubsampling: String = "4:2:0",
        rotationDeg: Int = 0,
        audioTrackChannels: [Int] = [],
        audioSampleRate: Double = 48_000,
        fragmentSeconds: Double = 2.0,
        isInternalStorage: Bool = true,
        usePixelBufferAdaptor: Bool = false,
        sourcePixelFormat: OSType? = nil,
        metadata: [AVMetadataItem] = []
    ) {
        self.url = url
        self.width = width
        self.height = height
        self.fps = fps
        self.codec = codec
        self.megabits = megabits
        self.colorSpace = colorSpace
        self.bitDepth = bitDepth
        self.chromaSubsampling = chromaSubsampling
        self.rotationDeg = rotationDeg
        self.audioTrackChannels = audioTrackChannels
        self.audioSampleRate = audioSampleRate
        self.fragmentSeconds = fragmentSeconds
        self.isInternalStorage = isInternalStorage
        self.usePixelBufferAdaptor = usePixelBufferAdaptor
        self.sourcePixelFormat = sourcePixelFormat
        self.metadata = metadata
    }
}

/// Thread-safe fragmented `.mov` `AVAssetWriter` wrapper.
/// - Always sets `movieFragmentInterval` (default 2 s, clamped >= 0.5 s), `movieTimeScale = 1_000_000`,
///   and `videoInput.mediaTimeScale = 1_000_000`.
/// - Disables frame reordering (`AVVideoAllowFrameReorderingKey = false`) for HEVC and H.264.
/// - Tracks `sessionStarted` separately from `firstPTS` so `firstPTS` is recorded ONLY after frame 0 appends.
/// - Enforces strictly increasing PTS on video and every audio track.
/// - Verifies `writer.canAdd(audioInput)` before storing an audio input so `markAsFinished()` never crashes.
final class MovieWriter: @unchecked Sendable {
    enum AppendResult: Equatable, Sendable {
        case appended(frameIndex: Int)
        case notReady
        case failed(String)
    }

    static let finishWritingTimeoutSeconds: Double = 15.0
    static let postFinishProbeTimeoutSeconds: Double = 5.0

    let actualCodecName: String
    let actualCodecType: AVVideoCodecType
    let rotationInFile: Int
    let url: URL

    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let audioInputs: [AVAssetWriterInput]
    /// Maps caller-supplied `trackIndex` (index in `config.audioTrackChannels`) to `audioInputs` index.
    private let audioSlotMap: [Int: Int]

    private let lock = NSLock()
    private var sessionStarted = false
    private var sessionStartPTS: CMTime?
    private var _firstPTS: CMTime?
    private var _lastPTS: CMTime?
    private var _writtenFrames = 0
    private var _lastAudioPTS: [CMTime?]
    private var _audioSamplesWritten: [Int]
    private var _lastError: Error?
    private var _canProvideSampleCursors: Bool?
    private var cachedImageFormatDesc: CMVideoFormatDescription?
    private var finishing = false
    private var finished = false
    private var _finishResult = false
    private var finishWaiters: [CheckedContinuation<Bool, Never>] = []

    var writtenFrames: Int { lock.withLock { _writtenFrames } }
    /// `true` once the underlying `AVAssetWriter` has entered terminal `.failed` status.
    var isTerminallyFailed: Bool { lock.withLock { writer.status == .failed } }
    var firstPTS: CMTime? { lock.withLock { _firstPTS } }
    var lastPTS: CMTime? { lock.withLock { _lastPTS } }
    var durationSeconds: Double {
        lock.withLock {
            guard let first = _firstPTS, let last = _lastPTS else { return 0 }
            let d = CMTimeSubtract(last, first).seconds
            return (d.isFinite && d > 0) ? d : 0
        }
    }
    /// Number of audio tracks actually added to the underlying `AVAssetWriter`.
    var activeAudioTrackCount: Int { audioInputs.count }
    /// Total PCM sample frames appended to each added audio track.
    var audioSamplesWritten: [Int] { lock.withLock { _audioSamplesWritten } }
    var lastError: Error? { lock.withLock { _lastError } }
    var canProvideSampleCursors: Bool? { lock.withLock { _canProvideSampleCursors } }
    var pixelBufferPool: CVPixelBufferPool? { lock.withLock { adaptor?.pixelBufferPool } }
    var isReadyForVideo: Bool {
        lock.withLock {
            !finishing && !finished && writer.status == .writing && videoInput.isReadyForMoreMediaData
        }
    }

    private init(
        url: URL,
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor?,
        audioInputs: [AVAssetWriterInput],
        audioSlotMap: [Int: Int],
        actualCodecType: AVVideoCodecType,
        actualCodecName: String,
        rotationInFile: Int
    ) {
        self.url = url
        self.writer = writer
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.audioInputs = audioInputs
        self.audioSlotMap = audioSlotMap
        self.actualCodecType = actualCodecType
        self.actualCodecName = actualCodecName
        self.rotationInFile = rotationInFile
        self._lastAudioPTS = Array(repeating: nil, count: audioInputs.count)
        self._audioSamplesWritten = Array(repeating: 0, count: audioInputs.count)
    }

    // MARK: - Factory

    /// Creates and starts a `MovieWriter`.
    /// On device: tries the requested codec, falls back from ProRes to HEVC, and falls back to H.264 if HEVC is unavailable.
    /// On Simulator: uses H.264 for speed, reliability, and clean sample cursors, reporting `actualCodecName = "H.264"` honestly.
    static func make(
        config: MovieWriterConfig,
        sourceFormatHint: CMFormatDescription? = nil,
        recommendedSettings: [String: Any] = [:]
    ) -> MovieWriter? {
        guard config.width > 0, config.height > 0 else {
            AppLogger.error("movie", "invalid dimensions \(config.width)x\(config.height) for \(config.url.lastPathComponent)")
            return nil
        }

        do {
            try FileManager.default.createDirectory(
                at: config.url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            AppLogger.error("movie", "failed to create dir for \(config.url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }

        struct Attempt {
            let codecType: AVVideoCodecType
            let hevcProfile: CFString?
            let colorMode: ColorMode
            let useRecommended: Bool
            let useHint: Bool
        }

        let requestedType = config.codec.avCodecType
        let isTenBit = isTenBitConfig(config)
        let isHDROrLog = isHDROrLogSpace(config.colorSpace)
        let hasColorProps = colorProperties(for: config.colorSpace) != nil
        let hasHint = sourceFormatHint != nil

        var attempts: [Attempt] = []

        func appendH264Attempts() {
            // H.264 is 8-bit SDR; omit Log/HLG/PQ color properties (or fall back to Rec.709)
            // so AVAssetWriter never rejects or fails append on unattached/SDR fallback buffers.
            let colorModes: [ColorMode] = isHDROrLog
                ? [.omit, .rec709]
                : (hasColorProps ? [.exact, .omit] : [.omit])
            for cm in colorModes {
                if hasHint, !config.usePixelBufferAdaptor, !isTenBit {
                    attempts.append(Attempt(codecType: .h264, hevcProfile: nil, colorMode: cm, useRecommended: false, useHint: true))
                }
                attempts.append(Attempt(codecType: .h264, hevcProfile: nil, colorMode: cm, useRecommended: false, useHint: false))
            }
        }

        #if targetEnvironment(simulator)
        appendH264Attempts()
        _ = requestedType
        #else
        if isProResCodec(requestedType) {
            let colorModes: [ColorMode] = hasColorProps ? [.exact, .omit] : [.omit]
            for cm in colorModes {
                attempts.append(Attempt(codecType: requestedType, hevcProfile: nil, colorMode: cm, useRecommended: true, useHint: hasHint))
            }
            if hasHint || !recommendedSettings.isEmpty {
                for cm in colorModes {
                    attempts.append(Attempt(codecType: requestedType, hevcProfile: nil, colorMode: cm, useRecommended: false, useHint: false))
                }
            }
        }

        // HEVC (primary or fallback from ProRes).
        // Query VideoToolbox up front because AVAssetWriter validates HEVC profiles lazily on frame 0.
        let hevcProfiles: [CFString]
        if isTenBit {
            if config.chromaSubsampling == "4:2:2",
               supportsHEVCMain42210(width: config.width, height: config.height) {
                hevcProfiles = [kVTProfileLevel_HEVC_Main42210_AutoLevel, kVTProfileLevel_HEVC_Main10_AutoLevel]
            } else {
                hevcProfiles = [kVTProfileLevel_HEVC_Main10_AutoLevel]
            }
        } else {
            hevcProfiles = [kVTProfileLevel_HEVC_Main_AutoLevel]
        }
        let hevcUseRec = (requestedType == .hevc)
        let hevcColorModes: [ColorMode] = hasColorProps ? [.exact, .omit] : [.omit]
        for profile in hevcProfiles {
            for cm in hevcColorModes {
                attempts.append(Attempt(codecType: .hevc, hevcProfile: profile, colorMode: cm, useRecommended: hevcUseRec, useHint: hasHint))
            }
        }
        if hasHint || (hevcUseRec && !recommendedSettings.isEmpty) {
            for cm in hevcColorModes {
                attempts.append(Attempt(codecType: .hevc, hevcProfile: hevcProfiles.last, colorMode: cm, useRecommended: false, useHint: false))
            }
        }

        appendH264Attempts()
        #endif

        for (idx, attempt) in attempts.enumerated() {
            let settings = makeVideoSettings(
                config: config,
                codecType: attempt.codecType,
                hevcProfile: attempt.hevcProfile,
                colorMode: attempt.colorMode,
                recommended: attempt.useRecommended ? recommendedSettings : [:]
            )
            let hint = attempt.useHint ? sourceFormatHint : nil
            if let created = buildWriter(config: config, codecType: attempt.codecType, videoSettings: settings, sourceFormatHint: hint) {
                if idx > 0 || attempt.codecType != config.codec.avCodecType {
                    AppLogger.info(
                        "movie",
                        "\(config.url.lastPathComponent): opened as \(created.actualCodecName) (requested \(config.codec.name), color=\(attempt.colorMode), attempt=\(idx + 1))"
                    )
                }
                return created
            }
            try? FileManager.default.removeItem(at: config.url)
        }

        AppLogger.error("movie", "all writer configurations failed for \(config.url.lastPathComponent)")
        return nil
    }

    // MARK: - Settings & Color Properties

    enum ColorMode: Sendable {
        case exact
        case rec709
        case omit
    }

    /// Exact `AVVideoColorPropertiesKey` dictionary honoring iOS 27 `AVVideoLogTransferFunctionKey` rules
    /// (and omitting `AVVideoColorPropertiesKey` for Apple Log / Log 2 on iOS 26).
    static func colorProperties(for space: ColorDescriptor.Space) -> [String: Any]? {
        switch space {
        case .appleLog:
            if #available(iOS 27.0, *) {
                // BT.2020 primaries + AppleLog + BT.2020 YCbCr; NO AVVideoTransferFunctionKey.
                return [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                    AVVideoLogTransferFunctionKey: AVVideoLogTransferFunction_AppleLog,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
                ]
            }
            return nil
        case .appleLog2:
            if #available(iOS 27.0, *) {
                // AppleLog2 + BT.2020 YCbCr; NO primaries, NO AVVideoTransferFunctionKey.
                return [
                    AVVideoLogTransferFunctionKey: AVVideoLogTransferFunction_AppleLog2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
                ]
            }
            return nil
        case .hlgBT2020:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_2100_HLG,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        case .pqBT2020:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_SMPTE_ST_2084_PQ,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020,
            ]
        case .p3D65:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        case .rec709:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        case .linear:
            return [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_Linear,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ]
        }
    }

    static func makeVideoSettings(
        config: MovieWriterConfig,
        codecType: AVVideoCodecType,
        hevcProfile: CFString? = nil,
        colorMode: ColorMode = .exact,
        recommended: [String: Any] = [:]
    ) -> [String: Any] {
        let safeFPS = (config.fps.isFinite && config.fps > 0) ? config.fps : 30.0
        var settings = recommended
        settings[AVVideoCodecKey] = codecType
        settings[AVVideoWidthKey] = config.width
        settings[AVVideoHeightKey] = config.height

        switch colorMode {
        case .exact:
            if let props = colorProperties(for: config.colorSpace) {
                settings[AVVideoColorPropertiesKey] = props
            } else {
                settings.removeValue(forKey: AVVideoColorPropertiesKey)
            }
        case .rec709:
            if let props = colorProperties(for: .rec709) {
                settings[AVVideoColorPropertiesKey] = props
            }
        case .omit:
            settings.removeValue(forKey: AVVideoColorPropertiesKey)
        }

        if isProResCodec(codecType) {
            // ProRes uses fixed-rate intra coding; never attach an HEVC compression properties dict.
            settings.removeValue(forKey: AVVideoCompressionPropertiesKey)
            return settings
        }

        let targetMbps: Int = {
            // When falling back from ProRes to HEVC/H.264, pick the HEVC-appropriate rate instead of ProRes Mbps.
            if config.codec == .hevc, config.megabits > 0 {
                return max(1, config.megabits)
            }
            let autoCam = Setup.Camera(
                lens: "wide",
                width: config.width,
                height: config.height,
                fps: safeFPS,
                codec: .hevc
            )
            return max(1, autoCam.suits)
        }()

        var comp = (settings[AVVideoCompressionPropertiesKey] as? [String: Any]) ?? [:]
        comp[AVVideoAllowFrameReorderingKey] = false
        comp[AVVideoAverageBitRateKey] = targetMbps * 1_000_000
        comp[AVVideoExpectedSourceFrameRateKey] = safeFPS
        comp[AVVideoMaxKeyFrameIntervalKey] = max(1, Int((safeFPS / 2.0).rounded()))

        if codecType == .hevc {
            let profile: CFString = hevcProfile ?? (
                isTenBitConfig(config)
                    ? ((config.chromaSubsampling == "4:2:2" && supportsHEVCMain42210(width: config.width, height: config.height))
                        ? kVTProfileLevel_HEVC_Main42210_AutoLevel
                        : kVTProfileLevel_HEVC_Main10_AutoLevel)
                    : kVTProfileLevel_HEVC_Main_AutoLevel
            )
            comp[AVVideoProfileLevelKey] = profile
        } else {
            // Let VideoToolbox select the compatible H.264 profile/level for any resolution.
            comp.removeValue(forKey: AVVideoProfileLevelKey)
        }

        settings[AVVideoCompressionPropertiesKey] = comp
        return settings
    }

    static func codecDisplayName(_ codecType: AVVideoCodecType) -> String {
        switch codecType {
        case .hevc: return "HEVC"
        case .h264: return "H.264"
        case .proRes422HQ: return "ProRes 422 HQ"
        case .proRes422: return "ProRes 422"
        case .proRes422LT: return "ProRes 422 LT"
        case .proRes422Proxy: return "ProRes Proxy"
        default: return codecType.rawValue
        }
    }

    /// Returns `true` only when the device's HEVC encoder explicitly advertises
    /// `kVTProfileLevel_HEVC_Main42210_AutoLevel` for the given dimensions.
    static func supportsHEVCMain42210(width: Int, height: Int) -> Bool {
        #if targetEnvironment(simulator)
        _ = (width, height)
        return false
        #else
        let w = Int32(clamping: max(16, width))
        let h = Int32(clamping: max(16, height))
        var encoderID: CFString?
        var supportedProps: CFDictionary?
        let status = VTCopySupportedPropertyDictionaryForEncoder(
            width: w,
            height: h,
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            encoderIDOut: &encoderID,
            supportedPropertiesOut: &supportedProps
        )
        guard status == noErr,
              let props = supportedProps as? [CFString: Any],
              let profileEntry = props[kVTCompressionPropertyKey_ProfileLevel] as? [CFString: Any],
              let values = profileEntry[kVTPropertySupportedValueListKey] as? [Any] else {
            return false
        }
        let target = kVTProfileLevel_HEVC_Main42210_AutoLevel as String
        return values.contains { ($0 as? String) == target }
        #endif
    }

    private static func isProResCodec(_ codecType: AVVideoCodecType) -> Bool {
        codecType == .proRes422HQ
            || codecType == .proRes422
            || codecType == .proRes422LT
            || codecType == .proRes422Proxy
            || codecType == .proRes4444
            || codecType == .appleProRes4444XQ
    }

    private static func isHDROrLogSpace(_ space: ColorDescriptor.Space) -> Bool {
        switch space {
        case .appleLog, .appleLog2, .hlgBT2020, .pqBT2020, .linear:
            return true
        case .p3D65, .rec709:
            return false
        }
    }

    private static func isTenBitConfig(_ config: MovieWriterConfig) -> Bool {
        if config.bitDepth >= 10 { return true }
        switch config.colorSpace {
        case .appleLog, .appleLog2, .hlgBT2020, .pqBT2020:
            return true
        case .p3D65, .rec709, .linear:
            return false
        }
    }

    private static func buildWriter(
        config: MovieWriterConfig,
        codecType: AVVideoCodecType,
        videoSettings: [String: Any],
        sourceFormatHint: CMFormatDescription?,
        allowProVideoStorage: Bool = true
    ) -> MovieWriter? {
        try? FileManager.default.removeItem(at: config.url)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: config.url, fileType: .mov)
        } catch {
            AppLogger.warn("movie", "AVAssetWriter init failed for \(config.url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }

        var canApplyVideo = false
        let checked = softLeaf("writer.canApply.\(codecType.rawValue)", onError: { AppLogger.debug("movie", $0) }) {
            canApplyVideo = writer.canApply(outputSettings: videoSettings, forMediaType: .video)
        }
        guard checked, canApplyVideo else { return nil }

        let fragSec = config.fragmentSeconds.isFinite ? max(0.5, config.fragmentSeconds) : 2.0
        writer.movieFragmentInterval = CMTime(seconds: fragSec, preferredTimescale: 600)
        writer.initialMovieFragmentInterval = CMTime(seconds: min(0.5, fragSec), preferredTimescale: 600)
        writer.movieTimeScale = 1_000_000

        if !config.metadata.isEmpty {
            softLeaf("writer.metadata", onError: { AppLogger.warn("movie", $0) }) {
                writer.metadata = config.metadata
            }
        }

        let isProRes = isProResCodec(codecType)
        var enabledProVideoStorage = false
        if #available(iOS 27.0, *), ShippedAPI.proVideoStorageBusyReasons,
           allowProVideoStorage,
           config.isInternalStorage,
           isProRes,
           writer.isProVideoStorageSupported,
           AVProVideoStorage.isSupported,
           AVProVideoStorage.shared?.busyReasons.isEmpty == true,
           (AVProVideoStorage.shared?.remainingCapacity ?? 0) > 0 {
            enabledProVideoStorage = softLeaf("writer.usesProVideoStorage", onError: { AppLogger.warn("movie", $0) }) {
                writer.usesProVideoStorage = true
            }
        }

        var maybeVideoInput: AVAssetWriterInput?
        let madeInput = softLeaf("writer.videoInput.\(codecType.rawValue)", onError: { AppLogger.debug("movie", $0) }) {
            maybeVideoInput = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: videoSettings,
                sourceFormatHint: sourceFormatHint
            )
        }
        guard madeInput, let videoInput = maybeVideoInput else { return nil }

        let normalizedRot = ((config.rotationDeg % 360) + 360) % 360
        videoInput.expectsMediaDataInRealTime = true
        videoInput.mediaTimeScale = 1_000_000
        videoInput.transform = TurnMath.transform(
            clockwiseDegrees: normalizedRot,
            width: config.width,
            height: config.height
        )

        var adaptor: AVAssetWriterInputPixelBufferAdaptor?
        if config.usePixelBufferAdaptor {
            let pixelFormat = config.sourcePixelFormat ?? kCVPixelFormatType_32BGRA
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: config.width,
                kCVPixelBufferHeightKey as String: config.height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            let madeAdaptor = softLeaf("writer.pixelBufferAdaptor", onError: { AppLogger.warn("movie", $0) }) {
                adaptor = AVAssetWriterInputPixelBufferAdaptor(
                    assetWriterInput: videoInput,
                    sourcePixelBufferAttributes: attrs
                )
            }
            guard madeAdaptor, adaptor != nil else { return nil }
        }

        guard writer.canAdd(videoInput) else { return nil }
        guard softLeaf("writer.addVideo", onError: { AppLogger.warn("movie", $0) }, { writer.add(videoInput) }) else {
            return nil
        }

        // 24-bit packed little-endian LPCM audio tracks (e.g. 0:a:0 and 0:a:1).
        let sampleRate = (config.audioSampleRate.isFinite && config.audioSampleRate > 0) ? config.audioSampleRate : 48_000
        var addedAudio: [AVAssetWriterInput] = []
        var slotMap: [Int: Int] = [:]
        for (reqIdx, rawChannels) in config.audioTrackChannels.enumerated() {
            let channels = max(0, rawChannels)
            guard channels > 0 else { continue }
            var pcm: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 24,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
            if channels > 2 {
                var layout = AudioChannelLayout()
                layout.mChannelLayoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)
                pcm[AVChannelLayoutKey] = withUnsafeBytes(of: &layout) { Data($0) }
            }
            var canApplyAudio = false
            softLeaf("writer.canApplyAudio.\(reqIdx)") {
                canApplyAudio = writer.canApply(outputSettings: pcm, forMediaType: .audio)
            }
            guard canApplyAudio else {
                AppLogger.warn("movie", "\(config.url.lastPathComponent): audio track \(reqIdx) (\(channels)ch) settings refused")
                continue
            }
            var maybeAudio: AVAssetWriterInput?
            softLeaf("writer.audioInput.\(reqIdx)") {
                maybeAudio = AVAssetWriterInput(mediaType: .audio, outputSettings: pcm)
            }
            guard let audioInput = maybeAudio else { continue }
            audioInput.expectsMediaDataInRealTime = true
            // Strictly verify canAdd BEFORE adding and BEFORE storing (so markAsFinished never crashes).
            guard writer.canAdd(audioInput) else {
                AppLogger.warn("movie", "\(config.url.lastPathComponent): writer.canAdd refused audio track \(reqIdx)")
                continue
            }
            let added = softLeaf("writer.addAudio.\(reqIdx)", onError: { AppLogger.warn("movie", $0) }) {
                writer.add(audioInput)
            }
            if added {
                slotMap[reqIdx] = addedAudio.count
                addedAudio.append(audioInput)
            }
        }

        var started = false
        let startOK = softLeaf("writer.startWriting.\(codecType.rawValue)", onError: { AppLogger.warn("movie", $0) }) {
            started = writer.startWriting()
        }
        guard startOK, started else {
            AppLogger.warn(
                "movie",
                "\(config.url.lastPathComponent) startWriting failed for \(codecType.rawValue)\(enabledProVideoStorage ? " (usesProVideoStorage=true)" : ""): \(writer.error?.localizedDescription ?? "unknown")"
            )
            if enabledProVideoStorage {
                AppLogger.info("movie", "\(config.url.lastPathComponent): retrying \(codecType.rawValue) with usesProVideoStorage=false")
                return buildWriter(
                    config: config,
                    codecType: codecType,
                    videoSettings: videoSettings,
                    sourceFormatHint: sourceFormatHint,
                    allowProVideoStorage: false
                )
            }
            return nil
        }

        return MovieWriter(
            url: config.url,
            writer: writer,
            videoInput: videoInput,
            adaptor: adaptor,
            audioInputs: addedAudio,
            audioSlotMap: slotMap,
            actualCodecType: codecType,
            actualCodecName: codecDisplayName(codecType),
            rotationInFile: normalizedRot
        )
    }

    // MARK: - Appending

    func appendVideo(_ sampleBuffer: CMSampleBuffer) -> AppendResult {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if adaptor != nil {
            guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return .failed("sample buffer has no image buffer for pixel-buffer adaptor")
            }
            return appendPixelBuffer(pb, pts: pts)
        }
        guard pts.isNumeric else { return .failed("non-numeric video PTS") }

        lock.lock()
        defer { lock.unlock() }

        if let rejection = prepareForVideoAppendLocked(pts: pts) {
            return rejection
        }

        var ok = false
        let ran = softLeaf("writer.appendVideo", onError: { AppLogger.warn("movie", $0) }) {
            ok = videoInput.append(sampleBuffer)
        }
        guard ran, ok else {
            _lastError = writer.error
            return .failed(writer.error?.localizedDescription ?? "videoInput.append returned false")
        }
        return commitVideoAppendLocked(pts: pts)
    }

    func appendPixelBuffer(_ pixelBuffer: CVPixelBuffer, pts: CMTime) -> AppendResult {
        guard pts.isNumeric else { return .failed("non-numeric pixel buffer PTS") }

        lock.lock()
        defer { lock.unlock() }

        if let adaptor {
            if let rejection = prepareForVideoAppendLocked(pts: pts) {
                return rejection
            }
            var ok = false
            let ran = softLeaf("writer.appendPixelBuffer", onError: { AppLogger.warn("movie", $0) }) {
                ok = adaptor.append(pixelBuffer, withPresentationTime: pts)
            }
            guard ran, ok else {
                _lastError = writer.error
                return .failed(writer.error?.localizedDescription ?? "adaptor.append returned false")
            }
            return commitVideoAppendLocked(pts: pts)
        }

        // Fallback when writer was created without `usePixelBufferAdaptor`:
        // wrap the CVPixelBuffer into a CMSampleBuffer BEFORE calling startSession.
        guard !finishing, !finished else { return .failed("writer already finishing") }
        guard writer.status == .writing else {
            _lastError = writer.error
            return .failed(writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)")
        }
        guard videoInput.isReadyForMoreMediaData else { return .notReady }

        let fd: CMVideoFormatDescription
        if let cached = cachedImageFormatDesc,
           CMVideoFormatDescriptionMatchesImageBuffer(cached, imageBuffer: pixelBuffer) {
            fd = cached
        } else {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &created
            ) == noErr, let created else {
                return .failed("could not create format description for pixel buffer")
            }
            cachedImageFormatDesc = created
            fd = created
        }
        guard let sb = Self.makeSampleBuffer(pixelBuffer: pixelBuffer, pts: pts, formatDescription: fd) else {
            return .failed("could not wrap pixel buffer into CMSampleBuffer")
        }
        if let rejection = prepareForVideoAppendLocked(pts: pts) {
            return rejection
        }
        var ok = false
        let ran = softLeaf("writer.appendWrappedPB", onError: { AppLogger.warn("movie", $0) }) {
            ok = videoInput.append(sb)
        }
        guard ran, ok else {
            _lastError = writer.error
            return .failed(writer.error?.localizedDescription ?? "videoInput.append returned false")
        }
        return commitVideoAppendLocked(pts: pts)
    }

    @discardableResult
    func appendAudio(_ sampleBuffer: CMSampleBuffer, trackIndex: Int = 0) -> Bool {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard pts.isNumeric else { return false }

        lock.lock()
        defer { lock.unlock() }

        guard !finishing, !finished,
              sessionStarted,
              let first = _firstPTS,
              let slot = audioSlotMap[trackIndex],
              audioInputs.indices.contains(slot),
              writer.status == .writing else {
            return false
        }
        if CMTimeCompare(pts, first) < 0 {
            // Accept a PCM buffer that straddles `firstPTS` when the session started at `firstPTS`
            // so AVAssetWriter trims only pre-session samples instead of leaving a leading gap.
            let dur = CMSampleBufferGetDuration(sampleBuffer)
            guard let start = sessionStartPTS,
                  CMTimeCompare(start, first) == 0,
                  dur.isNumeric,
                  CMTimeCompare(dur, .zero) > 0,
                  CMTimeCompare(CMTimeAdd(pts, dur), first) > 0 else {
                return false
            }
        }
        if let prev = _lastAudioPTS[slot], CMTimeCompare(pts, prev) <= 0 {
            return false
        }
        let input = audioInputs[slot]
        guard input.isReadyForMoreMediaData else { return false }

        var ok = false
        let ran = softLeaf("writer.appendAudio.\(trackIndex)", onError: { AppLogger.warn("movie", $0) }) {
            ok = input.append(sampleBuffer)
        }
        guard ran, ok else {
            _lastError = writer.error
            return false
        }
        _lastAudioPTS[slot] = pts
        _audioSamplesWritten[slot] += max(1, CMSampleBufferGetNumSamples(sampleBuffer))
        return true
    }

    private func prepareForVideoAppendLocked(pts: CMTime) -> AppendResult? {
        guard !finishing, !finished else { return .failed("writer already finishing") }
        guard writer.status == .writing else {
            _lastError = writer.error
            return .failed(writer.error?.localizedDescription ?? "writer status \(writer.status.rawValue)")
        }
        guard videoInput.isReadyForMoreMediaData else { return .notReady }
        if let last = _lastPTS, CMTimeCompare(pts, last) <= 0 {
            return .failed("non-monotonic PTS (\(pts.seconds) <= \(last.seconds))")
        }
        if let start = sessionStartPTS, CMTimeCompare(pts, start) < 0 {
            return .failed("PTS before session start (\(pts.seconds) < \(start.seconds))")
        }
        if !sessionStarted {
            let ok = softLeaf("writer.startSession", onError: { AppLogger.error("movie", $0) }) {
                writer.startSession(atSourceTime: pts)
            }
            guard ok else {
                _lastError = writer.error
                return .failed("startSession threw")
            }
            sessionStarted = true
            sessionStartPTS = pts
        }
        return nil
    }

    private func commitVideoAppendLocked(pts: CMTime) -> AppendResult {
        // Set `firstPTS` ONLY after frame 0 append succeeds.
        if _firstPTS == nil {
            _firstPTS = pts
        }
        _lastPTS = pts
        let idx = _writtenFrames
        _writtenFrames += 1
        return .appended(frameIndex: idx)
    }

    // MARK: - Finalize

    private enum ProbeOutcome: Sendable {
        case videoTrack(canProvideSampleCursors: Bool)
        case noVideoTrack
        case failed(String)
        case timedOut
    }

    /// Synchronously cancels an in-progress writer (e.g. when take startup aborts before rolling).
    /// Removes the output file when 0 frames were written; preserves files with written frames so
    /// flushed fragments remain recoverable.
    func cancelWriting() {
        let (waiters, shouldCancel, shouldRemove): ([CheckedContinuation<Bool, Never>], Bool, Bool) = lock.withLock {
            if finished { return ([], false, false) }
            finishing = true
            let needsCancel = (writer.status == .writing)
            _lastError = writer.error
            _finishResult = false
            finished = true
            let remove = (_writtenFrames == 0)
            let pending = finishWaiters
            finishWaiters.removeAll()
            return (pending, needsCancel, remove)
        }
        if shouldCancel {
            // Invoke cancelWriting() outside `lock` so a stalled SSD/mediaserverd cannot block callers.
            let targetURL = url
            DispatchQueue.global(qos: .utility).async { [self] in
                softLeaf("writer.cancelWriting") {
                    if self.writer.status == .writing { self.writer.cancelWriting() }
                }
                if shouldRemove {
                    try? FileManager.default.removeItem(at: targetURL)
                }
            }
        } else if shouldRemove {
            try? FileManager.default.removeItem(at: url)
        }
        for waiter in waiters { waiter.resume(returning: false) }
    }

    /// Finalizes the `.mov`, checks `writer.status == .completed`, logs any `writer.error`,
    /// and verifies `canProvideSampleCursors` on the resulting video track (both bounded by timeouts).
    func finish() async -> Bool {
        enum Action { case alreadyDone(Bool), wait, cancel(needsCancel: Bool, removeFile: Bool), complete }
        let action: Action = lock.withLock {
            if finished { return .alreadyDone(_finishResult) }
            if finishing { return .wait }
            finishing = true
            guard writer.status == .writing, sessionStarted, _firstPTS != nil, _writtenFrames > 0 else {
                _lastError = writer.error
                let reason = writer.error?.localizedDescription ?? "no frames written (status \(writer.status.rawValue))"
                AppLogger.warn("movie", "\(url.lastPathComponent) cancelled: \(reason)")
                let needsCancel = (writer.status == .writing)
                _finishResult = false
                finished = true
                return .cancel(needsCancel: needsCancel, removeFile: _writtenFrames == 0)
            }
            return .complete
        }

        switch action {
        case .alreadyDone(let ok): return ok
        case .wait:
            return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                let resolved: Bool? = lock.withLock {
                    if finished { return _finishResult }
                    finishWaiters.append(cont)
                    return nil
                }
                if let resolved { cont.resume(returning: resolved) }
            }
        case .cancel(let needsCancel, let removeFile):
            if needsCancel {
                let targetURL = url
                DispatchQueue.global(qos: .utility).async { [self] in
                    softLeaf("writer.cancelWriting") {
                        if self.writer.status == .writing { self.writer.cancelWriting() }
                    }
                    if removeFile {
                        try? FileManager.default.removeItem(at: targetURL)
                    }
                }
            } else if removeFile {
                try? FileManager.default.removeItem(at: url)
            }
            return false
        case .complete:
            // `finishing = true` was set under `lock`, so no `append()` is active or can start.
            softLeaf("videoInput.markAsFinished", onError: { AppLogger.warn("movie", $0) }) {
                videoInput.markAsFinished()
            }
            for (i, a) in audioInputs.enumerated() {
                softLeaf("audioInput.\(i).markAsFinished", onError: { AppLogger.warn("movie", $0) }) {
                    a.markAsFinished()
                }
            }
        }

        let w = writer
        let fileName = url.lastPathComponent
        let finishTimeout = Self.finishWritingTimeoutSeconds
        let timedOut: Bool = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let timeoutItem = DispatchWorkItem {
                let won = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard won else { return }
                AppLogger.error("movie", "\(fileName) finishWriting timed out after \(Int(finishTimeout))s; cancelling writer")
                cont.resume(returning: true)
            }
            let resumeDone: () -> Void = {
                timeoutItem.cancel()
                let should = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if should { cont.resume(returning: false) }
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + finishTimeout,
                execute: timeoutItem
            )
            let started = softLeaf("writer.finishWriting", onError: { AppLogger.error("movie", $0) }) {
                w.finishWriting { resumeDone() }
            }
            if !started { resumeDone() }
        }

        let status = w.status
        let completed = !timedOut && (status == .completed)
        let err: Error? = timedOut
            ? (w.error ?? NSError(
                domain: "anomaly.witness.MovieWriter",
                code: -1001,
                userInfo: [NSLocalizedDescriptionKey: "finishWriting timed out after \(Int(finishTimeout))s"]
            ))
            : w.error
        if !completed {
            let (waiters, alreadyFinished): ([CheckedContinuation<Bool, Never>], Bool) = lock.withLock {
                let wasFinished = finished
                _lastError = err
                if !finished {
                    _finishResult = false
                    finished = true
                }
                let pending = finishWaiters
                finishWaiters.removeAll()
                return (pending, wasFinished)
            }
            if timedOut && !alreadyFinished {
                // Cancel asynchronously without holding `lock` so a wedged SSD/mediaserverd cannot block resumption.
                DispatchQueue.global(qos: .utility).async { [self] in
                    softLeaf("writer.finishTimeoutCancel") {
                        if self.writer.status == .writing { self.writer.cancelWriting() }
                    }
                }
            }
            AppLogger.error(
                "movie",
                "\(fileName) finishWriting failed (status \(status.rawValue)): \(err?.localizedDescription ?? "unknown error")"
            )
            for waiter in waiters { waiter.resume(returning: false) }
            return false
        }

        // Verify a video track exists and check sample cursor availability with a bounded timeout.
        // Uses a detached task + continuation (not withTaskGroup) so a stalled AVURLAsset load
        // that ignores cancellation cannot block stop paths.
        let probeURL = url
        let probeTimeout = Self.postFinishProbeTimeoutSeconds
        let probeOutcome: ProbeOutcome = await withCheckedContinuation { (cont: CheckedContinuation<ProbeOutcome, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let finishProbe: @Sendable (ProbeOutcome) -> Void = { outcome in
                let should = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if should { cont.resume(returning: outcome) }
            }
            let probeTask = Task.detached(priority: .userInitiated) {
                let asset = AVURLAsset(url: probeURL)
                do {
                    let tracks = try await asset.loadTracks(withMediaType: .video)
                    guard let videoTrack = tracks.first else {
                        finishProbe(.noVideoTrack)
                        return
                    }
                    let cursors = try await videoTrack.load(.canProvideSampleCursors)
                    finishProbe(.videoTrack(canProvideSampleCursors: cursors))
                } catch {
                    finishProbe(.failed(error.localizedDescription))
                }
            }
            let timeoutItem = DispatchWorkItem {
                probeTask.cancel()
                finishProbe(.timedOut)
            }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + probeTimeout,
                execute: timeoutItem
            )
            Task.detached(priority: .utility) {
                _ = await probeTask.result
                timeoutItem.cancel()
            }
        }

        switch probeOutcome {
        case .videoTrack(let cursors):
            lock.withLock { _canProvideSampleCursors = cursors }
            if !cursors {
                AppLogger.warn("movie", "\(fileName): finalized track reports canProvideSampleCursors == false")
            }
        case .noVideoTrack:
            let noTrackErr = NSError(
                domain: "anomaly.witness.MovieWriter",
                code: -1002,
                userInfo: [NSLocalizedDescriptionKey: "Finalized movie contains no video track"]
            )
            let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
                _canProvideSampleCursors = false
                _lastError = noTrackErr
                if !finished {
                    _finishResult = false
                    finished = true
                }
                let pending = finishWaiters
                finishWaiters.removeAll()
                return pending
            }
            AppLogger.error("movie", "\(fileName): finalized movie contains no video track")
            for waiter in waiters { waiter.resume(returning: false) }
            return false
        case .failed(let message):
            AppLogger.warn("movie", "\(fileName): sample cursor check failed: \(message)")
        case .timedOut:
            AppLogger.warn("movie", "\(fileName): sample cursor check timed out after \(Int(probeTimeout))s")
        }

        let (finalOK, waiters): (Bool, [CheckedContinuation<Bool, Never>]) = lock.withLock {
            _lastError = err
            if !finished {
                _finishResult = true
                finished = true
            }
            let pending = finishWaiters
            finishWaiters.removeAll()
            return (_finishResult, pending)
        }
        for waiter in waiters { waiter.resume(returning: finalOK) }
        return finalOK
    }

    // MARK: - Sample Buffer Helpers

    static func makeSampleBuffer(
        pixelBuffer: CVPixelBuffer,
        pts: CMTime,
        duration: CMTime = .invalid,
        formatDescription: CMFormatDescription
    ) -> CMSampleBuffer? {
        guard pts.isNumeric else { return nil }
        var timing = CMSampleTimingInfo(
            duration: duration,
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &out
        )
        return status == noErr ? out : nil
    }

    /// Returns a copy of `sb` with its presentation timestamp shifted to `pts` (preserving per-sample
    /// duration for multi-sample PCM audio buffers when `duration == nil`).
    static func retimedSampleBuffer(_ sb: CMSampleBuffer, pts: CMTime, duration: CMTime? = nil) -> CMSampleBuffer? {
        guard pts.isNumeric else { return nil }
        let origPTS = CMSampleBufferGetPresentationTimeStamp(sb)
        if duration == nil, origPTS.isNumeric, origPTS.value == pts.value, origPTS.timescale == pts.timescale {
            return sb
        }

        var count: CMItemCount = 0
        let queryStatus = CMSampleBufferGetSampleTimingInfoArray(
            sb,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        )

        var timings: [CMSampleTimingInfo]
        if queryStatus == noErr, count > 0 {
            let blank = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
            timings = Array(repeating: blank, count: Int(count))
            var filled: CMItemCount = 0
            let fillStatus = CMSampleBufferGetSampleTimingInfoArray(
                sb,
                entryCount: count,
                arrayToFill: &timings,
                entriesNeededOut: &filled
            )
            guard fillStatus == noErr, filled > 0 else { return nil }
            if timings.count == 1 {
                let delta = origPTS.isNumeric ? CMTimeSubtract(pts, origPTS) : .zero
                timings[0].presentationTimeStamp = pts
                if let duration { timings[0].duration = duration }
                if timings[0].decodeTimeStamp.isNumeric, origPTS.isNumeric {
                    timings[0].decodeTimeStamp = CMTimeAdd(timings[0].decodeTimeStamp, delta)
                } else {
                    timings[0].decodeTimeStamp = .invalid
                }
            } else {
                let delta = origPTS.isNumeric ? CMTimeSubtract(pts, origPTS) : .zero
                for i in timings.indices {
                    if timings[i].presentationTimeStamp.isNumeric, origPTS.isNumeric {
                        timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, delta)
                    } else if i == 0 {
                        timings[i].presentationTimeStamp = pts
                    }
                    if timings[i].decodeTimeStamp.isNumeric, origPTS.isNumeric {
                        timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, delta)
                    }
                    if let duration { timings[i].duration = duration }
                }
            }
        } else {
            let numSamples = CMSampleBufferGetNumSamples(sb)
            let fallbackDur: CMTime = duration ?? (numSamples <= 1 ? CMSampleBufferGetDuration(sb) : .invalid)
            timings = [CMSampleTimingInfo(duration: fallbackDur, presentationTimeStamp: pts, decodeTimeStamp: .invalid)]
        }

        var out: CMSampleBuffer?
        let status = timings.withUnsafeBufferPointer { ptr -> OSStatus in
            guard let base = ptr.baseAddress else { return -1 }
            return CMSampleBufferCreateCopyWithNewTiming(
                allocator: kCFAllocatorDefault,
                sampleBuffer: sb,
                sampleTimingEntryCount: CMItemCount(ptr.count),
                sampleTimingArray: base,
                sampleBufferOut: &out
            )
        }
        return status == noErr ? out : nil
    }

    // MARK: - In-Place `tkhd` Transform Patcher

    /// Patches the 36-byte display matrix inside the `moov/trak/tkhd` box of every video track
    /// in a finished `.mov`/`.mp4` using overflow-safe `UInt64` box walking.
    static func patchTKHDTransform(url: URL, clockwiseDegrees: Int) -> Bool {
        guard let handle = try? FileHandle(forUpdating: url),
              let fileEnd = try? handle.seekToEnd() else {
            return false
        }
        defer { try? handle.close() }

        func readBytes(at offset: UInt64, count: Int) -> [UInt8]? {
            guard count >= 0, offset <= fileEnd, UInt64(count) <= fileEnd - offset else { return nil }
            guard (try? handle.seek(toOffset: offset)) != nil,
                  let data = try? handle.read(upToCount: count),
                  data.count == count else {
                return nil
            }
            return Array(data)
        }

        func readBE(_ slice: ArraySlice<UInt8>) -> UInt64 {
            slice.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        }

        func findBoxes(named name: String, in range: Range<UInt64>) -> [Range<UInt64>] {
            let target = Array(name.utf8)
            guard target.count == 4 else { return [] }
            var found: [Range<UInt64>] = []
            var at = range.lowerBound
            while at < range.upperBound, range.upperBound - at >= 8 {
                guard let header = readBytes(at: at, count: 8) else { break }
                let rawSize = readBE(header[0..<4])
                var size = rawSize
                var head: UInt64 = 8
                if rawSize == 0 {
                    size = range.upperBound - at
                } else if rawSize == 1 {
                    guard range.upperBound - at >= 16,
                          let ext = readBytes(at: at + 8, count: 8) else { break }
                    size = readBE(ext[0..<8])
                    head = 16
                }
                guard size >= head, size <= range.upperBound - at else { break }
                let payloadStart = at + head
                let boxEnd = at + size
                if header[4..<8].elementsEqual(target) {
                    found.append(payloadStart..<boxEnd)
                }
                at = boxEnd
            }
            return found
        }

        var patchedAny = false
        for moov in findBoxes(named: "moov", in: 0..<fileEnd) {
            for trak in findBoxes(named: "trak", in: moov) {
                guard let mdia = findBoxes(named: "mdia", in: trak).first,
                      let hdlr = findBoxes(named: "hdlr", in: mdia).first,
                      hdlr.upperBound - hdlr.lowerBound >= 12,
                      let handlerType = readBytes(at: hdlr.lowerBound + 8, count: 4),
                      handlerType.elementsEqual("vide".utf8),
                      let tkhd = findBoxes(named: "tkhd", in: trak).first else { continue }
                let payloadLen = tkhd.upperBound - tkhd.lowerBound
                // Bounded read: valid tkhd payload is strictly 84 bytes (v0) or 96 bytes (v1).
                guard payloadLen == 84 || payloadLen == 96 else { continue }
                guard let payload = readBytes(at: tkhd.lowerBound, count: Int(payloadLen)),
                      let version = payload.first,
                      (version == 0 && payload.count == 84) || (version == 1 && payload.count == 96) else {
                    continue
                }
                let matrixOffset = version == 1 ? 52 : 40
                let wFixed = readBE(payload[(matrixOffset + 36)..<(matrixOffset + 40)])
                let hFixed = readBE(payload[(matrixOffset + 40)..<(matrixOffset + 44)])
                let width = Int(wFixed >> 16)
                let height = Int(hFixed >> 16)
                // Bound dimensions to the positive signed 16.16 fixed-point range.
                guard width > 0, height > 0, width <= 32_767, height <= 32_767 else { continue }

                let t = TurnMath.transform(clockwiseDegrees: clockwiseDegrees, width: width, height: height)
                let entries: [(Double, Double)] = [
                    (Double(t.a), 65_536.0), (Double(t.b), 65_536.0), (0.0, 1.0),
                    (Double(t.c), 65_536.0), (Double(t.d), 65_536.0), (0.0, 1.0),
                    (Double(t.tx), 65_536.0), (Double(t.ty), 65_536.0), (1.0, 1_073_741_824.0),
                ]
                var matrixBytes: [UInt8] = []
                matrixBytes.reserveCapacity(36)
                for (val, scale) in entries {
                    let fixed = Int32(clamping: Int64((val * scale).rounded()))
                    var be = fixed.bigEndian
                    withUnsafeBytes(of: &be) { matrixBytes.append(contentsOf: $0) }
                }

                let writeOffset = tkhd.lowerBound + UInt64(matrixOffset)
                guard (try? handle.seek(toOffset: writeOffset)) != nil,
                      (try? handle.write(contentsOf: Data(matrixBytes))) != nil,
                      (try? handle.synchronize()) != nil,
                      readBytes(at: writeOffset, count: 36) == matrixBytes else {
                    return false
                }
                patchedAny = true
            }
        }
        return patchedAny
    }
}
