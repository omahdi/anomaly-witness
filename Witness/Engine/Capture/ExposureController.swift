import Foundation
import AVFoundation
import CoreMedia
import CoreGraphics
import simd
import os

/// Logged when ISO, shutter duration, or any white-balance gain drifts beyond threshold while locked.
struct ExposureShiftEvent: Codable, Equatable, Sendable {
    var tHost: Double
    var camera: String
    var field: String
    var baseline: Double
    var observed: Double
    var detail: String
}

/// Manages smooth exposure-follow mode, manual/locked AE/AWB/AF (including iOS 27 variable aperture),
/// tap-to-focus, EV bias, exact host-clock ISO history, and locked exposure-shift detection.
///
/// Invariant: `unlockForConfiguration()` is ALWAYS executed in a synchronous `defer` block —
/// never inside an asynchronous `setExposureModeCustom` completion handler.
final class ExposureController: @unchecked Sendable {
    private struct FollowState {
        weak var device: AVCaptureDevice?
        var deviceClock: CMClock?
        var shortest: Double = 1.0 / 60.0
        var longest: Double = 1.0 / 60.0
        var calmISO: Double = 1200.0
        var stepped: Bool = false
        var aperture: Double = 0.0
        var brief: Bool?
        var levelStops: Double = 0.0
        var lastStepHost: Double = 0.0
        var beganHost: Double = 0.0
        var latched: Bool = false
        var slow: Bool = false
        var still: Bool = false
        var generation: UInt64 = 0
        var gains: [(tHost: Double, iso: Float)] = []
    }

    private struct ShiftBaseline {
        var iso: Double
        var exposureS: Double
        var wb: SIMD3<Float>
        var armedAt: Double?
        var consecutive: [String: Int] = [:]
        var lastReportedAt: [String: Double] = [:]
    }

    private struct State {
        var follow = FollowState()
        var baselines: [String: ShiftBaseline] = [:]
        var applyScheduled: Bool = false
        var pendingApply: Bool = false
        var pendingLatchHost: Double?
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let clockSync: ClockSync?
    private let controlQueue: DispatchQueue
    let shiftCooldownSeconds: Double
    let shiftDebounceFrames: Int

    /// Thresholds: ISO > 8% or > 0.12 EV, shutter > 8%, any WB gain > 5%.
    static let isoRelativeThreshold: Double = 0.08
    static let isoEVThreshold: Double = 0.12
    static let shutterRelativeThreshold: Double = 0.08
    static let wbRelativeThreshold: Double = 0.05

    init(
        clockSync: ClockSync? = nil,
        shiftCooldownSeconds: Double = 2.0,
        shiftDebounceFrames: Int = 1,
        controlQueue: DispatchQueue? = nil
    ) {
        self.clockSync = clockSync
        self.shiftCooldownSeconds = max(0, shiftCooldownSeconds)
        self.shiftDebounceFrames = max(1, shiftDebounceFrames)
        self.controlQueue = controlQueue ?? DispatchQueue(
            label: "anomaly.witness.exposure-follow",
            qos: .userInitiated
        )
    }

    convenience init(
        device: AVCaptureDevice,
        shortest: Double,
        longest: Double,
        calmISO: Double = 1200,
        stepped: Bool = false,
        aperture: Double = 0,
        clockSync: ClockSync? = nil,
        deviceClock: CMClock? = nil
    ) {
        self.init(clockSync: clockSync)
        configureFollow(
            device: device,
            shortest: shortest,
            longest: longest,
            calmISO: calmISO,
            stepped: stepped,
            aperture: aperture,
            deviceClock: deviceClock
        )
    }

    // MARK: - Follow Mode

    var slow: Bool {
        get { lock.withLockUnchecked { $0.follow.slow } }
        set { lock.withLockUnchecked { $0.follow.slow = newValue } }
    }

    var isFollowing: Bool {
        lock.withLockUnchecked { $0.follow.device != nil && !$0.follow.still }
    }

    var isHolding: Bool {
        lock.withLockUnchecked { $0.follow.still }
    }

    func setDeviceClock(_ clock: CMClock?) {
        lock.withLockUnchecked { $0.follow.deviceClock = clock }
    }

    func configureFollow(
        device: AVCaptureDevice,
        shortest: Double,
        longest: Double,
        calmISO: Double = 1200,
        stepped: Bool = false,
        aperture: Double = 0,
        deviceClock: CMClock? = nil
    ) {
        let lo = max(1e-6, shortest.isFinite ? shortest : (1.0 / 60.0))
        let hi = max(lo, longest.isFinite ? longest : lo)
        lock.withLockUnchecked { s in
            let wasSlow = s.follow.slow
            let nextGen = s.follow.generation &+ 1
            s.follow = FollowState(
                device: device,
                deviceClock: deviceClock,
                shortest: lo,
                longest: hi,
                calmISO: max(1, calmISO.isFinite ? calmISO : 1200),
                stepped: stepped,
                aperture: (aperture.isFinite && aperture > 0) ? aperture : 0,
                slow: wasSlow,
                generation: nextGen
            )
            s.pendingApply = false
            s.pendingLatchHost = nil
        }
    }

    func stopFollow() {
        lock.withLockUnchecked { s in
            let wasSlow = s.follow.slow
            let nextGen = s.follow.generation &+ 1
            s.follow = FollowState(slow: wasSlow, generation: nextGen)
            s.pendingApply = false
            s.pendingLatchHost = nil
        }
    }

    func resumeFollow() {
        lock.withLockUnchecked { $0.follow.still = false }
    }

    func fits(shortest: Double, longest: Double, aperture: Double = 0) -> Bool {
        lock.withLockUnchecked { s in
            s.follow.device != nil
                && abs(shortest - s.follow.shortest) < 1e-6
                && abs(longest - s.follow.longest) < 1e-6
                && abs(max(0, aperture) - s.follow.aperture) < 1e-3
        }
    }

    /// Freezes follow mode at the current exposure and locks WB and focus.
    func hold() {
        let device: AVCaptureDevice? = lock.withLockUnchecked { s in
            s.follow.still = true
            s.follow.gains.removeAll()
            s.follow.generation &+= 1
            s.pendingApply = false
            s.pendingLatchHost = nil
            return s.follow.device
        }
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if Self.isExposureAutoAdjusting(device), device.isExposureModeSupported(.locked) {
            softLeaf("exposure.hold.ae") { device.exposureMode = .locked }
        }
        if device.isWhiteBalanceModeSupported(.locked) {
            softLeaf("exposure.hold.awb") { device.whiteBalanceMode = .locked }
        }
        if device.isFocusModeSupported(.locked) {
            softLeaf("exposure.hold.af") { device.focusMode = .locked }
        }
    }

