import Foundation
import AVFoundation
import CryptoKit
import os

/// Manages internal `Documents/` and external USB-C SSD folders (via iOS security-scoped `bookmarkData()`
/// without `.withSecurityScope`, plus `AVExternalStorageDeviceDiscoverySession` telemetry/warnings).
final class StorageManager: NSObject, @unchecked Sendable {
    enum StorageError: Error, LocalizedError {
        case targetNotFound
        case targetDisconnected
        case targetHasNoFolder
        case notADirectory
        case accessDenied
        case checksumMismatch(String)
        case benchmarkFailed(String)

        var errorDescription: String? {
            switch self {
            case .targetNotFound: "Storage destination was not found."
            case .targetDisconnected: "External drive is disconnected."
            case .targetHasNoFolder: "Choose a folder on this drive first."
            case .notADirectory: "Selected item is not a folder."
            case .accessDenied: "Could not access the selected external folder."
            case .checksumMismatch(let f): "SHA-256 verification failed for \(f)."
            case .benchmarkFailed(let m): "Write-speed benchmark failed: \(m)"
            }
        }
    }

    struct SavedBookmark: Codable, Sendable {
        var id: String
        var name: String
        var bookmarkData: Data
        var lastMeasuredMBps: Double?

        var slowWriteSpeedMBps: Int? {
            guard let mbps = lastMeasuredMBps, (0..<120).contains(mbps) else { return nil }
            return Int(mbps)
        }
    }

    static let internalID = "internal"
    private static let bookmarksKey = "witness.storage.bookmarks.v2"
    private static let internalBenchKey = "witness.storage.internalBenchMBps"
    private static let activePartPaths = OSAllocatedUnfairLock(initialState: Set<String>())

    /// Canonicalizes a `.part` staging path via its existing parent directory so Darwin's
    /// `/private/var` symlink normalization matches both before and after the leaf exists.
    static func canonicalPartPath(_ url: URL) -> String {
        let std = url.standardizedFileURL
        return std.deletingLastPathComponent()
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .appending(path: std.lastPathComponent)
            .path
    }

    /// Registers an in-flight `.part` staging path so `TakeRecovery` never deletes it as orphaned.
    static func registerActivePart(_ url: URL) {
        let path = canonicalPartPath(url)
        _ = activePartPaths.withLock { $0.insert(path) }
    }

    /// Unregisters a completed or cleaned-up `.part` staging path.
    static func unregisterActivePart(_ url: URL) {
        let path = canonicalPartPath(url)
        _ = activePartPaths.withLock { $0.remove(path) }
    }

    /// Returns canonical paths of currently active `.part` staging files/directories.
    static func currentActivePartPaths() -> Set<String> {
        activePartPaths.withLock { $0 }
    }

    let internalRoot: URL
    private let defaults: UserDefaults
    private let lock = OSAllocatedUnfairLock(initialState: State())
    private var discoveryObservation: NSKeyValueObservation?
    var onTargetsChanged: (@Sendable ([StorageTarget]) -> Void)? {
        get { lock.withLock { $0.onTargetsChanged } }
        set { lock.withLock { $0.onTargetsChanged = newValue } }
    }

    private struct State {
        var bookmarks: [SavedBookmark] = []
        var activeScopedURLs: [String: URL] = [:]
        var internalBenchMBps: Double?
        var cachedTargets: [StorageTarget] = []
        var onTargetsChanged: (@Sendable ([StorageTarget]) -> Void)?
    }

    init(
        internalRoot: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
        defaults: UserDefaults = .standard
    ) {
        self.internalRoot = internalRoot
        self.defaults = defaults
        super.init()

        var saved: [SavedBookmark] = []
        if let data = defaults.data(forKey: Self.bookmarksKey),
           let decoded = try? JSONDecoder().decode([SavedBookmark].self, from: data) {
            saved = decoded
        }
        let initialSaved = saved
        let intBench = defaults.object(forKey: Self.internalBenchKey) as? Double
        lock.withLock { s in
            s.bookmarks = initialSaved
            s.internalBenchMBps = intBench
        }
        startObservingExternalDevices()
    }

