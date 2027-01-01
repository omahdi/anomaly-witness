import SwiftUI

/// "+" on the camera: every scan, light capture, measurement and on-set tool, one tap each.
/// Scans and light captures start straight away in the viewfinder.
struct AddSheet: View {
    let store: WitnessStore
    let router: WitnessRouter

    private struct Item: Identifiable {
        let id: String
        let title: String
        /// Only when the title doesn’t say what it is.
        var detail = ""
        let symbol: String
        /// Only when it matters.
        var value: String? = nil
        var isWarning = false
        /// Waits until this iPhone’s cameras are known.
        var isLoading = false
        let action: @MainActor () -> Void
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isLoading: Bool { !store.didDiscoverGear }

    /// Every scan keeps its place until it is known which ones this iPhone can do.
    private var scans: [ScanSubmode] { isLoading ? [.room, .lidar, .object, .face] : store.scanChoices }

    var body: some View {
        NavigationStack {
            List {
                if !scans.isEmpty {
                    Section {
                        ForEach(scans) { row(scan($0)) }
                    } header: {
                        HStack(spacing: 8) {
                            Text("Scan")
                            if isLoading {
                                ProgressView()
                                    .controlSize(.mini)
                                    .accessibilityLabel("Loading")
                            }
                        }
                    }
                }
                Section("Light") {
                    row(hdri)
                    row(cleanPlate)
                    row(chart)
                }
                Section("Measure") {
                    row(ruler)
                    row(calibration)
                    row(flicker)
                }
                Section("On set") {
                    row(slate)
                    row(acam)
                    row(markers)
                    row(scripts)
                    row(practicalLight)
                    row(guidedSet)
                    row(audio)
                }
            }
            .witnessSheetForm()
            .contentMargins(.top, 0, for: .scrollContent)
            .listSectionSpacing(.compact)
            .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isLoading)
            .navigationTitle("Add")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { router.openSettings() }
                        .accessibilityIdentifier("tools.settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { router.activeSheet = nil }
                        .accessibilityIdentifier("tools.close")
                }
            }
        }
        .tint(WT.ink)
    }

    private func row(_ item: Item) -> some View {
        Button {
            WT.hapticLight()
            item.action()
        } label: {
            HStack(spacing: 12) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .foregroundStyle(.primary)
                        if !item.detail.isEmpty {
                            Text(item.detail)
                                .font(.subheadline)
                                .foregroundStyle(Color.white.opacity(0.75))
                        }
                    }
                } icon: {
                    Image(systemName: item.symbol)
                        .foregroundStyle(.primary)
                }
                Spacer(minLength: 8)
                if let value = item.value {
                    Text(value)
                        .font(.subheadline)
                        .monospacedDigit()
                        .foregroundStyle(item.isWarning ? AnyShapeStyle(WT.warn) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
            .opacity(item.isLoading ? 0.4 : 1)
        }
        .listRowInsets(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(item.title)
        .accessibilityValue(item.isLoading ? "Loading" : item.value ?? "")
        .accessibilityHint(item.detail)
        .disabled(item.isLoading)
        .accessibilityIdentifier(item.id)
    }

    // MARK: - Scan

    private func scan(_ kind: ScanSubmode) -> Item {
        let (title, symbol) = switch kind {
        case .room: ("Room", "square.split.bottomrightquarter")
        case .lidar: ("3D Scan", "cube.transparent")
        case .object: ("Object", "shippingbox")
        case .face: ("Face", "face.dashed")
        }
        return Item(id: "tools.scan_\(kind.rawValue)", title: title, detail: kind.viewfinderLine, symbol: symbol, isLoading: isLoading) {
            begin(.scan(kind))
        }
    }

    // MARK: - Light

    private var hdri: Item {
        Item(
            id: "tools.hdri", title: ToolCapture.hdri.title, detail: "360° photo of the light around you",
            symbol: "sun.max"
        ) { begin(.hdri) }
    }

    private var cleanPlate: Item {
        Item(
            id: "tools.clean_plate", title: ToolCapture.cleanPlate.title, detail: "The shot with nobody in it",
            symbol: "photo"
        ) { begin(.cleanPlate) }
    }

    private var chart: Item {
        Item(
            id: "tools.chart", title: ToolCapture.chart.title, detail: "Also for chrome and gray balls",
            symbol: "swatchpalette"
        ) { begin(.chart) }
    }

    // MARK: - Measure

    private var ruler: Item {
        let count = store.survey.points.count
        let hasLiDAR = store.gear.laser || store.isSimulated
        return Item(
            id: "tools.ruler", title: "Ruler", detail: hasLiDAR || isLoading ? "" : "Less exact on this iPhone",
            symbol: "ruler", value: count == 0 ? nil : count == 1 ? "1 point" : "\(count) points", isLoading: isLoading
        ) {
            router.activeSheet = nil
            router.closeControls()
            store.backend?.setSurveyActive(true)
        }
    }

    private var calibration: Item {
        Item(
            id: "tools.calibration", title: "Lens Calibration", detail: "How each lens bends the picture",
            symbol: "camera.aperture", value: store.isCalibrating ? "Running" : nil
        ) { router.openSheet(.calibration) }
    }

    private var flicker: Item {
        let reading = store.flicker
        let flickers = reading.systemFlickerSignal || ["moderate", "severe"].contains(reading.severity)
        return Item(
            id: "tools.flicker", title: "Flicker Check",
            symbol: "lightbulb.led", value: flickers ? "Flicker found" : nil, isWarning: true
        ) { router.openSheet(.flicker) }
    }

    // MARK: - On set

    private var slate: Item {
        Item(
            id: "tools.slate", title: "Slate",
            symbol: "movieclapper",
            value: "\(store.slate.scene)\(store.slate.shot), take \(store.slate.take)"
        ) { router.openCover(.slate) }
    }

    private var acam: Item {
        let body = store.acam.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return Item(
            id: "tools.acam", title: "A-Cam Notes", detail: "Lens and settings of the main camera",
            symbol: "camera", value: body.isEmpty ? nil : body
        ) { router.openSheet(.acam) }
    }

    private var markers: Item {
        Item(
            id: "tools.markers", title: "Tracking Markers", detail: "Show on this screen",
            symbol: "plus.viewfinder"
        ) { router.openMarkers() }
    }

    private var scripts: Item {
        let count = store.scripts.filter { !$0.isArchived }.count
        let saved = count == 0 ? nil : count == 1 ? "1 script" : "\(count) scripts"
        return Item(
            id: "tools.scripts", title: "Scripts", detail: "Teleprompter",
            symbol: "text.alignleft", value: store.setup.script.on ? "On" : saved
        ) { router.openScripts() }
    }

    private var practicalLight: Item {
        Item(
            id: "tools.ride", title: "Practical Light", detail: "Light a face with this screen",
            symbol: "lightbulb.max", value: store.setup.elevator.on || store.isRideActive ? "On" : nil
        ) {
            // Leaves a button beside the shutter, so the light can also run during a take.
            store.updateSetup { $0.elevator.on = true }
            router.openCover(.ride)
        }
    }

    private var guidedSet: Item {
        let chosen = store.doItAll.steps.isEmpty ? DoItAllStep.allCases : store.doItAll.steps
        let steps = isLoading ? chosen : store.doItAll.availableSteps(for: store.gear)
        return Item(
            id: "tools.guided", title: ToolCapture.guidedSet.title,
            detail: steps.map(\.label).joined(separator: ", "),
            symbol: "list.bullet.clipboard", isLoading: isLoading
        ) { begin(.guidedSet) }
    }

    private var audio: Item {
        Item(
            id: "tools.audio", title: "Sound", detail: "Microphones and sound on its own",
            symbol: "waveform", value: store.audioRoute.isExternal ? store.audioRoute.inputName : nil
        ) { router.openSheet(.audio) }
    }

    /// The sheet closes and the job opens in the viewfinder.
    private func begin(_ job: ToolCapture) {
        router.activeSheet = nil
        router.closeControls()
        store.backend?.beginToolCapture(job)
    }
}
