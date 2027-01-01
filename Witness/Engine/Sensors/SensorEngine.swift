import Foundation
import CoreMotion
import CoreLocation
import UIKit
import simd
import os

/// Streams CoreMotion (IMU, fused attitude, relative & absolute barometric altitude),
/// CoreLocation (GPS + compass heading), NOAA solar position, and 1 Hz telemetry CSVs.
/// All motion timestamps are `CMLogItem.timestamp` (seconds since boot, `mach_absolute_time`,
/// matching `ClockSync.hostTimeNow()`).
final class SensorEngine: NSObject, @unchecked Sendable, CLLocationManagerDelegate {
    private static let radToDeg = 180.0 / Double.pi
    private static let sunMinIntervalSeconds: Double = 5.0 // ~0.2 Hz
    private static let sunPeriodicRefreshSeconds: TimeInterval = 60.0
    private static let sunHeadingMinIntervalSeconds: Double = 0.25
    private static let sunHeadingDeltaDeg: Double = 2.0
    private static let maxLocationAgeSeconds: TimeInterval = 30.0
    private static let turningMaxClampSeconds: Double = 0.25
    private static let turningRetentionSeconds: Double = 5.5

    /// Fixed-capacity, strictly-monotonic circular buffer of `(tHost, angularSpeedRadS)`
    /// supporting O(1) append and O(log N) binary-search linear interpolation.
    private struct TurningRing {
        private let capacity: Int
        private var times: [Double]
        private var speeds: [Double]
        private var head: Int = 0
        private(set) var count: Int = 0

        init(capacity: Int = 1200) {
            self.capacity = max(16, capacity)
            self.times = [Double](repeating: 0, count: self.capacity)
            self.speeds = [Double](repeating: 0, count: self.capacity)
        }

        var latestTime: Double? {
            guard count > 0 else { return nil }
            return times[(head + count - 1) % capacity]
        }

        mutating func push(t: Double, speed: Double) {
            guard t.isFinite, speed.isFinite, speed >= 0 else { return }
            if count > 0 {
                let lastIdx = (head + count - 1) % capacity
                let lastT = times[lastIdx]
                if t == lastT {
                    speeds[lastIdx] = speed
                    return
                }
                if t < lastT {
                    // Ignore out-of-order samples to preserve binary-search monotonicity.
                    return
                }
            }
            if count == capacity {
                times[head] = t
                speeds[head] = speed
                head = (head + 1) % capacity
            } else {
                let idx = (head + count) % capacity
                times[idx] = t
                speeds[idx] = speed
                count += 1
            }
            let cutoff = t - SensorEngine.turningRetentionSeconds
            while count > 1 && times[head] < cutoff {
                head = (head + 1) % capacity
                count -= 1
            }
        }

        func sample(at t: Double) -> Double {
            guard t.isFinite, count > 0 else { return 0.0 }
            let maxClamp = SensorEngine.turningMaxClampSeconds

            let firstT = times[head]
            if t <= firstT {
                return (firstT - t) <= maxClamp ? speeds[head] : 0.0
            }
            let lastIdx = (head + count - 1) % capacity
            let lastT = times[lastIdx]
            if t >= lastT {
                return (t - lastT) <= maxClamp ? speeds[lastIdx] : 0.0
            }

            var lo = 0
            var hi = count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) >> 1
                if times[(head + mid) % capacity] <= t {
                    lo = mid
                } else {
                    hi = mid
                }
            }
            let loIdx = (head + lo) % capacity
            let hiIdx = (head + hi) % capacity
            let t0 = times[loIdx]
            let t1 = times[hiIdx]
            let w0 = speeds[loIdx]
            let w1 = speeds[hiIdx]
            let dt = t1 - t0
            guard dt > 0 else { return w0 }

            // Do not interpolate across a stale gap (e.g. after sleep); clamp to nearest within 0.25 s.
            if dt > maxClamp * 2.0 {
                let d0 = t - t0
                let d1 = t1 - t
                if d0 <= d1 { return d0 <= maxClamp ? w0 : 0.0 }
                return d1 <= maxClamp ? w1 : 0.0
            }

