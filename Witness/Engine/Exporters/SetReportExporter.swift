import Foundation
import UIKit

struct SetReport: Sendable {
    var title: String
    var date: Date
    var circled: Bool
    var notes: String
    /// Ordered label and value pairs, one list per block. Unknown values are left out.
    var phone: [(label: String, value: String)]
    var mainCamera: [(label: String, value: String)]
    var set: [(label: String, value: String)]
    var checksums: [(file: String, sha256: String)]
    /// One row per camera, keyed by VES Camera Report column.
    var cameraRows: [[String: String]] = []
    /// Sun values as JSON. Holds coordinates only when the person chose to include them.
    var sunJSON: Data?

    static func make(bundle: RecordingBundle, detail: RecordingDetail, includeLocation: Bool) throws -> SetReport {
        let video = detail.videos.first { $0.isMain && $0.id != "scan" } ?? detail.videos.first { $0.id != "scan" }
        let use = video.map { CameraUse(bundleURL: bundle.url, video: $0) }
        let lens = video.map { LensMapExporter.Lens(bundleURL: bundle.url, video: $0) }
        let slate = detail.slate
        // A blank sheet still holds default numbers. Only report it once someone filled in the camera or lens.
        let acam = detail.acam.flatMap { sheet -> ACamMetadata? in
            guard !sheet.body.isEmpty || !sheet.lensModel.isEmpty || bundle.mainKind == "other camera" else { return nil }
            var camera = sheet
            camera.focusDistanceM = distance(sheet.focusDistanceM) ?? 0
            camera.cameraHeightM = distance(sheet.cameraHeightM)
            camera.subjectDistanceM = distance(sheet.subjectDistanceM)
            camera.tiltDeg = sheet.tiltDeg.flatMap { SafeNumber.double($0, in: -360...360) }
            camera.rollDeg = sheet.rollDeg.flatMap { SafeNumber.double($0, in: -360...360) }
            camera.shutterAngleDeg = SafeNumber.double(sheet.shutterAngleDeg, in: 0...360) ?? 0
            camera.fps = SafeNumber.double(sheet.fps, in: SafeNumber.fpsRange) ?? 0
            return camera
        }
        let surveyHeight = distance(detail.cameraHeightM)

        var report = SetReport(
            title: [bundle.title, slate?.shortCode, bundle.slateCode].compactMap { $0 }.first { !$0.isEmpty }
                ?? bundle.url.deletingPathExtension().lastPathComponent,
            date: bundle.date,
            circled: bundle.flagged,
            notes: bundle.notes.trimmingCharacters(in: .whitespacesAndNewlines),
            phone: phoneBlock(detail: detail, video: video, use: use, lens: lens),
            mainCamera: acam.map(mainCameraBlock) ?? [],
            set: setBlock(bundle: bundle, detail: detail, surveyHeight: surveyHeight, includeLocation: includeLocation),
            checksums: checksums(in: bundle.url)
        )
        if let sun = detail.sun {
            report.sunJSON = try SafeJSON.data(from: includeLocation ? SafeJSON.dictionary(from: sun) ?? [:] : LocationScrubber.publicSun(sun))
        }
        report.cameraRows = cameraRows(
            bundle: bundle, detail: detail, acam: acam, video: video, use: use, lens: lens,
            surveyHeight: surveyHeight, includeLocation: includeLocation
        )
        return report
    }

    // MARK: - Blocks

    private typealias Pairs = [(label: String, value: String)]

