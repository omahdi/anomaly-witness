import SwiftUI

/// The words on the project screens. Each checklist line says what the capture gives the edit.
enum ProjectText {
    static let nothingYet = "Nothing recorded yet"

    static func title(_ kind: ProjectChecklistKind) -> String {
        switch kind {
        case .footage: "Footage"
        case .lighting: "Lighting"
        case .scan: "3D Scan"
        case .cleanPlate: "Clean Plate"
        case .markers: "Markers"
        case .lensCalibration: "Lens Calibration"
        }
    }

    static func purpose(_ row: ProjectChecklistRow) -> String {
        switch row.kind {
        case .footage: "The shot you’ll add effects to."
        case .lighting where row.state == .partial:
            "Light from the 3D scan. An HDRI gives sharper reflections."
        case .lighting: "A 360° picture of the light here, so 3D objects match the room."
        case .scan: "The room’s shape and light, so 3D objects sit in it."
        case .cleanPlate: "The shot with nobody in it, so you can remove things later."
        case .markers: "Pins in the room that show where 3D objects go."
        case .lensCalibration: "How your lens bends straight lines, so 3D lines up. Do it once."
        }
    }

    static func verb(_ kind: ProjectChecklistKind) -> String {
        switch kind {
        case .footage: "Film"
        case .lighting, .cleanPlate: "Shoot"
        case .scan: "Scan"
        case .markers: "Place"
        case .lensCalibration: "Start"
        }
    }

    static func state(_ state: ProjectChecklistState) -> String {
        switch state {
        case .todo: "Not captured"
        case .partial: "Partly captured"
        case .done: "Done"
        case .skipped: "Skipped"
        }
    }

    static func explainer(_ kind: ProjectChecklistKind) -> Explainer {
        switch kind {
        case .footage: .bothCameras
        case .lighting: .hdri
        case .scan: .scan3D
        case .cleanPlate: .cleanPlate
        case .markers: .previz
        case .lensCalibration: .lensCalibration
        }
    }

    static func title(_ extra: ProjectExtra) -> String {
        switch extra {
        case .objectScan: "Object Scan"
        case .faceScan: "Face Scan"
        case .colorChart: "Color Chart"
        }
    }

    /// "2 takes", or "5 recordings" once scans or light are in there too.
    static func count(_ recordings: [RecordingBundle]) -> String {
        let takes = recordings.allSatisfy { $0.hasVideo && !$0.isScan }
        let noun = takes ? "take" : "recording"
        return "\(recordings.count) \(recordings.count == 1 ? noun : noun + "s")"
    }

    /// "2 takes · 0:06 · 48 MB"
    static func facts(_ summary: ProjectSummary, showsSize: Bool = true) -> String {
        guard !summary.recordings.isEmpty else { return nothingYet }
        var parts = [count(summary.recordings)]
        if summary.totalSeconds >= 1 { parts.append(Formatters.duration(summary.totalSeconds)) }
        if showsSize { parts.append(Formatters.bytes(summary.totalBytes)) }
        return parts.joined(separator: " · ")
    }

    /// What the project holds beside its takes, in words. Lens calibration belongs to the phone, not to a project.
    static func contents(_ summary: ProjectSummary) -> String? {
        let words = summary.checklist.compactMap { row -> String? in
            guard row.kind != .footage, row.kind != .lensCalibration else { return nil }
            switch row.state {
            case .done: return title(row.kind)
            case .partial: return "Some \(title(row.kind).lowercased())"
            case .todo, .skipped: return nil
            }
        }
        return words.isEmpty ? nil : words.joined(separator: " · ")
    }

    /// Hidden when the project is already named for that day.
    static func date(_ summary: ProjectSummary) -> String? {
        let day = RecordingFacts.day(summary.lastActivity)
        return summary.project.name.hasPrefix(day) ? nil : day
    }
}