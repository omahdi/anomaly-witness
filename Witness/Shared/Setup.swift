import Foundation
import Observation

/// Complete capture configuration, serialized inside every `.witness` bundle's `info.json`.
/// Strictly forward- and backward-compatible with Witness v1 `Setup` JSON via `init?(json:over:)`.
struct Setup: Codable, Equatable, Sendable {
    enum Main: String, Codable, CaseIterable, Sendable { case phone, other }
    enum What: String, Codable, CaseIterable, Sendable { case both, take, scan }
    enum Colour: String, Codable, CaseIterable, Sendable { case log, log2, hlg, normal }
    enum Codec: String, Codable, CaseIterable, Sendable { case hevc, proResHQ, proRes, proResLT, proResProxy }

    struct Camera: Codable, Equatable, Sendable {
        /// Canonical name: `truedepth`, `ultra wide`, `wide`, `telephoto`.
        var lens: String
        var on = true
        var width = 3840
        var height = 2160
        var fps = 30.0
        var colour = Colour.log
        var codec = Codec.hevc
        /// HEVC bitrate in Mbit/s; 0 picks an automatic rate for resolution & fps.
        var megabits = 0
        /// `AVCaptureVideoStabilizationMode.rawValue`; 0 is `.off` (required for accurate VFX tracking).
        var stabilisation = 0
        /// Geometric distortion correction (default off for VFX so raw distortion LUT applies).
        var straightened = false
        /// iOS 27 low-light video noise reduction (default false to preserve natural filmable grain for VFX).
        var lowLightNR = false
        /// Optional lock of exact video frame duration (iOS 26 `isLockedVideoFrameDurationSupported`).
        var lockFrameDuration = true
    }

    struct Light: Codable, Equatable, Sendable {
        enum Way: String, Codable, CaseIterable, Sendable { case follow, held, hand }
        enum Focus: String, Codable, CaseIterable, Sendable { case auto, fixed }
        var way = Way.follow
        /// Shutter angle in degrees (0 = default 180°).
        var degrees = 0.0
        /// Shutter speed denominator `1/speed` (0 = use `degrees`).
        var speed = 0.0
        var iso = 400.0
        var evBias = 0.0
        var whiteByHand = false
        var kelvin = 5600.0
        var tint = 0.0
        /// Physical f-stop (iOS 27 variable aperture); 0 leaves lens at default/auto.
        var aperture = 0.0
        /// Normalized lens position (0 = near, 1 = infinity) when `focus == .fixed`.
        var focus = Focus.auto
        var distance = 0.6
        /// Mains frequency (50, 60, or 0 = off) for flicker-free shutter quantization.
        var mains = Light.here
        /// Lock secondary `room` camera exposure/WB/focus when main is locked.
        var lockSecondary = true
        /// Warn inline if iOS shifts ISO/shutter/WB while locked.
        var warnOnShift = true

        static let here = ["US", "CA", "MX", "BR", "KR", "PH", "TW", "SA", "CO", "VE", "EC", "GT", "HN", "NI", "SV", "CR", "PA", "PR", "DO", "CU"]
            .contains(Locale.current.region?.identifier ?? "US") ? 60 : 50

        func seconds(_ fps: Double) -> Double {
            let safeFPS = max(1.0, fps)
            var t = speed > 0 ? 1.0 / speed : (degrees > 0 ? degrees : 180.0) / 360.0 / safeFPS
            if mains > 0 {
                let blink = 1.0 / (2.0 * Double(mains))
                if t > blink * 0.75 {
                    let maxBlinks = (1.0 / safeFPS / blink + 0.001).rounded(.down)
                    if maxBlinks >= 1 {
                        t = max(1.0, min((t / blink).rounded(), maxBlinks)) * blink
                    }
                }
            }
            return min(t, 1.0 / safeFPS)
        }

        func short(_ fps: Double) -> Double? {
            let safeFPS = max(1.0, fps)
            guard degrees == 0, speed == 0, way != .hand else { return nil }
            guard mains > 0 else { return seconds(safeFPS) / 2.0 }
            let blink = 1.0 / (2.0 * Double(mains))
            let n = (seconds(safeFPS) / 2.0 / blink + 0.01).rounded(.down)
            return n >= 1 ? n * blink : nil
        }
    }

