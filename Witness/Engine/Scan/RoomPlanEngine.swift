import Foundation
import ARKit
import RoomPlan
import UIKit
import simd
import os

/// Wraps Apple's `RoomCaptureView` and `RoomCaptureSession`, exporting `room.usdz` (`.mesh`),
/// `room_parametric.usdz` (`.parametric`), and `room.json` (encoded `CapturedRoom` + summary counts).
@MainActor
final class RoomPlanEngine {
    static var isSupported: Bool {
        RoomCaptureSession.isSupported
    }

    private(set) var view: RoomCaptureView?
    private(set) var snapshot = RoomPlanSnapshot()

    var onSnapshot: ((RoomPlanSnapshot) -> Void)?
    var onCompleted: ((URL?) -> Void)?

    private var roomPlanDir: URL?
    private var proxy: DelegateProxy?
    private var exportTask: Task<Void, Never>?
    private var fallbackTask: Task<Void, Never>?
    private var isARSessionRunning = false
    private var didRunSession = false
    private var isFinishing = false
    private var isCancelled = false
    private var didStartExport = false
    private var didEmitCompletion = false
    private var generation: UInt64 = 0

    func prepare(roomPlanDir: URL) -> RoomCaptureView? {
        stopCaptureView()
        exportTask?.cancel()
        exportTask = nil
        fallbackTask?.cancel()
        fallbackTask = nil

        generation &+= 1
        let gen = generation
        self.roomPlanDir = roomPlanDir
        self.didRunSession = false
        self.isFinishing = false
        self.isCancelled = false
        self.didStartExport = false
        self.didEmitCompletion = false

        guard RoomCaptureSession.isSupported else {
            snapshot = RoomPlanSnapshot(
                stage: .unsupported,
                errorMessage: "RoomPlan requires an iPhone with LiDAR."
            )
            emitSnapshot()
            return nil
        }

        do {
            try FileManager.default.createDirectory(at: roomPlanDir, withIntermediateDirectories: true)
        } catch {
            snapshot = RoomPlanSnapshot(stage: .failed, errorMessage: error.localizedDescription)
            emitSnapshot()
            return nil
        }

        let captureView = RoomCaptureView(frame: .zero)
        let delegateProxy = DelegateProxy(owner: self, generation: gen)
        delegateProxy.setShouldPresent(true)
        captureView.delegate = delegateProxy
        captureView.captureSession.delegate = delegateProxy

        self.proxy = delegateProxy
        self.view = captureView
        return captureView
    }

    func run() {
        guard let captureView = view, let roomPlanDir, !isCancelled, !isARSessionRunning,
              !isFinishing, !didStartExport, !didEmitCompletion else { return }

        var config = RoomCaptureSession.Configuration()
        config.isCoachingEnabled = true
        isARSessionRunning = true
        didRunSession = true
        captureView.captureSession.run(configuration: config)

        snapshot = RoomPlanSnapshot(stage: .scanning)
        emitSnapshot()
        AppLogger.info("roomplan", "RoomCaptureSession started -> \(roomPlanDir.path)")
    }

    func releaseCaptureView() {
        stopCaptureView()
    }