    private static func phoneBlock(
        detail: RecordingDetail, video: VideoStreamRef?, use: CameraUse?, lens: LensMapExporter.Lens?
    ) -> Pairs {
        var out: Pairs = []
        func add(_ label: String, _ value: String?) { if let value, !value.isEmpty { out.append((label, value)) } }
        let system = detail.osVersion.isEmpty ? "" : ", iOS \(detail.osVersion)"
        add("iPhone", detail.deviceModel + system)
        guard let video, let use, let lens else { return out }

        add("Camera", cameraName(video.id))
        let equivalent = detail.cameraMetadata[video.id]?["focal_length_35mm"].flatMap(Double.init)
        add("Lens", [
            lens.type.map(LensMapExporter.lensName),
            focalLength(lens).map { "\(trimmed($0, 1)) mm" },
            equivalent.flatMap { $0 > 0 ? "\(trimmed($0, 0)) mm equivalent" : nil },
        ].compactMap { $0 }.joined(separator: ", "))
        add("Aperture", use.aperture.text { "ƒ/" + trimmed($0, 2) })
        add("ISO", use.iso.text { trimmed($0, 0) })
        add("Shutter", use.exposure.text(shutter))
        add("White balance", use.kelvin.text { trimmed($0, 0) + " K" })
        add("Tint", use.tint.text { signed($0) })
        add("Focus", use.focus.text { trimmed($0, 2) + " m" })
        add("Locked", use.locks)
        if SafeNumber.pixelRange.contains(video.width), SafeNumber.pixelRange.contains(video.height), SafeNumber.fpsRange.contains(video.fps) {
            add("Picture", "\(video.width) × \(video.height), \(trimmed(video.fps, 3)) fps")
        }
        add("Format", "\(video.codec), \(colorName(video.colorSpace)), \(video.bitDepth)-bit")
        add("Tilt", use.tilt.text { signed($0) + "°" })
        add("Timecode", use.timecode)
        add("Duration", use.duration.map { Formatters.duration($0, showTenths: true) })
        if video.droppedCount > 0 { add("Dropped frames", String(video.droppedCount)) }
        let others = detail.videos.filter { $0.id != video.id && $0.id != "scan" }.map { cameraName($0.id) }
        add("Also filmed", others.joined(separator: ", "))
        return out
    }

    private static func mainCameraBlock(_ a: ACamMetadata) -> Pairs {
        var out: Pairs = []
        func add(_ label: String, _ value: String?) { if let value, !value.isEmpty { out.append((label, value)) } }
        func measure(_ value: Double?, _ text: (Double) -> String) -> String? {
            value.flatMap { $0.isFinite && $0 > 0 ? text($0) : nil }
        }
        add("Camera", a.body)
        add("Lens", a.lensModel)
        add("Focal length", measure(a.focalLengthMM) { trimmed($0, 1) + " mm" })
        add("T-stop", measure(a.tStop) { "T" + trimmed($0, 2) })
        add("ISO", a.iso > 0 ? String(a.iso) : nil)
        add("Shutter", measure(a.shutterAngleDeg) { trimmed($0, 1) + "°" })
        add("Frame rate", measure(a.fps) { trimmed($0, 3) + " fps" })
        add("White balance", a.kelvin > 0 ? "\(a.kelvin) K" + (a.tint == 0 ? "" : ", tint \(signed(Double(a.tint)))") : nil)
        add("Focus", measure(a.focusDistanceM) { "\(trimmed($0, 2)) m (\(feetInches($0)))" })
        add("ND", a.ndFilter)
        add("Diffusion", a.diffusionFilter)
        if a.anamorphicSqueeze > 1 { add("Squeeze", trimmed(a.anamorphicSqueeze, 2) + "×") }
        add("Sensor", a.sensorWidthMM > 0 && a.sensorHeightMM > 0 ? "\(trimmed(a.sensorWidthMM, 2)) × \(trimmed(a.sensorHeightMM, 2)) mm" : nil)
        add("Color", a.colorSpace)
        add("Codec", a.codec)
        add("Height", measure(a.cameraHeightM) { "\(trimmed($0, 2)) m (\(feetInches($0)))" })
        add("Tilt", a.tiltDeg.flatMap { $0.isFinite ? signed($0) + "°" : nil })
        add("Roll", a.rollDeg.flatMap { $0.isFinite ? signed($0) + "°" : nil })
        add("To subject", measure(a.subjectDistanceM) { "\(trimmed($0, 2)) m (\(feetInches($0)))" })
        add("Notes", a.notes)
        return out
    }