    struct Sound: Codable, Equatable, Sendable {
        enum Side: String, Codable, CaseIterable, Sendable { case me, room, around, bottom }
        enum Strategy: String, Codable, CaseIterable, Sendable {
            /// Automatically pick FOA (when supported) for dual-mic, else MultiCam ports, else directional/external.
            case auto
            /// First-Order Ambisonics (4-ch ACN/SN3D raw CAF + decoded front/back virtual cardioids).
            case foa
            /// Separate `.front` and `.back` `AVCaptureInput.Port`s (verified live for distinctness).
            case ports
            /// Built-in stereo (`multichannelAudioMode = .stereo`).
            case stereo
            /// Single directional built-in data source + polar pattern.
            case directional
            /// External USB-C / TRRS / Bluetooth multi-channel input.
            case external
        }
        enum Polar: String, Codable, CaseIterable, Sendable {
            case cardioid, subcardioid, omnidirectional, stereo
        }
        var side = Side.me
        var both = true
        var strategy = Strategy.auto
        var polar = Polar.cardioid
        var meter = true
        var bluetooth = false
        var windNoiseRemoval = false
        /// Save uncompressed 24-bit 48 kHz WAV/CAF stems in `audio/` alongside `.mov` audio.
        var saveWAVStems = true
        /// Save raw 4-channel FOA `.caf` when FOA is active.
        var saveRawFOA = true
        /// Flip FOA `+X` axis sign (if user's device orientation test shows front/back swapped).
        var foaFlipX = false
        /// Hardware input gain 0...1 (applied only when `AVAudioSession.isInputGainSettable`). -1 = unchanged.
        var inputGain = -1.0
        /// Sync chirp/beep for external camera alignment (0.35 s 1->6 kHz sweep).
        var beep = true
        var volume = 0.85
    }

    struct Look: Codable, Equatable, Sendable {
        var lamps = true
        var mesh = true
        var classification = true
        var vertexColor = true
        var face = false
        var goesOn = true
        var saveKeyframes = true
        var keyframeMinSpacingM = 0.18
        var keyframeMinAngleDeg = 12.0
        var saveWorldMap = false
        var envProbe = true
        var showConfidence = false
    }

    struct Script: Codable, Equatable, Sendable {
        enum Move: String, Codable, CaseIterable, Sendable { case voice, speed, tap }
        var on = false
        var size = 26.0
        var move = Move.voice
        var pace = 140.0
        var mirrored = false
        /// Optional 3-2-1 countdown before starting a take while the teleprompter is active.
        var countdown = false
    }

    struct Elevator: Codable, Equatable, Sendable {
        var on = false
        var seconds = 15.0
        var brightness = 1.0
        var preset = "elevator" // elevator, tv, siren, fire, warm, cool
    }

    struct Screen: Codable, Equatable, Sendable {
        enum Frame: String, Codable, CaseIterable, Sendable {
            case none
            case wide16x9 = "16:9"
            case tall = "9:16"
            case scope = "2.39:1"
            case univisium = "2.00:1"
            case classic = "4:3"
            case portrait = "4:5"
            case square = "1:1"

            var aspectRatio: Double? {
                switch self {
                case .none: nil
                case .wide16x9: 16.0 / 9.0
                case .tall: 9.0 / 16.0
                case .scope: 2.39
                case .univisium: 2.0
                case .classic: 4.0 / 3.0
                case .portrait: 4.0 / 5.0
                case .square: 1.0
                }
            }
        }
        enum PreviewLook: String, Codable, CaseIterable, Sendable {
            case rec709, agx, agxPunchy, raw, customLUT
            var label: String {
                switch self {
                case .rec709: "Rec.709"
                case .agx: "AgX"
                case .agxPunchy: "AgX Punchy"
                case .raw: "Raw Log"
                case .customLUT: "Custom LUT"
                }
            }
        }
        enum Scope: String, Codable, CaseIterable, Sendable {
            case off, histogram, waveform, parade
            var label: String {
                switch self {
                case .off: "Off"
                case .histogram: "Histogram"
                case .waveform: "Waveform"
                case .parade: "RGB Parade"
                }
            }
        }
        enum PeakingColor: String, Codable, CaseIterable, Sendable {
            case green, red, cyan, white
        }
        var grid = false
        var crosshair = false
        var safeAreas = false
        var level = false
        var burnt = false // zebras
        var zebraThreshold = 0.95 // 0.70...1.00
        var zebraRGB = true
        var sharp = false // focus peaking
        var peakingSensitivity = 0.5 // 0.1...1.0
        var peakingColor = PeakingColor.green
        var falseColor = false
        var scope = Scope.off
        var look = PreviewLook.rec709
        var customLUT = ""
        var frame = Frame.none
        var matteOpacity = 0.55
        var pip = true
        var showTimecode = false
        var countdown = 0
        /// In `other camera` mode, show front camera instead of room camera.
        var me = false
    }

