import Foundation
import CryptoKit
import zlib

enum ZipArchiveError: Error, LocalizedError, Equatable {
    case notEnoughSpace(needed: Int64, available: Int64)
    case unsafePath(String)
    case nothingToExport
    case unreadable(String)
    case changedWhileExporting(String)

    var errorDescription: String? {
        switch self {
        case .notEnoughSpace(let needed, let available):
            "Needs \(Formatters.bytes(needed)) free. \(Formatters.bytes(available)) available."
        case .unsafePath(let path): "The file name “\(path)” can't be stored in a ZIP."
        case .nothingToExport: "There are no files to export."
        case .unreadable(let name): "\(name) couldn't be read."
        case .changedWhileExporting(let name): "\(name) changed while it was being exported. Try again."
        }
    }
}

/// Streams a ZIP straight from the source files: no staging copy, STORE only, ZIP64 when needed.
enum ZipArchiveWriter {
    struct Entry: Sendable {
        enum Source: Sendable { case file(URL), data(Data) }
        var path: String
        var source: Source
    }

    static func write(_ entries: [Entry], to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        try await write(entries, to: url, forceZIP64: false, progress: progress)
    }

    /// `forceZIP64` writes ZIP64 records for small archives too, so the format can be checked without a 4 GB file.
    static func write(
        _ entries: [Entry],
        to url: URL,
        forceZIP64: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let work = Task.detached(priority: .userInitiated) {
            try writeArchive(entries, to: url, forceZIP64: forceZIP64, progress: progress)
        }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    // MARK: - Paths

    /// Forward slashes, no leading slash, no `.` parts. Returns nil for files that never belong in an export.
    static func cleanPath(_ raw: String) throws -> String? {
        let parts = raw
            .replacingOccurrences(of: "\\", with: "/")
            .precomposedStringWithCanonicalMapping
            .split(separator: "/", omittingEmptySubsequences: true)
            .filter { $0 != "." }
        guard !parts.contains(".."), let name = parts.last else { throw ZipArchiveError.unsafePath(raw) }
        if name == ".DS_Store" || name.hasSuffix(".part") { return nil }
        let path = parts.joined(separator: "/")
        guard path.utf8.count <= 0xFFFF, !path.unicodeScalars.contains("\0") else { throw ZipArchiveError.unsafePath(raw) }
        return path
    }

    // MARK: - Archive

    private static let chunkSize = 1_048_576
    private static let max32: UInt64 = 0xFFFF_FFFF

    private struct Item {
        let name: Data
        let path: String
        let source: Entry.Source
        let size: UInt64
        let modified: Date
        var crc: UInt32 = 0
        var offset: UInt64 = 0
    }

    private static func plan(_ entries: [Entry]) throws -> [Item] {
        var items: [Item] = []
        items.reserveCapacity(entries.count)
        var seen: Set<String> = []
        for entry in entries {
            guard let path = try cleanPath(entry.path), seen.insert(path).inserted else { continue }
            switch entry.source {
            case .data(let data):
                items.append(Item(name: Data(path.utf8), path: path, source: entry.source, size: UInt64(data.count), modified: .now))
            case .file(let url):
                var info = stat()
                guard url.isFileURL, BundleFile.isDirectory(url.deletingLastPathComponent()),
                      Darwin.lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0 else {
                    if BundleFile.hasUnexpectedType(url) { continue }
                    throw ZipArchiveError.unreadable(url.lastPathComponent)
                }
                items.append(Item(
                    name: Data(path.utf8), path: path, source: entry.source, size: UInt64(info.st_size),
                    modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
                ))
            }
        }
        guard !items.isEmpty else { throw ZipArchiveError.nothingToExport }
        return items
    }

    static func checkFreeSpace(for bytes: Int64, at directory: URL) throws {
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let values = try? directory.resourceValues(forKeys: keys) else { return }
        // Some volumes, such as external drives, report 0 for important usage.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        guard let available = important > 0 ? important : values.volumeAvailableCapacity.map(Int64.init) else { return }
        if available < bytes { throw ZipArchiveError.notEnoughSpace(needed: bytes, available: available) }
    }

    private static func writeArchive(
        _ entries: [Entry],
        to url: URL,
        forceZIP64: Bool,
        progress: @escaping @Sendable (Double) -> Void
    ) throws -> URL {
        var items = try plan(entries)
        let totalBytes = SafeNumber.sum(items.lazy.map { Int(clamping: $0.size) })
        let overhead = items.reduce(256) { SafeNumber.add($0, 200 + 2 * $1.name.count) }
        let archiveBytes = SafeNumber.add(totalBytes, overhead)
        guard archiveBytes < Int.max else { throw ZipArchiveError.unreadable(url.lastPathComponent) }

        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try checkFreeSpace(for: Int64(archiveBytes), at: folder)

        let temp = folder.appending(path: ".witness-zip-\(UUID().uuidString).tmp")
        let output = try Output(url: temp)
        var finished = false
        defer {
            output.close()
            if !finished { unlink(temp.path) }
        }

        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: chunkSize, alignment: 16)
        defer { buffer.deallocate() }

        var doneBytes: UInt64 = 0
        var lastReported = -1.0
        func report() {
            let fraction = totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : 0
            if fraction - lastReported >= 0.004 {
                lastReported = fraction
                progress(fraction)
            }
        }
        report()

        var skipped = Set<String>()
        for index in items.indices {
            try Task.checkCancellation()
            items[index].offset = output.position
            let item = items[index]
            let big = forceZIP64 || item.size >= max32
            let header = localHeader(item, zip64: big)

            var crc = crc32(0, nil, 0)
            func add(_ bytes: UnsafeRawBufferPointer) throws {
                crc = crc32(crc, bytes.bindMemory(to: UInt8.self).baseAddress, uInt(bytes.count))
                try output.write(bytes)
                doneBytes += UInt64(bytes.count)
                report()
            }

            switch item.source {
            case .data(let data):
                try output.write(header)
                try data.withUnsafeBytes { raw in
                    var start = 0
                    while start < raw.count {
                        try Task.checkCancellation()
                        let end = min(raw.count, start + chunkSize)
                        try add(UnsafeRawBufferPointer(rebasing: raw[start..<end]))
                        start = end
                    }
                }
            case .file(let source):
                // A file may have become a link since planning. Skip it before writing either header.
                guard let handle = try? BundleFile.openRegular(source) else {
                    guard BundleFile.hasUnexpectedType(source) else {
                        throw ZipArchiveError.unreadable(source.lastPathComponent)
                    }
                    skipped.insert(item.path)
                    continue
                }
                defer { try? handle.close() }
                let fd = handle.fileDescriptor
                try output.write(header)
                var remaining = item.size
                while true {
                    try Task.checkCancellation()
                    let count = read(fd, buffer.baseAddress, chunkSize)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw ZipArchiveError.unreadable(source.lastPathComponent)
                    }
                    if count == 0 { break }
                    guard UInt64(count) <= remaining else { throw ZipArchiveError.changedWhileExporting(source.lastPathComponent) }
                    remaining -= UInt64(count)
                    try add(UnsafeRawBufferPointer(rebasing: buffer[0..<count]))
                }
                guard remaining == 0 else { throw ZipArchiveError.changedWhileExporting(source.lastPathComponent) }
            }

            items[index].crc = UInt32(truncatingIfNeeded: crc)
            // The sizes are already right; only the CRC was unknown when the header was written.
            var patch = Data()
            patch.le32(items[index].crc)
            try output.overwrite(patch, at: item.offset + 14)
        }

