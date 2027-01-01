import Foundation
import Observation
import CoreVideo
import CoreMedia
import CoreGraphics
import UIKit
import simd
import os

// MARK: - Modes & State Machine

enum CaptureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case take
    case doItAll = "doitall"
    case dual
    case scan
    case hdri
    case audio

    var id: String { rawValue }
    var label: String {
        switch self {
        case .take: "Take"
        case .doItAll: "Do It All"
        case .dual: "Dual"
        case .scan: "Scan"
        case .hdri: "HDRI"
        case .audio: "Audio"
        }
    }
    var symbol: String {
        switch self {
        case .take: "video"
        case .doItAll: "sparkles.rectangle.stack"
        case .dual: "rectangle.on.rectangle"
        case .scan: "cube"
        case .hdri: "sun.max"
        case .audio: "waveform"
        }
    }
}

enum ScanSubmode: String, Codable, CaseIterable, Identifiable, Sendable {
    case lidar, object, room, face
    var id: String { rawValue }
    var label: String {
        switch self {
        case .lidar: "LiDAR"
        case .object: "Object"
        case .room: "Room"
        case .face: "Face"
        }
    }
}

enum HDRISubmode: String, Codable, CaseIterable, Identifiable, Sendable {
    case probe, cleanPlate = "clean", chart
    var id: String { rawValue }
    var label: String {
        switch self {
        case .probe: "360° Probe"
        case .cleanPlate: "Clean Plate"
        case .chart: "Chart / Ball"
        }
    }
}

enum AudioSubmode: String, Codable, CaseIterable, Identifiable, Sendable {
    case wild, ir, console

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = AudioSubmode(rawValue: raw) ?? .wild
    }

    var id: String { rawValue }
    var label: String {
        switch self {
        case .wild: "Wild Track"
        case .ir: "Clap IR"
        case .console: "Mics"
        }
    }
}

enum DoItAllStep: String, Codable, CaseIterable, Identifiable, Sendable {
    case scan, hdri, take, cleanPlate
    var id: String { rawValue }
    var label: String {
        switch self {
        case .scan: "3D Scan"
        case .hdri: "HDRI"
        case .take: "Take"
        case .cleanPlate: "Clean Plate"
        }
    }
    var shortLabel: String {
        switch self {
        case .scan: "Scan"
        case .hdri: "HDRI"
        case .take: "Take"
        case .cleanPlate: "Plate"
        }
    }
    var instruction: String {
        switch self {
        case .scan: "Turn slowly around the room and tilt up once."
        case .hdri: "Capture the lighting dome from the subject's spot."
        case .take: "Frame the shot and roll. Tap to drop VFX markers."
        case .cleanPlate: "Clear the frame and hold steady for a matched plate."
        }
    }
}

struct DoItAllState: Equatable, Sendable {
    var active = false
    var steps: [DoItAllStep] = DoItAllStep.allCases
    var currentIndex = 0
    var completed: Set<DoItAllStep> = []
    var skipped: Set<DoItAllStep> = []
    var bundleURL: URL?
    var bundleName: String = ""

    var current: DoItAllStep? { steps.indices.contains(currentIndex) ? steps[currentIndex] : nil }
    var isFinished: Bool { active && currentIndex >= steps.count }

    func availableSteps(for gear: Gear) -> [DoItAllStep] {
        let requested = steps.isEmpty ? DoItAllStep.allCases : steps
        let available = requested.filter { $0 != .scan || gear.supports(.lidar) }
        return available.isEmpty ? [.take] : available
    }
}

/// Exclusive hardware camera/session owner (ARKit, AVCapture, ObjectCapture, RoomPlan never overlap).
enum SessionOwner: Equatable, Sendable {
    case none
    case transitioning(to: String)
    case avCapture(multiCam: Bool)
    case avPhoto(HDRISubmode)
    case arWorld(purpose: String) // "film", "scan", "survey", "hdri"
    case arFace
    case objectCapture
    case roomPlan
    case lensCalibration
    case audioOnly
    case simulator(String)

    var label: String {
        switch self {
        case .none: "Idle"
        case .transitioning(let to): "Switching → \(to)"
        case .avCapture(let m): m ? "Multi-Cam" : "Camera"
        case .avPhoto(let s): s.label
        case .arWorld(let p): "ARKit (\(p))"
        case .arFace: "Face Tracking"
        case .objectCapture: "Object Capture"
        case .roomPlan: "RoomPlan"
        case .lensCalibration: "Calibration"
        case .audioOnly: "Audio"
        case .simulator(let s): "Sim (\(s))"
        }
    }
}

enum CapturePhase: Equatable, Sendable {
    case idle
    case preparing
    case countdown(Int)
    case scanning
    case between(prompt: String)
    case recording
    case capturingPhoto(progress: Double, label: String)
    case processing(progress: Double, label: String)
    case saving(label: String)

    var isBusy: Bool {
        switch self {
        case .idle: false
        default: true
        }
    }
    var isActivelyRecording: Bool {
        switch self {
        case .recording, .scanning, .capturingPhoto: true
        default: false
        }
    }
    var isWaiting: Bool {
        switch self {
        case .preparing, .saving, .processing: true
        default: false
        }
    }
}

enum PermissionState: String, Codable, Equatable, Sendable {
    case undetermined, granted, denied
}

struct PermissionsSnapshot: Equatable, Sendable {
    var camera: PermissionState = .undetermined
    var microphone: PermissionState = .undetermined
    var location: PermissionState = .undetermined
    var motion: PermissionState = .undetermined
    var speech: PermissionState = .undetermined
    var photos: PermissionState = .undetermined
}

// MARK: - Health, Drops, Verdict & Telemetry

enum HealthGrade: String, Codable, CaseIterable, Sendable {
    case clean = "CLEAN"
    case warn = "WARN"
    case drops = "DROPS"
}

struct HealthIssue: Codable, Equatable, Identifiable, Sendable {
    enum Severity: String, Codable, Sendable { case info, warn, error }
    var id: String {
        let seconds = SafeNumber.double(atSeconds ?? 0, in: SafeNumber.secondsRange) ?? 0
        let tenths = SafeNumber.int((seconds * 10).rounded(.towardZero)) ?? 0
        return "\(code)_\(stream ?? "")_\(tenths)"
    }
    var code: String
    var severity: Severity
    var title: String
    var detail: String
    var stream: String?
    var atSeconds: Double?
}

struct TakeHealth: Codable, Equatable, Sendable {
    var grade: HealthGrade = .clean
    var summary: String = "Good take. No problems found."
    var issues: [HealthIssue] = []
    var manifestVerified: Bool?
}

struct Verdict: Codable, Equatable, Sendable {
    enum Grade: String, Codable, Sendable { case good = "Good", ok = "OK", hard = "Hard to use" }
    var grade: Grade = .good
    var why: String?
    var atSeconds: Double?
    var smearUsual: Double = 0
    var smearWorst: Double = 0
    var darkShare: Double = 0
    var lostShare: Double = 0
    var laserReach: Double?
    var inside: Bool = false
}

struct DropEvent: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable {
        case captureDrop = "capture_drop"
        case writerNotReady = "writer_not_ready"
        case ptsGap = "pts_gap"
        case ringOverflow = "ring_overflow"
        case thermalShed = "thermal_shed"
        case ignoredBoundary = "ignored_boundary"
    }
    var id: String { "\(stream)_\(expectedSeq)_\(kind.rawValue)_\(tHost)" }
    var stream: String
    var tHost: Double
    var tRawPTS: Double
    var expectedSeq: Int
    var kind: Kind
    var reason: String
    var reasonInfo: String
    var gapFrames: Int
}

