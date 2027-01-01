import SwiftUI

/// Controls: what the camera records, how the picture looks on screen, then exposure.
/// A sheet in portrait and a floating glass panel in landscape. Both hosts supply the glass.
struct ProDrawerView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter
    var isDockedSideInspector: Bool = false

    @State private var isPickingLook = false

    var body: some View {
        NavigationStack(path: $router.controlsPath) {
            ControlsPageView(store: store, isPickingLook: $isPickingLook)
                .navigationTitle("Controls")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { closeItem }
                .containerBackground(.clear, for: .navigation)
                .navigationDestination(for: ControlsPage.self) { page in
                    switch page {
                    case .pro:
                        ExposurePageView(store: store)
                            .navigationTitle("Exposure & Focus")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar { closeItem }
                            .containerBackground(.clear, for: .navigation)
                    }
                }
                .navigationDestination(isPresented: $isPickingLook) {
                    LookPickerView(store: store)
                        .navigationTitle("Look")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { closeItem }
                        .containerBackground(.clear, for: .navigation)
                }
        }
        .tint(WT.ink)
        .onChange(of: store.viewfinderMode) { _, mode in
            guard mode != .capture else { return }
            router.controlsPath = []
            isPickingLook = false
        }
        .accessibilityIdentifier("pro.drawer")
    }

    /// In landscape the panel is already glass, so the button drops its own.
    private var closeItem: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button("Close", systemImage: "xmark") { router.closeControls() }
                .accessibilityIdentifier("pro.close")
        }
        .sharedBackgroundVisibility(isDockedSideInspector ? .hidden : .automatic)
    }
}

#if DEBUG || targetEnvironment(simulator)
extension ProDrawerView {
    /// Opens with the look picker already pushed.
    init(store: WitnessStore, router: WitnessRouter, pickingLook: Bool) {
        self.init(store: store, router: router)
        _isPickingLook = State(initialValue: pickingLook)
    }
}
#endif

// MARK: - Controls

private struct ControlsPageView: View {
    let store: WitnessStore
    @Binding var isPickingLook: Bool

    @State private var isColorHelpOpen = false
    @State private var isNaming = false
    @State private var newName = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var light: Setup.Light { store.setup.light }
    private var isCapture: Bool { store.viewfinderMode == .capture }
    /// Previz films its own way. A row it overrides shows what it does, and the saved choice waits until it ends.
    private var isPreviz: Bool { store.filmsPreviz }
    /// Until this iPhone’s cameras are known, every row keeps its place and says nothing about them.
    private var isLoading: Bool { !store.didDiscoverGear }

