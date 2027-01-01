import Foundation
@preconcurrency import ARKit
import AVFoundation
import UIKit
import simd
import os

/// Dedicated TrueDepth `ARFaceTrackingConfiguration` capture engine.
/// Writes `scan/face/{face.csv, face_topology.json, face_vertices.f32, neutral.obj, info.json}`
/// and streams front-camera frames to `LiveFrameHub`.
final class FaceScanEngine: NSObject, ARSessionDelegate, @unchecked Sendable {
    enum FaceScanError: Error, LocalizedError {
        case unsupported
        case notOpen
        case alreadyRecording

        var errorDescription: String? {
            switch self {
            case .unsupported: "TrueDepth face tracking is not supported on this device."
            case .notOpen: "Face tracking session is not open."
            case .alreadyRecording: "A face scan is already recording."
            }
        }
    }

    struct FaceScanResult: Sendable {
        var directory: URL
        var frameCount: Int
        var durationSeconds: Double
        var vertexCount: Int
        var triangleCount: Int
        var hasNeutralOBJ: Bool
        var neutralURL: URL?
        var neutralSource: String
        var worldTrackingEnabled: Bool
        var environmentTexturingEnabled: Bool
        var finalizeFailed: Bool = false
        var writeErrors: [String] = []
    }

    private struct FaceGeometrySnapshot: Sendable {
        let vertices: [SIMD3<Float>]
        let uvs: [SIMD2<Float>]
        let triangleIndices: [Int16]
        let tHost: Double
        let expressionEnergy: Float
    }

    private final class ActiveRun {
        let dir: URL
        let table: AsyncTableWriter
        let verticesWriter: AsyncBinaryWriter
        let startedAt = Date()
        var frameCount = 0
        var vertexCount = 0
        var triangleCount = 0
        var firstTHost: Double?
        var lastTHost: Double?
        var wroteTopology = false
        var neutralURL: URL?
        var neutralSource = "none"
        var neutralTHost: Double?
        var bestNeutral: FaceGeometrySnapshot?
        var writeFailed = false

        init(dir: URL) throws {
            self.dir = dir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.table = try AsyncTableWriter(url: dir.appending(path: "face.csv"), header: ARScanEngine.faceCSVHeader)
            self.verticesWriter = try AsyncBinaryWriter(url: dir.appending(path: "face_vertices.f32"))
        }
    }

