import Foundation
import Compression
import CoreVideo
import AVFoundation
import os

/// Canonical frozen v1 and additive v2.1 CSV headers for `.witness` bundles.
enum WitnessCSV {
    static let attitude = "t,qw,qx,qy,qz,gravity_x,gravity_y,gravity_z,user_x,user_y,user_z,rate_x,rate_y,rate_z" // 14
    static let imu = "t,sensor,x,y,z" // 5
    static let height = "t,relative_m,pressure_kpa" // 3
    static let frames = "camera,frame,t,exposure,iso,lens,fx,fy,cx,cy,iso_exact,wb_red,wb_green,wb_blue" // 14
    static let framesV2 = "camera,written_frame,seq,t_host,t_raw_pts,pts_value,pts_timescale,duration_s,t_callback_host,exposure_s,iso_exact,aperture,lens_pos,focus_dist_m,focus_dist_src,wb_r,wb_g,wb_b,cct_k,tint,ev_offset,fx,fy,cx,cy,stab_mode,ae_locked,awb_locked,af_locked,exp_shifted,readout_s,readout_axis,readout_sign,color_space,range,timecode" // 36
    static let depth = "frame,t,offset,bytes,width,height,type" // 7
    static let ride = "t,travel_m,speed_mps,doors,level,headroom" // 6
    static let path = "frame,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,fx,fy,cx,cy,exposure,exposure_offset,tracking,light_lumen,light_kelvin,iso" // 28
    static let drops = "stream,t_host,t_raw_pts,expected_seq,kind,reason,reason_info,gap_frames" // 8
    static let events = "t_host,kind,label,value" // 4
    static let slateEvents = "t_host_scheduled,t_host_flash_presented,t_host_audio_peak,output_latency_s,kind,timecode,scene,shot,take" // 9
    static let surveyPoints = "id,label,kind,x,y,z,t_host,confidence" // 8
    static let lighting = "t_host,ambient_lm,cct_k,grain_intensity,dir_x,dir_y,dir_z,dir_intensity" // 8
    static let telemetry = "t_host,thermal,pressure,battery,charging,free_bytes,write_mbps,buffer_pressure,drops_total,hw_cost,pressure_cost" // 11
    static let attitudeHeading = "t_host,true_heading_deg,magnetic_heading_deg,accuracy_deg,lat,lon,alt_m,horiz_acc_m" // 8
    static let altitudeAbs = "t_host,altitude_m,accuracy_m,precision_m" // 4

    @inlinable
    static func fmt(_ v: Double, decimals: Int = 6) -> String {
        guard v.isFinite else { return "0" }
        return String(format: "%.\(decimals)f", v)
    }

    @inlinable
    static func fmt(_ v: Float, decimals: Int = 6) -> String {
        guard v.isFinite else { return "0" }
        return String(format: "%.\(decimals)f", Double(v))
    }

    @inlinable
    static func fmtOpt(_ v: Double?, decimals: Int = 6) -> String {
        guard let v, v.isFinite else { return "" }
        return String(format: "%.\(decimals)f", v)
    }
}

/// Thread-safe buffered async CSV writer on a dedicated `ioQueue`.
/// Enforces exact column count, sanitizes cells via `Formatters.csvSafe`, guarantees trailing `\n`,
/// flushes every 1.0 s (or 64 KB), `fsync`s every 2.0 s, and rejects post-close writes.
final class AsyncTableWriter: @unchecked Sendable {
    enum WriterError: Error, LocalizedError {
        case closed
        case columnMismatch(expected: Int, actual: Int)
        case openFailed(String)

        var errorDescription: String? {
            switch self {
            case .closed: "Writer is already closed."
            case .columnMismatch(let e, let a): "CSV column count mismatch: expected \(e), got \(a)."
            case .openFailed(let m): "Failed to open CSV file: \(m)"
            }
        }
    }

    let url: URL
    let header: String
    let columnCount: Int

    private struct State {
        var buffer = Data()
        var closed = false
        var bytesWritten: Int64 = 0
        var rowCount: Int = 0
        var rejectedCount: Int = 0
        var lastError: Error?
        var dirtySinceSync = false
        var lastSyncTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let ioQueue: DispatchQueue
    private let flushThreshold: Int
    private var handle: FileHandle?
    private var timer: DispatchSourceTimer?

