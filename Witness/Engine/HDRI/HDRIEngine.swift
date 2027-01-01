import Foundation
import AVFoundation
import CoreImage
import CoreGraphics
import ImageIO
import UIKit
import simd
import os

/// Dedicated `SessionOwner.avPhoto` capture engine for:
/// - 14-sector guided bracketed 360° HDRI capture & stitching (`hdri/`)
/// - Exposure-matched temporal-median clean plates (`plates/clean_plate_<nn>.*`)
/// - Reference color chart / chrome-grey ball shots with iOS Constant Color (`plates/chart_<nn>.*`)
///
/// Always configures `.P3_D65` or `.sRGB` — NEVER `.appleLog` or `.appleLog2` — so `AVCapturePhotoOutput` stays active.
final class HDRIEngine: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum HDRIError: Error, LocalizedError {
        case unsupported
        case noCamera
        case notOpen
        case busy
        case configurationFailed(String)
        case captureFailed(String)
        case noSectorsCaptured
        case mergeFailed
        case stitchFailed

        var errorDescription: String? {
            switch self {
            case .unsupported: "Photo capture is not available on this device."
            case .noCamera: "No compatible camera found."
            case .notOpen: "HDRI photo session is not open."
            case .busy: "A photo capture is already in progress."
            case .configurationFailed(let msg): "Could not configure photo camera: \(msg)"
            case .captureFailed(let msg): msg
            case .noSectorsCaptured: "Capture at least one HDRI sector before stitching."
            case .mergeFailed: "Could not merge bracketed exposures."
            case .stitchFailed: "Could not stitch equirectangular HDRI."
            }
        }
    }

    /// Exposure/optics snapshot from a preceding take used to match clean plates.
    struct MatchedExposure: Codable, Equatable, Sendable {
        var lens: String
        var exposureS: Double
        var iso: Double
        var wbGains: SIMD3<Float>?
        var lensPosition: Double?
        var aperture: Double?
        var takeName: String?

        init(
            lens: String = "wide",
            exposureS: Double,
            iso: Double,
            wbGains: SIMD3<Float>? = nil,
            lensPosition: Double? = nil,
            aperture: Double? = nil,
            takeName: String? = nil
        ) {
            self.lens = lens
            self.exposureS = exposureS
            self.iso = iso
            self.wbGains = wbGains
            self.lensPosition = lensPosition
            self.aperture = aperture
            self.takeName = takeName
        }
    }

    struct CleanPlateResult: Sendable {
        var index: Int
        var exrURL: URL
        var pngURL: URL?
        var dngURL: URL?
        var jsonURL: URL
        var frameCount: Int
        var width: Int
        var height: Int
        var previewImage: UIImage?
    }

    struct ChartCaptureResult: Sendable {
        var index: Int
        var label: String
        var imageURL: URL
        var dngURL: URL?
        var fallbackURL: URL?
        var jsonURL: URL
        var usedConstantColor: Bool
        var constantColorConfidence: Float?
        var previewImage: UIImage?
    }

    static let alignmentThresholdDeg: Double = 12.0

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil
        #endif
    }

    private let frameHub: LiveFrameHub
    private let clockSync: ClockSync
    private let sensorEngine: SensorEngine

    private let sessionQueue = DispatchQueue(label: "anomaly.witness.hdri.session", qos: .userInitiated)
    private let previewQueue = DispatchQueue(label: "anomaly.witness.hdri.preview", qos: .userInteractive)
    private let attitudeQueue = DispatchQueue(label: "anomaly.witness.hdri.attitude", qos: .utility)

    private let stitchQueue = DispatchQueue(label: "anomaly.witness.hdri.stitch", qos: .userInitiated)

    private let softwareCIContext: CIContext = {
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: linear,
            .cacheIntermediates: false,
            .useSoftwareRenderer: true,
        ])
    }()

    private let gpuCIContext: CIContext = {
        let linear = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CIContext(options: [
            .workingColorSpace: linear,
            .cacheIntermediates: false,
            .useSoftwareRenderer: false,
        ])
    }()

    /// Uses Metal-backed `CIContext` in the foreground (fast `CIRAWFilter` DNG demosaicing)
    /// and falls back to the software renderer while backgrounded.
    private var ciContext: CIContext {
        AppForegroundGate.isBackgrounded ? softwareCIContext : gpuCIContext
    }

    // Session objects (mutated on `sessionQueue`).
    private var session: AVCaptureSession?
    private var deviceInput: AVCaptureDeviceInput?
    private var activeDevice: AVCaptureDevice?
    private var activeLensName: String = "wide"
    private var photoOutput: AVCapturePhotoOutput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var observerTokens: [NSObjectProtocol] = []
    private var attitudeTimer: DispatchSourceTimer?
    private var inFlightDelegates: [Int64: PhotoCaptureCollector] = [:]
    private var isCapturing = false
    private var captureToken: UInt64 = 0
    private var lockedProbeWB = false
    private var runtimeErrorRetryCount = 0

    private static let msgSessionClosed = "Session closed"
    private static let msgSessionReset = "HDRI session reset"
    private static let msgCameraInterrupted = "Camera interrupted"
    private static let msgCaptureTimedOut = "Photo capture timed out."

    // Shared lock-protected state.
    private struct State: @unchecked Sendable {
        var isOpen = false
        var submode: HDRISubmode = .probe
        var setup = Setup()
        var orientation: UIInterfaceOrientation = .portrait
        var isFront = false
        var progress = HDRIProgress()
        var matchedExposure: MatchedExposure?
        var yawZeroRad: Double?
        var probeGeneration: UInt64 = 0
        var lockedProbeWBGains: SIMD3<Float>?
        var capturedSectors: [Int: HDRSectorCapture] = [:]
        var bracketRecords: [Int: [String: Any]] = [:]
        var sessionReferenceExposure: Double?
        var latestIntrinsics: (matrix: simd_float3x3, width: Int, height: Int)?
        var latestReading = CameraReading()
        var activeColorSpace: ColorDescriptor.Space = .p3D65
        var deviceForReading: AVCaptureDevice?
        var openAskedHost: Double = 0
        var loggedFirstFrame = false
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: State())
    private var lastReadingEmitHost: Double = 0

    var onProgress: (@Sendable (HDRIProgress) -> Void)?
    var onReading: (@Sendable (CameraReading) -> Void)?
    var onTrouble: (@Sendable (String) -> Void)?
    var onInterruptionEnded: (@Sendable () -> Void)?
    var onCaptureProgress: (@Sendable (Double, String) -> Void)?

    init(frameHub: LiveFrameHub, clockSync: ClockSync, sensorEngine: SensorEngine) {
        self.frameHub = frameHub
        self.clockSync = clockSync
        self.sensorEngine = sensorEngine
        super.init()
    }

    deinit {
        attitudeTimer?.cancel()
        removeObservers()
        let pending = Array(inFlightDelegates.values)
        inFlightDelegates.removeAll()
        for d in pending {
            d.cancel(with: HDRIError.captureFailed(Self.msgSessionClosed))
        }
    }

    var isOpen: Bool { stateLock.withLockUnchecked { $0.isOpen } }
    var progress: HDRIProgress { stateLock.withLockUnchecked { $0.progress } }
    var latestReading: CameraReading { stateLock.withLockUnchecked { $0.latestReading } }
    var capturedSectorCount: Int { stateLock.withLockUnchecked { $0.capturedSectors.count } }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        stateLock.withLockUnchecked { $0.orientation = orientation }
    }

    func updateSetup(_ setup: Setup) {
        stateLock.withLockUnchecked { $0.setup = setup }
    }

    func setMatchedExposure(_ matched: MatchedExposure?) {
        let snap = stateLock.withLockUnchecked { s -> HDRIProgress in
            s.matchedExposure = matched
            s.progress.matchedTakeName = matched?.takeName
            return s.progress
        }
        onProgress?(snap)
    }

    // MARK: - Session Lifecycle

    func open(
        submode: HDRISubmode,
        setup: Setup,
        matchedExposure: MatchedExposure? = nil,
        orientation: UIInterfaceOrientation = .portrait,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws {
        guard Self.isSupported else { throw HDRIError.unsupported }
        if Task.isCancelled || isCancelled() { throw CancellationError() }
        let openT0 = ClockSync.hostTimeNow()
        AppLogger.info("hdri", "open enter submode=\(submode.rawValue)")

        stateLock.withLockUnchecked { s in
            s.submode = submode
            s.setup = setup
            s.orientation = orientation
            s.openAskedHost = openT0
            s.loggedFirstFrame = false
            if let matchedExposure {
                s.matchedExposure = matchedExposure
                s.progress.matchedTakeName = matchedExposure.takeName
            }
            if submode == .probe, s.capturedSectors.isEmpty {
                s.yawZeroRad = nil
            }
        }

        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        let shouldAbort: @Sendable () -> Bool = {
            taskCancelled.withLock { $0 } || isCancelled()
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                sessionQueue.async { [self] in
                    let waitMs = Int(((ClockSync.hostTimeNow() - openT0) * 1000).rounded())
                    if waitMs > 50 {
                        AppLogger.debug("hdri", "open waited \(waitMs) ms for sessionQueue")
                    }
                    if shouldAbort() {
                        AppLogger.debug("hdri", "open cancelled before configure")
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try configureAndStartOnQueue(
                            submode: submode,
                            setup: setup,
                            matched: matchedExposure,
                            openT0: openT0,
                            isCancelled: shouldAbort
                        )
                        startAttitudeTimerOnQueue()
                        cont.resume()
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }

        updateAttitudeAndEmit(force: true)
    }

    /// Cancels in-flight photo captures without closing the `AVCaptureSession` or removing observers,
    /// so `SessionCoordinator` remains the sole owner of `open()`/`close()`.
    func cancelInFlightCaptures() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: @Sendable () -> Void = {
                if done.withLock({ f in if f { return false }; f = true; return true }) {
                    cont.resume()
                }
            }
            let timer = DispatchWorkItem(block: finish)
            let timerBox = OSAllocatedUnfairLock<DispatchWorkItem?>(uncheckedState: timer)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0, execute: timer)
            sessionQueue.async { [self] in
                let pending = Array(inFlightDelegates.values)
                inFlightDelegates.removeAll()
                for d in pending {
                    d.cancel(with: CancellationError())
                }
                captureToken &+= 1
                isCapturing = false
                timerBox.withLockUnchecked { $0 }?.cancel()
                finish()
            }
        }
    }

    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("hdri", "close enter")
        stateLock.withLockUnchecked { s in
            s.isOpen = false
            s.deviceForReading = nil
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [self] in
                stopAttitudeTimerOnQueue()
                removeObservers()
                let pending = Array(inFlightDelegates.values)
                inFlightDelegates.removeAll()
                for d in pending {
                    d.cancel(with: HDRIError.captureFailed(Self.msgSessionClosed))
                }
                if let d = activeDevice {
                    saveLockedProbeWBIfNeeded(from: d)
                    releaseDeviceLocks(d)
                }
                lockedProbeWB = false
                captureToken &+= 1
                isCapturing = false
                runtimeErrorRetryCount = 0
                let s = session
                let vo = videoOutput
                session = nil
                deviceInput = nil
                activeDevice = nil
                photoOutput = nil
                videoOutput = nil
                var stopMs = 0
                if let s, s.isRunning {
                    let stopT0 = ClockSync.hostTimeNow()
                    softLeaf("hdri.stopRunning", onError: { AppLogger.warn("hdri", $0) }) {
                        s.stopRunning()
                    }
                    stopMs = Int(((ClockSync.hostTimeNow() - stopT0) * 1000).rounded())
                }
                vo?.setSampleBufferDelegate(nil, queue: nil)
                clockSync.setSynchronizationClock(nil)
                let totalMs = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
                AppLogger.info("hdri", "avPhoto session closed in \(totalMs) ms (stop=\(stopMs)ms)")
                cont.resume()
            }
        }
        frameHub.clearAll()
    }

    private func saveLockedProbeWBIfNeeded(from d: AVCaptureDevice) {
        guard lockedProbeWB else { return }
        let g = d.deviceWhiteBalanceGains
        guard g.redGain.isFinite, g.greenGain.isFinite, g.blueGain.isFinite else { return }
        let gains = SIMD3<Float>(g.redGain, g.greenGain, g.blueGain)
        stateLock.withLockUnchecked { s in
            if s.lockedProbeWBGains == nil, !s.capturedSectors.isEmpty {
                s.lockedProbeWBGains = gains
            }
        }
    }

    func resetSession() {
        let snap = stateLock.withLockUnchecked { s -> HDRIProgress in
            s.probeGeneration &+= 1
            s.lockedProbeWBGains = nil
            s.capturedSectors.removeAll()
            s.bracketRecords.removeAll()
            s.sessionReferenceExposure = nil
            s.yawZeroRad = nil
            s.progress.sectors = HDRIProgress.defaultSectors
            s.progress.hasARProbe = false
            s.progress.isStitching = false
            s.progress.stitchProgress = 0
            s.progress.dynamicRangeEV = 0
            s.progress.dominantLightKelvin = 5600
            s.progress.lastPreviewImage = nil
            s.progress.nearestSectorID = 0
            s.progress.alignedToTarget = false
            s.progress.statusNote = "Aim at sector 1"
            return s.progress
        }
        sessionQueue.async { [self] in
            let pending = Array(inFlightDelegates.values)
            inFlightDelegates.removeAll()
            for d in pending {
                d.cancel(with: HDRIError.captureFailed(Self.msgSessionReset))
            }
            captureToken &+= 1
            isCapturing = false
            if lockedProbeWB, let d = activeDevice {
                unlockWhiteBalance(d)
                lockedProbeWB = false
            }
        }
        onProgress?(snap)
        updateAttitudeAndEmit(force: true)
    }

    func tapToFocus(point: CGPoint, lock shouldLock: Bool = false) {
        let clamped = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        sessionQueue.async { [self] in
            guard !isCapturing, let d = activeDevice, (try? d.lockForConfiguration()) != nil else { return }
            defer { d.unlockForConfiguration() }
            if d.isFocusPointOfInterestSupported {
                softLeaf("hdri.focusPOI") { d.focusPointOfInterest = clamped }
                let mode: AVCaptureDevice.FocusMode = shouldLock && d.isFocusModeSupported(.autoFocus)
                    ? .autoFocus
                    : (d.isFocusModeSupported(.continuousAutoFocus) ? .continuousAutoFocus : d.focusMode)
                if d.isFocusModeSupported(mode) {
                    softLeaf("hdri.focusMode") { d.focusMode = mode }
                }
            }
            if d.isExposurePointOfInterestSupported {
                softLeaf("hdri.expPOI") { d.exposurePointOfInterest = clamped }
                let mode: AVCaptureDevice.ExposureMode = shouldLock && d.isExposureModeSupported(.autoExpose)
                    ? .autoExpose
                    : (d.isExposureModeSupported(.continuousAutoExposure) ? .continuousAutoExposure : d.exposureMode)
                if d.isExposureModeSupported(mode) {
                    softLeaf("hdri.expMode") { d.exposureMode = mode }
                }
            }
        }
    }

    // MARK: - 14-Sector Guided Bracketed HDRI

    /// Captures an exposure-bracketed shot for the nearest uncaptured (or explicitly chosen) sector,
    /// saves raw DNG / processed files + `brackets.json` into `hdriDir/brackets/`, and merges it via `HDRIStitcher`.
    @discardableResult
    func captureSector(into hdriDir: URL, targetSectorID: Int? = nil) async throws -> HDRISector {
        let (setup, pose, chosenID, fovInfo, lensName, isFirstSector, token, probeGen) = try await beginSectorCapture(targetSectorID: targetSectorID)
        defer {
            sessionQueue.async { [self] in
                guard captureToken == token else { return }
                isCapturing = false
            }
        }

        let bracketsDir = hdriDir.appending(path: "brackets", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bracketsDir, withIntermediateDirectories: true)

        onCaptureProgress?(0.1, "Bracketing sector \(chosenID + 1)")
        let tStart = ClockSync.hostTimeNow()

        let capturedPhotos = try await performBracketCapture(setup: setup)
        guard !capturedPhotos.isEmpty else {
            throw HDRIError.captureFailed("No bracket photos returned.")
        }
        guard stateLock.withLockUnchecked({ $0.probeGeneration == probeGen }) else {
            throw HDRIError.captureFailed(Self.msgSessionReset)
        }

        // Lock WB after the first sector (and persist gains) so all 14 sectors share one white point,
        // including across mid-HDRI close/reopen or submode switches.
        if isFirstSector || stateLock.withLockUnchecked({ $0.lockedProbeWBGains == nil }) {
            sessionQueue.async { [self] in
                guard captureToken == token,
                      stateLock.withLockUnchecked({ $0.probeGeneration == probeGen }),
                      let d = activeDevice, !lockedProbeWB, d.isWhiteBalanceModeSupported(.locked),
                      (try? d.lockForConfiguration()) != nil else { return }
                defer { d.unlockForConfiguration() }
                if softLeaf("hdri.lockProbeWB", { d.whiteBalanceMode = .locked }) {
                    lockedProbeWB = true
                    let g = d.deviceWhiteBalanceGains
                    if g.redGain.isFinite, g.greenGain.isFinite, g.blueGain.isFinite {
                        let gains = SIMD3<Float>(g.redGain, g.greenGain, g.blueGain)
                        stateLock.withLockUnchecked { s in
                            if s.probeGeneration == probeGen {
                                s.lockedProbeWBGains = gains
                            }
                        }
                    }
                }
            }
        }

        onCaptureProgress?(0.55, "Merging sector \(chosenID + 1)")

        let maxDim = max(512, min(1024, setup.hdri.resolutionWidth / 2))
        let existingRef = stateLock.withLockUnchecked { $0.sessionReferenceExposure }
        let colorLabel = stateLock.withLockUnchecked { $0.activeColorSpace.rawValue }
        let gpuCtx = self.gpuCIContext
        let swCtx = self.softwareCIContext

        let decodeTask = Task.detached(priority: .userInitiated) { () throws -> (
            merged: LinearHDRImage,
            refExposure: Double?,
            record: [String: Any],
            aspect: Double
        ) in
            try Task.checkCancellation()
            let ciCtx = AppForegroundGate.isBackgrounded ? swCtx : gpuCtx
            let rawPhotos = capturedPhotos.filter(\.isRaw)
            let procPhotos = capturedPhotos.filter { !$0.isRaw }
            let pairCount = max(procPhotos.count, rawPhotos.count)
            guard pairCount > 0 else {
                throw HDRIError.captureFailed("Empty bracket payload.")
            }

            // Group raw and processed photos by bracket slot (matching EV bias, else arrival order).
            var usedRaw = Set<Int>()
            var entries: [[String: Any]] = []
            var bracketFrames: [HDRBracketFrame] = []
            var calCard: [String: Any]?
            var targetSize: (w: Int, h: Int)?
            var aspect = 4.0 / 3.0

            let sortedProc = procPhotos.sorted { $0.ev < $1.ev }
            let sortedRaw = rawPhotos.sorted { $0.ev < $1.ev }
            let primaryList = sortedProc.isEmpty ? sortedRaw : sortedProc
            var paired: [(item: CapturedPhotoItem, raw: CapturedPhotoItem?)] = []
            paired.reserveCapacity(primaryList.count)

            for (idx, item) in primaryList.enumerated() {
                let matchedRaw: CapturedPhotoItem? = {
                    if item.isRaw { return item }
                    if let ri = sortedRaw.indices.first(where: { !usedRaw.contains($0) && abs(sortedRaw[$0].ev - item.ev) < 0.05 }) {
                        usedRaw.insert(ri)
                        return sortedRaw[ri]
                    }
                    if idx < sortedRaw.count, !usedRaw.contains(idx) {
                        usedRaw.insert(idx)
                        return sortedRaw[idx]
                    }
                    return nil
                }()
                paired.append((item, matchedRaw))

                let stem = String(format: "sector_%02d_b%d", chosenID, idx)
                var entry: [String: Any] = [
                    "index": idx,
                    "ev": SafeJSON.finite(item.ev),
                    "exposure_s": SafeJSON.finite(item.exposureSeconds),
                    "iso": SafeJSON.finite(item.iso),
                    "aperture": SafeJSON.finite(item.aperture),
                    "t_host": SafeJSON.finite(item.tHost),
                ]

                if !item.isRaw, let data = item.fileData {
                    let fname = "\(stem).\(item.fileExtension)"
                    do {
                        try data.write(to: bracketsDir.appending(path: fname), options: .atomic)
                        entry["file"] = fname
                    } catch {
                        AppLogger.error("hdri", "failed to write bracket \(fname): \(error.localizedDescription)")
                        throw error
                    }
                }
                if let raw = matchedRaw, let rawData = raw.fileData {
                    let rname = "\(stem).dng"
                    do {
                        try rawData.write(to: bracketsDir.appending(path: rname), options: .atomic)
                        entry["raw_file"] = rname
                    } catch {
                        AppLogger.error("hdri", "failed to write RAW bracket \(rname): \(error.localizedDescription)")
                        throw error
                    }
                }
                if calCard == nil {
                    calCard = item.calibrationCard ?? matchedRaw?.calibrationCard
                }
                entries.append(entry)
            }

            // Prefer true-linear DNG decode ONLY when every bracket decodes cleanly from DNG
            // (never mix linear DNG and processed HEIC/JPEG tone curves in one merge).
            if paired.allSatisfy({ $0.raw?.fileData != nil }) {
                var rawFrames: [HDRBracketFrame] = []
                var rawSize: (w: Int, h: Int)?
                for (item, raw) in paired {
                    try Task.checkCancellation()
                    let activeCtx = AppForegroundGate.isBackgrounded ? swCtx : ciCtx
                    guard let rawData = raw?.fileData,
                          let d = Self.decodeLinearRGB(dngData: rawData, maxDim: maxDim, fixedSize: rawSize, context: activeCtx) else {
                        rawFrames.removeAll()
                        break
                    }
                    if rawSize == nil { rawSize = (d.w, d.h) }
                    guard d.w == rawSize?.w, d.h == rawSize?.h else {
                        rawFrames.removeAll()
                        break
                    }
                    let src = raw ?? item
                    rawFrames.append(HDRBracketFrame(
                        width: d.w,
                        height: d.h,
                        linearRGB: d.rgb,
                        exposureSeconds: src.exposureSeconds > 0 ? src.exposureSeconds : item.exposureSeconds,
                        iso: src.iso > 0 ? src.iso : item.iso,
                        ev: item.ev
                    ))
                }
                if rawFrames.count == paired.count, let rs = rawSize {
                    bracketFrames = rawFrames
                    targetSize = rs
                    aspect = Double(rs.w) / Double(max(1, rs.h))
                }
            }

            if bracketFrames.isEmpty {
                for (item, _) in paired {
                    let activeCtx = AppForegroundGate.isBackgrounded ? swCtx : ciCtx
                    guard let cg = item.cgImage,
                          let d = Self.decodeLinearRGB(cgImage: cg, maxDim: maxDim, fixedSize: targetSize, context: activeCtx) else {
                        continue
                    }
                    if targetSize == nil {
                        targetSize = (d.w, d.h)
                        aspect = Double(d.w) / Double(max(1, d.h))
                    }
                    if d.w == targetSize?.w, d.h == targetSize?.h {
                        bracketFrames.append(HDRBracketFrame(
                            width: d.w,
                            height: d.h,
                            linearRGB: d.rgb,
                            exposureSeconds: item.exposureSeconds,
                            iso: item.iso,
                            ev: item.ev
                        ))
                    }
                }
            }

            guard !bracketFrames.isEmpty else {
                throw HDRIError.mergeFailed
            }

            let hasAbsoluteExp = bracketFrames.allSatisfy { $0.exposureSeconds > 0 && $0.iso > 0 }
            let merged: LinearHDRImage?
            let chosenRef: Double?
            if hasAbsoluteExp {
                let ref = existingRef ?? HDRIStitcher.referenceExposure(for: bracketFrames)
                chosenRef = ref
                merged = existingRef == nil
                    ? HDRIStitcher.mergeBrackets(bracketFrames)
                    : HDRIStitcher.mergeBracketsWithReference(bracketFrames, referenceExposure: ref)
            } else {
                chosenRef = existingRef
                merged = HDRIStitcher.mergeBrackets(bracketFrames)
            }
            guard let merged else { throw HDRIError.mergeFailed }

            let m = pose.c2w
            let rotCols: [Double] = [
                Double(m.columns.0.x), Double(m.columns.0.y), Double(m.columns.0.z),
                Double(m.columns.1.x), Double(m.columns.1.y), Double(m.columns.1.z),
                Double(m.columns.2.x), Double(m.columns.2.y), Double(m.columns.2.z),
            ]
            var record: [String: Any] = [
                "sector_id": chosenID,
                "t_host": SafeJSON.finite(tStart),
                "azimuth_deg": SafeJSON.finite(pose.azimuthDeg),
                "elevation_deg": SafeJSON.finite(pose.elevationDeg),
                "h_fov_deg": SafeJSON.finite(fovInfo.hFov),
                "v_fov_deg": SafeJSON.finite(fovInfo.vFov),
                "rotation_c2w_col_major": rotCols,
                "lens": lensName,
                "color_space": colorLabel,
                "merged_width": merged.width,
                "merged_height": merged.height,
                "brackets": entries,
            ]
            if let calCard {
                record["camera_calibration"] = calCard
            }
            try Task.checkCancellation()
            return (merged, chosenRef, record, aspect)
        }
        let processedResult = try await withTaskCancellationHandler {
            try await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }

        // Refine vertical FOV from actual decoded image aspect if needed.
        let hFov = fovInfo.hFov
        let vFov: Double = {
            if fovInfo.fromIntrinsics { return fovInfo.vFov }
            let tanH = tan(hFov * .pi / 360.0)
            return 2.0 * atan(tanH / max(0.25, processedResult.aspect)) * 180.0 / .pi
        }()

        let sectorCapture = HDRSectorCapture(
            sectorID: chosenID,
            azimuthDeg: pose.azimuthDeg,
            elevationDeg: pose.elevationDeg,
            hFovDeg: hFov,
            vFovDeg: vFov,
            rotationMatrix: pose.c2w,
            image: processedResult.merged
        )

        guard let (updatedSector, allRecords, snap) = stateLock.withLockUnchecked({ s -> (HDRISector, [[String: Any]], HDRIProgress)? in
            guard s.probeGeneration == probeGen else { return nil }
            if s.sessionReferenceExposure == nil {
                s.sessionReferenceExposure = processedResult.refExposure
            }
            s.capturedSectors[chosenID] = sectorCapture
            s.bracketRecords[chosenID] = processedResult.record
            if let idx = s.progress.sectors.firstIndex(where: { $0.id == chosenID }) {
                s.progress.sectors[idx].captured = true
            }
            Self.refreshNearestSector(&s.progress, forward: pose.forward)
            let count = s.progress.capturedCount
            let total = s.progress.sectors.count
            s.progress.statusNote = count >= total
                ? "All \(total) sectors captured — ready to stitch"
                : "Captured \(count)/\(total)"
            let sec = s.progress.sectors.first(where: { $0.id == chosenID })
                ?? HDRISector(id: chosenID, azimuthDeg: pose.azimuthDeg, elevationDeg: pose.elevationDeg, captured: true)
            let ordered = s.bracketRecords.keys.sorted().compactMap { s.bracketRecords[$0] }
            return (sec, ordered, s.progress)
        }) else {
            throw HDRIError.captureFailed(Self.msgSessionReset)
        }

        Self.writeBracketsJSON(records: allRecords, to: bracketsDir.appending(path: "brackets.json"), refExposure: processedResult.refExposure)
        onCaptureProgress?(1.0, "Sector \(chosenID + 1) saved")
        onProgress?(snap)
        AppLogger.info("hdri", "captured sector \(chosenID) (az=\(String(format: "%.1f", pose.azimuthDeg))°, el=\(String(format: "%.1f", pose.elevationDeg))°, \(capturedPhotos.count) photos)")
        return updatedSector
    }

    /// Stitches all captured sectors into `hdriDir/{env.exr, env.hdr, env_preview.png, coverage.json, sh_lighting.json}`.
    @discardableResult
    func finishStitch(into hdriDir: URL) async throws -> HDRIStitchResult {
        let (sectors, sectorMeta, setup, records, refExp, startSnap, stitchGen) = try stateLock.withLockUnchecked { s throws -> (
            [HDRSectorCapture], [HDRISector], Setup, [[String: Any]], Double?, HDRIProgress, UInt64
        ) in
            guard !s.progress.isStitching else { throw HDRIError.busy }
            let list = s.capturedSectors.keys.sorted().compactMap { s.capturedSectors[$0] }
            let recs = s.bracketRecords.keys.sorted().compactMap { s.bracketRecords[$0] }
            guard !list.isEmpty else { throw HDRIError.noSectorsCaptured }
            guard s.setup.hdri.writeEXR || s.setup.hdri.writeHDR else {
                throw NSError(domain: "anomaly.witness.hdri", code: 1, userInfo: [NSLocalizedDescriptionKey: "Enable EXR or HDR output before stitching."])
            }
            s.progress.isStitching = true
            s.progress.stitchProgress = 0
            s.progress.statusNote = "Stitching \(list.count) sectors…"
            return (list, s.progress.sectors, s.setup, recs, s.sessionReferenceExposure, s.progress, s.probeGeneration)
        }
        onProgress?(startSnap)

        let width = max(256, min(4096, (setup.hdri.resolutionWidth / 2) * 2))
        let writeEXR = setup.hdri.writeEXR
        let writeHDR = setup.hdri.writeHDR

        let sq = self.stitchQueue
        do {
            let stitchTask = Task.detached(priority: .userInitiated) { [weak self] () throws -> (HDRIStitchResult, UIImage?) in
                try Task.checkCancellation()
                // Run `DispatchQueue.concurrentPerform`-based stitching on a dedicated GCD queue
                // instead of blocking a Swift Concurrency cooperative-pool thread.
                let maybeStitched: HDRIStitchResult? = await withCheckedContinuation { cont in
                    sq.async { [weak self] in
                        let out = HDRIStitcher.stitchEquirectangular(
                            sectors: sectors,
                            width: width,
                            progress: { [weak self] frac in
                                guard let self else { return }
                                let snap = self.stateLock.withLockUnchecked { s -> HDRIProgress? in
                                    guard s.probeGeneration == stitchGen else { return nil }
                                    s.progress.stitchProgress = min(0.95, frac * 0.95)
                                    return s.progress
                                }
                                if let snap { self.onProgress?(snap) }
                            }
                        )
                        cont.resume(returning: out)
                    }
                }
                try Task.checkCancellation()
                guard let stitched = maybeStitched else {
                    throw HDRIError.stitchFailed
                }
                if let self, self.stateLock.withLockUnchecked({ $0.probeGeneration != stitchGen }) {
                    throw HDRIError.captureFailed(Self.msgSessionReset)
                }
                let img = try HDRIStitcher.writeOutputs(
                    stitched,
                    to: hdriDir,
                    writeEXR: writeEXR,
                    writeHDR: writeHDR,
                    sectors: sectorMeta
                )
                try Task.checkCancellation()
                if !records.isEmpty {
                    if let self, self.stateLock.withLockUnchecked({ $0.probeGeneration != stitchGen }) {
                        throw HDRIError.captureFailed(Self.msgSessionReset)
                    }
                    let bDir = hdriDir.appending(path: "brackets", directoryHint: .isDirectory)
                    Self.writeBracketsJSON(records: records, to: bDir.appending(path: "brackets.json"), refExposure: refExp)
                }
                return (stitched, img)
            }
            let (result, preview) = try await withTaskCancellationHandler {
                try await stitchTask.value
            } onCancel: {
                stitchTask.cancel()
            }

            guard let doneSnap = stateLock.withLockUnchecked({ s -> HDRIProgress? in
                guard s.probeGeneration == stitchGen else { return nil }
                s.progress.isStitching = false
                s.progress.stitchProgress = 1.0
                s.progress.dynamicRangeEV = result.dynamicRangeEV
                s.progress.dominantLightKelvin = result.dominantLightKelvin
                if let preview { s.progress.lastPreviewImage = preview }
                s.progress.statusNote = String(
                    format: "Saved · %.0f%% · %.1f EV · %.0f K",
                    result.coverageFraction * 100.0,
                    result.dynamicRangeEV,
                    result.dominantLightKelvin
                )
                return s.progress
            }) else {
                throw HDRIError.captureFailed(Self.msgSessionReset)
            }
            onProgress?(doneSnap)
            AppLogger.info("hdri", "stitched \(result.image.width)x\(result.image.height) cov=\(String(format: "%.2f", result.coverageFraction)) dr=\(String(format: "%.1f", result.dynamicRangeEV))EV cct=\(Int(result.dominantLightKelvin))K")
            return result
        } catch {
            let errSnap = stateLock.withLockUnchecked { s -> HDRIProgress? in
                guard s.probeGeneration == stitchGen else { return nil }
                s.progress.isStitching = false
                s.progress.statusNote = error.localizedDescription
                return s.progress
            }
            if let errSnap { onProgress?(errSnap) }
            throw error
        }
    }

    // MARK: - Clean Plate (Matched Exposure + Temporal Median)

    /// Captures `setup.hdri.cleanPlateFrames` frames matched to `matched` (or locked to the current reading),
    /// computes `HDRIStitcher.temporalMedian`, and writes `clean_plate_<nn>.{exr,png,dng?,json}` into `platesDir`.
    @discardableResult
    func captureCleanPlate(into platesDir: URL, matched: MatchedExposure? = nil) async throws -> CleanPlateResult {
        let (setup, effectiveMatch, orientation, token) = try await beginExclusiveCapture(overrideMatched: matched)
        defer {
            sessionQueue.async { [self] in
                guard captureToken == token else { return }
                if let d = activeDevice { releaseDeviceLocks(d) }
                isCapturing = false
            }
        }

        // Switch lens if matched take used a different lens, then lock exposure/WB/focus/aperture.
        let actualMeta = try await prepareCleanPlateCamera(matched: effectiveMatch, setup: setup)
        let finalRot = resolvePhotoRotation(fallback: orientation)
        let frameCount = max(1, min(15, setup.hdri.cleanPlateFrames))
        let maxDim = frameCount > 7 ? 1536 : 2048
        let captureRefDNG: Bool
        if setup.hdri.saveRawDNG {
            captureRefDNG = await supportsBayerRaw()
        } else {
            captureRefDNG = false
        }
        let totalSteps = Double(frameCount + (captureRefDNG ? 2 : 1))

        var linearFrames: [LinearHDRImage] = []
        linearFrames.reserveCapacity(frameCount)
        var firstDNG: Data?
        var targetSize: (w: Int, h: Int)?
        var firstTHost: Double?
        var lastTHost: Double?

        // Capture all median frames on the same processed-only path so we never mix
        // RAW+processed or linear-DNG tone curves with processed frames in the median stack.
        for i in 0..<frameCount {
            try Task.checkCancellation()
            onCaptureProgress?(Double(i) / totalSteps, "Clean plate \(i + 1)/\(frameCount)")
            let items = try await performSinglePhotoCapture(wantRaw: false, useConstantColor: false, rotationAngle: finalRot)
            guard let proc = items.first(where: { !$0.isRaw }), let cg = proc.cgImage else { continue }
            if firstTHost == nil { firstTHost = proc.tHost }
            lastTHost = proc.tHost

            if let d = Self.decodeLinearRGB(cgImage: cg, maxDim: maxDim, fixedSize: targetSize, context: self.ciContext) {
                if targetSize == nil { targetSize = (d.w, d.h) }
                if d.w == targetSize?.w, d.h == targetSize?.h {
                    linearFrames.append(LinearHDRImage(
                        width: d.w,
                        height: d.h,
                        rgb: d.rgb,
                        chromaticities: ColorScience.rec709Primaries
                    ))
                }
            }
        }

        if captureRefDNG {
            onCaptureProgress?(Double(frameCount) / totalSteps, "Capturing reference DNG…")
            let rawItems = try await performSinglePhotoCapture(wantRaw: true, useConstantColor: false, rotationAngle: finalRot)
            firstDNG = rawItems.first(where: \.isRaw)?.fileData
        }

        guard !linearFrames.isEmpty else {
            throw HDRIError.captureFailed("No clean-plate frames could be decoded.")
        }

        onCaptureProgress?((totalSteps - 1.0) / totalSteps, "Computing median plate…")

        let dngToSave = firstDNG
        let t0 = firstTHost ?? ClockSync.hostTimeNow()
        let t1 = lastTHost ?? t0

        let plateTask = Task.detached(priority: .userInitiated) { () throws -> CleanPlateResult in
            try Task.checkCancellation()
            guard let median = HDRIStitcher.temporalMedian(linearFrames) else {
                throw HDRIError.mergeFailed
            }
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: platesDir, withIntermediateDirectories: true)
            let idx = Self.nextPlateIndex(in: platesDir, prefix: "clean_plate_")
            let stem = String(format: "clean_plate_%02d", idx)

            let exrURL = platesDir.appending(path: "\(stem).exr")
            let pngURL = platesDir.appending(path: "\(stem).png")
            let dngURL = platesDir.appending(path: "\(stem).dng")
            let jsonURL = platesDir.appending(path: "\(stem).json")

            var files: [String] = []
            try EXRExporter.write(median, to: exrURL)
            files.append(exrURL.lastPathComponent)

            var wrotePNG: URL?
            var preview: UIImage?
            let fallbackPNG: () -> Data? = {
                guard let raw = HDRIStitcher.renderPreviewPNG(median, maxWidth: median.width) else { return nil }
                guard ((finalRot % 360) + 360) % 360 != 0,
                      let cg = UIImage(data: raw)?.cgImage else { return raw }
                return Self.encodeRotatedPNG(cg, clockwiseDegrees: finalRot) ?? raw
            }
            if let pngData = Self.encodeLinearToSRGBPNG(median, clockwiseDegrees: finalRot) ?? fallbackPNG() {
                try pngData.write(to: pngURL, options: .atomic)
                wrotePNG = pngURL
                files.append(pngURL.lastPathComponent)
                preview = UIImage(data: pngData)
            }

            var wroteDNG: URL?
            if let dngToSave {
                try dngToSave.write(to: dngURL, options: .atomic)
                wroteDNG = dngURL
                files.append(dngURL.lastPathComponent)
            }

            var meta: [String: Any] = [
                "schema": 1,
                "kind": "clean_plate",
                "created_at": SafeJSON.isoString(),
                "index": idx,
                "method": "temporal_median",
                "frame_count": linearFrames.count,
                "width": median.width,
                "height": median.height,
                "color_space": "linear_rec709",
                "rotation_deg": finalRot,
                "first_t_host": SafeJSON.finite(t0),
                "last_t_host": SafeJSON.finite(t1),
                "actual": actualMeta,
                "files": files,
            ]
            if let effectiveMatch, let matchDict = SafeJSON.dictionary(from: effectiveMatch) {
                meta["matched_exposure"] = matchDict
            }
            try SafeJSON.writeThrowing(meta, to: jsonURL)

            return CleanPlateResult(
                index: idx,
                exrURL: exrURL,
                pngURL: wrotePNG,
                dngURL: wroteDNG,
                jsonURL: jsonURL,
                frameCount: linearFrames.count,
                width: median.width,
                height: median.height,
                previewImage: preview
            )
        }
        let result = try await withTaskCancellationHandler {
            try await plateTask.value
        } onCancel: {
            plateTask.cancel()
        }

        let snap = stateLock.withLockUnchecked { s -> HDRIProgress in
            s.progress.cleanPlateCount += 1
            if let img = result.previewImage { s.progress.lastPreviewImage = img }
            s.progress.statusNote = String(format: "Saved clean_plate_%02d (%d frames)", result.index, result.frameCount)
            return s.progress
        }
        onCaptureProgress?(1.0, "Clean plate saved")
        onProgress?(snap)
        AppLogger.info("hdri", "saved \(result.exrURL.lastPathComponent) (\(result.frameCount)-frame median, \(result.width)x\(result.height))")
        return result
    }

    // MARK: - Reference Chart / Ball (Constant Color)

    /// Captures a reference chart or chrome/grey ball photo, enabling iOS Constant Color (with fallback delivery)
    /// when `isConstantColorSupported && setup.hdri.useConstantColor`.
    @discardableResult
    func captureReferenceChart(label: String, into platesDir: URL) async throws -> ChartCaptureResult {
        let (setup, _, orientation, token) = try await beginExclusiveCapture(overrideMatched: nil)
        defer {
            sessionQueue.async { [self] in
                guard captureToken == token else { return }
                isCapturing = false
            }
        }

        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = trimmedLabel.isEmpty ? "Color Chart" : trimmedLabel

        let (useCC, actualMeta) = await prepareChartCamera(wantConstantColor: setup.hdri.useConstantColor)
        let finalRot = resolvePhotoRotation(fallback: orientation)
        onCaptureProgress?(0.2, useCC ? "Capturing Constant Color…" : "Capturing chart…")

        // RAW is disallowed when Constant Color is enabled (AVCapturePhotoOutput throws NSInvalidArgumentException).
        let wantRaw = !useCC && setup.hdri.saveRawDNG
        let items = try await performSinglePhotoCapture(wantRaw: wantRaw, useConstantColor: useCC, rotationAngle: finalRot)
        guard !items.isEmpty else {
            throw HDRIError.captureFailed("No chart photo returned.")
        }

        let primary = items.first { !$0.isRaw && !$0.isConstantColorFallback }
        let fallback = items.first { !$0.isRaw && $0.isConstantColorFallback }
        let raw = items.first { $0.isRaw }
        guard let mainItem = primary ?? fallback ?? raw else {
            throw HDRIError.captureFailed("No usable chart photo returned.")
        }

        let usedFallbackAsPrimary = (primary == nil && fallback != nil)
        let confidence: Float? = useCC ? (primary?.constantColorConfidence) : nil
        let requestedCC = setup.hdri.useConstantColor

        let result = try await Task.detached(priority: .userInitiated) { () throws -> ChartCaptureResult in
            try FileManager.default.createDirectory(at: platesDir, withIntermediateDirectories: true)
            let idx = Self.nextPlateIndex(in: platesDir, prefix: "chart_")
            let stem = String(format: "chart_%02d", idx)
            let jsonURL = platesDir.appending(path: "\(stem).json")

            var files: [String] = []
            let imageURL: URL
            var preview: UIImage?

            // Prefer encoded fileData so EXIF orientation, P3, and Constant Color metadata are preserved.
            if let data = mainItem.fileData {
                let ext = mainItem.isRaw ? "dng" : mainItem.fileExtension
                imageURL = platesDir.appending(path: "\(stem).\(ext)")
                try data.write(to: imageURL, options: .atomic)
                files.append(imageURL.lastPathComponent)
                preview = UIImage(data: data)
                    ?? mainItem.cgImage.flatMap { Self.rotateCGImage($0, clockwiseDegrees: finalRot) }.map { UIImage(cgImage: $0) }
            } else if let cg = mainItem.cgImage,
                      let pngData = Self.encodeRotatedPNG(cg, clockwiseDegrees: finalRot) {
                imageURL = platesDir.appending(path: "\(stem).png")
                try pngData.write(to: imageURL, options: .atomic)
                files.append(imageURL.lastPathComponent)
                preview = UIImage(data: pngData)
            } else {
                throw HDRIError.captureFailed("Could not encode chart photo.")
            }

            var fallbackURL: URL?
            if !usedFallbackAsPrimary, let fb = fallback {
                if let data = fb.fileData {
                    let u = platesDir.appending(path: "\(stem)_fallback.\(fb.fileExtension)")
                    do {
                        try data.write(to: u, options: .atomic)
                        fallbackURL = u
                        files.append(u.lastPathComponent)
                    } catch {
                        AppLogger.error("hdri", "failed to write chart fallback \(u.lastPathComponent): \(error.localizedDescription)")
                        throw error
                    }
                } else if let cg = fb.cgImage,
                          let pngData = Self.encodeRotatedPNG(cg, clockwiseDegrees: finalRot) {
                    let u = platesDir.appending(path: "\(stem)_fallback.png")
                    do {
                        try pngData.write(to: u, options: .atomic)
                        fallbackURL = u
                        files.append(u.lastPathComponent)
                    } catch {
                        AppLogger.error("hdri", "failed to write chart fallback \(u.lastPathComponent): \(error.localizedDescription)")
                        throw error
                    }
                }
            }

            var dngURL: URL?
            if let raw, !mainItem.isRaw, let data = raw.fileData {
                let u = platesDir.appending(path: "\(stem).dng")
                do {
                    try data.write(to: u, options: .atomic)
                    dngURL = u
                    files.append(u.lastPathComponent)
                } catch {
                    AppLogger.error("hdri", "failed to write chart DNG \(u.lastPathComponent): \(error.localizedDescription)")
                    throw error
                }
            }

            var meta: [String: Any] = [
                "schema": 1,
                "kind": "reference_chart",
                "created_at": SafeJSON.isoString(),
                "index": idx,
                "label": finalLabel,
                "t_host": SafeJSON.finite(mainItem.tHost),
                "exposure_s": SafeJSON.finite(mainItem.exposureSeconds),
                "iso": SafeJSON.finite(mainItem.iso),
                "aperture": SafeJSON.finite(mainItem.aperture),
                "rotation_deg": finalRot,
                "constant_color_requested": requestedCC,
                "constant_color_enabled": useCC,
                "constant_color_used_fallback": usedFallbackAsPrimary,
                "has_fallback_photo": fallbackURL != nil,
                "actual": actualMeta,
                "files": files,
            ]
            if let confidence, confidence.isFinite {
                meta["constant_color_center_weighted_mean_confidence_level"] = Double(confidence)
            }
            if let fallbackURL {
                meta["fallback_file"] = fallbackURL.lastPathComponent
            }
            if let cal = mainItem.calibrationCard {
                meta["camera_calibration"] = cal
            }
            try SafeJSON.writeThrowing(meta, to: jsonURL)

            return ChartCaptureResult(
                index: idx,
                label: finalLabel,
                imageURL: imageURL,
                dngURL: dngURL,
                fallbackURL: fallbackURL,
                jsonURL: jsonURL,
                usedConstantColor: useCC,
                constantColorConfidence: confidence,
                previewImage: preview
            )
        }.value

        let snap = stateLock.withLockUnchecked { s -> HDRIProgress in
            s.progress.chartCount += 1
            if let img = result.previewImage { s.progress.lastPreviewImage = img }
            if let c = result.constantColorConfidence {
                s.progress.statusNote = String(format: "Saved %@ · CC %.0f%%", finalLabel, c * 100.0)
            } else {
                s.progress.statusNote = "Saved \(finalLabel)"
            }
            return s.progress
        }
        onCaptureProgress?(1.0, "Chart saved")
        onProgress?(snap)
        AppLogger.info("hdri", "saved \(result.imageURL.lastPathComponent) label='\(finalLabel)' cc=\(useCC) conf=\(confidence.map { String(format: "%.2f", $0) } ?? "n/a")")
        return result
    }

    // MARK: - AVCaptureSession Configuration

    private func configureAndStartOnQueue(
        submode: HDRISubmode,
        setup: Setup,
        matched: MatchedExposure?,
        openT0: Double,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws {
        let cfgT0 = ClockSync.hostTimeNow()
        let desiredLens: String = switch submode {
        case .probe: "ultra wide"
        case .cleanPlate: matched?.lens ?? stateLock.withLockUnchecked { $0.matchedExposure?.lens } ?? setup.back.lens
        case .chart: "wide" // Back wide camera reliably supports flash + Constant Color.
        }

        let (device, resolvedName) = try Self.resolveCamera(named: desiredLens)
        let isFront = device.position == .front

        let s = session ?? AVCaptureSession()
        let isNew = (session == nil)
        if isNew {
            s.automaticallyConfiguresCaptureDeviceForWideColor = false
            // Photo-only session: never touch/fight AVAudioSession (e.g. FOA SpatialCapture).
            s.automaticallyConfiguresApplicationAudioSession = false
            installObservers(on: s)
        }

        func abortConfiguration() {
            if let di = deviceInput {
                s.removeInput(di)
                deviceInput = nil
            }
            if let po = photoOutput {
                s.removeOutput(po)
                photoOutput = nil
            }
            if let vo = videoOutput {
                vo.setSampleBufferDelegate(nil, queue: nil)
                s.removeOutput(vo)
                videoOutput = nil
            }
            s.commitConfiguration()
            removeObservers()
            if !isNew {
                if s.isRunning { s.stopRunning() }
                session = nil
                activeDevice = nil
                clockSync.setSynchronizationClock(nil)
                stateLock.withLockUnchecked { st in
                    st.isOpen = false
                    st.deviceForReading = nil
                }
            }
        }

        s.beginConfiguration()
        if s.canSetSessionPreset(.photo) {
            s.sessionPreset = .photo
        }

        if let oldInput = deviceInput, oldInput.device.uniqueID != device.uniqueID {
            saveLockedProbeWBIfNeeded(from: oldInput.device)
            releaseDeviceLocks(oldInput.device)
            lockedProbeWB = false
            s.removeInput(oldInput)
            deviceInput = nil
        } else if submode != .probe, let d = activeDevice {
            saveLockedProbeWBIfNeeded(from: d)
        }
        if deviceInput == nil {
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                abortConfiguration()
                throw error
            }
            guard s.canAddInput(input) else {
                abortConfiguration()
                throw HDRIError.configurationFailed("Cannot add camera input \(resolvedName).")
            }
            s.addInput(input)
            deviceInput = input
        }

        let po: AVCapturePhotoOutput
        if let existing = photoOutput {
            po = existing
        } else {
            let created = AVCapturePhotoOutput()
            guard s.canAddOutput(created) else {
                abortConfiguration()
                throw HDRIError.configurationFailed("Cannot add AVCapturePhotoOutput.")
            }
            s.addOutput(created)
            photoOutput = created
            po = created
        }
        po.maxPhotoQualityPrioritization = .balanced
        if po.isConstantColorSupported {
            let enableCC = (submode == .chart) && setup.hdri.useConstantColor
            softLeaf("hdri.outputConstantColor") { po.isConstantColorEnabled = enableCC }
        }

        let vo: AVCaptureVideoDataOutput
        if let existing = videoOutput {
            vo = existing
        } else {
            let created = AVCaptureVideoDataOutput()
            created.alwaysDiscardsLateVideoFrames = true
            let avail = created.availableVideoPixelFormatTypes
            if avail.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                created.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
            } else if avail.contains(kCVPixelFormatType_32BGRA) {
                created.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            }
            created.setSampleBufferDelegate(self, queue: previewQueue)
            if s.canAddOutput(created) {
                s.addOutput(created)
            }
            videoOutput = created
            vo = created
        }
        if let vConn = vo.connection(with: .video), vConn.isCameraIntrinsicMatrixDeliverySupported {
            softLeaf("hdri.intrinsics") { vConn.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }

        // Enforce P3_D65 or sRGB — NEVER Apple Log / Apple Log 2 (which deactivates AVCapturePhotoOutput).
        let chosenSpace = applySafePhotoColorSpace(to: device)
        var commitErr: String?
        let commitOK = softLeaf("hdri.commitConfiguration", onError: {
            commitErr = $0
            AppLogger.warn("hdri", $0)
        }) {
            s.commitConfiguration()
        }
        guard commitOK else {
            removeObservers()
            videoOutput?.setSampleBufferDelegate(nil, queue: nil)
            if s.isRunning { softLeaf("hdri.stopAfterCommitFail") { s.stopRunning() } }
            session = nil
            deviceInput = nil
            activeDevice = nil
            photoOutput = nil
            videoOutput = nil
            lockedProbeWB = false
            clockSync.setSynchronizationClock(nil)
            stateLock.withLockUnchecked { st in
                st.isOpen = false
                st.deviceForReading = nil
            }
            throw HDRIError.configurationFailed(commitErr ?? "Photo session commitConfiguration failed.")
        }

        // Re-verify color space after commitConfiguration and ensure zoom == 1.0 for Bayer RAW.
        let finalSpace = applySafePhotoColorSpace(to: device)
        if let pConn = po.connection(with: .video) {
            if pConn.videoScaleAndCropFactor != 1.0 {
                softLeaf("hdri.photoScale") { pConn.videoScaleAndCropFactor = 1.0 }
            }
            if submode == .probe, pConn.isVideoRotationAngleSupported(0), pConn.videoRotationAngle != 0 {
                softLeaf("hdri.photoRotationReset") { pConn.videoRotationAngle = 0 }
            }
        }

        // Reset exposure/WB to continuous auto when switching submodes, or restore saved WB gains
        // when reopening `.probe` mid-session with already-captured sectors.
        let savedProbeWB: SIMD3<Float>? = stateLock.withLockUnchecked { st in
            (submode == .probe && !st.capturedSectors.isEmpty) ? st.lockedProbeWBGains : nil
        }
        if let wb = savedProbeWB {
            if !lockedProbeWB {
                releaseDeviceLocks(device)
                lockedProbeWB = applyLockedWhiteBalanceGains(wb, to: device)
            }
        } else if submode != .probe || !lockedProbeWB {
            releaseDeviceLocks(device)
            lockedProbeWB = false
        }

        let cfgMs = Int(((ClockSync.hostTimeNow() - cfgT0) * 1000).rounded())
        if isCancelled() {
            AppLogger.debug("hdri", "open cancelled before startRunning (config=\(cfgMs)ms, isNew=\(isNew))")
            if isNew {
                removeObservers()
                videoOutput?.setSampleBufferDelegate(nil, queue: nil)
                session = nil
                deviceInput = nil
                activeDevice = nil
                photoOutput = nil
                videoOutput = nil
            }
            throw CancellationError()
        }

        session = s
        activeDevice = device
        activeLensName = resolvedName
        clockSync.setSynchronizationClock(s.synchronizationClock)

        var startMs = 0
        var startOK = true
        if !s.isRunning {
            AppLogger.debug("hdri", "config done in \(cfgMs) ms (lens=\(resolvedName), isNew=\(isNew)); calling startRunning")
            let startT0 = ClockSync.hostTimeNow()
            startOK = softLeaf("hdri.startRunning", onError: { AppLogger.error("hdri", $0) }) {
                s.startRunning()
            }
            startMs = Int(((ClockSync.hostTimeNow() - startT0) * 1000).rounded())
        }
        guard startOK, s.isRunning, !s.isInterrupted else {
            let reason = s.isInterrupted ? "Camera is interrupted." : "Photo session failed to start."
            AppLogger.warn("hdri", "\(reason) (config=\(cfgMs)ms start=\(startMs)ms)")
            if s.isRunning { softLeaf("hdri.stopFailedStart") { s.stopRunning() } }
            removeObservers()
            videoOutput?.setSampleBufferDelegate(nil, queue: nil)
            session = nil
            deviceInput = nil
            activeDevice = nil
            photoOutput = nil
            videoOutput = nil
            lockedProbeWB = false
            clockSync.setSynchronizationClock(nil)
            stateLock.withLockUnchecked { st in
                st.isOpen = false
                st.deviceForReading = nil
            }
            throw HDRIError.configurationFailed(reason)
        }
        runtimeErrorRetryCount = 0

        stateLock.withLockUnchecked { st in
            st.isOpen = true
            st.isFront = isFront
            st.activeColorSpace = finalSpace == .P3_D65 ? .p3D65 : (chosenSpace == .P3_D65 ? .p3D65 : .rec709)
            st.latestIntrinsics = nil
            st.deviceForReading = device
        }
        let totalMs = Int(((ClockSync.hostTimeNow() - openT0) * 1000).rounded())
        AppLogger.info("hdri", "opened in \(totalMs) ms (config=\(cfgMs)ms start=\(startMs)ms inPlace=\(!isNew)) submode=\(submode.rawValue) lens=\(resolvedName) color=\(finalSpace.rawValue) maxBracket=\(po.maxBracketedCapturePhotoCount) cc=\(po.isConstantColorSupported)")
    }

    @discardableResult
    private func applySafePhotoColorSpace(to device: AVCaptureDevice) -> AVCaptureColorSpace {
        let supported = device.activeFormat.supportedColorSpaces
        let target: AVCaptureColorSpace = supported.contains(.P3_D65) ? .P3_D65 : .sRGB
        guard (try? device.lockForConfiguration()) != nil else { return target }
        defer { device.unlockForConfiguration() }
        if device.activeColorSpace != target, supported.contains(target) {
            softLeaf("hdri.colorSpace") { device.activeColorSpace = target }
        }
        if device.videoZoomFactor != 1.0 {
            softLeaf("hdri.zoom") { device.videoZoomFactor = 1.0 }
        }
        if device.isGeometricDistortionCorrectionSupported, device.isGeometricDistortionCorrectionEnabled {
            softLeaf("hdri.gdc") { device.isGeometricDistortionCorrectionEnabled = false }
        }
        return device.activeColorSpace
    }

    private func switchLensIfNeeded(_ lensName: String) throws {
        guard let s = session else { throw HDRIError.notOpen }
        let (device, resolved) = try Self.resolveCamera(named: lensName)
        guard activeDevice?.uniqueID != device.uniqueID else { return }

        let input = try AVCaptureDeviceInput(device: device)
        s.beginConfiguration()
        if let old = deviceInput { s.removeInput(old) }
        guard s.canAddInput(input) else {
            if let old = deviceInput, s.canAddInput(old) { s.addInput(old) }
            s.commitConfiguration()
            throw HDRIError.configurationFailed("Cannot switch to lens \(resolved).")
        }
        s.addInput(input)
        deviceInput = input
        if let vConn = videoOutput?.connection(with: .video), vConn.isCameraIntrinsicMatrixDeliverySupported {
            softLeaf("hdri.intrinsics") { vConn.isCameraIntrinsicMatrixDeliveryEnabled = true }
        }
        s.commitConfiguration()

        let cs = applySafePhotoColorSpace(to: device)
        activeDevice = device
        activeLensName = resolved
        stateLock.withLockUnchecked { st in
            st.isFront = device.position == .front
            st.activeColorSpace = cs == .P3_D65 ? .p3D65 : .rec709
            st.latestIntrinsics = nil
            st.deviceForReading = device
        }
    }

    private static func resolveCamera(named name: String) throws -> (AVCaptureDevice, String) {
        let lower = name.lowercased()
        if lower == "truedepth" || lower == "front" {
            if let d = AVCaptureDevice.default(.builtInTrueDepthCamera, for: .video, position: .front)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) {
                return (d, "truedepth")
            }
        } else if lower.contains("ultra") {
            if let d = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) {
                return (d, "ultra wide")
            }
        } else if lower.contains("tele") {
            if let d = AVCaptureDevice.default(.builtInTelephotoCamera, for: .video, position: .back) {
                return (d, "telephoto")
            }
        }
        if let wide = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) {
            return (wide, "wide")
        }
        throw HDRIError.noCamera
    }

    private func installObservers(on s: AVCaptureSession) {
        removeObservers()
        let nc = NotificationCenter.default
        observerTokens.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: s, queue: nil) { [weak self, weak s] note in
            let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let msg = err?.localizedDescription ?? "Photo session runtime error"
            AppLogger.error("hdri", msg)
            self?.sessionQueue.async { [weak self, weak s] in
                guard let self, let s, self.session === s else { return }
                let pending = Array(self.inFlightDelegates.values)
                self.inFlightDelegates.removeAll()
                for d in pending {
                    d.cancel(with: HDRIError.captureFailed(msg))
                }
                let isOpen = self.stateLock.withLockUnchecked { $0.isOpen }
                let isMediaReset = (err?.domain == AVFoundationErrorDomain)
                    && (err?.code == AVError.Code.mediaServicesWereReset.rawValue)
                if isOpen, isMediaReset, !AppForegroundGate.isBackgrounded, self.runtimeErrorRetryCount < 3 {
                    self.runtimeErrorRetryCount += 1
                    AppLogger.info("hdri", "restarting photo session after mediaServicesWereReset (attempt \(self.runtimeErrorRetryCount))")
                    s.startRunning()
                    if s.isRunning, !s.isInterrupted {
                        self.runtimeErrorRetryCount = 0
                        self.clockSync.setSynchronizationClock(s.synchronizationClock)
                        self.onInterruptionEnded?()
                        return
                    }
                }
                self.onTrouble?(msg)
            }
        })
        observerTokens.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: s, queue: nil) { [weak self] note in
            let raw = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue ?? -1
            AppLogger.warn("hdri", "photo session interrupted (reason=\(raw))")
            self?.sessionQueue.async { [weak self] in
                guard let self else { return }
                let pending = Array(self.inFlightDelegates.values)
                self.inFlightDelegates.removeAll()
                for d in pending {
                    d.cancel(with: HDRIError.captureFailed(Self.msgCameraInterrupted))
                }
            }
            self?.onTrouble?(Self.msgCameraInterrupted)
        })
        observerTokens.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: s, queue: nil) { [weak self, weak s] _ in
            AppLogger.info("hdri", "photo session interruption ended")
            self?.sessionQueue.async { [weak self, weak s] in
                guard let self, let s, self.session === s else { return }
                self.runtimeErrorRetryCount = 0
                if !s.isRunning {
                    s.startRunning()
                }
                if s.isRunning, !s.isInterrupted {
                    self.clockSync.setSynchronizationClock(s.synchronizationClock)
                    self.onInterruptionEnded?()
                }
            }
        })
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        for token in observerTokens {
            nc.removeObserver(token)
        }
        observerTokens.removeAll()
    }

    // MARK: - Capture Helpers

    private struct PoseSample: Sendable {
        var azimuthDeg: Double
        var elevationDeg: Double
        var forward: SIMD3<Float>
        var c2w: simd_float3x3
    }

    private func beginSectorCapture(targetSectorID: Int?) async throws -> (
        Setup, PoseSample, Int, (hFov: Double, vFov: Double, fromIntrinsics: Bool), String, Bool, UInt64, UInt64
    ) {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                guard let s = session, s.isRunning, !s.isInterrupted, let d = activeDevice, photoOutput != nil else {
                    cont.resume(throwing: HDRIError.notOpen)
                    return
                }
                guard !isCapturing else {
                    cont.resume(throwing: HDRIError.busy)
                    return
                }
                captureToken &+= 1
                let token = captureToken
                isCapturing = true

                // Ensure auto-exposure is active for AVCaptureAutoExposureBracketedStillImageSettings.
                if d.exposureMode == .custom || d.exposureMode == .locked {
                    if d.isExposureModeSupported(.continuousAutoExposure), (try? d.lockForConfiguration()) != nil {
                        defer { d.unlockForConfiguration() }
                        softLeaf("hdri.restoreAE") { d.exposureMode = .continuousAutoExposure }
                    }
                }

                let pose = currentPoseSample()
                let (setup, chosenID, isFirst, intr, probeGen) = stateLock.withLockUnchecked { st -> (Setup, Int, Bool, (matrix: simd_float3x3, width: Int, height: Int)?, UInt64) in
                    Self.refreshNearestSector(&st.progress, forward: pose.forward)
                    let id: Int
                    if let targetSectorID, st.progress.sectors.contains(where: { $0.id == targetSectorID }) {
                        id = targetSectorID
                    } else if let nearest = st.progress.nearestSectorID {
                        id = nearest
                    } else {
                        id = Self.nearestSector(in: st.progress.sectors, to: pose.forward, uncapturedOnly: false)?.id ?? 0
                    }
                    return (st.setup, id, st.capturedSectors.isEmpty, st.latestIntrinsics, st.probeGeneration)
                }

                let fov = Self.computeFOV(device: d, intrinsics: intr)
                cont.resume(returning: (setup, pose, chosenID, fov, activeLensName, isFirst, token, probeGen))
            }
        }
    }

    private func beginExclusiveCapture(overrideMatched: MatchedExposure?) async throws -> (Setup, MatchedExposure?, UIInterfaceOrientation, UInt64) {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                guard let s = session, s.isRunning, !s.isInterrupted, activeDevice != nil, photoOutput != nil else {
                    cont.resume(throwing: HDRIError.notOpen)
                    return
                }
                guard !isCapturing else {
                    cont.resume(throwing: HDRIError.busy)
                    return
                }
                captureToken &+= 1
                let token = captureToken
                isCapturing = true
                let snap = stateLock.withLockUnchecked { ($0.setup, overrideMatched ?? $0.matchedExposure, $0.orientation, token) }
                cont.resume(returning: snap)
            }
        }
    }

    private func resolvePhotoRotation(fallback orientation: UIInterfaceOrientation) -> Int {
        let backRot: Int
        #if !targetEnvironment(simulator)
        if let g = sensorEngine.gravity, let rot = TurnMath.backRotation(gravity: g) {
            backRot = rot
        } else {
            backRot = TurnMath.backRotation(interfaceOrientation: orientation)
        }
        #else
        backRot = TurnMath.backRotation(interfaceOrientation: orientation)
        #endif
        let isFront = stateLock.withLockUnchecked { $0.isFront }
        return isFront ? TurnMath.frontRotation(fromBack: backRot) : backRot
    }

    private func supportsBayerRaw() async -> Bool {
        await withCheckedContinuation { cont in
            sessionQueue.async { [self] in
                guard let d = activeDevice, let po = photoOutput else {
                    cont.resume(returning: false)
                    return
                }
                cont.resume(returning: bayerRawFormat(for: po, device: d) != 0)
            }
        }
    }

    private func prepareCleanPlateCamera(matched: MatchedExposure?, setup: Setup) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                do {
                    if let matched {
                        try switchLensIfNeeded(matched.lens)
                    }
                    guard let d = activeDevice else {
                        cont.resume(throwing: HDRIError.notOpen)
                        return
                    }
                    // Disable Constant Color when capturing clean plates.
                    if let po = photoOutput, po.isConstantColorEnabled, let s = session {
                        s.beginConfiguration()
                        softLeaf("hdri.disableCC") { po.isConstantColorEnabled = false }
                        s.commitConfiguration()
                    }

                    let fmt = d.activeFormat
                    let lens = activeLensName
                    let sq = sessionQueue
                    // Use an atomic counter instead of DispatchGroup so a dropped callback on
                    // interruption cannot hang or dispose an unbalanced DispatchGroup.
                    let fallbackMeta = Self.snapshotDeviceMeta(d, lensName: lens)
                    let fallbackBox = OSAllocatedUnfairLock(uncheckedState: fallbackMeta)
                    let waitState = OSAllocatedUnfairLock(initialState: (pending: 1, done: false))
                    let finishWith: @Sendable (Bool) -> Void = { onSessionQueue in
                        let should = waitState.withLock { st -> Bool in
                            if st.done { return false }
                            st.done = true
                            return true
                        }
                        guard should else { return }
                        let meta = onSessionQueue
                            ? Self.snapshotDeviceMeta(d, lensName: lens)
                            : fallbackBox.withLockUnchecked { $0 }
                        cont.resume(returning: meta)
                    }
                    let finishOnce: @Sendable () -> Void = { finishWith(true) }
                    let makeLeaveOnce: () -> (@Sendable () -> Void) = {
                        waitState.withLock { $0.pending += 1 }
                        let left = OSAllocatedUnfairLock(initialState: false)
                        return {
                            let first = left.withLock { flag -> Bool in
                                if flag { return false }
                                flag = true
                                return true
                            }
                            guard first else { return }
                            let ready = waitState.withLock { st -> Bool in
                                st.pending = max(0, st.pending - 1)
                                return st.pending == 0 && !st.done
                            }
                            if ready {
                                sq.async(execute: finishOnce)
                            }
                        }
                    }

                    try d.lockForConfiguration()
                    do {
                        defer { d.unlockForConfiguration() }
                        if let m = matched {
                            if d.isExposureModeSupported(.custom) {
                                let dur = Self.clampDuration(m.exposureS, format: fmt)
                                let minISO = fmt.minISO.isFinite ? fmt.minISO : 50
                                let maxISO = fmt.maxISO.isFinite ? max(minISO, fmt.maxISO) : minISO
                                let rawISO = m.iso.isFinite ? Float(m.iso) : minISO
                                let iso = min(max(rawISO, minISO), maxISO)
                                var appliedWithAperture = false
                                if #available(iOS 27.0, *), ShippedAPI.lensAperture,
                                   let ap = m.aperture, ap.isFinite, ap > 0,
                                   fmt.minLensAperture.isFinite, fmt.maxLensAperture.isFinite,
                                   fmt.maxLensAperture > fmt.minLensAperture {
                                    let clampedAp = min(max(Float(ap), fmt.minLensAperture), fmt.maxLensAperture)
                                    if fmt.supportsExposureModeCustom(lensAperture: clampedAp, duration: dur, iso: iso) {
                                        let leave = makeLeaveOnce()
                                        let ok = softLeaf("hdri.matchExpAp") {
                                            d.setExposureModeCustom(lensAperture: clampedAp, duration: dur, iso: iso) { _ in leave() }
                                        }
                                        if ok {
                                            appliedWithAperture = true
                                        } else {
                                            leave()
                                        }
                                    }
                                }
                                if !appliedWithAperture {
                                    let leave = makeLeaveOnce()
                                    let ok = softLeaf("hdri.matchExp") {
                                        d.setExposureModeCustom(duration: dur, iso: iso) { _ in leave() }
                                    }
                                    if !ok { leave() }
                                }
                            }
                            if let wb = m.wbGains,
                               wb.x.isFinite, wb.y.isFinite, wb.z.isFinite,
                               d.isWhiteBalanceModeSupported(.locked),
                               d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                                let maxG = (d.maxWhiteBalanceGain.isFinite && d.maxWhiteBalanceGain >= 1.0) ? d.maxWhiteBalanceGain : 1.0
                                let gains = AVCaptureDevice.WhiteBalanceGains(
                                    redGain: min(max(wb.x, 1.0), maxG),
                                    greenGain: min(max(wb.y, 1.0), maxG),
                                    blueGain: min(max(wb.z, 1.0), maxG)
                                )
                                let leave = makeLeaveOnce()
                                let ok = softLeaf("hdri.matchWB") {
                                    d.setWhiteBalanceModeLocked(with: gains) { _ in leave() }
                                }
                                if !ok { leave() }
                            } else if d.isWhiteBalanceModeSupported(.locked) {
                                softLeaf("hdri.lockWB") { d.whiteBalanceMode = .locked }
                            }
                            if let lp = m.lensPosition, lp.isFinite, d.isLockingFocusWithCustomLensPositionSupported {
                                let pos = min(max(Float(lp), 0.0), 1.0)
                                let leave = makeLeaveOnce()
                                let ok = softLeaf("hdri.matchFocus") {
                                    d.setFocusModeLocked(lensPosition: pos) { _ in leave() }
                                }
                                if !ok { leave() }
                            } else if d.isFocusModeSupported(.locked) {
                                softLeaf("hdri.lockFocus") { d.focusMode = .locked }
                            }
                        } else {
                            // Lock current AE/AWB/AF across the median stack so frames stay consistent.
                            if d.isExposureModeSupported(.locked) {
                                softLeaf("hdri.lockAE") { d.exposureMode = .locked }
                            }
                            if d.isWhiteBalanceModeSupported(.locked) {
                                softLeaf("hdri.lockWB") { d.whiteBalanceMode = .locked }
                            }
                            if d.isFocusModeSupported(.locked) {
                                softLeaf("hdri.lockAF") { d.focusMode = .locked }
                            }
                        }
                    }

                    let allDoneNow = waitState.withLock { st -> Bool in
                        st.pending = max(0, st.pending - 1)
                        return st.pending == 0 && !st.done
                    }
                    fallbackBox.withLockUnchecked { $0 = Self.snapshotDeviceMeta(d, lensName: lens) }
                    if allDoneNow {
                        finishOnce()
                    } else {
                        // Schedule timeout off `sessionQueue` so a blocked sessionQueue cannot strand the continuation.
                        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.6) {
                            finishWith(false)
                        }
                    }
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func prepareChartCamera(wantConstantColor: Bool) async -> (Bool, [String: Any]) {
        await withCheckedContinuation { cont in
            sessionQueue.async { [self] in
                guard let d = activeDevice, let po = photoOutput, let s = session else {
                    cont.resume(returning: (false, [:]))
                    return
                }
                let canCC = wantConstantColor && po.isConstantColorSupported
                if po.isConstantColorEnabled != canCC, po.isConstantColorSupported {
                    s.beginConfiguration()
                    softLeaf("hdri.toggleCC") { po.isConstantColorEnabled = canCC }
                    s.commitConfiguration()
                }
                let hasFlash = po.supportedFlashModes.contains(.on) || po.supportedFlashModes.contains(.auto)
                let useCC = canCC && po.isConstantColorEnabled && hasFlash
                if useCC {
                    // Per AVCapturePhotoOutput.h: do not combine Constant Color with locked/manual WB.
                    unlockWhiteBalance(d)
                }
                cont.resume(returning: (useCC, Self.snapshotDeviceMeta(d, lensName: activeLensName)))
            }
        }
    }

    private func performBracketCapture(setup: Setup) async throws -> [CapturedPhotoItem] {
        let plan: (stops: [Double], maxBracket: Int, hasRaw: Bool) = try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                guard let s = session, s.isRunning, !s.isInterrupted, let d = activeDevice, let po = photoOutput else {
                    cont.resume(throwing: HDRIError.notOpen)
                    return
                }
                let rawStops = setup.hdri.bracketStops.isEmpty ? [-4.0, 0.0, 2.0] : setup.hdri.bracketStops
                let minB = Double(d.minExposureTargetBias)
                let maxB = Double(d.maxExposureTargetBias)
                let clamped = rawStops.map { min(max($0, minB), maxB) }.sorted()
                let hasRaw = setup.hdri.saveRawDNG && (bayerRawFormat(for: po, device: d) != 0)
                cont.resume(returning: (clamped, po.maxBracketedCapturePhotoCount, hasRaw))
            }
        }

        if plan.maxBracket >= 2 {
            let chunks = Self.chunkBracketStops(plan.stops, limit: plan.maxBracket)
            var useRaw = plan.hasRaw
            var collected: [CapturedPhotoItem] = []
            for chunk in chunks {
                do {
                    let batch = try await captureBracketRequest(stops: chunk, wantRaw: useRaw)
                    collected.append(contentsOf: batch)
                } catch {
                    // Retry once without RAW only when a non-zero RAW format was attempted
                    // and the failure was not an interruption, timeout, reset, or closed session.
                    if useRaw, Self.isRetryableRawBracketError(error) {
                        AppLogger.warn("hdri", "RAW bracket rejected (\(error.localizedDescription)); retrying processed-only")
                        useRaw = false
                        let batch = try await captureBracketRequest(stops: chunk, wantRaw: false)
                        collected.append(contentsOf: batch)
                    } else {
                        throw error
                    }
                }
            }
            return collected
        }

        // Fallback when `maxBracketedCapturePhotoCount < 2`: sequential single exposures with EV bias.
        var collected: [CapturedPhotoItem] = []
        let (originalBias, biasToken): (Float, UInt64) = await withCheckedContinuation { cont in
            sessionQueue.async { cont.resume(returning: (self.activeDevice?.exposureTargetBias ?? 0, self.captureToken)) }
        }
        defer {
            sessionQueue.async { [self] in
                guard captureToken == biasToken, let d = activeDevice, (try? d.lockForConfiguration()) != nil else { return }
                defer { d.unlockForConfiguration() }
                softLeaf("hdri.restoreBias") { d.setExposureTargetBias(originalBias, completionHandler: nil) }
            }
        }
        for ev in plan.stops {
            await setExposureBiasAndWait(Float(ev))
            var shot = try await performSinglePhotoCapture(wantRaw: setup.hdri.saveRawDNG, useConstantColor: false, rotationAngle: 0)
            for i in shot.indices { shot[i].ev = ev }
            collected.append(contentsOf: shot)
        }
        return collected
    }

    private func captureBracketRequest(stops: [Double], wantRaw: Bool) async throws -> [CapturedPhotoItem] {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                guard let s = session, s.isRunning, !s.isInterrupted, let d = activeDevice, let po = photoOutput else {
                    cont.resume(throwing: HDRIError.notOpen)
                    return
                }
                let bracketItems = stops.map {
                    AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(exposureTargetBias: Float($0))
                }
                let rawFmt = wantRaw ? bayerRawFormat(for: po, device: d) : 0
                let (procFormat, procExt) = processedPhotoFormat(for: po)
                guard !bracketItems.isEmpty, rawFmt != 0 || procFormat != nil else {
                    cont.resume(throwing: HDRIError.configurationFailed("No supported photo format available for bracket capture."))
                    return
                }

                var createdSettings: AVCapturePhotoBracketSettings?
                var initErr: String?
                let initOK = softLeaf("hdri.bracketSettings", onError: { initErr = $0 }) {
                    createdSettings = AVCapturePhotoBracketSettings(
                        rawPixelFormatType: rawFmt,
                        processedFormat: procFormat,
                        bracketedSettings: bracketItems
                    )
                }
                guard initOK, let settings = createdSettings else {
                    cont.resume(throwing: HDRIError.configurationFailed(initErr ?? "Could not create bracket photo settings."))
                    return
                }
                settings.photoQualityPrioritization = .speed
                if po.isLensStabilizationDuringBracketedCaptureSupported {
                    softLeaf("hdri.bracketOIS") { settings.isLensStabilizationEnabled = true }
                }
                if po.isCameraCalibrationDataDeliverySupported,
                   settings.virtualDeviceConstituentPhotoDeliveryEnabledDevices.count >= 2 {
                    softLeaf("hdri.bracketCal") { settings.isCameraCalibrationDataDeliveryEnabled = true }
                }

                submitPhotoCapture(
                    settings: settings,
                    output: po,
                    processedExtension: procExt,
                    fallbackExposure: 0,
                    fallbackISO: 0,
                    fallbackAperture: Double(d.lensAperture),
                    rotationAngle: 0,
                    continuation: cont
                )
            }
        }
    }

    private func performSinglePhotoCapture(
        wantRaw: Bool,
        useConstantColor: Bool,
        rotationAngle: Int? = nil
    ) async throws -> [CapturedPhotoItem] {
        try await withCheckedThrowingContinuation { cont in
            sessionQueue.async { [self] in
                guard let s = session, s.isRunning, !s.isInterrupted, let d = activeDevice, let po = photoOutput else {
                    cont.resume(throwing: HDRIError.notOpen)
                    return
                }
                let rawFmt = (wantRaw && !useConstantColor) ? bayerRawFormat(for: po, device: d) : 0
                let (procFormat, procExt) = processedPhotoFormat(for: po)

                let settings: AVCapturePhotoSettings
                if rawFmt != 0 {
                    settings = AVCapturePhotoSettings(rawPixelFormatType: rawFmt, processedFormat: procFormat)
                    settings.photoQualityPrioritization = .speed // Mandatory for Bayer RAW.
                } else {
                    settings = AVCapturePhotoSettings(format: procFormat)
                    let desired: AVCapturePhotoOutput.QualityPrioritization = useConstantColor ? .balanced : .speed
                    settings.photoQualityPrioritization = desired.rawValue <= po.maxPhotoQualityPrioritization.rawValue
                        ? desired
                        : po.maxPhotoQualityPrioritization
                }

                if useConstantColor, po.isConstantColorSupported, po.isConstantColorEnabled {
                    if po.supportedFlashModes.contains(.on) {
                        settings.flashMode = .on
                    } else if po.supportedFlashModes.contains(.auto) {
                        settings.flashMode = .auto
                    }
                    settings.isConstantColorEnabled = true
                    settings.isConstantColorFallbackPhotoDeliveryEnabled = true
                } else if po.supportedFlashModes.contains(.off) {
                    settings.flashMode = .off
                }

                if po.isCameraCalibrationDataDeliverySupported,
                   settings.virtualDeviceConstituentPhotoDeliveryEnabledDevices.count >= 2 {
                    softLeaf("hdri.photoCal") { settings.isCameraCalibrationDataDeliveryEnabled = true }
                }

                submitPhotoCapture(
                    settings: settings,
                    output: po,
                    processedExtension: procExt,
                    fallbackExposure: d.exposureDuration.seconds,
                    fallbackISO: Double(d.iso),
                    fallbackAperture: Double(d.lensAperture),
                    rotationAngle: rotationAngle,
                    continuation: cont
                )
            }
        }
    }

    private func submitPhotoCapture(
        settings: AVCapturePhotoSettings,
        output: AVCapturePhotoOutput,
        processedExtension: String,
        fallbackExposure: Double,
        fallbackISO: Double,
        fallbackAperture: Double,
        rotationAngle: Int? = nil,
        continuation: CheckedContinuation<[CapturedPhotoItem], Error>
    ) {
        if let rotationAngle, let pConn = output.connection(with: .video) {
            let angle = CGFloat(((rotationAngle % 360) + 360) % 360)
            if pConn.isVideoRotationAngleSupported(angle), pConn.videoRotationAngle != angle {
                softLeaf("hdri.photoRotation") { pConn.videoRotationAngle = angle }
            }
        }
        let uid = settings.uniqueID
        let collector = PhotoCaptureCollector(
            clockSync: clockSync,
            processedExtension: processedExtension,
            fallbackExposure: fallbackExposure,
            fallbackISO: fallbackISO,
            fallbackAperture: fallbackAperture
        ) { [weak self] result in
            self?.sessionQueue.async { [weak self] in
                self?.inFlightDelegates.removeValue(forKey: uid)
            }
            continuation.resume(with: result)
        }
        inFlightDelegates[uid] = collector
        collector.armTimeout(seconds: 10.0, on: DispatchQueue.global(qos: .userInitiated))

        var thrownMsg: String?
        let ok = softLeaf("hdri.capturePhoto", onError: { thrownMsg = $0 }) {
            output.capturePhoto(with: settings, delegate: collector)
        }
        if !ok {
            inFlightDelegates.removeValue(forKey: uid)
            collector.cancel(with: HDRIError.captureFailed(thrownMsg ?? "capturePhoto exception"))
        }
    }

    private func bayerRawFormat(for po: AVCapturePhotoOutput, device: AVCaptureDevice) -> OSType {
        guard abs(device.videoZoomFactor - 1.0) < 0.001 else { return 0 }
        if let conn = po.connection(with: .video), abs(conn.videoScaleAndCropFactor - 1.0) >= 0.001 {
            return 0
        }
        return po.availableRawPhotoPixelFormatTypes.first(where: { AVCapturePhotoOutput.isBayerRAWPixelFormat($0) }) ?? 0
    }

    private func processedPhotoFormat(for po: AVCapturePhotoOutput) -> ([String: Any]?, String) {
        if po.availablePhotoCodecTypes.contains(.hevc) {
            return ([AVVideoCodecKey: AVVideoCodecType.hevc], "heic")
        }
        if po.availablePhotoCodecTypes.contains(.jpeg) {
            return ([AVVideoCodecKey: AVVideoCodecType.jpeg], "jpg")
        }
        if po.availablePhotoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) {
            return ([kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA], "png")
        }
        return (nil, "jpg")
    }

    private func setExposureBiasAndWait(_ bias: Float) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async { [self] in
                guard let d = activeDevice, (try? d.lockForConfiguration()) != nil else {
                    cont.resume()
                    return
                }
                let done = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable () -> Void = {
                    if done.withLock({ f in if f { return false }; f = true; return true }) {
                        cont.resume()
                    }
                }
                let ok: Bool
                do {
                    defer { d.unlockForConfiguration() }
                    let lo = d.minExposureTargetBias.isFinite ? d.minExposureTargetBias : 0
                    let hi = d.maxExposureTargetBias.isFinite ? max(lo, d.maxExposureTargetBias) : lo
                    let safeBias = bias.isFinite ? bias : 0
                    let clamped = min(max(safeBias, lo), hi)
                    ok = softLeaf("hdri.setBias") {
                        d.setExposureTargetBias(clamped) { _ in finish() }
                    }
                }
                if !ok {
                    finish()
                } else {
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35, execute: finish)
                }
            }
        }
    }

    private func releaseDeviceLocks(_ d: AVCaptureDevice) {
        guard (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        if d.isExposureModeSupported(.continuousAutoExposure) {
            softLeaf("hdri.relAE") { d.exposureMode = .continuousAutoExposure }
        }
        if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            softLeaf("hdri.relWB") { d.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
        if d.isFocusModeSupported(.continuousAutoFocus) {
            softLeaf("hdri.relAF") { d.focusMode = .continuousAutoFocus }
        }
    }

    private func unlockWhiteBalance(_ d: AVCaptureDevice) {
        guard d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
              (try? d.lockForConfiguration()) != nil else { return }
        defer { d.unlockForConfiguration() }
        softLeaf("hdri.unlockWB") { d.whiteBalanceMode = .continuousAutoWhiteBalance }
    }

    private func applyLockedWhiteBalanceGains(_ wb: SIMD3<Float>, to d: AVCaptureDevice) -> Bool {
        guard wb.x.isFinite, wb.y.isFinite, wb.z.isFinite,
              d.isWhiteBalanceModeSupported(.locked),
              (try? d.lockForConfiguration()) != nil else { return false }
        defer { d.unlockForConfiguration() }
        if d.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
            let maxG = (d.maxWhiteBalanceGain.isFinite && d.maxWhiteBalanceGain >= 1.0) ? d.maxWhiteBalanceGain : 1.0
            let gains = AVCaptureDevice.WhiteBalanceGains(
                redGain: min(max(wb.x, 1.0), maxG),
                greenGain: min(max(wb.y, 1.0), maxG),
                blueGain: min(max(wb.z, 1.0), maxG)
            )
            return softLeaf("hdri.restoreProbeWB") {
                d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            }
        }
        return softLeaf("hdri.restoreProbeWB") { d.whiteBalanceMode = .locked }
    }

    private static func isRetryableRawBracketError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let hdriErr = error as? HDRIError {
            switch hdriErr {
            case .notOpen, .busy, .unsupported, .noCamera:
                return false
            case .captureFailed(let msg):
                return msg != msgCameraInterrupted
                    && msg != msgCaptureTimedOut
                    && msg != msgSessionClosed
                    && msg != msgSessionReset
            default:
                return true
            }
        }
        let ns = error as NSError
        if ns.domain == AVFoundationErrorDomain {
            switch ns.code {
            case AVError.Code.sessionWasInterrupted.rawValue,
                 AVError.Code.sessionNotRunning.rawValue,
                 AVError.Code.mediaServicesWereReset.rawValue,
                 AVError.Code.operationInterrupted.rawValue:
                return false
            default:
                break
            }
        }
        return true
    }

    private static func clampDuration(_ seconds: Double, format: AVCaptureDevice.Format) -> CMTime {
        let minD = format.minExposureDuration
        let maxD = format.maxExposureDuration
        let minS = (minD.isNumeric && minD.seconds.isFinite && minD.seconds > 0) ? minD.seconds : 1e-5
        let maxS = (maxD.isNumeric && maxD.seconds.isFinite && maxD.seconds >= minS) ? maxD.seconds : max(minS, 0.5)
        let safe = (seconds.isFinite && seconds > 0) ? seconds : (1.0 / 60.0)
        let clampedS = min(max(safe, minS), maxS)
        var t = CMTime(seconds: clampedS, preferredTimescale: 1_000_000_000)
        if minD.isNumeric, CMTimeCompare(t, minD) < 0 { t = minD }
        if maxD.isNumeric, CMTimeCompare(t, maxD) > 0 { t = maxD }
        return t
    }

    /// Splits `sorted` bracket stops into balanced batches of at most `limit` stops so every
    /// requested stop (including the 0 EV anchor) is captured without truncation.
    private static func chunkBracketStops(_ sorted: [Double], limit: Int) -> [[Double]] {
        guard !sorted.isEmpty else { return [] }
        guard limit > 0, sorted.count > limit else { return [sorted] }
        let chunkCount = (sorted.count + limit - 1) / limit
        let base = sorted.count / chunkCount
        let rem = sorted.count % chunkCount
        var chunks: [[Double]] = []
        chunks.reserveCapacity(chunkCount)
        var cursor = 0
        for i in 0..<chunkCount {
            let len = base + (i < rem ? 1 : 0)
            chunks.append(Array(sorted[cursor..<(cursor + len)]))
            cursor += len
        }
        return chunks
    }

    private static func snapshotDeviceMeta(_ d: AVCaptureDevice, lensName: String) -> [String: Any] {
        let wb = ExposureController.temperatureAndTint(for: d)
        return [
            "lens": lensName,
            "device_type": d.deviceType.rawValue,
            "exposure_s": SafeJSON.finite(d.exposureDuration.seconds),
            "iso": SafeJSON.finite(Double(d.iso)),
            "aperture": SafeJSON.finite(Double(d.lensAperture)),
            "lens_position": SafeJSON.finite(Double(d.lensPosition)),
            "wb_gains": [Double(wb.gains.x), Double(wb.gains.y), Double(wb.gains.z)],
            "kelvin": SafeJSON.finite(wb.kelvin, fallback: 5600),
            "tint": SafeJSON.finite(wb.tint),
            "focal_length_35mm": SafeJSON.finite(Double(d.nominalFocalLengthIn35mmFilm)),
        ]
    }

    private static func computeFOV(
        device: AVCaptureDevice,
        intrinsics: (matrix: simd_float3x3, width: Int, height: Int)?
    ) -> (hFov: Double, vFov: Double, fromIntrinsics: Bool) {
        if let intr = intrinsics, intr.width > 0, intr.height > 0 {
            let fx = Double(intr.matrix.columns.0.x)
            let fy = Double(intr.matrix.columns.1.y)
            if fx > 10, fy > 10 {
                let h = 2.0 * atan(Double(intr.width) / (2.0 * fx)) * 180.0 / .pi
                let v = 2.0 * atan(Double(intr.height) / (2.0 * fy)) * 180.0 / .pi
                if h > 5, h < 175, v > 5, v < 175 {
                    return (h, v, true)
                }
            }
        }
        let hRaw = Double(device.activeFormat.videoFieldOfView)
        let h = (hRaw.isFinite && hRaw > 5 && hRaw < 175) ? hRaw : 78.0
        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let aspect = (dims.width > 0 && dims.height > 0) ? Double(dims.width) / Double(dims.height) : (4.0 / 3.0)
        let v = 2.0 * atan(tan(h * .pi / 360.0) / aspect) * 180.0 / .pi
        return (h, v, false)
    }

    // MARK: - Live Preview Delegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tHost = clockSync.convertToHostSeconds(rawPTS)

        let snap = stateLock.withLockUnchecked { s -> (Bool, UIInterfaceOrientation, Bool, ColorDescriptor.Space, Double?) in
            guard s.isOpen else { return (false, s.orientation, s.isFront, s.activeColorSpace, nil) }
            var firstAsked: Double?
            if !s.loggedFirstFrame {
                s.loggedFirstFrame = true
                firstAsked = s.openAskedHost > 0 ? s.openAskedHost : nil
            }
            return (true, s.orientation, s.isFront, s.activeColorSpace, firstAsked)
        }
        guard snap.0 else { return }
        let (_, orientation, isFront, hint, firstAsked) = snap
        let backRot = TurnMath.backRotation(interfaceOrientation: orientation)
        let rot = isFront ? TurnMath.frontRotation(fromBack: backRot) : backRot
        let desc = ColorDescriptor.inspect(pixelBuffer: pb, hint: hint)
        if let firstAsked {
            let ms = Int(((ClockSync.hostTimeNow() - firstAsked) * 1000).rounded())
            AppLogger.info("hdri", "first frame in \(ms) ms: \(CVPixelBufferGetWidth(pb))x\(CVPixelBufferGetHeight(pb)) \(desc.space.rawValue)")
        }
        frameHub.pushPrimary(pb, color: desc, tHost: tHost, isFront: isFront, sensorRotationDeg: rot)

        if let data = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix, attachmentModeOut: nil) as? Data,
           data.count >= MemoryLayout<matrix_float3x3>.size {
            let mat = data.withUnsafeBytes { $0.loadUnaligned(as: matrix_float3x3.self) }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            stateLock.withLockUnchecked { $0.latestIntrinsics = (mat, w, h) }
        }

        if tHost - lastReadingEmitHost >= 0.25, let d = stateLock.withLockUnchecked({ $0.deviceForReading }) {
            lastReadingEmitHost = tHost
            let wb = ExposureController.temperatureAndTint(for: d)
            let dims = CMVideoFormatDescriptionGetDimensions(d.activeFormat.formatDescription)
            let focus = LensCalibrationEngine.estimateFocusDistanceM(
                lensPosition: d.lensPosition,
                minFocusDistanceMM: d.minimumFocusDistance
            )
            let reading = CameraReading(
                iso: Double(d.iso),
                exposureSeconds: d.exposureDuration.seconds,
                aperture: Double(d.lensAperture),
                lensPosition: Double(d.lensPosition),
                focusDistanceM: focus.metres,
                focusDistanceSource: focus.source,
                kelvin: wb.kelvin,
                tint: wb.tint,
                wbGains: wb.gains,
                evOffset: Double(d.exposureTargetOffset),
                aeLocked: d.exposureMode == .locked || d.exposureMode == .custom,
                awbLocked: d.whiteBalanceMode == .locked,
                afLocked: d.focusMode == .locked,
                focalLength35mm: Double(d.nominalFocalLengthIn35mmFilm),
                activeStabilization: 0,
                resolution: CGSize(width: Int(dims.width), height: Int(dims.height)),
                fps: 30,
                colorSpace: desc.space,
                range: desc.range,
                bitDepth: desc.bitDepth,
                chromaSubsampling: desc.chromaSubsampling
            )
            stateLock.withLockUnchecked { $0.latestReading = reading }
            onReading?(reading)
        }
    }

    // MARK: - Attitude & Sector Alignment

    /// Must be called on `sessionQueue`.
    private func startAttitudeTimerOnQueue() {
        stopAttitudeTimerOnQueue()
        let t = DispatchSource.makeTimerSource(queue: attitudeQueue)
        t.schedule(deadline: .now() + 0.05, repeating: 1.0 / 15.0, leeway: .milliseconds(15))
        t.setEventHandler { [weak self] in
            self?.updateAttitudeAndEmit(force: false)
        }
        attitudeTimer = t
        t.resume()
    }

    /// Must be called on `sessionQueue`.
    private func stopAttitudeTimerOnQueue() {
        attitudeTimer?.cancel()
        attitudeTimer = nil
    }

    private func updateAttitudeAndEmit(force: Bool) {
        let isProbe = stateLock.withLockUnchecked { $0.isOpen && $0.submode == .probe }
        guard isProbe || force else { return }
        let pose = currentPoseSample()
        let snap: HDRIProgress? = stateLock.withLockUnchecked { s in
            let prevAz = s.progress.currentAzimuthDeg
            let prevEl = s.progress.currentElevationDeg
            let prevNearest = s.progress.nearestSectorID
            let prevAligned = s.progress.alignedToTarget

            s.progress.currentAzimuthDeg = pose.azimuthDeg
            s.progress.currentElevationDeg = pose.elevationDeg
            Self.refreshNearestSector(&s.progress, forward: pose.forward)

            let changed = force
                || abs(prevAz - pose.azimuthDeg) > 0.35
                || abs(prevEl - pose.elevationDeg) > 0.35
                || prevNearest != s.progress.nearestSectorID
                || prevAligned != s.progress.alignedToTarget
            return changed ? s.progress : nil
        }
        if let snap { onProgress?(snap) }
    }

    /// Converts CoreMotion's phone-to-Z-up quaternion into a Y-up camera-to-world rotation matrix
    /// for the unrotated back-camera sensor (`landscapeRight` native: `+X_cam = -Y_phone`, `+Y_cam = +X_phone`, `+Z_cam = +Z_phone`).
    private func currentPoseSample() -> PoseSample {
        if let q = sensorEngine.latestQuaternion,
           q.vector.x.isFinite, q.vector.y.isFinite, q.vector.z.isFinite, q.vector.w.isFinite,
           simd_length(q.vector) > 0.5 {
            let qn = q.normalized
            @inline(__always) func zUpToYUp(_ v: SIMD3<Double>) -> SIMD3<Double> {
                SIMD3<Double>(v.x, v.z, -v.y)
            }
            var right = zUpToYUp(qn.act(SIMD3<Double>(0, -1, 0)))
            var up = zUpToYUp(qn.act(SIMD3<Double>(1, 0, 0)))
            var back = zUpToYUp(qn.act(SIMD3<Double>(0, 0, 1)))
            let rawFwd = -back

            let yawZero = stateLock.withLockUnchecked { s -> Double in
                if let z = s.yawZeroRad { return z }
                // Only anchor yaw when not pointing nearly straight up/down.
                let horiz = hypot(rawFwd.x, rawFwd.z)
                guard horiz > 0.2 else { return 0.0 }
                let z = atan2(rawFwd.x, -rawFwd.z)
                s.yawZeroRad = z
                return z
            }

            // Rotate around +Y by +yawZero so initial forward (sin(z), 0, -cos(z)) maps to (0, 0, -1).
            let cy = cos(yawZero)
            let sy = sin(yawZero)
            @inline(__always) func unyaw(_ v: SIMD3<Double>) -> SIMD3<Double> {
                SIMD3<Double>(v.x * cy + v.z * sy, v.y, -v.x * sy + v.z * cy)
            }
            right = simd_normalize(unyaw(right))
            up = simd_normalize(unyaw(up))
            back = simd_normalize(unyaw(back))
            let fwd = -back

            let el = asin(min(max(fwd.y, -1.0), 1.0)) * 180.0 / .pi
            var az = atan2(fwd.x, -fwd.z) * 180.0 / .pi
            if az < 0 { az += 360.0 }

            let c2w = simd_float3x3(columns: (
                SIMD3<Float>(Float(right.x), Float(right.y), Float(right.z)),
                SIMD3<Float>(Float(up.x), Float(up.y), Float(up.z)),
                SIMD3<Float>(Float(back.x), Float(back.y), Float(back.z))
            ))
            return PoseSample(azimuthDeg: az, elevationDeg: el, forward: -c2w.columns.2, c2w: c2w)
        }

        // Fallback to Euler attitude when quaternion is not yet available.
        let att = sensorEngine.latestAttitude
        let rawAz = ((-att.yawDeg).truncatingRemainder(dividingBy: 360.0) + 360.0).truncatingRemainder(dividingBy: 360.0)
        let el = min(max(att.pitchDeg - 90.0, -90.0), 90.0)
        let c2w = HDRIStitcher.cameraToWorldMatrix(azimuthDeg: rawAz, elevationDeg: el)
        return PoseSample(azimuthDeg: rawAz, elevationDeg: el, forward: -c2w.columns.2, c2w: c2w)
    }

    private static func sectorDirection(_ s: HDRISector) -> SIMD3<Float> {
        let az = Float(s.azimuthDeg * .pi / 180.0)
        let el = Float(s.elevationDeg * .pi / 180.0)
        let ce = cosf(el)
        return SIMD3<Float>(sinf(az) * ce, sinf(el), -cosf(az) * ce)
    }

    private static func nearestSector(
        in sectors: [HDRISector],
        to forward: SIMD3<Float>,
        uncapturedOnly: Bool
    ) -> (id: Int, angleDeg: Double)? {
        var bestID: Int?
        var bestAngle = Double.infinity
        for s in sectors {
            if uncapturedOnly && s.captured { continue }
            let d = min(max(simd_dot(forward, sectorDirection(s)), -1.0), 1.0)
            let deg = Double(acosf(d)) * 180.0 / .pi
            if deg < bestAngle {
                bestAngle = deg
                bestID = s.id
            }
        }
        return bestID.map { ($0, bestAngle) }
    }

    private static func refreshNearestSector(_ progress: inout HDRIProgress, forward: SIMD3<Float>) {
        if let best = nearestSector(in: progress.sectors, to: forward, uncapturedOnly: true) {
            progress.nearestSectorID = best.id
            progress.alignedToTarget = best.angleDeg < alignmentThresholdDeg
        } else {
            progress.nearestSectorID = nil
            progress.alignedToTarget = false
        }
    }

    // MARK: - Image Decoding & File Helpers

    private static func decodeLinearRGB(
        cgImage: CGImage,
        maxDim: Int,
        fixedSize: (w: Int, h: Int)?,
        context: CIContext
    ) -> (w: Int, h: Int, rgb: [Float])? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }
        let (tw, th) = fixedSize ?? scaledDimensions(width: srcW, height: srcH, maxDim: maxDim)

        let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        var rgba = [Float](repeating: 0, count: tw * th * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress else { return false }
            let bitmapInfo = CGBitmapInfo.floatComponents.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
            if let ctx = CGContext(
                data: ptr,
                width: tw,
                height: th,
                bitsPerComponent: 32,
                bytesPerRow: tw * 16,
                space: linearSpace,
                bitmapInfo: bitmapInfo
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: tw, height: th))
                return true
            }
            let ci = CIImage(cgImage: cgImage)
            let sx = CGFloat(tw) / CGFloat(srcW)
            let sy = CGFloat(th) / CGFloat(srcH)
            let scaled = ci.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            context.render(
                scaled,
                toBitmap: ptr,
                rowBytes: tw * 16,
                bounds: CGRect(x: 0, y: 0, width: tw, height: th),
                format: .RGBAf,
                colorSpace: linearSpace
            )
            return true
        }
        guard ok else { return nil }
        return (tw, th, packClampedRGB(fromRGBA: rgba, pixelCount: tw * th))
    }

    private static func decodeLinearRGB(
        dngData: Data,
        maxDim: Int,
        fixedSize: (w: Int, h: Int)?,
        context: CIContext
    ) -> (w: Int, h: Int, rgb: [Float])? {
        guard let filter = CIRAWFilter(imageData: dngData, identifierHint: "com.adobe.raw-image") else {
            return nil
        }
        filter.orientation = .up // Keep raw unrotated sensor layout matching `R_c2w`.
        filter.boostAmount = 0.0
        filter.baselineExposure = 0.0
        filter.exposure = 0.0
        filter.luminanceNoiseReductionAmount = 0.0
        filter.colorNoiseReductionAmount = 0.0
        filter.sharpnessAmount = 0.0
        filter.isGamutMappingEnabled = true

        let native = filter.nativeSize
        guard native.width > 0, native.height > 0 else { return nil }
        let (tw, th) = fixedSize ?? scaledDimensions(width: Int(native.width), height: Int(native.height), maxDim: maxDim)
        let sf = min(1.0, max(0.05, max(Float(tw) / Float(native.width), Float(th) / Float(native.height))))
        filter.scaleFactor = sf
        guard let out = filter.outputImage else { return nil }

        let ext = out.extent
        guard ext.width > 0, ext.height > 0 else { return nil }
        let normalized = out
            .transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(tw) / ext.width, y: CGFloat(th) / ext.height))

        let linearSpace = CGColorSpace(name: CGColorSpace.linearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        var rgba = [Float](repeating: 0, count: tw * th * 4)
        let ok = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let ptr = raw.baseAddress else { return false }
            context.render(
                normalized,
                toBitmap: ptr,
                rowBytes: tw * 16,
                bounds: CGRect(x: 0, y: 0, width: tw, height: th),
                format: .RGBAf,
                colorSpace: linearSpace
            )
            return true
        }
        guard ok else { return nil }
        return (tw, th, packClampedRGB(fromRGBA: rgba, pixelCount: tw * th))
    }

    private static func scaledDimensions(width: Int, height: Int, maxDim: Int) -> (Int, Int) {
        let longest = max(width, height)
        guard longest > maxDim, maxDim > 0 else { return (width, height) }
        let scale = Double(maxDim) / Double(longest)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }

    private static func packClampedRGB(fromRGBA rgba: [Float], pixelCount: Int) -> [Float] {
        var rgb = [Float](repeating: 0, count: pixelCount * 3)
        for i in 0..<pixelCount {
            let s = i * 4
            let d = i * 3
            let r = rgba[s], g = rgba[s + 1], b = rgba[s + 2]
            rgb[d] = r.isFinite ? min(max(r, 0), 1) : 0
            rgb[d + 1] = g.isFinite ? min(max(g, 0), 1) : 0
            rgb[d + 2] = b.isFinite ? min(max(b, 0), 1) : 0
        }
        return rgb
    }

    private static func encodeLinearToSRGBPNG(_ image: LinearHDRImage, clockwiseDegrees: Int = 0) -> Data? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, image.rgb.count == w * h * 3 else { return nil }
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        for i in 0..<(w * h) {
            let s = i * 3, d = i * 4
            let r = ColorScience.linearToSRGB(image.rgb[s])
            let g = ColorScience.linearToSRGB(image.rgb[s + 1])
            let b = ColorScience.linearToSRGB(image.rgb[s + 2])
            rgba[d] = UInt8(min(255, max(0, Int((r * 255.0).rounded()))))
            rgba[d + 1] = UInt8(min(255, max(0, Int((g * 255.0).rounded()))))
            rgba[d + 2] = UInt8(min(255, max(0, Int((b * 255.0).rounded()))))
            rgba[d + 3] = 255
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let cg = rgba.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                  ) else { return nil }
            return ctx.makeImage()
        }
        return cg.flatMap { encodeRotatedPNG($0, clockwiseDegrees: clockwiseDegrees) }
    }

    private static func rotateCGImage(_ cg: CGImage, clockwiseDegrees: Int) -> CGImage? {
        let deg = ((clockwiseDegrees % 360) + 360) % 360
        guard deg != 0 else { return cg }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        let outW = (deg == 90 || deg == 270) ? h : w
        let outH = (deg == 90 || deg == 270) ? w : h
        let cs: CGColorSpace = {
            if let existing = cg.colorSpace, existing.model == .rgb { return existing }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return nil }
        ctx.translateBy(x: CGFloat(outW) * 0.5, y: CGFloat(outH) * 0.5)
        ctx.rotate(by: -CGFloat(deg) * .pi / 180.0)
        ctx.draw(cg, in: CGRect(x: -CGFloat(w) * 0.5, y: -CGFloat(h) * 0.5, width: CGFloat(w), height: CGFloat(h)))
        return ctx.makeImage()
    }

    private static func encodeRotatedPNG(_ cg: CGImage, clockwiseDegrees: Int) -> Data? {
        guard let rotated = rotateCGImage(cg, clockwiseDegrees: clockwiseDegrees) else { return nil }
        return UIImage(cgImage: rotated).pngData()
    }

    private static func nextPlateIndex(in dir: URL, prefix: String) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var maxIdx = 0
        for name in names where name.hasPrefix(prefix) {
            let rest = name.dropFirst(prefix.count)
            let digits = rest.prefix { $0.isNumber }
            if let n = Int(digits), n > maxIdx { maxIdx = n }
        }
        return maxIdx + 1
    }

    private static func writeBracketsJSON(records: [[String: Any]], to url: URL, refExposure: Double?) {
        var payload: [String: Any] = [
            "schema": 1,
            "updated_at": SafeJSON.isoString(),
            "sector_count": records.count,
            "sectors": records,
        ]
        if let refExposure, refExposure.isFinite, refExposure > 0 {
            payload["reference_exposure_factor"] = refExposure
        }
        SafeJSON.write(payload, to: url)
    }

    // MARK: - AVCapturePhotoCaptureDelegate Collector

    private struct CapturedPhotoItem: @unchecked Sendable {
        let isRaw: Bool
        let isConstantColorFallback: Bool
        let constantColorConfidence: Float
        let fileData: Data?
        let fileExtension: String
        let cgImage: CGImage?
        let tHost: Double
        let exposureSeconds: Double
        let iso: Double
        let aperture: Double
        var ev: Double
        let calibrationCard: [String: Any]?
    }

    private final class PhotoCaptureCollector: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {
        private let clockSync: ClockSync
        private let processedExtension: String
        private let fallbackExposure: Double
        private let fallbackISO: Double
        private let fallbackAperture: Double

        private let lock = NSLock()
        private var completion: ((Result<[CapturedPhotoItem], Error>) -> Void)?
        private var timeoutWork: DispatchWorkItem?
        private var items: [CapturedPhotoItem] = []
        private var lastError: Error?
        private var finished = false

        init(
            clockSync: ClockSync,
            processedExtension: String,
            fallbackExposure: Double,
            fallbackISO: Double,
            fallbackAperture: Double,
            completion: @escaping (Result<[CapturedPhotoItem], Error>) -> Void
        ) {
            self.clockSync = clockSync
            self.processedExtension = processedExtension
            self.fallbackExposure = fallbackExposure
            self.fallbackISO = fallbackISO
            self.fallbackAperture = fallbackAperture
            self.completion = completion
            super.init()
        }

        func armTimeout(seconds: Double = 10.0, on queue: DispatchQueue) {
            let work = DispatchWorkItem { [weak self] in
                AppLogger.warn("hdri", "photo capture timed out after \(seconds)s")
                self?.finish(with: .failure(HDRIError.captureFailed(HDRIEngine.msgCaptureTimedOut)))
            }
            let shouldSchedule = lock.withLock { () -> Bool in
                guard !finished else { return false }
                timeoutWork?.cancel()
                timeoutWork = work
                return true
            }
            if shouldSchedule {
                queue.asyncAfter(deadline: .now() + max(0.5, seconds), execute: work)
            }
        }

        deinit {
            finish(with: .failure(HDRIError.captureFailed(HDRIEngine.msgSessionClosed)))
        }

        func cancel(with error: Error) {
            finish(with: .failure(error))
        }

        func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
            if let error {
                lock.withLock { lastError = error }
                AppLogger.warn("hdri", "didFinishProcessingPhoto error: \(error.localizedDescription)")
                return
            }

            let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
            let exp = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue ?? fallbackExposure
            let iso: Double = {
                if let arr = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber], let first = arr.first {
                    return first.doubleValue
                }
                if let num = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? NSNumber {
                    return num.doubleValue
                }
                return fallbackISO
            }()
            let ap = (exif?[kCGImagePropertyExifFNumber as String] as? NSNumber)?.doubleValue ?? fallbackAperture
            let ev: Double = {
                if let auto = photo.bracketSettings as? AVCaptureAutoExposureBracketedStillImageSettings {
                    return Double(auto.exposureTargetBias)
                }
                if let bias = (exif?[kCGImagePropertyExifExposureBiasValue as String] as? NSNumber)?.doubleValue {
                    return bias
                }
                return 0.0
            }()

            let tHost = photo.timestamp.isNumeric ? clockSync.convertToHostSeconds(photo.timestamp) : ClockSync.hostTimeNow()
            let cal = (photo.cameraCalibrationData ?? photo.depthData?.cameraCalibrationData).map {
                LensCalibrationEngine.card(from: $0)
            }
            let item = CapturedPhotoItem(
                isRaw: photo.isRawPhoto,
                isConstantColorFallback: photo.isConstantColorFallbackPhoto,
                constantColorConfidence: photo.constantColorCenterWeightedMeanConfidenceLevel,
                fileData: photo.fileDataRepresentation(),
                fileExtension: photo.isRawPhoto ? "dng" : processedExtension,
                cgImage: photo.isRawPhoto ? nil : photo.cgImageRepresentation(),
                tHost: tHost,
                exposureSeconds: exp,
                iso: iso,
                aperture: ap,
                ev: ev,
                calibrationCard: cal
            )
            lock.withLock { items.append(item) }
        }

        func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
            let (captured, err) = lock.withLock { (items, error ?? lastError) }
            if let err, captured.count < resolvedSettings.expectedPhotoCount {
                finish(with: .failure(err))
            } else if !captured.isEmpty {
                finish(with: .success(captured))
            } else {
                finish(with: .failure(err ?? HDRIError.captureFailed("No photo delivered.")))
            }
        }

        private func finish(with result: Result<[CapturedPhotoItem], Error>) {
            let (cb, work) = lock.withLock { () -> (((Result<[CapturedPhotoItem], Error>) -> Void)?, DispatchWorkItem?) in
                if finished { return (nil, nil) }
                finished = true
                let c = completion
                let w = timeoutWork
                completion = nil
                timeoutWork = nil
                return (c, w)
            }
            work?.cancel()
            cb?(result)
        }
    }
}
