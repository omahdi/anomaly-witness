import Foundation
import AVFoundation
import simd

/// Async off-main-thread scanner, reader, and mutator for v1 and v2 `.witness` bundles.
enum BundleLibrary {
    static let schemaMinor = 2

    /// Guided scans request a "take", and Mesh and Face share the "scan" part.
    enum CaptureOutput {
        case video, mesh, face
        private var paths: [String] {
            switch self {
            case .video: ["take/back.mov", "take/face.mov", "take/room.mov"]
            case .mesh: [
                "scan/room.mov", "scan/path.csv", "scan/room.obj", "scan/room_colored.ply", "scan/info.json",
                "scan/lighting.csv", "scan/drops.csv", "scan/world.arexperience", "scan/room_depth.bin",
                "scan/room_depth.csv", "scan/room_depth_camera.json", "scan/room_depth_confidence.bin",
                "scan/room_depth_confidence.csv", "scan/face.csv", "scan/face_vertices.f32", "scan/face_topology.json",
                "scan/keyframes/keyframes.json", "scan/keyframes/frame_0000.jpg",
            ]
            case .face: ["scan/face/face.csv", "scan/face/face_vertices.f32", "scan/face/face_topology.json",
                         "scan/face/neutral.obj", "scan/face/info.json"]
            }
        }

        func wouldOverwrite(_ exists: (String) -> Bool) -> Bool { paths.contains(where: exists) }
        func wouldOverwrite(in root: URL) -> Bool {
            wouldOverwrite { FileManager.default.fileExists(atPath: root.appending(path: $0).path) }
        }

        var scanFolders: [String] { ["scan", self == .face ? "scan/face" : "scan/keyframes"] }

        func addedScanPaths(before: Set<String>, after: Set<String>) -> [String] {
            let owned = Set(paths + scanFolders)
            return after.subtracting(before).filter {
                owned.contains($0) || (self == .mesh && $0.hasPrefix("scan/keyframes/frame_") && $0.hasSuffix(".jpg"))
            }.sorted(by: >) // Children before their folders.
        }
    }

    static func writeSurvey(points: [SurveyPoint], cameraHeightM: Double?, to dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var dict: [String: Any] = ["points": points.compactMap(SafeJSON.dictionary(from:))]
        if let cameraHeightM { dict["camera_height_m"] = cameraHeightM }
        try SafeJSON.writeThrowing(dict, to: dir.appending(path: "points.json"))
        let w = try AsyncTableWriter(url: dir.appending(path: "points.csv"), header: WitnessCSV.surveyPoints)
        for p in points {
            w.appendRow([
                p.id.uuidString, p.label, p.kind.rawValue,
                WitnessCSV.fmt(p.position.x, decimals: 4),
                WitnessCSV.fmt(p.position.y, decimals: 4),
                WitnessCSV.fmt(p.position.z, decimals: 4),
                WitnessCSV.fmt(p.tHost), "\(p.confidence)",
            ])
        }
        await w.close()
        if let err = w.lastError {
            throw err
        }
    }

    // MARK: - Scanning