    init(
        url: URL,
        header: String,
        append: Bool = false,
        flushThreshold: Int = 65_536,
        queue: DispatchQueue? = nil
    ) throws {
        self.url = url
        let cleanHeader = header.trimmingCharacters(in: .newlines)
        self.header = cleanHeader
        self.columnCount = cleanHeader.split(separator: ",", omittingEmptySubsequences: false).count
        self.flushThreshold = max(1024, flushThreshold)
        self.ioQueue = queue ?? DispatchQueue(label: "anomaly.witness.csv.\(url.lastPathComponent)", qos: .utility)

        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let existingSize = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
        let shouldAppend = append && fm.fileExists(atPath: url.path) && existingSize > 0
        if !shouldAppend {
            try? fm.removeItem(at: url)
            guard fm.createFile(atPath: url.path, contents: nil) else {
                throw WriterError.openFailed(url.path)
            }
        }

        let h = try FileHandle(forUpdating: url)
        if shouldAppend {
            let end = try h.seekToEnd()
            if end > 0 {
                try h.seek(toOffset: end - 1)
                if let last = try h.read(upToCount: 1), last.first != 0x0A {
                    try h.seekToEnd()
                    try h.write(contentsOf: Data([0x0A]))
                } else {
                    try h.seekToEnd()
                }
            }
            lock.withLockUnchecked { $0.bytesWritten = Int64(end) }
        } else {
            let headerData = Data((cleanHeader + "\n").utf8)
            try h.write(contentsOf: headerData)
            lock.withLockUnchecked {
                $0.bytesWritten = Int64(headerData.count)
                $0.dirtySinceSync = true
            }
        }
        self.handle = h

        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            self?.flushOnQueue(forceSync: false, periodic: true)
        }
        self.timer = t
        t.resume()
    }

    deinit {
        timer?.cancel()
        if let h = handle {
            let remaining = lock.withLockUnchecked { s -> Data in
                let out = s.buffer
                s.buffer.removeAll()
                return out
            }
            if !remaining.isEmpty {
                let preOffset = try? h.offset()
                do {
                    try h.write(contentsOf: remaining)
                } catch {
                    if let preOffset {
                        try? h.truncate(atOffset: preOffset)
                        try? h.seek(toOffset: preOffset)
                    }
                }
            }
            try? h.close()
        }
    }

    var bytesWritten: Int64 { lock.withLockUnchecked { $0.bytesWritten } }
    var rowCount: Int { lock.withLockUnchecked { $0.rowCount } }
    var rejectedCount: Int { lock.withLockUnchecked { $0.rejectedCount } }
    var isClosed: Bool { lock.withLockUnchecked { $0.closed } }
    var lastError: Error? { lock.withLockUnchecked { $0.lastError } }

    /// Appends a row of individual cell strings, sanitizing every cell with `Formatters.csvSafe`.
    @discardableResult
    func appendRow(_ cells: [String]) -> Bool {
        guard cells.count == columnCount else {
            lock.withLockUnchecked {
                $0.rejectedCount += 1
                $0.lastError = WriterError.columnMismatch(expected: columnCount, actual: cells.count)
            }
            AppLogger.warn("csv", "\(url.lastPathComponent): expected \(columnCount) cols, got \(cells.count)")
            return false
        }
        var line = ""
        line.reserveCapacity(cells.count * 12)
        for (i, c) in cells.enumerated() {
            if i > 0 { line.append(",") }
            line.append(Formatters.csvSafe(c))
        }
        return enqueueSanitizedLine(line)
    }

    /// Fast path for pre-formatted comma-separated numeric rows (still checks exact column count and strips `\r`/`\n`).
    @discardableResult
    func appendRawRow(_ rawLine: String) -> Bool {
        let stripped = rawLine.hasSuffix("\n") ? String(rawLine.dropLast()) : rawLine
        if stripped.contains("\n") || stripped.contains("\r") {
            let cells = stripped.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            return appendRow(cells)
        }
        var commas = 0
        for b in stripped.utf8 where b == 0x2C { commas += 1 }
        let actual = commas + 1
        guard actual == columnCount else {
            lock.withLockUnchecked {
                $0.rejectedCount += 1
                $0.lastError = WriterError.columnMismatch(expected: columnCount, actual: actual)
            }
            AppLogger.warn("csv", "\(url.lastPathComponent): raw row expected \(columnCount) cols, got \(actual)")
            return false
        }
        return enqueueSanitizedLine(stripped)
    }

    private func enqueueSanitizedLine(_ line: String) -> Bool {
        let result = lock.withLockUnchecked { s -> (accepted: Bool, shouldFlush: Bool) in
            guard !s.closed else {
                s.rejectedCount += 1
                s.lastError = WriterError.closed
                return (false, false)
            }
            s.buffer.append(contentsOf: line.utf8)
            s.buffer.append(0x0A)
            s.rowCount += 1
            return (true, s.buffer.count >= flushThreshold)
        }
        if result.shouldFlush {
            ioQueue.async { [weak self] in self?.flushOnQueue(forceSync: false, periodic: false) }
        }
        return result.accepted
    }