struct StreamDropStats: Codable, Equatable, Identifiable, Sendable {
    var id: String { stream }
    var stream: String
    var nominalFPS: Double
    var writtenFrames: Int
    var expectedSlots: Int
    var droppedFrames: Int
    var boundaryIgnored: Int
    var thermalShed: Int
    var minDtMs: Double
    var medianDtMs: Double
    var maxDtMs: Double
    var firstTHost: Double
    var lastTHost: Double
    var reasons: [String: Int]

    var achievedFPS: Double {
        if writtenFrames > 1, firstTHost.isFinite, lastTHost.isFinite {
            let span = lastTHost - firstTHost
            if span.isFinite, span > 0 {
                let fps = Double(writtenFrames - 1) / span
                if fps.isFinite { return fps }
            }
        }
        guard medianDtMs.isFinite, medianDtMs > 0 else { return 0 }
        return 1000.0 / medianDtMs
    }
}

/// A class, so views observe each field on its own. As a struct on the store, every write rebuilt every view that
/// read any part of it, several times a second.
@MainActor
@Observable
final class LiveTelemetry {
    var thermalLevel: Int = 0 // 0 nominal, 1 fair, 2 serious, 3 critical
    var pressureLevel: String = "nominal"
    var pressureFactors: [String] = []
    var batteryLevel: Float = 1.0
    var batteryCharging: Bool = false
    var freeBytes: Int64 = 128_000_000_000
    var totalBytes: Int64 = 512_000_000_000
    var remainingSeconds: Double = 3600
    var isRemainingTimeKnown = false
    var writeSpeedMBps: Double = 0
    var estimatedMBps: Double = 24
    var bufferPressure: Double = 0 // 0...1
    var hardwareCost: Double = 0
    var systemPressureCost: Double = 0
    var liveDropsTotal: Int = 0
    var liveMainDrops: Int = 0
    var liveDropsByStream: [String: Int] = [:]
    var trackingState: Int = 2 // 0 unavailable, 1 limited, 2 normal
    var trackingReason: String = ""
    // Not observed: they change on every tick, and the level draws from `MeterHub`.
    @ObservationIgnored var pitchDeg: Double = 0
    @ObservationIgnored var rollDeg: Double = 0
    @ObservationIgnored var yawDeg: Double = 0
    @ObservationIgnored var headingDeg: Double?
    var cameraHeightM: Double?
    var exposureShifted: Bool = false
    var lensSmudged: Bool = false
    var timecode: String = "00:00:00:00"
    var timecodeLocked: Bool = false
    var timecodeSourceName: String = "RTC"
    var externalSyncActive: Bool = false
    var storageIsExternal: Bool = false
    var storageName: String = "iPhone"
    var activeColor: ColorDescriptor.Space = .appleLog
    var activeFallbackNote: String?
    var proVideoStorageRemainingBytes: Int64?
}

struct CameraReading: Equatable, Sendable {
    var iso: Double = 200
    var exposureSeconds: Double = 1.0 / 60.0
    var aperture: Double = 1.6
    var lensPosition: Double = 0.65
    var focusDistanceM: Double? = 1.8
    var focusDistanceSource: String = "estimated"
    var kelvin: Double = 5600
    var tint: Double = 0
    var wbGains: SIMD3<Float> = SIMD3<Float>(1.9, 1.0, 1.6)
    var evOffset: Double = 0
    var aeLocked: Bool = false
    var awbLocked: Bool = false
    var afLocked: Bool = false
    var focalLength35mm: Double = 24
    var activeStabilization: Int = 0
    var resolution: CGSize = CGSize(width: 3840, height: 2160)
    var fps: Double = 30
    var colorSpace: ColorDescriptor.Space = .appleLog
    var range: ColorDescriptor.Range = .tv
    var bitDepth: Int = 10
    var chromaSubsampling: String = "4:2:0"
    var readoutMs: Double?
    var readoutAxis: String = "top_to_bottom"
    var readoutSource: String = "unmeasured"

    var shutterLabel: String {
        guard exposureSeconds > 0, exposureSeconds.isFinite else { return "—" }
        if exposureSeconds >= 0.5 { return String(format: "%.1fs", exposureSeconds) }
        return "1/\(max(1, Int((1.0 / exposureSeconds).rounded())))"
    }
    var apertureLabel: String { String(format: "ƒ/%.1f", aperture) }
}

struct CoachHint: Equatable, Identifiable, Sendable {
    enum Tone: String, Sendable { case neutral, warn, alert, good }
    var id: String
    var text: String
    var tone: Tone = .neutral
    var actionLabel: String?
    var actionID: String?
}

struct PostTakeBanner: Equatable, Identifiable, Sendable {
    let id = UUID()
    var recording: RecordingBundle
    var health: TakeHealth
    var verdict: Verdict?
    var offerScanAfter: Bool = false
    var expiresAt: Date = Date().addingTimeInterval(8)
    var scriptID: String? = nil
    var scriptTitle: String? = nil
    var scriptTakeNumber: Int? = nil
}

struct VFXMarker: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var tHost: Double
    var relativeSeconds: Double
    var kind: String // "marker", "slate", "chirp", "exposure_shift", "cue", "drop"
    var label: String
}

// MARK: - Clock & Sun

struct ClockSyncReport: Codable, Equatable, Sendable {
    struct Anchor: Codable, Equatable, Sendable {
        var tHost: Double
        var tSync: Double
        var offsetS: Double
        var relativeRate: Double
        /// Optional `CMClock` epoch tag (e.g. `"sync-1"`, `"host"`) so `driftPpm` never diffs across clocks.
        var clockID: String? = nil
    }
    struct NTPInfo: Codable, Equatable, Sendable {
        var server: String
        var offsetS: Double
        var rttS: Double
        var stratum: Int
        var queriedAtUnixS: Double
    }
    var canonicalClock: String = "mach_absolute_time_cmclock_host"
    var machContinuousMinusAbsoluteS: Double = 0
    var wallClockUnixStartS: Double = 0
    var wallClockHostStartS: Double = 0
    var wallClockBracketS: Double = 0
    var arMinusHostS: Double?
    var ntp: NTPInfo?
    var timecodeStart: String?
    var timecodeSource: String?
    var anchors: [Anchor] = []

    var driftPpm: Double? {
        guard anchors.count >= 2 else { return nil }
        var spans: [String: (first: Anchor, last: Anchor)] = [:]
        for a in anchors where a.tHost.isFinite && a.offsetS.isFinite {
            let key = a.clockID ?? ""
            if var cur = spans[key] {
                if a.tHost < cur.first.tHost { cur.first = a }
                if a.tHost > cur.last.tHost { cur.last = a }
                spans[key] = cur
            } else {
                spans[key] = (a, a)
            }
        }
        let nonHost = spans.filter { $0.key != "host" }
        let pool = nonHost.isEmpty ? spans : nonHost
        guard let best = pool.values
            .filter({ $0.last.tHost - $0.first.tHost > 1.0 })
            .max(by: { ($0.last.tHost - $0.first.tHost) < ($1.last.tHost - $1.first.tHost) }) else {
            return nil
        }
        let dt = best.last.tHost - best.first.tHost
        let ppm = ((best.last.offsetS - best.first.offsetS) / dt) * 1_000_000.0
        return ppm.isFinite ? ppm : nil
    }
}

struct SunPositionInfo: Codable, Equatable, Sendable {
    var timestampISO: String
    var latitude: Double
    var longitude: Double
    var altitudeM: Double
    /// Degrees clockwise from true north [0, 360).
    var azimuthDeg: Double
    /// Apparent elevation above horizon in degrees (refraction-corrected).
    var elevationDeg: Double
    var zenithDeg: Double
    var sunriseUTC: String?
    var sunsetUTC: String?
    var solarNoonUTC: String?
    var phase: String // "day", "golden_hour", "blue_hour", "civil_twilight", "night"
    /// Unit vector pointing toward the sun in East-North-Up (ENU).
    var directionENU: [Double]
    /// Unit vector in ARKit Y-up world space when true heading is known.
    var directionWorldYUp: [Double]?
    var trueHeadingDeg: Double?
}

