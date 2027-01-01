import SwiftUI

// MARK: - ISO

extension ExplainerScene {
    /// A street at night. As the setting climbs, what was hidden in the dark comes up, and grain comes with it.
    static let iso = ExplainerScene(seconds: 11, still: .drawing(NightStreet.drawStill)) { stage, phase in
        let stops = NightStreet.stops.value(phase)
        let frame = CGRect(x: 16, y: ExplainerStage.pictureRow.lowerBound, width: 328, height: 74)
        stage.picture(frame) { picture in
            NightStreet.draw(picture, stops: stops)
            NightStreet.grain(picture, stops: stops, tick: Int(phase * NightStreet.ticks))
        }
        let y = ExplainerStage.labelY
        stage.label("ISO \(NightStreet.iso(stops))", at: CGPoint(x: frame.minX, y: y), style: .value, Ink.line)
        stage.setting(from: CGPoint(x: 104, y: y), to: CGPoint(x: frame.maxX, y: y), at: stops / 6, ticks: 7)
    }
}

private enum NightStreet {
    /// Stops above ISO 100: each one doubles the number, and the brightness.
    static let stops = ExplainerTrack(
        (0, 0), (0.12, 0), (0.2, 2), (0.34, 2), (0.42, 4), (0.58, 4), (0.66, 6), (0.88, 6), (1, 0)
    )
    /// Twelve new sheets of grain a second.
    static let ticks = 11.0 * 12
    private static let size = CGSize(width: 328, height: 74)

    static func iso(_ stops: Double) -> Int { 100 << Int(stops.rounded()) }

    static func draw(_ stage: ExplainerStage, stops: Double) {
        let light = 0.24 * pow(1.33, stops)
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.11, light: light))
        stage.dot(CGPoint(x: 172, y: 15), radius: 6, Ink.tone(2.6, light: light))

        for block in blocks {
            stage.solid(Path(block.wall), block.level, edge: 0.55, light: light)
            stage.fill(block.dark, Ink.tone(block.level * 0.45, light: light))
            stage.fill(block.lit, Ink.tone(3, light: light))
        }
        stage.solid(Path(CGRect(x: -4, y: 63, width: size.width + 8, height: 20)), 0.15, edge: 0.6, light: light)

        stage.solid(lampPost, 0.3, edge: 0.75, light: light)
        stage.fill(lampGlass, Ink.tone(4, light: light))
        stage.person(base: CGPoint(x: 112, y: size.height), height: 62, light: light)
    }

    /// Grain is there from the start. Raising the setting lifts it out of the shadows with everything else.
    static func grain(_ stage: ExplainerStage, stops: Double, tick: Int) {
        let amount = 0.54 * pow(stops / 6, 1.8)
        guard amount > 0.004 else { return }
        Grain.draw(stage.faded(amount), tick: tick)
    }

    /// The same person at four settings, side by side.
    static func drawStill(_ stage: ExplainerStage) {
        let width: CGFloat = 76, gap: CGFloat = 8
        for index in 0..<4 {
            let stops = Double(index) * 2
            let frame = CGRect(x: 16 + CGFloat(index) * (width + gap), y: ExplainerStage.pictureRow.lowerBound, width: width, height: 74)
            stage.picture(frame) { picture in
                draw(picture.moved(x: width / 2 - 112), stops: stops)
                grain(picture, stops: stops, tick: index)
            }
            stage.label("\(iso(stops))", at: CGPoint(x: frame.midX, y: ExplainerStage.labelY), anchor: .center, style: .value, Ink.line)
        }
    }

    // MARK: Buildings

    private struct Block {
        let wall: CGRect
        let level: Double
        var lit = Path(), dark = Path()

        init(x: CGFloat, top: CGFloat, columns: Int, level: Double, lit litWindows: Set<Int>) {
            let pitch = CGSize(width: 9, height: 10)
            wall = CGRect(x: x, y: top, width: CGFloat(columns) * pitch.width + 5, height: 80 - top)
            self.level = level
            var index = 0
            for y in stride(from: top + 6, to: 58, by: pitch.height) {
                for column in 0..<columns {
                    let window = CGRect(x: x + 5 + CGFloat(column) * pitch.width, y: y, width: 4, height: 5)
                    if litWindows.contains(index) { lit.addRect(window) } else { dark.addRect(window) }
                    index += 1
                }
            }
        }
    }

    private static let blocks = [
        Block(x: -6, top: 26, columns: 5, level: 0.2, lit: [2, 8]),
        Block(x: 44, top: 12, columns: 4, level: 0.27, lit: [1, 7]),
        Block(x: 134, top: 30, columns: 6, level: 0.2, lit: [4, 8, 12]),
        Block(x: 193, top: 9, columns: 4, level: 0.27, lit: [3, 9, 12]),
        Block(x: 266, top: 20, columns: 8, level: 0.22, lit: [2, 11, 20, 21]),
    ]

    private static let lampPost = Path { p in
        p.addRect(CGRect(x: 255, y: 23, width: 2, height: 46))
        p.addRect(CGRect(x: 242, y: 21, width: 15, height: 2))
    }
    private static let lampGlass = Path(roundedRect: CGRect(x: 240, y: 23, width: 9, height: 3), cornerRadius: 1.5)
}