    struct Files: Codable, Equatable, Sendable {
        enum TimecodeSource: String, Codable, CaseIterable, Sendable { case rtc, frameCount, external }
        var photos = false
        var camera = ""
        var lens = ""
        var computeManifest = true
        var fragmentSeconds = 2.0
        var timecode = TimecodeSource.rtc
        var ntpSync = true
        var storageTargetID = "internal"
        var smudgeDetection = true
    }

    struct HDRI: Codable, Equatable, Sendable {
        var bracketStops: [Double] = [-4, 0, 2]
        var resolutionWidth = 2048
        var saveRawDNG = true
        var writeEXR = true
        var writeHDR = true
        var cleanPlateFrames = 5
        var useConstantColor = true
    }

    var main = Main.phone
    var what = What.take
    var face = Camera(lens: "truedepth")
    var back = Camera(lens: "wide")
    var room = Camera(lens: "ultra wide", width: 1920, height: 1080, fps: 60)
    var live = true
    var lidar = true
    var depth = true
    @StereoDepthFlag var stereoDepth = false
    var light = Light()
    /// Secondary room camera shutter denominator (`1/shutter`); 0 = auto fast.
    var shutter = 0.0
    var sound = Sound()
    var scan = Look()
    var script = Script()
    var elevator = Elevator()
    var screen = Screen()
    var files = Files()
    var hdri = HDRI()

    /// Keep the ordered array of raw values on disk, ignoring steps retired since the preset was saved.
    @propertyWrapper
    struct GuidedSteps: Codable, Equatable, Sendable {
        var wrappedValue = DoItAllStep.allCases.map(\.rawValue)

        init() {}

        init(from decoder: Decoder) throws {
            wrappedValue = try [String](from: decoder).filter { DoItAllStep(rawValue: $0) != nil }
        }

        func encode(to encoder: Encoder) throws {
            try wrappedValue.encode(to: encoder)
        }
    }

    @GuidedSteps var doItAllSteps: [String]

    init(_ change: (inout Setup) -> Void = { _ in }) { change(&self) }
    func with(_ change: (inout Setup) -> Void) -> Setup { var s = self; change(&s); return s }

    /// Forward- and backward-compatible JSON decode layered over `base`.
    /// Ignores `null`/type-mismatched values and reverts individual invalid fields (such as
    /// unknown/renamed enum rawValues) back to `base` rather than discarding the entire preset.
    init?(json: Data, over base: Setup) {
        guard let saved = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let all = base.dictionary else { return nil }
        var merged = Self.lay(saved, on: all)
        let decoder = JSONDecoder()
        var decoded: Setup?
        for _ in 0..<128 {
            guard let data = try? JSONSerialization.data(withJSONObject: merged) else { return nil }
            do {
                decoded = try decoder.decode(Setup.self, from: data)
                break
            } catch let err as DecodingError {
                let path = Self.codingPath(of: err)
                if !path.isEmpty, Self.revert(path: path, in: &merged, from: all) {
                    continue
                }
                // Some Foundation DecodingErrors (e.g. fractional/overflowing number for an Int)
                // omit `codingPath`; fall back to applying each differing leaf individually.
                break
            } catch {
                return nil
            }
        }
        guard let restored = decoded ?? Self.decodeValidLeaves(from: merged, over: all, decoder: decoder) else { return nil }
        self = restored
        clampRestoredNumbers()
    }

    /// Validate once, including the per-field decode fallback. Hardware-dependent controls
    /// use broad limits here; the selected camera narrows them further after discovery.
    fileprivate mutating func clampRestoredNumbers() {
        func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
            guard value.isFinite else { return range.lowerBound }
            return min(range.upperBound, max(range.lowerBound, value))
        }
        func shutterSpeed(_ speed: Double) -> Double { speed > 0 ? clamp(speed, 1...100_000) : 0 }

