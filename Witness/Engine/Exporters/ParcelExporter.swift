import Foundation
import AVFoundation
import CoreGraphics
import simd

/// Errors thrown by `ParcelExporter`.
enum ParcelExportError: Error, LocalizedError, Equatable {
    case missingVideo(String)
    case missingDirectory(String)
    case noAudioStems
    case zipFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingVideo(let name): "Developed video file not found: \(name)."
        case .missingDirectory(let path): "Directory to zip does not exist: \(path)."
        case .noAudioStems: "This recording contains no audio stems to export."
        case .zipFailed(let msg): "Failed to create zip archive: \(msg)"
        }
    }
}

/// Upgraded v2 VFX Pack (`.zip`) and Audio Stems (`.zip`) exporter.
/// Fixes v1's hardcoded 30 fps and ignored `fy` across USD, After Effects, Blender 4/5, and `camera_track.json`.
enum ParcelExporter {
    /// Upright camera sample after rotating raw sensor axes/intrinsics by `turn` (0/90/180/270 CW).
    struct UprightEye: Equatable, Sendable {
        let frame: Int
        let tHost: Double
        let tSec: Double
        let right: SIMD3<Float>
        let up: SIMD3<Float>
        let back: SIMD3<Float>
        let position: SIMD3<Float>
        let fx: Double
        let fy: Double
        let cx: Double
        let cy: Double
        let rawFx: Double
        let rawFy: Double
        let rawCx: Double
        let rawCy: Double
        let tracking: Int
    }

    // MARK: - VFX Pack

    static func exportVFXPack(
        bundle: RecordingBundle,
        detail: RecordingDetail,
        mesh: MeshData,
        developedVideoURL: URL,
        outputDir: URL,
        sourceVideoURL: URL? = nil,
        includeLocation: Bool = false,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        guard fm.fileExists(atPath: developedVideoURL.path) else {
            throw ParcelExportError.missingVideo(developedVideoURL.lastPathComponent)
        }
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let stem = bundle.url.deletingPathExtension().lastPathComponent
        let name = "Witness \(stem)"
        let stageRoot = outputDir.appending(path: ".witness-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        let box = stageRoot.appending(path: name, directoryHint: .isDirectory)
        let zipURL = outputDir.appending(path: "\(name).zip")
        try fm.createDirectory(at: box, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageRoot) }

        progress(0.08, "Copying video")
        let ext = developedVideoURL.pathExtension.isEmpty ? "mp4" : developedVideoURL.pathExtension
        let filmName = "video.\(ext)"
        try fm.copyItem(at: developedVideoURL, to: box.appending(path: filmName))

        // Copy HDRI environment map if present so import_blender.py can wire up the world shader.
        var hdriFilename: String?
        let hdriCandidates: [URL?] = [
            bundle.url.appending(path: "hdri/env.exr"),
            bundle.url.appending(path: "hdri/env.hdr"),
            bundle.url.appending(path: "hdri/probe.exr"),
            bundle.url.appending(path: "hdri/probe.hdr"),
            detail.hdriEXRURL,
            detail.hdriHDRURL,
        ]
        if let srcHDRI = hdriCandidates.compactMap({ $0 }).first(where: { fm.fileExists(atPath: $0.path) }) {
            let dstName = "env.\(srcHDRI.pathExtension.lowercased())"
            if (try? fm.copyItem(at: srcHDRI, to: box.appending(path: dstName))) != nil {
                hdriFilename = dstName
            }
        }

        progress(0.22, "Inspecting video & camera track")
        let takePathURL = bundle.url.appending(path: "take/path.csv")
        let scanPathURL = bundle.url.appending(path: "scan/path.csv")
        let resolvedSourcePath = (sourceVideoURL ?? bundle.primaryVideoURL)?.standardizedFileURL.resolvingSymlinksInPath().path
        let scanVideoPath = bundle.url.appending(path: "scan/room.mov").standardizedFileURL.resolvingSymlinksInPath().path
        let takeBackPath = bundle.url.appending(path: "take/back.mov").standardizedFileURL.resolvingSymlinksInPath().path
        let matchedVideoRef = resolvedSourcePath.flatMap { src in
            detail.videos.first(where: { $0.url.standardizedFileURL.resolvingSymlinksInPath().path == src })
        }
        let isScanVideo = (resolvedSourcePath == scanVideoPath) || (matchedVideoRef?.id == "scan")
        let isTakeBackVideo = (resolvedSourcePath == takeBackPath) || (matchedVideoRef?.id == "back")

        let rawPoses: [CameraPoseSample]
        let posesFromScan: Bool
        if isScanVideo {
            rawPoses = fm.fileExists(atPath: scanPathURL.path) ? PathCSVReader.read(from: scanPathURL) : []
            posesFromScan = true
        } else if isTakeBackVideo {
            rawPoses = fm.fileExists(atPath: takePathURL.path) ? PathCSVReader.read(from: takePathURL) : []
            posesFromScan = false
        } else if resolvedSourcePath == nil {
            if fm.fileExists(atPath: takePathURL.path) {
                rawPoses = PathCSVReader.read(from: takePathURL)
                posesFromScan = false
            } else if fm.fileExists(atPath: scanPathURL.path), !fm.fileExists(atPath: takeBackPath) {
                rawPoses = PathCSVReader.read(from: scanPathURL)
                posesFromScan = true
            } else {
                rawPoses = []
                posesFromScan = false
            }
        } else {
            // Untracked or front-camera video: never pair with back/scan camera poses.
            rawPoses = []
            posesFromScan = false
        }

        let preferredVideoID = posesFromScan ? "scan" : "back"
        let rawVideoRef = matchedVideoRef
            ?? detail.videos.first(where: { $0.id == preferredVideoID })
            ?? detail.videos.first(where: \.isMain)
            ?? detail.videos.first
        let rawVideoURL = sourceVideoURL ?? rawVideoRef?.url ?? bundle.primaryVideoURL

        func validSize(_ size: CGSize) -> Bool {
            (1...65_536).contains(size.width) && (1...65_536).contains(size.height)
        }
        var trackSize: CGSize?
        var trackTurn: Int?
        var trackFPS: Double?
        if let rawVideoURL, fm.fileExists(atPath: rawVideoURL.path),
           let vTrack = try? await AVURLAsset(url: rawVideoURL).loadTracks(withMediaType: .video).first,
           let (sz, tf, rate) = try? await vTrack.load(.naturalSize, .preferredTransform, .nominalFrameRate) {
            if validSize(sz) { trackSize = sz }
            trackTurn = SafeNumber.int(Double(atan2(tf.b, tf.a) * 180.0 / .pi)).map(normalizeTurn)
            trackFPS = SafeNumber.double(Double(rate), in: SafeNumber.fpsRange)
        }

        var devSize: CGSize?
        var devFPS: Double?
        if let dTrack = try? await AVURLAsset(url: developedVideoURL).loadTracks(withMediaType: .video).first,
           let (sz, rate) = try? await dTrack.load(.naturalSize, .nominalFrameRate) {
            if validSize(sz) { devSize = sz }
            devFPS = SafeNumber.double(Double(rate), in: SafeNumber.fpsRange)
        }

        let rawWidth: Double
        let rawHeight: Double
        if let ts = trackSize {
            rawWidth = Double(ts.width)
            rawHeight = Double(ts.height)
        } else if let ref = rawVideoRef, SafeNumber.pixelRange.contains(ref.width), SafeNumber.pixelRange.contains(ref.height) {
            rawWidth = Double(ref.width)
            rawHeight = Double(ref.height)
        } else if validSize(mesh.imageSize) {
            rawWidth = Double(mesh.imageSize.width)
            rawHeight = Double(mesh.imageSize.height)
        } else if let first = rawPoses.first, first.cx > 1, first.cy > 1, first.cx <= 32_768, first.cy <= 32_768 {
            rawWidth = Double(first.cx * 2)
            rawHeight = Double(first.cy * 2)
        } else if let ds = devSize {
            rawWidth = Double(ds.width)
            rawHeight = Double(ds.height)
        } else {
            rawWidth = 1920
            rawHeight = 1080
        }

        let turn = normalizeTurn(
            trackTurn
                ?? rawVideoRef?.rotationInFile
                ?? rawVideoRef?.rotation
                ?? mesh.videoRotationInFile
        )

        let statsFPS = detail.streamStats.first(where: { $0.stream == preferredVideoID || $0.stream == "back" || $0.stream == "room" })?.nominalFPS
        let fps = resolveFPS(
            detailFPS: rawVideoRef?.fps,
            trackFPS: trackFPS ?? devFPS,
            statsFPS: statsFPS,
            poses: rawPoses
        )

        // Settle scene so floor lies at Y = 0 and the first camera sits above (0, 0, 0).
        let surveySource = !detail.surveyPoints.isEmpty ? detail.surveyPoints : mesh.surveyPoints
        let exportMesh: MeshData = {
            if !posesFromScan && !detail.scanSharesSpace {
                let hasScanMesh = fm.fileExists(atPath: bundle.url.appending(path: "scan/room_colored.ply").path)
                    || fm.fileExists(atPath: bundle.url.appending(path: "scan/room.obj").path)
                if hasScanMesh {
                    let takeOBJ = bundle.url.appending(path: "take/room.obj")
                    if fm.fileExists(atPath: takeOBJ.path),
                       let loaded = try? OBJExporter.read(from: takeOBJ),
                       !loaded.vertices.isEmpty {
                        return loaded
                    }
                    return MeshData()
                }
            }
            return mesh
        }()
        let (settledMesh, settledPoses, settledSurvey, originOffset) = settle(
            mesh: exportMesh,
            poses: rawPoses,
            surveyPoints: surveySource,
            cameraHeightM: detail.cameraHeightM
        )

        let eyes = makeUprightEyes(
            poses: settledPoses,
            rawWidth: rawWidth,
            rawHeight: rawHeight,
            turn: turn,
            fps: fps
        )

        let isSideways = (turn % 180) != 0
        let uprightW = isSideways ? rawHeight : rawWidth
        let uprightH = isSideways ? rawWidth : rawHeight

        try Task.checkCancellation()
        progress(0.42, "Writing USD & scene scripts")

        if !eyes.isEmpty || !settledMesh.vertices.isEmpty {
            let usda = makeUSDA(
                mesh: settledMesh,
                eyes: eyes,
                name: name,
                rawWidth: rawWidth,
                rawHeight: rawHeight,
                turn: turn,
                fps: fps
            )
            try usda.write(to: box.appending(path: "camera and room.usda"), options: .atomic)
        }

        if !eyes.isEmpty {
            let jsx = makeAfterEffectsJSX(
                eyes: eyes,
                surveyPoints: settledSurvey,
                floorY: 0,
                name: name,
                videoFilename: filmName,
                rawWidth: rawWidth,
                rawHeight: rawHeight,
                turn: turn,
                fps: fps
            )
            try jsx.write(to: box.appending(path: "After Effects.jsx"), options: .atomic)
        }

        let blenderPy = makeBlenderScript(
            videoFilename: filmName,
            usdFilename: "camera and room.usda",
            trackFilename: "camera_track.json",
            hdriFilename: hdriFilename
        )
        try blenderPy.write(to: box.appending(path: "import_blender.py"), options: .atomic)

        progress(0.65, "Writing camera_track.json")
        let trackJSON = makeCameraTrackJSON(
            name: name,
            videoFilename: filmName,
            hdriFilename: hdriFilename,
            eyes: eyes,
            rawWidth: rawWidth,
            rawHeight: rawHeight,
            turn: turn,
            fps: fps,
            originOffset: originOffset,
            rawSurvey: surveySource,
            settledSurvey: settledSurvey,
            detail: detail,
            cameraMode: eyes.isEmpty ? "none" : "6dof",
            includeLocation: includeLocation
        )
        try SafeJSON.writeThrowing(trackJSON, to: box.appending(path: "camera_track.json"), pretty: true)

        let readme = makeReadme(
            videoFilename: filmName,
            fps: fps,
            width: Int(uprightW.rounded()),
            height: Int(uprightH.rounded()),
            hasCamera: !eyes.isEmpty,
            hasMesh: !settledMesh.vertices.isEmpty,
            hdriFilename: hdriFilename
        )
        try Data(readme.utf8).write(to: box.appending(path: "How to open.txt"), options: .atomic)

        try Task.checkCancellation()
        progress(0.80, "Compressing VFX Pack")
        let out = try await zipDirectory(box, to: zipURL) { progress(0.80 + 0.19 * $0, "Compressing VFX Pack") }
        progress(1.0, "Done")
        return out
    }