/// One sheet of film grain, made once and shifted every tick so it never sits still.
private enum Grain {
    private static let columns = 420, rows = 120

    static func draw(_ stage: ExplainerStage, tick: Int) {
        var random = Scatter(seed: UInt64(tick) &* 977 &+ 5)
        let shift = CGPoint(x: -random.next(below: 90), y: -random.next(below: 44))
        stage.context.draw(sheet, in: CGRect(origin: shift, size: CGSize(width: columns, height: rows)))
    }

    private static let sheet: Image = {
        var random = Scatter(seed: 11)
        var pixels = [UInt8](repeating: 0, count: columns * rows * 4)
        for index in 0..<(columns * rows) {
            let speck = (random.next(below: 1) + random.next(below: 1) + random.next(below: 1)) / 1.5 - 1
            let isBright = speck > 0
            let alpha = UInt8(min(255, abs(speck) * (isBright ? 230 : 130)))
            let ink = isBright ? alpha : 0
            pixels.replaceSubrange((index * 4)..<(index * 4 + 4), with: [ink, ink, ink, alpha])
        }
        let image = CGDataProvider(data: Data(pixels) as CFData).flatMap {
            CGImage(
                width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            )
        }
        return image.map { Image(decorative: $0, scale: 1).interpolation(.none) } ?? Image(size: .zero) { _ in }
    }()
}

// MARK: - White balance

extension ExplainerScene {
    /// The same white mug by a lamp and by a window. One setting serves both: the picture whose light it
    /// matches comes out white, and the other one is left orange or blue.
    static let whiteBalance = ExplainerScene(seconds: 10, still: .phase(0)) { stage, phase in
        let setting = WhiteMug.setting.value(phase)
        let y = ExplainerStage.labelY
        for isDaylight in [false, true] {
            let frame = CGRect(x: isDaylight ? 218 : 16, y: ExplainerStage.pictureRow.lowerBound, width: 126, height: 74)
            let cast = isDaylight ? 1 - setting : -setting
            stage.picture(frame) { WhiteMug.draw($0, size: frame.size, isDaylight: isDaylight, cast: cast) }

            let name = isDaylight ? "Daylight" : "Lamp"
            let place = CGPoint(x: isDaylight ? frame.maxX : frame.minX, y: y)
            let anchor: UnitPoint = isDaylight ? .trailing : .leading
            stage.label(name, at: place, anchor: anchor)
            stage.faded(1 - abs(cast)).label(name, at: place, anchor: anchor, Ink.line)
        }
        stage.setting(from: CGPoint(x: 153.5, y: 51), to: CGPoint(x: 206.5, y: 51), at: setting, ticks: 5)
        stage.label("\(WhiteMug.kelvin(setting)) K", at: CGPoint(x: 180, y: y), anchor: .center, style: .value, Ink.line)
    }
}

private enum WhiteMug {
    /// 0 is set for the lamp, 1 for daylight.
    static let setting = ExplainerTrack((0, 1), (0.28, 1), (0.44, 0), (0.78, 0), (0.94, 1), (1, 1))

    /// Even steps along the scale are even steps in 1/K, which is how the eye sees them.
    static func kelvin(_ setting: Double) -> Int {
        let mireds = ExplainerEase.mix(1e6 / 3200, 1e6 / 5600, setting)
        return Int((1e4 / mireds).rounded()) * 100
    }

    /// A grey with a color cast: -1 is lamplight orange, 1 is daylight blue.
    private static func tint(_ level: Double, _ cast: Double) -> Color {
        let end = cast < 0 ? (1.03, 0.76, 0.46) : (0.6, 0.79, 0.98)
        let amount = abs(cast)
        let level = min(level, 0.96)
        return Color(
            .sRGB,
            red: min(1, level * ExplainerEase.mix(1, end.0, amount)),
            green: level * ExplainerEase.mix(1, end.1, amount),
            blue: level * ExplainerEase.mix(1, end.2, amount)
        )
    }

