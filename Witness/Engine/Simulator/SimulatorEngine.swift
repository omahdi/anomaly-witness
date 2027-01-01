#if targetEnvironment(simulator)
import Foundation
@preconcurrency import AVFoundation
import CoreVideo
import CoreGraphics
import UIKit
import simd
import os

/// Full-fidelity interactive Simulator engine: drives live telemetry, motion, dual-mic meters,
/// real H.264 `.mov` + WAV + CSV + LZFSE + EXR/HDR + OBJ/PLY/USDZ capture, and `-reel`/`-space` replay.
/// Leaves `LiveFrameHub` `primary`/`secondary` as `nil` when NOT replaying `-reel`/`-space` so the
/// 60 fps procedural Metal VFX-studio viewfinder shader renders with zero CPU waste.
@MainActor
final class SimulatorEngine {
    struct SimTakeResult: @unchecked Sendable {
        var seconds: Double
        var mainStream: String
        var streamStats: [StreamDropStats]
        var verdict: Verdict
        var audioPeakLinear: Float
        var audioDistinctness: AudioDistinctness
        var chirps: [Double]
        var info: [String: Any]
    }

    struct SimScanResult: Sendable {
        var seconds: Double
        var frames: Int
        var hasHDRIProbe: Bool
        var hasFaceScan: Bool
        var streamStats: [StreamDropStats]
    }

    private unowned let store: WitnessStore
    private let clockSync: ClockSync
    private var tickTimer: Timer?
    private var tickPhase: Double = 0
    private var startedAt: Double = 0
    private var isRunning = false
    private var replay: BundleReplayer?
    private var reelURL: URL?
    private var spaceURL: URL?

    // Active simulated recording/tool tasks
    private var takeSession: SimTakeSession?
    private var scanTask: Task<Void, Never>?
    private var scanStartHost: Double = 0
    private var scanDir: URL?
    private var scanIsFace = false
    private var objectTask: Task<Void, Never>?
    private var objectDir: URL?
    private var roomPlanTask: Task<Void, Never>?
    private var roomPlanDir: URL?
    private var wildTask: Task<Void, Never>?
    private var wildStartHost: Double = 0
    private var wildDir: URL?
    private var wildTag = "Dialogue"
    private var wildNote = ""
    private var irTask: Task<Void, Never>?
    private var capturedHDRISectors: [HDRSectorCapture] = []
    private var reservedCleanPlateIndex = 0
    private var reservedChartIndex = 0
    private var clipHoldFront = false
    private var clipHoldBack = false
    private var peakHoldFront: Float = -16
    private var peakHoldBack: Float = -42
    private var simAEManualLock = false
    private var simAWBManualLock = false

    var onScanCovered: (() -> Void)?
    var onWildTrackFinished: ((WildTrackInfo, URL?) -> Void)?
    var onIRFinished: ((IRSnapshot, URL?) -> Void)?
    var onObjectCaptureFinished: ((URL?) -> Void)?
    var onRoomPlanFinished: ((URL?) -> Void)?

    init(store: WitnessStore, clockSync: ClockSync) {
        self.store = store
        self.clockSync = clockSync
    }

    var isReplaying: Bool { replay != nil }

    func configureReplay(reelPath: String?, spacePath: String?) {
        reelURL = reelPath.map { URL(fileURLWithPath: $0) }
        spaceURL = spacePath.map { URL(fileURLWithPath: $0) }
    }

