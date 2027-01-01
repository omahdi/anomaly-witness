import Foundation

// MARK: - Setup (the one onboarding choice; an app preference, never part of `Setup`)

enum AppSetupMode: String, CaseIterable, Identifiable, Sendable {
    case companion, solo, scan

    static let defaultsKey = "witness.setupMode.v1"

    /// Saved choice, or the closest match for people who used Witness before this choice existed.
    static func saved(in defaults: UserDefaults = .standard) -> AppSetupMode {
        if let raw = defaults.string(forKey: defaultsKey), let mode = AppSetupMode(rawValue: raw) {
            return mode == .scan ? .solo : mode
        }
        return defaults.string(forKey: "way") == "other" ? .companion : .solo
    }

    func save(in defaults: UserDefaults = .standard) { defaults.set(rawValue, forKey: Self.defaultsKey) }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .companion: "VFX with another camera"
        case .solo: "VFX on this iPhone"
        case .scan: "Scan rooms & 3D"
        }
    }
    var detail: String {
        switch self {
        case .companion: "Mount this iPhone on your main camera to record the room, movement and sound."
        case .solo: "Film with both cameras and depth."
        case .scan: "Scan rooms and objects. Export 3D models and floor plans."
        }
    }
    var symbol: String {
        switch self {
        case .companion: "video.badge.plus"
        case .solo: "iphone.gen3"
        case .scan: "cube.transparent"
        }
    }

    /// Built-in preset that carries this setup.
    var wayID: String { self == .companion ? "other" : "go" }
    var openingMode: ViewfinderMode { .capture }

    /// First supported scan type for this setup; nil when the iPhone cannot scan.
    func openingScan(gear: Gear) -> ScanSubmode? {
        let order: [ScanSubmode] = self == .scan ? [.room, .lidar, .object, .face] : [.lidar, .room, .object, .face]
        return order.first { gear.supports($0) }
    }

    /// Writes capture defaults only. Never touches exposure, looks, storage or Photos preferences.
    func apply(to setup: inout Setup, gear: Gear, bothCameras: Bool) {
        setup.what = .take
        setup.live = true
        setup.lidar = true
        setup.depth = true
        setup.sound.both = true
        setup.scan.face = false
        switch self {
        case .companion:
            setup.main = .other
            setup.face.on = bothCameras && gear.supportsMultiCam
            setup.sound.beep = true
        case .solo, .scan:
            setup.main = .phone
        }
    }
}

// MARK: - Viewfinder modes

/// The three modes people see, mapped onto the engine's `CaptureMode`.
enum ViewfinderMode: String, CaseIterable, Identifiable, Sendable {
    case capture, scan, light

    init(_ mode: CaptureMode) {
        switch mode {
        case .take, .dual, .doItAll, .audio: self = .capture
        case .scan: self = .scan
        case .hdri: self = .light
        }
    }

    var id: String { rawValue }
    var label: String {
        switch self {
        case .capture: "Capture"
        case .scan: "Scan"
        case .light: "Light"
        }
    }
}

/// Jobs opened from Tools that borrow the viewfinder and hide the mode strip until they end.
enum ToolCapture: String, CaseIterable, Identifiable, Sendable {
    case guidedSet, cleanPlate, chart
    case roomScan, spaceScan, objectScan, faceScan, hdri

    var id: String { rawValue }
    var title: String {
        switch self {
        case .guidedSet: "Guided Set Capture"
        case .cleanPlate: "Clean Plate"
        case .chart: "Color Chart"
        case .roomScan: "Room Scan"
        case .spaceScan: "3D Scan"
        case .objectScan: "Object Scan"
        case .faceScan: "Face Scan"
        case .hdri: "HDRI"
        }
    }

    static func scan(_ submode: ScanSubmode) -> ToolCapture {
        switch submode {
        case .room: .roomScan
        case .lidar: .spaceScan
        case .object: .objectScan
        case .face: .faceScan
        }
    }

    static func current(mode: CaptureMode, scan: ScanSubmode, hdri: HDRISubmode) -> ToolCapture? {
        switch mode {
        case .take, .dual, .audio: nil
        case .doItAll: .guidedSet
        case .scan: .scan(scan)
        case .hdri:
            switch hdri {
            case .probe: .hdri
            case .cleanPlate: .cleanPlate
            case .chart: .chart
            }
        }
    }
}

