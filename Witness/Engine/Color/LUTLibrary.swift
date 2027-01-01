import Foundation
import os

/// Errors raised when importing a `.cube` LUT into `LUTLibrary`.
enum LUTLibraryError: LocalizedError, Equatable, Sendable {
    case unsupportedExtension(String)
    case fileTooLarge(Int64)
    case invalidFilename

    var errorDescription: String? {
        switch self {
        case .unsupportedExtension(let ext):
            ext.isEmpty
                ? "Only .cube LUT files can be imported."
                : "Unsupported LUT file extension \".\(ext)\". Choose a .cube file."
        case .fileTooLarge(let bytes):
            "LUT file is too large (\(Formatters.bytes(bytes)); maximum 64 MB)."
        case .invalidFilename:
            "The LUT filename is invalid."
        }
    }
}

/// Thread-safe manager for user-imported 1D/3D `.cube` LUTs stored in `Documents/LUTs/`.
final class LUTLibrary: @unchecked Sendable {
    enum Source: Equatable, Sendable {
        case builtIn(BuiltInLook)
        case imported(String)
        case missing
    }

    /// Resolve a stored identifier without consulting the (asynchronously refreshed) file list.
    static func resolve(filename: String) -> Source {
        if let look = BuiltInLook(filename: filename) { return .builtIn(look) }
        // New imports replace ":" with "_". A file already in LUTs may keep a colon,
        // but always has a .cube suffix, which no built-in identifier has.
        guard filename.lowercased().hasSuffix(".cube"), !filename.contains("/"),
              !filename.contains("\\"), !filename.contains("\0") else { return .missing }
        return .imported(filename)
    }