    // MARK: - Audio Stems

    /// Packs all `audio/*.wav`, `audio/*.caf`, and `audio/*.json` (plus `slate/events.csv` if present) into a `.zip`.
    static func exportAudioStems(
        bundle: RecordingBundle,
        detail: RecordingDetail,
        outputDir: URL,
        progress: @escaping @Sendable (Double, String) -> Void
    ) async throws -> URL {
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let stem = bundle.url.deletingPathExtension().lastPathComponent
        let name = "Witness \(stem) Audio"
        let stageRoot = outputDir.appending(path: ".witness-stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        let box = stageRoot.appending(path: name, directoryHint: .isDirectory)
        let zipURL = outputDir.appending(path: "\(name).zip")
        try fm.createDirectory(at: box, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stageRoot) }

        progress(0.10, "Collecting audio stems")
        let allowedExt: Set<String> = ["wav", "caf", "json"]
        let audioDir = bundle.url.appending(path: "audio", directoryHint: .isDirectory)
        var toCopy: [(src: URL, rel: String)] = []
        var seenPaths: Set<String> = []

        if let items = try? fm.contentsOfDirectory(
            at: audioDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) {
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let fname = item.lastPathComponent
                if fname.hasSuffix(".part") || fname == ".DS_Store" { continue }
                guard allowedExt.contains(item.pathExtension.lowercased()),
                      let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      vals.isSymbolicLink != true,
                      vals.isRegularFile == true else { continue }
                let canonical = item.standardizedFileURL.resolvingSymlinksInPath().path
                if seenPaths.insert(canonical).inserted {
                    toCopy.append((item, "audio/\(fname)"))
                }
            }
        }