    static func draw(_ stage: ExplainerStage, size: CGSize, isDaylight: Bool, cast: Double) {
        func solid(_ path: Path, _ level: Double, edge: Double = 0.8) {
            stage.fill(path, tint(level, cast))
            stage.stroke(path, .hair, tint(edge, cast))
        }
        stage.fill(CGRect(origin: .zero, size: size), tint(0.27, cast))
        if isDaylight {
            stage.fill(windowLight, tint(0.36, cast))
            solid(Path(CGRect(x: 79, y: 7, width: 36, height: 36)), 0.3)
            stage.fill(panes, tint(0.96, cast))
            solid(Path(CGRect(x: 76, y: 43, width: 42, height: 2.5)), 0.42)
        } else {
            stage.fill(lampLight, tint(0.36, cast))
            stage.line(CGPoint(x: 97, y: -2), CGPoint(x: 97, y: 12), .hair, tint(0.7, cast))
            stage.fill(Path(ellipseIn: CGRect(x: 91.5, y: 19, width: 11, height: 10)), tint(0.96, cast))
            solid(shade, 0.42)
        }
        solid(Path(CGRect(x: -4, y: 57, width: size.width + 8, height: 30)), 0.17, edge: 0.6)
        stage.fill(Path(ellipseIn: CGRect(x: 14, y: 61, width: 44, height: 6)), tint(0.08, cast))

        stage.fill(handle, tint(0.72, cast))
        stage.stroke(handle, .hair, tint(0.96, cast))
        stage.fill(body, tint(0.92, cast))
        stage.clipped(to: body).fill(shadowSide, tint(0.7, cast))
        stage.stroke(body, .hair, tint(0.96, cast))
        solid(rim, 0.58, edge: 0.96)
    }

    private static let body = Path { p in
        p.move(to: CGPoint(x: 38, y: 27))
        p.addLine(to: CGPoint(x: 38, y: 55))
        p.addCurve(to: CGPoint(x: 53, y: 65), control1: CGPoint(x: 38, y: 62), control2: CGPoint(x: 44, y: 65))
        p.addCurve(to: CGPoint(x: 68, y: 55), control1: CGPoint(x: 62, y: 65), control2: CGPoint(x: 68, y: 62))
        p.addLine(to: CGPoint(x: 68, y: 27))
        p.closeSubpath()
    }
    private static let rim = Path(ellipseIn: CGRect(x: 38, y: 23, width: 30, height: 8))
    private static let shadowSide = Path { p in
        p.move(to: CGPoint(x: 30, y: 20))
        p.addLine(to: CGPoint(x: 48, y: 20))
        p.addLine(to: CGPoint(x: 48, y: 52))
        p.addQuadCurve(to: CGPoint(x: 62, y: 68), control: CGPoint(x: 49, y: 64))
        p.addLine(to: CGPoint(x: 30, y: 68))
    }
    private static let handle = Path { p in
        p.addEllipse(in: CGRect(x: 26, y: 34, width: 20, height: 21))
    }.subtracting(Path(ellipseIn: CGRect(x: 30.5, y: 38.5, width: 13, height: 12)))

    private static let panes = Path { p in
        for x in [82.0, 98.0] { for y in [10.0, 26.0] { p.addRect(CGRect(x: x, y: y, width: 14, height: 14)) } }
    }
    private static let windowLight = Path { p in
        p.addLines([CGPoint(x: 79, y: 7), CGPoint(x: 79, y: 43), CGPoint(x: 58, y: 60), CGPoint(x: -4, y: 60), CGPoint(x: -4, y: 48)])
        p.closeSubpath()
    }
    private static let shade = Path { p in
        p.addLines([CGPoint(x: 93, y: 11), CGPoint(x: 101, y: 11), CGPoint(x: 110, y: 23), CGPoint(x: 84, y: 23)])
        p.closeSubpath()
    }
    private static let lampLight = Path { p in
        p.addLines([CGPoint(x: 84, y: 23), CGPoint(x: 110, y: 23), CGPoint(x: 152, y: 60), CGPoint(x: 28, y: 60)])
        p.closeSubpath()
    }
}

// MARK: - Focus

