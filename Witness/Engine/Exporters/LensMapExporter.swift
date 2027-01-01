import Foundation

/// Lens calibration for the exported video: distortion values as JSON, and STMaps for compositing apps.
enum LensMapExporter {
    /// Always returns JSON. When maps cannot be trusted, it says why in `stmap_skipped_reason`.
    static func distortionJSON(bundleURL: URL, video: VideoStreamRef, stmaps: Bool) throws -> Data {
        let lens = Lens(bundleURL: bundleURL, video: video)
        var root: [String: Any] = [
            "format": "witness_lens_distortion",
            "version": 1,
            "camera": video.id,
            "video_size": [lens.rawWidth, lens.rawHeight],
            "upright_size": [lens.width, lens.height],
            "rotation_deg": lens.turn,
        ]
        if let type = lens.type {
            root["lens"] = lensName(type)
            root["lens_type"] = type
        }
        if let k = lens.intrinsics {
            root["intrinsics"] = ["fx": k.fx, "fy": k.fy, "cx": k.cx, "cy": k.cy]
        }
        if let mode = lens.stabilization { root["stabilization_mode"] = mode }
        if let corrected = lens.corrected { root["distortion_corrected"] = corrected }
        if lens.isLiveTracked {
            root["note"] = "Filmed while tracking the camera. Check a straight edge before relying on these values."
        }
        if !lens.shutter.isEmpty { root["rolling_shutter"] = lens.shutter }

        if let card = lens.card {
            root["calibration"] = [
                "reference_size": [card.width, card.height],
                "fx": card.fx, "fy": card.fy, "cx": card.cx, "cy": card.cy,
                "distortion_center": [card.centerX, card.centerY],
                "pixel_size_mm": card.pixelMM as Any,
            ] as [String: Any]
            root["distortion_table"] = card.distortion
            root["undistortion_table"] = card.undistortion
            if let k = lens.intrinsics { root["radius_scale"] = card.fx / k.fx }
            if let fit = COLMAPExporter.fitRadialDistortion(
                table: card.distortion, fx: card.fx, fy: card.fy,
                refWidth: card.width, refHeight: card.height, centerX: card.centerX, centerY: card.centerY
            ) {
                root["k1"] = fit.k1
                root["k2"] = fit.k2
                let error = fitError(card, k1: fit.k1, k2: fit.k2, scale: (lens.intrinsics?.fx ?? card.fx) / card.fx)
                root["fit_error_px"] = ["rms": error.rms, "max": error.max]
            }
        }

        if let reason = lens.skipReason {
            root["stmap_skipped_reason"] = reason
        } else if stmaps {
            root["stmaps"] = ["undistort": "stmap_undistort.exr", "redistort": "stmap_redistort.exr"]
        } else {
            root["stmap_skipped_reason"] = "STMaps are only included in the Nuke export."
        }

        var data = try SafeJSON.data(from: root)
        data.append(0x0A)
        return data
    }

    /// Red runs left to right and green bottom to top, sampled at pixel centers of the upright video.
    static func stmaps(bundleURL: URL, video: VideoStreamRef) throws -> (undistort: Data, redistort: Data)? {
        let lens = Lens(bundleURL: bundleURL, video: video)
        guard lens.skipReason == nil, let card = lens.card, let k = lens.intrinsics else { return nil }
        func map(_ table: [Double]) throws -> Data {
            try Task.checkCancellation()
            let rg = warp(table: table, card: card, intrinsics: k, lens: lens)
            return try EXRExporter.encodeSTMap(width: lens.width, height: lens.height, rg: rg)
        }
        return (try map(card.distortion), try map(card.undistortion))
    }

    // MARK: - Radial model

    /// Where Apple's published radial lookup sends one point, in upright video pixels.
    /// The table spans the distance from the distortion center to the farthest corner of the calibration frame.
    static func radialShift(at radius: Double, table: [Double], maxRadius: Double) -> Double {
        guard let last = table.last, maxRadius > 0 else { return 0 }
        guard table.count >= 2, radius >= 0, radius < maxRadius else { return last }
        let position = radius / maxRadius * Double(table.count - 1)
        let index = min(Int(position), table.count - 2)
        let fraction = position - Double(index)
        return table[index] * (1 - fraction) + table[index + 1] * fraction
    }

