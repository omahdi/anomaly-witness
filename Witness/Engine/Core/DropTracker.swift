import Foundation
import AVFoundation
import CoreMedia
import os

/// Exact per-stream frame & drop accounting (`face`, `room`, `back`, `scan`, `face_depth`, `room_depth`, `audio_*`).
/// - Excludes pre-first-frame and post-stop drops from `droppedFrames` (logged as `ignored_boundary`).
/// - Detects `pts_gap` on CFR streams ONLY for missing slots not already covered by explicit drops in that gap (zero double-counting).
/// - Guarantees `writtenFrames + droppedFrames == expectedSlots` for every CFR stream.
final class DropTracker: @unchecked Sendable {
    private struct StreamState {
        let name: String
        var nominalFPS: Double
        var isCFR: Bool
        var hasFirstFrame = false
        var stopped = false
        var writtenFrames = 0
        var droppedFrames = 0
        var boundaryIgnored = 0
        var thermalShed = 0
        var pendingExplicitDropsInGap = 0
        var firstTHost: Double = 0
        var lastTHost: Double = 0
        var dtsMs: [Double] = []
        var reasons: [String: Int] = [:]
    }

    private struct State {
        var streams: [String: StreamState] = [:]
        var events: [DropEvent] = []
        var globallyStopped = false
        var maxRetainedEvents = 10_000
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let writer: AsyncTableWriter?
    private let onDrop: (@Sendable (DropEvent) -> Void)?

    init(csvURL: URL? = nil, onDrop: (@Sendable (DropEvent) -> Void)? = nil) {
        if let csvURL {
            self.writer = try? AsyncTableWriter(url: csvURL, header: WitnessCSV.drops, append: false)
        } else {
            self.writer = nil
        }
        self.onDrop = onDrop
    }

    /// Registers a stream before frames arrive (optional; unregistered streams are auto-created on first event).
    func register(stream: String, nominalFPS: Double, isCFR: Bool = true) {
        lock.withLock { s in
            if var existing = s.streams[stream] {
                existing.nominalFPS = nominalFPS
                existing.isCFR = isCFR
                s.streams[stream] = existing
            } else {
                s.streams[stream] = StreamState(name: stream, nominalFPS: nominalFPS, isCFR: isCFR)
            }
        }
    }

