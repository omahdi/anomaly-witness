import Foundation
import AVFoundation
import simd

enum AppPackError: Error, LocalizedError {
    case notAPack(ExportFormat)
    case nothingToExport
    case missingFaceShapes(Int)
    case noFaceFrames

    var errorDescription: String? {
        switch self {
        case .notAPack(let format): "\(format.label) isn't an app export."
        case .nothingToExport: "This recording has nothing to export for this app."
        case .missingFaceShapes(let count): "The face data is missing \(count) expressions."
        case .noFaceFrames: "This recording has no face data."
        }
    }
}

/// Every app pack: Raw Data, Blender, After Effects, Premiere Pro, Houdini, Resolve, Final Cut Pro, OpenUSD and Nuke.
enum AppPackExporter {
    static func export(
        _ format: ExportFormat,
        bundle: RecordingBundle,
        detail: RecordingDetail,
        mesh: MeshData,
        options: ExportOptions,
        outputDir: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        guard let appName = appName(format) else { throw AppPackError.notAPack(format) }
        let stem = bundle.url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        let zipURL = outputDir.appending(path: "Witness \(stem) \(appName).zip")

        if format == .rawZip {
            progress(0, "Packing files")
            let entries = try rawEntries(bundleURL: bundle.url, folder: "\(stem).witness", includeLocation: options.includeLocation)
            return try await ZipArchiveWriter.write(entries, to: zipURL) { progress($0, "Packing files") }
        }

        let started = Date()
        let folder = "Witness \(stem) \(appName)"
        let temp = outputDir.appending(path: ".witness-pack-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        var developed: URL?
        defer {
            try? FileManager.default.removeItem(at: temp)
            // Keep a video another export already made; remove the one made for this pack.
            if let developed, let made = try? developed.resourceValues(forKeys: [.creationDateKey]).creationDate, made >= started {
                try? FileManager.default.removeItem(at: developed)
            }
        }

        progress(0.01, "Reading the recording")
        let scene = await PackScene.load(name: folder, bundle: bundle, detail: detail, mesh: mesh)
        try Task.checkCancellation()

        var zipStart = 0.1
        if needsUprightVideo(format), let main = scene.main {
            developed = try await VideoExporter.exportSDR(
                from: main.url, bundleID: stem, colorHint: main.ref.colorSpace, look: .rec709, lut: nil, creationDate: bundle.date
            ) { progress(0.02 + $0 * 0.53, "Developing video") }
            zipStart = 0.62
        }
        try Task.checkCancellation()

        progress(zipStart - 0.05, "Writing scene files")
        let uprightVideo = developed
        let build = Task.detached(priority: .userInitiated) {
            try packFiles(format, scene: scene, bundle: bundle, detail: detail, options: options, uprightVideo: uprightVideo, temp: temp)
        }
        let files = try await withTaskCancellationHandler { try await build.value } onCancel: { build.cancel() }

        let entries = files.map { ZipArchiveWriter.Entry(path: "\(folder)/\($0.path)", source: $0.source) }
        let from = zipStart
        return try await ZipArchiveWriter.write(entries, to: zipURL) { progress(from + (1 - from) * $0, "Packing files") }
    }

    private static func appName(_ format: ExportFormat) -> String? {
        switch format {
        case .rawZip: "Raw Data"
        case .blenderZip: "Blender"
        case .afterEffectsZip: "After Effects"
        case .premiereZip: "Premiere Pro"
        case .resolveZip: "DaVinci Resolve"
        case .finalCutZip: "Final Cut Pro"
        case .houdiniZip: "Houdini"
        case .openUSDZip: "OpenUSD"
        case .nukeZip: "Nuke"
        default: nil
        }
    }

    private static func needsUprightVideo(_ format: ExportFormat) -> Bool {
        format != .premiereZip && format != .finalCutZip
    }

    /// The whole recording as it is, minus coordinates unless they were asked for.
    static func rawEntries(bundleURL: URL, folder: String, includeLocation: Bool) throws -> [ZipArchiveWriter.Entry] {
        var files = try ManifestEngine.eligibleFiles(in: bundleURL).map { (path: $0.relPath, url: $0.url) }
        let edits = includeLocation ? LocationScrubber.Edits() : try LocationScrubber.edits(for: bundleURL)
        let manifest = bundleURL.appending(path: ManifestEngine.filename)
        if BundleFile.isRegular(manifest) { files.append((ManifestEngine.filename, manifest)) }
        return files.filter { !edits.omitting.contains($0.path) }.map { file in
            .init(path: "\(folder)/\(file.path)", source: edits.replacing[file.path].map { .data($0) } ?? .file(file.url))
        }
    }

    // MARK: - What goes in each pack

    private static func packFiles(
        _ format: ExportFormat, scene: PackScene, bundle: RecordingBundle, detail: RecordingDetail,
        options: ExportOptions, uprightVideo: URL?, temp: URL
    ) throws -> [ZipArchiveWriter.Entry] {
        var files: [ZipArchiveWriter.Entry] = []
        func add(_ path: String, _ data: Data) { files.append(.init(path: path, source: .data(data))) }
        func add(_ path: String, _ url: URL) { files.append(.init(path: path, source: .file(url))) }

        func addVideo() { if let uprightVideo { add("video.mp4", uprightVideo) } }
        func addOriginals() { for clip in scene.clips { add(clip.path, clip.url) } }
        func addSounds() { for sound in scene.sounds { add(sound.path, sound.url) } }
        func addLightMap() { if let map = scene.lightMap { add(map.name, map.url) } }
        func addModels(glb: Bool, obj: Bool) throws {
            if scene.hasMesh {
                if glb {
                    let url = temp.appending(path: "room.glb")
                    try GLBExporter.write(scene.room, to: url, includeCameras: false)
                    add("room.glb", url)
                }
                if obj {
                    let url = temp.appending(path: "room.obj")
                    try OBJExporter.write(scene.room, to: url, includeNormals: true, includeColors: scene.room.hasColors, includeGroups: scene.room.hasClasses)
                    add("room.obj", url)
                }
            }
            for model in scene.models { add(model.name, model.url) }
        }
        func addTimeline() -> PackTimeline? {
            guard let timeline = PackTimeline(scene) else { return nil }
            add("sequence.xml", TimelineXML.finalCut7(timeline))
            return timeline
        }

        switch format {
        case .blenderZip:
            addVideo()
            if !scene.eyes.isEmpty { add("camera.usda", scene.usd(withRoom: false)) }
            try addModels(glb: true, obj: true)
            addLightMap()
            addSounds()
            add("import_witness.py", PackScripts.blender())
        case .afterEffectsZip:
            addVideo()
            addOriginals()
            addSounds()
            add("import_witness.jsx", PackScripts.afterEffects(scene, videoFile: uprightVideo == nil ? nil : "video.mp4"))
        case .premiereZip:
            addOriginals()
            addSounds()
            _ = addTimeline()
        case .resolveZip:
            addVideo()
            addOriginals()
            addSounds()
            _ = addTimeline()
            add("scene.usda", scene.usd(withRoom: true))
            addLightMap()
        case .finalCutZip:
            addOriginals()
            addSounds()
            if let timeline = PackTimeline(scene) { add("sequence.fcpxml", TimelineXML.finalCutPro(timeline)) }
        case .houdiniZip:
            addVideo()
            add("scene.usda", scene.usd(withRoom: true))
            // The scene leaves out a scan that doesn't line up with the camera, so send it separately.
            try addModels(glb: scene.hasMesh && !scene.isRoomAligned, obj: false)
            addLightMap()
            addSounds()
            add("import_witness_houdini.py", PackScripts.houdini())
        case .openUSDZip:
            addVideo()
            add("scene.usda", scene.usd(withRoom: true))
            try addModels(glb: true, obj: true)
            addLightMap()
        case .nukeZip:
            addVideo()
            addOriginals()
            if !scene.eyes.isEmpty { add("camera.chan", scene.chan()) }
            add("scene.usda", scene.usd(withRoom: true))
            addLightMap()
        default:
            throw AppPackError.notAPack(format)
        }

        var hasMaps = false
        if let main = scene.main {
            if format == .nukeZip, let maps = try LensMapExporter.stmaps(bundleURL: bundle.url, video: main.ref) {
                add("lens/stmap_undistort.exr", maps.undistort)
                add("lens/stmap_redistort.exr", maps.redistort)
                hasMaps = true
            }
            add("lens/distortion.json", try LensMapExporter.distortionJSON(bundleURL: bundle.url, video: main.ref, stmaps: format == .nukeZip))
        }
        try Task.checkCancellation()

        let report = try SetReport.make(bundle: bundle, detail: detail, includeLocation: options.includeLocation)
        add("set_report.pdf", report.pdf())
        add("set_report.csv", report.csv())
        add("set_report.json", try report.json())
        add("camera_track.json", try scene.trackJSON(detail: detail, videoFile: uprightVideo == nil ? scene.main?.path : "video.mp4", includeLocation: options.includeLocation))
        add("README.txt", PackReadme.text(format, scene: scene, files: Set(files.map(\.path)), hasMaps: hasMaps))
        return files
    }

    // MARK: - Rotation without position

    /// Per-frame rotation from `attitude.csv` for a video with no tracked path. Position stays at the origin.
    static func rotationOnlyPoses(bundleURL: URL, camera: String) -> [CameraPoseSample] {
        var times: [Double] = [], turns: [simd_quatd] = []
        CaptureTables.forEachRow(in: bundleURL.appending(path: "attitude.csv")) { row in
            guard let t = row.number("t"), let w = row.number("qw"), let x = row.number("qx"),
                  let y = row.number("qy"), let z = row.number("qz") else { return }
            let q = simd_quatd(ix: x, iy: y, iz: z, r: w)
            guard q.length > 0.5, t > times.last ?? -.infinity else { return }
            times.append(t)
            turns.append(q.normalized)
        }
        guard times.count >= 2 else { return [] }

        // Raw sensor axes, written in phone axes (+X right, +Y top, +Z out of the screen).
        let right = SIMD3<Double>(0, -1, 0)
        let up = camera == "face" ? SIMD3<Double>(-1, 0, 0) : SIMD3<Double>(1, 0, 0)
        let back = camera == "face" ? SIMD3<Double>(0, 0, -1) : SIMD3<Double>(0, 0, 1)

        var poses: [CameraPoseSample] = []
        var rows = 0, next = 1
        CaptureTables.forEachRow(in: bundleURL.appending(path: "take/frames.csv")) { row in
            guard row.text("camera") == camera, let t = row.number("t") else { return }
            rows += 1
            while next < times.count - 1, times[next] < t { next += 1 }
            let a = times[next - 1], b = times[next]
            // Ignore frames the motion sensors didn't cover.
            guard t >= a - 0.05, t <= b + 0.05, b - a < 0.25 else { return }
            let q = simd_slerp(turns[next - 1], turns[next], min(1, max(0, (t - a) / (b - a))))
            /// Phone to world, then from Z up to Y up.
            func world(_ v: SIMD3<Double>) -> SIMD4<Float> {
                let w = q.act(v)
                return SIMD4<Float>(Float(w.x), Float(w.z), Float(-w.y), 0)
            }
            func value(_ name: String) -> Float { Float(row.number(name) ?? 0) }
            poses.append(CameraPoseSample(
                frame: row.integer("frame", in: SafeNumber.countRange) ?? rows - 1,
                tHost: t,
                transform: simd_float4x4(columns: (world(right), world(up), world(back), SIMD4<Float>(0, 0, 0, 1))),
                fx: value("fx"), fy: value("fy"), cx: value("cx"), cy: value("cy"),
                tracking: 2
            ))
        }
        return Double(poses.count) >= Double(rows) * 0.9 ? poses : []
    }

    // MARK: - Live Link Face

    /// Column order of a recording made by Epic's Live Link Face app.
    static let faceShapes = [
        "EyeBlinkLeft", "EyeLookDownLeft", "EyeLookInLeft", "EyeLookOutLeft", "EyeLookUpLeft", "EyeSquintLeft", "EyeWideLeft",
        "EyeBlinkRight", "EyeLookDownRight", "EyeLookInRight", "EyeLookOutRight", "EyeLookUpRight", "EyeSquintRight", "EyeWideRight",
        "JawForward", "JawRight", "JawLeft", "JawOpen", "MouthClose", "MouthFunnel", "MouthPucker", "MouthRight", "MouthLeft",
        "MouthSmileLeft", "MouthSmileRight", "MouthFrownLeft", "MouthFrownRight", "MouthDimpleLeft", "MouthDimpleRight",
        "MouthStretchLeft", "MouthStretchRight", "MouthRollLower", "MouthRollUpper", "MouthShrugLower", "MouthShrugUpper",
        "MouthPressLeft", "MouthPressRight", "MouthLowerDownLeft", "MouthLowerDownRight", "MouthUpperUpLeft", "MouthUpperUpRight",
        "BrowDownLeft", "BrowDownRight", "BrowInnerUp", "BrowOuterUpLeft", "BrowOuterUpRight", "CheekPuff", "CheekSquintLeft",
        "CheekSquintRight", "NoseSneerLeft", "NoseSneerRight", "TongueOut",
    ]

    /// Header `Timecode,BlendShapeCount`, then ARKit's 52 shapes in Epic's order, matched by name.
    static func liveLinkFaceCSV(faceCSV: URL, clockOffsetToUnix: Double, fps: Double) throws -> Data {
        /// ARKit writes `eyeBlink_L`; Epic writes `EyeBlinkLeft`.
        func plain(_ name: String) -> String {
            var s = name.lowercased()
            if s.hasSuffix("_l") { s = s.dropLast(2) + "left" } else if s.hasSuffix("_r") { s = s.dropLast(2) + "right" }
            return s.replacingOccurrences(of: "_", with: "")
        }
        let rate = SafeNumber.double(fps, in: 1...1000)?.rounded() ?? 60
        let perSecond = Int(rate) * 1000
        let zone = TimeZone.current
        var out = "Timecode,BlendShapeCount," + faceShapes.joined(separator: ",") + "\n"
        var columns: [Int]?
        var missing = 0
        var frames = 0
        CaptureTables.forEachRow(in: faceCSV) { row in
            if columns == nil {
                let known = Dictionary(row.names.map { (plain($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
                let found = faceShapes.compactMap { known[plain($0)] }
                missing = faceShapes.count - found.count
                columns = found
            }
            guard missing == 0, let columns, let t = row.number("t") else { return }
            let values = columns.compactMap(row.number(at:))
            guard values.count == faceShapes.count else { return }

            // Time of day on the phone, the same clock as the slate.
            let unix = t + clockOffsetToUnix
            guard (0...10_000_000_000).contains(unix) else { return }
            let local = unix + Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: unix)))
            let day = local - (local / 86_400).rounded(.down) * 86_400
            // Thousandths of a frame, so rounding can never print a frame number equal to the rate.
            guard let rawTicks = SafeNumber.int(day * rate * 1000) else { return }
            let ticks = rawTicks % (86_400 * perSecond)
            let second = ticks / perSecond
            let frame = Double(ticks % perSecond) / 1000
            out += String(format: "%02d:%02d:%02d:%06.3f,%d", second / 3600, second / 60 % 60, second % 60, frame, faceShapes.count)
            for v in values { out += String(format: ",%.10f", v) }
            out += "\n"
            frames += 1
        }
        if missing > 0 { throw AppPackError.missingFaceShapes(missing) }
        guard frames > 0 else { throw AppPackError.noFaceFrames }
        return Data(out.utf8)
    }
}

// MARK: - Recording tables

/// Reads the recording's CSV files by column name.
enum CaptureTables {
    struct Row {
        let names: [String: Int]
        let cells: [Substring]

        func text(_ name: String) -> String? {
            guard let i = names[name], i < cells.count, !cells[i].isEmpty else { return nil }
            return String(cells[i])
        }
        func number(at index: Int) -> Double? {
            guard index < cells.count, let v = Double(cells[index]), v.isFinite else { return nil }
            return v
        }
        func number(_ name: String) -> Double? { names[name].flatMap(number(at:)) }

        func integer(_ name: String, in range: ClosedRange<Int>) -> Int? {
            number(name).flatMap { SafeNumber.int($0.rounded(.towardZero), in: range) }
        }
    }

    static func forEachRow(in url: URL, _ body: (Row) -> Void) {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        var names: [String: Int]?
        for line in text.split(whereSeparator: \.isNewline) {
            let cells = line.split(separator: ",", omittingEmptySubsequences: false)
            guard let names else {
                names = Dictionary(cells.enumerated().map { (String($1), $0) }, uniquingKeysWith: { first, _ in first })
                continue
            }
            // A crash can leave half a last row.
            if cells.count == names.count { body(Row(names: names, cells: cells)) }
        }
    }

    /// One camera's rows from `frames_v2.csv`, or `frames.csv` in older recordings.
    static func forEachFrame(bundleURL: URL, camera: String, _ body: (Row) -> Void) {
        var found = false
        for file in ["take/frames_v2.csv", "take/frames.csv"] where !found {
            forEachRow(in: bundleURL.appending(path: file)) { row in
                guard row.text("camera") == camera else { return }
                found = true
                body(row)
            }
        }
    }
}

// MARK: - Scene

/// One recording, ready to hand to another app: cameras, sound and models on a shared clock and in one space.
struct PackScene: Sendable {
    struct Clip: Sendable {
        var ref: VideoStreamRef
        var url: URL
        var path: String
        var title: String
        /// Upright size.
        var width: Int
        var height: Int
        var fps: Double
        var seconds: Double
        var start: Double
        /// Channels in each sound track inside the movie.
        var audioTracks: [Int]
    }

    struct Sound: Sendable {
        var url: URL
        var path: String
        var title: String
        /// Host time of the first sample. Nil for sounds recorded apart from the take.
        var start: Double?
        var seconds: Double
        var sampleRate: Int
        var channels: Int
        var bitDepth: Int
    }

    struct Marker: Sendable { var seconds: Double; var label: String }
    enum CameraMode: String, Sendable { case position = "6dof", rotationOnly = "rotation_only", none }

    var name: String
    var title: String
    var clips: [Clip] = []
    /// The movie every camera file matches.
    var main: Clip?
    var sounds: [Sound] = []
    var markers: [Marker] = []
    var timecode: String?

    var mode = CameraMode.none
    var eyes: [ParcelExporter.UprightEye] = []
    /// The 3D scan with its floor at height 0.
    var room = MeshData()
    /// False when the scan and the camera track come from different sessions.
    var isRoomAligned = true
    var survey: [SurveyPoint] = []
    var rawSurvey: [SurveyPoint] = []
    var offset = SIMD3<Float>.zero
    var models: [(name: String, url: URL)] = []
    var lightMap: (name: String, url: URL)?
    var sunIsUp = false

    var fps = 30.0
    var rawWidth = 1920.0
    var rawHeight = 1080.0
    var turn = 0
    /// The lens f-number scaled to the 36 mm film back used in the 3D files, so depth of field matches.
    var fStop: Double?
    /// Focus distance in metres by frame number.
    var focus: [Int: Double] = [:]

    var hasMesh: Bool { !room.vertices.isEmpty && room.indices.count >= 3 }
    var width: Double { SafeNumber.double(turn % 180 == 0 ? rawWidth : rawHeight, in: 1...65_536) ?? 0 }
    var height: Double { SafeNumber.double(turn % 180 == 0 ? rawHeight : rawWidth, in: 1...65_536) ?? 0 }
    /// Host time of frame 1: the first picture, or the first sound when nothing was filmed.
    var origin: Double? { main?.start ?? sounds.compactMap(\.start).min() }
    var lastFrame: Int {
        let seconds = main?.seconds ?? sounds.compactMap { s in
            s.start.flatMap { SafeNumber.double($0 + s.seconds - (origin ?? $0), in: SafeNumber.secondsRange) }
        }.max() ?? 0
        return max(1, eyes.last?.frame ?? 1, SafeNumber.int(seconds * fps, in: SafeNumber.countRange) ?? 0)
    }

    static func load(name: String, bundle: RecordingBundle, detail: RecordingDetail, mesh: MeshData) async -> PackScene {
        let root = bundle.url
        let fm = FileManager.default
        func existing(_ paths: [String]) -> URL? {
            paths.map { root.appending(path: $0) }.first { fm.fileExists(atPath: $0.path) }
        }

        var scene = PackScene(
            name: name,
            title: [bundle.title, detail.slate?.shortCode, bundle.slateCode].compactMap { $0 }.first { !$0.isEmpty }
                ?? root.deletingPathExtension().lastPathComponent
        )

        let videos = detail.videos.filter { fm.fileExists(atPath: $0.url.path) }
        let mainRef = videos.first(where: \.isMain) ?? videos.first
        for ref in videos.sorted(by: { a, _ in a.id == mainRef?.id }) {
            scene.clips.append(await clip(ref, root: root))
        }
        scene.main = scene.clips.first
        if let main = scene.main, let ref = mainRef {
            scene.turn = ParcelExporter.normalizeTurn(ref.rotationInFile ?? ref.rotation)
            scene.rawWidth = Double(scene.turn % 180 == 0 ? main.width : main.height)
            scene.rawHeight = Double(scene.turn % 180 == 0 ? main.height : main.width)
            scene.fps = main.fps
        }

        // Camera data that belongs to the exported video, never a track that is merely nearby.
        var poses: [CameraPoseSample] = []
        switch scene.main?.ref.id {
        case "back": poses = PathCSVReader.read(from: root.appending(path: "take/path.csv"))
        case "scan": poses = PathCSVReader.read(from: root.appending(path: "scan/path.csv"))
        default: break
        }
        if !poses.isEmpty {
            scene.mode = .position
        } else if let id = scene.main?.ref.id, id != "scan" {
            poses = AppPackExporter.rotationOnlyPoses(bundleURL: root, camera: id)
            if !poses.isEmpty { scene.mode = .rotationOnly }
        }

        // The scan and the take only share a space when the phone kept tracking between them.
        var room = mesh
        let hasScanMesh = existing(["scan/room_colored.ply", "scan/room.obj"]) != nil
        if scene.mode == .position, scene.main?.ref.id == "back", hasScanMesh, !detail.scanSharesSpace {
            if let url = existing(["take/room.obj"]), let own = try? OBJExporter.read(from: url), !own.vertices.isEmpty {
                room = own
            } else {
                scene.isRoomAligned = false
            }
        }
        scene.rawSurvey = detail.surveyPoints.isEmpty ? mesh.surveyPoints : detail.surveyPoints
        let hasRoom = !room.vertices.isEmpty && room.indices.count >= 3
        switch scene.mode {
        case .position where scene.isRoomAligned:
            let settled = ParcelExporter.settle(mesh: room, poses: poses, surveyPoints: scene.rawSurvey, cameraHeightM: detail.cameraHeightM)
            (scene.room, scene.survey, scene.offset) = (settled.mesh, settled.survey, settled.offset)
            poses = settled.poses
        case .position:
            let camera = ParcelExporter.settle(mesh: MeshData(), poses: poses, surveyPoints: [], cameraHeightM: detail.cameraHeightM)
            (poses, scene.offset) = (camera.poses, camera.offset)
            let own = ParcelExporter.settle(mesh: room, poses: [], surveyPoints: scene.rawSurvey, cameraHeightM: nil)
            (scene.room, scene.survey) = (own.mesh, own.survey)
        case .rotationOnly, .none:
            if hasRoom {
                let settled = ParcelExporter.settle(mesh: room, poses: [], surveyPoints: scene.rawSurvey, cameraHeightM: nil)
                (scene.room, scene.survey, scene.offset) = (settled.mesh, settled.survey, settled.offset)
            } else {
                (scene.room, scene.survey) = (room, scene.rawSurvey)
            }
        }
        if !hasRoom { scene.room = MeshData() }
        scene.eyes = ParcelExporter.makeUprightEyes(
            poses: poses, rawWidth: scene.rawWidth, rawHeight: scene.rawHeight, turn: scene.turn, fps: scene.fps
        )
        if scene.eyes.isEmpty { scene.mode = .none }

        for (file, url) in [
            ("object.usdz", detail.objectUSDZURL), ("room.usdz", detail.roomPlanUSDZURL ?? existing(["scan/room.usdz"])),
        ] {
            if let url, fm.fileExists(atPath: url.path) { scene.models.append((file, url)) }
        }
        if let map = existing(["hdri/env.exr", "hdri/env.hdr", "hdri/probe.exr", "hdri/probe.hdr"]) {
            scene.lightMap = ("env.\(map.pathExtension.lowercased())", map)
        }
        scene.sunIsUp = (detail.sun?.elevationDeg ?? -1) > 0

        scene.readLens(root: root)
        scene.sounds = sounds(root: root, detail: detail, mainStart: scene.main?.start)
        scene.markers = markers(detail: detail, main: scene.main)
        return scene
    }

    private static func clip(_ ref: VideoStreamRef, root: URL) async -> Clip {
        var width = SafeNumber.int(ref.width, in: SafeNumber.pixelRange) ?? 0
        var height = SafeNumber.int(ref.height, in: SafeNumber.pixelRange) ?? 0
        var fps = SafeNumber.double(ref.fps, in: SafeNumber.fpsRange) ?? 30
        var seconds = 0.0
        var audio: [Int] = []
        let asset = AVURLAsset(url: ref.url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, rate, range) = try? await track.load(.naturalSize, .nominalFrameRate, .timeRange) {
            if let w = SafeNumber.int(Double(size.width), in: SafeNumber.pixelRange),
               let h = SafeNumber.int(Double(size.height), in: SafeNumber.pixelRange) {
                (width, height) = (w, h)
            }
            fps = ParcelExporter.resolveFPS(detailFPS: ref.fps, trackFPS: Double(rate), poses: [])
            seconds = SafeNumber.double(range.duration.seconds, in: SafeNumber.secondsRange) ?? 0
        }
        for track in (try? await asset.loadTracks(withMediaType: .audio)) ?? [] {
            let format = try? await track.load(.formatDescriptions).first
            let channels = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mChannelsPerFrame }
            audio.append(max(1, Int(channels ?? 1)))
        }

        var start: Double?, end: Double?
        if ref.id == "scan" {
            let poses = PathCSVReader.read(from: root.appending(path: "scan/path.csv"))
            (start, end) = (poses.first?.tHost, poses.last?.tHost)
        } else {
            CaptureTables.forEachFrame(bundleURL: root, camera: ref.id) { row in
                guard let t = row.number("t_host") ?? row.number("t") else { return }
                start = start ?? t
                end = t
            }
        }
        if seconds == 0, let start, let end {
            seconds = SafeNumber.double(end - start + 1 / max(1, fps), in: SafeNumber.secondsRange) ?? 0
        }

        let sideways = ParcelExporter.normalizeTurn(ref.rotationInFile ?? ref.rotation) % 180 != 0
        let (file, title) = switch ref.id {
        case "face": ("face.mov", "Front camera")
        case "back": ("back.mov", "Back camera")
        case "room": ("room.mov", "Room camera")
        default: ("scan_room.mov", "Scan video")
        }
        return Clip(
            ref: ref, url: ref.url, path: "media/\(file)", title: title,
            width: sideways ? height : width, height: sideways ? width : height,
            fps: fps, seconds: seconds, start: start.flatMap { SafeNumber.double($0, in: 0...1e10) } ?? 0, audioTracks: audio
        )
    }

    private static func sounds(root: URL, detail: RecordingDetail, mainStart: Double?) -> [Sound] {
        let info = SafeJSON.readDictionary(from: root.appending(path: "audio/info.json")) ?? [:]
        var starts: [String: Double] = [:]
        for channel in info["channels"] as? [[String: Any]] ?? [] {
            guard let file = channel["file"] as? String, let t = (channel["start_t_host"] as? NSNumber)?.doubleValue else { continue }
            starts[(file as NSString).lastPathComponent] = SafeNumber.double(t, in: 0...1e10)
        }
        return detail.audioTracks.compactMap { track in
            let file = track.url.lastPathComponent
            guard ["wav", "caf"].contains(track.url.pathExtension.lowercased()),
                  FileManager.default.fileExists(atPath: track.url.path) else { return nil }
            let stem = track.url.deletingPathExtension().lastPathComponent
            let isTakeSound = ["front", "back", "stereo", "external"].contains(stem)
            return Sound(
                url: track.url, path: "audio/\(file)", title: track.label,
                start: starts[file] ?? (isTakeSound ? mainStart : nil),
                seconds: SafeNumber.double(track.durationSeconds, in: SafeNumber.secondsRange) ?? 0,
                sampleRate: SafeNumber.int(track.sampleRate, in: 1...768_000) ?? 48_000,
                channels: max(1, track.channels), bitDepth: track.bitDepth
            )
        }
    }

    private static func markers(detail: RecordingDetail, main: Clip?) -> [Marker] {
        guard let main else { return [] }
        var out: [Marker] = []
        func add(_ t: Double, _ label: String) {
            let s = t - main.start
            guard s >= -0.5 / main.fps, s <= main.seconds else { return }
            let clean = label.components(separatedBy: .controlCharacters).joined(separator: " ")
            out.append(Marker(seconds: max(0, s), label: clean))
        }
        for event in detail.slateEvents {
            let slate = "\(event.scene)-\(event.shot) T\(event.take)"
            let label = switch event.kind {
            case "head_clap": "Slate \(slate)"
            case "tail_clap": "Tail slate \(slate)"
            default: "Sync tone \(slate)"
            }
            add(event.tHostFlashPresented ?? event.tHostAudioPeak ?? event.tHostScheduled, label)
        }
        for event in detail.markers where event.kind != "slate" || detail.slateEvents.isEmpty {
            let kind = event.kind.replacingOccurrences(of: "_", with: " ")
            add(event.tHost, event.label.isEmpty ? kind.prefix(1).uppercased() + kind.dropFirst() : event.label)
        }
        return out.sorted { $0.seconds < $1.seconds }
    }

    private mutating func readLens(root: URL) {
        guard let main else { return }
        var aperture: Double?
        var code: String?
        var focus: [Int: Double] = [:]
        CaptureTables.forEachFrame(bundleURL: root, camera: main.ref.id) { row in
            aperture = aperture ?? row.number("aperture").flatMap { $0 > 0 ? $0 : nil }
            code = code ?? row.text("timecode")
            if let t = row.number("t_host"), let d = SetReport.distance(row.number("focus_dist_m")),
               let dt = SafeNumber.double(t - main.start, in: SafeNumber.secondsRange),
               let offset = SafeNumber.int(dt * main.fps, in: SafeNumber.countRange) {
                focus[offset + 1] = d
            }
        }
        self.focus = focus
        timecode = PackFrameRate(main.fps).validTimecode(code)
        let lens = LensMapExporter.Lens(bundleURL: root, video: main.ref)
        if let aperture, let card = lens.card, let pixel = card.pixelMM, let k = lens.intrinsics {
            let sensorMM = max(rawWidth, rawHeight) * card.fx * pixel / k.fx
            if sensorMM > 0.5 { fStop = aperture * 36 / sensorMM }
        }
    }

    // MARK: Files

    func usd(withRoom: Bool) -> Data {
        var camera = ""
        if let fStop { camera += String(format: "        float fStop = %.4g\n", fStop) }
        let distances = eyes.compactMap { eye in focus[eye.frame].map { String(format: "%d: %.5g", eye.frame, $0) } }
        if !distances.isEmpty { camera += "        float focusDistance.timeSamples = { \(distances.joined(separator: ", ")) }\n" }

        var extra = ""
        if withRoom, !hasMesh {
            for model in models {
                extra += "\n    def \"\(model.name == "room.usdz" ? "Room" : "Object")\" (\n        prepend references = @./\(model.name)@\n    )\n    {\n    }\n"
            }
        }
        if withRoom, let lightMap {
            // The middle of the light map faces world -Z; USD puts it at +Z.
            extra += """

                def DomeLight "LightMap"
                {
                    asset inputs:texture:file = @./\(lightMap.name)@
                    token inputs:texture:format = "latlong"
                    float3 xformOp:rotateXYZ = (0, 180, 0)
                    uniform token[] xformOpOrder = ["xformOp:rotateXYZ"]
                }

            """
        }
        return ParcelExporter.makeSceneUSDA(
            mesh: withRoom && isRoomAligned ? room : MeshData(), eyes: eyes, name: name,
            rawWidth: rawWidth, rawHeight: rawHeight, turn: turn, fps: fps, lastFrame: lastFrame,
            cameraAttributes: camera, extraPrims: extra
        )
    }

    /// `frame tx ty tz rx ry rz vfov` in metres and degrees, rotation order ZXY.
    func chan() -> Data {
        var out = ""
        var previous: SIMD3<Double>?
        for eye in eyes {
            var angles = Self.zxyDegrees(right: eye.right, up: eye.up, back: eye.back)
            // Keep each angle next to the one before it, so nothing spins between frames.
            if let previous {
                for i in 0..<3 { angles[i] -= ((angles[i] - previous[i]) / 360).rounded() * 360 }
            }
            previous = angles
            let fov = 2 * atan(height / 2 / eye.fy) * 180 / .pi
            out += String(
                format: "%d %.6f %.6f %.6f %.6f %.6f %.6f %.6f\n", eye.frame,
                Double(eye.position.x), Double(eye.position.y), Double(eye.position.z), angles.x, angles.y, angles.z, fov
            )
        }
        return Data(out.utf8)
    }

    /// Angles for a rotation that turns around Z first, then X, then Y.
    static func zxyDegrees(right: SIMD3<Float>, up: SIMD3<Float>, back: SIMD3<Float>) -> SIMD3<Double> {
        let r = SIMD3<Double>(right), u = SIMD3<Double>(up), b = SIMD3<Double>(back)
        let x = asin(max(-1, min(1, -b.y)))
        if abs(b.y) > 0.999999 {
            // Straight up or down: pan and roll are the same turn, so give it all to pan.
            return SIMD3(x, atan2(-r.z, r.x), 0) * 180 / .pi
        }
        return SIMD3(x, atan2(b.x, b.z), atan2(r.y, u.y)) * 180 / .pi
    }

    func trackJSON(detail: RecordingDetail, videoFile: String?, includeLocation: Bool) throws -> Data {
        var root = ParcelExporter.makeCameraTrackJSON(
            name: name, videoFilename: videoFile ?? "", hdriFilename: lightMap?.name, eyes: eyes,
            rawWidth: rawWidth, rawHeight: rawHeight, turn: turn, fps: fps, originOffset: offset,
            rawSurvey: rawSurvey, settledSurvey: survey, detail: detail,
            cameraMode: mode.rawValue, includeLocation: includeLocation
        )
        if videoFile == nil { root["video"] = nil }
        root["frame_count"] = lastFrame
        root["room_aligned"] = isRoomAligned
        root["sun_is_up"] = sunIsUp
        if let fStop { root["f_stop_36mm"] = fStop }
        if !focus.isEmpty { root["focus_m"] = Dictionary(uniqueKeysWithValues: focus.map { (String($0.key), $0.value) }) }
        root["timeline_markers"] = markers.compactMap { marker -> [String: Any]? in
            guard let frame = SafeNumber.int(marker.seconds * fps, in: SafeNumber.countRange) else { return nil }
            return ["frame": frame + 1, "seconds": marker.seconds, "label": marker.label]
        }
        root["sounds"] = sounds.map { sound -> [String: Any] in
            var d: [String: Any] = ["file": sound.path, "title": sound.title, "seconds": sound.seconds]
            if let start = sound.start, let origin { d["start_seconds"] = start - origin }
            return d
        }
        var data = try SafeJSON.data(from: root)
        data.append(0x0A)
        return data
    }
}

// MARK: - Timeline

/// Frame rate as an exact fraction, the way editing apps write it.
struct PackFrameRate: Equatable, Sendable {
    /// Whole number shown to people, such as 30 for 29.97.
    var base: Int
    var isNTSC: Bool
    var numerator: Int
    var denominator: Int

