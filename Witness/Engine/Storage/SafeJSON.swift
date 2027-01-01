import Darwin
import Foundation

/// Bundle paths can be replaced with links between a directory scan and a read or repair.
enum BundleFile {
    static func isDirectory(_ url: URL, orMissing: Bool = false) -> Bool {
        guard url.isFileURL else { return false }
        var info = stat()
        guard Darwin.lstat(url.path, &info) == 0 else { return orMissing && errno == ENOENT }
        return info.st_mode & S_IFMT == S_IFDIR
    }

    static func isRegular(_ url: URL, minBytes: Int64 = 0, maxBytes: Int = .max) -> Bool {
        var info = stat()
        return url.isFileURL && Darwin.lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
            && info.st_size >= minBytes && info.st_size <= maxBytes
    }

    /// Only a confirmed non-directory parent or non-regular file is safe to skip.
    /// A failed lookup can mean a missing file or a disconnected drive.
    static func hasUnexpectedType(_ url: URL) -> Bool {
        var info = stat()
        guard url.isFileURL, Darwin.lstat(url.deletingLastPathComponent().path, &info) == 0 else { return false }
        if info.st_mode & S_IFMT != S_IFDIR { return true }
        return Darwin.lstat(url.path, &info) == 0 && info.st_mode & S_IFMT != S_IFREG
    }

    /// Check the opened descriptor, without blocking on FIFOs or truncating before validation.
    static func openRegular(_ url: URL, flags: Int32 = O_RDONLY, maxBytes: Int? = nil) throws -> FileHandle {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        guard isDirectory(url.deletingLastPathComponent(), orMissing: true) else { throw CocoaError(.fileReadNoPermission) }
        let fd = Darwin.open(url.path, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            Darwin.close(fd)
            throw CocoaError(.fileReadUnknown)
        }
        // In-place journal and CSV repairs must not change another hard link's contents.
        if flags & O_ACCMODE != O_RDONLY, info.st_nlink > 1 {
            Darwin.close(fd)
            throw CocoaError(.fileWriteNoPermission)
        }
        if let maxBytes, info.st_size > maxBytes {
            Darwin.close(fd)
            throw CocoaError(.fileReadTooLarge)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func readUTF8(_ url: URL) -> String? {
        guard let handle = try? openRegular(url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.readToEnd() else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Safe, deterministic JSON I/O and collision-free `.witness` bundle folder creation.
/// Recursively sanitizes `NaN`/`Inf` (logging a warning instead of silently dropping the file)
/// and omits `nil` optionals / `NSNull` dictionary entries for compatibility with strict JSON readers.
enum SafeJSON {
    // The clock report holds up to 14,400 anchors (a few MiB); scripts start at <= 1 MiB.
    static let maxReadBytes = 16 * 1024 * 1024

    enum Error: Swift.Error, LocalizedError {
        case invalidTopLevel
        case encodingFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidTopLevel: "Top-level JSON value must be a dictionary or array."
            case .encodingFailed(let msg): "Failed to encode JSON: \(msg)"
            }
        }
    }

    /// Recursively sanitizes any Foundation/Swift JSON-like value.
    /// - `NaN` / `±Inf` become `0.0` (or `nonFiniteReplacement`) and increment `sanitizedCount`.
    /// - `nil` optionals and `NSNull` inside dictionaries are omitted (unless `keepNulls` is `true`).
    /// - `NSNull` / `nil` inside arrays are omitted when `keepNulls == false`.
    static func sanitize(
        _ value: Any,
        path: String = "$",
        keepNulls: Bool = false,
        nonFiniteReplacement: Double = 0.0,
        sanitizedCount: inout Int
    ) -> Any? {
        // Unwrap Swift Optional<T> boxed inside Any.
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional {
            guard let child = mirror.children.first else {
                return keepNulls ? NSNull() : nil
            }
            return sanitize(child.value, path: path, keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount)
        }

        if value is NSNull {
            return keepNulls ? NSNull() : nil
        }

        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                if let clean = sanitize(v, path: "\(path).\(k)", keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount) {
                    out[k] = clean
                }
            }
            return out
        }

        if let arr = value as? [Any] {
            var out: [Any] = []
            out.reserveCapacity(arr.count)
            for (i, v) in arr.enumerated() {
                if let clean = sanitize(v, path: "\(path)[\(i)]", keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &sanitizedCount) {
                    out.append(clean)
                }
            }
            return out
        }

        if let s = value as? String { return s }
        // Distinguish CFBoolean from numeric NSNumber (including 0/1) so integers never flip to Bool.
        if type(of: value) == Bool.self, let b = value as? Bool { return b }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return num.boolValue }
            let objCType = String(cString: num.objCType)
            if objCType == "f" || objCType == "d" {
                let d = num.doubleValue
                if !d.isFinite {
                    sanitizedCount += 1
                    AppLogger.warn("json", "sanitized non-finite float (\(d)) at \(path)")
                    return nonFiniteReplacement
                }
                return d
            }
            return num
        }
        if let d = value as? Double {
            if d.isFinite { return d }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite Double (\(d)) at \(path)")
            return nonFiniteReplacement
        }
        if let f = value as? Float {
            if f.isFinite { return Double(f) }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite Float (\(f)) at \(path)")
            return nonFiniteReplacement
        }
        if let cg = value as? CGFloat {
            let d = Double(cg)
            if d.isFinite { return d }
            sanitizedCount += 1
            AppLogger.warn("json", "sanitized non-finite CGFloat (\(d)) at \(path)")
            return nonFiniteReplacement
        }

