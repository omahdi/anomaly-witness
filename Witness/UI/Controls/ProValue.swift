import Foundation

/// The values on the Pro strip, left to right.
enum ProValue: String, CaseIterable, Identifiable {
    case frameRate = "fps", shutter, iris, iso, whiteBalance = "wb", tint, focus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .frameRate: "Frame Rate"
        case .shutter: "Shutter"
        case .iris: "Iris (Aperture)"
        case .iso: "ISO"
        case .whiteBalance: "White Balance"
        case .tint: "Tint"
        case .focus: "Focus"
        }
    }

    var shortTitle: String {
        switch self {
        case .frameRate: "FPS"
        case .iris: "Iris"
        case .whiteBalance: "WB"
        case .shutter, .iso, .tint, .focus: title
        }
    }

    /// Share of the row, from the widest text each value shows.
    var columnWeight: CGFloat {
        switch self {
        case .frameRate: 40
        case .shutter: 58
        case .iris: 44
        case .iso: 48
        case .whiteBalance: 56
        case .tint: 42
        case .focus: 54
        }
    }

    var widest: ProText.Measure {
        switch self {
        case .frameRate: .init(value: "240", unit: "fps")
        case .shutter: .init(value: "172.8°")
        case .iris: .init(value: "ƒ/2.8")
        case .iso: .init(value: "12800")
        case .whiteBalance: .init(value: "5600", unit: "K")
        case .tint: .init(value: "+100")
        case .focus: .init(value: "100", unit: "cm")
        }
    }

    var explainer: Explainer {
        switch self {
        case .frameRate: .frameRate
        case .shutter: .shutter
        case .iris: .aperture
        case .iso: .iso
        case .whiteBalance, .tint: .whiteBalance
        case .focus: .focus
        }
    }
}

// MARK: - Stops

/// Dial stops, always cut to what the camera in use can do.
@MainActor
enum ProScale {
    static let angles: [Double] = [11.25, 22.5, 45, 90, 120, 144, 172.8, 180, 216, 270, 360]
    private static let speeds: [Double] = [
        24, 25, 30, 40, 48, 50, 60, 80, 100, 120, 160, 200, 240, 320, 400, 500, 640, 800,
        1000, 1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000,
    ]
    private static let isoThirds: [Double] = [
        20, 25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000, 1250, 1600,
        2000, 2500, 3200, 4000, 5000, 6400, 8000, 10_000, 12_800, 16_000, 20_000, 25_600, 32_000, 40_000, 51_200,
    ]
    private static let isoFullStops: Set<Double> = [25, 50, 100, 200, 400, 800, 1600, 3200, 6400, 12_800, 25_600, 51_200]
    /// Household bulbs, tungsten, fluorescent, daylight, cloud and shade.
    private static let kelvinLabels: Set<Double> = [2500, 3200, 4000, 5000, 5600, 6500, 7500, 8500, 9500]

    static func nearestAngle(to angle: Double, lead: LeadFormat) -> Double {
        offeredAngles(lead).min { abs(log2($0 / max(angle, 0.1))) < abs(log2($1 / max(angle, 0.1))) } ?? 180
    }

    static func nearestSpeed(to speed: Double, lead: LeadFormat) -> Double {
        offeredSpeeds(lead).min { abs(log2($0 / speed)) < abs(log2($1 / speed)) } ?? speed.rounded()
    }

    private static func offeredSpeeds(_ lead: LeadFormat) -> [Double] {
        speeds.filter {
            $0 + 0.01 >= lead.fps && 1 / $0 >= lead.shortestShutter * 0.999 && 1 / $0 <= lead.longestShutter * 1.001
        }
    }

    private static func offeredAngles(_ lead: LeadFormat) -> [Double] {
        angles.filter {
            let seconds = $0 / 360 / lead.fps
            return seconds >= lead.shortestShutter * 0.999 && seconds <= lead.longestShutter * 1.001
        }
    }

    static func shutterAngle(_ lead: LeadFormat, current: Double?) -> DialScale {
        DialScale(stops: labelled(offeredAngles(lead), adding: current, text: ProText.angle), spacing: 54)
    }

    static func shutterSpeed(_ lead: LeadFormat, current: Double?) -> DialScale {
        DialScale(stops: labelled(offeredSpeeds(lead), adding: current) { "1/\(Int($0.rounded()))" }, spacing: 54)
    }

