import Testing
import Foundation
import CoreMedia
@testable import Witness

@Suite("ClockSync, DropTracker & Health")
struct ClockAndDropTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-clock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test("DropTracker maintains written + dropped == expectedSlots with zero double-counting")
    func dropTrackerZeroDoubleCount() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let csv = dir.appending(path: "drops.csv")
        let dt = DropTracker(csvURL: csv)
        dt.register(stream: "face", nominalFPS: 30, isCFR: true)

        // Pre-first-frame drop must be ignored_boundary!
        let pre = dt.recordDrop(stream: "face", kind: .captureDrop, tHost: 9.9, reason: "FrameWasLate")
        #expect(pre.kind == .ignoredBoundary)

        let t0 = 10.0
        let step = 1.0 / 30.0
        // Slot 0 written
        #expect(dt.recordWritten(stream: "face", tHost: t0) == (0, 0))
        // Slot 1 explicit capture_drop -> slot 2 written (must NOT also emit pts_gap!)
        dt.recordDrop(stream: "face", kind: .captureDrop, tHost: t0 + step, reason: "FrameWasLate")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 2 * step) == (1, 2))
        // Slot 3 explicit writer_not_ready, slot 4 silent gap -> slot 5 written (only 1 pts_gap!)
        dt.recordDrop(stream: "face", kind: .writerNotReady, tHost: t0 + 3 * step, reason: "writer_not_ready")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 5 * step) == (2, 5))
        // Slot 6 & 7 silent gap -> slot 8 written (2 pts_gap)
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 8 * step) == (3, 8))
        // Slot 9 thermal shed -> slot 10 written (0 pts_gap)
        dt.recordDrop(stream: "face", kind: .thermalShed, tHost: t0 + 9 * step, reason: "thermal_shed")
        #expect(dt.recordWritten(stream: "face", tHost: t0 + 10 * step) == (4, 10))

        dt.stop()
        // Post-stop drop must be ignored_boundary!
        let post = dt.recordDrop(stream: "face", kind: .captureDrop, tHost: t0 + 11 * step, reason: "Discontinuity")
        #expect(post.kind == .ignoredBoundary)
        await dt.close()

        let st = try #require(dt.stats(for: "face"))
        #expect(st.writtenFrames == 5)
        #expect(st.droppedFrames == 6) // slots 1, 3, 4, 6, 7, 9
        #expect(st.expectedSlots == 11)
        #expect(st.writtenFrames + st.droppedFrames == st.expectedSlots)
        #expect(st.boundaryIgnored == 2)
        #expect(st.thermalShed == 1)
        #expect(st.reasons["pts_gap"] == 3)
        #expect(st.reasons["FrameWasLate"] == 1)
        #expect(st.reasons["writer_not_ready"] == 1)

        let parsed = DropTracker.readCSV(at: csv)
        #expect(parsed.filter { $0.kind == .ignoredBoundary }.count == 2)
        let csvText = try String(contentsOf: csv, encoding: .utf8)
        #expect(csvText.hasSuffix("\n"))
    }

    @Test("DropTracker isolates streams: face=0, room=10, face_depth=3")
    func dropTrackerStreamIsolation() {
        let dt = DropTracker()
        dt.register(stream: "face", nominalFPS: 30, isCFR: true)
        dt.register(stream: "room", nominalFPS: 60, isCFR: true)
        dt.register(stream: "face_depth", nominalFPS: 30, isCFR: false)

        for i in 0..<30 {
            dt.recordWritten(stream: "face", tHost: 100.0 + Double(i) / 30.0)
        }
        let roomDropped = Set(stride(from: 5, to: 55, by: 5)) // 10 drops
        for i in 0..<60 {
            let t = 100.0 + Double(i) / 60.0
            if roomDropped.contains(i) {
                if i % 10 == 0 {
                    dt.recordDrop(stream: "room", kind: .captureDrop, tHost: t, reason: "OutOfBuffers")
                }
                // Odd multiples of 5 are silent PTS gaps!
            } else {
                dt.recordWritten(stream: "room", tHost: t)
            }
        }
        dt.recordWritten(stream: "face_depth", tHost: 100.0)
        for k in 1...3 {
            dt.recordDrop(stream: "face_depth", kind: .ringOverflow, tHost: 100.0 + Double(k) * 0.05, reason: "ring_overflow")
        }
        dt.recordWritten(stream: "face_depth", tHost: 100.5)

        let map = dt.dropsByStream()
        #expect(map["face"] == 0)
        #expect(map["room"] == 10)
        #expect(map["face_depth"] == 3)
        let rStats = dt.stats(for: "room")!
        #expect(rStats.writtenFrames == 50 && rStats.expectedSlots == 60)
        #expect(rStats.writtenFrames + rStats.droppedFrames == rStats.expectedSlots)
    }

    @Test("ClockSync anchors, driftPpm, frameDuration, and JSON round-trip")
    func clockSyncReportAndDrift() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cs = ClockSync()
        cs.beginSession(fps: 29.97, queryNTP: false)
        let wall = ClockSync.sampleWallClockAnchor()
        #expect(wall.bracketS >= 0 && wall.bracketS < 0.5)
        #expect(ClockSync.machContinuousMinusAbsoluteSeconds().isFinite)
        #expect(ClockSync.frameDuration(forFPS: 23.976) == CMTime(value: 1001, timescale: 24_000))
        #expect(ClockSync.frameDuration(forFPS: 29.97) == CMTime(value: 1001, timescale: 30_000))
        #expect(ClockSync.frameDuration(forFPS: 240) == CMTime(value: 1, timescale: 240))
        #expect(ClockSync.formatSeconds(3661.5, fps: 30) == "01:01:01:15")

        var report = cs.report()
        report.anchors = [
            .init(tHost: 100.0, tSync: 99.9, offsetS: 0.100000, relativeRate: 1.0),
            .init(tHost: 110.0, tSync: 109.89975, offsetS: 0.100250, relativeRate: 1.000025),
        ]
        let ppm = try #require(report.driftPpm)
        #expect(abs(ppm - 25.0) < 0.01)

        let url = dir.appending(path: "clock_sync.json")
        ClockSync.writeReport(report, to: url)
        let back = try #require(ClockSync.readReport(from: url))
        #expect(back.canonicalClock == "mach_absolute_time_cmclock_host")
        #expect(back.anchors.count == 2)
        #expect(abs((back.driftPpm ?? 0) - 25.0) < 0.01)
    }

    @Test("JudgeEngine handles NaN/huge jumps, preserves atSeconds across empty buckets, counts blind in lostShare, uses maxISO")
    func judgeEngineFixes() {
        let j = JudgeEngine()
        // NaN and absurd jump must not crash or OOM.
        j.recordFrame(tHost: .nan, turningRadS: 1, exposureS: 0.01, focalPx: 1000, widthPx: 1920, iso: 200, maxISO: 6400, underexposedStops: 0)
        // Bucket 0 (0.0s): ISO 2500 with maxISO 6400 is NOT dark (2500/6400 = 0.39 < 0.8; v1 divided by 2000!).
        for i in 0..<4 {
            j.recordFrame(tHost: 10.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 2500, maxISO: 6400, underexposedStops: 0)
        }
        // Leave buckets 1..9 empty (5 s gap), then inject a fast/blind bucket at t=15.0 (bucket 10 -> 5.0 s).
        for i in 0..<4 {
            j.recordFrame(tHost: 15.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0, lost: false, blind: true)
        }
        // Add normal bucket at t=16.0 and huge jump ignored.
        for i in 0..<4 {
            j.recordFrame(tHost: 16.0 + Double(i) * 0.1, turningRadS: 0.05, exposureS: 1.0 / 60.0, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0)
        }
        j.recordFrame(tHost: 1e12, turningRadS: 0, exposureS: 0.01, focalPx: 1500, widthPx: 1920, iso: 400, maxISO: 6400, underexposedStops: 0)

        let v = j.verdict()
        #expect(v.darkShare == 0.0)
        #expect(v.lostShare > 0.30 && v.lostShare < 0.36) // 4/12 blind frames counted!
        #expect(v.atSeconds == 5.0) // NOT shifted to 0.5 s by empty buckets!
    }

    @Test("CoachEngine never permanently silences persistent warnings")
    func coachPersistentWarnings() {
        let suite = "witness.test.coach.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let coach = CoachEngine(defaults: defaults)

        // Trigger and clear `.slower` 5 times; it must still appear on the 5th!
        var t = 0.0
        for _ in 0..<5 {
            _ = coach.update(signal: .slower, at: t); t += 0.8
            let shown = coach.update(signal: .slower, at: t)
            #expect(shown?.text == "Slower")
            t += 1.5
            _ = coach.update(signal: nil, at: t); t += 0.8
            #expect(coach.update(signal: nil, at: t) == nil)
            t += 0.5
        }
        #expect(!coach.isLearned(.slower))
        #expect(!coach.isLearned(.moreLight))
    }

    @Test("A take without the requested room depth warns even without a depth writer")
    func missingRoomDepth() throws {
        let health = HealthEvaluator.evaluate(.init(missingDepthStreams: ["room_depth"]))
        #expect(health.grade == .warn)
        #expect(health.issues.count == 1)
        let issue = try #require(health.issues.first)
        #expect(issue.code == "depth_step_down")
        #expect(issue.severity == .warn)
        #expect(issue.stream == "room_depth")
        #expect(issue.title == "Room depth was on but not recorded")
        #expect(health.summary == issue.title)
    }

    @Test("Missing face depth uses the existing front depth name")
    func missingFaceDepth() throws {
        let health = HealthEvaluator.evaluate(.init(missingDepthStreams: ["face_depth"]))
        #expect(health.grade == .warn)
        #expect(health.issues.count == 1)
        let issue = try #require(health.issues.first)
        #expect(issue.code == "depth_step_down")
        #expect(issue.severity == .warn)
        #expect(issue.stream == "face_depth")
        #expect(issue.title == "Front depth was on but not recorded")
        #expect(health.summary == issue.title)
    }

    @Test("Losing both depth streams produces two distinct warnings")
    func missingBothDepthStreams() {
        let requested = CaptureDepth(room: true, face: true)
        let dropped = requested.missing(hasRoomDepth: false, hasFaceDepth: false)
        let health = HealthEvaluator.evaluate(.init(missingDepthStreams: dropped.streamKeys))
        #expect(health.grade == .warn)
        #expect(health.summary == "2 warnings")
        #expect(health.issues.compactMap(\.stream) == ["room_depth", "face_depth"])
        #expect(Set(health.issues.map(\.id)).count == 2)
        #expect(health.issues.allSatisfy { $0.code == "depth_step_down" && $0.severity == .warn })
    }

    @Test("An empty depth step-down leaves a clean take unchanged")
    func noMissingDepth() {
        let health = HealthEvaluator.evaluate(.init(missingDepthStreams: []))
        #expect(health == HealthEvaluator.evaluate(.init()))
        #expect(health.grade == .clean)
        #expect(health.summary == HealthEvaluator.cleanSummary)
        #expect(health.issues.isEmpty)
    }

    @Test("A depth warning preserves a worse grade and its summary")
    func missingDepthWithFailedVideo() {
        let health = HealthEvaluator.evaluate(.init(mainWrittenFrames: 0, missingDepthStreams: ["room_depth"]))
        #expect(health.grade == .drops)
        #expect(health.summary == "No video was recorded")
        #expect(health.issues.contains { $0.code == "zero_frames" })
        #expect(health.issues.contains { $0.code == "depth_step_down" && $0.stream == "room_depth" })
    }

    @Test("Recovery preserves an unfinished take's depth warning")
    func recoverDepthStepDown() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bundle = try SafeJSON.createBundleFolder(in: root)
        let url = bundle.appending(path: "info.json")
        let health = HealthEvaluator.evaluate(.init(unfinished: true, missingDepthStreams: ["room_depth"]))
        try SafeJSON.writeThrowing([
            "unfinished": true,
            "health": health.grade.rawValue,
            "health_issues": health.issues.compactMap(SafeJSON.dictionary(from:))
        ] as [String: Any], to: url)

        let report = await TakeRecovery.recoverBundle(at: bundle)
        #expect(report != nil)
        let info = try #require(SafeJSON.readDictionary(from: url))
        let issues = try #require(info["health_issues"] as? [[String: Any]])
        #expect(issues.contains { $0["code"] as? String == "depth_step_down" && $0["stream"] as? String == "room_depth" })
        #expect(issues.filter { $0["code"] as? String == "recovered_orphan" }.count == 1)
    }

    @Test("Only depth connections requested by the active rig can be missing")
    func requestedCameraDepth() {
        let gear = Gear.simulatorProfile
        let frontOnly = Setup { $0.lidar = true; $0.room.on = false }
        // Toggling LiDAR changes the engine's requested rig only when a rear camera participates.
        let requestsRoom = !AVCaptureEngine.isSameRig(
            frontOnly, frontA: true, frontOnly.with { $0.lidar = false }, frontB: true, gear: gear
        )
        let front = CaptureDepth(room: requestsRoom, face: frontOnly.depth)
        #expect(front.missing(hasRoomDepth: false, hasFaceDepth: true).streamKeys.isEmpty)

        let both = frontOnly.with { $0.room.on = true }
        let requestsBoth = !AVCaptureEngine.isSameRig(
            both, frontA: true, both.with { $0.lidar = false }, frontB: true, gear: gear
        )
        let requested = CaptureDepth(room: requestsBoth, face: both.depth)
        #expect(requested.missing(hasRoomDepth: false, hasFaceDepth: true).streamKeys == ["room_depth"])
        #expect(requested.missing(hasRoomDepth: true, hasFaceDepth: false).streamKeys == ["face_depth"])
        #expect(requested.missing(hasRoomDepth: true, hasFaceDepth: true).streamKeys.isEmpty)

        var smooth = frontOnly
        VideoQualityPreset.smoothMotion.apply(to: &smooth, gear: gear)
        let disabled = CaptureDepth(room: smooth.lidar, face: smooth.depth)
        #expect(disabled.missing(hasRoomDepth: false, hasFaceDepth: false).streamKeys.isEmpty)
    }

    @Test("Depth warnings follow open results, survive mode returns and stay quiet while recording")
    @MainActor
    func depthStepDownFeedback() {
        let store = WitnessStore()
        store.sessionOwner = .avCapture(multiCam: true)
        store.updateDepthStepDown(.init(room: true))
        #expect(store.statusToast == "LiDAR off for this camera setup")
        #expect(store.hasActiveDepthStepDown)
        store.dismissDepthToast()
        store.sessionOwner = .arWorld(purpose: "film")
        #expect(!store.hasActiveDepthStepDown)
        store.sessionOwner = .avCapture(multiCam: true)
        store.updateDepthStepDown(.init(room: true))
        #expect(store.statusToast == nil)
        #expect(store.hasActiveDepthStepDown)
        store.updateDepthStepDown(.init(room: true, face: true))
        #expect(store.statusToast == "LiDAR and face depth off for this camera setup")
        store.updateDepthStepDown(.init(face: true))
        #expect(store.statusToast == "Face depth off for this camera setup")
        store.updateDepthStepDown(.init())
        #expect(store.statusToast == nil)
        #expect(!store.hasActiveDepthStepDown)
        store.updateDepthStepDown(.init(face: true))
        #expect(store.statusToast == "Face depth off for this camera setup")
        store.dismissDepthToast()
        store.phase = .preparing
        store.updateDepthStepDown(.init(room: true, face: true))
        #expect(store.statusToast == nil)
        store.phase = .recording
        store.updateDepthStepDown(.init(room: true))
        #expect(store.statusToast == nil)
    }

    @Test("Countdown skips the depth toast without replaying it on return to idle")
    @MainActor
    func countdownSkipsDepthToast() {
        let store = WitnessStore()
        store.phase = .countdown(3)
        store.updateDepthStepDown(.init(room: true))
        #expect(store.statusToast == nil)
        #expect(store.lastDepthStepDown.streamKeys == ["room_depth"])
        store.phase = .idle
        store.updateDepthStepDown(.init(room: true))
        #expect(store.statusToast == nil)
    }

    @Test("Dismissing a depth toast preserves an unrelated message")
    @MainActor
    func dismissDepthToastKeepsOtherToast() {
        let store = WitnessStore()
        store.updateDepthStepDown(.init(face: true))
        store.showToast("Scan cancelled")
        store.dismissDepthToast()
        #expect(store.statusToast == "Scan cancelled")
    }

    @Test("HealthEvaluator flags silent depth gaps without false positives")
    func healthEvaluatorDepthGaps() {
        func stat(
            _ stream: String,
            fps: Double = 30,
            written: Int,
            first: Double,
            last: Double,
            maxDtMs: Double = 33.4,
            thermalShed: Int = 0
        ) -> StreamDropStats {
            StreamDropStats(
                stream: stream,
                nominalFPS: fps,
                writtenFrames: written,
                expectedSlots: written + thermalShed,
                droppedFrames: thermalShed,
                boundaryIgnored: 0,
                thermalShed: thermalShed,
                minDtMs: written > 1 ? 33.3 : 0,
                medianDtMs: written > 1 ? 33.3 : 0,
                maxDtMs: written > 1 ? maxDtMs : 0,
                firstTHost: first,
                lastTHost: last,
                reasons: [:]
            )
        }

        let face40 = stat("face", written: 1200, first: 100, last: 140)
        // Continuous depth stays CLEAN.
        let clean = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 1200, first: 100.01, last: 139.99)],
            mainStream: "face", audioExpected: false
        ))
        #expect(clean.grade == .clean)

        // Leading, trailing, interior, and completely silent face_depth all warn with depth_gap.
        let leading = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 600, first: 120.2, last: 140)],
            mainStream: "face", audioExpected: false
        ))
        #expect(leading.grade == .warn)
        #expect(leading.issues.first(where: { $0.code == "depth_gap" })?.atSeconds == 0)

        let trailing = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 432, first: 100.0, last: 114.4)],
            mainStream: "face", audioExpected: false
        ))
        #expect(trailing.grade == .warn)
        let trailAt = trailing.issues.first(where: { $0.code == "depth_gap" })?.atSeconds ?? -1
        #expect(abs(trailAt - 14.4) < 0.01)

        let interior = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("face", written: 4440, first: 100, last: 248),
                stat("face_depth", written: 1724, first: 100, last: 248, maxDtMs: 43_856, thermalShed: 90),
            ],
            mainStream: "face", audioExpected: false
        ))
        #expect(interior.issues.contains { $0.code == "depth_gap" })

        let emptyFaceDepth = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 0, first: 0, last: 0)],
            mainStream: "face", audioExpected: false
        ))
        #expect(emptyFaceDepth.grade == .warn)
        #expect(emptyFaceDepth.issues.contains { $0.code == "depth_gap" })

        // Thermal-shed-explained trailing pause is not double-warned as depth_gap.
        let shedOnly = HealthEvaluator.evaluate(.init(
            streamStats: [face40, stat("face_depth", written: 1110, first: 100, last: 137, thermalShed: 90)],
            mainStream: "face", audioExpected: false
        ))
        #expect(shedOnly.issues.contains { $0.code == "thermal_shed" })
        #expect(!shedOnly.issues.contains { $0.code == "depth_gap" })

        // Non-LiDAR 0-frame room_depth, short (< 3 s) takes, and separate scan_depth spans stay CLEAN.
        let nonLidar = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("back", written: 300, first: 200, last: 210),
                stat("room_depth", fps: 15, written: 0, first: 0, last: 0),
                stat("scan", written: 150, first: 50, last: 55),
                stat("scan_depth", fps: 15, written: 75, first: 50, last: 55, maxDtMs: 67),
            ],
            mainStream: "back", audioExpected: false
        ))
        #expect(nonLidar.grade == .clean)

        let shortTake = HealthEvaluator.evaluate(.init(
            streamStats: [
                stat("face", written: 90, first: 10, last: 12.96),
                stat("face_depth", fps: 15, written: 12, first: 10, last: 10.73),
            ],
            mainStream: "face", audioExpected: false
        ))
        #expect(shortTake.grade == .clean)
    }

    @Test("Configured depth cadence follows whole video frame intervals")
    func configuredDepthCadence() {
        let rates: [(Double, Double)] = [
            (24, 24), (25, 25), (30, 30), (48, 24), (50, 25), (60, 30), (100, 25), (120, 30),
        ]
        for (video, depth) in rates {
            let rate = HealthEvaluator.configuredDepthFPS(videoDuration: 1 / video, depthDuration: 1 / min(30, video))
            #expect(rate == depth, "\(video) fps video")
        }
        #expect(HealthEvaluator.configuredDepthFPS(videoDuration: .nan, depthDuration: 1 / 30) == 30)
        #expect(HealthEvaluator.configuredDepthFPS(videoDuration: 1 / 30, depthDuration: 0) == 0)
    }

    @Test("Rear depth warns on two of three single-camera and one of three dual-camera 4K 30 takes")
    func measuredDepthCadence() throws {
        // Frames and Hz for back video, rear depth and front video (front depth matched), then warning.
        let runs = [
            (609, 30.011, 605, 29.814,   0,  0.000, false),
            (608, 30.012, 546, 26.902,   0,  0.000, true),
            (609, 30.012, 577, 28.432,   0,  0.000, true),
            (611, 30.012, 608, 29.913, 609, 29.993, false),
            (609, 30.012, 531, 26.248, 608, 29.994, true),
            (609, 30.012, 604, 29.765, 610, 29.994, false),
        ]
        for (back, videoHz, rear, depthHz, front, frontHz, slow) in runs {
            let video = StreamDropStats(
                stream: "back", nominalFPS: 30, writtenFrames: back, expectedSlots: back,
                droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0,
                minDtMs: 33.3, medianDtMs: 33.32, maxDtMs: 33.35,
                firstTHost: 0, lastTHost: Double(back - 1) / videoHz, reasons: [:]
            )
            var depth = video
            depth.stream = "room_depth"
            depth.writtenFrames = rear
            depth.expectedSlots = rear
            depth.lastTHost = Double(rear - 1) / depthHz
            depth.maxDtMs = 66.67
            var stats = [video, depth]
            if front > 0 {
                var face = video
                face.stream = "face"
                face.writtenFrames = front
                face.expectedSlots = front
                face.lastTHost = Double(front - 1) / frontHz
                stats.append(face)
                face.stream = "face_depth"
                stats.append(face)
            }
            let health = HealthEvaluator.evaluate(.init(streamStats: stats, mainStream: "back"))
            #expect(health.grade == (slow ? .warn : .clean), "\(rear) depth frames")
            #expect(health.issues.map(\.code) == (slow ? ["depth_slow"] : []))
            if slow {
                let issue = try #require(health.issues.first)
                #expect(issue.stream == "room_depth")
                #expect(issue.severity == .warn)
                #expect(issue.title == "Room depth ran slower than expected")
                #expect(issue.atSeconds == nil)
                #expect(health.summary == issue.title)
            }
        }
    }

    @Test("Depth respects intentional rates, the paired video, and the minimum span and shortfall")
    func depthCadenceLimits() {
        // Paired streams, span, configured video Hz and frames, configured depth Hz and frames.
        let clean = [
            ("face", "face_depth", 20.0, 30.0, 601, 15.0, 300), // Hypothetical half-rate input
            ("back", "room_depth", 612 / 30.011, 30.0, 613, 15.0, 307), // Live tracking
            ("scan", "scan_depth", 20.0, 30.0, 601, 15.0, 300),
            ("room", "room_depth", 20.0, 60.0, 1201, 30.0, 600),
            ("back", "room_depth", 20.0, 24.0, 481, 24.0, 480),
            ("back", "room_depth", 20.0, 30.0, 481, 30.0, 480), // Video achieved only 24 Hz
            ("back", "room_depth", 20.0, 30.0, 601, 0.0, 300), // Unknown depth rate
            ("back", "face_depth", 20.0, 30.0, 601, 30.0, 300), // No paired front video
            ("back", "room_depth", 2.99, 30.0, 91, 30.0, 60),
            ("back", "room_depth", 3.0, 30.0, 91, 15.0, 41), // Only four missing
            ("back", "room_depth", 20.0, 30.0, 601, 30.0, 570), // Exactly 95%
            ("back", "room_depth", 4.187, 24.0, 101, 30.0, 95), // Exactly 95% of achieved video rate
        ]
        for (camera, stream, span, videoRate, frames, rate, written) in clean {
            let video = StreamDropStats(
                stream: camera, nominalFPS: videoRate, writtenFrames: frames, expectedSlots: frames,
                droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0, minDtMs: 0, medianDtMs: 0, maxDtMs: 0,
                firstTHost: 0, lastTHost: span, reasons: [:]
            )
            var depth = video
            depth.stream = stream
            depth.nominalFPS = rate
            depth.writtenFrames = written
            depth.expectedSlots = written
            depth.maxDtMs = 100
            let health = HealthEvaluator.evaluate(.init(streamStats: [video, depth], mainStream: camera))
            #expect(health.grade == .clean, "\(stream): \(written) frames at \(rate) Hz over \(span) s")
        }
    }

    @Test("Half-rate depth follows written video frames when video drops 8%")
    func depthAfterVideoDrops() {
        for (camera, stream) in [("back", "room_depth"), ("scan", "scan_depth")] {
            let video = StreamDropStats(
                stream: camera, nominalFPS: 30, writtenFrames: 552, expectedSlots: 600,
                droppedFrames: 48, boundaryIgnored: 0, thermalShed: 0, minDtMs: 33, medianDtMs: 33, maxDtMs: 67,
                firstTHost: 0, lastTHost: 599 / 30, reasons: [:]
            )
            let depth = StreamDropStats(
                stream: stream, nominalFPS: 15, writtenFrames: 276, expectedSlots: 276,
                droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0, minDtMs: 66, medianDtMs: 67, maxDtMs: 100,
                firstTHost: 0, lastTHost: 598 / 30, reasons: [:]
            )
            let health = HealthEvaluator.evaluate(.init(streamStats: [video, depth], mainStream: camera))
            #expect(health.issues.map(\.code) == ["dropped_frames"])
        }
    }

    @Test("Unknown depth rate preserves the long-gap check and its thermal allowance")
    func unknownDepthRateWithShedding() {
        let video = StreamDropStats(
            stream: "back", nominalFPS: 30, writtenFrames: 301, expectedSlots: 301,
            droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0, minDtMs: 33, medianDtMs: 33, maxDtMs: 34,
            firstTHost: 0, lastTHost: 10, reasons: [:]
        )
        var depth = StreamDropStats(
            stream: "room_depth", nominalFPS: 0, writtenFrames: 225, expectedSlots: 255,
            droppedFrames: 30, boundaryIgnored: 0, thermalShed: 30, minDtMs: 33, medianDtMs: 33, maxDtMs: 2500,
            firstTHost: 0, lastTHost: 10, reasons: [:]
        )
        let gap = HealthEvaluator.evaluate(.init(streamStats: [video, depth]))
        #expect(gap.issues.map(\.code) == ["thermal_shed", "depth_gap"])
        depth.maxDtMs = 2499
        let covered = HealthEvaluator.evaluate(.init(streamStats: [video, depth]))
        #expect(covered.issues.map(\.code) == ["thermal_shed"])
    }

    @Test("Depth counts drops and thermal shedding once and leaves existing gap and step-down warnings alone")
    func depthCadenceAccounting() throws {
        let video = StreamDropStats(
            stream: "face", nominalFPS: 30, writtenFrames: 91, expectedSlots: 91,
            droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0, minDtMs: 33, medianDtMs: 33, maxDtMs: 34,
            firstTHost: 0, lastTHost: 3, reasons: [:]
        )
        var depth = StreamDropStats(
            stream: "face_depth", nominalFPS: 30, writtenFrames: 75, expectedSlots: 85,
            droppedFrames: 10, boundaryIgnored: 0, thermalShed: 6, minDtMs: 33, medianDtMs: 33, maxDtMs: 67,
            firstTHost: 0, lastTHost: 3, reasons: [:]
        )
        // Five unaccounted frames over exactly three seconds, in addition to four drops and six shed.
        let slow = HealthEvaluator.evaluate(.init(streamStats: [video, depth], mainStream: "face"))
        #expect(slow.grade == .drops)
        #expect(slow.summary == "4 dropped frames")
        let issue = try #require(slow.issues.first { $0.code == "depth_slow" })
        #expect(issue.title == "Front depth ran slower than expected")
        #expect(issue.detail == "75 frames at 25.0 Hz over 3.0 s of video. Expected about 90 frames at 30.0 Hz.")

        depth.droppedFrames += 1
        depth.expectedSlots += 1
        let explained = HealthEvaluator.evaluate(.init(streamStats: [video, depth], mainStream: "face"))
        #expect(explained.issues.map(\.code) == ["dropped_frames", "thermal_shed"])

        depth.droppedFrames = 0
        depth.thermalShed = 0
        depth.expectedSlots = depth.writtenFrames
        let stepped = HealthEvaluator.evaluate(.init(streamStats: [video, depth], missingDepthStreams: ["face_depth"]))
        #expect(stepped.issues.map(\.code) == ["depth_step_down"])
        depth.maxDtMs = 1500
        let gap = HealthEvaluator.evaluate(.init(streamStats: [video, depth]))
        #expect(gap.issues.map(\.code) == ["depth_gap"])
    }

    @MainActor
    @Test("Stored drop counts outside the plausible range count as missing when a take is appended to")
    func storedDropCounts() {
        let huge = 4_611_686_018_427_387_904
        let crafted = LiveWitnessBackend.storedDrops(in: ["drops_by_stream": ["a": huge, "b": huge, "face": 3]])
        #expect(crafted.byStream == ["face": 3])
        #expect(SafeNumber.add(crafted.legacyTotal, SafeNumber.sum((crafted.byStream ?? [:]).values)) == 3)

        let legacy = LiveWitnessBackend.storedDrops(in: ["dropped": Int.max])
        #expect(legacy.byStream == nil)
        #expect(legacy.legacyTotal == 0)
        #expect(LiveWitnessBackend.storedDrops(in: ["dropped": -4]).legacyTotal == 0)

        let allImplausible = LiveWitnessBackend.storedDrops(in: ["dropped": 7, "drops_by_stream": ["a": huge]])
        #expect(allImplausible.byStream == nil)
        #expect(allImplausible.legacyTotal == 7)
        let emptyMap = LiveWitnessBackend.storedDrops(in: ["dropped": 7, "drops_by_stream": [String: Int]()])
        #expect(emptyMap.byStream == [:])

        let normal = LiveWitnessBackend.storedDrops(in: ["dropped": 7, "drops_by_stream": ["back": 2, "room_depth": 5]])
        #expect(normal.byStream == ["back": 2, "room_depth": 5])
        #expect(normal.legacyTotal == 7)
    }
}