    func start(label: String) {
        isRunning = true
        if startedAt == 0 { startedAt = ClockSync.hostTimeNow() }
        store.calibrations = LensCalibrationEngine.simulatorSummaries()
        store.sun = SunPosition.compute(date: .now, latitude: 35, longitude: -120, altitudeM: 5, trueHeadingDeg: 142)
        store.audioRoute = makeRouteInfo()
        updateSecondaryFeedFlag()
        updateReading()

        if let rURL = reelURL ?? spaceURL?.appending(path: "scan/room.mov"),
           FileManager.default.fileExists(atPath: rURL.path) {
            if replay == nil {
                let rep = BundleReplayer(
                    videoURL: rURL,
                    spaceDir: spaceURL,
                    frameHub: store.frameHub,
                    meterHub: store.meterHub,
                    isFront: reelURL != nil && spaceURL == nil
                )
                replay = rep
                rep.start()
                AppLogger.info("sim", "replaying \(rURL.path)")
            }
        } else {
            // Leave frameHub nil so procedural Metal viewfinder renders at 60 fps.
            replay?.stop()
            replay = nil
            store.frameHub.clearAll()
        }

        if tickTimer == nil {
            let t = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.tick() }
            }
            tickTimer = t
        }
        tick()
        AppLogger.debug("sim", "started (\(label))")
    }

    func stop() {
        isRunning = false
        tickTimer?.invalidate()
        tickTimer = nil
        replay?.stop()
        replay = nil
        store.frameHub.clearAll()
    }

    func updateSecondaryFeedFlag() {
        let s = store.previzActive ? PrevizState.trackedSetup(store.setup, gear: store.gear) : store.effectiveSetup()
        let second = s.second(front: store.effectiveIsFront(for: s))
        store.hasSecondaryFeed = s[keyPath: second].on
            && (store.mode == .take || store.mode == .dual || store.mode == .doItAll)
        let cam = store.previzActive ? s.back : store.activeCamera
        if cam.width > 0, cam.height > 0 {
            store.activePreviewAspect = CGFloat(cam.width) / CGFloat(cam.height)
        }
    }

    func updateReading() {
        let s = store.previzActive ? PrevizState.trackedSetup(store.setup, gear: store.gear) : store.setup
        let cam = store.previzActive ? s.back : store.activeCamera
        let isFront = !s.beside && store.isFront
        let lens = store.gear.lens(front: isFront, cam.lens)
        let role = s.beside ? "room" : (isFront ? "face" : "back")
        let readout = LensCalibrationEngine.readoutProfile(model: "iPhone19,2", role: role, width: cam.width, fps: cam.fps)
        let space: ColorDescriptor.Space = switch cam.colour {
        case .log: .appleLog
        case .log2: .appleLog2
        case .hlg: .hlgBT2020
        case .normal: .rec709
        }
        let exp = s.light.seconds(cam.fps)
        let iso = s.light.way == .hand ? s.light.iso : max(50, min(3200, (200.0 * pow(2.0, s.light.evBias)).rounded()))
        let ap = s.light.aperture > 0 ? s.light.aperture : (lens?.defaultAperture ?? 1.6)
        let lp = s.light.focus == .fixed ? s.light.distance : 0.64
        let fd = LensCalibrationEngine.estimateFocusDistanceM(
            lensPosition: Float(lp),
            minFocusDistanceMM: lens?.minFocusDistanceMM ?? 120
        )
        let aeLocked = simAEManualLock || s.light.way == .hand || (store.phase == .recording && s.light.way == .held)
        let awbLocked = simAWBManualLock || s.light.whiteByHand || (store.phase == .recording && s.light.way == .held)
        let afLocked = simAEManualLock || s.light.focus == .fixed || (store.phase == .recording && s.light.way == .held)

        store.reading = CameraReading(
            iso: iso,
            exposureSeconds: exp,
            aperture: ap,
            lensPosition: lp,
            focusDistanceM: fd.metres ?? 1.85,
            focusDistanceSource: fd.source,
            kelvin: s.light.whiteByHand ? s.light.kelvin : 5200,
            tint: s.light.whiteByHand ? s.light.tint : 2,
            wbGains: SIMD3<Float>(1.92, 1.0, 1.61),
            evOffset: s.light.evBias,
            aeLocked: aeLocked,
            awbLocked: awbLocked,
            afLocked: afLocked,
            focalLength35mm: lens?.focalLength35mm ?? 24,
            activeStabilization: cam.stabilisation,
            resolution: CGSize(width: cam.width, height: cam.height),
            fps: cam.fps,
            colorSpace: space,
            range: .tv,
            bitDepth: space == .rec709 ? 8 : 10,
            chromaSubsampling: cam.codec == .hevc ? "4:2:0" : "4:2:2",
            readoutMs: readout.seconds.map { $0 * 1000.0 },
            readoutAxis: readout.axis,
            readoutSource: readout.source
        )
        store.telemetry.activeColor = space
        store.focusLocked = afLocked
    }

    func toggleAEAFLock() {
        simAEManualLock.toggle()
        updateReading()
    }

    func toggleAWBLock() {
        simAWBManualLock.toggle()
        updateReading()
    }

    func resetClipHold() {
        clipHoldFront = false
        clipHoldBack = false
    }

    func setFlickerActive(_ active: Bool) {
        if active {
            store.flicker = makeFlickerReading(phase: tickPhase)
        } else {
            store.flicker.isAnalyzing = false
        }
    }

    func setAudioDataSource(_ name: String) {
        store.audioRoute.selectedDataSource = name
    }

    func setAudioPolarPattern(_ polar: Setup.Sound.Polar) {
        store.audioRoute.selectedPolarPattern = polar
    }

    func setInputGain(_ gain: Float) {
        store.audioRoute.inputGain = min(1, max(0, gain))
    }

    func refreshAudioRoute() {
        store.audioRoute = makeRouteInfo()
    }

    private func makeRouteInfo() -> AudioRouteInfo {
        let s = store.setup.sound
        return AudioRouteInfo(
            inputName: "iPhone Microphone",
            portType: "BuiltInMic",
            isExternal: false,
            availableDataSources: ["Front", "Back", "Bottom"],
            selectedDataSource: s.side == .room ? "Back" : s.side == .bottom ? "Bottom" : "Front",
            supportedPolarPatterns: [.omnidirectional, .cardioid, .subcardioid, .stereo],
            selectedPolarPattern: s.polar,
            maxChannels: 4,
            activeChannels: s.both ? 2 : 1,
            sampleRate: 48_000,
            isInputGainSettable: false,
            inputGain: s.inputGain >= 0 ? Float(s.inputGain) : 0.5,
            inputLatencyMs: 7.8,
            outputLatencyMs: 11.4,
            activeMicMode: "standard",
            supportsFOA: true,
            supportsStereo: true,
            hardwareNote: "Simulated iPhone 18 Pro FOA 4-ch array"
        )
    }

    private func tick() {
        guard isRunning else { return }
        tickPhase += 0.1
        let now = ClockSync.hostTimeNow()

        // Smooth handheld motion sample.
        let pitch = 1.4 * sin(tickPhase * 0.55) - 0.8
        let roll = 0.65 * sin(tickPhase * 0.37 + 0.4)
        let yaw = (142.0 + 3.0 * sin(tickPhase * 0.2)).truncatingRemainder(dividingBy: 360)
        let rollRad = roll * .pi / 180.0
        let grav: SIMD3<Double> = switch store.interfaceOrientation {
        case .landscapeRight: SIMD3(-cos(rollRad), sin(rollRad), -0.04)
        case .landscapeLeft: SIMD3(cos(rollRad), -sin(rollRad), -0.04)
        default: SIMD3(sin(rollRad), -cos(rollRad), -0.04)
        }
        let turnRate = abs(0.03 * cos(tickPhase * 0.55)) + abs(0.02 * sin(tickPhase * 0.9))
        store.meterHub.pushMotion(MeterHub.MotionSample(
            pitchDeg: pitch, rollDeg: roll, yawDeg: yaw,
            gravity: grav, turningRadS: turnRate, tHost: now
        ))

        // Dual-mic audio meter: front ~ -16 dBFS, back ~ -42 dBFS, .distinct, corr ~ 0.28.
        let fPeak = Float(-16.0 + 3.2 * sin(tickPhase * 2.7) + 1.4 * cos(tickPhase * 5.3))
        let bPeak = Float(-42.0 + 1.8 * sin(tickPhase * 1.9 + 1.1) + 0.9 * cos(tickPhase * 3.7))
        peakHoldFront = max(fPeak, peakHoldFront - 0.6)
        peakHoldBack = max(bPeak, peakHoldBack - 0.6)
        let s = store.setup.sound
        let channels: [AudioChannelMeter]
        if s.both {
            channels = [
                AudioChannelMeter(id: "front", label: "F", role: "Talent (Front)", peakDBFS: fPeak, peakHoldDBFS: peakHoldFront, rmsDBFS: fPeak - 4.8, lufsM: fPeak - 5.1, lufsS: -20.4, clipped: clipHoldFront, clippedSamples: 0),
                AudioChannelMeter(id: "back", label: "B", role: "Room (Back)", peakDBFS: bPeak, peakHoldDBFS: peakHoldBack, rmsDBFS: bPeak - 3.6, lufsM: bPeak - 4.0, lufsS: -45.2, clipped: clipHoldBack, clippedSamples: 0),
            ]
        } else {
            channels = [
                AudioChannelMeter(id: "front", label: "M", role: "Primary", peakDBFS: fPeak, peakHoldDBFS: peakHoldFront, rmsDBFS: fPeak - 4.8, lufsM: fPeak - 5.1, lufsS: -20.4, clipped: clipHoldFront, clippedSamples: 0),
            ]
        }
        let corr = Float(0.28 + 0.04 * sin(tickPhase * 0.8))
        let snap = AudioMeterSnapshot(
            channels: channels,
            correlation: s.both ? corr : 1.0,
            frontBackDiffDB: s.both ? (fPeak - bPeak) : 0,
            distinctness: s.both ? .distinct : .single,
            integratedLUFS: -19.8,
            sampleRate: 48_000,
            bitDepth: 24,
            activeStrategy: s.both ? "FOA → Front/Back" : "Directional",
            timestamp: now
        )
        store.meterHub.pushAudio(snap)
        store.audioSummary = snap

        // Update HDRI target guidance smoothly toward the next uncaptured sector.
        if store.mode == .hdri && store.hdriSubmode == .probe {
            if let next = store.hdriProgress.sectors.first(where: { !$0.captured }) {
                store.hdriProgress.nearestSectorID = next.id
                store.hdriProgress.currentAzimuthDeg = (next.azimuthDeg + 2.5 * sin(tickPhase * 0.9) + 360).truncatingRemainder(dividingBy: 360)
                store.hdriProgress.currentElevationDeg = next.elevationDeg + 1.8 * cos(tickPhase * 0.7)
                store.hdriProgress.alignedToTarget = true
            } else {
                store.hdriProgress.nearestSectorID = nil
                store.hdriProgress.alignedToTarget = false
            }
        }

        if store.flicker.isAnalyzing {
            store.flicker = makeFlickerReading(phase: tickPhase)
        }

        // Light telemetry refresh (pitch/roll/yaw/heading/timecode/hwCost).
        store.telemetry.pitchDeg = pitch
        store.telemetry.rollDeg = roll
        store.telemetry.yawDeg = yaw
        store.telemetry.headingDeg = yaw
        store.telemetry.trackingState = 2
        store.telemetry.trackingReason = ""
        store.telemetry.hardwareCost = store.hasSecondaryFeed ? 0.62 : 0.34
        store.telemetry.systemPressureCost = store.hasSecondaryFeed ? 0.48 : 0.22
        store.telemetry.bufferPressure = store.phase.isActivelyRecording ? 0.08 + 0.03 * sin(tickPhase) : 0
        if store.survey.active {
            store.survey.reticleDistanceM = 2.14 + 0.06 * sin(tickPhase * 0.6)
            store.survey.reticleHitValid = true
            store.telemetry.cameraHeightM = store.survey.cameraHeightM
        }
        if store.isRecordingWildTrack {
            store.wildTrackElapsed = max(0, now - wildStartHost)
        }
    }

    private func makeFlickerReading(phase: Double) -> FlickerReading {
        let jitter = 0.2 * sin(phase * 1.7)
        let mod = 11.4 + 0.6 * cos(phase * 1.3)
        let spec: [Float] = (0..<72).map { i in
            let f = Double(40 + i * 5)
            let p1 = exp(-pow((f - 120.0) / 8.0, 2)) * 0.92
            let p2 = exp(-pow((f - 240.0) / 10.0, 2)) * 0.28
            let floor = 0.03 + 0.015 * abs(sin(Double(i) * 1.3 + phase))
            return Float(min(1.0, p1 + p2 + floor))
        }
        return FlickerReading(
            isAnalyzing: true,
            detectedHz: 120.0 + jitter,
            mainsHz: 60,
            modulationPercent: mod,
            severity: "moderate",
            systemFlickerSignal: true,
            recommendedShutters: [30, 60, 120],
            spectrum: spec,
            note: "120 Hz LED flicker detected (60 Hz mains)"
        )
    }

    // MARK: - Real Simulated Take Recording

    func startTake(bundleURL: URL, takeDir: URL, audioDir: URL, setup: Setup, isFront: Bool) async throws {
        let session = try SimTakeSession(
            bundleURL: bundleURL, takeDir: takeDir, audioDir: audioDir,
            setup: setup, isFront: isFront, previz: store.previzActive,
            orientation: store.interfaceOrientation, clockSync: clockSync
        )
        takeSession = session
        session.start()
        updateReading()
    }

    func stopTake() async -> SimTakeResult? {
        guard let session = takeSession else { return nil }
        takeSession = nil
        let res = await session.stop()
        updateReading()
        return res
    }

    // MARK: - Simulated LiDAR & Face Scan

    func startScan(scanDir: URL, isFace: Bool) {
        self.scanDir = scanDir
        self.scanIsFace = isFace
        self.scanStartHost = ClockSync.hostTimeNow()
        store.scanProgress = ScanProgress(trackingLabel: "Tracking", worldMappingStatus: "extending", ambientLumens: 1080, ambientKelvin: 5200)
        scanTask?.cancel()
        scanTask = Task { @MainActor [weak self] in
            var step = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { break }
                step += 1
                var p = self.store.scanProgress
                p.elapsedSeconds = Double(step) * 0.25
                if isFace {
                    p.seesFace = true
                    p.faceFrameCount = step * 7
                    p.vertexCount = 1220
                    p.triangleCount = 2304
                    p.coverageFraction = min(1.0, Double(step) / 16.0)
                    p.statusNote = "Tracking 52 blendshapes"
                } else {
                    let bins = min(8, step / 2)
                    for i in 0..<bins { p.azimuthBins[i] = true }
                    p.lookedUp = step >= 14
                    p.lookedDown = step >= 18
                    let covered = p.azimuthBins.filter { $0 }.count + (p.lookedUp ? 1 : 0) + (p.lookedDown ? 1 : 0)
                    p.coverageFraction = Double(covered) / 10.0
                    p.vertexCount = min(18_400, step * 680)
                    p.triangleCount = min(31_200, step * 1140)
                    p.meshAnchorCount = min(8, 1 + step / 3)
                    p.keyframeCount = min(24, step)
                    p.lampBracketCount = min(6, step / 3)
                    p.depthFrameCount = step * 4
                    p.highConfidenceRatio = 0.89
                    p.estimatedAreaM2 = min(22.9, Double(step) * 1.3)
                    p.worldMappingStatus = step >= 10 ? "mapped" : "extending"
                    if step == 18 { self.onScanCovered?() }
                }
                self.store.scanProgress = p
            }
        }
    }

    func captureNeutralFace() {
        store.scanProgress.statusNote = "Neutral face captured"
        if let dir = scanDir {
            let faceDir = dir.lastPathComponent == "face" ? dir : dir.appending(path: "face")
            try? FileManager.default.createDirectory(at: faceDir, withIntermediateDirectories: true)
            let mesh = Self.makeTinyFaceMesh()
            try? OBJExporter.write(mesh, to: faceDir.appending(path: "neutral.obj"))
        }
    }

    func stopScan() async -> SimScanResult {
        scanTask?.cancel()
        scanTask = nil
        let dur = max(0.5, ClockSync.hostTimeNow() - scanStartHost)
        let dir = scanDir
        let isFace = scanIsFace
        scanDir = nil

        guard let dir else {
            return SimScanResult(seconds: dur, frames: 0, hasHDRIProbe: false, hasFaceScan: false, streamStats: [])
        }
        let t0 = scanStartHost
        if isFace {
            let faceDir = dir.appending(path: "face")
            try? FileManager.default.createDirectory(at: faceDir, withIntermediateDirectories: true)
            let mesh = Self.makeTinyFaceMesh()
            try? OBJExporter.write(mesh, to: faceDir.appending(path: "neutral.obj"))
            let header = "face,t,m00,m10,m20,m30,m01,m11,m21,m31,m02,m12,m22,m32,m03,m13,m23,m33,look_x,look_y,look_z," + ARScanEngine.blendShapeLocations.map(\.rawValue).joined(separator: ",")
            if let w = try? AsyncTableWriter(url: faceDir.appending(path: "face.csv"), header: header) {
                let zeros = Array(repeating: "0.0000", count: 52)
                for i in 0..<10 {
                    let row = ["\(i)", WitnessCSV.fmt(t0 + Double(i) / 30.0), "1","0","0","0","0","1","0","0","0","0","1","0","0","0","-0.55","1","0","0","1"] + zeros
                    w.appendRow(row)
                }
                await w.close()
            }
            SafeJSON.write(["vertices": mesh.vertices.count, "triangles": mesh.indices.map(Int.init), "uv": [Float]()], to: faceDir.appending(path: "face_topology.json"))
            SafeJSON.write(["kind": "face_scan", "frames": 10, "seconds": dur, "is_simulated": true], to: faceDir.appending(path: "info.json"))
            return SimScanResult(seconds: dur, frames: 10, hasHDRIProbe: false, hasFaceScan: true, streamStats: [])
        }

        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let mesh = StudioSceneRenderer.makeArchitecturalRoomMesh()
        try? OBJExporter.write(mesh, to: dir.appending(path: "room.obj"))
        try? PLYExporter.write(mesh, to: dir.appending(path: "room_colored.ply"), ascii: false)
        let poses = StudioSceneRenderer.makeCurvedPoses(count: 60, tStart: t0, fps: 30)
        await DemoBundleSeeder.writePathCSV(to: dir.appending(path: "path.csv"), poses: poses)
        SafeJSON.write([
            "kind": "scan", "seconds": dur, "dropped": 0, "frames": poses.count,
            "mesh_parts": 6, "sides": 8, "looked_up": true,
            "vertices": mesh.vertices.count, "triangles": mesh.triangleCount,
            "chirps": [Double](), "is_simulated": true,
        ], to: dir.appending(path: "info.json"))
        let st = StreamDropStats(stream: "scan", nominalFPS: 30, writtenFrames: poses.count, expectedSlots: poses.count, droppedFrames: 0, boundaryIgnored: 0, thermalShed: 0, minDtMs: 33.3, medianDtMs: 33.3, maxDtMs: 33.4, firstTHost: t0, lastTHost: t0 + 2.0, reasons: [:])
        return SimScanResult(seconds: dur, frames: poses.count, hasHDRIProbe: false, hasFaceScan: false, streamStats: [st])
    }

    private static func makeTinyFaceMesh() -> MeshData {
        var m = MeshData()
        let nx = 8, ny = 8
        for j in 0...ny {
            let v = Float(j) / Float(ny) * 2 - 1
            for i in 0...nx {
                let u = Float(i) / Float(nx) * 2 - 1
                let z = max(0, 1 - 0.5 * (u * u + v * v)) * 0.06
                m.vertices.append(SIMD3(u * 0.075, v * 0.095, z))
                m.normals.append(simd_normalize(SIMD3(u * 0.3, v * 0.2, 1)))
            }
        }
        for j in 0..<ny {
            for i in 0..<nx {
                let a = UInt32(j * (nx + 1) + i)
                let b = a + 1, c = a + UInt32(nx + 1), d = c + 1
                m.indices.append(contentsOf: [a, b, d, a, d, c])
            }
        }
        return m
    }

    // MARK: - Simulated Object Capture & RoomPlan

    func objectPrepare(objectDir: URL) {
        self.objectDir = objectDir
        store.objectCapture = ObjectCaptureSnapshot(stage: .ready, shotsTaken: 0, maxShots: 200, passCount: 1, canCaptureShot: true, isAutoCapture: true)
    }

    func objectStartDetecting() {
        store.objectCapture.stage = .detecting
        store.objectCapture.feedback = []
    }

    func objectResetDetection() {
        objectTask?.cancel()
        store.objectCapture = ObjectCaptureSnapshot(stage: .ready, shotsTaken: 0, maxShots: 200, passCount: 1, canCaptureShot: true, isAutoCapture: store.objectCapture.isAutoCapture)
    }

    func objectStartCapturing() {
        store.objectCapture.stage = .capturing
        store.objectCapture.canCaptureShot = true
        objectTask?.cancel()
        objectTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard let self, !Task.isCancelled, self.store.objectCapture.stage == .capturing else { break }
                guard self.store.objectCapture.isAutoCapture else { continue }
                let maxShots = self.store.objectCapture.maxShots
                self.store.objectCapture.shotsTaken = min(maxShots, self.store.objectCapture.shotsTaken + 2)
                if self.store.objectCapture.shotsTaken >= min(maxShots, 36 * self.store.objectCapture.passCount) {
                    self.store.objectCapture.stage = .passDone
                    break
                }
            }
        }
    }

    func objectRequestShot() {
        store.objectCapture.shotsTaken = min(200, store.objectCapture.shotsTaken + 1)
    }

    func objectBeginNewPass(flipped: Bool) {
        _ = flipped
        store.objectCapture.passCount += 1
        objectStartCapturing()
    }

    func objectSetAuto(_ enabled: Bool) {
        store.objectCapture.isAutoCapture = enabled
    }

    func objectFinish(reconstructOnDevice: Bool) {
        objectTask?.cancel()
        let dir = objectDir
        let shots = max(12, store.objectCapture.shotsTaken)
        store.objectCapture.stage = .reconstructing
        store.objectCapture.reconstructionProgress = 0.1
        objectTask = Task { @MainActor [weak self] in
            var outURL: URL?
            if let dir {
                let imgDir = dir.appending(path: "images")
                try? FileManager.default.createDirectory(at: imgDir, withIntermediateDirectories: true)
                if reconstructOnDevice {
                    for p in [0.3, 0.65, 0.9] {
                        try? await Task.sleep(for: .milliseconds(120))
                        guard !Task.isCancelled else { return }
                        self?.store.objectCapture.reconstructionProgress = p
                    }
                    let u = dir.appending(path: "object.usdz")
                    try? USDZExporter.write(StudioSceneRenderer.makeArchitecturalRoomMesh(), to: u)
                    if FileManager.default.fileExists(atPath: u.path) { outURL = u }
                }
                SafeJSON.write(["shots": shots, "detail": "reduced", "reconstructed": reconstructOnDevice, "is_simulated": true], to: dir.appending(path: "info.json"))
            }
            guard let self, !Task.isCancelled else { return }
            self.store.objectCapture.reconstructionProgress = 1.0
            self.store.objectCapture.outputURL = outURL
            self.store.objectCapture.stage = .completed
            self.onObjectCaptureFinished?(outURL)
        }
    }

    func objectCancel() {
        objectTask?.cancel()
        objectTask = nil
        store.objectCapture = ObjectCaptureSnapshot(stage: .idle)
    }

    func roomPlanStart(roomPlanDir: URL) {
        self.roomPlanDir = roomPlanDir
        store.roomPlan = RoomPlanSnapshot(stage: .scanning, wallCount: 1, doorCount: 0, windowCount: 0, objectCount: 0, floorAreaM2: 6.4, ceilingHeightM: 2.85)
        roomPlanTask?.cancel()
        roomPlanTask = Task { @MainActor [weak self] in
            for step in 1...6 {
                try? await Task.sleep(for: .milliseconds(350))
                guard let self, !Task.isCancelled else { return }
                self.store.roomPlan = RoomPlanSnapshot(
                    stage: .scanning,
                    wallCount: min(4, 1 + step / 2),
                    doorCount: step >= 3 ? 1 : 0,
                    windowCount: step >= 2 ? 1 : 0,
                    objectCount: min(3, step / 2),
                    floorAreaM2: min(22.88, 6.4 + Double(step) * 2.8),
                    ceilingHeightM: 2.85
                )
            }
        }
    }

    func roomPlanFinish() {
        roomPlanTask?.cancel()
        let dir = roomPlanDir
        store.roomPlan.stage = .processing
        roomPlanTask = Task { @MainActor [weak self] in
            var outURL: URL?
            if let dir {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let mesh = StudioSceneRenderer.makeArchitecturalRoomMesh()
                let u = dir.appending(path: "room.usdz")
                let up = dir.appending(path: "room_parametric.usdz")
                try? USDZExporter.write(mesh, to: u)
                try? USDZExporter.write(mesh, to: up)
                SafeJSON.write(["walls": 4, "doors": 1, "windows": 1, "objects": 3, "floor_area_m2": 22.88, "ceiling_height_m": 2.85, "is_simulated": true], to: dir.appending(path: "room.json"))
                if FileManager.default.fileExists(atPath: u.path) { outURL = u }
            }
            guard let self, !Task.isCancelled else { return }
            self.store.roomPlan.wallCount = 4
            self.store.roomPlan.doorCount = 1
            self.store.roomPlan.windowCount = 1
            self.store.roomPlan.objectCount = 3
            self.store.roomPlan.floorAreaM2 = 22.88
            self.store.roomPlan.ceilingHeightM = 2.85
            self.store.roomPlan.outputURL = outURL
            self.store.roomPlan.stage = .completed
            self.onRoomPlanFinished?(outURL)
        }
    }

    func roomPlanCancel() {
        roomPlanTask?.cancel()
        roomPlanTask = nil
        store.roomPlan = RoomPlanSnapshot(stage: .idle)
    }

    // MARK: - Simulated HDRI, Clean Plate & Chart

    func resetHDRI() {
        capturedHDRISectors.removeAll()
        reservedCleanPlateIndex = 0
        reservedChartIndex = 0
        store.hdriProgress = HDRIProgress()
    }

    func captureHDRISector() {
        guard let idx = store.hdriProgress.sectors.firstIndex(where: { !$0.captured }) else { return }
        store.hdriProgress.sectors[idx].captured = true
        let sec = store.hdriProgress.sectors[idx]
        // Sample a small 64x48 linear patch with realistic directional brightness for real stitching.
        let env = StudioSceneRenderer.makeStudioHDRI(width: 128)
        let pw = 64, ph = 48
        var rgb = [Float](repeating: 0.12, count: pw * ph * 3)
        let az = Float(sec.azimuthDeg * .pi / 180.0)
        let el = Float(sec.elevationDeg * .pi / 180.0)
        let u0 = Int(((az / (2 * .pi)).truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * Float(env.width)) % env.width
        let v0 = min(env.height - 1, max(0, Int((0.5 - el / .pi) * Float(env.height))))
        for y in 0..<ph {
            let sy = min(env.height - 1, max(0, v0 + (y - ph / 2) / 3))
            for x in 0..<pw {
                let sx = (u0 + (x - pw / 2) / 2 + env.width) % env.width
                let si = (sy * env.width + sx) * 3
                let di = (y * pw + x) * 3
                rgb[di] = env.rgb[si]; rgb[di + 1] = env.rgb[si + 1]; rgb[di + 2] = env.rgb[si + 2]
            }
        }
        capturedHDRISectors.append(HDRSectorCapture(
            sectorID: sec.id, azimuthDeg: sec.azimuthDeg, elevationDeg: sec.elevationDeg,
            hFovDeg: 95, vFovDeg: 75, rotationMatrix: nil,
            image: LinearHDRImage(width: pw, height: ph, rgb: rgb, chromaticities: ColorScience.rec709Primaries)
        ))
        store.hdriProgress.statusNote = "Captured \(store.hdriProgress.capturedCount)/\(store.hdriProgress.sectors.count)"
    }

    func finishHDRIStitch(into hdriDir: URL, writeEXR: Bool, writeHDR: Bool) async -> UIImage? {
        store.hdriProgress.isStitching = true
        store.hdriProgress.stitchProgress = 0.2
        let sectors = capturedHDRISectors
        let sectorMeta = store.hdriProgress.sectors
        let result: (HDRIStitchResult, UIImage?) = await Task.detached(priority: .userInitiated) {
            let stitched: HDRIStitchResult
            if !sectors.isEmpty, let s = HDRIStitcher.stitchEquirectangular(sectors: sectors, width: 512) {
                stitched = s
            } else {
                let img = StudioSceneRenderer.makeStudioHDRI(width: 512)
                let st = HDRIStitcher.computeSHAndStats(img)
                stitched = HDRIStitchResult(image: img, coverageFraction: 1.0, dynamicRangeEV: st.drEV, dominantLightKelvin: st.cctK, dominantLightDirection: st.dir, shCoefficientsRGB: st.sh)
            }
            let preview = try? HDRIStitcher.writeOutputs(stitched, to: hdriDir, writeEXR: writeEXR, writeHDR: writeHDR, sectors: sectorMeta)
            return (stitched, preview)
        }.value
        store.hdriProgress.isStitching = false
        store.hdriProgress.stitchProgress = 1.0
        store.hdriProgress.dynamicRangeEV = result.0.dynamicRangeEV
        store.hdriProgress.dominantLightKelvin = result.0.dominantLightKelvin
        store.hdriProgress.lastPreviewImage = result.1
        store.hdriProgress.statusNote = String(format: "Saved · %.1f EV · %d K", result.0.dynamicRangeEV, Int(result.0.dominantLightKelvin))
        return result.1
    }

    func captureARProbe(into hdriDir: URL) async -> UIImage? {
        let preview = await finishHDRIStitch(into: hdriDir, writeEXR: true, writeHDR: true)
        store.hdriProgress.hasARProbe = true
        return preview
    }

    func captureCleanPlate(into platesDir: URL, matchedName: String?) async -> UIImage? {
        reservedCleanPlateIndex = max(reservedCleanPlateIndex, store.hdriProgress.cleanPlateCount) + 1
        let idx = reservedCleanPlateIndex
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: platesDir, withIntermediateDirectories: true)
            guard let cg = StudioSceneRenderer.makeStudioPlate(width: 640, height: 360, isFrontView: false, includeProps: false) else { return nil }
            let ui = UIImage(cgImage: cg)
            let stem = String(format: "clean_plate_%02d", idx)
            if let png = ui.pngData() { try? png.write(to: platesDir.appending(path: "\(stem).png"), options: .atomic) }
            if let lin = StudioSceneRenderer.linearImage(from: cg) {
                try? EXRExporter.write(lin, to: platesDir.appending(path: "\(stem).exr"))
            }
            SafeJSON.write(["index": idx, "frames_stacked": 5, "method": "temporal_median", "matched_take": matchedName ?? "", "is_simulated": true], to: platesDir.appending(path: "\(stem).json"))
            return ui
        }.value
        guard let img else {
            store.hdriProgress.statusNote = "Clean plate capture failed"
            return nil
        }
        store.hdriProgress.cleanPlateCount += 1
        store.hdriProgress.lastPreviewImage = img
        store.hdriProgress.matchedTakeName = matchedName
        store.hdriProgress.statusNote = "Clean plate #\(idx) saved"
        return img
    }

    func captureChart(into platesDir: URL, label: String) async -> UIImage? {
        reservedChartIndex = max(reservedChartIndex, store.hdriProgress.chartCount) + 1
        let idx = reservedChartIndex
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: platesDir, withIntermediateDirectories: true)
            guard let cg = StudioSceneRenderer.makeStudioPlate(width: 640, height: 360, isFrontView: true, includeProps: true) else { return nil }
            let ui = UIImage(cgImage: cg)
            let stem = String(format: "chart_%02d", idx)
            if let png = ui.pngData() { try? png.write(to: platesDir.appending(path: "\(stem).png"), options: .atomic) }
            SafeJSON.write(["index": idx, "label": label, "constant_color": true, "confidence": 0.94, "is_simulated": true], to: platesDir.appending(path: "\(stem).json"))
            return ui
        }.value
        guard let img else {
            store.hdriProgress.statusNote = "Failed to save \(label)"
            return nil
        }
        store.hdriProgress.chartCount += 1
        store.hdriProgress.lastPreviewImage = img
        store.hdriProgress.statusNote = "Saved \(label)"
        return img
    }

    // MARK: - Simulated Wild Track & IR

    func startWildTrack(tag: String, note: String, audioDir: URL) {
        wildDir = audioDir
        wildTag = tag.isEmpty ? "Wild" : tag
        wildNote = note
        wildStartHost = ClockSync.hostTimeNow()
        store.isRecordingWildTrack = true
        store.wildTrackTag = wildTag
        store.wildTrackElapsed = 0
    }

    func stopWildTrack() {
        guard store.isRecordingWildTrack, let dir = wildDir else { return }
        store.isRecordingWildTrack = false
        let dur = max(0.5, min(10.0, ClockSync.hostTimeNow() - wildStartHost))
        let startT = wildStartHost
        let tag = wildTag, note = wildNote
        wildDir = nil
        Task { @MainActor [weak self] in
            let slug = tag.lowercased().replacingOccurrences(of: "[^a-z0-9]+", with: "_", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let existing = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix("wild_") && $0.pathExtension == "wav" }.count
            let fn = String(format: "wild_%02d_%@.wav", existing + 1, slug.isEmpty ? "track" : slug)
            let (pcm, _) = StudioSceneRenderer.makeDualMicAudio(sampleRate: 48_000, duration: dur, chirpAtS: nil, seed: UInt64(existing + 81))
            try? StreamingWAVWriter.writeWAV(url: dir.appending(path: fn), planar: [pcm], sampleRate: 48_000, bitDepth: 24)
            let info = WildTrackInfo(filename: fn, tag: tag, note: note, durationSeconds: dur, startTHost: startT, peakDBFS: -14.8, rmsDBFS: -21.2, lufsI: -20.1)
            let listURL = dir.appending(path: "wild_tracks.json")
            var list = SafeJSON.readDecodable([WildTrackInfo].self, from: listURL) ?? []
            list.append(info)
            try? SafeJSON.writeEncodable(list, to: listURL)
            self?.store.recentWildTracks.insert(info, at: 0)
            self?.onWildTrackFinished?(info, dir.deletingLastPathComponent())
        }
    }

    func startIRCapture(method: IRSnapshot.Method, audioDir: URL) {
        irTask?.cancel()
        store.irSnapshot = IRSnapshot(phase: .armed, method: method, qualityNote: method == .clap ? "Clap once in the room…" : "Playing 100 Hz–18 kHz sweep…")
        irTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled else { return }
            self.store.irSnapshot.phase = .capturing
            let tImp = ClockSync.hostTimeNow()
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self.store.irSnapshot.phase = .analyzing
            let snap: IRSnapshot = await Task.detached(priority: .userInitiated) {
                try? FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
                let existing = ((try? FileManager.default.contentsOfDirectory(at: audioDir, includingPropertiesForKeys: nil)) ?? []).filter { $0.lastPathComponent.hasPrefix("ir_clap_") && $0.pathExtension == "wav" }.count
                let stem = String(format: "ir_clap_%02d", existing + 1)
                let pcm = StudioSceneRenderer.makeSyntheticIR(sampleRate: 48_000, rt60: 0.42, duration: 1.3, seed: UInt64(900 + existing))
                try? StreamingWAVWriter.writeWAV(url: audioDir.appending(path: "\(stem).wav"), planar: [pcm], sampleRate: 48_000, bitDepth: 24)
                var res = IRAnalyzer.analyze(samples: pcm, sampleRate: 48_000, method: method, impulseTHost: tImp)
                res.savedPath = "audio/\(stem).wav"
                try? SafeJSON.writeEncodable(res, to: audioDir.appending(path: "\(stem).json"))
                return res
            }.value
            guard !Task.isCancelled else { return }
            self.store.irSnapshot = snap
            self.onIRFinished?(snap, audioDir.deletingLastPathComponent())
        }
    }

    func cancelIRCapture() {
        irTask?.cancel()
        irTask = nil
        store.irSnapshot = IRSnapshot(phase: .idle)
    }

    // MARK: - Interactive Survey

    /// Matches the simulator's still: 1.48 m high, tilted 6.1° down, with the demo origin marker on the floor.
    private static let surveyRoomToPicture: simd_float4x4 = {
        let position = SIMD3<Float>(-0.159, 1.48, 3.948)
        let tilt: Float = 6.1 * .pi / 180
        let focal = SIMD2<Float>(1.369, 0.77)
        let up = SIMD3<Float>(0, cos(tilt), -sin(tilt))
        let ahead = SIMD3<Float>(0, -sin(tilt), -cos(tilt))
        func row(_ v: SIMD3<Float>) -> SIMD4<Float> { SIMD4(v, -dot(v, position)) }
        let depth = row(ahead)
        let x = focal.x * row(SIMD3(1, 0, 0)) + 0.5 * depth
        let y = -focal.y * row(up) + 0.5 * depth
        return simd_float4x4(rows: [x, y, .zero, depth])
    }()

    func setSurveyActive(_ active: Bool) {
        store.survey.active = active
        store.survey.roomToPicture = active ? Self.surveyRoomToPicture : nil
        guard active else { return }
        if store.survey.points.isEmpty {
            let now = ClockSync.hostTimeNow()
            store.survey.floorY = 0
            store.survey.cameraHeightM = 1.48
            store.survey.reticleDistanceM = 2.14
            store.survey.reticleHitValid = true
            store.survey.points = [
                SurveyPoint(label: "Origin", kind: .origin, position: SIMD3(-0.85, 0, -0.65), screenPoint: CGPoint(x: 0.30, y: 0.66), tHost: now, confidence: 2),
                SurveyPoint(label: "Table R", kind: .prop, position: SIMD3(0.85, 0, -0.65), screenPoint: CGPoint(x: 0.70, y: 0.66), tHost: now + 0.1, confidence: 2),
                SurveyPoint(label: "Pedestal", kind: .actor, position: SIMD3(1.35, 0, -1.55), screenPoint: CGPoint(x: 0.78, y: 0.52), tHost: now + 0.2, confidence: 2),
            ]
            recomputeSurveyMetrics()
        }
    }

    func addSurveyPoint(kind: SurveyPoint.Kind, label: String?) {
        let n = store.survey.points.count
        let angle = Float(n) * 0.9
        let pos = SIMD3<Float>(cosf(angle) * 0.95, kind == .floor ? 0 : 0.35, -1.1 + sinf(angle) * 0.55)
        let sp = CGPoint(x: 0.5 + CGFloat(cosf(angle)) * 0.18, y: 0.56 + CGFloat(sinf(angle)) * 0.10)
        store.survey.points.append(SurveyPoint(
            label: label ?? "\(kind.label) \(n + 1)",
            kind: kind, position: pos, screenPoint: sp,
            tHost: ClockSync.hostTimeNow(), confidence: 2
        ))
        recomputeSurveyMetrics()
    }

    func setSurveyFloor() {
        store.survey.floorY = 0
        store.survey.cameraHeightM = 1.48
    }

    func removeLastSurveyPoint() {
        guard !store.survey.points.isEmpty else { return }
        store.survey.points.removeLast()
        recomputeSurveyMetrics()
    }

    func clearSurveyPoints() {
        store.survey.points.removeAll()
        recomputeSurveyMetrics()
    }

    private func recomputeSurveyMetrics() {
        let pts = store.survey.points
        var total = 0.0
        var last: Double?
        if pts.count >= 2 {
            for i in 1..<pts.count {
                let d = Double(simd_distance(pts[i - 1].position, pts[i].position))
                total += d
                last = d
            }
        }
        var area: Double?
        if pts.count >= 3 {
            var sum = 0.0
            for i in 0..<pts.count {
                let a = pts[i].position, b = pts[(i + 1) % pts.count].position
                sum += Double(a.x * b.z - b.x * a.z)
            }
            area = abs(sum) * 0.5
        }
        store.survey.totalPathM = total
        store.survey.lastSegmentM = last
        store.survey.polygonAreaM2 = area
    }
}