    private static func integer(_ value: Any?, in range: ClosedRange<Int> = SafeNumber.countRange) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), let i = n as? Int else { return nil }
        return SafeNumber.int(i, in: range)
    }

    private static func number(_ value: Any?, in range: ClosedRange<Double>) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return SafeNumber.double(n.doubleValue, in: range)
    }

    private static func dropCounts(_ info: [String: Any], _ takeInfo: [String: Any]?) -> [String: Int] {
        for raw in [info["drops_by_stream"], takeInfo?["drops_by_stream"]] {
            guard let dict = raw as? [String: Any] else { continue }
            let counts = dict.compactMapValues { integer($0) }
            if !counts.isEmpty || dict.isEmpty { return counts }
        }
        return [:]
    }

    /// Limit text layout work even for a single grapheme with thousands of combining marks.
    private static func displayText(_ text: String) -> String {
        let bytes = text.utf8
        guard bytes.count > 4096 else { return text }
        var end = bytes.index(bytes.startIndex, offsetBy: 4096)
        while bytes[end] & 0xC0 == 0x80 { end = bytes.index(before: end) }
        return String(decoding: bytes[..<end], as: UTF8.self)
    }

    private static let videoCandidates: [(id: String, label: String, rel: String)] = [
        ("face", "Front (Face)", "take/face.mov"),
        ("back", "Back (Main)", "take/back.mov"),
        ("room", "Room (Witness)", "take/room.mov"),
        ("scan", "3D Scan Video", "scan/room.mov"),
    ]

    private static func videoURL(_ rel: String?, in bundle: URL, minBytes: Int64 = 256) -> URL? {
        guard let rel, videoCandidates.contains(where: { $0.rel == rel }) else { return nil }
        let url = bundle.appending(path: rel)
        guard BundleFile.isDirectory(url.deletingLastPathComponent()), BundleFile.isRegular(url, minBytes: minBytes) else { return nil }
        return url
    }

    static func scan(roots: [(url: URL, isExternal: Bool)], excluding activeURL: URL? = nil) async -> [RecordingBundle] {
        let excluded = activeURL?.standardizedFileURL.resolvingSymlinksInPath().path
        return await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var seen = Set<String>()
            var out: [RecordingBundle] = []
            for (root, isExt) in roots {
                guard let items = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                ) else { continue }
                for url in items where url.pathExtension.lowercased() == "witness" {
                    guard BundleFile.isDirectory(url) else { continue }
                    let std = url.standardizedFileURL.resolvingSymlinksInPath().path
                    guard std != excluded, seen.insert(std).inserted else { continue }
                    if let b = readBundleSync(at: url, isExternal: isExt) {
                        out.append(b)
                    }
                }
            }
            return out.sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.url.lastPathComponent > $1.url.lastPathComponent
            }
        }.value
    }

    static func readBundle(at url: URL, isExternal: Bool = false) async -> RecordingBundle? {
        await Task.detached(priority: .userInitiated) {
            readBundleSync(at: url, isExternal: isExternal)
        }.value
    }

    static func readBundleSync(at url: URL, isExternal: Bool = false) -> RecordingBundle? {
        let fm = FileManager.default
        guard BundleFile.isDirectory(url) else { return nil }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .creationDateKey]
        let keySet = Set(keys)
        var totalSize = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: []) {
            for case let f as URL in e {
                guard let vals = try? f.resourceValues(forKeys: keySet),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true else { continue }
                totalSize = SafeNumber.add(totalSize, vals.fileSize ?? 0)
            }
        }

        let info = SafeJSON.readDictionary(from: url.appending(path: "info.json")) ?? [:]
        let takeInfo = SafeJSON.readDictionary(from: url.appending(path: "take/info.json"))
        let scanInfo = SafeJSON.readDictionary(from: url.appending(path: "scan/info.json"))

        let name = url.deletingPathExtension().lastPathComponent
        let date = parseDate(info["date"] as? String)
            ?? SafeJSON.parseBundleDate(from: name)
            ?? (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate)
            ?? Date.distantPast

        let mainKind = info["main"] as? String ?? takeInfo?["main"] as? String ?? ""
        let parts = info["parts"] as? [String] ?? inferParts(at: url)
        let modeName = (info["mode"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (mainKind == "other camera" ? "Other camera" : parts == ["scan"] ? "Scan" : "Take")

        func existsNonEmpty(_ rel: String, minBytes: Int64 = 1) -> Bool {
            let p = url.appending(path: rel).path
            guard let sz = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value else { return false }
            return sz >= minBytes
        }

        let hasFaceMov = videoURL("take/face.mov", in: url) != nil
        let hasBackMov = videoURL("take/back.mov", in: url) != nil
        let hasRoomMov = videoURL("take/room.mov", in: url) != nil
        let hasScanMov = videoURL("scan/room.mov", in: url) != nil
        let hasVideo = hasFaceMov || hasBackMov || hasRoomMov || hasScanMov

        let primaryRel: String? = {
            if let mv = info["main_video"] as? String, videoURL(mv, in: url) != nil { return mv }
            if mainKind == "phone front", hasFaceMov { return "take/face.mov" }
            if mainKind == "phone back", hasBackMov { return "take/back.mov" }
            if mainKind == "other camera", hasRoomMov { return "take/room.mov" }
            if hasBackMov { return "take/back.mov" }
            if hasFaceMov { return "take/face.mov" }
            if hasRoomMov { return "take/room.mov" }
            if hasScanMov { return "scan/room.mov" }
            return nil
        }()
        let primaryVideoURL = primaryRel.map { url.appending(path: $0) }
        let primaryRole: String = {
            guard let r = primaryRel else { return "back" }
            if r.hasSuffix("face.mov") { return "face" }
            if r.hasSuffix("back.mov") { return "back" }
            if r.hasPrefix("scan/") { return "scan" }
            return "room"
        }()

        let cameras = takeInfo?["cameras"] as? [String: [String: Any]] ?? [:]
        let primaryCam = cameras[primaryRole]
        let primaryColor = parseColorSpace(from: primaryCam)

        let hasMesh = existsNonEmpty("scan/room_colored.ply") || existsNonEmpty("scan/room.obj") || existsNonEmpty("take/room.obj") || existsNonEmpty("scan/room.glb") || existsNonEmpty("scan/room.usdz")
        let hasDepth = existsNonEmpty("take/face_depth.bin", minBytes: 4) || existsNonEmpty("take/room_depth.bin", minBytes: 4) || existsNonEmpty("scan/room_depth.bin", minBytes: 4)
        // Only count exportable HDRI files here (preview-only `env_preview.png` and unstitched
        // `hdri/brackets/` are still protected from deletion inside `isEmptyBundle(_:)`).
        let hasEnvironmentEXR = existsNonEmpty("hdri/env.exr")
        let hasProbeEXR = existsNonEmpty("hdri/probe.exr")
        let hasHDRI = (info["has_hdri"] as? Bool ?? false)
            || hasEnvironmentEXR
            || existsNonEmpty("hdri/env.hdr")
            || hasProbeEXR
            || existsNonEmpty("hdri/probe.hdr")
        let hasRoomTone = (info["has_room_tone"] as? Bool ?? false) || existsNonEmpty("audio/room_tone.wav", minBytes: 45)
        let hasIR = (info["has_ir"] as? Bool ?? false) || hasMatchingFile(in: url.appending(path: "audio"), prefix: "ir_", ext: "wav")
        let hasCleanPlate = (info["has_clean_plate"] as? Bool ?? false) || hasMatchingFile(in: url.appending(path: "plates"), prefix: "clean_plate_", ext: nil)
        let hasSurvey = (info["has_survey"] as? Bool ?? false) || existsNonEmpty("survey/points.json") || existsNonEmpty("survey/points.csv")
        let hasObjectScan = (info["has_object_scan"] as? Bool ?? false)
            || existsNonEmpty("scan/object/object.usdz")
            || existsNonEmpty("scan/object/info.json")
            || hasAnyNonEmptyFile(in: url.appending(path: "scan/object/images"))
        let hasRoomPlan = (info["has_room_plan"] as? Bool ?? false)
            || existsNonEmpty("scan/roomplan/room.usdz")
            || existsNonEmpty("scan/roomplan/room_parametric.usdz")
            || existsNonEmpty("scan/roomplan/room.json")
        let hasFaceScan = (info["has_face_scan"] as? Bool ?? false) || existsNonEmpty("scan/face/face.csv") || existsNonEmpty("scan/face/neutral.obj")
        let hasManifest = existsNonEmpty(ManifestEngine.filename)

        let duration = number(info["take_seconds"], in: SafeNumber.secondsRange)
            ?? number(info["seconds"], in: SafeNumber.secondsRange)
            ?? number(takeInfo?["seconds"], in: SafeNumber.secondsRange)
            ?? number(scanInfo?["seconds"], in: SafeNumber.secondsRange)
            ?? 0

        let dropsByStream = dropCounts(info, takeInfo)
        let droppedTotal: Int = {
            if !dropsByStream.isEmpty { return SafeNumber.sum(dropsByStream.values) }
            let base = integer(info["dropped"]) ?? integer(takeInfo?["dropped"]) ?? 0
            let mainD = integer(takeInfo?["main_dropped"]) ?? 0
            return max(base, mainD)
        }()
        let mainDropped = dropsByStream[primaryRole]
            ?? integer(takeInfo?["main_dropped"])
            ?? (mainKind == "other camera" ? (dropsByStream["room"] ?? 0) : 0)

        let unfinished = info["unfinished"] as? Bool ?? false
        let recovered = info["recovered"] as? Bool ?? false
        let flagged = info["flagged"] as? Bool ?? false
        let isSimulated = info["is_simulated"] as? Bool ?? false
        let notes = info["notes"] as? String ?? ""
        let title = (info["title"] as? String).flatMap(cleanTitle)

        let verdictDict = (info["verdict"] as? [String: Any]) ?? (takeInfo?["verdict"] as? [String: Any])
        let verdictWord = verdictDict?["word"] as? String

        let (healthGrade, healthSummary) = resolveHealthSummary(
            info: info,
            takeInfo: takeInfo,
            droppedTotal: droppedTotal,
            unfinished: unfinished,
            recovered: recovered
        )

        let formatSummary = buildFormatSummary(
            info: info,
            takeInfo: takeInfo,
            primaryCam: primaryCam,
            primaryColor: primaryColor,
            hasVideo: hasVideo,
            hasMesh: hasMesh,
            hasHDRI: hasHDRI,
            hasRoomTone: hasRoomTone,
            hasIR: hasIR,
            hasObjectScan: hasObjectScan,
            hasRoomPlan: hasRoomPlan,
            hasFaceScan: hasFaceScan
        )

        let slateCode: String? = {
            if let sd = info["slate"] as? [String: Any] {
                if let sc = sd["short_code"] as? String, !sc.isEmpty { return sc }
                if let scene = sd["scene"] as? String, let shot = sd["shot"] as? String, let take = (sd["take"] as? NSNumber)?.intValue {
                    return "SC\(scene)-\(shot) T\(take)"
                }
            }
            if let s = SafeJSON.readDecodable(SlateMetadata.self, from: url.appending(path: "slate/slate.json")) {
                return s.shortCode
            }
            return nil
        }()

        return RecordingBundle(
            url: url,
            name: name,
            date: date,
            title: title,
            modeName: displayText(modeName),
            mainKind: displayText(mainKind),
            parts: parts,
            durationSeconds: duration,
            sizeBytes: Int64(totalSize),
            formatSummary: displayText(formatSummary),
            health: healthGrade,
            healthSummary: displayText(healthSummary),
            verdictWord: verdictWord.map(displayText),
            droppedTotal: max(0, droppedTotal),
            mainDropped: max(0, mainDropped),
            unfinished: unfinished,
            recovered: recovered,
            flagged: flagged,
            isSimulated: isSimulated,
            isExternal: isExternal,
            hasVideo: hasVideo,
            hasMesh: hasMesh,
            hasDepth: hasDepth,
            hasHDRI: hasHDRI,
            hasRoomTone: hasRoomTone,
            hasIR: hasIR,
            hasCleanPlate: hasCleanPlate,
            hasSurvey: hasSurvey,
            hasObjectScan: hasObjectScan,
            hasRoomPlan: hasRoomPlan,
            hasFaceScan: hasFaceScan,
            hasManifest: hasManifest,
            slateCode: slateCode.map(displayText),
            notes: notes,
            primaryVideoURL: primaryVideoURL,
            primaryColorSpace: primaryColor,
            hasBothCameras: hasFaceMov && (hasRoomMov || hasBackMov),
            scriptID: scriptText(info["script_id"]),
            scriptTitle: scriptText(info["script_title"]).map(displayText),
            scriptTakeNumber: scriptTakeNumber(info["script_take_number"]),
            projectID: scriptText(info["project_id"]),
            projectName: scriptText(info["project_name"]).map(displayText),
            hasScanLighting: hasProbeEXR && !hasEnvironmentEXR
        )
    }

    // MARK: - Full Detail

    static func loadDetail(for bundle: RecordingBundle) async -> RecordingDetail? {
        let url = bundle.url
        let isExt = bundle.isExternal
        // Repair legacy v1 rotation (missing `rotation_from`) before reading video metadata.
        await repairLegacyRotationIfNeeded(bundleURL: url)

        guard let fresh = await readBundle(at: url, isExternal: isExt) else { return nil }
        let fm = FileManager.default
        let info = SafeJSON.readDictionary(from: url.appending(path: "info.json")) ?? [:]
        let takeInfo = SafeJSON.readDictionary(from: url.appending(path: "take/info.json")) ?? [:]
        let scanInfo = SafeJSON.readDictionary(from: url.appending(path: "scan/info.json")) ?? [:]
        let audioInfo = SafeJSON.readDictionary(from: url.appending(path: "audio/info.json")) ?? [:]
        let cameras = takeInfo["cameras"] as? [String: [String: Any]] ?? [:]
        let dropsByStream = dropCounts(info, takeInfo)

        // Videos
        var videos: [VideoStreamRef] = []
        var explicitDropVideoIDs = Set<String>()
        for c in videoCandidates {
            guard let vURL = videoURL(c.rel, in: url, minBytes: 257) else { continue }
            let camDict = c.id == "scan" ? nil : cameras[c.id]
            var w = integer(camDict?["width"], in: SafeNumber.pixelRange) ?? 0
            var h = integer(camDict?["height"], in: SafeNumber.pixelRange) ?? 0
            var fps = number(camDict?["fps"], in: SafeNumber.fpsRange)
                ?? number(c.id == "scan" ? scanInfo["fps"] : takeInfo["fps"], in: SafeNumber.fpsRange)
                ?? 0
            var codec = camDict?["codec"] as? String ?? ""
            let hasColor = (camDict?["color_space"] as? String).flatMap(ColorDescriptor.Space.init(rawValue:)) != nil
                || camDict?["color"] != nil
                || camDict?["log"] != nil
            let hasRange = (camDict?["range"] as? String).flatMap(ColorDescriptor.Range.init(rawValue:)) != nil
            let hasBits = (camDict?["bit_depth"] as? NSNumber) != nil || (camDict?["bits"] as? NSNumber) != nil
            let hasSub = (camDict?["chroma_subsampling"] as? String).map { !$0.isEmpty } ?? false
            let hasRot = (camDict?["rotation"] as? NSNumber) != nil

            var color = parseColorSpace(from: camDict)
            var range = ColorDescriptor.Range(rawValue: camDict?["range"] as? String ?? "") ?? .tv
            var bits = (camDict?["bit_depth"] as? NSNumber)?.intValue ?? (camDict?["bits"] as? NSNumber)?.intValue ?? (color == .rec709 ? 8 : 10)
            var sub = (camDict?["chroma_subsampling"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "4:2:0"
            var rot = (camDict?["rotation"] as? NSNumber)?.intValue ?? 0
            let rotInFile = (camDict?["rotation_in_file"] as? NSNumber)?.intValue

            if w == 0 || h == 0 || fps <= 0 || codec.isEmpty || !hasColor || !hasRange || !hasBits || !hasSub || !hasRot {
                let asset = AVURLAsset(url: vURL)
                if let vt = try? await asset.loadTracks(withMediaType: .video).first {
                    if let (nat, rate, xf, fds) = try? await vt.load(.naturalSize, .nominalFrameRate, .preferredTransform, .formatDescriptions) {
                        if w == 0 { w = SafeNumber.int(Double(nat.width.rounded(.towardZero)), in: SafeNumber.pixelRange) ?? 0 }
                        if h == 0 { h = SafeNumber.int(Double(nat.height.rounded(.towardZero)), in: SafeNumber.pixelRange) ?? 0 }
                        if fps <= 0 { fps = SafeNumber.double(Double(rate), in: SafeNumber.fpsRange) ?? 0 }
                        if !hasRot {
                            let angle = Double(atan2(xf.b, xf.a)) * 180.0 / .pi
                            rot = ((SafeNumber.int(angle, in: -180...180) ?? 0) + 360) % 360
                        }
                        if let fd = fds.first {
                            let desc = ColorDescriptor.inspect(formatDescription: fd, hint: hasColor ? color : nil)
                            if !hasColor { color = desc.space }
                            if !hasRange { range = desc.range }
                            if !hasBits { bits = desc.bitDepth }
                            if !hasSub { sub = desc.chromaSubsampling }
                            if codec.isEmpty {
                                let subType = CMFormatDescriptionGetMediaSubType(fd)
                                codec = codecLabel(fourCC: subType)
                            }
                        }
                    }
                }
            }
            if fps <= 0 { fps = 30 }
            if codec.isEmpty { codec = "HEVC" }

            let frameCount: Int = {
                if let wf = integer(camDict?["written_frames"]) { return wf }
                if c.id == "scan" { return integer(scanInfo["frames"]) ?? 0 }
                return integer(takeInfo["\(c.id)_frames"]) ?? 0
            }()
            let explicitDrop = dropsByStream[c.id]
                ?? integer(camDict?["dropped_frames"])
                ?? (c.id == "scan" ? integer(scanInfo["dropped"]) : nil)
            if explicitDrop != nil { explicitDropVideoIDs.insert(c.id) }
            let droppedCount = explicitDrop ?? 0
            let isMain = fresh.primaryVideoURL?.standardizedFileURL.resolvingSymlinksInPath() == vURL.standardizedFileURL.resolvingSymlinksInPath()

            videos.append(VideoStreamRef(
                id: c.id, label: c.label, url: vURL,
                width: w, height: h, fps: fps, codec: codec,
                colorSpace: color, range: range, bitDepth: bits, chromaSubsampling: sub,
                rotation: rot, rotationInFile: rotInFile,
                frameCount: frameCount, droppedCount: droppedCount, isMain: isMain
            ))
        }
        videos.sort { ($0.isMain ? 0 : 1) < ($1.isMain ? 0 : 1) }

        // Legacy v1 fallback: when `drops_by_stream` and per-camera `dropped_frames` are absent,
        // distribute `take/info.json` `main_dropped` and remaining `dropped` so Inspector matches Library.
        let legacyMainDropped = integer(takeInfo["main_dropped"]) ?? 0
        let legacyTotalDropped = max(
            integer(info["dropped"]) ?? integer(takeInfo["dropped"]) ?? 0,
            legacyMainDropped
        )
        if dropsByStream.isEmpty, legacyTotalDropped > 0 {
            if legacyMainDropped > 0,
               let mainIdx = videos.firstIndex(where: { $0.isMain && $0.id != "scan" && !explicitDropVideoIDs.contains($0.id) }) {
                videos[mainIdx].droppedCount = legacyMainDropped
            }
            let accounted = SafeNumber.sum(videos.map(\.droppedCount))
            let remaining = max(0, SafeNumber.subtract(legacyTotalDropped, accounted))
            if remaining > 0,
               let idx = videos.firstIndex(where: { !$0.isMain && $0.id != "scan" && !explicitDropVideoIDs.contains($0.id) })
                ?? videos.firstIndex(where: { $0.id != "scan" && !explicitDropVideoIDs.contains($0.id) })
                ?? videos.firstIndex(where: { !explicitDropVideoIDs.contains($0.id) }) {
                videos[idx].droppedCount = SafeNumber.add(videos[idx].droppedCount, remaining)
            }
        }

        // Depth streams
        let depthCandidates: [(id: String, label: String, base: String, conf: String?)] = [
            ("take/face_depth", "Face Depth (TrueDepth)", "take/face_depth", nil),
            ("take/room_depth", "Room Depth (Take)", "take/room_depth", "take/room_depth_confidence"),
            ("scan/room_depth", "Room Depth (Scan)", "scan/room_depth", "scan/room_depth_confidence"),
        ]
        var depthStreams: [DepthStreamRef] = []
        for dc in depthCandidates {
            let bin = url.appending(path: "\(dc.base).bin")
            let csv = url.appending(path: "\(dc.base).csv")
            guard BundleFile.isDirectory(bin.deletingLastPathComponent()),
                  BundleFile.isRegular(bin), BundleFile.isRegular(csv) else { continue }
            let entries = DepthBufferReader.readIndex(csvURL: csv)
            guard let first = entries.first else { continue }
            var cBin: URL?
            var cCSV: URL?
            if let cb = dc.conf {
                let b = url.appending(path: "\(cb).bin")
                let c = url.appending(path: "\(cb).csv")
                if BundleFile.isRegular(b), BundleFile.isRegular(c) {
                    cBin = b; cCSV = c
                }
            }
            depthStreams.append(DepthStreamRef(
                id: dc.id, label: dc.label, binURL: bin, csvURL: csv,
                confidenceBinURL: cBin, confidenceCSVURL: cCSV,
                frameCount: entries.count, width: first.width, height: first.height,
                type: first.type.rawValue
            ))
        }

        // Audio tracks
        let audioTracks = await loadAudioTracks(bundleURL: url, audioInfo: audioInfo, takeInfo: takeInfo, primaryVideo: fresh.primaryVideoURL)
        let distinctness: AudioDistinctness = {
            if let s = audioInfo["distinctness"] as? String, let d = AudioDistinctness(rawValue: s) { return d }
            if let m = takeInfo["microphones"] as? String {
                if m == "same" { return .identicalHWMux }
                if m == "one" { return .single }
                if m.contains(",") { return .distinct }
            }
            return .unverified
        }()
        let audioCorr = (audioInfo["correlation"] as? NSNumber)?.floatValue
        let audioDiff = (audioInfo["front_back_diff_db"] as? NSNumber)?.floatValue
        let audioStrategy = (audioInfo["strategy"] as? String) ?? (takeInfo["microphones_from"] as? String)

        let roomTone = SafeJSON.readDecodable(RoomToneSnapshot.self, from: url.appending(path: "audio/room_tone.json"))
        let irSnapshots = loadIRSnapshots(in: url.appending(path: "audio"))
        let wildTracks = loadWildTracks(in: url.appending(path: "audio"))

        // Drops & stream stats
        let takeDrops = DropTracker.readCSV(at: url.appending(path: "take/drops.csv"))
        let scanDrops = DropTracker.readCSV(at: url.appending(path: "scan/drops.csv"))
        let drops = (takeDrops + scanDrops).sorted { $0.tHost < $1.tHost }
        let streamStats = loadStreamStats(
            takeInfo: takeInfo,
            scanInfo: scanInfo,
            videos: videos,
            depthStreams: depthStreams,
            takeDrops: takeDrops,
            scanDrops: scanDrops,
            legacyDroppedTotal: dropsByStream.isEmpty ? legacyTotalDropped : 0
        )

        // First host time
        let firstHostTime = resolveFirstHostTime(bundleURL: url, streamStats: streamStats, cameras: cameras)

        // Events / markers & slate
        let markers = readEventsCSV(at: url.appending(path: "events.csv"), originHost: firstHostTime)
        let slateEvents = readSlateEventsCSV(at: url.appending(path: "slate/events.csv"))
        let slate = SafeJSON.readDecodable(SlateMetadata.self, from: url.appending(path: "slate/slate.json"))
        let acam = SafeJSON.readDecodable(ACamMetadata.self, from: url.appending(path: "metadata/acam.json")).map {
            var camera = $0
            camera.fps = SafeNumber.double(camera.fps, in: SafeNumber.fpsRange) ?? ACamMetadata().fps
            return camera
        }
        let sun = SafeJSON.readDecodable(SunPositionInfo.self, from: url.appending(path: "metadata/sun.json"))
        let flicker = SafeJSON.readDecodable(FlickerReading.self, from: url.appending(path: "metadata/flicker.json"))
        let clockSync = ClockSync.readReport(from: url.appending(path: "clock_sync.json"))

        let model = info["phone"] as? String ?? "iPhone"
        let osVer = info["system"] as? String ?? ""
        let lensesURL = url.appending(path: "lenses.json")
        let calibrations = fm.fileExists(atPath: lensesURL.path)
            ? LensCalibrationEngine.loadSummaries(from: lensesURL, model: model)
            : []

        let (surveyPoints, cameraHeightM) = loadSurvey(in: url.appending(path: "survey"))
        let manifest = ManifestEngine.peek(for: url)

        // HDRI & plates & 3D
        func optFile(_ rel: String) -> URL? {
            let u = url.appending(path: rel)
            return fm.fileExists(atPath: u.path) ? u : nil
        }
        let hdriPreview = optFile("hdri/env_preview.png")
        let hdriEXR = optFile("hdri/env.exr") ?? optFile("hdri/probe.exr")
        let hdriHDR = optFile("hdri/env.hdr") ?? optFile("hdri/probe.hdr")
        let cleanPlateURLs: [URL] = ((try? fm.contentsOfDirectory(at: url.appending(path: "plates"), includingPropertiesForKeys: nil)) ?? [])
            .filter { ["png", "jpg", "jpeg", "heic", "exr", "dng"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let meshURL = optFile("scan/room_colored.ply") ?? optFile("scan/room.obj") ?? optFile("take/room.obj")
        let objectUSDZ = optFile("scan/object/object.usdz")
        let roomPlanUSDZ = optFile("scan/roomplan/room.usdz") ?? optFile("scan/roomplan/room_parametric.usdz")

        let verdict = ((info["verdict"] as? [String: Any]) ?? (takeInfo["verdict"] as? [String: Any])).flatMap(JudgeEngine.verdict(from:))
        let health = loadHealth(info: info, fresh: fresh, streamStats: streamStats, distinctness: distinctness, verdict: verdict, takeInfo: takeInfo, roomTone: roomTone, manifest: manifest)

        let major = (info["version"] as? NSNumber)?.intValue ?? 2
        let minor = (info["schema_minor"] as? NSNumber)?.intValue ?? 0
        let schemaVersion = "\(major).\(minor)"

        var cameraMetadata: [String: [String: String]] = [:]
        for (role, dict) in cameras {
            var kv: [String: String] = [:]
            for (k, v) in dict {
                if let arr = v as? [Any] {
                    kv[k] = arr.map { String(describing: $0) }.joined(separator: ", ")
                } else if let num = v as? NSNumber {
                    if CFGetTypeID(num) == CFBooleanGetTypeID() {
                        kv[k] = num.boolValue ? "true" : "false"
                    } else if CFNumberIsFloatType(num) {
                        kv[k] = String(format: "%.6g", num.doubleValue)
                    } else {
                        kv[k] = num.stringValue
                    }
                } else {
                    kv[k] = String(describing: v)
                }
            }
            cameraMetadata[role] = kv
        }

        let scriptSnapshot = SafeJSON.readDecodable(ScriptSnapshot.self, from: url.appending(path: ScriptSnapshot.relativePath)).map {
            var snapshot = $0
            snapshot.scriptTitle = displayText(snapshot.scriptTitle)
            return snapshot
        }
        return RecordingDetail(
            bundle: fresh,
            health: health,
            verdict: verdict,
            videos: videos,
            depthStreams: depthStreams,
            audioTracks: audioTracks,
            audioDistinctness: distinctness,
            audioCorrelation: audioCorr,
            audioDiffDB: audioDiff,
            audioStrategy: audioStrategy,
            roomTone: roomTone,
            irSnapshots: irSnapshots,
            wildTracks: wildTracks,
            streamStats: streamStats,
            drops: drops,
            markers: markers,
            slateEvents: slateEvents,
            slate: slate,
            acam: acam,
            sun: sun,
            clockSync: clockSync,
            calibrations: calibrations,
            surveyPoints: surveyPoints,
            cameraHeightM: cameraHeightM,
            flicker: flicker,
            manifest: manifest,
            hdriPreviewURL: hdriPreview,
            hdriEXRURL: hdriEXR,
            hdriHDRURL: hdriHDR,
            cleanPlateURLs: cleanPlateURLs,
            meshURL: meshURL,
            objectUSDZURL: objectUSDZ,
            roomPlanUSDZURL: roomPlanUSDZ,
            scanSharesSpace: info["scan_shares_space"] as? Bool ?? false,
            deviceModel: model,
            osVersion: osVer,
            schemaVersion: schemaVersion,
            cameraMetadata: cameraMetadata,
            firstHostTime: firstHostTime,
            scriptSnapshot: scriptSnapshot
        )
    }

    // MARK: - Mesh Loading

    static func loadMesh(for detail: RecordingDetail) async -> MeshData {
        await Task.detached(priority: .userInitiated) {
            let root = detail.bundle.url
            let fm = FileManager.default
            var mesh = MeshData()

            let ply = root.appending(path: "scan/room_colored.ply")
            let scanOBJ = root.appending(path: "scan/room.obj")
            let takeOBJ = root.appending(path: "take/room.obj")

            var loadedFromScan = false
            if fm.fileExists(atPath: ply.path), let loaded = try? PLYExporter.read(from: ply), !loaded.vertices.isEmpty {
                mesh = loaded
                loadedFromScan = true
            } else if fm.fileExists(atPath: scanOBJ.path), let loaded = try? OBJExporter.read(from: scanOBJ), !loaded.vertices.isEmpty {
                mesh = loaded
                loadedFromScan = true
            } else if fm.fileExists(atPath: takeOBJ.path), let loaded = try? OBJExporter.read(from: takeOBJ), !loaded.vertices.isEmpty {
                mesh = loaded
            }

            let takePath = root.appending(path: "take/path.csv")
            let scanPath = root.appending(path: "scan/path.csv")
            if fm.fileExists(atPath: takePath.path), (detail.scanSharesSpace || !fm.fileExists(atPath: scanPath.path) || !loadedFromScan) {
                mesh.poses = PathCSVReader.read(from: takePath)
            } else if fm.fileExists(atPath: scanPath.path) {
                mesh.poses = PathCSVReader.read(from: scanPath)
            } else if fm.fileExists(atPath: takePath.path) {
                mesh.poses = PathCSVReader.read(from: takePath)
            }

            mesh.surveyPoints = detail.surveyPoints
            if let dir = detail.sun?.directionWorldYUp, dir.count == 3 {
                mesh.sunDirection = SIMD3<Float>(Float(dir[0]), Float(dir[1]), Float(dir[2]))
            }
            if let v = detail.videos.first(where: { $0.isMain }) ?? detail.videos.first {
                mesh.videoRotationInFile = v.rotationInFile ?? v.rotation
                if v.width > 0, v.height > 0 {
                    mesh.imageSize = CGSize(width: v.width, height: v.height)
                }
            }
            return mesh
        }.value
    }

    // MARK: - Mutations

    static func toggleFlag(_ bundle: RecordingBundle) async -> Bool {
        await ManifestEngine.withSerializedAccess(for: bundle.url) {
            let infoURL = bundle.url.appending(path: "info.json")
            var info: [String: Any]
            switch SafeJSON.readDictionaryResult(from: infoURL) {
            case .value(let dict):
                info = dict
            case .missing:
                info = ["format": "witness", "version": 2]
            case .readError(let error):
                AppLogger.error("library", "toggleFlag aborted for \(bundle.name): info.json unreadable (\(error.localizedDescription))")
                return bundle.flagged
            case .parseError(let error):
                AppLogger.error("library", "toggleFlag aborted for \(bundle.name): info.json malformed (\(error?.localizedDescription ?? "invalid JSON"))")
                return bundle.flagged
            }
            let next = !(info["flagged"] as? Bool ?? false)
            info["flagged"] = next
            guard SafeJSON.write(info, to: infoURL) else {
                return bundle.flagged
            }
            refreshManifestEntries(in: bundle.url, relPaths: ["info.json"])
            return next
        }
    }

    static func updateNotes(_ bundle: RecordingBundle, notes: String, slate: SlateMetadata?) async {
        await ManifestEngine.withSerializedAccess(for: bundle.url) {
            let infoURL = bundle.url.appending(path: "info.json")
            var info: [String: Any]
            switch SafeJSON.readDictionaryResult(from: infoURL) {
            case .value(let dict):
                info = dict
            case .missing:
                info = ["format": "witness", "version": 2]
            case .readError(let error):
                AppLogger.error("library", "updateNotes aborted for \(bundle.name): info.json unreadable (\(error.localizedDescription))")
                return
            case .parseError(let error):
                AppLogger.error("library", "updateNotes aborted for \(bundle.name): info.json malformed (\(error?.localizedDescription ?? "invalid JSON"))")
                return
            }
            info["notes"] = notes
            var touched: [String] = []
            if let slate {
                let slateURL = bundle.url.appending(path: "slate/slate.json")
                do {
                    try SafeJSON.writeEncodable(slate, to: slateURL)
                    touched.append("slate/slate.json")
                } catch {
                    AppLogger.error("library", "updateNotes failed writing slate.json for \(bundle.name): \(error.localizedDescription)")
                }
                info["slate"] = [
                    "short_code": slate.shortCode,
                    "scene": slate.scene,
                    "shot": slate.shot,
                    "take": slate.take,
                    "roll": slate.roll,
                    "production": slate.production,
                ]
            }
            if SafeJSON.write(info, to: infoURL) {
                touched.append("info.json")
            }
            if !touched.isEmpty {
                refreshManifestEntries(in: bundle.url, relPaths: touched)
            }
        }
    }

    static let maxTitleLength = 80

    /// Trims a person's name for a recording to one line of 80 characters; nil when nothing is left.
    private static func cleanTitle(_ raw: String) -> String? {
        let line = raw.split(whereSeparator: \.isNewline).joined(separator: " ")
        let trimmed = String(line.trimmingCharacters(in: .whitespaces).prefix(maxTitleLength))
            .trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Writes the optional "title" in info.json, or removes it when empty. The folder keeps its name,
    /// because its path identifies the recording. Returns false when nothing could be saved.
    static func rename(_ bundle: RecordingBundle, to title: String) async -> Bool {
        await ManifestEngine.withSerializedAccess(for: bundle.url) {
            let infoURL = bundle.url.appending(path: "info.json")
            var info: [String: Any]
            switch SafeJSON.readDictionaryResult(from: infoURL) {
            case .value(let dict):
                info = dict
            case .missing:
                info = ["format": "witness", "version": 2]
            case .readError(let error):
                AppLogger.error("library", "rename aborted for \(bundle.name): info.json unreadable (\(error.localizedDescription))")
                return false
            case .parseError(let error):
                AppLogger.error("library", "rename aborted for \(bundle.name): info.json malformed (\(error?.localizedDescription ?? "invalid JSON"))")
                return false
            }
            let next = cleanTitle(title)
            guard next != info["title"] as? String else { return true }
            info["title"] = next
            guard SafeJSON.write(info, to: infoURL) else { return false }
            refreshManifestEntries(in: bundle.url, relPaths: ["info.json"])
            return true
        }
    }

    private static func scriptText(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func scriptTakeNumber(_ value: Any?) -> Int? {
        integer(value, in: 1...999_999)
    }

    static func applyScriptLink(to info: inout [String: Any], snapshot: ScriptSnapshot) {
        info["script_id"] = snapshot.scriptID
        info["script_title"] = snapshot.scriptTitle
        info["script_take_number"] = snapshot.takeNumber
        if scriptText(info["title"]) == nil {
            info["title"] = ScriptTakeHelper.defaultTitle(
                scriptTitle: snapshot.scriptTitle, takeNumber: snapshot.takeNumber, maxLength: maxTitleLength
            )
        }
    }

    static func writeScriptSnapshot(_ snapshot: ScriptSnapshot, in bundleURL: URL) throws {
        let url = bundleURL.appending(path: ScriptSnapshot.relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SafeJSON.writeEncodable(snapshot, to: url)
    }

    static func assignScript(_ bundle: RecordingBundle, script: ScriptProject?, takeNumber: Int?) async -> Bool {
        await ManifestEngine.withSerializedAccess(for: bundle.url) {
            let infoURL = bundle.url.appending(path: "info.json")
            let snapshotURL = bundle.url.appending(path: ScriptSnapshot.relativePath)
            var info: [String: Any]
            switch SafeJSON.readDictionaryResult(from: infoURL) {
            case .value(let dict): info = dict
            case .missing: info = ["format": "witness", "version": 2]
            case .readError, .parseError: return false
            }

            if let oldTitle = scriptText(info["script_title"]),
               let oldNumber = scriptTakeNumber(info["script_take_number"]),
               info["title"] as? String == ScriptTakeHelper.defaultTitle(
                   scriptTitle: oldTitle, takeNumber: oldNumber, maxLength: maxTitleLength
               ) {
                info.removeValue(forKey: "title")
            }

            let fm = FileManager.default
            do {
                guard BundleFile.isDirectory(snapshotURL.deletingLastPathComponent(), orMissing: true) else { return false }
                let previous = fm.fileExists(atPath: snapshotURL.path) ? try SafeJSON.readData(from: snapshotURL) : nil
                if let script {
                    let snapshot = ScriptSnapshot(script: script, takeNumber: max(1, takeNumber ?? 1))
                    applyScriptLink(to: &info, snapshot: snapshot)
                    try writeScriptSnapshot(snapshot, in: bundle.url)
                } else {
                    info.removeValue(forKey: "script_id")
                    info.removeValue(forKey: "script_title")
                    info.removeValue(forKey: "script_take_number")
                    if previous != nil { try fm.removeItem(at: snapshotURL) }
                }
                guard SafeJSON.write(info, to: infoURL) else {
                    // Keep the old snapshot and manifest valid if metadata could not be committed.
                    if let previous {
                        try previous.write(to: snapshotURL, options: .atomic)
                    } else if script != nil {
                        try fm.removeItem(at: snapshotURL)
                    }
                    return false
                }
                refreshManifestEntries(in: bundle.url, relPaths: ["info.json", ScriptSnapshot.relativePath])
                return true
            } catch {
                return false
            }
        }
    }

    static func assignProject(_ bundle: RecordingBundle, projectID: String?, projectName: String?) async -> RecordingBundle? {
        await ManifestEngine.withSerializedAccess(for: bundle.url) {
            guard BundleFile.isDirectory(bundle.url) else { return nil }
            let infoURL = bundle.url.appending(path: "info.json")
            var info: [String: Any]
            switch SafeJSON.readDictionaryResult(from: infoURL) {
            case .value(let dict): info = dict
            case .missing: info = ["format": "witness", "version": 2]
            case .readError, .parseError: return nil
            }

            if let id = scriptText(projectID) {
                info["project_id"] = id
                info["project_name"] = scriptText(projectName)
            } else {
                info.removeValue(forKey: "project_id")
                info.removeValue(forKey: "project_name")
            }
            guard SafeJSON.write(info, to: infoURL) else { return nil }
            refreshManifestEntries(in: bundle.url, relPaths: ["info.json"])
            return readBundleSync(at: bundle.url, isExternal: bundle.isExternal)
        }
    }

    /// Updates only the specified relative file entries inside an existing `manifest.sha256.json`
    /// so metadata edits (flag/notes/slate) don't invalidate or re-hash multi-GB `.mov` files.
    /// Aborts without rewriting on cancellation or transient hash I/O errors so existing files are never dropped.
    static func refreshManifestEntries(in bundleURL: URL, relPaths: [String]) {
        func totalBytes(_ entries: [ManifestEngine.FileEntry]) -> Int64? {
            var total: Int64 = 0
            for entry in entries {
                let (next, overflow) = total.addingReportingOverflow(entry.bytes)
                guard entry.bytes >= 0, !overflow else { return nil }
                total = next
            }
            return total
        }
        let mURL = bundleURL.appending(path: ManifestEngine.filename)
        guard var doc = SafeJSON.readDecodable(ManifestEngine.Document.self, from: mURL),
              doc.total_bytes >= 0, totalBytes(doc.files) != nil else { return }
        let fm = FileManager.default
        for rel in relPaths {
            let fURL = bundleURL.appending(path: rel)
            guard fm.fileExists(atPath: fURL.path) else {
                doc.files.removeAll { $0.path == rel }
                continue
            }
            do {
                let (hex, bytes) = try ManifestEngine.hashFile(at: fURL)
                doc.files.removeAll { $0.path == rel }
                doc.files.append(ManifestEngine.FileEntry(path: rel, bytes: bytes, sha256: hex))
            } catch is CancellationError {
                return
            } catch {
                if SafeJSON.isNoSuchFile(error) {
                    doc.files.removeAll { $0.path == rel }
                } else {
                    AppLogger.error("library", "manifest refresh hash failed for \(rel): \(error.localizedDescription)")
                    return
                }
            }
        }
        guard !Task.isCancelled, let total = totalBytes(doc.files) else { return }
        doc.files.sort { $0.path < $1.path }
        doc.total_bytes = total
        try? SafeJSON.writeEncodable(doc, to: mURL)
    }

    static func delete(_ bundle: RecordingBundle) async {
        await Task.detached(priority: .userInitiated) {
            try? FileManager.default.removeItem(at: bundle.url)
        }.value
    }

    /// Maximum byte size (exclusive) for a bundle to be considered empty and eligible for `deleteEmpty`.
    static let emptyBundleMaxBytes: Int64 = 65_536

    /// Shared empty-bundle predicate used by both `BundleLibrary.deleteEmpty` and `LibraryView`.
    /// Conservative: returns `false` on any media/metadata presence, `sizeBytes >= 65_536`, or unreadable disk state.
    static func isEmptyBundle(_ b: RecordingBundle) -> Bool {
        guard b.sizeBytes < emptyBundleMaxBytes else { return false }
        if b.flagged || !b.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || b.primaryVideoURL != nil {
            return false
        }
        if b.hasVideo || b.hasMesh || b.hasDepth || b.hasHDRI || b.hasRoomTone || b.hasIR || b.hasCleanPlate || b.hasSurvey || b.hasObjectScan || b.hasRoomPlan || b.hasFaceScan {
            return false
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: b.url.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }

        // Guard against assets that may not be reflected in `RecordingBundle`'s `has*` flags.
        if isNonEmptyFile(b.url.appending(path: "hdri/probe.hdr"))
            || isNonEmptyFile(b.url.appending(path: "scan/roomplan/room_parametric.usdz"))
            || hasAnyNonEmptyFile(in: b.url.appending(path: "hdri/brackets"), treatReadErrorAsNonEmpty: true)
            || hasAnyNonEmptyFile(in: b.url.appending(path: "hdri"), extensions: ["exr", "hdr", "dng", "png", "jpg", "jpeg", "heic"], treatReadErrorAsNonEmpty: true)
            || hasAnyNonEmptyFile(in: b.url.appending(path: "plates"), treatReadErrorAsNonEmpty: true)
            || hasAnyNonEmptyFile(in: b.url.appending(path: "scan/object/images"), treatReadErrorAsNonEmpty: true) {
            return false
        }

        // Re-verify total size and check for any `.wav`/`.caf` audio file (> 44 B) anywhere in the bundle.
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let keySet = Set(keys)
        var enumFailed = false
        guard let enumerator = fm.enumerator(
            at: b.url,
            includingPropertiesForKeys: keys,
            options: [],
            errorHandler: { _, _ in
                enumFailed = true
                return false
            }
        ) else {
            return false
        }
        var actualBytes = 0
        for case let f as URL in enumerator {
            if f.lastPathComponent == ".DS_Store" { continue }
            guard let vals = try? f.resourceValues(forKeys: keySet) else { return false }
            guard vals.isSymbolicLink != true, vals.isRegularFile == true else { continue }
            let ext = f.pathExtension.lowercased()
            if ext == "wav" || ext == "caf" {
                guard let sz = vals.fileSize else { return false }
                if sz > 44 { return false }
            }
            guard let size = vals.fileSize, size >= 0 else { return false }
            actualBytes = SafeNumber.add(actualBytes, size)
            if actualBytes >= emptyBundleMaxBytes { return false }
        }
        return !enumFailed
    }

    static func deleteEmpty(in bundles: [RecordingBundle]) async -> Int {
        await Task.detached(priority: .userInitiated) {
            var count = 0
            for b in bundles where isEmptyBundle(b) {
                if (try? FileManager.default.removeItem(at: b.url)) != nil {
                    count += 1
                }
            }
            return count
        }.value
    }

    /// Include hidden files and package descendants: a copied link can point outside Documents.
    private static func validateImportTree(_ root: URL) throws {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey]
        var failure: Error?
        guard BundleFile.isDirectory(root),
              let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys), options: [],
                  errorHandler: { _, error in failure = error; return false }) else { throw CocoaError(.fileReadUnknown) }
        for case let url as URL in entries {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink == false else { throw CocoaError(.fileReadNoPermission) }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else { throw CocoaError(.fileReadUnknown) }
        }
        if let failure { throw failure }
    }

    static func importExternalBundle(
        from sourceURL: URL,
        into root: URL,
        connectedRoots: [(url: URL, isExternal: Bool)] = []
    ) async -> RecordingBundle? {
        await Task.detached(priority: .userInitiated) {
            let accessed = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            guard sourceURL.pathExtension.lowercased() == "witness", BundleFile.isDirectory(sourceURL) else { return nil }

            let srcParent = sourceURL.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
            let stdRoot = root.standardizedFileURL.resolvingSymlinksInPath()
            if srcParent == stdRoot {
                return readBundleSync(at: sourceURL, isExternal: false)
            }
            if let matched = connectedRoots.first(where: {
                $0.url.standardizedFileURL.resolvingSymlinksInPath() == srcParent
            }) {
                return readBundleSync(at: sourceURL, isExternal: matched.isExternal)
            }

            let docsInbox = fm.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appending(path: "Inbox").standardizedFileURL.resolvingSymlinksInPath()
            let rootInbox = stdRoot.appending(path: "Inbox").standardizedFileURL.resolvingSymlinksInPath()
            let isFromInbox = (docsInbox != nil && srcParent == docsInbox) || srcParent == rootInbox

            do {
                try fm.createDirectory(at: root, withIntermediateDirectories: true)
            } catch {
                AppLogger.error("library", "import failed creating root: \(error.localizedDescription)")
                return nil
            }

            let stem = sourceURL.deletingPathExtension().lastPathComponent
            var dest = root.appending(path: "\(stem).witness", directoryHint: .isDirectory)
            var idx = 2
            while fm.fileExists(atPath: dest.path) {
                dest = root.appending(path: "\(stem)-\(idx).witness", directoryHint: .isDirectory)
                idx += 1
            }

            let staging = root.appending(path: ".witness-import-\(UUID().uuidString.prefix(8)).part", directoryHint: .isDirectory)
            StorageManager.registerActivePart(staging)
            var succeeded = false
            defer {
                if !succeeded { try? fm.removeItem(at: staging) }
                StorageManager.unregisterActivePart(staging)
            }

            let coordinator = NSFileCoordinator(filePresenter: nil)
            var coordError: NSError?
            var opError: Error?
            var imported = false
            var movedFromInbox = false

            coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordError) { coordinatedURL in
                do {
                    try validateImportTree(coordinatedURL)
                } catch {
                    opError = error
                    return
                }
                if isFromInbox {
                    // Prefer same-volume atomic move out of Documents/Inbox to avoid doubling disk usage.
                    do {
                        try fm.moveItem(at: coordinatedURL, to: dest)
                        movedFromInbox = true
                        imported = true
                        return
                    } catch {
                        // Fall back to staged copy + cleanup below (e.g. cross-volume or Inbox read-only quirk).
                        try? fm.removeItem(at: staging)
                    }
                }
                do {
                    try fm.copyItem(at: coordinatedURL, to: staging)
                    // The provider may have changed the tree during the copy.
                    try validateImportTree(staging)
                    try fm.moveItem(at: staging, to: dest)
                    imported = true
                } catch {
                    opError = error
                }
            }

            if let err = coordError ?? opError {
                AppLogger.error("library", "import failed: \(err.localizedDescription)")
                return nil
            }
            guard imported else { return nil }
            succeeded = true
            if isFromInbox && !movedFromInbox {
                try? fm.removeItem(at: sourceURL)
            }
            return readBundleSync(at: dest, isExternal: false)
        }.value
    }

    // MARK: - Legacy v1 `tkhd` Rotation Repair (fixed for `phone back` + overflow-safe)

    @discardableResult
    static func repairLegacyRotationIfNeeded(bundleURL: URL) async -> Bool {
        let needsRepairCheck = await Task.detached(priority: .utility) { () -> Bool in
            let takeInfoURL = bundleURL.appending(path: "take").appending(path: "info.json")
            guard BundleFile.isDirectory(bundleURL), BundleFile.isDirectory(takeInfoURL.deletingLastPathComponent()),
                  let takeInfo = SafeJSON.readDictionary(from: takeInfoURL),
                  takeInfo["rotation_from"] == nil,
                  takeInfo["cameras"] is [String: [String: Any]] else {
                return false
            }
            return true
        }.value
        guard needsRepairCheck, !Task.isCancelled else { return false }

        return await ManifestEngine.withSerializedAccess(for: bundleURL) {
            guard !Task.isCancelled else { return false }
            let takeDir = bundleURL.appending(path: "take")
            let takeInfoURL = takeDir.appending(path: "info.json")
            guard BundleFile.isDirectory(bundleURL), BundleFile.isDirectory(takeDir),
                  var takeInfo = SafeJSON.readDictionary(from: takeInfoURL),
                  takeInfo["rotation_from"] == nil,
                  var cameras = takeInfo["cameras"] as? [String: [String: Any]] else { return false }

            let rootInfo = SafeJSON.readDictionary(from: bundleURL.appending(path: "info.json")) ?? [:]
            let main = (takeInfo["main"] as? String) ?? (rootInfo["main"] as? String) ?? ""
            guard main == "phone front" || main == "phone back" || main == "other camera" else { return false }

            let existingRoles = ["face", "back", "room"].filter {
                BundleFile.isRegular(takeDir.appending(path: "\($0).mov"))
            }
            guard !existingRoles.isEmpty else { return false }

            guard let fh = try? BundleFile.openRegular(takeDir.appending(path: "frames.csv")) else { return false }
            let head = try? fh.read(upToCount: 512)
            try? fh.close()
            guard let head,
                  let row = String(decoding: head, as: UTF8.self)
                    .split(whereSeparator: \.isNewline)
                    .dropFirst()
                    .first?
                    .split(separator: ",", omittingEmptySubsequences: false),
                  row.count > 2,
                  let began = Double(row[2]), began.isFinite,
                  let attText = BundleFile.readUTF8(bundleURL.appending(path: "attitude.csv")) else { return false }

            let shift = (takeInfo["camera_clock_shift"] as? [NSNumber])?.first?.doubleValue ?? 0
            let t = began + shift
            var sum = SIMD3<Double>.zero
            var n = 0.0
            for line in attText.split(whereSeparator: \.isNewline).dropFirst() {
                guard let at = Double(line.prefix { $0 != "," }), at >= t - 0.5 else { continue }
                if at > t + 0.1 { break }
                let cols = line.split(separator: ",", omittingEmptySubsequences: false)
                if cols.count > 7, let gx = Double(cols[5]), let gy = Double(cols[6]), let gz = Double(cols[7]),
                   gx.isFinite, gy.isFinite, gz.isFinite {
                    sum += SIMD3(gx, gy, gz)
                    n += 1
                }
            }
            guard n > 0, let backRot = TurnMath.backRotation(gravity: sum / n) else { return false }
            let frontRot = TurnMath.frontRotation(fromBack: backRot)

            if cameras["room"] != nil { cameras["room"]?["rotation"] = backRot }
            if cameras["back"] != nil { cameras["back"]?["rotation"] = backRot }
            if cameras["face"] != nil { cameras["face"]?["rotation"] = frontRot }

            var changed = false
            var allPatched = true
            var touched: [String] = []
            for role in existingRoles {
                let videoURL = takeDir.appending(path: "\(role).mov")
                let targetRot = (role == "face") ? frontRot : backRot
                let was = (cameras[role]?["rotation_in_file"] as? NSNumber)?.intValue
                if was != targetRot {
                    guard MovieWriter.patchTKHDTransform(url: videoURL, clockwiseDegrees: targetRot) else {
                        AppLogger.warn("library", "could not patch tkhd rotation for \(videoURL.path)")
                        allPatched = false
                        continue
                    }
                    changed = true
                    touched.append("take/\(role).mov")
                    AppLogger.info("library", "repaired legacy \(role) rotation \(was ?? -1) -> \(targetRot) in \(bundleURL.lastPathComponent)")
                }
                var cam = cameras[role] ?? [:]
                cam["rotation"] = targetRot
                cam["rotation_in_file"] = targetRot
                cameras[role] = cam
            }

            guard changed || allPatched else { return false }
            takeInfo["cameras"] = cameras
            if allPatched {
                takeInfo["rotation_from"] = changed ? "gravity, corrected later" : "gravity"
            }
            if SafeJSON.write(takeInfo, to: takeInfoURL) {
                touched.append("take/info.json")
            }
            if !touched.isEmpty {
                refreshManifestEntries(in: bundleURL, relPaths: touched)
            }
            return changed
        }
    }

    // MARK: - Private Helpers

    private static func inferParts(at url: URL) -> [String] {
        let fm = FileManager.default
        return ["scan", "take", "hdri", "audio"].filter { fm.fileExists(atPath: url.appending(path: $0).path) }
    }

    private static func hasMatchingFile(in dir: URL, prefix: String, ext: String?) -> Bool {
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return false }
        return items.contains { u in
            u.lastPathComponent.hasPrefix(prefix) && (ext == nil || u.pathExtension.lowercased() == ext)
        }
    }

    private static func isNonEmptyFile(_ url: URL, minBytes: Int64 = 1) -> Bool {
        guard let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            return false
        }
        return sz >= minBytes
    }

    private static func hasAnyNonEmptyFile(
        in dir: URL,
        extensions: Set<String>? = nil,
        treatReadErrorAsNonEmpty: Bool = false
    ) -> Bool {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let keySet = Set(keys)
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch {
            return treatReadErrorAsNonEmpty && !SafeJSON.isNoSuchFile(error)
        }
        for u in items {
            if u.lastPathComponent.hasSuffix(".part") { continue }
            if let extensions, !extensions.contains(u.pathExtension.lowercased()) { continue }
            guard let vals = try? u.resourceValues(forKeys: keySet) else {
                if treatReadErrorAsNonEmpty { return true }
                continue
            }
            guard vals.isSymbolicLink != true, vals.isRegularFile == true else { continue }
            if let sz = vals.fileSize {
                if sz > 0 { return true }
            } else if treatReadErrorAsNonEmpty {
                return true
            }
        }
        return false
    }

    static func parseColorSpace(from cam: [String: Any]?) -> ColorDescriptor.Space {
        guard let cam else { return .rec709 }
        if let raw = cam["color_space"] as? String, let s = ColorDescriptor.Space(rawValue: raw) {
            return s
        }
        if let legacy = cam["color"] as? String {
            let l = legacy.lowercased()
            if l.contains("log 2") || l.contains("log2") { return .appleLog2 }
            if l.contains("log") { return .appleLog }
            if l.contains("hlg") { return .hlgBT2020 }
            if l.contains("pq") || l.contains("2084") { return .pqBT2020 }
            if l.contains("p3") { return .p3D65 }
        }
        if cam["log"] as? Bool == true { return .appleLog }
        return .rec709
    }

    private static func colorLabel(_ s: ColorDescriptor.Space) -> String {
        switch s {
        case .appleLog: "Log"
        case .appleLog2: "Log 2"
        case .hlgBT2020: "HLG"
        case .pqBT2020: "PQ"
        case .p3D65: "P3"
        case .rec709: "Rec.709"
        case .linear: "Linear"
        }
    }

    private static func codecLabel(fourCC: OSType) -> String {
        switch fourCC {
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: "HEVC"
        case kCMVideoCodecType_H264: "H.264"
        case kCMVideoCodecType_AppleProRes422HQ: "ProRes 422 HQ"
        case kCMVideoCodecType_AppleProRes422: "ProRes 422"
        case kCMVideoCodecType_AppleProRes422LT: "ProRes 422 LT"
        case kCMVideoCodecType_AppleProRes422Proxy: "ProRes Proxy"
        case kCMVideoCodecType_AppleProRes4444: "ProRes 4444"
        default: ColorScience.fourCC(fourCC)
        }
    }

    private static func resolveHealthSummary(
        info: [String: Any],
        takeInfo: [String: Any]?,
        droppedTotal: Int,
        unfinished: Bool,
        recovered: Bool
    ) -> (HealthGrade, String) {
        let issues = decodeIssues(info["health_issues"])
        if let raw = info["health"] as? String, let grade = HealthGrade(rawValue: raw) {
            let summary: String = {
                if let s = info["health_summary"] as? String, !s.isEmpty { return HealthEvaluator.plainSummary(displayText(s)) }
                switch grade {
                case .clean: return HealthEvaluator.cleanSummary
                case .drops: return droppedTotal == 1 ? "1 dropped frame" : "\(max(1, droppedTotal)) dropped frames"
                case .warn:
                    if issues.count == 1 { return issues[0].title }
                    if issues.count > 1 { return "\(issues.count) warnings" }
                    return recovered ? "Recovered after an interruption" : "Check warnings"
                }
            }()
            return (grade, summary)
        }
        if droppedTotal > 0 {
            return (.drops, droppedTotal == 1 ? "1 dropped frame" : "\(droppedTotal) dropped frames")
        }
        if unfinished { return (.warn, "Unfinished recording") }
        if recovered { return (.warn, "Recovered after an interruption") }
        if let peak = (takeInfo?["sound_peak"] as? NSNumber)?.doubleValue, peak < 0.002 {
            return (.warn, "No sound recorded")
        }
        if (takeInfo?["microphones"] as? String) == "same" {
            return (.warn, "Front and back mics recorded the same sound")
        }
        return (.clean, HealthEvaluator.cleanSummary)
    }

    private static func decodeIssues(_ raw: Any?) -> [HealthIssue] {
        guard let arr = raw as? [[String: Any]],
              let data = try? JSONSerialization.data(withJSONObject: arr),
              var decoded = try? JSONDecoder().decode([HealthIssue].self, from: data) else { return [] }
        for i in decoded.indices {
            decoded[i].atSeconds = decoded[i].atSeconds.flatMap { SafeNumber.double($0, in: SafeNumber.secondsRange) }
            decoded[i].title = displayText(decoded[i].title)
            decoded[i].detail = displayText(decoded[i].detail)
        }
        return decoded
    }

    private static func buildFormatSummary(
        info: [String: Any],
        takeInfo: [String: Any]?,
        primaryCam: [String: Any]?,
        primaryColor: ColorDescriptor.Space,
        hasVideo: Bool,
        hasMesh: Bool,
        hasHDRI: Bool,
        hasRoomTone: Bool,
        hasIR: Bool,
        hasObjectScan: Bool,
        hasRoomPlan: Bool,
        hasFaceScan: Bool
    ) -> String {
        if let explicit = info["format_summary"] as? String, !explicit.isEmpty {
            return explicit
        }
        if hasVideo, let cam = primaryCam,
           let w = integer(cam["width"], in: SafeNumber.pixelRange),
           let h = integer(cam["height"], in: SafeNumber.pixelRange) {
            let fps = number(cam["fps"], in: SafeNumber.fpsRange)
                ?? number(takeInfo?["fps"], in: SafeNumber.fpsRange)
                ?? 30
            return "\(Setup.Camera.size(w, h)) \(Setup.Camera.formatFPS(fps)) · \(colorLabel(primaryColor))"
        }
        if hasObjectScan { return "Object Scan · USDZ" }
        if hasRoomPlan { return "RoomPlan · USDZ" }
        if hasFaceScan { return "Face Mesh · 52 Shapes" }
        if hasMesh { return "LiDAR 3D Scan" }
        if hasHDRI { return "HDRI · 360° EXR" }
        if hasRoomTone { return "Room Tone · 24-bit" }
        if hasIR { return "Impulse Response · RT60" }
        if hasVideo { return "Video" }
        return "Empty"
    }

    private static func loadAudioTracks(
        bundleURL: URL,
        audioInfo: [String: Any],
        takeInfo: [String: Any],
        primaryVideo: URL?
    ) async -> [AudioTrackRef] {
        let fm = FileManager.default
        let audioDir = bundleURL.appending(path: "audio")
        let channelMetas = (audioInfo["channels"] as? [[String: Any]] ?? [])
        var metaByFile: [String: [String: Any]] = [:]
        for m in channelMetas {
            if let f = m["file"] as? String {
                metaByFile[(f as NSString).lastPathComponent] = m
            }
        }

        var tracks: [AudioTrackRef] = []
        if BundleFile.isDirectory(audioDir), let items = try? fm.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil) {
            for u in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let ext = u.pathExtension.lowercased()
                guard ext == "wav" || ext == "caf" else { continue }
                guard BundleFile.isRegular(u, minBytes: 45) else { continue }
                let fn = u.lastPathComponent
                let stem = u.deletingPathExtension().lastPathComponent
                let (role, label): (String, String) = {
                    if stem == "front" { return ("front", "Front (Talent)") }
                    if stem == "back" { return ("back", "Back (Room)") }
                    if stem.hasPrefix("foa") { return ("foa", "FOA 4-ch (ACN/SN3D)") }
                    if stem == "stereo" { return ("stereo", "Stereo") }
                    if stem == "external" { return ("external", "External Mic") }
                    if stem == "room_tone" { return ("room_tone", "Room Tone") }
                    if stem.hasPrefix("wild_") { return ("wild", "Wild · \(stem.dropFirst(5))") }
                    if stem.hasPrefix("ir_") { return ("ir", "IR · \(stem.dropFirst(3))") }
                    return (stem, stem)
                }()
                var sr = (audioInfo["sample_rate"] as? NSNumber)?.doubleValue ?? 48_000
                var ch = role == "foa" ? 4 : (role == "stereo" ? 2 : 1)
                var bits = (audioInfo["bit_depth"] as? NSNumber)?.intValue ?? 24
                var dur = 0.0
                if let af = try? AVAudioFile(forReading: u) {
                    sr = af.fileFormat.sampleRate
                    ch = Int(af.fileFormat.channelCount)
                    let b = Int(af.fileFormat.streamDescription.pointee.mBitsPerChannel)
                    if b > 0 { bits = b }
                    if sr > 0 { dur = Double(af.length) / sr }
                }
                let m = metaByFile[fn]
                tracks.append(AudioTrackRef(
                    id: "audio/\(fn)",
                    label: label,
                    role: m?["role"] as? String ?? role,
                    url: u,
                    channels: ch,
                    sampleRate: sr,
                    bitDepth: bits,
                    durationSeconds: SafeNumber.double(dur, in: SafeNumber.secondsRange) ?? 0,
                    peakDBFS: (m?["peak_dbfs"] as? NSNumber)?.floatValue,
                    rmsDBFS: (m?["rms_dbfs"] as? NSNumber)?.floatValue,
                    lufsI: (m?["lufs_i"] as? NSNumber)?.floatValue,
                    clippedSamples: integer(m?["clipped_samples"]) ?? 0
                ))
            }
        }

        // Fallback for v1 bundles (or when WAV stems were disabled): expose embedded `.mov` audio.
        let hasMainStem = tracks.contains { ["front", "back", "stereo", "external", "foa"].contains($0.role) }
        if !hasMainStem {
            let soundURL = videoURL(takeInfo["sound_in"] as? String, in: bundleURL, minBytes: 0) ?? primaryVideo
            if let soundURL, BundleFile.isDirectory(soundURL.deletingLastPathComponent()), BundleFile.isRegular(soundURL) {
                let asset = AVURLAsset(url: soundURL)
                if let aTracks = try? await asset.loadTracks(withMediaType: .audio), !aTracks.isEmpty {
                    let dur = (try? await asset.load(.duration).seconds) ?? 0
                    let micLabels: [String] = {
                        if let list = takeInfo["microphones"] as? [String] {
                            return list.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        }
                        if let raw = takeInfo["microphones"] as? String, raw.contains(",") {
                            return raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                        }
                        return []
                    }()
                    let safeDur = SafeNumber.double(dur, in: SafeNumber.secondsRange) ?? 0
                    var embedded: [AudioTrackRef] = []
                    embedded.reserveCapacity(aTracks.count)
                    for (idx, aTrack) in aTracks.enumerated() {
                        var sr = 48_000.0
                        var ch = 1
                        var bits = 24
                        if let fd = try? await aTrack.load(.formatDescriptions).first,
                           let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                            sr = asbd.mSampleRate
                            ch = max(1, Int(asbd.mChannelsPerFrame))
                            if asbd.mBitsPerChannel > 0 { bits = Int(asbd.mBitsPerChannel) }
                        }
                        let label: String
                        if aTracks.count == 1 {
                            label = "Embedded (\(soundURL.lastPathComponent))"
                        } else if idx < micLabels.count {
                            label = "Embedded \(micLabels[idx].capitalized) (\(soundURL.lastPathComponent))"
                        } else {
                            label = "Embedded #\(idx + 1) (\(soundURL.lastPathComponent))"
                        }
                        embedded.append(AudioTrackRef(
                            id: "mov/\(soundURL.lastPathComponent)#\(idx)",
                            label: label,
                            role: "mov",
                            url: soundURL,
                            channels: ch,
                            sampleRate: sr,
                            bitDepth: bits,
                            durationSeconds: safeDur,
                            peakDBFS: nil,
                            rmsDBFS: nil,
                            lufsI: nil,
                            clippedSamples: 0
                        ))
                    }
                    tracks.insert(contentsOf: embedded, at: 0)
                }
            }
        }
        return tracks
    }

    private static func loadIRSnapshots(in audioDir: URL) -> [IRSnapshot] {
        guard let items = try? FileManager.default.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil) else { return [] }
        return items
            .filter { $0.lastPathComponent.hasPrefix("ir_") && $0.pathExtension.lowercased() == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { SafeJSON.readDecodable(IRSnapshot.self, from: $0) }
    }

    private static func loadWildTracks(in audioDir: URL) -> [WildTrackInfo] {
        let u = audioDir.appending(path: "wild_tracks.json")
        if let list = SafeJSON.readDecodable([WildTrackInfo].self, from: u) { return list }
        if let d = SafeJSON.readDictionary(from: u),
           let arr = d["tracks"] as? [[String: Any]],
           let data = try? JSONSerialization.data(withJSONObject: arr),
           let list = try? JSONDecoder().decode([WildTrackInfo].self, from: data) {
            return list
        }
        return []
    }

    private static func loadStreamStats(
        takeInfo: [String: Any],
        scanInfo: [String: Any],
        videos: [VideoStreamRef],
        depthStreams: [DepthStreamRef],
        takeDrops: [DropEvent],
        scanDrops: [DropEvent],
        legacyDroppedTotal: Int = 0
    ) -> [StreamDropStats] {
        var out: [StreamDropStats] = []
        for src in [takeInfo["stream_stats"], scanInfo["stream_stats"]] {
            if let arr = src as? [[String: Any]],
               let data = try? JSONSerialization.data(withJSONObject: arr),
               let decoded = try? JSONDecoder().decode([StreamDropStats].self, from: data) {
                for var st in decoded {
                    st.nominalFPS = SafeNumber.double(st.nominalFPS, in: SafeNumber.fpsRange) ?? 0
                    st.writtenFrames = SafeNumber.int(st.writtenFrames, in: SafeNumber.countRange) ?? 0
                    st.expectedSlots = SafeNumber.int(st.expectedSlots, in: SafeNumber.countRange) ?? 0
                    st.droppedFrames = SafeNumber.int(st.droppedFrames, in: SafeNumber.countRange) ?? 0
                    st.boundaryIgnored = SafeNumber.int(st.boundaryIgnored, in: SafeNumber.countRange) ?? 0
                    st.thermalShed = SafeNumber.int(st.thermalShed, in: SafeNumber.countRange) ?? 0
                    st.reasons = st.reasons.filter { SafeNumber.countRange.contains($0.value) }
                    out.append(st)
                }
            }
        }
        if !out.isEmpty { return out }

        // Synthesize summary stats from legacy metadata + per-part drops.csv.
        for v in videos {
            let sourceDrops = (v.id == "scan") ? scanDrops : takeDrops
            let streamDrops = sourceDrops.filter { $0.stream == v.id && $0.kind != .ignoredBoundary }
            var reasons: [String: Int] = [:]
            for d in streamDrops { reasons[d.reason] = SafeNumber.add(reasons[d.reason] ?? 0, d.gapFrames) }
            let dc = max(v.droppedCount, SafeNumber.sum(streamDrops.lazy.map(\.gapFrames)))
            out.append(StreamDropStats(
                stream: v.id, nominalFPS: v.fps,
                writtenFrames: v.frameCount, expectedSlots: SafeNumber.add(v.frameCount, dc),
                droppedFrames: dc, boundaryIgnored: 0,
                thermalShed: SafeNumber.sum(streamDrops.lazy.filter { $0.kind == .thermalShed }.map(\.gapFrames)),
                minDtMs: 0, medianDtMs: v.fps > 0 ? 1000.0 / v.fps : 0, maxDtMs: 0,
                firstTHost: 0, lastTHost: 0, reasons: reasons
            ))
        }
        for ds in depthStreams {
            let isScan = ds.id.hasPrefix("scan/")
            let key = (ds.id == "scan/room_depth") ? "scan_depth" : (ds.id as NSString).lastPathComponent
            let sourceDrops = isScan ? scanDrops : takeDrops
            let streamDrops = sourceDrops.filter {
                ($0.stream == key || (isScan && $0.stream == "room_depth")) && $0.kind != .ignoredBoundary
            }
            let dc = SafeNumber.sum(streamDrops.lazy.map(\.gapFrames))
            var reasons: [String: Int] = [:]
            for d in streamDrops { reasons[d.reason] = SafeNumber.add(reasons[d.reason] ?? 0, d.gapFrames) }
            out.append(StreamDropStats(
                stream: key, nominalFPS: 30,
                writtenFrames: ds.frameCount, expectedSlots: SafeNumber.add(ds.frameCount, dc),
                droppedFrames: dc, boundaryIgnored: 0, thermalShed: 0,
                minDtMs: 0, medianDtMs: 33.3, maxDtMs: 0,
                firstTHost: 0, lastTHost: 0, reasons: reasons
            ))
        }
        let accountedDrops = SafeNumber.sum(out.map(\.droppedFrames))
        if legacyDroppedTotal > accountedDrops {
            let rem = SafeNumber.subtract(legacyDroppedTotal, accountedDrops)
            out.append(StreamDropStats(
                stream: "take", nominalFPS: 30,
                writtenFrames: 0, expectedSlots: rem,
                droppedFrames: rem, boundaryIgnored: 0, thermalShed: 0,
                minDtMs: 0, medianDtMs: 33.3, maxDtMs: 0,
                firstTHost: 0, lastTHost: 0, reasons: ["legacy_dropped": rem]
            ))
        }
        return out
    }

    private static func resolveFirstHostTime(bundleURL: URL, streamStats: [StreamDropStats], cameras: [String: [String: Any]]) -> Double {
        let fromStats = streamStats.map(\.firstTHost).filter { $0 > 0 }.min()
        if let fromStats { return fromStats }
        let fromCams = cameras.values.compactMap { ($0["first_pts_host"] as? NSNumber)?.doubleValue }.filter { $0 > 0 }.min()
        if let fromCams { return fromCams }
        if let fh = try? BundleFile.openRegular(bundleURL.appending(path: "take/frames.csv")) {
            let d = try? fh.read(upToCount: 512)
            try? fh.close()
            if let d, let row = String(decoding: d, as: UTF8.self).split(whereSeparator: \.isNewline).dropFirst().first?.split(separator: ",", omittingEmptySubsequences: false),
               row.count > 2, let t = Double(row[2]), t.isFinite {
                return t
            }
        }
        return 0
    }

    private static func readEventsCSV(at url: URL, originHost: Double) -> [VFXMarker] {
        guard let text = BundleFile.readUTF8(url) else { return [] }
        var out: [VFXMarker] = []
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let c = line.split(separator: ",", omittingEmptySubsequences: false)
            guard c.count >= 3, let t = Double(c[0]), t.isFinite else { continue }
            let rel = originHost > 0 ? (SafeNumber.double(t - originHost, in: SafeNumber.secondsRange) ?? 0) : 0
            out.append(VFXMarker(tHost: t, relativeSeconds: rel, kind: String(c[1]), label: String(c[2])))
        }
        return out
    }

    private static func readSlateEventsCSV(at url: URL) -> [SlateEvent] {
        guard let text = BundleFile.readUTF8(url) else { return [] }
        var out: [SlateEvent] = []
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let c = line.split(separator: ",", omittingEmptySubsequences: false)
            guard c.count >= 9, let tSched = Double(c[0]), tSched.isFinite else { continue }
            out.append(SlateEvent(
                tHostScheduled: tSched,
                tHostFlashPresented: Double(c[1]),
                tHostAudioPeak: Double(c[2]),
                outputLatencyS: Double(c[3]) ?? 0,
                kind: String(c[4]),
                timecode: String(c[5]),
                scene: String(c[6]),
                shot: String(c[7]),
                take: Int(c[8]) ?? 1
            ))
        }
        return out
    }

    private static func loadSurvey(in dir: URL) -> ([SurveyPoint], Double?) {
        let j = dir.appending(path: "points.json")
        if let d = SafeJSON.readDictionary(from: j) {
            let h = (d["camera_height_m"] as? NSNumber)?.doubleValue
            if let arr = d["points"] as? [[String: Any]],
               let data = try? JSONSerialization.data(withJSONObject: arr),
               let pts = try? JSONDecoder().decode([SurveyPoint].self, from: data) {
                return (pts, h)
            }
            return ([], h)
        }
        if let pts = SafeJSON.readDecodable([SurveyPoint].self, from: j) {
            return (pts, nil)
        }
        return ([], nil)
    }

    private static func loadHealth(
        info: [String: Any],
        fresh: RecordingBundle,
        streamStats: [StreamDropStats],
        distinctness: AudioDistinctness,
        verdict: Verdict?,
        takeInfo: [String: Any],
        roomTone: RoomToneSnapshot?,
        manifest: ManifestReport
    ) -> TakeHealth {
        let storedIssues = decodeIssues(info["health_issues"])
        if let raw = info["health"] as? String, let grade = HealthGrade(rawValue: raw) {
            return TakeHealth(
                grade: grade,
                summary: fresh.healthSummary,
                issues: storedIssues,
                manifestVerified: manifest.state == .valid && manifest.checkedCount > 0 ? true : nil
            )
        }
        let shifts = (takeInfo["exposure_shifts"] as? [Any])?.count ?? 0
        let peak = (takeInfo["sound_peak"] as? NSNumber)?.floatValue
        let mainStream = fresh.mainKind == "phone front" ? "face" : fresh.mainKind == "phone back" ? "back" : "room"
        return HealthEvaluator.evaluate(HealthEvaluator.Input(
            streamStats: streamStats,
            mainStream: mainStream,
            audioExpected: fresh.hasVideo,
            audioPeakLinear: peak,
            audioClippedSamples: 0,
            audioDistinctness: distinctness,
            exposureShiftCount: shifts,
            verdict: verdict,
            thermalShedStreams: takeInfo["cooled"] as? [String] ?? [],
            roomToneSpikes: roomTone?.spikes.count ?? 0,
            recovered: fresh.recovered,
            unfinished: fresh.unfinished,
            manifestState: nil
        ))
    }

    private static func parseDate(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }
}