    private static func setBlock(bundle: RecordingBundle, detail: RecordingDetail, surveyHeight: Double?, includeLocation: Bool) -> Pairs {
        var out: Pairs = []
        func add(_ label: String, _ value: String?) { if let value, !value.isEmpty { out.append((label, value)) } }
        if let s = detail.slate {
            add("Production", s.production)
            add("Scene, shot, take", "\(s.scene), \(s.shot), \(s.take)")
            add("Roll", s.roll)
            add("Director", s.director)
            add("DP", s.dp)
            add("VFX supervisor", s.vfxSup)
            add("Filter", s.filter)
        }
        if let scriptTitle = bundle.scriptTitle, !scriptTitle.isEmpty {
            add("Script", scriptTitle)
        }
        if let takeNum = bundle.scriptTakeNumber {
            add("Script take", "Take \(takeNum)")
        }
        add("Camera height", surveyHeight.map { "\(trimmed($0, 2)) m (\(feetInches($0)))" })
        if let sun = detail.sun {
            let clean = LocationScrubber.publicSun(sun)
            if let azimuth = clean["azimuthDeg"] as? Int, let elevation = clean["elevationDeg"] as? Int {
                add("Sun", elevation > 0 ? "\(azimuth)° from north, \(elevation)° high" : "Below the horizon")
            }
            if includeLocation {
                add("Location", String(format: "%.6f, %.6f", sun.latitude, sun.longitude))
                add("Altitude", trimmed(sun.altitudeM, 1) + " m")
            }
        }
        if let hz = detail.flicker?.detectedHz, hz.isFinite, hz > 0 { add("Light flicker", trimmed(hz, 0) + " Hz") }
        var captured: [String] = []
        if bundle.hasHDRI { captured.append("light map") }
        if bundle.hasMesh || bundle.hasRoomPlan { captured.append("3D scan") }
        if !detail.surveyPoints.isEmpty { captured.append("\(detail.surveyPoints.count) survey points") }
        if bundle.hasCleanPlate { captured.append("clean plate") }
        if bundle.hasRoomTone { captured.append("room tone") }
        if let list = captured.isEmpty ? nil : captured.joined(separator: ", ") {
            add("Also captured", list.prefix(1).uppercased() + list.dropFirst())
        }
        if let s = detail.slate { add("Slate notes", s.notes) }
        return out
    }

    /// Read from the manifest written with the recording. Video comes first.
    private static func checksums(in bundleURL: URL) -> [(file: String, sha256: String)] {
        guard let manifest = SafeJSON.readDecodable(
            ManifestEngine.Document.self, from: bundleURL.appending(path: ManifestEngine.filename)
        ) else { return [] }
        func rank(_ path: String) -> Int {
            switch (path as NSString).pathExtension.lowercased() {
            case "mov", "mp4": 0
            case "wav", "caf": 1
            case "exr", "hdr": 2
            case "ply", "obj", "usdz": 3
            default: 4
            }
        }
        return manifest.files.sorted { (rank($0.path), $0.path) < (rank($1.path), $1.path) }.map { ($0.path, $0.sha256) }
    }

    // MARK: - CSV

    /// Column names from the VES Camera Report Interchange Format 1.1, plus "Tk" columns that common
    /// readers look for. The format allows extra columns.
    static let columns = [
        "Job", "CRIF Version", "SlatesUUID", "Slate", "Camera Letter", "Scene Number", "Shoot Timestamp", "Shot Description",
        "VFX Work", "Notes", "Set Media", "Set Location Position", "Camera Body", "ASA", "White Balance", "HDRI Filename",
        "Tk Take", "Tk TakesUUID", "Tk Scene", "Tk Shot", "Tk Roll", "Tk Filter", "Tk Focal Length", "Tk Focal Length End", "Tk FPS",
        "Tk Lens ID", "Tk Lens Serial Num", "Tk Lens Focus", "Tk Lens Focus End", "Tk Lens Height", "Tk Lens Height End",
        "Tk Camera Tilt", "Tk Camera Tilt End", "Tk Camera Dutch", "Tk Shutter", "Tk Shutter Angle", "Tk ISO", "Tk Stop", "Tk T-Stop",
        "Tk Color Temp", "Tk Timecode", "Tk Start Time Of Take", "Tk Notes", "Tk Circle",
    ]