    /// Called once per delivered frame with its unified host-clock timestamp.
    /// Device configuration updates are coalesced onto `controlQueue` so sample-buffer queues
    /// never stall on `lockForConfiguration()` or race with format changes.
    func step(tHost: Double) {
        guard tHost.isFinite else { return }
        let snap: (device: AVCaptureDevice, latched: Bool, began: Double, last: Double, gen: UInt64)? =
            lock.withLockUnchecked { s in
                guard let d = s.follow.device, !s.follow.still else { return nil }
                if s.follow.beganHost == 0 { s.follow.beganHost = tHost }
                return (d, s.follow.latched, s.follow.beganHost, s.follow.lastStepHost, s.follow.generation)
            }
        guard let snap else { return }
        let device = snap.device

        if !snap.latched {
            // Let hardware AE find the initial exposure quickly before taking over smoothly.
            guard tHost - snap.began > 0.3, !device.isAdjustingExposure || (tHost - snap.began > 1.2) else {
                return
            }
            let shouldDispatch = lock.withLockUnchecked { s -> Bool in
                guard s.follow.device === device,
                      !s.follow.still,
                      s.follow.generation == snap.gen,
                      !s.follow.latched else {
                    return false
                }
                s.pendingLatchHost = tHost
                if s.applyScheduled { return false }
                s.applyScheduled = true
                return true
            }
            if shouldDispatch {
                controlQueue.async { [weak self] in self?.drainFollowWork() }
            }
            return
        }

        guard tHost - snap.last > 0.08 else { return }
        let off = Double(device.exposureTargetOffset)
        let shouldDispatch = lock.withLockUnchecked { s -> Bool in
            guard s.follow.device === device,
                  !s.follow.still,
                  s.follow.generation == snap.gen,
                  s.follow.latched,
                  tHost - s.follow.lastStepHost > 0.08 else {
                return false
            }
            let dt = min(max(0, tHost - s.follow.lastStepHost), 0.25)
            s.follow.lastStepHost = tHost
            guard off.isFinite, abs(off) > 0.1 else { return false }
            let tau = s.follow.slow ? 1.5 : 0.4
            s.follow.levelStops -= off * (1.0 - exp(-dt * max(1.0, abs(off)) / tau))
            s.pendingApply = true
            if s.applyScheduled { return false }
            s.applyScheduled = true
            return true
        }
        if shouldDispatch {
            controlQueue.async { [weak self] in self?.drainFollowWork() }
        }
    }

    /// Returns the exact custom ISO in effect at `tHost` (from `setExposureModeCustom` `syncTime`
    /// converted to host clock), or `nil` when follow mode is inactive/held or no gain is recorded yet.
    func iso(at tHost: Double) -> Float? {
        guard tHost.isFinite else { return nil }
        return lock.withLockUnchecked { s in
            guard s.follow.device != nil, !s.follow.still else { return nil }
            return s.follow.gains.last { $0.tHost <= tHost + 0.004 }?.iso
        }
    }

    private func drainFollowWork() {
        let work: (device: AVCaptureDevice, gen: UInt64, latchHost: Double?, needsApply: Bool)? =
            lock.withLockUnchecked { s in
                s.applyScheduled = false
                let latchHost = s.pendingLatchHost
                let needsApply = s.pendingApply
                s.pendingLatchHost = nil
                s.pendingApply = false
                guard let d = s.follow.device, !s.follow.still else { return nil }
                guard latchHost != nil || needsApply else { return nil }
                return (d, s.follow.generation, latchHost, needsApply)
            }
        guard let work else { return }
        let device = work.device

        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        let f = device.activeFormat
        guard device.isExposureModeSupported(.custom) else { return }

        if let latchHost = work.latchHost {
            let requestedAperture: Double? = lock.withLockUnchecked { s in
                guard s.follow.device === device,
                      !s.follow.still,
                      s.follow.generation == work.gen,
                      !s.follow.latched else {
                    return nil
                }
                return s.follow.aperture
            }
            if let requestedAperture {
                let expS = device.exposureDuration.seconds
                let iso = Double(device.iso)
                guard expS.isFinite, expS > 0, iso.isFinite, iso > 0 else { return }

                // Compensate initialLevel when applyFollowExposureLocked will move the iOS 27
                // variable aperture (either to a manual f-stop or back to defaultLensAperture on Auto).
                var apFactor = 1.0
                if #available(iOS 27.0, *), ShippedAPI.lensAperture, f.minLensAperture < f.maxLensAperture {
                    let curAp = Double(device.lensAperture)
                    let desiredAp: Float? = {
                        if requestedAperture.isFinite, requestedAperture > 0 {
                            return min(f.maxLensAperture, max(f.minLensAperture, Float(requestedAperture)))
                        }
                        let def = f.defaultLensAperture
                        if def.isFinite, def > 0 {
                            return min(f.maxLensAperture, max(f.minLensAperture, def))
                        }
                        return nil
                    }()
                    if let clampedAp = desiredAp,
                       curAp.isFinite, curAp > 0,
                       abs(Double(clampedAp) - curAp) > 1e-3,
                       f.supportsExposureModeCustom(
                           lensAperture: clampedAp,
                           duration: AVCaptureDevice.currentExposureDuration,
                           iso: AVCaptureDevice.currentISO
                       ) {
                        let targetAp = Double(clampedAp)
                        apFactor = (targetAp * targetAp) / (curAp * curAp)
                    }
                }

                let initialLevel = log2(max(expS * iso * apFactor, 1e-6))
                let didLatch = lock.withLockUnchecked { s -> Bool in
                    guard s.follow.device === device,
                          !s.follow.still,
                          s.follow.generation == work.gen,
                          !s.follow.latched else {
                        return false
                    }
                    s.follow.latched = true
                    s.follow.lastStepHost = latchHost
                    s.follow.levelStops = initialLevel
                    return true
                }
                guard didLatch else { return }
            }
        }

        applyFollowExposureLocked(on: device, format: f, expectedGeneration: work.gen)
    }

