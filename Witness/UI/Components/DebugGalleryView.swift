#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// Shows one new view on its own so it can be screenshotted in the simulator.
/// Launch with `-screen gallery -tab <name>[:<arg>]`. Compiled out of Release.
struct DebugGalleryView: View {
    let name: String
    let store: WitnessStore
    let router: WitnessRouter

    private var key: String { name.split(separator: ":").first.map(String.init) ?? name }
    private var arg: String? {
        let parts = name.split(separator: ":", maxSplits: 1)
        return parts.count > 1 ? String(parts[1]) : nil
    }

    var body: some View {
        ZStack {
            WT.canvas.ignoresSafeArea()
            content
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var content: some View {
        switch key {
        case "explainers":
            ExplainerGallery(page: arg)
        case "prostrip", "looks", "controls":
            ControlsGallery(kind: key, arg: arg, store: store, router: router)
        case "camerastates":
            CameraStatesGallery(arg: arg)
        default:
            Text(name).foregroundStyle(WT.inkSecondary)
        }
    }
}

/// `camerastates` shows every card on one page. `camerastates:<state>[+open][+ax]` shows one of them,
/// or `lighter-one-camera`, `lighter-format` or `lighter-heat`.
private struct CameraStatesGallery: View {
    let words: [String]

    init(arg: String?) { words = arg?.split(separator: "+").map(String.init) ?? [] }

    private static let lighter = ["lighter-one-camera", "lighter-format", "lighter-heat"].compactMap(LighterSetup.sample)

    var body: some View {
        GeometryReader { proxy in
            let space = CGSize(width: proxy.size.width - 32, height: proxy.size.height - 32)
            Group {
                if let name = words.first {
                    Group {
                        if let setup = LighterSetup.sample(name) {
                            CameraStateCard(content: .init(setup), space: space) {}
                        } else if let state = CameraState.sample(name) {
                            sample(state, space: space)
                        } else {
                            Text(name).foregroundStyle(WT.inkSecondary)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(spacing: 18) {
                            ForEach(CameraState.samples, id: \.name) { state in
                                Text(state.name)
                                    .font(.caption)
                                    .foregroundStyle(WT.inkSecondary)
                                sample(state, space: space)
                            }
                            ForEach(Self.lighter, id: \.line) { setup in
                                CameraStateCard(content: .init(setup), space: space) {}
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                    }
                }
            }
        }
        .dynamicTypeSize(words.contains("ax") ? .accessibility5 : .large)
    }

    @ViewBuilder
    private func sample(_ state: CameraState, space: CGSize) -> some View {
        if let card = state.card {
            CameraStateCard(content: card, space: space, isExplained: words.contains("open")) {}
        } else {
            CameraWaitingView(state: state)
        }
    }
}
#endif