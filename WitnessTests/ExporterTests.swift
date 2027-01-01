import Testing
import Foundation
import JavaScriptCore
import ModelIO
import PDFKit
import simd
@testable import Witness

@Suite("Exporters: OBJ, PLY, GLB, USDZ, COLMAP, EXR, HDR & HDRIStitcher")
struct ExporterTests {
    private func makeTempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "witness-exp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private func sampleMesh() -> MeshData {
        var m = MeshData()
        m.vertices = [
            SIMD3(-1.0, 0.0, -0.5),
            SIMD3( 1.5, 0.0, -0.5),
            SIMD3( 1.5, 2.0,  0.5),
            SIMD3(-1.0, 2.0,  0.5),
        ]
        m.normals = [
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
            SIMD3(0, -0.4472136, 0.8944272),
        ]
        m.colors = [SIMD3(255, 40, 20), SIMD3(20, 220, 80), SIMD3(30, 90, 240), SIMD3(200, 200, 200)]
        m.confidence = [2, 2, 1, 0]
        m.indices = [0, 1, 2, 0, 2, 3]
        m.faceClasses = [1, 4]
        m.poses = Array(StudioSceneRenderer.makeCurvedPoses(count: 4).prefix(4))
        return m
    }

    @Test("OBJ writes trailing newline and OBJReader ignores vn/vt when counting vertices")
    func objRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.obj")
        let mesh = sampleMesh()
        try OBJExporter.write(mesh, to: url, includeNormals: true, includeColors: true, includeGroups: true)
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(text.hasSuffix("\n"))

        let back = try OBJExporter.read(from: url)
        #expect(back.vertices.count == 4)
        #expect(back.triangleCount == 2)

        // Explicit OBJ with vt, vn, vp and f v/vt/vn!
        let tricky = dir.appending(path: "tricky.obj")
        let raw = """
        # test
        v 0 0 0
        vt 0.0 0.0
        vn 0 1 0
        vp 0.5 0.5
        v 1 0 0
        vt 1.0 0.0
        vn 0 1 0
        v 0 0 1
        vt 0.0 1.0
        vn 0 1 0
        f 1/1/1 2/2/2 3/3/3

        """
        try Data(raw.utf8).write(to: tricky)
        let parsed = try OBJExporter.read(from: tricky)
        #expect(parsed.vertices.count == 3)
        #expect(parsed.triangleCount == 1)
    }

    @Test("PLY binary LE and ASCII round-trip vertices, normals, colors, confidence, and classes")
    func plyRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let mesh = sampleMesh()

        for ascii in [false, true] {
            let url = dir.appending(path: ascii ? "a.ply" : "b.ply")
            try PLYExporter.write(mesh, to: url, ascii: ascii)
            let back = try PLYExporter.read(from: url)
            #expect(back.vertices.count == 4)
            #expect(back.indices == mesh.indices)
            #expect(back.colors == mesh.colors)
            #expect(back.confidence == mesh.confidence)
            #expect(simd_distance(back.vertices[2], mesh.vertices[2]) < 1e-5)
            #expect(back.faceClasses == mesh.faceClasses)
        }
    }

    @Test("GLB header, version 2, 4-byte alignment, JSON/BIN chunks, and exact POSITION min/max")
    func glbValidation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.glb")
        try GLBExporter.write(sampleMesh(), to: url, includeCameras: true)
        let d = try Data(contentsOf: url)
        #expect(d.count >= 28 && d.count % 4 == 0)

        func u32(_ off: Int) -> UInt32 {
            d[off..<(off + 4)].enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << ($1.offset * 8)) }
        }
        #expect(u32(0) == 0x46546C67) // "glTF"
        #expect(u32(4) == 2)
        #expect(u32(8) == UInt32(d.count))

        let jsonLen = Int(u32(12))
        #expect(jsonLen % 4 == 0)
        #expect(u32(16) == 0x4E4F534A) // "JSON"
        let jsonData = d.subdata(in: 20..<(20 + jsonLen))
        let json = try #require(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])

        let binOff = 20 + jsonLen
        let binLen = Int(u32(binOff))
        #expect(binLen % 4 == 0)
        #expect(u32(binOff + 4) == 0x004E4942) // "BIN\0"
        #expect(binOff + 8 + binLen == d.count)

        let meshes = try #require(json["meshes"] as? [[String: Any]])
        let prims = try #require(meshes.first?["primitives"] as? [[String: Any]])
        let attrs = try #require(prims.first?["attributes"] as? [String: Int])
        let posIdx = try #require(attrs["POSITION"])
        let accessors = try #require(json["accessors"] as? [[String: Any]])
        let posAcc = accessors[posIdx]
        let mn = try #require(posAcc["min"] as? [Double])
        let mx = try #require(posAcc["max"] as? [Double])
        #expect(abs(mn[0] - (-1.0)) < 1e-5 && abs(mn[1] - 0.0) < 1e-5 && abs(mn[2] - (-0.5)) < 1e-5)
        #expect(abs(mx[0] - 1.5) < 1e-5 && abs(mx[1] - 2.0) < 1e-5 && abs(mx[2] - 0.5) < 1e-5)
    }

    @Test("USDZ exports and loads back cleanly via MDLAsset")
    func usdzRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "room.usdz")
        try USDZExporter.write(sampleMesh(), to: url)
        let sz = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue ?? 0
        #expect(sz > 0)
        let asset = MDLAsset(url: url)
        asset.loadTextures()
        let raw = try Data(contentsOf: url)
        #expect(Array(raw.prefix(4)) == [0x50, 0x4B, 0x03, 0x04])
        let nameLen = Int(raw[26]) | (Int(raw[27]) << 8)
        let extraLen = Int(raw[28]) | (Int(raw[29]) << 8)
        #expect((30 + nameLen + extraLen) % 64 == 0, "USDZ payload must be 64-byte aligned")
        let meshes = asset.childObjects(of: MDLMesh.self)
        #expect(!meshes.isEmpty)
        #expect((meshes.first as? MDLMesh)?.vertexCount ?? 0 >= 4)
    }

    @Test("COLMAP converts ARKit Y-up pose to exact world-to-camera OpenCV projection and writes transforms.json")
    func colmapProjectionRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pose = StudioSceneRenderer.makeCurvedPoses(count: 10)[3]
        let c2w = pose.transform
        // Pick a 3D point in ARKit camera frame: +0.3 right, +0.2 up, -2.5 forward (in front of camera).
        let pCamAR = SIMD3<Double>(0.3, 0.2, -2.5)
        let pWorld4 = c2w * SIMD4<Float>(Float(pCamAR.x), Float(pCamAR.y), Float(pCamAR.z), 1)
        let pWorld = SIMD3<Double>(Double(pWorld4.x), Double(pWorld4.y), Double(pWorld4.z))

        // Expected pixel: +X right -> u > cx, +Y up in ARKit -> -Y down in image -> v < cy!
        let fx = Double(pose.fx), fy = Double(pose.fy), cx = Double(pose.cx), cy = Double(pose.cy)
        let expU = fx * (pCamAR.x / -pCamAR.z) + cx
        let expV = fy * (-pCamAR.y / -pCamAR.z) + cy

        let (qvec, tvec, rCV) = COLMAPExporter.arkitToColmapPose(c2w)
        #expect(abs(simd_length(qvec) - 1.0) < 1e-6)
        // Reconstruct rotation from quaternion (qw, qx, qy, qz) to verify qvec matches rCV!
        let q = simd_quatd(ix: qvec.y, iy: qvec.z, iz: qvec.w, r: qvec.x)
        let pCV = q.act(pWorld) + tvec
        let pCVMat = rCV * pWorld + tvec
        #expect(simd_distance(pCV, pCVMat) < 1e-5)
        #expect(pCV.z > 0)
        let u = fx * (pCV.x / pCV.z) + cx
        let v = fy * (pCV.y / pCV.z) + cy
        #expect(abs(u - expU) < 0.05, "u=\(u) exp=\(expU)")
        #expect(abs(v - expV) < 0.05, "v=\(v) exp=\(expV)")

        try COLMAPExporter.writeSparseModel(
            to: dir, width: 1920, height: 1440,
            poses: [("frame_0000.jpg", pose, 120.0)],
            distortionK1K2: (-0.02, 0.005),
            mesh: sampleMesh()
        )
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/cameras.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/images.txt").path))
        #expect(FileManager.default.fileExists(atPath: dir.appending(path: "sparse/0/points3D.txt").path))
        let tf = try #require(SafeJSON.readDictionary(from: dir.appending(path: "transforms.json")))
        #expect((tf["frames"] as? [Any])?.count == 1)
    }

    @Test("OpenEXR v2 writes magic, version 2, alphabetical B,G,R HALF, chromaticities, and HDR > 1.0 round-trip")
    func exrRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 16, h = 8
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3 + 0] = Float(i) * 0.25 // up to ~31.75 (> 1.0 HDR!)
            rgb[i * 3 + 1] = 0.18
            rgb[i * 3 + 2] = 4.5
        }
        let img = LinearHDRImage(width: w, height: h, rgb: rgb, chromaticities: ColorScience.p3D65Primaries)
        let data = try EXRExporter.encode(img)
        #expect(Array(data.prefix(4)) == [0x76, 0x2f, 0x31, 0x01])
        #expect(Array(data[4..<8]) == [0x02, 0x00, 0x00, 0x00])
        // Verify channels attribute lists B, G, R in strictly alphabetical order.
        let bRange = try #require(data.range(of: Data("B\0".utf8) + Data([1, 0, 0, 0])))
        let gRange = try #require(data.range(of: Data("G\0".utf8) + Data([1, 0, 0, 0])))
        let rRange = try #require(data.range(of: Data("R\0".utf8) + Data([1, 0, 0, 0])))
        #expect(bRange.lowerBound < gRange.lowerBound && gRange.lowerBound < rRange.lowerBound)

        let url = dir.appending(path: "env.exr")
        try data.write(to: url)
        let back = try EXRReader.read(from: url)
        #expect(back.width == w && back.height == h)
        #expect(abs(back.chromaticities.rx - ColorScience.p3D65Primaries.rx) < 1e-5)
        #expect(abs(back.rgb[100 * 3 + 0] - 25.0) < 0.05)
        #expect(abs(back.rgb[100 * 3 + 1] - 0.18) < 0.002)
        #expect(abs(back.rgb[100 * 3 + 2] - 4.5) < 0.01)
    }

    @Test("Radiance HDR RGBE adaptive RLE round-trips HDR > 1.0")
    func hdrRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let w = 32, h = 16
        var rgb = [Float](repeating: 0, count: w * h * 3)
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 3
                // Include constant runs (triggers RLE) and HDR peaks > 1.0.
                rgb[i + 0] = x < 16 ? 12.0 : Float(x) * 0.1
                rgb[i + 1] = 0.5
                rgb[i + 2] = y < 8 ? 0.0 : 3.2
            }
        }
        let url = dir.appending(path: "env.hdr")
        try HDRExporter.write(width: w, height: h, rgb: rgb, to: url)
        let raw = try Data(contentsOf: url)
        #expect(String(decoding: raw.prefix(10), as: UTF8.self) == "#?RADIANCE")
        let back = try HDRReader.read(from: url)
        #expect(back.width == w && back.height == h)
        #expect(abs(back.rgb[0] - 12.0) / 12.0 < 0.02)
        #expect(abs(back.rgb[(10 * w + 2) * 3 + 2] - 3.2) / 3.2 < 0.03)
    }

    @Test("HDRIStitcher merges exposure brackets into HDR > 1.0 and stitches 2:1 equirectangular")
    func hdriStitcherMergeAndStitch() throws {
        let w = 16, h = 12
        // True scene radiance = 4.0 (clips at 0 EV, well-exposed at -4 EV: 4 / 16 = 0.25) on left,
        // and 0.2 on right (well-exposed at 0 EV).
        func makeBracket(ev: Double) -> HDRBracketFrame {
            let exp = (1.0 / 60.0) * pow(2.0, ev)
            var rgb = [Float](repeating: 0, count: w * h * 3)
            let scale = Float(pow(2.0, ev))
            for y in 0..<h {
                for x in 0..<w {
                    let scene: Float = x < 8 ? 4.0 : 0.2
                    let v = min(1.0, scene * scale)
                    let i = (y * w + x) * 3
                    rgb[i] = v; rgb[i + 1] = v; rgb[i + 2] = v
                }
            }
            return HDRBracketFrame(width: w, height: h, linearRGB: rgb, exposureSeconds: exp, iso: 100, ev: ev)
        }
        let merged = try #require(HDRIStitcher.mergeBrackets([makeBracket(ev: -4), makeBracket(ev: 0), makeBracket(ev: 2)]))
        let bright = merged.rgb[0]
        let mid = merged.rgb[(0 * w + 12) * 3]
        #expect(bright > 1.5)
        #expect(bright / max(mid, 1e-4) > 12.0 && bright / max(mid, 1e-4) < 28.0) // true ratio 20:1

        let sectors = [
            HDRSectorCapture(sectorID: 0, azimuthDeg: 0, elevationDeg: 0, hFovDeg: 90, vFovDeg: 70, rotationMatrix: nil, image: merged),
            HDRSectorCapture(sectorID: 1, azimuthDeg: 90, elevationDeg: 0, hFovDeg: 90, vFovDeg: 70, rotationMatrix: nil, image: merged),
        ]
        let stitched = try #require(HDRIStitcher.stitchEquirectangular(sectors: sectors, width: 128))
        #expect(stitched.image.width == 128 && stitched.image.height == 64)
        #expect(stitched.coverageFraction > 0.1 && stitched.coverageFraction < 1.0)
        #expect(stitched.shCoefficientsRGB.count == 9)
        #expect(stitched.dynamicRangeEV > 2.0)
    }

    @Test("ParcelExporter preserves non-30 fps and swaps fx/fy on 90-degree rotation")
    func parcelExporterFPSAndFy() {
        let p0 = CameraPoseSample(frame: 0, tHost: 10.0, transform: matrix_identity_float4x4, fx: 1600, fy: 1500, cx: 960, cy: 540, tracking: 2)
        let p1 = CameraPoseSample(frame: 1, tHost: 10.0 + 1.0 / 60.0, transform: matrix_identity_float4x4, fx: 1600, fy: 1500, cx: 960, cy: 540, tracking: 2)
        let eyes = ParcelExporter.makeUprightEyes(poses: [p0, p1], rawWidth: 1920, rawHeight: 1080, turn: 90, fps: 60)
        #expect(eyes.count == 2)
        #expect(abs(eyes[0].fx - 1500) < 1e-4 && abs(eyes[0].fy - 1600) < 1e-4)
        let usda = String(decoding: ParcelExporter.makeUSDA(mesh: sampleMesh(), eyes: eyes, name: "Test", rawWidth: 1920, rawHeight: 1080, turn: 90, fps: 60), as: UTF8.self)
        #expect(usda.contains("framesPerSecond = 60"))
        #expect(usda.contains("timeCodesPerSecond = 60"))
    }

    // MARK: - Packs, plans and reports

    /// Reads a stored ZIP through its central directory, the way other apps do.
    private func unzip(_ zip: Data) throws -> [String: Data] {
        func number(_ at: Int, _ size: Int) -> Int { (0..<size).reduce(0) { $0 | Int(zip[at + $1]) << ($1 * 8) } }
        let end = try #require(zip.range(of: Data([0x50, 0x4B, 0x05, 0x06]), options: .backwards)).lowerBound
        var at = number(end + 16, 4)
        var files: [String: Data] = [:]
        for _ in 0..<number(end + 10, 2) {
            #expect(number(at, 4) == 0x0201_4B50)
            #expect(number(at + 8, 2) & (1 << 11) != 0, "names must be marked UTF-8")
            #expect(number(at + 10, 2) == 0, "files must be stored, not compressed")
            let size = number(at + 24, 4), nameLength = number(at + 28, 2), header = number(at + 42, 4)
            #expect(number(at + 16, 4) == number(header + 14, 4), "both headers need the same CRC-32")
            let body = header + 30 + number(header + 26, 2) + number(header + 28, 2)
            files[String(decoding: zip[(at + 46)..<(at + 46 + nameLength)], as: UTF8.self)] = zip.subdata(in: body..<(body + size))
            at += 46 + nameLength + number(at + 30, 2) + number(at + 32, 2)
        }
        return files
    }

    /// The first demo take, copied so a test can change it.
    private func demoBundle(in dir: URL) async throws -> URL {
        await DemoBundleSeeder.shared.seedIfNeeded(in: dir)
        return dir.appending(path: DemoBundleSeeder.demo1Name)
    }

    @Test("ZIP streams stored files with UTF-8 names and CRC-32, writes ZIP64 records, and cleans up when cancelled")
    func zipArchive() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appending(path: "source.bin")
        let bytes = Data((0..<2_500_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: source)
        let entries: [ZipArchiveWriter.Entry] = [
            .init(path: "/audio/é 日本.txt", source: .data(Data("123456789".utf8))),
            .init(path: "media/clip.mov", source: .file(source)),
            .init(path: "media/clip.mov", source: .data(Data("duplicate".utf8))),
            .init(path: "media/.DS_Store", source: .data(Data())),
            .init(path: "empty.csv", source: .data(Data())),
        ]
        let zip = try await ZipArchiveWriter.write(entries, to: dir.appending(path: "a.zip")) { _ in }
        let raw = try Data(contentsOf: zip)
        #expect(try unzip(raw) == ["audio/é 日本.txt": Data("123456789".utf8), "media/clip.mov": bytes, "empty.csv": Data()])
        #expect(Array(raw[14..<18]) == [0x26, 0x39, 0xF4, 0xCB], "CRC-32 of 123456789 is CBF43926")
        #expect(raw.range(of: Data([0x50, 0x4B, 0x06, 0x06])) == nil)

        let big = try Data(contentsOf: try await ZipArchiveWriter.write(entries, to: dir.appending(path: "b.zip"), forceZIP64: true) { _ in })
        let record = try #require(big.range(of: Data([0x50, 0x4B, 0x06, 0x06]), options: .backwards)).lowerBound
        let locator = try #require(big.range(of: Data([0x50, 0x4B, 0x06, 0x07]), options: .backwards)).lowerBound
        #expect(locator == record + 56)
        let central = try #require(big.range(of: Data([0x50, 0x4B, 0x01, 0x02]))).lowerBound
        let nameLength = Int(big[central + 28])
        #expect(Array(big[(central + 46 + nameLength)..<(central + 50 + nameLength)]) == [1, 0, 24, 0], "both sizes, then the offset")

        await #expect(throws: ZipArchiveError.unsafePath("a/../../b")) {
            _ = try await ZipArchiveWriter.write([.init(path: "a/../../b", source: .data(Data()))], to: dir.appending(path: "c.zip")) { _ in }
        }

        let cancelled = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream<Void>.makeStream()
        let task = Task {
            try await ZipArchiveWriter.write([.init(path: "clip.mov", source: .file(source))], to: dir.appending(path: "d.zip")) { _ in
                start.yield()
                cancelled.wait() // holds the half-written file until the cancel below has landed
                cancelled.signal()
            }
        }
        for await _ in started { break }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasSuffix(".tmp") })
        task.cancel()
        cancelled.signal()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["a.zip", "b.zip", "source.bin"])
    }

    @Test("ZIP fails if a source file disappears before planning or before opening it")
    func zipMissingSource() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let folder = dir.appending(path: "take")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appending(path: "clip.mov")
        let archive = dir.appending(path: "raw.zip")
        let bytes = Data("clip".utf8)
        try bytes.write(to: source)
        let entries: [ZipArchiveWriter.Entry] = [
            .init(path: "info.json", source: .data(Data("{}".utf8))),
            .init(path: "take/clip.mov", source: .file(source)),
        ]

        for removed in [source, folder] {
            try fm.removeItem(at: removed)
            await #expect(throws: ZipArchiveError.unreadable("clip.mov")) {
                _ = try await ZipArchiveWriter.write(entries, to: archive) { _ in }
            }
            #expect(!fm.fileExists(atPath: archive.path))
        }

        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try bytes.write(to: source)
        await #expect(throws: ZipArchiveError.unreadable("clip.mov")) {
            _ = try await ZipArchiveWriter.write(entries, to: archive) { progress in
                // The initial progress callback runs after planning, before the first file opens.
                if progress == 0 { try? FileManager.default.removeItem(at: source) }
            }
        }
        #expect(!fm.fileExists(atPath: archive.path))
    }

    @Test("Linked location files and sensor folders require a scrubbed copy")
    func linkedLocationFiles() throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let bundle = try SafeJSON.createBundleFolder(in: dir)
        let outside = dir.appending(path: "outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let heading = outside.appending(path: "heading.csv")
        try Data((WitnessCSV.attitudeHeading + "\n1,2,3,4,35.1,-120.2,12,4\n").utf8).write(to: heading)
        let info = outside.appending(path: "info.json")
        try Data("{}".utf8).write(to: info)

        for (path, target) in [("sensors", outside), ("sensors/attitude_heading.csv", heading),
                               ("sensors/altitude_abs.csv", heading), ("metadata/sun.json", info), ("info.json", info)] {
            let link = bundle.appending(path: path)
            try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            #expect(!LocationScrubber.hasLocation(in: bundle))
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            #expect(LocationScrubber.hasLocation(in: bundle), "\(path) must keep the location switch visible")
            try fm.removeItem(at: link)
        }
    }

    @Test("Raw exports skip a linked manifest, even if it was regular when listed")
    func rawZipSkipsLinkedManifest() async throws {
        let dir = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let bundle = try SafeJSON.createBundleFolder(in: dir)
        let info = Data("{}".utf8)
        try info.write(to: bundle.appending(path: "info.json"))
        let outside = dir.appending(path: "outside.txt")
        let bytes = Data("Only the neighboring file contains these bytes.".utf8)
        try bytes.write(to: outside)

        let manifest = bundle.appending(path: ManifestEngine.filename)
        try info.write(to: manifest)
        let earlier = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: true)
        try fm.removeItem(at: manifest)
        try fm.createSymbolicLink(at: manifest, withDestinationURL: outside)

        let scrubbed = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: false)
        let original = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: true)
        #expect(scrubbed.map(\.path) == ["copy.witness/info.json"])
        #expect(original.map(\.path) == ["copy.witness/info.json"])
        for entries in [scrubbed, original, earlier] {
            let zip = try await ZipArchiveWriter.write(entries, to: dir.appending(path: "raw.zip")) { _ in }
            let raw = try Data(contentsOf: zip)
            #expect(raw.range(of: bytes) == nil)
            #expect(try unzip(raw) == ["copy.witness/info.json": info])
        }
    }

    @Test("Recovery backups are exported only when location is included")
    func recoveryBackupLocation() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = try SafeJSON.createBundleFolder(in: dir)
        let truncated = Data(#"{"place":{"latitude":1,"longitude":1}"#.utf8)
        for _ in 0..<2 {
            try truncated.write(to: bundle.appending(path: "info.json"))
            let report = await TakeRecovery.recoverBundle(at: bundle)
            #expect(report != nil)
            #expect(LocationScrubber.hasLocation(in: bundle))
        }

        let scrubbed = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: false)
        #expect(scrubbed.map(\.path) == ["copy.witness/info.json"])
        let original = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: true)
        let zip = try await ZipArchiveWriter.write(original, to: dir.appending(path: "raw.zip")) { _ in }
        let files = try unzip(Data(contentsOf: zip))
        #expect(files["copy.witness/info.json.corrupt.bak"] == truncated)
        #expect(files["copy.witness/info.json.corrupt-2.bak"] == truncated)
    }

    @Test("Location is removed from every exported copy, and the manifest still matches")
    func locationScrubbing() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = try await demoBundle(in: dir)
        var info = try #require(SafeJSON.readDictionary(from: bundle.appending(path: "info.json")))
        info["place"] = ["latitude": 35.1234567, "longitude": -120.7654321, "altitude": 12.0]
        try SafeJSON.writeThrowing(info, to: bundle.appending(path: "info.json"))
        let sensors = bundle.appending(path: "sensors")
        try FileManager.default.createDirectory(at: sensors, withIntermediateDirectories: true)
        let heading = WitnessCSV.attitudeHeading + "\n10240.0,142.0,130.0,5.0,35.1234567,-120.7654321,12.000,4.0\n"
        try Data(heading.utf8).write(to: sensors.appending(path: "attitude_heading.csv"))
        try Data((WitnessCSV.altitudeAbs + "\n10240.0,12.0,3.0,1.0\n").utf8).write(to: sensors.appending(path: "altitude_abs.csv"))
        _ = await ManifestEngine.generate(for: bundle)

        #expect(LocationScrubber.hasLocation(in: bundle))
        let entries = try AppPackExporter.rawEntries(bundleURL: bundle, folder: "copy.witness", includeLocation: false)
        let zip = try await ZipArchiveWriter.write(entries, to: dir.appending(path: "raw.zip")) { _ in }
        for (path, data) in try unzip(Data(contentsOf: zip)) {
            for secret in ["latitude", "longitude", "altitudeM", "sunrise", "solarNoon", "35.1234", "120.7654"] {
                #expect(data.range(of: Data(secret.utf8)) == nil, "\(secret) in \(path)")
            }
            let copy = dir.appending(path: path)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: copy)
        }
        let copy = dir.appending(path: "copy.witness")
        #expect(!LocationScrubber.hasLocation(in: copy))
        #expect(await ManifestEngine.verify(for: copy).state == .valid)
        #expect(!FileManager.default.fileExists(atPath: copy.appending(path: "sensors/altitude_abs.csv").path))
        #expect(try String(contentsOf: copy.appending(path: "sensors/attitude_heading.csv"), encoding: .utf8)
            == WitnessCSV.attitudeHeading + "\n10240.0,142.0,130.0,5.0,,,,4.0\n")
        let sun = try #require(SafeJSON.readDictionary(from: copy.appending(path: "metadata/sun.json")))
        let elevation = try #require(sun["elevationDeg"] as? Double)
        #expect(elevation == elevation.rounded())
        #expect((sun["directionWorldYUp"] as? [Double])?.allSatisfy { abs($0 * 100 - ($0 * 100).rounded()) < 1e-6 } == true)
        #expect(LocationScrubber.hasLocation(in: bundle), "the recording itself never changes")
    }

    @Test("Scrubbing preserves rounded angles, omits unrepresentable ones and skips impossible manifests only in the copy")
    func scrubExtremeNumbers() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let info = Data(#"{"sun":{"azimuth_deg":1e300,"trueHeadingDeg":-90,"headingDeg":450,"xdeg":1e20,"elevationDeg":410.5}}"#.utf8)
        let infoURL = dir.appending(path: "info.json")
        try info.write(to: infoURL)
        let url = dir.appending(path: ManifestEngine.filename)
        let single = #"{"path":"a","bytes":9223372036854775807,"sha256":"x"}"#
        let overflow = #"{"path":"info.json","bytes":1,"sha256":"x"},"# + single
        for entries in [single, overflow, #"{"path":"a","bytes":-1,"sha256":"x"}"#] {
            let manifest = Data(#"{"schema":1,"created_at":"x","total_bytes":0,"files":[\#(entries)]}"#.utf8)
            try manifest.write(to: url)
            let edits = try LocationScrubber.edits(for: dir)
            #expect(edits.omitting.contains(ManifestEngine.filename))
            let cleaned = try #require(edits.replacing["info.json"])
            let doc = try #require(try JSONSerialization.jsonObject(with: cleaned) as? [String: [String: Int]])
            #expect(doc["sun"] == ["trueHeadingDeg": -90, "headingDeg": 450, "elevationDeg": 411])
            #expect(try Data(contentsOf: url) == manifest)
            #expect(try Data(contentsOf: infoURL) == info)
        }
        try Data(#"{"sun":{"azimuth_deg":359.7,"elevationDeg":-12.5}}"#.utf8).write(to: infoURL)
        var expected = try SafeJSON.data(from: ["sun": ["azimuth_deg": 0, "elevationDeg": -13]], pretty: true, keepNulls: true)
        expected.append(0x0A)
        #expect(try LocationScrubber.edits(for: dir).replacing["info.json"] == expected)
    }

    @Test("Floor plan keeps the room the right way round, labels walls in metres and 1/16 inches, and slices a scan")
    func floorPlan() throws {
        #expect(FloorPlanExporter.metric(2.6529655) == "2.65 m")
        #expect(FloorPlanExporter.imperial(2.6529655) == "8′ 8 7/16″")
        #expect(FloorPlanExporter.imperial(0.3048 * 3 - 0.0001) == "3′ 0″")
        #expect(FloorPlanExporter.imperial(0.0127) == "1/2″")

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        func surface(_ x: Double, _ z: Double, _ width: Double, _ angle: Double) -> [String: Any] {
            ["dimensions": [width, 2.5, 0.0],
             "transform": [cos(angle), 0, sin(angle), 0, 0, 1, 0, 0, -sin(angle), 0, cos(angle), 0, x, 1.25, z, 1]]
        }
        // Three walls of a room: 4 m along X, and the measured wall running down the page from its right end.
        let room: [String: Any] = [
            "summary": ["floor_area_m2": 10.6, "ceiling_height_m": 2.5],
            "captured_room": [
                "walls": [surface(2, 0, 4, 0), surface(4, 2.6529655 / 2, 2.6529655, .pi / 2), surface(0, 1, 2, .pi / 2)],
                "doors": [surface(1, 0, 0.9, 0)],
            ],
        ]
        let url = dir.appending(path: "room.json")
        try SafeJSON.writeThrowing(room, to: url)
        let plan = try FloorPlanExporter.plan(roomJSON: url)
        #expect(plan.walls.count == 3 && plan.doors.count == 1 && plan.areaM2 == 10.6)
        #expect(simd_distance(plan.walls[1].b, SIMD2(4, 2.6529655)) < 1e-9, "world X is right and world Z is down")

        let svg = FloorPlanExporter.svg(plan, title: "Kitchen & <Hall>")
        #expect(XMLParser(data: svg).parse())
        let text = String(decoding: svg, as: UTF8.self)
        #expect(text.contains(">2.65 m<") && text.contains("8′ 8 7/16″"))
        #expect(text.contains("Scanned dimensions. Check on site before building."))
        #expect(PDFDocument(data: FloorPlanExporter.pdf(plan, title: "Kitchen"))?.pageCount == 1)

        var large = plan
        let short = FloorPlanExporter.Plan.Segment(a: .zero, b: SIMD2(0.1, 0))
        large.walls.insert(contentsOf: Array(repeating: short, count: 1_024), at: 0)
        let labelled = String(decoding: FloorPlanExporter.svg(large, title: "Kitchen"), as: UTF8.self)
        #expect(labelled.contains(">2.00 m<") && labelled.contains(">2.65 m<"))

        let slice = try #require(FloorPlanExporter.slice(StudioSceneRenderer.makeArchitecturalRoomMesh()))
        #expect(slice.isSlice && slice.walls.count >= 3)
        let xs = slice.walls.flatMap { [$0.a.x, $0.b.x] }
        #expect(abs((xs.max() ?? 0) - (xs.min() ?? 0) - 5.2) < 0.01)
        #expect(String(decoding: FloorPlanExporter.svg(slice, title: "Studio"), as: UTF8.self).contains("LiDAR slice"))
        #expect(FloorPlanExporter.slice(sampleMesh()) != nil)
        #expect(FloorPlanExporter.slice(sampleMesh(), heightM: 5) == nil)

        let identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
        let invalid: [[String: Any]] = [
            ["dimensions": [4.0, 1e300, 0], "transform": identity],
            ["dimensions": [1e100, 2.5, 0], "transform": identity],
        ]
        try SafeJSON.writeThrowing(["walls": invalid], to: url)
        #expect(throws: FloorPlanError.self) { try FloorPlanExporter.plan(roomJSON: url) }
        let wall = surface(2, 0, 4, 0)
        try SafeJSON.writeThrowing(["walls": [wall]], to: url)
        let expected = FloorPlanExporter.svg(try FloorPlanExporter.plan(roomJSON: url), title: "Room")
        let mixed: [String: Any] = ["walls": invalid + [wall], "summary": ["ceiling_height_m": 1e300]]
        try SafeJSON.writeThrowing(mixed, to: url)
        let filtered = try FloorPlanExporter.plan(roomJSON: url)
        #expect(FloorPlanExporter.svg(filtered, title: "Room") == expected)
        #expect(FloorPlanExporter.imperial(1e300).isEmpty)
        let obj = dir.appending(path: "room.obj")
        try Data("v 1e20 0 0\nv 2e20 0 0\nv 1e20 3 0\nf 1 2 3\n".utf8).write(to: obj)
        let distant = try OBJExporter.read(from: obj)
        #expect(FloorPlanExporter.slice(distant) == nil)
    }

    @Test("Set report is one page, uses VES column names, and leaves coordinates out unless asked")
    func setReport() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await demoBundle(in: dir)
        var bundle = try #require(await BundleLibrary.readBundle(at: url, isExternal: false))
        bundle.notes = String(repeating: "A long note, \"with quotes\", that still has to fit on one page. ", count: 60)
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let report = try SetReport.make(bundle: bundle, detail: detail, includeLocation: false)
        #expect(PDFDocument(data: report.pdf())?.pageCount == 1)
        #expect(report.circled)
        #expect(report.mainCamera.contains { $0.label == "Camera" && $0.value == "Sony a6700" })
        #expect(!report.phone.contains { $0.value.contains("Sony") })
        #expect(report.checksums.first?.file.hasSuffix(".mov") == true && report.checksums.first?.sha256.count == 64)

        let csv = String(decoding: report.csv(), as: UTF8.self)
        let header = try #require(csv.components(separatedBy: "\r\n").first)
        for column in ["Tk Take", "Tk Scene", "Tk Focal Length", "Tk Lens Height", "Tk Camera Tilt", "Tk Timecode", "Tk Stop", "Tk Circle"] {
            #expect(header.contains("\"\(column)\""))
        }
        #expect(csv.contains("\"4' 10\"\"\""), "1.48 m in feet and inches, with the quote doubled")
        #expect(csv.components(separatedBy: "\r\n").count == 4, "a header, the A-Cam, the iPhone and the last line break")

        let json = String(decoding: try report.json(), as: UTF8.self)
        #expect(!json.lowercased().contains("latitude") && json.contains("azimuthDeg"))
        let located = try SetReport.make(bundle: bundle, detail: detail, includeLocation: true)
        #expect(String(decoding: try located.json(), as: UTF8.self).contains("latitude"))
    }

    @Test("Frame tables and camera sheets omit bad measurements, modes and time spans")
    func invalidFrameTables() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for folder in ["take", "survey", "audio"] {
            try FileManager.default.createDirectory(at: dir.appending(path: folder), withIntermediateDirectories: true)
        }
        try Data("{}".utf8).write(to: dir.appending(path: "info.json"))
        let info = #"{"rotation_from":"x","cameras":{"back":{"width":9223372036854775807,"height":1080,"rotation":0}}}"#
        try Data(info.utf8).write(to: dir.appending(path: "take/info.json"))
        try Data(repeating: 0, count: 257).write(to: dir.appending(path: "take/back.mov"))
        try Data(repeating: 0, count: 45).write(to: dir.appending(path: "audio/front.wav"))
        try Data(#"{"sample_rate":1e300}"#.utf8).write(to: dir.appending(path: "audio/info.json"))
        try Data(#"{"camera_height_m":1e300}"#.utf8).write(to: dir.appending(path: "survey/points.json"))
        try Data("camera,t\nback,0\nback,1e300\n".utf8).write(to: dir.appending(path: "take/frames.csv"))
        let bundle = try #require(await BundleLibrary.readBundle(at: dir))
        var detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let video = try #require(detail.videos.firstIndex { $0.id == "back" })
        let audio = try #require(detail.audioTracks.firstIndex { $0.url.lastPathComponent == "front.wav" })
        // Exercise export even when the library already discarded the outliers.
        detail.videos[video].width = Int.max
        detail.videos[video].fps = 1e300
        detail.audioTracks[audio].sampleRate = 1e300
        detail.cameraHeightM = 1e300
        detail.acam = ACamMetadata(body: "A", focusDistanceM: 1e300, cameraHeightM: 1e300, subjectDistanceM: 1e300)
        let report = try SetReport.make(bundle: bundle, detail: detail, includeLocation: false)
        #expect(!report.phone.contains { $0.label == "Duration" || $0.label == "Picture" })
        #expect(!report.set.contains { $0.label == "Camera height" })
        #expect(!report.mainCamera.contains { ["Focus", "Height", "To subject"].contains($0.label) })
        #expect(report.cameraRows.allSatisfy { $0["Tk Lens Height"] == nil && $0["Tk Lens Focus"] == nil })
        #expect(SetReport.feetInches(1e300).isEmpty)
        let scene = await PackScene.load(name: "Test", bundle: bundle, detail: detail, mesh: MeshData())
        #expect(scene.main?.seconds == 0 && scene.lastFrame == 1 && scene.fps == 30)
        #expect(scene.sounds.first?.sampleRate == 48_000)
        #expect(PackTimeline(scene) == nil)
        #expect(scene.width == 0 && scene.height == 1080)

        let url = dir.appending(path: "take/frames_v2.csv")
        let rows = """
        camera,t_host,focus_dist_m,stab_mode,readout_sign,timecode
        back,0,1,1e300,1e300,9223372036854775807:00:00:00
        back,1e300,1,-1e300,-1e300,
        back,1,1e300,NaN,NaN,
        """
        try Data(rows.utf8).write(to: url)
        let lens = LensMapExporter.Lens(bundleURL: dir, video: detail.videos[video])
        #expect(lens.stabilization == nil && lens.shutter["sign"] == nil && lens.rawWidth == 0)
        var pack = await PackScene.load(name: "Test", bundle: bundle, detail: detail, mesh: MeshData())
        #expect(pack.focus == [1: 1] && pack.timecode == nil)
        #expect(PackTimeline(pack)?.firstFrame == 0)
        let filtered = try SetReport.make(bundle: bundle, detail: detail, includeLocation: false)
        #expect(filtered.cameraRows.last?["Tk Lens Focus End"] == "3' 3\"")
        #expect(filtered.cameraRows.last?["Tk Timecode"] == "")
        pack.rawWidth = Double(Int.max)
        pack.markers = [.init(seconds: 1e300, label: "Bad marker")]
        let data = try pack.trackJSON(detail: detail, videoFile: nil, includeLocation: false)
        let track = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(track["raw_width"] as? Int == 0 && track["width"] as? Int == 0)
        #expect((track["timeline_markers"] as? [Any])?.isEmpty == true)
    }

    @Test("Valid lens, report, timeline and track values retain their units, rounding and orientation")
    func exportFrameNumbers() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let take = dir.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: dir.appending(path: "info.json"))
        let info = #"{"rotation_from":"x","cameras":{"back":{"width":1920,"height":1080,"rotation":90,"fps":30}}}"#
        try Data(info.utf8).write(to: take.appending(path: "info.json"))
        try Data(repeating: 0, count: 257).write(to: take.appending(path: "back.mov"))
        let rows = "camera,t_host,focus_dist_m,stab_mode,readout_sign,timecode\nback,10,1.48,2,-1,23:59:59;29\nback,11,2,0,-1,\n"
        try Data(rows.utf8).write(to: take.appending(path: "frames_v2.csv"))
        let bundle = try #require(await BundleLibrary.readBundle(at: dir))
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let video = try #require(detail.videos.first)
        let lens = try LensMapExporter.distortionJSON(bundleURL: dir, video: video, stmaps: false)
        let expected: [String: Any] = [
            "format": "witness_lens_distortion", "version": 1, "camera": "back", "rotation_deg": 90,
            "video_size": [1920, 1080], "upright_size": [1080, 1920], "stabilization_mode": 2,
            "rolling_shutter": ["sign": -1], "stmap_skipped_reason": "The lens that filmed this video is unknown.",
        ]
        let expectedLens = try SafeJSON.data(from: expected) + Data([0x0A])
        #expect(lens == expectedLens)
        let report = try SetReport.make(bundle: bundle, detail: detail, includeLocation: false)
        #expect(report.cameraRows.first?["Tk Lens Focus"] == "4' 10\"")
        #expect(report.cameraRows.first?["Tk Timecode"] == "23:59:59;29")
        var scene = await PackScene.load(name: "Test", bundle: bundle, detail: detail, mesh: MeshData())
        #expect(scene.focus == [1: 1.48, 31: 2] && scene.lastFrame == 31)
        let track = try scene.trackJSON(detail: detail, videoFile: nil, includeLocation: false)
        let json = try #require(try JSONSerialization.jsonObject(with: track) as? [String: Any])
        #expect(json["raw_width"] as? Int == 1920 && json["raw_height"] as? Int == 1080)
        #expect(json["width"] as? Int == 1080 && json["height"] as? Int == 1920)
        let timeline = try #require(PackTimeline(scene))
        #expect(timeline.timecode == "23:59:59:29" && timeline.length == 31)
        #expect(String(decoding: TimelineXML.finalCutPro(timeline), as: UTF8.self).contains("tcStart=\"259199900/3000s\""))
        scene.timecode = "00:00:00:30"
        #expect(PackTimeline(scene)?.timecode == "00:00:01:00")
        for bad in ["9223372036854775807:00:00:00", "24:00:00:01", "00:60:00:00", "00:00:60:00",
                    "00:00:00:256", "00:00:00:-1", "01::02:03:04", "01:a:02:03:04"] {
            scene.timecode = bad
            #expect(PackTimeline(scene)?.timecode == "00:00:00:00")
        }

        // A 30 fps clock supplies its own frame field to a 24 fps camera.
        var external = detail
        external.videos[0].fps = 24
        let cases: [(first: String, selected: String?, frame: Int, displayed: String)] = [
            ("01:00:00:28", "01:00:00:28", 86_428, "01:00:01:04"),
            ("", "01:00:01:00", 86_424, "01:00:01:00"),
            ("01:00:00:256", nil, 0, "00:00:00:00"),
        ]
        for sample in cases {
            let csv = "camera,t_host,timecode\nback,10,\(sample.first)\nback,10.083333,01:00:01:00\n"
            try Data(csv.utf8).write(to: take.appending(path: "frames_v2.csv"))
            let sheet = try SetReport.make(bundle: bundle, detail: external, includeLocation: false)
            #expect(sheet.cameraRows.first?["Tk Timecode"] == (sample.selected ?? ""))
            let pack = await PackScene.load(name: "Test", bundle: bundle, detail: external, mesh: MeshData())
            #expect(pack.timecode == sample.selected)
            let edit = try #require(PackTimeline(pack))
            #expect(edit.firstFrame == sample.frame && edit.timecode == sample.displayed)
        }
        #expect(ParcelExporter.formatFPS(1e300) == "30")
        #expect(PackFrameRate(1e300) == PackFrameRate(30))
        #expect(PackFrameRate(29.97).frames(1e300) == 0)

        // Both sides fit individually, but the map exceeds the encoder's pixel budget.
        let card = #"{"x":{"fx":1000,"fy":1000,"cx":500,"cy":500,"reference":[1000,1000],"distortion_table":[0,1],"undistortion_table":[0,1]}}"#
        try Data(card.utf8).write(to: dir.appending(path: "lenses.json"))
        try Data(#"{"cameras":{"back":{"type":"x"}}}"#.utf8).write(to: take.appending(path: "info.json"))
        try Data("camera,fx,fy,cx,cy\nback,1000,1000,500,500\n".utf8).write(to: take.appending(path: "frames_v2.csv"))
        var large = video
        large.width = 65_536
        large.height = 65_536
        #expect(LensMapExporter.Lens(bundleURL: dir, video: video).skipReason == nil)
        #expect(LensMapExporter.Lens(bundleURL: dir, video: large).skipReason == "The video size is unknown.")
    }

    @Test("Inspector ignores implausible camera facts, durations and drop counters")
    func inspectorNumbers() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"seconds":1e300}"#.utf8).write(to: dir.appending(path: "info.json"))
        let take = dir.appending(path: "take")
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: true)
        let raw = """
        {"rotation_from":"x","cameras":{"back":{"rotation":9223372036854775807,"iso":1e300,"width":"1e300","height":1080,
        "exposure":1e-300,"kelvin":1e300,"focal_length_35mm":"1e300"}}}
        """
        try Data(raw.utf8).write(to: take.appending(path: "info.json"))
        let rotation = try #require(VideoDeveloper.resolveFallbackRotation(forVideoURL: take.appending(path: "back.mov")))
        #expect(VideoDeveloper.normalizeRotation(rotation) == 0)
        var bundle = try #require(await BundleLibrary.readBundle(at: dir))
        var detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        #expect(CameraFacts.all(in: detail).isEmpty)
        detail.cameraMetadata["back"] = ["width": "1920", "height": "1080", "iso": "199.6", "exposure": "0.008",
                                         "kelvin": "5600", "focal_length_35mm": "23.9"]
        let facts = try #require(CameraFacts.all(in: detail).first)
        #expect(facts.rows.map(\.value) == ["1920 × 1080", "1/125 s", "200", "5600 K", "24 mm"])

        var stat = StreamDropStats(
            stream: "back", nominalFPS: 30, writtenFrames: 10, expectedSlots: 10,
            droppedFrames: Int.max, boundaryIgnored: 0, thermalShed: -Int.max,
            minDtMs: 33, medianDtMs: 33, maxDtMs: 33, firstTHost: 1, lastTHost: 2, reasons: [:]
        )
        let issue = HealthIssue(code: "dropped_frames", severity: .warn, title: "", detail: "", stream: "back", atSeconds: 1e300)
        #expect(PlainHealth.title(issue, stats: [stat]) == "Back camera missed some frames")
        stat.droppedFrames = 3
        stat.thermalShed = 1
        #expect(PlainHealth.title(issue, stats: [stat]) == "Back camera missed 2 frames")
        bundle.durationSeconds = 1e300
        detail.bundle = bundle
        detail.streamStats = [stat]
        var poses = sampleMesh().poses
        poses[0].tHost = 0
        poses[poses.count - 1].tHost = 1e300
        #expect(InspectorView.recordingDuration(bundle: bundle, detail: detail, video: nil, poses: poses) == 1)
        bundle.durationSeconds = 2.5
        #expect(InspectorView.recordingDuration(bundle: bundle, detail: detail, video: nil, poses: poses) == 2.5)
    }

    @Test("Face animation CSV follows the Live Link Face column order and matches shapes by name")
    func liveLinkFace() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = ARScanEngine.faceCSVHeader.components(separatedBy: ",")
        var cells = [String](repeating: "0", count: names.count)
        cells[1] = "100.5"
        cells[try #require(names.firstIndex(of: "eyeBlink_L"))] = "0.25"
        cells[try #require(names.firstIndex(of: "jawOpen"))] = "0.75"
        let url = dir.appending(path: "face.csv")
        try Data((ARScanEngine.faceCSVHeader + "\n" + cells.joined(separator: ",") + "\n").utf8).write(to: url)

        let out = String(decoding: try AppPackExporter.liveLinkFaceCSV(faceCSV: url, clockOffsetToUnix: 1_700_000_000, fps: 60), as: UTF8.self)
        let lines = out.split(separator: "\n").map { $0.components(separatedBy: ",") }
        #expect(lines.count == 2 && lines[0].count == 54 && lines[1].count == 54)
        #expect(Array(lines[0].prefix(4)) == ["Timecode", "BlendShapeCount", "EyeBlinkLeft", "EyeLookDownLeft"])
        #expect(Set(lines[0]).count == 54 && lines[0].last == "TongueOut")
        let row = Dictionary(uniqueKeysWithValues: zip(lines[0], lines[1]))
        #expect(row["Timecode"]?.hasSuffix(":00:30.000") == true, "half a second is frame 30 at 60 fps")
        #expect(row["BlendShapeCount"] == "52")
        #expect(row["EyeBlinkLeft"] == "0.2500000000" && row["JawOpen"] == "0.7500000000" && row["EyeBlinkRight"] == "0.0000000000")
        let validRow = cells.joined(separator: ",") + "\n"
        cells[1] = "1e300"
        let badRow = cells.joined(separator: ",") + "\n"
        try Data((ARScanEngine.faceCSVHeader + "\n" + validRow + badRow).utf8).write(to: url)
        let filtered = try AppPackExporter.liveLinkFaceCSV(faceCSV: url, clockOffsetToUnix: 1_700_000_000, fps: 1e300)
        #expect(filtered == Data(out.utf8))
    }

    @Test("Rotation-only cameras are right handed, stay at the origin and point the right way")
    func rotationOnly() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appending(path: "take"), withIntermediateDirectories: true)
        // Held upright in portrait: the screen faces world -Y and the back camera looks along +Y (Z is up).
        let q = simd_quatd(angle: .pi / 2, axis: SIMD3(1, 0, 0))
        var attitude = WitnessCSV.attitude + "\n"
        for i in 0..<50 { attitude += "\(Double(i) * 0.01),\(q.real),\(q.imag.x),\(q.imag.y),\(q.imag.z),0,-1,0,0,0,0,0,0,0\n" }
        var frames = WitnessCSV.frames + "\n"
        for camera in ["back", "face"] {
            for i in 0..<10 { frames += "\(camera),\(i),\(Double(i) / 30),0.01,100,0.5,1600,1610,960,540,100,1,1,1\n" }
        }
        try Data(attitude.utf8).write(to: dir.appending(path: "attitude.csv"))
        try Data(frames.utf8).write(to: dir.appending(path: "take/frames.csv"))

        for (camera, ahead) in [("back", SIMD3<Float>(0, 0, -1)), ("face", SIMD3<Float>(0, 0, 1))] {
            let poses = AppPackExporter.rotationOnlyPoses(bundleURL: dir, camera: camera)
            #expect(poses.count == 10)
            #expect(poses.allSatisfy { abs(simd_determinant($0.transform) - 1) < 1e-5 && $0.transform.columns.3 == SIMD4(0, 0, 0, 1) })
            let eye = try #require(ParcelExporter.makeUprightEyes(poses: poses, rawWidth: 1920, rawHeight: 1080, turn: 90, fps: 30).first)
            #expect(simd_distance(eye.up, SIMD3(0, 1, 0)) < 1e-5, "up is up in the turned picture")
            #expect(simd_distance(-eye.back, ahead) < 1e-5)
            #expect(eye.fx == 1610)
        }
        #expect(AppPackExporter.rotationOnlyPoses(bundleURL: dir, camera: "room").isEmpty)
        let damaged = frames.replacingOccurrences(of: "back,9,", with: "back,1e300,")
        try Data(damaged.utf8).write(to: dir.appending(path: "take/frames.csv"))
        #expect(AppPackExporter.rotationOnlyPoses(bundleURL: dir, camera: "back").last?.frame == 9)
    }

    @Test("STMap EXR stores G then R as 32-bit floats, top row first")
    func stmapEncoding() throws {
        let w = 5, h = 3
        let rg = (0..<(w * h)).flatMap { i in [Float(i) / 100 + 0.123_456_7, -Float(i)] }
        let data = try EXRExporter.encodeSTMap(width: w, height: h, rg: rg)
        #expect(Array(data.prefix(8)) == [0x76, 0x2F, 0x31, 0x01, 2, 0, 0, 0])
        let g = try #require(data.range(of: Data("G\0".utf8) + Data([2, 0, 0, 0])))
        let r = try #require(data.range(of: Data("R\0".utf8) + Data([2, 0, 0, 0])))
        #expect(g.lowerBound < r.lowerBound)
        #expect(data.range(of: Data("B\0".utf8) + Data([2, 0, 0, 0])) == nil)
        let lastBlock = data.count - w * 8
        func value(_ at: Int) -> Float { data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: at, as: Float.self) } }
        for x in 0..<w {
            let i = ((h - 1) * w + x) * 2
            #expect(value(lastBlock + x * 4) == rg[i + 1])
            #expect(value(lastBlock + (w + x) * 4) == rg[i])
        }
        #expect(throws: EXRError.self) { _ = try EXRExporter.encodeSTMap(width: 2, height: 2, rg: [0]) }
    }

    @Test("Timeline packs parse, sync by first frame, hold no coordinates, and the After Effects script is valid")
    func appPacks() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try await demoBundle(in: dir)
        let bundle = try #require(await BundleLibrary.readBundle(at: url, isExternal: false))
        let detail = try #require(await BundleLibrary.loadDetail(for: bundle))
        let mesh = await BundleLibrary.loadMesh(for: detail)

        for (format, timeline) in [(ExportFormat.premiereZip, "sequence.xml"), (.finalCutZip, "sequence.fcpxml")] {
            let zip = try await AppPackExporter.export(
                format, bundle: bundle, detail: detail, mesh: mesh, options: ExportOptions(), outputDir: dir.appending(path: "out")
            ) { _, _ in }
            let raw = try Data(contentsOf: zip)
            #expect(raw.range(of: Data("latitude".utf8)) == nil)
            let files = Dictionary(uniqueKeysWithValues: try unzip(raw).map { (String($0.key.split(separator: "/", maxSplits: 1)[1]), $0.value) })
            for name in ["media/face.mov", "media/room.mov", "audio/front.wav", "README.txt", "set_report.pdf", "set_report.csv",
                         "set_report.json", "camera_track.json", "lens/distortion.json", timeline] {
                #expect(files[name] != nil, "\(name) missing from \(format)")
            }
            #expect(files["media/face.mov"] == (try Data(contentsOf: url.appending(path: "take/face.mov"))))
            #expect(XMLParser(data: try #require(files[timeline])).parse())
            let trackData = try #require(files["camera_track.json"])
            let track = try #require(try JSONSerialization.jsonObject(with: trackData) as? [String: Any])
            #expect(track["camera_mode"] as? String == "rotation_only" && track["flagged"] as? Bool == true)
            #expect((track["notes"] as? String)?.isEmpty == false)
            #expect(String(decoding: try #require(files["README.txt"]), as: UTF8.self).contains("Camera rotation only. Position is not included."))
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "out").path)
        #expect(left.allSatisfy { $0.hasSuffix(".zip") }, "no temporary files stay behind")

        // Sound that began a quarter second early pushes the picture back; nothing is cut off.
        var scene = await PackScene.load(name: "Test", bundle: bundle, detail: detail, mesh: mesh)
        let start = try #require(scene.main?.start)
        let front = try #require(scene.sounds.firstIndex { $0.path == "audio/front.wav" })
        scene.sounds[front].start = start - 0.25
        let timeline = try #require(PackTimeline(scene))
        #expect(timeline.main.start == 8 && timeline.sounds.first { $0.path == "audio/front.wav" }?.start == 0)
        #expect(timeline.extras.contains { $0.path == "audio/ir_clap_01.wav" })
        #expect(XMLParser(data: TimelineXML.finalCutPro(timeline)).parse())

        let legacyURL = dir.appending(path: DemoBundleSeeder.demo2Name)
        let legacy = try #require(await BundleLibrary.readBundle(at: legacyURL))
        let sound = try #require(await BundleLibrary.loadDetail(for: legacy))
        let oldScene = await PackScene.load(name: "Legacy", bundle: legacy, detail: sound, mesh: await BundleLibrary.loadMesh(for: sound))
        let oldTimeline = try #require(PackTimeline(oldScene))
        #expect(oldTimeline.extras.contains { $0.path == "audio/room_tone.wav" })
        let archive = try await ParcelExporter.exportAudioStems(
            bundle: legacy, detail: sound, outputDir: dir.appending(path: "out")
        ) { _, _ in }
        let stems = try unzip(Data(contentsOf: archive))
        for path in ["audio/room_tone.wav", "audio/room_tone.json"] {
            let archived = try #require(stems.first { $0.key.hasSuffix("/" + path) })
            #expect(archived.value == (try Data(contentsOf: legacyURL.appending(path: path))))
        }

        let script = String(decoding: PackScripts.afterEffects(scene, videoFile: "video.mp4"), as: UTF8.self)
        #expect(script.unicodeScalars.allSatisfy { $0.isASCII })
        let context = try #require(JSContext())
        let source = JSStringCreateWithUTF8CString(script)
        defer { JSStringRelease(source) }
        #expect(JSCheckScriptSyntax(context.jsGlobalContextRef, source, nil, 1, nil))
    }

    @Test("Feature PLY has tightly packed little-endian XYZ in path space and no empty sidecars")
    func featurePointsPLY() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ply = dir.appending(path: "feature_points.ply")
        func header(_ n: Int) -> Data {
            Data(("ply\nformat binary_little_endian 1.0\ncomment metres, same ARKit world space as path.csv\n"
                + "element vertex \(n)\nproperty float x\nproperty float y\nproperty float z\nend_header\n").utf8)
        }
        var scene = ARSceneExtras()
        #expect(scene.featurePointsPLY() == header(0))
        let emptyErrors = await scene.write(to: dir)
        #expect(emptyErrors.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)

        scene.accumulate(identifiers: [0], positions: [SIMD3(1, -2, 0.5)])
        let vertex = Data([0, 0, 0x80, 0x3f, 0, 0, 0, 0xc0, 0, 0, 0, 0x3f])
        #expect(scene.featurePointsPLY() == header(1) + vertex)

        let positions = (1...512).map { i in SIMD3<Float>(Float(i), Float(-i), Float(i) * 0.25) }
        scene.accumulate(identifiers: Array(1...512), positions: positions)
        let errors = await scene.write(to: dir)
        #expect(errors.isEmpty)
        let data = try Data(contentsOf: ply)
        #expect(data.starts(with: header(513) + vertex))
        #expect(data.count == header(513).count + 513 * 12)
        #expect(try PLYExporter.read(from: ply).vertices == [SIMD3(1, -2, 0.5)] + positions)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "planes.json").path))
    }

    @Test("Feature IDs stop growing at 200,000 while known points keep their latest finite position")
    func featurePointLimit() {
        var scene = ARSceneExtras()
        scene.accumulate(identifiers: [5, 5, 6], positions: [.zero, SIMD3(1, 2, 3), SIMD3(.nan, 0, 0)])
        #expect(scene.points == [SIMD3(1, 2, 3)])
        scene.accumulate(identifiers: Array(6...200_004), positions: Array(repeating: .zero, count: 199_999))
        scene.accumulate(
            identifiers: [.max, 5, 200_004, 5],
            positions: [SIMD3(7, 8, 9), SIMD3(-1, -2, -3), SIMD3(4, 5, 6), SIMD3(0, 0, .infinity)]
        )
        #expect(scene.points.count == 200_000)
        #expect(scene.points.first == SIMD3(-1, -2, -3))
        #expect(scene.points.last == SIMD3(4, 5, 6))
    }

    @Test("Planes store column-major transforms, local centers, extents and optional classification")
    func scenePlanesJSON() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let id = UUID()
        let pose = simd_float4x4(columns: (SIMD4(0, 0, -1, 0), SIMD4(0, 1, 0, 0),
                                           SIMD4(1, 0, 0, 0), SIMD4(4, -2, 7, 1)))
        var scene = ARSceneExtras()
        scene.planes = [
            try #require(ARSceneExtras.Plane(
                id: id, alignment: .horizontal, classification: .floor, transform: pose,
                center: SIMD3(1, 0, -3), width: 4.5, height: 3, rotationY: -0.125
            )),
            try #require(ARSceneExtras.Plane(
                id: UUID(), alignment: .vertical, classification: nil, transform: pose,
                center: .zero, width: 1, height: 2, rotationY: 0
            )),
            try #require(ARSceneExtras.Plane(
                id: UUID(), alignment: .vertical, classification: .unclassified, transform: pose,
                center: .zero, width: 1, height: 2, rotationY: 0
            )),
        ]
        let errors = await scene.write(to: dir)
        #expect(errors.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appending(path: "feature_points.ply").path))
        let data = try Data(contentsOf: dir.appending(path: "planes.json"))
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(root["space"] as? String == "arkit_world_y_up_m")
        let planes = try #require(root["planes"] as? [[String: Any]])
        try #require(planes.count == 3)
        let floor = planes[0]
        #expect(floor["id"] as? String == id.uuidString)
        #expect(floor["alignment"] as? String == "horizontal")
        #expect(floor["classification"] as? String == "floor")
        #expect(floor["transform"] as? [Float] == [0, 0, -1, 0, 0, 1, 0, 0, 1, 0, 0, 0, 4, -2, 7, 1])
        #expect(floor["center"] as? [Float] == [1, 0, -3])
        #expect(floor["width"] as? Float == 4.5)
        #expect(floor["height"] as? Float == 3)
        #expect(floor["rotation_y"] as? Float == -0.125)
        #expect(planes[1]["alignment"] as? String == "vertical")
        #expect(planes[1]["classification"] == nil)
        #expect(planes[2]["classification"] as? String == "none")
    }

    @Test("Plane snapshots reject non-finite transforms, centers and extents")
    func nonFiniteScenePlanes() {
        func plane(
            pose: simd_float4x4 = matrix_identity_float4x4, center: SIMD3<Float> = .zero,
            width: Float = 1, height: Float = 2, rotation: Float = 0
        ) -> ARSceneExtras.Plane? {
            ARSceneExtras.Plane(id: UUID(), alignment: .horizontal, classification: nil, transform: pose,
                                center: center, width: width, height: height, rotationY: rotation)
        }
        var pose = matrix_identity_float4x4
        pose.columns.2.y = .infinity
        #expect(plane(pose: pose) == nil)
        #expect(plane(center: SIMD3(1, .nan, 2)) == nil)
        #expect(plane(width: -.infinity) == nil)
        #expect(plane(height: .nan) == nil)
        #expect(plane(rotation: .infinity) == nil)
    }

    @Test("Survey grid matches upright, aspect-filled marker projections and keeps signed depth")
    func surveyRoomToPicture() {
        let poses: [(SIMD3<Float>, Float)] = [(.zero, 0), (SIMD3(-1, 1.5, 4), 0.7), (SIMD3(2, -1, 0), -1.2)]
        let samples: [SIMD4<Float>] = [
            SIMD4(0, 0, -1, 1), SIMD4(-0.4, 0.3, -2, 1), SIMD4(0.9, -1, -4, 1),
            SIMD4(0.1, 0, 0.2, 1), SIMD4(-1, 1, 2, 1)
        ]
        // 1600 × 1200 sensor, off-centre principal point, 150 pixels cropped from each short edge.
        let focal: Float = 1200
        for portrait in [false, true] {
            let size = portrait ? SIMD2<Float>(900, 1600) : SIMD2<Float>(1600, 900)
            let center = portrait ? SIMD2<Float>(438, 784) : SIMD2<Float>(784, 462)
            let projection = simd_float4x4(rows: [
                SIMD4(2 * focal / size.x, 0, 1 - 2 * center.x / size.x, 0),
                SIMD4(0, 2 * focal / size.y, 2 * center.y / size.y - 1, 0),
                SIMD4(0, 0, -1, -0.02),
                SIMD4(0, 0, -1, 0)
            ])
            let upright = simd_float4x4(simd_quatf(angle: portrait ? -.pi / 2 : 0, axis: SIMD3(0, 0, 1)))
            for (position, angle) in poses {
                var pose = simd_float4x4(simd_quatf(angle: angle, axis: simd_normalize(SIMD3(1, 3, -1))))
                pose.columns.3 = SIMD4(position, 1)
                let matrix = ARSceneExtras.roomToPicture(view: upright * pose.inverse, projection: projection)
                for sample in samples {
                    let point = matrix * (pose * sample)
                    #expect(abs(point.w + sample.z) < 1e-5)
                    guard sample.z < 0 else {
                        #expect(point.w <= 0)
                        continue
                    }
                    // Project into sensor pixels first, then rotate, crop and divide by the viewport size.
                    let x = 784 + focal * sample.x / -sample.z
                    let y = 612 - focal * sample.y / -sample.z
                    let pixel = portrait ? SIMD2(1200 - y - 150, x) : SIMD2(x, y - 150)
                    #expect(point.w > 0)
                    #expect(abs(point.x / point.w - pixel.x / size.x) < 1e-5)
                    #expect(abs(point.y / point.w - pixel.y / size.y) < 1e-5)
                }
            }
        }
    }

    #if targetEnvironment(simulator)
    @Test("The simulator publishes a grid that crosses the demo origin")
    @MainActor
    func simulatorSurveyOrigin() throws {
        let store = WitnessStore()
        let simulator = SimulatorEngine(store: store, clockSync: ClockSync())
        simulator.setSurveyActive(true)
        let matrix = try #require(store.survey.roomToPicture)
        let origin = try #require(store.survey.points.first { $0.kind == .origin })
        let marker = try #require(origin.screenPoint)
        let point = matrix * SIMD4(origin.position, 1)
        #expect(point.w > 0)
        // The demo pose and focal lengths are rounded; 0.0001 is less than 0.4 pixels at 4K.
        #expect(abs(point.x / point.w - Float(marker.x)) < 0.0001)
        #expect(abs(point.y / point.w - Float(marker.y)) < 0.0001)
    }
    #endif
}