    /// Records a successfully written frame. Returns `(writtenIndex, slotSeq)` (both 0-based).
    @discardableResult
    func recordWritten(
        stream: String,
        tHost: Double,
        tRawPTS: Double? = nil,
        nominalFPS: Double? = nil
    ) -> (writtenIndex: Int, seq: Int) {
        let raw = tRawPTS ?? tHost
        let (result, gapEvent) = lock.withLock { s -> ((Int, Int), DropEvent?) in
            var emittedGap: DropEvent?
            if s.globallyStopped {
                let existing = s.streams[stream]
                let w = existing?.writtenFrames ?? 0
                let d = existing?.droppedFrames ?? 0
                return ((w, w + d), nil)
            }
            if let existing = s.streams[stream], existing.stopped {
                return ((existing.writtenFrames, existing.writtenFrames + existing.droppedFrames), nil)
            }
            let safeInitFPS = (nominalFPS.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? 0
            // Remove and re-insert so `dtsMs` and `reasons` remain uniquely referenced (no O(N^2) CoW copy).
            var st = s.streams.removeValue(forKey: stream)
                ?? StreamState(name: stream, nominalFPS: safeInitFPS, isCFR: safeInitFPS > 0)
            defer { s.streams[stream] = st }
            if safeInitFPS > 0, st.nominalFPS <= 0 {
                st.nominalFPS = safeInitFPS
            }
            guard tHost.isFinite else {
                let wIdx = st.writtenFrames
                let seq = st.writtenFrames + st.droppedFrames
                st.writtenFrames += 1
                return ((wIdx, seq), nil)
            }

            if !st.hasFirstFrame {
                st.hasFirstFrame = true
                st.firstTHost = tHost
                st.lastTHost = tHost
                st.pendingExplicitDropsInGap = 0
                let wIdx = st.writtenFrames
                let seq = st.writtenFrames + st.droppedFrames
                st.writtenFrames += 1
                return ((wIdx, seq), nil)
            }

            let dt = tHost - st.lastTHost
            if dt.isFinite, dt > 0 {
                if st.dtsMs.count < 200_000 {
                    st.dtsMs.append(dt * 1000.0)
                }
                if st.isCFR, st.nominalFPS.isFinite, st.nominalFPS > 0 {
                    let exactSlots = dt * st.nominalFPS
                    if exactSlots.isFinite, exactSlots >= 0, exactSlots < Double(Int.max / 2), exactSlots > 1.5 {
                        let missing = max(0, Int(exactSlots.rounded()) - 1)
                        let unaccounted = max(0, missing - st.pendingExplicitDropsInGap)
                        if unaccounted > 0 {
                            let expectedSeq = st.writtenFrames + st.droppedFrames
                            let (nextDropped, ov) = st.droppedFrames.addingReportingOverflow(unaccounted)
                            st.droppedFrames = ov ? (Int.max / 2) : nextDropped
                            st.reasons["pts_gap", default: 0] += unaccounted
                            let ev = DropEvent(
                                stream: stream,
                                tHost: SafeJSON.finite(st.lastTHost + 1.0 / st.nominalFPS),
                                tRawPTS: SafeJSON.finite(raw),
                                expectedSeq: expectedSeq,
                                kind: .ptsGap,
                                reason: "pts_gap",
                                reasonInfo: String(format: "dt=%.2fms", dt * 1000.0),
                                gapFrames: unaccounted
                            )
                            emittedGap = ev
                            if s.events.count < s.maxRetainedEvents { s.events.append(ev) }
                        }
                    }
                }
                st.lastTHost = tHost
                st.pendingExplicitDropsInGap = 0
            }

            let writtenIndex = st.writtenFrames
            let seq = st.writtenFrames + st.droppedFrames
            st.writtenFrames += 1
            return ((writtenIndex, seq), emittedGap)
        }

        if let gapEvent {
            emit(gapEvent)
        }
        return result
    }

    /// Records an explicit drop (`capture_drop`, `writer_not_ready`, `ring_overflow`, `thermal_shed`).
    /// Automatically downgraded to `ignored_boundary` when before the stream's first written frame or after `stop()`.
    @discardableResult
    func recordDrop(
        stream: String,
        kind: DropEvent.Kind,
        tHost: Double,
        tRawPTS: Double? = nil,
        reason: String,
        reasonInfo: String = "",
        count: Int = 1
    ) -> DropEvent {
        let n = max(1, count)
        let raw = tRawPTS ?? tHost
        let ev = lock.withLock { s -> DropEvent in
            var st = s.streams.removeValue(forKey: stream)
                ?? StreamState(name: stream, nominalFPS: 0, isCFR: false)
            let isBoundary = !st.hasFirstFrame || st.stopped || s.globallyStopped || kind == .ignoredBoundary
            let expectedSeq = st.writtenFrames + st.droppedFrames
            let effectiveKind: DropEvent.Kind = isBoundary ? .ignoredBoundary : kind
            let info = isBoundary && reasonInfo.isEmpty
                ? (!st.hasFirstFrame ? "pre_first_frame" : "post_stop")
                : reasonInfo

            if isBoundary {
                st.boundaryIgnored += n
            } else {
                st.droppedFrames += n
                st.pendingExplicitDropsInGap += n
                if kind == .thermalShed {
                    st.thermalShed += n
                }
                let key = reason.isEmpty ? kind.rawValue : reason
                st.reasons[key, default: 0] += n
            }
            s.streams[stream] = st

            let event = DropEvent(
                stream: stream,
                tHost: SafeJSON.finite(tHost),
                tRawPTS: SafeJSON.finite(raw),
                expectedSeq: expectedSeq,
                kind: effectiveKind,
                reason: Formatters.csvSafe(reason.isEmpty ? effectiveKind.rawValue : reason),
                reasonInfo: Formatters.csvSafe(info),
                gapFrames: n
            )
            if s.events.count < s.maxRetainedEvents { s.events.append(event) }
            return event
        }
        emit(ev)
        return ev
    }

    /// Convenience for `AVCaptureVideoDataOutputSampleBufferDelegate.captureOutput(_:didDrop:from:)`.
    @discardableResult
    func recordCaptureDrop(stream: String, sampleBuffer: CMSampleBuffer, tHost: Double) -> DropEvent {
        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        let reason = (CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String) ?? "unknown"
        let info = (CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReasonInfo, attachmentModeOut: nil) as? String) ?? ""
        return recordDrop(stream: stream, kind: .captureDrop, tHost: tHost, tRawPTS: rawPTS.isFinite ? rawPTS : tHost, reason: reason, reasonInfo: info)
    }

