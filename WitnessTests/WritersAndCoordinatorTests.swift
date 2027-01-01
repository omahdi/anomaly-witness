import Testing
import Foundation
@testable import Witness

@Suite("AsyncTableWriter, BoundedRingBuffer & SessionCoordinator")
struct WritersAndCoordinatorTests {
    @Test("Only changing capture mode drops the pending take")
    func pendingAppendMode() {
        for mode in CaptureMode.allCases {
            #expect(WitnessStore.keepsAppendTarget(from: mode, to: mode))
            if mode != .scan {
                #expect(!WitnessStore.keepsAppendTarget(from: .scan, to: mode))
                #expect(!WitnessStore.keepsAppendTarget(from: mode, to: .scan))
            }
        }
        #expect(WitnessStore.keepsAppendTarget(from: .take, to: .dual))
        #expect(WitnessStore.keepsAppendTarget(from: .dual, to: .take))
        #expect(!WitnessStore.keepsAppendTarget(from: .hdri, to: .take))
        #expect(!WitnessStore.keepsAppendTarget(from: .dual, to: .audio))
    }

    @Test("Only existing output from the same writer blocks an add, even for empty files")
    func appendOutputConflicts() throws {
        typealias Output = BundleLibrary.CaptureOutput
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "outputs-\(UUID().uuidString).witness")
        defer { try? fm.removeItem(at: root) }
        let cases: [(Output?, [String])] = [
            (.video, ["take/back.mov", "take/face.mov", "take/room.mov"]),
            (.mesh, ["scan/room.mov", "scan/path.csv", "scan/room.obj", "scan/room_depth.bin",
                     "scan/room_colored.ply", "scan/keyframes/keyframes.json", "scan/face.csv"]),
            (.face, ["scan/face/face.csv", "scan/face/neutral.obj", "scan/face/face_vertices.f32"]),
            (nil, ["scan/roomplan/room.usdz", "scan/object/images/photo.heic", "audio/room_tone.wav",
                   "audio/wild_01_wind.wav", "audio/ir_clap_01.wav", "hdri/env.exr", "take/room.obj"]),
        ]
        for (owner, paths) in cases {
            for path in paths {
                let url = root.appending(path: path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
                for output in [Output.video, .mesh, .face] {
                    let blocked = output.wouldOverwrite(in: root)
                    #expect(blocked == (output == owner), "\(path)")
                }
                try fm.removeItem(at: url)
            }
        }
    }

    @Test("Scan cleanup selects only the current writer's new files and empty folder candidates")
    func scanCleanupPaths() {
        let mesh = BundleLibrary.CaptureOutput.mesh
        let face = BundleLibrary.CaptureOutput.face
        let prior: Set<String> = ["scan", "scan/roomplan/room.usdz", "scan/object/images/a.heic",
                                  "scan/face/neutral.obj", "scan/keyframes", "scan/keyframes/frame_0042.jpg"]
        let added: Set<String> = ["scan/path.csv", "scan/room.obj", "scan/keyframes/frame_0000.jpg"]
        let after = prior.union(added).union(["scan/other.txt", "scan/face/face.csv", "scan/roomplan/room.json"])
        #expect(Set(mesh.addedScanPaths(before: prior, after: after)) == added)
        #expect(face.addedScanPaths(before: prior, after: after) == ["scan/face/face.csv"])
        let fresh: Set<String> = ["scan", "scan/face", "scan/face/neutral.obj"]
        #expect(face.addedScanPaths(before: [], after: fresh) == ["scan/face/neutral.obj", "scan/face", "scan"])
        #expect(face.addedScanPaths(before: ["scan", "scan/face"], after: fresh) == ["scan/face/neutral.obj"])
    }