    func finish() {
        guard !isCancelled, !isFinishing, !didEmitCompletion, snapshot.stage == .scanning, let view else { return }
        isFinishing = true
        let gen = generation
        proxy?.setShouldPresent(true)
        snapshot.stage = .processing
        snapshot.errorMessage = nil
        emitSnapshot()
        if isARSessionRunning {
            let wasStarting = view.captureSession.arSession.currentFrame == nil
            isARSessionRunning = false
            ARKitHandoffGate.beginPause(wasStarting: wasStarting)
        }
        view.captureSession.stop(pauseARSession: true)
        AppLogger.info("roomplan", "RoomCaptureSession stop requested for processing")
        // Watchdog in case `captureSession(_:didEndWith:error:)` never fires (e.g. stopped mid-startup).
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, let self, !self.isCancelled,
                  self.generation == gen, self.isFinishing, !self.didStartExport, !self.didEmitCompletion else { return }
            let err = NSError(
                domain: "anomaly.witness.roomplan",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "RoomPlan did not finish stopping in time."]
            )
            self.handleFailure(err, generation: gen)
        }
    }

    func cancel() {
        isCancelled = true
        isFinishing = false
        generation &+= 1
        fallbackTask?.cancel()
        fallbackTask = nil
        exportTask?.cancel()
        exportTask = nil
        stopCaptureView()
        snapshot = RoomPlanSnapshot(stage: .idle)
        emitSnapshot()
        AppLogger.info("roomplan", "RoomPlanEngine cancelled")
    }

    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("roomplan", "close enter")
        // Invalidate generation and free the camera/RoomCaptureView immediately before awaiting export.
        isCancelled = true
        isFinishing = false
        generation &+= 1
        fallbackTask?.cancel()
        fallbackTask = nil
        let hadView = stopCaptureView()
        if let task = exportTask {
            exportTask = nil
            task.cancel()
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let done = OSAllocatedUnfairLock(initialState: false)
                let finish: @Sendable (Bool) -> Void = { timedOut in
                    let should = done.withLock { f -> Bool in
                        if f { return false }
                        f = true
                        return true
                    }
                    guard should else { return }
                    if timedOut {
                        AppLogger.warn("roomplan", "close() timed out waiting for USDZ export cancel after 1.5s")
                    }
                    cont.resume()
                }
                let timer = DispatchWorkItem { finish(true) }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.5, execute: timer)
                Task {
                    _ = await task.result
                    timer.cancel()
                    finish(false)
                }
            }
        }
        AppLogger.info("roomplan", "RoomPlanEngine closed in \(Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())) ms (hadView=\(hadView))")
    }

    /// Computes total floor area (m²) via polygon-corner shoelace (3D-plane-invariant) or `dimensions.x * dimensions.y`,
    /// and ceiling height (m) as the maximum wall `dimensions.y`.
    nonisolated static func computeMetrics(for room: CapturedRoom) -> (floorAreaM2: Double, ceilingHeightM: Double) {
        var floorArea = 0.0
        for floor in room.floors {
            let corners = floor.polygonCorners
            if corners.count >= 3 {
                let area = polygonArea(corners)
                if area.isFinite, area > 0 {
                    floorArea += area
                    continue
                }
            }
            let dx = Double(max(0, floor.dimensions.x))
            let dy = Double(max(0, floor.dimensions.y))
            let dz = Double(max(0, floor.dimensions.z))
            let rect = dy > 0 ? dx * dy : dx * dz
            if rect.isFinite { floorArea += rect }
        }

        let ceiling = room.walls
            .map { Double($0.dimensions.y) }
            .filter { $0.isFinite && $0 > 0 }
            .max() ?? 0.0

        return (SafeJSON.finite(floorArea), SafeJSON.finite(ceiling))
    }

    /// Exact planar polygon area (reduces to the 2D shoelace formula in XY, XZ, or any tilted plane).
    nonisolated static func polygonArea(_ corners: [simd_float3]) -> Double {
        guard corners.count >= 3 else { return 0 }
        let origin = SIMD3<Double>(Double(corners[0].x), Double(corners[0].y), Double(corners[0].z))
        var crossSum = SIMD3<Double>.zero
        for i in 1..<(corners.count - 1) {
            let a = SIMD3<Double>(Double(corners[i].x), Double(corners[i].y), Double(corners[i].z)) - origin
            let b = SIMD3<Double>(Double(corners[i + 1].x), Double(corners[i + 1].y), Double(corners[i + 1].z)) - origin
            crossSum += simd_cross(a, b)
        }
        let area = 0.5 * simd_length(crossSum)
        return area.isFinite ? area : 0
    }

    // MARK: - Delegate Event Handlers

    private func handleLiveUpdate(_ room: CapturedRoom, generation gen: UInt64) {
        guard !isCancelled, generation == gen, !didStartExport, !didEmitCompletion else { return }
        applyCounts(from: room)
        emitSnapshot()
    }

    private func handleSessionEnded(data: CapturedRoomData, error: Error?, generation gen: UInt64) {
        guard !isCancelled, generation == gen, !didEmitCompletion else { return }
        if let error {
            handleFailure(error, generation: gen)
            return
        }
        guard isFinishing else {
            fallbackTask?.cancel()
            fallbackTask = nil
            stopCaptureView()
            snapshot.stage = .idle
            emitSnapshot()
            emitCompletion(nil, generation: gen)
            return
        }
        // RoomCaptureView normally calls `captureView(didPresent:error:)`. Only fall back to `RoomBuilder`
        // after 4s if the view is detached or `shouldPresent` was never invoked; while the view stays
        // attached and actively processing, wait up to a 60s watchdog to avoid duplicate reconstruction.
        fallbackTask?.cancel()
        fallbackTask = Task { [weak self] in
            let pollStepNs: UInt64 = 1_000_000_000
            let detachedGraceSeconds = 4
            let attachedWatchdogSeconds = 60
            var waitedSeconds = 0
            while true {
                try? await Task.sleep(nanoseconds: pollStepNs)
                waitedSeconds += 1
                guard !Task.isCancelled, let self, !self.isCancelled,
                      self.generation == gen, !self.didStartExport, !self.didEmitCompletion else { return }
                let isAttached = self.view?.window != nil
                let viewStartedProcessing = self.proxy?.didRequestPresent ?? false
                if (!isAttached || !viewStartedProcessing) && waitedSeconds >= detachedGraceSeconds {
                    break
                }
                if waitedSeconds >= attachedWatchdogSeconds {
                    AppLogger.warn("roomplan", "RoomCaptureView post-processing exceeded \(attachedWatchdogSeconds)s; running RoomBuilder fallback")
                    break
                }
            }
            guard !Task.isCancelled, let self, !self.isCancelled,
                  self.generation == gen, !self.didStartExport, !self.didEmitCompletion else { return }
            do {
                let builder = RoomBuilder(options: [.beautifyObjects])
                let room = try await builder.capturedRoom(from: data)
                guard !Task.isCancelled, !self.isCancelled,
                      self.generation == gen, !self.didStartExport, !self.didEmitCompletion else { return }
                self.exportRoom(room, generation: gen)
            } catch {
                guard !Task.isCancelled else { return }
                self.handleFailure(error, generation: gen)
            }
        }
    }

    private func handleProcessedRoom(_ room: CapturedRoom, error: Error?, generation gen: UInt64) {
        guard !isCancelled, generation == gen, !didEmitCompletion else { return }
        fallbackTask?.cancel()
        fallbackTask = nil
        if let error {
            handleFailure(error, generation: gen)
            return
        }
        exportRoom(room, generation: gen)
    }

    private func handleFailure(_ error: Error, generation gen: UInt64) {
        guard !isCancelled, generation == gen, !didStartExport, !didEmitCompletion else { return }
        AppLogger.error("roomplan", "RoomPlan failed: \(error.localizedDescription)")
        isFinishing = false
        fallbackTask?.cancel()
        fallbackTask = nil
        stopCaptureView()
        snapshot.stage = .failed
        snapshot.errorMessage = error.localizedDescription
        emitSnapshot()
        emitCompletion(nil, generation: gen)
    }

    private func exportRoom(_ room: CapturedRoom, generation gen: UInt64) {
        guard !didStartExport, !didEmitCompletion, !isCancelled, generation == gen, let dir = roomPlanDir else { return }
        didStartExport = true
        applyCounts(from: room)
        snapshot.stage = .processing
        emitSnapshot()

        let metrics = Self.computeMetrics(for: room)
        exportTask = Task.detached(priority: .userInitiated) { [weak self] in
            let meshURL = dir.appending(path: "room.usdz")
            let parametricURL = dir.appending(path: "room_parametric.usdz")
            let jsonURL = dir.appending(path: "room.json")

            var dirError: Error?
            var meshError: Error?
            var parametricError: Error?
            var jsonError: Error?
            var wroteMesh = false
            var wroteParametric = false

            guard !Task.isCancelled else { return }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                dirError = error
            }

            if dirError == nil {
                guard !Task.isCancelled else { return }
                try? FileManager.default.removeItem(at: meshURL)
                try? FileManager.default.removeItem(at: parametricURL)
                try? FileManager.default.removeItem(at: jsonURL)

                guard !Task.isCancelled else { return }
                do {
                    try room.export(to: meshURL, exportOptions: .mesh)
                    wroteMesh = FileManager.default.fileExists(atPath: meshURL.path)
                } catch {
                    meshError = error
                    AppLogger.warn("roomplan", "mesh USDZ export failed: \(error.localizedDescription)")
                }

                guard !Task.isCancelled else { return }
                do {
                    try room.export(to: parametricURL, exportOptions: .parametric)
                    wroteParametric = FileManager.default.fileExists(atPath: parametricURL.path)
                } catch {
                    parametricError = error
                    AppLogger.warn("roomplan", "parametric USDZ export failed: \(error.localizedDescription)")
                }

                guard !Task.isCancelled else { return }
                var payload: [String: Any] = [
                    "kind": "roomplan",
                    "schema": 1,
                    "created_at": SafeJSON.isoString(),
                    "summary": [
                        "walls": room.walls.count,
                        "doors": room.doors.count,
                        "windows": room.windows.count,
                        "objects": room.objects.count,
                        "floors": room.floors.count,
                        "floor_area_m2": metrics.floorAreaM2,
                        "ceiling_height_m": metrics.ceilingHeightM,
                    ],
                    "files": [
                        "mesh_usdz": wroteMesh ? "room.usdz" : "",
                        "parametric_usdz": wroteParametric ? "room_parametric.usdz" : "",
                    ],
                ]
                if let encodedRoom = SafeJSON.dictionary(from: room) {
                    payload["captured_room"] = encodedRoom
                }
                guard !Task.isCancelled else { return }
                do {
                    try SafeJSON.writeThrowing(payload, to: jsonURL)
                } catch {
                    jsonError = error
                    AppLogger.error("roomplan", "room.json write failed: \(error.localizedDescription)")
                }
            }

            guard !Task.isCancelled else { return }
            let modelURL: URL? = wroteMesh ? meshURL : (wroteParametric ? parametricURL : nil)
            let finalError: Error? = dirError ?? jsonError ?? (modelURL == nil ? (meshError ?? parametricError) : nil)
            let finalURL: URL? = finalError == nil ? modelURL : nil
            let usedParametricFallback = !wroteMesh && wroteParametric && finalURL != nil

            await MainActor.run { [weak self] in
                guard let self, self.generation == gen else { return }
                self.exportTask = nil
                guard !self.isCancelled, !self.didEmitCompletion else { return }
                if let finalURL {
                    self.snapshot.stage = .completed
                    self.snapshot.outputURL = finalURL
                    self.snapshot.errorMessage = usedParametricFallback
                        ? "Mesh USDZ export failed; saved parametric USDZ instead."
                        : nil
                    AppLogger.info(
                        "roomplan",
                        "exported \(finalURL.lastPathComponent) (\(room.walls.count) walls, \(String(format: "%.1f", metrics.floorAreaM2)) m²)"
                    )
                } else {
                    self.snapshot.stage = .failed
                    self.snapshot.outputURL = nil
                    self.snapshot.errorMessage = finalError?.localizedDescription ?? "Failed to export RoomPlan USDZ."
                    AppLogger.error("roomplan", "export failed: \(self.snapshot.errorMessage ?? "")")
                }
                self.emitSnapshot()
                self.emitCompletion(finalURL, generation: gen)
            }
        }
    }

    private func applyCounts(from room: CapturedRoom) {
        let metrics = Self.computeMetrics(for: room)
        snapshot.wallCount = room.walls.count
        snapshot.doorCount = room.doors.count
        snapshot.windowCount = room.windows.count
        snapshot.objectCount = room.objects.count
        snapshot.floorAreaM2 = metrics.floorAreaM2
        snapshot.ceilingHeightM = metrics.ceilingHeightM
    }

    @discardableResult
    private func stopCaptureView() -> Bool {
        proxy?.setShouldPresent(false)
        var hadView = false
        if let v = view {
            hadView = true
            v.delegate = nil
            if let s = v.captureSession {
                s.delegate = nil
                if didRunSession {
                    let wasStarting = isARSessionRunning && s.arSession.currentFrame == nil
                    isARSessionRunning = false
                    ARKitHandoffGate.beginPause(wasStarting: wasStarting)
                    s.stop(pauseARSession: true)
                    s.arSession.pause()
                }
            }
            v.removeFromSuperview()
        }
        isARSessionRunning = false
        view = nil
        proxy = nil
        return hadView
    }

    private func emitSnapshot() {
        onSnapshot?(snapshot)
    }

    private func emitCompletion(_ url: URL?, generation gen: UInt64) {
        guard !didEmitCompletion, !isCancelled, generation == gen else { return }
        didEmitCompletion = true
        onCompleted?(url)
    }

    // MARK: - NSCoding-Compliant Delegate Proxy

    @objc(WitnessRoomPlanDelegateProxy)
    private final class DelegateProxy: NSObject, RoomCaptureViewDelegate, RoomCaptureSessionDelegate, @unchecked Sendable {
        private weak var owner: RoomPlanEngine?
        private let generation: UInt64
        private let presentLock = OSAllocatedUnfairLock(initialState: false)
        private let didRequestPresentLock = OSAllocatedUnfairLock(initialState: false)

        var didRequestPresent: Bool {
            didRequestPresentLock.withLock { $0 }
        }

        init(owner: RoomPlanEngine, generation: UInt64) {
            self.owner = owner
            self.generation = generation
            super.init()
        }

        required init?(coder: NSCoder) {
            self.owner = nil
            self.generation = 0
            super.init()
        }

        func encode(with coder: NSCoder) {
            // Transient runtime delegate; no persistent state to encode.
        }

        func setShouldPresent(_ value: Bool) {
            presentLock.withLock { $0 = value }
        }

        func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: (any Error)?) -> Bool {
            if let error {
                let gen = generation
                Task { @MainActor [weak owner] in
                    owner?.handleFailure(error, generation: gen)
                }
                return false
            }
            let allow = presentLock.withLock { $0 }
            if allow {
                didRequestPresentLock.withLock { $0 = true }
            }
            return allow
        }

        func captureView(didPresent processedResult: CapturedRoom, error: (any Error)?) {
            let gen = generation
            Task { @MainActor [weak owner] in
                owner?.handleProcessedRoom(processedResult, error: error, generation: gen)
            }
        }

        func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
            let gen = generation
            Task { @MainActor [weak owner] in
                owner?.handleLiveUpdate(room, generation: gen)
            }
        }

        func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: (any Error)?) {
            let gen = generation
            Task { @MainActor [weak owner] in
                owner?.handleSessionEnded(data: data, error: error, generation: gen)
            }
        }
    }
}