// MARK: - Audio, Wild Track & IR

enum AudioDistinctness: String, Codable, Sendable {
    case distinct
    case identicalHWMux = "identical_hw_mux"
    case single
    case unverified

    var label: String {
        switch self {
        case .distinct: "Distinct"
        case .identicalHWMux: "Identical (iOS mux)"
        case .single: "Single mic"
        case .unverified: "Checking…"
        }
    }
}

struct AudioChannelMeter: Equatable, Identifiable, Sendable {
    var id: String // "front", "back", "L", "R", "W", "Y", "Z", "X", "ch1"...
    var label: String // "F", "B", "L", "R", ...
    var role: String // "Talent (Front)", "Room (Back)", ...
    var peakDBFS: Float = -96
    var peakHoldDBFS: Float = -96
    var rmsDBFS: Float = -96
    var lufsM: Float = -96
    var lufsS: Float = -96
    var clipped: Bool = false
    var clippedSamples: Int = 0
}

struct AudioMeterSnapshot: Equatable, Sendable {
    var channels: [AudioChannelMeter] = []
    var correlation: Float = 0 // -1...+1 between front & back (or L & R)
    var frontBackDiffDB: Float = 0
    var distinctness: AudioDistinctness = .unverified
    var integratedLUFS: Float = -96
    var sampleRate: Double = 48_000
    var bitDepth: Int = 24
    var activeStrategy: String = "FOA → Front/Back"
    var timestamp: Double = 0
}

struct AudioRouteInfo: Equatable, Sendable {
    var inputName: String = "iPhone Microphone"
    var portType: String = "BuiltInMic"
    var isExternal: Bool = false
    var availableDataSources: [String] = []
    var selectedDataSource: String = "Front"
    var supportedPolarPatterns: [Setup.Sound.Polar] = [.omnidirectional, .cardioid, .subcardioid]
    var selectedPolarPattern: Setup.Sound.Polar = .cardioid
    var maxChannels: Int = 4
    var activeChannels: Int = 2
    var sampleRate: Double = 48_000
    var isInputGainSettable: Bool = false
    var inputGain: Float = 0.5
    var inputLatencyMs: Double = 0
    var outputLatencyMs: Double = 0
    var activeMicMode: String = "standard" // "standard", "wideSpectrum", "voiceIsolation"
    var supportsFOA: Bool = false
    var supportsStereo: Bool = true
    var hardwareNote: String = ""
}

struct RoomToneSpike: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var atSeconds: Double
    var peakDBFS: Float
    var deltaAboveFloorDB: Float
}

struct RoomToneSnapshot: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case idle, countdown, recording, done, failed }
    var phase: Phase = .idle
    var countdownRemaining: Int = 0
    var targetSeconds: Double = 15
    var elapsedSeconds: Double = 0
    var noiseFloorDBFS: Float = -96
    var currentRMSDBFS: Float = -96
    var peakDBFS: Float = -96
    var lufsM: Float = -96
    var lowBandDB: Float = -96  // < 200 Hz (HVAC/hum)
    var midBandDB: Float = -96  // 200–2500 Hz
    var highBandDB: Float = -96 // > 2500 Hz (hiss)
    var spikes: [RoomToneSpike] = []
    var historyDB: [Float] = [] // recent 10 Hz RMS trace
    var savedPath: String?
    var attachedBundleName: String?
    var errorMessage: String?

    var isClean: Bool { spikes.isEmpty && noiseFloorDBFS < -35 }
}

struct WildTrackInfo: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var filename: String
    var tag: String
    var note: String
    var durationSeconds: Double
    var startTHost: Double
    var peakDBFS: Float
    var rmsDBFS: Float
    var lufsI: Float
}

struct IRSnapshot: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case idle, armed, capturing, analyzing, done, failed }
    enum Method: String, Codable, CaseIterable, Sendable { case clap, sweep }
    var phase: Phase = .idle
    var method: Method = .clap
    var elapsedSeconds: Double = 0
    var peakDBFS: Float = -96
    var noiseFloorDBFS: Float = -96
    var snrDB: Float = 0
    var edtSeconds: Double?
    var t20Seconds: Double?
    var t30Seconds: Double?
    var rt60Seconds: Double?
    /// Octave-band RT60 keyed by Hz string ("250", "500", "1000", "2000", "4000").
    var octaveRT60: [String: Double] = [:]
    /// Normalized Schroeder energy decay curve in dB (0 down to -60), ~100 samples.
    var decayCurveDB: [Float] = []
    var decayDurationS: Double = 0
    var qualityNote: String = ""
    var savedPath: String?
    var impulseTHost: Double?
}

// MARK: - 3D Scan, Object Capture, RoomPlan, HDRI, Survey, Flicker, Calibration

struct ScanProgress: Equatable, Sendable {
    var azimuthBins: [Bool] = Array(repeating: false, count: 8) // 8 × 45°
    var lookedUp: Bool = false
    var lookedDown: Bool = false
    var vertexCount: Int = 0
    var triangleCount: Int = 0
    var meshAnchorCount: Int = 0
    var keyframeCount: Int = 0
    var lampBracketCount: Int = 0
    var depthFrameCount: Int = 0
    var faceFrameCount: Int = 0
    var seesFace: Bool = false
    var highConfidenceRatio: Double = 0
    var coverageFraction: Double = 0
    var elapsedSeconds: Double = 0
    var trackingLabel: String = "Ready"
    var worldMappingStatus: String = "notAvailable"
    var cameraGrainIntensity: Float = 0
    var ambientLumens: Double = 1000
    var ambientKelvin: Double = 5600
    var estimatedAreaM2: Double = 0
    /// Live top-down / wireframe preview points (normalized or metres in Y-up) for HUD.
    var statusNote: String = ""
}

struct ObjectCaptureSnapshot: Equatable, Sendable {
    enum Stage: String, Sendable {
        case unsupported, idle, ready, detecting, capturing, passDone, reconstructing, completed, failed
    }
    var stage: Stage = .idle
    var shotsTaken: Int = 0
    var maxShots: Int = 200
    var passCount: Int = 1
    var feedback: [String] = []
    var reconstructionProgress: Double = 0
    var canCaptureShot: Bool = false
    var isAutoCapture: Bool = true
    var outputURL: URL?
    var errorMessage: String?
}

struct RoomPlanSnapshot: Equatable, Sendable {
    enum Stage: String, Sendable { case unsupported, idle, scanning, processing, completed, failed }
    var stage: Stage = .idle
    var wallCount: Int = 0
    var doorCount: Int = 0
    var windowCount: Int = 0
    var objectCount: Int = 0
    var floorAreaM2: Double = 0
    var ceilingHeightM: Double = 0
    var outputURL: URL?
    var errorMessage: String?
}

struct HDRISector: Equatable, Identifiable, Sendable {
    let id: Int
    /// Azimuth degrees [0, 360), elevation degrees [-90, 90].
    let azimuthDeg: Double
    let elevationDeg: Double
    var captured: Bool = false
}

