import Foundation

struct PrevizState {
    enum Opening { case starting, cancelled, failed }
    var opening: Opening?
    var isStarting: Bool { opening == .starting }
    var wasFront = false
    var saved: SurveySnapshot?
    var manualSave: (token: UInt64, survey: SurveySnapshot)?
    var spaceReset = false
    var resetHadMarkers = false
    var useAVFallback = false

    /// An AV recovery request belongs only to the preview opened by this exit.
    mutating func finish(resumeCamera: Bool) -> Bool {
        let recoverPreview = resumeCamera && useAVFallback
        self = PrevizState()
        return recoverPreview
    }

    static func canEnter(mode: CaptureMode, idle: Bool, hasJob: Bool, guided: Bool, ruler: Bool, transitioning: Bool) -> Bool {
        (mode == .take || mode == .dual) && idle && !hasJob && !guided && !ruler && !transitioning
    }

    /// Only the effective setup changes. The selected preset and the two-camera preference stay intact.
    static func trackedSetup(_ base: Setup, gear: Gear) -> Setup {
        var film = base
        film.main = .phone
        film.what = .take
        film.live = true
        film.back.on = true
        film.back.lens = "wide"
        film.back = Gear.nearest(gear.live, film.back)
        film.face.on = false
        film.room.on = false
        film.stereoDepth = false
        return film
    }

    enum Save { case none, write, trackingReset }

    static func saveDecision(_ survey: SurveySnapshot?, intoTake: Bool, since saved: SurveySnapshot?) -> Save {
        guard let survey else { return intoTake ? .trackingReset : .none }
        guard !survey.points.isEmpty else { return .none }
        // Every take needs its own copy. Walking around changes projections and height, not the pins.
        guard !intoTake, let saved, survey.floorY == saved.floorY else { return .write }
        let unchanged = survey.points.elementsEqual(saved.points) { current, previous in
            var point = current
            point.screenPoint = previous.screenPoint
            return point == previous
        }
        return unchanged ? .none : .write
    }
}

extension LiveWitnessBackend {
    var wantsPrevizFilm: Bool { store.previzActive || previz.isStarting }

