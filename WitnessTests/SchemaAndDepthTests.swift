import Testing
import Foundation
import CoreVideo
import Compression
import os
@testable import Witness

@Suite("Schema v2.1, SafeJSON & Depth LZFSE")
struct SchemaAndDepthTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-schema-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    @Test("Frozen v1 and v2.1 CSV headers match exact column counts")
    func csvHeadersExact() {
        func cols(_ h: String) -> Int { h.split(separator: ",", omittingEmptySubsequences: false).count }
        #expect(WitnessCSV.attitude == "t,qw,qx,qy,qz,gravity_x,gravity_y,gravity_z,user_x,user_y,user_z,rate_x,rate_y,rate_z")
        #expect(cols(WitnessCSV.attitude) == 14)
        #expect(WitnessCSV.imu == "t,sensor,x,y,z")
        #expect(cols(WitnessCSV.imu) == 5)
        #expect(WitnessCSV.height == "t,relative_m,pressure_kpa")
        #expect(cols(WitnessCSV.height) == 3)
        #expect(WitnessCSV.frames == "camera,frame,t,exposure,iso,lens,fx,fy,cx,cy,iso_exact,wb_red,wb_green,wb_blue")
        #expect(cols(WitnessCSV.frames) == 14)
        #expect(cols(WitnessCSV.framesV2) == 36)
        #expect(WitnessCSV.depth == "frame,t,offset,bytes,width,height,type")
        #expect(cols(WitnessCSV.depth) == 7)
        #expect(WitnessCSV.ride == "t,travel_m,speed_mps,doors,level,headroom")
        #expect(cols(WitnessCSV.ride) == 6)
        #expect(cols(WitnessCSV.path) == 28)
        #expect(cols(WitnessCSV.drops) == 8)
        #expect(cols(WitnessCSV.events) == 4)
        #expect(cols(WitnessCSV.slateEvents) == 9)
        #expect(cols(WitnessCSV.surveyPoints) == 8)
        #expect(cols(WitnessCSV.lighting) == 8)
        #expect(ARScanEngine.blendShapeLocations.count == 52)
    }

    @Test("Setup v1 JSON merges forward-compatibly over v2 defaults")
    func setupV1Merge() throws {
        let v1JSON = """
        {
          "main": "other",
          "what": "both",
          "shutter": 240,
          "face": { "lens": "truedepth", "width": 1920, "height": 1080, "fps": 60, "colour": "log" },
          "light": { "way": "held", "iso": 800 },
          "sound": { "both": true, "beep": true }
        }
        """
        let merged = try #require(Setup(json: Data(v1JSON.utf8), over: Setup()))
        #expect(merged.main == .other)
        #expect(merged.what == .both)
        #expect(merged.shutter == 240)
        #expect(merged.face.width == 1920)
        #expect(merged.face.fps == 60)
        #expect(merged.light.way == .held)
        #expect(merged.light.iso == 800)
        // New v2 fields preserve defaults from base.
        #expect(merged.sound.saveWAVStems == true)
        #expect(merged.files.computeManifest == true)
        #expect(merged.hdri.resolutionWidth == 2048)
    }

    @Test("Saved setups drop retired sound controls and steps without losing the rest of the preset")
    func legacySoundSetup() throws {
        var saved = try #require(Setup().dictionary)
        var sound = try #require(saved["sound"] as? [String: Any])
        sound["roomToneSeconds"] = 30
        sound["bluetooth"] = true
        saved["sound"] = sound
        saved["doItAllSteps"] = ["take", "roomTone", "cleanPlate"]
        saved["audioSubmode"] = "roomTone"
        let json = try JSONSerialization.data(withJSONObject: saved)
        let decoded = try JSONDecoder().decode(Setup.self, from: json)
        let merged = try #require(Setup(json: json, over: Setup()))

        let suite = "witness.setup.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "witness.simpleControls.v1")
        defaults.set("go", forKey: "way")
        defaults.set([["id": "go", "setup": json]], forKey: "ways")
        for setup in [decoded, merged, Ways(defaults: defaults).setup] {
            #expect(setup.sound.bluetooth)
            #expect(setup.doItAllSteps == ["take", "cleanPlate"])
            let result = try #require(setup.dictionary)
            #expect(result["doItAllSteps"] as? [String] == ["take", "cleanPlate"])
            #expect((result["sound"] as? [String: Any])?["roomToneSeconds"] == nil)
            #expect(result["audioSubmode"] == nil)
        }
        for name in ["roomTone", "roomtone"] {
            let mode = try JSONDecoder().decode(AudioSubmode.self, from: JSONEncoder().encode(name))
            #expect(mode == .wild)
        }
    }

    @Test("Restored presets bound camera dimensions, exposure, script and capture controls")
    func restoredSetupBounds() throws {
        let suite = "witness.setup.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = Data("""
        {"back":{"width":4000000000,"height":4000000000,"fps":1e300},
         "light":{"speed":1e300,"mains":9223372036854775807,"distance":-10,"evBias":-1e20,"kelvin":1e20},
         "script":{"size":1e20,"pace":-1e20},"sound":{"volume":1e20},
         "hdri":{"resolutionWidth":9223372036854775807},"screen":{"countdown":9223372036854775807}}
        """.utf8)
        defaults.set(true, forKey: "witness.simpleControls.v1")
        defaults.set(true, forKey: BothCamerasPreference.defaultsKey)
        defaults.set("go", forKey: "way")
        defaults.set([["id": "go", "setup": data]], forKey: "ways")
        let restored = Ways(defaults: defaults).setup
        #expect(restored.back.width == 8192 && restored.back.height == 8192)
        #expect(restored.back.fps == 240)
        #expect(restored.light.speed == 100_000 && restored.light.mains == 0 && restored.light.distance == 0)
        #expect(restored.light.evBias == -2 && restored.light.kelvin == 9500)
        #expect(restored.script.size == 56 && restored.script.pace == 100)
        #expect(restored.sound.volume == 1)
        #expect(restored.hdri.resolutionWidth == 4096 && restored.screen.countdown == 10)

        let partial = Data(#"{"back":{"height":1.5,"fps":-1},"screen":{"countdown":5},"script":{"size":-1}}"#.utf8)
        let recovered = try #require(Setup(json: partial, over: Setup()))
        #expect(recovered.back.height == 2160 && recovered.back.fps == 24)
        #expect(recovered.screen.countdown == 5 && recovered.script.size == 18)

        var raw = Setup()
        raw.back = Setup.Camera(lens: "wide", width: 4_000_000_000, height: 4_000_000_000, fps: 1e300, codec: .proResHQ)
        #expect(raw.back.rate == 10 && raw.back.suits == 10)
        let fitted = Gear.empty.fittingTwoCameras(raw, front: false)
        #expect(fitted.back.width == 3840 && fitted.back.height == 2160 && fitted.back.fps == 30)
    }

    @Test("Time formatting and issue IDs handle extreme timestamps and preserve fractional values")
    func extremeFormatters() {
        var issue = HealthIssue(code: "tracking_loss", severity: .warn, title: "", detail: "", stream: "back")
        #expect(issue.id == "tracking_loss_back_0")
        for value in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude, 1e300, 1e20, -1] {
            #expect(Formatters.duration(value, showTenths: true) == "0:00")
            #expect(Setup.Camera.formatFPS(value) == "—")
            issue.atSeconds = value
            #expect(issue.id == "tracking_loss_back_0")
        }
        issue.atSeconds = 61.29
        #expect(issue.id == "tracking_loss_back_612")
        issue.atSeconds = 10_000_000
        issue.stream = nil
        #expect(issue.id == "tracking_loss__100000000")
        #expect(Formatters.distance(.greatestFiniteMagnitude, imperial: true) == "—")
        #expect(Formatters.duration(61.25, showTenths: true) == "01:01.2")
        #expect(Formatters.duration(3601.75) == "1:00:01")
        #expect(Setup.Camera.formatFPS(29.97) == "29.97")
        #expect(Setup.Camera.formatFPS(30) == "30")
    }

    @Test("Oversized and linked JSON read as unavailable and cannot trigger a replacement")
    func rejectedJSONIsPreserved() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let bundle = try SafeJSON.createBundleFolder(in: dir)
        let info = bundle.appending(path: "info.json")
        let target = dir.appending(path: "outside.json")
        let link = bundle.appending(path: "linked.json")
        try Data(#"{"notes":"keep"}"#.utf8).write(to: target)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        var oversized = Data("{\"notes\":\"".utf8)
        oversized.append(Data(repeating: 0x61, count: 20 * 1024 * 1024))
        oversized.append(Data("\"}".utf8))
        try oversized.write(to: info)
        for url in [info, link, bundle] {
            #expect(SafeJSON.readDictionary(from: url) == nil)
            #expect(SafeJSON.readDecodable([String: String].self, from: url) == nil)
            guard case .readError = SafeJSON.readDictionaryResult(from: url) else {
                Issue.record("Expected a read error, which prevents recovery from rebuilding the file")
                continue
            }
        }
        #expect(!TakeRecovery.needsRecovery(bundleURL: bundle))
        let report = await TakeRecovery.recoverBundle(at: bundle)
        #expect(report == nil)
        #expect(!SafeJSON.write(["notes": "replace"], to: info))
        #expect(!SafeJSON.write(["notes": "replace"], to: link))
        #expect(try info.resourceValues(forKeys: [.fileSizeKey]).fileSize == oversized.count)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(SafeJSON.readDictionary(from: target)?["notes"] as? String == "keep")

        // Extend sparsely to check the separate journal limit without writing 256 MiB.
        let journal = bundle.appending(path: "journal.jsonl")
        try fm.moveItem(at: info, to: journal)
        let journalSize = 256 * 1024 * 1024 + 1
        let handle = try FileHandle(forWritingTo: journal)
        try handle.truncate(atOffset: UInt64(journalSize))
        try handle.close()
        try Data("{}".utf8).write(to: info)
        #expect(!TakeRecovery.needsRecovery(bundleURL: bundle))
        #expect(!TakeRecovery.trimTrailingPartialLine(at: journal))
        #expect((try? TakeJournal(bundleURL: bundle, append: true)) == nil)
        #expect(try journal.resourceValues(forKeys: [.fileSizeKey]).fileSize == journalSize)
    }

    @Test("Library labels are bounded while long recording and camera notes survive a rewrite")
    func boundedLibraryText() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let long = String(repeating: "x", count: 4095) + "🎬" + String(repeating: "x", count: 4096)
        let title = "A" + String(repeating: "\u{0301}", count: 2200)
        let notes = long + "\nCafe\u{0301}  "
        let info = dir.appending(path: "info.json")
        let cameraURL = dir.appending(path: "metadata/acam.json")
        var camera = ACamMetadata()
        camera.notes = notes
        try SafeJSON.writeEncodable(camera, to: cameraURL)
        try SafeJSON.writeThrowing([
            "title": title, "notes": notes, "slate": ["short_code": long], "health": "WARN",
            "health_summary": long, "script_title": long,
        ] as [String: Any], to: info)
        let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
        #expect(bundle.title == title)
        #expect(Data(bundle.notes.utf8) == Data(notes.utf8))
        for text in [bundle.slateCode, bundle.healthSummary, bundle.scriptTitle] {
            #expect(text == String(repeating: "x", count: 4095))
        }
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let loadedCamera = try #require(detail.acam)
        #expect(Data(loadedCamera.notes.utf8) == Data(notes.utf8))
        try SafeJSON.writeEncodable(loadedCamera, to: cameraURL)
        let savedCamera = try #require(SafeJSON.readDecodable(ACamMetadata.self, from: cameraURL))
        #expect(Data(savedCamera.notes.utf8) == Data(notes.utf8))

        let slate = SlateMetadata()
        await BundleLibrary.updateNotes(bundle, notes: bundle.notes, slate: slate)
        let saved = try #require(BundleLibrary.readBundleSync(at: dir))
        #expect(saved.slateCode == slate.shortCode)
        #expect(Data(saved.notes.utf8) == Data(notes.utf8))
        let stored = try #require(SafeJSON.readDictionary(from: info))
        #expect(stored["health_summary"] as? String == long)
        #expect(stored["script_title"] as? String == long)
    }

    @Test("Invalid counts, durations and frame rates fall back independently in the library and inspector")
    func malformedRecordingNumbers() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let take = dir.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        let info = Data("""
        {"date":"2030-01-01T00:00:00Z","seconds":1e300,"take_seconds":1e20,
         "drops_by_stream":{"back":9223372036854775807,"face":1},
         "script_id":"demo","script_title":"Demo","script_take_number":9223372036854775807,
         "verdict":{"word":"OK","lost_share":1,"at_seconds":1e300}}
        """.utf8)
        try info.write(to: dir.appending(path: "info.json"))
        try Data(repeating: 0, count: 300).write(to: take.appending(path: "back.mov"))
        try Data("""
        {"rotation_from":"x","main_dropped":9223372036854775807,
         "cameras":{"back":{"width":1920,"height":1080,"fps":1e300,"written_frames":9223372036854775807,"dropped_frames":1}}}
        """.utf8).write(to: take.appending(path: "info.json"))
        let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
        #expect(bundle.droppedTotal == 1 && bundle.mainDropped == 0)
        #expect(bundle.durationSeconds == 0)
        #expect(bundle.formatSummary == "HD 30 · Rec.709")
        #expect(bundle.scriptTakeNumber == nil)
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let video = try #require(detail.videos.first)
        #expect(video.fps == 30 && video.frameCount == 0 && video.droppedCount == 1)
        #expect(detail.streamStats.first?.expectedSlots == 1)
        let verdict = try #require(detail.verdict)
        #expect(verdict.atSeconds == nil)
        #expect(try Data(contentsOf: dir.appending(path: "info.json")) == info)
    }

    @Test("A malformed gap count cannot overflow synthesized depth statistics")
    func malformedDepthGap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let take = dir.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appending(path: "info.json"))
        try Data(repeating: 0, count: 4).write(to: take.appending(path: "room_depth.bin"))
        try Data((WitnessCSV.depth + "\n0,1,0,4,1,1,f16\n").utf8).write(to: take.appending(path: "room_depth.csv"))
        let csv = WitnessCSV.drops + "\nroom_depth,1,1,0,pts_gap,x,y,9223372036854775807\n"
        try Data(csv.utf8).write(to: take.appending(path: "drops.csv"))
        let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        #expect(detail.drops.isEmpty)
        let stats = try #require(detail.streamStats.first)
        #expect(stats.expectedSlots == 1 && stats.droppedFrames == 0 && stats.reasons.isEmpty)
    }

    @Test("Stored stream statistics keep valid fields and ignore implausible counters")
    func malformedStreamStats() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("{}".utf8).write(to: dir.appending(path: "info.json"))
        try FileManager.default.createDirectory(at: dir.appending(path: "take"), withIntermediateDirectories: true)
        try Data("""
        {"stream_stats":[{"stream":"back","nominalFPS":30,"writtenFrames":10,"expectedSlots":10,
         "droppedFrames":9223372036854775807,"boundaryIgnored":0,"thermalShed":-9223372036854775807,
         "minDtMs":33,"medianDtMs":33,"maxDtMs":33,"firstTHost":1,"lastTHost":2,"reasons":{}}]}
        """.utf8).write(to: dir.appending(path: "take/info.json"))
        let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        var stats = try #require(detail.streamStats.first)
        #expect(stats.droppedFrames == 0 && stats.thermalShed == 0)
        #expect(stats.writtenFrames == 10 && stats.expectedSlots == 10)
        #expect(detail.health.grade == .clean)
        stats.droppedFrames = .max
        stats.thermalShed = -Int.max
        let health = HealthEvaluator.evaluate(.init(streamStats: [stats, stats]))
        #expect(health.grade == .clean)

        let stored = Data("""
        {"health":"WARN","health_issues":[{"code":"dropped_frames","severity":"warn",
         "title":"Missing frames","detail":"","stream":"back","atSeconds":1e300}]}
        """.utf8)
        try stored.write(to: dir.appending(path: "info.json"))
        let saved = try #require(await BundleLibrary.loadDetail(for: bundle))
        let issue = try #require(saved.health.issues.first)
        #expect(issue.atSeconds == nil && issue.id == "dropped_frames_back_0")
        #expect(saved.streamStats.first?.thermalShed == 0)
    }

    @Test("Valid take metadata retains duration precedence, script boundaries and per-stream counts")
    func validBundleNumbers() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "info.json")
        try SafeJSON.writeThrowing([
            "format": "witness", "version": 2, "main": "phone back", "take_seconds": 61.25, "seconds": 65,
            "script_id": "demo", "script_title": "Demo", "script_take_number": 999_999,
            "drops_by_stream": ["back": 2, "face": 1], "flagged": true, "notes": "Keep",
        ] as [String: Any], to: url)
        let bundle = try #require(BundleLibrary.readBundleSync(at: dir))
        #expect(bundle.durationSeconds == 61.25)
        #expect(bundle.mainDropped == 2 && bundle.droppedTotal == 3)
        #expect(bundle.scriptTakeNumber == 999_999 && bundle.scriptTitle == "Demo")
        #expect(bundle.flagged && bundle.notes == "Keep")
        try Data(#"{"take_seconds":1e300,"seconds":60,"script_take_number":1000000,"dropped":9223372036854775807}"#.utf8).write(to: url)
        let fallback = try #require(BundleLibrary.readBundleSync(at: dir))
        #expect(fallback.durationSeconds == 60 && fallback.scriptTakeNumber == nil && fallback.droppedTotal == 0)
    }

    @Test("SafeJSON sanitizes NaN/Inf, omits nil/NSNull, and preserves Int 0/1 vs Bool")
    func safeJSONSanitization() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "info.json")
        let optNil: String? = nil
        let optVal: String? = "ok"
        let payload: [String: Any] = [
            "format": "witness",
            "version": 2,
            "schema_minor": 1,
            "zero": 0,
            "flag_true": true,
            "flag_false": false,
            "nan_d": Double.nan,
            "inf_d": Double.infinity,
            "ninf_f": -Float.infinity,
            "nested": ["arr": [1.5, Double.nan, -Double.infinity], "drop": NSNull()] as [String: Any],
            "opt_nil": optNil as Any,
            "opt_val": optVal as Any,
        ]
        try SafeJSON.writeThrowing(payload, to: url)
        let rawText = try String(contentsOf: url, encoding: .utf8)
        #expect(rawText.contains("\"schema_minor\" : 1"))
        #expect(rawText.contains("\"zero\" : 0"))
        #expect(rawText.contains("\"flag_true\" : true"))
        #expect(rawText.contains("\"flag_false\" : false"))
        #expect(!rawText.contains("opt_nil"))
        #expect(!rawText.contains("\"drop\""))

        let read = try #require(SafeJSON.readDictionary(from: url))
        #expect((read["version"] as? Int) == 2)
        #expect((read["nan_d"] as? Double) == 0.0)
        #expect((read["inf_d"] as? Double) == 0.0)
        #expect((read["ninf_f"] as? Double) == 0.0)
        #expect((read["opt_val"] as? String) == "ok")

        // Round-trip through JSONSerialization preserves integer 1 (not flipped to true).
        let url2 = dir.appending(path: "info2.json")
        try SafeJSON.writeThrowing(read, to: url2)
        let raw2 = try String(contentsOf: url2, encoding: .utf8)
        #expect(raw2.contains("\"schema_minor\" : 1"))
        #expect(raw2.contains("\"flag_true\" : true"))
    }

    @Test("SafeJSON creates collision-free bundle folders on same second")
    func bundleFolderCollisionFree() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let d = Date(timeIntervalSince1970: 1_798_000_000)
        let u1 = try SafeJSON.createBundleFolder(in: dir, date: d)
        let u2 = try SafeJSON.createBundleFolder(in: dir, date: d)
        let u3 = try SafeJSON.createBundleFolder(in: dir, date: d)
        #expect(u1.pathExtension == "witness")
        #expect(u2.lastPathComponent.hasSuffix("-2.witness"))
        #expect(u3.lastPathComponent.hasSuffix("-3.witness"))
        #expect(Set([u1, u2, u3]).count == 3)
    }

    @Test("DepthBufferFile writes standalone LZFSE bvx$ frames and supports 64-frame trailer-strip concat")
    func depthLZFSE64FrameConcat() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let w = 64, h = 36, frames = 64
        let writer = try DepthBufferFile(directory: dir, name: "face_depth", forceF16Metres: true)
        var expectedAll = Data(capacity: w * h * 2 * frames)

        for f in 0..<frames {
            var vals = [UInt16](repeating: 0, count: w * h)
            for i in 0..<(w * h) {
                let m = Float(0.5) + Float((i + f * 7) % 100) * 0.02
                vals[i] = Float16(m).bitPattern
            }
            let raw = vals.withUnsafeBytes { Data($0) }
            expectedAll.append(raw)
            let ok = writer.appendRaw(raw, width: w, height: h, type: .f16, tHost: 100.0 + Double(f) / 30.0)
            #expect(ok)
        }
        await writer.close()

        let csvText = try String(contentsOf: writer.csvURL, encoding: .utf8)
        #expect(csvText.hasSuffix("\n"))
        let entries = DepthBufferReader.readIndex(csvURL: writer.csvURL)
        #expect(entries.count == frames)

        let bin = try Data(contentsOf: writer.binURL)
        let trailer = Data("bvx$".utf8)
        var concatenated = Data()
        for (idx, e) in entries.enumerated() {
            let slice = bin.subdata(in: Int(e.offset)..<(Int(e.offset) + e.bytes))
            #expect(slice.suffix(4) == trailer, "Frame \(idx) must end with bvx$")
            if idx < entries.count - 1 {
                concatenated.append(slice.dropLast(4))
            } else {
                concatenated.append(slice)
            }
        }

        // Single-pass decode of concatenated LZFSE stream.
        let decodedAll = try #require(DepthBufferReader.decompressLZFSE(concatenated, expectedBytes: expectedAll.count))
        #expect(decodedAll == expectedAll)
    }

    @Test("DepthBufferFile completes only accepted frames in order before close returns")
    func depthWriteCompletions() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_DepthFloat16, nil, &buffer) == kCVReturnSuccess)
        let depth = try #require(buffer)
        let writer = try DepthBufferFile(directory: dir, name: "room_depth")
        let results = OSAllocatedUnfairLock(initialState: [(frame: Int, succeeded: Bool)]())
        let times: [Double] = [1, 2, .nan, 3]
        for (frame, time) in times.enumerated() {
            let accepted = writer.append(pixelBuffer: depth, tHost: time) { succeeded in
                results.withLock { $0.append((frame, succeeded)) }
            }
            #expect(accepted == time.isFinite)
        }
        await writer.close()
        let completed = results.withLock { $0 }
        #expect(completed.map(\.frame) == [0, 1, 3])
        #expect(completed.map(\.succeeded) == [true, true, true])
    }

    @Test("DepthBufferFile f16, f32, u8 and padded-stride CVPixelBuffer + disparity round-trip")
    func depthFormatsRoundTrip() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // f32 + u8 confidence
        let w = 17, h = 11 // odd width forces padded bytesPerRow in CVPixelBuffer
        var pbF32: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_DepthFloat32, nil, &pbF32) == kCVReturnSuccess)
        let f32 = try #require(pbF32)
        CVPixelBufferLockBaseAddress(f32, [])
        let bpr = CVPixelBufferGetBytesPerRow(f32)
        let base = try #require(CVPixelBufferGetBaseAddress(f32))
        for y in 0..<h {
            let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
            for x in 0..<w { row[x] = 1.0 + Float(y) * 0.1 + Float(x) * 0.01 }
        }
        CVPixelBufferUnlockBaseAddress(f32, [])

        let df32 = try DepthBufferFile(directory: dir, name: "room_depth", forceF16Metres: false)
        let dConf = try DepthBufferFile(directory: dir, name: "room_depth_confidence", forceF16Metres: false)
        #expect(df32.append(pixelBuffer: f32, tHost: 12.5))
        let confBytes = (0..<(w * h)).map { UInt8($0 % 3) }
        #expect(dConf.appendRaw(Data(confBytes), width: w, height: h, type: .u8, tHost: 12.5))
        await df32.close()
        await dConf.close()

        let ref = DepthStreamRef(
            id: "scan/room_depth", label: "Room",
            binURL: df32.binURL, csvURL: df32.csvURL,
            confidenceBinURL: dConf.binURL, confidenceCSVURL: dConf.csvURL,
            frameCount: 1, width: w, height: h, type: "f32"
        )
        let loaded = try #require(DepthBufferReader.loadFrame(stream: ref, index: 0))
        #expect(loaded.width == w && loaded.height == h)
        #expect(abs(loaded.metres[3 * w + 5] - 1.35) < 1e-5)
        #expect(loaded.confidence == confBytes)

        // DisparityFloat32 -> f16 metres in take/
        var pbDisp: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_DisparityFloat32, nil, &pbDisp) == kCVReturnSuccess)
        let disp = try #require(pbDisp)
        CVPixelBufferLockBaseAddress(disp, [])
        let dbpr = CVPixelBufferGetBytesPerRow(disp)
        let dbase = try #require(CVPixelBufferGetBaseAddress(disp))
        for y in 0..<8 {
            let row = dbase.advanced(by: y * dbpr).assumingMemoryBound(to: Float.self)
            for x in 0..<8 { row[x] = 0.5 } // 1 / 0.5 = 2.0 m
        }
        CVPixelBufferUnlockBaseAddress(disp, [])

        let df16 = try DepthBufferFile(directory: dir, name: "face_depth", forceF16Metres: true)
        #expect(df16.append(pixelBuffer: disp, tHost: 20.0))
        await df16.close()
        let entries = DepthBufferReader.readIndex(csvURL: df16.csvURL)
        #expect(entries.first?.type == .f16)
        let ref16 = DepthStreamRef(id: "take/face_depth", label: "Face", binURL: df16.binURL, csvURL: df16.csvURL, frameCount: 1, width: 8, height: 8, type: "f16")
        let loaded16 = try #require(DepthBufferReader.loadFrame(stream: ref16, index: 0))
        #expect(abs(loaded16.metres[0] - 2.0) < 0.01)
    }

    @Test("DemoBundleSeeder generates 3 valid v2.1 bundles with passing manifests")
    func demoSeederValid() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let seeder = DemoBundleSeeder()
        await seeder.seedIfNeeded(in: dir, force: true)
        let bundles = await BundleLibrary.scan(roots: [(dir, false)])
        #expect(bundles.count == 3)
        #expect(bundles[0].slateCode == "SC04-A T2")
        #expect(bundles[0].health == .clean)
        #expect(bundles[0].flagged == true)
        #expect(bundles[0].hasHDRI && bundles[0].hasMesh && bundles[0].hasDepth && bundles[0].hasIR && bundles[0].hasCleanPlate && bundles[0].hasSurvey)
        #expect(bundles.map(\.hasRoomTone) == [false, true, false])
        #expect(bundles[1].slateCode == "SC04-B T1")
        #expect(bundles[1].health == .warn)
        #expect(bundles[2].slateCode == "SC03-C T4")
        #expect(bundles[2].health == .drops)
        #expect(bundles[2].droppedTotal == 5 && bundles[2].mainDropped == 0)

        let thumb = await VideoDeveloper.shared.loadThumbnail(for: bundles[0], maxSize: 160)
        #expect(thumb != nil)
        let detail = try #require(await BundleLibrary.loadDetail(for: bundles[0]))
        #expect(detail.videos.count == 2)
        #expect(detail.depthStreams.count == 2)
        #expect(detail.markers.count == 2)
        #expect(detail.acam?.body == "Sony a6700")
        let mesh = await BundleLibrary.loadMesh(for: detail)
        #expect(mesh.hasColors && mesh.hasClasses && mesh.poses.count == 90)

        for b in bundles {
            let info = try #require(SafeJSON.readDictionary(from: b.url.appending(path: "info.json")))
            #expect(info["format"] as? String == "witness")
            #expect(info["version"] as? Int == 2)
            let legacy = b.slateCode == "SC04-B T1"
            #expect((info["has_room_tone"] as? Bool) == (legacy ? true : nil))
            for path in ["audio/room_tone.wav", "audio/room_tone.json"] {
                #expect(FileManager.default.fileExists(atPath: b.url.appending(path: path).path) == legacy)
            }
            let mr = await ManifestEngine.verify(for: b.url)
            #expect(mr.state == .valid, "Manifest mismatch in \(b.name): \(mr.mismatchedFiles) \(mr.missingFiles) \(mr.extraFiles)")
        }
    }

    @Test("Older setups leave stereo depth off and the opt-in round-trips as a boolean")
    func stereoSetupCompatibility() throws {
        let enabled = Setup { $0.stereoDepth = true; $0.depth = false }
        var object = try #require(enabled.dictionary)
        #expect(object.removeValue(forKey: "stereoDepth") as? Bool == true)
        let old = try JSONSerialization.data(withJSONObject: object)
        let restored = try JSONDecoder().decode(Setup.self, from: old)
        #expect(!restored.stereoDepth && !restored.depth)
        #expect(Setup(json: old, over: Setup()) == restored)
        let roundTrip = try JSONDecoder().decode(Setup.self, from: JSONEncoder().encode(enabled))
        #expect(roundTrip == enabled)
    }

    @Test("Older gear snapshots and simulator profiles have no stereo capability")
    func stereoGearCompatibility() throws {
        #expect(!Gear.simulatorProfile.supportsStereoDepth)
        var gear = Gear.empty
        gear.supportsStereoDepth = true
        let data = try JSONEncoder().encode(gear)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "supportsStereoDepth") as? Bool == true)
        let old = try JSONSerialization.data(withJSONObject: object)
        #expect(try JSONDecoder().decode(Gear.self, from: old) == Gear.empty)
        #expect(try JSONDecoder().decode(Gear.self, from: data) == gear)
    }

    @Test("Lens facts preserve earlier units and omit unknown values")
    func cameraLensFacts() throws {
        let facts = AVCaptureEngine.lensFacts(focal35: 26, fov: 76.5, minFocusMM: 120, aperture: 2, bounds: (1.5, 4))
        #expect(facts["focal_35mm"] as? Double == 26)
        #expect(facts["focal_length_35mm"] as? Double == 26)
        #expect(facts["fov_deg"] as? Double == 76.5)
        #expect(facts["min_focus_mm"] as? Int == 120)
        #expect(facts["min_focus_distance_m"] as? Double == 0.12)
        #expect(facts["aperture_min"] as? Double == 1.5)
        #expect(facts["aperture_max"] as? Double == 4)
        let zoomed = AVCaptureEngine.lensFacts(focal35: 0, fov: 90, zoom: 2, minFocusMM: -1, aperture: 0, bounds: nil)
        let degrees = try #require(zoomed["fov_deg"] as? Double)
        #expect(abs(degrees - 53.130102354156) < 1e-9)
        #expect(zoomed["focal_35mm"] == nil)
        #expect(zoomed["focal_length_35mm"] == nil)
        let invalidZoom = AVCaptureEngine.lensFacts(focal35: 0, fov: 90, zoom: .nan, minFocusMM: -1, aperture: 0, bounds: nil)
        #expect(invalidZoom["fov_deg"] == nil)
        for bounds: (Double, Double)? in [nil, (2, 2)] {
            let fixed = AVCaptureEngine.lensFacts(focal35: 0, fov: 0, minFocusMM: -1, aperture: 1.8, bounds: bounds)
            #expect(fixed.count == 2)
            #expect(fixed["aperture_min"] as? Double == 1.8)
            #expect(fixed["aperture_max"] as? Double == 1.8)
        }
        let missing = AVCaptureEngine.lensFacts(
            focal35: .nan, fov: .infinity, zoom: 2, minFocusMM: 0, aperture: -.infinity, bounds: (.nan, .infinity)
        )
        #expect(missing.isEmpty)
        let unknownRange = AVCaptureEngine.lensFacts(focal35: 0, fov: 0, minFocusMM: 0, aperture: 2, bounds: (1.5, .nan))
        #expect(unknownRange.isEmpty)
    }

    @Test("Depth camera provenance reports the delivered accuracy, quality and filtering")
    func depthProvenance() {
        let lidar = DepthBufferFile.CaptureSource.lidar.provenance(accuracy: .absolute, quality: .high, filtered: false)
        #expect(lidar["source"] as? String == "lidar")
        #expect(lidar["accuracy"] as? String == "absolute")
        #expect(lidar["quality"] as? String == "high")
        #expect(lidar["filtered"] as? Bool == false)
        #expect(lidar["unit"] == nil)
        let face = DepthBufferFile.CaptureSource.trueDepth.provenance(accuracy: .relative, quality: .low, filtered: true)
        #expect(face["source"] as? String == "truedepth")
        #expect(face["accuracy"] as? String == "relative")
        #expect(face["quality"] as? String == "low")
        #expect(face["filtered"] as? Bool == true)
    }

    @Test("Stereo requires an active rear wide and is shed before changing either picture or face depth")
    func stereoCandidateOrder() {
        let phone = Gear(
            lenses: Gear.simulatorProfile.lenses.filter { $0.name != "lidar" },
            live: [], together: [["back dual wide", "front truedepth"]], proRes: false, supportsStereoDepth: true
        )
        let setup = Setup { $0.stereoDepth = true; $0.back.colour = .hlg; $0.face.fps = 60 }
        let standard = setup.with { $0.stereoDepth = false }
        #expect(AVCaptureEngine.initialCameraCandidates(setup, front: false, gear: phone) == [setup, standard])
        #expect(AVCaptureEngine.initialCameraCandidates(setup, front: false, gear: phone, skipStereo: true) == [standard])
        #expect(!AVCaptureEngine.isSameRig(setup, frontA: false, standard, frontB: false, gear: phone))
        #expect(AVCaptureEngine.initialCameraCandidates(standard, front: false, gear: phone) == [standard])
        #expect(AVCaptureEngine.initialCameraCandidates(setup, front: false, gear: .empty) == [standard])
        var laser = Gear.simulatorProfile
        laser.supportsStereoDepth = true
        #expect(AVCaptureEngine.initialCameraCandidates(setup, front: false, gear: laser) == [standard])
        #expect(AVCaptureEngine.isSameRig(setup, frontA: false, standard, frontB: false, gear: laser))
        #expect(AVCaptureEngine.initialCameraCandidates(setup, front: true, gear: phone) == [standard])
        let room = setup.with { $0.room.lens = "wide" }
        #expect(AVCaptureEngine.initialCameraCandidates(room, front: true, gear: phone).count == 2)
        let solo = room.with { $0.room.on = false }
        #expect(AVCaptureEngine.initialCameraCandidates(solo, front: true, gear: phone).first?.stereoDepth == false)
    }

    @Test("Stereo only uses the wide switch-over within a depth-capable zoom range")
    func stereoZoomRange() {
        #expect(AVCaptureEngine.stereoWideZoom(2, ranges: [2...2, 4...4]) == 2)
        #expect(AVCaptureEngine.stereoWideZoom(2.1, ranges: [2...3]) == 2.1)
        #expect(AVCaptureEngine.stereoWideZoom(3, ranges: [2...2, 4...4]) == nil)
        #expect(AVCaptureEngine.stereoWideZoom(2, ranges: []) == nil)
        for zoom: Double? in [nil, .nan, .infinity, 0.5] {
            #expect(AVCaptureEngine.stereoWideZoom(zoom, ranges: [0...4]) == nil)
        }
    }

    @Test("Dual-wide disparity preserves half-float bits, its own index tag and first-frame provenance")
    func stereoDisparityRoundTrip() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = try DepthBufferFile(directory: dir, name: DepthBufferFile.CaptureSource.stereo.rawValue)
        writer.noteFirstFrame(accuracy: .relative, quality: .high, filtered: false)
        writer.noteFirstFrame(accuracy: .absolute, quality: .low, filtered: true)
        let samples: [UInt16] = [0x3800, 0x7e15, 0x8000, 0x3c00, 0xbc00, 0x7c00, 0x0001, 0x0000, 0x4000, 0xfc00]
        let w = 5, h = 2
        var buffer: CVPixelBuffer?
        for format in [kCVPixelFormatType_DepthFloat16, kCVPixelFormatType_DisparityFloat32] {
            #expect(CVPixelBufferCreate(nil, w, h, format, nil, &buffer) == kCVReturnSuccess)
            let unsupported = try #require(buffer)
            #expect(!writer.append(pixelBuffer: unsupported, tHost: 1))
        }
        #expect(CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_DisparityFloat16, nil, &buffer) == kCVReturnSuccess)
        let disparity = try #require(buffer)
        do {
            #expect(CVPixelBufferLockBaseAddress(disparity, []) == kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(disparity, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(disparity))
            for y in 0..<h {
                let row = base.advanced(by: y * CVPixelBufferGetBytesPerRow(disparity)).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w { row[x] = samples[y * w + x] }
            }
        }
        #expect(writer.append(pixelBuffer: disparity, tHost: 2.5))
        await writer.close()
        let csv = try String(contentsOf: dir.appending(path: "room_disparity.csv"), encoding: .utf8)
        let bin = dir.appending(path: "room_disparity.bin")
        let size = try Data(contentsOf: bin).count
        #expect(csv == "\(WitnessCSV.depth)\n0,2.500000,0,\(size),5,2,disparity_f16\n")
        #expect(DepthBufferReader.readIndex(csvURL: writer.csvURL).isEmpty)
        let entry = DepthBufferReader.Entry(frame: 0, tHost: 2.5, offset: 0, bytes: size, width: w, height: h, type: .f16)
        let raw = try #require(DepthBufferReader.decodeRaw(binURL: bin, entry: entry))
        #expect(raw == samples.withUnsafeBytes { Data($0) })
        let card = try #require(SafeJSON.readDictionary(from: dir.appending(path: "room_disparity_camera.json")))
        #expect(card["source"] as? String == "stereo_dual_wide")
        #expect(card["accuracy"] as? String == "relative")
        #expect(card["quality"] as? String == "high")
        #expect(card["filtered"] as? Bool == false)
        #expect(card["unit"] as? String == "1/m")
        #expect(try !FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasPrefix("room_depth") })
    }

    #if DEBUG || targetEnvironment(simulator)
    @Test("Device capabilities reflect lens formats and aperture stops on both simulator profiles")
    func deviceCapabilities() {
        #expect(Gear.simulatorProfile.deviceCapabilities() == [
            "lidar": true, "truedepth": true, "multicam": true, "stereo_depth": false,
            "apple_log": true, "apple_log_2": true, "variable_aperture": true,
        ])
        var base = Gear.simulatorBaseProfile
        #expect(base.deviceCapabilities() == [
            "lidar": false, "truedepth": true, "multicam": true, "stereo_depth": false,
            "apple_log": false, "apple_log_2": false, "variable_aperture": false,
        ])
        base.supportsStereoDepth = true
        #expect(base.deviceCapabilities()["stereo_depth"] == true)
    }
    #endif

    @Test("Monitor metadata distinguishes a built-in, a shader and a file without baking any look")
    func monitorLookMetadata() {
        var screen = Setup.Screen()
        screen.look = .customLUT
        screen.customLUT = "builtin:filmic"
        #expect(NSDictionary(dictionary: screen.monitorLook()).isEqual(to: [
            "kind": "builtin", "id": "filmic", "name": "Filmic", "baked": false,
        ]))
        screen.look = .agx
        #expect(NSDictionary(dictionary: screen.monitorLook()).isEqual(to: [
            "kind": "shader", "id": "agx", "name": "AgX", "baked": false,
        ]))
        screen.look = .customLUT
        screen.customLUT = "Print-2.cube"
        #expect(NSDictionary(dictionary: screen.monitorLook(lutTitle: "Print")).isEqual(to: [
            "kind": "custom", "file": "Print-2.cube", "name": "Print", "baked": false,
        ]))
        #expect(screen.monitorLook()["id"] as? String == "rec709")
    }

    @Test("The 2.2 writer keeps major version 2 and the library still reads minor 1")
    func schemaMinorCompatibility() async throws {
        #expect(BundleLibrary.schemaMinor == 2)
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for minor in [1, BundleLibrary.schemaMinor] {
            let url = try SafeJSON.createBundleFolder(in: dir)
            try SafeJSON.writeThrowing([
                "format": "witness", "version": 2, "schema_minor": minor, "parts": ["take"], "title": "Kitchen",
            ], to: url.appending(path: "info.json"))
            let bundle = try #require(BundleLibrary.readBundleSync(at: url))
            let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
            #expect(detail.schemaVersion == "2.\(minor)")
            #expect(detail.bundle.title == "Kitchen" && detail.bundle.parts == ["take"])
        }
    }
}