struct HDRIProgress: Equatable, Sendable {
    var sectors: [HDRISector] = HDRIProgress.defaultSectors
    var currentAzimuthDeg: Double = 0
    var currentElevationDeg: Double = 0
    var nearestSectorID: Int? = 0
    var alignedToTarget: Bool = false
    var capturedCount: Int { sectors.filter(\.captured).count }
    var coverageFraction: Double { sectors.isEmpty ? 0 : Double(capturedCount) / Double(sectors.count) }
    var hasARProbe: Bool = false
    var isStitching: Bool = false
    var stitchProgress: Double = 0
    var dynamicRangeEV: Double = 0
    var dominantLightKelvin: Double = 5600
    var cleanPlateCount: Int = 0
    var chartCount: Int = 0
    var lastPreviewImage: UIImage?
    var matchedTakeName: String?
    var statusNote: String = ""

    static let defaultSectors: [HDRISector] = {
        var out: [HDRISector] = []
        var i = 0
        // 8 horizon + 4 upper (+45°) + 1 zenith (+82°) + 1 nadir (-70°) = 14 quick shots
        for k in 0..<8 { out.append(HDRISector(id: i, azimuthDeg: Double(k) * 45, elevationDeg: 0)); i += 1 }
        for k in 0..<4 { out.append(HDRISector(id: i, azimuthDeg: Double(k) * 90 + 22.5, elevationDeg: 45)); i += 1 }
        out.append(HDRISector(id: i, azimuthDeg: 0, elevationDeg: 82)); i += 1
        out.append(HDRISector(id: i, azimuthDeg: 0, elevationDeg: -65))
        return out
    }()
}

struct SurveyPoint: Codable, Equatable, Identifiable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case point, floor, origin, aCam, actor, prop
        var label: String {
            switch self {
            case .point: "Point"
            case .floor: "Floor"
            case .origin: "Origin"
            case .aCam: "A-Cam"
            case .actor: "Actor"
            case .prop: "Prop"
            }
        }
    }
    var id = UUID()
    var label: String
    var kind: Kind = .point
    var position: SIMD3<Float> // ARKit Y-up metres
    var screenPoint: CGPoint? // normalized 0...1 when projected on screen
    var tHost: Double
    var confidence: Int = 2 // 0..2
}

struct SurveySnapshot: Equatable, Sendable {
    var active = false
    var points: [SurveyPoint] = []
    /// Room metres (Y up) to the upright picture, 0...1 from its top left, before dividing by w.
    /// Nil when unknown.
    var roomToPicture: simd_float4x4?
    var floorY: Float?
    var cameraHeightM: Double?
    var reticleDistanceM: Double?
    var reticleHitValid: Bool = false
    var totalPathM: Double = 0
    var lastSegmentM: Double?
    var polygonAreaM2: Double?
    var useImperial: Bool = false
}

struct FlickerReading: Codable, Equatable, Sendable {
    var isAnalyzing: Bool = false
    var detectedHz: Double? // e.g. 100, 120, 240, 400
    var mainsHz: Int? // 50 or 60
    var modulationPercent: Double = 0
    var severity: String = "none" // "none", "low", "moderate", "severe"
    var systemFlickerSignal: Bool = false // iOS 27 AVCaptureDeviceExposureSignal.flicker
    var recommendedShutters: [Int] = [] // denominators 1/N
    var spectrum: [Float] = [] // normalized 0..1 bins for 40..400 Hz
    var note: String = "Point at a light or lit wall."
}

struct LensCalibrationSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String // deviceType rawValue
    var displayName: String
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float
    var refWidth: Int
    var refHeight: Int
    var pixelSizeMM: Float
    var focalLength35mm: Double
    var minFocusDistanceMM: Int
    var lutEntries: Int
    var maxDistortion: Float
    var translationMM: [Float]
    var readoutMs: Double?
    var readoutAxis: String
    var readoutSign: Int
    var readoutSource: String // "measured_profile", "user_calibrated", "unmeasured"
}

// MARK: - Slate, Tracking Markers, A-Cam, Prompter, Practical Light

struct SlateMetadata: Codable, Equatable, Sendable {
    var production: String = ""
    var roll: String = "A001"
    var scene: String = "01"
    var shot: String = "A"
    var take: Int = 1
    var cameraLabel: String = "W"
    var director: String = ""
    var dp: String = ""
    var vfxSup: String = ""
    var filter: String = ""
    var notes: String = ""
    var isTailSlate: Bool = false
    var isMOS: Bool = false
    var useChirp: Bool = true // true = 1–6 kHz linear sync sweep; false = 1 kHz 1-frame pop
    var showColorStrip: Bool = true
    var shotUUID: String = UUID().uuidString

    var shortCode: String { "SC\(scene)-\(shot) T\(take)" }
}

struct SlateEvent: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var tHostScheduled: Double
    var tHostFlashPresented: Double?
    var tHostAudioPeak: Double?
    var outputLatencyS: Double
    var kind: String // "head_clap", "tail_clap", "chirp", "pop"
    var timecode: String
    var scene: String
    var shot: String
    var take: Int
}

struct ACamMetadata: Codable, Equatable, Sendable {
    var body: String = ""
    var sensorWidthMM: Double = 23.3
    var sensorHeightMM: Double = 15.5
    var lensModel: String = ""
    var focalLengthMM: Double = 24
    var tStop: Double = 2.8
    var focusDistanceM: Double = 2.0
    var anamorphicSqueeze: Double = 1.0
    var ndFilter: String = "Clear"
    var diffusionFilter: String = ""
    var fps: Double = 24
    var shutterAngleDeg: Double = 180
    var iso: Int = 800
    var kelvin: Int = 5600
    var tint: Int = 0
    var colorSpace: String = "S-Log3 / S-Gamut3.Cine"
    var codec: String = "XAVC S-I 4K"
    var cameraHeightM: Double?
    var tiltDeg: Double?
    var rollDeg: Double?
    var subjectDistanceM: Double?
    var mountOffsetCM: [Double] = [0, 8, 0] // x, y, z from A-cam optical center
    var vfxTags: [String] = []
    var notes: String = ""

    struct Preset: Identifiable, Sendable {
        let id: String
        let body: String
        let sensorW: Double
        let sensorH: Double
        let colorSpace: String
        let codec: String
        let baseISO: Int
    }

    static let presets: [Preset] = [
        .init(id: "a6700", body: "Sony a6700", sensorW: 23.3, sensorH: 15.5, colorSpace: "S-Log3 / S-Gamut3.Cine", codec: "XAVC S-I 4K", baseISO: 800),
        .init(id: "fx3", body: "Sony FX3", sensorW: 35.6, sensorH: 23.8, colorSpace: "S-Log3 / S-Gamut3.Cine", codec: "XAVC S-I 4K", baseISO: 800),
        .init(id: "fx6", body: "Sony FX6", sensorW: 35.7, sensorH: 18.8, colorSpace: "S-Log3 / S-Gamut3.Cine", codec: "XAVC-I DCI 4K", baseISO: 800),
        .init(id: "a7s3", body: "Sony A7S III", sensorW: 35.6, sensorH: 23.8, colorSpace: "S-Log3 / S-Gamut3.Cine", codec: "XAVC S-I 4K", baseISO: 640),
        .init(id: "alexa35", body: "ARRI Alexa 35", sensorW: 27.99, sensorH: 19.22, colorSpace: "LogC4 / AWG4", codec: "ARRIRAW", baseISO: 800),
        .init(id: "minilf", body: "ARRI Alexa Mini LF", sensorW: 36.70, sensorH: 25.54, colorSpace: "LogC3 / AWG3", codec: "ARRIRAW", baseISO: 800),
        .init(id: "vraptor", body: "RED V-Raptor 8K VV", sensorW: 40.96, sensorH: 21.60, colorSpace: "Log3G10 / RWG", codec: "REDCODE RAW", baseISO: 800),
        .init(id: "komodo", body: "RED Komodo 6K", sensorW: 27.03, sensorH: 14.26, colorSpace: "Log3G10 / RWG", codec: "REDCODE RAW", baseISO: 800),
        .init(id: "bmpcc6k", body: "Blackmagic Cinema 6K", sensorW: 36.0, sensorH: 24.0, colorSpace: "BMD Film Gen 5", codec: "BRAW", baseISO: 400),
        .init(id: "ip18p", body: "iPhone 18 Pro", sensorW: 9.8, sensorH: 7.3, colorSpace: "Apple Log 2 / AWG", codec: "ProRes 422", baseISO: 100),
    ]

