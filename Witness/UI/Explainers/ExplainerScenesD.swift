import SwiftUI

// MARK: - Camera in use

extension ExplainerScene {
    /// One camera on a rail between two apps. Whichever app it stands at has a moving picture; the other
    /// waits on its last one.
    static let cameraInUse = ExplainerScene(seconds: 10, still: .phase(0.5)) { stage, phase in
        let y = ExplainerStage.labelY, top = ExplainerStage.pictureRow.lowerBound
        let size = CGSize(width: 100, height: 74)
        let other = CGRect(origin: CGPoint(x: 16, y: top), size: size)
        let witness = CGRect(origin: CGPoint(x: 244, y: top), size: size)

        let isOpen = Handover.otherApp.value(phase), filmed = Handover.otherPicture.value(phase)
        stage.picture(other, border: Ink.line.opacity(0.24 + 0.31 * isOpen)) { picture in
            Interview.draw(picture, size: size, sway: Interview.sway(phase), light: filmed)
            Handover.drawCallButtons(picture.faded(isOpen), size: size)
        }
        let light = ExplainerEase.mix(0.3, 1, Handover.witnessPicture.value(phase))
        let pose = Handover.held.contains(phase) ? Handover.held.lowerBound : phase
        stage.picture(witness) { picture in
            Interview.draw(picture, size: size, sway: Interview.sway(pose), light: light)
            Handover.drawCorners(picture.faded(light), size: size)
        }

        let place = Handover.place.value(phase)
        let lens = CGPoint(x: ExplainerEase.mix(Handover.stops.lowerBound, Handover.stops.upperBound, place), y: 51)
        Handover.drawRail(stage, y: lens.y)
        for (edge, reach) in [(other.maxX, Handover.otherReach.value(phase)), (witness.minX, Handover.witnessReach.value(phase))] where reach > 0 {
            func toward(_ corner: CGFloat) -> CGPoint {
                CGPoint(x: ExplainerEase.mix(lens.x, edge, reach), y: ExplainerEase.mix(lens.y, corner, reach))
            }
            stage.viewCone(from: lens, to: toward(other.minY + 1), toward(other.maxY - 1))
        }
        Handover.drawCamera(stage, at: lens)

        stage.label("Other app", at: CGPoint(x: other.minX, y: y), Ink.line)
        stage.label("Camera", at: CGPoint(x: 180, y: y), anchor: .center)
        stage.label("Witness", at: CGPoint(x: witness.minX, y: y), Ink.line)
    }
}

private enum Handover {
    /// Where the camera stands, from the other app to this one.
    static let stops: ClosedRange<Double> = 154...206
    static let place = ExplainerTrack((0, 1), (0.23, 1), (0.33, 0), (0.67, 0), (0.77, 1), (1, 1))

    static let otherApp = ExplainerTrack((0.12, 0), (0.17, 1), (0.69, 1), (0.75, 0))
    static let otherReach = ExplainerTrack((0.31, 0), (0.37, 1), (0.63, 1), (0.68, 0))
    static let otherPicture = ExplainerTrack((0.33, 0), (0.38, 1), (0.63, 1), (0.68, 0))

    static let witnessReach = ExplainerTrack((0, 1), (0.19, 1), (0.24, 0), (0.75, 0), (0.81, 1), (1, 1))
    static let witnessPicture = ExplainerTrack((0, 1), (0.19, 1), (0.24, 0), (0.77, 0), (0.82, 1), (1, 1))
    /// The picture stands still here. It starts and ends on the same pose, so nothing jumps.
    static let held = 0.21...0.79

    static func drawRail(_ stage: ExplainerStage, y: CGFloat) {
        let y = stage.snap(y, .hair)
        stage.line(CGPoint(x: stops.lowerBound, y: y), CGPoint(x: stops.upperBound, y: y), .hair, Ink.guide)
        for x in [stops.lowerBound, stops.upperBound] {
            let x = stage.snap(x, .hair)
            stage.line(CGPoint(x: x, y: y - 4), CGPoint(x: x, y: y + 4), .hair, Ink.line.opacity(0.4))
        }
    }

    static func drawCamera(_ stage: ExplainerStage, at lens: CGPoint) {
        let body = Path(roundedRect: CGRect(center: lens, radius: 9.5), cornerRadius: 5, style: .continuous)
        stage.fill(body, Ink.ground)
        stage.stroke(body)
        stage.stroke(Path(ellipseIn: CGRect(center: lens, radius: 5.75)), .hair, Ink.line.opacity(0.55))
        stage.dot(lens, radius: 2.75, Ink.camera)
    }