            let frac = (t - t0) / dt
            let value = w0 + (w1 - w0) * frac
            return value.isFinite ? value : 0.0
        }
    }

    private struct ActiveWriters: Sendable {
        let generation: UInt64
        let imu: AsyncTableWriter?
        let attitude: AsyncTableWriter?
        let height: AsyncTableWriter?
        let altitudeAbs: AsyncTableWriter?
        let attitudeHeading: AsyncTableWriter?
        let telemetry: AsyncTableWriter?
        let heightOffsetM: Double

        var all: [AsyncTableWriter] {
            [imu, attitude, height, altitudeAbs, attitudeHeading, telemetry].compactMap { $0 }
        }
    }

    private struct State {
        var isAwake: Bool = false
        var isRecording: Bool = false
        var generation: UInt64 = 0
        var activeWriters: ActiveWriters?
        var gyroActive: Bool = false
        var accelActive: Bool = false
        var magActive: Bool = false
        var relativeAltimeterActive: Bool = false
        var absoluteAltimeterActive: Bool = false
        var requestingMotionAuth: Bool = false
        var motionAuthProbe: CMAltimeter?

        var turning = TurningRing(capacity: 1200)
        var gravitySamples: [(t: Double, g: SIMD3<Double>)] = []
        var shakeSamples: [(t: Double, a2: Double)] = []
        var latestAttitude: (pitchDeg: Double, rollDeg: Double, yawDeg: Double) = (0, 0, 0)
        var latestQuaternion: simd_quatd?

        var interfaceOrientation: UIInterfaceOrientation = .portrait
        var locationAuthStatus: CLAuthorizationStatus = .notDetermined
        var latestLocation: CLLocation?
        var latestHeading: CLHeading?
        var latestSun: SunPositionInfo?
        var lastSunComputeHost: Double = -1e9
        var lastSunHeadingDeg: Double?
        var lastSunLocation: CLLocation?
        var lastHeadingRowHost: Double = -1e9
        var lastLocationRowHost: Double = -1e9

        var onSunUpdate: (@Sendable (SunPositionInfo) -> Void)?
        var onAuthorizationChange: (@Sendable () -> Void)?

        mutating func noteLocationAuthorization(_ status: CLAuthorizationStatus) {
            locationAuthStatus = status
            guard status != .authorizedWhenInUse && status != .authorizedAlways else { return }
            // The last fix and its sun position must not outlive location permission.
            latestLocation = nil
            latestSun = nil
            lastSunLocation = nil
            lastSunHeadingDeg = nil
            lastSunComputeHost = -1e9
        }
    }

    private let meterHub: MeterHub
    private let motionManager = CMMotionManager()
    private let altimeter = CMAltimeter()
    private let motionQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "anomaly.witness.sensors.motion"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    /// Serializes all `CMMotionManager` and `CMAltimeter` start/stop calls across
    /// `wake()`, `sleep()`, `startRecording()`, and `stopAndFlush()`.
    private let controlQueue = DispatchQueue(label: "anomaly.witness.sensors.control", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "anomaly.witness.sensors.io", qos: .utility)
    private let lock = OSAllocatedUnfairLock(uncheckedState: State())

    /// Accessed exclusively on the main thread (CoreLocation requires an active RunLoop).
    private var locationManager: CLLocationManager?
    private var sunRefreshTimer: Timer?

    init(meterHub: MeterHub) {
        self.meterHub = meterHub
        super.init()
        if Thread.isMainThread {
            configureLocationManagerOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.configureLocationManagerOnMain()
            }
        }
    }

    deinit {
        motionManager.stopDeviceMotionUpdates()
        motionManager.stopGyroUpdates()
        motionManager.stopAccelerometerUpdates()
        motionManager.stopMagnetometerUpdates()
        let (rel, absAlt, probe) = lock.withLockUnchecked {
            ($0.relativeAltimeterActive, $0.absoluteAltimeterActive, $0.motionAuthProbe)
        }
        if rel { altimeter.stopRelativeAltitudeUpdates() }
        if absAlt { altimeter.stopAbsoluteAltitudeUpdates() }
        probe?.stopRelativeAltitudeUpdates()
        let timer = sunRefreshTimer
        let lm = locationManager
        if Thread.isMainThread {
            timer?.invalidate()
            lm?.stopUpdatingLocation()
            lm?.stopUpdatingHeading()
            lm?.delegate = nil
        } else if timer != nil || lm != nil {
            DispatchQueue.main.async {
                timer?.invalidate()
                lm?.stopUpdatingLocation()
                lm?.stopUpdatingHeading()
                lm?.delegate = nil
            }
        }
    }

    // MARK: - Callbacks

    var onSunUpdate: (@Sendable (SunPositionInfo) -> Void)? {
        get { lock.withLockUnchecked { $0.onSunUpdate } }
        set { lock.withLockUnchecked { $0.onSunUpdate = newValue } }
    }

    var onAuthorizationChange: (@Sendable () -> Void)? {
        get { lock.withLockUnchecked { $0.onAuthorizationChange } }
        set { lock.withLockUnchecked { $0.onAuthorizationChange = newValue } }
    }

    // MARK: - Live Readings

    /// Mean gravity vector in CoreMotion device coordinates over the last 0.5 s.
    var gravity: SIMD3<Double>? {
        let cutoff = ClockSync.hostTimeNow() - 0.5
        return lock.withLockUnchecked { s in
            var sum = SIMD3<Double>.zero
            var count = 0
            for item in s.gravitySamples.reversed() {
                if item.t <= cutoff { break }
                sum += item.g
                count += 1
            }
            guard count > 0 else { return nil }
            let mean = sum / Double(count)
            return (mean.x.isFinite && mean.y.isFinite && mean.z.isFinite) ? mean : nil
        }
    }

    /// Linearly interpolates angular speed `|rotationRate|` (rad/s) at `tHost` from the last ~5 s
    /// of 100–200 Hz samples, clamping to the nearest sample within 0.25 s (0 if empty/stale/NaN).
    func turning(at tHost: Double) -> Double {
        guard tHost.isFinite else { return 0.0 }
        return lock.withLockUnchecked { $0.turning.sample(at: tHost) }
    }

    /// True when recent user-acceleration energy (last 1.5 s) indicates walking rather than stationary hold.
    var isWalking: Bool {
        let cutoff = ClockSync.hostTimeNow() - 1.5
        return lock.withLockUnchecked { s in
            var sum = 0.0
            var count = 0
            for item in s.shakeSamples.reversed() {
                if item.t <= cutoff { break }
                sum += item.a2
                count += 1
            }
            return count > 20 && (sum / Double(count)) > 0.07
        }
    }

    var latestAttitude: (pitchDeg: Double, rollDeg: Double, yawDeg: Double) {
        lock.withLockUnchecked { $0.latestAttitude }
    }

    var latestQuaternion: simd_quatd? {
        lock.withLockUnchecked { $0.latestQuaternion }
    }

    var latestLocation: CLLocation? {
        lock.withLockUnchecked { $0.latestLocation }
    }

    var latestHeading: CLHeading? {
        lock.withLockUnchecked { $0.latestHeading }
    }

    var latestSun: SunPositionInfo? {
        lock.withLockUnchecked { $0.latestSun }
    }

    // MARK: - Lifecycle

    /// Updates the interface orientation used for horizon tilt/roll and `CLLocationManager.headingOrientation`.
    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        lock.withLockUnchecked { $0.interfaceOrientation = orientation }
        let clOrientation = Self.clDeviceOrientation(for: orientation)
        runOnMain { [weak self] in
            self?.locationManager?.headingOrientation = clOrientation
        }
    }

    /// Recomputes `SunPosition` immediately from the latest valid GPS fix (if any), bypassing the throttle.
    func refreshSunPosition() {
        let (loc, heading) = lock.withLockUnchecked { ($0.latestLocation, $0.latestHeading) }
        guard let loc else { return }
        maybeUpdateSun(
            location: loc,
            heading: heading,
            tHost: ClockSync.hostTimeNow(),
            triggeredByHeading: false,
            force: true
        )
    }

    /// Starts low-overhead 100 Hz `CMDeviceMotion` and authorized location/heading updates.
    func wake() {
        lock.withLockUnchecked { $0.isAwake = true }
        controlQueue.async { [weak self] in
            guard let self else { return }
            let shouldRun = self.lock.withLockUnchecked { $0.isAwake || $0.isRecording }
            if shouldRun {
                self.startDeviceMotionIfNeeded()
            }
        }
        runOnMain { [weak self] in
            self?.syncLocationUpdatesOnMain()
        }
    }

    /// Stops passive `CMDeviceMotion` and location/heading updates when not actively recording.
    func sleep() {
        let stillRecording = lock.withLockUnchecked { s -> Bool in
            s.isAwake = false
            return s.isRecording
        }
        guard !stillRecording else { return }
        controlQueue.async { [weak self] in
            guard let self else { return }
            let shouldStop = self.lock.withLockUnchecked { !$0.isAwake && !$0.isRecording }
            if shouldStop && self.motionManager.isDeviceMotionActive {
                self.motionManager.stopDeviceMotionUpdates()
            }
        }
        runOnMain { [weak self] in
            self?.syncLocationUpdatesOnMain()
        }
    }

    /// Opens sensor CSV writers inside `bundleURL` and starts high-rate IMU (200 Hz gyro/accel,
    /// 100 Hz mag) and authorized altimeter streams. Preserves cumulative `relative_m` in
    /// `height.csv` when `append == true`. Never triggers a permission prompt mid-take.
    func startRecording(in bundleURL: URL, append: Bool = false) {
        wake()

        let heightURL = bundleURL.appending(path: "height.csv")
        let heightOffset = append ? Self.lastRelativeAltitude(in: heightURL) : 0.0
        let sensorsDir = bundleURL.appending(path: "sensors", directoryHint: .isDirectory)

        let motionAuthorized = CMAltimeter.authorizationStatus() == .authorized
        let canRelAlt = motionAuthorized && CMAltimeter.isRelativeAltitudeAvailable()
        let canAbsAlt = motionAuthorized && CMAltimeter.isAbsoluteAltitudeAvailable()

        let imuWriter = openWriter(bundleURL.appending(path: "imu.csv"), header: WitnessCSV.imu, append: append)
        let attWriter = openWriter(bundleURL.appending(path: "attitude.csv"), header: WitnessCSV.attitude, append: append)
        let heightWriter = canRelAlt
            ? openWriter(heightURL, header: WitnessCSV.height, append: append)
            : nil
        let absAltWriter = canAbsAlt
            ? openWriter(sensorsDir.appending(path: "altitude_abs.csv"), header: WitnessCSV.altitudeAbs, append: append)
            : nil
        let headingWriter = openWriter(
            sensorsDir.appending(path: "attitude_heading.csv"),
            header: WitnessCSV.attitudeHeading,
            append: append
        )
        let telemetryWriter = openWriter(
            sensorsDir.appending(path: "telemetry.csv"),
            header: WitnessCSV.telemetry,
            append: append
        )

        let (gen, previous) = lock.withLockUnchecked { s -> (UInt64, ActiveWriters?) in
            s.generation &+= 1
            let g = s.generation
            let prev = s.activeWriters
            s.activeWriters = ActiveWriters(
                generation: g,
                imu: imuWriter,
                attitude: attWriter,
                height: heightWriter,
                altitudeAbs: absAltWriter,
                attitudeHeading: headingWriter,
                telemetry: telemetryWriter,
                heightOffsetM: heightOffset
            )
            s.isRecording = true
            s.lastHeadingRowHost = -1e9
            s.lastLocationRowHost = -1e9
            return (g, prev)
        }

        if let previous {
            AppLogger.warn("sensors", "startRecording replaced unclosed sensor writers (gen \(previous.generation))")
            let stale = previous.all
            Task.detached(priority: .utility) {
                for w in stale { await w.close() }
            }
        }

        controlQueue.async { [weak self] in
            self?.startRecordingStreamsOnControlQueue(gen: gen, canRelAlt: canRelAlt, canAbsAlt: canAbsAlt)
        }

        // Record an initial heading/location sample and refresh solar position so stationary takes stay current.
        let (initHeading, initLoc) = lock.withLockUnchecked { ($0.latestHeading, $0.latestLocation) }
        let nowHost = ClockSync.hostTimeNow()
        if initHeading != nil || initLoc != nil {
            writeHeadingRow(heading: initHeading, location: initLoc, tHost: nowHost, force: true)
        }
        if let initLoc {
            maybeUpdateSun(location: initLoc, heading: initHeading, tHost: nowHost, triggeredByHeading: false, force: true)
        }

        AppLogger.info(
            "sensors",
            "recording started (append=\(append), heightOffset=\(String(format: "%.3f", heightOffset))m, relAlt=\(canRelAlt), absAlt=\(canAbsAlt))"
        )
    }

    private func startRecordingStreamsOnControlQueue(gen: UInt64, canRelAlt: Bool, canAbsAlt: Bool) {
        let (stillCurrent, stopPrevRel, stopPrevAbs) = lock.withLockUnchecked { s -> (Bool, Bool, Bool) in
            guard s.generation == gen, s.isRecording else { return (false, false, false) }
            return (true, s.relativeAltimeterActive, s.absoluteAltimeterActive)
        }
        guard stillCurrent else { return }

        startDeviceMotionIfNeeded()
        if stopPrevRel { altimeter.stopRelativeAltitudeUpdates() }
        if stopPrevAbs { altimeter.stopAbsoluteAltitudeUpdates() }

        // 200 Hz gyroscope (rad/s).
        if motionManager.isGyroAvailable {
            motionManager.gyroUpdateInterval = 0.005
            lock.withLockUnchecked { $0.gyroActive = true }
            motionManager.startGyroUpdates(to: motionQueue) { [weak self] data, error in
                guard let self else { return }
                if let error {
                    AppLogger.debug("sensors", "gyro error: \(error.localizedDescription)")
                    return
                }
                guard let data else { return }
                let t = data.timestamp
                let r = data.rotationRate
                guard t.isFinite, r.x.isFinite, r.y.isFinite, r.z.isFinite else { return }
                let speed = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
                let writer = self.lock.withLockUnchecked { s -> AsyncTableWriter? in
                    s.turning.push(t: t, speed: speed)
                    guard let w = s.activeWriters, w.generation == gen else { return nil }
                    return w.imu
                }
                writer?.appendRawRow(String(format: "%.6f,g,%.6f,%.6f,%.6f", t, r.x, r.y, r.z))
            }
        } else {
            lock.withLockUnchecked { $0.gyroActive = false }
        }

        // 200 Hz accelerometer (G).
        if motionManager.isAccelerometerAvailable {
            motionManager.accelerometerUpdateInterval = 0.005
            lock.withLockUnchecked { $0.accelActive = true }
            motionManager.startAccelerometerUpdates(to: motionQueue) { [weak self] data, error in
                guard let self else { return }
                if let error {
                    AppLogger.debug("sensors", "accel error: \(error.localizedDescription)")
                    return
                }
                guard let data else { return }
                let t = data.timestamp
                let a = data.acceleration
                guard t.isFinite, a.x.isFinite, a.y.isFinite, a.z.isFinite else { return }
                let writer = self.writers(for: gen)?.imu
                writer?.appendRawRow(String(format: "%.6f,a,%.6f,%.6f,%.6f", t, a.x, a.y, a.z))
            }
        } else {
            lock.withLockUnchecked { $0.accelActive = false }
        }

        // 100 Hz magnetometer (µT).
        if motionManager.isMagnetometerAvailable {
            motionManager.magnetometerUpdateInterval = 0.01
            lock.withLockUnchecked { $0.magActive = true }
            motionManager.startMagnetometerUpdates(to: motionQueue) { [weak self] data, error in
                guard let self else { return }
                if let error {
                    AppLogger.debug("sensors", "mag error: \(error.localizedDescription)")
                    return
                }
                guard let data else { return }
                let t = data.timestamp
                let m = data.magneticField
                guard t.isFinite, m.x.isFinite, m.y.isFinite, m.z.isFinite else { return }
                let writer = self.writers(for: gen)?.imu
                writer?.appendRawRow(String(format: "%.6f,m,%.4f,%.4f,%.4f", t, m.x, m.y, m.z))
            }
        } else {
            lock.withLockUnchecked { $0.magActive = false }
        }

        // Relative barometric altitude (m, kPa), preserving cumulative offset on append.
        if canRelAlt {
            lock.withLockUnchecked { $0.relativeAltimeterActive = true }
            altimeter.startRelativeAltitudeUpdates(to: motionQueue) { [weak self] data, error in
                guard let self else { return }
                if let error {
                    AppLogger.debug("sensors", "relative altitude error: \(error.localizedDescription)")
                    return
                }
                guard let data else { return }
                let t = data.timestamp
                let rel = data.relativeAltitude.doubleValue
                let kpa = data.pressure.doubleValue
                guard t.isFinite, rel.isFinite, kpa.isFinite else { return }
                guard let w = self.writers(for: gen), let hw = w.height else { return }
                let cumulative = w.heightOffsetM + rel
                guard cumulative.isFinite else { return }
                hw.appendRawRow(String(format: "%.6f,%.4f,%.6f", t, cumulative, kpa))
            }
        } else {
            lock.withLockUnchecked { $0.relativeAltimeterActive = false }
        }

        // Absolute altitude (m, accuracy m, precision m).
        if canAbsAlt {
            lock.withLockUnchecked { $0.absoluteAltimeterActive = true }
            altimeter.startAbsoluteAltitudeUpdates(to: motionQueue) { [weak self] data, error in
                guard let self else { return }
                if let error {
                    AppLogger.debug("sensors", "absolute altitude error: \(error.localizedDescription)")
                    return
                }
                guard let data else { return }
                let t = data.timestamp
                let alt = data.altitude
                let acc = data.accuracy
                let prec = data.precision
                guard t.isFinite, alt.isFinite, acc.isFinite, prec.isFinite else { return }
                self.writers(for: gen)?.altitudeAbs?.appendRawRow(
                    String(format: "%.6f,%.4f,%.4f,%.4f", t, alt, acc, prec)
                )
            }
        } else {
            lock.withLockUnchecked { $0.absoluteAltimeterActive = false }
        }
    }

    /// Stops gyro, accelerometer, magnetometer, and altimeter streams, drains the serial
    /// `motionQueue`, and awaits `close()` (flush + fsync) on every `AsyncTableWriter` before returning.
    func stopAndFlush() async {
        let targetGen = lock.withLockUnchecked { $0.generation }

        // Stop recording-only streams on the serial controlQueue only if no newer recording started.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            controlQueue.async { [weak self] in
                defer { cont.resume() }
                guard let self else { return }
                let (stopGyro, stopAccel, stopMag, stopRel, stopAbs) = self.lock.withLockUnchecked {
                    s -> (Bool, Bool, Bool, Bool, Bool) in
                    guard s.generation == targetGen else {
                        return (false, false, false, false, false)
                    }
                    let sg = s.gyroActive
                    let sa = s.accelActive
                    let sm = s.magActive
                    let sr = s.relativeAltimeterActive
                    let sab = s.absoluteAltimeterActive
                    s.gyroActive = false
                    s.accelActive = false
                    s.magActive = false
                    s.relativeAltimeterActive = false
                    s.absoluteAltimeterActive = false
                    return (sg, sa, sm, sr, sab)
                }
                if stopGyro { self.motionManager.stopGyroUpdates() }
                if stopAccel { self.motionManager.stopAccelerometerUpdates() }
                if stopMag { self.motionManager.stopMagnetometerUpdates() }
                if stopRel { self.altimeter.stopRelativeAltitudeUpdates() }
                if stopAbs { self.altimeter.stopAbsoluteAltitudeUpdates() }
            }
        }

        // Drain all already-enqueued CoreMotion callbacks on the serial OperationQueue,
        // then atomically detach the writers and clear isRecording for this generation.
        let (detached, shouldSleep) = await withCheckedContinuation { (cont: CheckedContinuation<(ActiveWriters?, Bool), Never>) in
            motionQueue.addOperation { [weak self] in
                guard let self else {
                    cont.resume(returning: (nil, false))
                    return
                }
                let result = self.lock.withLockUnchecked { s -> (ActiveWriters?, Bool) in
                    guard let current = s.activeWriters, current.generation == targetGen else {
                        return (nil, !s.isAwake && !s.isRecording)
                    }
                    s.activeWriters = nil
                    s.isRecording = false
                    return (current, !s.isAwake && !s.isRecording)
                }
                cont.resume(returning: result)
            }
        }

        if shouldSleep {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                controlQueue.async { [weak self] in
                    defer { cont.resume() }
                    guard let self else { return }
                    let stillSleep = self.lock.withLockUnchecked { !$0.isAwake && !$0.isRecording }
                    if stillSleep && self.motionManager.isDeviceMotionActive {
                        self.motionManager.stopDeviceMotionUpdates()
                    }
                }
            }
            runOnMain { [weak self] in
                self?.syncLocationUpdatesOnMain()
            }
        }

        if let detached {
            refreshSunPosition()
            for writer in detached.all {
                await writer.close()
            }
            AppLogger.info("sensors", "recording stopped and flushed (\(detached.all.count) CSVs)")
        }
    }

    /// Appends one 1 Hz row to `sensors/telemetry.csv` (`WitnessCSV.telemetry`, 11 columns).
    @MainActor
    func logTelemetry(_ snap: LiveTelemetry, tHost: Double) {
        guard tHost.isFinite else { return }
        guard let writer = lock.withLockUnchecked({ $0.activeWriters?.telemetry }) else { return }
        writer.appendRow([
            WitnessCSV.fmt(tHost, decimals: 6),
            String(snap.thermalLevel),
            snap.pressureLevel,
            WitnessCSV.fmt(snap.batteryLevel, decimals: 3),
            snap.batteryCharging ? "1" : "0",
            String(snap.freeBytes),
            WitnessCSV.fmt(snap.writeSpeedMBps, decimals: 2),
            WitnessCSV.fmt(snap.bufferPressure, decimals: 4),
            String(snap.liveDropsTotal),
            WitnessCSV.fmt(snap.hardwareCost, decimals: 4),
            WitnessCSV.fmt(snap.systemPressureCost, decimals: 4),
        ])
    }

    // MARK: - Permissions

    func requestLocationPermission() {
        runOnMain { [weak self] in
            guard let self else { return }
            let lm = self.configureLocationManagerOnMain()
            if lm.authorizationStatus == .notDetermined {
                lm.requestWhenInUseAuthorization()
            } else {
                self.syncLocationUpdatesOnMain()
            }
        }
    }

    func requestMotionPermission() {
        guard CMAltimeter.isRelativeAltitudeAvailable(),
              CMAltimeter.authorizationStatus() == .notDetermined else {
            return
        }
        let probe = CMAltimeter()
        let started = lock.withLockUnchecked { s -> Bool in
            guard !s.requestingMotionAuth else { return false }
            s.requestingMotionAuth = true
            s.motionAuthProbe = probe
            return true
        }
        guard started else { return }

        // Isolated probe instance so requesting permission never disturbs an active recording's altimeter.
        probe.startRelativeAltitudeUpdates(to: motionQueue) { [weak self] _, _ in
            probe.stopRelativeAltitudeUpdates()
            let callback = self?.lock.withLockUnchecked { s -> (@Sendable () -> Void)? in
                guard s.requestingMotionAuth else { return nil }
                s.requestingMotionAuth = false
                s.motionAuthProbe = nil
                return s.onAuthorizationChange
            }
            callback?()
        }
    }

    func locationPermissionState() -> PermissionState {
        let status: CLAuthorizationStatus
        if Thread.isMainThread, let lm = locationManager {
            status = lm.authorizationStatus
            lock.withLockUnchecked { $0.noteLocationAuthorization(status) }
        } else {
            status = lock.withLockUnchecked { $0.locationAuthStatus }
        }
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            return .granted
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .undetermined
        @unknown default:
            return .undetermined
        }
    }

    func motionPermissionState() -> PermissionState {
        switch CMAltimeter.authorizationStatus() {
        case .authorized:
            return .granted
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .undetermined
        @unknown default:
            return .undetermined
        }
    }

    // MARK: - Device Motion

    private func startDeviceMotionIfNeeded() {
        guard motionManager.isDeviceMotionAvailable,
              !motionManager.isDeviceMotionActive,
              CMMotionManager.availableAttitudeReferenceFrames().contains(.xArbitraryZVertical) else {
            return
        }
        motionManager.deviceMotionUpdateInterval = 0.01 // 100 Hz
        motionManager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: motionQueue) { [weak self] data, error in
            guard let self else { return }
            if let error {
                AppLogger.debug("sensors", "deviceMotion error: \(error.localizedDescription)")
                return
            }
            guard let d = data else { return }
            let t = d.timestamp
            let q = d.attitude.quaternion
            let g = d.gravity
            let u = d.userAcceleration
            let r = d.rotationRate
            guard t.isFinite,
                  q.w.isFinite, q.x.isFinite, q.y.isFinite, q.z.isFinite,
                  g.x.isFinite, g.y.isFinite, g.z.isFinite,
                  u.x.isFinite, u.y.isFinite, u.z.isFinite,
                  r.x.isFinite, r.y.isFinite, r.z.isFinite else {
                return
            }

            let pitchDeg = d.attitude.pitch.isFinite ? d.attitude.pitch * Self.radToDeg : 0.0
            let rollDeg = d.attitude.roll.isFinite ? d.attitude.roll * Self.radToDeg : 0.0
            let yawDeg = d.attitude.yaw.isFinite ? d.attitude.yaw * Self.radToDeg : 0.0
            let gVec = SIMD3<Double>(g.x, g.y, g.z)
            let a2 = u.x * u.x + u.y * u.y + u.z * u.z
            let speed = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
            let quat = simd_quatd(ix: q.x, iy: q.y, iz: q.z, r: q.w)

            let (attWriter, orientation) = self.lock.withLockUnchecked { s -> (AsyncTableWriter?, UIInterfaceOrientation) in
                s.latestAttitude = (pitchDeg, rollDeg, yawDeg)
                s.latestQuaternion = quat

                s.gravitySamples.append((t, gVec))
                if s.gravitySamples.count > 160 {
                    s.gravitySamples.removeFirst(80)
                }
                s.shakeSamples.append((t, a2))
                if s.shakeSamples.count > 400 {
                    s.shakeSamples.removeFirst(200)
                }

                // Use 200 Hz gyro while actively delivering; fall back to 100 Hz deviceMotion otherwise.
                let lastTurnT = s.turning.latestTime ?? -1e9
                if !s.gyroActive || (t - lastTurnT) > 0.015 {
                    s.turning.push(t: t, speed: speed)
                }
                return (s.activeWriters?.attitude, s.interfaceOrientation)
            }

            // Derive orientation-aware camera tilt & horizon roll (0/0 = upright level) from gravity
            // so ViewfinderOverlays and A-Cam IMU fill avoid flat-face-up Euler offsets/gimbal lock.
            // `latestAttitude` remains raw CMAttitude Euler angles for HDRIEngine.
            let horizon = Self.cameraTiltAndRoll(gravity: gVec, orientation: orientation)

            // Push directly to MeterHub (lock-protected; never touches the main thread).
            self.meterHub.pushMotion(
                MeterHub.MotionSample(
                    pitchDeg: horizon.tiltDeg,
                    rollDeg: horizon.rollDeg,
                    yawDeg: yawDeg,
                    gravity: gVec,
                    turningRadS: speed,
                    tHost: t
                )
            )

            attWriter?.appendRawRow(
                String(
                    format: "%.6f,%.8f,%.8f,%.8f,%.8f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f,%.6f",
                    t, q.w, q.x, q.y, q.z,
                    g.x, g.y, g.z,
                    u.x, u.y, u.z,
                    r.x, r.y, r.z
                )
            )
        }
    }

    // MARK: - CoreLocation (Main-Thread RunLoop)

    @discardableResult
    private func configureLocationManagerOnMain() -> CLLocationManager {
        if let existing = locationManager { return existing }
        let lm = CLLocationManager()
        lm.delegate = self
        lm.desiredAccuracy = kCLLocationAccuracyNearestTenMeters
        lm.distanceFilter = 5.0
        lm.headingFilter = 0.5
        let orientation = lock.withLockUnchecked { $0.interfaceOrientation }
        lm.headingOrientation = Self.clDeviceOrientation(for: orientation)
        locationManager = lm
        let status = lm.authorizationStatus
        lock.withLockUnchecked { $0.noteLocationAuthorization(status) }
        return lm
    }

    private func syncLocationUpdatesOnMain() {
        let lm = configureLocationManagerOnMain()
        let status = lm.authorizationStatus
        let shouldRun = lock.withLockUnchecked { s -> Bool in
            s.noteLocationAuthorization(status)
            return s.isAwake || s.isRecording
        }
        guard shouldRun else {
            sunRefreshTimer?.invalidate()
            sunRefreshTimer = nil
            lm.stopUpdatingLocation()
            if CLLocationManager.headingAvailable() {
                lm.stopUpdatingHeading()
            }
            return
        }
        if sunRefreshTimer == nil {
            let timer = Timer.scheduledTimer(withTimeInterval: Self.sunPeriodicRefreshSeconds, repeats: true) { [weak self] _ in
                self?.refreshSunPosition()
            }
            timer.tolerance = 5.0
            sunRefreshTimer = timer
        }
        if CLLocationManager.headingAvailable() {
            lm.startUpdatingHeading()
        }
        if status == .authorizedWhenInUse || status == .authorizedAlways {
            lm.startUpdatingLocation()
        } else {
            lm.stopUpdatingLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let callback = lock.withLockUnchecked { s -> (@Sendable () -> Void)? in
            s.noteLocationAuthorization(status)
            return s.onAuthorizationChange
        }
        syncLocationUpdatesOnMain()
        callback?()
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let now = Date()
        guard let loc = locations.reversed().first(where: { candidate in
            guard candidate.horizontalAccuracy >= 0,
                  candidate.horizontalAccuracy.isFinite,
                  candidate.coordinate.latitude.isFinite,
                  candidate.coordinate.longitude.isFinite else {
                return false
            }
            let age = now.timeIntervalSince(candidate.timestamp)
            return age.isFinite && age <= Self.maxLocationAgeSeconds && age >= -5.0
        }) else {
            return
        }
        let tHost = ClockSync.hostTimeNow()
        let (heading, prevSunLoc, prevLoc) = lock.withLockUnchecked { s -> (CLHeading?, CLLocation?, CLLocation?) in
            let old = s.latestLocation
            s.latestLocation = loc
            return (s.latestHeading, s.lastSunLocation, old)
        }
        let improvedOverPrev = Self.isMaterialLocationChange(from: prevLoc, to: loc)
        let improvedOverSun = Self.isMaterialLocationChange(from: prevSunLoc, to: loc)
        writeHeadingRow(heading: heading, location: loc, tHost: tHost, force: improvedOverPrev, isLocationUpdate: true)
        maybeUpdateSun(location: loc, heading: heading, tHost: tHost, triggeredByHeading: false, force: improvedOverSun)
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        let tHost = ClockSync.hostTimeNow()
        let loc = lock.withLockUnchecked { s -> CLLocation? in
            s.latestHeading = newHeading
            return s.latestLocation
        }
        writeHeadingRow(heading: newHeading, location: loc, tHost: tHost, force: true)
        if let loc {
            maybeUpdateSun(location: loc, heading: newHeading, tHost: tHost, triggeredByHeading: true)
        }
    }

    func locationManagerShouldDisplayHeadingCalibration(_ manager: CLLocationManager) -> Bool {
        // Never interrupt a live take with iOS's full-screen compass calibration dialog.
        false
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clErr = error as? CLError, clErr.code == .locationUnknown {
            return
        }
        AppLogger.debug("sensors", "location error: \(error.localizedDescription)")
    }

    private func writeHeadingRow(
        heading: CLHeading?,
        location: CLLocation?,
        tHost: Double,
        force: Bool,
        isLocationUpdate: Bool = false
    ) {
        guard tHost.isFinite else { return }
        let writer = lock.withLockUnchecked { s -> AsyncTableWriter? in
            guard let w = s.activeWriters?.attitudeHeading else { return nil }
            if isLocationUpdate {
                if !force && (tHost - s.lastLocationRowHost) < 1.0 { return nil }
                s.lastLocationRowHost = tHost
            } else {
                if !force && (tHost - s.lastHeadingRowHost) < 1.0 { return nil }
                s.lastHeadingRowHost = tHost
            }
            return w
        }
        guard let writer else { return }

        let trueHdg: Double? = heading.flatMap {
            ($0.headingAccuracy >= 0 && $0.trueHeading >= 0 && $0.trueHeading.isFinite) ? $0.trueHeading : nil
        }
        let magHdg: Double? = heading.flatMap {
            ($0.headingAccuracy >= 0 && $0.magneticHeading.isFinite) ? $0.magneticHeading : nil
        }
        let hdgAcc: Double? = heading.flatMap {
            ($0.headingAccuracy >= 0 && $0.headingAccuracy.isFinite) ? $0.headingAccuracy : nil
        }
        let validLoc = location.flatMap { $0.horizontalAccuracy >= 0 ? $0 : nil }
        let altM: Double? = validLoc.flatMap {
            ($0.verticalAccuracy >= 0 && $0.altitude.isFinite) ? $0.altitude : nil
        }

        writer.appendRow([
            WitnessCSV.fmt(tHost, decimals: 6),
            WitnessCSV.fmtOpt(trueHdg, decimals: 3),
            WitnessCSV.fmtOpt(magHdg, decimals: 3),
            WitnessCSV.fmtOpt(hdgAcc, decimals: 3),
            WitnessCSV.fmtOpt(validLoc?.coordinate.latitude, decimals: 7),
            WitnessCSV.fmtOpt(validLoc?.coordinate.longitude, decimals: 7),
            WitnessCSV.fmtOpt(altM, decimals: 2),
            WitnessCSV.fmtOpt(validLoc?.horizontalAccuracy, decimals: 2),
        ])
    }

    private func maybeUpdateSun(
        location: CLLocation,
        heading: CLHeading?,
        tHost: Double,
        triggeredByHeading: Bool,
        force: Bool = false
    ) {
        let trueHdg: Double? = heading.flatMap {
            ($0.headingAccuracy >= 0 && $0.trueHeading >= 0 && $0.trueHeading.isFinite) ? $0.trueHeading : nil
        }
        let shouldCompute = lock.withLockUnchecked { s -> Bool in
            if force || s.latestSun == nil { return true }
            let elapsed = tHost - s.lastSunComputeHost
            if elapsed >= Self.sunMinIntervalSeconds { return true }
            if triggeredByHeading, elapsed >= Self.sunHeadingMinIntervalSeconds {
                switch (s.lastSunHeadingDeg, trueHdg) {
                case (nil, .some):
                    return true
                case (.some(let prev), .some(let curr)):
                    return Self.angularDeltaDeg(prev, curr) >= Self.sunHeadingDeltaDeg
                default:
                    return false
                }
            }
            return false
        }
        guard shouldCompute else { return }

        let alt = (location.verticalAccuracy >= 0 && location.altitude.isFinite) ? location.altitude : 0.0
        let info = SunPosition.compute(
            date: Date(),
            latitude: location.coordinate.latitude,
            longitude: location.coordinate.longitude,
            altitudeM: alt,
            trueHeadingDeg: trueHdg
        )
        let callback = lock.withLockUnchecked { s -> (@Sendable (SunPositionInfo) -> Void)? in
            s.latestSun = info
            s.lastSunComputeHost = tHost
            s.lastSunHeadingDeg = trueHdg
            s.lastSunLocation = location
            return s.onSunUpdate
        }
        callback?(info)
    }

    // MARK: - Helpers

    private func writers(for generation: UInt64) -> ActiveWriters? {
        lock.withLockUnchecked { s in
            guard let w = s.activeWriters, w.generation == generation else { return nil }
            return w
        }
    }

    private func openWriter(_ url: URL, header: String, append: Bool) -> AsyncTableWriter? {
        do {
            return try AsyncTableWriter(url: url, header: header, append: append, queue: ioQueue)
        } catch {
            AppLogger.error("sensors", "failed to open \(url.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    private func runOnMain(_ work: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private static func isMaterialLocationChange(from previous: CLLocation?, to current: CLLocation) -> Bool {
        guard let previous else { return true }
        if current.distance(from: previous) >= 10.0 { return true }
        if (previous.horizontalAccuracy - current.horizontalAccuracy) >= 5.0 { return true }
        if current.horizontalAccuracy < previous.horizontalAccuracy * 0.5 { return true }
        return false
    }

    /// Maps `UIInterfaceOrientation` to `CLDeviceOrientation` (landscapeLeft/landscapeRight are swapped).
    private static func clDeviceOrientation(for orientation: UIInterfaceOrientation) -> CLDeviceOrientation {
        switch orientation {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        case .unknown: return .portrait
        @unknown default: return .portrait
        }
    }

    /// Computes orientation-aware rear-camera tilt (+up / -down) and horizon roll (+CW / -CCW)
    /// in degrees from CoreMotion's device-frame gravity vector (0/0 = upright level).
    private static func cameraTiltAndRoll(
        gravity g: SIMD3<Double>,
        orientation: UIInterfaceOrientation
    ) -> (tiltDeg: Double, rollDeg: Double) {
        let gRight: Double
        let gUp: Double
        switch orientation {
        case .portraitUpsideDown:
            gRight = -g.x
            gUp = -g.y
        case .landscapeRight:
            // Home indicator on right: portrait top (+Y) is left, portrait right (+X) is up.
            gRight = -g.y
            gUp = g.x
        case .landscapeLeft:
            // Home indicator on left: portrait top (+Y) is right, portrait right (+X) is down.
            gRight = g.y
            gUp = -g.x
        case .portrait, .unknown:
            gRight = g.x
            gUp = g.y
        @unknown default:
            gRight = g.x
            gUp = g.y
        }
        let horiz = hypot(gRight, gUp)
        let tiltDeg = atan2(g.z, horiz) * radToDeg
        let rollDeg = horiz >= 0.05 ? atan2(gRight, -gUp) * radToDeg : 0.0
        return (tiltDeg.isFinite ? tiltDeg : 0.0, rollDeg.isFinite ? rollDeg : 0.0)
    }

    private static func angularDeltaDeg(_ a: Double, _ b: Double) -> Double {
        let diff = abs(a - b).truncatingRemainder(dividingBy: 360.0)
        return diff > 180.0 ? 360.0 - diff : diff
    }

    /// Reads the last valid finite `relative_m` value (column 1) from an existing `height.csv`
    /// (`t,relative_m,pressure_kpa`) so appended post-take scans stay continuous.
    static func lastRelativeAltitude(in heightCSVURL: URL) -> Double {
        guard let handle = try? FileHandle(forReadingFrom: heightCSVURL) else { return 0.0 }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return 0.0 }

        let tailBytes: UInt64 = min(fileSize, 65_536)
        let startOffset = fileSize - tailBytes
        guard (try? handle.seek(toOffset: startOffset)) != nil,
              let data = try? handle.read(upToCount: Int(tailBytes)),
              !data.isEmpty else {
            return 0.0
        }
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(whereSeparator: \.isNewline)
        // If we started mid-file, the first slice may be a truncated line; discard it.
        if startOffset > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        for line in lines.reversed() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count == 3 else { continue }
            guard let t = Double(cols[0].trimmingCharacters(in: .whitespaces)), t.isFinite,
                  let rel = Double(cols[1].trimmingCharacters(in: .whitespaces)), rel.isFinite else {
                continue
            }
            return rel
        }
        return 0.0
    }
}