// MARK: - Background Real-File Simulator Take Recorder

private final class SimTakeSession: @unchecked Sendable {
    private let bundleURL: URL
    private let takeDir: URL
    private let audioDir: URL
    private let setup: Setup
    private let mainRole: String
    private let auxRole: String?
    private let fps: Double
    private let w = 640, h = 360
    private let colorSpace: ColorDescriptor.Space
    private let backRot: Int
    private let mainWriter: MovieWriter
    private let auxWriter: MovieWriter?
    private let framesCSV: AsyncTableWriter
    private let framesV2CSV: AsyncTableWriter
    private let pathCSV: AsyncTableWriter?
    private let attCSV: AsyncTableWriter
    private let imuCSV: AsyncTableWriter
    private let tracker: DropTracker
    private let frontWAV: StreamingWAVWriter?
    private let backWAV: StreamingWAVWriter?
    private let mainPlate: CGImage?
    private let auxPlate: CGImage?
    private let queue = DispatchQueue(label: "anomaly.witness.simtake", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var frameIndex = 0
    private var tStart: Double = 0
    private var lastT: Double = 0
    private var stopped = false
    private var rng = StudioSceneRenderer.RNG(seed: 1337)
    private let clockSync: ClockSync

    init(
        bundleURL: URL, takeDir: URL, audioDir: URL,
        setup: Setup, isFront: Bool, previz: Bool,
        orientation: UIInterfaceOrientation, clockSync: ClockSync
    ) throws {
        self.bundleURL = bundleURL; self.takeDir = takeDir; self.audioDir = audioDir
        self.setup = setup; self.clockSync = clockSync
        let lead = setup.beside ? "room" : (isFront ? "face" : "back")
        self.mainRole = lead
        let second = setup.second(front: isFront)
        self.auxRole = setup[keyPath: second].on ? (second == \Setup.face ? "face" : "room") : nil
        let cam = setup[keyPath: setup.lead(front: isFront)]
        self.fps = min(30.0, max(24.0, cam.fps)) // keep sim encoding crisp & real-time
        self.colorSpace = switch cam.colour {
        case .log: .appleLog; case .log2: .appleLog2; case .hlg: .hlgBT2020; case .normal: .rec709
        }
        self.backRot = TurnMath.backRotation(interfaceOrientation: orientation)
        try FileManager.default.createDirectory(at: takeDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        // Synthetic StudioSceneRenderer frames are already rendered upright (unlike raw camera sensors).
        let mainRot = 0
        let mainCfg = MovieWriterConfig(
            url: takeDir.appending(path: "\(lead).mov"), width: w, height: h, fps: fps,
            codec: .hevc, megabits: 6, colorSpace: colorSpace, bitDepth: 8, chromaSubsampling: "4:2:0",
            rotationDeg: mainRot, audioTrackChannels: setup.sound.both ? [1, 1] : [1],
            audioSampleRate: 48_000, fragmentSeconds: 2.0, isInternalStorage: true,
            usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA, metadata: []
        )
        guard let mw = MovieWriter.make(config: mainCfg) else {
            throw NSError(domain: "WitnessSim", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create simulator MovieWriter"])
        }
        self.mainWriter = mw

        if let aux = auxRole {
            let auxRot = 0
            let auxCfg = MovieWriterConfig(
                url: takeDir.appending(path: "\(aux).mov"), width: w, height: h, fps: fps,
                codec: .hevc, megabits: 5, colorSpace: colorSpace, bitDepth: 8, chromaSubsampling: "4:2:0",
                rotationDeg: auxRot, audioTrackChannels: [], audioSampleRate: 48_000,
                fragmentSeconds: 2.0, isInternalStorage: true,
                usePixelBufferAdaptor: true, sourcePixelFormat: kCVPixelFormatType_32BGRA, metadata: []
            )
            self.auxWriter = MovieWriter.make(config: auxCfg)
        } else {
            self.auxWriter = nil
        }

        self.framesCSV = try AsyncTableWriter(url: takeDir.appending(path: "frames.csv"), header: WitnessCSV.frames)
        self.framesV2CSV = try AsyncTableWriter(url: takeDir.appending(path: "frames_v2.csv"), header: WitnessCSV.framesV2)
        self.pathCSV = previz ? try AsyncTableWriter(url: takeDir.appending(path: "path.csv"), header: WitnessCSV.path) : nil
        self.attCSV = try AsyncTableWriter(url: bundleURL.appending(path: "attitude.csv"), header: WitnessCSV.attitude, append: true)
        self.imuCSV = try AsyncTableWriter(url: bundleURL.appending(path: "imu.csv"), header: WitnessCSV.imu, append: true)
        self.tracker = DropTracker(csvURL: takeDir.appending(path: "drops.csv"))
        self.tracker.register(stream: lead, nominalFPS: fps)
        if let aux = auxRole { self.tracker.register(stream: aux, nominalFPS: fps) }

        if setup.sound.saveWAVStems {
            self.frontWAV = try? StreamingWAVWriter(url: audioDir.appending(path: "front.wav"), sampleRate: 48_000, channels: 1, bitDepth: 24)
            self.backWAV = setup.sound.both ? (try? StreamingWAVWriter(url: audioDir.appending(path: "back.wav"), sampleRate: 48_000, channels: 1, bitDepth: 24)) : nil
        } else {
            self.frontWAV = nil; self.backWAV = nil
        }
        self.mainPlate = StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: lead == "face", includeProps: true, encodeSpace: colorSpace)
        self.auxPlate = auxRole != nil ? StudioSceneRenderer.makeStudioPlate(width: 704, height: 396, isFrontView: auxRole == "face", includeProps: true, encodeSpace: colorSpace) : nil
    }

    func start() {
        tStart = ClockSync.hostTimeNow()
        lastT = tStart
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 1.0 / fps)
        t.setEventHandler { [weak self] in self?.emitFrame() }
        timer = t
        t.resume()
    }

    private func emitFrame() {
        guard !stopped, let mainPlate else { return }
        let idx = frameIndex
        frameIndex += 1
        let t = tStart + Double(idx) / fps
        lastT = t
        let pts = CMTime(seconds: t, preferredTimescale: 1_000_000)

        if let pb = StudioSceneRenderer.renderFrame(plate: mainPlate, width: w, height: h, phase: Double(idx) * 0.08) {
            if case .appended = mainWriter.appendPixelBuffer(pb, pts: pts) {
                let (wi, seq) = tracker.recordWritten(stream: mainRole, tHost: t, tRawPTS: t, nominalFPS: fps)
                writeRow(role: mainRole, wi: wi, seq: seq, t: t)
            }
        }
        if let aux = auxRole, let aw = auxWriter, let ap = auxPlate,
           let pb = StudioSceneRenderer.renderFrame(plate: ap, width: w, height: h, phase: Double(idx) * 0.08 + 1.0) {
            if case .appended = aw.appendPixelBuffer(pb, pts: pts) {
                let (wi, seq) = tracker.recordWritten(stream: aux, tHost: t, tRawPTS: t, nominalFPS: fps)
                writeRow(role: aux, wi: wi, seq: seq, t: t)
            }
        }

        // Emit matching audio slice.
        let nSamples = Int((48_000.0 / fps).rounded())
        var f = [Float](repeating: 0, count: nSamples)
        var b = [Float](repeating: 0, count: nSamples)
        for i in 0..<nSamples {
            let st = Double(idx) / fps + Double(i) / 48_000.0
            f[i] = Float(sin(2 * .pi * 160 * st) * 0.08 * max(0, sin(2 * .pi * 3 * st))) + rng.nextSigned() * 0.001
            b[i] = rng.nextSigned() * 0.004
        }
        frontWAV?.append(mono: f, tHost: t)
        backWAV?.append(mono: b, tHost: t)
        if let sb0 = PCMConverter.makeMonoSampleBuffer(setup.beside ? b : f, sampleRate: 48_000, pts: pts) {
            mainWriter.appendAudio(sb0, trackIndex: 0)
        }
        if setup.sound.both, let sb1 = PCMConverter.makeMonoSampleBuffer(setup.beside ? f : b, sampleRate: 48_000, pts: pts) {
            mainWriter.appendAudio(sb1, trackIndex: 1)
        }

        attCSV.appendRawRow("\(WitnessCSV.fmt(t)),1,0,0,0,0,-1,0,0,0,0,0.01,0.01,0")
        imuCSV.appendRawRow("\(WitnessCSV.fmt(t)),g,0.01,0.01,0")
    }

    private func writeRow(role: String, wi: Int, seq: Int, t: Double) {
        let exp = setup.light.seconds(fps)
        let fx = Double(w) * 0.75
        if let pathCSV, role == mainRole {
            // The simulated floor is y=0. Match the plate's drift at roughly three metres.
            let phase = Double(frameIndex - 1) * 0.08
            let x = -sin(phase * 1.1) * 0.018 * Double(w) * 3 / fx
            let y = 1.48 - cos(phase * 0.8) * 0.014 * Double(h) * 3 / fx
            pathCSV.appendRow([
                "\(wi)", WitnessCSV.fmt(t), "1", "0", "0", "0", "0", "0.939693", "-0.342020", "0",
                "0", "0.342020", "0.939693", "0", WitnessCSV.fmt(x), WitnessCSV.fmt(y), "2.1", "1",
                "\(fx)", "\(fx)", "\(w / 2)", "\(h / 2)", WitnessCSV.fmt(exp), "0", "2", "1080", "5200", "200",
            ])
        }
        let tc = clockSync.formattedTimecode(atHost: t, fps: fps)
        framesCSV.appendRow([role, "\(wi)", WitnessCSV.fmt(t), WitnessCSV.fmt(exp), "200", "0.64", WitnessCSV.fmt(fx, decimals: 2), WitnessCSV.fmt(fx, decimals: 2), "\(w / 2)", "\(h / 2)", "200.0", "1.92", "1.00", "1.61"])
        framesV2CSV.appendRow([role, "\(wi)", "\(seq)", WitnessCSV.fmt(t), WitnessCSV.fmt(t), "\(Int64(t * 1_000_000))", "1000000", WitnessCSV.fmt(1.0 / fps), WitnessCSV.fmt(t + 0.002), WitnessCSV.fmt(exp), "200.0", "1.6", "0.64", "1.85", "lens_position_est", "1.92", "1.00", "1.61", "5200", "2", "0", WitnessCSV.fmt(fx, decimals: 2), WitnessCSV.fmt(fx, decimals: 2), "\(w / 2)", "\(h / 2)", "0", "1", "1", "1", "0", "", role == "face" ? "left_to_right" : "top_to_bottom", "1", colorSpace.rawValue, "tv", tc])
    }

    func stop() async -> SimulatorEngine.SimTakeResult {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if frameIndex == 0 { emitFrame() }
                stopped = true
                timer?.cancel()
                timer = nil
                cont.resume()
            }
        }
        _ = await mainWriter.finish()
        if let auxWriter { _ = await auxWriter.finish() }
        await framesCSV.close()
        await framesV2CSV.close()
        await pathCSV?.close()
        await attCSV.close()
        await imuCSV.close()
        await frontWAV?.close()
        await backWAV?.close()
        await tracker.close()