    #if targetEnvironment(simulator)
    @Test("Post-take Scan disarms on Capture; a stale target still cannot replace the movie")
    @MainActor
    func postTakeScanTarget() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "target-\(UUID().uuidString).witness")
        try fm.createDirectory(at: root.appending(path: "take"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let movie = root.appending(path: "take/back.mov")
        try Data([5, 4, 3]).write(to: movie)
        let target = try #require(BundleLibrary.readBundleSync(at: root))
        let suite = "append-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WitnessStore()
        store.ways = Ways(defaults: defaults)
        store.ways.select("go")
        let backend = LiveWitnessBackend(store: store)
        backend.startPostTakeScan(for: target)
        #expect(store.mode == .scan && store.appendTarget == target)
        store.isCalibrating = true
        backend.startDoItAll()
        #expect(store.statusToast == "Wait for lens calibration to finish")
        #expect(store.mode == .scan && store.appendTarget == target && !store.doItAll.active)
        store.isCalibrating = false
        backend.selectScanSubmode(.face)
        #expect(store.appendTarget == target)
        backend.selectViewfinderMode(.capture)
        #expect(store.mode == store.captureMode && store.appendTarget == nil)

        store.appendTarget = target
        backend.triggerPrimaryAction()
        for _ in 0..<500 where store.phase == .preparing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.phase == .idle && store.statusToast == "Already saved in this take")
        #expect(try Data(contentsOf: movie) == Data([5, 4, 3]))
        #expect(!fm.fileExists(atPath: root.appending(path: "info.json").path))
        #expect(!fm.fileExists(atPath: root.appending(path: "journal.jsonl").path))
    }

    @Test("Mesh cancellation preserves an earlier Room and Object when parts omits scan")
    @MainActor
    func cancelMeshAppend() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "room-\(UUID().uuidString).witness")
        defer { try? fm.removeItem(at: root) }
        let originals = ["scan/roomplan/room.usdz", "scan/object/images/photo.heic", "scan/local.txt"]
        for path in originals {
            let url = root.appending(path: path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(path.utf8).write(to: url)
        }
        let info = root.appending(path: "info.json")
        try Data(#"{"parts":[],"has_room_plan":true,"has_object_scan":true}"#.utf8).write(to: info)
        let store = WitnessStore()
        let backend = LiveWitnessBackend(store: store)
        store.mode = .scan
        store.appendTarget = try #require(BundleLibrary.readBundleSync(at: root))
        backend.triggerPrimaryAction()
        for _ in 0..<500 where store.phase == .preparing { try await Task.sleep(for: .milliseconds(10)) }
        try #require(store.phase == .scanning)
        backend.cancelPendingAction()
        for _ in 0..<500 where store.phase != .idle { try await Task.sleep(for: .milliseconds(10)) }
        try #require(store.phase == .idle)
        for path in originals { #expect(try Data(contentsOf: root.appending(path: path)) == Data(path.utf8)) }
        #expect(try Set(fm.contentsOfDirectory(atPath: root.appending(path: "scan").path)) == ["roomplan", "object", "local.txt"])
        #expect(SafeJSON.readDictionary(from: info)?["has_room_plan"] as? Bool == true)

        let path = root.appending(path: "scan/path.csv")
        #expect(!BundleLibrary.CaptureOutput.mesh.wouldOverwrite(in: root))
        try Data([42]).write(to: path)
        let partial = try #require(BundleLibrary.readBundleSync(at: root))
        #expect(!partial.hasMesh)
        #expect(BundleLibrary.CaptureOutput.mesh.wouldOverwrite(in: partial.url))
        let before = try Data(contentsOf: info)
        backend.triggerPrimaryAction()
        for _ in 0..<500 where store.phase == .preparing { try await Task.sleep(for: .milliseconds(10)) }
        #expect(store.phase == .idle && store.statusToast == "Already saved in this take")
        #expect(try Data(contentsOf: path) == Data([42]))
        #expect(try Data(contentsOf: info) == before)
    }
    #endif

    @Test("BoundedRingBuffer FIFO, pressure, overflow policies, and concurrency")
    func ringBufferBehavior() async {
        let rb = BoundedRingBuffer<Int>(capacity: 4, policy: .dropNewest)
        #expect(rb.isEmpty && rb.pressure == 0)
        #expect(rb.push(1) && rb.push(2))
        #expect(abs(rb.pressure - 0.5) < 1e-9)
        #expect(rb.push(3) && rb.push(4))
        #expect(rb.isFull && rb.pressure == 1.0)
        #expect(!rb.push(5))
        #expect(rb.overflowCount == 1)
        #expect(rb.pop() == 1)
        #expect(rb.drain() == [2, 3, 4])
        #expect(rb.isEmpty)

        let overwrite = BoundedRingBuffer<Int>(capacity: 3, policy: .dropOldest)
        for i in 1...5 { overwrite.push(i) }
        #expect(overwrite.overflowCount == 2)
        #expect(overwrite.drain() == [3, 4, 5])

        // Concurrent push/pop stress.
        let conc = BoundedRingBuffer<Int>(capacity: 32, policy: .dropNewest)
        await withTaskGroup(of: Void.self) { g in
            for p in 0..<8 {
                g.addTask {
                    for i in 0..<200 { conc.push(p * 1000 + i) }
                }
            }
            for _ in 0..<4 {
                g.addTask {
                    for _ in 0..<100 { _ = conc.pop() }
                }
            }
        }
        #expect(conc.count <= conc.capacity)
        #expect(conc.pressure >= 0 && conc.pressure <= 1)
    }

    @Test("AsyncTableWriter sanitizes commas/newlines, checks columns, handles concurrency, rejects post-close")
    func asyncTableWriter() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "witness-csv-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appending(path: "events.csv")
        let w = try AsyncTableWriter(url: url, header: WitnessCSV.events, flushThreshold: 1024)
        #expect(w.appendRow(["1.0", "marker", "hello, world\nnext\rline", "a,b"]))
        #expect(!w.appendRow(["too", "few"]))
        #expect(!w.appendRawRow("1,2,3,4,5"))

        await withTaskGroup(of: Void.self) { g in
            for t in 0..<6 {
                g.addTask {
                    for i in 0..<50 {
                        _ = w.appendRow(["\(t).\(i)", "marker", "item_\(i)", "1"])
                    }
                }
            }
        }
        await w.close()
        #expect(w.isClosed)
        #expect(!w.appendRow(["99", "marker", "late", "0"]))
        #expect(w.bytesWritten > 0)

        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("\n"))
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        #expect(lines.count == 1 + 1 + 300)
        for line in lines {
            #expect(line.split(separator: ",", omittingEmptySubsequences: false).count == 4)
        }
        #expect(lines[1].contains("hello; world next line"))
    }

    @Test("ARKit handoff waits for capture to stop and settle, including starts and restarts during teardown")
    func arKitHandoffStopAndRestart() async throws {
        for wasStarting in [false, true] {
            let tracker = ARKitHandoffGate.Tracker()
            let id = ObjectIdentifier(tracker)
            if !wasStarting { tracker.recordStarted(id) { true } }
            tracker.beginPause(wasStarting: wasStarting, settleSeconds: 0.04, maxStopWait: 0.5)
            let waiter = Task {
                try await tracker.waitIfNeeded()
                return ClockSync.hostTimeNow()
            }
            if wasStarting {
                // The first start arrives after the initial settle window.
                try await Task.sleep(for: .milliseconds(60))
                tracker.recordStarted(id) { true }
            }
            try await Task.sleep(for: .milliseconds(60))
            if wasStarting {
                tracker.recordStopped(id)
                tracker.recordStarted(id) { true }
                try await Task.sleep(for: .milliseconds(60))
            }
            let stopped = ClockSync.hostTimeNow()
            tracker.recordStopped(id)
            let settled = try await waiter.value
            #expect(settled - stopped >= 0.035 && settled - stopped < 0.4)
        }
    }

    @Test("ARKit handoff survives cancellation and only waits for a missing stop during startup")
    func arKitHandoffCancellationAndTimeout() async throws {
        let tracker = ARKitHandoffGate.Tracker()
        let id = ObjectIdentifier(tracker)
        tracker.recordStarted(id) { true }
        tracker.beginPause(wasStarting: false, settleSeconds: 0, maxStopWait: 0.5)
        let first = Task { try await tracker.waitIfNeeded() }
        try await Task.sleep(for: .milliseconds(20))
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        let next = Task {
            try await tracker.waitIfNeeded()
            return ClockSync.hostTimeNow()
        }
        try await Task.sleep(for: .milliseconds(40))
        let stopped = ClockSync.hostTimeNow()
        tracker.recordStopped(id)
        let resumed = try await next.value
        #expect(resumed >= stopped)

        let empty = ARKitHandoffGate.Tracker()
        let start = ClockSync.hostTimeNow()
        empty.beginPause(wasStarting: true, settleSeconds: 0.04, maxStopWait: 0.15)
        try await empty.waitIfNeeded()
        let elapsed = ClockSync.hostTimeNow() - start
        #expect(elapsed >= 0.14 && elapsed < 0.5)

        let idle = ClockSync.hostTimeNow()
        empty.beginPause(wasStarting: false, settleSeconds: 0.04, maxStopWait: 0.5)
        try await empty.waitIfNeeded()
        let settle = ClockSync.hostTimeNow() - idle
        #expect(settle >= 0.035 && settle < 0.4)
    }

    @Test("A custom watchdog cancels a stalled camera start and reports a timeout")
    func sessionCoordinatorWatchdog() async {
        let coord = SessionCoordinator(slowWarningSeconds: 0.1, watchdogTimeoutSeconds: 0.2)
        let result: Result<SessionOwner, Error> = await withCheckedContinuation { completion in
            Task {
                await coord.enqueue(to: .avCapture(multiCam: true), start: {
                    try await Task.sleep(for: .seconds(2))
                    return {}
                }, onComplete: { completion.resume(returning: $0) })
            }
        }
        guard case .failure(let error) = result else {
            Issue.record("The stalled start completed successfully")
            return
        }
        #expect(error.localizedDescription.contains("timed out"))
        #expect(await coord.currentOwner == .none)
    }

    @Test("SessionCoordinator never overlaps owners under rapid concurrent transitions and settles on final target")
    func sessionCoordinatorExclusivity() async {
        actor Tracker {
            var activeCount = 0
            var maxActive = 0
            var activeOwners: [String] = []
            var log: [String] = []

            func beginStart(_ name: String) {
                activeCount += 1
                if activeCount > maxActive { maxActive = activeCount }
                activeOwners.append(name)
                log.append("start:\(name)")
            }
            func endStop(_ name: String) {
                activeCount -= 1
                activeOwners.removeAll { $0 == name }
                log.append("stop:\(name)")
            }
            func snapshot() -> (maxActive: Int, activeCount: Int, owners: [String], log: [String]) {
                (maxActive, activeCount, activeOwners, log)
            }
        }

        let tracker = Tracker()
        let coord = SessionCoordinator()
        let sequence: [SessionOwner] = [
            .avCapture(multiCam: false),
            .arWorld(purpose: "scan"),
            .avPhoto(.probe),
            .arFace,
            .objectCapture,
            .roomPlan,
            .audioOnly,
            .avCapture(multiCam: true),
        ]

        actor Gate {
            private var opened = false
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func wait() async {
                guard !opened else { return }
                await withCheckedContinuation { waiters.append($0) }
            }
            func open() {
                guard !opened else { return }
                opened = true
                let list = waiters
                waiters.removeAll()
                for w in list { w.resume() }
            }
        }

        let firstStarted = Gate()
        let releaseFirst = Gate()
        let firstOwner = sequence[0]
        let lastOwner = sequence[sequence.count - 1]

        // Hold the first owner mid-start so subsequent transitions enqueue in exact, deterministic order.
        let firstTask = Task {
            await coord.transition(to: firstOwner) {
                await tracker.beginStart(firstOwner.label)
                await firstStarted.open()
                await releaseFirst.wait()
                return {
                    await tracker.endStop(firstOwner.label)
                }
            }
        }
        await firstStarted.wait()

        for owner in sequence.dropFirst().dropLast() {
            await coord.enqueue(to: owner, start: {
                await tracker.beginStart(owner.label)
                return {
                    await tracker.endStop(owner.label)
                }
            })
        }

        let finalTask = Task {
            await coord.transition(to: lastOwner) {
                await tracker.beginStart(lastOwner.label)
                return {
                    await tracker.endStop(lastOwner.label)
                }
            }
        }
        let expectedGen = UInt64(sequence.count)
        while await coord.generation < expectedGen {
            await Task.yield()
        }
        await releaseFirst.open()
        #expect(await firstTask.value == lastOwner)
        #expect(await finalTask.value == lastOwner)

        let finalOwner = await coord.currentOwner
        let snap = await tracker.snapshot()
        #expect(snap.maxActive == 1, "Two camera owners overlapped! log=\(snap.log)")
        #expect(snap.activeCount == 1)
        #expect(finalOwner == .avCapture(multiCam: true))
        #expect(snap.owners == [SessionOwner.avCapture(multiCam: true).label])
        // Coalescing should have skipped at least several intermediate targets.
        let starts = snap.log.filter { $0.hasPrefix("start:") }.count
        #expect(starts < sequence.count)

        await coord.stopAll()
        let afterStop = await tracker.snapshot()
        #expect(afterStop.activeCount == 0)
        #expect(await coord.currentOwner == .none)
    }
}