    init(_ fps: Double) {
        let (whole, divider) = ParcelExporter.blenderFrameRate(for: fps)
        base = whole
        isNTSC = divider == 1.001
        if isNTSC {
            (numerator, denominator) = (whole * 1000, 1001)
        } else if divider == 1 {
            (numerator, denominator) = (whole * 100, 100)
        } else {
            (numerator, denominator) = (SafeNumber.int(fps * 1000, in: 1...1_000_000) ?? 30_000, 1000)
        }
    }

    var fps: Double { Double(numerator) / Double(denominator) }
    func frames(_ seconds: Double) -> Int {
        guard SafeNumber.secondsRange.contains(abs(seconds)) else { return 0 }
        let limit = SafeNumber.countRange.upperBound
        return SafeNumber.int(seconds * fps, in: -limit...limit) ?? 0
    }

    /// Validate the first nonempty value only; later codes belong to later frames.
    func validTimecode(_ code: String?) -> String? {
        guard let code, timecodeFrame(code) != nil else { return nil }
        return code
    }

    func timecodeFrame(_ code: String) -> Int? {
        let parts = code.split(maxSplits: 4, omittingEmptySubsequences: false) { $0 == ":" || $0 == ";" }
        // External clocks supply their own eight-bit frame field, independent of camera FPS.
        guard parts.count == 4,
              let h = Int(parts[0]), (0..<24).contains(h),
              let m = Int(parts[1]), (0..<60).contains(m),
              let s = Int(parts[2]), (0..<60).contains(s),
              let f = Int(parts[3]), (0..<max(base, 256)).contains(f) else { return nil }
        return ((h * 60 + m) * 60 + s) * base + f
    }
}

/// Every camera and synced sound, placed by the time of its first frame or sample.
struct PackTimeline: Sendable {
    struct Item: Sendable {
        var path: String
        var title: String
        /// In timeline frames.
        var start: Int
        var length: Int
        var video: PackScene.Clip?
        var sound: PackScene.Sound?
    }