    func csv() -> Data {
        func quote(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        let rows = [Self.columns] + cameraRows.map { row in Self.columns.map { row[$0] ?? "" } }
        return Data(rows.map { $0.map(quote).joined(separator: ",") + "\r\n" }.joined().utf8)
    }

    private static func cameraRows(
        bundle: RecordingBundle, detail: RecordingDetail, acam: ACamMetadata?, video: VideoStreamRef?,
        use: CameraUse?, lens: LensMapExporter.Lens?, surveyHeight: Double?, includeLocation: Bool
    ) -> [[String: String]] {
        let slate = detail.slate
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy/MM/dd HH:mm:ss"
        let info = SafeJSON.readDictionary(from: bundle.url.appending(path: "info.json")) ?? [:]

        var media = ["Witness Cam"]
        if bundle.hasHDRI { media.append("HDRI") }
        if bundle.hasCleanPlate { media.append("Clean Plate") }
        if bundle.hasSurvey { media.append("Survey") }

        var shared: [String: String] = [
            "CRIF Version": "1.1",
            "Shoot Timestamp": clock.string(from: bundle.date),
            "Tk Start Time Of Take": String(clock.string(from: bundle.date).suffix(8)),
            "Notes": slate?.notes ?? "",
            "Set Media": media.joined(separator: "\u{0B}"), // multi-select values are split by vertical tabs
            "Tk Notes": bundle.notes,
            "Tk Circle": bundle.flagged ? "Yes" : "No",
            "Tk Timecode": use?.timecode ?? "",
            "HDRI Filename": detail.hdriEXRURL?.lastPathComponent ?? detail.hdriHDRURL?.lastPathComponent ?? "",
        ]
        if let slate {
            shared["Job"] = slate.production
            shared["SlatesUUID"] = slate.shotUUID
            shared["Slate"] = slate.shortCode
            shared["Scene Number"] = slate.scene
            shared["Tk Scene"] = slate.scene
            shared["Tk Shot"] = slate.shot
            shared["Tk Take"] = String(slate.take)
            shared["Tk Roll"] = slate.roll
        }
        if includeLocation, let sun = detail.sun {
            shared["Set Location Position"] = String(format: "%+.6f, %+.6f", sun.latitude, sun.longitude)
        }
        let takeID = info["bundle_id"] as? String ?? ""

        var rows: [[String: String]] = []
        if let a = acam {
            var row = shared
            func set(_ column: String, _ value: Double?, _ text: (Double) -> String) {
                if let value, value.isFinite, value > 0 { row[column] = text(value) }
            }
            row["Camera Letter"] = "A"
            row["Tk TakesUUID"] = takeID.isEmpty ? "" : takeID + "-A"
            row["Camera Body"] = a.body
            row["Tk Lens ID"] = a.lensModel
            row["VFX Work"] = a.vfxTags.joined(separator: "\u{0B}")
            row["Tk Filter"] = [a.ndFilter, a.diffusionFilter].filter { !$0.isEmpty }.joined(separator: ", ")
            set("Tk Focal Length", a.focalLengthMM) { trimmed($0, 1) }
            set("Tk FPS", a.fps) { trimmed($0, 3) }
            set("Tk Lens Focus", a.focusDistanceM, feetInches)
            set("Tk Lens Height", a.cameraHeightM ?? (bundle.mainKind == "other camera" ? surveyHeight : nil), feetInches)
            set("Tk Shutter Angle", a.shutterAngleDeg) { trimmed($0, 1) }
            if a.fps > 0 { set("Tk Shutter", a.shutterAngleDeg) { shutter($0 / 360 / a.fps) } }
            set("Tk Stop", a.tStop) { "T" + trimmed($0, 2) }
            set("Tk T-Stop", a.tStop) { trimmed($0, 2) }
            set("ASA", Double(a.iso)) { trimmed($0, 0) }
            set("Tk ISO", Double(a.iso)) { trimmed($0, 0) }
            set("White Balance", Double(a.kelvin)) { trimmed($0, 0) + "K" }
            set("Tk Color Temp", Double(a.kelvin)) { trimmed($0, 0) + "K" }
            if let tilt = a.tiltDeg, tilt.isFinite { row["Tk Camera Tilt"] = signed(tilt) }
            if let roll = a.rollDeg, roll.isFinite { row["Tk Camera Dutch"] = signed(roll) }
            if !a.notes.isEmpty { row["Tk Notes"] = [bundle.notes, a.notes].filter { !$0.isEmpty }.joined(separator: " ") }
            rows.append(row)
        }

        var row = shared
        row["Camera Letter"] = slate.flatMap { $0.cameraLabel.isEmpty ? nil : $0.cameraLabel } ?? "W"
        // Two rows for one take need different IDs, or a database merges them.
        row["Tk TakesUUID"] = takeID
        row["Camera Body"] = detail.deviceModel
        if let video, let use, let lens {
            row["Tk Lens ID"] = lens.type.map(LensMapExporter.lensName)
            row["Tk Focal Length"] = focalLength(lens).map { trimmed($0, 1) }
            if SafeNumber.fpsRange.contains(video.fps) { row["Tk FPS"] = trimmed(video.fps, 3) }
            row["Tk Filter"] = slate?.filter
            row["ASA"] = use.iso.first.map { trimmed($0, 0) }
            row["Tk ISO"] = use.iso.text { trimmed($0, 0) }
            row["White Balance"] = use.kelvin.first.map { trimmed($0, 0) + "K" }
            row["Tk Color Temp"] = use.kelvin.text { trimmed($0, 0) + "K" }
            row["Tk Stop"] = use.aperture.first.map { "f/" + trimmed($0, 2) }
            row["Tk Shutter"] = use.exposure.text(shutter)
            if SafeNumber.fpsRange.contains(video.fps) { row["Tk Shutter Angle"] = use.exposure.first.map { trimmed($0 * video.fps * 360, 1) } }
            row["Tk Lens Focus"] = use.focus.first.map(feetInches)
            row["Tk Lens Focus End"] = use.focus.last.map(feetInches)
            row["Tk Lens Height"] = surveyHeight.map(feetInches)
            row["Tk Camera Tilt"] = use.tilt.first.map(signed)
            row["Tk Camera Tilt End"] = use.tilt.last.map(signed)
        }
        rows.append(row)
        return rows
    }

    // MARK: - JSON

    func json() throws -> Data {
        func object(_ pairs: [(label: String, value: String)]) -> [String: String] {
            Dictionary(pairs.map { ($0.label, $0.value) }, uniquingKeysWith: { first, _ in first })
        }
        var root: [String: Any] = [
            "format": "witness_set_report",
            "version": 1,
            "title": title,
            "date": SafeJSON.isoString(date),
            "circled": circled,
            "notes": notes,
            "iphone_camera": object(phone),
            "main_camera": object(mainCamera),
            "set": object(set),
            "camera_report": cameraRows.map { row in row.filter { !$0.value.isEmpty } },
            "checksums": checksums.map { ["file": $0.file, "sha256": $0.sha256] },
        ]
        if let sunJSON { root["sun"] = try JSONSerialization.jsonObject(with: sunJSON) }
        var data = try SafeJSON.data(from: root)
        data.append(0x0A)
        return data
    }

    // MARK: - PDF

    /// Always one US Letter page. Anything that doesn't fit is counted, and the JSON has all of it.
    func pdf() -> Data {
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: "\(title) set report", kCGPDFContextCreator as String: "Witness"]
        let paper = CGRect(x: 0, y: 0, width: 612, height: 792)
        return UIGraphicsPDFRenderer(bounds: paper, format: format).pdfData { context in
            context.beginPage()
            drawPage(in: paper.insetBy(dx: 40, dy: 36), context.cgContext)
        }
    }