    static func frameRate(_ lead: LeadFormat) -> DialScale {
        DialScale(stops: labelled(lead.rates, adding: lead.fps, text: Setup.Camera.formatFPS), spacing: 64)
    }

    static func iris(_ lead: LeadFormat, current: Double) -> DialScale {
        DialScale(stops: labelled(lead.apertures, adding: current > 0 ? current : nil) { String(format: "%.1f", $0) }, spacing: 72)
    }

    static func iso(_ lead: LeadFormat) -> DialScale {
        let low = lead.isoRange.lowerBound, high = lead.isoRange.upperBound
        // The camera's own limits are stops too. A third right beside a limit gives way to it.
        let inside = isoThirds.filter { $0 > low * 1.08 && $0 < high / 1.08 }
        let stops = ([low] + inside + [high]).map { value in
            let isFull = isoFullStops.contains(value)
            return DialStop(value: value, label: isFull || value == low || value == high ? "\(Int(value.rounded()))" : nil)
        }
        // Two numbers side by side would touch: keep the limit's.
        let tidy = stops.enumerated().map { index, stop in
            let nextToLimit = index == 1 || index == stops.count - 2
            return nextToLimit && stops.count > 2 ? DialStop(value: stop.value) : stop
        }
        return DialScale(stops: tidy, spacing: 24)
    }

    /// Plain ticks with the needle on the middle one, for a dial whose stops are not known yet.
    static let blank = DialScale(stops: (0...40).map { DialStop(value: Double($0)) }, spacing: 24)

    static let kelvin = DialScale(
        stops: stride(from: WitnessStore.kelvinRange.lowerBound, through: WitnessStore.kelvinRange.upperBound, by: 50).map { value in
            let isLabelled = kelvinLabels.contains(value)
            return DialStop(
                value: value,
                label: isLabelled ? "\(Int(value))" : nil,
                isMajor: value.truncatingRemainder(dividingBy: 500) == 0,
                clicks: value.truncatingRemainder(dividingBy: 100) == 0
            )
        },
        spacing: 8,
        stride: 2
    )

    static let tint = DialScale(
        stops: stride(from: WitnessStore.tintRange.lowerBound, through: WitnessStore.tintRange.upperBound, by: 1).map { value in
            let isTen = value.truncatingRemainder(dividingBy: 10) == 0
            return DialStop(
                value: value,
                label: isTen ? ProText.signed(value) : nil,
                isMajor: value.truncatingRemainder(dividingBy: 5) == 0
            )
        },
        spacing: 9,
        stride: 5
    )

    /// Lens position from nearest to farthest. The distances printed on it are where this lens should be sharp.
    static func focus(minFocusMM: Int) -> DialScale {
        let steps = 400
        var labels: [Int: String] = [:]
        if minFocusMM > 0 {
            let nearest = Double(minFocusMM) / 1000
            labels[0] = ProText.distance(nearest).joined
            for metres in [0.15, 0.2, 0.3, 0.5, 1, 2, 5] where metres > nearest * 1.1 {
                labels[Int(((1 - nearest / metres) * Double(steps)).rounded())] = ProText.distance(metres).joined
            }
            labels[steps] = "∞"
        } else {
            labels = [0: "Near", steps: "Far"]
        }
        let stops = (0...steps).map { step in
            DialStop(
                value: Double(step) / Double(steps),
                label: labels[step],
                isMajor: step % 20 == 0,
                clicks: step % 4 == 0 || labels[step] != nil,
                isDrawn: step % 2 == 0 || labels[step] != nil
            )
        }
        return DialScale(stops: stops, spacing: 3, stride: 8)
    }

    private static func labelled(_ values: [Double], adding current: Double?, text: (Double) -> String) -> [DialStop] {
        var all = values
        if let current, current > 0, !all.contains(where: { abs($0 - current) < 0.01 }) { all.append(current) }
        return all.sorted().map { DialStop(value: $0, label: text($0)) }
    }
}

// MARK: - Text

enum ProText {
    struct Measure: Equatable {
        var value: String
        var unit = ""
        var joined: String { unit.isEmpty ? value : "\(value) \(unit)" }
    }

    static func angle(_ degrees: Double) -> String {
        "\(degrees.formatted(.number.precision(.fractionLength(0...(degrees < 100 ? 2 : 1))).grouping(.never)))°"
    }