enum CaptureCameraChoice: String, CaseIterable, Identifiable, Sendable {
    case back, both, front

    var id: String { rawValue }
    var label: String {
        switch self {
        case .back: "Back"
        case .both: "Both"
        case .front: "Front"
        }
    }
}

/// A camera reading can change while the app still has a lock to release.
struct VFXLockState: Equatable, Sendable {
    let reading: CameraReading
    let light: Setup.Light
    let exposureFocusOn: Bool
    let whiteBalanceOn: Bool

    private var exposureHeld: Bool { reading.aeLocked || light.way == .hand }
    private var focusHeld: Bool { reading.afLocked || light.focus == .fixed }
    private var exposureFocusHeld: Bool { exposureHeld && focusHeld }
    private var whiteBalanceHeld: Bool { reading.awbLocked || light.whiteByHand }

    // Count the pair as lost only once white balance is engaged or held.
    private var hasLostLock: Bool {
        (exposureFocusOn && !exposureFocusHeld && (whiteBalanceOn || whiteBalanceHeld)) || (whiteBalanceOn && !whiteBalanceHeld)
    }

    var isOn: Bool { (exposureFocusHeld && whiteBalanceHeld) || hasLostLock }
    var isHeldByHand: Bool { light.way == .hand && light.focus == .fixed && light.whiteByHand }

    func toggles(for on: Bool) -> (exposureFocus: Bool, whiteBalance: Bool) {
        if !on { return (exposureFocusOn, whiteBalanceOn) }
        return (!exposureFocusHeld && !exposureFocusOn, !whiteBalanceHeld && !whiteBalanceOn)
    }

    var detail: String {
        if isHeldByHand { return "Held by your manual settings." }
        if hasLostLock {
            switch (exposureHeld, focusHeld, whiteBalanceHeld) {
            case (true, true, true): break
            case (true, false, true): return "Holds exposure and white balance. Focus is not locked."
            case (true, true, false): return "Holds exposure and focus. White balance is not locked."
            case (false, true, true): return "Holds focus and white balance. Exposure is not locked."
            case (true, false, false): return "Holds exposure. Focus and white balance are not locked."
            case (false, true, false): return "Holds focus. Exposure and white balance are not locked."
            case (false, false, true): return "Holds white balance. Exposure and focus are not locked."
            case (false, false, false): return "Exposure, focus, and white balance are not locked."
            }
        } else if light.way == .held, !reading.aeLocked, !reading.afLocked, !reading.awbLocked {
            return "Locks when you record."
        }
        return "Holds exposure, focus, and white balance"
    }
}

extension CameraReading {
    struct Locks: Equatable, Sendable {
        var exposure = false
        var focus = false

        var badge: (text: String, accessibilityLabel: String) {
            if exposure && !focus { return ("AE locked", "AE locked") }
            return ("AE/AF locked", "AE and AF locked")
        }
    }

    var locks: Locks { Locks(exposure: aeLocked, focus: afLocked) }
    var focusLockBadge: (text: String, accessibilityLabel: String) { locks.badge }
}

// MARK: - Video quality

enum VideoQualityPreset: String, CaseIterable, Identifiable, Sendable {
    case bestForVFX, smoothMotion, readyToShare

    var id: String { rawValue }
    var label: String {
        switch self {
        case .bestForVFX: "Best for VFX"
        case .smoothMotion: "Smooth Motion"
        case .readyToShare: "Ready to Share"
        }
    }
    /// `tracked` is false beside another camera, where the iPhone never records its position.
    func detail(tracked: Bool) -> String {
        switch self {
        case .bestForVFX: tracked ? "4K 30, Log, depth" : "4K 30, Log"
        case .smoothMotion: "4K 60, Log, one camera"
        case .readyToShare: tracked ? "4K 30, standard color, depth" : "4K 30, standard color"
        }
    }

    private var fps: Double { self == .smoothMotion ? 60 : 30 }
    private var colour: Setup.Colour { self == .readyToShare ? .normal : .log }
    private var tracks: Bool { self != .smoothMotion }

    private func dress(_ camera: inout Setup.Camera) {
        camera.width = 3840
        camera.height = 2160
        camera.fps = fps
        camera.colour = colour
        camera.codec = .hevc
        camera.megabits = 0
    }