extension ExplainerScene {
    /// The focus distance travels from someone close by to someone at the back of the room. The mark on the
    /// scale stops under whoever is sharp, and peaking draws their edges in the viewfinder's color.
    static let focus = ExplainerScene(seconds: 10, still: .phase(0)) { stage, phase in
        let far = FocusPull.position.value(phase), near = 1 - far
        let frame = CGRect(x: 16, y: ExplainerStage.pictureRow.lowerBound, width: 328, height: 74)
        stage.picture(frame) { picture in
            picture.soft(2.6 * near) { FocusPull.drawRoom($0, size: frame.size) }
            picture.peaking(FocusPull.peaking.value(1 - near)) { FocusPull.drawFarPerson($0, light: FocusPull.edgeLight) }
            picture.soft(3 * far) { FocusPull.drawNearPerson($0) }
            picture.peaking(FocusPull.peaking.value(1 - far)) { FocusPull.drawNearPerson($0, light: FocusPull.edgeLight) }
        }
        let y = ExplainerStage.labelY
        stage.label(FocusPull.distance(far), at: CGPoint(x: frame.minX, y: y), style: .value, Ink.line)
        stage.setting(from: CGPoint(x: 104, y: y), to: CGPoint(x: frame.maxX, y: y), at: far * 5 / 6, ticks: 7)
    }
}

private enum FocusPull {
    /// 0 is on the near person, 1 on the far one.
    static let position = ExplainerTrack((0, 0), (0.3, 0), (0.47, 1), (0.8, 1), (0.97, 0), (1, 0))
    /// Peaking only shows once an edge is really sharp.
    static let peaking = ExplainerTrack((0.8, 0), (1, 1))

    static func distance(_ far: Double) -> String {
        String(format: "%.1f m", 0.6 * pow(4 / 0.6, far))
    }

    static func drawRoom(_ stage: ExplainerStage, size: CGSize) {
        stage.fill(CGRect(x: -20, y: -20, width: size.width + 40, height: size.height + 40), Ink.tone(0.19))
        stage.dots(CGRect(x: 0, y: 1, width: size.width, height: 50), Ink.tone(0.46))
        stage.solid(Path(CGRect(x: -20, y: 54, width: size.width + 40, height: 60)), 0.11, edge: 0.6)
        stage.solid(Path(CGRect(x: 152, y: 11, width: 24, height: 43)), 0.05)
        stage.dot(CGPoint(x: 171, y: 34), radius: 1, Ink.tone(0.8))
        stage.solid(Path(CGRect(x: 204, y: 14, width: 30, height: 21)), 0.28)
        stage.solid(Path(CGRect(x: 208, y: 18, width: 22, height: 13)), 0.13, edge: 0.5)
        drawFarPerson(stage)
    }

    /// Lit so that every edge is brighter than any surface, which is what `peaking` looks for.
    static let edgeLight = 1.2

    static func drawFarPerson(_ stage: ExplainerStage, light: Double = 1) {
        stage.clipped(to: Path(CGRect(x: 250, y: 0, width: 80, height: 52))).person(base: CGPoint(x: 288, y: 52), height: 38, light: light)
        stage.solid(Path(CGRect(x: 262, y: 57, width: 5, height: 30)), 0.2, light: light)
        stage.solid(Path(CGRect(x: 309, y: 57, width: 5, height: 30)), 0.2, light: light)
        stage.solid(Path(CGRect(x: 256, y: 52, width: 64, height: 5)), 0.4, light: light)
    }

    static func drawNearPerson(_ stage: ExplainerStage, light: Double = 1) {
        stage.person(base: CGPoint(x: 90, y: 82), height: 76, light: light)
    }}

// MARK: - Aperture