        let cameras: [WritableKeyPath<Setup, Camera>] = [\.back, \.face, \.room]
        for path in cameras {
            var camera = self[keyPath: path]
            camera.width = min(8192, max(720, camera.width))
            camera.height = min(8192, max(720, camera.height))
            camera.fps = clamp(camera.fps, 24...240)
            camera.megabits = min(1000, max(0, camera.megabits))
            if ![0, 1, 2, 3, 5, 6].contains(camera.stabilisation) { camera.stabilisation = 0 }
            self[keyPath: path] = camera
        }

        shutter = shutterSpeed(shutter)
        light.degrees = clamp(light.degrees, 0...360)
        light.speed = shutterSpeed(light.speed)
        light.iso = clamp(light.iso, 1...102_400)
        light.evBias = clamp(light.evBias, -2...2)
        light.kelvin = clamp(light.kelvin, 2500...9500)
        light.tint = clamp(light.tint, -100...100)
        light.aperture = clamp(light.aperture, 0...32)
        light.distance = clamp(light.distance, 0...1)
        if ![0, 50, 60].contains(light.mains) { light.mains = 0 }
        sound.inputGain = sound.inputGain < 0 ? -1 : clamp(sound.inputGain, 0...1)
        sound.volume = clamp(sound.volume, 0...1)
        scan.keyframeMinSpacingM = clamp(scan.keyframeMinSpacingM, 0.02...10)
        scan.keyframeMinAngleDeg = clamp(scan.keyframeMinAngleDeg, 1...180)
        script.size = clamp(script.size, 18...56)
        script.pace = clamp(script.pace, Double(ScriptProject.minWPM)...Double(ScriptProject.maxWPM))
        elevator.seconds = clamp(elevator.seconds, 1...300)
        elevator.brightness = clamp(elevator.brightness, 0...1)
        screen.zebraThreshold = clamp(screen.zebraThreshold, 0.7...1)
        screen.peakingSensitivity = clamp(screen.peakingSensitivity, 0.1...1)
        screen.matteOpacity = clamp(screen.matteOpacity, 0...1)
        screen.countdown = min(10, max(0, screen.countdown))
        files.fragmentSeconds = clamp(files.fragmentSeconds, 0.5...2)
        hdri.bracketStops = hdri.bracketStops.map { clamp($0, -10...10) }
        hdri.resolutionWidth = min(4096, max(1024, hdri.resolutionWidth))
        hdri.cleanPlateFrames = min(15, max(1, hdri.cleanPlateFrames))
    }

    private static func decodeValidLeaves(
        from merged: [String: Any],
        over base: [String: Any],
        decoder: JSONDecoder
    ) -> Setup? {
        var leaves: [([String], Any)] = []
        func collect(_ m: [String: Any], _ b: [String: Any], prefix: [String]) {
            for (k, bv) in b {
                guard let mv = m[k] else { continue }
                let p = prefix + [k]
                if let md = mv as? [String: Any], let bd = bv as? [String: Any] {
                    collect(md, bd, prefix: p)
                } else if let mo = mv as? NSObject, let bo = bv as? NSObject,
                          isJSONBool(mo) == isJSONBool(bo), mo == bo {
                    continue
                } else {
                    leaves.append((p, mv))
                }
            }
        }
        func setValue(_ value: Any, at path: [String], in dict: inout [String: Any]) {
            guard let first = path.first else { return }
            if path.count == 1 {
                dict[first] = value
            } else if var sub = dict[first] as? [String: Any] {
                setValue(value, at: Array(path.dropFirst()), in: &sub)
                dict[first] = sub
            }
        }
        collect(merged, base, prefix: [])
        var accepted = base
        var latest: Setup? = (try? JSONSerialization.data(withJSONObject: accepted))
            .flatMap { try? decoder.decode(Setup.self, from: $0) }
        guard latest != nil else { return nil }
        for (path, value) in leaves {
            var candidate = accepted
            setValue(value, at: path, in: &candidate)
            if let data = try? JSONSerialization.data(withJSONObject: candidate),
               let decoded = try? decoder.decode(Setup.self, from: data) {
                accepted = candidate
                latest = decoded
            }
        }
        return latest
    }

    private static func isJSONBool(_ value: Any) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    private static func isCompatibleJSONValue(_ candidate: Any, with base: Any) -> Bool {
        if candidate is NSNull { return false }
        if base is [String: Any] { return candidate is [String: Any] }
        if base is [Any] { return candidate is [Any] }
        if base is String { return candidate is String }
        if isJSONBool(base) { return isJSONBool(candidate) }
        if base is NSNumber { return (candidate is NSNumber) && !isJSONBool(candidate) }
        return true
    }

    private static func lay(_ b: [String: Any], on a: [String: Any]) -> [String: Any] {
        a.merging(b) { x, y in
            if let x = x as? [String: Any], let y = y as? [String: Any] { return lay(y, on: x) }
            return isCompatibleJSONValue(y, with: x) ? y : x
        }
    }

    private static func codingPath(of error: DecodingError) -> [CodingKey] {
        switch error {
        case .typeMismatch(_, let ctx),
             .valueNotFound(_, let ctx),
             .dataCorrupted(let ctx):
            return ctx.codingPath
        case .keyNotFound(let key, let ctx):
            return ctx.codingPath + [key]
        @unknown default:
            return []
        }
    }

    /// Reverts the offending `codingPath` (stopping at the enclosing dictionary key for array
    /// elements) in `target` to its value in `base`. Returns `false` if nothing changed.
    private static func revert(path: [CodingKey], in target: inout [String: Any], from base: [String: Any]) -> Bool {
        guard let first = path.first, first.intValue == nil else { return false }
        let key = first.stringValue
        let rest = Array(path.dropFirst())
        if let next = rest.first, next.intValue == nil,
           var subTarget = target[key] as? [String: Any],
           let subBase = base[key] as? [String: Any] {
            if revert(path: rest, in: &subTarget, from: subBase) {
                target[key] = subTarget
                return true
            }
        }
        guard let baseVal = base[key] else {
            return target.removeValue(forKey: key) != nil
        }
        if let cur = target[key] as? NSObject, let b = baseVal as? NSObject,
           isJSONBool(cur) == isJSONBool(b), cur == b {
            return false
        }
        target[key] = baseVal
        return true
    }

    var json: Data? { try? JSONEncoder().encode(self) }
    var dictionary: [String: Any]? { json.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
    var beside: Bool { main == .other }
    func lead(front: Bool) -> WritableKeyPath<Setup, Camera> { beside ? \.room : front ? \.face : \.back }
}