    static var isSupported: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return ARFaceTrackingConfiguration.isSupported
        #endif
    }

    private let frameHub: LiveFrameHub
    private let clockSync: ClockSync
    private let queue = DispatchQueue(label: "anomaly.witness.facescan", qos: .userInitiated)
    private let pauseQueue = DispatchQueue(label: "anomaly.witness.facescan.pause", qos: .userInitiated)
    private let session = ARSession()

    private struct SharedState {
        var isOpen = false
        var isRecording = false
        var hasTrackedFace = false
        var orientation: UIInterfaceOrientation = .portrait
        var progress = ScanProgress()
        var worldTrackingEnabled = false
        var environmentTexturingEnabled = false
    }
    private let stateLock = OSAllocatedUnfairLock(initialState: SharedState())

    // Accessed strictly on `queue`.
    private var run: ActiveRun?
    private var latestTracked: FaceGeometrySnapshot?
    private var pendingNeutral: FaceGeometrySnapshot?
    private var lastProgressEmitHost: Double = 0
    private var lastFaceSeenHost: Double = 0
    private var lastStatusNote = ""
    private var activeConfiguration: ARFaceTrackingConfiguration?
    private var openAskedHost: Double = 0
    private var loggedFirstFrame = false

    var onProgress: (@Sendable (ScanProgress) -> Void)?
    var onTrouble: (@Sendable (String) -> Void)?
    var onInterruptionEnded: (@Sendable () -> Void)?

    init(frameHub: LiveFrameHub, clockSync: ClockSync) {
        self.frameHub = frameHub
        self.clockSync = clockSync
        super.init()
    }

    var isOpen: Bool { stateLock.withLock { $0.isOpen } }
    var isRecording: Bool { stateLock.withLock { $0.isRecording } }
    var latestProgress: ScanProgress { stateLock.withLock { $0.progress } }

    func setInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        stateLock.withLock { $0.orientation = orientation }
    }

    func open(
        orientation: UIInterfaceOrientation = .portrait,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) async throws {
        stateLock.withLock { $0.orientation = orientation }
        guard Self.isSupported else {
            throw FaceScanError.unsupported
        }
        if Task.isCancelled || isCancelled() { throw CancellationError() }
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("facescan", "open enter")

        let cfg = ARFaceTrackingConfiguration()
        cfg.isLightEstimationEnabled = true
        cfg.providesAudioData = false
        cfg.maximumNumberOfTrackedFaces = 1

        let worldEnabled = ARFaceTrackingConfiguration.supportsWorldTracking
        if worldEnabled {
            cfg.isWorldTrackingEnabled = true
        }
        var envEnabled = false
        if #available(iOS 27.0, *) {
            cfg.isEnvironmentTexturingEnabled = true
            envEnabled = true
        }

        let finalEnv = envEnabled
        let taskCancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                queue.async { [self] in
                    if taskCancelled.withLock({ $0 }) || isCancelled() {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    latestTracked = nil
                    pendingNeutral = nil
                    lastProgressEmitHost = 0
                    lastFaceSeenHost = 0
                    lastStatusNote = "Center your face"
                    activeConfiguration = cfg
                    openAskedHost = t0
                    loggedFirstFrame = false
                    session.delegate = self
                    session.delegateQueue = queue
                    session.run(cfg, options: [.resetTracking, .removeExistingAnchors])
                    stateLock.withLock { s in
                        s.isOpen = true
                        s.hasTrackedFace = false
                        s.worldTrackingEnabled = worldEnabled
                        s.environmentTexturingEnabled = finalEnv
                        s.progress = ScanProgress(
                            trackingLabel: "Starting",
                            statusNote: "Center your face"
                        )
                    }
                    let ms = Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())
                    AppLogger.info("facescan", "opened in \(ms) ms (world=\(worldEnabled), envTex=\(finalEnv))")
                    cont.resume()
                }
            }
        } onCancel: {
            taskCancelled.withLock { $0 = true }
        }
        if isOpen {
            onProgress?(latestProgress)
        }
    }

    func startRecording(in faceDir: URL) async throws {
        guard isOpen else { throw FaceScanError.notOpen }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard stateLock.withLock({ $0.isOpen }) else {
                    cont.resume(throwing: FaceScanError.notOpen)
                    return
                }
                guard run == nil else {
                    cont.resume(throwing: FaceScanError.alreadyRecording)
                    return
                }
                do {
                    let active = try ActiveRun(dir: faceDir)
                    if let pending = pendingNeutral {
                        let url = faceDir.appending(path: "neutral.obj")
                        if Self.writeNeutralOBJ(pending, to: url) {
                            active.neutralURL = url
                            active.neutralSource = "explicit"
                            active.neutralTHost = pending.tHost
                            active.vertexCount = pending.vertices.count
                            active.triangleCount = pending.triangleIndices.count / 3
                        }
                        pendingNeutral = nil
                    }
                    run = active
                    lastStatusNote = active.neutralURL != nil ? "Neutral captured · Recording" : "Recording face"
                    stateLock.withLock { s in
                        s.isRecording = true
                        s.progress.faceFrameCount = 0
                        s.progress.elapsedSeconds = 0
                        s.progress.statusNote = lastStatusNote
                    }
                    AppLogger.info("facescan", "recording started -> \(faceDir.path)")
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
        if isOpen {
            onProgress?(latestProgress)
        }
    }

    func stopRecording() async -> FaceScanResult? {
        let finished: ActiveRun? = await withCheckedContinuation { cont in
            queue.async { [self] in
                let r = run
                run = nil
                stateLock.withLock { $0.isRecording = false }
                cont.resume(returning: r)
            }
        }
        guard let r = finished else { return nil }
        return await finalizeRun(r)
    }

    private func finalizeRun(_ r: ActiveRun) async -> FaceScanResult {
        await r.table.close()
        await r.verticesWriter.close()

        var writeErrors: [String] = []
        var finalizeFailed = r.writeFailed
        if let err = r.table.lastError {
            writeErrors.append("face.csv: \(err.localizedDescription)")
            finalizeFailed = true
        }
        if let err = r.verticesWriter.lastError {
            writeErrors.append("face_vertices.f32: \(err.localizedDescription)")
            finalizeFailed = true
        }
        if r.writeFailed && writeErrors.isEmpty {
            writeErrors.append("face_vertices.f32: write aborted")
        }

        // If no explicit neutral pose was taken, export the lowest-expression tracked frame.
        if r.neutralURL == nil, let best = r.bestNeutral {
            let url = r.dir.appending(path: "neutral.obj")
            if Self.writeNeutralOBJ(best, to: url) {
                r.neutralURL = url
                r.neutralSource = "auto_lowest_expression"
                r.neutralTHost = best.tHost
            }
        }

        let duration: Double
        if let t0 = r.firstTHost, let t1 = r.lastTHost, t1 >= t0 {
            duration = t1 - t0
        } else {
            duration = 0
        }

        let flags = stateLock.withLock { ($0.worldTrackingEnabled, $0.environmentTexturingEnabled) }
        var files = ["face.csv", "face_vertices.f32"]
        if r.wroteTopology { files.append("face_topology.json") }
        if r.neutralURL != nil { files.append("neutral.obj") }

        var info: [String: Any] = [
            "kind": "face_scan",
            "schema": 1,
            "started_at": SafeJSON.isoString(r.startedAt),
            "completed_at": SafeJSON.isoString(),
            "clock_domain": "host_mach_absolute",
            "seconds": SafeJSON.finite(duration),
            "frames": r.frameCount,
            "vertex_count": r.vertexCount,
            "triangle_count": r.triangleCount,
            "bytes_per_vertex": 12,
            "blendshape_count": ARScanEngine.blendShapeLocations.count,
            "world_tracking_enabled": flags.0,
            "environment_texturing_enabled": flags.1,
            "has_neutral_obj": r.neutralURL != nil,
            "neutral_source": r.neutralSource,
            "files": files,
        ]
        if let t0 = r.firstTHost { info["first_t_host"] = SafeJSON.finite(t0) }
        if let t1 = r.lastTHost { info["last_t_host"] = SafeJSON.finite(t1) }
        if let nt = r.neutralTHost { info["neutral_t_host"] = SafeJSON.finite(nt) }
        if finalizeFailed || !writeErrors.isEmpty {
            info["finalize_failed"] = true
            info["write_errors"] = writeErrors
        }
        do {
            try SafeJSON.writeThrowing(info, to: r.dir.appending(path: "info.json"))
        } catch {
            writeErrors.append("info.json: \(error.localizedDescription)")
            finalizeFailed = true
            AppLogger.error("facescan", "failed to write info.json: \(error.localizedDescription)")
        }

        if finalizeFailed || !writeErrors.isEmpty {
            AppLogger.error("facescan", "face scan write errors (\(r.frameCount) frames): \(writeErrors.joined(separator: "; "))")
        } else {
            AppLogger.info("facescan", "saved \(r.frameCount) frames, neutral=\(r.neutralSource)")
        }
        return FaceScanResult(
            directory: r.dir,
            frameCount: r.frameCount,
            durationSeconds: duration,
            vertexCount: r.vertexCount,
            triangleCount: r.triangleCount,
            hasNeutralOBJ: r.neutralURL != nil,
            neutralURL: r.neutralURL,
            neutralSource: r.neutralSource,
            worldTrackingEnabled: flags.0,
            environmentTexturingEnabled: flags.1,
            finalizeFailed: finalizeFailed,
            writeErrors: writeErrors
        )
    }

    /// Snapshots the currently tracked `ARFaceAnchor` geometry into `neutral.obj` (or stages it until
    /// `startRecording(in:)` begins when no directory is active) and updates `ScanProgress`.
    @discardableResult
    func captureNeutralFace(to faceDir: URL? = nil) -> Bool {
        let hasFace = stateLock.withLock { $0.isOpen && $0.hasTrackedFace }
        queue.async { [self] in
            guard stateLock.withLock({ $0.isOpen }) else { return }
            guard let snap = latestTracked, !snap.vertices.isEmpty else {
                lastStatusNote = "No face tracked for neutral pose"
                let p = stateLock.withLock { s -> ScanProgress in
                    s.hasTrackedFace = false
                    s.progress.statusNote = lastStatusNote
                    return s.progress
                }
                onProgress?(p)
                return
            }

            let targetDir = faceDir ?? run?.dir
            var wrote = false
            if let targetDir {
                let url = targetDir.appending(path: "neutral.obj")
                wrote = Self.writeNeutralOBJ(snap, to: url)
                if wrote, let r = run, r.dir == targetDir {
                    r.neutralURL = url
                    r.neutralSource = "explicit"
                    r.neutralTHost = snap.tHost
                    r.vertexCount = snap.vertices.count
                    r.triangleCount = snap.triangleIndices.count / 3
                }
            } else {
                pendingNeutral = snap
                wrote = true
            }

            let didWrite = wrote
            let note = didWrite ? "Neutral face captured" : "Could not save neutral.obj"
            lastStatusNote = note
            let p = stateLock.withLock { s -> ScanProgress in
                s.progress.vertexCount = snap.vertices.count
                s.progress.triangleCount = snap.triangleIndices.count / 3
                if didWrite { s.progress.keyframeCount = max(1, s.progress.keyframeCount) }
                s.progress.statusNote = note
                return s.progress
            }
            onProgress?(p)
            if didWrite {
                AppLogger.info("facescan", "neutral face captured")
            } else {
                AppLogger.warn("facescan", "could not save neutral.obj")
            }
        }
        return hasFace
    }

    func close() async {
        let t0 = ClockSync.hostTimeNow()
        AppLogger.info("facescan", "close enter")
        let (orphan, wasOpen, wasStarting): (ActiveRun?, Bool, Bool) = await withCheckedContinuation { cont in
            queue.async { [self] in
                let detached = run
                run = nil
                let hadCfg = activeConfiguration != nil
                activeConfiguration = nil
                session.delegate = nil
                session.delegateQueue = nil
                latestTracked = nil
                pendingNeutral = nil
                lastFaceSeenHost = 0
                let hadFirstFrame = loggedFirstFrame
                loggedFirstFrame = false
                let openBefore = stateLock.withLock { s -> Bool in
                    let prev = s.isOpen
                    s.isOpen = false
                    s.isRecording = false
                    s.hasTrackedFace = false
                    s.progress.seesFace = false
                    return prev
                }
                cont.resume(returning: (detached, openBefore || hadCfg, openBefore && !hadFirstFrame))
            }
        }
        // Pause OFF `session.delegateQueue` (`queue`) to avoid self-deadlock on callback drain.
        let arSession = self.session
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if wasOpen { ARKitHandoffGate.beginPause(wasStarting: wasStarting) }
            pauseQueue.async {
                arSession.pause()
                cont.resume()
            }
        }
        frameHub.clearAll()
        if let orphan {
            _ = await finalizeRun(orphan)
        }
        AppLogger.info("facescan", "closed in \(Int(((ClockSync.hostTimeNow() - t0) * 1000).rounded())) ms (wasOpen=\(wasOpen))")
    }

    // MARK: - ARSessionDelegate

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard stateLock.withLock({ $0.isOpen }) else { return }
        let tHost = clockSync.observeARFrameTimestamp(frame.timestamp)
        let rawOrientation = stateLock.withLock { $0.orientation }
        let orientation: UIInterfaceOrientation = rawOrientation == .unknown ? .portrait : rawOrientation
        let backRot = TurnMath.backRotation(interfaceOrientation: orientation)
        // Use ARKit's displayTransform so front-camera rotation and mirroring match the actual
        // ARFaceTrackingConfiguration buffer (including pre-mirrored or square-sensor frames).
        let displayTransform: CGAffineTransform
        if #available(iOS 27.0, *), ShippedAPI.viewRotationAngle {
            displayTransform = frame.displayTransform(
                viewRotationAngle: CGFloat(backRot),
                viewportSize: CGSize(width: 100, height: 100)
            )
        } else {
            displayTransform = frame.displayTransform(
                for: orientation,
                viewportSize: CGSize(width: 100, height: 100)
            )
        }
        let display = TurnMath.displayOrientation(from: displayTransform)
            ?? (rotationDeg: TurnMath.frontRotation(fromBack: backRot), isMirrored: true)
        if !loggedFirstFrame {
            loggedFirstFrame = true
            let ms = openAskedHost > 0 ? Int(((ClockSync.hostTimeNow() - openAskedHost) * 1000).rounded()) : 0
            AppLogger.info(
                "facescan",
                "first frame in \(ms) ms (rot=\(display.rotationDeg), mirror=\(display.isMirrored), t=[\(String(format: "%.2f,%.2f,%.2f,%.2f", displayTransform.a, displayTransform.b, displayTransform.c, displayTransform.d))])"
            )
        }
        let color = ColorDescriptor.inspect(pixelBuffer: frame.capturedImage)
        frameHub.pushPrimary(
            frame.capturedImage,
            color: color,
            tHost: tHost,
            isFront: true,
            sensorRotationDeg: display.rotationDeg,
            isMirrored: display.isMirrored
        )

        let trackedAnchor = frame.anchors.lazy.compactMap { $0 as? ARFaceAnchor }.first { $0.isTracked }
        if let anchor = trackedAnchor {
            lastFaceSeenHost = tHost
            let geom = anchor.geometry
            var energy: Float = 0
            for loc in ARScanEngine.blendShapeLocations {
                let v = anchor.blendShapes[loc]?.floatValue ?? 0
                if v.isFinite { energy += abs(v) }
            }
            let snap = FaceGeometrySnapshot(
                vertices: geom.vertices,
                uvs: geom.textureCoordinates,
                triangleIndices: geom.triangleIndices,
                tHost: tHost,
                expressionEnergy: energy
            )
            latestTracked = snap
            let hasVerts = !snap.vertices.isEmpty
            stateLock.withLock { $0.hasTrackedFace = hasVerts }

            if let r = run, !r.writeFailed {
                if let err = r.table.lastError ?? r.verticesWriter.lastError {
                    r.writeFailed = true
                    AppLogger.error("facescan", "write error during recording: \(err.localizedDescription)")
                    onTrouble?("Face scan write failed: \(err.localizedDescription)")
                } else {
                    if !r.wroteTopology {
                        ARScanEngine.writeFaceTopology(geom, to: r.dir.appending(path: "face_topology.json"))
                        r.wroteTopology = true
                        r.vertexCount = geom.vertices.count
                        r.triangleCount = geom.triangleCount
                    }
                    let row = ARScanEngine.faceCSVRow(index: r.frameCount, tHost: tHost, anchor: anchor)
                    if r.table.appendRawRow(row) {
                        let packed = ARScanEngine.packFaceVertices(geom.vertices)
                        if r.verticesWriter.append(packed) {
                            if r.firstTHost == nil { r.firstTHost = tHost }
                            r.lastTHost = tHost
                            r.frameCount += 1
                        } else {
                            r.writeFailed = true
                            let detail = r.verticesWriter.lastError?.localizedDescription ?? "could not write vertices"
                            AppLogger.error("facescan", "vertex append failed: \(detail)")
                            onTrouble?("Face scan write failed: \(detail)")
                        }
                    } else if let err = r.table.lastError {
                        r.writeFailed = true
                        AppLogger.error("facescan", "table append failed: \(err.localizedDescription)")
                        onTrouble?("Face scan write failed: \(err.localizedDescription)")
                    }
                    if r.bestNeutral.map({ energy < $0.expressionEnergy }) ?? true {
                        r.bestNeutral = snap
                    }
                }
            }
        } else if tHost - lastFaceSeenHost > 0.5 {
            latestTracked = nil
            stateLock.withLock { $0.hasTrackedFace = false }
        }

        if tHost - lastProgressEmitHost >= 0.1 {
            lastProgressEmitHost = tHost
            let sees = trackedAnchor != nil || (lastFaceSeenHost > 0 && tHost - lastFaceSeenHost < 0.5)
            let light = frame.lightEstimate
            let trackingLabel: String = switch frame.camera.trackingState {
            case .normal: sees ? "Tracking face" : "No face"
            case .notAvailable: "Starting"
            case .limited(.excessiveMotion): "Hold still"
            case .limited(.insufficientFeatures): "More light"
            case .limited: "Initializing"
            }
            let elapsed: Double = run.flatMap { r in r.firstTHost.map { max(0, tHost - $0) } } ?? 0
            let vCount = latestTracked?.vertices.count ?? run?.vertexCount ?? 0
            let tCount = (latestTracked?.triangleIndices.count ?? 0) / 3
            let fCount = run?.frameCount ?? 0
            let hasNeutral = (run?.neutralURL != nil) || (pendingNeutral != nil)

            let progress = stateLock.withLock { s -> ScanProgress in
                s.progress.seesFace = sees
                s.progress.faceFrameCount = fCount
                s.progress.vertexCount = vCount
                s.progress.triangleCount = tCount > 0 ? tCount : (run?.triangleCount ?? 0)
                s.progress.keyframeCount = hasNeutral ? 1 : 0
                s.progress.elapsedSeconds = elapsed
                s.progress.trackingLabel = trackingLabel
                s.progress.cameraGrainIntensity = frame.cameraGrainIntensity
                s.progress.ambientLumens = Double(light?.ambientIntensity ?? 1000)
                s.progress.ambientKelvin = Double(light?.ambientColorTemperature ?? 5600)
                s.progress.statusNote = sees ? lastStatusNote : "Center your face in frame"
                return s.progress
            }
            onProgress?(progress)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        guard stateLock.withLock({ $0.isOpen }) else { return }
        AppLogger.error("facescan", "ARSession failed: \(error.localizedDescription)")
        latestTracked = nil
        lastFaceSeenHost = 0
        lastStatusNote = "Face tracking stopped"
        let p = stateLock.withLock { s -> ScanProgress in
            s.isOpen = false
            s.hasTrackedFace = false
            s.progress.seesFace = false
            s.progress.trackingLabel = "Stopped"
            s.progress.statusNote = lastStatusNote
            return s.progress
        }
        onProgress?(p)
        onTrouble?("Face tracking stopped: \(error.localizedDescription)")
    }

    func sessionWasInterrupted(_ session: ARSession) {
        guard stateLock.withLock({ $0.isOpen }) else { return }
        AppLogger.warn("facescan", "ARSession interrupted")
        latestTracked = nil
        lastFaceSeenHost = 0
        lastStatusNote = "Face tracking interrupted"
        let p = stateLock.withLock { s -> ScanProgress in
            s.hasTrackedFace = false
            s.progress.seesFace = false
            s.progress.trackingLabel = "Interrupted"
            s.progress.statusNote = lastStatusNote
            return s.progress
        }
        onProgress?(p)
        onTrouble?("Face tracking interrupted")
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        guard stateLock.withLock({ $0.isOpen }) else { return }
        AppLogger.info("facescan", "ARSession interruption ended")
        if let cfg = activeConfiguration {
            let options: ARSession.RunOptions = run == nil ? [.resetTracking, .removeExistingAnchors] : []
            session.run(cfg, options: options)
        }
        lastStatusNote = run != nil ? "Recording face" : "Center your face"
        let p = stateLock.withLock { s -> ScanProgress in
            s.progress.trackingLabel = "Starting"
            s.progress.statusNote = lastStatusNote
            return s.progress
        }
        onProgress?(p)
        onInterruptionEnded?()
    }

    // MARK: - OBJ Writer (with UVs, smooth normals, guaranteed trailing newline)

    private static func writeNeutralOBJ(_ snap: FaceGeometrySnapshot, to url: URL) -> Bool {
        let verts = snap.vertices
        let uvs = snap.uvs
        let tris = snap.triangleIndices
        guard !verts.isEmpty else { return false }

        // Compute smooth area-weighted vertex normals in face-local metres (Y-up, +Z toward camera).
        var normals = [SIMD3<Float>](repeating: .zero, count: verts.count)
        let triCount = tris.count / 3
        for t in 0..<triCount {
            let i0 = Int(tris[t * 3])
            let i1 = Int(tris[t * 3 + 1])
            let i2 = Int(tris[t * 3 + 2])
            guard i0 >= 0, i1 >= 0, i2 >= 0, i0 < verts.count, i1 < verts.count, i2 < verts.count else { continue }
            let n = simd_cross(verts[i1] - verts[i0], verts[i2] - verts[i0])
            normals[i0] += n
            normals[i1] += n
            normals[i2] += n
        }

        let hasUV = uvs.count == verts.count
        var text = "# Witness v2 neutral ARFaceAnchor mesh (metres, Y-up, face-local)\n"
        text.reserveCapacity(verts.count * 96 + triCount * 32)

        for v in verts {
            text.append("v \(WitnessCSV.fmt(v.x, decimals: 6)) \(WitnessCSV.fmt(v.y, decimals: 6)) \(WitnessCSV.fmt(v.z, decimals: 6))\n")
        }
        if hasUV {
            for uv in uvs {
                text.append("vt \(WitnessCSV.fmt(uv.x, decimals: 6)) \(WitnessCSV.fmt(1.0 - uv.y, decimals: 6))\n")
            }
        }
        for rawN in normals {
            let len = simd_length(rawN)
            let n = len > 1e-8 ? rawN / len : SIMD3<Float>(0, 0, 1)
            text.append("vn \(WitnessCSV.fmt(n.x, decimals: 5)) \(WitnessCSV.fmt(n.y, decimals: 5)) \(WitnessCSV.fmt(n.z, decimals: 5))\n")
        }
        for t in 0..<triCount {
            let i0 = Int(tris[t * 3]) + 1
            let i1 = Int(tris[t * 3 + 1]) + 1
            let i2 = Int(tris[t * 3 + 2]) + 1
            guard i0 >= 1, i1 >= 1, i2 >= 1, i0 <= verts.count, i1 <= verts.count, i2 <= verts.count else { continue }
            if hasUV {
                text.append("f \(i0)/\(i0)/\(i0) \(i1)/\(i1)/\(i1) \(i2)/\(i2)/\(i2)\n")
            } else {
                text.append("f \(i0)//\(i0) \(i1)//\(i1) \(i2)//\(i2)\n")
            }
        }
        if !text.hasSuffix("\n") { text.append("\n") }

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url, options: .atomic)
            return true
        } catch {
            AppLogger.error("facescan", "failed to write neutral.obj: \(error.localizedDescription)")
            return false
        }
    }
}