    var name: String
    var title: String
    var rate: PackFrameRate
    var width: Int
    var height: Int
    var main: Item
    var cameras: [Item] = []
    var sounds: [Item] = []
    /// Recorded at another time, so not placed on the timeline.
    var extras: [Item] = []
    var markers: [(frame: Int, label: String)] = []
    /// Time of day at the first timeline frame.
    var firstFrame = 0
    var length: Int { ([main] + cameras + sounds).map { $0.start + $0.length }.max() ?? 1 }

    init?(_ scene: PackScene) {
        guard let mainClip = scene.main, mainClip.seconds > 0, SafeNumber.secondsRange.contains(mainClip.seconds) else { return nil }
        let rate = PackFrameRate(scene.fps)
        self.rate = rate
        name = scene.name
        title = scene.title
        width = mainClip.width
        height = mainClip.height

        let mainEnd = mainClip.start + mainClip.seconds
        func overlaps(_ start: Double, _ seconds: Double) -> Bool { start < mainEnd && start + seconds > mainClip.start }
        let otherClips = scene.clips.dropFirst()
        let synced = otherClips.filter { $0.start > 0 && overlaps($0.start, $0.seconds) }
        let heard = scene.sounds.filter { sound in
            sound.url.pathExtension.lowercased() == "wav" && sound.start.map { overlaps($0, sound.seconds) } == true
        }

        // The main camera always sits exactly on the frame grid. Anything that began earlier pushes it back.
        let earliest = (synced.map(\.start) + heard.compactMap(\.start)).min() ?? mainClip.start
        let lead = max(0, rate.frames(mainClip.start - earliest))
        func place(_ start: Double) -> Int { max(0, lead + rate.frames(start - mainClip.start)) }
        /// Whole frames only, so a clip never asks for more than its file holds.
        func length(_ seconds: Double) -> Int {
            SafeNumber.int((seconds * rate.fps + 0.05).rounded(.towardZero), in: 1...SafeNumber.countRange.upperBound) ?? 1
        }
        func item(_ clip: PackScene.Clip, at start: Int) -> Item {
            Item(path: clip.path, title: clip.title, start: start, length: length(clip.seconds), video: clip)
        }
        func item(_ sound: PackScene.Sound, at start: Int) -> Item {
            Item(path: sound.path, title: sound.title, start: start, length: length(sound.seconds), sound: sound)
        }

        main = item(mainClip, at: lead)
        cameras = synced.map { item($0, at: place($0.start)) }
        sounds = heard.map { item($0, at: place($0.start ?? mainClip.start)) }
        let placed = Set((cameras + sounds).map(\.path))
        extras = otherClips.filter { !placed.contains($0.path) && $0.seconds > 0 }.map { item($0, at: 0) }
            + scene.sounds.filter { !placed.contains($0.path) && $0.seconds > 0 }.map { item($0, at: 0) }
        markers = scene.markers.map { (lead + rate.frames($0.seconds), $0.label) }.filter { $0.frame < lead + main.length }

        if let frame = scene.timecode.flatMap(rate.timecodeFrame) {
            let day = 86_400 * rate.base
            firstFrame = ((frame - lead) % day + day) % day
        }
    }