    static let allVFXTags = ["Matchmove", "Set Ext", "Clean Up", "CG Char", "Screen Rep", "Relight", "Roto", "3DGS"]
}

struct TrackingMarkerConfig: Codable, Equatable, Sendable {
    enum Background: String, Codable, CaseIterable, Sendable {
        case green, blue, black, grey18
        var label: String {
            switch self {
            case .green: "Green"
            case .blue: "Blue"
            case .black: "OLED Black"
            case .grey18: "18% Grey"
            }
        }
    }
    enum Style: String, Codable, CaseIterable, Sendable {
        case crosshairs, dots, corners, fiducial, checkerboard
        var label: String {
            switch self {
            case .crosshairs: "Cross"
            case .dots: "Dots"
            case .corners: "Corners"
            case .fiducial: "Tags"
            case .checkerboard: "Grid"
            }
        }
    }
    var background: Background = .green
    var style: Style = .crosshairs
    var columns: Int = 3
    var rows: Int = 5
    var markerSizePt: Double = 28
    var opacity: Double = 0.92
    var brightness: Double = 0.65
    var logActorTaps: Bool = true
    var locked: Bool = false
}

struct PrompterState: Equatable, Sendable {
    var script: String = ""
    var words: [String] = []
    var currentWordIndex: Int = 0
    /// Smooth fractional word index used for steady auto-scroll.
    var wordProgress: Double = 0
    var isListening: Bool = false
    var isRunning: Bool = false
    var isPaused: Bool = false
    /// True when Voice-Follow automatically fell back to Auto-Scroll (unavailable, missing model, or no permission).
    var isUsingAutoFallback: Bool = false
    /// "voice", "auto", "voice_fallback_auto", or "tap".
    var effectiveScrollMode: String = "voice"
    var beats: [ScriptBeat] = []
    var activeBeatIndex: Int? = nil
    var speechModel: SpeechModelUIState = .unknown
    var statusNote: String?
    var pendingCue: String? // "ride", "doors"
}

struct LUTItem: Identifiable, Equatable, Sendable {
    var id: String { filename }
    var filename: String
    var title: String
    var kind: CubeLUT.Kind
    var size: Int
    var url: URL
}

// MARK: - Storage, Offload, Export, Recovery, Manifest

struct StorageTarget: Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case internalDisk = "internal", externalFolder = "external", avExternal = "av_external" }
    var id: String
    var name: String
    var kind: Kind
    var url: URL?
    var freeBytes: Int64
    var totalBytes: Int64
    var isConnected: Bool
    var warnings: [String] = [] // e.g. "Slow write speed", "Encrypted"
    var measuredWriteMBps: Double?
}

struct OffloadStatus: Equatable, Sendable {
    var isRunning: Bool = false
    var urlString: String = ""
    var port: UInt16 = 0
    var pin: String = ""
    var requirePIN: Bool = true
    var activeConnections: Int = 0
    var bytesSent: Int64 = 0
    var speedMBps: Double = 0
    var errorMessage: String?
}

enum ExportFormat: String, CaseIterable, Identifiable, Sendable {
    case witnessBundle
    case photosRec709
    case photosAgX
    case photosHDR
    case vfxPackZip
    case meshUSDZ
    case meshGLB
    case meshPLY
    case meshOBJ
    case colmap3DGS
    case hdriEXR
    case hdriHDR
    case audioStems
    case rawZip, blenderZip, afterEffectsZip, premiereZip, houdiniZip
    case resolveZip, finalCutZip, openUSDZip, nukeZip
    case floorPlanPDF, floorPlanSVG, setReportPDF, setReportCSV, liveLinkFaceCSV

    var id: String { rawValue }
    var label: String {
        switch self {
        case .witnessBundle: "Original Recording (.witness)"
        case .photosRec709: "Save Video to Photos"
        case .photosAgX: "Save Video · Soft Highlights"
        case .photosHDR: "Save HDR Video"
        case .vfxPackZip: "VFX Pack (USD + AE + Blender)"
        case .meshUSDZ: "3D Model (USDZ)"
        case .meshGLB: "3D Model (GLB)"
        case .meshPLY: "3D Model (PLY)"
        case .meshOBJ: "3D Model (OBJ)"
        case .colmap3DGS: "Gaussian Splat Dataset"
        case .hdriEXR: "Light Map (EXR)"
        case .hdriHDR: "Light Map (HDR)"
        case .audioStems: "Audio"
        case .rawZip: "Raw Data"
        case .blenderZip: "Blender"
        case .afterEffectsZip: "After Effects"
        case .premiereZip: "Premiere Pro"
        case .houdiniZip: "Houdini"
        case .resolveZip: "DaVinci Resolve"
        case .finalCutZip: "Final Cut Pro"
        case .openUSDZip: "Unreal, Maya & OpenUSD"
        case .nukeZip: "Nuke"
        case .floorPlanPDF: "Floor Plan (PDF)"
        case .floorPlanSVG: "Floor Plan (SVG)"
        case .setReportPDF: "Set Report (PDF)"
        case .setReportCSV: "Set Report (CSV)"
        case .liveLinkFaceCSV: "Face Animation (CSV)"
        }
    }
    var subtitle: String {
        switch self {
        case .witnessBundle: "Opens in Witness on another iPhone"
        case .photosRec709: "Standard color, ready to share"
        case .photosAgX: "Lower contrast for bright scenes"
        case .photosHDR: "Keeps the full HDR picture"
        case .vfxPackZip: "MP4, camera & room .usda, .jsx, .py, JSON"
        case .meshUSDZ: "Opens on iPhone, iPad and Mac"
        case .meshGLB: "For Blender, Unreal and the web"
        case .meshPLY: "Points and surface with color"
        case .meshOBJ: "Works in almost every 3D app"
        case .colmap3DGS: "Photos and camera positions for COLMAP tools"
        case .hdriEXR: "Full-range 360° lighting"
        case .hdriHDR: "360° lighting for older apps"
        case .audioStems: "Every microphone, wild tracks and room echo"
        case .rawZip: "Every file from this recording"
        case .blenderZip: "Video, camera, 3D scan, lighting and sound"
        case .afterEffectsZip: "Video, camera and sound, with a setup script"
        case .premiereZip: "Synced cameras and sound on a timeline"
        case .houdiniZip: "Video, camera, 3D scan and lighting"
        case .resolveZip: "Synced cameras and sound on a timeline"
        case .finalCutZip: "Synced cameras and sound on a timeline"
        case .openUSDZip: "Camera and 3D scan as OpenUSD"
        case .nukeZip: "Video, camera and lighting"
        case .floorPlanPDF: "Walls, doors and windows with sizes"
        case .floorPlanSVG: "Editable drawing for design apps"
        case .setReportPDF: "Lens, light and slate details to print"
        case .setReportCSV: "The same details as a spreadsheet"
        case .liveLinkFaceCSV: "Expressions for Unreal Engine"
        }
    }
}

