import Foundation
import CoreVideo
import CoreGraphics
import CoreML
import ImageIO
import VideoToolbox
import Vision
import os

/// Non-blocking face-position and stillness detector for the front camera.
/// Downscales into a reusable aspect-preserving `420v` IOSurface-backed `CVPixelBufferPool` (long edge <= 640) on a dedicated
/// `analysisQueue` (releasing the camera buffer before Vision runs) and gates concurrency with an
/// atomic `OSAllocatedUnfairLock` busy flag so the capture queue is never blocked.
final class FaceStillnessMonitor: @unchecked Sendable {
    struct Reading: Equatable, Sendable {
        /// Largest detected face in top-left normalized coordinates `(0...1)`, or `nil`.
        var faceRect: CGRect?
        /// Seconds the face has remained within the stillness window.
        var stillSeconds: Double
    }

    private final class BufferBox: @unchecked Sendable {
        let buffer: CVPixelBuffer
        init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
    }

    private struct State {
        var busy = false
        var generation: UInt64 = 0
        var anchor: (face: CGRect, since: Double)?
        var lastSeenHost: Double = 0
        var loggedError = false
    }

    private static let maxScaledEdge = 640

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let analysisQueue = DispatchQueue(label: "anomaly.witness.face-stillness", qos: .userInitiated)

    // Accessed strictly on `analysisQueue` (and `deinit` after all references are gone).
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var transferSession: VTPixelTransferSession?

    init() {}

    deinit {
        if let transferSession {
            VTPixelTransferSessionInvalidate(transferSession)
        }
        if let pixelBufferPool {
            CVPixelBufferPoolFlush(pixelBufferPool, .excessBuffers)
        }
    }