    deinit {
        discoveryObservation?.invalidate()
        let urls = lock.withLock { s -> [URL] in
            let list = Array(s.activeScopedURLs.values)
            s.activeScopedURLs.removeAll()
            return list
        }
        for u in urls { u.stopAccessingSecurityScopedResource() }
    }

    private func startObservingExternalDevices() {
        #if !targetEnvironment(simulator)
        guard AVExternalStorageDeviceDiscoverySession.isSupported,
              let session = AVExternalStorageDeviceDiscoverySession.shared else { return }
        discoveryObservation = session.observe(\.externalStorageDevices, options: [.new]) { [weak self] _, _ in
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else { return }
                let targets = self.refreshTargets()
                self.onTargetsChanged?(targets)
            }
        }
        #endif
    }

    static func requestExternalStorageAccess() async -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        guard AVExternalStorageDeviceDiscoverySession.isSupported else { return false }
        if AVExternalStorageDevice.authorizationStatus == .authorized { return true }
        return await withCheckedContinuation { cont in
            AVExternalStorageDevice.requestAccess { granted in
                cont.resume(returning: granted)
            }
        }
        #endif
    }

    /// Even the plain free space must comfortably clear the warning and stop thresholds.
    struct CapacityPolicy: Sendable {
        static let refreshInterval = 10.0
        static let jumpBytes: Int64 = 250_000_000
        let bytesPerSecond: Double
        let stopBytes: Double

        func allowsEstimate(free: Int64, standard: Int64) -> Bool {
            // Library warns at 5 GB. Allow one jump or a full refresh interval of writes.
            let margin = max(Double(Self.jumpBytes), Self.refreshInterval * bytesPerSecond)
            return free >= standard && Double(standard) > max(5_000_000_000, stopBytes) + margin
        }
    }

    struct CapacitySample: Sendable {
        enum Source: Sendable {
            case exact
            case estimate(standard: Int64)
            case fallback
        }

        let free: Int64
        let total: Int64
        let source: Source
        var sampledAt = ClockSync.hostTimeNow()
        var reference: (volume: String, standard: Int64, important: Int64, time: Double)?

        var estimatedStandard: Int64? {
            guard case .estimate(let standard) = source else { return nil }
            return standard
        }

        var canTriggerStorageStop: Bool {
            guard case .exact = source else { return false }
            return total > 0
        }

        /// Over the 10 s window, the display error tracks changes in what the system
        /// considers purgeable. Capping cumulative gains can only lower the estimate.
        /// The next exact read corrects it; storage protection uses exact readings only.
        static func estimatedFree(important: Int64, standard: Int64, current: Int64) -> Int64 {
            let delta = min(current - standard, CapacityPolicy.jumpBytes)
            let (value, overflow) = important.addingReportingOverflow(delta)
            return overflow ? .max : max(0, value)
        }

        /// Nil means the caller must query important usage now, including on missing identity.
        func estimateIfSafe(
            standard: Int64, total: Int64, volume: String?, now: Double, policy: CapacityPolicy
        ) -> Self? {
            guard let reference, volume == reference.volume, total == self.total, standard > 0,
                  now >= sampledAt, now >= reference.time, now - reference.time < CapacityPolicy.refreshInterval else { return nil }
            let change = abs(standard - (estimatedStandard ?? reference.standard))
            guard change <= CapacityPolicy.jumpBytes else { return nil }
            let estimate = Self.estimatedFree(
                important: reference.important, standard: reference.standard, current: standard
            )
            guard estimate <= total, policy.allowsEstimate(free: estimate, standard: standard) else { return nil }
            return Self(
                free: estimate, total: total, source: .estimate(standard: standard), sampledAt: now, reference: reference
            )
        }
    }

    /// External drives and forced samples pass no previous reading. An incomplete
    /// cheap read also takes the original exact path, including device discovery.
    static func telemetryCapacity(of url: URL, previous: CapacitySample?, policy: CapacityPolicy) -> CapacitySample {
        #if targetEnvironment(simulator)
        if UserDefaults.standard.object(forKey: "free") != nil { return capacity(of: url) }
        #endif
        if let previous, let ref = previous.reference,
           policy.allowsEstimate(free: ref.important, standard: ref.standard),
           ClockSync.hostTimeNow() - ref.time < CapacityPolicy.refreshInterval {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            if let values = try? fresh.resourceValues(forKeys: [
                .volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeUUIDStringKey
            ]), let standard = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity,
               let estimate = previous.estimateIfSafe(
                    standard: Int64(standard), total: Int64(total), volume: values.volumeUUIDString,
                    now: ClockSync.hostTimeNow(), policy: policy
               ) {
                return estimate
            }
        }
        return capacity(of: url)
    }

    static func availableBytes(important: Int64?, standard: Int64?) -> Int64 {
        if let important, important > 0 { return important }
        return standard ?? important ?? 0
    }

    /// Queries volume capacities for `url`, returning `nil` if the query fails completely.
    static func capacityOrNil(of url: URL) -> CapacitySample? {
        #if targetEnvironment(simulator)
        if let override = UserDefaults.standard.string(forKey: "free").flatMap(Int64.init), override >= 0 {
            return CapacitySample(free: override, total: max(override, 512_000_000_000), source: .exact)
        }
        #endif
        let now = ClockSync.hostTimeNow()
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
            .volumeNameKey,
            .volumeUUIDStringKey,
        ]
        var freshURL = url
        freshURL.removeAllCachedResourceValues()
        guard let vals = try? freshURL.resourceValues(forKeys: keys) else {
            return nil
        }
        // External volumes (e.g. exFAT) may report a non-nil 0 for important-usage capacity
        // while `volumeAvailableCapacity` (or `AVExternalStorageDevice.freeSize`) is non-zero.
        let important = vals.volumeAvailableCapacityForImportantUsage
        let standard = vals.volumeAvailableCapacity.map(Int64.init)
        var free = availableBytes(important: important, standard: standard)
        var total = Int64(vals.volumeTotalCapacity ?? 0)

        if free <= 0 || total <= 0 {
            let volName = vals.volumeName ?? ""
            let volUUID = vals.volumeUUIDString ?? ""
            if !volName.isEmpty || !volUUID.isEmpty {
                let avDevices = discoverAVExternalDevices()
                if let match = avDevices.first(where: {
                    (!$0.uuid.isEmpty && $0.uuid.caseInsensitiveCompare(volUUID) == .orderedSame) ||
                    (!volName.isEmpty && $0.name.caseInsensitiveCompare(volName) == .orderedSame)
                }) {
                    if free <= 0, match.free > 0 { free = match.free }
                    if total <= 0, match.total > 0 { total = match.total }
                }
            }
        }
        var sample = CapacitySample(free: max(0, free), total: max(0, total), source: .exact, sampledAt: now)
        if let important, important > 0, let standard, standard > 0, let volume = vals.volumeUUIDString,
           !volume.isEmpty, let size = vals.volumeTotalCapacity, size > 0 {
            sample.reference = (volume, standard, important, now)
        }
        return sample
    }

    /// Always exact. Recording preflight and the storage list must never use an estimate.
    static func capacity(of url: URL) -> CapacitySample {
        capacityOrNil(of: url) ?? CapacitySample(free: 0, total: 0, source: .fallback)
    }

    /// Rebuilds the list of available `StorageTarget`s (internal + bookmarked folders + AVExternalStorageDevice telemetry).
    @discardableResult
    func refreshTargets() -> [StorageTarget] {
        refreshTargetsAndCapacity().targets
    }

    func refreshTargetsAndCapacity() -> (targets: [StorageTarget], internalCapacity: CapacitySample) {
        let fm = FileManager.default
        try? fm.createDirectory(at: internalRoot, withIntermediateDirectories: true)
        let intCap = Self.capacity(of: internalRoot)
        let (bookmarks, intBench) = lock.withLock { ($0.bookmarks, $0.internalBenchMBps) }

        var targets: [StorageTarget] = [
            StorageTarget(
                id: Self.internalID,
                name: "iPhone",
                kind: .internalDisk,
                url: internalRoot,
                freeBytes: intCap.free,
                totalBytes: intCap.total,
                isConnected: true,
                warnings: [],
                measuredWriteMBps: intBench
            )
        ]

        // Collect AVExternalStorageDevice warnings (NO `baseURL` on iOS!).
        let avDevices = Self.discoverAVExternalDevices()
        var matchedAVNames = Set<String>()
        var refreshedBookmarks: [String: Data] = [:]

        for idx in bookmarks.indices {
            let bm = bookmarks[idx]
            var isStale = false
            let resolved: URL? = try? URL(
                resolvingBookmarkData: bm.bookmarkData,
                options: [.withoutUI, .withoutMounting],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )

            var connected = false
            var usableURL: URL?
            var free: Int64 = 0
            var total: Int64 = 0
            var warnings: [String] = []

            if let url = resolved {
                let stdURL = url.standardizedFileURL
                let existing = lock.withLock { $0.activeScopedURLs[bm.id] }
                if existing?.standardizedFileURL != stdURL {
                    if url.startAccessingSecurityScopedResource() {
                        let toStop = lock.withLock { s -> URL? in
                            if let current = s.activeScopedURLs[bm.id] {
                                if current.standardizedFileURL == stdURL {
                                    // Another concurrent refresh already acquired this exact URL; release ours.
                                    return url
                                }
                                s.activeScopedURLs[bm.id] = url
                                return current
                            }
                            s.activeScopedURLs[bm.id] = url
                            return nil
                        }
                        toStop?.stopAccessingSecurityScopedResource()
                    } else if let existing {
                        let stale = lock.withLock { s -> URL? in
                            guard s.activeScopedURLs[bm.id]?.standardizedFileURL == existing.standardizedFileURL else {
                                return nil
                            }
                            return s.activeScopedURLs.removeValue(forKey: bm.id)
                        }
                        stale?.stopAccessingSecurityScopedResource()
                    }
                }
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    connected = true
                    usableURL = url
                    let cap = Self.capacity(of: url)
                    free = cap.free
                    total = cap.total
                    if !fm.isWritableFile(atPath: url.path) {
                        warnings.append("Read-only")
                    }
                    if isStale, let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                        refreshedBookmarks[bm.id] = fresh
                    }
                    // Match AVExternalStorageDevice telemetry by volume name or UUID when available.
                    let volName = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? ""
                    let volUUID = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString) ?? ""
                    if let match = avDevices.first(where: {
                        (!$0.uuid.isEmpty && $0.uuid.caseInsensitiveCompare(volUUID) == .orderedSame) ||
                        (!volName.isEmpty && $0.name.caseInsensitiveCompare(volName) == .orderedSame)
                    }) {
                        matchedAVNames.insert(match.id)
                        warnings.append(contentsOf: match.warnings)
                        if free == 0, match.free > 0 { free = match.free }
                        if total == 0, match.total > 0 { total = match.total }
                    }
                } else {
                    // Drive unplugged: release stale security scope.
                    if let old = lock.withLock({ $0.activeScopedURLs.removeValue(forKey: bm.id) }) {
                        old.stopAccessingSecurityScopedResource()
                    }
                }
            } else {
                // Bookmark resolution failed (e.g. drive unplugged): release stale security scope so replug re-acquires it.
                if let old = lock.withLock({ $0.activeScopedURLs.removeValue(forKey: bm.id) }) {
                    old.stopAccessingSecurityScopedResource()
                }
            }

            if let mbps = bm.slowWriteSpeedMBps {
                warnings.append("Slow for ProRes (\(mbps) MB/s)")
            }

            targets.append(StorageTarget(
                id: bm.id,
                name: bm.name,
                kind: .externalFolder,
                url: usableURL,
                freeBytes: free,
                totalBytes: total,
                isConnected: connected,
                warnings: Array(NSOrderedSet(array: warnings)) as? [String] ?? warnings,
                measuredWriteMBps: bm.lastMeasuredMBps
            ))
        }

        // Surface any connected AVExternalStorageDevice not yet paired with a picked folder.
        for dev in avDevices where !matchedAVNames.contains(dev.id) {
            var w = dev.warnings
            w.append("Pick a folder to record here")
            targets.append(StorageTarget(
                id: dev.id,
                name: dev.name,
                kind: .avExternal,
                url: nil,
                freeBytes: dev.free,
                totalBytes: dev.total,
                isConnected: dev.connected,
                warnings: w,
                measuredWriteMBps: nil
            ))
        }

        let finalRefreshed = refreshedBookmarks
        let finalTargets = targets
        let mergedToPersist = lock.withLock { s -> [SavedBookmark]? in
            s.cachedTargets = finalTargets
            guard !finalRefreshed.isEmpty else { return nil }
            var changed = false
            for i in s.bookmarks.indices {
                if let fresh = finalRefreshed[s.bookmarks[i].id] {
                    s.bookmarks[i].bookmarkData = fresh
                    changed = true
                }
            }
            return changed ? s.bookmarks : nil
        }
        if let mergedToPersist {
            persistBookmarks(mergedToPersist)
        }
        return (targets, intCap)
    }

    private struct AVDeviceInfo {
        var id: String
        var name: String
        var uuid: String
        var free: Int64
        var total: Int64
        var connected: Bool
        var warnings: [String]
    }

    private static func discoverAVExternalDevices() -> [AVDeviceInfo] {
        #if targetEnvironment(simulator)
        return []
        #else
        guard AVExternalStorageDeviceDiscoverySession.isSupported,
              let session = AVExternalStorageDeviceDiscoverySession.shared else { return [] }
        return session.externalStorageDevices.map { dev in
            let uuid = dev.uuid?.uuidString ?? ""
            let name = dev.displayName ?? "External SSD"
            var warnings: [String] = []
            if #available(iOS 27.0, *) {
                for reason in dev.reasonsNotRecommendedForCaptureUse {
                    switch reason {
                    case .encrypted: warnings.append("Encrypted")
                    case .unsupportedFileSystem: warnings.append("Unsupported file system")
                    case .slowWritingSpeed: warnings.append("Slow write speed")
                    case .unknownWritingSpeed: warnings.append("Unknown write speed")
                    default: warnings.append(reason.rawValue)
                    }
                }
            } else {
                if dev.isNotRecommendedForCaptureUse {
                    warnings.append("Not recommended for capture")
                }
            }
            return AVDeviceInfo(
                id: "avext_\(uuid.isEmpty ? name : uuid)",
                name: name,
                uuid: uuid,
                free: dev.freeSize > 0 ? Int64(dev.freeSize) : 0,
                total: dev.totalSize > 0 ? Int64(dev.totalSize) : 0,
                connected: dev.isConnected,
                warnings: warnings.sorted()
            )
        }
        #endif
    }

    /// Adds a user-picked external folder (from `UIDocumentPickerViewController`) using iOS `bookmarkData()`.
    @discardableResult
    func addExternalFolder(_ url: URL) throws -> StorageTarget {
        let accessed = url.startAccessingSecurityScopedResource()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            if accessed { url.stopAccessingSecurityScopedResource() }
            throw StorageError.notADirectory
        }
        if url.resolvingSymlinksInPath().standardizedFileURL == internalRoot.resolvingSymlinksInPath().standardizedFileURL {
            if accessed { url.stopAccessingSecurityScopedResource() }
            let targets = refreshTargets()
            return targets.first(where: { $0.id == Self.internalID }) ?? targets[0]
        }
        // iOS does NOT support `.withSecurityScope`; `options: []` persists the security scope.
        let data: Data
        do {
            data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            throw error
        }

        let volName = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? ""
        let folderName = url.lastPathComponent
        let displayName = (!volName.isEmpty && volName != folderName) ? "\(volName) / \(folderName)" : folderName
        let id = "ext_\(UUID().uuidString.prefix(8))"

        let updated = lock.withLock { s -> [SavedBookmark] in
            // Deduplicate if same path already bookmarked.
            s.bookmarks.removeAll { existing in
                if let active = s.activeScopedURLs[existing.id], active.standardizedFileURL == url.standardizedFileURL {
                    active.stopAccessingSecurityScopedResource()
                    s.activeScopedURLs.removeValue(forKey: existing.id)
                    return true
                }
                return false
            }
            s.bookmarks.append(SavedBookmark(id: id, name: displayName, bookmarkData: data, lastMeasuredMBps: nil))
            if accessed { s.activeScopedURLs[id] = url }
            return s.bookmarks
        }
        persistBookmarks(updated)
        let targets = refreshTargets()
        onTargetsChanged?(targets)
        return targets.first(where: { $0.id == id }) ?? targets[0]
    }

    func removeExternalFolder(id: String) {
        guard id != Self.internalID else { return }
        let (updated, removedURL) = lock.withLock { s -> ([SavedBookmark], URL?) in
            s.bookmarks.removeAll { $0.id == id }
            let u = s.activeScopedURLs.removeValue(forKey: id)
            return (s.bookmarks, u)
        }
        removedURL?.stopAccessingSecurityScopedResource()
        persistBookmarks(updated)
        let targets = refreshTargets()
        onTargetsChanged?(targets)
    }

    /// Returns all currently connected writable/readable `.witness` root directories (internal first).
    func connectedRoots() -> [(url: URL, isExternal: Bool)] {
        let targets = lock.withLock { $0.cachedTargets }
        let list = targets.isEmpty ? refreshTargets() : targets
        var out: [(URL, Bool)] = [(internalRoot, false)]
        for t in list where t.kind == .externalFolder && t.isConnected {
            if let u = t.url, FileManager.default.fileExists(atPath: u.path) {
                out.append((u, true))
            }
        }
        return out
    }

    /// Resolves the active recording root for `preferredID`, gracefully falling back to internal if unplugged.
    func resolveActiveRoot(preferredID: String) -> (url: URL, isExternal: Bool, name: String, didFallback: Bool) {
        guard preferredID != Self.internalID else {
            return (internalRoot, false, "iPhone", false)
        }
        let targets = refreshTargets()
        if let t = targets.first(where: { $0.id == preferredID }),
           t.kind == .externalFolder,
           t.isConnected,
           let u = t.url,
           FileManager.default.isWritableFile(atPath: u.path) {
            return (u, true, t.name, false)
        }
        AppLogger.warn("storage", "preferred target \(preferredID) unavailable; falling back to internal")
        return (internalRoot, false, "iPhone", true)
    }

    /// Runs a 32 MB sequential write-speed benchmark (always cleans up its temporary `.part` file).
    func benchmark(targetID: String) async throws -> Double {
        let targets = refreshTargets()
        guard let target = targets.first(where: { $0.id == targetID }) else {
            throw StorageError.targetNotFound
        }
        guard target.isConnected else { throw StorageError.targetDisconnected }
        guard let dir = target.url else { throw StorageError.targetHasNoFolder }

        let benchTask = Task.detached(priority: .userInitiated) { () throws -> Double in
            let fm = FileManager.default
            let tmp = dir.appending(path: ".witness-bench-\(UUID().uuidString).part")
            Self.registerActivePart(tmp)
            defer {
                try? fm.removeItem(at: tmp)
                Self.unregisterActivePart(tmp)
            }

            let chunkBytes = 1_048_576 // 1 MiB
            let chunks = 32
            // Non-zero pseudo-random-ish pattern so APFS/SSD compression doesn't inflate speed.
            var pattern = Data(count: chunkBytes)
            pattern.withUnsafeMutableBytes { raw in
                let words = raw.bindMemory(to: UInt64.self)
                var x: UInt64 = 0x9E37_79B9_7F4A_7C15
                for i in 0..<words.count {
                    x ^= x << 13
                    x ^= x >> 7
                    x ^= x << 17
                    words[i] = x
                }
            }

            guard fm.createFile(atPath: tmp.path, contents: nil) else {
                throw StorageError.benchmarkFailed("Cannot create temporary file")
            }
            let h = try FileHandle(forWritingTo: tmp)
            defer { try? h.close() }
            // Disable OS buffer cache so we measure real sequential write throughput where supported.
            _ = fcntl(h.fileDescriptor, F_NOCACHE, 1)

            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<chunks {
                try Task.checkCancellation()
                try h.write(contentsOf: pattern)
            }
            try h.synchronize()
            let dt = max(0.001, CFAbsoluteTimeGetCurrent() - t0)
            let totalDecimalMB = Double(chunkBytes * chunks) / 1_000_000.0
            return totalDecimalMB / dt
        }
        let mbps: Double = try await withTaskCancellationHandler {
            try await benchTask.value
        } onCancel: {
            benchTask.cancel()
        }

        if targetID == Self.internalID {
            lock.withLock { $0.internalBenchMBps = mbps }
            defaults.set(mbps, forKey: Self.internalBenchKey)
        } else {
            let updated = lock.withLock { s -> [SavedBookmark] in
                if let i = s.bookmarks.firstIndex(where: { $0.id == targetID }) {
                    s.bookmarks[i].lastMeasuredMBps = mbps
                }
                return s.bookmarks
            }
            persistBookmarks(updated)
        }
        let refreshed = refreshTargets()
        onTargetsChanged?(refreshed)
        AppLogger.info("storage", String(format: "benchmark %@: %.1f MB/s", target.name, mbps))
        return mbps
    }

    /// Copies a `.witness` bundle to `targetID` with streaming 1 MB SHA-256 verification of every file.
    func copyBundle(
        _ bundleURL: URL,
        to targetID: String,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        let targets = refreshTargets()
        guard let target = targets.first(where: { $0.id == targetID }) else {
            throw StorageError.targetNotFound
        }
        guard target.isConnected else { throw StorageError.targetDisconnected }
        guard let destRoot = target.url else { throw StorageError.targetHasNoFolder }

        let result: Result<URL, Error> = await ManifestEngine.withSerializedAccess(for: bundleURL) {
            let task = Task.detached(priority: .userInitiated) { () throws -> URL in
                let fm = FileManager.default
                var lastReportedProgress = -1.0
                let emitProgress: (Double, String) -> Void = { frac, label in
                    if frac >= 1.0 || frac - lastReportedProgress >= 0.005 {
                        lastReportedProgress = frac
                        progress(frac, label)
                    }
                }
                let srcFiles = try ManifestEngine.eligibleFiles(in: bundleURL)
                let manifestURL = bundleURL.appending(path: ManifestEngine.filename)
                let manifestSnapshot: (data: Data, doc: ManifestEngine.Document, sha: String)?
                if fm.fileExists(atPath: manifestURL.path) {
                    let raw = try Data(contentsOf: manifestURL)
                    guard let decoded = try? JSONDecoder().decode(ManifestEngine.Document.self, from: raw) else {
                        throw StorageError.checksumMismatch(ManifestEngine.filename)
                    }
                    let sha = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
                    manifestSnapshot = (raw, decoded, sha)
                } else {
                    manifestSnapshot = nil
                }
                let totalBytes = max(1, Int64(SafeNumber.sum(srcFiles.lazy.map { Int(clamping: $0.size ?? 0) })))

                // Choose collision-free destination folder name.
                let baseStem = bundleURL.deletingPathExtension().lastPathComponent
                var destURL = destRoot.appending(path: "\(baseStem).witness", directoryHint: .isDirectory)
                var suffix = 2
                while fm.fileExists(atPath: destURL.path) {
                    destURL = destRoot.appending(path: "\(baseStem)-\(suffix).witness", directoryHint: .isDirectory)
                    suffix += 1
                }

                let staging = destRoot.appending(path: ".\(baseStem)-\(UUID().uuidString.prefix(6)).part", directoryHint: .isDirectory)
                Self.registerActivePart(staging)
                var succeeded = false
                defer {
                    if !succeeded { try? fm.removeItem(at: staging) }
                    Self.unregisterActivePart(staging)
                }
                try fm.createDirectory(at: staging, withIntermediateDirectories: true)

                var copiedBytes: Int64 = 0
                var expectedHashes: [(rel: String, sha: String, bytes: Int64)] = []
                expectedHashes.reserveCapacity(srcFiles.count)

                for item in srcFiles {
                    try Task.checkCancellation()
                    let dstFile = staging.appending(path: item.relPath)
                    try fm.createDirectory(at: dstFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    // Use `Data.write` instead of `FileManager.createFile` so real ENOSPC/permission errors propagate.
                    try Data().write(to: dstFile)

                    let srcH = try FileHandle(forReadingFrom: item.url)
                    defer { try? srcH.close() }
                    let dstH = try FileHandle(forWritingTo: dstFile)
                    defer { try? dstH.close() }

                    var hasher = SHA256()
                    var fileBytes: Int64 = 0
                    while true {
                        try Task.checkCancellation()
                        let chunk = try autoreleasepool { try srcH.read(upToCount: ManifestEngine.chunkSize) }
                        guard let chunk, !chunk.isEmpty else { break }
                        hasher.update(data: chunk)
                        try dstH.write(contentsOf: chunk)
                        fileBytes += Int64(chunk.count)
                        copiedBytes += Int64(chunk.count)
                        emitProgress(min(0.65, 0.65 * Double(copiedBytes) / Double(totalBytes)), "Copying \(item.relPath)")
                    }
                    try dstH.synchronize()
                    let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                    expectedHashes.append((item.relPath, hex, fileBytes))
                }

                // If the source had a manifest, verify it matches the exact copied file set and hashes,
                // then write the snapshot and hash-check the destination manifest.
                if let snap = manifestSnapshot {
                    let expectedMap = Dictionary(uniqueKeysWithValues: expectedHashes.map { ($0.rel, $0) })
                    guard snap.doc.files.count == expectedHashes.count else {
                        throw StorageError.checksumMismatch(ManifestEngine.filename)
                    }
                    var seenPaths = Set<String>()
                    for entry in snap.doc.files {
                        guard seenPaths.insert(entry.path).inserted,
                              let copied = expectedMap[entry.path],
                              copied.bytes == entry.bytes,
                              copied.sha.lowercased() == entry.sha256.lowercased() else {
                            throw StorageError.checksumMismatch(entry.path)
                        }
                    }
                    let dstManifest = staging.appending(path: ManifestEngine.filename)
                    try snap.data.write(to: dstManifest, options: .atomic)
                    let (mHex, mBytes) = try ManifestEngine.hashFile(at: dstManifest)
                    guard mBytes == Int64(snap.data.count), mHex == snap.sha else {
                        throw StorageError.checksumMismatch(ManifestEngine.filename)
                    }
                }

                // Read back and verify every copied file's SHA-256.
                var verifiedBytes: Int64 = 0
                for item in expectedHashes {
                    try Task.checkCancellation()
                    let dstFile = staging.appending(path: item.rel)
                    let (dstHex, dstBytes) = try ManifestEngine.hashFile(at: dstFile)
                    guard dstBytes == item.bytes, dstHex == item.sha else {
                        throw StorageError.checksumMismatch(item.rel)
                    }
                    verifiedBytes += dstBytes
                    emitProgress(0.65 + 0.35 * min(1.0, Double(verifiedBytes) / Double(totalBytes)), "Verifying \(item.rel)")
                }

                if manifestSnapshot == nil {
                    let doc = ManifestEngine.Document(
                        schema: 1,
                        created_at: SafeJSON.isoString(),
                        total_bytes: Int64(SafeNumber.sum(expectedHashes.lazy.map { Int(clamping: $0.bytes) })),
                        files: expectedHashes.map { ManifestEngine.FileEntry(path: $0.rel, bytes: $0.bytes, sha256: $0.sha) }
                    )
                    try SafeJSON.writeEncodable(doc, to: staging.appending(path: ManifestEngine.filename))
                }

                try fm.moveItem(at: staging, to: destURL)
                succeeded = true
                progress(1.0, "Copied & verified")
                AppLogger.info("storage", "copied \(bundleURL.lastPathComponent) -> \(destURL.path) (SHA-256 verified)")
                return destURL
            }
            return await withTaskCancellationHandler {
                await task.result
            } onCancel: {
                task.cancel()
            }
        }
        return try result.get()
    }

    private func persistBookmarks(_ list: [SavedBookmark]) {
        if let data = try? JSONEncoder().encode(list) {
            defaults.set(data, forKey: Self.bookmarksKey)
        }
    }
}