    /// Caller MUST hold `device.lockForConfiguration()`.
    private func applyFollowExposureLocked(
        on device: AVCaptureDevice,
        format f: AVCaptureDevice.Format,
        expectedGeneration: UInt64
    ) {
        let minExpS = max(1e-7, f.minExposureDuration.isNumeric ? f.minExposureDuration.seconds : 1e-5)
        let maxExpS = max(minExpS, f.maxExposureDuration.isNumeric ? f.maxExposureDuration.seconds : 0.5)
        let minISO = Double(max(1, f.minISO))
        let maxISO = max(minISO, Double(f.maxISO))
        let maxFrame = device.activeVideoMaxFrameDuration.isNumeric ? device.activeVideoMaxFrameDuration : nil

        guard let params = lock.withLockUnchecked({ s -> (time: Double, iso: Float, aperture: Double, devClock: CMClock?, logShutter: Int?)? in
            guard s.follow.device === device,
                  !s.follow.still,
                  s.follow.generation == expectedGeneration,
                  s.follow.latched else {
                return nil
            }
            let light = exp2(s.follow.levelStops)
            var time = min(s.follow.longest, max(s.follow.shortest, light / s.follow.calmISO))
            var logShutter: Int?
            if s.follow.stepped {
                let gainAtShort = light / s.follow.shortest
                let was = s.follow.brief
                let next: Bool
                if gainAtShort <= s.follow.calmISO {
                    next = true
                } else if gainAtShort > s.follow.calmISO * 1.5 {
                    next = false
                } else {
                    next = was ?? true
                }
                s.follow.brief = next
                time = next ? s.follow.shortest : s.follow.longest
                if s.follow.slow, let was, was != next, time > 0 {
                    logShutter = max(1, Int((1.0 / time).rounded()))
                }
            }
            time = min(maxExpS, max(minExpS, time))
            var iso = light / time
            if iso < minISO {
                iso = minISO
                time = min(maxExpS, max(minExpS, light / minISO))
            }
            iso = min(maxISO, max(minISO, iso))
            s.follow.levelStops = log2(max(time * iso, 1e-9))
            return (time, Float(iso), s.follow.aperture, s.follow.deviceClock, logShutter)
        }) else {
            return
        }

        if let denom = params.logShutter {
            AppLogger.info("exposure", "follow shutter stepped to 1/\(denom)")
        }

        let dur = Self.clampDuration(CMTime(seconds: params.time, preferredTimescale: 1_000_000), to: f, maxFrameDuration: maxFrame)
        let isoVal = Self.clampISO(params.iso, to: f)
        let devClock = params.devClock

        let handler: (CMTime) -> Void = { [weak self, weak device] syncTime in
            guard let self, let device else { return }
            self.recordAppliedISO(
                isoVal,
                syncTime: syncTime,
                deviceClock: devClock,
                device: device,
                generation: expectedGeneration
            )
        }
        _ = Self.setCustomExposureLocked(
            on: device,
            format: f,
            duration: dur,
            iso: isoVal,
            aperture: params.aperture,
            label: "exposure.follow",
            completion: handler
        )
    }

    private func recordAppliedISO(
        _ iso: Float,
        syncTime: CMTime,
        deviceClock: CMClock?,
        device: AVCaptureDevice,
        generation: UInt64
    ) {
        guard syncTime.isNumeric, iso.isFinite, iso > 0 else { return }
        let tHost = convertSyncTimeToHost(syncTime, deviceClock: deviceClock)
        guard tHost.isFinite else { return }
        lock.withLockUnchecked { s in
            guard s.follow.device === device,
                  !s.follow.still,
                  s.follow.generation == generation else {
                return
            }
            if let last = s.follow.gains.last, tHost >= last.tHost {
                s.follow.gains.append((tHost: tHost, iso: iso))
            } else if let idx = s.follow.gains.firstIndex(where: { $0.tHost > tHost }) {
                s.follow.gains.insert((tHost: tHost, iso: iso), at: idx)
            } else {
                s.follow.gains.append((tHost: tHost, iso: iso))
            }
            if s.follow.gains.count > 400 {
                s.follow.gains.removeFirst(200)
            }
        }
    }

    private func convertSyncTimeToHost(_ syncTime: CMTime, deviceClock: CMClock?) -> Double {
        guard syncTime.isNumeric else { return ClockSync.hostTimeNow() }
        if let deviceClock {
            if let clockSync {
                return clockSync.convertToHostSeconds(syncTime, from: deviceClock)
            }
            let host = CMClockGetHostTimeClock()
            if deviceClock === host { return syncTime.seconds }
            let converted = CMSyncConvertTime(syncTime, from: deviceClock, to: host)
            return converted.isNumeric ? converted.seconds : ClockSync.hostTimeNow()
        }
        if let clockSync {
            // `setExposureModeCustom`'s `syncTime` is on the device clock (often already host clock on iOS).
            // Avoid applying a large audio-sync-clock shift when `syncTime` is already aligned with host time.
            let now = ClockSync.hostTimeNow()
            let shift = clockSync.currentRawShiftSeconds()
            if abs(shift) > 1.0, abs(syncTime.seconds - now) < 0.5 {
                return syncTime.seconds
            }
            return clockSync.convertToHostSeconds(syncTime)
        }
        return syncTime.seconds
    }

    // MARK: - Device Configuration