    private static func warp(table: [Double], card: Card, intrinsics k: Intrinsics, lens: Lens) -> [Float] {
        let width = lens.width, height = lens.height
        let scale = card.fx / k.fx
        let maxRadius = card.maxRadius
        // The distortion center, moved from the calibration frame into the video, then turned upright.
        let rawX = k.cx + (card.centerX - card.cx) / scale
        let rawY = k.cy + (card.centerY - card.cy) / scale
        let center: (x: Double, y: Double) = switch lens.turn {
        case 90: (Double(lens.rawHeight) - rawY, rawX)
        case 180: (Double(lens.rawWidth) - rawX, Double(lens.rawHeight) - rawY)
        case 270: (rawY, Double(lens.rawWidth) - rawX)
        default: (rawX, rawY)
        }
        return [Float](unsafeUninitializedCapacity: width * height * 2) { buffer, count in
            nonisolated(unsafe) let out = buffer
            DispatchQueue.concurrentPerform(iterations: height) { row in
                let dy = Double(row) + 0.5 - center.y
                var i = row * width * 2
                for column in 0..<width {
                    let dx = Double(column) + 0.5 - center.x
                    let radius = (dx * dx + dy * dy).squareRoot() * scale
                    let m = 1 + radialShift(at: radius, table: table, maxRadius: maxRadius)
                    out[i] = Float((center.x + dx * m) / Double(width))
                    out[i + 1] = Float(1 - (center.y + dy * m) / Double(height))
                    i += 2
                }
            }
            count = width * height * 2
        }
    }

    /// How far the fitted k1 and k2 stray from the measured table, in video pixels.
    private static func fitError(_ card: Card, k1: Double, k2: Double, scale: Double) -> (rms: Double, max: Double) {
        let focal = 0.5 * (card.fx + card.fy)
        var sum = 0.0, worst = 0.0
        for (i, value) in card.distortion.enumerated() {
            let radius = Double(i) / Double(card.distortion.count - 1) * card.maxRadius
            let r2 = (radius / focal) * (radius / focal)
            let error = abs((k1 * r2 + k2 * r2 * r2 - value) * radius * scale)
            sum += error * error
            worst = max(worst, error)
        }
        return ((sum / Double(card.distortion.count)).squareRoot(), worst)
    }

    static func lensName(_ type: String) -> String {
        if type.contains("UltraWide") { return "Ultra Wide" }
        if type.contains("Telephoto") { return "Telephoto" }
        if type.contains("TrueDepth") || type.contains("Front") { return "Front" }
        if type.contains("WideAngle") || type.contains("LiDAR") { return "Wide" }
        return type
    }

    // MARK: - Calibration

    struct Intrinsics { var fx, fy, cx, cy: Double }

    struct Card {
        var fx, fy, cx, cy, width, height, centerX, centerY: Double
        var pixelMM: Double?
        var distortion: [Double]
        var undistortion: [Double]

        var maxRadius: Double { hypot(max(centerX, width - centerX), max(centerY, height - centerY)) }

        init?(_ card: [String: Any]) {
            func number(_ key: String) -> Double? { (card[key] as? NSNumber)?.doubleValue }
            func list(_ key: String) -> [Double] { (card[key] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue } }
            let size = list("reference")
            guard let fx = number("fx"), let fy = number("fy"), let cx = number("cx"), let cy = number("cy"),
                  (1...65_536).contains(fx), (1...65_536).contains(fy), size.count >= 2,
                  (1...65_536).contains(size[0]), (1...65_536).contains(size[1]) else { return nil }
            let center = list("distortion_center")
            (self.fx, self.fy, self.cx, self.cy) = (fx, fy, cx, cy)
            (width, height) = (size[0], size[1])
            (centerX, centerY) = center.count >= 2 && center[0] > 0 && center[1] > 0 ? (center[0], center[1]) : (cx, cy)
            pixelMM = number("pixel_mm").flatMap { $0 > 0 ? $0 : nil }
            distortion = list("distortion_table")
            undistortion = list("undistortion_table")
        }
    }

    /// Everything known about the lens that filmed one video.
    struct Lens {
        var type: String?
        var card: Card?
        var intrinsics: Intrinsics?
        var rawWidth: Int
        var rawHeight: Int
        var turn: Int
        var stabilization: Int?
        var corrected: Bool?
        var isLiveTracked: Bool
        var shutter: [String: Any] = [:]

