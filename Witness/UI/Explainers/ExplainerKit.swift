import SwiftUI

// Shared drawing kit for the explainer cards.
//
// Adding a card:
// 1. In a scenes file, add `extension ExplainerScene { static let iso = ExplainerScene(seconds:still:draw:) }`,
//    then point the case at it in `Explainer.scene` (ExplainerCard.swift).
// 2. Draw in units on a 360 × 120 stage. The stage scales to the card; strokes and text do not, so they look
//    the same at every width. Keep 16 units clear left and right. Pictures sit in `pictureRow`, words and
//    small readouts are centered on `labelY`.
// 3. `draw` gets the loop phase, 0 to 1. The last frame must meet the first. Put changes in an `ExplainerTrack`
//    (equal neighbors hold), and use `ExplainerEase` for anything else. Aim for 8 to 12 seconds a loop, open
//    on a settled frame, and hold each state long enough to read. Only things that really move at a constant
//    speed move linearly.
// 4. Pick the still for Reduce Motion: a phase that explains the idea on its own, or a drawing made for it.
//
// Look:
// - Black ground, white line drawing, flat greys. No gradients, glows or shadows.
// - `.line` for the subject, `.hair` for guides and frames, `.bold` for the one line that matters.
// - Red (`Ink.camera`) means the camera or recording, and nothing else. One or two small marks a card.
// - `Ink.warm` and `Ink.cool` are for the inside of a picture, and only when color is the lesson.
// - Greys inside a picture come from `Ink.tone(_:light:)`, so one number can brighten or darken all of it.
// - Two or three words at most, in sentence case. The caption under the card does the explaining.

// MARK: - Scene

struct ExplainerScene {
    enum Still {
        case phase(Double)
        case drawing((ExplainerStage) -> Void)
    }

    let seconds: Double
    let still: Still
    let draw: (ExplainerStage, Double) -> Void

    func drawStill(_ stage: ExplainerStage) {
        switch still {
        case .phase(let phase): draw(stage, phase)
        case .drawing(let drawing): drawing(stage)
        }
    }
}

// MARK: - Palette

enum Ink {
    static let line = WT.ink
    static let quiet = WT.inkSecondary
    static let guide = WT.ink.opacity(0.24)
    static let ground = WT.canvas
    static let camera = WT.tally
    static let warm = Color(hex: 0xE0A868)
    static let cool = Color(hex: 0x86A9CC)

    /// A flat grey inside a picture. `light` is the exposure: 1 is as designed, 0.5 is half as bright.
    static func tone(_ level: Double, light: Double = 1) -> Color {
        Color(.sRGB, white: min(max(level * light, 0), 0.96))
    }
}

/// Stroke widths in points, whole pixels on every iPhone screen.
enum StrokeWeight: CGFloat {
    case hair = 0.667
    case line = 1
    case bold = 1.667
}

// MARK: - Time

enum ExplainerEase {
    static func inOut(_ x: Double) -> Double {
        let x = min(max(x, 0), 1)
        return x < 0.5 ? 4 * x * x * x : 1 - pow(2 - 2 * x, 3) / 2
    }

    static func out(_ x: Double) -> Double {
        1 - pow(1 - min(max(x, 0), 1), 4)
    }

    /// 0 before `range`, 1 after it, eased in between.
    static func ramp(_ phase: Double, _ range: ClosedRange<Double>) -> Double {
        inOut((phase - range.lowerBound) / (range.upperBound - range.lowerBound))
    }

    /// 0 to 1 and back over one loop.
    static func pingPong(_ phase: Double) -> Double {
        inOut(1 - abs(2 * phase - 1))
    }

    static func mix(_ a: Double, _ b: Double, _ amount: Double) -> Double {
        a + (b - a) * amount
    }
}

/// A value that moves through keys over the loop. Two equal keys in a row hold.
struct ExplainerTrack {
    private let keys: [(at: Double, value: Double)]

    init(_ keys: (at: Double, value: Double)...) {
        self.keys = keys
    }

    func value(_ phase: Double) -> Double {
        guard let next = keys.firstIndex(where: { $0.at > phase }) else { return keys.last?.value ?? 0 }
        guard next > 0 else { return keys[0].value }
        let from = keys[next - 1], to = keys[next]
        return ExplainerEase.mix(from.value, to.value, ExplainerEase.ramp(phase, from.at...to.at))
    }
}