    /// Schedules a face-stillness pass if idle; returns immediately without blocking when busy.
    func analyze(
        _ pixelBuffer: CVPixelBuffer,
        at tHost: Double,
        rotationDeg: Int,
        completion: @escaping @Sendable (Reading) -> Void
    ) {
        guard tHost.isFinite else { return }
        let generation: UInt64? = state.withLock { s in
            guard !s.busy else { return nil }
            s.busy = true
            return s.generation
        }
        guard let generation else { return }

        let sourceBox = BufferBox(pixelBuffer)
        let orientation = Self.cgOrientation(forClockwiseDegrees: rotationDeg)

        analysisQueue.async { [weak self] in
            guard let self else { return }
            guard let scaled = self.downscaleOnQueue(sourceBox.buffer) else {
                self.state.withLock { $0.busy = false }
                return
            }
            // Only capture `scaledBox` so the caller's camera `CVPixelBuffer` is released immediately.
            let scaledBox = BufferBox(scaled)
            Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let observations = await self.detectFaces(in: scaledBox.buffer, orientation: orientation)
                let reading = self.finishAnalysis(observations: observations, at: tHost, generation: generation)
                if let reading {
                    completion(reading)
                }
            }
        }
    }

    /// Clears the stillness anchor without blocking on any in-flight Vision request.
    func reset() {
        state.withLock { s in
            s.generation &+= 1
            s.anchor = nil
            s.lastSeenHost = 0
        }
    }

    private func downscaleOnQueue(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        guard srcW > 0, srcH > 0 else { return nil }

        let scale = min(1.0, Double(Self.maxScaledEdge) / Double(max(srcW, srcH)))
        func roundEven(_ value: Double) -> Int {
            let r = max(2, Int(value.rounded()))
            return (r & 1) == 0 ? r : r + 1
        }
        let targetW = roundEven(Double(srcW) * scale)
        let targetH = roundEven(Double(srcH) * scale)

        if transferSession == nil {
            var session: VTPixelTransferSession?
            guard VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session) == noErr,
                  let session else {
                return nil
            }
            VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Normal)
            transferSession = session
        }
        if pixelBufferPool == nil || poolWidth != targetW || poolHeight != targetH {
            if let oldPool = pixelBufferPool {
                CVPixelBufferPoolFlush(oldPool, .excessBuffers)
            }
            pixelBufferPool = nil
            poolWidth = 0
            poolHeight = 0

            let poolAttrs: [String: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey as String: 2,
            ]
            let bufferAttrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: targetW,
                kCVPixelBufferHeightKey as String: targetH,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ]
            var pool: CVPixelBufferPool?
            guard CVPixelBufferPoolCreate(
                kCFAllocatorDefault,
                poolAttrs as CFDictionary,
                bufferAttrs as CFDictionary,
                &pool
            ) == kCVReturnSuccess, let pool else {
                return nil
            }
            pixelBufferPool = pool
            poolWidth = targetW
            poolHeight = targetH
        }
        guard let transferSession, let pixelBufferPool else { return nil }

        var dest: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pixelBufferPool, &dest) == kCVReturnSuccess,
              let dest else {
            return nil
        }
        guard VTPixelTransferSessionTransferImage(transferSession, from: source, to: dest) == noErr else {
            return nil
        }
        return dest
    }

    #if targetEnvironment(simulator)
    /// Goes through the protocol rather than the concrete request type: the iOS 26 simulator's Vision
    /// does not export the concrete accessors, and a direct reference stops the app loading there.
    private static func preferCPU<R: VisionRequest>(_ request: inout R) {
        let cpu = request.supportedComputeStageDevices[.main]?.first(where: {
            if case .cpu = $0 { return true }
            return false
        })
        if let cpu { request.setComputeDevice(cpu, for: .main) }
    }
    #endif

    private func detectFaces(
        in pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation
    ) async -> [FaceObservation] {
        var request = DetectFaceRectanglesRequest()
        #if targetEnvironment(simulator)
        Self.preferCPU(&request)
        #endif
        do {
            return try await request.perform(on: pixelBuffer, orientation: orientation)
        } catch {
            let shouldLog = state.withLock { s -> Bool in
                if s.loggedError { return false }
                s.loggedError = true
                return true
            }
            if shouldLog {
                AppLogger.warn("face", "DetectFaceRectanglesRequest failed: \(error.localizedDescription)")
            }
            return []
        }
    }

    private func finishAnalysis(
        observations: [FaceObservation],
        at tHost: Double,
        generation: UInt64
    ) -> Reading? {
        let largest = observations
            .map { $0.boundingBox.cgRect }
            .filter { $0.width.isFinite && $0.height.isFinite && $0.width > 0.03 && $0.height > 1e-4 }
            .max { $0.width < $1.width }

        return state.withLock { s in
            defer { s.busy = false }
            guard s.generation == generation else { return nil }

            guard let raw = largest else {
                if tHost - s.lastSeenHost > 1.0 {
                    s.anchor = nil
                }
                return Reading(faceRect: nil, stillSeconds: 0)
            }

            // Convert Vision's bottom-left normalized origin to top-left normalized coordinates.
            let face = CGRect(x: raw.minX, y: 1.0 - raw.maxY, width: raw.width, height: raw.height)
            s.lastSeenHost = tHost

            if let anchor = s.anchor, anchor.face.width > 1e-4 {
                let dx = face.midX - anchor.face.midX
                let dy = (face.midY - anchor.face.midY) * face.width / max(face.height, 1e-4)
                let moved = hypot(dx, dy)
                let scaleDelta = abs(log2(face.width / anchor.face.width))
                if moved < anchor.face.width / 3.0, scaleDelta < 0.22 {
                    return Reading(faceRect: face, stillSeconds: max(0, tHost - anchor.since))
                }
            }

            s.anchor = (face: face, since: tHost)
            return Reading(faceRect: face, stillSeconds: 0)
        }
    }

    private static func cgOrientation(forClockwiseDegrees deg: Int) -> CGImagePropertyOrientation {
        switch ((deg % 360) + 360) % 360 {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }
}