        if !skipped.isEmpty {
            items.removeAll { skipped.contains($0.path) }
            guard !items.isEmpty else { throw ZipArchiveError.nothingToExport }
        }
        let directoryOffset = output.position
        var usedZIP64 = forceZIP64
        for item in items {
            let (header, zip64) = centralHeader(item, forceZIP64: forceZIP64)
            usedZIP64 = usedZIP64 || zip64
            try output.write(header)
        }
        let directorySize = output.position - directoryOffset
        try output.write(endRecords(
            count: UInt64(items.count),
            directorySize: directorySize,
            directoryOffset: directoryOffset,
            zip64: usedZIP64 || items.count >= 0xFFFF || directorySize >= max32 || directoryOffset >= max32,
            forced: forceZIP64
        ))
        try output.finish()

        try Task.checkCancellation()
        guard rename(temp.path, url.path) == 0 else { throw posixError() }
        finished = true
        progress(1)
        return url
    }

    // MARK: - Records (APPNOTE 4.3 and 4.5)

    private static func localHeader(_ item: Item, zip64: Bool) -> Data {
        var d = Data()
        let (time, date) = dosDateTime(item.modified)
        d.le32(0x0403_4B50)
        d.le16(zip64 ? 45 : 20)
        d.le16(1 << 11) // UTF-8 names
        d.le16(0) // STORE
        d.le16(time)
        d.le16(date)
        d.le32(0) // CRC-32, filled in after streaming
        let size = zip64 ? UInt32.max : UInt32(item.size)
        d.le32(size)
        d.le32(size)
        d.le16(UInt16(item.name.count))
        d.le16(zip64 ? 20 : 0)
        d.append(item.name)
        if zip64 {
            d.le16(0x0001)
            d.le16(16)
            d.le64(item.size)
            d.le64(item.size)
        }
        return d
    }

    private static func centralHeader(_ item: Item, forceZIP64: Bool) -> (Data, zip64: Bool) {
        let bigSize = forceZIP64 || item.size >= max32
        let bigOffset = forceZIP64 || item.offset >= max32
        // Only the fields whose 32-bit slot is 0xFFFFFFFF, in this order.
        var extra = Data()
        if bigSize {
            extra.le64(item.size)
            extra.le64(item.size)
        }
        if bigOffset { extra.le64(item.offset) }

        var d = Data()
        let (time, date) = dosDateTime(item.modified)
        let version: UInt16 = extra.isEmpty ? 20 : 45
        d.le32(0x0201_4B50)
        d.le16(3 << 8 | version) // made on Unix
        d.le16(version)
        d.le16(1 << 11)
        d.le16(0)
        d.le16(time)
        d.le16(date)
        d.le32(item.crc)
        let size = bigSize ? UInt32.max : UInt32(item.size)
        d.le32(size)
        d.le32(size)
        d.le16(UInt16(item.name.count))
        d.le16(extra.isEmpty ? 0 : UInt16(extra.count + 4))
        d.le16(0) // comment
        d.le16(0) // disk
        d.le16(0) // internal attributes
        d.le32(0o100644 << 16) // regular file, rw-r--r--
        d.le32(bigOffset ? UInt32.max : UInt32(item.offset))
        d.append(item.name)
        if !extra.isEmpty {
            d.le16(0x0001)
            d.le16(UInt16(extra.count))
            d.append(extra)
        }
        return (d, !extra.isEmpty)
    }

    private static func endRecords(count: UInt64, directorySize: UInt64, directoryOffset: UInt64, zip64: Bool, forced: Bool) -> Data {
        var d = Data()
        if zip64 {
            d.le32(0x0606_4B50)
            d.le64(44) // size of the rest of this record
            d.le16(3 << 8 | 45)
            d.le16(45)
            d.le32(0)
            d.le32(0)
            d.le64(count)
            d.le64(count)
            d.le64(directorySize)
            d.le64(directoryOffset)

            d.le32(0x0706_4B50)
            d.le32(0)
            d.le64(directoryOffset + directorySize)
            d.le32(1)
        }
        let count16 = forced ? UInt16.max : UInt16(min(count, 0xFFFF))
        d.le32(0x0605_4B50)
        d.le16(0)
        d.le16(0)
        d.le16(count16)
        d.le16(count16)
        d.le32(forced ? .max : UInt32(min(directorySize, max32)))
        d.le32(forced ? .max : UInt32(min(directoryOffset, max32)))
        d.le16(0)
        return d
    }

    private static func dosDateTime(_ date: Date) -> (time: UInt16, date: UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = c.year ?? 1980
        guard year >= 1980 else { return (0, 1 << 5 | 1) }
        guard year <= 2107 else { return (0xBF7D, 0xFF9F) }
        let time = (c.hour ?? 0) << 11 | (c.minute ?? 0) << 5 | (c.second ?? 0) / 2
        let day = (year - 1980) << 9 | (c.month ?? 1) << 5 | (c.day ?? 1)
        return (UInt16(time), UInt16(day))
    }

    // MARK: - Output

    fileprivate static func posixError() -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private final class Output {
        private var fd: Int32
        private(set) var position: UInt64 = 0

        init(url: URL) throws {
            fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if fd < 0 { throw posixError() }
        }

        func write(_ data: Data) throws {
            try data.withUnsafeBytes { try write($0) }
        }

        func write(_ bytes: UnsafeRawBufferPointer) throws {
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.write(fd, bytes.baseAddress! + sent, bytes.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw posixError()
                }
                sent += n
            }
            position += UInt64(bytes.count)
        }

        func overwrite(_ data: Data, at offset: UInt64) throws {
            let n = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, data.count, off_t(offset)) }
            guard n == data.count else { throw posixError() }
        }

        /// Reports a failed close, which can be the first sign of a full or removed drive.
        func finish() throws {
            let old = fd
            fd = -1
            if Darwin.close(old) != 0 { throw posixError() }
        }

        func close() {
            if fd >= 0 { Darwin.close(fd) }
            fd = -1
        }
    }
}