        // Also include any standalone wav/caf referenced in detail.audioTracks not already collected.
        for track in detail.audioTracks {
            let ext = track.url.pathExtension.lowercased()
            guard ext == "wav" || ext == "caf",
                  let vals = try? track.url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true else { continue }
            let canonical = track.url.standardizedFileURL.resolvingSymlinksInPath().path
            if seenPaths.insert(canonical).inserted {
                let dstRel = "audio/\(track.url.lastPathComponent)"
                if !toCopy.contains(where: { $0.rel == dstRel }) {
                    toCopy.append((track.url, dstRel))
                }
            }
        }

        let audioExt: Set<String> = ["wav", "caf"]
        guard toCopy.contains(where: { audioExt.contains($0.src.pathExtension.lowercased()) }) else {
            throw ParcelExportError.noAudioStems
        }

        let slateEvents = bundle.url.appending(path: "slate/events.csv")
        if let vals = try? slateEvents.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
           vals.isSymbolicLink != true,
           vals.isRegularFile == true {
            toCopy.append((slateEvents, "slate/events.csv"))
        }

        for (idx, entry) in toCopy.enumerated() {
            try Task.checkCancellation()
            let dst = box.appending(path: entry.rel)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: entry.src, to: dst)
            let frac = 0.15 + 0.55 * Double(idx + 1) / Double(toCopy.count)
            progress(frac, "Copying \(entry.src.lastPathComponent)")
        }

        progress(0.75, "Compressing audio stems")
        let out = try await zipDirectory(box, to: zipURL) { progress(0.75 + 0.24 * $0, "Compressing audio stems") }
        progress(1.0, "Done")
        return out
    }

    // MARK: - Zip Helper

    /// Streams `dir` into `zipURL` with `ZipArchiveWriter`, keeping `dir`'s own name as the top folder.
    static func zipDirectory(
        _ dir: URL,
        to zipURL: URL,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
            throw ParcelExportError.missingDirectory(dir.path)
        }
        let entries = try ManifestEngine.eligibleFiles(in: dir).map {
            ZipArchiveWriter.Entry(path: "\(dir.lastPathComponent)/\($0.relPath)", source: .file($0.url))
        }
        return try await ZipArchiveWriter.write(entries, to: zipURL, progress: progress)
    }

    // MARK: - FPS & Upright Camera Math

    static func resolveFPS(
        detailFPS: Double?,
        trackFPS: Double?,
        statsFPS: Double? = nil,
        poses: [CameraPoseSample]
    ) -> Double {
        for candidate in [detailFPS, trackFPS, statsFPS] {
            if let v = candidate, v.isFinite, v >= 1.0, v <= 1000.0 {
                return v
            }
        }
        if poses.count >= 2 {
            var dts: [Double] = []
            dts.reserveCapacity(poses.count - 1)
            for i in 1..<poses.count {
                let dt = poses[i].tHost - poses[i - 1].tHost
                if dt.isFinite && dt > 0.0005 && dt < 2.0 {
                    dts.append(dt)
                }
            }
            if !dts.isEmpty {
                dts.sort()
                let med = dts[dts.count / 2]
                let est = 1.0 / med
                let standards: [Double] = [23.976, 24, 25, 29.97, 30, 48, 50, 59.94, 60, 100, 119.88, 120, 240]
                if let snap = standards.min(by: { abs(est - $0) < abs(est - $1) }),
                   abs(est - snap) / snap < 0.005 {
                    return snap
                }
                if est.isFinite && est >= 1.0 && est <= 1000.0 {
                    return est
                }
            }
        }
        return 30.0
    }

    /// Converts a floating-point FPS into Blender's `(fps: Int, fps_base: Double)` pair (exact NTSC `1.001`).
    static func blenderFrameRate(for fps: Double) -> (fps: Int, fpsBase: Double) {
        let clean = resolveFPS(detailFPS: fps, trackFPS: nil, poses: [])
        let ntsc: [(target: Double, num: Int)] = [
            (24000.0 / 1001.0, 24),
            (30000.0 / 1001.0, 30),
            (60000.0 / 1001.0, 60),
            (120000.0 / 1001.0, 120),
        ]
        for (target, num) in ntsc where abs(clean - target) < 0.015 {
            return (num, 1.001)
        }
        let rounded = max(1, Int(clean.rounded()))
        if abs(clean - Double(rounded)) < 0.001 {
            return (rounded, 1.0)
        }
        return (rounded, Double(rounded) / clean)
    }

    static func makeUprightEyes(
        poses: [CameraPoseSample],
        rawWidth: Double,
        rawHeight: Double,
        turn: Int,
        fps: Double
    ) -> [UprightEye] {
        guard let first = poses.first else { return [] }
        let t0 = first.tHost
        let normTurn = normalizeTurn(turn)
        let safeFPS = SafeNumber.double(fps, in: SafeNumber.fpsRange) ?? 30.0
        let fallbackF = max(rawWidth, rawHeight, 1.0)
        var lastFrame = 0
        var out: [UprightEye] = []
        out.reserveCapacity(poses.count)

        for sample in poses {
            let rawDt = sample.tHost - t0
            guard rawDt.isFinite, rawDt < 1e7 else { continue }
            let dt = max(0.0, rawDt)
            guard let offset = SafeNumber.int(dt * safeFPS, in: SafeNumber.countRange) else { continue }
            let frame = offset + 1
            guard frame > lastFrame else { continue }
            lastFrame = frame

            let c0 = sample.transform.columns.0
            let c1 = sample.transform.columns.1
            let c2 = sample.transform.columns.2
            let c3 = sample.transform.columns.3
            let r = SIMD3<Float>(SafeJSON.finite(c0.x, fallback: 1), SafeJSON.finite(c0.y), SafeJSON.finite(c0.z))
            let u = SIMD3<Float>(SafeJSON.finite(c1.x), SafeJSON.finite(c1.y, fallback: 1), SafeJSON.finite(c1.z))
            let b = SIMD3<Float>(SafeJSON.finite(c2.x), SafeJSON.finite(c2.y), SafeJSON.finite(c2.z, fallback: 1))
            let pos = SIMD3<Float>(SafeJSON.finite(c3.x), SafeJSON.finite(c3.y), SafeJSON.finite(c3.z))

            let rfx = (sample.fx.isFinite && sample.fx > 1) ? Double(sample.fx) : fallbackF
            let rfy = (sample.fy.isFinite && sample.fy > 1) ? Double(sample.fy) : rfx
            let rcx = (sample.cx.isFinite && sample.cx > 0) ? Double(sample.cx) : rawWidth * 0.5
            let rcy = (sample.cy.isFinite && sample.cy > 0) ? Double(sample.cy) : rawHeight * 0.5

            let right: SIMD3<Float>
            let up: SIMD3<Float>
            let fx: Double
            let fy: Double
            let cx: Double
            let cy: Double

            switch normTurn {
            case 90:
                right = u; up = -r
                fx = rfy; fy = rfx
                cx = rawHeight - rcy; cy = rcx
            case 180:
                right = -r; up = -u
                fx = rfx; fy = rfy
                cx = rawWidth - rcx; cy = rawHeight - rcy
            case 270:
                right = -u; up = r
                fx = rfy; fy = rfx
                cx = rcy; cy = rawWidth - rcx
            default:
                right = r; up = u
                fx = rfx; fy = rfy
                cx = rcx; cy = rcy
            }

            out.append(UprightEye(
                frame: frame,
                tHost: sample.tHost,
                tSec: Double(frame - 1) / safeFPS,
                right: right,
                up: up,
                back: b,
                position: pos,
                fx: fx,
                fy: fy,
                cx: cx,
                cy: cy,
                rawFx: rfx,
                rawFy: rfy,
                rawCx: rcx,
                rawCy: rcy,
                tracking: sample.tracking
            ))
        }
        return out
    }

    // MARK: - USD (`.usda`)

    /// Builds `camera and room.usda` in metres, Y-up, with actual `fps`, upright camera,
    /// exact `fx`/`fy` horizontal & vertical apertures, room mesh, and optional linear vertex colors.
    static func makeUSDA(
        mesh: MeshData,
        eyes: [UprightEye],
        name: String,
        rawWidth: Double,
        rawHeight: Double,
        turn: Int,
        fps: Double
    ) -> Data {
        makeSceneUSDA(mesh: mesh, eyes: eyes, name: name, rawWidth: rawWidth, rawHeight: rawHeight, turn: turn, fps: fps)
    }

    /// The same scene with room for extra camera attributes, extra prims under `/Shot`, and a clip longer
    /// than the camera track. Extra lines arrive already indented.
    static func makeSceneUSDA(
        mesh: MeshData,
        eyes: [UprightEye],
        name: String,
        rawWidth: Double,
        rawHeight: Double,
        turn: Int,
        fps: Double,
        lastFrame: Int = 1,
        cameraAttributes: String = "",
        extraPrims: String = ""
    ) -> Data {
        let normTurn = normalizeTurn(turn)
        let side = (normTurn % 180) != 0
        let w = max(1.0, side ? rawHeight : rawWidth)
        let h = max(1.0, side ? rawWidth : rawHeight)
        let safeFPS = SafeNumber.double(fps, in: SafeNumber.fpsRange) ?? 30.0
        let fpsStr = formatFPS(safeFPS)
        let endFrame = max(1, lastFrame, eyes.last?.frame ?? 1)

        // 36 mm on the long side; UsdGeomCamera stores focalLength/apertures in tenths of a scene unit (0.1 m = 100 mm).
        let unitPerPx = 36.0 / max(w, h) / 100.0
        let hAperture = w * unitPerPx

        var t = """
        #usda 1.0
        (
            defaultPrim = "Shot"
            doc = "\(escapeQuoted(name))"
            endTimeCode = \(endFrame)
            framesPerSecond = \(fpsStr)
            metersPerUnit = 1
            startTimeCode = 1
            timeCodesPerSecond = \(fpsStr)
            upAxis = "Y"
        )

        def Xform "Shot"
        {

        """

        if !eyes.isEmpty {
            var poseSamples = ""
            var focalSamples = ""
            var vApSamples = ""
            var axSamples = ""
            var aySamples = ""
            let firstRatio = eyes[0].fx / max(eyes[0].fy, 1e-6)
            let vApVaries = eyes.contains { abs(($0.fx / max($0.fy, 1e-6)) - firstRatio) > 1e-5 }

            for e in eyes {
                let ratio = e.fx / max(e.fy, 1e-6) // ensures focalLength / verticalAperture == fy / h
                let fl = e.fx * unitPerPx
                let vAp = h * unitPerPx * ratio
                let hOff = (w * 0.5 - e.cx) * unitPerPx
                let vOff = (e.cy - h * 0.5) * unitPerPx * ratio

                poseSamples += String(
                    format: "            %d: ( (%.7g, %.7g, %.7g, 0), (%.7g, %.7g, %.7g, 0), (%.7g, %.7g, %.7g, 0), (%.7g, %.7g, %.7g, 1) ),\n",
                    e.frame,
                    Double(e.right.x), Double(e.right.y), Double(e.right.z),
                    Double(e.up.x), Double(e.up.y), Double(e.up.z),
                    Double(e.back.x), Double(e.back.y), Double(e.back.z),
                    Double(e.position.x), Double(e.position.y), Double(e.position.z)
                )
                focalSamples += String(format: "%d: %.8g, ", e.frame, fl)
                if vApVaries {
                    vApSamples += String(format: "%d: %.8g, ", e.frame, vAp)
                }
                axSamples += String(format: "%d: %.8g, ", e.frame, hOff)
                aySamples += String(format: "%d: %.8g, ", e.frame, vOff)
            }

            let vApLine = vApVaries
                ? "        float verticalAperture.timeSamples = { \(vApSamples)}"
                : String(format: "        float verticalAperture = %.8g", h * unitPerPx * firstRatio)

            t += """
                def Camera "Camera"
                {
                    float2 clippingRange = (0.01, 1000)
                    float focalLength.timeSamples = { \(focalSamples)}
                    float horizontalAperture = \(String(format: "%.8g", hAperture))
            \(vApLine)
                    float horizontalApertureOffset.timeSamples = { \(axSamples)}
                    float verticalApertureOffset.timeSamples = { \(aySamples)}
                    token projection = "perspective"
                    matrix4d xformOp:transform.timeSamples = {
            \(poseSamples)        }
                    uniform token[] xformOpOrder = ["xformOp:transform"]
            \(cameraAttributes)                }

            """
        }

        let vCount = mesh.vertices.count
        if vCount > 0 {
            let triCount = mesh.indices.count / 3
            var validIdx: [UInt32] = []
            validIdx.reserveCapacity(triCount * 3)
            let limit = UInt32(min(vCount, Int(UInt32.max)))
            for i in 0..<triCount {
                let a = mesh.indices[i * 3]
                let b = mesh.indices[i * 3 + 1]
                let c = mesh.indices[i * 3 + 2]
                if a < limit && b < limit && c < limit {
                    validIdx.append(a); validIdx.append(b); validIdx.append(c)
                }
            }
            if !validIdx.isEmpty {
                let validTris = validIdx.count / 3
                t += "\n    def Mesh \"Room\"\n    {\n"
                t += "        uniform bool doubleSided = 1\n"
                t += "        uniform token subdivisionScheme = \"none\"\n"
                t += "        int[] faceVertexCounts = ["
                t += Array(repeating: "3", count: validTris).joined(separator: ",")
                t += "]\n        int[] faceVertexIndices = ["
                t += validIdx.map(String.init).joined(separator: ",")
                t += "]\n        point3f[] points = ["
                t += mesh.vertices.map { v in
                    String(
                        format: "(%.6f,%.6f,%.6f)",
                        Double(SafeJSON.finite(v.x)),
                        Double(SafeJSON.finite(v.y)),
                        Double(SafeJSON.finite(v.z))
                    )
                }.joined(separator: ",")
                t += "]\n"

                if mesh.normals.count == vCount {
                    t += "        normal3f[] normals = ["
                    t += mesh.normals.map { n in
                        let nx = SafeJSON.finite(n.x)
                        let ny = SafeJSON.finite(n.y)
                        let nz = SafeJSON.finite(n.z)
                        let len = sqrtf(nx * nx + ny * ny + nz * nz)
                        if len > 1e-6 {
                            return String(format: "(%.5f,%.5f,%.5f)", Double(nx / len), Double(ny / len), Double(nz / len))
                        }
                        return "(0,1,0)"
                    }.joined(separator: ",")
                    t += "] (\n            interpolation = \"vertex\"\n        )\n"
                }

                if mesh.hasColors {
                    t += "        color3f[] primvars:displayColor = ["
                    t += mesh.colors.map { c in
                        let lr = ColorScience.sRGBToLinear(Float(c.x) / 255.0)
                        let lg = ColorScience.sRGBToLinear(Float(c.y) / 255.0)
                        let lb = ColorScience.sRGBToLinear(Float(c.z) / 255.0)
                        return String(format: "(%.5f,%.5f,%.5f)", Double(lr), Double(lg), Double(lb))
                    }.joined(separator: ",")
                    t += "] (\n            interpolation = \"vertex\"\n        )\n"
                }

                t += "    }\n"
            }
        }

        t += extraPrims
        t += "}\n"
        return Data(t.utf8)
    }

    // MARK: - After Effects (`.jsx`)

    /// Builds `After Effects.jsx` (1 m = 100 px, Y down, Z into screen) using actual `fps` and both `fx` and `fy`.
    static func makeAfterEffectsJSX(
        eyes: [UprightEye],
        surveyPoints: [SurveyPoint] = [],
        floorY: Float = 0,
        name: String,
        videoFilename: String,
        rawWidth: Double,
        rawHeight: Double,
        turn: Int,
        fps: Double
    ) -> Data {
        let normTurn = normalizeTurn(turn)
        let side = (normTurn % 180) != 0
        let w = SafeNumber.double(side ? rawHeight : rawWidth, in: 1...65_536) ?? 1
        let h = SafeNumber.double(side ? rawWidth : rawHeight, in: 1...65_536) ?? 1
        let safeFPS = SafeNumber.double(fps, in: SafeNumber.fpsRange) ?? 30.0
        let n = Double(max(1, eyes.count))

        let mx = eyes.isEmpty ? w * 0.5 : eyes.reduce(0.0) { $0 + $1.cx } / n
        let my = eyes.isEmpty ? h * 0.5 : eyes.reduce(0.0) { $0 + $1.cy } / n
        let meanFx = eyes.isEmpty ? max(w, h) : eyes.reduce(0.0) { $0 + $1.fx } / n
        let meanFy = eyes.isEmpty ? max(w, h) : eyes.reduce(0.0) { $0 + $1.fy } / n
        // Compensate any fx != fy pixel-aspect difference on the plate's Y scale so Zoom = fx * grow matches both axes.
        let fyRatio = meanFx / max(meanFy, 1e-6)
        let halfW = w * 0.5
        let halfH = h * 0.5
        let growX = halfW / max(1.0, halfW - abs(mx - halfW))
        let growY = halfH / (max(1.0, halfH - abs(my - halfH)) * min(1.0, max(fyRatio, 1e-6)))
        let grow = max(growX, growY)
        let scaleX = 100.0 * grow
        let scaleY = 100.0 * grow * fyRatio

        func list(_ v: [Double]) -> String {
            "[" + v.map { String(format: "%.4f", $0) }.joined(separator: ",") + "]"
        }
        func all(_ f: (UprightEye) -> String) -> String {
            "[" + eyes.map(f).joined(separator: ",") + "]"
        }
        func orientationDeg(_ e: UprightEye) -> [Double] {
            func toAE(_ v: SIMD3<Float>) -> SIMD3<Double> {
                SIMD3<Double>(Double(v.x), -Double(v.y), -Double(v.z))
            }
            let a0 = toAE(e.right)
            let a1 = toAE(-e.up)
            let a2 = toAE(-e.back)
            let sy = max(-1.0, min(1.0, a2.x))
            let ry = asin(sy)
            let rx: Double
            let rz: Double
            if abs(sy) > 0.999999 {
                rx = atan2(a1.z, a1.y)
                rz = 0.0
            } else {
                rx = atan2(-a2.y, a2.z)
                rz = atan2(-a1.x, a0.x)
            }
            return [rx, ry, rz].map { $0 * 180.0 / .pi }
        }

        let fwd = eyes.first.map { SIMD3<Float>(-$0.back.x, 0, -$0.back.z) } ?? SIMD3<Float>(0, 0, -1)
        let spot = (eyes.first?.position ?? .zero) + 1.5 * fwd / max(simd_length(fwd), 0.01)
        let durationS = Double(max(1, eyes.last?.frame ?? 1)) / safeFPS
        let fpsStr = formatFPS(safeFPS)
        let safeName = escapeQuoted(name)
        let safeVideo = escapeQuoted(videoFilename)

        var surveyLines = ""
        for (i, sp) in surveyPoints.enumerated() {
            let label = escapeQuoted(sp.label.isEmpty ? "Survey \(i + 1)" : sp.label)
            let pos = list([Double(sp.position.x) * 100.0, -Double(sp.position.y) * 100.0, -Double(sp.position.z) * 100.0])
            surveyLines += "        var sp\(i) = comp.layers.addNull(); sp\(i).name = \"\(label)\"; sp\(i).threeDLayer = true; sp\(i).transform.position.setValue(\(pos));\n"
        }

        let script = """
        // After Effects: File > Scripts > Run Script File
        // Generated by Witness 2.0 (\(fpsStr) fps, 1 m = 100 px, upright \(Int(w.rounded()))x\(Int(h.rounded())))
        (function () {
            var here = File($.fileName).parent, film = new File(here.fsName + "/\(safeVideo)");
            if (!film.exists) { alert("Keep this script beside \(safeVideo)."); return; }
            app.beginUndoGroup("Witness");
            try {
                var clip = app.project.importFile(new ImportOptions(film));
                var comp = app.project.items.addComp("\(safeName)", \(Int(w.rounded())), \(Int(h.rounded())), 1, \(String(format: "%.6f", durationS)), \(fpsStr));
                var plate = comp.layers.add(clip);
                plate.name = "Video";
                plate.transform.anchorPoint.setValue(\(list([mx, my])));
                plate.transform.position.setValue([\(String(format: "%.4f", w * 0.5)), \(String(format: "%.4f", h * 0.5))]);
                plate.transform.scale.setValue(\(list([scaleX, scaleY])));
                var camera = comp.layers.addCamera("Phone", [\(String(format: "%.4f", w * 0.5)), \(String(format: "%.4f", h * 0.5))]);
                camera.autoOrient = AutoOrientType.NO_AUTO_ORIENT;
                var t = \(all { String(format: "%.6f", Double($0.frame - 1) / safeFPS) });
                camera.transform.position.setValuesAtTimes(t, \(all { list([Double($0.position.x) * 100.0, -Double($0.position.y) * 100.0, -Double($0.position.z) * 100.0]) }));
                camera.transform.orientation.setValuesAtTimes(t, \(all { list(orientationDeg($0)) }));
                camera.cameraOption.zoom.setValuesAtTimes(t, [\(eyes.map { String(format: "%.3f", $0.fx * grow) }.joined(separator: ","))]);
                var spot = comp.layers.addNull();
                spot.name = "Floor";
                spot.threeDLayer = true;
                spot.transform.position.setValue(\(list([Double(spot.x) * 100.0, -Double(floorY) * 100.0, -Double(spot.z) * 100.0])));
        \(surveyLines)        comp.openInViewer();
            } finally {
                app.endUndoGroup();
            }
        })();

        """
        return Data(script.utf8)
    }

    // MARK: - Blender 4/5 Importer (`import_blender.py`)

    static func makeBlenderScript(
        videoFilename: String,
        usdFilename: String = "camera and room.usda",
        trackFilename: String = "camera_track.json",
        hdriFilename: String? = nil
    ) -> Data {
        let hdriLiteral = hdriFilename.map { "\"\(escapeQuoted($0))\"" } ?? "None"
        let py = #"""
        """Witness 2.0 importer for Blender 4.x and 5.x.

        Run from Blender's Scripting workspace (Open -> Run Script) or CLI:
            blender --python import_blender.py
        """

        import json
        import math
        import os
        import bpy
        from mathutils import Matrix, Vector

        VIDEO_FILE = "\#(escapeQuoted(videoFilename))"
        USD_FILE = "\#(escapeQuoted(usdFilename))"
        TRACK_FILE = "\#(escapeQuoted(trackFilename))"
        HDRI_FILE = \#(hdriLiteral)

        # Right-handed Y-up (ARKit/USD) -> Z-up (Blender): (x, y, z) -> (x, -z, y)
        YUP_TO_ZUP = Matrix((
            (1.0, 0.0,  0.0, 0.0),
            (0.0, 0.0, -1.0, 0.0),
            (0.0, 1.0,  0.0, 0.0),
            (0.0, 0.0,  0.0, 1.0),
        ))


        def _script_dir():
            try:
                p = bpy.path.abspath(__file__)
                d = os.path.dirname(p)
                if d and os.path.exists(os.path.join(d, TRACK_FILE)):
                    return d
            except Exception:
                pass
            space = getattr(bpy.context, "space_data", None)
            txt = getattr(space, "text", None) if space else None
            if txt and getattr(txt, "filepath", ""):
                d = os.path.dirname(bpy.path.abspath(txt.filepath))
                if d and os.path.isdir(d):
                    return d
            return os.path.dirname(os.path.abspath(__file__))


        def _set_linear_interpolation(id_block):
            ad = getattr(id_block, "animation_data", None)
            action = getattr(ad, "action", None) if ad else None
            if not action:
                return
            fcurves = getattr(action, "fcurves", None)
            if fcurves is None:
                # Blender 4.4+ / 5.x slotted layered actions
                try:
                    from bpy_extras import anim_utils
                    slot = getattr(ad, "action_slot", None)
                    bag = anim_utils.action_get_channelbag_for_slot(action, slot) if slot else None
                    fcurves = bag.fcurves if bag else None
                except Exception:
                    fcurves = None
            if fcurves:
                for fc in fcurves:
                    for kp in fc.keyframe_points:
                        kp.interpolation = "LINEAR"


        def _setup_hdri_world(scene, hdri_path):
            if not hdri_path or not os.path.isfile(hdri_path):
                return
            world = scene.world or bpy.data.worlds.new("WitnessWorld")
            scene.world = world
            if hasattr(world, "use_nodes") and not world.use_nodes:
                world.use_nodes = True
            nt = world.node_tree
            if nt is None:
                return
            nt.nodes.clear()
            out = nt.nodes.new("ShaderNodeOutputWorld")
            out.location = (300, 0)
            bg = nt.nodes.new("ShaderNodeBackground")
            bg.location = (0, 0)
            env = nt.nodes.new("ShaderNodeTexEnvironment")
            env.location = (-320, 0)
            env.image = bpy.data.images.load(hdri_path, check_existing=True)
            coord = nt.nodes.new("ShaderNodeTexCoord")
            coord.location = (-880, 0)
            mapping = nt.nodes.new("ShaderNodeMapping")
            mapping.location = (-600, 0)
            # The middle of the light map faces Blender's +Y. Blender expects it at +X.
            mapping.inputs["Rotation"].default_value = (0.0, 0.0, -math.pi / 2)
            nt.links.new(coord.outputs["Generated"], mapping.inputs["Vector"])
            nt.links.new(mapping.outputs["Vector"], env.inputs["Vector"])
            nt.links.new(env.outputs["Color"], bg.inputs["Color"])
            nt.links.new(bg.outputs["Background"], out.inputs["Surface"])


        def main():
            here = _script_dir()
            track_path = os.path.join(here, TRACK_FILE)
            usd_path = os.path.join(here, USD_FILE)
            video_path = os.path.join(here, VIDEO_FILE)

            with open(track_path, "r", encoding="utf-8") as f:
                track = json.load(f)

            scene = bpy.context.scene
            scene.unit_settings.system = "METRIC"
            scene.unit_settings.scale_length = 1.0

            w = int(track.get("width", 1920))
            h = int(track.get("height", 1080))
            scene.render.resolution_x = max(1, w)
            scene.render.resolution_y = max(1, h)
            scene.render.resolution_percentage = 100

            fps_num = int(track.get("fps_num", round(float(track.get("fps", 30.0)))))
            fps_base = float(track.get("fps_base", 1.0))
            scene.render.fps = max(1, fps_num)
            scene.render.fps_base = max(1e-6, fps_base)

            # Import room mesh from USD (Blender converts upAxis=Y to Z-up automatically).
            if os.path.isfile(usd_path):
                before_cams = {o.name for o in bpy.data.objects if o.type == "CAMERA"}
                try:
                    bpy.ops.wm.usd_import(filepath=usd_path, import_cameras=False)
                except TypeError:
                    bpy.ops.wm.usd_import(filepath=usd_path)
                    for obj in list(bpy.data.objects):
                        if obj.type == "CAMERA" and obj.name not in before_cams:
                            bpy.data.objects.remove(obj, do_unlink=True)

            # Build exact animated camera from camera_track.json (fx, fy, cx, cy, shift_x, shift_y).
            frames = track.get("frames", [])
            mean_k = track.get("intrinsics_mean", {})
            mean_fx = float(mean_k.get("fx", max(w, h)))
            mean_fy = float(mean_k.get("fy", mean_fx))
            # Blender clamps pixel_aspect_{x,y} < 1.0 to 1.0, so keep both >= 1.0.
            if mean_fx < mean_fy:
                pa_x = mean_fy / max(mean_fx, 1e-6)
                pa_y = 1.0
                if abs(pa_x - 1.0) < 1e-5:
                    pa_x = 1.0
            else:
                pa_x = 1.0
                pa_y = mean_fx / max(mean_fy, 1e-6)
                if abs(pa_y - 1.0) < 1e-5:
                    pa_y = 1.0
            scene.render.pixel_aspect_x = pa_x
            scene.render.pixel_aspect_y = pa_y

            if frames:
                cam_data = bpy.data.cameras.new("WitnessCamera")
                cam_data.type = "PERSP"
                cam_data.clip_start = 0.01
                cam_data.clip_end = 1000.0

                eff_w = w * pa_x
                eff_h = h * pa_y
                fit_horiz = eff_w >= eff_h
                sensor_mm = 36.0
                if fit_horiz:
                    cam_data.sensor_fit = "HORIZONTAL"
                    cam_data.sensor_width = sensor_mm
                else:
                    cam_data.sensor_fit = "VERTICAL"
                    cam_data.sensor_height = sensor_mm

                cam_obj = bpy.data.objects.new("WitnessCamera", cam_data)
                scene.collection.objects.link(cam_obj)
                cam_obj.rotation_mode = "QUATERNION"

                first_frame = int(frames[0]["frame"])
                last_frame = int(frames[-1]["frame"])
                scene.frame_start = first_frame
                scene.frame_end = max(first_frame, last_frame)

                prev_quat = None
                for entry in frames:
                    fr = int(entry["frame"])
                    fx = float(entry["fx"])
                    fy = float(entry["fy"])
                    cx = float(entry["cx"])
                    cy = float(entry["cy"])
                    m_yup = Matrix(entry["transform_c2w_row_major"])
                    m_zup = YUP_TO_ZUP @ m_yup
                    loc, quat, _ = m_zup.decompose()
                    if prev_quat is not None and quat.dot(prev_quat) < 0.0:
                        quat.negate()
                    prev_quat = quat.copy()

                    cam_obj.location = loc
                    cam_obj.rotation_quaternion = quat
                    cam_obj.keyframe_insert(data_path="location", frame=fr)
                    cam_obj.keyframe_insert(data_path="rotation_quaternion", frame=fr)

                    if fit_horiz:
                        cam_data.lens = fx * sensor_mm / max(w, 1)
                        cam_data.shift_x = (w * 0.5 - cx) / max(w, 1)
                        cam_data.shift_y = (cy - h * 0.5) * (fx / max(fy, 1e-6)) / max(w, 1)
                    else:
                        cam_data.lens = fy * sensor_mm / max(h, 1)
                        cam_data.shift_x = (w * 0.5 - cx) * (fy / max(fx, 1e-6)) / max(h, 1)
                        cam_data.shift_y = (cy - h * 0.5) / max(h, 1)

                    cam_data.keyframe_insert(data_path="lens", frame=fr)
                    cam_data.keyframe_insert(data_path="shift_x", frame=fr)
                    cam_data.keyframe_insert(data_path="shift_y", frame=fr)

                _set_linear_interpolation(cam_obj)
                _set_linear_interpolation(cam_data)

                if os.path.isfile(video_path):
                    cam_data.show_background_images = True
                    bg = cam_data.background_images.new()
                    bg.display_depth = "BACK"
                    bg.frame_method = "STRETCH"
                    bg.alpha = 1.0
                    try:
                        clip = bpy.data.movieclips.load(video_path, check_existing=True)
                        clip.frame_start = first_frame
                        bg.source = "MOVIE_CLIP"
                        bg.clip = clip
                    except Exception:
                        img = bpy.data.images.load(video_path, check_existing=True)
                        bg.source = "IMAGE"
                        bg.image = img
                        if hasattr(bg, "image_user"):
                            bg.image_user.frame_duration = max(1, last_frame - first_frame + 1)
                            bg.image_user.frame_start = first_frame
                            bg.image_user.use_auto_refresh = True

                scene.camera = cam_obj
                scene.frame_set(first_frame)

            # Survey points as empties.
            for idx, sp in enumerate(track.get("survey_points", [])):
                pos = sp.get("position")
                if not pos or len(pos) != 3:
                    continue
                label = sp.get("label") or f"Survey_{idx + 1}"
                empty = bpy.data.objects.new(label, None)
                empty.empty_display_type = "PLAIN_AXES"
                empty.empty_display_size = 0.15
                empty.location = YUP_TO_ZUP @ Vector((float(pos[0]), float(pos[1]), float(pos[2])))
                scene.collection.objects.link(empty)

            # Optional sun light if world-space direction is recorded.
            sun_info = track.get("sun") or {}
            sun_dir = sun_info.get("directionWorldYUp")
            if sun_dir and len(sun_dir) == 3:
                toward_sun = (YUP_TO_ZUP.to_3x3() @ Vector((float(sun_dir[0]), float(sun_dir[1]), float(sun_dir[2])))).normalized()
                if toward_sun.length > 1e-4:
                    light_data = bpy.data.lights.new("WitnessSun", type="SUN")
                    light_obj = bpy.data.objects.new("WitnessSun", light_data)
                    # Blender SUN shines along local -Z, so align +Z toward the sun.
                    light_obj.rotation_euler = toward_sun.to_track_quat("Z", "Y").to_euler()
                    scene.collection.objects.link(light_obj)

            # Optional HDRI world.
            hdri_name = HDRI_FILE or track.get("hdri")
            if hdri_name:
                _setup_hdri_world(scene, os.path.join(here, hdri_name))
            else:
                for candidate in ("env.exr", "env.hdr"):
                    cp = os.path.join(here, candidate)
                    if os.path.isfile(cp):
                        _setup_hdri_world(scene, cp)
                        break


        if __name__ == "__main__":
            main()

        """#
        return Data(py.utf8)
    }

    // MARK: - camera_track.json & Readme

    /// `cameraMode` is `6dof`, `rotation_only` or `none`.
    static func makeCameraTrackJSON(
        name: String,
        videoFilename: String,
        hdriFilename: String?,
        eyes: [UprightEye],
        rawWidth: Double,
        rawHeight: Double,
        turn: Int,
        fps: Double,
        originOffset: SIMD3<Float>,
        rawSurvey: [SurveyPoint],
        settledSurvey: [SurveyPoint],
        detail: RecordingDetail,
        cameraMode: String,
        includeLocation: Bool
    ) -> [String: Any] {
        let side = (turn % 180) != 0
        let rawW = SafeNumber.int(rawWidth, in: SafeNumber.pixelRange) ?? 0
        let rawH = SafeNumber.int(rawHeight, in: SafeNumber.pixelRange) ?? 0
        let (w, h) = side ? (rawH, rawW) : (rawW, rawH)
        let fps = SafeNumber.double(fps, in: SafeNumber.fpsRange) ?? 30
        let (fpsNum, fpsBase) = blenderFrameRate(for: fps)

        let frames: [[String: Any]] = eyes.map { e in
            let mat: [[Double]] = [
                [Double(e.right.x), Double(e.up.x), Double(e.back.x), Double(e.position.x)],
                [Double(e.right.y), Double(e.up.y), Double(e.back.y), Double(e.position.y)],
                [Double(e.right.z), Double(e.up.z), Double(e.back.z), Double(e.position.z)],
                [0.0, 0.0, 0.0, 1.0],
            ]
            return [
                "frame": e.frame,
                "t_host": e.tHost,
                "t_sec": e.tSec,
                "fx": e.fx,
                "fy": e.fy,
                "cx": e.cx,
                "cy": e.cy,
                "raw_fx": e.rawFx,
                "raw_fy": e.rawFy,
                "raw_cx": e.rawCx,
                "raw_cy": e.rawCy,
                "tracking": e.tracking,
                "position": [Double(e.position.x), Double(e.position.y), Double(e.position.z)],
                "transform_c2w_row_major": mat,
            ]
        }

        var surveyJSON: [[String: Any]] = []
        for i in 0..<settledSurvey.count {
            let sp = settledSurvey[i]
            let rp = i < rawSurvey.count ? rawSurvey[i].position : sp.position
            surveyJSON.append([
                "id": sp.id.uuidString,
                "label": sp.label,
                "kind": sp.kind.rawValue,
                "position": [Double(sp.position.x), Double(sp.position.y), Double(sp.position.z)],
                "raw_position": [Double(rp.x), Double(rp.y), Double(rp.z)],
                "t_host": sp.tHost,
                "confidence": sp.confidence,
            ])
        }

        var root: [String: Any] = [
            "format": "witness_camera_track",
            "version": 2,
            "name": name,
            "video": videoFilename,
            "camera_mode": cameraMode,
            "flagged": detail.bundle.flagged,
            "notes": detail.bundle.notes,
            "coordinate_system": "right_handed_y_up_metres",
            "camera_convention": "opengl_arkit_minus_z_forward_plus_y_up",
            "fps": fps,
            "fps_num": fpsNum,
            "fps_base": fpsBase,
            "raw_width": rawW,
            "raw_height": rawH,
            "width": w,
            "height": h,
            "rotation_deg": turn,
            "origin_offset_m": [Double(originOffset.x), Double(originOffset.y), Double(originOffset.z)],
            "floor_y_m": 0.0,
            "frames": frames,
            "survey_points": surveyJSON,
        ]

        if !eyes.isEmpty {
            let n = Double(eyes.count)
            root["intrinsics_mean"] = [
                "fx": eyes.reduce(0.0) { $0 + $1.fx } / n,
                "fy": eyes.reduce(0.0) { $0 + $1.fy } / n,
                "cx": eyes.reduce(0.0) { $0 + $1.cx } / n,
                "cy": eyes.reduce(0.0) { $0 + $1.cy } / n,
            ]
            root["raw_intrinsics_mean"] = [
                "fx": eyes.reduce(0.0) { $0 + $1.rawFx } / n,
                "fy": eyes.reduce(0.0) { $0 + $1.rawFy } / n,
                "cx": eyes.reduce(0.0) { $0 + $1.rawCx } / n,
                "cy": eyes.reduce(0.0) { $0 + $1.rawCy } / n,
            ]
        }

        if let hdriFilename { root["hdri"] = hdriFilename }
        if let sun = detail.sun {
            root["sun"] = includeLocation ? SafeJSON.dictionary(from: sun) : LocationScrubber.publicSun(sun)
        }
        if let slate = detail.slate, let d = SafeJSON.dictionary(from: slate) { root["slate"] = d }
        if let acam = detail.acam, let d = SafeJSON.dictionary(from: acam) { root["acam"] = d }
        if !detail.markers.isEmpty {
            root["markers"] = detail.markers.compactMap { SafeJSON.dictionary(from: $0) }
        }
        return root
    }

    private static func makeReadme(
        videoFilename: String,
        fps: Double,
        width: Int,
        height: Int,
        hasCamera: Bool,
        hasMesh: Bool,
        hdriFilename: String?
    ) -> String {
        let fpsStr = formatFPS(fps)
        var lines: [String] = [
            "\(videoFilename) is the developed shot (\(width)x\(height), \(fpsStr) fps, first frame 1).",
        ]
        if hasCamera || hasMesh {
            lines.append("\"camera and room.usda\" holds the \(hasCamera ? "upright tracked camera" : "")\(hasCamera && hasMesh ? " and " : "")\(hasMesh ? "room mesh" : "") in metres (Y-up), \(fpsStr) fps. The floor is at height 0, and the first frame sits above the origin.")
        }
        if let hdriFilename {
            lines.append("\"\(hdriFilename)\" is the captured linear equirectangular HDRI environment map.")
        }
        lines.append("")
        lines.append("Blender (4.x / 5.x): Open the Scripting workspace, open \"import_blender.py\" and click Run Script (or run `blender --python import_blender.py`). It sets \(width)x\(height) at \(fpsStr) fps, imports the room mesh, builds the exact camera with lens shift and background clip, and connects the HDRI world if present.")
        if hasCamera {
            lines.append("After Effects: File > Scripts > Run Script File, and choose \"After Effects.jsx\". It creates a \(fpsStr) fps comp with the video, tracked camera, floor null, and any survey points.")
        }
        lines.append("Cinema 4D, Houdini, Maya, Unreal Engine: Import \"camera and room.usda\" (metres, Y-up, \(fpsStr) fps).")
        lines.append("Nuke / custom pipelines: Read \"camera and room.usda\" and \(videoFilename), or parse \"camera_track.json\" for per-frame poses, fx/fy/cx/cy, survey points, sun, slate, and A-cam metadata.")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Scene Settling & Formatting

    static func settle(
        mesh: MeshData,
        poses: [CameraPoseSample],
        surveyPoints: [SurveyPoint],
        cameraHeightM: Double?
    ) -> (mesh: MeshData, poses: [CameraPoseSample], survey: [SurveyPoint], offset: SIMD3<Float>) {
        let firstPos = poses.first.map {
            SIMD3<Float>(SafeJSON.finite($0.transform.columns.3.x), SafeJSON.finite($0.transform.columns.3.y), SafeJSON.finite($0.transform.columns.3.z))
        } ?? .zero

        let groundY: Float
        if let floorPt = surveyPoints.first(where: { $0.kind == .floor && $0.position.y.isFinite }) {
            groundY = floorPt.position.y
        } else {
            let ys = mesh.vertices.map(\.y).filter(\.isFinite).sorted()
            if !ys.isEmpty {
                groundY = ys[ys.count / 50]
            } else {
                let h = Float((cameraHeightM.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? 1.4)
                groundY = firstPos.y - h
            }
        }

        let offset = SIMD3<Float>(firstPos.x, groundY, firstPos.z)
        var outMesh = mesh
        outMesh.vertices = mesh.vertices.map {
            SIMD3<Float>(SafeJSON.finite($0.x), SafeJSON.finite($0.y), SafeJSON.finite($0.z)) - offset
        }
        let outPoses = poses.map { p -> CameraPoseSample in
            var copy = p
            copy.transform.columns.3 -= SIMD4<Float>(offset, 0)
            return copy
        }
        let outSurvey = surveyPoints.map { sp -> SurveyPoint in
            var copy = sp
            copy.position = SIMD3<Float>(SafeJSON.finite(sp.position.x), SafeJSON.finite(sp.position.y), SafeJSON.finite(sp.position.z)) - offset
            return copy
        }
        return (outMesh, outPoses, outSurvey, offset)
    }

    static func normalizeTurn(_ deg: Int) -> Int {
        let m = ((deg % 360) + 360) % 360
        let snapped = Int((Double(m) / 90.0).rounded()) * 90
        return snapped % 360
    }

    static func formatFPS(_ fps: Double) -> String {
        let fps = SafeNumber.double(fps, in: SafeNumber.fpsRange) ?? 30
        let rounded = fps.rounded()
        if abs(fps - rounded) < 1e-4 {
            return String(Int(rounded))
        }
        return String(format: "%.6g", fps)
    }

    static func escapeQuoted(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