    private enum Ink {
        static let text = UIColor(white: 0.11, alpha: 1)
        static let quiet = UIColor(white: 0.43, alpha: 1)
        static let line = UIColor(white: 0.78, alpha: 1)
    }

    private func drawPage(in area: CGRect, _ cg: CGContext) {
        func style(_ size: CGFloat, _ weight: UIFont.Weight = .regular, _ color: UIColor = Ink.text, kern: CGFloat = 0, wraps: Bool = false, align: NSTextAlignment = .left) -> [NSAttributedString.Key: Any] {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = wraps ? .byWordWrapping : .byTruncatingTail
            paragraph.alignment = align
            return [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: paragraph, .kern: kern]
        }
        func line(_ y: CGFloat, _ x: CGFloat, _ width: CGFloat) {
            cg.setFillColor(Ink.line.cgColor)
            cg.fill(CGRect(x: x, y: y, width: width, height: 0.5))
        }
        func text(_ s: String, _ rect: CGRect, _ attributes: [NSAttributedString.Key: Any]) {
            (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes, context: nil)
        }
        func height(_ s: String, _ width: CGFloat, _ attributes: [NSAttributedString.Key: Any], lines: Int) -> CGFloat {
            let full = (s as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin], attributes: attributes, context: nil
            ).height
            let one = (attributes[.font] as? UIFont)?.lineHeight ?? 10
            return min(full.rounded(.up), (one * CGFloat(lines)).rounded(.up))
        }