    static let maxFileBytes: Int64 = 64 * 1024 * 1024
    private static let maxCachedLUTs = 12
    private static let maxCachedBytes = 48 * 1024 * 1024

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appending(path: "LUTs", directoryHint: .isDirectory)
    }

    let directory: URL

    private struct FileStamp: Equatable {
        let mtime: Date?
        let size: Int64
    }

    private struct CachedLUT {
        let stamp: FileStamp
        let lut: CubeLUT
        let approxBytes: Int
        var lastAccess: UInt64
    }

    private struct CachedMeta {
        let stamp: FileStamp
        let item: LUTItem
    }

    private struct State {
        var luts: [String: CachedLUT] = [:]
        var meta: [String: CachedMeta] = [:]
        var clock: UInt64 = 0
        var totalBytes: Int = 0
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(directory: URL = LUTLibrary.defaultDirectory) {
        self.directory = directory
    }

    /// Lists all valid `.cube` files in `directory`, sorted by title then filename.
    func list() -> [LUTItem] {
        let fm = FileManager.default
        let urls: [URL]
        do {
            urls = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            )
        } catch let err as CocoaError where err.code == .fileReadNoSuchFile || err.code == .fileNoSuchFile {
            clearCache()
            return []
        } catch {
            return []
        }

        var items: [LUTItem] = []
        var seen = Set<String>()

        for url in urls where url.pathExtension.lowercased() == "cube" {
            let filename = url.lastPathComponent
            guard let stamp = Self.fileStamp(for: url) else { continue }
            seen.insert(filename)

            if let cached = lock.withLock({ s -> LUTItem? in
                guard let entry = s.meta[filename], entry.stamp == stamp else { return nil }
                return entry.item
            }) {
                items.append(cached)
                continue
            }

            guard stamp.size <= Self.maxFileBytes else {
                AppLogger.warn("lut", "Skipping oversized LUT \(filename) (\(stamp.size) bytes)")
                continue
            }

            do {
                let fallback = url.deletingPathExtension().lastPathComponent
                let header = try Self.parseHeader(at: url, fallbackTitle: fallback)
                let item = LUTItem(
                    filename: filename,
                    title: header.title,
                    kind: header.kind,
                    size: header.size,
                    url: url
                )
                lock.withLock { $0.meta[filename] = CachedMeta(stamp: stamp, item: item) }
                items.append(item)
            } catch {
                AppLogger.warn("lut", "Skipping invalid LUT \(filename): \(error.localizedDescription)")
            }
        }

        // Drop stale cache entries for files removed outside `LUTLibrary`.
        let seenNames = seen
        lock.withLock { s in
            for key in Array(s.meta.keys) where !seenNames.contains(key) {
                s.meta.removeValue(forKey: key)
            }
            for key in Array(s.luts.keys) where !seenNames.contains(key) {
                if let removed = s.luts.removeValue(forKey: key) {
                    s.totalBytes -= removed.approxBytes
                }
            }
        }

        items.sort { a, b in
            let titleOrder = a.title.localizedCaseInsensitiveCompare(b.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return a.filename.localizedCaseInsensitiveCompare(b.filename) == .orderedAscending
        }
        return items
    }

    /// Validates and copies a `.cube` file into `directory`, managing security-scoped access and
    /// avoiding filename collisions (reusing an existing file when its bytes are identical).
    func importLUT(from url: URL) throws -> LUTItem {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let ext = url.pathExtension.lowercased()
        guard ext == "cube" else {
            throw LUTLibraryError.unsupportedExtension(url.pathExtension)
        }

        var coordError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordError) { coordinatedURL in
            readResult = Result {
                if let size = (try? coordinatedURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
                   Int64(size) > Self.maxFileBytes {
                    throw LUTLibraryError.fileTooLarge(Int64(size))
                }
                return try Data(contentsOf: coordinatedURL)
            }
        }
        if let coordError {
            throw coordError
        }
        guard let readResult else {
            throw CocoaError(.fileReadUnknown)
        }
        let data = try readResult.get()
        guard Int64(data.count) <= Self.maxFileBytes else {
            throw LUTLibraryError.fileTooLarge(Int64(data.count))
        }

        let rawStem = url.deletingPathExtension().lastPathComponent
        let stem = Self.sanitizeStem(rawStem)
        let parsed = try CubeLUT.parse(data: data, fallbackTitle: stem)

        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let (destURL, needsWrite) = resolveDestinationURL(sourceURL: url, stem: stem, data: data, fileManager: fm)
        let destFilename = destURL.lastPathComponent

        if needsWrite {
            try data.write(to: destURL, options: .atomic)
        }

        let item = LUTItem(
            filename: destFilename,
            title: parsed.title,
            kind: parsed.kind,
            size: parsed.size,
            url: destURL
        )
        let stamp = Self.fileStamp(for: destURL) ?? FileStamp(mtime: nil, size: Int64(data.count))
        store(filename: destFilename, stamp: stamp, lut: parsed, item: item)
        AppLogger.info("lut", "Imported LUT \(destFilename) (\(parsed.kind.rawValue) \(parsed.size))")
        return item
    }

    /// Deletes a LUT file from `directory` and evicts it from the in-memory cache.
    func delete(_ item: LUTItem) {
        guard let target = safeFileURL(for: item.filename) else {
            AppLogger.warn("lut", "Refused to delete LUT with unsafe filename: \(item.filename)")
            return
        }
        let filename = target.lastPathComponent
        do {
            try FileManager.default.removeItem(at: target)
            AppLogger.info("lut", "Deleted LUT \(filename)")
        } catch let err as CocoaError where err.code == .fileNoSuchFile {
            // Already gone.
        } catch {
            AppLogger.warn("lut", "Failed to delete LUT \(filename): \(error.localizedDescription)")
        }
        evict(filename: filename)
    }

    /// Loads and caches a parsed `CubeLUT` by filename inside `directory`.
    func load(filename: String) -> CubeLUT? {
        guard let url = safeFileURL(for: filename) else {
            return nil
        }
        let key = url.lastPathComponent
        guard let stamp = Self.fileStamp(for: url) else {
            evict(filename: key)
            return nil
        }

        if let hit = lock.withLock({ s -> CubeLUT? in
            guard var entry = s.luts[key], entry.stamp == stamp else { return nil }
            s.clock &+= 1
            entry.lastAccess = s.clock
            s.luts[key] = entry
            return entry.lut
        }) {
            return hit
        }

        guard stamp.size <= Self.maxFileBytes else {
            AppLogger.warn("lut", "Refusing to load oversized LUT \(key) (\(stamp.size) bytes)")
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            let fallback = url.deletingPathExtension().lastPathComponent
            let parsed = try CubeLUT.parse(data: data, fallbackTitle: fallback)
            let item = LUTItem(
                filename: key,
                title: parsed.title,
                kind: parsed.kind,
                size: parsed.size,
                url: url
            )
            store(filename: key, stamp: stamp, lut: parsed, item: item)
            return parsed
        } catch {
            AppLogger.warn("lut", "Failed to load LUT \(key): \(error.localizedDescription)")
            evict(filename: key)
            return nil
        }
    }

    /// Clears all in-memory cached parsed LUTs and metadata (does not touch files on disk).
    func clearCache() {
        lock.withLock { s in
            s.luts.removeAll()
            s.meta.removeAll()
            s.totalBytes = 0
        }
    }

    // MARK: - Helpers

    /// Parses only the `.cube` header (`TITLE`, `LUT_3D_SIZE`/`LUT_1D_SIZE`, domain) without loading
    /// or parsing the RGB float table so `list()` stays fast even for 64 MB LUT files.
    private static func parseHeader(at url: URL, fallbackTitle: String) throws -> (title: String, kind: CubeLUT.Kind, size: Int) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let chunkSize = 16_384
        let maxHeaderBytes = 256 * 1024
        var totalRead = 0
        var carry = Data()
        var title = fallbackTitle
        var kind: CubeLUT.Kind?
        var size = 0
        var dMin = SIMD3<Float>(0, 0, 0)
        var dMax = SIMD3<Float>(1, 1, 1)
        var lineNo = 0
        var sawFirstLine = false
        var reachedData = false

        func processLine(_ bytes: Data) throws -> Bool {
            lineNo += 1
            var text = try CubeLUT.decodeText(bytes)
            if !sawFirstLine {
                sawFirstLine = true
                if text.hasPrefix("\u{FEFF}") {
                    text.removeFirst()
                }
            }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { return false }

            if trimmed.hasPrefix("TITLE") {
                let rest = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("\""), let end = rest.dropFirst().firstIndex(of: "\"") {
                    let quoted = String(rest[rest.index(after: rest.startIndex)..<end])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !quoted.isEmpty {
                        title = quoted
                    }
                } else if !rest.isEmpty {
                    title = rest
                }
                return false
            }

            let noComment = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            if noComment.isEmpty { return false }
            let parts = noComment.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let head = parts.first else { return false }

            switch head {
            case "LUT_3D_SIZE":
                guard parts.count == 2, let n = Int(parts[1]), (2...65).contains(n) else {
                    throw CubeLUT.ParseError.invalidSize(parts.count == 2 ? (Int(parts[1]) ?? -1) : -1)
                }
                kind = .threeD
                size = n
                return false
            case "LUT_1D_SIZE":
                guard parts.count == 2, let n = Int(parts[1]), (2...4096).contains(n) else {
                    throw CubeLUT.ParseError.invalidSize(parts.count == 2 ? (Int(parts[1]) ?? -1) : -1)
                }
                kind = .oneD
                size = n
                return false
            case "DOMAIN_MIN":
                guard parts.count == 4, let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUT.ParseError.malformedLine(lineNo, noComment)
                }
                dMin = SIMD3<Float>(r, g, b)
                return false
            case "DOMAIN_MAX":
                guard parts.count == 4, let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]),
                      r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUT.ParseError.malformedLine(lineNo, noComment)
                }
                dMax = SIMD3<Float>(r, g, b)
                return false
            case "LUT_1D_INPUT_RANGE", "LUT_3D_INPUT_RANGE":
                guard parts.count == 3, let lo = Float(parts[1]), let hi = Float(parts[2]), lo.isFinite, hi.isFinite else {
                    throw CubeLUT.ParseError.malformedLine(lineNo, noComment)
                }
                dMin = SIMD3<Float>(repeating: lo)
                dMax = SIMD3<Float>(repeating: hi)
                return false
            default:
                guard parts.count == 3,
                      let r = Float(parts[0]), let g = Float(parts[1]), let b = Float(parts[2]) else {
                    throw CubeLUT.ParseError.malformedLine(lineNo, noComment)
                }
                guard r.isFinite, g.isFinite, b.isFinite else {
                    throw CubeLUT.ParseError.nonFiniteValue(lineNo)
                }
                return true
            }
        }

        var hitEOF = false
        while totalRead < maxHeaderBytes && !reachedData {
            let toRead = min(chunkSize, maxHeaderBytes - totalRead)
            guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                hitEOF = true
                break
            }
            totalRead += chunk.count
            carry.append(chunk)

            var lineStart = carry.startIndex
            var idx = carry.startIndex
            while idx < carry.endIndex {
                let byte = carry[idx]
                if byte == 0x0A || byte == 0x0D {
                    if idx > lineStart {
                        if try processLine(carry.subdata(in: lineStart..<idx)) {
                            reachedData = true
                            break
                        }
                    }
                    lineStart = carry.index(after: idx)
                }
                idx = carry.index(after: idx)
            }
            if lineStart > carry.startIndex {
                carry = lineStart < carry.endIndex ? carry.subdata(in: lineStart..<carry.endIndex) : Data()
            }
            if chunk.count < toRead {
                hitEOF = true
                break
            }
        }

        if !reachedData, hitEOF, !carry.isEmpty {
            _ = try processLine(carry)
        }

        guard let resolvedKind = kind, size > 0 else {
            throw CubeLUT.ParseError.missingSize
        }
        guard dMin.x < dMax.x, dMin.y < dMax.y, dMin.z < dMax.z else {
            throw CubeLUT.ParseError.invalidDomain
        }
        return (CubeLUT.excerpt(title[...]), resolvedKind, size)
    }

    private func resolveDestinationURL(
        sourceURL: URL,
        stem: String,
        data: Data,
        fileManager fm: FileManager
    ) -> (url: URL, needsWrite: Bool) {
        let resolvedSource = sourceURL.resolvingSymlinksInPath().standardizedFileURL
        let resolvedDir = directory.resolvingSymlinksInPath().standardizedFileURL
        if resolvedSource.deletingLastPathComponent().path == resolvedDir.path,
           resolvedSource.pathExtension.lowercased() == "cube",
           fm.fileExists(atPath: resolvedSource.path) {
            return (directory.appending(path: resolvedSource.lastPathComponent), false)
        }

        let primary = directory.appending(path: "\(stem).cube")
        if !fm.fileExists(atPath: primary.path) {
            return (primary, true)
        }
        if (try? Data(contentsOf: primary)) == data {
            return (primary, false)
        }

        for index in 2...9999 {
            let candidate = directory.appending(path: "\(stem)-\(index).cube")
            if !fm.fileExists(atPath: candidate.path) {
                return (candidate, true)
            }
            if (try? Data(contentsOf: candidate)) == data {
                return (candidate, false)
            }
        }
        return (directory.appending(path: "\(stem)-\(UUID().uuidString.prefix(8)).cube"), true)
    }

    private func safeFileURL(for filename: String) -> URL? {
        guard !filename.isEmpty,
              filename != ".",
              filename != "..",
              !filename.contains("/"),
              !filename.contains("\\"),
              !filename.contains("\0") else {
            return nil
        }
        let candidate = directory.appending(path: filename)
        guard candidate.standardizedFileURL.deletingLastPathComponent().path == directory.standardizedFileURL.path else {
            return nil
        }
        return candidate
    }

    private static func sanitizeStem(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
            .union(.controlCharacters)
            .union(.newlines)
        let mapped = String(raw.unicodeScalars.map { forbidden.contains($0) ? "_" : Character($0) })
        let collapsed = mapped
            .replacingOccurrences(of: "..", with: "_")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        let trimmed = collapsed.isEmpty ? "LUT" : collapsed
        return trimmed.count > 80 ? String(trimmed.prefix(80)) : trimmed
    }

    private static func fileStamp(for url: URL) -> FileStamp? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]),
              values.isRegularFile == true else {
            return nil
        }
        return FileStamp(mtime: values.contentModificationDate, size: Int64(values.fileSize ?? 0))
    }

    private func store(filename: String, stamp: FileStamp, lut: CubeLUT, item: LUTItem) {
        let bytes = lut.rgb.count * MemoryLayout<Float>.size
        lock.withLock { s in
            s.clock &+= 1
            s.meta[filename] = CachedMeta(stamp: stamp, item: item)
            if let old = s.luts.removeValue(forKey: filename) {
                s.totalBytes -= old.approxBytes
            }
            if bytes <= Self.maxCachedBytes {
                s.luts[filename] = CachedLUT(stamp: stamp, lut: lut, approxBytes: bytes, lastAccess: s.clock)
                s.totalBytes += bytes
                while s.luts.count > Self.maxCachedLUTs || s.totalBytes > Self.maxCachedBytes {
                    guard let oldest = s.luts.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { break }
                    s.luts.removeValue(forKey: oldest.key)
                    s.totalBytes -= oldest.value.approxBytes
                }
            }
        }
    }

    private func evict(filename: String) {
        lock.withLock { s in
            s.meta.removeValue(forKey: filename)
            if let removed = s.luts.removeValue(forKey: filename) {
                s.totalBytes -= removed.approxBytes
            }
        }
    }
}