        if let url = value as? URL { return url.path }
        if let uuid = value as? UUID { return uuid.uuidString }
        if let date = value as? Date { return isoFormatter.string(from: date) }

        return String(describing: value)
    }

    static func data(
        from object: Any,
        pretty: Bool = true,
        keepNulls: Bool = false,
        nonFiniteReplacement: Double = 0.0
    ) throws -> Data {
        var count = 0
        guard let clean = sanitize(object, keepNulls: keepNulls, nonFiniteReplacement: nonFiniteReplacement, sanitizedCount: &count),
              clean is [String: Any] || clean is [Any],
              JSONSerialization.isValidJSONObject(clean) else {
            throw Error.invalidTopLevel
        }
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        return try JSONSerialization.data(withJSONObject: clean, options: opts)
    }

    /// Atomically writes a sanitized dictionary or array to `url` (creating parent directories if needed).
    @discardableResult
    static func write(
        _ object: Any,
        to url: URL,
        pretty: Bool = true,
        keepNulls: Bool = false
    ) -> Bool {
        do {
            try writeThrowing(object, to: url, pretty: pretty, keepNulls: keepNulls)
            return true
        } catch {
            AppLogger.error("json", "write failed for \(url.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    static func writeThrowing(
        _ object: Any,
        to url: URL,
        pretty: Bool = true,
        keepNulls: Bool = false
    ) throws {
        var payload = try data(from: object, pretty: pretty, keepNulls: keepNulls)
        if pretty, payload.last != 0x0A { payload.append(0x0A) }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard BundleFile.isDirectory(dir) else { throw CocoaError(.fileWriteNoPermission) }
        // Some read-modify-write callers fall back to an empty dictionary after a failed read.
        // Never let that replace a file rejected by the read limits.
        var info = stat()
        if Darwin.lstat(url.path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxReadBytes else {
                throw CocoaError(.fileWriteNoPermission)
            }
        } else if errno != ENOENT {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try payload.write(to: url, options: .atomic)
    }

    /// Encodes a `Codable` value safely: converts non-finite floats via a sentinel, then sanitizes to `0.0` with a warning.
    static func writeEncodable<T: Encodable>(_ value: T, to url: URL, pretty: Bool = true) throws {
        let sentinel = "__WITNESS_NONFINITE__"
        let enc = JSONEncoder()
        enc.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        enc.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: sentinel,
            negativeInfinity: sentinel,
            nan: sentinel
        )
        let raw = try enc.encode(value)
        let obj = try JSONSerialization.jsonObject(with: raw)
        let cleaned = replaceSentinel(obj, sentinel: sentinel, label: url.lastPathComponent)
        try writeThrowing(cleaned, to: url, pretty: pretty, keepNulls: false)
    }

    /// Converts an `Encodable` value into a sanitized `[String: Any]` dictionary.
    static func dictionary<T: Encodable>(from value: T) -> [String: Any]? {
        let sentinel = "__WITNESS_NONFINITE__"
        let enc = JSONEncoder()
        enc.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: sentinel,
            negativeInfinity: sentinel,
            nan: sentinel
        )
        guard let raw = try? enc.encode(value),
              let obj = try? JSONSerialization.jsonObject(with: raw) else { return nil }
        let cleaned = replaceSentinel(obj, sentinel: sentinel, label: String(describing: T.self))
        var count = 0
        return sanitize(cleaned, sanitizedCount: &count) as? [String: Any]
    }

    private static func replaceSentinel(_ value: Any, sentinel: String, label: String) -> Any {
        if let s = value as? String, s == sentinel {
            AppLogger.warn("json", "sanitized non-finite Encodable float in \(label)")
            return 0.0
        }
        if let d = value as? [String: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(d.count)
            for (k, v) in d where !(v is NSNull) {
                out[k] = replaceSentinel(v, sentinel: sentinel, label: label)
            }
            return out
        }
        if let a = value as? [Any] {
            return a.map { replaceSentinel($0, sentinel: sentinel, label: label) }
        }
        return value
    }

    enum DictionaryReadResult {
        case value([String: Any])
        case missing
        case readError(Swift.Error)
        case parseError(Swift.Error?)
    }

    /// Returns `true` when `error` (or an underlying error) indicates a missing file (`ENOENT` / `NSFileReadNoSuchFileError`).
    static func isNoSuchFile(_ error: Swift.Error) -> Bool {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileReadNoSuchFileError || ns.code == NSFileNoSuchFileError) {
            return true
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(ENOENT) {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? Swift.Error {
            return isNoSuchFile(underlying)
        }
        return false
    }

    static func readData(from url: URL, maxBytes: Int = SafeJSON.maxReadBytes) throws -> Data {
        let handle = try BundleFile.openRegular(url, maxBytes: maxBytes)
        defer { try? handle.close() }
        return try readData(from: handle, maxBytes: maxBytes)
    }

    static func readData(from handle: FileHandle, maxBytes: Int) throws -> Data {
        var data = Data()
        // Bound the actual read too, in case the file grows after fstat.
        while let chunk = try handle.read(upToCount: min(65_536, maxBytes + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        }
        return data
    }

    /// Reads a JSON object dictionary while distinguishing missing files, read/permission errors, and parse errors.
    static func readDictionaryResult(from url: URL) -> DictionaryReadResult {
        let data: Data
        do {
            data = try readData(from: url)
        } catch {
            return isNoSuchFile(error) ? .missing : .readError(error)
        }
        do {
            let obj = try JSONSerialization.jsonObject(with: data)
            guard let dict = obj as? [String: Any] else {
                return .parseError(Error.invalidTopLevel)
            }
            return .value(dict)
        } catch {
            return .parseError(error)
        }
    }

    static func readDictionary(from url: URL) -> [String: Any]? {
        guard case .value(let dict) = readDictionaryResult(from: url) else { return nil }
        return dict
    }

    static func readDecodable<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? readData(from: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    /// Formats a `Date` as ISO-8601 UTC string.
    static func isoString(_ date: Date = .now) -> String {
        isoFormatter.string(from: date)
    }

    /// Formats a finite `Double` for CSV (replacing NaN/Inf with `0`).
    @inlinable
    static func finite(_ x: Double, fallback: Double = 0.0) -> Double {
        x.isFinite ? x : fallback
    }

    @inlinable
    static func finite(_ x: Float, fallback: Float = 0.0) -> Float {
        x.isFinite ? x : fallback
    }

    /// Creates a collision-free `.witness` folder named `yyyy-MM-dd HH.mm.ss.witness`
    /// (appending `-2`, `-3`, ... on same-second collisions).
    static func createBundleFolder(in root: URL, date: Date = .now) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let stem = bundleDateFormatter.string(from: date)
        var suffix = 1
        while suffix < 10_000 {
            let name = suffix == 1 ? "\(stem).witness" : "\(stem)-\(suffix).witness"
            let candidate = root.appending(path: name, directoryHint: .isDirectory)
            if !fm.fileExists(atPath: candidate.path) {
                do {
                    try fm.createDirectory(at: candidate, withIntermediateDirectories: false)
                    return candidate
                } catch {
                    // Another caller may have raced on the same name; retry next suffix.
                    if !fm.fileExists(atPath: candidate.path) { throw error }
                }
            }
            suffix += 1
        }
        let fallback = root.appending(path: "\(stem)-\(UUID().uuidString.prefix(8)).witness", directoryHint: .isDirectory)
        try fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    static func parseBundleDate(from name: String) -> Date? {
        let stem = name.hasSuffix(".witness") ? String(name.dropLast(8)) : name
        let prefix = String(stem.prefix(19))
        return bundleDateFormatter.date(from: prefix)
    }

    private static let bundleDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f
    }()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

// MARK: - Untrusted numbers

/// Conversions and sums for numbers read from files a person or another app can edit.
/// `Int(_: Double)` and `+` trap on NaN, infinity and out-of-range values; these never do.
/// Readers treat a rejected value as missing: they never trap on it and never rewrite the file because of it.
enum SafeNumber {
    /// Frame, drop and row counts: 100 million is about 38 days at 30 fps.
    static let countRange = 0...100_000_000
    /// Durations and time offsets in seconds: about 115 days.
    static let secondsRange = 0.0...1.0e7
    /// Frame rates a camera can report.
    static let fpsRange = 0.5...1000.0
    /// Image width or height in pixels.
    static let pixelRange = 1...65_536

    /// The rounded value when `x` is finite and the result lies in `range`; otherwise nil.
    static func int(_ x: Double, in range: ClosedRange<Int> = Int.min...Int.max) -> Int? {
        guard x.isFinite, let v = Int(exactly: x.rounded()), range.contains(v) else { return nil }
        return v
    }

    /// `value` when it lies in `range`; otherwise nil.
    static func int(_ value: Int, in range: ClosedRange<Int>) -> Int? {
        range.contains(value) ? value : nil
    }

    /// The rounded value pinned into `range`. NaN maps to the lower bound.
    static func clampedInt(_ x: Double, to range: ClosedRange<Int>) -> Int {
        guard !x.isNaN else { return range.lowerBound }
        if x <= Double(range.lowerBound) { return range.lowerBound }
        if x >= Double(range.upperBound) { return range.upperBound }
        return min(max(Int(x.rounded()), range.lowerBound), range.upperBound)
    }

    /// `x` when it is finite and inside `range`; otherwise nil.
    static func double(_ x: Double, in range: ClosedRange<Double>) -> Double? {
        x.isFinite && range.contains(x) ? x : nil
    }

    /// Saturating addition.
    static func add(_ a: Int, _ b: Int) -> Int {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? (b < 0 ? Int.min : Int.max) : sum
    }

    /// Saturating subtraction.
    static func subtract(_ a: Int, _ b: Int) -> Int {
        let (difference, overflow) = a.subtractingReportingOverflow(b)
        return overflow ? (b > 0 ? Int.min : Int.max) : difference
    }

    /// Saturating multiplication.
    static func multiply(_ a: Int, _ b: Int) -> Int {
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        return overflow ? ((a < 0) != (b < 0) ? Int.min : Int.max) : product
    }

    /// Saturating sum of a sequence.
    static func sum<S: Sequence>(_ values: S) -> Int where S.Element == Int {
        values.reduce(0, add)
    }
}