    /// Convenience for `AVCaptureDepthDataOutputDelegate.depthDataOutput(_:didDrop:timestamp:connection:reason:)`.
    @discardableResult
    func recordDepthDrop(stream: String, reason: AVCaptureOutput.DataDroppedReason, tHost: Double, tRawPTS: Double) -> DropEvent {
        let label: String = switch reason {
        case .none: "none"
        case .lateData: "LateData"
        case .outOfBuffers: "OutOfBuffers"
        case .discontinuity: "Discontinuity"
        @unknown default: "reason_\(reason.rawValue)"
        }
        return recordDrop(stream: stream, kind: .captureDrop, tHost: tHost, tRawPTS: tRawPTS, reason: label)
    }

    /// Marks one stream (or all streams when `nil`) stopped so later drops become `ignored_boundary`.
    func stop(stream: String? = nil) {
        lock.withLock { s in
            if let stream {
                if var st = s.streams[stream] {
                    st.stopped = true
                    s.streams[stream] = st
                }
            } else {
                s.globallyStopped = true
                for k in s.streams.keys {
                    s.streams[k]?.stopped = true
                }
            }
        }
    }

    func stats(for stream: String) -> StreamDropStats? {
        lock.withLock { s in
            s.streams[stream].map(Self.makeStats)
        }
    }

    func allStats() -> [StreamDropStats] {
        lock.withLock { s in
            s.streams.keys.sorted().compactMap { s.streams[$0].map(Self.makeStats) }
        }
    }

    func dropsByStream() -> [String: Int] {
        lock.withLock { s in
            var out: [String: Int] = [:]
            for (k, v) in s.streams { out[k] = v.droppedFrames }
            return out
        }
    }

    func totalDrops(excludingThermalShed: Bool = false) -> Int {
        lock.withLock { s in
            s.streams.values.reduce(0) { $0 + $1.droppedFrames - (excludingThermalShed ? $1.thermalShed : 0) }
        }
    }

    func allEvents() -> [DropEvent] {
        lock.withLock { $0.events }
    }

    func close() async {
        stop()
        await writer?.close()
    }

    func closeSync() {
        stop()
        writer?.closeSync()
    }

    private func emit(_ ev: DropEvent) {
        writer?.appendRow([
            ev.stream,
            WitnessCSV.fmt(ev.tHost, decimals: 6),
            WitnessCSV.fmt(ev.tRawPTS, decimals: 6),
            "\(ev.expectedSeq)",
            ev.kind.rawValue,
            ev.reason,
            ev.reasonInfo,
            "\(ev.gapFrames)",
        ])
        if ev.kind != .ignoredBoundary {
            onDrop?(ev)
        }
    }

    private static func makeStats(_ st: StreamState) -> StreamDropStats {
        let sorted = st.dtsMs.sorted()
        let minDt = sorted.first ?? 0
        let maxDt = sorted.last ?? 0
        let medDt: Double
        if sorted.isEmpty {
            medDt = 0
        } else if sorted.count % 2 == 1 {
            medDt = sorted[sorted.count / 2]
        } else {
            medDt = 0.5 * (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2])
        }
        let expected = st.writtenFrames + st.droppedFrames
        return StreamDropStats(
            stream: st.name,
            nominalFPS: st.nominalFPS,
            writtenFrames: st.writtenFrames,
            expectedSlots: expected,
            droppedFrames: st.droppedFrames,
            boundaryIgnored: st.boundaryIgnored,
            thermalShed: st.thermalShed,
            minDtMs: minDt,
            medianDtMs: medDt,
            maxDtMs: maxDt,
            firstTHost: st.firstTHost,
            lastTHost: st.lastTHost,
            reasons: st.reasons
        )
    }

    /// Reads `drops.csv` back into `[DropEvent]`.
    static func readCSV(at url: URL) -> [DropEvent] {
        guard let text = BundleFile.readUTF8(url) else { return [] }
        var out: [DropEvent] = []
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let c = line.split(separator: ",", omittingEmptySubsequences: false)
            guard c.count == 8,
                  let tHost = Double(c[1]), tHost.isFinite,
                  let tRaw = Double(c[2]), tRaw.isFinite,
                  let seq = Int(c[3]), SafeNumber.countRange.contains(seq),
                  let kind = DropEvent.Kind(rawValue: String(c[4])),
                  let gap = Int(c[7]), SafeNumber.countRange.contains(gap) else { continue }
            out.append(DropEvent(
                stream: String(c[0]),
                tHost: tHost,
                tRawPTS: tRaw,
                expectedSeq: seq,
                kind: kind,
                reason: String(c[5]),
                reasonInfo: String(c[6]),
                gapFrames: gap
            ))
        }
        return out
    }
}