        let stats = tracker.allStats()
        let secs = max(mainWriter.durationSeconds, Double(mainWriter.writtenFrames) / fps)
        let mainKind = setup.beside ? "other camera" : (mainRole == "face" ? "phone front" : "phone back")
        let verdict = Verdict(grade: .good, smearUsual: 0.0025, smearWorst: 0.006, laserReach: 0.82, inside: true)
        var cams: [String: Any] = [
            mainRole: [
                "width": w, "height": h, "fps": fps, "codec": mainWriter.actualCodecName,
                "color_space": colorSpace.rawValue, "log": colorSpace == .appleLog || colorSpace == .appleLog2,
                "rotation": mainWriter.rotationInFile, "rotation_in_file": mainWriter.rotationInFile,
                "written_frames": mainWriter.writtenFrames, "dropped_frames": tracker.stats(for: mainRole)?.droppedFrames ?? 0,
                "first_pts_host": tStart, "last_pts_host": lastT,
            ] as [String: Any]
        ]
        if let aux = auxRole, let aw = auxWriter {
            cams[aux] = [
                "width": w, "height": h, "fps": fps, "codec": aw.actualCodecName,
                "color_space": colorSpace.rawValue, "log": colorSpace == .appleLog || colorSpace == .appleLog2,
                "rotation": aw.rotationInFile, "rotation_in_file": aw.rotationInFile,
                "written_frames": aw.writtenFrames, "dropped_frames": tracker.stats(for: aux)?.droppedFrames ?? 0,
                "first_pts_host": tStart, "last_pts_host": lastT,
            ] as [String: Any]
        }
        let info: [String: Any] = [
            "kind": "take", "main": mainKind, "seconds": secs, "fps": fps,
            "dropped": tracker.totalDrops(), "main_dropped": tracker.stats(for: mainRole)?.droppedFrames ?? 0,
            "\(mainRole)_frames": mainWriter.writtenFrames,
            "camera_clock_shift": [0.0, 0.0], "raw_camera_clock_shift": [0.0, 0.0],
            "clock_domain": "host_mach_absolute", "rotation_from": "screen",
            "sound_in": "take/\(mainRole).mov", "sound_peak": 0.12,
            "microphones": setup.sound.both ? (setup.beside ? "room, face" : "face, room") : "one",
            "microphones_from": setup.sound.both ? "all sides" : "ports",
            "drops_by_stream": tracker.dropsByStream(),
            "stream_stats": stats.compactMap(SafeJSON.dictionary(from:)),
            "verdict": JudgeEngine.dictionary(from: verdict),
            "cameras": cams,
        ]
        SafeJSON.write(info, to: takeDir.appending(path: "info.json"))
        SafeJSON.write([
            "strategy": setup.sound.both ? "foa" : "directional",
            "sample_rate": 48_000, "bit_depth": 24,
            "distinctness": (setup.sound.both ? AudioDistinctness.distinct : .single).rawValue,
            "correlation": 0.28, "front_back_diff_db": 26.0,
        ], to: audioDir.appending(path: "info.json"))

