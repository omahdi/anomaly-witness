import SwiftUI

@MainActor
struct PrompterEditorSheet: View {
    let store: WitnessStore
    let onClose: () -> Void

    private static let paceRange = Double(ScriptProject.minWPM)...Double(ScriptProject.maxWPM)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var text: String
    @State private var lastCommittedText: String
    @State private var selection: TextSelection?
    @State private var isConfirmingClear = false
    @State private var actionFeedbackCount = 0
    @State private var commitTask: Task<Void, Never>?
    @FocusState private var isEditorFocused: Bool

    init(store: WitnessStore, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
        let initialScript = store.prompter.script
        _text = State(initialValue: initialScript)
        _lastCommittedText = State(initialValue: initialScript)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Show Teleprompter", isOn: showBinding)
                        .witnessSwitch()
                        .accessibilityIdentifier("prompter.toggle")
                }
                scriptSection
                scrollingSection
            }
            .witnessSheetForm()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Teleprompter")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") {
                        isEditorFocused = false
                        commit()
                        onClose()
                    }
                    .accessibilityIdentifier("prompter.editor.close")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    cueMenu
                    Spacer()
                    Button("Done") {
                        isEditorFocused = false
                        commit()
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("prompter.editor.done")
                }
            }
        }
        .tint(WT.ink)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.setup.script.move)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.permissions.speech)
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.prompter.speechModel)
        .sensoryFeedback(.impact(flexibility: .soft, intensity: 0.6), trigger: actionFeedbackCount)
        .onChange(of: text) { _, _ in scheduleCommit() }
        .onDisappear { commit() }
        .task { await store.backend?.refreshSpeechModelStatus() }
    }

    // MARK: - Script

    private var scriptSection: some View {
        Section {
            TextEditor(text: $text, selection: $selection)
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 180, maxHeight: 320)
                .focused($isEditorFocused)
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Write or paste your script")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Script")
                .accessibilityIdentifier("prompter.editor.text")
            cueMenu
            if !text.isEmpty {
                Button("Back to Start", systemImage: "arrow.counterclockwise") {
                    store.backend?.prompterReset()
                    actionFeedbackCount += 1
                }
                .accessibilityIdentifier("prompter.editor.reset")
                Button("Clear Script", systemImage: "trash", role: .destructive) { isConfirmingClear = true }
                    .foregroundStyle(WT.tally)
                    .accessibilityIdentifier("prompter.editor.clear")
                    .confirmationDialog("Remove the whole script?", isPresented: $isConfirmingClear, titleVisibility: .visible) {
                        Button("Clear Script", role: .destructive, action: clearScript)
                    }
            }
        } header: {
            Text("Script")
        } footer: {
            Text(scriptLength).monospacedDigit()
        }
    }

    private var cueMenu: some View {
        Menu("Add Light Cue", systemImage: "lightbulb.max") {
            Button("Start the practical light") { insertCue("[ride]") }
                .accessibilityIdentifier("prompter.cue.ride")
            Button("Open the elevator doors") { insertCue("[doors]") }
                .accessibilityIdentifier("prompter.cue.doors")
        }
        .accessibilityIdentifier("prompter.cue")
    }

    // MARK: - Scrolling

    nonisolated static func textSizeLabel(_ size: Double) -> String {
        "\(SafeNumber.int(size, in: 18...56) ?? 26) pt"
    }

    private var scrollingSection: some View {
        let script = store.setup.script
        return Section("Scrolling") {
            LabeledContent("Scroll With") {
                Picker("Scroll With", selection: moveBinding) {
                    Text("Voice").tag(Setup.Script.Move.voice)
                    Text("Auto").tag(Setup.Script.Move.speed)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("prompter.move")
            }

            if script.move == .voice {
                if store.permissions.speech != .granted {
                    speechPermissionRow
                } else {
                    speechDownloadRow
                }
            } else {
                sliderRow("Pace", value: "\(Int(paceBinding.wrappedValue)) WPM", binding: paceBinding, range: Self.paceRange, id: "prompter.pace")
            }
            sliderRow("Text Size", value: Self.textSizeLabel(script.size), binding: sizeBinding, range: 18...56, id: "prompter.size")
            Toggle("Mirror Text", isOn: mirroredBinding)
                .witnessSwitch()
                .accessibilityIdentifier("prompter.mirror")
            Toggle("3-Second Countdown", isOn: countdownBinding)
                .witnessSwitch()
                .accessibilityIdentifier("prompter.countdown")
        }
    }

    private func sliderRow(
        _ title: String, value: String, binding: Binding<Double>, range: ClosedRange<Double>, id: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            LabeledContent(title, value: value)
                .monospacedDigit()
                .accessibilityHidden(true)
            Slider(value: binding, in: range) { Text(title) }
                .labelsHidden()
                .accessibilityValue(value)
                .accessibilityIdentifier(id)
        }
    }

    private var speechPermissionRow: some View {
        let canAsk = store.permissions.speech == .undetermined
        return LabeledContent {
            Button(canAsk ? "Allow" : "Settings") {
                if canAsk {
                    Task { await store.backend?.requestOptionalPermission(.speech) }
                } else {
                    WT.openAppSettings()
                }
            }
            .fontWeight(.medium)
            .accessibilityLabel(canAsk ? "Allow Speech Recognition" : "Open Settings for Speech Recognition")
            .accessibilityIdentifier(canAsk ? "prompter.speech.allow" : "prompter.speech.settings")
        } label: {
            Text("Voice needs Speech Recognition")
        }
    }

    /// Shown only until voice scrolling is ready.
    @ViewBuilder
    private var speechDownloadRow: some View {
        switch store.prompter.speechModel {
        case .unknown, .installed:
            EmptyView()
        case .unavailable:
            speechNote("Voice isn’t available on this iPhone · Using Auto")
        case .unsupported:
            speechNote("Voice isn’t available in your language · Using Auto")
        case .notInstalled:
            speechDownload("Voice needs a one-time download", button: "Download")
        case .failed(let message):
            speechDownload(message, button: "Try Again")
        case .downloading(_, let fraction):
            LabeledContent("Downloading") {
                if let fraction {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                } else {
                    ProgressView()
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("prompter.speech.downloading")
        }
    }

    private func speechNote(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("prompter.speech.note")
    }

    private func speechDownload(_ text: String, button: String) -> some View {
        LabeledContent(text) {
            Button(button) {
                Task { await store.backend?.installSpeechModel() }
            }
            .fontWeight(.medium)
            .accessibilityIdentifier("prompter.speech.download")
        }
    }

    private var scriptLength: String {
        let count = ScriptDocumentParser.parse(text).displayWords.count
        let unit = count == 1 ? "word" : "words"
        return count == 0 ? "" : "\(count) \(unit), about \(estimatedDuration(for: count))"
    }

    private func estimatedDuration(for words: Int) -> String {
        guard words > 0 else { return "0s" }
        let rawPace = Double(store.setup.script.pace)
        let wpm = rawPace > 0 ? min(max(rawPace, 40), 400) : 130
        let totalSeconds = max(1, Int((Double(words) / wpm * 60).rounded()))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        if minutes == 0 {
            return "\(seconds) sec"
        }
        if seconds == 0 {
            return "\(minutes) min"
        }
        return "\(minutes) min \(seconds) sec"
    }

    private var showBinding: Binding<Bool> {
        Binding(
            get: { store.setup.script.on },
            set: { newValue in
                guard store.setup.script.on != newValue else { return }
                updateScript { $0.on = newValue }
            }
        )
    }

    private var moveBinding: Binding<Setup.Script.Move> {
        Binding(
            // Tap is no longer offered, so older setups read as Auto.
            get: { store.setup.script.move == .voice ? .voice : .speed },
            set: { newValue in
                guard store.setup.script.move != newValue else { return }
                updateScript { $0.move = newValue }
            }
        )
    }

    private var sizeBinding: Binding<Double> {
        Binding(
            get: { min(max(Double(store.setup.script.size), 18), 56) },
            set: { newValue in
                let clamped = min(max((newValue / 2).rounded() * 2, 18), 56)
                guard Double(store.setup.script.size) != clamped else { return }
                updateScript { $0.size = clamped }
            }
        )
    }

    private var paceBinding: Binding<Double> {
        Binding(
            get: { min(max(store.setup.script.pace.rounded(), Self.paceRange.lowerBound), Self.paceRange.upperBound) },
            set: { newValue in
                let clamped = min(max((newValue / 5).rounded() * 5, Self.paceRange.lowerBound), Self.paceRange.upperBound)
                guard Double(store.setup.script.pace) != clamped else { return }
                updateScript { $0.pace = clamped }
            }
        )
    }

    private var mirroredBinding: Binding<Bool> {
        Binding(
            get: { store.setup.script.mirrored },
            set: { newValue in
                guard store.setup.script.mirrored != newValue else { return }
                updateScript { $0.mirrored = newValue }
            }
        )
    }

    private var countdownBinding: Binding<Bool> {
        Binding(
            get: { store.setup.script.countdown },
            set: { newValue in
                guard store.setup.script.countdown != newValue else { return }
                updateScript { $0.countdown = newValue }
            }
        )
    }

    private func updateScript(_ mutate: (inout Setup.Script) -> Void) {
        store.updateSetup { mutate(&$0.script) }
    }

    private func scheduleCommit() {
        commitTask?.cancel()
        commitTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            commit()
        }
    }

    private func commit() {
        commitTask?.cancel()
        commitTask = nil
        guard text != lastCommittedText || store.prompter.script != text else { return }
        lastCommittedText = text
        store.backend?.updatePrompterScript(text)
    }

    private func clearScript() {
        selection = nil
        text = ""
        commit()
        actionFeedbackCount += 1
    }

    private func insertCue(_ token: String) {
        let range = currentInsertionRange()

        var cleanPrefix = String(text[..<range.lowerBound])
        var prefixNewlines = 0
        while let last = cleanPrefix.last, last.isNewline || last == " " || last == "\t" {
            if last.isNewline {
                prefixNewlines += 1
            }
            cleanPrefix.removeLast()
        }

        let leadingSeparator: String
        if cleanPrefix.isEmpty {
            leadingSeparator = ""
        } else if prefixNewlines >= 2 {
            leadingSeparator = "\n\n"
        } else {
            leadingSeparator = "\n"
        }

        var cleanSuffix = String(text[range.upperBound...])
        var suffixNewlines = 0
        while let first = cleanSuffix.first, first.isNewline || first == " " || first == "\t" {
            if first.isNewline {
                suffixNewlines += 1
            }
            cleanSuffix.removeFirst()
        }

        let trailingSeparator: String
        if cleanSuffix.isEmpty {
            trailingSeparator = "\n"
        } else if suffixNewlines >= 2 {
            trailingSeparator = "\n\n"
        } else {
            trailingSeparator = "\n"
        }

        let beforeCursor = cleanPrefix + leadingSeparator + token + "\n"
        let afterCursor = String(trailingSeparator.dropFirst()) + cleanSuffix
        let updated = beforeCursor + afterCursor

        text = updated
        if isEditorFocused {
            let cursorIndex = updated.index(updated.startIndex, offsetBy: beforeCursor.count)
            selection = TextSelection(insertionPoint: cursorIndex)
        } else {
            selection = nil
        }
        commit()
        actionFeedbackCount += 1
    }

    private func currentInsertionRange() -> Range<String.Index> {
        guard isEditorFocused,
              let selection,
              case .selection(let range) = selection.indices,
              range.lowerBound >= text.startIndex,
              range.upperBound <= text.endIndex,
              let lower = range.lowerBound.samePosition(in: text),
              let upper = range.upperBound.samePosition(in: text),
              lower <= upper else {
            return text.endIndex..<text.endIndex
        }
        return lower..<upper
    }
}