    var body: some View {
        let lead = LeadFormat(store: store)

        Form {
            if isCapture {
                if !isPreviz, let clash = store.currentClash {
                    ClashSection(store: store, clash: clash)
                } else if store.hasActiveDepthStepDown, let line = store.lastDepthStepDown.toast {
                    Section { WarningLabel(line: line) }
                }
                formatSection(lead)
                if isLoading || !lead.colours.isEmpty { colorSection(lead) }
                lookSection
                camerasSection(lead)
                stabilizationSection(lead)
                monitorSection
                if store.gear.supportsStereoDepth { depthSection }
                exposureSection
                timerSection
                if !isLoading, store.hasProChanges || store.hasFocusChange { changesSection }
            } else {
                Section {
                    BrightnessRow(store: store)
                    FocusRow(store: store)
                    if light.focus == .fixed { FocusDistanceRow(store: store) }
                }
                Section { gridAndLevel }
            }
        }
        .witnessSheetForm()
        .contentMargins(.top, 8, for: .scrollContent)
        .listSectionSpacing(.compact)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.focus)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isCapture)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isLoading)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.hasProChanges)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.hasFocusChange)
        .onAppear { store.backend?.refreshLUTs() }
        .alert("Save these settings", isPresented: $isNaming) {
            TextField("Name", text: $newName)
                .accessibilityIdentifier("pro.preset_name")
            Button("Save", action: saveSettings)
                .disabled(trimmedName.isEmpty)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Find them later under Quality.")
        }
    }

    // MARK: Format

    private func formatSection(_ lead: LeadFormat) -> some View {
        Section {
            QualityRow(store: store)
            ChoiceRow(
                title: "Resolution", isLoading: isLoading,
                items: lead.sizes, current: [lead.camera.width, lead.camera.height], id: "pro.res"
            ) {
                Setup.Camera.size($0[0], $0[1])
            } onSelect: { size in
                lead.update(store, keep: .size) { $0.width = size[0]; $0.height = size[1] }
            }
            ChoiceRow(
                title: "Frame Rate", explainer: .frameRate, isLoading: isLoading,
                items: lead.rates, current: lead.camera.fps, id: "pro.fps"
            ) {
                "\(Setup.Camera.formatFPS($0)) fps"
            } onSelect: { fps in
                lead.update(store, keep: .rate) { $0.fps = fps }
            }
            ChoiceRow(
                title: "Codec",
                detail: isLoading || lead.codecs.count > 1 ? "HEVC saves space. ProRes edits and grades better." : nil,
                isLoading: isLoading,
                items: lead.codecs, current: lead.camera.codec, id: "pro.codec"
            ) {
                $0.name
            } onSelect: { codec in
                store.updateSetup { $0[keyPath: lead.path].codec = codec }
            }
        } header: {
            Text("Format")
        } footer: {
            Text(qualityFooter)
                .monospacedDigit()
        }
        .disabled(store.phase.isBusy)
    }

    private var qualityFooter: String {
        var lines: [String] = []
        if store.captureCameras == .both, store.activeCamera.fps > store.vfLeadCamera.fps { lines.append("Uses 4K 30 with two cameras.") }
        if let note = store.telemetry.activeFallbackNote, !note.isEmpty { lines.append(note) }
        if store.vfKnowsTimeLeft, let left = Self.timeLeft(store.telemetry.remainingSeconds) { lines.append(left) }
        return lines.joined(separator: "\n")
    }

    private static func timeLeft(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0, seconds < 1_000_000_000 else { return nil }
        let minutes = Int(seconds / 60)
        guard minutes > 0 else { return "Less than a minute left" }
        let hours = minutes / 60, rest = minutes % 60
        if hours == 0 { return "\(rest) min left" }
        return rest == 0 ? "\(hours) hr left" : "\(hours) hr \(rest) min left"
    }

    // MARK: Color & Look

    private func colorSection(_ lead: LeadFormat) -> some View {
        let colours: [Setup.Colour] = isLoading ? [.normal, .hlg, .log, .log2] : lead.colours
        return Section {
            if isColorHelpOpen {
                ExplainerCard(.logAndLooks)
                    .padding(.vertical, 4)
            }
            ForEach(colours, id: \.self) { colour in
                let isOn = !isLoading && lead.camera.colour == colour
                Button {
                    guard !isOn else { return }
                    WT.hapticSelect()
                    lead.update(store, keep: .colour) { $0.colour = colour }
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(colour.pickerName)
                                .loadingBars(isLoading)
                            Text(colour.pickerLine)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .loadingBars(isLoading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .opacity(isOn ? 1 : 0)
                            .accessibilityHidden(true)
                    }
                    .contentShape(.rect)
                }
                .foregroundStyle(.primary)
                .accessibilityAddTraits(isOn ? .isSelected : [])
                .accessibilityIdentifier("pro.color.\(colour.rawValue)")
                .accessibilityHidden(isLoading)
                .overlay {
                    if isLoading, colour == colours.first {
                        Color.clear.accessibilityElement().accessibilityLabel("Color, loading")
                    }
                }
            }
            .disabled(store.phase.isBusy || isLoading)
        } header: {
            ExplainedHeader(title: "Color", explainer: .logAndLooks, isOpen: $isColorHelpOpen)
        }
    }

    private var lookSection: some View {
        Section {
            Button { isPickingLook = true } label: {
                HStack(spacing: 12) {
                    Text("Look")
                    Spacer(minLength: 0)
                    Text(store.monitorLook?.name ?? store.setup.screen.look.label)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let look = store.monitorLook {
                        LookSwatch(look: look, space: store.telemetry.activeColor)
                            .frame(width: 46, height: 28)
                    }
                    Image(systemName: "chevron.forward")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(.rect)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("pro.look")
        } footer: {
            Text("A look changes this screen only. The recording stays clean.")
        }
    }

    // MARK: Cameras & Stabilization

    @ViewBuilder
    private func camerasSection(_ lead: LeadFormat) -> some View {
        // While loading, the switches show the saved choice.
        let canTrack = lead.canTrack || (isLoading && !store.setup.beside && !store.isFront)
        let isTracking = lead.isTracking || (isLoading && store.effectiveSetup().live)
        if isLoading || store.gear.supportsMultiCam || canTrack {
            Section("Cameras") {
                if isLoading || store.gear.supportsMultiCam {
                    ExplainedRow(
                        title: "Record Both Cameras",
                        detail: isPreviz ? "Previz films the back camera only" : nil,
                        explainer: .bothCameras
                    ) {
                        Toggle("Record Both Cameras", isOn: Binding(
                            get: { store.recordsBothCameras && !isPreviz },
                            set: { store.backend?.setRecordBothCameras($0) }
                        ))
                        .witnessSwitch()
                        .disabled(isPreviz)
                        .accessibilityIdentifier("pro.both_cameras")
                    }
                }
                if canTrack {
                    ExplainedRow(
                        title: "Live ARKit Path",
                        detail: isPreviz ? "Always on in Previz" : isTracking ? nil : "Back 1× only, one camera",
                        explainer: .tracking
                    ) {
                        Toggle("Live ARKit Path", isOn: Binding(get: { isTracking }, set: setTracking))
                            .witnessSwitch()
                            .disabled(isPreviz)
                            .accessibilityIdentifier("pro.live_arkit")
                    }
                }
            }
            .disabled(store.phase.isBusy || isLoading)
        }
    }

    /// ARKit runs alone on the main lens, in the few formats the iPhone can track.
    private func setTracking(_ on: Bool) {
        if on, store.recordsBothCameras {
            store.backend?.setRecordBothCameras(false)
            guard !store.recordsBothCameras else { return }
        }
        store.updateSetup { setup in
            setup.live = on
            if on {
                setup.back.lens = "wide"
                setup.back = Gear.nearest(store.gear.live, setup.back)
            }
        }
    }

    private func stabilizationSection(_ lead: LeadFormat) -> some View {
        Section {
            ChoiceRow(
                title: "Stabilization",
                detail: isPreviz ? "Always off in Previz"
                    : isLoading || lead.stabilisations.count > 1 ? "Best kept off for 3D tracking" : "Not available in this format",
                explainer: .stabilization, isLoading: isLoading,
                items: lead.stabilisations, current: lead.camera.stabilisation, id: "pro.stabilization"
            ) {
                WT.stabilizationLabel($0)
            } onSelect: { mode in
                lead.update(store, keep: .nothing) { $0.stabilisation = mode }
            }
        }
        .disabled(store.phase.isBusy)
    }

    // MARK: Monitor

    private var monitorSection: some View {
        Section {
            ExplainedRow(title: "Focus Peaking", detail: "Outlines what is sharp", explainer: .focus) {
                Toggle("Focus Peaking", isOn: store.screenBinding(\.sharp))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.peaking")
            }
            ExplainedRow(title: "Zebras", detail: "Stripes on areas about to lose detail") {
                Toggle("Zebras", isOn: store.screenBinding(\.burnt))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.zebras")
            }
            ExplainedRow(title: "False Color", detail: "Paints brightness levels as colors") {
                Toggle("False Color", isOn: store.screenBinding(\.falseColor))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.false_color")
            }
            ExplainedRow(title: "Scopes", detail: "Graphs brightness across the picture") {
                Toggle("Scopes", isOn: scopesBinding)
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.scope")
            }
            Picker("Frame Guide", selection: store.screenBinding(\.frame)) {
                ForEach(Setup.Screen.Frame.allCases, id: \.self) { Text($0 == .none ? "None" : $0.rawValue).tag($0) }
            }
            .tint(.secondary)
            .accessibilityIdentifier("pro.guide")
            gridAndLevel
        } header: {
            Text("Monitor")
        } footer: {
            Text("These only affect the preview.")
        }
    }

    @ViewBuilder private var gridAndLevel: some View {
        Toggle("Grid", isOn: store.screenBinding(\.grid))
            .witnessSwitch()
            .accessibilityIdentifier("pro.grid")
        Toggle("Level", isOn: store.screenBinding(\.level))
            .witnessSwitch()
            .accessibilityIdentifier("pro.level")
    }

    private var scopesBinding: Binding<Bool> {
        Binding(
            get: { store.setup.screen.scope != .off },
            set: { on in
                store.updateSetup { setup in
                    if !on {
                        setup.screen.scope = .off
                    } else if setup.screen.scope == .off {
                        setup.screen.scope = .waveform
                    }
                }
            }
        )
    }

    // MARK: Depth

    private var depthSection: some View {
        Section {
            ExplainedRow(
                title: "Rear Depth from Two Cameras",
                detail: isPreviz ? "Always off in Previz"
                    : "Shows what is nearer and farther, not exact distances. May turn off manual exposure."
            ) {
                Toggle("Rear Depth from Two Cameras", isOn: Binding(
                    get: { store.setup.stereoDepth && !isPreviz },
                    set: { on in store.updateSetup { $0.stereoDepth = on } }
                ))
                .witnessSwitch()
                .disabled(isPreviz)
                .accessibilityIdentifier("pro.stereo_depth")
            }
        } header: {
            Text("Depth")
        }
        .disabled(store.phase.isBusy)
    }

    // MARK: Exposure

    private var exposureSection: some View {
        Section("Exposure") {
            ExplainedRow(title: "Lock for VFX", detail: store.vfxLock.detail, explainer: .vfxLock) {
                Toggle("Lock for VFX", isOn: Binding(
                    get: { store.vfxLock.isOn },
                    set: { store.backend?.setVFXLock($0) }
                ))
                .witnessSwitch()
                .disabled(store.vfxLock.isHeldByHand)
                .accessibilityIdentifier("controls.vfx_lock")
            }
            BrightnessRow(store: store)
            NavigationLink(value: ControlsPage.pro) {
                LabeledContent("Exposure & Focus", value: isManual ? "Manual" : "Auto")
            }
            .accessibilityIdentifier("controls.pro")
        }
    }

    private var isManual: Bool {
        !store.isShutterAuto || light.way == .hand || light.focus == .fixed || light.whiteByHand || light.aperture > 0
    }

    private var timerSection: some View {
        Section {
            Picker("Timer", selection: store.screenBinding(\.countdown)) {
                Text("Off").tag(0)
                ForEach([3, 5, 10], id: \.self) { Text("\($0) seconds").tag($0) }
            }
            .tint(.secondary)
            .accessibilityIdentifier("pro.countdown")
        }
    }

    // MARK: Save & Reset

    private var trimmedName: String { newName.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var changesSection: some View {
        Section {
            if store.hasProChanges {
                Button("Save These Settings…") {
                    newName = store.ways.now.own ? store.ways.now.name : ""
                    isNaming = true
                }
                .accessibilityIdentifier("pro.changed.save")
            }
            Button("Reset") {
                WT.hapticLight()
                store.resetProChanges()
            }
            .disabled(store.phase.isBusy)
            .accessibilityIdentifier("pro.changed.reset")
        }
    }

    private func saveSettings() {
        let name = trimmedName
        guard !name.isEmpty else { return }
        if store.ways.now.own, name == store.ways.now.name {
            store.ways.settle()
        } else {
            store.ways.keep(as: name)
        }
        WT.hapticNotify(.success)
        store.showToast("Saved “\(name)”")
    }
}

private extension Setup.Colour {
    var pickerName: String {
        switch self {
        case .normal: "Rec.709"
        case .hlg: "HDR"
        case .log: "Apple Log"
        case .log2: "Apple Log 2"
        }
    }

    /// When to pick it.
    var pickerLine: String {
        switch self {
        case .normal: "Standard color, ready to share with no grading"
        case .hlg: "Brighter highlights on HDR screens (HLG)"
        case .log: "A flat picture that keeps more highlight and shadow for grading"
        case .log2: "Apple Log with room for more vivid colors"
        }
    }
}

/// The shared Quality menu, plus the person's own saved settings once they have some.
private struct QualityRow: View {
    let store: WitnessStore

    private var saved: [Way] { store.ways.all.filter(\.own) }

    /// The quality that waits because Previz cannot film it, and what films instead.
    private var previz: (waiting: String, filming: String)? {
        guard store.filmsPreviz, let chosen = store.videoQuality else { return nil }
        let film = PrevizState.trackedSetup(store.setup, gear: store.gear)
        let quality = VideoQualityPreset.matching(film, gear: store.gear)
        return quality == chosen ? nil : (chosen.label, quality?.label ?? "Custom")
    }

    private var title: String {
        let now = store.ways.now
        if now.own, !store.hasProChanges { return now.name }
        return store.videoQuality?.label ?? "Custom"
    }

    var body: some View {
        let isLoading = !store.didDiscoverGear
        if !isLoading, let previz {
            ExplainedRow(title: "Quality", detail: "Previz can’t film \(previz.waiting)") {
                Text(previz.filming)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Quality, \(previz.filming)")
            }
        } else {
            // One row from the start, so its name stays put while the value arrives.
            Menu {
                // Empty until the cameras are known, so no preset is ever matched to an unknown iPhone.
                if !isLoading {
                    Section {
                        ForEach(VideoQualityPreset.allCases) { preset in
                            Button {
                                store.selectVideoQuality(preset)
                            } label: {
                                if title == preset.label { Image(systemName: "checkmark") }
                                Text(preset.label)
                                Text(preset.detail(tracked: !store.setup.beside))
                            }
                        }
                    }
                    if !saved.isEmpty {
                        Section("Saved") {
                            ForEach(saved) { way in
                                Button {
                                    open(way)
                                } label: {
                                    if way.id == store.ways.chosen, !store.hasProChanges { Image(systemName: "checkmark") }
                                    Text(way.name)
                                }
                            }
                        }
                        Menu("Delete Saved Settings", systemImage: "trash") {
                            ForEach(saved) { way in
                                Button(way.name, role: .destructive) { delete(way) }
                            }
                        }
                    }
                }
            } label: {
                LabeledContent("Quality") {
                    if isLoading {
                        LoadingValue(title: "Quality")
                    } else {
                        HStack(spacing: 4) {
                            Text(title).lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.footnote)
                        }
                    }
                }
            }
            .foregroundStyle(.primary)
            // The system's own style would dim the name while disabled.
            .menuStyle(.button)
            .buttonStyle(WitnessPressStyle(pressedScale: 1))
            .disabled(isLoading)
            .accessibilityLabel("Quality, \(isLoading ? "loading" : title)")
        }
    }

    /// Always opens the settings as they were saved, dropping later edits.
    private func open(_ way: Way) {
        guard move(to: way.id), store.hasProChanges else { return }
        store.resetProChanges()
    }

    private func delete(_ way: Way) {
        if way.id == store.ways.chosen, !move(to: store.setupMode.wayID) { return }
        store.ways.remove(way.id)
    }

    /// Storage, script, and everyday screen choices belong to the person, so they come along.
    private func move(to id: String) -> Bool {
        guard id != store.ways.chosen else { return true }
        let old = store.setup
        store.backend?.selectWay(id)
        guard id == store.ways.chosen else { return false }
        store.updateSetup { $0.adoptPreferences(from: old) }
        return true
    }
}

extension WitnessStore {
    /// True when Controls opens with a warning at the top: a settings clash, or depth the cameras had to drop.
    /// A clash is between settings Previz does not film with, so it waits until Previz ends.
    var controlsNeedAttention: Bool { (!filmsPreviz && currentClash != nil) || hasActiveDepthStepDown }
}

private struct WarningLabel: View {
    let line: String

    var body: some View {
        Label {
            Text(line)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(WT.warn)
        }
    }
}

private struct ClashSection: View {
    let store: WitnessStore
    let clash: Gear.Clash

    var body: some View {
        Section {
            WarningLabel(line: clash.line)
            ForEach(clash.ways) { fix in
                Button(fix.title) { apply(fix) }
                    .fontWeight(.medium)
            }
        }
        .disabled(store.phase.isBusy)
        .accessibilityIdentifier("pro.clash")
    }

    private func apply(_ fix: Gear.Clash.Fix) {
        guard !store.phase.isBusy else { return }
        let second = fix.setup.second(front: store.isFront)
        if store.recordsBothCameras, !fix.setup[keyPath: second].on {
            store.backend?.setRecordBothCameras(false)
            guard !store.recordsBothCameras else { return }
        }
        // Fixes start from what two cameras can run: no ARKit path, and a smaller front picture beside the back.
        // Keep the person's own choices for both.
        let now = store.setup
        store.setup = fix.setup.with {
            $0.live = now.live
            if !$0.beside, !store.isFront { $0.face = now.face }
        }
        WT.hapticLight()
    }
}

// MARK: - Exposure & Focus

/// Every manual value as a plain row: the same settings as the Pro strip, at any text size.
private struct ExposurePageView: View {
    let store: WitnessStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var light: Setup.Light { store.setup.light }
    private var isLoading: Bool { !store.didDiscoverGear }

    // Turning a value to manual copies the live one, so that waits for a reading. Going back to auto never does.
    var body: some View {
        let lead = LeadFormat(store: store)

        Form {
            Section {
                ExplainedRow(title: "Manual Exposure") {
                    Toggle("Manual Exposure", isOn: Binding(
                        get: { light.way == .hand },
                        set: { setManualExposure($0, lead: lead) }
                    ))
                    .witnessSwitch()
                    .accessibilityIdentifier("pro.manual_exposure")
                    .easesEnabled(store.hasReading || light.way == .hand)
                }

                // A shutter picked on the strip can hold while ISO stays on auto.
                if light.way == .hand || !store.isShutterAuto { shutterRow(lead) }
                if light.way == .hand { isoRow(lead) }
                apertureRow(lead)
            }

            Section {
                SegmentRow(title: "White Balance", explainer: .whiteBalance, id: "pro.wb_manual", canHold: store.hasReading, selection: Binding(
                    get: { light.whiteByHand },
                    set: { store.setWhiteBalanceAuto(!$0) }
                ))

                if light.whiteByHand {
                    SliderRow(
                        title: "Temperature",
                        valueText: "\(Int(light.kelvin.rounded())) K",
                        value: Binding(
                            get: { light.kelvin },
                            set: { store.setWhiteBalance(kelvin: ($0 / 50).rounded() * 50) }
                        ),
                        range: WitnessStore.kelvinRange,
                        id: "pro.kelvin"
                    )
                    SliderRow(
                        title: "Tint",
                        valueText: ProText.signed(light.tint),
                        value: Binding(
                            get: { light.tint },
                            set: { store.setWhiteBalance(tint: $0.rounded()) }
                        ),
                        range: WitnessStore.tintRange,
                        neutral: 0,
                        id: "pro.tint"
                    )
                }
            }

            Section {
                FocusRow(store: store)
                if light.focus == .fixed { FocusDistanceRow(store: store) }
            }
        }
        .witnessSheetForm()
        .contentMargins(.top, 8, for: .scrollContent)
        .listSectionSpacing(.compact)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.way)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.whiteByHand)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: isLoading)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: light.focus)
    }

    /// On copies the live shutter and ISO in the same change, so the picture does not jump.
    private func setManualExposure(_ on: Bool, lead: LeadFormat) {
        guard !on else { return store.setISOAuto(false, lead: lead) }
        let made = store.ways.now.made.light
        store.updateSetup { setup in
            setup.light.way = made.way == .hand ? .follow : made.way
            setup.light.degrees = made.degrees
            setup.light.speed = made.speed
            setup.light.iso = made.iso
            setup.light.aperture = made.aperture
        }
    }

    private func shutterRow(_ lead: LeadFormat) -> some View {
        let current = store.shutterChoice
        var angle: Double?, speed: Double?
        switch current {
        case .angle(let degrees): angle = degrees
        case .speed(let denominator): speed = denominator
        }
        return ExplainedRow(title: "Shutter", explainer: .shutter) {
            if isLoading {
                LoadingValue(title: "Shutter")
            } else {
                Picker("Shutter", selection: Binding(get: { current }, set: { store.setShutter($0, lead: lead) })) {
                    Section("Angle") {
                        ForEach(ProScale.shutterAngle(lead, current: angle).stops, id: \.value) { stop in
                            Text(angleLabel(stop.value, fps: lead.fps)).tag(ShutterChoice.angle(stop.value))
                        }
                    }
                    Section("Speed") {
                        ForEach(ProScale.shutterSpeed(lead, current: speed).stops, id: \.value) { stop in
                            Text(stop.label ?? "").tag(ShutterChoice.speed(stop.value))
                        }
                    }
                }
                .monospacedDigit()
                .disabled(!store.hasReading && (light.way == .held || store.irisHoldsExposure))
                .accessibilityIdentifier("pro.shutter")
            }
        }
    }

    /// "180° · 1/60", using the speed the camera really runs.
    private func angleLabel(_ degrees: Double, fps: Double) -> String {
        var trial = light
        trial.degrees = degrees
        trial.speed = 0
        return "\(ProText.angle(degrees)) · \(ProText.speed(trial.seconds(fps)))"
    }

    private func isoRow(_ lead: LeadFormat) -> some View {
        let low = lead.isoRange.lowerBound, high = lead.isoRange.upperBound
        let current = min(max(light.iso.isFinite ? light.iso : low, low), high)
        return SliderRow(
            title: "ISO",
            explainer: .iso,
            valueText: isLoading ? "—" : "\(Int(current.rounded()))",
            spokenValue: isLoading ? "Loading" : nil,
            // Stops, not numbers, so the slider feels even from end to end.
            value: Binding(
                get: { isLoading ? log2(low) : log2(current) },
                set: { next in
                    let raw = pow(2, next)
                    let step: Double = raw < 100 ? 5 : 25
                    let snapped = raw - low <= step / 2 ? low
                        : high - raw <= step / 2 ? high
                        : (raw / step).rounded() * step
                    store.setISO(snapped, lead: lead)
                }
            ),
            range: log2(low)...log2(high),
            id: "pro.iso"
        )
        .disabled(isLoading)
        .sliderThumbVisibility(isLoading ? .hidden : .automatic)
    }

    private func apertureRow(_ lead: LeadFormat) -> some View {
        let isFixed = lead.apertures.count < 2
        // Most lenses are fixed and say so, so that line keeps its room.
        let waiting: String? = light.aperture > 0 ? nil : " "
        return ExplainedRow(
            title: "Aperture",
            detail: isLoading ? waiting : !isFixed ? nil : lead.isIrisHeldByLiDAR ? "Fixed on the LiDAR camera" : "Fixed on this lens",
            explainer: .aperture
        ) {
            if isLoading {
                LoadingValue(title: "Aperture")
            } else if isFixed {
                Text(String(format: "ƒ/%.1f", lead.defaultAperture))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                Picker("Aperture", selection: Binding(
                    get: { light.aperture },
                    set: { store.setIris($0, lead: lead) }
                )) {
                    Text("Auto").tag(0.0)
                    ForEach(ProScale.iris(lead, current: light.aperture).stops, id: \.value) { stop in
                        Text("ƒ/\(stop.label ?? "")").tag(stop.value)
                    }
                }
                .monospacedDigit()
                .disabled(!store.hasReading && store.irisHoldsExposure)
                .accessibilityIdentifier("pro.aperture")
            }
        }
    }
}