extension ExplainerScene {
    /// The iris opens in three steps. More light comes through, and the lamps behind the subject swell from
    /// points into discs the shape of the opening.
    static let aperture = ExplainerScene(seconds: 11, still: .phase(0.7)) { stage, phase in
        let number = Iris.number.value(phase)
        let center = CGPoint(x: 52, y: 51)
        let opening = Iris.opening(number)
        Iris.draw(stage, center: center, radius: 34, opening: opening)
        stage.label(Iris.name(number), at: CGPoint(x: center.x, y: ExplainerStage.labelY), anchor: .center, style: .value, Ink.line)

        let frame = CGRect(x: 108, y: ExplainerStage.pictureRow.lowerBound, width: 236, height: 74)
        let blur = (opening - Iris.opening(4)) / (Iris.opening(1.8) - Iris.opening(4))
        let light = 0.55 + 0.65 * blur
        stage.picture(frame) { picture in
            picture.soft(4 * blur) { Garden.drawBackground($0, size: frame.size, light: light) }
            Garden.drawLamps(picture, blur: blur, light: light, shape: Iris.outline(opening: opening))
            picture.person(base: CGPoint(x: 64, y: frame.height), height: 66, light: light)
        }
        let y = ExplainerStage.labelY
        stage.label("Background", at: CGPoint(x: frame.minX, y: y))
        let soft = ExplainerEase.ramp(blur, 0.12...0.3), sharp = 1 - ExplainerEase.ramp(blur, 0.02...0.12)
        stage.faded(sharp).label("Sharp", at: CGPoint(x: frame.maxX, y: y), anchor: .trailing, Ink.line)
        stage.faded(soft).label("Soft", at: CGPoint(x: frame.maxX, y: y), anchor: .trailing, Ink.line)
    }
}

private enum Iris {
    static let number = ExplainerTrack((0, 4), (0.14, 4), (0.26, 2.8), (0.42, 2.8), (0.56, 1.8), (0.84, 1.8), (1, 4))
    private static let blades = 6

    /// The width of the hole as a share of the lens, which is all an f-number is.
    static func opening(_ number: Double) -> Double { 1.65 / number }

    static func name(_ number: Double) -> String {
        let tenths = Int((number * 10).rounded())
        return tenths % 10 == 0 ? "f/\(tenths / 10)" : "f/\(tenths / 10).\(tenths % 10)"
    }

    /// Corners of the hole on a circle of radius 1. The blades turn as they close.
    private static func corners(_ opening: Double) -> [CGPoint] {
        (0..<blades).map { blade in
            CGPoint.zero.stepped(1, toward: .degrees(Double(blade) * 360 / Double(blades) + 58 * (1 - opening)))
        }
    }

    static func outline(opening: Double) -> Path {
        Path { $0.addLines(corners(opening)); $0.closeSubpath() }
    }

    static func draw(_ stage: ExplainerStage, center: CGPoint, radius: CGFloat, opening: Double) {
        let ring = Path(ellipseIn: CGRect(center: center, radius: radius))
        let hole = corners(opening).map { CGPoint(x: center.x + $0.x * radius * opening, y: center.y + $0.y * radius * opening) }
        stage.fill(ring, Ink.tone(0.17))
        stage.clipped(to: ring).stroke(Path { p in
            for (index, corner) in hole.enumerated() {
                let next = hole[(index + 1) % blades]
                p.move(to: next)
                p.addLine(to: CGPoint(x: next.x + (next.x - corner.x) * 6, y: next.y + (next.y - corner.y) * 6))
            }
        }, .hair, Ink.line.opacity(0.5))
        let gap = Path { $0.addLines(hole); $0.closeSubpath() }
        stage.fill(gap, Ink.tone(0.9))
        stage.stroke(ring)
    }
}

private enum Garden {
    static func drawBackground(_ stage: ExplainerStage, size: CGSize, light: Double) {
        stage.fill(CGRect(x: -20, y: -20, width: size.width + 40, height: size.height + 40), Ink.tone(0.15, light: light))
        stage.solid(house, 0.27, light: light)
        stage.solid(roof, 0.2, light: light)
        stage.fill(CGRect(x: 160, y: 40, width: 9, height: 9), Ink.tone(1.1, light: light))
        stage.solid(Path(CGRect(x: 178, y: 40, width: 10, height: 22)), 0.12, light: light)
        stage.solid(Path(CGRect(x: 217, y: 46, width: 2.5, height: 18)), 0.2, light: light)
        stage.solid(Path(ellipseIn: CGRect(x: 208, y: 28, width: 20.5, height: 22)), 0.22, light: light)
        stage.solid(Path(CGRect(x: -20, y: 62, width: size.width + 40, height: 40)), 0.12, edge: 0.6, light: light)
        stage.solid(Path(CGRect(x: 117, y: 9, width: 2.5, height: 53)), 0.3, light: light)
        stage.stroke(wires, .hair, Ink.tone(0.8, light: light))
    }

    static func drawLamps(_ stage: ExplainerStage, blur: Double, light: Double, shape: Path) {
        let radius = 1.6 + 7.4 * blur
        let ink = Ink.tone(1.6, light: light).opacity(ExplainerEase.mix(1, 0.42, blur))
        for lamp in lamps {
            let place = CGAffineTransform(translationX: lamp.x, y: lamp.y).scaledBy(x: radius, y: radius)
            let disc = shape.applying(place)
            stage.fill(disc, ink)
            stage.stroke(disc, .hair, Ink.tone(1.6, light: light).opacity(0.7 * blur))
        }
    }

