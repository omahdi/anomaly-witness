import Foundation
import CoreGraphics
import UIKit
import simd

enum FloorPlanError: Error, LocalizedError {
    case unreadable
    case noWalls

    var errorDescription: String? {
        switch self {
        case .unreadable: "The room scan couldn't be read."
        case .noWalls: "This room scan has no walls to draw."
        }
    }
}

enum FloorPlanExporter {
    struct Plan: Equatable, Sendable {
        struct Segment: Equatable, Sendable { var a: SIMD2<Double>; var b: SIMD2<Double> }
        var walls: [Segment] = []
        var doors: [Segment] = []
        var windows: [Segment] = []
        var openings: [Segment] = []
        /// Furniture outlines, four corners each.
        var objects: [[SIMD2<Double>]] = []
        var areaM2: Double?
        var ceilingHeightM: Double?
        var isSlice = false
    }

    // MARK: - Room scan

    private static let extent = 10_000.0

    /// Seen from above: world X runs right and world Z runs down the page, so nothing is mirrored.
    static func plan(roomJSON url: URL) throws -> Plan {
        guard let root = SafeJSON.readDictionary(from: url) else { throw FloorPlanError.unreadable }
        let room = root["captured_room"] as? [String: Any] ?? root
        func surfaces(_ key: String) -> [Surface] { (room[key] as? [[String: Any]] ?? []).compactMap(Surface.init) }

        let walls = surfaces("walls")
        var plan = Plan()
        plan.walls = walls.map(\.segment).filter { $0.length > 0.01 }
        guard !plan.walls.isEmpty else { throw FloorPlanError.noWalls }
        plan.doors = surfaces("doors").map(\.segment)
        plan.windows = surfaces("windows").map(\.segment)
        plan.openings = surfaces("openings").map(\.segment)
        plan.objects = surfaces("objects").map(\.outline)

        let summary = root["summary"] as? [String: Any]
        func positive(_ key: String) -> Double? {
            (summary?[key] as? NSNumber)?.doubleValue.takeIfPositive
        }
        plan.areaM2 = positive("floor_area_m2").flatMap { $0 <= 4 * extent * extent ? $0 : nil }
        plan.ceilingHeightM = positive("ceiling_height_m").flatMap { $0 <= extent ? $0 : nil }
            ?? walls.map(\.height).max()?.takeIfPositive

        if let longest = plan.walls.max(by: { $0.length < $1.length }) {
            plan.rotate(by: -levelAngle(longest.b - longest.a))
        }
        return plan
    }

    private struct Surface {
        let center, right, forward: SIMD2<Double>
        let width, height, depth: Double

        init?(_ json: [String: Any]) {
            let extent = FloorPlanExporter.extent
            let size = Surface.numbers(json["dimensions"])
            let m = Surface.numbers(json["transform"])
            guard size.count >= 3, m.count == 16,
                  size.prefix(3).allSatisfy({ (0...extent).contains($0) }),
                  m.allSatisfy({ abs($0) <= extent }) else { return nil }
            (width, height, depth) = (size[0], size[1], size[2])
            right = Surface.unit(SIMD2(m[0], m[2]), fallback: SIMD2(1, 0))
            forward = Surface.unit(SIMD2(m[8], m[10]), fallback: SIMD2(-right.y, right.x))
            center = SIMD2(m[12], m[14])
            guard outline.allSatisfy({ abs($0.x) <= extent && abs($0.y) <= extent }) else { return nil }
        }

        var segment: Plan.Segment { .init(a: center - right * (width / 2), b: center + right * (width / 2)) }
        var outline: [SIMD2<Double>] {
            let r = right * (width / 2), f = forward * (depth / 2)
            return [center - r - f, center + r - f, center + r + f, center - r + f]
        }

        /// A flat list, or one list per matrix column.
        private static func numbers(_ any: Any?) -> [Double] {
            guard let list = any as? [Any] else { return [] }
            return list.flatMap { item -> [Double] in
                if let n = item as? NSNumber { return [n.doubleValue] }
                return (item as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.doubleValue }
            }
        }

