import Foundation

// MARK: - Browse Files

struct BundleFileItem: Identifiable, Equatable, Hashable, Sendable {
    var id: String { relPath }
    var relPath: String
    var url: URL
    var sizeBytes: Int64
    /// Plain name, such as "Front camera". Falls back to the file name.
    var title: String
    var fileName: String { url.lastPathComponent }
}

struct BundleFileGroup: Identifiable, Equatable, Sendable {
    enum Kind: String, CaseIterable, Identifiable, Sendable {
        case video, depth3D, light, audio, motion, metadata

        /// First match wins. `relPath` uses forward slashes.
        init(relPath: String) {
            let path = relPath.lowercased()
            let name = path.split(separator: "/").last.map(String.init) ?? path
            let ext = name.split(separator: ".").last.map(String.init) ?? ""
            let models: Set<String> = ["obj", "ply", "glb", "usdz", "arexperience"]
            let motion: Set<String> = ["path.csv", "attitude.csv", "imu.csv", "height.csv"]
            if path.hasPrefix("hdri/") || path.hasPrefix("plates/") || name == "lighting.csv" {
                self = .light
            } else if ext == "mov" || ext == "mp4" {
                self = .video
            } else if path.hasPrefix("audio/") {
                self = .audio
            } else if name.contains("_depth") || models.contains(ext) || path.hasPrefix("scan/face")
                        || name == "planes.json" || name.hasPrefix("room_disparity")
                        || ["scan/keyframes/", "scan/object/", "scan/roomplan/"].contains(where: path.hasPrefix) {
                self = .depth3D
            } else if motion.contains(name) || path.hasPrefix("sensors/") || path.hasPrefix("survey/") {
                self = .motion
            } else {
                self = .metadata
            }
        }

        var id: String { rawValue }
        var label: String {
            switch self {
            case .video: "Video"
            case .depth3D: "Depth & 3D"
            case .light: "Light"
            case .audio: "Audio"
            case .motion: "Motion & Sensors"
            case .metadata: "Metadata"
            }
        }
        var symbol: String {
            switch self {
            case .video: "film"
            case .depth3D: "cube"
            case .light: "sun.max"
            case .audio: "waveform"
            case .motion: "gyroscope"
            case .metadata: "doc.text"
            }
        }
    }

    var id: String { kind.id }
    var kind: Kind
    var items: [BundleFileItem]
    var sizeBytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
}

// MARK: - What a recording can really export

struct ExportAvailability: Equatable, Sendable {
    /// Camera data that belongs to the exported video, not merely present somewhere in the recording.
    enum CameraTrack: String, Sendable { case position, rotationOnly, none }
    /// Measured plans come from a Room scan. A slice is cut from a 3D mesh and gives overall size only.
    enum FloorPlan: String, Sendable { case measured, slice, none }

    var cameraTrack: CameraTrack = .none
    var hasVideo = false
    var isHDRVideo = false
    var hasMesh = false
    var hasAudio = false
    var floorPlan: FloorPlan = .none
    var hasFaceCapture = false
    var hasEXR = false
    var hasRadiance = false
    var canExportUSDZ = false
    var canExportCOLMAP = false
    var hasLocationData = false
    var totalBytes: Int64 = 0

    func allows(_ format: ExportFormat) -> Bool {
        switch format {
        case .witnessBundle, .rawZip, .setReportPDF, .setReportCSV: true
        case .photosRec709, .photosAgX: hasVideo
        case .photosHDR: hasVideo && isHDRVideo
        case .vfxPackZip, .afterEffectsZip, .premiereZip, .resolveZip, .finalCutZip: hasVideo
        case .blenderZip, .houdiniZip, .openUSDZip, .nukeZip: hasVideo || hasMesh
        case .meshUSDZ: canExportUSDZ
        case .meshGLB, .meshPLY, .meshOBJ: hasMesh
        case .colmap3DGS: canExportCOLMAP
        case .hdriEXR: hasEXR
        case .hdriHDR: hasRadiance
        case .audioStems: hasAudio
        case .floorPlanPDF, .floorPlanSVG: floorPlan != .none
        case .liveLinkFaceCSV: hasFaceCapture
        }
    }

    func title(for format: ExportFormat) -> String {
        guard floorPlan == .slice else { return format.label }
        switch format {
        case .floorPlanPDF: return "LiDAR Slice (PDF)"
        case .floorPlanSVG: return "LiDAR Slice (SVG)"
        default: return format.label
        }
    }

    /// Honest one-line summary of the camera data inside an app export.
    var cameraLine: String? {
        switch cameraTrack {
        case .position: "Camera position and rotation"
        case .rotationOnly: "Camera rotation only"
        case .none: nil
        }
    }

    /// Rows shown before More Apps & Formats, most useful first. Never returns an unavailable format.
    func topPicks(for setup: AppSetupMode, isScan: Bool) -> [ExportFormat] {
        let order: [ExportFormat]
        if isScan || (setup == .scan && (canExportUSDZ || hasMesh || floorPlan != .none)) {
            order = [.meshUSDZ, .floorPlanPDF, .blenderZip, .houdiniZip, .rawZip]
        } else if setup == .companion {
            order = [.afterEffectsZip, .blenderZip, .premiereZip, .houdiniZip, .rawZip]
        } else {
            order = [.blenderZip, .afterEffectsZip, .premiereZip, .houdiniZip, .rawZip]
        }
        return order.filter(allows)
    }
}

// MARK: - Plain names

extension RecordingBundle {
    var isScan: Bool { !parts.contains("take") && (hasMesh || hasRoomPlan || hasObjectScan || hasFaceScan) }
    var isLightOnly: Bool { !hasVideo && !isScan && (hasHDRI || hasCleanPlate) }

    /// The person's name for it, then the slate, then a plain description. An untouched slate is not shown
    /// to people who never opened it.
    func displayTitle(for setup: AppSetupMode) -> String {
        if let title, !title.isEmpty { return title }
        let slate = slateCode ?? ""
        if !slate.isEmpty, setup == .companion || !slate.hasPrefix("SC01-A ") { return slate }
        if hasRoomPlan && isScan { return "Room Scan" }
        if hasObjectScan && isScan { return "Object Scan" }
        if hasFaceScan && isScan { return "Face Scan" }
        if isScan { return "3D Scan" }
        if isLightOnly { return hasHDRI ? "Light Capture" : "Clean Plate" }
        if !hasVideo { return "Sound" }
        if let take = slate.split(separator: " ").last, take.hasPrefix("T"), let number = Int(take.dropFirst()) {
            return "Take \(number)"
        }
        return "Take"
    }

    /// What was captured, in words: "Back camera · 3D · Light".
    var contentsLine: String {
        var words: [String] = []
        if hasBothCameras {
            words.append("Both cameras")
        } else {
            switch mainKind {
            case "phone front": words.append("Front camera")
            case "phone back": words.append("Back camera")
            case "other camera": words.append("With main camera")
            default: break
            }
        }
        if hasMesh || hasRoomPlan || hasObjectScan { words.append("3D") } else if hasDepth { words.append("Depth") }
        if hasHDRI { words.append("Light") }
        if words.isEmpty { words.append(hasRoomTone || hasIR ? "Sound" : "Recording") }
        return words.joined(separator: " · ")
    }
}