    private static func sag(from a: CGPoint, to b: CGPoint, drop: CGFloat, at x: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * x, y: a.y + (b.y - a.y) * x + drop * 4 * x * (1 - x))
    }
    private static let spans = [
        (CGPoint(x: -10, y: 4), CGPoint(x: 118, y: 12), CGFloat(13), 6),
        (CGPoint(x: 118, y: 12), CGPoint(x: 250, y: 2), CGFloat(14), 6),
    ]
    private static let wires = Path { p in
        for (a, b, drop, _) in spans {
            p.move(to: a)
            for step in 1...20 { p.addLine(to: sag(from: a, to: b, drop: drop, at: CGFloat(step) / 20)) }
        }
    }
    private static let lamps = spans.flatMap { a, b, drop, count in
        (0..<count).map { sag(from: a, to: b, drop: drop, at: (CGFloat($0) + 0.5) / CGFloat(count)) }
    }.filter { $0.x > 10 && $0.x < 226 }
    private static let house = Path(CGRect(x: 150, y: 32, width: 48, height: 30))
    private static let roof = Path { p in
        p.addLines([CGPoint(x: 144, y: 32), CGPoint(x: 156, y: 20), CGPoint(x: 192, y: 20), CGPoint(x: 204, y: 32)])
        p.closeSubpath()
    }
}

// MARK: - Frame rate

extension ExplainerScene {
    /// The same second filmed twice. Each dot is one picture. Played back at the same pace, 60 pictures take
    /// two and a half times as long to get through as 24.
    static let frameRate = ExplainerScene(seconds: 10, still: .phase(0.6)) { stage, phase in
        let size = CGSize(width: 156, height: 74)
        for rate in [24, 60] {
            let isSlow = rate == 60
            let frame = CGRect(origin: CGPoint(x: isSlow ? 188 : 16, y: ExplainerStage.pictureRow.lowerBound), size: size)
            stage.picture(frame) { Bounce.draw($0, size: size, rate: rate, phase: phase) }

            let y = ExplainerStage.labelY
            stage.label("\(rate) fps", at: CGPoint(x: frame.minX, y: y), Ink.line)
            stage.faded(Bounce.recording.value(phase)).dot(CGPoint(x: frame.maxX - 2.5, y: y), radius: 2.5, Ink.camera)
            stage.faded(Bounce.playing.value(phase)).label(
                isSlow ? "Slow motion" : "Film look", at: CGPoint(x: frame.maxX, y: y), anchor: .trailing
            )
        }
    }
}

private enum Bounce {
    /// How much of the loop the filmed second takes, and where filming and playback start.
    private static let second = 0.14, filmed = 0.06, played = 0.36

    static let recording = ExplainerTrack((0.03, 0), (0.05, 1), (0.2, 1), (0.22, 0))
    static let playing = ExplainerTrack((0.33, 0), (0.37, 1), (0.88, 1), (0.93, 0))
    private static let trail = ExplainerTrack((0.88, 1), (0.94, 0))
    /// The ball leaves and comes back at the start twice: to be played back, and to begin again.
    private static let ball = ExplainerTrack((0, 1), (0.28, 1), (0.31, 0), (0.32, 0), (0.35, 1), (0.9, 1), (0.945, 0), (0.955, 0), (1, 1))

    private static let radius: CGFloat = 6.5
    private static let floor: CGFloat = 68

    static func draw(_ stage: ExplainerStage, size: CGSize, rate: Int, phase: Double) {
        stage.fill(CGRect(origin: .zero, size: size), Ink.tone(0.19))
        stage.solid(Path(CGRect(x: -4, y: 58, width: size.width + 8, height: 20)), 0.11, edge: 0.6)

        // Both play 24 pictures in the time the second took, whatever they were filmed at.
        let taken = (phase - filmed) / second * Double(rate)
        let shown = (phase - played) / second * 24
        var seen = Path(), ahead = Path()
        for picture in 0..<rate where Double(picture) <= taken {
            let dot = CGRect(center: position(Double(picture) / Double(rate - 1)), radius: 1.1)
            if phase < played || Double(picture) <= shown { seen.addEllipse(in: dot) } else { ahead.addEllipse(in: dot) }
        }
        let trail = stage.faded(trail.value(phase))
        trail.fill(ahead, Ink.line.opacity(0.35))
        trail.fill(seen, Ink.line.opacity(0.9))

        let time = switch phase {
        case ..<0.31: min(max(taken / Double(rate), 0), 1)
        case ..<0.95: min(max(shown.rounded(.down) / Double(rate - 1), 0), 1)
        default: 0.0
        }
        let center = position(time), near = 1 - (floor - radius - center.y) / floor
        let solid = stage.faded(ball.value(phase))
        solid.faded(near).fill(
            Path(ellipseIn: CGRect(x: center.x - 7 * near, y: floor - 1.5 * near, width: 14 * near, height: 3 * near)),
            Ink.tone(0.02)
        )
        solid.ball(center, radius: radius, litFromRight: false)
    }