        var width: Int { turn % 180 == 0 ? rawWidth : rawHeight }
        var height: Int { turn % 180 == 0 ? rawHeight : rawWidth }

        init(bundleURL: URL, video: VideoStreamRef) {
            let take = SafeJSON.readDictionary(from: bundleURL.appending(path: "take/info.json")) ?? [:]
            let info = (take["cameras"] as? [String: [String: Any]])?[video.id] ?? [:]
            let lenses = SafeJSON.readDictionary(from: bundleURL.appending(path: "lenses.json"))
                ?? SafeJSON.readDictionary(from: bundleURL.appending(path: "metadata/lenses.json")) ?? [:]
            rawWidth = SafeNumber.int(video.width, in: SafeNumber.pixelRange) ?? 0
            rawHeight = SafeNumber.int(video.height, in: SafeNumber.pixelRange) ?? 0
            turn = ParcelExporter.normalizeTurn(video.rotationInFile ?? video.rotation)
            isLiveTracked = video.id == "back" && take["path"] as? String == "live"
            corrected = info["distortion_corrected"] as? Bool
            stabilization = (info["active_stabilization"] as? Int).flatMap { SafeNumber.int($0, in: -1...6) }

            type = info["type"] as? String
            if let type {
                // The LiDAR camera takes its picture through the Wide lens.
                let card = lenses[type] ?? (type.contains("LiDAR") ? lenses["AVCaptureDeviceTypeBuiltInWideAngleCamera"] : nil)
                self.card = (card as? [String: Any]).flatMap(Card.init)
            }

            var fx: [Double] = [], fy: [Double] = [], cx: [Double] = [], cy: [Double] = []
            var readout: Double?, axis: String?, sign: Int?
            if video.id == "scan" {
                for p in PathCSVReader.read(from: bundleURL.appending(path: "scan/path.csv")) where p.fx > 1 && p.fy > 1 {
                    fx.append(Double(p.fx)); fy.append(Double(p.fy)); cx.append(Double(p.cx)); cy.append(Double(p.cy))
                }
            } else {
                var worstMode = 0
                var sawMode = false
                CaptureTables.forEachFrame(bundleURL: bundleURL, camera: video.id) { row in
                    if let x = row.number("fx"), let y = row.number("fy"), let u = row.number("cx"), let v = row.number("cy"), x > 1, y > 1 {
                        fx.append(x); fy.append(y); cx.append(u); cy.append(v)
                    }
                    if let mode = row.integer("stab_mode", in: -1...6) {
                        sawMode = true
                        if mode != 0 { worstMode = mode }
                    }
                    readout = readout ?? row.number("readout_s")
                    axis = axis ?? row.text("readout_axis")
                    sign = sign ?? row.integer("readout_sign", in: -1...1)
                }
                if sawMode, (stabilization ?? 0) == 0 { stabilization = worstMode }
            }
            if !fx.isEmpty {
                intrinsics = Intrinsics(fx: fx.median, fy: fy.median, cx: cx.median, cy: cy.median)
            }

            if let seconds = readout ?? (info["readout_s"] as? NSNumber)?.doubleValue { shutter["readout_s"] = seconds }
            if let axis = axis ?? info["readout_axis"] as? String { shutter["axis"] = axis }
            if let sign = sign ?? (info["readout_sign"] as? Int), (-1...1).contains(sign) { shutter["sign"] = sign }
            if let source = info["readout_source"] as? String { shutter["source"] = source }
        }

        /// Nil when the maps can be trusted.
        var skipReason: String? {
            if type == nil { return "The lens that filmed this video is unknown." }
            if corrected == true { return "The iPhone already corrected lens distortion in this video." }
            if let stabilization, stabilization != 0 { return "Stabilization was on, so the lens center moves from frame to frame." }
            guard let card else { return "This lens has no calibration in the recording." }
            guard card.distortion.count >= 2, card.undistortion.count >= 2 else { return "This lens has no distortion tables." }
            guard intrinsics != nil else { return "The video has no focal length data." }
            // Match the EXR encoder's pixel limit before allocating either map.
            guard rawWidth > 0, rawHeight > 0, rawWidth <= 67_108_864 / rawHeight else { return "The video size is unknown." }
            return nil
        }
    }
}

private extension [Double] {
    var median: Double {
        let sorted = sorted()
        return sorted.isEmpty ? 0 : sorted[sorted.count / 2]
    }
}