// MARK: - Stage

/// The canvas in 360 × 120 units, with the pens every card draws with.
struct ExplainerStage {
    static let size = CGSize(width: 360, height: 120)
    static let margin: CGFloat = 16
    static let pictureRow: ClosedRange<CGFloat> = 14...88
    static let labelY: CGFloat = 103

    private(set) var context: GraphicsContext
    private var scale: CGFloat
    private let displayScale: CGFloat

    init(context: GraphicsContext, size: CGSize, displayScale: CGFloat) {
        self.context = context
        self.scale = size.width / Self.size.width
        self.displayScale = displayScale
        self.context.scaleBy(x: scale, y: scale)
    }

    // MARK: Pixels

    private var pixel: CGFloat { 1 / (scale * displayScale) }

    private func pixels(_ weight: StrokeWeight) -> CGFloat {
        max(1, (weight.rawValue * displayScale).rounded())
    }

    func width(_ weight: StrokeWeight) -> CGFloat { pixels(weight) * pixel }

    /// The nearest place a level or upright stroke of this weight lands on whole pixels.
    func snap(_ value: CGFloat, _ weight: StrokeWeight) -> CGFloat {
        let isOdd = pixels(weight).truncatingRemainder(dividingBy: 2) == 1
        let position = value / pixel
        return (isOdd ? position.rounded(.down) + 0.5 : position.rounded()) * pixel
    }

    func snap(_ rect: CGRect) -> CGRect {
        let x = (rect.minX / pixel).rounded() * pixel, y = (rect.minY / pixel).rounded() * pixel
        let maxX = (rect.maxX / pixel).rounded() * pixel, maxY = (rect.maxY / pixel).rounded() * pixel
        return CGRect(x: x, y: y, width: maxX - x, height: maxY - y)
    }

    // MARK: Pens

    func fill(_ path: Path, _ color: Color) {
        context.fill(path, with: .color(color))
    }

    func fill(_ rect: CGRect, _ color: Color) {
        context.fill(Path(rect), with: .color(color))
    }

    func stroke(_ path: Path, _ weight: StrokeWeight = .line, _ color: Color = Ink.line) {
        context.stroke(
            path,
            with: .color(color),
            style: StrokeStyle(lineWidth: width(weight), lineCap: .round, lineJoin: .round)
        )
    }

    func line(_ from: CGPoint, _ to: CGPoint, _ weight: StrokeWeight = .line, _ color: Color = Ink.line) {
        stroke(Path { $0.move(to: from); $0.addLine(to: to) }, weight, color)
    }

    func dot(_ center: CGPoint, radius: CGFloat = 2.25, _ color: Color = Ink.line) {
        fill(Path(ellipseIn: CGRect(center: center, radius: radius)), color)
    }

    /// The same stage at a lower opacity, or clipped, or moved.
    func faded(_ opacity: Double) -> ExplainerStage {
        var copy = self
        copy.context.opacity *= opacity
        return copy
    }

    func clipped(to path: Path, inverse: Bool = false) -> ExplainerStage {
        var copy = self
        copy.context.clip(to: path, options: inverse ? .inverse : [])
        return copy
    }

    func moved(x: CGFloat = 0, y: CGFloat = 0) -> ExplainerStage {
        var copy = self
        copy.context.translateBy(x: x, y: y)
        return copy
    }

    /// Everything smaller or larger but the strokes and the words.
    func scaled(_ factor: CGFloat) -> ExplainerStage {
        var copy = self
        copy.context.scaleBy(x: factor, y: factor)
        copy.scale *= factor
        return copy
    }

    // MARK: Words

    enum LabelStyle {
        case name, value

        var font: Font {
            switch self {
            case .name: WT.label(11)
            case .value: WT.label(12, weight: .semibold)
            }
        }
    }

    /// Text at a fixed size in points whatever the card's width.
    func label(
        _ text: String,
        at point: CGPoint,
        anchor: UnitPoint = .leading,
        style: LabelStyle = .name,
        _ color: Color = Ink.quiet
    ) {
        var copy = context
        copy.translateBy(x: point.x, y: point.y)
        copy.scaleBy(x: 1 / scale, y: 1 / scale)
        copy.draw(Text(text).font(style.font).foregroundStyle(color), at: .zero, anchor: anchor)
    }
}

