import Foundation
import Network
import Darwin
import os

/// Errors thrown by `OffloadServer`.
enum OffloadError: Error, LocalizedError, Equatable {
    case invalidPort(UInt16)
    case startFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidPort(let p): "Invalid TCP port \(p)."
        case .startFailed(let m): "Could not start: \(m)"
        case .cancelled: "Offload server startup was cancelled."
        }
    }
}

/// Local Wi-Fi HTTP/1.1 offload server for `.witness` bundles using `NWListener` + Bonjour (`_witness._tcp`).
/// Features optional 6-digit PIN auth, strict path-traversal & symlink rejection, HTTP `Range` streaming
/// (256 KB chunks with backpressure), and zero-temp-disk streaming POSIX `ustar` `.tar` downloads.
final class OffloadServer: @unchecked Sendable {
    static let chunkSize = 262_144 // 256 KB
    private static let maxHeaderBytes = 65_536
    private static let maxBodyBytes = 1_048_576
    private static let maxConnections = 24
    private static let maxConnectionsPerPeer = 8
    private static let maxDrainingConnections = 32
    private static let drainTimeoutSeconds: Double = 20.0
    private static let headerReadTimeoutSeconds: Double = 15.0
    private static let statusThrottleSeconds: CFAbsoluteTime = 0.25
    private static let startupTimeoutSeconds: Double = 10.0
    private static let bonjourStartupTimeoutSeconds: Double = 60.0
    private static let dnsPolicyDeniedCode: Int32 = -65570 // kDNSServiceErr_PolicyDenied
    private static let localNetworkDeniedMessage = "Turn on Witness in Settings > Privacy & Security > Local Network."
    private static let maxOctalTarSize: Int64 = 0o77777777777 // 8 GiB - 1

    private struct State {
        var listener: NWListener?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var draining: [ObjectIdentifier: NWConnection] = [:]
        var drainingOrder: [ObjectIdentifier] = []
        var status = OffloadStatus()
        var generation: UInt64 = 0
        var requirePIN = false
        var pinSession = PINSession()
        var lastSpeedTime: CFAbsoluteTime = 0
        var lastSpeedBytes: Int64 = 0
        var pendingStart: CheckedContinuation<OffloadStatus, Error>?
    }

    private let rootsProvider: @Sendable () -> [URL]
    private let activeBundleProvider: @Sendable () -> URL?
    private let scriptStore: ScriptStore?
    private let pinClock: @Sendable () -> CFAbsoluteTime
    private let onScriptsChanged: (@Sendable () -> Void)?
    private let onStatus: (@Sendable (OffloadStatus) -> Void)?
    private let lock = NSLock()
    private var state = State()
    private let listenerQueue = DispatchQueue(label: "anomaly.witness.offload.listener", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "anomaly.witness.offload.io", qos: .userInitiated, attributes: .concurrent)

    init(
        rootsProvider: @escaping @Sendable () -> [URL],
        activeBundleProvider: @escaping @Sendable () -> URL? = { nil },
        scriptStore: ScriptStore? = nil,
        pinClock: @escaping @Sendable () -> CFAbsoluteTime = { CFAbsoluteTimeGetCurrent() },
        onScriptsChanged: (@Sendable () -> Void)? = nil,
        onStatus: (@Sendable (OffloadStatus) -> Void)? = nil
    ) {
        self.rootsProvider = rootsProvider
        self.activeBundleProvider = activeBundleProvider
        self.scriptStore = scriptStore
        self.pinClock = pinClock
        self.onScriptsChanged = onScriptsChanged
        self.onStatus = onStatus
    }

    deinit {
        stop()
    }

    var status: OffloadStatus {
        lock.withLock { state.status }
    }

    // MARK: - Lifecycle

    func start(
        port: UInt16 = 0,
        requirePIN: Bool = false,
        pin: String? = nil,
        advertiseBonjour: Bool = true
    ) async throws -> OffloadStatus {
        stop()

        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else {
            guard let p = NWEndpoint.Port(rawValue: port) else {
                throw OffloadError.invalidPort(port)
            }
            nwPort = p
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = false
        params.prohibitedInterfaceTypes = [.cellular]
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }

        let listener: NWListener
        do {
            listener = try NWListener(using: params, on: nwPort)
        } catch {
            throw OffloadError.startFailed(error.localizedDescription)
        }

        if advertiseBonjour {
            listener.service = NWListener.Service(name: "Witness", type: "_witness._tcp")
            listener.serviceRegistrationUpdateHandler = { change in
                AppLogger.debug("offload", "bonjour service update: \(change)")
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let gen = self.installListener(
                listener,
                requirePIN: requirePIN,
                pin: pin,
                continuation: continuation
            )

            listener.stateUpdateHandler = { [weak self, weak listener] newState in
                guard let self, let listener else { return }
                self.handleListenerState(newState, listener: listener, requestedPort: port, generation: gen)
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.acceptConnection(connection, generation: gen)
            }
            listener.start(queue: self.listenerQueue)

            let startupTimeout = advertiseBonjour ? Self.bonjourStartupTimeoutSeconds : Self.startupTimeoutSeconds
            self.listenerQueue.asyncAfter(deadline: .now() + startupTimeout) { [weak self] in
                self?.handleStartupTimeout(generation: gen)
            }
        }
    }

    func stop() {
        let (oldListener, oldConnections, pending, snapshot, shouldEmit) = lock.withLock {
            () -> (NWListener?, [NWConnection], CheckedContinuation<OffloadStatus, Error>?, OffloadStatus, Bool) in
            let wasActive = state.listener != nil || state.status.isRunning || !state.connections.isEmpty || !state.draining.isEmpty || state.pendingStart != nil
            state.generation &+= 1
            let l = state.listener
            let conns = Array(state.connections.values) + Array(state.draining.values)
            let p = state.pendingStart
            state.listener = nil
            state.connections.removeAll()
            state.draining.removeAll()
            state.drainingOrder.removeAll()
            state.pendingStart = nil
            state.lastSpeedTime = 0
            state.lastSpeedBytes = 0
            // Clear the published PIN, but keep its limiter through background stops.
            state.status = OffloadStatus()
            return (l, conns, p, state.status, wasActive)
        }

        if let oldListener {
            oldListener.stateUpdateHandler = nil
            oldListener.newConnectionHandler = nil
            oldListener.serviceRegistrationUpdateHandler = nil
            oldListener.cancel()
        }
        for conn in oldConnections {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        pending?.resume(throwing: OffloadError.cancelled)
        if shouldEmit {
            onStatus?(snapshot)
        }
    }

    private func installListener(
        _ listener: NWListener,
        requirePIN: Bool,
        pin: String?,
        continuation: CheckedContinuation<OffloadStatus, Error>
    ) -> UInt64 {
        let (gen, oldListener, oldConns, oldPending) = lock.withLock {
            () -> (UInt64, NWListener?, [NWConnection], CheckedContinuation<OffloadStatus, Error>?) in
            let prevListener = state.listener
            let prevConns = Array(state.connections.values) + Array(state.draining.values)
            let prevPending = state.pendingStart
            state.generation &+= 1
            state.listener = listener
            state.connections.removeAll()
            state.draining.removeAll()
            state.drainingOrder.removeAll()
            state.requirePIN = requirePIN
            state.pinSession.start(requirePIN: requirePIN, pin: pin)
            state.lastSpeedTime = CFAbsoluteTimeGetCurrent()
            state.lastSpeedBytes = 0
            state.status = OffloadStatus(
                isRunning: false,
                urlString: "",
                port: 0,
                pin: state.pinSession.pin,
                requirePIN: requirePIN,
                activeConnections: 0,
                bytesSent: 0,
                speedMBps: 0,
                errorMessage: nil
            )
            state.pendingStart = continuation
            return (state.generation, prevListener, prevConns, prevPending)
        }
        if let oldListener {
            oldListener.stateUpdateHandler = nil
            oldListener.newConnectionHandler = nil
            oldListener.cancel()
        }
        for conn in oldConns {
            conn.stateUpdateHandler = nil
            conn.cancel()
        }
        oldPending?.resume(throwing: OffloadError.cancelled)
        return gen
    }

    private func handleListenerState(
        _ newState: NWListener.State,
        listener: NWListener,
        requestedPort: UInt16,
        generation: UInt64
    ) {
        switch newState {
        case .ready:
            let boundPort = listener.port?.rawValue ?? requestedPort
            let host = Self.localWiFiIPv4()
            let (pending, snap) = lock.withLock { () -> (CheckedContinuation<OffloadStatus, Error>?, OffloadStatus?) in
                guard state.generation == generation else { return (nil, nil) }
                let now = CFAbsoluteTimeGetCurrent()
                state.lastSpeedTime = now
                state.lastSpeedBytes = state.status.bytesSent
                state.status.isRunning = true
                state.status.port = boundPort
                state.status.urlString = host.map { "http://\($0):\(boundPort)" } ?? ""
                state.status.errorMessage = nil
                let p = state.pendingStart
                state.pendingStart = nil
                return (p, state.status)
            }
            if let snap {
                let label = snap.urlString.isEmpty ? "port \(boundPort) (no local IPv4 address)" : snap.urlString
                AppLogger.info("offload", "listening at \(label)")
                onStatus?(snap)
                pending?.resume(returning: snap)
            }

        case .waiting(let err):
            AppLogger.warn("offload", "listener waiting: \(err.localizedDescription)")
            if case .dns(let code) = err, code == Self.dnsPolicyDeniedCode {
                failListener(listener, generation: generation, message: Self.localNetworkDeniedMessage)
                return
            }
            if case .dns = err, listener.service != nil, isCurrent(generation) {
                AppLogger.warn("offload", "disabling Bonjour advertisement after DNS error so TCP can proceed")
                listener.service = nil
            }
            let snap = lock.withLock { () -> OffloadStatus? in
                guard state.generation == generation, state.status.isRunning else { return nil }
                state.status.errorMessage = err.localizedDescription
                return state.status
            }
            if let snap { onStatus?(snap) }

        case .failed(let err):
            let message: String
            if case .dns(let code) = err, code == Self.dnsPolicyDeniedCode {
                message = Self.localNetworkDeniedMessage
            } else {
                message = err.localizedDescription
            }
            failListener(listener, generation: generation, message: message)

        case .cancelled:
            let pending = lock.withLock { () -> CheckedContinuation<OffloadStatus, Error>? in
                guard state.generation == generation else { return nil }
                let p = state.pendingStart
                state.pendingStart = nil
                return p
            }
            pending?.resume(throwing: OffloadError.cancelled)

        case .setup:
            break
        @unknown default:
            break
        }
    }

    private func failListener(_ listener: NWListener, generation: UInt64, message: String) {
        let (pending, snap, conns) = lock.withLock {
            () -> (CheckedContinuation<OffloadStatus, Error>?, OffloadStatus?, [NWConnection]) in
            guard state.generation == generation else { return (nil, nil, []) }
            state.generation &+= 1
            state.listener = nil
            let cs = Array(state.connections.values) + Array(state.draining.values)
            state.connections.removeAll()
            state.draining.removeAll()
            state.drainingOrder.removeAll()
            state.status.isRunning = false
            state.status.activeConnections = 0
            state.status.speedMBps = 0
            state.status.errorMessage = message
            let p = state.pendingStart
            state.pendingStart = nil
            return (p, state.status, cs)
        }
        listener.stateUpdateHandler = nil
        listener.newConnectionHandler = nil
        listener.cancel()
        for c in conns { c.stateUpdateHandler = nil; c.cancel() }
        if let snap {
            AppLogger.error("offload", "listener failed: \(message)")
            onStatus?(snap)
        }
        pending?.resume(throwing: OffloadError.startFailed(message))
    }

    private func handleStartupTimeout(generation: UInt64) {
        let (listener, pending, snap) = lock.withLock {
            () -> (NWListener?, CheckedContinuation<OffloadStatus, Error>?, OffloadStatus?) in
            guard state.generation == generation, let p = state.pendingStart else {
                return (nil, nil, nil)
            }
            state.generation &+= 1
            let l = state.listener
            state.listener = nil
            state.pendingStart = nil
            state.status.isRunning = false
            state.status.errorMessage = "Timed out waiting for TCP listener."
            return (l, p, state.status)
        }
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        if let snap { onStatus?(snap) }
        pending?.resume(throwing: OffloadError.startFailed("Timed out waiting for TCP listener."))
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        lock.withLock { state.generation == generation }
    }

    private func authConfig() -> (requirePIN: Bool, pin: String) {
        lock.withLock { (state.requirePIN, state.pinSession.pin) }
    }

    private static func peerKey(for connection: NWConnection) -> String {
        if case .hostPort(let host, _) = connection.endpoint {
            return "\(host)"
        }
        return "unknown"
    }

    /// The PIN and its failure history have the same lifetime, independent of the listener.
    struct PINSession {
        private static let pinPeerBackoffThreshold = 3
        private static let pinGlobalBackoffThreshold = 10
        private static let pinLockoutThreshold = 30
        private static let pinLockoutSeconds: CFAbsoluteTime = 300.0
        private static let maxTrackedPINPeers = 256

        private struct PINFailureRecord {
            var count: Int = 0
            var blockedUntil: CFAbsoluteTime = 0
        }

        private(set) var pin = ""
        private var pinIsAutoGenerated = false
        private var rotatedFrom: String?
        private var pinFailuresByPeer: [String: PINFailureRecord] = [:]
        private var globalPINFailures = PINFailureRecord()

        mutating func start(requirePIN: Bool, pin: String?) {
            if requirePIN, let pin, !pin.isEmpty {
                if OffloadServer.constantTimeEqual(pin, self.pin) { return }
                // The background drain may have rotated the PIN after the backend saved it.
                if let rotatedFrom, OffloadServer.constantTimeEqual(pin, rotatedFrom) { return }
                self = PINSession()
                self.pin = pin
            } else {
                self = PINSession()
                if requirePIN {
                    self.pin = String(Int.random(in: 100_000...999_999))
                    pinIsAutoGenerated = true
                }
            }
        }

        func retryAfterSeconds(for peer: String, now: CFAbsoluteTime) -> Int? {
            let peerUntil = pinFailuresByPeer[peer]?.blockedUntil ?? 0
            let until = max(peerUntil, globalPINFailures.blockedUntil)
            guard until > now else { return nil }
            return max(1, Int((until - now).rounded(.up)))
        }

        mutating func recordFailure(for peer: String, now: CFAbsoluteTime) -> String? {
            if pinFailuresByPeer.count >= Self.maxTrackedPINPeers, pinFailuresByPeer[peer] == nil {
                pinFailuresByPeer = pinFailuresByPeer.filter { $0.value.blockedUntil > now }
                if pinFailuresByPeer.count >= Self.maxTrackedPINPeers, let firstKey = pinFailuresByPeer.keys.first {
                    pinFailuresByPeer.removeValue(forKey: firstKey)
                }
            }

            var rec = pinFailuresByPeer[peer] ?? PINFailureRecord()
            rec.count += 1
            if rec.count >= Self.pinPeerBackoffThreshold {
                let exp = min(6, rec.count - Self.pinPeerBackoffThreshold)
                let delay = min(60.0, pow(2.0, Double(exp)))
                rec.blockedUntil = max(rec.blockedUntil, now + delay)
            }
            pinFailuresByPeer[peer] = rec

            globalPINFailures.count += 1
            if globalPINFailures.count >= Self.pinLockoutThreshold {
                globalPINFailures.count = 0
                globalPINFailures.blockedUntil = now + Self.pinLockoutSeconds
                if pinIsAutoGenerated {
                    rotatedFrom = pin
                    repeat { pin = String(Int.random(in: 100_000...999_999)) } while pin == rotatedFrom
                    return "Too many wrong PIN attempts. PIN rotated and locked for 5 minutes."
                }
                return "Too many wrong PIN attempts. Locked for 5 minutes."
            } else if globalPINFailures.count >= Self.pinGlobalBackoffThreshold {
                let exp = min(6, globalPINFailures.count - Self.pinGlobalBackoffThreshold)
                let delay = min(60.0, pow(2.0, Double(exp)))
                globalPINFailures.blockedUntil = max(globalPINFailures.blockedUntil, now + delay)
            }
            return nil
        }

        mutating func clearFailures(for peer: String) {
            pinFailuresByPeer.removeValue(forKey: peer)
        }
    }

    private func recordFailedPINAttempt(for peer: String, generation: UInt64) -> OffloadStatus? {
        lock.withLock {
            guard state.generation == generation,
                  let warning = state.pinSession.recordFailure(for: peer, now: pinClock()) else { return nil }
            state.status.pin = state.pinSession.pin
            state.status.errorMessage = warning
            AppLogger.warn("offload", "PIN lockout triggered after repeated failed attempts")
            return state.status
        }
    }

    private func clearPINFailures(for peer: String, generation: UInt64) {
        lock.withLock {
            guard state.generation == generation else { return }
            state.pinSession.clearFailures(for: peer)
        }
    }

    private func activeBundleCanonicalPath() -> String? {
        activeBundleProvider()?.standardizedFileURL.resolvingSymlinksInPath().path
    }

    // MARK: - Local IPv4

    /// Returns the preferred running local IPv4 address (`en0` Wi-Fi preferred, then other `en*`,
    /// `bridge*`, link-local on `en*`/`bridge*`, other non-cellular/non-tunnel interfaces, and `utun*`),
    /// or `nil` when no suitable local address is active.
    static func localWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return nil
        }
        defer { freeifaddrs(first) }

        let excludedPrefixes = ["pdp_ip", "ipsec", "ppp", "awdl", "llw"]
        var en0: String?
        var otherEn: String?
        var bridge: String?
        var linkLocal: String?
        var other: String?
        var utun: String?

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let ifa = cur.pointee
            ptr = ifa.ifa_next

            guard let addrPtr = ifa.ifa_addr, let namePtr = ifa.ifa_name else { continue }
            guard Int32(addrPtr.pointee.sa_family) == AF_INET else { continue }
            let flags = Int32(bitPattern: ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            let name = String(cString: namePtr)
            if excludedPrefixes.contains(where: { name.hasPrefix($0) }) { continue }

            var sinAddr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ip: String? = buf.withUnsafeMutableBufferPointer { raw in
                guard let base = raw.baseAddress,
                      inet_ntop(AF_INET, &sinAddr, base, socklen_t(INET_ADDRSTRLEN)) != nil else {
                    return nil
                }
                return String(cString: base)
            }
            guard let ip, !ip.isEmpty, !ip.hasPrefix("127."), ip != "0.0.0.0" else { continue }

            if ip.hasPrefix("169.254.") {
                if (name.hasPrefix("en") || name.hasPrefix("bridge")), linkLocal == nil {
                    linkLocal = ip
                }
                continue
            }

            if name == "en0" {
                en0 = ip
                break
            } else if name.hasPrefix("en"), otherEn == nil {
                otherEn = ip
            } else if name.hasPrefix("bridge"), bridge == nil {
                bridge = ip
            } else if name.hasPrefix("utun") {
                if utun == nil { utun = ip }
            } else if other == nil {
                other = ip
            }
        }

        return en0 ?? otherEn ?? bridge ?? linkLocal ?? other ?? utun
    }