    /// The row of round buttons every call has.
    static func drawCallButtons(_ stage: ExplainerStage, size: CGSize) {
        for (index, level) in [0.1, 0.86, 0.1].enumerated() {
            let center = CGPoint(x: size.width / 2 + CGFloat(index - 1) * 14, y: size.height - 10)
            stage.solid(Path(ellipseIn: CGRect(center: center, radius: 4.5)), level, edge: 0.9)
        }
    }

    /// The corners of a viewfinder.
    static func drawCorners(_ stage: ExplainerStage, size: CGSize) {
        let frame = CGRect(origin: .zero, size: size).insetBy(dx: 6, dy: 6), arm: CGFloat = 7
        stage.stroke(Path { p in
            for (x, across) in [(frame.minX, arm), (frame.maxX, -arm)] {
                for (y, down) in [(frame.minY, arm), (frame.maxY, -arm)] {
                    p.addLines([CGPoint(x: x + across, y: y), CGPoint(x: x, y: y), CGPoint(x: x, y: y + down)])
                }
            }
        }, .hair, Ink.line.opacity(0.8))
    }
}

/// Someone talking to the camera, never quite still.
private enum Interview {
    static func sway(_ phase: Double) -> CGFloat { 3.5 * cos(phase * 3 * 2 * .pi) }

    static func draw(_ stage: ExplainerStage, size: CGSize, sway: CGFloat, light: Double = 1) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19, light: light))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: size.height), Ink.tone(0.46, light: light))
        stage.person(base: CGPoint(x: size.width / 2 + sway, y: size.height), height: 60, light: light)
    }
}

// MARK: - Heat

extension ExplainerScene {
    /// The phone warms up past two lines and cools again. At the first the second camera goes off, at the
    /// second the picture stops; on the way down both come back. The curve is its heat so far.
    static let heat = ExplainerScene(seconds: 12, still: .phase(0.66)) { stage, phase in
        let y = ExplainerStage.labelY, top = ExplainerStage.pictureRow.lowerBound
        let phone = CGRect(x: 142, y: top, width: 36, height: 74)
        let level = Warmth.level(at: phase)
        let scale = stage.gaugeScale(phone)

        let graph = CGRect(x: 16, y: scale.minY, width: 114, height: scale.height)
        stage.plot(graph, .line, steps: 80) { Warmth.level(at: phase - Warmth.memory * (1 - $0)) }
        stage.gauge(phone) { screen in
            let screen = screen.clipped(to: Path(roundedRect: scale, cornerRadius: 2.5, style: .continuous))
            let surface = scale.maxY - scale.height * level, limit = scale.maxY - scale.height * Warmth.limits[0]
            screen.fill(CGRect(x: scale.minX, y: surface, width: scale.width, height: scale.maxY - surface), Ink.tone(0.34))
            screen.fill(CGRect(x: scale.minX, y: surface, width: scale.width, height: max(0, limit - surface)), Ink.warm)
        }
        for limit in Warmth.limits {
            let y = stage.snap(scale.maxY - scale.height * limit, .hair)
            stage.line(CGPoint(x: graph.minX, y: y), CGPoint(x: phone.maxX + 6, y: y), .hair, Ink.line.opacity(0.4))
        }
        stage.dot(CGPoint(x: graph.maxX, y: graph.maxY - graph.height * level), radius: 2.5)
        stage.label("Heat", at: CGPoint(x: graph.minX, y: y), Ink.line)
        stage.label("iPhone", at: CGPoint(x: phone.midX, y: y), anchor: .center)

        let frame = CGRect(x: 204, y: top, width: 140, height: 74)
        let films = Warmth.isOn(phase, below: Warmth.limits[1]), hasFront = Warmth.isOn(phase, below: Warmth.limits[0])
        let pose = Warmth.pose(phase)
        stage.picture(frame) { picture in
            Houseplant.draw(picture, size: frame.size, center: 46, sway: Houseplant.sway(pose), light: ExplainerEase.mix(0.3, 1, films))
        }
        let inset = CGRect(x: frame.maxX - 44, y: frame.minY + 6, width: 38, height: 28)
        stage.picture(inset, border: Ink.line.opacity(0.3 + 0.4 * hasFront)) { SelfView.draw($0, size: inset.size, light: hasFront) }
        for (words, amount) in [("Both cameras", hasFront), ("One camera", min(films, 1 - hasFront)), ("Cooling down", 1 - films)] {
            // One is gone before the next appears.
            stage.faded(max(0, 2 * amount - 1)).label(words, at: CGPoint(x: frame.minX, y: y), Ink.line)
        }
        stage.faded(films).dot(CGPoint(x: frame.maxX - 2.5, y: y), radius: 2.5, Ink.camera)
    }
}

private enum Warmth {
    static let limits = [0.44, 0.78]
    /// How much of the loop the curve looks back over.
    static let memory = 0.62
    private static let rest = 0.2, rise = 0.7, bend = 1.5