    static func signed(_ value: Double) -> String {
        let whole = Int(value.rounded())
        return whole == 0 ? "0" : whole > 0 ? "+\(whole)" : "−\(-whole)"
    }

    static func distance(_ metres: Double) -> Measure {
        guard metres.isFinite, metres > 0 else { return Measure(value: "—") }
        if metres >= 20 { return Measure(value: "∞") }
        if metres < 0.995 { return Measure(value: "\(Int((metres * 100).rounded()))", unit: "cm") }
        let text = metres < 9.95 ? metres.formatted(.number.precision(.fractionLength(0...1))) : "\(Int(metres.rounded()))"
        return Measure(value: text, unit: "m")
    }

    static func spokenDistance(_ metres: Double) -> String {
        let text = distance(metres)
        switch text.unit {
        case "cm": return "\(text.value) centimeters"
        case "m": return "\(text.value) meters"
        default: return "Infinity"
        }
    }

    static func speed(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        return seconds >= 0.5 ? String(format: "%.1f", seconds) : "1/\(max(1, Int((1 / seconds).rounded())))"
    }

    /// "30", or "24, 30 or 60".
    static func choices(_ rates: [Double]) -> String {
        let all = rates.map(Setup.Camera.formatFPS)
        guard all.count > 1, let last = all.last else { return all.first ?? "" }
        return "\(all.dropLast().joined(separator: ", ")) or \(last)"
    }

    static func light(_ kelvin: Double) -> String {
        switch kelvin {
        case ..<3000: "Warm bulbs"
        case ..<3600: "Tungsten"
        case ..<4800: "Fluorescent"
        case ..<6000: "Daylight"
        case ..<7200: "Cloudy"
        default: "Shade"
        }
    }

    /// A live value that is within rounding of the chosen one reads as the chosen one.
    static func settle(_ live: Double, on chosen: Double, within tolerance: Double) -> Double {
        live.isFinite && live > 0 && abs(live - chosen) > abs(chosen) * tolerance ? live : chosen
    }
}

// MARK: - Live readouts

/// What one column of the strip shows: always the camera's own value, never just the setting.
struct ProReadout: Equatable {
    enum Mark {
        case none, auto, held

        var spoken: String? {
            switch self {
            case .none: nil
            case .auto: "Auto"
            case .held: "Held"
            }
        }
    }

    var value: String
    var prefix = ""
    var unit = ""
    var mark = Mark.none
    var spoken: String
    var isLoading = false
}

@MainActor
extension WitnessStore {
    /// Changing the iris then also saves the live shutter and ISO.
    var irisHoldsExposure: Bool { readingLocks.exposure && setup.light.way != .hand }

    /// The frame rate comes from the format, every other value from the camera itself.
    func isLoading(_ value: ProValue) -> Bool {
        !didDiscoverGear || (value != .frameRate && !hasReading)
    }

    func proReadout(_ value: ProValue, lead: LeadFormat) -> ProReadout {
        let readout = knownReadout(value, lead: lead)
        return isLoading(value) ? ProReadout(value: "—", mark: readout.mark, spoken: "Loading", isLoading: true) : readout
    }