/// ISO and shutter set the brightness by hand, so the camera ignores this slider then.
private struct BrightnessRow: View {
    let store: WitnessStore

    var body: some View {
        let light = store.setup.light
        let isByHand = light.way == .hand
        SliderRow(
            title: "Brightness",
            valueText: isByHand ? "Set by ISO and shutter" : Self.signed(light.evBias),
            value: Binding(
                get: { min(max(light.evBias, -2), 2) },
                set: { next in
                    let rounded = (next * 10).rounded() / 10
                    guard rounded != light.evBias else { return }
                    store.backend?.setEVBias(rounded)
                }
            ),
            range: -2...2,
            neutral: 0,
            id: "pro.ev"
        )
        .disabled(isByHand)
    }

    private static func signed(_ value: Double) -> String {
        guard value.isFinite, abs(value) >= 0.05 else { return "0.0" }
        return String(format: "%+.1f", value)
    }
}

private struct FocusRow: View {
    let store: WitnessStore

    var body: some View {
        SegmentRow(title: "Focus", explainer: .focus, id: "pro.focus", canHold: store.hasReading, selection: Binding(
            get: { store.setup.light.focus == .fixed },
            set: { store.setFocusAuto(!$0) }
        ))
    }
}

private struct FocusDistanceRow: View {
    let store: WitnessStore