// MARK: - Browse Files & Export Availability

extension BundleLibrary {
    /// Every file in a recording with a plain name, grouped for Browse Files. Empty groups are left out.
    static func fileGroups(for bundle: RecordingBundle) async -> [BundleFileGroup] {
        await Task.detached(priority: .userInitiated) {
            let root = bundle.url
            var files = (try? ManifestEngine.eligibleFiles(in: root)) ?? []
            let manifestURL = root.appending(path: ManifestEngine.filename)
            if let size = fileSize(manifestURL) {
                files.append((relPath: ManifestEngine.filename, url: manifestURL, size: size))
            }
            var byKind: [BundleFileGroup.Kind: [BundleFileItem]] = [:]
            for file in files {
                byKind[BundleFileGroup.Kind(relPath: file.relPath), default: []].append(BundleFileItem(
                    relPath: file.relPath,
                    url: file.url,
                    sizeBytes: file.size ?? 0,
                    title: plainFileName(file.relPath)
                ))
            }
            return BundleFileGroup.Kind.allCases.compactMap { kind in
                guard let items = byKind[kind], !items.isEmpty else { return nil }
                return BundleFileGroup(kind: kind, items: items.sorted {
                    $0.relPath.localizedStandardCompare($1.relPath) == .orderedAscending
                })
            }
        }.value
    }