struct ExportOptions: Equatable, Sendable {
    var colmapMinSpacingM: Double = 0.20
    var colmapMinAngleDeg: Double = 12.0
    var colmapMaxFrames: Int = 120
    var colmapSharpnessPercentile: Double = 0.5
    var includeDepthInColmap: Bool = true
    var plyASCII: Bool = false
    var copyToStorageTargetID: String?
    /// Off by default. When false, coordinates are removed from the exported copy.
    var includeLocation: Bool = false
}

struct ExportProgress: Equatable, Sendable {
    var format: ExportFormat
    var fraction: Double // 0...1
    var label: String
    var outputURL: URL?
    var savedToPhotos: Bool = false
    var errorMessage: String?
    var isDone: Bool = false
}

struct RecoveryReport: Equatable, Identifiable, Sendable {
    let id = UUID()
    var bundleName: String
    var actions: [String]
    var playable: Bool
}

struct ManifestReport: Equatable, Sendable {
    enum State: String, Sendable { case missing, verifying, valid, mismatch, error }
    var state: State = .missing
    var fileCount: Int = 0
    var checkedCount: Int = 0
    var totalBytes: Int64 = 0
    var createdAt: String?
    var mismatchedFiles: [String] = []
    var missingFiles: [String] = []
    var extraFiles: [String] = []
    var progress: Double = 0
}

// MARK: - Library & Inspector Models

struct VideoStreamRef: Identifiable, Equatable, Sendable {
    var id: String // "face", "room", "back", "scan"
    var label: String
    var url: URL
    var width: Int
    var height: Int
    var fps: Double
    var codec: String
    var colorSpace: ColorDescriptor.Space
    var range: ColorDescriptor.Range
    var bitDepth: Int
    var chromaSubsampling: String
    var rotation: Int
    var rotationInFile: Int?
    var frameCount: Int
    var droppedCount: Int
    var isMain: Bool
}

struct DepthStreamRef: Identifiable, Equatable, Sendable {
    var id: String // "take/face_depth", "take/room_depth", "scan/room_depth"
    var label: String
    var binURL: URL
    var csvURL: URL
    var confidenceBinURL: URL?
    var confidenceCSVURL: URL?
    var frameCount: Int
    var width: Int
    var height: Int
    var type: String // "f16" or "f32"
}

struct AudioTrackRef: Identifiable, Equatable, Sendable {
    var id: String
    var label: String
    var role: String // "front", "back", "foa", "stereo", "external", "room_tone", "wild", "ir", "mov"
    var url: URL
    var channels: Int
    var sampleRate: Double
    var bitDepth: Int
    var durationSeconds: Double
    var peakDBFS: Float?
    var rmsDBFS: Float?
    var lufsI: Float?
    var clippedSamples: Int
}

struct RecordingBundle: Identifiable, Equatable, Hashable, Sendable {
    var id: String { url.path }
    var url: URL
    var name: String
    var date: Date
    /// Name the person gave this recording (`info.json` "title").
    var title: String? = nil
    var modeName: String
    var mainKind: String // "phone front", "phone back", "other camera", ""
    var parts: [String]
    var durationSeconds: Double
    var sizeBytes: Int64
    var formatSummary: String // e.g. "4K 30 · Log 2"
    var health: HealthGrade
    var healthSummary: String
    var verdictWord: String?
    var droppedTotal: Int
    var mainDropped: Int
    var unfinished: Bool
    var recovered: Bool
    var flagged: Bool
    var isSimulated: Bool
    var isExternal: Bool
    var hasVideo: Bool
    var hasMesh: Bool
    var hasDepth: Bool
    var hasHDRI: Bool
    var hasRoomTone: Bool = false
    var hasIR: Bool
    var hasCleanPlate: Bool
    var hasSurvey: Bool
    var hasObjectScan: Bool
    var hasRoomPlan: Bool
    var hasFaceScan: Bool
    var hasManifest: Bool
    var slateCode: String?
    var notes: String
    var primaryVideoURL: URL?
    var primaryColorSpace: ColorDescriptor.Space
    var hasBothCameras: Bool = false
    /// Additive optional script-project link fields (`info.json` version 2).
    var scriptID: String? = nil
    var scriptTitle: String? = nil
    var scriptTakeNumber: Int? = nil
    /// Optional project membership and fallback name from the recording's `info.json`.
    var projectID: String? = nil
    var projectName: String? = nil
    /// The scan supplied a lighting probe, but there is no stitched environment EXR.
    var hasScanLighting: Bool = false
}

struct RecordingDetail: Equatable, Sendable {
    var bundle: RecordingBundle
    var health: TakeHealth
    var verdict: Verdict?
    var videos: [VideoStreamRef]
    var depthStreams: [DepthStreamRef]
    var audioTracks: [AudioTrackRef]
    var audioDistinctness: AudioDistinctness
    var audioCorrelation: Float?
    var audioDiffDB: Float?
    var audioStrategy: String?
    var roomTone: RoomToneSnapshot?
    var irSnapshots: [IRSnapshot]
    var wildTracks: [WildTrackInfo]
    var streamStats: [StreamDropStats]
    var drops: [DropEvent]
    var markers: [VFXMarker]
    var slateEvents: [SlateEvent]
    var slate: SlateMetadata?
    var acam: ACamMetadata?
    var sun: SunPositionInfo?
    var clockSync: ClockSyncReport?
    var calibrations: [LensCalibrationSummary]
    var surveyPoints: [SurveyPoint]
    var cameraHeightM: Double?
    var flicker: FlickerReading?
    var manifest: ManifestReport
    var hdriPreviewURL: URL?
    var hdriEXRURL: URL?
    var hdriHDRURL: URL?
    var cleanPlateURLs: [URL]
    var meshURL: URL?
    var objectUSDZURL: URL?
    var roomPlanUSDZURL: URL?
    var scanSharesSpace: Bool
    var deviceModel: String
    var osVersion: String
    var schemaVersion: String
    var cameraMetadata: [String: [String: String]] // per camera role display key-values
    var firstHostTime: Double
    var scriptSnapshot: ScriptSnapshot? = nil
}

struct DepthFrameData: Equatable, Sendable {
    var index: Int
    var tHost: Double
    var width: Int
    var height: Int
    /// Row-major depth in metres (`0` or `NaN` = invalid).
    var metres: [Float]
    /// Optional row-major confidence `0, 1, 2`.
    var confidence: [UInt8]?
    var minM: Float
    var maxM: Float
    var validFraction: Float

    func depth(atNormalized p: CGPoint) -> (metres: Float, confidence: UInt8?)? {
        guard width > 0, height > 0 else { return nil }
        let x = min(max(Int(p.x * CGFloat(width)), 0), width - 1)
        let y = min(max(Int(p.y * CGFloat(height)), 0), height - 1)
        let i = y * width + x
        guard i < metres.count else { return nil }
        let c = confidence.flatMap { i < $0.count ? $0[i] : nil }
        return (metres[i], c)
    }
}

struct WaveformData: Equatable, Sendable {
    var trackID: String
    var durationSeconds: Double
    var sampleRate: Double
    var channels: Int
    /// Downsampled `[min, max]` pairs or peak magnitudes `0...1` per bucket (channel 0 or mixed).
    var peaks: [Float]
    var rms: [Float]
    var peakDBFS: Float
    var rmsDBFS: Float
    var lufsI: Float
    var clippedSamples: Int
    var detectedSyncOffsetsS: [Double]
}

struct CameraPoseSample: Equatable, Sendable {
    var frame: Int
    var tHost: Double
    var transform: simd_float4x4 // camera-to-world, Y-up metres, camera looks -Z
    var fx: Float
    var fy: Float
    var cx: Float
    var cy: Float
    var tracking: Int
}