        private static func unit(_ v: SIMD2<Double>, fallback: SIMD2<Double>) -> SIMD2<Double> {
            let length = simd_length(v)
            return length > 1e-6 ? v / length : fallback
        }
    }

    /// Angle of a direction, kept within a quarter turn so leveling never flips the plan over.
    private static func levelAngle(_ v: SIMD2<Double>) -> Double {
        var angle = atan2(v.y, v.x)
        if angle > .pi / 2 { angle -= .pi }
        if angle <= -.pi / 2 { angle += .pi }
        return angle
    }

    // MARK: - LiDAR slice

    private static func inBounds(_ v: SIMD3<Float>) -> Bool {
        abs(v.x) <= Float(extent) && abs(v.y) <= Float(extent) && abs(v.z) <= Float(extent)
    }

    /// Cuts the mesh with a level plane. Gives the outline and overall size, not measured walls.
    static func slice(_ mesh: MeshData, heightM: Double = 1.2) -> Plan? {
        let vertices = mesh.vertices
        guard let floor = floorHeight(mesh) else { return nil }
        // A hair off the round number, so vertices never sit exactly on the cut.
        let cut = floor + heightM + 1e-5

        var plan = Plan()
        plan.isSlice = true
        var seen: Set<[Int]> = []
        for t in 0..<mesh.triangleCount {
            let corners = (0..<3).compactMap { k -> SIMD3<Double>? in
                let i = Int(mesh.indices[t * 3 + k])
                guard i < vertices.count, inBounds(vertices[i]) else { return nil }
                return SIMD3<Double>(vertices[i])
            }
            guard corners.count == 3 else { continue }
            var ends: [SIMD2<Double>] = []
            for k in 0..<3 {
                let p = corners[k], q = corners[(k + 1) % 3]
                guard (p.y < cut) != (q.y < cut) else { continue }
                let hit = p + (q - p) * ((cut - p.y) / (q.y - p.y))
                ends.append(SIMD2(hit.x, hit.z))
            }
            guard ends.count == 2 else { continue }
            // Neighbouring triangles repeat the same edge; compare to the millimetre and keep one.
            let mm = ends.compactMap { p -> [Int]? in
                guard let x = Int(exactly: (p.x * 1000).rounded(.towardZero)),
                      let y = Int(exactly: (p.y * 1000).rounded(.towardZero)) else { return nil }
                return [x, y]
            }.sorted { $0.lexicographicallyPrecedes($1) }
            guard mm.count == 2, mm[0] != mm[1] else { continue }
            if seen.insert(mm[0] + mm[1]).inserted { plan.walls.append(.init(a: ends[0], b: ends[1])) }
        }
        guard !plan.walls.isEmpty else { return nil }

        // Rooms are mostly square corners, so find the angle that most of the cut length agrees on.
        var s = 0.0, c = 0.0
        for wall in plan.walls {
            let d = wall.b - wall.a
            let angle = atan2(d.y, d.x) * 4
            s += wall.length * sin(angle)
            c += wall.length * cos(angle)
        }
        plan.rotate(by: -atan2(s, c) / 4)
        return plan
    }

    /// The middle height of triangles classed as floor (2), or nearly the lowest point of the scan.
    private static func floorHeight(_ mesh: MeshData) -> Double? {
        var heights: [Float] = []
        if mesh.hasClasses {
            for t in 0..<mesh.triangleCount where mesh.faceClasses[t] == 2 {
                for k in 0..<3 {
                    let i = Int(mesh.indices[t * 3 + k])
                    if i < mesh.vertices.count, inBounds(mesh.vertices[i]) { heights.append(mesh.vertices[i].y) }
                }
            }
        }
        if !heights.isEmpty {
            heights.sort()
            return Double(heights[heights.count / 2])
        }
        heights = mesh.vertices.lazy.filter(inBounds).map(\.y).sorted()
        return heights.isEmpty ? nil : Double(heights[heights.count / 50])
    }