    /// A dropped ball that keeps moving right: level speed across, lower at every bounce, at rest by the end.
    private static func position(_ time: Double) -> CGPoint {
        let gravity = 1500.0
        var height = 0.0, start = -0.25
        for half in [0.25, 0.19, 0.1265, 0.0585] {
            if time < start + 2 * half {
                let fromPeak = time - start - half
                height = gravity * (half * half - fromPeak * fromPeak) / 2
                break
            }
            start += 2 * half
        }
        return CGPoint(x: 16 + 124 * time, y: floor - radius - height)
    }
}
// MARK: - Stabilization

extension ExplainerScene {
    /// What the camera saw, shaking, with the part that is kept marked on it. That part, straightened and
    /// enlarged, is the steady picture beside it.
    static let stabilization = ExplainerScene(seconds: 9, still: .phase(0.66)) { stage, phase in
        let size = CGSize(width: 156, height: 74), y = ExplainerStage.labelY
        let raw = CGRect(origin: CGPoint(x: 16, y: ExplainerStage.pictureRow.lowerBound), size: size)
        let steady = CGRect(origin: CGPoint(x: 188, y: raw.minY), size: size)
        let shake = Handheld.shake(phase)

        stage.picture(raw) { picture in
            let scene = picture.changed { context in
                context.translateBy(x: size.width / 2 + shake.x, y: size.height / 2 + shake.y)
                context.rotate(by: .degrees(shake.tilt))
            }
            Handheld.drawPark(scene)
            let kept = Path(CGRect(
                x: -size.width * Handheld.kept / 2, y: -size.height * Handheld.kept / 2,
                width: size.width * Handheld.kept, height: size.height * Handheld.kept
            ))
            scene.clipped(to: kept, inverse: true).fill(CGRect(x: -120, y: -80, width: 240, height: 160), Ink.ground.opacity(0.62))
            scene.stroke(kept)
        }
        stage.picture(steady) { picture in
            Handheld.drawPark(picture.changed { context in
                context.translateBy(x: size.width / 2, y: size.height / 2)
                context.scaleBy(x: 1 / Handheld.kept, y: 1 / Handheld.kept)
            })
        }
        stage.label("Handheld", at: CGPoint(x: raw.minX, y: y), Ink.line)
        stage.label("Steady", at: CGPoint(x: steady.minX, y: y), Ink.line)
        stage.label("Cropped in", at: CGPoint(x: steady.maxX, y: y), anchor: .trailing)
    }
}

private enum Handheld {
    /// The share of the picture that is left after steadying.
    static let kept: CGFloat = 0.8

    /// Someone walking with a phone: a slow sway, a bob at every step and a little tremor. Whole turns per loop.
    static func shake(_ phase: Double) -> (x: CGFloat, y: CGFloat, tilt: Double) {
        func wave(_ turns: Double, _ offset: Double) -> Double { sin((phase * turns + offset) * 2 * .pi) }
        return (
            x: 5 * wave(4, 0.1) + 2.4 * wave(11, 0.35) + 0.6 * wave(29, 0),
            y: 2.6 * wave(12, 0.2) + 1.2 * wave(7, 0.6) + 0.5 * wave(31, 0.3),
            tilt: 1.7 * wave(5, 0.45) + 0.7 * wave(13, 0.1)
        )
    }