    // MARK: - Connection Handling & Metrics

    private func acceptConnection(_ connection: NWConnection, generation: UInt64) {
        let id = ObjectIdentifier(connection)
        let peer = Self.peerKey(for: connection)
        let snap: OffloadStatus? = lock.withLock {
            guard state.generation == generation, state.connections.count < Self.maxConnections else { return nil }
            let held = state.connections.values.lazy.filter { Self.peerKey(for: $0) == peer }.count
            guard held < Self.maxConnectionsPerPeer else { return nil }
            state.connections[id] = connection
            state.status.activeConnections = state.connections.count
            if state.connections.count == 1 {
                state.lastSpeedTime = CFAbsoluteTimeGetCurrent()
                state.lastSpeedBytes = state.status.bytesSent
            }
            return state.status
        }
        guard let snap else {
            connection.cancel()
            return
        }
        onStatus?(snap)

        let headerDone = OSAllocatedUnfairLock(initialState: false)
        let headerTimeout = DispatchWorkItem { [weak self, weak connection] in
            let shouldCancel = headerDone.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            guard shouldCancel else { return }
            connection?.cancel()
            self?.removeConnection(id, generation: generation)
        }

        connection.stateUpdateHandler = { [weak self, weak connection] st in
            switch st {
            case .failed:
                headerDone.withLock { $0 = true }
                headerTimeout.cancel()
                connection?.cancel()
                self?.removeConnection(id, generation: generation)
            case .cancelled:
                headerDone.withLock { $0 = true }
                headerTimeout.cancel()
                self?.removeConnection(id, generation: generation)
            default:
                break
            }
        }
        connection.start(queue: ioQueue)
        ioQueue.asyncAfter(deadline: .now() + Self.headerReadTimeoutSeconds, execute: headerTimeout)
        receiveRequest(
            on: connection,
            id: id,
            generation: generation,
            accumulated: Data(),
            headerDone: headerDone,
            headerTimeout: headerTimeout
        )
    }

    private func removeConnection(_ id: ObjectIdentifier, generation: UInt64) {
        let snap: OffloadStatus? = lock.withLock {
            guard state.generation == generation else { return nil }
            if state.draining.removeValue(forKey: id) != nil {
                state.drainingOrder.removeAll { $0 == id }
            }
            guard state.connections.removeValue(forKey: id) != nil else { return nil }
            state.status.activeConnections = state.connections.count
            if state.connections.isEmpty {
                state.status.speedMBps = 0
            }
            return state.status
        }
        if let snap {
            onStatus?(snap)
        }
    }

    private func recordBytesSent(_ count: Int, generation: UInt64) {
        guard count > 0 else { return }
        let snap: OffloadStatus? = lock.withLock {
            guard state.generation == generation else { return nil }
            state.status.bytesSent += Int64(count)
            let now = CFAbsoluteTimeGetCurrent()
            let dt = now - state.lastSpeedTime
            guard dt >= Self.statusThrottleSeconds else { return nil }
            let delta = state.status.bytesSent - state.lastSpeedBytes
            let instant = Double(max(0, delta)) / dt / 1_000_000.0
            state.status.speedMBps = state.status.speedMBps > 0
                ? (0.4 * state.status.speedMBps + 0.6 * instant)
                : instant
            state.lastSpeedTime = now
            state.lastSpeedBytes = state.status.bytesSent
            return state.status
        }
        if let snap {
            onStatus?(snap)
        }
    }

    // MARK: - HTTP/1.1 Parsing

    private struct HTTPRequest {
        let method: String
        let rawPath: String
        let query: [String: String]
        let headers: [String: String]
        let version: String

        var hasAllowedOrigin: Bool {
            guard let host = headers["host"] else {
                return version == "HTTP/1.0" && headers["origin"] == nil
            }
            guard let destination = OffloadServer.localAuthority(host) else { return false }
            guard let origin = headers["origin"] else { return true }
            guard origin.prefix(7).lowercased() == "http://" else { return false }
            return OffloadServer.localAuthority(String(origin.dropFirst(7))) == destination
        }

        var mediaType: String {
            let value = headers["content-type"] ?? ""
            return value.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        }
    }