// MARK: - Presets ("Ways to film")

struct Way: Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var setup: Setup
    let made: Setup
    var own = false
    var shown = true
    var changed: Bool { setup != made }

    var about: String {
        switch id {
        case "go": return "Press and film"
        case "scan": return "Scan the room, then film"
        case "other": return "Mounted on your A-camera"
        case "talk": return "Front camera with script"
        case "sixty": return "4K 60, single camera"
        case "post": return "Rec.709, saved to Photos"
        case "room": return "3D room scan only"
        default:
            if setup.what == .scan { return "3D scan only" }
            let c = setup[keyPath: setup.lead(front: false)]
            return "\(c.picture) · \(c.colour.name)"
        }
    }
}

@Observable
final class Ways {
    @ObservationIgnored private let defaults: UserDefaults
    /// Raw custom-preset dictionaries that could not be decoded, retained so `save()` never deletes them.
    @ObservationIgnored private var undecodableOwn: [[String: Any]] = []
    private(set) var all: [Way]
    var chosen: String { didSet { defaults.set(chosen, forKey: "way") } }

    var now: Way { all.first { $0.id == chosen } ?? all[0] }
    var strip: [Way] { all.filter(\.shown) }
    var setup: Setup {
        get { now.setup }
        set { change(chosen) { $0.setup = newValue } }
    }