    static func level(at phase: Double) -> Double {
        rest + rise * pow((1 - cos(2 * .pi * phase)) / 2, bend)
    }

    /// When the phone gets this warm. It is that cool again as long before the end of the loop.
    private static func crossing(_ limit: Double) -> Double {
        acos(1 - 2 * pow((limit - rest) / rise, 1 / bend)) / (2 * .pi)
    }

    /// 1 while the phone is cooler than `limit`, 0 while it is warmer.
    static func isOn(_ phase: Double, below limit: Double) -> Double {
        let crossed = crossing(limit)
        return 1 - ExplainerEase.ramp(phase, crossed...(crossed + 0.03)) + ExplainerEase.ramp(phase, (1 - crossed)...(1 - crossed + 0.03))
    }

    /// The moment the picture shows: it holds while the camera is off, and the loop is the same both ways.
    static func pose(_ phase: Double) -> Double {
        let stopped = crossing(limits[1])
        return phase > stopped && phase < 1 - stopped ? stopped : phase
    }
}

// MARK: - Lighter setup

extension ExplainerScene {
    /// What was chosen is more than the phone can carry, so nothing runs. Then the second camera goes off, the leading
    /// one steps down to a smaller format, or both, until it fits under the line and films.
    static func lighterSetup(_ setup: LighterSetup, hasTwoCameras: Bool = true, frontLeads: Bool = false) -> ExplainerScene {
        ExplainerScene(seconds: 10, still: .phase(0.8)) { stage, phase in
            let y = ExplainerStage.labelY, top = ExplainerStage.pictureRow.lowerBound
            let size = CGSize(width: 116, height: 74)
            let films = Load.films.value(phase), isChosen = Load.chosen.value(phase)
            let hasSecond = setup.secondCameraOff ? isChosen : 1, isSmall = setup.format == nil ? 0 : 1 - isChosen
            let light = ExplainerEase.mix(0.3, 1, films)
            let sway = Houseplant.sway(Load.pose(phase))

            for isFront in hasTwoCameras ? [false, true] : [frontLeads] {
                let leads = isFront == frontLeads
                let frame = CGRect(origin: CGPoint(x: hasTwoCameras ? (isFront ? 142 : 16) : 83, y: top), size: size)
                let isOn = leads ? 1 : hasSecond, zoom = leads ? ExplainerEase.mix(1, Load.smallPicture, isSmall) : 1
                if leads { stage.faded(isSmall).picture(frame, border: Ink.line.opacity(0.24)) { _ in } }
                stage.picture(
                    CGRect(x: frame.minX, y: frame.minY, width: size.width * zoom, height: size.height * zoom),
                    border: Ink.line.opacity(0.24 + 0.31 * isOn)
                ) { picture in
                    if isFront {
                        SelfView.draw(picture.scaled(zoom), size: size, light: light * isOn)
                    } else {
                        Houseplant.draw(picture.scaled(zoom), size: size, center: size.width / 2, sway: sway, light: light * isOn)
                    }
                }
                stage.label(isFront ? "Front" : "Back", at: CGPoint(x: frame.minX, y: y), Ink.line)
                if leads {
                    stage.faded(films).dot(CGPoint(x: frame.maxX - 2.5, y: y), radius: 2.5, Ink.camera)
                } else {
                    stage.faded(1 - hasSecond).label("Off", at: CGPoint(x: frame.maxX, y: y), anchor: .trailing)
                }
                if leads, let format = setup.format {
                    // There once the picture has made room for it.
                    let middle = frame.maxY - size.height * (1 - Load.smallPicture) / 2
                    stage.faded(max(0, 2 * isSmall - 1)).label(format, at: CGPoint(x: frame.minX + 6, y: middle), Ink.line)
                }
            }

            let phone = CGRect(x: hasTwoCameras ? 300 : 241, y: top, width: 36, height: 74)
            let scale = stage.gaugeScale(phone)
            let share = hasTwoCameras ? Load.shared : Load.alone
            let leadWeight = scale.height * ExplainerEase.mix(share.chosen, share.small, isSmall)
            let secondWeight = scale.height * Load.shared.chosen
            let lead = CGRect(x: scale.minX, y: scale.maxY - leadWeight, width: scale.width, height: leadWeight - 1)
            let second = Load.block(CGRect(x: scale.minX, y: lead.minY - secondWeight, width: scale.width, height: secondWeight - 1))
            let limit = stage.snap(scale.maxY - scale.height * Load.limit, .hair)
            stage.gauge(phone) { screen in
                let over = screen.clipped(to: Path(CGRect(x: phone.minX, y: phone.minY, width: phone.width, height: limit - phone.minY)))
                screen.solid(Load.block(lead), 0.34)
                over.solid(Load.block(lead), 0.86, edge: 0.96)
                if hasTwoCameras {
                    screen.stroke(second, .hair, Ink.line.opacity(0.5))
                    screen.faded(hasSecond).solid(second, 0.34)
                    over.faded(hasSecond).solid(second, 0.86, edge: 0.96)
                }
            }
            stage.line(CGPoint(x: phone.minX - 8, y: limit), CGPoint(x: phone.maxX + 8, y: limit), .hair, Ink.line)
            stage.label("iPhone", at: CGPoint(x: phone.midX, y: y), anchor: .center)
        }
    }
}