    private func knownReadout(_ value: ProValue, lead: LeadFormat) -> ProReadout {
        let live = reading, light = setup.light
        switch value {
        case .frameRate:
            let text = Setup.Camera.formatFPS(lead.fps)
            return ProReadout(value: text, spoken: "\(text) frames per second")

        case .shutter:
            let byHand = !isShutterAuto
            let mark = exposureMark(byHand: byHand)
            if light.speed > 0 {
                let text = ProText.speed(live.exposureSeconds)
                return ProReadout(value: text, mark: mark, spoken: "\(text) second")
            }
            let angle = liveAngle(lead)
            let near = ProScale.nearestAngle(to: angle, lead: lead)
            let text = ProText.angle(ProText.settle((angle * 10).rounded() / 10, on: near, within: 0.01))
            return ProReadout(value: text, mark: mark, spoken: "\(text.dropLast()) degrees")

        case .iris:
            let stop = live.aperture.isFinite && live.aperture > 0 ? live.aperture : lead.defaultAperture
            let text = String(format: "%.1f", stop)
            let mark: ProReadout.Mark = lead.apertures.count < 2 ? .none : exposureMark(byHand: light.aperture > 0)
            return ProReadout(value: text, prefix: "ƒ", mark: mark, spoken: "f \(text)")

        case .iso:
            let iso = isISOAuto ? live.iso : ProText.settle(live.iso, on: light.iso, within: 0.02)
            let text = "\(Int(iso.rounded()))"
            return ProReadout(value: text, mark: exposureMark(byHand: !isISOAuto), spoken: text)

        case .whiteBalance:
            let kelvin = light.whiteByHand ? ProText.settle(live.kelvin, on: light.kelvin, within: 0.02) : live.kelvin
            let text = "\(Int((kelvin / 10).rounded()) * 10)"
            return ProReadout(value: text, unit: "K", mark: whiteMark, spoken: "\(text) kelvin")

        case .tint:
            let isSettled = light.whiteByHand && abs(live.tint - light.tint) < 3
            let text = ProText.signed(isSettled ? light.tint : live.tint)
            return ProReadout(value: text, mark: whiteMark, spoken: text)

        case .focus:
            let byHand = light.focus == .fixed
            let mark: ProReadout.Mark = byHand || live.afLocked ? .held : .auto
            guard let metres = focusMetres(lead) else {
                let percent = "\(Int((live.lensPosition * 100).rounded()))"
                return ProReadout(value: percent, unit: "%", mark: mark, spoken: "\(percent) percent")
            }
            let text = ProText.distance(metres)
            return ProReadout(value: text.value, unit: text.unit, mark: mark, spoken: ProText.spokenDistance(metres))
        }
    }

    /// Depth measures the subject, which is only where the lens is focused while autofocus is on.
    private func focusMetres(_ lead: LeadFormat) -> Double? {
        guard setup.light.focus == .fixed else { return reading.focusDistanceM }
        return Self.estimatedMetres(at: ProText.settle(reading.lensPosition, on: setup.light.distance, within: 0.02), lead)
    }

    static func estimatedMetres(at position: Double, _ lead: LeadFormat) -> Double? {
        LensCalibrationEngine.estimateFocusDistanceM(lensPosition: Float(position), minFocusDistanceMM: lead.minFocusMM).metres
    }

    private func exposureMark(byHand: Bool) -> ProReadout.Mark {
        byHand || (reading.aeLocked && setup.light.way != .hand) ? .held : .auto
    }

    private var whiteMark: ProReadout.Mark {
        setup.light.whiteByHand || reading.awbLocked ? .held : .auto
    }
}

// MARK: - Open dials

/// Everything one open control shows.
struct ProDial {
    var scale: DialScale
    var value: Double
    var isAuto: Bool?
    var text: ProText.Measure
    var detail = ""
    var spoken: String
    var isLoading = false
}

@MainActor
extension WitnessStore {
    /// nil when the camera has nothing to choose from.
    func proDial(_ value: ProValue, lead: LeadFormat, draft: Double?) -> ProDial? {
        let dial = knownDial(value, lead: lead, draft: draft)
        // Most lenses have a fixed iris and no dial, so one only waits here if a stop was picked before, by hand.
        let mayHaveDial = dial != nil || (!didDiscoverGear && (value != .iris || setup.light.aperture > 0))
        guard isLoading(value), mayHaveDial else { return dial }
        return ProDial(
            scale: ProScale.blank, value: 20, isAuto: dial?.isAuto ?? (value == .iris ? false : nil),
            text: .init(value: "—"), spoken: "Loading", isLoading: true
        )
    }