    func openPreviz() {
        #if targetEnvironment(simulator)
        let supported = store.permissions.camera != .denied
        #else
        let supported = store.permissions.camera == .granted && ARScanEngine.isSupported
        #endif
        guard supported, !store.gear.live.isEmpty else {
            store.showToast("Camera tracking unavailable")
            return
        }
        previz = PrevizState(wasFront: store.isFront)
        store.postTakeBanner = nil
        store.isFront = false
        store.mode = .take
        #if targetEnvironment(simulator)
        store.previzActive = true
        store.survey = SurveySnapshot(useImperial: store.survey.useImperial)
        simulator.setSurveyActive(true)
        updatePrevizCamera()
        #else
        previz.opening = .starting
        updatePrevizCamera()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let target = SessionOwner.arWorld(purpose: "film")
            let film = PrevizState.trackedSetup(self.store.setup, gear: self.store.gear)
            let rebuild = self.store.sessionOwner == target && self.arScan.needsRebuild(for: film)
            let settled: SessionOwner = self.previz.isStarting
                ? await self.ensureSessionOwner(target, forceRestart: rebuild, keepARSpace: !rebuild) : .none
            // ARSession.run returns before the first frame, including on some configuration failures.
            let deadline = ContinuousClock.now + .seconds(3)
            while settled == target, self.previz.isStarting, .now < deadline,
                  !self.arScan.isLive || !self.store.isSessionReady {
                try? await Task.sleep(for: .milliseconds(40))
            }
            let latest = PrevizState.trackedSetup(self.store.setup, gear: self.store.gear)
            var filmReady: Bool {
                self.previz.isStarting && settled == target && self.store.sessionOwner == target
                    && self.store.isSessionReady && self.arScan.purpose == .film && self.arScan.isLive && self.store.sessionError == nil
            }
            var survey: SurveySnapshot?
            if filmReady, !self.arScan.needsRebuild(for: latest) {
                // A same-owner request can settle without opening the engine again.
                self.arScan.updateSetup(latest)
                self.arScan.setSurveyUseImperial(self.store.survey.useImperial)
                survey = await self.arScan.startFilmSurvey(clearPoints: !self.arScan.didKeepSpace)
            }
            guard let survey, filmReady, survey.active else {
                if let survey {
                    self.arScan.setFilmSurveyActive(false)
                    if survey.active { self.arScan.clearSurveyPoints() }
                    self.store.survey = SurveySnapshot(useImperial: self.store.survey.useImperial)
                    self.store.telemetry.cameraHeightM = nil
                }
                let cancelled = self.previz.opening == .cancelled
                self.previz.useAVFallback = !cancelled
                self.restorePrevizCamera(resume: true)
                if !cancelled { self.store.showToast("Could not start tracking") }
                return
            }
            self.store.survey = survey
            self.store.previzActive = true
            self.previz.opening = nil
        }
        #endif
    }

    private func saveChangedMarkers() {
        guard PrevizState.saveDecision(store.survey, intoTake: false, since: previz.saved) == .write,
              PrevizState.saveDecision(store.survey, intoTake: false, since: previz.manualSave?.survey) == .write else { return }
        saveSurvey(attachTo: nil, automatic: true)
    }

    /// The caller normally goes directly to the next owner (job, Ruler, front camera or background).
    func leavePreviz(resumeCamera: Bool = false, restoreFront: Bool = true) {
        guard store.previzActive else { return }
        #if !targetEnvironment(simulator)
        // Include edits already processed on the AR queue whose UI callbacks are still pending.
        let latest = arScan.latestSurvey
        if latest.active && !previz.spaceReset {
            let imperial = store.survey.useImperial
            store.survey = latest
            store.survey.useImperial = imperial
        }
        #endif
        saveChangedMarkers()
        #if targetEnvironment(simulator)
        simulator.setSurveyActive(false)
        #else
        arScan.setFilmSurveyActive(false)
        arScan.clearSurveyPoints()
        #endif
        store.survey = SurveySnapshot(useImperial: store.survey.useImperial)
        store.telemetry.cameraHeightM = nil
        store.previzActive = false
        restorePrevizCamera(resume: resumeCamera, restoreFront: restoreFront)
    }

    private func restorePrevizCamera(resume: Bool, restoreFront: Bool = true) {
        store.mode = store.captureMode
        store.isFront = restoreFront && previz.wasFront && !store.setup.beside
        let recoverPreview = previz.finish(resumeCamera: resume)
        updatePrevizCamera(resume: resume, recoverPreview: recoverPreview)
    }

    func previzSpaceReset() {
        guard store.previzActive, !previz.spaceReset else { return }
        if !store.phase.isActivelyRecording && !store.phase.isWaiting {
            saveChangedMarkers()
        }
        clearPrevizSpace()
        #if targetEnvironment(simulator)
        // Simulated resets have no AR frames to signal that the survey is available again.
        showPrevizResetIfIdle()
        #endif
    }

    func showPrevizResetIfIdle() {
        guard previz.resetHadMarkers, !previz.useAVFallback,
              !store.phase.isActivelyRecording, !store.phase.isWaiting else { return }
        previz.resetHadMarkers = false
        store.showToast("Tracking reset. Place markers again.")
    }

    private func clearPrevizSpace() {
        // The writer can report the reset after a fresh (empty) survey has arrived.
        if !store.survey.points.isEmpty { previz.resetHadMarkers = true }
        previz.spaceReset = true
        previz.saved = nil
        previz.manualSave = nil
        store.survey = SurveySnapshot(active: true, useImperial: store.survey.useImperial)
        store.telemetry.cameraHeightM = nil
        #if !targetEnvironment(simulator)
        arScan.clearSurveyPoints()
        // An internal color fallback reopens film in a new world with its survey disabled.
        arScan.setFilmSurveyActive(true)
        #endif
    }

    func writePrevizMarkers(_ survey: SurveySnapshot?, into bundle: URL) async -> Bool {
        switch PrevizState.saveDecision(survey, intoTake: true, since: previz.saved) {
        case .none: return false
        case .trackingReset:
            // The writer's snapshot is authoritative even if the reset callback hasn't arrived.
            if !previz.spaceReset { clearPrevizSpace() }
            previz.useAVFallback = true
            if previz.resetHadMarkers {
                store.showToast("Markers were not saved with this take: tracking was reset")
            }
            return false
        case .write:
            guard let survey else { return false }
            do {
                try await BundleLibrary.writeSurvey(
                    points: survey.points, cameraHeightM: survey.cameraHeightM, to: bundle.appending(path: "survey")
                )
                previz.saved = survey
                previz.manualSave = nil
                return true
            } catch {
                store.showToast("Could not save markers with this take")
                AppLogger.warn("previz", "Marker write failed: \(error.localizedDescription)")
                return false
            }
        }
    }
}