// MARK: - Motifs

extension ExplainerStage {
    /// A framed picture. `content` draws from the frame's own top left corner and is clipped to it.
    func picture(_ rect: CGRect, border: Color = Ink.line.opacity(0.55), content: (ExplainerStage) -> Void) {
        let rect = snap(rect)
        content(clipped(to: Path(roundedRect: rect, cornerRadius: 4, style: .continuous)).moved(x: rect.minX, y: rect.minY))
        let inset = width(.hair) / 2
        stroke(
            Path(roundedRect: rect.insetBy(dx: inset, dy: inset), cornerRadius: 4 - inset, style: .continuous),
            .hair,
            border
        )
    }

    /// Something solid inside a picture: a flat grey with a fine edge.
    func solid(_ path: Path, _ level: Double, edge: Double = 0.8, light: Double = 1) {
        fill(path, Ink.tone(level, light: light))
        stroke(path, .hair, Ink.tone(edge, light: light))
    }

    /// Head and shoulders, the subject of a shot. `base` is the middle of the bottom edge; `height` includes the head.
    func person(base: CGPoint, height: CGFloat, light: Double = 1) {
        let u = height / 60
        func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: base.x + x * u, y: base.y + y * u) }
        let torso = Path { p in
            p.move(to: at(-27, 4))
            p.addCurve(to: at(-6, -22.5), control1: at(-27, -15), control2: at(-20, -18))
            p.addQuadCurve(to: at(6, -22.5), control: at(0, -13.5))
            p.addCurve(to: at(27, 4), control1: at(20, -18), control2: at(27, -15))
            p.closeSubpath()
        }
        let neck = Path { p in
            p.move(to: at(-5, -36))
            p.addLine(to: at(-5, -26))
            p.addQuadCurve(to: at(-6, -22.5), control: at(-5, -23.5))
            p.addQuadCurve(to: at(6, -22.5), control: at(0, -13.5))
            p.addQuadCurve(to: at(5, -26), control: at(5, -23.5))
            p.addLine(to: at(5, -36))
        }
        let face = Path { p in
            p.move(to: at(-9.5, -47))
            p.addCurve(to: at(0, -31), control1: at(-9.5, -38), control2: at(-5, -31))
            p.addCurve(to: at(9.5, -47), control1: at(5, -31), control2: at(9.5, -38))
            p.addCurve(to: at(-9.5, -47), control1: at(9.5, -60), control2: at(-9.5, -60))
        }
        let hair = Path { p in
            p.move(to: at(-10, -43))
            p.addCurve(to: at(1, -60), control1: at(-12.5, -54), control2: at(-7, -60))
            p.addCurve(to: at(10, -43), control1: at(8.5, -60), control2: at(12.5, -53))
            p.addCurve(to: at(4, -51.5), control1: at(9.3, -47), control2: at(7.5, -50))
            p.addCurve(to: at(-10, -43), control1: at(-2, -49.5), control2: at(-8.5, -49))
        }
        solid(neck, 0.5, light: light)
        solid(torso, 0.34, light: light)
        solid(face, 0.7, edge: 0.95, light: light)
        solid(hair, 0.16, light: light)
    }

    /// A ball lit from one side: two flat tones.
    func ball(_ center: CGPoint, radius: CGFloat, light: Double = 1, litFromRight: Bool = true) {
        let ball = Path(ellipseIn: CGRect(center: center, radius: radius))
        fill(ball, Ink.tone(0.34, light: light))
        let shift = radius * (litFromRight ? 0.34 : -0.34)
        clipped(to: ball).fill(
            Path(ellipseIn: CGRect(center: CGPoint(x: center.x + shift, y: center.y - radius * 0.3), radius: radius)),
            Ink.tone(0.7, light: light)
        )
        stroke(ball, .hair, Ink.tone(0.95, light: light))
    }

    /// A window with six panes of daylight, far brighter than the room it is in.
    func window(_ rect: CGRect, light: Double = 1) {
        solid(Path(rect.insetBy(dx: -3, dy: -3)), 0.22, light: light)
        let paneWidth = (rect.width - 2 * 2) / 3, paneHeight = (rect.height - 2) / 2
        var panes = Path()
        for column in 0..<3 {
            for row in 0..<2 {
                panes.addRect(CGRect(
                    x: rect.minX + CGFloat(column) * (paneWidth + 2),
                    y: rect.minY + CGFloat(row) * (paneHeight + 2),
                    width: paneWidth, height: paneHeight
                ))
            }
        }
        fill(panes, Ink.tone(2.1, light: light))
        solid(Path(CGRect(x: rect.minX - 6, y: rect.maxY + 3, width: rect.width + 12, height: 2.5)), 0.3, light: light)
    }

    /// A lattice of small dots, the texture walls have on the welcome screen.
    func dots(_ rect: CGRect, pitch: CGFloat = 10, _ color: Color) {
        var lattice = Path()
        for x in stride(from: rect.minX + pitch / 2, to: rect.maxX, by: pitch) {
            for y in stride(from: rect.minY + pitch / 2, to: rect.maxY, by: pitch) {
                lattice.addEllipse(in: CGRect(center: CGPoint(x: x, y: y), radius: 0.5))
            }
        }
        fill(lattice, color)
    }

    /// The camera as drawn on the welcome screen: a red lens and four rays to the picture it sees.
    func frustum(at lens: CGPoint, aim: Angle, length: CGFloat = 26, spread: CGFloat = 11) {
        var copy = moved(x: lens.x, y: lens.y)
        copy.context.rotate(by: aim)
        let corners = [
            CGPoint(x: length + 3, y: -spread), CGPoint(x: length + 3, y: spread),
            CGPoint(x: length - 4, y: spread * 0.62), CGPoint(x: length - 4, y: -spread * 0.62),
        ]
        copy.stroke(Path { p in
            for corner in corners { p.move(to: .zero); p.addLine(to: corner) }
            p.addLines(corners)
            p.closeSubpath()
        })
        copy.dot(.zero, radius: 2.75, Ink.camera)
    }

    /// What a camera covers, seen from above: from the lens out to both ends of whatever it is looking at.
    func viewCone(from lens: CGPoint, to edgeA: CGPoint, _ edgeB: CGPoint, fill amount: Double = 0.06) {
        fill(Path { $0.addLines([lens, edgeA, edgeB]); $0.closeSubpath() }, Ink.line.opacity(amount))
        stroke(Path { $0.move(to: edgeA); $0.addLine(to: lens); $0.addLine(to: edgeB) }, .hair, Ink.line.opacity(0.5))
    }

    /// The phone upright, from the front. Returns the screen, ready for `picture`.
    @discardableResult
    func phone(_ rect: CGRect) -> CGRect {
        let rect = snap(rect)
        let radius = rect.width * 0.17
        fill(Path(roundedRect: rect, cornerRadius: radius, style: .continuous), Ink.ground)
        stroke(Path(roundedRect: rect.insetBy(dx: width(.line) / 2, dy: width(.line) / 2), cornerRadius: radius, style: .continuous))
        let island = CGRect(x: rect.midX - rect.width * 0.13, y: rect.minY + 5, width: rect.width * 0.26, height: 3)
        fill(Path(roundedRect: island, cornerRadius: 1.5), Ink.line.opacity(0.4))
        return rect.insetBy(dx: 3, dy: 3)
    }

    /// The phone from its edge, as seen from above. `length` runs up and down the stage.
    func phoneEdge(center: CGPoint, length: CGFloat = 44, thickness: CGFloat = 7) {
        let body = snap(CGRect(x: center.x - thickness / 2, y: center.y - length / 2, width: thickness, height: length))
        let inset = width(.line) / 2
        let path = Path(roundedRect: body.insetBy(dx: inset, dy: inset), cornerRadius: 2.5, style: .continuous)
        fill(path, Ink.ground)
        stroke(path)
    }

    /// One frame of film with its perforations. Returns the picture area.
    @discardableResult
    func filmFrame(_ rect: CGRect, _ color: Color = Ink.guide) -> CGRect {
        let rect = snap(rect)
        stroke(Path(rect.insetBy(dx: width(.hair) / 2, dy: width(.hair) / 2)), .hair, color)
        let pitch = rect.width / (rect.width / 9).rounded()
        var holes = Path()
        for x in stride(from: rect.minX + pitch / 2, to: rect.maxX, by: pitch) {
            for y in [rect.minY + 5, rect.maxY - 5] {
                holes.addRoundedRect(in: CGRect(x: x - 1.75, y: y - 1.5, width: 3.5, height: 3), cornerSize: CGSize(width: 1, height: 1))
            }
        }
        fill(holes, color)
        return rect.insetBy(dx: 2, dy: 10)
    }

    /// A round readout: a wedge open clockwise from twelve o'clock, with a tick every 45 degrees.
    func dial(_ center: CGPoint, radius: CGFloat, open: Angle, ticks: Bool = true) {
        let wedge = Path { p in
            guard open.degrees < 359.9 else {
                p.addEllipse(in: CGRect(center: center, radius: radius))
                return
            }
            p.move(to: center)
            p.addArc(center: center, radius: radius, startAngle: .degrees(-90), endAngle: .degrees(open.degrees - 90), clockwise: false)
            p.closeSubpath()
        }
        fill(wedge, Ink.line.opacity(0.2))
        if ticks {
            stroke(Path { p in
                for step in 0..<8 {
                    let angle = Angle.degrees(Double(step) * 45)
                    p.move(to: center.stepped(radius - 4, toward: angle))
                    p.addLine(to: center.stepped(radius, toward: angle))
                }
            }, .hair, Ink.line.opacity(0.4))
        }
        stroke(Path(ellipseIn: CGRect(center: center, radius: radius)), .line, Ink.line.opacity(0.4))
        stroke(wedge)
    }

    /// The two axes of a graph.
    func axes(_ rect: CGRect, _ color: Color = Ink.line.opacity(0.4)) {
        let x = snap(rect.minX, .hair), y = snap(rect.maxY, .hair)
        stroke(Path { $0.addLines([CGPoint(x: x, y: rect.minY), CGPoint(x: x, y: y), CGPoint(x: rect.maxX, y: y)]) }, .hair, color)
    }

    /// A curve inside `rect`. `value` takes and returns 0 to 1, up being more.
    func plot(_ rect: CGRect, _ weight: StrokeWeight = .bold, _ color: Color = Ink.line, steps: Int = 48, value: (Double) -> Double) {
        stroke(Path { p in
            for step in 0...steps {
                let x = Double(step) / Double(steps)
                let point = CGPoint(x: rect.minX + rect.width * x, y: rect.maxY - rect.height * value(x))
                step == 0 ? p.move(to: point) : p.addLine(to: point)
            }
        }, weight, color)
    }
}