    func flush(sync: Bool = true) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async { [self] in
                self.flushOnQueue(forceSync: sync, periodic: false)
                cont.resume()
            }
        }
    }

    /// Flushes remaining buffered bytes, `fsync`s, and closes the file handle. Safe to call multiple times.
    func close() async {
        lock.withLockUnchecked { $0.closed = true }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async { [self] in
                self.timer?.cancel()
                self.timer = nil
                self.flushOnQueue(forceSync: true, periodic: false)
                try? self.handle?.close()
                self.handle = nil
                cont.resume()
            }
        }
    }

    /// Synchronous close for non-main-thread background teardown paths.
    func closeSync() {
        lock.withLockUnchecked { $0.closed = true }
        ioQueue.sync {
            self.timer?.cancel()
            self.timer = nil
            self.flushOnQueue(forceSync: true, periodic: false)
            try? self.handle?.close()
            self.handle = nil
        }
    }

    private func flushOnQueue(forceSync: Bool, periodic: Bool) {
        let chunk = lock.withLockUnchecked { s -> Data in
            let out = s.buffer
            s.buffer.removeAll(keepingCapacity: true)
            return out
        }
        guard let h = handle else { return }
        if !chunk.isEmpty {
            let preOffset = (try? h.offset()) ?? UInt64(max(0, lock.withLockUnchecked { $0.bytesWritten }))
            do {
                try h.write(contentsOf: chunk)
                lock.withLockUnchecked {
                    $0.bytesWritten += Int64(chunk.count)
                    $0.dirtySinceSync = true
                }
            } catch {
                try? h.truncate(atOffset: preOffset)
                try? h.seek(toOffset: preOffset)
                lock.withLockUnchecked { $0.lastError = error }
                AppLogger.error("csv", "write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        let now = CFAbsoluteTimeGetCurrent()
        let needSync = lock.withLockUnchecked { s -> Bool in
            if forceSync { return s.dirtySinceSync }
            if periodic && s.dirtySinceSync && (now - s.lastSyncTime) >= 2.0 { return true }
            return false
        }
        if needSync {
            do {
                try h.synchronize()
                lock.withLockUnchecked {
                    $0.dirtySinceSync = false
                    $0.lastSyncTime = now
                }
            } catch {
                lock.withLockUnchecked { $0.lastError = error }
            }
        }
    }
}

/// Buffered async binary file writer (e.g. `face_vertices.f32`).
final class AsyncBinaryWriter: @unchecked Sendable {
    let url: URL
    private struct State {
        var buffer = Data()
        var closed = false
        var bytesWritten: Int64 = 0
        var dirtySinceSync = false
        var lastSyncTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
        var lastError: Error?
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let ioQueue: DispatchQueue
    private let flushThreshold: Int
    private var handle: FileHandle?
    private var timer: DispatchSourceTimer?

    init(url: URL, append: Bool = false, flushThreshold: Int = 131_072) throws {
        self.url = url
        self.flushThreshold = max(4096, flushThreshold)
        self.ioQueue = DispatchQueue(label: "anomaly.witness.bin.\(url.lastPathComponent)", qos: .utility)
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !(append && fm.fileExists(atPath: url.path)) {
            try? fm.removeItem(at: url)
            fm.createFile(atPath: url.path, contents: nil)
        }
        let h = try FileHandle(forWritingTo: url)
        let end = try h.seekToEnd()
        self.handle = h
        lock.withLockUnchecked { $0.bytesWritten = Int64(end) }

        let t = DispatchSource.makeTimerSource(queue: ioQueue)
        t.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            self?.drain(sync: false, periodic: true)
        }
        self.timer = t
        t.resume()
    }

    deinit {
        timer?.cancel()
        if let h = handle {
            let remaining = lock.withLockUnchecked { s -> Data in
                let out = s.buffer
                s.buffer.removeAll()
                return out
            }
            if !remaining.isEmpty {
                let preOffset = try? h.offset()
                do {
                    try h.write(contentsOf: remaining)
                } catch {
                    if let preOffset {
                        try? h.truncate(atOffset: preOffset)
                        try? h.seek(toOffset: preOffset)
                    }
                }
            }
            try? h.close()
        }
    }

    var bytesWritten: Int64 { lock.withLockUnchecked { $0.bytesWritten } }
    var lastError: Error? { lock.withLockUnchecked { $0.lastError } }

    @discardableResult
    func append(_ data: Data) -> Bool {
        guard !data.isEmpty else { return true }
        let (ok, flush) = lock.withLockUnchecked { s -> (Bool, Bool) in
            guard !s.closed else { return (false, false) }
            s.buffer.append(data)
            return (true, s.buffer.count >= flushThreshold)
        }
        if flush {
            ioQueue.async { [weak self] in self?.drain(sync: false) }
        }
        return ok
    }

    func close() async {
        lock.withLockUnchecked { $0.closed = true }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async { [self] in
                self.timer?.cancel()
                self.timer = nil
                self.drain(sync: true, periodic: false)
                try? self.handle?.close()
                self.handle = nil
                cont.resume()
            }
        }
    }

    func closeSync() {
        lock.withLockUnchecked { $0.closed = true }
        ioQueue.sync {
            self.timer?.cancel()
            self.timer = nil
            self.drain(sync: true, periodic: false)
            try? self.handle?.close()
            self.handle = nil
        }
    }

    private func drain(sync: Bool, periodic: Bool = false) {
        let chunk = lock.withLockUnchecked { s -> Data in
            let out = s.buffer
            s.buffer.removeAll(keepingCapacity: true)
            return out
        }
        guard let h = handle else { return }
        if !chunk.isEmpty {
            let preOffset = (try? h.offset()) ?? UInt64(max(0, lock.withLockUnchecked { $0.bytesWritten }))
            do {
                try h.write(contentsOf: chunk)
                lock.withLockUnchecked {
                    $0.bytesWritten += Int64(chunk.count)
                    $0.dirtySinceSync = true
                }
            } catch {
                try? h.truncate(atOffset: preOffset)
                try? h.seek(toOffset: preOffset)
                lock.withLockUnchecked { $0.lastError = error }
                AppLogger.error("bin", "write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        let now = CFAbsoluteTimeGetCurrent()
        let needSync = lock.withLockUnchecked { s -> Bool in
            if sync { return s.dirtySinceSync }
            if periodic && s.dirtySinceSync && (now - s.lastSyncTime) >= 2.0 { return true }
            return false
        }
        if needSync {
            do {
                try h.synchronize()
                lock.withLockUnchecked {
                    $0.dirtySinceSync = false
                    $0.lastSyncTime = now
                }
            } catch {
                lock.withLockUnchecked { $0.lastError = error }
            }
        }
    }
}

/// Standalone per-frame `COMPRESSION_LZFSE` depth/confidence writer (`<name>.bin` + `<name>.csv`).
/// Every frame is an independent LZFSE stream ending with the 4-byte `bvx$` trailer so readers can
/// strip each 4-byte trailer and concatenate frames. NEVER advances `offset` or writes a CSV row
/// if compression or the `.bin` write fails.
final class DepthBufferFile: @unchecked Sendable {
    enum CaptureSource: String, Sendable {
        case lidar = "room_depth"
        case trueDepth = "face_depth"
        case stereo = "room_disparity"

        func provenance(accuracy: AVDepthData.Accuracy, quality: AVDepthData.Quality, filtered: Bool) -> [String: Any] {
            var fields: [String: Any] = ["filtered": filtered]
            switch self {
            case .lidar: fields["source"] = "lidar"
            case .trueDepth: fields["source"] = "truedepth"
            case .stereo:
                fields["source"] = "stereo_dual_wide"
                fields["unit"] = "1/m"
            }
            switch accuracy {
            case .absolute: fields["accuracy"] = "absolute"
            case .relative: fields["accuracy"] = "relative"
            @unknown default: break
            }
            switch quality {
            case .high: fields["quality"] = "high"
            case .low: fields["quality"] = "low"
            @unknown default: break
            }
            return fields
        }
    }

    enum ElementType: String, Sendable {
        case u8
        case f16
        case f32

        var byteSize: Int {
            switch self {
            case .u8: 1
            case .f16: 2
            case .f32: 4
            }
        }
    }

    let directory: URL
    let name: String
    let binURL: URL
    let csvURL: URL
    let forceF16Metres: Bool
    var isStereoDisparity: Bool { name == CaptureSource.stereo.rawValue }

    private static let maxPendingBytes = 32 * 1024 * 1024
    private static let maxPendingFrames = 128

    private let lock = NSLock()
    private let ioQueue: DispatchQueue
    /// Accessed exclusively on `ioQueue` after `init` (and in `deinit` once idle).
    private var binHandle: FileHandle?
    private let index: AsyncTableWriter
    private var scratch: UnsafeMutablePointer<UInt8>
    private let scratchSize: Int
    private var dstBuffer = [UInt8]()
    private var lastSyncTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    /// Protected by `lock`.
    private var offset: Int64 = 0
    private var frameCount: Int = 0
    private var pendingBytes: Int = 0
    private var pendingFrames: Int = 0
    private var closed = false
    private var wroteCalibration = false
    private var firstProvenance: [String: Any] = [:]
    private var _lastError: Error?
    var lastError: Error? { lock.withLock { _lastError } ?? index.lastError }

    init(directory: URL, name: String, forceF16Metres: Bool = false) throws {
        self.directory = directory
        self.name = name
        self.forceF16Metres = forceF16Metres
        self.binURL = directory.appending(path: "\(name).bin")
        self.csvURL = directory.appending(path: "\(name).csv")
        self.ioQueue = DispatchQueue(label: "witness.depth.\(name)", qos: .utility)

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.removeItem(at: binURL)
        guard fm.createFile(atPath: binURL.path, contents: nil) else {
            throw AsyncTableWriter.WriterError.openFailed(binURL.path)
        }
        self.binHandle = try FileHandle(forWritingTo: binURL)
        self.index = try AsyncTableWriter(url: csvURL, header: WitnessCSV.depth, append: false)
        let sz = max(1, compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
        self.scratchSize = sz
        self.scratch = .allocate(capacity: sz)
    }

    deinit {
        scratch.deallocate()
        try? binHandle?.close()
    }

    var count: Int { lock.withLock { frameCount + pendingFrames } }
    var bytesWritten: Int64 { lock.withLock { offset } + index.bytesWritten }

    /// The first delivered frame can precede the first usable calibration or accepted write.
    func noteFirstFrame(accuracy: AVDepthData.Accuracy, quality: AVDepthData.Quality, filtered: Bool) {
        guard let source = CaptureSource(rawValue: name) else { return }
        let fields = source.provenance(accuracy: accuracy, quality: quality, filtered: filtered)
        lock.withLock {
            if firstProvenance.isEmpty { firstProvenance = fields }
        }
    }

    /// Only `room_disparity` retains native disparity; existing streams keep their metric conversion.
    /// Also saves `<name>_camera.json` once if `calibrationCard` is provided.
    @discardableResult
    func append(
        depthData: AVDepthData,
        tHost: Double,
        calibrationCard: ((AVCameraCalibrationData) -> [String: Any])? = nil,
        onComplete: (@Sendable (Bool) -> Void)? = nil
    ) -> Bool {
        let converted: AVDepthData
        if isStereoDisparity {
            guard depthData.depthDataType == kCVPixelFormatType_DisparityFloat16, !depthData.isDepthDataFiltered else { return false }
            converted = depthData
        } else if forceF16Metres {
            converted = depthData.depthDataType == kCVPixelFormatType_DepthFloat16
                ? depthData
                : depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
        } else if depthData.depthDataType == kCVPixelFormatType_DisparityFloat16 {
            converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat16)
        } else if depthData.depthDataType == kCVPixelFormatType_DisparityFloat32 {
            converted = depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        } else {
            converted = depthData
        }

        let ok = append(pixelBuffer: converted.depthDataMap, tHost: tHost, onComplete: onComplete)
        if ok, isStereoDisparity, lock.withLock({ firstProvenance.isEmpty }) {
            noteFirstFrame(accuracy: depthData.depthDataAccuracy, quality: depthData.depthDataQuality, filtered: depthData.isDepthDataFiltered)
        }
        if ok, let cal = depthData.cameraCalibrationData, let cardFn = calibrationCard {
            let provenance = lock.withLock { () -> [String: Any]? in
                if wroteCalibration { return nil }
                wroteCalibration = true
                return firstProvenance
            }
            if let provenance {
                let calURL = directory.appending(path: "\(name)_camera.json")
                do {
                    let card = cardFn(cal).merging(provenance) { existing, _ in existing }
                    var payload = try SafeJSON.data(from: card, pretty: true)
                    if payload.last != 0x0A { payload.append(0x0A) }
                    let finalPayload = payload
                    lock.withLock {
                        ioQueue.async {
                            do {
                                try FileManager.default.createDirectory(at: calURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                                try finalPayload.write(to: calURL, options: .atomic)
                            } catch {
                                AppLogger.error("json", "write failed for \(calURL.lastPathComponent): \(error.localizedDescription)")
                            }
                        }
                    }
                } catch {
                    AppLogger.error("json", "encode failed for \(calURL.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        return ok
    }

    /// Copies/converts a depth or confidence `CVPixelBuffer` (row-stride stripped, unrotated),
    /// unlocks it immediately, and offloads LZFSE encoding + disk I/O to a bounded serial queue.
    /// Only accepted frames call `onComplete`, in queue order, before `close()` returns.
    @discardableResult
    func append(
        pixelBuffer pb: CVPixelBuffer,
        tHost: Double,
        onComplete: (@Sendable (Bool) -> Void)? = nil
    ) -> Bool {
        guard tHost.isFinite else { return false }
        let fmt = CVPixelBufferGetPixelFormatType(pb)
        if isStereoDisparity, fmt != kCVPixelFormatType_DisparityFloat16 { return false }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 0, h > 0 else { return false }

        let isDisparity = (fmt == kCVPixelFormatType_DisparityFloat16 || fmt == kCVPixelFormatType_DisparityFloat32)
        let srcElem: ElementType
        switch fmt {
        case kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat16, kCVPixelFormatType_OneComponent16Half:
            srcElem = .f16
        case kCVPixelFormatType_DepthFloat32, kCVPixelFormatType_DisparityFloat32, kCVPixelFormatType_OneComponent32Float:
            srcElem = .f32
        case kCVPixelFormatType_OneComponent8:
            srcElem = .u8
        default:
            AppLogger.warn("depth", "unsupported pixel format \(ColorScience.fourCC(fmt)) for \(name)")
            return false
        }

        let needsConvert = !isStereoDisparity && (isDisparity || (forceF16Metres && srcElem == .f32))
        let outElem: ElementType = needsConvert ? ((forceF16Metres || srcElem == .f16) ? .f16 : .f32) : srcElem
        let (px, ov1) = w.multipliedReportingOverflow(by: h)
        guard !ov1 else { return false }
        let (totalBytes, ov2) = px.multipliedReportingOverflow(by: outElem.byteSize)
        guard !ov2, totalBytes > 0, totalBytes <= Self.maxPendingBytes else { return false }

        let canAccept = lock.withLock {
            !closed && pendingFrames < Self.maxPendingFrames && pendingBytes <= Self.maxPendingBytes - totalBytes
        }
        guard canAccept else { return false }

        // Copy/convert while holding only the CVPixelBuffer read lock; unlock before enqueueing I/O.
        guard let packed = Self.copyPackedPixels(
            from: pb,
            width: w,
            height: h,
            srcElem: srcElem,
            outElem: outElem,
            isDisparity: isDisparity,
            needsConvert: needsConvert,
            totalBytes: totalBytes
        ) else {
            return false
        }

        return enqueue(packed, width: w, height: h, type: outElem, tHost: tHost, onComplete: onComplete)
    }

    private static func copyPackedPixels(
        from pb: CVPixelBuffer,
        width w: Int,
        height h: Int,
        srcElem: ElementType,
        outElem: ElementType,
        isDisparity: Bool,
        needsConvert: Bool,
        totalBytes: Int
    ) -> Data? {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(pb)

        var packed = Data(count: totalBytes)
        if needsConvert {
            packed.withUnsafeMutableBytes { dstRaw in
                if outElem == .f16 {
                    let dst = dstRaw.bindMemory(to: UInt16.self)
                    for y in 0..<h {
                        let rowPtr = base.advanced(by: y * bpr)
                        let dstRow = y * w
                        if srcElem == .f32 {
                            let src = rowPtr.assumingMemoryBound(to: Float.self)
                            for x in 0..<w {
                                let v = src[x]
                                let m: Float = isDisparity ? (v > 1e-4 && v.isFinite ? 1.0 / v : 0.0) : (v.isFinite ? v : 0.0)
                                dst[dstRow + x] = Float16(m).bitPattern
                            }
                        } else {
                            let src = rowPtr.assumingMemoryBound(to: UInt16.self)
                            for x in 0..<w {
                                let v = Float(Float16(bitPattern: src[x]))
                                let m: Float = (v > 1e-4 && v.isFinite) ? 1.0 / v : 0.0
                                dst[dstRow + x] = Float16(m).bitPattern
                            }
                        }
                    }
                } else {
                    let dst = dstRaw.bindMemory(to: Float.self)
                    for y in 0..<h {
                        let src = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
                        let dstRow = y * w
                        for x in 0..<w {
                            let v = src[x]
                            dst[dstRow + x] = (v > 1e-4 && v.isFinite) ? 1.0 / v : 0.0
                        }
                    }
                }
            }
            return packed
        }

        let rowBytes = w * srcElem.byteSize
        packed.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            if bpr == rowBytes {
                memcpy(dstBase, base, totalBytes)
            } else {
                for y in 0..<h {
                    memcpy(dstBase.advanced(by: y * rowBytes), base.advanced(by: y * bpr), rowBytes)
                }
            }
        }
        return packed
    }

    private func enqueue(
        _ data: Data,
        width: Int,
        height: Int,
        type: ElementType,
        tHost: Double,
        onComplete: (@Sendable (Bool) -> Void)? = nil
    ) -> Bool {
        let dataCount = data.count
        return lock.withLock {
            guard !closed,
                  pendingFrames < Self.maxPendingFrames,
                  pendingBytes <= Self.maxPendingBytes - dataCount else {
                return false
            }
            pendingFrames += 1
            pendingBytes += dataCount
            // Dispatch under `lock` so FIFO ordering relative to `close()` is strictly preserved.
            ioQueue.async { [self] in
                let encoded = data.withUnsafeBytes { raw -> Int? in
                    guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                    return self.encodeAndWriteOnQueue(src: p, srcSize: dataCount, width: width, height: height, type: type, tHost: tHost)
                }
                self.lock.withLock {
                    self.pendingFrames -= 1
                    self.pendingBytes -= dataCount
                    if let encoded {
                        self.offset += Int64(encoded)
                        self.frameCount += 1
                    }
                }
                onComplete?(encoded != nil)
            }
            return true
        }
    }

    /// Encodes and writes already-packed raw bytes (`f16`, `f32`, or `u8`) serialized on `ioQueue`.
    @discardableResult
    func appendRaw(_ data: Data, width: Int, height: Int, type: ElementType, tHost: Double) -> Bool {
        guard !isStereoDisparity || type == .f16 else { return false }
        guard width > 0, height > 0, tHost.isFinite else { return false }
        let (px, ov1) = width.multipliedReportingOverflow(by: height)
        guard !ov1 else { return false }
        let (expected, ov2) = px.multipliedReportingOverflow(by: type.byteSize)
        guard !ov2, data.count == expected else { return false }
        guard lock.withLock({ !closed }) else { return false }
        return ioQueue.sync {
            guard self.lock.withLock({ !self.closed }), self.binHandle != nil else { return false }
            let encoded = data.withUnsafeBytes { raw -> Int? in
                guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return self.encodeAndWriteOnQueue(src: p, srcSize: expected, width: width, height: height, type: type, tHost: tHost)
            }
            guard let encoded else { return false }
            self.lock.withLock {
                self.offset += Int64(encoded)
                self.frameCount += 1
            }
            return true
        }
    }

    /// Runs exclusively on `ioQueue`. Returns the encoded byte count written, or `nil` on failure.
    private func encodeAndWriteOnQueue(
        src: UnsafePointer<UInt8>,
        srcSize: Int,
        width: Int,
        height: Int,
        type: ElementType,
        tHost: Double
    ) -> Int? {
        guard let h = binHandle, srcSize > 0 else { return nil }
        let (curOffset, curFrame) = lock.withLock { (offset, frameCount) }
        var needed = srcSize + max(4096, srcSize / 4)
        var encoded = 0
        for _ in 0..<2 {
            if dstBuffer.count < needed {
                dstBuffer = [UInt8](repeating: 0, count: needed)
            }
            encoded = dstBuffer.withUnsafeMutableBufferPointer { dst in
                guard let dp = dst.baseAddress else { return 0 }
                return compression_encode_buffer(dp, dst.count, src, srcSize, scratch, COMPRESSION_LZFSE)
            }
            if encoded > 0 { break }
            needed *= 2
        }
        guard encoded >= 4 else {
            AppLogger.error("depth", "LZFSE encode failed for \(name) (\(srcSize) B)")
            return nil
        }

        // Write `.bin` first; NEVER advance offset or emit CSV row if write fails.
        do {
            try dstBuffer.withUnsafeBytes { raw in
                guard let basePtr = raw.baseAddress else {
                    throw AsyncTableWriter.WriterError.openFailed(binURL.path)
                }
                let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: basePtr), count: encoded, deallocator: .none)
                try h.write(contentsOf: slice)
            }
        } catch {
            lock.withLock { _lastError = error }
            // Rewind any partial write so subsequent depth frames never shift offsets.
            try? h.truncate(atOffset: UInt64(curOffset))
            try? h.seek(toOffset: UInt64(curOffset))
            AppLogger.error("depth", "write failed for \(binURL.lastPathComponent): \(error.localizedDescription)")
            return nil
        }

        // Keep relative disparity out of the metric reader's ElementType vocabulary.
        let indexType = isStereoDisparity ? "disparity_f16" : type.rawValue
        let row = "\(curFrame),\(WitnessCSV.fmt(tHost, decimals: 6)),\(curOffset),\(encoded),\(width),\(height),\(indexType)"
        guard index.appendRawRow(row) else {
            // Rewind file length and cursor back to prior offset if CSV rejected row.
            try? h.truncate(atOffset: UInt64(curOffset))
            try? h.seek(toOffset: UInt64(curOffset))
            return nil
        }

        let now = CFAbsoluteTimeGetCurrent()
        if now - lastSyncTime >= 2.0 {
            do {
                try h.synchronize()
                lastSyncTime = now
            } catch {
                lock.withLock { if _lastError == nil { _lastError = error } }
                AppLogger.error("depth", "sync failed for \(binURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return encoded
    }

    private func finishBinOnQueue() {
        guard let h = binHandle else { return }
        // AVDepthData.cameraCalibrationData is optional, even on an otherwise valid stream.
        let fallback = lock.withLock { !wroteCalibration && frameCount > 0 ? firstProvenance : [:] }
        if !fallback.isEmpty {
            SafeJSON.write(fallback, to: directory.appending(path: "\(name)_camera.json"))
        }
        do {
            try h.synchronize()
        } catch {
            lock.withLock { if _lastError == nil { _lastError = error } }
            AppLogger.error("depth", "close sync failed for \(binURL.lastPathComponent): \(error.localizedDescription)")
        }
        try? h.close()
        binHandle = nil
    }

    func close() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.withLock {
                closed = true
                ioQueue.async { [self] in
                    self.finishBinOnQueue()
                    cont.resume()
                }
            }
        }
        await index.close()
    }

    func closeSync() {
        lock.withLock { closed = true }
        ioQueue.sync {
            self.finishBinOnQueue()
        }
        index.closeSync()
    }
}

/// Bounds-checked LZFSE reader for `.witness` `f16`/`f32`/`u8` depth and confidence streams.
enum DepthBufferReader {
    struct Entry: Equatable, Sendable {
        let frame: Int
        let tHost: Double
        let offset: Int64
        let bytes: Int
        let width: Int
        let height: Int
        let type: DepthBufferFile.ElementType
    }

    static func readIndex(csvURL: URL) -> [Entry] {
        guard let text = try? String(contentsOf: csvURL, encoding: .utf8) else { return [] }
        var out: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count == 7,
                  let frame = Int(cols[0]),
                  let t = Double(cols[1]), t.isFinite,
                  let off = Int64(cols[2]), off >= 0,
                  let bytes = Int(cols[3]), bytes >= 4,
                  let w = Int(cols[4]), w > 0, w <= 16_384,
                  let h = Int(cols[5]), h > 0, h <= 16_384,
                  let type = DepthBufferFile.ElementType(rawValue: String(cols[6])) else { continue }
            out.append(Entry(frame: frame, tHost: t, offset: off, bytes: bytes, width: w, height: h, type: type))
        }
        return out
    }

    /// Decodes a single standalone LZFSE frame with strict bounds and overflow checks.
    static func decodeRaw(binURL: URL, entry: Entry) -> Data? {
        let maxCompressedBytes = 64 * 1024 * 1024
        guard entry.width > 0,
              entry.height > 0,
              entry.offset >= 0,
              entry.bytes >= 4,
              entry.bytes <= maxCompressedBytes else { return nil }
        let (px, ov1) = entry.width.multipliedReportingOverflow(by: entry.height)
        guard !ov1, px > 0, px <= 64_000_000 else { return nil }
        let (expectedBytes, ov2) = px.multipliedReportingOverflow(by: entry.type.byteSize)
        guard !ov2, expectedBytes <= 256 * 1024 * 1024 else { return nil }

        guard let h = try? FileHandle(forReadingFrom: binURL) else { return nil }
        defer { try? h.close() }
        guard let fileSize = try? h.seekToEnd() else { return nil }
        let off = UInt64(entry.offset)
        let len = UInt64(entry.bytes)
        guard off <= fileSize, len <= fileSize - off else { return nil }
        guard (try? h.seek(toOffset: off)) != nil,
              let compressed = try? h.read(upToCount: entry.bytes),
              compressed.count == entry.bytes else { return nil }

        return decompressLZFSE(compressed, expectedBytes: expectedBytes)
    }

    static func decompressLZFSE(_ compressed: Data, expectedBytes: Int) -> Data? {
        guard expectedBytes > 0, expectedBytes < Int.max, compressed.count >= 4 else { return nil }
        // Require the 4-byte LZFSE end-of-stream trailer (`bvx$`) to reject truncated streams.
        let end = compressed.endIndex
        guard compressed[end - 4] == 0x62,
              compressed[end - 3] == 0x76,
              compressed[end - 2] == 0x78,
              compressed[end - 1] == 0x24 else { return nil }

        // Allocate 1 sentinel byte so `compression_decode_buffer` reveals payloads larger than `expectedBytes`.
        let dstCapacity = expectedBytes + 1
        var out = Data(count: dstCapacity)
        let scratchSize = max(1, compression_decode_scratch_buffer_size(COMPRESSION_LZFSE))
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: scratchSize)
        defer { scratch.deallocate() }

        let decoded = out.withUnsafeMutableBytes { dst -> Int in
            compressed.withUnsafeBytes { src -> Int in
                guard let dp = dst.bindMemory(to: UInt8.self).baseAddress,
                      let sp = src.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dp, dstCapacity, sp, compressed.count, scratch, COMPRESSION_LZFSE)
            }
        }
        guard decoded == expectedBytes else { return nil }
        out.removeLast()
        return out
    }

    /// Loads a decoded `DepthFrameData` (with optional matching confidence map) for `stream` at `index`.
    static func loadFrame(stream: DepthStreamRef, index: Int) -> DepthFrameData? {
        let entries = readIndex(csvURL: stream.csvURL)
        guard entries.indices.contains(index) else { return nil }
        let entry = entries[index]
        guard let raw = decodeRaw(binURL: stream.binURL, entry: entry) else { return nil }
        let count = entry.width * entry.height
        var metres = [Float](repeating: 0, count: count)
        var minM: Float = .infinity
        var maxM: Float = 0
        var valid = 0

        raw.withUnsafeBytes { ptr in
            switch entry.type {
            case .f16:
                let src = ptr.bindMemory(to: UInt16.self)
                for i in 0..<count {
                    let v = Float(Float16(bitPattern: src[i]))
                    if v.isFinite && v > 0.001 && v < 1000 {
                        metres[i] = v
                        if v < minM { minM = v }
                        if v > maxM { maxM = v }
                        valid += 1
                    } else {
                        metres[i] = 0
                    }
                }
            case .f32:
                let src = ptr.bindMemory(to: Float.self)
                for i in 0..<count {
                    let v = src[i]
                    if v.isFinite && v > 0.001 && v < 1000 {
                        metres[i] = v
                        if v < minM { minM = v }
                        if v > maxM { maxM = v }
                        valid += 1
                    } else {
                        metres[i] = 0
                    }
                }
            case .u8:
                let src = ptr.bindMemory(to: UInt8.self)
                for i in 0..<count {
                    let v = Float(src[i])
                    metres[i] = v
                    if v < minM { minM = v }
                    if v > maxM { maxM = v }
                    valid += 1
                }
            }
        }

        var confidence: [UInt8]?
        if let cBin = stream.confidenceBinURL, let cCSV = stream.confidenceCSVURL {
            let cEntries = readIndex(csvURL: cCSV)
            let matched: Entry? = {
                if let exact = cEntries.first(where: { $0.frame == entry.frame && abs($0.tHost - entry.tHost) <= 0.02 }) {
                    return exact
                }
                if let nearest = cEntries.min(by: { abs($0.tHost - entry.tHost) < abs($1.tHost - entry.tHost) }),
                   abs(nearest.tHost - entry.tHost) <= 0.02 {
                    return nearest
                }
                return nil
            }()
            if let ce = matched,
               ce.width == entry.width, ce.height == entry.height, ce.type == .u8,
               let cRaw = decodeRaw(binURL: cBin, entry: ce), cRaw.count == count {
                confidence = Array(cRaw)
            }
        }

        return DepthFrameData(
            index: index,
            tHost: entry.tHost,
            width: entry.width,
            height: entry.height,
            metres: metres,
            confidence: confidence,
            minM: minM.isFinite ? minM : 0,
            maxM: maxM,
            validFraction: count > 0 ? Float(valid) / Float(count) : 0
        )
    }
}