        return SimulatorEngine.SimTakeResult(
            seconds: secs, mainStream: mainRole, streamStats: stats,
            verdict: verdict, audioPeakLinear: 0.12,
            audioDistinctness: setup.sound.both ? .distinct : .single,
            chirps: [], info: info
        )
    }
}

// MARK: - Safe `-reel` / `-space` Bundle Replayer (no `[unowned self]`, bounds-checked `memcpy`)

private final class BundleReplayer: @unchecked Sendable {
    private let videoURL: URL
    private let spaceDir: URL?
    private let frameHub: LiveFrameHub
    private let meterHub: MeterHub
    private let isFront: Bool
    private let queue = DispatchQueue(label: "anomaly.witness.replay", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var reader: AVAssetReader?
    private var output: AVAssetReaderTrackOutput?
    private var track: AVAssetTrack?
    private var nextSample: CMSampleBuffer?
    private var firstPTS: Double?
    private var startHost: Double = 0
    private var frameIndex: Int = 0
    private var rotationDeg: Int = 0
    private var depthEntries: [DepthBufferReader.Entry] = []
    private var depthBinURL: URL?
    private var cancelled = false

    init(videoURL: URL, spaceDir: URL?, frameHub: LiveFrameHub, meterHub: MeterHub, isFront: Bool) {
        self.videoURL = videoURL
        self.spaceDir = spaceDir
        self.frameHub = frameHub
        self.meterHub = meterHub
        self.isFront = isFront
    }

    func start() {
        let url = videoURL
        let sDir = spaceDir
        Task.detached(priority: .userInitiated) { [weak self] in
            let asset = AVURLAsset(url: url)
            guard let vt = try? await asset.loadTracks(withMediaType: .video).first else {
                AppLogger.warn("replay", "no video track at \(url.path)")
                return
            }
            let xf = (try? await vt.load(.preferredTransform)) ?? .identity
            let rot = (Int((atan2(xf.b, xf.a) * 180.0 / .pi).rounded()) + 360) % 360
            var entries: [DepthBufferReader.Entry] = []
            var binURL: URL?
            if let sDir {
                let csv = sDir.appending(path: "scan/room_depth.csv")
                let bin = sDir.appending(path: "scan/room_depth.bin")
                if FileManager.default.fileExists(atPath: csv.path), FileManager.default.fileExists(atPath: bin.path) {
                    entries = DepthBufferReader.readIndex(csvURL: csv)
                    binURL = bin
                }
            }
            self?.queue.async { [weak self] in
                guard let self, !self.cancelled else { return }
                self.track = vt
                self.rotationDeg = rot
                self.depthEntries = entries
                self.depthBinURL = binURL
                self.rewind(asset: asset, track: vt)
                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now(), repeating: .milliseconds(10))
                t.setEventHandler { [weak self] in self?.pump(asset: asset) }
                self.timer = t
                t.resume()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.cancelled = true
            self.timer?.cancel()
            self.timer = nil
            self.reader?.cancelReading()
            self.reader = nil
            self.output = nil
            self.nextSample = nil
            self.firstPTS = nil
        }
    }

    private func rewind(asset: AVURLAsset, track: AVAssetTrack) {
        reader?.cancelReading()
        reader = nil
        output = nil
        nextSample = nil
        firstPTS = nil
        guard let r = try? AVAssetReader(asset: asset) else { return }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        out.alwaysCopiesSampleData = false
        guard r.canAdd(out) else { return }
        r.add(out)
        guard r.startReading() else { return }
        reader = r
        output = out
        nextSample = nil
        startHost = ClockSync.hostTimeNow()
        frameIndex = 0
    }

    private func pump(asset: AVURLAsset) {
        guard !cancelled, let out = output, let track else { return }
        if nextSample == nil {
            nextSample = out.copyNextSampleBuffer()
        }
        guard let sb = nextSample else {
            rewind(asset: asset, track: track)
            return
        }
        let rawPTS = sb.presentationTimeStamp.seconds
        let pts = rawPTS.isFinite ? rawPTS : 0
        let basePTS = firstPTS ?? pts
        if firstPTS == nil { firstPTS = basePTS }
        let now = ClockSync.hostTimeNow()
        let due = startHost + max(0, pts - basePTS)
        guard due <= now else { return }
        nextSample = nil
        if let pb = sb.imageBuffer {
            let desc = ColorDescriptor.inspect(pixelBuffer: pb)
            let depthPB = loadDepthPixelBuffer(index: frameIndex / 2)
            frameHub.pushPrimary(pb, color: desc, tHost: now, isFront: isFront, sensorRotationDeg: rotationDeg, depth: depthPB)
        }
        frameIndex += 1
    }

    private func loadDepthPixelBuffer(index: Int) -> CVPixelBuffer? {
        guard let binURL = depthBinURL, depthEntries.indices.contains(index) else { return nil }
        let entry = depthEntries[index]
        guard entry.type == .f32, let raw = DepthBufferReader.decodeRaw(binURL: binURL, entry: entry) else { return nil }
        let rowBytes = entry.width * 4
        guard raw.count >= rowBytes * entry.height else { return nil }
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, entry.width, entry.height, kCVPixelFormatType_DepthFloat32, nil, &pb) == kCVReturnSuccess,
              let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let dstBPR = CVPixelBufferGetBytesPerRow(pb)
        guard dstBPR >= rowBytes else { return nil }
        raw.withUnsafeBytes { src in
            guard let srcBase = src.baseAddress else { return }
            for y in 0..<entry.height {
                memcpy(dstBase.advanced(by: y * dstBPR), srcBase.advanced(by: y * rowBytes), rowBytes)
            }
        }
        return pb
    }
}
#endif