    func apply(to setup: inout Setup, gear: Gear) {
        setup.live = tracks
        setup.lidar = tracks
        setup.depth = tracks
        let leads: [WritableKeyPath<Setup, Setup.Camera>] = setup.beside ? [\.room] : [\.back, \.face]
        for path in leads {
            dress(&setup[keyPath: path])
            let formats = gear.formats(setup, path)
            if !formats.isEmpty { setup[keyPath: path] = Gear.nearest(formats, setup[keyPath: path]) }
        }
    }

    /// nil means Custom: something was changed in Pro.
    static func matching(_ setup: Setup, gear: Gear) -> VideoQualityPreset? {
        let lead: WritableKeyPath<Setup, Setup.Camera> = setup.beside ? \.room : \.back
        return allCases.first { preset in
            var target = setup
            preset.apply(to: &target, gear: gear)
            return target[keyPath: lead] == setup[keyPath: lead] && target.live == setup.live
        }
    }
}

// MARK: - Hardware support

extension Gear {
    func supports(_ scan: ScanSubmode) -> Bool {
        if isSimulated && self == Self.simulatorProfile { return true }
        switch scan {
        case .room: return supportsRoomPlan
        case .lidar: return supportsSceneReconstruction
        case .object: return supportsObjectCapture
        case .face: return supportsFaceTracking
        }
    }

    /// Clamps a two-camera setup to 4K 30 for the main camera and HD 60 for the second, using formats
    /// that can run side by side. LiDAR stays on wherever the iPhone can run it with both.
    func fittingTwoCameras(_ setup: Setup, front: Bool) -> Setup {
        var s = setup
        let used = cameras(s, front: front)
        guard used.count > 1 else { return s }
        let sharesLiDAR = !s.beside && lidarShared(in: s, front: front)
        for (index, path) in used.enumerated() {
            var camera = s[keyPath: path]
            let size = index == 0 ? (width: 3840, height: 2160) : (width: 1920, height: 1080)
            if SafeNumber.multiply(camera.width, camera.height) > SafeNumber.multiply(size.width, size.height) {
                camera.width = size.width
                camera.height = size.height
            }
            camera.fps = min(camera.fps, index == 0 ? 30 : 60)
            var options = formats(s, path)
            if sharesLiDAR, path != \.face, camera.lens == "wide" {
                // The LiDAR camera films this picture, so it has to offer the size with depth.
                let withDepth = (lens(front: false, "lidar")?.formats ?? []).filter { $0.depth && $0.beside }
                if !withDepth.isEmpty { options = withDepth }
            }
            s[keyPath: path] = options.contains(where: \.beside) ? Gear.nearest(options, camera, beside: true) : camera
        }
        // Some lenses, such as 4×, cannot run with the front camera and LiDAR at once.
        if !s.beside, s.lidar, clash(s, front: front) != nil {
            let withoutLiDAR = s.with { $0.lidar = false }
            if clash(withoutLiDAR, front: front) == nil { return withoutLiDAR }
        }
        return s
    }
}

// MARK: - Preferences shared by every preset

extension Setup {
    /// Keeps the person's own choices when the app moves to another built-in preset.
    mutating func adoptPreferences(from old: Setup) {
        files = old.files
        screen = old.screen
        script = old.script
        elevator = old.elevator
        hdri = old.hdri
        light.mains = old.light.mains
        sound.bluetooth = old.sound.bluetooth
        sound.windNoiseRemoval = old.sound.windNoiseRemoval
        sound.foaFlipX = old.sound.foaFlipX
    }

    /// Resets every control that no longer has a switch, so nobody keeps a hidden value.
    mutating func resetRetiredControls() {
        let fresh = Setup()
        let cameras: [WritableKeyPath<Setup, Camera>] = [\.face, \.back, \.room]
        for path in cameras {
            self[keyPath: path].megabits = 0
            self[keyPath: path].stabilisation = 0
            self[keyPath: path].straightened = false
            self[keyPath: path].lowLightNR = false
            self[keyPath: path].lockFrameDuration = true
        }
        room.lens = fresh.room.lens
        light.lockSecondary = true
        light.warnOnShift = true
        sound.side = fresh.sound.side
        sound.strategy = fresh.sound.strategy
        sound.polar = fresh.sound.polar
        sound.both = true
        sound.meter = true
        sound.saveWAVStems = true
        sound.saveRawFOA = true
        sound.beep = true
        sound.volume = fresh.sound.volume
        scan = fresh.scan
        elevator.seconds = fresh.elevator.seconds
        screen.crosshair = false
        screen.safeAreas = false
        screen.pip = true
        screen.me = false
        screen.zebraThreshold = fresh.screen.zebraThreshold
        screen.zebraRGB = true
        screen.peakingSensitivity = fresh.screen.peakingSensitivity
        screen.peakingColor = fresh.screen.peakingColor
        screen.matteOpacity = fresh.screen.matteOpacity
        files.computeManifest = true
        files.fragmentSeconds = fresh.files.fragmentSeconds
        files.smudgeDetection = true
        let width = hdri.resolutionWidth
        hdri = fresh.hdri
        hdri.resolutionWidth = width
        doItAllSteps = fresh.doItAllSteps
    }
}

