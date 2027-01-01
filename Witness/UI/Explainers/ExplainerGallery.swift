#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// Explainer cards for simulator screenshots. `-screen gallery -tab explainers[:page]`, where page is
/// - nothing: every card in a mock settings sheet (`:2`, `:3` … start further down)
/// - `<case>`: one card at full width, then at 300 pt inside a row
/// - `<case>@<0...1>`: the same, frozen at that point of the loop
/// - `<case>@still`: the same, on its Reduce Motion frame
/// - `<case>@sheet`: six moments of the loop, top to bottom
/// - `kit`: the shared motifs
struct ExplainerGallery: View {
    let page: String?
    @Environment(\.displayScale) private var displayScale

    private var parts: [String] { (page ?? "").split(separator: "@").map { $0.lowercased() } }
    private var explainer: Explainer? {
        Explainer.allCases.first { $0.rawValue.lowercased() == parts.first }
    }

    var body: some View {
        if let explainer {
            single(explainer, moment: parts.count > 1 ? parts[1] : nil)
        } else if parts.first == "kit" {
            motifs
        } else {
            sheet(startingAt: ((parts.first.flatMap { Int($0) } ?? 1) - 1) * 3)
        }
    }

    // MARK: - All cards

    private func sheet(startingAt index: Int) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(Explainer.allCases) { explainer in
                        section(explainer)
                    }
                }
                .padding(16)
            }
            .onAppear {
                let all = Explainer.allCases
                if index > 0 { proxy.scrollTo(all[min(index, all.count - 1)].id, anchor: .top) }
            }
        }
        .background(WT.sheet)
    }

    private func section(_ explainer: Explainer) -> some View {
        WitnessSection {
            WitnessValueRow(title: explainer.title, value: "Auto")
            ExplainerCard(explainer)
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
        }
        .id(explainer.id)
    }

    // MARK: - Kit motifs

    /// The shared motifs that a card can be built from, each drawn once.
    private var motifs: some View {
        VStack(spacing: 6) {
            motif { stage in
                stage.phone(CGRect(x: 24, y: 14, width: 40, height: 84))
                stage.picture(CGRect(x: 92, y: 14, width: 100, height: 74)) { picture in
                    picture.fill(CGRect(x: 0, y: 0, width: 100, height: 74), Ink.tone(0.19))
                    picture.dots(CGRect(x: 0, y: 1, width: 100, height: 74), Ink.tone(0.46))
                    picture.person(base: CGPoint(x: 50, y: 74), height: 62)
                }
                stage.frustum(at: CGPoint(x: 226, y: 51), aim: .degrees(-12), length: 40, spread: 17)
                stage.ball(CGPoint(x: 316, y: 51), radius: 20)
            }
            motif { stage in
                for index in 0..<3 {
                    let area = stage.filmFrame(CGRect(x: 16 + CGFloat(index) * 72, y: 14, width: 72, height: 74))
                    stage.picture(area) { $0.fill(CGRect(x: 0, y: 0, width: 72, height: 74), Ink.tone(0.12 + 0.1 * Double(index))) }
                }
                stage.dial(CGPoint(x: 292, y: 51), radius: 34, open: .degrees(120))
            }
            motif { stage in
                stage.window(CGRect(x: 24, y: 20, width: 66, height: 40))
                stage.axes(CGRect(x: 124, y: 18, width: 84, height: 66))
                stage.plot(CGRect(x: 124, y: 18, width: 84, height: 66)) { $0 * $0 }
                stage.viewCone(from: CGPoint(x: 250, y: 51), to: CGPoint(x: 320, y: 14), CGPoint(x: 320, y: 88))
                stage.phoneEdge(center: CGPoint(x: 246, y: 51))
                stage.dot(CGPoint(x: 250, y: 51), radius: 2.75, Ink.camera)
                stage.fill(CGRect(x: 328, y: 14, width: 16, height: 37), Ink.warm)
                stage.fill(CGRect(x: 328, y: 51, width: 16, height: 37), Ink.cool)
                stage.label("Name", at: CGPoint(x: 24, y: ExplainerStage.labelY), Ink.line)
                stage.label("Quiet", at: CGPoint(x: 124, y: ExplainerStage.labelY))
                stage.label("1/48", at: CGPoint(x: 344, y: ExplainerStage.labelY), anchor: .trailing, style: .value, Ink.line)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WT.sheet)
    }

    private func motif(_ draw: @escaping (ExplainerStage) -> Void) -> some View {
        Canvas { context, size in draw(ExplainerStage(context: context, size: size, displayScale: displayScale)) }
            .aspectRatio(3, contentMode: .fit)
            .background(WT.canvas, in: RoundedRectangle(cornerRadius: WT.radiusSM, style: .continuous))
    }
    // MARK: - One card

    @ViewBuilder
    private func single(_ explainer: Explainer, moment: String?) -> some View {
        if moment == "sheet" {
            VStack(spacing: 6) {
                ForEach(0..<6) { step in
                    ExplainerCard(explainer, showsCaption: false, frozenAt: Double(step) / 6)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WT.sheet)
        } else {
            VStack(alignment: .leading, spacing: 36) {
                card(explainer, moment: moment)
                VStack(alignment: .leading, spacing: 0) {
                    WitnessValueRow(title: explainer.title, value: "Auto")
                    card(explainer, moment: moment)
                        .frame(width: 300)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 14)
                }
                .background(WT.row, in: RoundedRectangle(cornerRadius: WT.radiusMD, style: .continuous))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, 8)
            .background(WT.sheet)
        }
    }

    private func card(_ explainer: Explainer, moment: String?) -> ExplainerCard {
        switch moment {
        case nil: ExplainerCard(explainer)
        case "still": ExplainerCard(explainer, frozenAt: nil)
        case let value?: ExplainerCard(explainer, frozenAt: min(max(Double(value) ?? 0, 0), 1))
        }
    }
}
#endif