    /// Drawn around its own middle, and well past the frame on every side.
    static func drawPark(_ stage: ExplainerStage) {
        stage.fill(CGRect(x: -120, y: -80, width: 240, height: 160), Ink.tone(0.24))
        stage.solid(hills, 0.17, edge: 0.6)
        stage.solid(Path(CGRect(x: -64, y: -14, width: 30, height: 30)), 0.34)
        stage.solid(roof, 0.2)
        stage.fill(CGRect(x: -58, y: -6, width: 7, height: 8), Ink.tone(0.9))
        stage.solid(Path(CGRect(x: -45, y: -2, width: 7, height: 18)), 0.12)
        stage.solid(Path(CGRect(x: 50, y: -2, width: 3, height: 20)), 0.3)
        stage.ball(CGPoint(x: 51.5, y: -10), radius: 13)
        stage.solid(Path(CGRect(x: -120, y: 16, width: 240, height: 80)), 0.12, edge: 0.6)
        stage.person(base: CGPoint(x: 6, y: 42), height: 66)
    }

    private static let hills = Path { p in
        p.move(to: CGPoint(x: -120, y: 60))
        p.addLine(to: CGPoint(x: -120, y: 0))
        p.addQuadCurve(to: CGPoint(x: -20, y: 6), control: CGPoint(x: -70, y: -22))
        p.addQuadCurve(to: CGPoint(x: 120, y: -4), control: CGPoint(x: 50, y: -18))
        p.addLine(to: CGPoint(x: 120, y: 60))
        p.closeSubpath()
    }
    private static let roof = Path { p in
        p.addLines([CGPoint(x: -68, y: -14), CGPoint(x: -49, y: -29), CGPoint(x: -30, y: -14)])
        p.closeSubpath()
    }
}
// MARK: - Shared

/// Repeatable random numbers, so a drawing is the same every time.
private struct Scatter {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next(below limit: Double) -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53) * limit
    }
}

private extension ExplainerStage {
    /// Where a camera setting stands between its two ends: a fine track with a red mark on it.
    func setting(from: CGPoint, to: CGPoint, at amount: Double, ticks: Int) {
        let y = snap(from.y, .hair)
        let inset: CGFloat = 3
        let start = from.x + inset, length = to.x - from.x - inset * 2
        line(CGPoint(x: start, y: y), CGPoint(x: start + length, y: y), .hair, Ink.guide)
        stroke(Path { p in
            for tick in 0..<ticks {
                let x = snap(start + length * CGFloat(tick) / CGFloat(ticks - 1), .hair)
                p.move(to: CGPoint(x: x, y: y - 3))
                p.addLine(to: CGPoint(x: x, y: y + 3))
            }
        }, .hair, Ink.line.opacity(0.4))
        dot(CGPoint(x: start + length * amount, y: y), radius: 3, Ink.camera)
    }

    /// The same stage turned, moved or enlarged. Strokes keep their width.
    func changed(_ change: (inout GraphicsContext) -> Void) -> ExplainerStage {
        var copy = context
        change(&copy)
        return ExplainerStage(units: copy)
    }

    /// Out of focus by `radius` units, or drawn as it is at 0.
    func soft(_ radius: CGFloat, content: (ExplainerStage) -> Void) {
        guard radius > 0.05 else { return content(self) }
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: radius))
            layer.drawLayer { content(ExplainerStage(units: $0)) }
        }
    }

    /// Focus peaking as the viewfinder does it: only the brightest edges of `content`, in one color.
    func peaking(_ amount: Double, content: (ExplainerStage) -> Void) {
        guard amount > 0.01 else { return }
        var brightest = ColorMatrix()
        (brightest.r1, brightest.g2, brightest.b3, brightest.a4) = (0, 0, 0, 0)
        // Clear at the brightest surface in `edgeLight`, a face at 0.84, and solid at an edge, 0.96.
        (brightest.a1, brightest.a5) = (1 / 0.12, -0.84 / 0.12)
        for (x, y) in [(-0.25, -0.25), (0.25, 0.25)] {
            var edges = moved(x: x, y: y).context
            edges.clipToLayer { layer in
                layer.addFilter(.colorMatrix(brightest))
                layer.drawLayer { content(ExplainerStage(units: $0)) }
            }
            edges.fill(
                Path(CGRect(origin: .zero, size: Self.size)),
                with: .color(WT.peakingSwiftUIColor(.green).opacity(amount))
            )
        }
    }
    /// A stage for a context that already draws in stage units.
    private init(units context: GraphicsContext) {
        let scale = hypot(context.transform.a, context.transform.b)
        var context = context
        context.scaleBy(x: 1 / scale, y: 1 / scale)
        self.init(
            context: context, size: CGSize(width: Self.size.width * scale, height: Self.size.height * scale),
            displayScale: context.environment.displayScale
        )
    }
}