    var body: some View {
        Slider(value: Binding(get: { store.setup.light.distance }, set: { store.setFocus($0) }), in: 0...1) {
            Text("Focus distance")
        } minimumValueLabel: {
            Text("Near").font(.footnote).foregroundStyle(.secondary)
        } maximumValueLabel: {
            Text("Far").font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityIdentifier("pro.focus_pos")
    }
}

// MARK: - Changes made in Controls

private extension WitnessStore {
    func screenBinding<Value>(_ path: WritableKeyPath<Setup.Screen, Value>) -> Binding<Value> {
        Binding(
            get: { self.setup.screen[keyPath: path] },
            set: { next in self.updateSetup { $0.screen[keyPath: path] = next } }
        )
    }

    /// The current setup with only the rows that Reset covers put back. Cameras, lenses, sound, files,
    /// and everyday screen choices stay as they are.
    private var proBaseline: Setup {
        let made = ways.now.made
        var next = setup
        next.light.way = made.light.way
        next.light.degrees = made.light.degrees
        next.light.speed = made.light.speed
        next.light.iso = made.light.iso
        next.light.aperture = made.light.aperture
        next.light.whiteByHand = made.light.whiteByHand
        next.light.kelvin = made.light.kelvin
        next.light.tint = made.light.tint
        next.light.focus = made.light.focus
        next.light.distance = made.light.distance
        next.live = made.live
        next.lidar = made.lidar
        next.depth = made.depth
        next.stereoDepth = made.stereoDepth
        for path in [\Setup.face, \Setup.back, \Setup.room] as [WritableKeyPath<Setup, Setup.Camera>] {
            next[keyPath: path].width = made[keyPath: path].width
            next[keyPath: path].height = made[keyPath: path].height
            next[keyPath: path].fps = made[keyPath: path].fps
            next[keyPath: path].colour = made[keyPath: path].colour
            next[keyPath: path].codec = made[keyPath: path].codec
            next[keyPath: path].stabilisation = made[keyPath: path].stabilisation
        }
        next = fittingFormats(next)
        next.screen.look = made.screen.look
        next.screen.customLUT = made.screen.customLUT
        next.screen.falseColor = made.screen.falseColor
        next.screen.burnt = made.screen.burnt
        next.screen.sharp = made.screen.sharp
        next.screen.frame = made.screen.frame
        return next
    }

