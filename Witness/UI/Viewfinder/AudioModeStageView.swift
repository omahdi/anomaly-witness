import Foundation
import SwiftUI

/// Wild Track and Room Echo recorders for the Sound sheet and audio mode.
struct AudioModeStageView: View {
    let store: WitnessStore
    var router: WitnessRouter? = nil
    var attachTarget: RecordingBundle? = nil

    @State private var localAttachToLast = false
    @State private var localWildNote = ""
    @State private var localIRMethod: IRSnapshot.Method?
    @State private var showsDetails = false
    @FocusState private var isWildNoteFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let wildTags = ["Dialogue", "Foley", "Ambience", "SFX", "Note"]
    private static let tabs: [AudioSubmode] = [.wild, .ir]

    // MARK: - Derived State

    private var attachToLast: Binding<Bool> {
        Binding(
            get: { router?.audioAttachToLast ?? localAttachToLast },
            set: { next in
                if let router { router.audioAttachToLast = next } else { localAttachToLast = next }
            }
        )
    }

    private var wildNote: Binding<String> {
        Binding(
            get: { router?.wildNoteDraft ?? localWildNote },
            set: { next in
                if let router { router.wildNoteDraft = next } else { localWildNote = next }
            }
        )
    }

    /// Microphone settings have their own page. Show the wild track controls when returning from it.
    private var submode: AudioSubmode {
        store.audioSubmode == .console ? .wild : store.audioSubmode
    }

    private var explicitTarget: RecordingBundle? { attachTarget ?? store.appendTarget }

    private var effectiveTarget: RecordingBundle? {
        explicitTarget ?? (attachToLast.wrappedValue ? store.lastRecording : nil)
    }

    private var isMicDenied: Bool { store.permissions.microphone == .denied }

    private var isIRBusy: Bool {
        switch store.irSnapshot.phase {
        case .armed, .capturing, .analyzing: true
        case .idle, .done, .failed: false
        }
    }

    private var isBusy: Bool { store.isRecordingWildTrack || isIRBusy }

    private var irMethod: IRSnapshot.Method {
        router?.selectedIRMethod ?? localIRMethod ?? store.irSnapshot.method
    }

    // MARK: - Body

