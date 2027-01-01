import Testing
import Foundation
import AVFoundation
import CoreVideo
import Network
import os
@testable import Witness

@Suite("OffloadServer & MovieWriter")
struct OffloadAndMovieWriterTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-net-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    /// Sends a raw request over TCP (no URLSession path normalization!) and reads until EOF.
    private func rawTCP(port: UInt16, request: String, host: NWEndpoint.Host = .ipv4(.loopback)) async throws -> Data {
        let conn = NWConnection(host: host, port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "test.http.\(UUID().uuidString)")
        return try await withCheckedThrowingContinuation { cont in
            let done = OSAllocatedUnfairLock(initialState: false)
            let finish: (Result<Data, Error>) -> Void = { r in
                let first = done.withLock { d -> Bool in if d { return false }; d = true; return true }
                guard first else { return }
                conn.cancel()
                cont.resume(with: r)
            }
            var accum = Data()
            func recv() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { data, _, isComplete, err in
                    if let data, !data.isEmpty { accum.append(data) }
                    if isComplete { finish(.success(accum)); return }
                    if let err {
                        if !accum.isEmpty { finish(.success(accum)) } else { finish(.failure(err)) }
                        return
                    }
                    recv()
                }
            }
            q.asyncAfter(deadline: .now() + 8.0) {
                finish(.failure(NSError(domain: "TestHTTP", code: -1, userInfo: [NSLocalizedDescriptionKey: "timeout"])))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    conn.send(content: Data(request.utf8), completion: .contentProcessed { err in
                        if let err { finish(.failure(err)) } else { recv() }
                    })
                case .failed(let e):
                    finish(.failure(e))
                default:
                    break
                }
            }
            conn.start(queue: q)
        }
    }

    private func rawHTTP(
        port: UInt16, request: String, host: NWEndpoint.Host = .ipv4(.loopback)
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        let raw = try await rawTCP(port: port, request: request, host: host)
        let sep = Data("\r\n\r\n".utf8)
        let r = try #require(raw.range(of: sep), "Missing HTTP header terminator")
        let headStr = String(decoding: raw[..<r.lowerBound], as: UTF8.self)
        let body = Data(raw[r.upperBound...])
        let lines = headStr.components(separatedBy: "\r\n")
        let status = Int(lines.first?.split(separator: " ").dropFirst().first ?? "") ?? 0
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let idx = l.firstIndex(of: ":") {
                let k = l[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = l[l.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        return (status, headers, body)
    }

    @Test("Offload accepts LAN hosts and same-origin HTTP requests, even with the PIN off")
    func offloadRequestOrigins() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ScriptStore(documentsRoot: root)
        let server = OffloadServer(rootsProvider: { [] }, scriptStore: store)
        let state = try await server.start(requirePIN: false, advertiseBonjour: false)
        defer { server.stop() }
        let port = state.port
        let ipv6 = "[\(IPv6Address.loopback)]"
        let allowed = [
            "Host: localhost", "Host: camera-1", "Host: camera.local.:\(port)", "Host: \(ipv6)",
            "Host: \(IPv4Address.loopback):\(port)\r\nOrigin: http://\(IPv4Address.loopback):\(port)",
            "Host: \(ipv6):\(port)\r\nOrigin: http://\(ipv6):\(port)",
            "Host: Camera.local:\(port)\r\nOrigin: http://camera.local:\(port)",
            "Host: camera.home.arpa", "Host: rig.camera.internal",
            "Host: Camera.HOME.arpa.:\(port)\r\nOrigin: http://camera.home.arpa.:\(port)",
            "Host: Camera.INTERNAL.:\(port)\r\nOrigin: http://camera.internal.:\(port)",
            "Host: localhost:80\r\nOrigin: http://localhost",
        ]
        let denied = [
            "Host: camera.example", "Host: camera.local.example:\(port)",
            "Host: camera.lan", "Host: camera.LAN.:\(port)",
            "Host: camera.home.arpa.example", "Host: camera.internal.example",
            "Host: camera.nothome.arpa", "Host: camera.notinternal",
            "Host: camera.example\r\nOrigin: http://camera.example",
            "Host: \(IPv6Address.loopback)", "Host: [camera]", "Host: camera:65536",
            "Host: camera.local\r\nOrigin: null", "Host: camera\r\nOrigin: http://other",
            "Host: camera.local:8080\r\nOrigin: http://camera.local:8081",
            "Host: camera.local:8080\r\nOrigin: http://camera.local",
            "Host: camera.local\r\nOrigin: https://camera.local",
            "Host: camera.local\r\nOrigin: http://camera.local/path",
            "Host: localhost\r\nOrigin: http://other@localhost",
            "Host: bad.example\r\nHost: localhost",
            "Host: localhost\r\nOrigin: null\r\nOrigin: http://localhost",
        ]
        for (expected, cases) in [(200, allowed), (403, denied)] {
            for (index, fields) in cases.enumerated() {
                let response = try await rawHTTP(port: port, request: "GET /api/takes HTTP/1.1\r\n\(fields)\r\n\r\n")
                #expect(response.status == expected, "Host/Origin case \(index)")
                #expect(response.headers["access-control-allow-origin"] == nil)
            }
        }
        let legacy = try await rawHTTP(port: port, request: "GET / HTTP/1.0\r\n\r\n")
        #expect(legacy.status == 200)
        let missing = try await rawHTTP(port: port, request: "HEAD / HTTP/1.1\r\n\r\n")
        #expect(missing.status == 403 && missing.body.isEmpty)

        // Withhold the promised bytes. A cross-site request must get its final response immediately.
        let post = "POST /api/scripts HTTP/1.1\r\nHost: camera.local:\(port)\r\n"
        let rejected = try await rawHTTP(port: port, request: post +
            "Origin: http://other.local\r\nContent-Type: text/plain\r\nContent-Length: 32\r\n\r\n")
        #expect(rejected.status == 403)
        #expect(store.list().isEmpty)

        let body = #"{"id":"intro","title":"Intro","body":"Read this."}"#
        let saved = try await rawHTTP(port: port, request: post +
            "Origin: http://camera.local:\(port)\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        #expect(saved.status == 201)
        let deletion = try await rawHTTP(port: port, request:
            "DELETE /api/scripts/intro HTTP/1.1\r\nHost: camera.local:\(port)\r\nOrigin: null\r\n\r\n")
        #expect(deletion.status == 403)
        #expect(store.script(id: "intro")?.body == "Read this.")
    }

    @Test("Eight active connections fill only one peer's slots and closing one frees its slot")
    func offloadPeerLimit() async throws {
        let server = OffloadServer(rootsProvider: { [] })
        let state = try await server.start(advertiseBonjour: false)
        defer { server.stop() }
        let port = try #require(NWEndpoint.Port(rawValue: state.port))
        let idle = (0..<8).map { _ in NWConnection(host: .ipv4(.loopback), port: port, using: .tcp) }
        defer { idle.forEach { $0.cancel() } }
        func waitForConnections(_ count: Int) async throws {
            for _ in 0..<300 {
                if server.status.activeConnections == count { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(server.status.activeConnections == count)
        }
        for connection in idle {
            connection.start(queue: .global())
            connection.send(content: Data("GET / HTTP/1.1\r\n".utf8), completion: .idempotent)
        }
        try await waitForConnections(8)
        let request = "GET /api/takes HTTP/1.1\r\nHost: localhost\r\n\r\n"
        do {
            let ninth = try await rawTCP(port: state.port, request: request)
            #expect(ninth.isEmpty)
        } catch is NWError {
            // Cancelling an incoming connection can produce a reset instead of a clean EOF.
        }
        #expect(server.status.activeConnections == 8)
        let other = try await rawHTTP(port: state.port, request: request, host: .ipv6(.loopback))
        #expect(other.status == 200)
        idle[0].cancel()
        try await waitForConnections(7)
        let replacement = try await rawHTTP(port: state.port, request: request)
        #expect(replacement.status == 200)
    }

    @Test("Same-PIN restart preserves failures and throttles uploads before 100 Continue")
    func offloadUploadBackoff() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        // Freeze only the PIN clock so a pause between requests cannot expire the backoff.
        let server = OffloadServer(rootsProvider: { [] }, scriptStore: ScriptStore(documentsRoot: root), pinClock: { 1_000 })
        let state = try await server.start(requirePIN: true, advertiseBonjour: false)
        defer { server.stop() }
        let wrong = "GET /api/takes HTTP/1.1\r\nHost: localhost\r\nX-Witness-PIN: 000000\r\n\r\n"
        for _ in 0..<2 {
            let response = try await rawHTTP(port: state.port, request: wrong)
            try #require(response.status == 401)
        }
        let forbidden = try await rawHTTP(port: state.port, request:
            "GET /?pin=\(state.pin) HTTP/1.1\r\nHost: localhost\r\nOrigin: null\r\n\r\n")
        #expect(forbidden.status == 403)
        #expect(forbidden.headers["set-cookie"] == nil)
        server.stop()
        #expect(server.status.pin.isEmpty)
        let resumed = try await server.start(requirePIN: true, pin: state.pin, advertiseBonjour: false)
        try #require(resumed.pin == state.pin)
        let third = try await rawHTTP(port: resumed.port, request: wrong)
        try #require(third.status == 401)
        let limited = try await rawHTTP(port: resumed.port, request:
            "POST /api/scripts HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: 128\r\nExpect: 100-continue\r\n\r\n")
        #expect(limited.status == 429)
        #expect(limited.headers["retry-after"] == "1")
        #expect(limited.headers["cache-control"] == "no-store")
    }

    @Test("Resuming keeps the global lockout and rotates only generated PINs")
    func offloadPINLockout() {
        for fixed in [false, true] {
            var session = OffloadServer.PINSession()
            session.start(requirePIN: true, pin: fixed ? "424242" : nil)
            let original = session.pin
            // Space failures beyond each backoff, resuming just before the lockout.
            for attempt in 1...30 {
                if attempt == 30 { session.start(requirePIN: true, pin: original) }
                let now = Double(attempt * 61)
                #expect(session.retryAfterSeconds(for: "peer", now: now) == nil)
                let warning = session.recordFailure(for: "peer", now: now)
                #expect((warning != nil) == (attempt == 30))
                if attempt == 3 {
                    session.start(requirePIN: true, pin: original)
                    #expect(session.retryAfterSeconds(for: "peer", now: now) == 1)
                    #expect(session.retryAfterSeconds(for: "other", now: now) == nil)
                }
            }
            let current = session.pin
            #expect((current == original) == fixed)
            // A stale snapshot from the background drain cannot restore a retired PIN.
            session.start(requirePIN: true, pin: original)
            #expect(session.pin == current)
            session.start(requirePIN: true, pin: current)
            let lockedAt = Double(30 * 61)
            #expect(session.retryAfterSeconds(for: "other", now: lockedAt + 1) == 299)
            #expect(session.retryAfterSeconds(for: "other", now: lockedAt + 300) == nil)
        }
    }

    @Test("OffloadServer serves /api/takes, Range 206, valid ustar bundle.tar, blocks traversal/symlink, enforces PIN 401")
    func offloadServerEndToEnd() async throws {
        let root = try makeTempDir()
        let outside = root.appending(path: "secret.txt")
        let libRoot = root.appending(path: "lib")
        let bundleName = "2026-12-23 17.00.00.witness"
        let bundle = libRoot.appending(path: bundleName)
        try FileManager.default.createDirectory(at: bundle.appending(path: "take"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("TOP_SECRET".utf8).write(to: outside)
        try SafeJSON.writeThrowing(["format": "witness", "version": 2, "health": "CLEAN"], to: bundle.appending(path: "info.json"))
        // 600 KB payload exercises multi-chunk 256 KB streaming on both /files and /bundle.tar.
        let payload = Data((0..<600_000).map { UInt8($0 % 251) })
        try payload.write(to: bundle.appending(path: "take/sample.bin"))
        try FileManager.default.createSymbolicLink(at: bundle.appending(path: "evil_link"), withDestinationURL: outside)
        _ = await ManifestEngine.generate(for: bundle)

        let server = OffloadServer(rootsProvider: { [libRoot] })
        let st = try await server.start(port: 0, requirePIN: true, pin: "424242", advertiseBonjour: false)
        defer { server.stop() }
        #expect(st.isRunning && st.port > 0)
        let encodedID = bundleName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!

        // 1. Missing PIN -> 401
        let unauth = try await rawHTTP(port: st.port, request: "GET /api/takes HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        #expect(unauth.status == 401)

        // 2. Valid PIN -> /api/takes 200
        let list = try await rawHTTP(port: st.port, request: "GET /api/takes HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(list.status == 200)
        let arr = try #require(try JSONSerialization.jsonObject(with: list.body) as? [[String: Any]])
        #expect(arr.count == 1)

        // 3. Range -> 206 Partial Content
        let range = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/take/sample.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nRange: bytes=100-199\r\nConnection: close\r\n\r\n")
        #expect(range.status == 206)
        #expect(range.body == payload.subdata(in: 100..<200))

        // 3b. Full multi-chunk 600 KB download (3 x 256 KB chunks)
        let authority = "camera.local:\(st.port)"
        let full = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/take/sample.bin HTTP/1.1\r\nHost: \(authority)\r\nOrigin: http://\(authority)\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(full.status == 200)
        #expect(full.body == payload)

        // 4. Path traversal & symlink blocked
        let trav1 = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/../../secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(trav1.status == 400 || trav1.status == 403 || trav1.status == 404)
        #expect(!String(decoding: trav1.body, as: UTF8.self).contains("TOP_SECRET"))

        let trav2 = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/%2e%2e/%2e%2e/secret.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(trav2.status == 400 || trav2.status == 403 || trav2.status == 404)

        let sym = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/files/evil_link HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(sym.status == 400 || sym.status == 403 || sym.status == 404)
        #expect(!String(decoding: sym.body, as: UTF8.self).contains("TOP_SECRET"))

        // 5. Streaming POSIX ustar bundle.tar with valid checksums & 1024-byte EOF trailer
        let tar = try await rawHTTP(port: st.port, request: "GET /api/takes/\(encodedID)/bundle.tar HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n")
        #expect(tar.status == 200)
        #expect(tar.body.count >= 1536 && tar.body.count % 512 == 0)
        #expect(tar.body.suffix(1024).allSatisfy { $0 == 0 })

        var off = 0
        var seenNames: [String] = []
        while off + 512 <= tar.body.count {
            let hdr = Array(tar.body[off..<(off + 512)])
            if hdr.allSatisfy({ $0 == 0 }) { break }
            // Check ustar magic at 257..262
            #expect(Array(hdr[257..<263]) == Array("ustar\0".utf8))
            // Verify unsigned-byte checksum with 148..<156 as ASCII spaces (0x20)
            let chkStr = String(bytes: hdr[148..<156].prefix { $0 != 0 && $0 != 0x20 }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
            let storedChk = Int(chkStr, radix: 8) ?? -1
            var calcChk = 0
            for (i, b) in hdr.enumerated() { calcChk += (148..<156).contains(i) ? 0x20 : Int(b) }
            #expect(storedChk == calcChk, "Bad tar checksum: stored=\(storedChk) calc=\(calcChk)")

            let name = String(bytes: hdr[0..<100].prefix { $0 != 0 }, encoding: .utf8) ?? ""
            seenNames.append(name)
            let sizeStr = String(bytes: hdr[124..<136].prefix { $0 != 0 && $0 != 0x20 }, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "0"
            let fsize = Int(sizeStr, radix: 8) ?? 0
            let padded = ((fsize + 511) / 512) * 512
            off += 512 + padded
        }
        #expect(seenNames.contains { $0.hasSuffix("info.json") })
        #expect(seenNames.contains { $0.hasSuffix("sample.bin") })
        #expect(!seenNames.contains { $0.contains("evil_link") })

        server.stop()
        #expect(!server.status.isRunning)
    }

    @Test("Scripts API authenticates uploads, lists linked takes and preserves their snapshots after deletion")
    func offloadScriptProjects() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let libRoot = dir.appending(path: "library")
        let scriptStore = ScriptStore(documentsRoot: libRoot)
        let folder = "2026-12-28 15.12.04.witness"
        let bundle = libRoot.appending(path: folder)
        let infoURL = bundle.appending(path: "info.json")
        let snapshotURL = bundle.appending(path: "slate/script.json")
        let original = ScriptProject(id: "hologram", title: "Hologram", body: "## Hook\nOriginal reading.")
        let snapshot = ScriptSnapshot(script: original, takeNumber: 2)
        try BundleLibrary.writeScriptSnapshot(snapshot, in: bundle)
        var info: [String: Any] = ["format": "witness", "version": 2, "seconds": 46, "flagged": true]
        BundleLibrary.applyScriptLink(to: &info, snapshot: snapshot)
        try SafeJSON.writeThrowing(info, to: infoURL)
        let generated = await ManifestEngine.generate(for: bundle)
        try #require(generated.state == .valid)

        let server = OffloadServer(rootsProvider: { [libRoot] }, scriptStore: scriptStore)
        let state = try await server.start(port: 0, requirePIN: true, pin: "424242", advertiseBonjour: false)
        defer { server.stop() }
        try #require(state.isRunning && state.port > 0)

        typealias Object = [String: Any]
        func object(_ data: Data) throws -> Object {
            let value = try JSONSerialization.jsonObject(with: data) as? Object
            return try #require(value)
        }
        @discardableResult
        func request(
            _ method: String, _ path: String, status: Int = 200,
            auth: String = "X-Witness-PIN: 424242", body: String = "",
            type: String = "application/json", length: Int? = nil, title: String? = nil
        ) async throws -> Data {
            var lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1", "Connection: close"]
            if !auth.isEmpty { lines.append(auth) }
            if let title { lines.append("X-Script-Title: \(title)") }
            if method == "POST" {
                lines.append("Content-Type: \(type)")
                lines.append("Content-Length: \(length ?? body.utf8.count)")
            }
            let raw = lines.joined(separator: "\r\n") + "\r\n\r\n" + body
            let result = try await rawHTTP(port: state.port, request: raw)
            try #require(result.status == status, "\(method) \(path)")
            return result.body
        }

        let scripts = "/api/scripts"
        let hologram = "\(scripts)/hologram"
        try await request("GET", scripts, status: 401, auth: "")
        try await request("POST", scripts, status: 401, auth: "", body: #"{"title":"Draft","body":"Text"}"#)
        try await request("DELETE", hologram, status: 401, auth: "")
        try await request("GET", scripts, status: 401, auth: "X-Witness-PIN: 123456")
        try await request("GET", "\(scripts)?pin=424242", status: 401, auth: "")
        #expect(scriptStore.list().isEmpty)

        let single = #"{"pin":"424242","id":"hologram","title":"Hologram","body":"First draft","createdAt":"2020-01-01T00:00:00Z"}"#
        let saved = try await object(request("POST", scripts, status: 201, auth: "", body: single))
        #expect(saved["id"] as? String == "hologram")
        #expect(saved["body"] as? String == "First draft")
        #expect(saved["takeCount"] as? Int == 1)
        #expect(saved["circledTakeCount"] as? Int == 1)
        #expect(saved["pin"] == nil)
        let created = try #require(saved["createdAt"] as? String)

        let batch = #"""
        [{"id":"hologram","title":"Hologram","body":"## Reveal\nTilt the glass."},
         {"id":"lighting","title":"Lighting","body":"Dim the lamp."}]
        """#
        let result = try await object(request("POST", scripts, status: 201, auth: "Authorization: Bearer 424242", body: batch))
        #expect(result["count"] as? Int == 2)
        let updated = try #require(result["scripts"] as? [Object])
        #expect(updated.compactMap { $0["id"] as? String }.sorted() == ["hologram", "lighting"])
        let revision = try #require(updated.first { $0["id"] as? String == "hologram" })
        #expect(revision["createdAt"] as? String == created)
        #expect(revision["body"] as? String == "## Reveal\nTilt the glass.")

        let markdown = "---\nid: camera\ncamera: both\n---\n## Framing\nMove closer."
        let uploaded = try await object(request("POST", scripts, status: 201, body: markdown,
                                                type: "text/markdown", title: "Camera angles"))
        #expect(uploaded["id"] as? String == "camera")
        #expect(uploaded["title"] as? String == "Camera angles")
        #expect(uploaded["camera"] as? String == "both")
        #expect(uploaded["body"] as? String == "## Framing\nMove closer.")
        // Send only the headers: the server must reject this length before waiting for bytes.
        try await request("POST", scripts, status: 413, length: 1_048_577)
        try await request("POST", scripts, status: 400, body: #"{"id":"../evil","title":"Bad","body":"Text"}"#)
        #expect(!FileManager.default.fileExists(atPath: libRoot.appending(path: "evil.json").path))
        for method in ["GET", "DELETE"] {
            let raw = "\(method) /api/scripts/..%2fsecret HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Witness-PIN: 424242\r\nConnection: close\r\n\r\n"
            let rejected = try await rawHTTP(port: state.port, request: raw)
            #expect(rejected.status == 400 || rejected.status == 403)
        }
        try await request("POST", "/api/takes", status: 405)

        let listData = try await request("GET", scripts)
        let list = try #require(try JSONSerialization.jsonObject(with: listData) as? [Object])
        #expect(list.compactMap { $0["id"] as? String }.sorted() == ["camera", "hologram", "lighting"])
        let takePath = "/api/takes/2026-12-28%2015.12.04.witness"
        for item in list {
            let expected = item["id"] as? String == "hologram" ? 1 : 0
            #expect(item["takeCount"] as? Int == expected)
            #expect(item["circledTakeCount"] as? Int == expected)
            let takes = try #require(item["takes"] as? [Object])
            #expect(takes.count == expected)
            if let take = takes.first {
                #expect(take["folderName"] as? String == folder)
                #expect(take["takeNumber"] as? Int == 2)
                #expect(take["duration"] as? Double == 46)
                #expect(take["circled"] as? Bool == true)
                #expect(take["downloadPath"] as? String == "\(takePath)/bundle.tar")
            }
        }
        let detail = try await object(request("GET", hologram))
        #expect(detail["body"] as? String == "## Reveal\nTilt the glass.")
        #expect(detail["createdAt"] as? String == created)
        let beats = try #require(detail["beats"] as? [Object])
        #expect(beats.count == 1)
        #expect(beats.first?["title"] as? String == "Reveal")
        #expect(beats.first?["word_index"] as? Int == 0)
        let linked = try #require((detail["takes"] as? [Object])?.first)
        #expect(linked["downloadPath"] as? String == "\(takePath)/bundle.tar")
        let path = try #require(linked["scriptSnapshotPath"] as? String)
        #expect(path == "\(takePath)/files/slate/script.json")
        let downloaded = try await request("GET", path)
        let captured = try JSONDecoder().decode(ScriptSnapshot.self, from: downloaded)
        #expect(captured == snapshot)

        let archived = try await object(request("DELETE", "\(hologram)?archive=true"))
        #expect(archived["archived"] as? Bool == true)
        #expect(scriptStore.script(id: "hologram")?.isArchived == true)
        let deleted = try await object(request("DELETE", hologram))
        #expect(deleted["deleted"] as? Bool == true)
        #expect(deleted["keptTakeCount"] as? Int == 1)
        #expect(scriptStore.script(id: "hologram") == nil)
        try await request("GET", hologram, status: 404)
        #expect(FileManager.default.fileExists(atPath: bundle.path))
        #expect(SafeJSON.readDictionary(from: infoURL)?["script_id"] as? String == "hologram")
        let retained = try Data(contentsOf: snapshotURL)
        #expect(retained == downloaded)
        let verified = await ManifestEngine.verify(for: bundle)
        #expect(verified.state == .valid)
        let takeData = try await request("GET", "/api/takes")
        let kept = try #require(try JSONSerialization.jsonObject(with: takeData) as? [Object])
        #expect(kept.count == 1)
        #expect(kept.first?["id"] as? String == folder)
        #expect(kept.first?["script_id"] as? String == "hologram")
        #expect(kept.first?["script_take_number"] as? Int == 2)
    }

    @Test("MovieWriter writes fragmented .mov with sample cursors, 1 formatDescription, timescale 1_000_000, and patches tkhd")
    func movieWriterContract() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "back.mov")
        let cfg = MovieWriterConfig(
            url: url, width: 320, height: 180, fps: 30,
            codec: .hevc, megabits: 4, colorSpace: .rec709,
            bitDepth: 8, chromaSubsampling: "4:2:0", rotationDeg: 90,
            audioTrackChannels: [1], audioSampleRate: 48_000,
            fragmentSeconds: 2.0, isInternalStorage: true,
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA,
            metadata: []
        )
        let writer = try #require(MovieWriter.make(config: cfg))
        #expect(writer.rotationInFile == 90)
        #if targetEnvironment(simulator)
        #expect(writer.actualCodecName == "H.264")
        #endif

        var pbOpt: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pbOpt)
        let pb = try #require(pbOpt)

        // Write 75 frames (2.5 s) so at least one 2 s movie fragment boundary is crossed!
        for i in 0..<75 {
            var spins = 0
            while !writer.isReadyForVideo && spins < 500 {
                try? await Task.sleep(for: .milliseconds(2))
                spins += 1
            }
            let pts = CMTime(value: Int64(i) * 33_333 + 1_000_000, timescale: 1_000_000)
            let res = writer.appendPixelBuffer(pb, pts: pts)
            if case .appended = res {} else { Issue.record("Frame \(i) failed: \(res)") }
        }
        let ok = await writer.finish()
        #expect(ok)
        #expect(writer.writtenFrames == 75)

        let asset = AVURLAsset(url: url)
        let vt = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let (cursors, fds, ts, xf) = try await vt.load(.canProvideSampleCursors, .formatDescriptions, .naturalTimeScale, .preferredTransform)
        #expect(cursors == true)
        #expect(fds.count == 1)
        #expect(ts == 1_000_000)
        let deg = (Int((atan2(xf.b, xf.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg == 90)

        // Verify overflow-safe tkhd patch to 180°.
        #expect(MovieWriter.patchTKHDTransform(url: url, clockwiseDegrees: 180))
        let vt2 = try #require(try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first)
        let xf2 = try await vt2.load(.preferredTransform)
        let deg2 = (Int((atan2(xf2.b, xf2.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg2 == 180)
    }

    @Test("MovieWriter patches only video tkhd matrices even when timecode has nonzero dimensions")
    func patchOnlyVideoTrack() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        func words(_ values: [Int32]) -> Data {
            values.map { $0.bigEndian }.withUnsafeBytes { Data($0) }
        }
        func box(_ type: String, _ payload: Data) -> Data {
            words([Int32(8 + payload.count)]) + Data(type.utf8) + payload
        }
        let one: Int32 = 1 << 16
        let identity = words([one, 0, 0, 0, one, 0, 0, 0, 1 << 30])
        let rotated = words([0, one, 0, -one, 0, 0, 180 * one, 0, 1 << 30])
        func track(_ handler: String, id: Int32, matrix: Data) -> Data {
            let header = words([3, 0, 0, id, 0, 0, 0, 0, 0, 0]) // v0 tkhd, matrix at byte 40
            let tkhd = box("tkhd", header + matrix + words([320 * one, 180 * one]))
            let component = handler == "tmcd" ? Data("mhlr".utf8) : words([0])
            let hdlr = box("hdlr", words([0]) + component + Data(handler.utf8) + Data(count: 13))
            return box("trak", tkhd + box("mdia", hdlr))
        }

        let timecode = track("tmcd", id: 1, matrix: identity)
        let timecodeURL = dir.appending(path: "timecode.mov")
        let timecodeOnly = box("moov", timecode)
        try timecodeOnly.write(to: timecodeURL)
        #expect(!MovieWriter.patchTKHDTransform(url: timecodeURL, clockwiseDegrees: 90))
        let unchanged = try Data(contentsOf: timecodeURL)
        #expect(unchanged == timecodeOnly)

        let mixedURL = dir.appending(path: "mixed.mp4")
        try box("moov", timecode + track("vide", id: 2, matrix: identity)).write(to: mixedURL)
        #expect(MovieWriter.patchTKHDTransform(url: mixedURL, clockwiseDegrees: 90))
        let patched = try Data(contentsOf: mixedURL)
        #expect(patched == box("moov", timecode + track("vide", id: 2, matrix: rotated)))
    }

    @Test("BundleLibrary repairs legacy v1 phone back tkhd rotation using back rotation (not front)")
    func legacyPhoneBackRotationRepair() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = dir.appending(path: "2026-12-20 10.00.00.witness")
        let take = bundle.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        let movURL = take.appending(path: "back.mov")
        let cfg = MovieWriterConfig(
            url: movURL, width: 160, height: 90, fps: 30,
            codec: .hevc, megabits: 2, colorSpace: .rec709,
            bitDepth: 8, chromaSubsampling: "4:2:0", rotationDeg: 180, // intentionally wrong (front rot!)
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA
        )
        let w = try #require(MovieWriter.make(config: cfg))
        var pbOpt: CVPixelBuffer?
        CVPixelBufferCreate(nil, 160, 90, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pbOpt)
        let pb = try #require(pbOpt)
        for i in 0..<5 {
            _ = w.appendPixelBuffer(pb, pts: CMTime(value: Int64(i) * 33_333 + 1_000_000, timescale: 1_000_000))
        }
        #expect(await w.finish())

        // Gravity gx = -1 (landscapeRight) -> backRotation = 0, frontRotation = 180!
        try Data((WitnessCSV.attitude + "\n9.8,1,0,0,0,-1.0,0.0,0.0,0,0,0,0,0,0\n9.9,1,0,0,0,-1.0,0.0,0.0,0,0,0,0,0,0\n").utf8).write(to: bundle.appending(path: "attitude.csv"))
        try Data((WitnessCSV.frames + "\nback,0,10.0,0.016,200,0.5,100,100,80,45,200,1,1,1\n").utf8).write(to: take.appending(path: "frames.csv"))
        try SafeJSON.writeThrowing(["format": "witness", "version": 2, "main": "phone back"], to: bundle.appending(path: "info.json"))
        // Missing `rotation_from` marks legacy v1 bundle.
        try SafeJSON.writeThrowing([
            "main": "phone back",
            "camera_clock_shift": [0.0, 0.0],
            "cameras": ["back": ["rotation": 180, "rotation_in_file": 180]],
        ], to: take.appending(path: "info.json"))

        let changed = await BundleLibrary.repairLegacyRotationIfNeeded(bundleURL: bundle)
        #expect(changed)
        let vt = try #require(try await AVURLAsset(url: movURL).loadTracks(withMediaType: .video).first)
        let xf = try await vt.load(.preferredTransform)
        let deg = (Int((atan2(xf.b, xf.a) * 180.0 / .pi).rounded()) + 360) % 360
        #expect(deg == 0)
        let updated = try #require(SafeJSON.readDictionary(from: take.appending(path: "info.json")))
        #expect(updated["rotation_from"] as? String == "gravity, corrected later")
        let backCam = (updated["cameras"] as? [String: [String: Any]])?["back"]
        #expect(backCam?["rotation_in_file"] as? Int == 0)
    }
}
