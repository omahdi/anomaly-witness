import Foundation

enum ShutterChoice: Hashable {
    case angle(Double), speed(Double)
}

/// One value at a time, on top of the engine's three exposure modes.
///
/// - Both on auto: the preset's own mode.
/// - Shutter picked, ISO on auto: `.follow`, which keeps the shutter and moves ISO.
/// - ISO picked: `.hand`. The camera has no mode that holds ISO and moves the shutter, so the shutter holds too.
@MainActor
extension WitnessStore {
    var isShutterAuto: Bool {
        let light = setup.light
        return light.way != .hand && light.degrees <= 0 && light.speed <= 0
    }
    var isISOAuto: Bool { setup.light.way != .hand }

    /// Mid-take, the camera only accepts white balance, focus and iris changes while exposure is manual.
    var ignoresLensEdits: Bool {
        phase.isActivelyRecording && setup.light.way != .hand && !tracksCamera
    }

    private var autoWay: Setup.Light.Way {
        let made = ways.now.made.light.way
        return made == .hand ? .follow : made
    }

    // MARK: Shutter

    var shutterChoice: ShutterChoice {
        let light = setup.light
        return light.speed > 0 ? .speed(light.speed) : .angle(light.degrees > 0 ? light.degrees : 180)
    }

    func setShutter(_ choice: ShutterChoice, lead: LeadFormat) {
        // Exposure that is locked, or only locks at record, ignores a new shutter. Holding it by hand applies it now.
        let mustHold = setup.light.way == .held || reading.aeLocked || phase.isActivelyRecording
        editExposure(lead, holding: mustHold) { light in
            switch choice {
            case .angle(let degrees): light.degrees = degrees; light.speed = 0
            case .speed(let speed): light.speed = speed; light.degrees = 0
            }
        }
    }

    func setShutterAuto(_ on: Bool, lead: LeadFormat) {
        guard on else {
            setShutter(.angle(ProScale.nearestAngle(to: liveAngle(lead), lead: lead)), lead: lead)
            return
        }
        let way = autoWay
        updateSetup { setup in
            setup.light.degrees = 0
            setup.light.speed = 0
            if setup.light.way == .hand { setup.light.way = way }
        }
    }

    func liveAngle(_ lead: LeadFormat) -> Double {
        let live = reading.exposureSeconds
        let seconds = live.isFinite && live > 0 ? live : setup.light.seconds(lead.fps)
        return min(360, seconds * lead.fps * 360)
    }

    // MARK: ISO

    func setISO(_ iso: Double, lead: LeadFormat) {
        let live = reading.exposureSeconds
        updateSetup { setup in
            setup.light.holdShutter(live, fps: lead.fps)
            setup.light.way = .hand
            setup.light.iso = min(max(iso, lead.isoRange.lowerBound), lead.isoRange.upperBound)
        }
    }

    func setISOAuto(_ on: Bool, lead: LeadFormat) {
        guard on else {
            // A flicker-safe shutter can differ a little from the live one. ISO makes up the difference.
            var held = setup.light
            held.holdShutter(reading.exposureSeconds, fps: lead.fps)
            setISO(matchedISO(for: held, lead: lead), lead: lead)
            return
        }
        let way = autoWay
        updateSetup { setup in
            // An angle nobody picked was copied from the live shutter, so it goes back to auto as well.
            if setup.light.speed <= 0, !ProScale.angles.contains(setup.light.degrees) { setup.light.degrees = 0 }
            let hasShutter = setup.light.degrees > 0 || setup.light.speed > 0
            setup.light.way = hasShutter ? .follow : way
        }
    }

    // MARK: Iris

    /// 0 is auto.
    func setIris(_ stop: Double, lead: LeadFormat) {
        editExposure(lead, holding: reading.aeLocked || phase.isActivelyRecording) { $0.aperture = stop }
    }

    // MARK: White balance

    static let kelvinRange: ClosedRange<Double> = 2500...9500
    static let tintRange: ClosedRange<Double> = -100...100

    func setWhiteBalance(kelvin: Double? = nil, tint: Double? = nil) {
        let live = reading
        updateSetup { setup in
            if !setup.light.whiteByHand {
                if live.kelvin.isFinite { setup.light.kelvin = Self.clamp((live.kelvin / 50).rounded() * 50, Self.kelvinRange) }
                if live.tint.isFinite { setup.light.tint = Self.clamp(live.tint.rounded(), Self.tintRange) }
            }
            if let kelvin { setup.light.kelvin = Self.clamp(kelvin, Self.kelvinRange) }
            if let tint { setup.light.tint = Self.clamp(tint, Self.tintRange) }
            setup.light.whiteByHand = true
        }
    }

    func setWhiteBalanceAuto(_ on: Bool) {
        guard on else { return setWhiteBalance() }
        let made = ways.now.made.light
        updateSetup { setup in
            setup.light.kelvin = made.kelvin
            setup.light.tint = made.tint
            setup.light.whiteByHand = false
        }
    }

    // MARK: Focus

    func setFocus(_ position: Double) {
        updateSetup { setup in
            setup.light.distance = min(max(position, 0), 1)
            setup.light.focus = .fixed
        }
    }

    func setFocusAuto(_ on: Bool) {
        guard on else {
            let live = reading.lensPosition
            return setFocus(live.isFinite ? live : setup.light.distance)
        }
        updateSetup { $0.light.focus = .auto }
    }

    // MARK: Helpers

    private static func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
        min(max(value, range.lowerBound), range.upperBound)
    }

    /// The ISO that keeps today's brightness with a new shutter or iris.
    private func matchedISO(for light: Setup.Light, lead: LeadFormat) -> Double {
        let live = reading
        guard live.iso.isFinite, live.iso > 0, live.exposureSeconds.isFinite, live.exposureSeconds > 0 else {
            return Self.clamp(light.iso, lead.isoRange)
        }
        var iso = live.iso * live.exposureSeconds / light.seconds(lead.fps)
        if light.aperture > 0, live.aperture.isFinite, live.aperture > 0 {
            iso *= pow(light.aperture / live.aperture, 2)
        }
        return Self.clamp(iso.rounded(), lead.isoRange)
    }

    private func editExposure(_ lead: LeadFormat, holding: Bool, _ change: (inout Setup.Light) -> Void) {
        var light = setup.light
        let takesOver = holding && light.way != .hand
        if takesOver {
            light.holdShutter(reading.exposureSeconds, fps: lead.fps)
            light.way = .hand
        }
        change(&light)
        if takesOver { light.iso = matchedISO(for: light, lead: lead) }
        updateSetup { $0.light = light }
    }
}

private extension Setup.Light {
    /// Copies the live shutter when none was picked. The usual 180° needs no copy: it is what `.hand` runs anyway.
    mutating func holdShutter(_ live: Double, fps: Double) {
        guard way != .hand, degrees <= 0, speed <= 0, live.isFinite, live > 0 else { return }
        let usual = seconds(fps)
        guard abs(live - usual) / usual > 0.03 else { return }
        degrees = min(360, max(0.1, (live * fps * 3600).rounded() / 10))
    }
}