private extension Data {
    mutating func le16(_ v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le32(_ v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func le64(_ v: UInt64) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
}

enum LocationScrubError: Error, LocalizedError, Equatable {
    case unreadable(String)
    var errorDescription: String? {
        switch self {
        case .unreadable(let file): "Location couldn't be removed from \(file), so nothing was exported."
        }
    }
}

/// Removes coordinates from exported copies. The recording itself is never changed.
enum LocationScrubber {
    struct Edits: Sendable {
        var replacing: [String: Data] = [:]
        var omitting: Set<String> = []
    }

    private static let infoPath = "info.json"
    private static let sunPath = "metadata/sun.json"
    private static let headingPath = "sensors/attitude_heading.csv"
    private static let altitudePath = "sensors/altitude_abs.csv"
    private static let headingColumns = ["lat", "lon", "alt_m"]

    // Recovery keeps the unparseable original, adding a suffix on subsequent recoveries.
    private static func infoBackups(in bundleURL: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: bundleURL.path).filter { name in
            name == "info.json.corrupt.bak" || (name.hasPrefix("info.json.corrupt-") && name.hasSuffix(".bak"))
        }
    }

    static func hasLocation(in bundleURL: URL) -> Bool {
        func hasCoordinates(_ any: Any?) -> Bool {
            guard let d = any as? [String: Any],
                  let lat = (d["latitude"] as? NSNumber)?.doubleValue,
                  let lon = (d["longitude"] as? NSNumber)?.doubleValue else { return false }
            return lat.isFinite && lon.isFinite
        }
        guard let backups = try? infoBackups(in: bundleURL), backups.isEmpty else { return true }
        for path in [infoPath, sunPath, headingPath, altitudePath] {
            if BundleFile.hasUnexpectedType(bundleURL.appending(path: path)) { return true }
        }
        if let info = SafeJSON.readDictionary(from: bundleURL.appending(path: infoPath)),
           hasCoordinates(info["place"]) || hasCoordinates(info["sun"]) { return true }
        if hasCoordinates(SafeJSON.readDictionary(from: bundleURL.appending(path: sunPath))) { return true }
        return hasValue(in: bundleURL.appending(path: headingPath), columns: headingColumns)
            || hasValue(in: bundleURL.appending(path: altitudePath), columns: ["altitude_m"])
    }

    /// Throws rather than let a file through that could still hold coordinates.
    static func edits(for bundleURL: URL) throws -> Edits {
        var edits = Edits(omitting: Set(try infoBackups(in: bundleURL)))

        let infoURL = bundleURL.appending(path: infoPath)
        switch SafeJSON.readDictionaryResult(from: infoURL) {
        case .missing: break
        case .readError where BundleFile.hasUnexpectedType(infoURL) && !BundleFile.isDirectory(infoURL):
            edits.omitting.insert(infoPath)
        case .readError, .parseError: throw LocationScrubError.unreadable(infoPath)
        case .value(let info):
            var clean = strip(info) as? [String: Any] ?? [:]
            clean["place"] = nil
            if let sun = clean["sun"] as? [String: Any] { clean["sun"] = roundedSun(sun) }
            if !NSDictionary(dictionary: clean).isEqual(to: info) {
                edits.replacing[infoPath] = try jsonData(clean)
            }
        }

        switch SafeJSON.readDictionaryResult(from: bundleURL.appending(path: sunPath)) {
        case .missing: break
        case .readError, .parseError: edits.omitting.insert(sunPath)
        case .value(let sun):
            edits.replacing[sunPath] = try jsonData(roundedSun(strip(sun) as? [String: Any] ?? [:]))
        }

        let headingURL = bundleURL.appending(path: headingPath)
        // A link is left out. Anything else that exists is cleaned, or the export stops.
        // A folder here could hold files of its own, so it stops the export too.
        if BundleFile.hasUnexpectedType(headingURL), !BundleFile.isDirectory(headingURL) {
            edits.omitting.insert(headingPath)
        } else if FileManager.default.fileExists(atPath: headingURL.path) {
            guard let handle = try? BundleFile.openRegular(headingURL) else { throw LocationScrubError.unreadable(headingPath) }
            defer { try? handle.close() }
            guard let data = try? handle.readToEnd() ?? Data() else { throw LocationScrubError.unreadable(headingPath) }
            let clean = emptyingColumns(headingColumns, in: data)
            if clean != data { edits.replacing[headingPath] = clean }
        }

        let altitudeURL = bundleURL.appending(path: altitudePath)
        if BundleFile.hasUnexpectedType(altitudeURL) || FileManager.default.fileExists(atPath: altitudeURL.path) {
            edits.omitting.insert(altitudePath)
        }

        if !edits.replacing.isEmpty || !edits.omitting.isEmpty { try updateManifest(in: bundleURL, &edits) }
        return edits
    }

    /// Sun direction without the place or exact times that would reveal it.
    static func publicSun(_ sun: SunPositionInfo) -> [String: Any] {
        roundedSun(strip(SafeJSON.dictionary(from: sun) ?? [:]) as? [String: Any] ?? [:])
    }

    // MARK: - JSON

    private static let privateKeys: Set<String> = [
        "latitude", "longitude", "altitudem", "sunriseutc", "sunsetutc", "solarnoonutc",
    ]

    private static func plain(_ key: String) -> String {
        key.lowercased().replacingOccurrences(of: "_", with: "")
    }

    private static func strip(_ value: Any) -> Any {
        if let d = value as? [String: Any] {
            return d.reduce(into: [String: Any]()) { out, pair in
                if !privateKeys.contains(plain(pair.key)) { out[pair.key] = strip(pair.value) }
            }
        }
        if let a = value as? [Any] { return a.map(strip) }
        return value
    }

    /// An exact sun angle plus an exact time can be worked back to a place. Whole degrees and two
    /// decimals keep the shadows looking the same.
    private static func roundedSun(_ sun: [String: Any]) -> [String: Any] {
        var out = sun
        for (key, value) in sun {
            let name = plain(key)
            if let list = value as? [Any], name.hasPrefix("direction") {
                out[key] = list.compactMap { ($0 as? NSNumber)?.doubleValue }.map { ($0 * 100).rounded() / 100 + 0 }
            } else if name.hasSuffix("deg"), let n = (value as? NSNumber)?.doubleValue {
                let isBearing = name.hasPrefix("azimuth") || name.contains("heading")
                out[key] = SafeNumber.int(n).map { isBearing && $0 == 360 ? 0 : $0 }
            }
        }
        return out
    }

    private static func jsonData(_ object: [String: Any]) throws -> Data {
        var data = try SafeJSON.data(from: object, pretty: true, keepNulls: true)
        data.append(0x0A)
        return data
    }

    // MARK: - CSV

    private static func hasValue(in url: URL, columns: [String]) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        var indexes: [Int]?
        for line in text.split(whereSeparator: \.isNewline) {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            guard let known = indexes else {
                indexes = columns.compactMap { name in cells.firstIndex { $0 == name } }
                continue
            }
            if known.contains(where: { $0 < cells.count && Double(cells[$0]).map(\.isFinite) == true }) { return true }
        }
        return false
    }