    var timecode: String {
        let s = firstFrame / rate.base
        return String(format: "%02d:%02d:%02d:%02d", s / 3600, s / 60 % 60, s % 60, firstFrame % rate.base)
    }
}

enum TimelineXML {
    static func escape(_ s: String) -> String {
        var out = ""
        for u in s.unicodeScalars {
            switch u {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&apos;"
            case "\t", "\n", "\r": out += " "
            case _ where u.value < 0x20 || u.value == 0xFFFE || u.value == 0xFFFF: continue
            default: out.unicodeScalars.append(u)
            }
        }
        return out
    }

    /// Relative to the folder the timeline file sits in.
    private static func link(_ path: String) -> String {
        escape("./" + (path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path))
    }

    // MARK: Final Cut Pro 7 XML, for Premiere Pro and DaVinci Resolve

    static func finalCut7(_ t: PackTimeline) -> Data {
        func rateTag(_ r: PackFrameRate) -> String { "<rate><timebase>\(r.base)</timebase><ntsc>\(r.isNTSC ? "TRUE" : "FALSE")</ntsc></rate>" }
        let sequenceRate = rateTag(t.rate)
        // Clean sound files win over the sound inside the movie, so nothing plays twice.
        let usesMovieSound = t.sounds.isEmpty
        var fileIDs: [String: String] = [:]

        func file(_ item: PackTimeline.Item) -> String {
            if let id = fileIDs[item.path] { return "<file id=\"\(id)\"/>" }
            let id = "file-\(fileIDs.count + 1)"
            fileIDs[item.path] = id
            var media = ""
            var rate = t.rate
            var frames = item.length
            if let clip = item.video {
                rate = PackFrameRate(clip.fps)
                frames = max(1, rate.frames(clip.seconds))
                media += "<video><samplecharacteristics>\(rateTag(rate))<width>\(clip.width)</width><height>\(clip.height)</height><anamorphic>FALSE</anamorphic><pixelaspectratio>square</pixelaspectratio><fielddominance>none</fielddominance></samplecharacteristics></video>"
                for channels in clip.audioTracks {
                    media += "<audio><samplecharacteristics><depth>24</depth><samplerate>48000</samplerate></samplecharacteristics><channelcount>\(channels)</channelcount></audio>"
                }
            } else if let sound = item.sound {
                media += "<audio><samplecharacteristics><depth>\(sound.bitDepth)</depth><samplerate>\(sound.sampleRate)</samplerate></samplecharacteristics><channelcount>\(sound.channels)</channelcount></audio>"
            }
            return "<file id=\"\(id)\"><name>\(escape((item.path as NSString).lastPathComponent))</name><pathurl>\(link(item.path))</pathurl>\(rateTag(rate))<duration>\(frames)</duration><media>\(media)</media></file>"
        }

        var clipCount = 0
        func clip(_ item: PackTimeline.Item, soundTrack: Int? = nil) -> String {
            clipCount += 1
            // Start and end count timeline frames; in and out count the clip's own frames.
            let rate = item.video.map { PackFrameRate($0.fps) } ?? t.rate
            let own = item.video.map { max(1, rate.frames($0.seconds)) } ?? item.length
            let out = min(own, max(1, rate.frames(Double(item.length) / t.rate.fps)))
            let source = soundTrack.map { "<sourcetrack><mediatype>audio</mediatype><trackindex>\($0)</trackindex></sourcetrack>" }
                ?? "<sourcetrack><mediatype>video</mediatype></sourcetrack>"
            return "<clipitem id=\"clipitem-\(clipCount)\"><name>\(escape(item.title))</name><enabled>TRUE</enabled><duration>\(own)</duration>\(rateTag(rate))<start>\(item.start)</start><end>\(item.start + item.length)</end><in>0</in><out>\(out)</out>\(file(item))\(source)</clipitem>"
        }
        func track(_ content: String) -> String { "        <track>\(content)<enabled>TRUE</enabled><locked>FALSE</locked></track>\n" }

        // The main camera goes on top, so it is the picture people see first.
        var video = "", audio = ""
        for item in t.cameras + [t.main] { video += track(clip(item)) }
        if usesMovieSound {
            let channels = SafeNumber.sum(t.main.video?.audioTracks ?? [])
            for index in 0..<min(channels, 16) { audio += track(clip(t.main, soundTrack: index + 1)) }
        } else {
            for item in t.sounds {
                for channel in 1...min(16, item.sound?.channels ?? 1) { audio += track(clip(item, soundTrack: channel)) }
            }
        }
        let markers = t.markers.map {
            "    <marker><name>\(escape($0.label))</name><comment></comment><in>\($0.frame)</in><out>-1</out></marker>\n"
        }.joined()

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE xmeml>
        <xmeml version="4">
          <sequence id="sequence-1">
            <name>\(escape(t.title))</name>
            <duration>\(t.length)</duration>
            \(sequenceRate)
            <timecode>\(sequenceRate)<string>\(t.timecode)</string><frame>\(t.firstFrame)</frame><displayformat>NDF</displayformat></timecode>
            <media>
              <video>
                <format><samplecharacteristics>\(sequenceRate)<width>\(t.width)</width><height>\(t.height)</height><anamorphic>FALSE</anamorphic><pixelaspectratio>square</pixelaspectratio><fielddominance>none</fielddominance></samplecharacteristics></format>
        \(video)      </video>
              <audio>
                <format><samplecharacteristics><depth>24</depth><samplerate>48000</samplerate></samplecharacteristics></format>
        \(audio)      </audio>
            </media>
        \(markers)  </sequence>
        </xmeml>

        """
        return Data(xml.utf8)
    }

    // MARK: FCPXML, for Final Cut Pro

    static func finalCutPro(_ t: PackTimeline) -> Data {
        func time(_ frames: Int, _ r: PackFrameRate) -> String {
            frames == 0 ? "0s" : "\(SafeNumber.multiply(frames, r.denominator))/\(r.numerator)s"
        }
        func time(_ frames: Int) -> String { time(frames, t.rate) }

        var resources = "    <format id=\"r1\" frameDuration=\"\(time(1))\" width=\"\(t.width)\" height=\"\(t.height)\" colorSpace=\"1-1-1 (Rec. 709)\"/>\n"
        var assets: [String: (id: String, format: String?)] = [:]
        var count = 1
        for item in [t.main] + t.cameras + t.sounds + t.extras where assets[item.path] == nil {
            let media = "<media-rep kind=\"original-media\" src=\"\(link(item.path))\"/>"
            if let clip = item.video {
                let rate = PackFrameRate(clip.fps)
                let (formatID, assetID) = ("r\(count + 1)", "r\(count + 2)")
                count += 2
                resources += "    <format id=\"\(formatID)\" frameDuration=\"\(time(1, rate))\" width=\"\(clip.width)\" height=\"\(clip.height)\"/>\n"
                let sound = clip.audioTracks.isEmpty ? "" : " hasAudio=\"1\" audioSources=\"\(clip.audioTracks.count)\" audioChannels=\"\(clip.audioTracks.max() ?? 1)\" audioRate=\"48000\""
                resources += "    <asset id=\"\(assetID)\" name=\"\(escape(clip.title))\" start=\"0s\" duration=\"\(time(max(1, rate.frames(clip.seconds)), rate))\" hasVideo=\"1\" format=\"\(formatID)\" videoSources=\"1\"\(sound)>\(media)</asset>\n"
                assets[item.path] = (assetID, formatID)
            } else if let sound = item.sound {
                count += 1
                let samples = SafeNumber.int(sound.seconds * Double(sound.sampleRate)) ?? 0
                resources += "    <asset id=\"r\(count)\" name=\"\(escape(sound.title))\" start=\"0s\" duration=\"\(samples)/\(sound.sampleRate)s\" hasAudio=\"1\" audioSources=\"1\" audioChannels=\"\(sound.channels)\" audioRate=\"\(sound.sampleRate)\">\(media)</asset>\n"
                assets[item.path] = ("r\(count)", nil)
            }
        }

        func attributes(_ item: PackTimeline.Item) -> String {
            let asset = assets[item.path]
            var s = "ref=\"\(asset?.id ?? "")\" name=\"\(escape(item.title))\" start=\"0s\" duration=\"\(time(item.length))\""
            if let format = asset?.format { s += " format=\"\(format)\"" }
            return s + " tcFormat=\"NDF\""
        }
        /// Keeps real speed when a camera ran at another frame rate.
        func conform(_ item: PackTimeline.Item) -> String {
            guard let clip = item.video else { return "" }
            let rate = PackFrameRate(clip.fps)
            guard rate != t.rate else { return "" }
            let names = [23.98, 24, 25, 29.97, 30, 47.95, 48, 50, 59.94, 60, 90, 100, 119.88, 120]
            let near = names.min { abs($0 - rate.fps) < abs($1 - rate.fps) } ?? 30
            return "<conform-rate scaleEnabled=\"0\" srcFrameRate=\"\(SetReport.trimmed(near, 2))\"/>"
        }

        // Clips under the main camera, so it is the picture people see first. Anything that began earlier
        // hangs from the gap in front of it.
        var beforeMain = "", withMain = ""
        for (index, item) in (t.cameras + t.sounds).enumerated() {
            let early = item.start < t.main.start
            let offset = early ? item.start : item.start - t.main.start
            let kind = item.video.map { $0.audioTracks.isEmpty ? "" : " srcEnable=\"video\"" } ?? " audioRole=\"dialogue\""
            let line = "              <asset-clip lane=\"-\(index + 1)\" offset=\"\(time(offset))\" \(attributes(item))\(kind)>\(conform(item))</asset-clip>\n"
            if early { beforeMain += line } else { withMain += line }
        }
        for marker in t.markers {
            withMain += "              <marker start=\"\(time(max(0, marker.frame - t.main.start)))\" duration=\"\(time(1))\" value=\"\(escape(marker.label))\"/>\n"
        }

        var spine = ""
        if t.main.start > 0 {
            spine += "            <gap name=\"Gap\" offset=\"\(time(t.firstFrame))\" start=\"0s\" duration=\"\(time(t.main.start))\">\n\(beforeMain)            </gap>\n"
        }
        // Clean sound files win over the sound inside the movie, so nothing plays twice.
        let picture = t.sounds.isEmpty || t.main.video?.audioTracks.isEmpty == true ? "" : " srcEnable=\"video\""
        spine += "            <asset-clip offset=\"\(time(t.firstFrame + t.main.start))\" \(attributes(t.main))\(picture)>\n\(withMain)            </asset-clip>\n"

        let extras = t.extras.map { "      <asset-clip \(attributes($0))/>\n" }.joined()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
          <resources>
        \(resources)  </resources>
          <library>
            <event name="\(escape(t.name))">
        \(extras)      <project name="\(escape(t.title))">
                <sequence format="r1" duration="\(time(t.main.start + t.main.length))" tcStart="\(time(t.firstFrame))" tcFormat="NDF" audioLayout="stereo" audioRate="48k">
                  <spine>
        \(spine)          </spine>
                </sequence>
              </project>
            </event>
          </library>
        </fcpxml>

        """
        return Data(xml.utf8)
    }
}

// MARK: - Import scripts

enum PackScripts {
    // MARK: Blender