    /// Moves each camera to a format this iPhone has, so an unsupported default never reads as a change.
    private func fittingFormats(_ setup: Setup) -> Setup {
        var next = setup
        for path in [\Setup.face, \Setup.back, \Setup.room] as [WritableKeyPath<Setup, Setup.Camera>] {
            let formats = gear.formats(next, path)
            if !formats.isEmpty { next[keyPath: path] = Gear.nearest(formats, next[keyPath: path]) }
        }
        return next
    }

    /// Focus changes from shot to shot, so on its own it is nothing to save.
    var hasProChanges: Bool {
        var baseline = proBaseline
        baseline.light.focus = setup.light.focus
        baseline.light.distance = setup.light.distance
        // A LUT that is loaded but not in use changes nothing.
        if setup.screen.look != .customLUT { baseline.screen.customLUT = setup.screen.customLUT }
        return baseline != fittingFormats(setup)
    }

    /// Reset puts focus back as well, even when nothing else changed.
    var hasFocusChange: Bool {
        let light = setup.light, made = ways.now.made.light
        return light.focus != made.focus || (light.focus == .fixed && light.distance != made.distance)
    }

    func resetProChanges() {
        guard !phase.isBusy else { return }
        let next = proBaseline
        if next.screen.look == .customLUT, next.screen.customLUT != setup.screen.customLUT {
            backend?.selectLUT(filename: next.screen.customLUT)
        }
        setup = next
    }
}

// MARK: - Rows

/// Stands in for a value until this iPhone’s cameras are known.
private struct LoadingValue: View {
    let title: String