    var body: some View {
        Form {
            if isMicDenied { micDeniedSection }

            switch submode {
            case .wild, .console: wildTrackSections
            case .ir: roomEchoSections
            }
        }
        .witnessSheetForm()
        .scrollDismissesKeyboard(.interactively)
        .safeAreaBar(edge: .top) {
            tabPicker
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: submode)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.irSnapshot.phase)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.isRecordingWildTrack)
        .onAppear {
            // An older session can still be on Mics, where the shutter would record a wild track.
            if store.audioSubmode == .console, !isBusy { select(.wild) }
        }
        .onChange(of: submode) { _, next in
            if next != .wild { isWildNoteFocused = false }
        }
        .onChange(of: store.lastRecording?.id) { old, new in
            if old != new { attachToLast.wrappedValue = false }
        }
        .onChange(of: store.isRecordingWildTrack) { was, now in
            if was, !now { wildNote.wrappedValue = "" }
        }
        .onChange(of: store.irSnapshot.method) { _, next in
            if let router { router.selectedIRMethod = next } else { localIRMethod = next }
        }
    }

    private var tabPicker: some View {
        Picker("Recording", selection: Binding(get: { submode }, set: select)) {
            ForEach(Self.tabs) { tab in
                Text(tab == .ir ? "Room Echo" : tab.label).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .disabled(isBusy)
        .frame(maxWidth: 520)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .accessibilityIdentifier("audio.submode")
    }

    private func select(_ next: AudioSubmode) {
        guard store.audioSubmode != next else { return }
        if let backend = store.backend { backend.selectAudioSubmode(next) } else { store.audioSubmode = next }
    }

    // MARK: - Shared Rows

    private var micDeniedSection: some View {
        Section {
            LabeledContent {
                Button("Settings") { WT.openAppSettings() }
                    .fontWeight(.medium)
                    .accessibilityLabel("Open Settings for microphone access")
                    .accessibilityIdentifier("audio.mic_denied.settings")
            } label: {
                Label {
                    Text("Microphone access is off")
                } icon: {
                    Image(systemName: "mic.slash.fill").foregroundStyle(WT.tally)
                }
            }
        }
    }

    @ViewBuilder
    private var attachRow: some View {
        if let explicitTarget {
            LabeledContent("Saves to", value: name(of: explicitTarget))
                .accessibilityIdentifier("audio.attach.explicit")
        } else if let last = store.lastRecording {
            Toggle(isOn: attachToLast) {
                Text("Add to Last Take")
                Text(name(of: last))
            }
            .witnessSwitch()
            .disabled(isBusy)
            .accessibilityIdentifier("audio.attach.toggle")
        }
    }

    private var meterRow: some View {
        SlimLiveMeterStrip(
            meterHub: store.meterHub,
            fallback: store.audioSummary,
            inputName: store.audioRoute.inputName,
            isMuted: isMicDenied,
            onResetClip: { store.backend?.resetClipHold() }
        )
    }

    /// The big number and one line under it.
    private func hero(_ number: Text, id: String, status: String, color: Color? = nil, statusID: String) -> some View {
        VStack(spacing: 4) {
            number
                .font(.largeTitle.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityIdentifier(id)
            Text(status)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(color.map { AnyShapeStyle($0) } ?? AnyShapeStyle(.secondary))
                .multilineTextAlignment(.center)
                .accessibilityIdentifier(statusID)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    /// The main action sits on the sheet itself, not in a card.
    private func actionSection<Content: View>(footer: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        Section {
            VStack(spacing: 10) { content() }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        } footer: {
            if let footer {
                Text(footer).frame(maxWidth: .infinity)
            }
        }
    }

    private func stopButton(_ label: String, id: String, action: @escaping () -> Void) -> some View {
        Button {
            WT.hapticMedium()
            action()
        } label: {
            Label("Stop", systemImage: "stop.fill")
                .fontWeight(.semibold)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .tint(WT.tally)
        .accessibilityLabel(label)
        .accessibilityIdentifier(id)
    }

    // MARK: - Wild Track

    @ViewBuilder
    private var wildTrackSections: some View {
        let isRecording = store.isRecordingWildTrack
        let tag = store.wildTrackTag.isEmpty ? Self.wildTags[0] : store.wildTrackTag

        Section {
            hero(
                Text(Formatters.duration(max(0, store.wildTrackElapsed))), id: "audio.wild.timer",
                status: isRecording ? "Recording \(tag)" : "Sound without picture", statusID: "audio.wild.status"
            )
            meterRow
        }

        actionSection {
            if isRecording {
                stopButton("Stop wild track", id: "audio.wild.toggle") { store.backend?.stopWildTrack() }
            } else {
                Button {
                    isWildNoteFocused = false
                    WT.hapticMedium()
                    store.backend?.startWildTrack(
                        tag: tag,
                        note: wildNote.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines),
                        attachTo: effectiveTarget
                    )
                } label: {
                    Text("Record Wild Track").frame(maxWidth: .infinity)
                }
                .witnessProminent()
                .disabled(isMicDenied || isBusy)
                .accessibilityIdentifier("audio.wild.toggle")
            }
        }

        Section {
            Picker("Type", selection: Binding(get: { tag }, set: { store.wildTrackTag = $0 })) {
                ForEach(Self.wildTags.contains(tag) ? Self.wildTags : [tag] + Self.wildTags, id: \.self) {
                    Text($0).tag($0)
                }
            }
            .tint(.secondary)
            .disabled(isRecording)
            .accessibilityIdentifier("audio.wild.tag")
            TextField("Note", text: wildNote)
                .submitLabel(.done)
                .focused($isWildNoteFocused)
                .onSubmit { isWildNoteFocused = false }
                .disabled(isRecording)
                .accessibilityLabel("Wild track note")
                .accessibilityIdentifier("audio.wild.note")
            attachRow
        }

        if !store.recentWildTracks.isEmpty {
            Section("Recent") {
                ForEach(store.recentWildTracks) { wildTrackRow($0) }
            }
        }
    }

    private func wildTrackRow(_ track: WildTrackInfo) -> some View {
        let note = track.note.trimmingCharacters(in: .whitespacesAndNewlines)
        let isClipped = track.peakDBFS.isFinite && track.peakDBFS >= -0.5
        return LabeledContent {
            Text(Formatters.duration(max(0, track.durationSeconds)))
                .monospacedDigit()
        } label: {
            Text(track.tag.isEmpty ? "Wild Track" : track.tag)
            if isClipped {
                Text("Too loud in places").foregroundStyle(WT.tally)
            } else if !note.isEmpty {
                Text(note).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Room Echo

    @ViewBuilder
    private var roomEchoSections: some View {
        let echo = store.irSnapshot
        let status = echoStatus(echo)

        Section {
            hero(
                Text(echo.phase == .done ? seconds(echo.rt60Seconds) : "—"), id: "audio.ir.result",
                status: status.text, color: status.color, statusID: "audio.ir.status"
            )
            meterRow
        }

        actionSection(footer: echo.phase == .done ? savedText(path: echo.savedPath, bundle: nil) : nil) {
            if isIRBusy {
                Button {
                    WT.hapticLight()
                    store.backend?.cancelIRCapture()
                } label: {
                    Text("Cancel").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .accessibilityIdentifier("audio.ir.action")
            } else {
                Button {
                    WT.hapticMedium()
                    store.backend?.startIRCapture(method: irMethod, attachTo: effectiveTarget)
                } label: {
                    Text(echo.phase == .done ? "Measure Again" : "Measure Echo").frame(maxWidth: .infinity)
                }
                .witnessProminent()
                .disabled(isMicDenied || isBusy)
                .accessibilityIdentifier("audio.ir.action")
            }
        }

        Section {
            Picker("Sound", selection: Binding(get: { irMethod }, set: setIRMethod)) {
                Text("Hand clap").tag(IRSnapshot.Method.clap)
                Text("Speaker sweep").tag(IRSnapshot.Method.sweep)
            }
            .tint(.secondary)
            .disabled(isIRBusy)
            .accessibilityIdentifier("audio.ir.method")
            attachRow
        }

        Section {
            DisclosureGroup("Details", isExpanded: $showsDetails) {
                SchroederDecayChart(snapshot: echo, height: 132)
                    .padding(.vertical, 4)
                valueRow("Decay time (RT60)", seconds(echo.rt60Seconds))
                valueRow("Early decay (EDT)", seconds(echo.edtSeconds))
                valueRow("T20", seconds(echo.t20Seconds))
                valueRow("T30", seconds(echo.t30Seconds))
                valueRow("Above background noise", echo.snrDB.isFinite && echo.snrDB > 0 ? String(format: "%.0f dB", echo.snrDB) : "—")
                levelRow("Peak", echo.peakDBFS)
                VStack(alignment: .leading, spacing: 8) {
                    Text("Decay by pitch")
                    OctaveRT60Bars(octaveRT60: echo.octaveRT60, height: 88)
                }
                .padding(.vertical, 4)
            }
            .accessibilityIdentifier("audio.ir.details")
        }
    }

    private func setIRMethod(_ next: IRSnapshot.Method) {
        if let router { router.selectedIRMethod = next } else { localIRMethod = next }
        if !isIRBusy, store.irSnapshot.method != next { store.irSnapshot.method = next }
    }

    private func echoStatus(_ echo: IRSnapshot) -> (text: String, color: Color?) {
        let note = echo.qualityNote.trimmingCharacters(in: .whitespacesAndNewlines)
        switch echo.phase {
        case .idle: return ("How long sound echoes in this room", nil)
        case .armed: return (echo.method == .clap ? "Clap once, sharply" : "Starting the sweep", nil)
        case .capturing: return ("Listening", nil)
        case .analyzing: return ("Measuring", nil)
        case .done: return (note.isEmpty ? "Echo time (RT60)" : note, nil)
        case .failed: return (note.isEmpty ? "Couldn’t measure the echo." : note, WT.tally)
        }
    }

    // MARK: - Values

    private func levelRow(_ title: String, _ value: Float) -> some View {
        valueRow(title, value.isFinite && value > -90 ? WT.dbString(value) : "—", unit: "dB")
    }

    private func valueRow(_ title: String, _ value: String, unit: String = "") -> some View {
        LabeledContent(title, value: value == "—" || unit.isEmpty ? value : "\(value) \(unit)")
            .monospacedDigit()
    }

    private func seconds(_ value: Double?) -> String {
        guard let value, value.isFinite, value > 0 else { return "—" }
        return String(format: value >= 10 ? "%.1f s" : "%.2f s", value)
    }

    private var formatText: String {
        let measured = store.audioSummary.sampleRate > 0 ? store.audioSummary.sampleRate : store.audioRoute.sampleRate
        let rate = measured.isFinite && measured > 0 ? measured / 1000 : 48
        let bits = store.audioSummary.bitDepth > 0 ? store.audioSummary.bitDepth : 24
        return "\(rate.formatted(.number.precision(.fractionLength(0...1)))) kHz, \(bits)-bit"
    }

    private func name(of bundle: RecordingBundle) -> String {
        if let code = bundle.slateCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty { return code }
        return bundle.name
    }

    private func savedText(path: String?, bundle: String?) -> String? {
        if let bundle = bundle?.trimmingCharacters(in: .whitespacesAndNewlines), !bundle.isEmpty {
            return "Saved to \(bundle)"
        }
        return path?.isEmpty == false ? "Saved to your Library" : nil
    }
}

// MARK: - Microphone Settings

/// Input, level and mic options. Nothing here records.
struct MicrophoneSettingsPage: View {
    let store: WitnessStore

    @State private var draggedGain: Double?

    private var route: AudioRouteInfo { store.audioRoute }

    private var gain: Double {
        let value = draggedGain ?? Double(route.inputGain)
        return value.isFinite ? min(max(value, 0), 1) : 0.5
    }

    var body: some View {
        Form {
            Section {
                ConsoleAudioMeterView(
                    meterHub: store.meterHub,
                    fallback: store.audioSummary,
                    onResetClip: { store.backend?.resetClipHold() }
                )
            }

            Section {
                AudioInputPickerButton(title: "Input", currentInput: route.inputName) {
                    store.backend?.refreshAudioRoute()
                }
                // The shared picker brings its own 14 pt inset. The form already has one.
                .padding(.horizontal, -14)
                gainRow
                Button {
                    store.backend?.showSystemMicModePicker()
                } label: {
                    LabeledContent("Mic Mode", value: micMode)
                }
                .foregroundStyle(.primary)
                .accessibilityIdentifier("audio.mic_mode")
            } footer: {
                if route.activeMicMode == "voiceIsolation" {
                    Text("Choose Standard to capture background sounds.")
                }
            }

            Section {
                if store.gear.supportsWindNoiseRemoval {
                    Toggle("Reduce Wind Noise", isOn: soundBinding(\.windNoiseRemoval))
                        .witnessSwitch()
                        .accessibilityIdentifier("audio.toggle.wind_nr")
                }
                Toggle("Bluetooth Microphones", isOn: soundBinding(\.bluetooth))
                    .witnessSwitch()
                    .accessibilityIdentifier("audio.toggle.bluetooth")
            }
        }
        .witnessSheetForm()
        .navigationTitle("Microphone")
        .navigationBarTitleDisplayMode(.inline)
        .containerBackground(.clear, for: .navigation)
        .onAppear { store.backend?.refreshAudioRoute() }
        .accessibilityIdentifier("audio.mics")
    }

    @ViewBuilder
    private var gainRow: some View {
        if route.isInputGainSettable {
            VStack(alignment: .leading, spacing: 2) {
                LabeledContent("Gain") { Text(WT.percentString(gain)).monospacedDigit() }
                    .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { gain },
                        set: { next in
                            draggedGain = next
                            store.backend?.setInputGain(Float(next))
                        }
                    ),
                    in: 0...1
                ) {
                    Text("Gain")
                } onEditingChanged: { editing in
                    guard !editing else { return }
                    // The route reports the new level a moment later. Hold the slider still until then.
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(300))
                        draggedGain = nil
                    }
                }
                .labelsHidden()
                .accessibilityValue(WT.percentString(gain))
                .accessibilityIdentifier("audio.input_gain")
            }
        } else {
            LabeledContent("Gain", value: "Automatic")
        }
    }

    private var micMode: String {
        switch route.activeMicMode {
        case "wideSpectrum": "Wide Spectrum"
        case "voiceIsolation": "Voice Isolation"
        default: "Standard"
        }
    }

    private func soundBinding(_ path: WritableKeyPath<Setup.Sound, Bool>) -> Binding<Bool> {
        Binding(
            get: { store.setup.sound[keyPath: path] },
            set: { on in store.updateSetup { $0.sound[keyPath: path] = on } }
        )
    }
}

// MARK: - Slim Live Input Meter Strip (24 Hz isolated polling)

private struct SlimLiveMeterStrip: View {
    let meterHub: MeterHub
    let fallback: AudioMeterSnapshot
    let inputName: String
    var isMuted: Bool = false
    let onResetClip: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    nonisolated private static let minDB: Float = -54
    nonisolated private static let maxDB: Float = 0
    nonisolated private static let notches: [Float] = [-36, -24, -12, -6]
    nonisolated private static let clipCapWidth: CGFloat = 4
    nonisolated private static let clipCapGap: CGFloat = 2.5

    nonisolated private static let restingChannels: [AudioChannelMeter] = [
        AudioChannelMeter(id: "front", label: "F", role: "Talent (Front)"),
        AudioChannelMeter(id: "back", label: "B", role: "Room (Back)"),
    ]

    var body: some View {
        Button {
            WT.hapticLight()
            onResetClip()
        } label: {
            TimelineView(
                .animation(
                    minimumInterval: reduceMotion ? (1.0 / 10.0) : (1.0 / 24.0),
                    paused: scenePhase == .background
                )
            ) { _ in
                let allChannels = resolveChannels()
                let anyClipped = allChannels.contains { $0.clipped }
                content(channels: Array(allChannels.prefix(4)), anyClipped: anyClipped)
            }
            .frame(maxWidth: .infinity, minHeight: WT.hitMin)
            .opacity(isMuted ? 0.5 : 1.0)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Live input meters")
        .accessibilityValue(accessibilitySummary)
        .accessibilityHint("Tap to clear peak and clip holds")
        .accessibilityIdentifier("audio.slim_meter")
    }

    private func content(channels: [AudioChannelMeter], anyClipped: Bool) -> some View {
        let trimmedInput = inputName.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(spacing: 5) {
            HStack(spacing: 6) {
                Text(trimmedInput.isEmpty ? "Input" : trimmedInput)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 6)
                if anyClipped {
                    Text("Too loud, tap to clear")
                        .font(.footnote)
                        .foregroundStyle(WT.tally)
                        .lineLimit(1)
                }
            }

            VStack(spacing: 4) {
                ForEach(Array(channels.enumerated()), id: \.element.id) { index, channel in
                    let isClipped = channel.clipped
                    HStack(spacing: 7) {
                        Text(Self.shortLabel(channel.label, index: index))
                            .font(WT.mono(10, weight: .semibold))
                            .foregroundStyle(isClipped ? WT.tally : WT.inkSecondary)
                            .frame(width: 12, alignment: .leading)
                            .lineLimit(1)

                        Canvas { ctx, size in
                            Self.drawBar(channel, in: &ctx, size: size)
                        }
                        .frame(height: 6)

                        Text(WT.dbString(channel.peakDBFS))
                            .font(WT.mono(10.5, weight: .medium))
                            .foregroundStyle(Self.readoutColor(channel.peakDBFS, clipped: isClipped))
                            .frame(width: 38, alignment: .trailing)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private func resolveChannels() -> [AudioChannelMeter] {
        let live = meterHub.latestAudio()
        if !live.channels.isEmpty { return live.channels }
        if !fallback.channels.isEmpty { return fallback.channels }
        return Self.restingChannels
    }

    private var accessibilitySummary: String {
        let channels = resolveChannels()
        let clipped = channels.contains { $0.clipped }
        let maxPeak = channels.map(\.peakDBFS).filter(\.isFinite).max() ?? -96
        let peakText = maxPeak > -90 ? "peak \(WT.dbString(maxPeak)) dBFS" : "quiet"
        return clipped ? "Clipped, \(peakText)" : "\(channels.count) channels, \(peakText)"
    }

    nonisolated private static func shortLabel(_ raw: String, index: Int) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "\(index + 1)" }
        if trimmed.count == 1 { return trimmed.uppercased() }
        if trimmed.lowercased().hasPrefix("ch") {
            let digits = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
            if let first = digits.first, first.isNumber { return String(first) }
        }
        return String(trimmed.prefix(1)).uppercased()
    }

    nonisolated private static func fraction(for db: Float) -> CGFloat {
        guard !db.isNaN else { return 0 }
        if db <= minDB { return 0 }
        if db >= maxDB { return 1 }
        return CGFloat((db - minDB) / (maxDB - minDB))
    }

    nonisolated private static func readoutColor(_ db: Float, clipped: Bool) -> Color {
        if clipped { return WT.tally }
        guard db.isFinite, db > -90 else { return WT.inkTertiary }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.inkSecondary
    }

    nonisolated private static func holdColor(_ db: Float) -> Color {
        guard !db.isNaN else { return WT.ink }
        if db >= -0.5 { return WT.tally }
        if db >= -6.0 { return WT.caution }
        if db >= -12.0 { return WT.warn }
        return WT.ink
    }

    nonisolated private static func fillZones(
        in ctx: inout GraphicsContext,
        rect: CGRect,
        from start: CGFloat,
        to end: CGFloat,
        opacity: Double
    ) {
        guard end > start, rect.width > 0, rect.height > 0 else { return }
        let bands: [(Float, Float, Color)] = [
            (-54.0, -12.0, WT.ok),
            (-12.0, -6.0, WT.warn),
            (-6.0, -0.5, WT.caution),
            (-0.5, 0.0, WT.tally),
        ]
        for (lowDB, highDB, color) in bands {
            let lo = max(start, fraction(for: lowDB))
            let hi = min(end, fraction(for: highDB))
            guard hi > lo else { continue }
            ctx.fill(
                Path(CGRect(x: rect.minX + lo * rect.width, y: rect.minY, width: (hi - lo) * rect.width, height: rect.height)),
                with: .color(color.opacity(opacity))
            )
        }
    }

    nonisolated private static func drawBar(
        _ channel: AudioChannelMeter,
        in ctx: inout GraphicsContext,
        size: CGSize
    ) {
        let trackWidth = size.width - clipCapWidth - clipCapGap
        guard trackWidth > 1, size.height > 1 else { return }

        let trackRect = CGRect(x: 0, y: 0, width: trackWidth, height: size.height)
        let trackPath = Path(roundedRect: trackRect, cornerRadius: 2, style: .continuous)
        let rmsFrac = fraction(for: channel.rmsDBFS)
        let peakFrac = fraction(for: channel.peakDBFS)

        ctx.drawLayer { layer in
            layer.clip(to: trackPath)
            layer.fill(Path(trackRect), with: .color(WT.base))

            fillZones(in: &layer, rect: trackRect, from: 0, to: rmsFrac, opacity: 0.94)
            if peakFrac > rmsFrac {
                fillZones(in: &layer, rect: trackRect, from: rmsFrac, to: peakFrac, opacity: 0.34)
            }

            let active = max(rmsFrac, peakFrac)
            for db in notches {
                let f = fraction(for: db)
                let x = f * trackWidth
                var line = Path()
                line.move(to: CGPoint(x: x, y: 0))
                line.addLine(to: CGPoint(x: x, y: size.height))
                layer.stroke(
                    line,
                    with: .color(f < active ? WT.base.opacity(0.65) : Color.white.opacity(0.07)),
                    lineWidth: 0.6
                )
            }

            if !channel.peakHoldDBFS.isNaN && channel.peakHoldDBFS > minDB {
                let holdFrac = fraction(for: channel.peakHoldDBFS)
                let tickW: CGFloat = 1.5
                let x = min(max(holdFrac * trackWidth - tickW * 0.5, 0), max(0, trackWidth - tickW))
                layer.fill(
                    Path(CGRect(x: x, y: 0, width: tickW, height: size.height)),
                    with: .color(holdColor(channel.peakHoldDBFS))
                )
            }
        }

        let isClipped = channel.clipped
        let capRect = CGRect(x: trackWidth + clipCapGap, y: 0, width: clipCapWidth, height: size.height)
        ctx.fill(
            Path(roundedRect: capRect, cornerRadius: 1.5, style: .continuous),
            with: .color(isClipped ? WT.tally : WT.base)
        )
    }
}