    /// Works out what a recording can really export. Reads file headers and the ends of tables, never whole meshes.
    static func exportAvailability(for bundle: RecordingBundle) async -> ExportAvailability {
        await Task.detached(priority: .userInitiated) {
            let root = bundle.url
            var out = ExportAvailability()

            let files = (try? ManifestEngine.eligibleFiles(in: root)) ?? []
            out.totalBytes = Int64(SafeNumber.sum(files.lazy.map { Int(clamping: $0.size ?? 0) }))
            if out.totalBytes == 0 { out.totalBytes = bundle.sizeBytes }

            let video = bundle.primaryVideoURL.flatMap { has($0, minBytes: 256) ? $0 : nil }
            out.hasVideo = video != nil
            out.isHDRVideo = video != nil && [.hlgBT2020, .pqBT2020].contains(bundle.primaryColorSpace)

            let takeTracked = has(root.appending(path: "take/back.mov"), minBytes: 256)
                && hasPoseRows(root.appending(path: "take/path.csv"))
            let scanPoses = hasPoseRows(root.appending(path: "scan/path.csv"))
            let scanTracked = scanPoses && has(root.appending(path: "scan/room.mov"), minBytes: 256)
            if let video {
                let role = video.deletingPathExtension().lastPathComponent
                let part = video.deletingLastPathComponent().lastPathComponent
                if (part == "take" && role == "back" && takeTracked) || (part == "scan" && scanTracked) {
                    out.cameraTrack = .position
                } else if part == "take", attitudeCovers(role: role, in: root) {
                    out.cameraTrack = .rotationOnly
                }
            }

            out.hasMesh = hasMeshFaces(in: root)
            out.canExportUSDZ = out.hasMesh || usdzCandidates.contains { has(root.appending(path: $0)) }
            out.canExportCOLMAP = takeTracked || scanTracked || hasPosedKeyframes(in: root, scanPoses: scanPoses)

            if measuredPlan(in: root) != nil {
                out.floorPlan = .measured
            } else if out.hasMesh {
                out.floorPlan = .slice
            }

            out.hasAudio = hasStem(in: root.appending(path: "audio"))
            out.hasFaceCapture = faceCSV(in: root) != nil
            out.hasEXR = ["hdri/env.exr", "hdri/probe.exr"].contains { has(root.appending(path: $0)) }
            out.hasRadiance = ["hdri/env.hdr", "hdri/probe.hdr"].contains { has(root.appending(path: $0)) }
            out.hasLocationData = LocationScrubber.hasLocation(in: root)
            return out
        }.value
    }