    static func blender() -> Data {
        Data(#"""
        """Builds this Witness recording as a Blender scene. Works in Blender 4 and 5.

        In Blender: open the Scripting workspace, open this file and click Run Script.
        From a terminal: blender --python import_witness.py
        """

        import json
        import math
        import os

        import bpy
        from mathutils import Matrix, Vector

        TRACK_FILE = "camera_track.json"
        FILM_WIDTH_MM = 36.0

        # The recording is Y up and right handed. Blender is Z up: (x, y, z) becomes (x, -z, y).
        TO_BLENDER = Matrix((
            (1.0, 0.0, 0.0, 0.0),
            (0.0, 0.0, -1.0, 0.0),
            (0.0, 1.0, 0.0, 0.0),
            (0.0, 0.0, 0.0, 1.0),
        ))


        def find_folder():
            """The folder this script was opened from."""
            paths = []
            try:
                paths.append(bpy.path.abspath(__file__))
            except NameError:
                pass
            space = getattr(bpy.context, "space_data", None)
            text = getattr(space, "text", None)
            if text is not None and text.filepath:
                paths.append(bpy.path.abspath(text.filepath))
            for text in bpy.data.texts:
                if text.filepath:
                    paths.append(bpy.path.abspath(text.filepath))
            for path in paths:
                folder = os.path.dirname(os.path.abspath(path))
                # A text block run inside a .blend can report a path like scene.blend/import_witness.py.
                for candidate in (folder, os.path.dirname(folder)):
                    if os.path.isfile(os.path.join(candidate, TRACK_FILE)):
                        return candidate
            raise RuntimeError("Keep import_witness.py in the same folder as " + TRACK_FILE + ".")


        def clear_startup_objects():
            """Removes the default cube, light and camera from a new, unsaved file only."""
            names = {obj.name for obj in bpy.data.objects}
            if not bpy.data.filepath and names == {"Cube", "Light", "Camera"}:
                for obj in list(bpy.data.objects):
                    bpy.data.objects.remove(obj, do_unlink=True)


        def new_collection(name, parent):
            collection = bpy.data.collections.new(name)
            parent.children.link(collection)
            return collection


        def move_to(collection, objects):
            for obj in objects:
                for old in list(obj.users_collection):
                    old.objects.unlink(obj)
                collection.objects.link(obj)


        def set_up_scene(scene, track):
            scene.unit_settings.system = "METRIC"
            scene.unit_settings.scale_length = 1.0
            scene.render.resolution_x = max(1, int(track.get("width", 1920)))
            scene.render.resolution_y = max(1, int(track.get("height", 1080)))
            scene.render.resolution_percentage = 100
            scene.render.fps = max(1, int(track.get("fps_num", 30)))
            scene.render.fps_base = float(track.get("fps_base", 1.0))
            scene.frame_start = 1
            scene.frame_end = max(1, int(track.get("frame_count", 1)))


        def import_model(folder, collection, name):
            """Imports the first model that loads: GLB, then OBJ, then USDZ."""
            choices = (
                ("room.glb", lambda p: bpy.ops.import_scene.gltf(filepath=p)),
                ("room.obj", lambda p: bpy.ops.wm.obj_import(filepath=p, forward_axis="NEGATIVE_Z", up_axis="Y")),
                ("room.usdz", lambda p: bpy.ops.wm.usd_import(filepath=p)),
            )
            loaded = import_first(folder, choices)
            loaded += import_first(folder, (("object.usdz", lambda p: bpy.ops.wm.usd_import(filepath=p)),))
            if loaded:
                move_to(new_collection(name, collection), loaded)
            return loaded


        def import_first(folder, choices):
            for filename, load in choices:
                path = os.path.join(folder, filename)
                if not os.path.isfile(path):
                    continue
                before = set(bpy.data.objects)
                try:
                    load(path)
                except (RuntimeError, AttributeError, TypeError) as error:
                    print("Witness: could not import " + filename + ": " + str(error))
                    continue
                added = [obj for obj in bpy.data.objects if obj not in before]
                if added:
                    return added
            return []


        def load_clip(folder, track):
            path = os.path.join(folder, track.get("video") or "")
            if not os.path.isfile(path):
                return None
            clip = bpy.data.movieclips.load(path)
            clip.frame_start = 1
            return clip


        def build_camera(scene, collection, track, clip):
            frames = track.get("frames") or []
            if not frames:
                return None
            width = float(track["width"])
            height = float(track["height"])

            # Square pixels unless the lens says otherwise. Blender needs both values at 1 or more.
            mean = track.get("intrinsics_mean", {})
            ratio = float(mean.get("fy", 1.0)) / max(float(mean.get("fx", 1.0)), 1e-6)
            if abs(ratio - 1.0) < 1e-4:
                ratio = 1.0
            scene.render.pixel_aspect_x = max(1.0, ratio)
            scene.render.pixel_aspect_y = max(1.0, 1.0 / ratio)
            wide = width * scene.render.pixel_aspect_x >= height * scene.render.pixel_aspect_y

            data = bpy.data.cameras.new("Witness Camera")
            data.clip_start = 0.01
            data.clip_end = 1000.0
            data.sensor_fit = "HORIZONTAL" if wide else "VERTICAL"
            data.sensor_width = FILM_WIDTH_MM
            data.sensor_height = FILM_WIDTH_MM
            camera = bpy.data.objects.new("Witness Camera", data)
            camera.rotation_mode = "QUATERNION"
            collection.objects.link(camera)

            f_stop = track.get("f_stop_36mm")
            if f_stop:
                data.dof.aperture_fstop = float(f_stop)
            focus = track.get("focus_m") or {}

            # New keys are linear, so the camera never eases between frames.
            edit = bpy.context.preferences.edit
            old_interpolation = edit.keyframe_new_interpolation_type
            edit.keyframe_new_interpolation_type = "LINEAR"
            last_rotation = None
            last_focus = None
            try:
                for item in frames:
                    frame = int(item["frame"])
                    location, rotation, _ = (TO_BLENDER @ Matrix(item["transform_c2w_row_major"])).decompose()
                    if last_rotation is not None and rotation.dot(last_rotation) < 0.0:
                        rotation.negate()
                    last_rotation = rotation.copy()
                    camera.location = location
                    camera.rotation_quaternion = rotation
                    camera.keyframe_insert(data_path="location", frame=frame)
                    camera.keyframe_insert(data_path="rotation_quaternion", frame=frame)

                    fx, fy = float(item["fx"]), float(item["fy"])
                    cx, cy = float(item["cx"]), float(item["cy"])
                    if wide:
                        data.lens = fx * FILM_WIDTH_MM / width
                        data.shift_x = (width * 0.5 - cx) / width
                        data.shift_y = (cy - height * 0.5) * (fx / fy) / width
                    else:
                        data.lens = fy * FILM_WIDTH_MM / height
                        data.shift_x = (width * 0.5 - cx) * (fy / fx) / height
                        data.shift_y = (cy - height * 0.5) / height
                    for path in ("lens", "shift_x", "shift_y"):
                        data.keyframe_insert(data_path=path, frame=frame)

                    distance = focus.get(str(frame))
                    if distance and distance != last_focus:
                        last_focus = distance
                        data.dof.focus_distance = float(distance)
                        data.keyframe_insert(data_path="dof.focus_distance", frame=frame)
            finally:
                edit.keyframe_new_interpolation_type = old_interpolation

            if clip is not None:
                data.show_background_images = True
                background = data.background_images.new()
                background.source = "MOVIE_CLIP"
                background.clip = clip
                background.display_depth = "BACK"
                background.frame_method = "STRETCH"
                background.alpha = 1.0
            scene.camera = camera
            return camera


        def add_sounds(scene, folder, track):
            fps = scene.render.fps / scene.render.fps_base
            timed = [s for s in track.get("sounds", []) if s.get("start_seconds") is not None]
            timed = [s for s in timed if s["file"].lower().endswith(".wav")]
            if not timed:
                return 0
            scene.sequence_editor_create()
            editor = scene.sequence_editor
            # Blender 4.4 renamed sequences to strips.
            strips = getattr(editor, "strips", None)
            if strips is None:
                strips = editor.sequences
            count = 0
            for channel, sound in enumerate(timed, start=1):
                path = os.path.join(folder, *sound["file"].split("/"))
                if not os.path.isfile(path):
                    continue
                start = 1.0 + float(sound["start_seconds"]) * fps
                try:
                    strips.new_sound(name=sound.get("title") or sound["file"], filepath=path, channel=channel, frame_start=int(round(start)))
                    count += 1
                except RuntimeError as error:
                    print("Witness: could not add " + sound["file"] + ": " + str(error))
            scene.sync_mode = "AUDIO_SYNC"
            return count


        def add_markers(scene, track):
            for marker in track.get("timeline_markers", []):
                scene.timeline_markers.new(marker["label"], frame=int(marker["frame"]))


        def add_survey(collection, track):
            points = track.get("survey_points", [])
            if not points:
                return
            group = new_collection("Survey Points", collection)
            for index, point in enumerate(points, start=1):
                empty = bpy.data.objects.new(point.get("label") or "Point " + str(index), None)
                empty.empty_display_type = "PLAIN_AXES"
                empty.empty_display_size = 0.15
                empty.location = TO_BLENDER @ Vector([float(v) for v in point["position"]])
                group.objects.link(empty)


        def add_light_map(scene, folder, track):
            path = os.path.join(folder, track.get("hdri") or "")
            if not os.path.isfile(path):
                return False
            world = bpy.data.worlds.new("Witness Light Map")
            if world.node_tree is None:
                world.use_nodes = True
            tree = world.node_tree
            tree.nodes.clear()
            coordinates = tree.nodes.new("ShaderNodeTexCoord")
            mapping = tree.nodes.new("ShaderNodeMapping")
            image = tree.nodes.new("ShaderNodeTexEnvironment")
            background = tree.nodes.new("ShaderNodeBackground")
            output = tree.nodes.new("ShaderNodeOutputWorld")
            for x, node in enumerate((coordinates, mapping, image, background, output)):
                node.location = (x * 280 - 800, 0)
            # The middle of the light map faces Blender's +Y. Blender expects it at +X.
            mapping.inputs["Rotation"].default_value = (0.0, 0.0, -math.pi / 2)
            image.image = bpy.data.images.load(path)
            tree.links.new(coordinates.outputs["Generated"], mapping.inputs["Vector"])
            tree.links.new(mapping.outputs["Vector"], image.inputs["Vector"])
            tree.links.new(image.outputs["Color"], background.inputs["Color"])
            tree.links.new(background.outputs["Background"], output.inputs["Surface"])
            scene.world = world
            return True


        def add_sun(collection, track, has_light_map):
            direction = (track.get("sun") or {}).get("directionWorldYUp")
            if not direction or len(direction) != 3 or not track.get("sun_is_up"):
                return
            toward_sun = TO_BLENDER.to_3x3() @ Vector([float(v) for v in direction])
            if toward_sun.length < 1e-4:
                return
            data = bpy.data.lights.new("Witness Sun", type="SUN")
            data.energy = 3.0
            data.angle = math.radians(0.53)
            sun = bpy.data.objects.new("Witness Sun", data)
            # A sun lamp shines along its own -Z, so point +Z at the sun.
            sun.rotation_euler = toward_sun.to_track_quat("Z", "Y").to_euler()
            sun.location = (0.0, 0.0, 3.0)
            collection.objects.link(sun)
            # The light map already holds the real light. Turn the lamp on for a sharper shadow.
            sun.hide_render = has_light_map
            sun.hide_viewport = has_light_map


        def main():
            folder = find_folder()
            with open(os.path.join(folder, TRACK_FILE), encoding="utf-8") as file:
                track = json.load(file)

            scene = bpy.context.scene
            clear_startup_objects()
            set_up_scene(scene, track)
            collection = new_collection(track.get("name") or "Witness", scene.collection)

            lined_up = track.get("room_aligned", True) and track.get("camera_mode") != "rotation_only"
            models = import_model(folder, collection, "3D Scan" if lined_up else "3D Scan (not lined up with camera)")
            clip = load_clip(folder, track)
            camera = build_camera(scene, collection, track, clip)
            sounds = add_sounds(scene, folder, track)
            add_markers(scene, track)
            add_survey(collection, track)
            has_light_map = add_light_map(scene, folder, track)
            add_sun(collection, track, has_light_map)
            scene.frame_set(1)

            print("Witness: camera %s, %d model objects, %d sounds, light map %s" % (
                track.get("camera_mode", "none") if camera else "none", len(models), sounds, "yes" if has_light_map else "no"))


        if __name__ == "__main__":
            main()

        """#.utf8)
    }

    // MARK: After Effects

    /// ES3 only: After Effects runs a 1999 version of JavaScript.
    static func afterEffects(_ scene: PackScene, videoFile: String?) -> Data {
        func quoted(_ s: String) -> String {
            var out = "\""
            for u in s.unicodeScalars {
                switch u {
                case "\\", "\"": out += "\\" + String(u)
                case _ where u.value < 0x20: out += " "
                // Keeps the file plain ASCII, so it reads the same on every system.
                case _ where u.value > 0x7E:
                    for unit in String(u).utf16 { out += String(format: "\\u%04X", unit) }
                default: out.unicodeScalars.append(u)
                }
            }
            return out + "\""
        }
        func list(_ values: [Double], _ places: Int = 4) -> String {
            "[" + values.map { SetReport.trimmed($0, places) }.joined(separator: ",") + "]"
        }
        func rows(_ items: [String]) -> String {
            items.isEmpty ? "[]" : "[\n        " + items.joined(separator: ",\n        ") + "\n    ]"
        }

        let width = scene.width, height = scene.height
        let eyes = scene.eyes
        let count = Double(max(1, eyes.count))
        // After Effects cameras can't shift their lens. Moving and scaling the video slightly does the same job.
        let cx = eyes.isEmpty ? width / 2 : eyes.reduce(0) { $0 + $1.cx } / count
        let cy = eyes.isEmpty ? height / 2 : eyes.reduce(0) { $0 + $1.cy } / count
        let fx = eyes.isEmpty ? 1 : eyes.reduce(0) { $0 + $1.fx } / count
        let fy = eyes.isEmpty ? 1 : eyes.reduce(0) { $0 + $1.fy } / count
        let squeeze = fx / max(fy, 1e-6)
        let grow = max(
            width / 2 / max(1, width / 2 - abs(cx - width / 2)),
            height / 2 / (max(1, height / 2 - abs(cy - height / 2)) * min(1, squeeze))
        )

        let times = eyes.map { Double($0.frame - 1) / scene.fps }
        /// One metre is 100 pixels. After Effects has Y down and Z away from the viewer.
        func position(_ p: SIMD3<Float>) -> String { list([Double(p.x) * 100, -Double(p.y) * 100, -Double(p.z) * 100], 3) }
        func orientation(_ e: ParcelExporter.UprightEye) -> String {
            func flip(_ v: SIMD3<Float>) -> SIMD3<Double> { SIMD3(Double(v.x), -Double(v.y), -Double(v.z)) }
            let x = flip(e.right), y = flip(-e.up), z = flip(-e.back)
            let turn = asin(max(-1, min(1, z.x)))
            let angles = abs(z.x) > 0.999999
                ? SIMD3(atan2(y.z, y.y), turn, 0)
                : SIMD3(atan2(-z.y, z.z), turn, atan2(-y.x, x.x))
            // Orientation runs from 0 to 360 in After Effects.
            return list((0..<3).map { i in
                let d = angles[i] * 180 / .pi
                return d < 0 ? d + 360 : d
            }, 5)
        }

        let duration = max(Double(scene.lastFrame) / scene.fps, 1 / scene.fps)
        let isStill = scene.mode != .position
        let sounds = scene.sounds.filter { $0.url.pathExtension.lowercased() == "wav" }

        let script = #"""
        // Builds this Witness recording as an After Effects comp.
        // In After Effects: File > Scripts > Run Script File, then choose this file.
        (function () {
            var folder = File($.fileName).parent;
            var name = \#(quoted(scene.title));
            var width = \#(Int(width.rounded())), height = \#(Int(height.rounded()));
            var fps = \#(SetReport.trimmed(scene.fps, 6)), duration = \#(SetReport.trimmed(duration, 6));
            var video = \#(videoFile.map(quoted) ?? "null");
            var originals = \#(rows(scene.clips.map { quoted($0.path) }));
            // File, layer name, start in seconds (null when it was recorded at another time).
            var sounds = \#(rows(sounds.map { s in
                let start = s.start.flatMap { t in scene.origin.map { SetReport.trimmed(t - $0, 6) } } ?? "null"
                return "[\(quoted(s.path)), \(quoted(s.title)), \(start)]"
            }));
            var markers = \#(rows(scene.markers.map { "[\(SetReport.trimmed($0.seconds, 6)), \(quoted($0.label))]" }));
            // 1 metre = 100 pixels, Y down, Z away from the camera.
            var points = \#(rows(scene.survey.enumerated().map { i, p in
                "[\(quoted(p.label.isEmpty ? "Point \(i + 1)" : p.label)), \(position(p.position))]"
            }));
            var times = \#(list(times, 6));
            var positions = \#(isStill ? "null" : "[" + eyes.map { position($0.position) }.joined(separator: ",") + "]");
            var orientations = [\#(eyes.map(orientation).joined(separator: ","))];
            var zooms = \#(list(eyes.map { $0.fx * grow }, 3));

            function load(path, bin) {
                var file = new File(folder.fsName + "/" + path);
                if (!file.exists) { return null; }
                var item = app.project.importFile(new ImportOptions(file));
                if (bin) { item.parentFolder = bin; }
                return item;
            }

            if (!app.project) { app.newProject(); }
            app.beginUndoGroup("Import Witness Recording");
            try {
                var i, layer;
                var bin = app.project.items.addFolder("Witness " + name);
                var comp = app.project.items.addComp(name, width, height, 1, duration, fps);
                comp.parentFolder = bin;

                var placed = 0;
                for (i = 0; i < sounds.length; i++) {
                    var sound = load(sounds[i][0], bin);
                    if (sound && sounds[i][2] !== null) {
                        layer = comp.layers.add(sound);
                        layer.name = sounds[i][1];
                        layer.startTime = sounds[i][2];
                        placed++;
                    }
                }

                var plate = null;
                var clip = video ? load(video, bin) : null;
                if (clip) {
                    plate = comp.layers.add(clip);
                    plate.name = "Video";
                    // The separate sound files are cleaner than the sound inside the video.
                    if (placed > 0 && plate.hasAudio) { plate.audioEnabled = false; }
                    plate.transform.anchorPoint.setValue(\#(list([cx, cy])));
                    plate.transform.position.setValue([width / 2, height / 2]);
                    plate.transform.scale.setValue(\#(list([100 * grow, 100 * grow * squeeze])));
                    plate.moveToEnd();
                    plate.locked = true;
                }

                if (originals.length > 0) {
                    var originalsBin = app.project.items.addFolder("Original Files");
                    originalsBin.parentFolder = bin;
                    for (i = 0; i < originals.length; i++) { load(originals[i], originalsBin); }
                }

                for (i = 0; i < points.length; i++) {
                    layer = comp.layers.addNull(duration);
                    layer.name = points[i][0];
                    layer.threeDLayer = true;
                    layer.transform.position.setValue(points[i][1]);
                }

                if (times.length > 0) {
                    var camera = comp.layers.addCamera("Witness Camera", [width / 2, height / 2]);
                    camera.autoOrient = AutoOrientType.NO_AUTO_ORIENT;
                    if (positions) {
                        camera.transform.position.setValuesAtTimes(times, positions);
                    } else {
                        // Only rotation was recorded, so the camera stays in one place.
                        camera.transform.position.setValue([0, 0, 0]);
                    }
                    camera.transform.orientation.setValuesAtTimes(times, orientations);
                    camera.cameraOption.zoom.setValuesAtTimes(times, zooms);
                }

                for (i = 0; i < markers.length; i++) {
                    comp.markerProperty.setValueAtTime(markers[i][0], new MarkerValue(markers[i][1]));
                }
                comp.openInViewer();
            } catch (error) {
                alert("The Witness import stopped: " + error.toString());
            } finally {
                app.endUndoGroup();
            }
        })();

        """#
        return Data(script.utf8)
    }

    // MARK: Houdini

    static func houdini() -> Data {
        Data(#"""
        """Loads this Witness recording into Houdini.

        In Houdini: open Windows > Python Shell and run
            import runpy; runpy.run_path(r"/path/to/import_witness_houdini.py", run_name="__main__")

        With Solaris it adds scene.usda to /stage. Without it, it builds the camera in /obj.
        """

        import json
        import os

        import hou

        FOLDER = os.path.dirname(os.path.abspath(__file__))
        APERTURE_MM = 36.0


        def load_stage():
            stage = hou.node("/stage")
            if stage is None:
                return False
            try:
                layer = stage.createNode("sublayer", "witness_scene")
            except hou.OperationFailed:
                return False
            layer.parm("filepath1").set(os.path.join(FOLDER, "scene.usda").replace(os.sep, "/"))
            layer.moveToGoodPosition()
            layer.setDisplayFlag(True)
            return True


        def set_keys(parm, values):
            keys = []
            for frame, value in values:
                key = hou.Keyframe()
                key.setFrame(frame)
                key.setValue(value)
                key.setExpression("linear()", hou.exprLanguage.Hscript)
                keys.append(key)
            parm.setKeyframes(keys)


        def build_camera(track):
            frames = track.get("frames") or []
            if not frames:
                return None
            width, height = float(track["width"]), float(track["height"])
            camera = hou.node("/obj").createNode("cam", "witness_camera")
            camera.parmTuple("res").set((int(width), int(height)))
            camera.parm("aperture").set(APERTURE_MM)
            camera.parm("rOrd").set("zxy")
            keys = {name: [] for name in ("tx", "ty", "tz", "rx", "ry", "rz", "focal", "winx", "winy")}
            last = None
            for item in frames:
                frame = int(item["frame"])
                # Houdini multiplies row vectors, so its matrices are turned on their side.
                columns = [list(column) for column in zip(*item["transform_c2w_row_major"])]
                parts = hou.Matrix4(columns).explode(transform_order="srt", rotate_order="zxy")
                rotation = list(parts["rotate"])
                if last is not None:
                    rotation = [r - 360.0 * round((r - p) / 360.0) for r, p in zip(rotation, last)]
                last = rotation
                values = list(parts["translate"]) + rotation + [
                    float(item["fx"]) * APERTURE_MM / width,
                    (width * 0.5 - float(item["cx"])) / width,
                    (float(item["cy"]) - height * 0.5) / height,
                ]
                for name, value in zip(("tx", "ty", "tz", "rx", "ry", "rz", "focal", "winx", "winy"), values):
                    keys[name].append((frame, value))
            for name, values in keys.items():
                set_keys(camera.parm(name), values)
            return camera


        def main():
            with open(os.path.join(FOLDER, "camera_track.json"), encoding="utf-8") as file:
                track = json.load(file)
            last = max(1, int(track.get("frame_count", 1)))
            hou.setFps(float(track.get("fps", 30.0)))
            hou.playbar.setFrameRange(1, last)
            hou.playbar.setPlaybackRange(1, last)
            if not load_stage():
                build_camera(track)
            hou.setFrame(1)


        if __name__ == "__main__":
            main()

        """#.utf8)
    }
}

// MARK: - README

enum PackReadme {
    static func text(_ format: ExportFormat, scene: PackScene, files: Set<String>, hasMaps: Bool) -> Data {
        let size = "\(Int(scene.width.rounded())) x \(Int(scene.height.rounded()))"
        let rate = ParcelExporter.formatFPS((scene.fps * 1000).rounded() / 1000)
        let hasVideo = files.contains("video.mp4")
        let hasPoses = !scene.eyes.isEmpty
        let unplaced = scene.sounds.filter { $0.start == nil }.map(\.path)

        var lines = [scene.title, String(repeating: "=", count: min(60, max(3, scene.title.count))), ""]
        func section(_ title: String, _ body: [String]) {
            guard !body.isEmpty else { return }
            lines += [title, String(repeating: "-", count: title.count)] + body + [""]
        }
        func steps(_ items: [String]) -> [String] { items.enumerated().map { "\($0 + 1). \($1)" } }

        lines += ["Unzip this folder and keep its files together.", ""]

        switch format {
        case .blenderZip:
            section("Open in Blender (4 or 5)", steps([
                "Start a new file and open the Scripting workspace.",
                "Choose Text > Open and pick import_witness.py.",
                "Click Run Script (the play button).",
            ]) + [
                "",
                "This sets the size, frame rate and frame range, then imports any of these that are in the folder: camera, video behind the camera, 3D scan, light map, sound and timeline markers.",
                files.contains("room.obj") ? "room.obj is a spare copy of the 3D scan for other apps." : nil,
                scene.lightMap != nil && scene.sunIsUp ? "The sun lamp starts hidden, because the light map already lights the scene." : nil,
            ].compactMap { $0 })
        case .afterEffectsZip:
            section("Open in After Effects", steps([
                "Choose File > Scripts > Run Script File.",
                "Pick import_witness.jsx.",
            ]) + [
                "",
                "This makes a comp with any of these that are in the folder: video, camera, survey points, sound and markers. One metre is 100 pixels.",
            ])
        case .premiereZip where files.contains("sequence.xml"):
            section("Open in Premiere Pro", steps([
                "Choose File > Import and pick sequence.xml.",
                "If Premiere asks where a file is, pick it in the media or audio folder. Premiere then finds the other files.",
                "Open the new sequence.",
            ]))
        case .resolveZip:
            section("Open in DaVinci Resolve", (files.contains("sequence.xml") ? steps([
                "On the Edit page, choose File > Import > Timeline and pick sequence.xml.",
                "If Resolve asks for missing clips, pick this folder.",
            ]) : ["Nothing was filmed, so there is no timeline. Add the files to the Media Pool."]) + (
                hasPoses || scene.hasMesh || !scene.models.isEmpty || scene.lightMap != nil
                    ? ["", "For Fusion: add a uLoader node and pick scene.usda." + (hasPoses ? " Its camera matches video.mp4." : "")] : []
            ))
        case .finalCutZip where files.contains("sequence.fcpxml"):
            section("Open in Final Cut Pro", steps([
                "Choose File > Import > XML and pick sequence.fcpxml.",
                "Pick a library. If clips are offline, choose File > Relink Files and pick this folder.",
            ]))
        case .premiereZip, .finalCutZip:
            section("Open", ["Nothing was filmed, so there is no timeline. Import the audio folder."])
        case .houdiniZip:
            section("Open in Houdini", steps([
                "In Solaris, add a Sublayer node to /stage.",
                "Set its file to scene.usda.",
            ]) + ["", "import_witness_houdini.py does the same and sets the frame range. The first lines of that file say how to run it."])
        case .openUSDZip:
            section("Open in Unreal Engine", steps([
                "Turn on the USD Importer plugin.",
                "Open Window > Virtual Production > USD Stage, then File > Open and pick scene.usda.",
            ]) + ["", "The scene is in metres with Y up. The USD Stage changes it to Unreal's centimetres and Z up."])
            section("Open in Maya", steps([
                "Turn on the mayaUsdPlugin plug-in.",
                "Choose Create > Universal Scene Description > Stage from File and pick scene.usda.",
            ]) + ["", "Maya works in centimetres. If the scene looks small, scale the stage by 100."])
        case .nukeZip:
            section("Open in Nuke", steps([
                hasVideo ? "Read video.mp4 and set the project to \(size) at \(rate) fps." : nil,
                files.contains("camera.chan") ? "Add a Camera node, set its rotation order to ZXY, then choose Import chan file and pick camera.chan." : nil,
                "For the 3D scan, read scene.usda with a GeoImport or ReadGeo node.",
            ].compactMap { $0 }))
            if files.contains("camera.chan") {
                section("camera.chan", [
                    "Each line is: frame, position x y z, rotation x y z, vertical field of view.",
                    "Frames start at 1. Position is in metres, angles are in degrees and the rotation order is ZXY.",
                    "The file can't store an off-center lens. scene.usda can, so use that camera for the closest match.",
                ])
            }
            section("Lens distortion", hasMaps ? [
                "Connect a map in lens/ to the stmap input of an STMap node and set its UV channels to rgb.",
                "stmap_undistort.exr straightens the video. stmap_redistort.exr puts the lens distortion back.",
            ] : scene.main == nil ? [] : ["This export has no STMaps. The reason is in lens/distortion.json."])
        default:
            break
        }

        var camera: [String] = []
        switch scene.mode {
        case .position:
            camera.append("Camera position and rotation, matched to the \(scene.main?.title.lowercased() ?? "video").")
            if scene.hasMesh, !scene.isRoomAligned {
                camera.append("The 3D scan was made separately, so it doesn't line up with this camera.")
            }
        case .rotationOnly:
            camera.append("Camera rotation only. Position is not included.")
            if scene.hasMesh || !scene.models.isEmpty || scene.lightMap != nil {
                camera.append("The direction it faces isn't lined up with the 3D scan or light map. Turn one to match the other.")
            }
        case .none:
            camera.append("This recording has no camera movement data.")
        }
        if scene.lightMap != nil, scene.mode != .rotationOnly {
            camera.append("The light map starts from the direction you faced when you captured it. Turn it if the lights don't match the picture.")
        }
        section("Camera", camera)

        if let main = scene.main {
            var video = ["\(hasVideo ? "video.mp4 is the \(main.title.lowercased()) in standard color" : "The main picture is \(main.path)"): \(size), \(rate) fps, first frame 1."]
            if files.contains(main.path) { video.append("The media folder holds the original files, with their full color.") }
            section("Video", video)
        }

        if files.contains(where: { $0.hasPrefix("audio/") }) {
            var sound = ["The audio folder holds every sound from this recording." + (scene.main == nil ? "" : " Sounds from the take start in sync with the video.")]
            if scene.main != nil, !unplaced.isEmpty { sound.append("Recorded separately, so not placed in time: " + unplaced.joined(separator: ", ") + ".") }
            section("Sound", sound)
        }

        section("Other files", [
            "set_report.pdf, .csv, .json - lens, light and slate details",
            hasPoses ? "camera_track.json - the camera frame by frame, for your own tools" : "camera_track.json - size, frame rate, markers and slate, for your own tools",
            files.contains("lens/distortion.json") ? "lens/distortion.json - lens calibration" : nil,
        ].compactMap { $0 })
        return Data(lines.joined(separator: "\n").utf8)
    }
}