        // Header
        text("WITNESS · VFX SET REPORT", CGRect(x: area.minX, y: area.minY, width: 260, height: 12), style(8, .semibold, Ink.quiet, kern: 0.6))
        text(date.formatted(date: .long, time: .shortened), CGRect(x: area.maxX - 260, y: area.minY, width: 260, height: 12), style(8, .regular, Ink.quiet, align: .right))
        var y = area.minY + 18
        let badge = circled ? 66.0 : 0
        text(title, CGRect(x: area.minX, y: y, width: area.width - badge - 10, height: 28), style(22, .semibold))
        if circled {
            let box = CGRect(x: area.maxX - badge, y: y + 5, width: badge, height: 18)
            Ink.text.setStroke()
            let outline = UIBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 9)
            outline.lineWidth = 1
            outline.stroke()
            text("CIRCLED", box.offsetBy(dx: 0, dy: 4), style(8, .bold, Ink.text, kern: 0.6, align: .center))
        }
        y += 40

        /// Draws as many rows as fit above `limit` and returns the new bottom edge.
        func block(_ heading: String, _ pairs: [(label: String, value: String)], x: CGFloat, y top: CGFloat, width: CGFloat, limit: CGFloat, labelWidth: CGFloat = 84) -> CGFloat {
            guard !pairs.isEmpty, top + 30 < limit else { return top }
            text(heading, CGRect(x: x, y: top, width: width, height: 14), style(10, .semibold))
            line(top + 15, x, width)
            var y = top + 21
            for (index, pair) in pairs.enumerated() {
                let value = style(8.5, wraps: true)
                let h = height(pair.value, width - labelWidth, value, lines: 2)
                if y + h > limit - (index < pairs.count - 1 ? 13 : 0) {
                    text("\(pairs.count - index) more in set_report.json", CGRect(x: x, y: y, width: width, height: 11), style(8, .regular, Ink.quiet))
                    return y + 13
                }
                text(pair.label, CGRect(x: x, y: y, width: labelWidth - 6, height: 11), style(8.5, .regular, Ink.quiet))
                text(pair.value, CGRect(x: x + labelWidth, y: y, width: width - labelWidth, height: h), value)
                y += h + 3.5
            }
            return y
        }

        let gap: CGFloat = 24
        let column = (area.width - gap) / 2
        let rightX = area.minX + column + gap
        let bottom = area.maxY - 18
        if mainCamera.isEmpty {
            let left = block("iPhone Camera", phone, x: area.minX, y: y, width: column, limit: bottom - 180)
            let right = block("Set & Lighting", self.set, x: rightX, y: y, width: column, limit: bottom - 180)
            y = max(left, right) + 12
        } else {
            let left = block("iPhone Camera", phone, x: area.minX, y: y, width: column, limit: bottom - 290)
            let right = block("Main Camera (A-Cam)", mainCamera, x: rightX, y: y, width: column, limit: bottom - 290)
            y = max(left, right) + 12
            let half = (self.set.count + 1) / 2
            let first = block("Set & Lighting", Array(self.set.prefix(half)), x: area.minX, y: y, width: column, limit: bottom - 150)
            var second = y
            if self.set.count > half {
                line(y + 15, rightX - gap, gap)
                second = block(" ", Array(self.set.dropFirst(half)), x: rightX, y: y, width: column, limit: bottom - 150)
            }
            y = max(first, second) + 12
        }

        if !notes.isEmpty {
            text("Notes", CGRect(x: area.minX, y: y, width: area.width, height: 14), style(10, .semibold))
            line(y + 15, area.minX, area.width)
            let body = style(9, wraps: true)
            let h = height(notes, area.width, body, lines: 4)
            text(notes, CGRect(x: area.minX, y: y + 21, width: area.width, height: h), body)
            y += 21 + h + 14
        }

        if !checksums.isEmpty, y + 46 < bottom {
            text("SHA-256 of the Original Files", CGRect(x: area.minX, y: y, width: area.width, height: 14), style(10, .semibold))
            line(y + 15, area.minX, area.width)
            y += 21
            let rowHeight: CGFloat = 10.5
            let room = max(1, Int((bottom - y) / rowHeight))
            let shown = checksums.count <= room ? checksums.count : max(1, room - 1)
            var path = style(7.5)
            let middle = NSMutableParagraphStyle()
            middle.lineBreakMode = .byTruncatingMiddle
            path[.paragraphStyle] = middle
            let mono: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 6.6, weight: .regular), .foregroundColor: Ink.quiet]
            let hashWidth = (String(repeating: "0", count: 64) as NSString).size(withAttributes: mono).width.rounded(.up)
            for item in checksums.prefix(shown) {
                text(item.file, CGRect(x: area.minX, y: y, width: area.width - hashWidth - 10, height: 10), path)
                text(item.sha256, CGRect(x: area.maxX - hashWidth, y: y + 0.8, width: hashWidth + 1, height: 10), mono)
                y += rowHeight
            }
            if shown < checksums.count {
                text("\(checksums.count - shown) more in set_report.json", CGRect(x: area.minX, y: y, width: area.width, height: 10), style(7.5, .regular, Ink.quiet))
            }
        }

        let footerY = area.maxY - 12
        line(footerY - 4, area.minX, area.width)
        text("Full metadata in set_report.json", CGRect(x: area.minX, y: footerY, width: area.width - 80, height: 11), style(7.5, .regular, Ink.quiet))
        text("Witness", CGRect(x: area.maxX - 80, y: footerY, width: 80, height: 11), style(7.5, .medium, Ink.quiet, align: .right))
    }

    // MARK: - Values

    private static func cameraName(_ id: String) -> String {
        switch id {
        case "face": "Front camera"
        case "back": "Back camera"
        case "room": "Room camera"
        default: "Scan video"
        }
    }

    private static func colorName(_ space: ColorDescriptor.Space) -> String {
        switch space {
        case .appleLog: "Apple Log"
        case .appleLog2: "Apple Log 2"
        case .hlgBT2020: "HLG"
        case .pqBT2020: "PQ"
        case .p3D65: "Display P3"
        case .rec709: "Rec.709"
        case .linear: "Linear"
        }
    }

    /// The real focal length in millimetres, from the factory calibration.
    private static func focalLength(_ lens: LensMapExporter.Lens) -> Double? {
        guard let card = lens.card, let pixel = card.pixelMM else { return nil }
        return card.fx * pixel
    }

    static func trimmed(_ v: Double, _ decimals: Int) -> String {
        guard v.isFinite else { return "" }
        var s = String(format: "%.\(decimals)f", v)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s == "-0" ? "0" : s
    }

    /// `+10` is up, `-10` is down, as the VES format asks.
    private static func signed(_ v: Double) -> String {
        let s = trimmed(v, 1)
        return s == "0" || s.hasPrefix("-") ? s : "+" + s
    }

    private static func shutter(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "" }
        return seconds >= 0.4 ? trimmed(seconds, 1) + " s" : "1/" + trimmed(1 / seconds, 0) + " s"
    }

    static func distance(_ metres: Double?) -> Double? {
        guard let metres, metres > 0, metres <= 100_000 else { return nil }
        return metres
    }

    /// Plain feet and inches, such as `4' 10"`, for camera reports.
    static func feetInches(_ metres: Double) -> String {
        guard (0...100_000).contains(metres), let inches = SafeNumber.int(metres / 0.0254) else { return "" }
        return "\(inches / 12)' \(inches % 12)\""
    }

    /// Smallest, largest, first and last value seen during the take.
    struct Span {
        private(set) var low: Double?
        private(set) var high: Double?
        private(set) var first: Double?
        private(set) var last: Double?

        mutating func add(_ v: Double?) {
            guard let v, v.isFinite else { return }
            low = min(low ?? v, v)
            high = max(high ?? v, v)
            first = first ?? v
            last = v
        }

        /// One value, or a range when it changed.
        func text(_ format: (Double) -> String) -> String? {
            guard let low, let high else { return nil }
            let a = format(low), b = format(high)
            return a == b ? a : "\(a) to \(b)"
        }
    }

    /// What the camera really did during the take.
    private struct CameraUse {
        var iso = Span(), exposure = Span(), aperture = Span(), focus = Span(), kelvin = Span(), tint = Span(), tilt = Span()
        var timecode: String?
        var duration: Double?
        var locks: String?

        init(bundleURL: URL, video: VideoStreamRef) {
            var start: Double?, end: Double?
            var frames = 0, exposureLocked = 0, focusLocked = 0, balanceLocked = 0
            CaptureTables.forEachFrame(bundleURL: bundleURL, camera: video.id) { row in
                func positive(_ name: String) -> Double? { row.number(name).flatMap { $0 > 0 ? $0 : nil } }
                iso.add(positive("iso_exact") ?? positive("iso"))
                exposure.add(positive("exposure_s") ?? positive("exposure"))
                aperture.add(positive("aperture"))
                focus.add(SetReport.distance(row.number("focus_dist_m")))
                kelvin.add(positive("cct_k"))
                tint.add(row.number("tint"))
                timecode = timecode ?? row.text("timecode")
                if let t = row.number("t_host") ?? row.number("t") {
                    start = start ?? t
                    end = t
                }
                frames += 1
                if row.number("ae_locked") == 1 { exposureLocked += 1 }
                if row.number("af_locked") == 1 { focusLocked += 1 }
                if row.number("awb_locked") == 1 { balanceLocked += 1 }
            }
            timecode = PackFrameRate(video.fps).validTimecode(timecode)
            if frames > 0 {
                let held = [("exposure", exposureLocked), ("focus", focusLocked), ("white balance", balanceLocked)]
                    .filter { $0.1 == frames }.map(\.0).joined(separator: ", ")
                locks = held.isEmpty ? nil : held.prefix(1).uppercased() + held.dropFirst()
            }
            guard let start, let end else { return }
            let interval = SafeNumber.fpsRange.contains(video.fps) ? 1 / video.fps : 0
            duration = SafeNumber.double(end - start + interval, in: SafeNumber.secondsRange)

            // Gravity's share along the screen axis is how far the camera points up or down.
            let direction: Double = video.id == "face" ? -1 : 1
            CaptureTables.forEachRow(in: bundleURL.appending(path: "attitude.csv")) { row in
                guard let t = row.number("t"), t >= start, t <= end,
                      let x = row.number("gravity_x"), let y = row.number("gravity_y"), let z = row.number("gravity_z") else { return }
                let length = (x * x + y * y + z * z).squareRoot()
                guard length > 0.1 else { return }
                tilt.add(asin(max(-1, min(1, z / length))) * 180 / .pi * direction)
            }
        }
    }
}