    /// Ready-made models, best first, for recordings without a mesh of their own.
    static let usdzCandidates = [
        "scan/object/object.usdz",
        "scan/roomplan/room.usdz",
        "scan/roomplan/room_parametric.usdz",
        "scan/room.usdz",
    ]

    /// The Room scan's plan, only when it has walls.
    static func measuredPlan(in root: URL) -> FloorPlanExporter.Plan? {
        for rel in ["scan/roomplan/room.json", "scan/room.json"] {
            let url = root.appending(path: rel)
            guard has(url), let plan = try? FloorPlanExporter.plan(roomJSON: url), !plan.walls.isEmpty else { continue }
            return plan
        }
        return nil
    }

    /// The face capture table, only when it has at least one row.
    static func faceCSV(in root: URL) -> URL? {
        ["scan/face/face.csv", "scan/face.csv"]
            .map { root.appending(path: $0) }
            .first { !tableRows(at: $0, fromEnd: false).isEmpty }
    }

    /// Frame rate of a face capture, measured from its own timestamps.
    static func faceFPS(of url: URL) -> Double {
        let times = tableRows(at: url, fromEnd: false).compactMap { row in
            row.count > 1 ? Double(row[1]) : nil
        }
        let steps = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0.0005 && $0.isFinite }.sorted()
        guard !steps.isEmpty else { return 60 }
        let measured = 1.0 / steps[steps.count / 2]
        return [24.0, 25, 30, 50, 60].min { abs($0 - measured) < abs($1 - measured) } ?? 60
    }

    // MARK: File checks

    private static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    private static func has(_ url: URL, minBytes: Int64 = 1) -> Bool {
        (fileSize(url) ?? 0) >= minBytes
    }

    /// Complete data rows from the first or last 64 KB of a CSV, without its header.
    private static func tableRows(at url: URL, fromEnd: Bool) -> [[Substring]] {
        let window: UInt64 = 65_536
        guard let size = fileSize(url), size > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let start = fromEnd && UInt64(size) > window ? UInt64(size) - window : 0
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(window)) else { return [] }
        var lines = String(decoding: data, as: UTF8.self)
            .split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // The first line is the header, or a row cut in half; the last may be cut in half too.
        if !lines.isEmpty { lines.removeFirst() }
        if start + UInt64(data.count) < UInt64(size), !lines.isEmpty { lines.removeLast() }
        return lines.filter { !$0.isEmpty }.map { $0.split(separator: ",", omittingEmptySubsequences: false) }
    }

    /// The same 28 columns PathCSVReader needs.
    private static func hasPoseRows(_ url: URL) -> Bool {
        tableRows(at: url, fromEnd: false).contains { row in
            row.count >= 28 && row[1...21].allSatisfy { Double($0.trimmingCharacters(in: .whitespaces))?.isFinite == true }
        }
    }

    /// True when the motion log spans every frame of the take's video, so its rotation can stand in for tracking.
    private static func attitudeCovers(role: String, in root: URL) -> Bool {
        let motion = root.appending(path: "attitude.csv")
        let frames = root.appending(path: "take/frames.csv")
        func motionTime(_ row: [Substring]) -> Double? { row.count >= 5 ? Double(row[0]) : nil }
        func frameTime(_ row: [Substring]) -> Double? { row.count > 2 && row[0] == role ? Double(row[2]) : nil }
        guard let motionStart = tableRows(at: motion, fromEnd: false).lazy.compactMap(motionTime).first,
              let motionEnd = tableRows(at: motion, fromEnd: true).last(where: { motionTime($0) != nil }).flatMap(motionTime),
              let firstFrame = tableRows(at: frames, fromEnd: false).lazy.compactMap(frameTime).first,
              let lastFrame = tableRows(at: frames, fromEnd: true).last(where: { frameTime($0) != nil }).flatMap(frameTime)
        else { return false }
        let info = SafeJSON.readDictionary(from: root.appending(path: "take/info.json"))
        let shift = (info?["camera_clock_shift"] as? [NSNumber])?.first?.doubleValue ?? 0
        let slack = 0.25
        return motionStart <= firstFrame + shift + slack && motionEnd >= lastFrame + shift - slack
    }

    /// Checks the same files as loadMesh, in the same order: the first one with vertices decides.
    private static func hasMeshFaces(in root: URL) -> Bool {
        let ply = root.appending(path: "scan/room_colored.ply")
        if let handle = try? FileHandle(forReadingFrom: ply) {
            let head = (try? handle.read(upToCount: 4096)) ?? Data()
            try? handle.close()
            var counts: [Substring: Int] = [:]
            for line in String(decoding: head, as: UTF8.self).split(whereSeparator: \.isNewline) {
                if line == "end_header" { break }
                let words = line.split(separator: " ")
                if words.count == 3, words[0] == "element" { counts[words[1]] = Int(words[2]) }
            }
            if counts["vertex", default: 0] > 0 { return counts["face", default: 0] > 0 }
        }
        for rel in ["scan/room.obj", "take/room.obj"] {
            guard let data = try? Data(contentsOf: root.appending(path: rel), options: .mappedIfSafe) else { continue }
            guard data.starts(with: Data("v ".utf8)) || data.range(of: Data("\nv ".utf8)) != nil else { continue }
            return data.range(of: Data("\nf ".utf8)) != nil
        }
        return false
    }

    private static func hasPosedKeyframes(in root: URL, scanPoses: Bool) -> Bool {
        let dir = root.appending(path: "scan/keyframes", directoryHint: .isDirectory)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let images = Set(names.filter { ["jpg", "jpeg", "png"].contains(($0 as NSString).pathExtension.lowercased()) })
        guard !images.isEmpty else { return false }
        if scanPoses { return true }
        let info = SafeJSON.readDictionary(from: dir.appending(path: "keyframes.json"))
        let rows = (info?["keyframes"] as? [[String: Any]]) ?? (info?["frames"] as? [[String: Any]]) ?? []
        return rows.contains { row in
            guard let name = ["file", "filename", "name", "path"].lazy.compactMap({ row[$0] as? String }).first,
                  images.contains((name as NSString).lastPathComponent) else { return false }
            return ["transform_c2w", "transform", "transform_matrix", "pose"].contains { row[$0] is [Any] }
        }
    }

    private static func hasStem(in dir: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.contains { name in
            ["wav", "caf"].contains((name as NSString).pathExtension.lowercased())
                && has(dir.appending(path: name), minBytes: 45)
        }
    }

    // MARK: Plain file names

    private static let plainNames: [String: String] = [
        "slate/script.json": "Script snapshot",
        "take/face.mov": "Front camera",
        "take/back.mov": "Back camera",
        "take/room.mov": "Room camera",
        "scan/room.mov": "Scan video",
        "take/face_depth.bin": "Front depth",
        "take/face_depth.csv": "Front depth times",
        "take/face_depth_camera.json": "Front depth lens",
        "take/room_depth.bin": "Room depth",
        "take/room_depth.csv": "Room depth times",
        "take/room_depth_camera.json": "Room depth lens",
        "take/room_depth_confidence.bin": "Room depth confidence",
        "take/room_depth_confidence.csv": "Room depth confidence times",
        "take/room_disparity.bin": "Rear disparity (relative)",
        "take/room_disparity.csv": "Rear disparity times",
        "take/room_disparity_camera.json": "Rear disparity lens",
        "take/feature_points.ply": "Feature points",
        "take/planes.json": "Planes",
        "scan/feature_points.ply": "Feature points",
        "scan/planes.json": "Planes",
        "scan/room_depth.bin": "Scan depth",
        "scan/room_depth.csv": "Scan depth times",
        "scan/room_depth_camera.json": "Scan depth lens",
        "scan/room_depth_confidence.bin": "Scan depth confidence",
        "scan/room_depth_confidence.csv": "Scan depth confidence times",
        "scan/room.obj": "3D scan",
        "take/room.obj": "3D scan from the take",
        "scan/room_colored.ply": "3D scan in color",
        "scan/room.glb": "3D scan (GLB)",
        "scan/room.usdz": "3D scan (USDZ)",
        "scan/world.arexperience": "Saved tracking map",
        "scan/roomplan/room.usdz": "Room model",
        "scan/roomplan/room_parametric.usdz": "Room model, simple shapes",
        "scan/roomplan/room.json": "Room measurements",
        "scan/object/object.usdz": "Object model",
        "scan/face/neutral.obj": "Neutral face",
        "scan/face/face.csv": "Face expressions",
        "scan/face.csv": "Face expressions",
        "scan/face/face_vertices.f32": "Face shape for each frame",
        "scan/face_vertices.f32": "Face shape for each frame",
        "scan/face/face_topology.json": "Face shape layout",
        "scan/face_topology.json": "Face shape layout",
        "scan/keyframes/keyframes.json": "Scan photo positions",
        "scan/lighting.csv": "Light readings",
        "hdri/env.exr": "Light map (EXR)",
        "hdri/env.hdr": "Light map (HDR)",
        "hdri/env_preview.png": "Light map preview",
        "hdri/probe.exr": "Quick light map (EXR)",
        "hdri/probe.hdr": "Quick light map (HDR)",
        "hdri/probe_preview.png": "Quick light map preview",
        "hdri/coverage.json": "Light map coverage",
        "hdri/sh_lighting.json": "Light summary",
        "audio/front.wav": "Front microphone",
        "audio/back.wav": "Back microphone",
        "audio/stereo.wav": "Stereo sound",
        "audio/external.wav": "External microphone",
        "audio/room_tone.wav": "Room tone",
        "audio/room_tone.json": "Room tone details",
        "audio/info.json": "Sound details",
        "audio/wild_tracks.json": "Wild track list",
        "take/path.csv": "Camera movement",
        "scan/path.csv": "Scan movement",
        "attitude.csv": "Phone rotation",
        "imu.csv": "Motion sensors",
        "height.csv": "Height changes",
        "sensors/attitude_heading.csv": "Compass and location",
        "sensors/altitude_abs.csv": "Altitude",
        "sensors/telemetry.csv": "Phone temperature and storage",
        "survey/points.csv": "Measured points",
        "survey/points.json": "Measured points and height",
        "take/frames.csv": "Frame times",
        "take/frames_v2.csv": "Frame times and exposure",
        "take/drops.csv": "Missed frames",
        "scan/drops.csv": "Missed scan frames",
        "take/ride.csv": "Practical light timing",
        "take/practical_light.json": "Practical light settings",
        "take/info.json": "Take details",
        "scan/info.json": "Scan details",
        "info.json": "Recording details",
        "events.csv": "Markers",
        "journal.jsonl": "Recording log",
        "clock_sync.json": "Clock sync",
        "lenses.json": "Lens data",
        "slate/slate.json": "Slate",
        "slate/events.csv": "Slate claps",
        "metadata/acam.json": "Main camera notes",
        "metadata/sun.json": "Sun position",
        "metadata/flicker.json": "Flicker check",
        "metadata/calibration_v2.json": "Lens calibration",
        ManifestEngine.filename: "Checksums",
    ]

    /// "Front camera" for take/face.mov. Numbered files keep their number; anything unknown keeps its file name.
    private static func plainFileName(_ relPath: String) -> String {
        if let known = plainNames[relPath] { return known }
        let fileName = (relPath as NSString).lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension
        let isDetails = (fileName as NSString).pathExtension.lowercased() == "json"
        let numbered: [(folder: String, prefix: String, name: String)] = [
            ("plates/", "clean_plate_", "Clean plate"),
            ("plates/", "chart_", "Color chart"),
            ("audio/", "ir_", "Room echo"),
            ("audio/", "wild_", "Wild track"),
            ("audio/", "foa", "Surround sound"),
        ]
        for rule in numbered where relPath.hasPrefix(rule.folder) && stem.hasPrefix(rule.prefix) {
            let digits = stem.dropFirst(rule.prefix.count).split(separator: "_").last.flatMap { Int($0) }
            return rule.name + (digits.map { " \($0)" } ?? "") + (isDetails ? " details" : "")
        }
        return fileName
    }
}