extension CGRect {
    init(center: CGPoint, radius: CGFloat) {
        self.init(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }
}

extension CGPoint {
    /// A point `distance` away, with 0 degrees at twelve o'clock and angles running clockwise.
    func stepped(_ distance: CGFloat, toward angle: Angle) -> CGPoint {
        CGPoint(x: x + distance * sin(angle.radians), y: y - distance * cos(angle.radians))
    }
}

// MARK: - Placeholder

extension ExplainerScene {
    /// A quiet stand-in until a case has its own drawing: its name beside a camera looking over a floor.
    static func placeholder(_ explainer: Explainer) -> ExplainerScene {
        ExplainerScene(seconds: 10, still: .phase(0.5)) { stage, phase in
            let horizon: CGFloat = 44, vanishing: CGFloat = 262
            let floor = stage.clipped(to: Path(CGRect(x: 148, y: 0, width: 196, height: 104)))
            for step in 0...5 {
                let depth = pow(Double(step) / 5, 2)
                let y = stage.snap(horizon + 60 * depth, .hair)
                floor.line(CGPoint(x: 148, y: y), CGPoint(x: 344, y: y), .hair, Ink.line.opacity(0.1 + 0.12 * depth))
            }
            for step in -6...6 {
                let x = CGFloat(step)
                floor.line(CGPoint(x: vanishing + x * 9, y: horizon), CGPoint(x: vanishing + x * 38, y: 104), .hair, Ink.line.opacity(0.16))
            }
            let sway = ExplainerEase.pingPong(phase)
            stage.frustum(at: CGPoint(x: 196 + 6 * sway, y: 40 - 4 * sway), aim: .degrees(16 + 6 * sway), length: 40, spread: 17)
            stage.label(explainer.title, at: CGPoint(x: ExplainerStage.margin, y: 60), style: .value, Ink.line)
        }
    }
}