    /// Applies `Setup.Light` (AE/manual, EV bias, AWB/manual, AF/fixed, smooth AF, iOS 27 aperture).
    /// Pass `controlExposure: false` when follow mode is steering exposure, and
    /// `controlWhiteBalance: false` to preserve an independently locked AWB state.
    func apply(
        light: Setup.Light,
        to device: AVCaptureDevice,
        fps: Double,
        controlExposure: Bool = true,
        controlWhiteBalance: Bool = true
    ) {
        let safeFPS = (fps.isFinite && fps > 0) ? fps : 30.0
        let frameDur = ClockSync.frameDuration(forFPS: safeFPS)
        let rawSec = light.seconds(safeFPS)
        let targetSec = (rawSec.isFinite && rawSec > 0) ? min(rawSec, frameDur.seconds) : frameDur.seconds

        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        let f = device.activeFormat
        if device.isSmoothAutoFocusSupported {
            softLeaf("exposure.smoothAF") {
                device.isSmoothAutoFocusEnabled = (light.way == .follow)
            }
        }

        if light.evBias.isFinite, device.minExposureTargetBias <= device.maxExposureTargetBias {
            let clampedEV = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, Float(light.evBias)))
            if abs(device.exposureTargetBias - clampedEV) > 0.001 {
                softLeaf("exposure.evBias", onError: { AppLogger.warn("exposure", $0) }) {
                    device.setExposureTargetBias(clampedEV, completionHandler: nil)
                }
            }
        }

        if controlExposure {
            if light.way == .hand, device.isExposureModeSupported(.custom) {
                let rawDur: CMTime = abs(targetSec - frameDur.seconds) < 1e-5
                    ? frameDur
                    : CMTime(seconds: targetSec, preferredTimescale: 1_000_000)
                let dur = Self.clampDuration(rawDur, to: f, maxFrameDuration: frameDur)
                let isoVal = Self.clampISO(Float(light.iso.isFinite ? light.iso : 400), to: f)
                _ = Self.setCustomExposureLocked(
                    on: device,
                    format: f,
                    duration: dur,
                    iso: isoVal,
                    aperture: light.aperture,
                    label: "exposure.manual",
                    completion: nil
                )
            } else if light.way == .hand, device.deviceType == .builtInDualWideCamera,
                      device.isExposureModeSupported(.locked) {
                softLeaf("exposure.manual.lock") { device.exposureMode = .locked }
            } else {
                var appliedAperturePriority = false
                if #available(iOS 27.0, *), ShippedAPI.lensAperture,
                   light.way == .held,
                   light.aperture.isFinite, light.aperture > 0,
                   f.minLensAperture < f.maxLensAperture,
                   device.isExposureModeSupported(.custom) {
                    let clampedAp = min(f.maxLensAperture, max(f.minLensAperture, Float(light.aperture)))
                    if f.supportsExposureModeCustom(
                        lensAperture: clampedAp,
                        duration: AVCaptureDevice.autoExposureDuration,
                        iso: AVCaptureDevice.autoISO
                    ) {
                        appliedAperturePriority = softLeaf("exposure.held.aperturePriority", onError: { AppLogger.warn("exposure", $0) }) {
                            device.setExposureModeCustom(
                                lensAperture: clampedAp,
                                duration: AVCaptureDevice.autoExposureDuration,
                                iso: AVCaptureDevice.autoISO,
                                completionHandler: nil
                            )
                        }
                    }
                }
                if !appliedAperturePriority,
                   device.exposureMode != .continuousAutoExposure,
                   device.isExposureModeSupported(.continuousAutoExposure) {
                    softLeaf("exposure.continuousAE") {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
            }
        }

        if controlWhiteBalance {
            if light.whiteByHand, device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                let k = Float(min(15_000, max(1_500, light.kelvin.isFinite ? light.kelvin : 5600)))
                let t = Float(min(150, max(-150, light.tint.isFinite ? light.tint : 0)))
                var computed: AVCaptureDevice.WhiteBalanceGains?
                softLeaf("exposure.wbConvert", onError: { AppLogger.warn("exposure", $0) }) {
                    computed = device.deviceWhiteBalanceGains(
                        for: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: k, tint: t)
                    )
                }
                if let computed {
                    let clamped = Self.clampWBGains(computed, maxGain: device.maxWhiteBalanceGain)
                    softLeaf("exposure.wbLock", onError: { AppLogger.warn("exposure", $0) }) {
                        device.setWhiteBalanceModeLocked(with: clamped, completionHandler: nil)
                    }
                }
            } else if light.whiteByHand, device.deviceType == .builtInDualWideCamera,
                      device.isWhiteBalanceModeSupported(.locked) {
                softLeaf("exposure.wbLock.current") { device.whiteBalanceMode = .locked }
            } else if !light.whiteByHand,
                      device.whiteBalanceMode != .continuousAutoWhiteBalance,
                      device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
                softLeaf("exposure.continuousAWB") {
                    device.whiteBalanceMode = .continuousAutoWhiteBalance
                }
            }
        }

        if light.focus == .fixed, device.isLockingFocusWithCustomLensPositionSupported {
            let pos = min(Float(1.0), max(Float(0.0), Float(light.distance.isFinite ? light.distance : 0.6)))
            softLeaf("exposure.focusLock", onError: { AppLogger.warn("exposure", $0) }) {
                device.setFocusModeLocked(lensPosition: pos, completionHandler: nil)
            }
        } else if light.focus == .fixed, device.deviceType == .builtInDualWideCamera,
                  device.isFocusModeSupported(.locked) {
            softLeaf("exposure.focusLock.current") { device.focusMode = .locked }
        } else if light.focus == .auto,
                  device.focusMode != .continuousAutoFocus,
                  device.isFocusModeSupported(.continuousAutoFocus) {
            softLeaf("exposure.continuousAF") {
                device.focusMode = .continuousAutoFocus
            }
        }
    }

    /// Locks AE (preserving current scene brightness at `targetShutter` and optional iOS 27 `aperture`),
    /// AWB, and AF for a take. `unlockForConfiguration()` ALWAYS runs synchronously in `defer`.
    func lockForTake(
        device: AVCaptureDevice,
        targetShutter: Double,
        aperture: Double = 0,
        completion: @escaping @Sendable () -> Void
    ) {
        let completed = OSAllocatedUnfairLock(initialState: false)
        let finishOnce: @Sendable () -> Void = {
            let should = completed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if should { completion() }
        }

        guard (try? device.lockForConfiguration()) != nil else {
            finishOnce()
            return
        }

        var waitingForCallback = false
        let (tracksFollow, devClock, followGen): (Bool, CMClock?, UInt64) = lock.withLockUnchecked { s in
            let matches = s.follow.device === device
            return (matches, matches ? s.follow.deviceClock : nil, s.follow.generation)
        }

        do {
            defer { device.unlockForConfiguration() }

            let f = device.activeFormat
            let curExp = device.exposureDuration.isNumeric ? max(1e-7, device.exposureDuration.seconds) : (1.0 / 60.0)
            let curISO = max(1.0, Double(device.iso.isFinite ? device.iso : f.minISO))
            let curAp = Double(device.lensAperture)

            let minExp = max(1e-7, f.minExposureDuration.isNumeric ? f.minExposureDuration.seconds : 1e-5)
            let fmtMaxExp = max(minExp, f.maxExposureDuration.isNumeric ? f.maxExposureDuration.seconds : 0.5)
            let activeMaxFrame = (device.activeVideoMaxFrameDuration.isNumeric && device.activeVideoMaxFrameDuration.seconds > 0)
                ? device.activeVideoMaxFrameDuration.seconds
                : max(targetShutter, 1.0 / 30.0)
            let maxExp = max(minExp, min(fmtMaxExp, activeMaxFrame))

            let desired = (targetShutter.isFinite && targetShutter > 0) ? targetShutter : curExp
            let minISO = Double(max(1, f.minISO))
            let maxISO = max(minISO, Double(f.maxISO))
            let maxFrameCM = device.activeVideoMaxFrameDuration.isNumeric ? device.activeVideoMaxFrameDuration : nil

            func solveExposure(apFactor: Double) -> (CMTime, Float) {
                let light = max(curExp * curISO * apFactor, 1e-6)
                var time = min(maxExp, max(minExp, desired))
                var iso = light / time
                if iso > maxISO {
                    iso = maxISO
                    // Allow slightly longer shutter (up to max(desired, 1/60)) when clamped at maxISO.
                    let ceiling = min(maxExp, max(time, 1.0 / 60.0))
                    time = min(ceiling, max(minExp, light / iso))
                }
                if iso < minISO {
                    // In bright daylight shorten shutter instead of clipping highlights.
                    iso = minISO
                    time = min(maxExp, max(minExp, light / minISO))
                }
                let d = Self.clampDuration(CMTime(seconds: time, preferredTimescale: 1_000_000), to: f, maxFrameDuration: maxFrameCM)
                let i = Self.clampISO(Float(iso), to: f)
                return (d, i)
            }

            // Only scale exposure by (targetAp / curAp)^2 when custom-aperture exposure is actually supported.
            var (dur, isoVal) = solveExposure(apFactor: 1.0)
            var effectiveAperture = 0.0
            if #available(iOS 27.0, *), ShippedAPI.lensAperture, aperture.isFinite, aperture > 0, f.minLensAperture < f.maxLensAperture {
                let clampedAp = min(f.maxLensAperture, max(f.minLensAperture, Float(aperture)))
                let targetAp = Double(clampedAp)
                if curAp.isFinite, curAp > 0, targetAp > 0 {
                    let scaled = solveExposure(apFactor: (targetAp * targetAp) / (curAp * curAp))
                    if f.supportsExposureModeCustom(lensAperture: clampedAp, duration: scaled.0, iso: scaled.1) {
                        dur = scaled.0
                        isoVal = scaled.1
                        effectiveAperture = aperture
                    }
                }
            }

            if device.isFocusModeSupported(.locked) {
                softLeaf("exposure.lockTake.af") { device.focusMode = .locked }
            }
            if device.isWhiteBalanceModeSupported(.locked) {
                softLeaf("exposure.lockTake.awb") { device.whiteBalanceMode = .locked }
            }

            if device.isExposureModeSupported(.custom) {
                let appliedISO = isoVal
                let ok = Self.setCustomExposureLocked(
                    on: device,
                    format: f,
                    duration: dur,
                    iso: appliedISO,
                    aperture: effectiveAperture,
                    resetApertureWhenZero: false,
                    label: "exposure.lockTake.ae"
                ) { [weak self, weak device] syncTime in
                    if tracksFollow, let self, let device {
                        self.recordAppliedISO(
                            appliedISO,
                            syncTime: syncTime,
                            deviceClock: devClock,
                            device: device,
                            generation: followGen
                        )
                    }
                    finishOnce()
                }
                if ok {
                    waitingForCallback = true
                } else if device.isExposureModeSupported(.locked) {
                    softLeaf("exposure.lockTake.aeFallback") { device.exposureMode = .locked }
                }
            } else if device.isExposureModeSupported(.locked) {
                softLeaf("exposure.lockTake.aeLocked") { device.exposureMode = .locked }
            }
        }

        if waitingForCallback {
            // Safety bound in case the capture session is interrupted before AVFoundation fires the handler.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.0) {
                finishOnce()
            }
        } else {
            finishOnce()
        }
    }

    /// Locks AE, AWB, and AF at their current values.
    func freeze(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isExposureModeSupported(.locked) {
            softLeaf("exposure.freeze.ae") { device.exposureMode = .locked }
        }
        if device.isWhiteBalanceModeSupported(.locked) {
            softLeaf("exposure.freeze.awb") { device.whiteBalanceMode = .locked }
        }
        if device.isFocusModeSupported(.locked) {
            softLeaf("exposure.freeze.af") { device.focusMode = .locked }
        }
    }

    /// Releases AE, AWB, and AF back to continuous automatic modes.
    func release(_ device: AVCaptureDevice) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            softLeaf("exposure.release.ae") { device.exposureMode = .continuousAutoExposure }
        }
        if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            softLeaf("exposure.release.awb") { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            softLeaf("exposure.release.af") { device.focusMode = .continuousAutoFocus }
        }
    }

    /// Locks or unlocks AE and AF together while respecting manual `Setup.Light` settings.
    func setAEAFLocked(_ locked: Bool, on device: AVCaptureDevice, light: Setup.Light, fps: Double) {
        if locked {
            lock.withLockUnchecked { s in
                if s.follow.device === device {
                    s.follow.still = true
                    s.follow.gains.removeAll()
                    s.follow.generation &+= 1
                    s.pendingApply = false
                    s.pendingLatchHost = nil
                }
            }
            guard (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            if Self.isExposureAutoAdjusting(device),
               device.isExposureModeSupported(.locked) {
                softLeaf("exposure.aeaf.lockAE") { device.exposureMode = .locked }
            }
            if device.isFocusModeSupported(.locked) {
                softLeaf("exposure.aeaf.lockAF") { device.focusMode = .locked }
            }
        } else {
            let resumeContinuousForFollow = (light.way == .follow)
                && (device.exposureMode == .locked || device.exposureMode == .autoExpose)
            lock.withLockUnchecked { s in
                if s.follow.device === device {
                    let wasStill = s.follow.still
                    s.follow.still = false
                    if light.way == .follow, (wasStill || resumeContinuousForFollow) {
                        s.follow.latched = false
                        s.follow.beganHost = 0
                        s.follow.lastStepHost = 0
                        s.follow.gains.removeAll()
                        s.follow.generation &+= 1
                        s.pendingApply = false
                        s.pendingLatchHost = nil
                    }
                }
            }
            apply(
                light: light,
                to: device,
                fps: fps,
                controlExposure: light.way != .follow || resumeContinuousForFollow,
                controlWhiteBalance: false
            )
        }
    }

    /// Locks or unlocks AWB while respecting `light.whiteByHand`.
    func setAWBLocked(_ locked: Bool, on device: AVCaptureDevice, light: Setup.Light) {
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if locked {
            if device.isWhiteBalanceModeSupported(.locked) {
                softLeaf("exposure.awb.lock") { device.whiteBalanceMode = .locked }
            }
        } else if !light.whiteByHand, device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
            softLeaf("exposure.awb.unlock") { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
    }

    /// Focuses and meters at a normalized sensor point `(0...1, 0...1)`, respecting manual modes and `lock`.
    func tapToFocus(device: AVCaptureDevice, point: CGPoint, light: Setup.Light, lock shouldLock: Bool = false) {
        let px = min(1.0, max(0.0, point.x.isFinite ? point.x : 0.5))
        let py = min(1.0, max(0.0, point.y.isFinite ? point.y : 0.5))
        let clamped = CGPoint(x: px, y: py)

        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }

        if light.focus == .auto, device.isFocusPointOfInterestSupported {
            if device.position == .front, device.isFaceDrivenAutoFocusEnabled {
                softLeaf("tap.af.autoFace") { device.automaticallyAdjustsFaceDrivenAutoFocusEnabled = false }
                softLeaf("tap.af.faceOff") { device.isFaceDrivenAutoFocusEnabled = false }
            }
            softLeaf("tap.af.poi") { device.focusPointOfInterest = clamped }
            if shouldLock {
                if device.isFocusModeSupported(.autoFocus) {
                    softLeaf("tap.af.oneShot") { device.focusMode = .autoFocus }
                } else if device.isFocusModeSupported(.locked) {
                    softLeaf("tap.af.locked") { device.focusMode = .locked }
                }
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                softLeaf("tap.af.continuous") { device.focusMode = .continuousAutoFocus }
            } else if device.isFocusModeSupported(.autoFocus) {
                softLeaf("tap.af.oneShotFallback") { device.focusMode = .autoFocus }
            }
        }

        if light.way != .hand, device.isExposurePointOfInterestSupported {
            if device.position == .front, device.isFaceDrivenAutoExposureEnabled {
                softLeaf("tap.ae.autoFace") { device.automaticallyAdjustsFaceDrivenAutoExposureEnabled = false }
                softLeaf("tap.ae.faceOff") { device.isFaceDrivenAutoExposureEnabled = false }
            }
            softLeaf("tap.ae.poi") { device.exposurePointOfInterest = clamped }
            if shouldLock {
                lock.withLockUnchecked { s in
                    if s.follow.device === device {
                        s.follow.still = true
                        s.follow.gains.removeAll()
                        s.follow.generation &+= 1
                        s.pendingApply = false
                        s.pendingLatchHost = nil
                    }
                }
                if device.isExposureModeSupported(.autoExpose) {
                    softLeaf("tap.ae.oneShot") { device.exposureMode = .autoExpose }
                } else if device.isExposureModeSupported(.locked) {
                    softLeaf("tap.ae.locked") { device.exposureMode = .locked }
                }
            } else {
                lock.withLockUnchecked { s in
                    if s.follow.device === device {
                        s.follow.still = false
                        if light.way == .follow {
                            s.follow.latched = false
                            s.follow.beganHost = 0
                            s.follow.lastStepHost = 0
                            s.follow.gains.removeAll()
                            s.follow.generation &+= 1
                            s.pendingApply = false
                            s.pendingLatchHost = nil
                        }
                    }
                }
                if (light.way == .held || light.way == .follow),
                   device.isExposureModeSupported(.continuousAutoExposure) {
                    softLeaf("tap.ae.continuous") { device.exposureMode = .continuousAutoExposure }
                }
            }
        }
    }

    /// Sets exposure target bias clamped to `minExposureTargetBias...maxExposureTargetBias`.
    func setEVBias(device: AVCaptureDevice, ev: Double) {
        guard ev.isFinite, device.minExposureTargetBias <= device.maxExposureTargetBias else { return }
        let clamped = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, Float(ev)))
        guard (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        softLeaf("exposure.setEVBias", onError: { AppLogger.warn("exposure", $0) }) {
            device.setExposureTargetBias(clamped, completionHandler: nil)
        }
    }

    /// Seeds manual `Setup.Light` values from the camera's live reading.
    func seedLight(from device: AVCaptureDevice, base: Setup.Light, targetShutter: Double) -> Setup.Light {
        var out = base
        let f = device.activeFormat
        let expS = device.exposureDuration.isNumeric ? max(1e-7, device.exposureDuration.seconds) : (1.0 / 60.0)
        let curISO = Double(device.iso.isFinite ? device.iso : f.minISO)
        let denom = (targetShutter.isFinite && targetShutter > 0) ? targetShutter : expS
        let equivISO = (expS * curISO) / max(denom, 1e-6)
        out.iso = min(Double(f.maxISO), max(Double(f.minISO), equivISO)).rounded()
        out.distance = min(1.0, max(0.0, Double(device.lensPosition.isFinite ? device.lensPosition : 0.6)))
        if device.exposureTargetBias.isFinite {
            out.evBias = (Double(device.exposureTargetBias) * 10.0).rounded() / 10.0
        }
        if #available(iOS 27.0, *), ShippedAPI.lensAperture, f.minLensAperture < f.maxLensAperture, device.lensAperture.isFinite, device.lensAperture > 0 {
            out.aperture = (Double(device.lensAperture) * 100.0).rounded() / 100.0
        }
        let wb = Self.temperatureAndTint(for: device)
        out.kelvin = min(10_000, max(2_500, (wb.kelvin / 50.0).rounded() * 50.0))
        out.tint = min(100, max(-100, wb.tint.rounded()))
        return out
    }

    // MARK: - Telemetry & Inspection

    func describe(device: AVCaptureDevice) -> [String: Any] {
        Self.describe(device: device)
    }

    func isDaylight(device: AVCaptureDevice) -> Bool {
        Self.isDaylight(device: device)
    }

    /// Snapshot of a device's current parameters compatible with v1 `take/info.json` `cameras.<k>`.
    /// Clamps WB gains to `1...maxWhiteBalanceGain` before calling `temperatureAndTintValues(for:)`.
    static func describe(device: AVCaptureDevice) -> [String: Any] {
        let f = device.activeFormat
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let wb = temperatureAndTint(for: device)
        let isLog = device.activeColorSpace == .appleLog || device.activeColorSpace == .appleLog2
        let expS = device.exposureDuration.isNumeric ? device.exposureDuration.seconds : 0
        return [
            "type": device.deviceType.rawValue,
            "width": Int(dims.width),
            "height": Int(dims.height),
            "fov": SafeJSON.finite(Double(f.videoFieldOfView)),
            "fstop": SafeJSON.finite(Double(device.lensAperture)),
            "exposure": SafeJSON.finite(expS),
            "iso": SafeJSON.finite(Double(device.iso)),
            "lens_position": SafeJSON.finite(Double(device.lensPosition)),
            "kelvin": SafeJSON.finite(wb.kelvin, fallback: 5600),
            "tint": SafeJSON.finite(wb.tint),
            "wb_gains": [
                SafeJSON.finite(Double(wb.gains.x), fallback: 1),
                SafeJSON.finite(Double(wb.gains.y), fallback: 1),
                SafeJSON.finite(Double(wb.gains.z), fallback: 1),
            ],
            "log": isLog,
            "distortion_corrected": device.isGeometricDistortionCorrectionSupported && device.isGeometricDistortionCorrectionEnabled,
        ]
    }

    /// Returns `true` when scene brightness exceeds EV100 > 10.5 (overcast sky ~12, lit interior <= 8).
    static func isDaylight(device: AVCaptureDevice) -> Bool {
        let expS = device.exposureDuration.isNumeric ? device.exposureDuration.seconds : 0
        let e = expS * Double(device.iso)
        let n = Double(device.lensAperture)
        guard e.isFinite, e > 0, n.isFinite, n > 0 else { return false }
        let ev100 = log2((n * n * 100.0) / e)
        return ev100.isFinite && ev100 > 10.5
    }

    /// Safely reads clamped white-balance gains and converts them to Kelvin + tint.
    static func temperatureAndTint(for device: AVCaptureDevice) -> (kelvin: Double, tint: Double, gains: SIMD3<Float>) {
        let clamped = clampWBGains(device.deviceWhiteBalanceGains, maxGain: device.maxWhiteBalanceGain)
        var kelvin = 5600.0
        var tint = 0.0
        softLeaf("exposure.tempAndTint") {
            let tt = device.temperatureAndTintValues(for: clamped)
            if tt.temperature.isFinite, tt.temperature > 0 { kelvin = Double(tt.temperature) }
            if tt.tint.isFinite { tint = Double(tt.tint) }
        }
        return (kelvin, tint, SIMD3<Float>(clamped.redGain, clamped.greenGain, clamped.blueGain))
    }

    // MARK: - Exposure-Shift Detector

    /// Arms (or resets) the locked-exposure reference baseline for `camera`.
    func armShiftBaseline(
        camera: String,
        iso: Double,
        exposureS: Double,
        wb: SIMD3<Float>,
        tHost: Double? = nil
    ) {
        guard iso.isFinite, iso > 0, exposureS.isFinite, exposureS > 0 else { return }
        let safeWB = SIMD3<Float>(
            wb.x.isFinite && wb.x > 0 ? wb.x : 1,
            wb.y.isFinite && wb.y > 0 ? wb.y : 1,
            wb.z.isFinite && wb.z > 0 ? wb.z : 1
        )
        lock.withLockUnchecked { s in
            s.baselines[camera] = ShiftBaseline(iso: iso, exposureS: exposureS, wb: safeWB, armedAt: tHost)
        }
    }

    /// Returns `true` if a baseline is currently armed for `camera`.
    func hasShiftBaseline(camera: String) -> Bool {
        lock.withLockUnchecked { $0.baselines[camera] != nil }
    }

    /// Clears the shift baseline for one `camera`, or for all cameras when `camera == nil`.
    func clearShiftBaseline(camera: String? = nil) {
        lock.withLockUnchecked { s in
            if let camera {
                s.baselines.removeValue(forKey: camera)
            } else {
                s.baselines.removeAll()
            }
        }
    }

    /// Instantaneous (non-cooldown) drift check for per-frame `frames_v2.csv` `exp_shifted` flagging.
    func isShifted(
        camera: String,
        iso: Double,
        exposureS: Double,
        wb: SIMD3<Float>,
        aeLocked: Bool,
        awbLocked: Bool
    ) -> Bool {
        guard aeLocked || awbLocked else { return false }
        guard let base = lock.withLockUnchecked({ $0.baselines[camera] }) else { return false }
        if aeLocked {
            if Self.isoDrifted(baseline: base.iso, observed: iso) { return true }
            if Self.relativeDrifted(baseline: base.exposureS, observed: exposureS, threshold: Self.shutterRelativeThreshold) { return true }
        }
        if awbLocked {
            if Self.relativeDrifted(baseline: Double(base.wb.x), observed: Double(wb.x), threshold: Self.wbRelativeThreshold) { return true }
            if Self.relativeDrifted(baseline: Double(base.wb.y), observed: Double(wb.y), threshold: Self.wbRelativeThreshold) { return true }
            if Self.relativeDrifted(baseline: Double(base.wb.z), observed: Double(wb.z), threshold: Self.wbRelativeThreshold) { return true }
        }
        return false
    }

    /// Checks whether ISO (> 8% / 0.12 EV), shutter (> 8%), or any WB gain (> 5%) drifted while locked,
    /// applying consecutive-frame debounce and per-(camera, field) cooldown so alerts never spam every frame.
    func checkShift(
        camera: String,
        tHost: Double,
        iso: Double,
        exposureS: Double,
        wb: SIMD3<Float>,
        aeLocked: Bool,
        awbLocked: Bool
    ) -> ExposureShiftEvent? {
        guard tHost.isFinite else { return nil }
        return lock.withLockUnchecked { s -> ExposureShiftEvent? in
            guard var base = s.baselines[camera] else { return nil }
            let baseISO = base.iso
            let baseExp = base.exposureS
            let baseWB = base.wb

            struct Candidate {
                let field: String
                let active: Bool
                let drifted: Bool
                let baseline: Double
                let observed: Double
                let detail: () -> String
            }

            let candidates: [Candidate] = [
                Candidate(
                    field: "iso",
                    active: aeLocked,
                    drifted: aeLocked && Self.isoDrifted(baseline: baseISO, observed: iso),
                    baseline: baseISO,
                    observed: iso,
                    detail: {
                        let ev = log2(max(iso, 1e-6) / max(baseISO, 1e-6))
                        let pct = (iso - baseISO) / max(baseISO, 1e-6) * 100.0
                        return String(format: "ISO %.0f -> %.0f (%+.1f%%, %+.2f EV)", baseISO, iso, pct, ev)
                    }
                ),
                Candidate(
                    field: "shutter",
                    active: aeLocked,
                    drifted: aeLocked && Self.relativeDrifted(baseline: baseExp, observed: exposureS, threshold: Self.shutterRelativeThreshold),
                    baseline: baseExp,
                    observed: exposureS,
                    detail: {
                        let pct = (exposureS - baseExp) / max(baseExp, 1e-9) * 100.0
                        return String(format: "Shutter %.5fs -> %.5fs (%+.1f%%)", baseExp, exposureS, pct)
                    }
                ),
                Candidate(
                    field: "wb_r",
                    active: awbLocked,
                    drifted: awbLocked && Self.relativeDrifted(baseline: Double(baseWB.x), observed: Double(wb.x), threshold: Self.wbRelativeThreshold),
                    baseline: Double(baseWB.x),
                    observed: Double(wb.x),
                    detail: {
                        let pct = (Double(wb.x) - Double(baseWB.x)) / max(Double(baseWB.x), 1e-6) * 100.0
                        return String(format: "WB red %.3f -> %.3f (%+.1f%%)", baseWB.x, wb.x, pct)
                    }
                ),
                Candidate(
                    field: "wb_g",
                    active: awbLocked,
                    drifted: awbLocked && Self.relativeDrifted(baseline: Double(baseWB.y), observed: Double(wb.y), threshold: Self.wbRelativeThreshold),
                    baseline: Double(baseWB.y),
                    observed: Double(wb.y),
                    detail: {
                        let pct = (Double(wb.y) - Double(baseWB.y)) / max(Double(baseWB.y), 1e-6) * 100.0
                        return String(format: "WB green %.3f -> %.3f (%+.1f%%)", baseWB.y, wb.y, pct)
                    }
                ),
                Candidate(
                    field: "wb_b",
                    active: awbLocked,
                    drifted: awbLocked && Self.relativeDrifted(baseline: Double(baseWB.z), observed: Double(wb.z), threshold: Self.wbRelativeThreshold),
                    baseline: Double(baseWB.z),
                    observed: Double(wb.z),
                    detail: {
                        let pct = (Double(wb.z) - Double(baseWB.z)) / max(Double(baseWB.z), 1e-6) * 100.0
                        return String(format: "WB blue %.3f -> %.3f (%+.1f%%)", baseWB.z, wb.z, pct)
                    }
                ),
            ]

            var emitted: ExposureShiftEvent?
            for c in candidates {
                if !c.active || !c.drifted {
                    base.consecutive[c.field] = 0
                    continue
                }
                let streak = (base.consecutive[c.field] ?? 0) + 1
                base.consecutive[c.field] = streak
                guard emitted == nil, streak >= shiftDebounceFrames else { continue }
                if let last = base.lastReportedAt[c.field], tHost >= last, (tHost - last) < shiftCooldownSeconds {
                    continue
                }
                base.lastReportedAt[c.field] = tHost
                emitted = ExposureShiftEvent(
                    tHost: tHost,
                    camera: camera,
                    field: c.field,
                    baseline: c.baseline,
                    observed: c.observed,
                    detail: c.detail()
                )
            }

            s.baselines[camera] = base
            return emitted
        }
    }

    private static func isoDrifted(baseline: Double, observed: Double) -> Bool {
        guard baseline.isFinite, baseline > 0, observed.isFinite, observed > 0 else { return false }
        let rel = abs(observed - baseline) / baseline
        let ev = abs(log2(observed / baseline))
        return rel > isoRelativeThreshold || ev > isoEVThreshold
    }

    private static func relativeDrifted(baseline: Double, observed: Double, threshold: Double) -> Bool {
        guard baseline.isFinite, baseline > 0, observed.isFinite, observed > 0 else { return false }
        return abs(observed - baseline) / baseline > threshold
    }

    // MARK: - Clamping & Custom Exposure Helpers

    static func clampDuration(
        _ duration: CMTime,
        to format: AVCaptureDevice.Format,
        maxFrameDuration: CMTime? = nil
    ) -> CMTime {
        let lo = format.minExposureDuration
        var hi = format.maxExposureDuration
        if let maxFrame = maxFrameDuration, maxFrame.isNumeric, (!hi.isNumeric || CMTimeCompare(maxFrame, hi) < 0) {
            hi = maxFrame
        }
        if lo.isNumeric, hi.isNumeric, CMTimeCompare(hi, lo) < 0 {
            hi = lo
        }
        var out = duration.isNumeric ? duration : lo
        if lo.isNumeric, CMTimeCompare(out, lo) < 0 { out = lo }
        if hi.isNumeric, CMTimeCompare(out, hi) > 0 { out = hi }
        return out
    }

    static func clampISO(_ iso: Float, to format: AVCaptureDevice.Format) -> Float {
        let lo = format.minISO
        let hi = max(lo, format.maxISO)
        guard iso.isFinite else { return lo }
        return min(hi, max(lo, iso))
    }

    static func clampWBGains(_ gains: AVCaptureDevice.WhiteBalanceGains, maxGain: Float) -> AVCaptureDevice.WhiteBalanceGains {
        let hi = (maxGain.isFinite && maxGain >= 1.0) ? maxGain : 1.0
        func c(_ v: Float) -> Float {
            guard v.isFinite else { return 1.0 }
            return min(hi, max(1.0, v))
        }
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: c(gains.redGain),
            greenGain: c(gains.greenGain),
            blueGain: c(gains.blueGain)
        )
    }

    private static func isExposureAutoAdjusting(_ device: AVCaptureDevice) -> Bool {
        if device.exposureMode != .custom { return true }
        if #available(iOS 27.0, *), ShippedAPI.lensAperture {
            return device.automaticallyAdjustsExposureDuration
                || device.automaticallyAdjustsISO
                || device.automaticallyAdjustsLensAperture
        }
        return false
    }

    /// Caller MUST hold `device.lockForConfiguration()` (with a synchronous `defer` unlock).
    /// When `aperture <= 0` and `resetApertureWhenZero` is `true` on an iOS 27+ variable-aperture
    /// format, explicitly restores `format.defaultLensAperture` instead of leaving a prior manual
    /// f-stop stuck (the 2-arg `setExposureModeCustom` is equivalent to `currentLensAperture`, and
    /// `automaticallyAdjustsLensAperture` is read-only). Pass `resetApertureWhenZero: false` when
    /// locking at the current aperture (e.g. `lockForTake`).
    @discardableResult
    static func setCustomExposureLocked(
        on device: AVCaptureDevice,
        format: AVCaptureDevice.Format,
        duration: CMTime,
        iso: Float,
        aperture: Double,
        resetApertureWhenZero: Bool = true,
        label: String,
        completion: ((CMTime) -> Void)?
    ) -> Bool {
        guard device.isExposureModeSupported(.custom) else { return false }
        if #available(iOS 27.0, *), ShippedAPI.lensAperture,
           format.minLensAperture < format.maxLensAperture {
            if aperture.isFinite, aperture > 0 {
                let clampedAp = min(format.maxLensAperture, max(format.minLensAperture, Float(aperture)))
                if format.supportsExposureModeCustom(lensAperture: clampedAp, duration: duration, iso: iso) {
                    return softLeaf("\(label).aperture", onError: { AppLogger.warn("exposure", $0) }) {
                        device.setExposureModeCustom(
                            lensAperture: clampedAp,
                            duration: duration,
                            iso: iso,
                            completionHandler: completion
                        )
                    }
                }
            } else if resetApertureWhenZero {
                let defAp = format.defaultLensAperture
                if defAp.isFinite, defAp > 0 {
                    let clampedDef = min(format.maxLensAperture, max(format.minLensAperture, defAp))
                    if format.supportsExposureModeCustom(lensAperture: clampedDef, duration: duration, iso: iso) {
                        return softLeaf("\(label).defaultAperture", onError: { AppLogger.warn("exposure", $0) }) {
                            device.setExposureModeCustom(
                                lensAperture: clampedDef,
                                duration: duration,
                                iso: iso,
                                completionHandler: completion
                            )
                        }
                    }
                }
            }
        }
        return softLeaf(label, onError: { AppLogger.warn("exposure", $0) }) {
            device.setExposureModeCustom(duration: duration, iso: iso, completionHandler: completion)
        }
    }
}