struct MeshData: Equatable, Sendable {
    var vertices: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    /// Optional per-vertex sRGB 0...255.
    var colors: [SIMD3<UInt8>] = []
    /// Optional per-vertex confidence 0...2.
    var confidence: [UInt8] = []
    /// Optional per-face `ARMeshClassification.rawValue` (0..7).
    var faceClasses: [UInt8] = []
    /// 0-based triangle indices (`count == triangleCount * 3`).
    var indices: [UInt32] = []
    var poses: [CameraPoseSample] = []
    var surveyPoints: [SurveyPoint] = []
    var sunDirection: SIMD3<Float>?
    var videoRotationInFile: Int = 0
    var imageSize: CGSize = CGSize(width: 1920, height: 1080)

    var triangleCount: Int { indices.count / 3 }
    var isEmpty: Bool { vertices.isEmpty && poses.isEmpty }
    var hasColors: Bool { colors.count == vertices.count && !vertices.isEmpty }
    var hasClasses: Bool { faceClasses.count == triangleCount && triangleCount > 0 }
}

// MARK: - Zero-Copy Live Frame & Meter Hubs (thread-safe, avoids 60 Hz SwiftUI redraws)

struct LiveFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    let color: ColorDescriptor
    let tHost: Double
    let isFront: Bool
    /// Whether the viewfinder should mirror horizontally in upright space (defaults to `isFront`).
    let isMirrored: Bool
    /// Clockwise rotation in degrees to display upright for current UI orientation.
    let sensorRotationDeg: Int
    let depthBuffer: CVPixelBuffer?
    let confidenceBuffer: CVPixelBuffer?
    let sequence: UInt64
}

/// Lock-protected latest-frame mailbox connecting capture queues directly to Metal viewfinder (zero-copy).
final class LiveFrameHub: @unchecked Sendable {
    // Clearing a slot also clears the start time of its uninterrupted run of frames.
    struct FeedSnapshot: Sendable {
        let frame: LiveFrame
        let firstArrival: DispatchTime
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private struct State {
        var primary: FeedSnapshot?
        var secondary: FeedSnapshot?
        var primarySeq: UInt64 = 0
        var secondarySeq: UInt64 = 0
        var onPrimary: (() -> Void)?
        var onSecondary: (() -> Void)?
        var activeLUT: CubeLUT?
        var lutVersion: UInt64 = 0
    }

    func pushPrimary(_ pb: CVPixelBuffer, color: ColorDescriptor, tHost: Double, isFront: Bool, sensorRotationDeg: Int = 0, depth: CVPixelBuffer? = nil, confidence: CVPixelBuffer? = nil, isMirrored: Bool? = nil) {
        let mirrored = isMirrored ?? isFront
        let cb: (() -> Void)? = lock.withLockUnchecked { s in
            s.primarySeq &+= 1
            let frame = LiveFrame(pixelBuffer: pb, color: color, tHost: tHost, isFront: isFront, isMirrored: mirrored, sensorRotationDeg: sensorRotationDeg, depthBuffer: depth, confidenceBuffer: confidence, sequence: s.primarySeq)
            s.primary = FeedSnapshot(frame: frame, firstArrival: s.primary?.firstArrival ?? .now())
            return s.onPrimary
        }
        cb?()
    }

    func pushSecondary(_ pb: CVPixelBuffer, color: ColorDescriptor, tHost: Double, isFront: Bool, sensorRotationDeg: Int = 0, isMirrored: Bool? = nil) {
        let mirrored = isMirrored ?? isFront
        let cb: (() -> Void)? = lock.withLockUnchecked { s in
            s.secondarySeq &+= 1
            let frame = LiveFrame(pixelBuffer: pb, color: color, tHost: tHost, isFront: isFront, isMirrored: mirrored, sensorRotationDeg: sensorRotationDeg, depthBuffer: nil, confidenceBuffer: nil, sequence: s.secondarySeq)
            s.secondary = FeedSnapshot(frame: frame, firstArrival: s.secondary?.firstArrival ?? .now())
            return s.onSecondary
        }
        cb?()
    }

    func clearSecondary() {
        let cb: (() -> Void)? = lock.withLockUnchecked { s in
            s.secondary = nil
            return s.onSecondary
        }
        cb?()
    }

    func clearAll() {
        let (primaryCB, secondaryCB) = lock.withLockUnchecked { s -> ((() -> Void)?, (() -> Void)?) in
            s.primary = nil
            s.secondary = nil
            return (s.onPrimary, s.onSecondary)
        }
        primaryCB?()
        secondaryCB?()
    }

    func latestFeed(isSecondary: Bool) -> FeedSnapshot? {
        lock.withLock { isSecondary ? $0.secondary : $0.primary }
    }

    func latestPrimary() -> LiveFrame? { latestFeed(isSecondary: false)?.frame }
    func latestSecondary() -> LiveFrame? { latestFeed(isSecondary: true)?.frame }

    func setPrimaryListener(_ fn: (() -> Void)?) { lock.withLockUnchecked { $0.onPrimary = fn } }
    func setSecondaryListener(_ fn: (() -> Void)?) { lock.withLockUnchecked { $0.onSecondary = fn } }

    func setLUT(_ lut: CubeLUT?) {
        lock.withLock { $0.activeLUT = lut; $0.lutVersion &+= 1 }
    }
    func currentLUT() -> (CubeLUT?, UInt64) {
        lock.withLock { ($0.activeLUT, $0.lutVersion) }
    }
}

/// Lock-protected high-rate audio meter & IMU horizon snapshot (polled smoothly by meter/level views).
final class MeterHub: @unchecked Sendable {
    struct MotionSample: Sendable {
        var pitchDeg: Double = 0
        var rollDeg: Double = 0
        var yawDeg: Double = 0
        var gravity: SIMD3<Double> = SIMD3(0, -1, 0)
        var turningRadS: Double = 0
        var tHost: Double = 0
    }
    private struct State {
        var audio = AudioMeterSnapshot()
        var motion = MotionSample()
    }
    private let lock = OSAllocatedUnfairLock(initialState: State())

    func pushAudio(_ snap: AudioMeterSnapshot) { lock.withLock { $0.audio = snap } }
    func latestAudio() -> AudioMeterSnapshot { lock.withLock { $0.audio } }
    func pushMotion(_ m: MotionSample) { lock.withLock { $0.motion = m } }
    func latestMotion() -> MotionSample { lock.withLock { $0.motion } }
}

// MARK: - Debug / Simulator Launch Options (no-op in Release device builds)

struct LaunchOptions: Equatable, Sendable {
    var fresh = false
    var skipWelcome = false
    var seedDemo = false
    var refused = false
    var mode: CaptureMode?
    var submode: String?
    var screen: String? // main, controls, tools, library, inspector, files, export, offload, settings, onboarding, audio, slate, markers, ruler, flicker, acam, calibration, prompter, doitall
    var tab: String?
    var overlays: Set<String> = [] // falsecolor, zebras, peaking, waveform, histogram, parade, guides, level, pip, safe, grid, all
    var lut: Setup.Screen.PreviewLook?
    var startRecording = false
    var front: Bool?
    var orientation: String? // portrait, landscapeLeft, landscapeRight
    var inspectorIndex: Int = 0
    var reelPath: String?
    var spacePath: String?
    var gearPath: String?
    var frameGuide: Setup.Screen.Frame?
    var tallSheet = false
    var setupMode: AppSetupMode? // -setup companion|solo|scan
    var scriptID: String? // -script <id>
    var prompterWord: Int? // -word <n>
    var cameraState: String? // -camerastate <state>, see WitnessApp.stageCameraState
    var launchHold: Double? // -launchstate unknown|<seconds until everything is known>