    var body: some View {
        Text("—")
            .foregroundStyle(.secondary)
            .accessibilityLabel("\(title), loading")
            .transition(.identity)
    }
}

private extension View {
    /// Gray bars that take exactly the room of the text. Redacted text is a little wider and can wrap.
    func loadingBars(_ isLoading: Bool) -> some View {
        opacity(isLoading ? 0 : 1)
            .overlay(alignment: .topLeading) {
                if isLoading { redacted(reason: .placeholder) }
            }
    }
}

private struct SliderRow: View {
    let title: String
    var explainer: Explainer? = nil
    let valueText: String
    var spokenValue: String? = nil
    @Binding var value: Double
    let range: ClosedRange<Double>
    var neutral: Double? = nil
    let id: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ExplainedRow(title: title, explainer: explainer) {
                Text(valueText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityHidden(true)
            }
            Slider(value: $value, in: range, neutralValue: neutral) {
                Text(title)
            }
            .labelsHidden()
            .accessibilityValue(spokenValue ?? valueText)
            .accessibilityIdentifier(id)
        }
    }
}

private struct SegmentRow: View {
    let title: String
    let explainer: Explainer
    let id: String
    let canHold: Bool
    /// True is Manual.
    @Binding var selection: Bool

    var body: some View {
        ExplainedRow(title: title, explainer: explainer) {
            Picker(title, selection: $selection) {
                Text("Auto").tag(false)
                Text("Manual").tag(true)
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .accessibilityIdentifier(id)
            .easesEnabled(canHold || selection)
        }
    }
}

/// A menu when there is a choice, plain text when there is not.
private struct ChoiceRow<Item: Hashable>: View {
    let title: String
    var detail: String? = nil
    var explainer: Explainer? = nil
    var isLoading = false
    let items: [Item]
    let current: Item
    let id: String
    let label: (Item) -> String
    let onSelect: (Item) -> Void

    var body: some View {
        let options = items.contains(current) ? items : [current] + items
        ExplainedRow(title: title, detail: detail, explainer: explainer) {
            if isLoading {
                LoadingValue(title: title)
                    .accessibilityIdentifier(id)
            } else if options.count > 1 {
                Picker(title, selection: Binding(get: { current }, set: { onSelect($0) })) {
                    ForEach(options, id: \.self) { Text(label($0)).tag($0) }
                }
                .monospacedDigit()
                .accessibilityIdentifier(id)
            } else {
                Text(label(current))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityLabel("\(title), \(label(current))")
                    .accessibilityIdentifier(id)
            }
        }
    }
}
