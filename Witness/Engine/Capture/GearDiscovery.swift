import Foundation
import AVFoundation
import ARKit
import RealityKit
import SwiftUI
import RoomPlan
import UIKit
import CoreMedia
import CoreVideo
import Darwin

/// Discovers real device camera, audio, ARKit, and system capabilities, or loads a captured
/// `phone.json` / `scan_formats.json` fixture via `-gear <path>`.
enum GearDiscovery {
    private static let discoveredDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInUltraWideCamera,
        .builtInWideAngleCamera,
        .builtInTelephotoCamera,
        .builtInLiDARDepthCamera,
        .builtInTrueDepthCamera,
    ]

    private static let bayerPixelFormats: Set<OSType> = [
        kCVPixelFormatType_96VersatileBayerPacked12,
        kCVPixelFormatType_16VersatileBayer,
        kCVPixelFormatType_14Bayer_GRBG,
        kCVPixelFormatType_14Bayer_RGGB,
        kCVPixelFormatType_14Bayer_BGGR,
        kCVPixelFormatType_14Bayer_GBRG,
    ]

    private static let bayerFourCCs: Set<String> = Set(bayerPixelFormats.map(ColorScience.fourCC))

    private static let versatileBayerFourCCs: Set<String> = [
        ColorScience.fourCC(kCVPixelFormatType_96VersatileBayerPacked12),
        ColorScience.fourCC(kCVPixelFormatType_16VersatileBayer),
        "btp2",
        "bp16",
    ]

    /// Serializes hardware discovery and throwaway `AVCaptureSession` probes so concurrent
    /// `discover()` / `writeReportsAsync()` calls never touch the shared wide device together.
    private static let discoveryQueue = DispatchQueue(label: "anomaly.witness.gear-discovery", qos: .userInitiated)
    private static let probeLock = NSLock()

    private static let eightBitYUVFormats: Set<OSType> = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_422YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_422YpCbCr8,
        kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
    ]

    private static let stabilizationCandidates: [Int] = [0, 1, 2, 3, 5, 6]

    /// Hardware machine identifier.
    static var deviceModel: String {
        var sys = utsname()
        uname(&sys)
        return withUnsafeBytes(of: &sys.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Thread-safe OS version string (e.g. `27.2` or `26.4.1`).
    static var osVersionString: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.patchVersion > 0 {
            return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        return "\(v.majorVersion).\(v.minorVersion)"
    }

    /// Discovers hardware capabilities.
    /// - Parameter gearPath: Optional directory containing `phone.json` (and optional `scan_formats.json`),
    ///   or a direct path to `phone.json`. Falls back to `LaunchOptions.current().gearPath` in Debug/Simulator.
    @MainActor
    static func discover(gearPath: String? = nil, probeSession: Bool = true) async -> Gear {
        let requestedPath = gearPath ?? LaunchOptions.current().gearPath
        #if DEBUG || targetEnvironment(simulator)
        if requestedPath == "base" { return .simulatorBaseProfile }
        #endif
        if let requestedPath, !requestedPath.isEmpty {
            if let loaded = await loadAsync(from: requestedPath) {
                AppLogger.info("gear", "loaded fixture from \(requestedPath) (\(loaded.lenses.count) lenses, \(loaded.live.count) live)")
                return loaded
            }
            AppLogger.warn("gear", "failed to load -gear fixture at \(requestedPath); falling back")
        }

        #if targetEnvironment(simulator)
        _ = probeSession
        return Gear.simulatorProfile
        #else
        let osVersion = UIDevice.current.systemVersion
        let supportsObjectCapture = ObjectCaptureSession.isSupported
        return await withCheckedContinuation { (cont: CheckedContinuation<Gear, Never>) in
            discoveryQueue.async {
                let gear = discoverHardware(
                    osVersion: osVersion,
                    supportsObjectCapture: supportsObjectCapture,
                    probeSession: probeSession
                )
                cont.resume(returning: gear)
            }
        }
        #endif
    }

    /// Loads a `Gear` profile from either a folder containing `phone.json` (and optional `scan_formats.json`)
    /// or a direct `phone.json` file path.
    static func load(from path: String) -> Gear? {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        let phoneURL: URL
        let scanCandidate: URL
        if isDir.boolValue {
            phoneURL = url.appending(path: "phone.json")
            scanCandidate = url.appending(path: "scan_formats.json")
        } else {
            phoneURL = url
            scanCandidate = url.deletingLastPathComponent().appending(path: "scan_formats.json")
        }
        guard fm.fileExists(atPath: phoneURL.path) else { return nil }
        let trackingURL = fm.fileExists(atPath: scanCandidate.path) ? scanCandidate : nil

        guard let base = Gear(phone: phoneURL, tracking: trackingURL) else { return nil }
        guard let raw = SafeJSON.readDictionary(from: phoneURL) else { return base }
        return enrichFixture(base, phoneJSON: raw, trackingURL: trackingURL)
    }

    /// Writes `phone.json` and `scan_formats.json` into `documentsURL` asynchronously off the main thread via `SafeJSON`.
    static func writeReportsAsync(documentsURL: URL, gear: Gear? = nil) {
        Task { @MainActor in
            let osVersion = UIDevice.current.systemVersion
            #if targetEnvironment(simulator)
            let supportsObjectCapture = gear?.supportsObjectCapture ?? Gear.simulatorProfile.supportsObjectCapture
            #else
            let supportsObjectCapture = gear?.supportsObjectCapture ?? ObjectCaptureSession.isSupported
            #endif
            DispatchQueue.global(qos: .utility).async {
                writeReportsSync(
                    documentsURL: documentsURL,
                    osVersion: osVersion,
                    supportsObjectCapture: supportsObjectCapture,
                    gear: gear
                )
            }
        }
    }

    // MARK: - Canonical Naming

    static func canonicalLensName(for deviceType: AVCaptureDevice.DeviceType) -> String {
        switch deviceType {
        case .builtInUltraWideCamera: return "ultra wide"
        case .builtInTelephotoCamera: return "telephoto"
        case .builtInLiDARDepthCamera: return "lidar"
        case .builtInDualWideCamera: return "dual wide"
        case .builtInTrueDepthCamera: return "truedepth"
        default: return "wide"
        }
    }

    // MARK: - Hardware Discovery (Device)

    private static func discoverHardware(
        osVersion: String,
        supportsObjectCapture: Bool,
        probeSession: Bool = true
    ) -> Gear {
        let model = deviceModel
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: discoveredDeviceTypes + [.builtInDualWideCamera],
            mediaType: .video,
            position: .unspecified
        )
        // Keep the virtual device in MultiCam sets, but never offer it as a second wide lens.
        let supportsStereoDepth = !found.devices.contains { $0.deviceType == .builtInLiDARDepthCamera }
            && found.devices.contains { device in
                device.position == .back && device.deviceType == .builtInDualWideCamera
                    && device.formats.contains { !$0.supportedDepthDataFormats.isEmpty }
            }

        var hasAppleLog = false
        var hasAppleLog2 = false
        var hasVersatileBayer = false
        var hasSmudgeDetection = false

        let lenses: [Gear.Lens] = found.devices.compactMap { device in
            guard device.deviceType != .builtInDualWideCamera else { return nil }
            let isFront = device.position == .front
            let name = canonicalLensName(for: device.deviceType)

            var has420vDims = Set<UInt64>()
            for fmt in device.formats {
                let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)
                if sub == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
                    let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                    has420vDims.insert(dimKey(Int(d.width), Int(d.height)))
                }
            }

            var seen = Set<Gear.Format>()
            var parsedFormats: [Gear.Format] = []
            parsedFormats.reserveCapacity(device.formats.count)

            var lensMinISO = Double.infinity
            var lensMaxISO = 0.0
            var maxFOV = 0.0

            for fmt in device.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                let w = Int(dims.width)
                let h = Int(dims.height)
                let sub = CMFormatDescriptionGetMediaSubType(fmt.formatDescription)

                if sub == kCVPixelFormatType_96VersatileBayerPacked12 || sub == kCVPixelFormatType_16VersatileBayer {
                    hasVersatileBayer = true
                }
                if fmt.isCameraLensSmudgeDetectionSupported {
                    hasSmudgeDetection = true
                }
                let spaces = fmt.supportedColorSpaces
                if spaces.contains(.appleLog) { hasAppleLog = true }
                if spaces.contains(.appleLog2) { hasAppleLog2 = true }

                let fMinISO = Double(fmt.minISO)
                let fMaxISO = Double(fmt.maxISO)
                if fMinISO.isFinite, fMinISO > 0 { lensMinISO = min(lensMinISO, fMinISO) }
                if fMaxISO.isFinite, fMaxISO > 0 { lensMaxISO = max(lensMaxISO, fMaxISO) }
                let fov = Double(fmt.videoFieldOfView)
                if fov.isFinite, fov > maxFOV { maxFOV = fov }

                guard w > 0, h > 0, !bayerPixelFormats.contains(sub) else { continue }
                // Skip duplicate 8-bit full-range YUV when matching video-range exists.
                if sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                   has420vDims.contains(dimKey(w, h)) {
                    continue
                }

                let ranges = fmt.videoSupportedFrameRateRanges
                guard let least = ranges.map(\.minFrameRate).min(),
                      let most = ranges.map(\.maxFrameRate).max(),
                      least.isFinite, most.isFinite, most > 0 else { continue }

                let isEightBit = eightBitYUVFormats.contains(sub)
                let colours: [Setup.Colour]
                if isEightBit {
                    if spaces.isEmpty || spaces.contains(.sRGB) || spaces.contains(.P3_D65) {
                        colours = [.normal]
                    } else {
                        colours = []
                    }
                } else {
                    var list: [Setup.Colour] = []
                    if spaces.contains(.appleLog2) { list.append(.log2) }
                    if spaces.contains(.appleLog) { list.append(.log) }
                    if spaces.contains(.HLG_BT2020) { list.append(.hlg) }
                    colours = list
                }
                guard !colours.isEmpty else { continue }

                let stabs = stabilizationCandidates.filter { raw in
                    if raw == 0 { return true }
                    guard let mode = AVCaptureVideoStabilizationMode(rawValue: raw) else { return false }
                    return fmt.isVideoStabilizationModeSupported(mode)
                }

                let minExpRaw = fmt.minExposureDuration.seconds
                let maxExpRaw = fmt.maxExposureDuration.seconds
                let minExp = (minExpRaw.isFinite && minExpRaw > 0) ? minExpRaw : (1.0 / 50_000.0)
                let maxExp = (maxExpRaw.isFinite && maxExpRaw > 0) ? max(minExp, maxExpRaw) : 0.5

                var lowLightNR = false
                if #available(iOS 27.0, *), ShippedAPI.lowLightNoiseReduction {
                    lowLightNR = fmt.isLowLightVideoNoiseReductionSupported
                }

                let entry = Gear.Format(
                    width: w,
                    height: h,
                    least: least,
                    most: most,
                    colours: colours,
                    beside: fmt.isMultiCamSupported,
                    depth: !fmt.supportedDepthDataFormats.isEmpty,
                    binned: fmt.isVideoBinned,
                    stabilisations: stabs,
                    minISO: (fMinISO.isFinite && fMinISO > 0) ? fMinISO : 20,
                    maxISO: (fMaxISO.isFinite && fMaxISO > 0) ? fMaxISO : 3200,
                    minExposureS: minExp,
                    maxExposureS: maxExp,
                    supportsLowLightNR: lowLightNR
                )
                if seen.insert(entry).inserted {
                    parsedFormats.append(entry)
                }
            }

            let fallbackMinISO = Double(device.activeFormat.minISO)
            let fallbackMaxISO = Double(device.activeFormat.maxISO)
            let isoLo = lensMinISO.isFinite ? lensMinISO : (fallbackMinISO > 0 ? fallbackMinISO : 20)
            let isoHi = lensMaxISO > 0 ? max(isoLo, lensMaxISO) : max(isoLo, fallbackMaxISO > 0 ? fallbackMaxISO : 3200)

            let focalRaw = Double(device.nominalFocalLengthIn35mmFilm)
            let focal35 = (focalRaw.isFinite && focalRaw > 0) ? focalRaw : 0.0
            let minFocusMM = max(0, device.minimumFocusDistance)

            var defaultAp = Double(device.lensAperture)
            if #available(iOS 27.0, *), ShippedAPI.lensAperture {
                let fmtDefault = Double(device.activeFormat.defaultLensAperture)
                if fmtDefault.isFinite, fmtDefault > 0 { defaultAp = fmtDefault }
            }
            if !defaultAp.isFinite || defaultAp <= 0 { defaultAp = 1.8 }

            return Gear.Lens(
                front: isFront,
                name: name,
                formats: parsedFormats,
                straightens: device.isGeometricDistortionCorrectionSupported,
                apertures: apertureStops(for: device),
                iso: [isoLo, isoHi],
                angle: maxFOV,
                focalLength35mm: focal35,
                minFocusDistanceMM: minFocusMM,
                defaultAperture: defaultAp
            )
        }

        // ARKit live-tracking formats (no legacy `noLiveLog` UserDefaults kill-switch).
        let wide = lenses.first { !$0.front && $0.name == "wide" }
        let live = discoverLiveARKitFormats(wide: wide)

        let together: [[String]] = found.supportedMultiCamDeviceSets.map { set in
            set.map { ($0.position == .front ? "front " : "back ") + canonicalLensName(for: $0.deviceType) }.sorted()
        }

        let probe = probeSessionCapabilities(
            wideDevice: probeSession
                ? (found.devices.first { $0.position == .back && $0.deviceType == .builtInWideAngleCamera }
                    ?? found.devices.first { $0.position == .back })
                : nil
        )
        let audio = probeAudioCapabilities()

        let supportsProRes = probe.supportsProRes || hasAppleLog || canAssetWriterApply(.proRes422)
        let supportsProResRAW = hasVersatileBayer || probe.supportsProResRAW

        let gear = Gear(
            lenses: lenses,
            live: live,
            together: together,
            proRes: supportsProRes,
            deviceModel: model,
            osVersion: osVersion,
            supportsMultiCam: AVCaptureMultiCamSession.isMultiCamSupported,
            supportsAppleLog2: hasAppleLog2,
            supportsProResRAW: supportsProResRAW,
            supportsFOA: audio.foa,
            supportsStereoAudio: audio.stereo,
            supportsWindNoiseRemoval: audio.windNoiseRemoval,
            supportsObjectCapture: supportsObjectCapture,
            supportsPhotogrammetry: PhotogrammetrySession.isSupported,
            supportsRoomPlan: RoomCaptureSession.isSupported,
            supportsFaceTracking: ARFaceTrackingConfiguration.isSupported,
            supportsSceneReconstruction: ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh),
            supportsConstantColor: probe.supportsConstantColor,
            supportsProRAW: probe.supportsProRAW,
            supportsExternalStorage: AVExternalStorageDeviceDiscoverySession.isSupported,
            supportsExternalSync: AVExternalSyncDevice.DiscoverySession.isSupported,
            supportsCameraControl: probe.supportsControls,
            supportsSmudgeDetection: hasSmudgeDetection,
            supportsStereoDepth: supportsStereoDepth,
            isSimulated: false
        )
        AppLogger.info(
            "gear",
            "discovered \(model) iOS \(osVersion): \(lenses.count) lenses, \(live.count) live, multi=\(gear.supportsMultiCam), log2=\(hasAppleLog2), proRes=\(supportsProRes), proResRAW=\(supportsProResRAW), foa=\(audio.foa), controls=\(probe.supportsControls)"
        )
        return gear
    }

    private static func apertureStops(for device: AVCaptureDevice) -> [Double] {
        guard #available(iOS 27.0, *), ShippedAPI.lensAperture else { return [] }
        var stops = Set<Double>()
        for fmt in device.formats where fmt.minLensAperture < fmt.maxLensAperture {
            for s in fmt.recommendedLensApertureStops where s.isFinite && s > 0 {
                stops.insert((Double(s) * 100.0).rounded() / 100.0)
            }
        }
        return stops.sorted()
    }

    private static func discoverLiveARKitFormats(wide: Gear.Lens?) -> [Gear.Format] {
        guard ARWorldTrackingConfiguration.isSupported else { return [] }
        let hasSceneDepth = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        struct Key: Hashable { let w: Int; let h: Int; let fps: Int }
        var order: [Key] = []
        var colourMap: [Key: Set<Setup.Colour>] = [:]

        for vf in ARWorldTrackingConfiguration.supportedVideoFormats where vf.captureDeviceType == .builtInWideAngleCamera {
            let w = Int(vf.imageResolution.width.rounded())
            let h = Int(vf.imageResolution.height.rounded())
            let fps = vf.framesPerSecond
            guard w > 0, h > 0, fps > 0 else { continue }
            let key = Key(w: w, h: h, fps: fps)
            if colourMap[key] == nil {
                order.append(key)
                colourMap[key] = []
            }
            // Derive ARKit live-tracking colours strictly from `vf.defaultColorSpace`.
            // On iPhone 18 Pro (iOS 27.3), `isVideoHDRSupported` is true on 8-bit sRGB formats
            // (including 720p) and ARKit exposes only .sRGB (0) and .HLG_BT2020 (2), never Log/Log 2.
            switch vf.defaultColorSpace {
            case .appleLog2:
                colourMap[key]?.insert(.log2)
            case .appleLog:
                colourMap[key]?.insert(.log)
            case .HLG_BT2020:
                colourMap[key]?.insert(.hlg)
            default:
                colourMap[key]?.insert(.normal)
            }
        }

        let preferredOrder: [Setup.Colour] = [.log2, .log, .hlg, .normal]
        return order.map { key in
            let set = colourMap[key] ?? [.normal]
            let colours = preferredOrder.filter { set.contains($0) }
            let twin = wide?.formats.first { $0.width == key.w && $0.height == key.h && $0.most >= Double(key.fps) }
            return Gear.Format(
                width: key.w,
                height: key.h,
                least: Double(key.fps),
                most: Double(key.fps),
                colours: colours,
                beside: false,
                depth: hasSceneDepth,
                binned: false,
                stabilisations: [0],
                minISO: twin?.minISO ?? 20,
                maxISO: twin?.maxISO ?? 3200,
                minExposureS: twin?.minExposureS ?? (1.0 / 50_000.0),
                maxExposureS: twin?.maxExposureS ?? 0.5,
                supportsLowLightNR: false
            )
        }
    }

    private struct SessionProbe {
        var supportsControls = false
        var supportsConstantColor = false
        var supportsProRAW = false
        var supportsProRes = false
        var supportsProResRAW = false
    }

    /// Probes `AVCaptureSession.supportsControls` unconditionally, and probes photo/codec outputs
    /// (without calling `startRunning()`) only when camera access is already `.authorized` so
    /// discovery never triggers a surprise TCC prompt before onboarding.
    private static func probeSessionCapabilities(wideDevice: AVCaptureDevice?) -> SessionProbe {
        probeLock.lock()
        defer { probeLock.unlock() }

        var out = SessionProbe()
        let session = AVCaptureSession()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        out.supportsControls = session.supportsControls

        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let wide = wideDevice,
              let input = try? AVCaptureDeviceInput(device: wide) else {
            return out
        }

        // Snapshot the shared singleton device's active format/frame durations so attaching
        // it to a `.photo`-preset probe session never leaves mutated state behind.
        let savedFormat = wide.activeFormat
        let savedMinFrame = wide.activeVideoMinFrameDuration
        let savedMaxFrame = wide.activeVideoMaxFrameDuration
        let savedColorSpace = wide.activeColorSpace

        let photoOut = AVCapturePhotoOutput()
        let videoOut = AVCaptureVideoDataOutput()

        session.beginConfiguration()
        if session.canSetSessionPreset(.photo) {
            softLeaf("gear.probe.preset") { session.sessionPreset = .photo }
        }
        var addedInput = false
        if session.canAddInput(input) {
            addedInput = softLeaf("gear.probe.addInput") { session.addInput(input) }
        }
        var addedPhoto = false
        if addedInput, session.canAddOutput(photoOut) {
            addedPhoto = softLeaf("gear.probe.addPhoto") { session.addOutput(photoOut) }
        }
        var addedVideo = false
        if addedInput, session.canAddOutput(videoOut) {
            addedVideo = softLeaf("gear.probe.addVideo") { session.addOutput(videoOut) }
        }
        session.commitConfiguration()

        if addedPhoto {
            out.supportsConstantColor = photoOut.isConstantColorSupported
            out.supportsProRAW = photoOut.isAppleProRAWSupported
        }
        if addedVideo {
            var codecs: [AVVideoCodecType] = []
            softLeaf("gear.probe.codecs") {
                codecs = videoOut.availableVideoCodecTypesForAssetWriter(writingTo: .mov)
            }
            out.supportsProRes = codecs.contains(.proRes422) || codecs.contains(.proRes422HQ)
            out.supportsProResRAW = codecs.contains(.proResRAW) || codecs.contains(.proResRAWHQ)
        }

        session.beginConfiguration()
        if addedVideo { softLeaf("gear.probe.rmVideo") { session.removeOutput(videoOut) } }
        if addedPhoto { softLeaf("gear.probe.rmPhoto") { session.removeOutput(photoOut) } }
        if addedInput { softLeaf("gear.probe.rmInput") { session.removeInput(input) } }
        session.commitConfiguration()

        if addedInput {
            let needsRestore = wide.activeFormat != savedFormat
                || wide.activeColorSpace != savedColorSpace
                || (savedMinFrame.isNumeric && CMTimeCompare(wide.activeVideoMinFrameDuration, savedMinFrame) != 0)
                || (savedMaxFrame.isNumeric && CMTimeCompare(wide.activeVideoMaxFrameDuration, savedMaxFrame) != 0)
            if needsRestore, (try? wide.lockForConfiguration()) != nil {
                defer { wide.unlockForConfiguration() }
                if wide.activeFormat != savedFormat {
                    softLeaf("gear.probe.restoreFormat") { wide.activeFormat = savedFormat }
                }
                if wide.activeFormat == savedFormat {
                    if wide.activeColorSpace != savedColorSpace,
                       savedFormat.supportedColorSpaces.contains(savedColorSpace) {
                        softLeaf("gear.probe.restoreColorSpace") { wide.activeColorSpace = savedColorSpace }
                    }
                    if savedMinFrame.isNumeric, savedMaxFrame.isNumeric,
                       CMTimeCompare(savedMinFrame, savedMaxFrame) <= 0 {
                        softLeaf("gear.probe.restoreFPS") {
                            let curMax = wide.activeVideoMaxFrameDuration
                            if curMax.isNumeric, CMTimeCompare(savedMinFrame, curMax) > 0 {
                                wide.activeVideoMaxFrameDuration = savedMaxFrame
                                wide.activeVideoMinFrameDuration = savedMinFrame
                            } else {
                                wide.activeVideoMinFrameDuration = savedMinFrame
                                wide.activeVideoMaxFrameDuration = savedMaxFrame
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    private struct AudioProbe {
        var foa = false
        var stereo = false
        var windNoiseRemoval = false
        var anyPorts = 0
        var frontPorts = 0
        var backPorts = 0
    }

    private static func probeAudioCapabilities() -> AudioProbe {
        var out = AudioProbe()
        // Only construct AVCaptureDeviceInput when mic access is authorized to avoid prompting pre-onboarding.
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
              let mic = AVCaptureDevice.default(.microphone, for: .audio, position: .unspecified)
                ?? AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: mic) else {
            return out
        }
        out.foa = input.isMultichannelAudioModeSupported(.firstOrderAmbisonics)
        out.stereo = input.isMultichannelAudioModeSupported(.stereo)
        out.windNoiseRemoval = input.isWindNoiseRemovalSupported
        out.anyPorts = input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .unspecified).count
        out.frontPorts = input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .front).count
        out.backPorts = input.ports(for: .audio, sourceDeviceType: mic.deviceType, sourceDevicePosition: .back).count
        return out
    }

    private static func canAssetWriterApply(_ codec: AVVideoCodecType) -> Bool {
        let probeURL = FileManager.default.temporaryDirectory
            .appending(path: "witness-codec-probe-\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: probeURL, fileType: .mov) else { return false }
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: 1920,
            AVVideoHeightKey: 1080,
        ]
        var ok = false
        softLeaf("gear.probe.canApply.\(codec.rawValue)") {
            ok = writer.canApply(outputSettings: settings, forMediaType: .video)
        }
        return ok
    }

    private static func dimKey(_ w: Int, _ h: Int) -> UInt64 {
        (UInt64(UInt32(clamping: w)) << 32) | UInt64(UInt32(clamping: h))
    }

    // MARK: - Fixture Loading (`-gear`)

    private static func loadAsync(from path: String) async -> Gear? {
        await withCheckedContinuation { (cont: CheckedContinuation<Gear?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: load(from: path))
            }
        }
    }

    /// Preserves v1 `Gear(phone:tracking:)` compatibility while restoring v2 fields (`log2`,
    /// `focal_length_35mm`, `min_focus_distance_mm`, `apertures`, `capabilities`, `microphones`).
    private static func enrichFixture(_ base: Gear, phoneJSON: [String: Any], trackingURL: URL?) -> Gear {
        let rawCams = phoneJSON["cameras"] as? [[String: Any]] ?? []
        var lenses = base.lenses
        var sawLog2 = false
        var sawProResRAW = false
        var sawSmudge = false

        if rawCams.count == lenses.count {
            lenses = zip(lenses, rawCams).map { lens, raw in
                let rawStrings = raw["formats"] as? [String] ?? []
                let posRaw = (raw["position"] as? NSNumber)?.intValue
                let isFront = posRaw.map { $0 == AVCaptureDevice.Position.front.rawValue } ?? lens.front
                var seenFormats = Set<Gear.Format>()
                var upgradedFormats: [Gear.Format] = []
                for line in rawStrings {
                    let tokens = line.split(separator: " ").map(String.init)
                    guard tokens.count > 2 else { continue }
                    let dims = tokens[0].split(separator: "x").compactMap { Int($0) }
                    guard dims.count == 2 else { continue }
                    if versatileBayerFourCCs.contains(tokens[1]) {
                        sawProResRAW = true
                        continue
                    }
                    if bayerFourCCs.contains(tokens[1]) {
                        continue
                    }
                    guard let most = Double(tokens[2].dropLast(3)) else { continue }
                    let hasLog = tokens.contains("log")
                    let hasLog2 = tokens.contains("log2")
                    let hasHLG = tokens.contains("hlg") || (!hasLog && !hasLog2 && tokens[1].hasPrefix("x4"))
                    if hasLog2 { sawLog2 = true }
                    if tokens.contains("smudge") { sawSmudge = true }
                    var colours: [Setup.Colour] = []
                    if hasLog2 { colours.append(.log2) }
                    if hasLog { colours.append(.log) }
                    if hasHLG { colours.append(.hlg) }
                    if colours.isEmpty { colours = [.normal] }
                    let llnr = tokens.contains("llnr")
                    let fmt = Gear.Format(
                        width: dims[0],
                        height: dims[1],
                        least: 1,
                        most: most,
                        colours: colours,
                        beside: tokens.contains("multi"),
                        depth: tokens.contains("depth"),
                        binned: tokens.contains("binned"),
                        stabilisations: [0, 1, 2],
                        supportsLowLightNR: llnr
                    )
                    if seenFormats.insert(fmt).inserted {
                        upgradedFormats.append(fmt)
                    }
                }
                let apertures = (raw["apertures"] as? [NSNumber])?.map(\.doubleValue) ?? lens.apertures
                let isoRange = (raw["iso_range"] as? [NSNumber])?.map(\.doubleValue)
                let iso = (isoRange?.count == 2 ? isoRange! : lens.iso)
                let focal = (raw["focal_length_35mm"] as? NSNumber)?.doubleValue ?? lens.focalLength35mm
                let minFocus = (raw["min_focus_distance_mm"] as? NSNumber)?.intValue ?? lens.minFocusDistanceMM
                let defaultAp = (raw["default_aperture"] as? NSNumber)?.doubleValue ?? lens.defaultAperture
                let straightens = (raw["straightens"] as? Bool) ?? lens.straightens
                return Gear.Lens(
                    front: isFront,
                    name: lens.name,
                    formats: upgradedFormats.isEmpty ? lens.formats : upgradedFormats,
                    straightens: straightens,
                    apertures: apertures,
                    iso: iso,
                    angle: lens.angle,
                    focalLength35mm: focal,
                    minFocusDistanceMM: minFocus,
                    defaultAperture: defaultAp
                )
            }
        }

        var live = base.live
        if let trackingURL,
           let scanDict = SafeJSON.readDictionary(from: trackingURL),
           let lines = scanDict["formats"] as? [String],
           !lines.isEmpty {
            struct LiveKey: Hashable { let w: Int; let h: Int; let fps: Double }
            let knownFlags: Set<String> = ["colours", "colors", "hdr", "hlg", "log", "log2"]
            let wideTypeRaw = AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue
            var order: [LiveKey] = []
            var colourMap: [LiveKey: Set<Setup.Colour>] = [:]
            for line in lines {
                let w = line.split(separator: " ").map(String.init)
                guard w.count >= 2 else { continue }
                let dims = w[0].split(separator: "x").compactMap { Int($0) }
                guard dims.count == 2, let fps = Double(w[1]), fps > 0 else { continue }
                if w.count >= 3, !knownFlags.contains(w[2]),
                   w[2] != wideTypeRaw, w[2] != "builtInWideAngleCamera" {
                    continue
                }
                let key = LiveKey(w: dims[0], h: dims[1], fps: fps)
                if colourMap[key] == nil {
                    order.append(key)
                    colourMap[key] = []
                }
                if let cIdx = w.firstIndex(of: "colours"), cIdx + 1 < w.count, let rawCS = Int(w[cIdx + 1]) {
                    switch rawCS {
                    case 4: colourMap[key]?.insert(.log2)
                    case 3: colourMap[key]?.insert(.log)
                    case 2: colourMap[key]?.insert(.hlg)
                    default: colourMap[key]?.insert(.normal)
                    }
                } else {
                    colourMap[key]?.insert(.normal)
                    if w.contains("log2") { colourMap[key]?.insert(.log2) }
                    if w.contains("log") { colourMap[key]?.insert(.log) }
                    if w.contains("hlg") { colourMap[key]?.insert(.hlg) }
                }
            }
            let preferredOrder: [Setup.Colour] = [.log2, .log, .hlg, .normal]
            let parsed: [Gear.Format] = order.map { key in
                let set = colourMap[key] ?? [.normal]
                let colours = preferredOrder.filter { set.contains($0) }
                return Gear.Format(
                    width: key.w,
                    height: key.h,
                    least: key.fps,
                    most: key.fps,
                    colours: colours,
                    beside: false,
                    depth: true,
                    binned: false,
                    stabilisations: [0]
                )
            }
            if !parsed.isEmpty { live = parsed }
        }

        let caps = phoneJSON["capabilities"] as? [String: Any] ?? [:]
        let mics = phoneJSON["microphones"] as? [String: Any] ?? [:]
        let face = phoneJSON["face_tracking"] as? [String: Any] ?? [:]
        let hasLidar = lenses.contains { !$0.front && $0.name == "lidar" }
        let hasTrueDepth = lenses.contains { $0.front && $0.name == "truedepth" }
        let proRes = (caps["prores"] as? Bool) ?? base.proRes

        #if targetEnvironment(simulator)
        let isSim = true
        #else
        let isSim = (phoneJSON["simulated"] as? Bool) ?? false
        #endif

        return Gear(
            lenses: lenses,
            live: live,
            together: base.together,
            proRes: proRes,
            deviceModel: base.deviceModel,
            osVersion: base.osVersion,
            supportsMultiCam: (caps["multicam"] as? Bool) ?? !base.together.isEmpty,
            supportsAppleLog2: (caps["apple_log_2"] as? Bool) ?? sawLog2,
            supportsProResRAW: (caps["prores_raw"] as? Bool) ?? sawProResRAW,
            supportsFOA: (caps["foa"] as? Bool) ?? (mics["all_sides"] as? Bool) ?? false,
            supportsStereoAudio: (caps["stereo_audio"] as? Bool) ?? (mics["stereo"] as? Bool) ?? true,
            supportsWindNoiseRemoval: (caps["wind_noise_removal"] as? Bool) ?? (mics["wind_noise_removal"] as? Bool) ?? false,
            supportsObjectCapture: (caps["object_capture"] as? Bool) ?? hasLidar,
            supportsPhotogrammetry: (caps["photogrammetry"] as? Bool) ?? hasLidar,
            supportsRoomPlan: (caps["room_plan"] as? Bool) ?? hasLidar,
            supportsFaceTracking: (caps["face_tracking"] as? Bool) ?? (face["supported"] as? Bool) ?? hasTrueDepth,
            supportsSceneReconstruction: (caps["scene_reconstruction"] as? Bool) ?? hasLidar,
            supportsConstantColor: (caps["constant_color"] as? Bool) ?? false,
            supportsProRAW: (caps["proraw"] as? Bool) ?? false,
            supportsExternalStorage: (caps["external_storage"] as? Bool) ?? false,
            supportsExternalSync: (caps["external_sync"] as? Bool) ?? false,
            supportsCameraControl: (caps["camera_control"] as? Bool) ?? false,
            supportsSmudgeDetection: (caps["smudge_detection"] as? Bool) ?? sawSmudge,
            supportsStereoDepth: !isSim && !hasLidar && (caps["stereo_depth"] as? Bool == true),
            isSimulated: isSim
        )
    }

    // MARK: - Report Writing (`phone.json` & `scan_formats.json`)

    private static func writeReportsSync(
        documentsURL: URL,
        osVersion: String,
        supportsObjectCapture: Bool,
        gear: Gear? = nil
    ) {
        let phoneURL = documentsURL.appending(path: "phone.json")
        let scanURL = documentsURL.appending(path: "scan_formats.json")

        #if targetEnvironment(simulator)
        let g = gear ?? Gear.simulatorProfile
        let cams: [[String: Any]] = g.lenses.map { lens in
            let prefix = lens.front ? "Front " : "Back "
            let fmts = lens.formats.map { f in
                let four = f.colours == [.normal] ? "420v" : "x420"
                var line = "\(f.width)x\(f.height) \(four) \(Int(f.most.rounded()))fps fov\(lens.angle)"
                if f.beside { line += " multi" }
                if f.colours.contains(.log) { line += " log" }
                if f.colours.contains(.log2) { line += " log2" }
                if f.colours.contains(.hlg) { line += " hlg" }
                if f.depth { line += " depth" }
                if f.binned { line += " binned" }
                if f.supportsLowLightNR { line += " llnr" }
                return line
            }
            return [
                "name": "\(prefix)\(lens.name.capitalized) Camera",
                "type": lens.name,
                "position": lens.front ? AVCaptureDevice.Position.front.rawValue : AVCaptureDevice.Position.back.rawValue,
                "focal_length_35mm": lens.focalLength35mm,
                "min_focus_distance_mm": lens.minFocusDistanceMM,
                "default_aperture": lens.defaultAperture,
                "apertures": lens.apertures,
                "straightens": lens.straightens,
                "iso_range": lens.iso,
                "formats": fmts,
            ]
        }
        let scanLines = g.live.map { f in
            var s = "\(f.width)x\(f.height) \(Int(f.most.rounded())) \(AVCaptureDevice.DeviceType.builtInWideAngleCamera.rawValue)"
            if f.colours.contains(.hlg) { s += " hdr" }
            if f.colours.contains(.log) { s += " log" }
            if f.colours.contains(.log2) { s += " log2" }
            return s
        }
        SafeJSON.write(["formats": scanLines, "simulated": true] as [String: Any], to: scanURL)
        let simFace: [String: Any] = [
            "supported": g.supportsFaceTracking,
            "supports_world_tracking": true,
            "faces": 1,
            "formats": [] as [String],
        ]
        let simMics: [String: Any] = [
            "inputs": [] as [[String: Any]],
            "stereo": g.supportsStereoAudio,
            "all_sides": g.supportsFOA,
            "wind_noise_removal": g.supportsWindNoiseRemoval,
            "ports": ["any": 1, "front": 1, "back": 1],
        ]
        SafeJSON.write([
            "model": g.deviceModel,
            "system": osVersion,
            "simulated": true,
            "cameras": cams,
            "together": g.together.map { $0.joined(separator: " + ") },
            "capabilities": capabilitiesDict(from: g),
            "face_tracking": simFace,
            "microphones": simMics,
        ] as [String: Any], to: phoneURL)
        _ = supportsObjectCapture
        #else
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: discoveredDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        let cams: [[String: Any]] = found.devices.map { d in
            let formatLines: [String] = d.formats.map { f in
                let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
                let maxFPS = Int((f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0).rounded())
                let spaces = f.supportedColorSpaces
                var line = "\(dims.width)x\(dims.height) \(ColorScience.fourCC(sub)) \(maxFPS)fps fov\(f.videoFieldOfView)"
                if f.isMultiCamSupported { line += " multi" }
                if spaces.contains(.appleLog) { line += " log" }
                if spaces.contains(.appleLog2) { line += " log2" }
                if spaces.contains(.HLG_BT2020) { line += " hlg" }
                if !f.supportedDepthDataFormats.isEmpty { line += " depth" }
                if f.isVideoBinned { line += " binned" }
                if f.isCameraLensSmudgeDetectionSupported { line += " smudge" }
                if #available(iOS 27.0, *), ShippedAPI.lowLightNoiseReduction, f.isLowLightVideoNoiseReductionSupported { line += " llnr" }
                return line
            }
            let minISO = d.formats.map { Double($0.minISO) }.filter { $0.isFinite && $0 > 0 }.min() ?? Double(d.activeFormat.minISO)
            let maxISO = d.formats.map { Double($0.maxISO) }.filter { $0.isFinite && $0 > 0 }.max() ?? Double(d.activeFormat.maxISO)
            var defaultAp = Double(d.lensAperture)
            if #available(iOS 27.0, *), ShippedAPI.lensAperture {
                let fd = Double(d.activeFormat.defaultLensAperture)
                if fd.isFinite, fd > 0 { defaultAp = fd }
            }
            return [
                "name": d.localizedName,
                "type": d.deviceType.rawValue,
                "position": d.position.rawValue,
                "focal_length_35mm": Double(d.nominalFocalLengthIn35mmFilm),
                "min_focus_distance_mm": max(0, d.minimumFocusDistance),
                "default_aperture": defaultAp,
                "apertures": apertureStops(for: d),
                "straightens": d.isGeometricDistortionCorrectionSupported,
                "iso_range": [minISO, maxISO],
                "formats": formatLines,
            ]
        }

        let sets = found.supportedMultiCamDeviceSets.map { set in
            set.map { "\($0.position == .front ? "front " : "")\($0.localizedName)" }.sorted().joined(separator: " + ")
        }

        let faceTracking: [String: Any] = [
            "supported": ARFaceTrackingConfiguration.isSupported,
            "supports_world_tracking": ARFaceTrackingConfiguration.supportsWorldTracking,
            "faces": ARFaceTrackingConfiguration.supportedNumberOfTrackedFaces,
            "formats": ARFaceTrackingConfiguration.supportedVideoFormats.map {
                "\(Int($0.imageResolution.width))x\(Int($0.imageResolution.height)) \($0.framesPerSecond) \($0.captureDeviceType.rawValue)"
            },
        ]

        let scanFormats = ARWorldTrackingConfiguration.supportedVideoFormats.map { vf in
            var s = "\(Int(vf.imageResolution.width))x\(Int(vf.imageResolution.height)) \(vf.framesPerSecond) \(vf.captureDeviceType.rawValue) colours \(vf.defaultColorSpace.rawValue)"
            if vf.isVideoHDRSupported { s += " hdr" }
            if vf.defaultColorSpace == .appleLog { s += " log" }
            if vf.defaultColorSpace == .appleLog2 { s += " log2" }
            return s
        }

        let audio = probeAudioCapabilities()
        let audioInputs: [[String: Any]] = (AVAudioSession.sharedInstance().availableInputs ?? []).map { port in
            [
                "name": port.portName,
                "type": port.portType.rawValue,
                "sources": (port.dataSources ?? []).map {
                    "\($0.dataSourceName): \(($0.supportedPolarPatterns ?? []).map(\.rawValue).joined(separator: ", "))"
                },
            ]
        }
        let microphones: [String: Any] = [
            "inputs": audioInputs,
            "stereo": audio.stereo,
            "all_sides": audio.foa,
            "wind_noise_removal": audio.windNoiseRemoval,
            "ports": ["any": audio.anyPorts, "front": audio.frontPorts, "back": audio.backPorts],
        ]

        let resolvedGear = gear ?? discoverHardware(osVersion: osVersion, supportsObjectCapture: supportsObjectCapture)
        SafeJSON.write(["formats": scanFormats] as [String: Any], to: scanURL)
        SafeJSON.write([
            "model": deviceModel,
            "system": osVersion,
            "generated_at": SafeJSON.isoString(),
            "cameras": cams,
            "together": sets,
            "capabilities": capabilitiesDict(from: resolvedGear),
            "face_tracking": faceTracking,
            "microphones": microphones,
        ] as [String: Any], to: phoneURL)
        AppLogger.debug("gear", "wrote phone.json and scan_formats.json to \(documentsURL.lastPathComponent)")
        #endif
    }

    private static func capabilitiesDict(from g: Gear) -> [String: Any] {
        [
            "multicam": g.supportsMultiCam,
            "prores": g.proRes,
            "prores_raw": g.supportsProResRAW,
            "apple_log_2": g.supportsAppleLog2,
            "foa": g.supportsFOA,
            "stereo_audio": g.supportsStereoAudio,
            "wind_noise_removal": g.supportsWindNoiseRemoval,
            "object_capture": g.supportsObjectCapture,
            "photogrammetry": g.supportsPhotogrammetry,
            "room_plan": g.supportsRoomPlan,
            "face_tracking": g.supportsFaceTracking,
            "scene_reconstruction": g.supportsSceneReconstruction,
            "constant_color": g.supportsConstantColor,
            "proraw": g.supportsProRAW,
            "external_storage": g.supportsExternalStorage,
            "external_sync": g.supportsExternalSync,
            "camera_control": g.supportsCameraControl,
            "smudge_detection": g.supportsSmudgeDetection,
            "stereo_depth": g.supportsStereoDepth,
        ]
    }
}

/// Camera API that `#available` alone cannot vouch for.
///
/// Pre-release iOS seeds report the final version number but predate parts of its SDK, and calling a
/// missing Objective-C selector aborts the app. Low-light noise reduction, aperture controls and
/// exposure signals first shipped in the iOS 27.0 release. Pro video storage busy reasons arrived in
/// the third seed and ARKit view rotation in the fourth. Audio zoom is checked from iOS 26.4.
/// Every flag is computed once and is true on every released iOS that has the API.
enum ShippedAPI {
    /// True when instances of `cls` respond to every selector. An empty list is true.
    static func allRespond(_ cls: AnyClass, _ selectors: [Selector]) -> Bool {
        selectors.allSatisfy { cls.instancesRespond(to: $0) }
    }

    static let lowLightNoiseReduction: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        return allRespond(AVCaptureDevice.Format.self, [
            #selector(getter: AVCaptureDevice.Format.isLowLightVideoNoiseReductionSupported),
        ]) && allRespond(AVCaptureConnection.self, [
            #selector(getter: AVCaptureConnection.automaticallyEnablesLowLightVideoNoiseReduction),
            #selector(setter: AVCaptureConnection.automaticallyEnablesLowLightVideoNoiseReduction),
            #selector(getter: AVCaptureConnection.isLowLightVideoNoiseReductionSupported),
            #selector(getter: AVCaptureConnection.isLowLightVideoNoiseReductionEnabled),
            #selector(setter: AVCaptureConnection.isLowLightVideoNoiseReductionEnabled),
        ])
    }()

    static let lensAperture: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        return allRespond(AVCaptureDevice.Format.self, [
            #selector(getter: AVCaptureDevice.Format.minLensAperture),
            #selector(getter: AVCaptureDevice.Format.maxLensAperture),
            #selector(getter: AVCaptureDevice.Format.defaultLensAperture),
            #selector(getter: AVCaptureDevice.Format.__recommendedLensApertureStops),
            #selector(AVCaptureDevice.Format.supportsExposureModeCustom(lensAperture:duration:iso:)),
        ]) && allRespond(AVCaptureDevice.self, [
            #selector(AVCaptureDevice.setExposureModeCustom(lensAperture:duration:iso:completionHandler:)),
            #selector(getter: AVCaptureDevice.automaticallyAdjustsExposureDuration),
            #selector(getter: AVCaptureDevice.automaticallyAdjustsISO),
            #selector(getter: AVCaptureDevice.automaticallyAdjustsLensAperture),
        ])
    }()

    static let exposureSignals: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        return allRespond(AVCaptureDevice.self, [
            #selector(getter: AVCaptureDevice.supportedExposureSignals),
            #selector(getter: AVCaptureDevice.activeExposureSignals),
            #selector(getter: AVCaptureDevice.automaticallyEnablesExposureSignals),
            #selector(setter: AVCaptureDevice.automaticallyEnablesExposureSignals),
            #selector(getter: AVCaptureDevice.enabledExposureSignals),
            #selector(setter: AVCaptureDevice.enabledExposureSignals),
        ])
    }()

    static let proVideoStorageBusyReasons: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        return allRespond(AVProVideoStorage.self, [
            #selector(getter: AVProVideoStorage.busyReasons),
        ])
    }()

    static let viewRotationAngle: Bool = {
        guard #available(iOS 27.0, *) else { return false }
        return allRespond(ARCamera.self, [
            #selector(ARCamera.viewMatrix(viewRotationAngle:)),
            #selector(ARCamera.projectionMatrix(viewRotationAngle:viewportSize:zNear:zFar:)),
            #selector(ARCamera.projectPoint(_:viewRotationAngle:viewportSize:)),
        ]) && allRespond(ARFrame.self, [
            #selector(ARFrame.displayTransform(viewRotationAngle:viewportSize:)),
        ])
    }()

    static let audioZoom: Bool = {
        guard #available(iOS 26.4, *) else { return false }
        return allRespond(AVCaptureDeviceInput.self, [
            #selector(getter: AVCaptureDeviceInput.isAudioZoomSupported),
            #selector(getter: AVCaptureDeviceInput.isAudioZoomEnabled),
            #selector(setter: AVCaptureDeviceInput.isAudioZoomEnabled),
        ])
    }()
}