    /// Parse only a bare HTTP host and optional decimal port. Never resolve a DNS name.
    private static func localAuthority(_ value: String) -> NWEndpoint? {
        // Up to 253 bytes of DNS name, an optional final dot, colon and five port digits.
        guard !value.isEmpty, value.utf8.count <= 260,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:[]".contains($0)) }) else { return nil }
        var host = value.lowercased()[...]
        var port = NWEndpoint.Port.http
        if !host.hasSuffix("]"), let colon = host.lastIndex(of: ":") {
            let digits = host[host.index(after: colon)...]
            guard digits.allSatisfy(\.isNumber), let number = UInt16(digits), number > 0,
                  let parsed = NWEndpoint.Port(rawValue: number) else { return nil }
            port = parsed
            host = host[..<colon]
        }
        guard !host.isEmpty else { return nil }
        if host.hasPrefix("["), host.hasSuffix("]") {
            guard let address = IPv6Address(String(host.dropFirst().dropLast())) else { return nil }
            return .hostPort(host: .ipv6(address), port: port)
        }
        if let address = IPv4Address(String(host)) {
            return .hostPort(host: .ipv4(address), port: port)
        }

        // Check whole DNS suffixes after removing an optional root dot.
        let name = host.hasSuffix(".") ? host.dropLast() : host
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        let localName = labels.count == 1 || labels.last == "local" ||
            name.hasSuffix(".home.arpa") || name.hasSuffix(".internal")
        guard name.utf8.count <= 253, localName,
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }) else { return nil }
        return .hostPort(host: .name(String(host), nil), port: port)
    }

    private func receiveRequest(
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64,
        accumulated: Data,
        headerDone: OSAllocatedUnfairLock<Bool>,
        headerTimeout: DispatchWorkItem
    ) {
        guard isCurrent(generation) else {
            headerDone.withLock { $0 = true }
            headerTimeout.cancel()
            connection.cancel()
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] content, _, isComplete, error in
            guard let self, self.isCurrent(generation) else {
                headerDone.withLock { $0 = true }
                headerTimeout.cancel()
                connection.cancel()
                return
            }
            if error != nil {
                headerDone.withLock { $0 = true }
                headerTimeout.cancel()
                connection.cancel()
                self.removeConnection(id, generation: generation)
                return
            }
            var buffer = accumulated
            if let content, !content.isEmpty {
                buffer.append(content)
            }
            if let headerEnd = Self.findHeaderTerminator(in: buffer) {
                let won = headerDone.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                headerTimeout.cancel()
                guard won else { return }
                let headerData = buffer.subdata(in: 0..<headerEnd)
                guard let req = Self.parseRequest(headerData) else {
                    self.sendText(status: 400, reason: "Bad Request", body: "Malformed HTTP request.\n", headOnly: false, on: connection, id: id, generation: generation)
                    return
                }
                guard req.hasAllowedOrigin else {
                    self.sendText(status: 403, reason: "Forbidden", body: "Forbidden\n", headOnly: req.method == "HEAD",
                                  on: connection, id: id, generation: generation)
                    return
                }
                // Defer copying bytes received alongside the headers until the upload passes the gates.
                self.route(req, initialBody: buffer.subdata(in: (headerEnd + 4)..<buffer.count), isComplete: isComplete,
                           on: connection, id: id, generation: generation)
                return
            }
            if buffer.count > Self.maxHeaderBytes {
                let won = headerDone.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                headerTimeout.cancel()
                guard won else { return }
                self.sendText(status: 431, reason: "Request Header Fields Too Large", body: "Header too large.\n", headOnly: false, on: connection, id: id, generation: generation)
                return
            }
            if isComplete {
                headerDone.withLock { $0 = true }
                headerTimeout.cancel()
                connection.cancel()
                self.removeConnection(id, generation: generation)
                return
            }
            guard !headerDone.withLock({ $0 }) else { return }
            self.receiveRequest(
                on: connection,
                id: id,
                generation: generation,
                accumulated: buffer,
                headerDone: headerDone,
                headerTimeout: headerTimeout
            )
        }
    }

    private static func findHeaderTerminator(in data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        return data.withUnsafeBytes { raw -> Int? in
            let b = raw.bindMemory(to: UInt8.self)
            for i in 0...(b.count - 4) {
                if b[i] == 0x0D && b[i + 1] == 0x0A && b[i + 2] == 0x0D && b[i + 3] == 0x0A {
                    return i
                }
            }
            return nil
        }
    }

    private static func parseRequest(_ data: Data) -> HTTPRequest? {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return nil
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        let version = String(parts[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0", target.hasPrefix("/") else {
            return nil
        }

        let rawPath: String
        var query: [String: String] = [:]
        if let qIdx = target.firstIndex(of: "?") {
            rawPath = String(target[..<qIdx])
            let qStr = target[target.index(after: qIdx)...]
            for pair in qStr.split(separator: "&") {
                if let eq = pair.firstIndex(of: "=") {
                    let k = String(pair[..<eq]).removingPercentEncoding ?? String(pair[..<eq])
                    let vRaw = String(pair[pair.index(after: eq)...]).replacingOccurrences(of: "+", with: " ")
                    let v = vRaw.removingPercentEncoding ?? vRaw
                    query[k] = v
                } else {
                    let k = String(pair).removingPercentEncoding ?? String(pair)
                    query[k] = ""
                }
            }
        } else {
            rawPath = target
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { return nil }
            if method == "POST", key == "content-length", headers[key] != nil { return nil }
            if key == "host" || key == "origin" {
                // Duplicate authorities are ambiguous; an empty value fails the origin check.
                headers[key] = headers[key] == nil ? val : ""
            } else if key == "cookie", let existing = headers[key] {
                headers[key] = existing + "; " + val
            } else {
                headers[key] = val
            }
        }

        return HTTPRequest(method: method, rawPath: rawPath, query: query, headers: headers, version: version)
    }

    // MARK: - Routing & Auth

    private func rejectIfThrottled(
        _ peer: String, headOnly: Bool, on connection: NWConnection, id: ObjectIdentifier, generation: UInt64
    ) -> Bool {
        let retryAfter: Int? = lock.withLock {
            guard state.generation == generation else { return nil }
            return state.pinSession.retryAfterSeconds(for: peer, now: pinClock())
        }
        guard let retryAfter else { return false }
        sendJSON(
            status: 429,
            reason: "Too Many Requests",
            object: ["error": "rate_limited", "message": "Too many incorrect PIN attempts. Try again in \(retryAfter)s."],
            extraHeaders: [("Retry-After", String(retryAfter)), ("Cache-Control", "no-store")],
            headOnly: headOnly, on: connection, id: id, generation: generation
        )
        return true
    }

    private func authenticate(
        _ req: HTTPRequest,
        supplied: String?,
        expected: String,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) -> Bool {
        let headOnly = req.method == "HEAD"
        let peer = Self.peerKey(for: connection)
        if supplied != nil, rejectIfThrottled(peer, headOnly: headOnly, on: connection, id: id, generation: generation) {
            return false
        }
        guard let supplied, Self.constantTimeEqual(supplied, expected) else {
            if supplied != nil, let rotatedSnap = recordFailedPINAttempt(for: peer, generation: generation) {
                onStatus?(rotatedSnap)
            }
            let authHeaders: [(String, String)] = [
                ("WWW-Authenticate", "Bearer realm=\"Witness\""),
                ("Cache-Control", "no-store"),
            ]
            if req.rawPath == "/" {
                let html = Self.renderPINPage(hadWrongAttempt: supplied != nil)
                sendResponse(
                    status: 401,
                    reason: "Unauthorized",
                    headers: authHeaders + [("Content-Type", "text/html; charset=utf-8")],
                    body: Data(html.utf8),
                    headOnly: headOnly,
                    on: connection,
                    id: id,
                    generation: generation
                )
            } else {
                sendJSON(
                    status: 401,
                    reason: "Unauthorized",
                    object: ["error": "unauthorized", "message": "Valid PIN required."],
                    extraHeaders: authHeaders,
                    headOnly: headOnly,
                    on: connection,
                    id: id,
                    generation: generation
                )
            }
            return false
        }
        clearPINFailures(for: peer, generation: generation)
        return true
    }

    private func route(
        _ req: HTTPRequest,
        initialBody: @autoclosure () -> Data,
        isComplete: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        let headOnly = req.method == "HEAD"
        // The collection alone accepts a trailing slash. Validate encoded segments before
        // choosing the method allowlist or deciding whether a query PIN is permitted.
        let path = req.rawPath == "/api/scripts/" ? "/api/scripts" : req.rawPath
        let validation: PathValidationResult = path == "/" ? .success([]) : Self.validateRequestPath(path)
        let segments: [String]
        switch validation {
        case .success(let parts): segments = parts
        case .failure: segments = []
        }
        let scripts = segments.starts(with: ["api", "scripts"])
        let collection = scripts && segments.count == 2
        let detail = scripts && segments.count == 3
        let post = collection && req.method == "POST"
        let delete = detail && req.method == "DELETE"
        guard req.method == "GET" || headOnly || post || delete else {
            if case .failure(let code) = validation, path.hasPrefix("/api/scripts/") {
                sendJSON(status: code, reason: code == 403 ? "Forbidden" : "Bad Request",
                         object: ["error": "invalid_path"], headOnly: false, on: connection, id: id, generation: generation)
                return
            }
            let allow = collection ? "GET, HEAD, POST" : detail ? "GET, HEAD, DELETE" : "GET, HEAD"
            sendResponse(
                status: 405,
                reason: "Method Not Allowed",
                headers: [("Allow", allow), ("Content-Type", "text/plain; charset=utf-8")],
                body: Data("Method Not Allowed\n".utf8),
                headOnly: false,
                on: connection,
                id: id,
                generation: generation
            )
            return
        }

        let auth = authConfig()
        let supplied = Self.extractPIN(from: req, allowQuery: !scripts)
        // Header PINs are checked by authenticate. Check the peer before accepting a body PIN too.
        if post, auth.requirePIN, supplied == nil,
           rejectIfThrottled(Self.peerKey(for: connection), headOnly: false, on: connection, id: id, generation: generation) {
            return
        }
        let needsBodyPIN = auth.requirePIN && supplied == nil && post &&
            (req.mediaType == "application/json" || req.mediaType.isEmpty)
        var setCookieHeader: (String, String)?
        if auth.requirePIN && !needsBodyPIN {
            guard authenticate(req, supplied: supplied?.value, expected: auth.pin,
                               on: connection, id: id, generation: generation) else { return }
            if supplied?.fromQuery == true, req.rawPath == "/" {
                let encoded = auth.pin.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? auth.pin
                setCookieHeader = ("Set-Cookie", "witness_pin=\(encoded); Path=/; HttpOnly; SameSite=Strict")
            }
        }

        if req.rawPath == "/" {
            let takes = discoverTakes()
            let html = Self.renderIndexPage(takes: takes)
            var headers: [(String, String)] = [
                ("Content-Type", "text/html; charset=utf-8"),
                ("Cache-Control", "no-store"),
            ]
            if let setCookieHeader { headers.append(setCookieHeader) }
            sendResponse(status: 200, reason: "OK", headers: headers, body: Data(html.utf8), headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        if case .failure(let code) = validation {
            let reason = code == 403 ? "Forbidden" : "Bad Request"
            sendJSON(status: code, reason: reason, object: ["error": "invalid_path"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        if (collection || detail) && scriptStore == nil && !needsBodyPIN {
            sendJSON(status: 404, reason: "Not Found", object: ["error": "not_found"],
                     headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }
        if post {
            receiveScriptBody(req, initialBody: initialBody(), isComplete: isComplete, needsPIN: needsBodyPIN,
                              on: connection, id: id, generation: generation)
            return
        }
        if collection || detail {
            handleScripts(req, scriptID: detail ? segments[2] : nil, body: nil,
                          on: connection, id: id, generation: generation)
            return
        }

        if segments == ["api", "takes"] {
            let takes = discoverTakes()
            let payload: [[String: Any]] = takes.map { t in
                var item: [String: Any] = [
                    "id": t.id,
                    "name": t.name,
                    "size_bytes": t.sizeBytes,
                    "health": t.health,
                    "date": t.dateISO,
                    "has_manifest": t.hasManifest,
                    "file_count": t.fileCount,
                    "flagged": t.flagged,
                ]
                item["script_id"] = t.scriptID
                item["script_title"] = t.scriptTitle
                item["script_take_number"] = t.scriptTakeNumber
                return item
            }
            sendJSON(status: 200, reason: "OK", object: payload, headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        if segments.count == 4, segments[0] == "api", segments[1] == "takes" {
            let takeID = segments[2]
            switch segments[3] {
            case "manifest":
                handleServeFile(takeID: takeID, relComponents: [ManifestEngine.filename], rangeHeader: req.headers["range"], contentTypeOverride: "application/json; charset=utf-8", headOnly: headOnly, on: connection, id: id, generation: generation)
                return
            case "bundle.tar":
                handleBundleTar(takeID: takeID, headOnly: headOnly, on: connection, id: id, generation: generation)
                return
            case "files":
                handleListFiles(takeID: takeID, headOnly: headOnly, on: connection, id: id, generation: generation)
                return
            default:
                break
            }
        }

        if segments.count >= 5, segments[0] == "api", segments[1] == "takes", segments[3] == "files" {
            let takeID = segments[2]
            let rel = Array(segments[4...])
            handleServeFile(takeID: takeID, relComponents: rel, rangeHeader: req.headers["range"], contentTypeOverride: nil, headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        sendJSON(status: 404, reason: "Not Found", object: ["error": "not_found"], headOnly: headOnly, on: connection, id: id, generation: generation)
    }

    private static func extractPIN(from req: HTTPRequest, allowQuery: Bool) -> (value: String, fromQuery: Bool)? {
        if let h = req.headers["x-witness-pin"], !h.isEmpty {
            return (h, false)
        }
        if let auth = req.headers["authorization"] {
            let trimmed = auth.trimmingCharacters(in: .whitespaces)
            if trimmed.count > 7, trimmed.prefix(7).lowercased() == "bearer " {
                let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                if !token.isEmpty { return (token, false) }
            }
        }
        if allowQuery, let q = req.query["pin"], !q.isEmpty {
            return (q, true)
        }
        if let cookie = req.headers["cookie"] {
            for part in cookie.split(separator: ";") {
                let item = part.trimmingCharacters(in: .whitespaces)
                if let eq = item.firstIndex(of: "=") {
                    let name = item[..<eq].trimmingCharacters(in: .whitespaces)
                    if name == "witness_pin" {
                        let raw = String(item[item.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                        let val = raw.removingPercentEncoding ?? raw
                        if !val.isEmpty { return (val, false) }
                    }
                }
            }
        }
        return nil
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        var diff: UInt8 = ab.count == bb.count ? 0 : 1
        let count = max(ab.count, bb.count)
        for i in 0..<count {
            let x: UInt8 = i < ab.count ? ab[i] : 0
            let y: UInt8 = i < bb.count ? bb[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0 && ab.count == bb.count
    }

    // MARK: - Script uploads

    private static func isJSON(_ req: HTTPRequest, body: Data) -> Bool {
        if !req.mediaType.isEmpty { return req.mediaType == "application/json" }
        let bytes = body.dropFirst(body.starts(with: [0xef, 0xbb, 0xbf]) ? 3 : 0)
        let first = bytes.first { $0 != 0x20 && $0 != 0x09 && $0 != 0x0a && $0 != 0x0d }
        return first == 0x7b || first == 0x5b
    }

    private func receiveScriptBody(
        _ req: HTTPRequest,
        initialBody: Data,
        isComplete: Bool,
        needsPIN: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        @Sendable func reject(_ status: Int, _ reason: String, _ code: String, message: String? = nil) {
            var error = ["error": code]
            error["message"] = message
            self.sendJSON(status: status, reason: reason, object: error, extraHeaders: [("Cache-Control", "no-store")],
                          headOnly: false, on: connection, id: id, generation: generation)
        }

        guard req.headers["transfer-encoding"] == nil else {
            reject(501, "Not Implemented", "unsupported_transfer_encoding",
                   message: "Send Content-Length instead of chunked encoding.")
            return
        }
        guard let raw = req.headers["content-length"] else {
            if needsPIN {
                _ = authenticate(req, supplied: nil, expected: authConfig().pin,
                                 on: connection, id: id, generation: generation)
            } else {
                reject(411, "Length Required", "length_required")
            }
            return
        }
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }) else {
            reject(400, "Bad Request", "invalid_content_length")
            return
        }
        guard let length = Int(raw), length <= Self.maxBodyBytes, initialBody.count <= Self.maxBodyBytes else {
            reject(413, "Payload Too Large", "payload_too_large")
            return
        }

        let done = OSAllocatedUnfairLock(initialState: false)
        @Sendable func finish() -> Bool {
            done.withLock { finished in
                guard !finished else { return false }
                finished = true
                return true
            }
        }
        let timeout = DispatchWorkItem { [weak self, weak connection] in
            guard finish() else { return }
            connection?.cancel()
            self?.removeConnection(id, generation: generation)
        }

        @Sendable func consume(_ body: Data, complete: Bool) {
            guard self.isCurrent(generation) else {
                timeout.cancel()
                connection.cancel()
                return
            }
            let remaining = length - body.count
            if remaining > 0 && !complete {
                guard !done.withLock({ $0 }) else { return }
                connection.receive(minimumIncompleteLength: min(remaining, 65_536), maximumLength: remaining) {
                    content, _, ended, error in
                    var buffer = body
                    if let content { buffer.append(content) }
                    consume(buffer, complete: ended || error != nil)
                }
                return
            }
            guard finish() else { return }
            timeout.cancel()
            guard body.count <= Self.maxBodyBytes else {
                reject(413, "Payload Too Large", "payload_too_large")
                return
            }
            guard remaining == 0 else {
                reject(400, "Bad Request", "invalid_body_length")
                return
            }
            if needsPIN {
                var pin: String?
                if Self.isJSON(req, body: body),
                   let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    pin = object["pin"] as? String
                }
                guard self.authenticate(req, supplied: pin, expected: self.authConfig().pin,
                                        on: connection, id: id, generation: generation) else { return }
            }
            self.handleScripts(req, scriptID: nil, body: body, on: connection, id: id, generation: generation)
        }

        if initialBody.count < length && !isComplete {
            ioQueue.asyncAfter(deadline: .now() + 15, execute: timeout)
            if req.headers["expect"]?.lowercased() == "100-continue" {
                connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { error in
                    consume(initialBody, complete: error != nil)
                })
                return
            }
        }
        consume(initialBody, complete: isComplete)
    }

    private static func parseUpload(_ req: HTTPRequest, body: Data) throws -> (drafts: [ScriptDraft], batch: Bool) {
        if isJSON(req, body: body) {
            // The parser extracts only script fields, ignoring any top-level PIN.
            let drafts = try ScriptDocumentParser.parseJSON(body, allowEmptyBody: false)
            let object = try JSONSerialization.jsonObject(with: body)
            let batch = object is [Any] || (object as? [String: Any])?["scripts"] != nil
            return (drafts, batch)
        }
        guard ["", "text/plain", "text/markdown", "text/x-markdown"].contains(req.mediaType) else {
            throw ScriptError.unsupportedFile(req.mediaType)
        }
        guard let text = String(data: body, encoding: .utf8) else {
            throw ScriptError.invalidPayload("Expected UTF-8 text.")
        }
        let headerID = req.headers["x-script-id"] ?? ""
        if !headerID.isEmpty, !ScriptDocumentParser.isValidScriptID(headerID) {
            throw ScriptError.invalidID(headerID)
        }
        let draft = ScriptDocumentParser.parseMarkdown(
            text, fallbackTitle: req.headers["x-script-title"], fallbackID: headerID.isEmpty ? nil : headerID
        )
        return ([draft], false)
    }

    // MARK: - Scripts API

    private func handleScripts(
        _ req: HTTPRequest,
        scriptID: String?,
        body: Data?,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        guard isCurrent(generation) else { connection.cancel(); return }
        func respond(_ status: Int, _ reason: String, _ object: Any) {
            sendJSON(status: status, reason: reason, object: object, extraHeaders: [("Cache-Control", "no-store")],
                     headOnly: req.method == "HEAD", on: connection, id: id, generation: generation)
        }
        guard let scriptStore else {
            respond(404, "Not Found", ["error": "not_found"])
            return
        }
        do {
            if let scriptID {
                guard ScriptDocumentParser.isValidScriptID(scriptID) else { throw ScriptError.invalidID(scriptID) }
                if req.method == "DELETE" {
                    let count = discoverTakes().filter { $0.scriptID == scriptID }.count
                    let archive = req.query["archive"] == "true" || req.query["archive"] == "1"
                    if archive {
                        try scriptStore.setArchived(id: scriptID, archived: true)
                    } else {
                        try scriptStore.delete(id: scriptID)
                    }
                    onScriptsChanged?()
                    let result: [String: Any] = [
                        archive ? "archived" : "deleted": true, "id": scriptID, "keptTakeCount": count,
                    ]
                    respond(200, "OK", result)
                } else {
                    guard let script = scriptStore.script(id: scriptID) else { throw ScriptError.notFound(scriptID) }
                    respond(200, "OK", scriptPayloads([script], full: true)[0])
                }
            } else if let body {
                let upload = try Self.parseUpload(req, body: body)
                let saved = try scriptStore.upsertBatch(upload.drafts, allowEmptyBody: false)
                onScriptsChanged?()
                let results = scriptPayloads(saved, full: true)
                if upload.batch {
                    respond(201, "Created", ["scripts": results, "count": saved.count] as [String: Any])
                } else {
                    respond(201, "Created", results[0])
                }
            } else {
                respond(200, "OK", scriptPayloads(scriptStore.list(), full: false))
            }
        } catch let error as ScriptError {
            switch error {
            case .notFound: respond(404, "Not Found", ["error": "not_found"])
            case .invalidID: respond(400, "Bad Request", ["error": "invalid_id"])
            case .invalidPayload: respond(400, "Bad Request", ["error": "invalid_payload"])
            case .emptyScript: respond(400, "Bad Request", ["error": "empty_script"])
            case .tooManyScripts: respond(400, "Bad Request", ["error": "too_many_scripts"])
            case .payloadTooLarge: respond(413, "Payload Too Large", ["error": "payload_too_large"])
            case .unsupportedFile: respond(415, "Unsupported Media Type", ["error": "unsupported_media_type"])
            case .ioFailed: respond(500, "Internal Server Error", ["error": "io_failed"])
            }
        } catch {
            respond(500, "Internal Server Error", ["error": "io_failed"])
        }
    }

    private func scriptPayloads(_ scripts: [ScriptProject], full: Bool) -> [[String: Any]] {
        guard !scripts.isEmpty else { return [] }
        let byScript = Dictionary(grouping: discoverTakes(), by: \.scriptID)
        return scripts.map { script in
            let takes = (byScript[script.id] ?? []).sorted { a, b in
                switch (a.scriptTakeNumber, b.scriptTakeNumber) {
                case let (x?, y?) where x != y: return x < y
                case (_?, nil): return true
                case (nil, _?): return false
                default:
                    if a.sortDate != b.sortDate { return a.sortDate < b.sortDate }
                    return a.id < b.id
                }
            }
            var result: [String: Any] = [
                "id": script.id, "title": script.title, "wpm": script.effectiveWPM,
                "isArchived": script.isArchived, "createdAt": ScriptJSON.formatDate(script.createdAt),
                "updatedAt": ScriptJSON.formatDate(script.updatedAt), "takeCount": takes.count,
                "circledTakeCount": takes.filter(\.flagged).count, "takes": takes.map(Self.linkedTake),
            ]
            result["notes"] = script.trimmedNotes
            result["camera"] = script.camera?.rawValue
            if full {
                result["body"] = script.body
                result["beats"] = script.resolvedBeats.map { beat -> [String: Any] in
                    ["index": beat.index, "title": beat.title, "word_index": beat.wordIndex]
                }
            }
            return result
        }
    }

    private static func linkedTake(_ take: TakeSummary) -> [String: Any] {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encoded = take.id.addingPercentEncoding(withAllowedCharacters: allowed) ?? take.id
        let path = "/api/takes/\(encoded)"
        var item: [String: Any] = [
            "id": take.id, "folderName": take.id, "duration": take.durationSeconds,
            "circled": take.flagged, "createdAt": take.dateISO, "health": take.health,
            "sizeBytes": take.sizeBytes, "downloadPath": "\(path)/bundle.tar", "filesPath": "\(path)/files",
        ]
        item["takeNumber"] = take.scriptTakeNumber
        if take.hasManifest { item["manifestPath"] = "\(path)/manifest" }
        if take.hasScriptSnapshot { item["scriptSnapshotPath"] = "\(path)/files/\(ScriptSnapshot.relativePath)" }
        return item
    }

    // MARK: - Strict Path Validation & Symlink Rejection

    private enum PathValidationResult {
        case success([String])
        case failure(Int)
    }

    /// Decodes percent-encoding once per segment and rejects `..`, `.`, empty components, backslashes,
    /// null bytes, encoded slashes (`%2f`), and double-encoded traversal sequences.
    private static func validateRequestPath(_ rawPath: String) -> PathValidationResult {
        guard rawPath.hasPrefix("/"),
              !rawPath.contains("\0"),
              !rawPath.contains("\\"),
              !rawPath.contains("//") else {
            return .failure(400)
        }
        let rawSegments = rawPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard !rawSegments.isEmpty else { return .failure(400) }

        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(rawSegments.count)
        for rawSeg in rawSegments {
            guard !rawSeg.isEmpty else { return .failure(400) }
            guard let decoded = String(rawSeg).removingPercentEncoding else {
                return .failure(400)
            }
            if decoded.isEmpty || decoded.hasPrefix("/") {
                return .failure(400)
            }
            if decoded.contains("\0") || decoded.contains("\\") || decoded.contains("/") {
                return .failure(403)
            }
            if decoded == "." || decoded == ".." {
                return .failure(403)
            }
            let lower = decoded.lowercased()
            if lower == "%2e" || lower == "%2e%2e" || lower.contains("%2f") || lower.contains("%5c") || lower.contains("%00") {
                return .failure(403)
            }
            decodedSegments.append(decoded)
        }
        return .success(decodedSegments)
    }

    private static func isSymlinkOrMissing(_ path: String) -> (exists: Bool, isSymlink: Bool, mode: mode_t, size: Int64, mtime: Int64) {
        var st = stat()
        if Darwin.lstat(path, &st) != 0 {
            return (false, false, 0, 0, 0)
        }
        let kind = st.st_mode & S_IFMT
        return (true, kind == S_IFLNK, kind, Int64(st.st_size), Int64(st.st_mtimespec.tv_sec))
    }

    /// Resolves `components` strictly inside `bundleRoot`, rejecting any symlink component via `lstat`
    /// and verifying `resolvingSymlinksInPath()` stays inside the canonical bundle root.
    private static func resolveSafeRegularFile(in bundleRoot: URL, components: [String]) -> (path: String?, status: Int) {
        guard !components.isEmpty else { return (nil, 400) }
        let rootInfo = isSymlinkOrMissing(bundleRoot.path)
        guard rootInfo.exists, !rootInfo.isSymlink, rootInfo.mode == S_IFDIR else {
            return (nil, rootInfo.isSymlink ? 403 : 404)
        }

        let canonicalRoot = bundleRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        var current = canonicalRoot.hasSuffix("/") ? String(canonicalRoot.dropLast()) : canonicalRoot

        var lastMode: mode_t = 0
        for comp in components {
            guard !comp.isEmpty, comp != ".", comp != "..",
                  !comp.contains("/"), !comp.contains("\\"), !comp.contains("\0") else {
                return (nil, 403)
            }
            current += "/" + comp
            var st = stat()
            if Darwin.lstat(current, &st) != 0 {
                let err = errno
                return (nil, (err == ENOENT || err == ENOTDIR) ? 404 : 403)
            }
            let kind = st.st_mode & S_IFMT
            if kind == S_IFLNK {
                return (nil, 403)
            }
            // Also verify via URL resourceValues as defense-in-depth.
            if let isLink = try? URL(fileURLWithPath: current).resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink,
               isLink {
                return (nil, 403)
            }
            lastMode = kind
        }

        let resolved = URL(fileURLWithPath: current).standardizedFileURL.resolvingSymlinksInPath().path
        guard resolved.hasPrefix(rootPrefix) else {
            return (nil, 403)
        }
        guard lastMode == S_IFREG else {
            return (nil, 403)
        }
        return (resolved, 200)
    }

    // MARK: - Bundle Discovery

    private struct TakeSummary {
        let id: String
        let name: String
        let url: URL
        let sizeBytes: Int64
        let health: String
        let dateISO: String
        let sortDate: Date
        let hasManifest: Bool
        let fileCount: Int
        let durationSeconds: Double
        let flagged: Bool
        let scriptID: String?
        let scriptTitle: String?
        let scriptTakeNumber: Int?
        let hasScriptSnapshot: Bool
    }

    private func findBundle(id: String) -> (url: URL?, status: Int) {
        guard id.hasSuffix(".witness"), !id.contains("/"), !id.contains("\\"), !id.contains("\0"),
              id != ".", id != ".." else {
            return (nil, 404)
        }
        for root in rootsProvider() {
            let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
            let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
            let candidatePath = (canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/") + id
            let info = Self.isSymlinkOrMissing(candidatePath)
            guard info.exists else { continue }
            if info.isSymlink { return (nil, 403) }
            guard info.mode == S_IFDIR else { continue }
            let url = URL(fileURLWithPath: candidatePath, isDirectory: true)
            let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard resolved.hasPrefix(rootPrefix) else { return (nil, 403) }
            return (url, 200)
        }
        return (nil, 404)
    }

    private func discoverTakes() -> [TakeSummary] {
        let fm = FileManager.default
        let isoStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let isoPlainStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        let activePath = activeBundleCanonicalPath()
        var seenIDs: Set<String> = []
        var seenPaths: Set<String> = []
        var out: [TakeSummary] = []

        for root in rootsProvider() {
            let canonicalRoot = root.standardizedFileURL.resolvingSymlinksInPath()
            guard let names = try? fm.contentsOfDirectory(atPath: canonicalRoot.path) else { continue }
            for name in names.sorted() where name.hasSuffix(".witness") {
                if seenIDs.contains(name) { continue }
                let fullPath = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path + name : canonicalRoot.path + "/" + name
                if let activePath, fullPath == activePath { continue }
                let info = Self.isSymlinkOrMissing(fullPath)
                guard info.exists, !info.isSymlink, info.mode == S_IFDIR else { continue }
                guard seenPaths.insert(fullPath).inserted else { continue }
                seenIDs.insert(name)

                let bundleURL = URL(fileURLWithPath: fullPath, isDirectory: true)
                let entries = Self.collectBundleEntries(bundleRoot: bundleURL, includeDirectories: false)
                let totalSize = entries.reduce(Int64(0)) { $0 + $1.size }
                let manifestInfo = Self.isSymlinkOrMissing(fullPath + "/" + ManifestEngine.filename)
                let hasManifest = manifestInfo.exists && !manifestInfo.isSymlink && manifestInfo.mode == S_IFREG

                let infoJSONPath = fullPath + "/info.json"
                let infoFile = Self.isSymlinkOrMissing(infoJSONPath)
                let meta: [String: Any]? = (infoFile.exists && !infoFile.isSymlink && infoFile.mode == S_IFREG)
                    ? SafeJSON.readDictionary(from: URL(fileURLWithPath: infoJSONPath))
                    : nil

                let health: String
                if let h = meta?["health"] as? String, !h.isEmpty {
                    health = h
                } else if (meta?["unfinished"] as? Bool) == true {
                    health = "WARN"
                } else {
                    health = "CLEAN"
                }

                let fallbackDate = SafeJSON.parseBundleDate(from: name)
                    ?? Date(timeIntervalSince1970: TimeInterval(max(0, info.mtime)))
                let dateISO: String
                let sortDate: Date
                if let d = (meta?["started"] as? String) ?? (meta?["created_at"] as? String) ?? (meta?["date"] as? String), !d.isEmpty {
                    dateISO = d
                    sortDate = (try? isoStyle.parse(d)) ?? (try? isoPlainStyle.parse(d)) ?? fallbackDate
                } else {
                    dateISO = isoStyle.format(fallbackDate)
                    sortDate = fallbackDate
                }

                func trimmed(_ key: String) -> String? {
                    guard let value = (meta?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !value.isEmpty else { return nil }
                    return value
                }
                let seconds = (meta?["take_seconds"] as? NSNumber ?? meta?["seconds"] as? NSNumber)?.doubleValue ?? 0
                let takeNumber: Int?
                if let n = meta?["script_take_number"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                   let value = n as? Int, value > 0 {
                    takeNumber = value
                } else {
                    takeNumber = nil
                }
                let stem = String(name.dropLast(".witness".count))
                out.append(TakeSummary(
                    id: name,
                    name: stem,
                    url: bundleURL,
                    sizeBytes: totalSize,
                    health: health,
                    dateISO: dateISO,
                    sortDate: sortDate,
                    hasManifest: hasManifest,
                    fileCount: entries.count,
                    durationSeconds: seconds.isFinite && seconds >= 0 ? seconds : 0,
                    flagged: meta?["flagged"] as? Bool ?? false,
                    scriptID: trimmed("script_id"),
                    scriptTitle: trimmed("script_title"),
                    scriptTakeNumber: takeNumber,
                    hasScriptSnapshot: entries.contains { $0.relPath == ScriptSnapshot.relativePath }
                ))
            }
        }

        return out.sorted {
            if $0.sortDate != $1.sortDate { return $0.sortDate > $1.sortDate }
            return $0.id > $1.id
        }
    }

    private struct BundleEntry {
        let relPath: String
        let fullPath: String
        let isDirectory: Bool
        let size: Int64
        let mtime: Int64
    }

    /// Walks `bundleRoot` using `lstat`, never following symlinks, skipping symlinks, `.part`, and `.DS_Store`.
    private static func collectBundleEntries(bundleRoot: URL, includeDirectories: Bool) -> [BundleEntry] {
        let fm = FileManager.default
        let rootPath = bundleRoot.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var out: [BundleEntry] = []

        func walk(dirPath: String, relPrefix: String) {
            guard let names = try? fm.contentsOfDirectory(atPath: dirPath) else { return }
            for name in names.sorted() {
                if name == "." || name == ".." || name == ".DS_Store" || name.hasSuffix(".part") {
                    continue
                }
                let childPath = dirPath.hasSuffix("/") ? dirPath + name : dirPath + "/" + name
                let info = isSymlinkOrMissing(childPath)
                guard info.exists, !info.isSymlink else { continue }
                let resolved = URL(fileURLWithPath: childPath).standardizedFileURL.resolvingSymlinksInPath().path
                guard resolved.hasPrefix(rootPrefix) else { continue }
                let rel = relPrefix.isEmpty ? name : relPrefix + "/" + name
                if info.mode == S_IFDIR {
                    if includeDirectories {
                        out.append(BundleEntry(relPath: rel, fullPath: childPath, isDirectory: true, size: 0, mtime: max(0, info.mtime)))
                    }
                    walk(dirPath: childPath, relPrefix: rel)
                } else if info.mode == S_IFREG {
                    out.append(BundleEntry(relPath: rel, fullPath: childPath, isDirectory: false, size: max(0, info.size), mtime: max(0, info.mtime)))
                }
            }
        }

        walk(dirPath: rootPath, relPrefix: "")
        return out
    }

    // MARK: - File Listing & Range-Capable Streaming

    private func handleListFiles(
        takeID: String,
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        let (bundleURL, status) = findBundle(id: takeID)
        guard let bundleURL else {
            let reason = status == 403 ? "Forbidden" : "Not Found"
            sendJSON(status: status, reason: reason, object: ["error": status == 403 ? "forbidden" : "not_found"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }
        let entries = Self.collectBundleEntries(bundleRoot: bundleURL, includeDirectories: false)
        let list: [[String: Any]] = entries.map { ["path": $0.relPath, "bytes": $0.size] }
        sendJSON(status: 200, reason: "OK", object: list, headOnly: headOnly, on: connection, id: id, generation: generation)
    }

    private func handleServeFile(
        takeID: String,
        relComponents: [String],
        rangeHeader: String?,
        contentTypeOverride: String?,
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        let (bundleURL, bStatus) = findBundle(id: takeID)
        guard let bundleURL else {
            let reason = bStatus == 403 ? "Forbidden" : "Not Found"
            sendJSON(status: bStatus, reason: reason, object: ["error": bStatus == 403 ? "forbidden" : "not_found"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        let (resolvedPath, fStatus) = Self.resolveSafeRegularFile(in: bundleURL, components: relComponents)
        guard let resolvedPath else {
            let reason = fStatus == 403 ? "Forbidden" : (fStatus == 400 ? "Bad Request" : "Not Found")
            sendJSON(status: fStatus, reason: reason, object: ["error": reason.lowercased().replacingOccurrences(of: " ", with: "_")], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        // Open with O_NOFOLLOW to close any TOCTOU symlink race.
        let fd = Darwin.open(resolvedPath, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            let code = (errno == ELOOP || errno == EACCES) ? 403 : 404
            let reason = code == 403 ? "Forbidden" : "Not Found"
            sendJSON(status: code, reason: reason, object: ["error": reason.lowercased()], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0, (fst.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            sendJSON(status: 403, reason: "Forbidden", object: ["error": "forbidden"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        let fileSize = max(Int64(0), Int64(fst.st_size))
        let contentType = contentTypeOverride ?? Self.mimeType(forPath: resolvedPath)

        let statusCode: Int
        let reason: String
        let startOffset: Int64
        let sendLength: Int64
        var headers: [(String, String)] = [
            ("Content-Type", contentType),
            ("Accept-Ranges", "bytes"),
            ("X-Content-Type-Options", "nosniff"),
        ]

        if let rangeHeader, !rangeHeader.isEmpty {
            guard let (start, end) = Self.parseByteRange(rangeHeader, fileSize: fileSize) else {
                Darwin.close(fd)
                sendResponse(
                    status: 416,
                    reason: "Range Not Satisfiable",
                    headers: [
                        ("Content-Range", "bytes */\(fileSize)"),
                        ("Accept-Ranges", "bytes"),
                        ("Content-Type", "text/plain; charset=utf-8"),
                    ],
                    body: Data("Range Not Satisfiable\n".utf8),
                    headOnly: headOnly,
                    on: connection,
                    id: id,
                    generation: generation
                )
                return
            }
            statusCode = 206
            reason = "Partial Content"
            startOffset = start
            sendLength = end - start + 1
            headers.append(("Content-Range", "bytes \(start)-\(end)/\(fileSize)"))
        } else {
            statusCode = 200
            reason = "OK"
            startOffset = 0
            sendLength = fileSize
        }

        headers.append(("Content-Length", String(sendLength)))
        let headerData = Self.formatHeaders(status: statusCode, reason: reason, headers: headers)

        if headOnly || sendLength == 0 {
            Darwin.close(fd)
            sendFinalData(headerData, countPayload: 0, on: connection, id: id, generation: generation)
            return
        }

        let cursor = FileStreamCursor(fd: fd, offset: startOffset, remaining: sendLength)
        connection.send(content: headerData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, self.isCurrent(generation) else {
                cursor.close()
                connection.cancel()
                self?.removeConnection(id, generation: generation)
                return
            }
            self.pumpFileChunk(cursor: cursor, on: connection, id: id, generation: generation)
        })
    }

    private final class FileStreamCursor: @unchecked Sendable {
        private var fd: Int32
        private var offset: Int64
        private(set) var remaining: Int64

        init(fd: Int32, offset: Int64, remaining: Int64) {
            self.fd = fd
            self.offset = offset
            self.remaining = remaining
        }

        deinit {
            close()
        }

        func close() {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }

        /// Reads up to `maxBytes`; returns `nil` on I/O error or unexpected short EOF, empty `Data` when done.
        func nextChunk(maxBytes: Int) -> Data? {
            guard remaining > 0 else { return Data() }
            guard fd >= 0 else { return nil }
            let want = Int(min(Int64(maxBytes), remaining))
            var buf = Data(count: want)
            var got = 0
            let ok = buf.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return false }
                while got < want {
                    let n = Darwin.pread(fd, base + got, want - got, off_t(offset + Int64(got)))
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false } // unexpected EOF (file truncated mid-stream)
                    got += n
                }
                return true
            }
            guard ok else { return nil }
            offset += Int64(got)
            remaining -= Int64(got)
            return buf
        }
    }

    private func pumpFileChunk(
        cursor: FileStreamCursor,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        guard isCurrent(generation) else {
            cursor.close()
            connection.cancel()
            return
        }
        guard let chunk = cursor.nextChunk(maxBytes: Self.chunkSize) else {
            cursor.close()
            connection.cancel()
            removeConnection(id, generation: generation)
            return
        }
        if chunk.isEmpty {
            cursor.close()
            finishConnection(connection, id: id, generation: generation)
            return
        }
        let isLast = (cursor.remaining == 0)
        if isLast { cursor.close() }
        let sentCount = chunk.count
        connection.send(
            content: chunk,
            contentContext: isLast ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else {
                    cursor.close()
                    connection.cancel()
                    return
                }
                if error != nil || !self.isCurrent(generation) {
                    cursor.close()
                    connection.cancel()
                    self.removeConnection(id, generation: generation)
                    return
                }
                self.recordBytesSent(sentCount, generation: generation)
                if isLast {
                    self.drainAndClose(connection, id: id, generation: generation)
                } else {
                    self.pumpFileChunk(cursor: cursor, on: connection, id: id, generation: generation)
                }
            }
        )
    }

    /// Parses a single HTTP `Range: bytes=...` header (`start-end`, `start-`, or `-suffix`).
    static func parseByteRange(_ header: String, fileSize: Int64) -> (start: Int64, end: Int64)? {
        guard fileSize > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard let eq = trimmed.firstIndex(of: "=") else { return nil }
        let unit = trimmed[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
        guard unit == "bytes" else { return nil }
        let spec = trimmed[trimmed.index(after: eq)...].trimmingCharacters(in: .whitespaces)
        guard !spec.contains(",") else { return nil } // single range only
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)

        func isDigits(_ s: String) -> Bool { !s.isEmpty && s.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 } }

        if startStr.isEmpty {
            guard isDigits(endStr), let suffix = Int64(endStr), suffix > 0 else { return nil }
            let start = max(Int64(0), fileSize - suffix)
            return (start, fileSize - 1)
        }
        guard isDigits(startStr), let start = Int64(startStr), start >= 0, start < fileSize else {
            return nil
        }
        if endStr.isEmpty {
            return (start, fileSize - 1)
        }
        guard isDigits(endStr), let endRaw = Int64(endStr), endRaw >= start else {
            return nil
        }
        return (start, min(endRaw, fileSize - 1))
    }

    // MARK: - Zero-Temp-Disk Streaming POSIX `ustar` Tar

    private struct TarItem {
        let header: Data // 512 bytes
        let fullPath: String?
        let size: Int64
        let padBytes: Int
    }

    private func handleBundleTar(
        takeID: String,
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        let (bundleURL, bStatus) = findBundle(id: takeID)
        guard let bundleURL else {
            let reason = bStatus == 403 ? "Forbidden" : "Not Found"
            sendJSON(status: bStatus, reason: reason, object: ["error": bStatus == 403 ? "forbidden" : "not_found"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        if let activePath = activeBundleCanonicalPath(),
           bundleURL.standardizedFileURL.resolvingSymlinksInPath().path == activePath {
            sendJSON(
                status: 409,
                reason: "Conflict",
                object: ["error": "recording_active", "message": "Bundle is currently recording."],
                headOnly: headOnly,
                on: connection,
                id: id,
                generation: generation
            )
            return
        }

        let rootInfo = Self.isSymlinkOrMissing(bundleURL.path)
        guard rootInfo.exists, !rootInfo.isSymlink, rootInfo.mode == S_IFDIR else {
            sendJSON(status: 403, reason: "Forbidden", object: ["error": "forbidden"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }

        let entries = Self.collectBundleEntries(bundleRoot: bundleURL, includeDirectories: true)
        var items: [TarItem] = []
        items.reserveCapacity(entries.count + 1)
        var totalBytes: Int64 = 1024 // two 512-byte zero EOF blocks

        guard let rootHeader = Self.makeTarHeader(path: "\(takeID)/", isDirectory: true, size: 0, mtime: max(0, rootInfo.mtime)) else {
            sendJSON(status: 500, reason: "Internal Server Error", object: ["error": "tar_header_failed"], headOnly: headOnly, on: connection, id: id, generation: generation)
            return
        }
        items.append(TarItem(header: rootHeader, fullPath: nil, size: 0, padBytes: 0))
        totalBytes += Int64(rootHeader.count)

        for entry in entries {
            let tarPath = entry.isDirectory ? "\(takeID)/\(entry.relPath)/" : "\(takeID)/\(entry.relPath)"
            guard let hdr = Self.makeTarHeader(path: tarPath, isDirectory: entry.isDirectory, size: entry.size, mtime: entry.mtime) else {
                AppLogger.error("offload", "failed to build tar header for \(tarPath)")
                sendJSON(status: 500, reason: "Internal Server Error", object: ["error": "tar_header_failed"], headOnly: headOnly, on: connection, id: id, generation: generation)
                return
            }
            if entry.isDirectory {
                items.append(TarItem(header: hdr, fullPath: nil, size: 0, padBytes: 0))
                totalBytes += Int64(hdr.count)
            } else {
                let rem = Int(entry.size % 512)
                let pad = rem == 0 ? 0 : (512 - rem)
                items.append(TarItem(header: hdr, fullPath: entry.fullPath, size: entry.size, padBytes: pad))
                totalBytes += Int64(hdr.count) + entry.size + Int64(pad)
            }
        }

        let safeDownloadName = takeID
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "_")
            .replacingOccurrences(of: "\n", with: "_")
        let headers: [(String, String)] = [
            ("Content-Type", "application/x-tar"),
            ("Content-Disposition", "attachment; filename=\"\(safeDownloadName).tar\""),
            ("Content-Length", String(totalBytes)),
            ("X-Content-Type-Options", "nosniff"),
        ]
        let headerData = Self.formatHeaders(status: 200, reason: "OK", headers: headers)

        if headOnly {
            sendFinalData(headerData, countPayload: 0, on: connection, id: id, generation: generation)
            return
        }

        let cursor = TarStreamCursor(items: items)
        connection.send(content: headerData, contentContext: .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil, self.isCurrent(generation) else {
                cursor.close()
                connection.cancel()
                self?.removeConnection(id, generation: generation)
                return
            }
            self.pumpTarChunk(cursor: cursor, on: connection, id: id, generation: generation)
        })
    }

    private final class TarStreamCursor: @unchecked Sendable {
        private enum Phase {
            case header(offset: Int)
            case body(remaining: Int64)
            case padding(remaining: Int)
        }

        private let items: [TarItem]
        private var index = 0
        private var phase: Phase = .header(offset: 0)
        private var fd: Int32 = -1
        private var trailerRemaining = 1024

        var isDone: Bool { index >= items.count && trailerRemaining == 0 }

        init(items: [TarItem]) {
            self.items = items
        }

        deinit {
            close()
        }

        func close() {
            if fd >= 0 {
                Darwin.close(fd)
                fd = -1
            }
        }

        /// Produces up to `maxBytes` of tar stream; returns `nil` on read error or unexpected truncation.
        func nextChunk(maxBytes: Int) -> Data? {
            guard !isDone else { return Data() }
            var out = Data()
            out.reserveCapacity(min(maxBytes, OffloadServer.chunkSize))

            while out.count < maxBytes {
                let space = maxBytes - out.count
                if index >= items.count {
                    if trailerRemaining == 0 { break }
                    let take = min(space, trailerRemaining)
                    out.append(contentsOf: repeatElement(UInt8(0), count: take))
                    trailerRemaining -= take
                    continue
                }

                let item = items[index]
                switch phase {
                case .header(let off):
                    let hdrLen = item.header.count
                    let take = min(space, hdrLen - off)
                    out.append(item.header.subdata(in: off..<(off + take)))
                    if off + take < hdrLen {
                        phase = .header(offset: off + take)
                    } else if let path = item.fullPath, item.size > 0 {
                        let opened = Darwin.open(path, O_RDONLY | O_NOFOLLOW)
                        guard opened >= 0 else { return nil }
                        var fst = stat()
                        guard Darwin.fstat(opened, &fst) == 0,
                              (fst.st_mode & S_IFMT) == S_IFREG,
                              fst.st_size == item.size else {
                            Darwin.close(opened)
                            return nil
                        }
                        fd = opened
                        phase = .body(remaining: item.size)
                    } else {
                        if let path = item.fullPath {
                            var st = stat()
                            guard Darwin.lstat(path, &st) == 0,
                                  (st.st_mode & S_IFMT) == S_IFREG,
                                  st.st_size == 0 else {
                                return nil
                            }
                        }
                        index += 1
                        phase = .header(offset: 0)
                    }

                case .body(let remaining):
                    let want = Int(min(Int64(space), remaining))
                    let startCount = out.count
                    out.count = startCount + want
                    var got = 0
                    let ok = out.withUnsafeMutableBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return false }
                        while got < want {
                            let n = Darwin.read(fd, base + startCount + got, want - got)
                            if n < 0 {
                                if errno == EINTR { continue }
                                return false
                            }
                            if n == 0 { return false } // truncated mid-stream; abort rather than corrupt tar
                            got += n
                        }
                        return true
                    }
                    guard ok else {
                        close()
                        return nil
                    }
                    let left = remaining - Int64(got)
                    if left > 0 {
                        phase = .body(remaining: left)
                    } else {
                        var endSt = stat()
                        let sizeUnchanged = Darwin.fstat(fd, &endSt) == 0 && endSt.st_size == item.size
                        close()
                        guard sizeUnchanged else { return nil }
                        if item.padBytes > 0 {
                            phase = .padding(remaining: item.padBytes)
                        } else {
                            index += 1
                            phase = .header(offset: 0)
                        }
                    }

                case .padding(let remaining):
                    let take = min(space, remaining)
                    out.append(contentsOf: repeatElement(UInt8(0), count: take))
                    let left = remaining - take
                    if left > 0 {
                        phase = .padding(remaining: left)
                    } else {
                        index += 1
                        phase = .header(offset: 0)
                    }
                }
            }
            return out
        }
    }

    private func pumpTarChunk(
        cursor: TarStreamCursor,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        guard isCurrent(generation) else {
            cursor.close()
            connection.cancel()
            return
        }
        guard let chunk = cursor.nextChunk(maxBytes: Self.chunkSize) else {
            cursor.close()
            connection.cancel()
            removeConnection(id, generation: generation)
            return
        }
        if chunk.isEmpty {
            cursor.close()
            finishConnection(connection, id: id, generation: generation)
            return
        }
        let isLast = cursor.isDone
        if isLast { cursor.close() }
        let sentCount = chunk.count
        connection.send(
            content: chunk,
            contentContext: isLast ? .finalMessage : .defaultMessage,
            isComplete: true,
            completion: .contentProcessed { [weak self] error in
                guard let self else {
                    cursor.close()
                    connection.cancel()
                    return
                }
                if error != nil || !self.isCurrent(generation) {
                    cursor.close()
                    connection.cancel()
                    self.removeConnection(id, generation: generation)
                    return
                }
                self.recordBytesSent(sentCount, generation: generation)
                if isLast {
                    self.drainAndClose(connection, id: id, generation: generation)
                } else {
                    self.pumpTarChunk(cursor: cursor, on: connection, id: id, generation: generation)
                }
            }
        )
    }

    /// Builds a tar header for `path`: a single 512-byte `ustar` block when it fits, or a POSIX.1-2001
    /// PAX `x` `path=` extended header (padded to 512 bytes) followed by the `ustar` entry header so
    /// long paths are never silently dropped.
    static func makeTarHeader(path: String, isDirectory: Bool, size: Int64, mtime: Int64) -> Data? {
        guard !path.isEmpty else { return nil }
        if let ustar = makeUstarHeader(path: path, isDirectory: isDirectory, size: size, mtime: mtime) {
            return ustar
        }
        let paxRecord = makePaxRecord(key: "path", value: path)
        let paxHeader = makeUstarBlock(
            nameBytes: Array("PaxHeader/entry".utf8),
            prefixBytes: [],
            typeflag: 0x78, // 'x' POSIX PAX extended header for the next entry
            mode: 0o644,
            size: Int64(paxRecord.count),
            mtime: mtime
        )
        let paxRem = paxRecord.count % 512
        let paxPad = paxRem == 0 ? 0 : (512 - paxRem)

        var fallbackName = truncateUTF8(path, maxBytes: isDirectory ? 99 : 100)
        if fallbackName.isEmpty {
            fallbackName = Array("entry".utf8)
        }
        if isDirectory, fallbackName.last != 0x2F {
            fallbackName.append(0x2F)
        }
        let entryHeader = makeUstarBlock(
            nameBytes: fallbackName,
            prefixBytes: [],
            typeflag: isDirectory ? 0x35 : 0x30,
            mode: isDirectory ? 0o755 : 0o644,
            size: isDirectory ? 0 : size,
            mtime: mtime
        )

        var out = Data()
        out.reserveCapacity(512 + paxRecord.count + paxPad + 512)
        out.append(paxHeader)
        out.append(paxRecord)
        if paxPad > 0 {
            out.append(contentsOf: repeatElement(UInt8(0), count: paxPad))
        }
        out.append(entryHeader)
        return out
    }

    /// Formats a POSIX.1-2001 PAX extended header record: `"<length> <key>=<value>\n"`.
    private static func makePaxRecord(key: String, value: String) -> Data {
        let body = Array(" \(key)=\(value)\n".utf8)
        var total = body.count + 1
        while true {
            let prefix = Array(String(total).utf8)
            let candidate = prefix.count + body.count
            if candidate == total {
                var out = Data()
                out.reserveCapacity(total)
                out.append(contentsOf: prefix)
                out.append(contentsOf: body)
                return out
            }
            total = candidate
        }
    }

    private static func truncateUTF8(_ string: String, maxBytes: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(min(maxBytes, string.utf8.count))
        for scalar in string.unicodeScalars {
            let encoded = scalar.utf8
            if out.count + encoded.count > maxBytes { break }
            out.append(contentsOf: encoded)
        }
        return out
    }

    /// Builds a 512-byte POSIX.1-1988 `ustar` header, splitting long paths across `prefix` (155) and `name` (100).
    /// Returns `nil` if the UTF-8 path cannot fit in `ustar` `prefix`/`name`.
    static func makeUstarHeader(path: String, isDirectory: Bool, size: Int64, mtime: Int64) -> Data? {
        guard let (nameBytes, prefixBytes) = splitUstarPath(path) else { return nil }
        return makeUstarBlock(
            nameBytes: nameBytes,
            prefixBytes: prefixBytes,
            typeflag: isDirectory ? 0x35 : 0x30,
            mode: isDirectory ? 0o755 : 0o644,
            size: isDirectory ? 0 : size,
            mtime: mtime
        )
    }

    private static func makeUstarBlock(
        nameBytes: [UInt8],
        prefixBytes: [UInt8],
        typeflag: UInt8,
        mode: UInt64,
        size: Int64,
        mtime: Int64
    ) -> Data {
        var hdr = [UInt8](repeating: 0, count: 512)

        func writeBytes(_ bytes: [UInt8], at offset: Int, maxLen: Int) {
            let n = min(bytes.count, maxLen)
            for i in 0..<n { hdr[offset + i] = bytes[i] }
        }
        func writeOctal(_ value: UInt64, digits: Int, at offset: Int) {
            let raw = String(value, radix: 8)
            let padded = raw.count >= digits
                ? String(raw.suffix(digits))
                : String(repeating: "0", count: digits - raw.count) + raw
            writeBytes(Array(padded.utf8), at: offset, maxLen: digits)
            hdr[offset + digits] = 0
        }

        writeBytes(nameBytes, at: 0, maxLen: 100)
        writeOctal(mode, digits: 7, at: 100)                        // mode
        writeOctal(0, digits: 7, at: 108)                           // uid
        writeOctal(0, digits: 7, at: 116)                           // gid

        let cleanSize = max(Int64(0), size)
        if cleanSize <= maxOctalTarSize {
            writeOctal(UInt64(cleanSize), digits: 11, at: 124)
        } else {
            // GNU/BSD base-256 size extension for files >= 8 GiB (e.g. long ProRes takes).
            hdr[124] = 0x80
            let u = UInt64(cleanSize)
            for i in 0..<8 {
                hdr[128 + i] = UInt8((u >> UInt64((7 - i) * 8)) & 0xFF)
            }
        }

        let cleanMtime = UInt64(min(maxOctalTarSize, max(Int64(0), mtime)))
        writeOctal(cleanMtime, digits: 11, at: 136)

        // Fill checksum field (148..<156) with 8 ASCII spaces before summing.
        for i in 148..<156 { hdr[i] = 0x20 }

        hdr[156] = typeflag // '5' dir, '0' regular file, 'x' PAX extended header
        // linkname 157..<257 stays zero
        writeBytes([0x75, 0x73, 0x74, 0x61, 0x72, 0x00], at: 257, maxLen: 6) // "ustar\0"
        writeBytes([0x30, 0x30], at: 263, maxLen: 2)                          // "00"
        writeBytes(Array("witness".utf8), at: 265, maxLen: 31)
        writeBytes(Array("staff".utf8), at: 297, maxLen: 31)
        writeOctal(0, digits: 7, at: 329) // devmajor
        writeOctal(0, digits: 7, at: 337) // devminor
        if !prefixBytes.isEmpty {
            writeBytes(prefixBytes, at: 345, maxLen: 155)
        }

        var sum: UInt32 = 0
        for b in hdr { sum &+= UInt32(b) }
        let chk = String(format: "%06o", sum)
        writeBytes(Array(chk.utf8), at: 148, maxLen: 6)
        hdr[154] = 0x00
        hdr[155] = 0x20

        return Data(hdr)
    }

    private static func splitUstarPath(_ path: String) -> (name: [UInt8], prefix: [UInt8])? {
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty else { return nil }
        if bytes.count <= 100 {
            return (bytes, [])
        }
        // Choose rightmost '/' (not leading, not trailing) with prefix <= 155 and name <= 100.
        var splitIdx: Int?
        let upper = min(155, bytes.count - 2)
        if upper >= 1 {
            for k in stride(from: upper, through: 1, by: -1) {
                if bytes[k] == 0x2F {
                    let nameLen = bytes.count - k - 1
                    if nameLen >= 1 && nameLen <= 100 {
                        splitIdx = k
                        break
                    }
                }
            }
        }
        guard let k = splitIdx else { return nil }
        return (Array(bytes[(k + 1)...]), Array(bytes[0..<k]))
    }

    // MARK: - HTTP Response Helpers

    private static func formatHeaders(status: Int, reason: String, headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(reason)\r\n"
        for (k, v) in headers {
            s += "\(k): \(v)\r\n"
        }
        s += "Connection: close\r\n\r\n"
        return Data(s.utf8)
    }

    private func sendResponse(
        status: Int,
        reason: String,
        headers: [(String, String)],
        body: Data,
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        var all = headers
        if !all.contains(where: { $0.0.lowercased() == "content-length" }) {
            all.append(("Content-Length", String(body.count)))
        }
        if !all.contains(where: { $0.0.lowercased() == "x-content-type-options" }) {
            all.append(("X-Content-Type-Options", "nosniff"))
        }
        var payload = Self.formatHeaders(status: status, reason: reason, headers: all)
        let bodyCount = headOnly ? 0 : body.count
        if !headOnly { payload.append(body) }
        sendFinalData(payload, countPayload: bodyCount, on: connection, id: id, generation: generation)
    }

    private func sendText(
        status: Int,
        reason: String,
        body: String,
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        sendResponse(
            status: status,
            reason: reason,
            headers: [("Content-Type", "text/plain; charset=utf-8")],
            body: Data(body.utf8),
            headOnly: headOnly,
            on: connection,
            id: id,
            generation: generation
        )
    }

    private func sendJSON(
        status: Int,
        reason: String,
        object: Any,
        extraHeaders: [(String, String)] = [],
        headOnly: Bool,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        let data = (try? SafeJSON.data(from: object, pretty: false)) ?? Data("{}".utf8)
        sendResponse(
            status: status,
            reason: reason,
            headers: extraHeaders + [("Content-Type", "application/json; charset=utf-8")],
            body: data,
            headOnly: headOnly,
            on: connection,
            id: id,
            generation: generation
        )
    }

    private func sendFinalData(
        _ data: Data,
        countPayload: Int,
        on connection: NWConnection,
        id: ObjectIdentifier,
        generation: UInt64
    ) {
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let self else {
                connection.cancel()
                return
            }
            if error == nil, countPayload > 0 {
                self.recordBytesSent(countPayload, generation: generation)
            }
            if error == nil {
                self.drainAndClose(connection, id: id, generation: generation)
            } else {
                connection.cancel()
                self.removeConnection(id, generation: generation)
            }
        })
    }

    private func finishConnection(_ connection: NWConnection, id: ObjectIdentifier, generation: UInt64) {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            guard let self else {
                connection.cancel()
                return
            }
            self.drainAndClose(connection, id: id, generation: generation)
        })
    }

    /// Moves a FIN-sent connection out of `activeConnections` and waits briefly for the peer's FIN
    /// before calling `cancel()`, preventing premature TCP RST while keeping `stop()` instant.
    private func drainAndClose(_ connection: NWConnection, id: ObjectIdentifier, generation: UInt64) {
        let (snap, shouldDrain, evicted) = lock.withLock { () -> (OffloadStatus?, Bool, [NWConnection]) in
            guard state.generation == generation else { return (nil, false, []) }
            let removed = state.connections.removeValue(forKey: id) != nil
            if state.draining.updateValue(connection, forKey: id) == nil {
                state.drainingOrder.append(id)
            }
            var toEvict: [NWConnection] = []
            while state.draining.count > Self.maxDrainingConnections, !state.drainingOrder.isEmpty {
                let oldestID = state.drainingOrder.removeFirst()
                if oldestID == id {
                    state.drainingOrder.append(oldestID)
                    break
                }
                if let oldConn = state.draining.removeValue(forKey: oldestID) {
                    toEvict.append(oldConn)
                }
            }
            if removed {
                state.status.activeConnections = state.connections.count
                if state.connections.isEmpty { state.status.speedMBps = 0 }
                return (state.status, true, toEvict)
            }
            return (nil, true, toEvict)
        }
        for oldConn in evicted {
            oldConn.cancel()
        }
        if let snap { onStatus?(snap) }
        guard shouldDrain else {
            connection.cancel()
            return
        }
        armDrainReceive(connection, id: id, generation: generation)
        ioQueue.asyncAfter(deadline: .now() + Self.drainTimeoutSeconds) { [weak self] in
            self?.finishDrain(connection, id: id, generation: generation)
        }
    }

    private func armDrainReceive(_ connection: NWConnection, id: ObjectIdentifier, generation: UInt64) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                self.finishDrain(connection, id: id, generation: generation)
            } else {
                let stillDraining = self.lock.withLock {
                    self.state.generation == generation && self.state.draining[id] != nil
                }
                if stillDraining {
                    self.armDrainReceive(connection, id: id, generation: generation)
                }
            }
        }
    }

    private func finishDrain(_ connection: NWConnection, id: ObjectIdentifier, generation: UInt64) {
        let existed = lock.withLock { () -> Bool in
            guard state.generation == generation else { return false }
            guard state.draining.removeValue(forKey: id) != nil else { return false }
            state.drainingOrder.removeAll { $0 == id }
            return true
        }
        if existed {
            connection.cancel()
        }
    }

    private static func mimeType(forPath path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "mov": "video/quicktime"
        case "mp4", "m4v": "video/mp4"
        case "wav": "audio/wav"
        case "caf": "audio/x-caf"
        case "json", "jsonl": "application/json; charset=utf-8"
        case "csv": "text/csv; charset=utf-8"
        case "txt", "obj", "usda", "py", "jsx", "cube": "text/plain; charset=utf-8"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "heic", "heif": "image/heic"
        case "dng": "image/x-adobe-dng"
        case "exr": "image/x-exr"
        case "hdr": "image/vnd.radiance"
        case "glb": "model/gltf-binary"
        case "usdz": "model/vnd.usdz+zip"
        case "tar": "application/x-tar"
        case "zip": "application/zip"
        default: "application/octet-stream"
        }
    }

    // MARK: - Minimal Dark HTML UI

    private static func htmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func urlSegmentEncode(_ s: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%&'\"<>")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    private static func renderPINPage(hadWrongAttempt: Bool) -> String {
        let errorLine = hadWrongAttempt ? "<p class=\"err\">Incorrect PIN. Try again.</p>" : ""
        return """
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Witness Offload</title>
        <style>
        *{box-sizing:border-box}
        body{margin:0;min-height:100vh;display:grid;place-items:center;background:#101214;color:#F2F2EF;font:15px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif;padding:24px}
        main{width:100%;max-width:340px;background:#17181A;border:1px solid #222427;border-radius:12px;padding:24px}
        h1{margin:0 0 6px;font-size:18px;font-weight:600;letter-spacing:-0.01em}
        p{margin:0 0 16px;color:#9A9DA2;font-size:13px}
        .err{color:#FF453A;margin-bottom:12px}
        input{width:100%;padding:10px 12px;border-radius:8px;border:1px solid #2C2F33;background:#101214;color:#F2F2EF;font:600 20px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;letter-spacing:0.2em;text-align:center;margin-bottom:12px}
        input:focus{outline:1px solid #F2F2EF;border-color:#F2F2EF}
        button{width:100%;padding:10px 14px;border:0;border-radius:8px;background:#F2F2EF;color:#101214;font:600 14px/1.2 inherit;cursor:pointer}
        </style>
        </head>
        <body>
        <main>
        <h1>Witness Offload</h1>
        <p>Enter the 6-digit PIN shown on your iPhone.</p>
        \(errorLine)
        <form method="GET" action="/">
        <input type="password" name="pin" inputmode="numeric" autocomplete="one-time-code" maxlength="32" placeholder="000000" autofocus required>
        <button type="submit">Unlock</button>
        </form>
        </main>
        </body>
        </html>
        """
    }

    private static func renderIndexPage(takes: [TakeSummary]) -> String {
        var rows = ""
        if takes.isEmpty {
            rows = "<div class=\"empty\">No recordings yet.</div>"
        } else {
            for t in takes {
                let encID = urlSegmentEncode(t.id)
                let safeID = htmlEscape(t.id)
                let safeName = htmlEscape(t.name)
                let safeHealth = htmlEscape(t.health)
                let safeDate = htmlEscape(t.dateISO)
                let safeSize = htmlEscape(Formatters.bytes(t.sizeBytes))
                let healthClass = t.health == "DROPS" ? "h-drops" : (t.health == "WARN" ? "h-warn" : "h-clean")
                let manifestLink = t.hasManifest
                    ? "<a class=\"btn ghost\" href=\"/api/takes/\(encID)/manifest\">Manifest</a>"
                    : ""
                rows += """
                <section class="take" data-id="\(safeID)">
                  <div class="row">
                    <div class="meta">
                      <div class="title">\(safeName)<span class="ext">.witness</span></div>
                      <div class="sub">\(safeDate) · <span class="num">\(safeSize)</span> · <span class="num">\(t.fileCount)</span> files · <span class="health \(healthClass)">\(safeHealth)</span></div>
                    </div>
                    <div class="actions">
                      \(manifestLink)
                      <button type="button" class="btn ghost browse-btn" data-enc="\(encID)">Files</button>
                      <a class="btn primary" href="/api/takes/\(encID)/bundle.tar">Download .tar</a>
                    </div>
                  </div>
                  <div class="files" hidden></div>
                </section>
                """
            }
        }

        return #"""
        <!doctype html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Witness Offload</title>
        <style>
        *{box-sizing:border-box}
        body{margin:0;background:#101214;color:#F2F2EF;font:14px/1.45 -apple-system,BlinkMacSystemFont,"SF Pro Text",system-ui,sans-serif}
        .wrap{max-width:920px;margin:0 auto;padding:32px 20px 64px}
        header{display:flex;align-items:baseline;justify-content:space-between;gap:12px;margin-bottom:20px;padding-bottom:14px;border-bottom:1px solid #222427}
        h1{margin:0;font-size:20px;font-weight:600;letter-spacing:-0.01em}
        .count{color:#9A9DA2;font-size:13px;font-variant-numeric:tabular-nums}
        .list{border:1px solid #222427;border-radius:10px;background:#17181A;overflow:hidden}
        .take+.take{border-top:1px solid #222427}
        .row{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:12px;padding:14px 16px}
        .title{font-weight:600;font-size:15px;word-break:break-all}
        .ext{color:#7C8086;font-weight:400}
        .sub{color:#9A9DA2;font-size:12px;margin-top:2px}
        .num{font-variant-numeric:tabular-nums}
        .health{font-weight:600;letter-spacing:0.03em}
        .h-clean{color:#F2F2EF}
        .h-warn{color:#E0B252}
        .h-drops{color:#FF453A}
        .actions{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
        .btn{display:inline-flex;align-items:center;padding:7px 12px;border-radius:7px;font:500 13px/1.2 inherit;text-decoration:none;cursor:pointer;border:1px solid transparent}
        .btn.primary{background:#F2F2EF;color:#101214}
        .btn.ghost{background:#222427;color:#F2F2EF;border-color:#2C2F33}
        .btn:hover{opacity:0.88}
        .files{border-top:1px solid #222427;background:#101214;padding:8px 16px;max-height:320px;overflow:auto}
        .file{display:flex;justify-content:space-between;gap:16px;padding:5px 0;font-size:12px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace}
        .file+.file{border-top:1px solid #1B1D20}
        .file a{color:#F2F2EF;text-decoration:none;word-break:break-all}
        .file a:hover{text-decoration:underline}
        .file span{color:#9A9DA2;white-space:nowrap;font-variant-numeric:tabular-nums}
        .empty{padding:32px 16px;text-align:center;color:#9A9DA2}
        </style>
        </head>
        <body>
        <div class="wrap">
          <header>
            <h1>Witness Offload</h1>
            <span class="count">\#(takes.count) \#(takes.count == 1 ? "recording" : "recordings")</span>
          </header>
          <div class="list">
            \#(rows)
          </div>
        </div>
        <script>
        function fmtBytes(n){
          if(n<1000)return n+" B";
          const u=["KB","MB","GB","TB"];let i=-1;
          do{n/=1000;i++}while(n>=1000&&i<u.length-1);
          return n.toFixed(n>=100?0:1)+" "+u[i];
        }
        document.querySelectorAll(".browse-btn").forEach(btn=>{
          btn.addEventListener("click",async()=>{
            const sec=btn.closest(".take"),box=sec.querySelector(".files"),enc=btn.dataset.enc;
            if(!box.hidden){box.hidden=true;return;}
            box.hidden=false;
            if(box.dataset.loaded)return;
            box.textContent="Loading…";
            try{
              const res=await fetch("/api/takes/"+enc+"/files");
              if(!res.ok)throw new Error("HTTP "+res.status);
              const items=await res.json();
              box.textContent="";
              if(!items.length){box.textContent="Empty bundle.";return;}
              for(const it of items){
                const row=document.createElement("div");row.className="file";
                const a=document.createElement("a");
                a.href="/api/takes/"+enc+"/files/"+it.path.split("/").map(encodeURIComponent).join("/");
                a.textContent=it.path;
                const sz=document.createElement("span");sz.textContent=fmtBytes(it.bytes);
                row.append(a,sz);box.appendChild(row);
              }
              box.dataset.loaded="1";
            }catch(e){box.textContent="Could not load files: "+e.message;}
          });
        });
        </script>
        </body>
        </html>
        """#
    }
}