    private func knownDial(_ value: ProValue, lead: LeadFormat, draft: Double?) -> ProDial? {
        let live = reading, light = setup.light
        switch value {
        case .frameRate:
            guard lead.rates.count > 1 else { return nil }
            let fps = draft ?? lead.fps
            let text = Setup.Camera.formatFPS(fps)
            return ProDial(scale: ProScale.frameRate(lead), value: lead.fps, text: .init(value: text, unit: "fps"), spoken: "\(text) frames per second")

        case .shutter:
            let isAuto = isShutterAuto
            let asked = light.seconds(lead.fps)
            switch shutterChoice {
            case .speed(let speed):
                let text = "1/\(Int(speed.rounded()))"
                return ProDial(
                    scale: ProScale.shutterSpeed(lead, current: speed), value: speed, isAuto: isAuto,
                    text: .init(value: text, unit: "s"),
                    detail: ProText.angle((asked * lead.fps * 3600).rounded() / 10),
                    spoken: "\(text) second"
                )
            case .angle(let chosen):
                let angle = isAuto ? liveAngle(lead) : chosen
                let shown = isAuto ? ProText.settle((angle * 10).rounded() / 10, on: ProScale.nearestAngle(to: angle, lead: lead), within: 0.01) : chosen
                let seconds = isAuto ? live.exposureSeconds : asked
                let text = ProText.angle(shown)
                return ProDial(
                    scale: ProScale.shutterAngle(lead, current: isAuto ? nil : chosen), value: angle, isAuto: isAuto,
                    text: .init(value: text),
                    detail: "\(ProText.speed(seconds)) s",
                    spoken: "\(text.dropLast()) degrees, \(ProText.speed(seconds)) second"
                )
            }

        case .iris:
            guard lead.apertures.count > 1 else { return nil }
            let isAuto = light.aperture <= 0
            let stop = isAuto ? live.aperture : light.aperture
            let text = String(format: "ƒ/%.1f", stop)
            return ProDial(scale: ProScale.iris(lead, current: light.aperture), value: stop, isAuto: isAuto, text: .init(value: text), spoken: String(format: "f %.1f", stop))

        case .iso:
            let iso = isISOAuto ? live.iso : light.iso
            let text = "\(Int(iso.rounded()))"
            return ProDial(scale: ProScale.iso(lead), value: iso, isAuto: isISOAuto, text: .init(value: text), spoken: text)

        case .whiteBalance:
            let kelvin = light.whiteByHand ? light.kelvin : (live.kelvin / 10).rounded() * 10
            let text = "\(Int(kelvin.rounded()))"
            return ProDial(
                scale: ProScale.kelvin, value: kelvin, isAuto: !light.whiteByHand,
                text: .init(value: text, unit: "K"), detail: ProText.light(kelvin), spoken: "\(text) kelvin, \(ProText.light(kelvin))"
            )

        case .tint:
            let tint = light.whiteByHand ? light.tint : live.tint
            let text = ProText.signed(tint)
            let side = tint.rounded() == 0 ? "Neutral" : tint > 0 ? "Magenta" : "Green"
            return ProDial(scale: ProScale.tint, value: tint, isAuto: !light.whiteByHand, text: .init(value: text), detail: side, spoken: "\(text), \(side)")

        case .focus:
            let isAuto = light.focus == .auto
            let position = isAuto ? live.lensPosition : light.distance
            let metres = isAuto ? live.focusDistanceM : Self.estimatedMetres(at: position, lead)
            let percent = "\(Int((position * 100).rounded()))"
            return ProDial(
                scale: ProScale.focus(minFocusMM: lead.minFocusMM), value: position, isAuto: isAuto,
                text: metres.map(ProText.distance) ?? .init(value: percent, unit: "%"),
                spoken: metres.map(ProText.spokenDistance) ?? "\(percent) percent"
            )
        }
    }

    /// `isSettled` is false while the dial is still moving.
    func setProValue(_ value: ProValue, to next: Double, isSettled: Bool, lead: LeadFormat) {
        switch value {
        case .frameRate:
            // A new rate reopens the camera, so it waits for the dial to rest.
            guard isSettled, abs(next - lead.fps) > 0.01 else { return }
            lead.update(self, keep: .rate) { $0.fps = next }
        case .shutter:
            if case .speed = shutterChoice { setShutter(.speed(next), lead: lead) } else { setShutter(.angle(next), lead: lead) }
        case .iris: setIris(next, lead: lead)
        case .iso: setISO(next, lead: lead)
        case .whiteBalance: setWhiteBalance(kelvin: next)
        case .tint: setWhiteBalance(tint: next)
        case .focus: setFocus(next)
        }
    }

    func setProAuto(_ value: ProValue, _ on: Bool, lead: LeadFormat) {
        switch value {
        case .frameRate: break
        case .shutter: setShutterAuto(on, lead: lead)
        case .iris: setIris(on ? 0 : lead.apertures.min { abs($0 - reading.aperture) < abs($1 - reading.aperture) } ?? 0, lead: lead)
        case .iso: setISOAuto(on, lead: lead)
        case .whiteBalance, .tint: setWhiteBalanceAuto(on)
        case .focus: setFocusAuto(on)
        }
    }
}