// MARK: - Store state derived from the engine's own fields

@MainActor
extension WitnessStore {
    var viewfinderMode: ViewfinderMode { ViewfinderMode(mode) }

    /// The tool that currently owns the viewfinder, if any.
    var toolCapture: ToolCapture? {
        ToolCapture.current(mode: mode, scan: scanSubmode, hdri: hdriSubmode)
    }

    /// How Capture films by default: `.dual` records both cameras, `.take` only the one in focus.
    /// Until the hardware is known, this assumes both can run.
    var captureMode: CaptureMode {
        let canRunBoth = gear.supportsMultiCam || !didDiscoverGear
        return recordBothCameras && canRunBoth && !setup.beside && setup.what == .take ? .dual : .take
    }

    /// What the Record Both Cameras switch shows.
    var recordsBothCameras: Bool {
        setup.beside ? setup.face.on && gear.supportsMultiCam : captureMode == .dual
    }

    /// The cameras running now.
    var captureCameras: CaptureCameraChoice {
        if setup.beside { return setup.face.on && gear.supportsMultiCam ? .both : .back }
        if mode == .dual { return .both }
        return isFront ? .front : .back
    }

    var scanChoices: [ScanSubmode] {
        [ScanSubmode.room, .lidar, .object, .face].filter { gear.supports($0) }
    }

    var vfxLock: VFXLockState {
        let light = setup.light
        // The simulator reports its locks through the reading, including manual values.
        let exposureFocusOn = isSimulated
            ? (reading.aeLocked && light.way != .hand) || (reading.afLocked && light.focus != .fixed)
            : focusLocked
        let whiteBalanceOn = isSimulated ? reading.awbLocked && !light.whiteByHand : whiteBalanceLocked
        return VFXLockState(reading: reading, light: light, exposureFocusOn: exposureFocusOn, whiteBalanceOn: whiteBalanceOn)
    }

    var videoQuality: VideoQualityPreset? { VideoQualityPreset.matching(setup, gear: gear) }

    /// One definition of what the cameras really run, for the engine and the viewfinder.
    func effectiveSetup(from base: Setup? = nil) -> Setup {
        var s = base ?? setup
        if !s.beside, s.back.lens != "wide" { s.live = false }
        if s.beside {
            if mode == .dual { s.live = false; s.face.on = true }
            if !gear.supportsMultiCam { s.face.on = false }
        } else if mode == .dual, gear.supportsMultiCam || !didDiscoverGear {
            // The other camera records next to the one in focus. ARKit cannot run at the same time.
            s.live = false
            s.room.on = isFront
            if !isFront { s.face.on = true }
        } else {
            s.room.on = false
            if !isFront { s.face.on = false }
        }
        return gear.isEmpty ? s : gear.fittingTwoCameras(s, front: effectiveIsFront(for: s))
    }

    func effectiveIsFront(for s: Setup) -> Bool { !s.beside && isFront }

    /// True when the next take saves the camera's position as well as its picture.
    var tracksCamera: Bool {
        guard mode == .take || mode == .doItAll else { return false }
        let s = effectiveSetup()
        return gear.tracks(s, front: effectiveIsFront(for: s))
    }
}

// MARK: - Record Both Cameras (an app preference, never part of `Setup`)

enum BothCamerasPreference {
    static let defaultsKey = "witness.recordBothCameras.v1"

    static func isSaved(in defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: defaultsKey) != nil }
    /// On until someone turns it off.
    static func saved(in defaults: UserDefaults = .standard) -> Bool {
        isSaved(in: defaults) ? defaults.bool(forKey: defaultsKey) : true
    }
}
