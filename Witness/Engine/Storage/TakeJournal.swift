import Foundation
import Darwin
import CoreMedia
import os

/// Append-only, flushed `journal.jsonl` write-ahead log (WAL) for every `.witness` bundle capture.
/// Events: `begin`, `part_start`, `checkpoint`, `marker`, `drop`, `part_end`, `finalize_start`, `committed`.
final class TakeJournal: @unchecked Sendable {
    // A hot take can log a drop for every shed frame, far exceeding ordinary JSON sidecars.
    static let maxReadBytes = 256 * 1024 * 1024

    enum EventKind: String, Codable, Sendable {
        case begin
        case partStart = "part_start"
        case checkpoint
        case marker
        case drop
        case partEnd = "part_end"
        case finalizeStart = "finalize_start"
        case committed
    }

    struct Entry: Sendable {
        let seq: Int
        let event: EventKind
        let tHost: Double
        let wallISO: String
        let fields: [String: String]
    }

    let url: URL
    private let queue = DispatchQueue(label: "anomaly.witness.journal", qos: .utility)
    private let lock = OSAllocatedUnfairLock(initialState: (seq: 0, closed: false, committed: false))
    private var handle: FileHandle?

    init(bundleURL: URL, append: Bool = true) throws {
        self.url = bundleURL.appending(path: "journal.jsonl")
        let fm = FileManager.default
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: true)
        guard BundleFile.isDirectory(bundleURL) else { throw CocoaError(.fileWriteNoPermission) }
        let h = try BundleFile.openRegular(url, flags: O_RDWR | O_CREAT | O_APPEND, maxBytes: Self.maxReadBytes)
        var initialSeq = 0
        if !append {
            try h.truncate(atOffset: 0)
        } else {
            try h.seek(toOffset: 0)
            let data = try SafeJSON.readData(from: h, maxBytes: Self.maxReadBytes)
            initialSeq = SafeNumber.add(Self.entries(in: data).last?.seq ?? -1, 1)
            if !data.isEmpty, data.last != 0x0A { try h.write(contentsOf: Data([0x0A])) }
        }
        self.handle = h
        let startSeq = initialSeq
        lock.withLock { $0.seq = startSeq }
    }

    deinit {
        try? handle?.close()
    }

    /// Appends a JSONL record asynchronously and flushes (`fsync` for lifecycle events).
    func record(_ event: EventKind, tHost: Double = CMClockGetTime(CMClockGetHostTimeClock()).seconds, fields: [String: Any] = [:]) {
        let durable = event != .drop && event != .checkpoint
        enqueueEvent(event, tHost: tHost, fields: fields, sync: durable, closeAfter: false, completion: nil)
    }

    /// Appends a JSONL record and awaits durable `fsync`.
    func recordAndSync(_ event: EventKind, tHost: Double = CMClockGetTime(CMClockGetHostTimeClock()).seconds, fields: [String: Any] = [:]) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueEvent(event, tHost: tHost, fields: fields, sync: true, closeAfter: false) {
                cont.resume()
            }
        }
    }

    /// Marks the bundle committed and closes the file handle durably.
    func commitAndClose(fields: [String: Any] = [:]) async {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            enqueueEvent(.committed, tHost: now, fields: fields, sync: true, closeAfter: true) {
                cont.resume()
            }
        }
    }

    /// Closes without writing `committed` (used on abort/test crash simulation).
    func closeWithoutCommit() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.withLockUnchecked { s in
                s.closed = true
                queue.async { [self] in
                    try? self.handle?.synchronize()
                    try? self.handle?.close()
                    self.handle = nil
                    cont.resume()
                }
            }
        }
    }

    /// Atomically allocates `seq`, closes on `.committed`, and enqueues onto `queue` under `lock`
    /// so concurrent callers cannot emit duplicate `committed` lines or write `seq` out of order.
    private func enqueueEvent(
        _ event: EventKind,
        tHost: Double,
        fields: [String: Any],
        sync: Bool,
        closeAfter: Bool,
        completion: (@Sendable () -> Void)?
    ) {
        let wall = SafeJSON.isoString()
        let scheduled = lock.withLockUnchecked { s -> Bool in
            let line: Data?
            if !s.closed {
                let seq = s.seq
                s.seq = SafeNumber.add(seq, 1)
                if event == .committed {
                    s.committed = true
                    s.closed = true
                }
                line = Self.encodeLine(seq: seq, event: event, tHost: tHost, wall: wall, fields: fields)
            } else {
                line = nil
            }
            if closeAfter {
                s.closed = true
            }
            guard line != nil || closeAfter || completion != nil else { return false }
            queue.async { [self] in
                if let line { self.writeLineOnQueue(line, sync: sync) }
                if closeAfter {
                    try? self.handle?.synchronize()
                    try? self.handle?.close()
                    self.handle = nil
                }
                completion?()
            }
            return true
        }
        if !scheduled {
            completion?()
        }
    }

    private static func encodeLine(seq: Int, event: EventKind, tHost: Double, wall: String, fields: [String: Any]) -> Data? {
        var obj = fields
        obj["seq"] = seq
        obj["event"] = event.rawValue
        obj["t_host"] = SafeJSON.finite(tHost)
        obj["wall"] = wall
        guard var data = try? SafeJSON.data(from: obj, pretty: false) else { return nil }
        data.append(0x0A)
        return data
    }

    private func writeLineOnQueue(_ line: Data, sync: Bool) {
        guard let h = handle else { return }
        do {
            try h.write(contentsOf: line)
            if sync { try h.synchronize() }
        } catch {
            AppLogger.error("journal", "write failed: \(error.localizedDescription)")
        }
    }

    /// Reads all valid complete lines from a `journal.jsonl` file (ignoring a truncated trailing line).
    static func readEntries(at url: URL) -> [Entry] {
        guard let data = try? SafeJSON.readData(from: url, maxBytes: maxReadBytes) else { return [] }
        return entries(in: data)
    }

    private static func entries(in data: Data) -> [Entry] {
        var out: [Entry] = []
        var start = data.startIndex
        while start < data.endIndex {
            let end = data[start...].firstIndex(of: 0x0A) ?? data.endIndex
            let lineData = data[start..<end]
            start = end == data.endIndex ? end : data.index(after: end)
            guard !lineData.isEmpty,
                  let obj = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                  let evStr = obj["event"] as? String,
                  let ev = EventKind(rawValue: evStr) else { continue }
            let seq = (obj["seq"] as? Int).flatMap { SafeNumber.int($0, in: SafeNumber.countRange) } ?? out.count
            let tHost = (obj["t_host"] as? NSNumber)?.doubleValue ?? 0
            let wall = obj["wall"] as? String ?? ""
            var fields: [String: String] = [:]
            for (k, v) in obj where k != "seq" && k != "event" && k != "t_host" && k != "wall" {
                fields[k] = String(describing: v)
            }
            out.append(Entry(seq: seq, event: ev, tHost: tHost, wallISO: wall, fields: fields))
        }
        return out
    }

    /// Returns `true` iff `journal.jsonl` is absent, or ends with a newline (`0x0A`) whose final
    /// non-empty raw line cleanly decodes to a `committed` event (so a truncated trailing append is detected).
    static func isCommitted(bundleURL: URL) -> Bool {
        let url = bundleURL.appending(path: "journal.jsonl")
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        guard let data = try? SafeJSON.readData(from: url, maxBytes: maxReadBytes), data.last == 0x0A,
              let end = data.lastIndex(where: { $0 != 0x0A }) else {
            return false
        }
        let start = data[..<end].lastIndex(of: 0x0A).map { data.index(after: $0) } ?? data.startIndex
        guard let obj = (try? JSONSerialization.jsonObject(with: data[start...end])) as? [String: Any],
              let evStr = obj["event"] as? String,
              EventKind(rawValue: evStr) == .committed else {
            return false
        }
        return true
    }
}
