import Foundation

extension WitnessStore {
    /// From the moment Previz starts, only the back 1× camera films, in a format it can track.
    var filmsPreviz: Bool { previzActive || previzStarting }
}

/// What the main camera can record right now, and how to change it safely.
@MainActor
struct LeadFormat {
    let path: WritableKeyPath<Setup, Setup.Camera>
    let camera: Setup.Camera
    let sizes: [[Int]]
    let rates: [Double]
    let colours: [Setup.Colour]
    let codecs: [Setup.Codec]
    let stabilisations: [Int]
    /// Stops the camera in use can set. Empty or one value is a fixed aperture.
    let apertures: [Double]
    let defaultAperture: Double
    /// The 1× lens has an adjustable iris, but the LiDAR camera that is filming in its place does not.
    let isIrisHeldByLiDAR: Bool
    let isoRange: ClosedRange<Double>
    let shortestShutter: Double
    let longestShutter: Double
    let minFocusMM: Int
    /// Fastest rate this lens reaches at this size when it films alone.
    let fastestAlone: Double
    let canTrack: Bool
    let isTracking: Bool
    let hasTwoCameras: Bool

    var fps: Double { camera.fps.isFinite && camera.fps > 0 ? camera.fps : 30 }

    init(store: WitnessStore) {
        let gear = store.gear
        let previz = store.filmsPreviz
        let setup = previz ? PrevizState.trackedSetup(store.setup, gear: gear) : store.effectiveSetup()
        let front = !previz && store.effectiveIsFront(for: setup)
        let path = setup.lead(front: front)
        let camera = setup[keyPath: path]
        let two = !previz && store.captureCameras == .both
        let tracking = gear.tracks(setup, front: front)
        self.path = path
        self.camera = camera
        hasTwoCameras = two
        isTracking = tracking
        canTrack = !setup.beside && path == \Setup.back && !gear.live.isEmpty

        // Two cameras top out at 4K 30, so higher rates are not offered.
        let formats = gear.formats(setup, path).filter { !two || $0.beside }
        sizes = Gear.sizes(formats).filter { !two || $0[0] * $0[1] <= 3840 * 2160 }
        rates = Gear.rates(formats, camera).filter { !two || $0 <= 30 }
        let available = Gear.colours(formats, camera)
        colours = [Setup.Colour.normal, .hlg, .log, .log2].filter { available.contains($0) }
        codecs = gear.proRes ? Setup.Codec.allCases : [.hevc]
        stabilisations = Gear.steadying(formats, camera)

        // With LiDAR on, the LiDAR camera films the 1× picture, so its limits are the real ones.
        let lens = gear.lens(front: path == \Setup.face, camera.lens)
        let lidar = !tracking && gear.lidarShared(in: setup, front: front) ? gear.lens(front: false, "lidar") : nil
        let filming = lidar ?? lens
        apertures = filming?.apertures ?? []
        defaultAperture = filming?.defaultAperture ?? 0
        isIrisHeldByLiDAR = lidar != nil && (filming?.apertures.count ?? 0) < 2 && (lens?.apertures.count ?? 0) > 1
        minFocusMM = filming?.minFocusDistanceMM ?? 0
        fastestAlone = Gear.rates(lens?.formats ?? [], camera).max() ?? camera.fps

        let format = tracking ? nil : Gear.format(filming?.formats ?? [], camera, beside: two)
        let low = max(filming?.iso.first ?? 25, format?.minISO ?? 0)
        isoRange = low...max(low + 1, min(filming?.iso.last ?? 6400, format?.maxISO ?? .infinity))
        shortestShutter = format?.minExposureS ?? 1.0 / 8_000
        longestShutter = min(format?.maxExposureS ?? 1, 1 / max(camera.fps, 1))
    }

    /// Changes one value and moves the others to the nearest format the camera supports.
    func update(_ store: WitnessStore, keep: Gear.Kept, _ change: (inout Setup.Camera) -> Void) {
        store.updateSetup { setup in
            guard !store.filmsPreviz else {
                // Previz films the nearest format it can track. Only what this change moved is saved, so the
                // person's own format is still there when Previz ends.
                var next = camera
                change(&next)
                next = Gear.nearest(store.gear.live, next, keep: keep)
                if next.width != camera.width || next.height != camera.height {
                    setup[keyPath: path].width = next.width
                    setup[keyPath: path].height = next.height
                }
                if next.fps != camera.fps { setup[keyPath: path].fps = next.fps }
                if next.colour != camera.colour { setup[keyPath: path].colour = next.colour }
                return
            }
            change(&setup[keyPath: path])
            var trial = setup
            if hasTwoCameras { trial.live = false }
            let formats = store.gear.formats(trial, path)
            guard !formats.isEmpty else { return }
            setup[keyPath: path] = Gear.nearest(formats, setup[keyPath: path], keep: keep, beside: hasTwoCameras)
        }
    }
}