    static let ready: [Way] = {
        let go = Setup()
        let first = Setup { $0.what = .both; $0.light.way = .held }
        let other = Setup {
            $0.main = .other; $0.light.way = .held
            $0.face = .init(lens: "truedepth", width: 1920, height: 1080, fps: 60, megabits: 40)
            $0.room = .init(lens: "ultra wide")
            $0.shutter = 240; $0.sound.both = true
        }
        let talk = first.with { $0.what = .take; $0.script.on = true; $0.screen.countdown = 3 }
        let sixty = first.with {
            $0.what = .take; $0.face.fps = 60; $0.back.fps = 60
            $0.live = false; $0.room.on = false; $0.lidar = false; $0.depth = false
        }
        let post = go.with {
            $0.face.colour = .normal; $0.back.colour = .normal
            $0.face.megabits = 60; $0.back.megabits = 60
            $0.room.on = false; $0.lidar = false; $0.depth = false; $0.files.photos = true
        }
        let room = first.with { $0.what = .scan }
        return [
            ("go", "On the go", go, true),
            ("scan", "Scan first", first, true),
            ("other", "Other camera", other, true),
            ("talk", "Talk", talk, false),
            ("sixty", "4K 60", sixty, false),
            ("post", "To post", post, false),
            ("room", "Room only", room, false),
        ].map { Way(id: $0.0, name: $0.1, setup: $0.2, made: $0.2, shown: $0.3) }
    }()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        #if DEBUG || targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-fresh") {
            for k in ["way", "ways", "plainColor", "noLiveLog", "plainSound", "witness.simpleControls.v1", AppSetupMode.defaultsKey] {
                defaults.removeObject(forKey: k)
            }
        }
        #endif
        // Clear legacy v1 permanent kill-switches once.
        for k in ["plainColor", "noLiveLog", "plainSound"] { defaults.removeObject(forKey: k) }

        let older = defaults.object(forKey: "way") == nil && defaults.object(forKey: "ways") == nil
        let saved = defaults.array(forKey: "ways") as? [[String: Any]] ?? []
        var custom: [Way] = []
        var preserved: [[String: Any]] = []
        for s in saved where s["own"] as? Bool == true {
            guard let id = s["id"] as? String, let name = s["name"] as? String,
                  let j = s["setup"] as? Data, let x = Setup(json: j, over: Setup()) else {
                preserved.append(s)
                continue
            }
            let made = (s["made"] as? Data).flatMap { Setup(json: $0, over: Setup()) } ?? x
            custom.append(Way(id: id, name: name, setup: x, made: made, own: true, shown: s["shown"] as? Bool ?? true))
        }
        self.undecodableOwn = preserved
        all = Self.ready.map { w in
            guard let s = saved.first(where: { $0["id"] as? String == w.id }) else { return w }
            var w = w
            w.shown = s["shown"] as? Bool ?? w.shown
            if let j = s["setup"] as? Data, let x = Setup(json: j, over: w.made) { w.setup = x }
            return w
        } + custom
        chosen = defaults.string(forKey: "way") ?? "go"
        if !all.contains(where: { $0.id == chosen }) { chosen = "go" }
        if older { takeOver(defaults) }
        simplifyOnce(defaults)
    }

    private func takeOver(_ d: UserDefaults) {
        func edit(_ ids: [String], _ f: (inout Setup) -> Void) {
            for i in all.indices where ids.contains(all[i].id) { f(&all[i].setup) }
        }
        edit(["other"]) { s in
            s.files.camera = d.string(forKey: "mainCamera") ?? ""
            s.files.lens = d.string(forKey: "mainLens") ?? ""
            s.what = ["Take only": .take, "Room only": .scan][d.string(forKey: "what") ?? ""] ?? .both
            if let x = d.object(forKey: "shutter") as? Double, x > 0 { s.shutter = x }
        }
        edit(["go", "scan", "other"]) { s in
            s.script.on = d.bool(forKey: "prompter")
            s.elevator.on = d.bool(forKey: "elevator")
            s.elevator.seconds = d.object(forKey: "rideLength") as? Double ?? 15
            s.clampRestoredNumbers()
        }
        chosen = ["Scan first": "scan", "Other camera": "other"][d.string(forKey: "mode") ?? ""] ?? "go"
        d.set(chosen, forKey: "way")
        save()
    }

    /// Runs once: clears hidden values and maps retired presets onto the ones the new app uses.
    private func simplifyOnce(_ d: UserDefaults) {
        let key = "witness.simpleControls.v1"
        guard !d.bool(forKey: key) else { return }
        for i in all.indices {
            all[i].setup.resetRetiredControls()
            if all[i].id == "go" || all[i].id == "other" {
                all[i].setup.what = .take
                all[i].setup.live = true
            }
        }
        if chosen != "go", chosen != "other", !now.own {
            AppSetupMode.saved(in: d).save(in: d)
            chosen = "go"
            d.set(chosen, forKey: "way")
        }
        save()
        d.set(true, forKey: key)
    }

    private func save() {
        let encoded = all.compactMap { w -> [String: Any]? in
            guard w.own || w.changed || w.shown != Self.ready.first(where: { $0.id == w.id })?.shown,
                  let j = w.setup.json, let m = w.made.json else { return nil }
            return ["id": w.id, "name": w.name, "setup": j, "made": m, "own": w.own, "shown": w.shown]
        }
        defaults.set(encoded + undecodableOwn, forKey: "ways")
    }

    private func change(_ id: String, _ f: (inout Way) -> Void) {
        if let i = all.firstIndex(where: { $0.id == id }) { f(&all[i]); save() }
    }

    func select(_ id: String) {
        guard all.contains(where: { $0.id == id }) else { return }
        chosen = id
    }
    func reset() { change(chosen) { $0.setup = $0.made } }
    /// Applies one change to every preset, for app-wide preferences such as saving a copy to Photos.
    func updateAll(_ edit: (inout Setup) -> Void) {
        for i in all.indices { edit(&all[i].setup) }
        save()
    }
    func show(_ id: String, _ on: Bool) {
        change(id) { $0.shown = on }
        if !strip.contains(where: { $0.id == chosen }), let f = strip.first { chosen = f.id }
    }
    func keep(as name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let w = Way(id: UUID().uuidString, name: trimmed, setup: setup, made: setup, own: true)
        reset(); all.append(w); save(); chosen = w.id
    }
    func settle() {
        if let i = all.firstIndex(where: { $0.id == chosen }), all[i].own {
            let w = all[i]
            all[i] = Way(id: w.id, name: w.name, setup: w.setup, made: w.setup, own: true, shown: w.shown)
            save()
        }
    }
    func remove(_ id: String) {
        guard all.first(where: { $0.id == id })?.own == true else { return }
        all.removeAll { $0.id == id }
        if chosen == id { chosen = strip.first?.id ?? all.first?.id ?? "go" }
        save()
    }
}