private enum Load {
    /// The leading camera's share of the phone as chosen, and in the smaller format. Alone it has the phone to itself.
    static let shared = (chosen: 0.45, small: 0.17), alone = (chosen: 0.88, small: 0.45)
    static let limit = 0.64
    static let smallPicture = 0.7
    /// 1 while the phone tries what was chosen, 0 once it is lighter.
    static let chosen = ExplainerTrack((0.1, 0), (0.17, 1), (0.45, 1), (0.51, 0))
    static let films = ExplainerTrack((0, 1), (0.19, 1), (0.25, 0), (0.53, 0), (0.59, 1), (1, 1))

    /// The picture holds while nothing runs.
    static func pose(_ phase: Double) -> Double { phase > 0.22 && phase < 0.56 ? 0.22 : phase }

    static func block(_ rect: CGRect) -> Path { Path(roundedRect: rect, cornerRadius: 2.5, style: .continuous) }
}

// MARK: - Shared

private extension ExplainerStage {
    /// The part of an upright phone that fills up, clear of its outline and its camera.
    func gaugeScale(_ phone: CGRect) -> CGRect {
        CGRect(x: phone.minX + 4, y: phone.minY + 11, width: phone.width - 8, height: phone.height - 15)
    }

    /// A phone with something in it up to a level.
    func gauge(_ rect: CGRect, content: (ExplainerStage) -> Void) {
        let screen = phone(rect)
        content(clipped(to: Path(roundedRect: screen, cornerRadius: rect.width * 0.17 - 3, style: .continuous)))
    }
}

/// What the back camera sees: a plant on a table, in a little wind.
private enum Houseplant {
    static func sway(_ phase: Double) -> Double { 2.5 * cos(phase * 4 * 2 * .pi) }

    static func draw(_ stage: ExplainerStage, size: CGSize, center: CGFloat, sway: Double, light: Double) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19, light: light))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: 56), Ink.tone(0.46, light: light))
        stage.solid(Path(CGRect(x: -2, y: 60, width: size.width + 4, height: 40)), 0.11, edge: 0.6, light: light)

        let stage = stage.moved(x: center)
        stage.solid(Path(CGRect(x: -19, y: 56, width: 3, height: 30)), 0.3, light: light)
        stage.solid(Path(CGRect(x: 16, y: 56, width: 3, height: 30)), 0.3, light: light)
        stage.solid(Path(CGRect(x: -25, y: 52, width: 50, height: 4)), 0.4, light: light)

        let soil = CGPoint(x: -3, y: 40)
        for (angle, length, level) in [(-62.0, 20.0, 0.3), (60, 21, 0.3), (-32, 27, 0.42), (34, 26, 0.42), (2, 30, 0.54)] {
            stage.solid(leaf(from: soil, toward: .degrees(angle + sway * length / 20), length: length), level, light: light)
        }
        stage.solid(Path { p in
            p.addLines([CGPoint(x: -11, y: 39), CGPoint(x: 5, y: 39), CGPoint(x: 2.5, y: 52), CGPoint(x: -8.5, y: 52)])
            p.closeSubpath()
        }, 0.7, edge: 0.95, light: light)
        stage.ball(CGPoint(x: 15, y: 46.5), radius: 5.5, light: light)
    }

    private static func leaf(from root: CGPoint, toward angle: Angle, length: CGFloat) -> Path {
        let tip = root.stepped(length, toward: angle), middle = root.stepped(length * 0.55, toward: angle)
        return Path { p in
            p.move(to: root)
            p.addQuadCurve(to: tip, control: middle.stepped(length * 0.3, toward: angle - .degrees(90)))
            p.addQuadCurve(to: root, control: middle.stepped(length * 0.3, toward: angle + .degrees(90)))
        }
    }
}

/// What the front camera sees: whoever is holding the phone.
private enum SelfView {
    static func draw(_ stage: ExplainerStage, size: CGSize, light: Double) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19, light: light))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: size.height), Ink.tone(0.46, light: light))
        stage.person(base: CGPoint(x: size.width / 2, y: size.height), height: size.height * 0.88, light: light)
    }
}