    /// Keeps every row, column and line ending; only the named cells become empty.
    static func emptyingColumns(_ names: [String], in data: Data) -> Data {
        var out = Data(capacity: data.count)
        var indexes: Set<Int>?
        var column = 0
        var header: [String] = []
        var cell: [UInt8] = []
        for byte in data {
            let isBreak = byte == 0x0A || byte == 0x0D
            guard let hidden = indexes else {
                // The header row, copied as it is.
                out.append(byte)
                if byte == 0x2C || isBreak {
                    header.append(String(decoding: cell, as: UTF8.self))
                    cell = []
                    if isBreak { indexes = Set(names.compactMap(header.firstIndex(of:))) }
                } else {
                    cell.append(byte)
                }
                continue
            }
            if isBreak {
                column = 0
                out.append(byte)
            } else if byte == 0x2C {
                column += 1
                out.append(byte)
            } else if !hidden.contains(column) {
                out.append(byte)
            }
        }
        return out
    }

    // MARK: - Manifest

    private static func updateManifest(in bundleURL: URL, _ edits: inout Edits) throws {
        let name = ManifestEngine.filename
        switch SafeJSON.readDictionaryResult(from: bundleURL.appending(path: name)) {
        case .missing: return
        case .readError, .parseError: edits.omitting.insert(name)
        case .value(var manifest):
            guard var files = manifest["files"] as? [[String: Any]] else {
                edits.omitting.insert(name)
                return
            }
            files.removeAll { edits.omitting.contains($0["path"] as? String ?? "") }
            for index in files.indices {
                guard let path = files[index]["path"] as? String, let data = edits.replacing[path] else { continue }
                files[index]["bytes"] = data.count
                files[index]["sha256"] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            }
            var total = 0
            for file in files {
                guard let number = file["bytes"] as? NSNumber, let bytes = Int(exactly: number),
                      bytes >= 0, bytes < Int.max - total else {
                    edits.omitting.insert(name)
                    return
                }
                total += bytes
            }
            manifest["files"] = files
            manifest["total_bytes"] = total
            edits.replacing[name] = try jsonData(manifest)
        }
    }
}