// MARK: - Formatting helpers

extension Setup.Colour {
    var name: String {
        switch self {
        case .log: "Log"
        case .log2: "Log 2"
        case .hlg: "HDR"
        case .normal: "Rec.709"
        }
    }
    var shortTag: String {
        switch self {
        case .log: "LOG"
        case .log2: "LOG2"
        case .hlg: "HLG"
        case .normal: "709"
        }
    }
}

extension Setup.Codec {
    var name: String {
        switch self {
        case .hevc: "HEVC"
        case .proResHQ: "ProRes 422 HQ"
        case .proRes: "ProRes 422"
        case .proResLT: "ProRes 422 LT"
        case .proResProxy: "ProRes Proxy"
        }
    }
    var shortTag: String {
        switch self {
        case .hevc: "HEVC"
        case .proResHQ: "PR HQ"
        case .proRes: "PR 422"
        case .proResLT: "PR LT"
        case .proResProxy: "PR PXY"
        }
    }
    func bits(_ points: Int) -> Double {
        let base = 3.54 // ~220 Mbps @ 1080p30 and ~880 Mbps @ 4K30 for ProRes 422 HQ
        switch self {
        case .proResHQ: return base
        case .proRes: return base * 0.667
        case .proResLT: return base * 0.464
        case .proResProxy: return base * 0.205
        case .hevc: return 0.52
        }
    }
}

extension Setup.Camera {
    static func size(_ w: Int, _ h: Int) -> String {
        switch (max(w, h), min(w, h)) {
        case (3840, 2160): w >= h ? "4K" : "4K 9:16"
        case (4032, 3024): "4K 4:3"
        case (1920, 1440): "1440p"
        case (1920, 1080): w >= h ? "HD" : "HD 9:16"
        case (1280, 720): "720p"
        default: "\(w)×\(h)"
        }
    }
    static func formatFPS(_ fps: Double) -> String {
        guard SafeNumber.double(fps, in: SafeNumber.fpsRange) != nil else { return "—" }
        if abs(fps - fps.rounded()) < 0.01, let rate = SafeNumber.int(fps) { return "\(rate)" }
        return String(format: "%.2f", fps)
    }
    var picture: String { "\(Self.size(width, height)) \(Self.formatFPS(fps))" }
    var rate: Int {
        if codec != .hevc {
            let pixels = SafeNumber.multiply(width, height)
            let mbps = codec.bits(pixels) * Double(pixels) * fps / 1_000_000
            return max(10, SafeNumber.int(mbps.rounded(.towardZero)) ?? 0)
        }
        return megabits > 0 ? megabits : suits
    }
    var suits: Int {
        let p = Double(max(1, SafeNumber.multiply(width, height))) * max(1, fps) / 248_832_000.0
        let tens = SafeNumber.int(130.0 * (p > 1 ? pow(p, 0.62) : pow(p, 1.1)) / 10.0) ?? 0
        return max(10, SafeNumber.multiply(tens, 10))
    }
}