    static func current(args: [String] = ProcessInfo.processInfo.arguments) -> LaunchOptions {
        var o = LaunchOptions()
        #if DEBUG || targetEnvironment(simulator)
        func val(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        o.fresh = args.contains("-fresh")
        o.skipWelcome = args.contains("-skipwelcome")
        o.seedDemo = args.contains("-seed-demo")
        o.refused = args.contains("-refused")
        o.startRecording = args.contains("-recording")
        o.tallSheet = args.contains("-tall")
        o.setupMode = val("-setup").flatMap { AppSetupMode(rawValue: $0.lowercased()) }
        if args.contains("-front") { o.front = true }
        if args.contains("-back") { o.front = false }
        if let m = val("-mode")?.lowercased() {
            o.mode = CaptureMode(rawValue: ["capture": "take", "both": "dual", "light": "hdri"][m] ?? m)
        }
        o.submode = val("-submode")?.lowercased()
        o.screen = val("-screen")?.lowercased() ?? val("-sheet")?.lowercased()
        o.tab = val("-tab")?.lowercased() ?? val("-page")?.lowercased()
        if let ov = val("-overlay") {
            o.overlays = Set(ov.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        }
        if let l = val("-lut")?.lowercased() {
            switch l {
            case "rec709", "709": o.lut = .rec709
            case "agx": o.lut = .agx
            case "punchy", "agxpunchy": o.lut = .agxPunchy
            case "raw", "log": o.lut = .raw
            default: break
            }
        }
        if let fg = val("-guide") {
            o.frameGuide = Setup.Screen.Frame.allCases.first { $0.rawValue.lowercased() == fg.lowercased() }
        }
        o.orientation = val("-orientation") ?? (args.contains("-wide") ? "landscapeRight" : nil)
        if let idx = val("-inspector-index").flatMap(Int.init) { o.inspectorIndex = max(0, idx) }
        o.reelPath = val("-reel")
        o.spacePath = val("-space")
        o.gearPath = val("-gear")
        o.scriptID = val("-script")
        o.prompterWord = val("-word").flatMap(Int.init).map { max(0, $0) }
        o.cameraState = val("-camerastate")?.lowercased()
        o.launchHold = val("-launchstate").map { Double($0) ?? .infinity }
        #endif
        return o
    }
}

// MARK: - Shared Orientation & Safe-Leaf Helpers

enum TurnMath {
    /// Upright clockwise rotation (0/90/180/270) for the back camera from CoreMotion gravity.
    static func backRotation(gravity: SIMD3<Double>) -> Int? {
        let x = gravity.x, y = gravity.y
        guard hypot(x, y) > 0.35 else { return nil }
        let deg = atan2(y, x) * 180.0 / .pi
        func near(_ target: Double) -> Bool {
            var d = (deg - target).truncatingRemainder(dividingBy: 360)
            if d > 180 { d -= 360 }
            if d < -180 { d += 360 }
            return abs(d) <= 35
        }
        if near(-90) { return 90 }   // portrait (gy < 0)
        if near(90) { return 270 }   // upside down (gy > 0)
        if near(180) { return 0 }    // landscapeRight (gx < 0)
        if near(0) { return 180 }    // landscapeLeft (gx > 0)
        return nil
    }

    /// Maps back-camera CW rotation to front-camera CW rotation (90↔90, 270↔270, 0↔180).
    static func frontRotation(fromBack turn: Int) -> Int { (540 - turn) % 360 }

    /// Back-camera CW rotation from `UIInterfaceOrientation`.
    static func backRotation(interfaceOrientation o: UIInterfaceOrientation) -> Int {
        switch o {
        case .landscapeRight: 0
        case .landscapeLeft: 180
        case .portraitUpsideDown: 270
        default: 90
        }
    }

    /// `CGAffineTransform` for `AVAssetWriterInput.transform` (clockwise degrees).
    static func transform(clockwiseDegrees deg: Int, width: Int, height: Int) -> CGAffineTransform {
        let w = CGFloat(width), h = CGFloat(height)
        switch ((deg % 360) + 360) % 360 {
        case 90: return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: h, ty: 0)
        case 180: return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: w, ty: h)
        case 270: return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: w)
        default: return .identity
        }
    }

    /// Decomposes an `ARFrame.displayTransform` (normalized top-left image UV to top-left
    /// viewport UV, including positive aspect-fill scaling and front-camera mirroring) into the
    /// clockwise `sensorRotationDeg` and upright-space horizontal `isMirrored` used by
    /// `Viewfinder.metal`.
    static func displayOrientation(from t: CGAffineTransform) -> (rotationDeg: Int, isMirrored: Bool)? {
        let det = t.a * t.d - t.b * t.c
        guard t.a.isFinite, t.b.isFinite, t.c.isFinite, t.d.isFinite,
              det.isFinite, abs(det) > 1e-6 else { return nil }
        let isMirrored = det < 0
        let rotationDeg: Int
        if abs(t.a) + abs(t.d) >= abs(t.b) + abs(t.c) {
            rotationDeg = t.d >= 0 ? 0 : 180
        } else {
            rotationDeg = t.b >= 0 ? 90 : 270
        }
        return (rotationDeg, isMirrored)
    }
}

/// Thread-safe hook for `Soft.m` single-leaf Obj-C exception wrapping.
/// NEVER call across `beginConfiguration`/`commitConfiguration` or `lockForConfiguration`/`unlockForConfiguration`.
@discardableResult
func softLeaf(_ label: String, onError: ((String) -> Void)? = nil, _ work: () -> Void) -> Bool {
    if let ex = softly(work) {
        let msg = "[\(label)] \(ex.name.rawValue): \(ex.reason ?? "")"
        onError?(msg)
        return false
    }
    return true
}

enum Formatters {
    static func bytes(_ count: Int64) -> String {
        guard count > 0 else { return "0 B" }
        if count < 1000 { return "<1 KB" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        return f.string(fromByteCount: count)
    }

    static func duration(_ seconds: Double, showTenths: Bool = false) -> String {
        guard SafeNumber.double(seconds, in: SafeNumber.secondsRange) != nil else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if showTenths {
            let t = Int((seconds - Double(total)) * 10)
            return h > 0 ? String(format: "%d:%02d:%02d.%d", h, m, s, t) : String(format: "%02d:%02d.%d", m, s, t)
        }
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func distance(_ metres: Double, imperial: Bool = false) -> String {
        guard metres.isFinite else { return "—" }
        let mag = abs(metres)
        if imperial {
            let rawTenths = (mag * 393.700787).rounded()
            guard rawTenths.isFinite, rawTenths < Double(Int64.max / 2) else {
                let ftVal = mag * 3.2808399
                guard ftVal.isFinite else { return "—" }
                return String(format: "%@%.1f'", metres < 0 ? "-" : "", ftVal)
            }
            let totalTenths = Int64(rawTenths)
            let sign = (metres < 0 && totalTenths > 0) ? "-" : ""
            let ft = totalTenths / 120
            let inch = Double(totalTenths % 120) / 10.0
            return ft > 0
                ? String(format: "%@%lld' %.1f\"", sign, ft, inch)
                : String(format: "%@%.1f\"", sign, inch)
        }
        if mag < 1.0 {
            let cmTenths = (mag * 1000.0).rounded()
            if cmTenths >= 1000.0 {
                return String(format: "%@%.2f m", metres < 0 ? "-" : "", mag)
            }
            let sign = (metres < 0 && cmTenths > 0) ? "-" : ""
            return String(format: "%@%.1f cm", sign, cmTenths / 10.0)
        }
        return String(format: "%@%.2f m", metres < 0 ? "-" : "", mag)
    }

    /// Sanitizes any text going into a `.witness` CSV cell (no commas, no newlines — readers split on commas).
    static func csvSafe(_ s: String) -> String {
        s.replacingOccurrences(of: ",", with: ";")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}