    // MARK: - Dimensions

    static func metric(_ metres: Double) -> String { String(format: "%.2f m", metres) }

    /// Feet and inches to the nearest 1/16, such as `8′ 8 7/16″`.
    static func imperial(_ metres: Double) -> String {
        guard metres.isFinite, let total = SafeNumber.int(max(0, metres) / 0.0254 * 16, in: SafeNumber.countRange) else { return "" }
        let feet = total / 192, inches = total % 192 / 16
        var top = total % 16, bottom = 16
        while top > 0, top % 2 == 0 { top /= 2; bottom /= 2 }
        let fraction = top > 0 ? "\(top)/\(bottom)" : ""
        let inchPart: String
        if fraction.isEmpty {
            inchPart = "\(inches)"
        } else if inches == 0, feet == 0 {
            inchPart = fraction
        } else {
            inchPart = "\(inches) \(fraction)"
        }
        return feet > 0 ? "\(feet)′ \(inchPart)″" : "\(inchPart)″"
    }

    // MARK: - Output

    static func svg(_ plan: Plan, title: String) -> Data {
        let page = layout(plan, title: title)
        let w = number(page.size.width), h = number(page.size.height)
        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg xmlns="http://www.w3.org/2000/svg" width="\(number(page.size.width / 72))in" height="\(number(page.size.height / 72))in" viewBox="0 0 \(w) \(h)" font-family="-apple-system, 'SF Pro Text', 'Helvetica Neue', Helvetica, Arial, sans-serif">
        <title>\(xml(title))</title>
        <rect width="\(w)" height="\(h)" fill="#FFFFFF"/>

        """
        for mark in page.marks {
            switch mark {
            case .path(let lines, let closed, let style):
                let d = lines.map { line in
                    "M" + line.map { "\(number($0.x)) \(number($0.y))" }.joined(separator: "L") + (closed ? "Z" : "")
                }.joined()
                var attributes = "fill=\"\(style.fill ?? "none")\""
                if let stroke = style.stroke {
                    attributes += " stroke=\"\(stroke)\" stroke-width=\"\(number(style.width))\" stroke-linecap=\"\(style.cap.svg)\" stroke-linejoin=\"\(style.cap == .round ? "round" : "miter")\""
                }
                if !style.dash.isEmpty { attributes += " stroke-dasharray=\"\(style.dash.map(number).joined(separator: " "))\"" }
                out += "<path d=\"\(d)\" \(attributes)/>\n"
            case .text(let text):
                var attributes = "x=\"\(number(text.at.x))\" y=\"\(number(text.at.y))\" font-size=\"\(number(text.size))\" fill=\"\(text.color)\" text-anchor=\"\(text.anchor.rawValue)\""
                if text.isBold { attributes += " font-weight=\"600\"" }
                if text.angle != 0 {
                    attributes += " transform=\"rotate(\(number(text.angle * 180 / .pi)) \(number(text.at.x)) \(number(text.at.y)))\""
                }
                out += "<text \(attributes)>\(xml(text.string))</text>\n"
            }
        }
        out += "</svg>\n"
        return Data(out.utf8)
    }

    static func pdf(_ plan: Plan, title: String) -> Data {
        let page = layout(plan, title: title)
        let format = UIGraphicsPDFRendererFormat()
        format.documentInfo = [kCGPDFContextTitle as String: title, kCGPDFContextCreator as String: "Witness"]
        return UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: page.size), format: format).pdfData { context in
            context.beginPage()
            let cg = context.cgContext
            for mark in page.marks {
                cg.saveGState()
                switch mark {
                case .path(let lines, let closed, let style):
                    for line in lines {
                        cg.addLines(between: line)
                        if closed { cg.closePath() }
                    }
                    if let fill = style.fill { cg.setFillColor(color(fill)) }
                    if let stroke = style.stroke {
                        cg.setStrokeColor(color(stroke))
                        cg.setLineWidth(style.width)
                        cg.setLineCap(style.cap.cg)
                        cg.setLineJoin(style.cap == .round ? .round : .miter)
                        cg.setLineDash(phase: 0, lengths: style.dash)
                    }
                    switch (style.fill, style.stroke) {
                    case (.some, .some): cg.drawPath(using: .fillStroke)
                    case (.some, .none): cg.fillPath()
                    default: cg.strokePath()
                    }
                case .text(let text):
                    let font = text.font
                    let string = NSAttributedString(string: text.string, attributes: [
                        .font: font, .foregroundColor: UIColor(cgColor: color(text.color)),
                    ])
                    let width = string.size().width
                    let shift: CGFloat = switch text.anchor {
                    case .start: 0
                    case .middle: -width / 2
                    case .end: -width
                    }
                    cg.translateBy(x: text.at.x, y: text.at.y)
                    cg.rotate(by: text.angle)
                    string.draw(at: CGPoint(x: shift, y: -font.ascender))
                }
                cg.restoreGState()
            }
        }
    }

    // MARK: - Page

    /// One drawing, painted the same way into SVG and PDF.
    private struct Page {
        enum Mark { case path([[CGPoint]], closed: Bool, Style), text(Label) }
        var size: CGSize
        var marks: [Mark] = []

        mutating func line(_ a: CGPoint, _ b: CGPoint, _ style: Style) { marks.append(.path([[a, b]], closed: false, style)) }
    }

    private struct Style {
        enum Cap { case butt, square, round
            var svg: String { switch self { case .butt: "butt"; case .square: "square"; case .round: "round" } }
            var cg: CGLineCap { switch self { case .butt: .butt; case .square: .square; case .round: .round } }
        }
        var stroke: String?
        var width: CGFloat = 1
        var fill: String?
        var cap: Cap = .butt
        var dash: [CGFloat] = []
    }

    private struct Label {
        enum Anchor: String { case start, middle, end }
        var string: String
        var at: CGPoint
        var size: CGFloat
        var color: String
        var isBold = false
        var anchor: Anchor = .start
        var angle: CGFloat = 0

        var font: UIFont { .systemFont(ofSize: size, weight: isBold ? .semibold : .regular) }
        var width: CGFloat { (string as NSString).size(withAttributes: [.font: font]).width }
    }

    private enum Ink {
        static let wall = "#2C2C2E"
        static let text = "#1C1C1E"
        static let quiet = "#6E6E73"
        static let hairline = "#AEAEB2"
        static let furniture = "#C7C7CC"
        static let furnitureFill = "#F5F5F7"
        static let paper = "#FFFFFF"
    }

    private static let margin: CGFloat = 40
    private static let pointsPerMetre = 72 / 0.0254
    private static let scales: [Double] = [5, 10, 15, 20, 25, 30, 40, 50, 60, 75, 100, 125, 150, 200, 250, 300, 400, 500, 750, 1000]

    private static func layout(_ plan: Plan, title: String) -> Page {
        let points = (plan.walls + plan.doors + plan.windows + plan.openings).flatMap { [$0.a, $0.b] } + plan.objects.flatMap { $0 }
        let low = points.reduce(SIMD2(repeating: Double.infinity)) { simd_min($0, $1) }
        let high = points.reduce(SIMD2(repeating: -Double.infinity)) { simd_max($0, $1) }
        let size = points.isEmpty ? SIMD2(1, 1) : simd_max(high - low, SIMD2(repeating: 0.1))
        let middle = points.isEmpty ? SIMD2<Double>.zero : (low + high) / 2

        // Room for the header, the footer and the dimensions around the walls.
        func drawingArea(_ page: CGSize) -> CGRect {
            CGRect(x: margin, y: margin + 48, width: page.width - margin * 2, height: page.height - margin * 2 - 48 - 62)
        }
        func fit(_ page: CGSize) -> Double {
            let area = drawingArea(page).insetBy(dx: 44, dy: 44)
            return min(area.width / size.x, area.height / size.y)
        }
        let portrait = CGSize(width: 612, height: 792), landscape = CGSize(width: 792, height: 612)
        let paper = fit(landscape) > fit(portrait) ? landscape : portrait
        let largest = fit(paper)
        let ratio = scales.first { pointsPerMetre / $0 <= largest } ?? (pointsPerMetre / largest).rounded(.up)
        let scale = pointsPerMetre / ratio
        let area = drawingArea(paper)
        func place(_ p: SIMD2<Double>) -> CGPoint {
            CGPoint(x: area.midX + (p.x - middle.x) * scale, y: area.midY + (p.y - middle.y) * scale)
        }

        var page = Page(size: paper)
        header(plan, title: title, size: size, on: &page)

        for outline in plan.objects {
            page.marks.append(.path([outline.map(place)], closed: true, Style(stroke: Ink.furniture, width: 0.75, fill: Ink.furnitureFill)))
        }

        if plan.isSlice {
            page.marks.append(.path(plan.walls.map { [place($0.a), place($0.b)] }, closed: false,
                                    Style(stroke: Ink.wall, width: 1.5, cap: .round)))
            overallDimensions(from: place(low), to: place(high), size: size, on: &page)
        } else {
            let thickness = min(8, max(3, 0.12 * scale))
            // Under the walls, so a dimension that ends at an inside corner never crosses them.
            wallDimensions(plan, place: place, thickness: thickness, on: &page)
            page.marks.append(.path(plan.walls.map { [place($0.a), place($0.b)] }, closed: false,
                                    Style(stroke: Ink.wall, width: thickness, cap: .square)))
            for opening in plan.openings { draw(.opening, place(opening.a), place(opening.b), thickness, on: &page) }
            for window in plan.windows { draw(.window, place(window.a), place(window.b), thickness, on: &page) }
            for door in plan.doors { draw(.door, place(door.a), place(door.b), thickness, on: &page) }
        }

        footer(scale: scale, ratio: ratio, on: &page)
        return page
    }

    private static func header(_ plan: Plan, title: String, size: SIMD2<Double>, on page: inout Page) {
        var name = title.isEmpty ? "Floor plan" : String(title.prefix(512))
        if plan.isSlice, !name.localizedCaseInsensitiveContains("LiDAR slice") { name += " · LiDAR slice" }
        var heading = Label(string: name, at: CGPoint(x: margin, y: margin + 14), size: 18, color: Ink.text, isBold: true)
        let room = page.size.width - margin * 2
        while heading.width > room, name.count > 4 {
            name = String(name.dropLast(2)).trimmingCharacters(in: .whitespaces)
            heading.string = name + "…"
        }
        page.marks.append(.text(heading))

        var facts: [String] = []
        if plan.isSlice {
            facts.append("Overall \(metric(size.x)) × \(metric(size.y))")
            facts.append("\(imperial(size.x)) × \(imperial(size.y))")
        } else {
            if let area = plan.areaM2 {
                facts.append(String(format: "Floor area %.1f m² (%.0f sq ft)", area, area * 10.763910417))
            }
            if let ceiling = plan.ceilingHeightM {
                facts.append("Ceiling \(metric(ceiling)) (\(imperial(ceiling)))")
            }
        }
        page.marks.append(.text(Label(string: facts.joined(separator: "   ·   "), at: CGPoint(x: margin, y: margin + 32), size: 10, color: Ink.quiet)))
    }

    private static func footer(scale: Double, ratio: Double, on page: inout Page) {
        let bottom = page.size.height - margin
        let right = page.size.width - margin
        page.line(CGPoint(x: margin, y: bottom - 16), CGPoint(x: right, y: bottom - 16), Style(stroke: Ink.hairline, width: 0.5))
        page.marks.append(.text(Label(string: "Scanned dimensions. Check on site before building.", at: CGPoint(x: margin, y: bottom - 2), size: 8.5, color: Ink.quiet)))
        page.marks.append(.text(Label(string: "Witness", at: CGPoint(x: right, y: bottom - 2), size: 8.5, color: Ink.quiet, anchor: .end)))

        let length = [0.5, 1, 2, 4, 10, 20, 40, 100].last { $0 * scale <= 170 } ?? 0.2
        let y = bottom - 38, half = length / 2 * scale
        let bar = CGRect(x: margin, y: y, width: half, height: 4)
        func corners(_ r: CGRect) -> [CGPoint] {
            [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        }
        page.marks.append(.path([corners(bar)], closed: true, Style(stroke: Ink.wall, width: 0.75, fill: Ink.wall)))
        page.marks.append(.path([corners(bar.offsetBy(dx: half, dy: 0))], closed: true, Style(stroke: Ink.wall, width: 0.75, fill: Ink.paper)))
        func plain(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%g", v) }
        for (offset, text) in [(0, "0"), (half, plain(length / 2)), (half * 2, "\(plain(length)) m")] {
            page.marks.append(.text(Label(string: text, at: CGPoint(x: margin + offset, y: y - 4), size: 8, color: Ink.quiet, anchor: offset == 0 ? .start : .middle)))
        }
        guard let ratio = SafeNumber.int(ratio, in: 1...1_000_000) else { return }
        page.marks.append(.text(Label(
            string: "1:\(ratio) printed at 100% on US Letter",
            at: CGPoint(x: right, y: y + 4), size: 8, color: Ink.quiet, anchor: .end
        )))
    }

    // MARK: - Walls and openings

    private enum Gap { case door, window, opening }

    /// Breaks the wall, then draws what fills it. Doors stay closed: a scan doesn't record which way they swing.
    private static func draw(_ gap: Gap, _ a: CGPoint, _ b: CGPoint, _ thickness: CGFloat, on page: inout Page) {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > 0.5 else { return }
        let n = CGPoint(x: -(b.y - a.y) / length, y: (b.x - a.x) / length)
        func moved(_ p: CGPoint, _ d: CGFloat) -> CGPoint { CGPoint(x: p.x + n.x * d, y: p.y + n.y * d) }
        page.line(a, b, Style(stroke: Ink.paper, width: thickness + 1.5))
        let face = thickness / 2
        switch gap {
        case .window:
            for side in [-face + 0.4, face - 0.4] { page.line(moved(a, side), moved(b, side), Style(stroke: Ink.wall, width: 0.8)) }
            for end in [a, b] { page.line(moved(end, -face), moved(end, face), Style(stroke: Ink.wall, width: 0.8)) }
        case .door:
            page.line(a, b, Style(stroke: Ink.wall, width: 0.8))
            for end in [a, b] { page.line(moved(end, -face - 2), moved(end, face + 2), Style(stroke: Ink.wall, width: 1.2)) }
        case .opening:
            for side in [-face, face] { page.line(moved(a, side), moved(b, side), Style(stroke: Ink.hairline, width: 0.6, dash: [3, 2.5])) }
        }
    }

    // MARK: - Dimension lines

    /// A box turned to follow a dimension line, used to keep labels off each other and off the walls.
    private struct Box {
        var center, axis: SIMD2<Double>
        var half: SIMD2<Double>

        func overlaps(_ other: Box) -> Bool {
            let d = other.center - center
            for axis in [axis, SIMD2(-axis.y, axis.x), other.axis, SIMD2(-other.axis.y, other.axis.x)] {
                if abs(simd_dot(d, axis)) > reach(axis) + other.reach(axis) { return false }
            }
            return true
        }
        private func reach(_ direction: SIMD2<Double>) -> Double {
            abs(simd_dot(axis, direction)) * half.x + abs(simd_dot(SIMD2(-axis.y, axis.x), direction)) * half.y
        }
    }

    private static let labelSize: CGFloat = 7.5

    private static func wallDimensions(_ plan: Plan, place: (SIMD2<Double>) -> CGPoint, thickness: CGFloat, on page: inout Page) {
        // Bound both sides of the placement checks. Stable sorting keeps scan order for ties.
        let walls = Array(plan.walls.sorted { $0.length > $1.length }.prefix(1_024))
        func box(_ a: CGPoint, _ b: CGPoint, half: Double, minLength: Double = 0) -> Box {
            let p = SIMD2(Double(a.x), Double(a.y)), q = SIMD2(Double(b.x), Double(b.y))
            let length = max(simd_distance(p, q), 1e-6)
            return Box(center: (p + q) / 2, axis: (q - p) / length, half: SIMD2(max(length, minLength) / 2, half))
        }
        let wallBoxes = walls.map { box(place($0.a), place($0.b), half: thickness / 2) }
        var taken: [Box] = []
        let bounds = CGRect(origin: .zero, size: page.size).insetBy(dx: 14, dy: 14)

        for wall in walls where wall.length >= 0.2 {
            let a = place(wall.a), b = place(wall.b)
            let direction = (wall.b - wall.a) / wall.length
            var normal = SIMD2(-direction.y, direction.x)
            if crossings(from: wall, toward: normal, in: walls) > crossings(from: wall, toward: -normal, in: walls) { normal = -normal }

            let texts = [metric(wall.length), imperial(wall.length)]
            let textWidth = Double(texts.map { Label(string: $0, at: .zero, size: labelSize, color: Ink.text).width }.max() ?? 0) + 6

            // Outside first, then farther out, then inside the room.
            var best: (offset: Double, cost: Double)?
            for (step, offset) in [22.0, 44, 66, -22, -44].enumerated() {
                let shift = normal * offset
                let p = CGPoint(x: a.x + shift.x, y: a.y + shift.y), q = CGPoint(x: b.x + shift.x, y: b.y + shift.y)
                let candidate = box(p, q, half: 10.5, minLength: textWidth)
                var cost = Double(step) * 0.1
                cost += Double(taken.filter(candidate.overlaps).count) * 4
                cost += Double(wallBoxes.filter(candidate.overlaps).count) * 3
                if !bounds.contains(p) || !bounds.contains(q) { cost += 10 }
                if best == nil || cost < best!.cost { best = (offset, cost) }
            }
            // Short pieces that fit nowhere would only cover something more useful.
            guard let best, best.cost < 3 || wall.length >= 1 else { continue }
            let shift = normal * best.offset
            let p = CGPoint(x: a.x + shift.x, y: a.y + shift.y), q = CGPoint(x: b.x + shift.x, y: b.y + shift.y)
            taken.append(box(p, q, half: 10.5, minLength: textWidth))
            dimension(from: a, to: b, lineFrom: p, lineTo: q, texts: texts, clearance: thickness / 2 + 2, on: &page)
        }
    }

    /// How many other walls lie in one direction. The outside of a room has the fewest.
    private static func crossings(from wall: Plan.Segment, toward normal: SIMD2<Double>, in walls: [Plan.Segment]) -> Int {
        let start = (wall.a + wall.b) / 2 + normal * 0.05
        return walls.filter { other in
            let e = other.b - other.a
            let denominator = normal.x * e.y - normal.y * e.x
            guard other != wall, abs(denominator) > 1e-9 else { return false }
            let d = other.a - start
            let along = (d.x * e.y - d.y * e.x) / denominator
            let across = (d.x * normal.y - d.y * normal.x) / denominator
            return along > 0 && across >= 0 && across <= 1
        }.count
    }

    private static func overallDimensions(from low: CGPoint, to high: CGPoint, size: SIMD2<Double>, on page: inout Page) {
        let bottomLeft = CGPoint(x: low.x, y: high.y), topRight = CGPoint(x: high.x, y: low.y)
        dimension(from: bottomLeft, to: high, lineFrom: CGPoint(x: low.x, y: high.y + 24), lineTo: CGPoint(x: high.x, y: high.y + 24),
                  texts: [metric(size.x), imperial(size.x)], clearance: 4, on: &page)
        dimension(from: topRight, to: high, lineFrom: CGPoint(x: high.x + 24, y: low.y), lineTo: CGPoint(x: high.x + 24, y: high.y),
                  texts: [metric(size.y), imperial(size.y)], clearance: 4, on: &page)
    }

    /// Extension lines, a dimension line with slashed ends, metres above it and feet and inches below.
    private static func dimension(
        from a: CGPoint, to b: CGPoint, lineFrom p: CGPoint, lineTo q: CGPoint,
        texts: [String], clearance: CGFloat, on page: inout Page
    ) {
        let style = Style(stroke: Ink.hairline, width: 0.5)
        let offset = hypot(p.x - a.x, p.y - a.y)
        let out = CGPoint(x: (p.x - a.x) / max(offset, 0.001), y: (p.y - a.y) / max(offset, 0.001))
        for (end, onLine) in [(a, p), (b, q)] {
            page.line(CGPoint(x: end.x + out.x * clearance, y: end.y + out.y * clearance),
                      CGPoint(x: onLine.x + out.x * 3, y: onLine.y + out.y * 3), style)
        }
        page.line(p, q, style)

        var angle = atan2(q.y - p.y, q.x - p.x)
        if angle >= .pi / 2 - 1e-6 { angle -= .pi }
        if angle < -.pi / 2 - 1e-6 { angle += .pi }
        for end in [p, q] {
            let slash = angle - .pi / 4
            let d = CGPoint(x: cos(slash) * 3, y: sin(slash) * 3)
            page.line(CGPoint(x: end.x - d.x, y: end.y - d.y), CGPoint(x: end.x + d.x, y: end.y + d.y), Style(stroke: Ink.quiet, width: 0.8))
        }
        let up = CGPoint(x: sin(angle), y: -cos(angle))
        let middle = CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2)
        for (text, rise) in zip(texts, [3, -(3 + labelSize * 0.74)]) {
            page.marks.append(.text(Label(
                string: text, at: CGPoint(x: middle.x + up.x * rise, y: middle.y + up.y * rise),
                size: labelSize, color: rise > 0 ? Ink.text : Ink.quiet, anchor: .middle, angle: angle
            )))
        }
    }

    // MARK: - Text and color

    private static func number(_ v: CGFloat) -> String {
        let s = String(format: "%.2f", Double(v))
        guard s.contains(".") else { return s }
        var trimmed = s[...]
        while trimmed.hasSuffix("0") { trimmed.removeLast() }
        if trimmed.hasSuffix(".") { trimmed.removeLast() }
        return trimmed == "-0" ? "0" : String(trimmed)
    }

    private static func xml(_ s: String) -> String { TimelineXML.escape(s) }

    private static func color(_ hex: String) -> CGColor {
        let v = Int(hex.dropFirst(), radix: 16) ?? 0
        return CGColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
    }
}

private extension FloorPlanExporter.Plan.Segment {
    var length: Double { simd_distance(a, b) }
}

private extension FloorPlanExporter.Plan {
    mutating func rotate(by angle: Double) {
        let c = cos(angle), s = sin(angle)
        func turn(_ p: SIMD2<Double>) -> SIMD2<Double> { SIMD2(p.x * c - p.y * s, p.x * s + p.y * c) }
        func turn(_ list: [Segment]) -> [Segment] { list.map { Segment(a: turn($0.a), b: turn($0.b)) } }
        walls = turn(walls)
        doors = turn(doors)
        windows = turn(windows)
        openings = turn(openings)
        objects = objects.map { $0.map(turn) }
    }
}

private extension Double {
    var takeIfPositive: Double? { isFinite && self > 0 ? self : nil }
}
