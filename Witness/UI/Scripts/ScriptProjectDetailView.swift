import SwiftUI
import UIKit

// MARK: - Script

/// One script: its words, its takes, and the button that films the next one. Pushed inside both the Library
/// and the Scripts stack, so it only adds a title and toolbar.
struct ScriptProjectDetailView: View {
    let store: WitnessStore
    let router: WitnessRouter
    let scriptID: String

    private struct SharedArchive: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    @State private var isEditing = false
    @State private var showsFullScript = false
    @State private var showsFullNotes = false
    /// Height of the whole script, once it has been laid out.
    @State private var scriptHeight: CGFloat?
    @State private var showsNavigationTitle = false
    @State private var prompt = RecordingPromptState()
    @State private var deleting: ScriptProject?
    /// Keeps the page drawn while it slides away after Delete.
    @State private var leaving: ScriptProject?
    @State private var isExporting = false
    @State private var sharedArchive: SharedArchive?
    @State private var didLook = false

    @ScaledMetric(relativeTo: .body) private var collapsedHeight: CGFloat = 160
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var script: ScriptProject? {
        store.scripts.first { $0.id == scriptID } ?? leaving
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(script?.title ?? "Script")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
            .sheet(isPresented: $isEditing) {
                ScriptEditorSheet(store: store, existing: script)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(.dark)
                    .tint(WT.ink)
            }
            .sheet(item: $sharedArchive) { archive in
                ShareSheet(items: [archive.url]) { sharedArchive = nil }
                    .presentationDetents([.medium, .large])
                    .preferredColorScheme(.dark)
            }
            .modifier(RecordingPrompts(store: store, state: $prompt))
            .modifier(ScriptDeletePrompt(store: store, script: $deleting, willDelete: { leave() }))
            .task(id: scriptID) {
                if script == nil { await store.backend?.refreshScripts() }
                if store.recordings.isEmpty, !store.isLoadingLibrary { await store.backend?.refreshLibrary() }
                didLook = true
            }
    }

    @ViewBuilder
    private var content: some View {
        if let script {
            page(script, takes: store.takes(for: scriptID))
        } else if didLook, !store.isLoadingScripts {
            ContentUnavailableView("Script Not Found", systemImage: "text.alignleft")
                .accessibilityIdentifier("script.missing")
        } else {
            ProgressView()
                .accessibilityLabel("Loading script")
        }
    }

    private func page(_ script: ScriptProject, takes: [RecordingBundle]) -> some View {
        List {
            headerSection(script)
            scriptSection(script)
            takesSection(script, takes: takes)
        }
        .witnessSheetForm()
        .listSectionSpacing(.compact)
        .contentMargins(.top, 0, for: .scrollContent)
        .refreshable {
            await store.backend?.refreshScripts()
            await store.backend?.refreshLibrary()
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 48
        } action: { _, isPastTitle in
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { showsNavigationTitle = isPastTitle }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { recordButton(script) }
        .accessibilityIdentifier("script.detail")
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            // The large title already says it until it scrolls away.
            Text(script?.title ?? "")
                .font(.headline)
                .lineLimit(1)
                .opacity(showsNavigationTitle ? 1 : 0)
                .accessibilityHidden(!showsNavigationTitle)
        }
        if let script {
            ToolbarItem(placement: .topBarTrailing) {
                moreMenu(script, takes: store.takes(for: scriptID))
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") { isEditing = true }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("script.edit")
            }
        }
    }

    private func moreMenu(_ script: ScriptProject, takes: [RecordingBundle]) -> some View {
        Menu {
            if !takes.isEmpty {
                Section { exportActions(script, takes: takes) }
            }
            Button("Copy Script", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = script.body
                WT.hapticLight()
                store.showToast("Script copied")
            }
            .disabled(script.body.isEmpty)
            Button(
                script.isArchived ? "Unarchive" : "Archive",
                systemImage: script.isArchived ? "tray.and.arrow.up" : "archivebox"
            ) {
                WT.hapticSelect()
                Task { await store.backend?.setScriptArchived(id: script.id, archived: !script.isArchived) }
            }
            Divider()
            Button("Delete Script", systemImage: "trash", role: .destructive) { deleting = script }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("script.more")
    }

    // MARK: Header

    @ViewBuilder
    private func headerSection(_ script: ScriptProject) -> some View {
        Section {
            ScriptHeader(script: script)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        if let notes = script.trimmedNotes {
            Section {
                Button {
                    withAnimation(WT.motion(WT.spring, reduce: reduceMotion)) { showsFullNotes.toggle() }
                } label: {
                    ScriptNotes(text: notes)
                        .lineLimit(showsFullNotes ? nil : 4)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("script.notes")
            }
        }
    }

    // MARK: Script

    private func scriptSection(_ script: ScriptProject) -> some View {
        let beats = script.resolvedBeats.count
        let isLong = isLongScript(script)
        let isCollapsed = isLong && !showsFullScript

        return Section {
            if script.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Write Script", systemImage: "pencil") { isEditing = true }
                    .accessibilityIdentifier("script.write")
            } else {
                ScriptFormattedBodyView(text: script.body, isCollapsed: isCollapsed)
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        scriptHeight = height
                    }
                    .frame(height: isCollapsed ? collapsedHeight : nil, alignment: .top)
                    .mask { ScriptFade(isOn: isCollapsed) }
                    .clipped()
                    .padding(.vertical, 4)
                    .listRowSeparator(isLong ? .hidden : .automatic, edges: .bottom)
                    .accessibilityIdentifier("script.body")

                if isLong {
                    Button(showsFullScript ? "Show Less" : "Show Full Script") {
                        withAnimation(WT.motion(WT.medium, reduce: reduceMotion)) { showsFullScript.toggle() }
                    }
                    .font(.subheadline.weight(.medium))
                    .accessibilityIdentifier("script.expand")
                }
            }
        } header: {
            HStack {
                Text("Script")
                Spacer()
                if beats > 0 {
                    Text(beats == 1 ? "1 beat" : "\(beats) beats")
                        .font(.subheadline)
                        .monospacedDigit()
                }
            }
        }
    }

    /// Only shortens a script when that hides a useful amount.
    private func isLongScript(_ script: ScriptProject) -> Bool {
        guard let scriptHeight else { return script.body.count > 480 }
        return scriptHeight > collapsedHeight * 1.25
    }

    // MARK: Takes

    private func takesSection(_ script: ScriptProject, takes: [RecordingBundle]) -> some View {
        Section {
            if takes.isEmpty {
                Text("No takes yet")
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("script.takes.empty")
            }
            ForEach(Array(takes.enumerated()), id: \.element.id) { index, take in
                takeRow(take, number: take.scriptTakeNumber ?? index + 1)
            }
        } header: {
            HStack {
                Text("Takes")
                Spacer()
                if !takes.isEmpty { exportControl(script, takes: takes) }
            }
        }
    }

    private func takeRow(_ take: RecordingBundle, number: Int) -> some View {
        ScriptTakeRow(
            store: store,
            take: take,
            number: number,
            onOpen: { router.openScriptTake(take, fromScriptID: scriptID) },
            onCircle: { toggleCircle(take) }
        )
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // No destructive role here: the row must stay until the person confirms.
            Button("Delete", systemImage: "trash") { prompt.deleting = take }
                .tint(.red)
            Button("Export", systemImage: "square.and.arrow.up") { router.openExport(take) }
                .tint(.gray)
        }
        .contextMenu {
            Button(
                take.flagged ? "Remove Circle" : "Circle Take",
                systemImage: take.flagged ? "star.slash" : "star"
            ) { toggleCircle(take) }
            Button("Export…", systemImage: "square.and.arrow.up") { router.openExport(take) }
            Button("Remove from Script", systemImage: "minus.circle") { removeFromScript(take) }
            Divider()
            Button("Delete Take", systemImage: "trash", role: .destructive) { prompt.deleting = take }
        }
    }

    private func toggleCircle(_ take: RecordingBundle) {
        WT.hapticSelect()
        Task { await store.backend?.toggleFlag(take) }
    }

    private func removeFromScript(_ take: RecordingBundle) {
        Task {
            let updated = await store.backend?.assignRecording(take, to: nil)
            store.showToast(updated == nil ? "Couldn’t remove the take" : "Removed from script")
        }
    }

    // MARK: Export

    @ViewBuilder
    private func exportControl(_ script: ScriptProject, takes: [RecordingBundle]) -> some View {
        Group {
            if isExporting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Preparing takes")
            } else if takes.count == 1 {
                Button("Export") { router.openExport(takes[0]) }
            } else {
                Menu("Export") { exportActions(script, takes: takes) }
            }
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(Color.primary)
        .textCase(nil)
        .frame(minWidth: WT.hitMin, minHeight: WT.hitMin, alignment: .trailing)
        .contentShape(.rect)
        // A full-size target without a taller header.
        .padding(.vertical, -12)
        .accessibilityIdentifier("script.export")
    }

    @ViewBuilder
    private func exportActions(_ script: ScriptProject, takes: [RecordingBundle]) -> some View {
        let circled = takes.filter(\.flagged)

        Group {
            if takes.count == 1 {
                Button("Export Take", systemImage: "square.and.arrow.up") { router.openExport(takes[0]) }
            } else {
                if !circled.isEmpty {
                    Button("Export Best (\(circled.count))", systemImage: "star") {
                        export(circled, of: script, label: "best")
                    }
                    .accessibilityIdentifier("script.export.best")
                } else if let latest = takes.max(by: { $0.date < $1.date }) {
                    Button("Export Latest", systemImage: "clock") { router.openExport(latest) }
                        .accessibilityIdentifier("script.export.latest")
                }
                Button("Export All (\(takes.count))", systemImage: "square.and.arrow.up") {
                    export(takes, of: script, label: "all")
                }
                .accessibilityIdentifier("script.export.all")
            }
        }
        .disabled(isExporting)
    }

    /// One take opens the full Export sheet. Several are packed into one file to share.
    private func export(_ takes: [RecordingBundle], of script: ScriptProject, label: String) {
        guard !isExporting, let first = takes.first else { return }
        guard takes.count > 1 else {
            router.openExport(first)
            return
        }
        guard let backend = store.backend else { return }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { isExporting = true }
        Task {
            do {
                let url = try await backend.exportScriptTakes(takes, scriptTitle: script.title, label: label)
                sharedArchive = SharedArchive(url: url)
            } catch {
                WT.hapticNotify(.error)
                store.showToast(error.localizedDescription)
            }
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { isExporting = false }
        }
    }

    // MARK: Record

    private func recordButton(_ script: ScriptProject) -> some View {
        Button {
            WT.hapticLight()
            store.backend?.activateScriptForRecording(script)
            router.dismissAll()
        } label: {
            Label("Record Take \(store.nextTakeNumber(for: script.id))", systemImage: "record.circle")
                .monospacedDigit()
                .frame(maxWidth: .infinity)
        }
        .witnessProminent()
        .disabled(store.phase.isActivelyRecording)
        .accessibilityIdentifier("script.record")
        .modifier(ScriptBottomButtonLayout())
    }

    // MARK: Leaving

    private func leave() {
        leaving = script
        if router.activeSheet == .library {
            if router.libraryPath.last == .script(scriptID) { router.popLibrary() }
        } else if router.scriptsPath.last == .detail(scriptID) {
            router.scriptsPath.removeLast()
        }
    }
}

// MARK: - Header (shared with the import sheet)

struct ScriptHeader: View {
    let script: ScriptProject

    var body: some View {
        let facts = ScriptText.facts(for: script)

        VStack(alignment: .leading, spacing: 4) {
            Text(script.title)
                .font(.title2.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("script.title")
            if !facts.isEmpty {
                Text(facts)
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("script.facts")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ScriptNotes: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "note.text")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.subheadline)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Notes: \(text)")
    }
}


/// Lets the last lines of a shortened script fade out.
private struct ScriptFade: View {
    let isOn: Bool

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
            LinearGradient(colors: [.black, .black.opacity(isOn ? 0 : 1)], startPoint: .top, endPoint: .bottom)
                .frame(height: 64)
        }
    }
}

// MARK: - Take row

private struct ScriptTakeRow: View {
    let store: WitnessStore
    let take: RecordingBundle
    let number: Int
    let onOpen: () -> Void
    let onCircle: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var needsAttention: Bool { take.health != .clean || take.unfinished }

    private var length: String? {
        guard take.durationSeconds.isFinite, take.durationSeconds > 0 else { return nil }
        return Formatters.duration(take.durationSeconds)
    }

    /// Time today, then the day. Matches the Library.
    private var day: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(take.date) {
            return take.date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(take.date, equalTo: .now, toGranularity: .year) {
            return take.date.formatted(.dateTime.month(.abbreviated).day())
        }
        return take.date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private var facts: String {
        [length, day].compactMap { $0 }.joined(separator: " · ")
    }

    private var spoken: String {
        var parts = ["Take \(number)"]
        if let length { parts.append(length) }
        parts.append(day)
        if take.flagged { parts.append("Circled") }
        if needsAttention { parts.append("Needs attention") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onOpen) {
                HStack(spacing: 12) {
                    ScriptTakePicture(store: store, take: take)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Take \(number)")
                                .font(.body.weight(.medium))
                                .foregroundStyle(Color.primary)
                            if needsAttention {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.footnote)
                                    .foregroundStyle(WT.warn)
                            }
                        }
                        Text(facts)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .monospacedDigit()
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, onOpen)
            .accessibilityIdentifier("script.take.\(number)")

            Button(action: onCircle) {
                Image(systemName: take.flagged ? "star.fill" : "star")
                    .font(.body)
                    .foregroundStyle(take.flagged ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .animation(WT.motion(WT.quick, reduce: reduceMotion), value: take.flagged)
                    .frame(width: WT.hitMin, height: WT.hitMin)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(take.flagged ? "Remove circle from Take \(number)" : "Circle Take \(number)")
            .accessibilityIdentifier("script.take.\(number).star")
        }
        // The star's own padding already spaces it from the edge.
        .padding(.trailing, -12)
    }
}

private struct ScriptTakePicture: View {
    let store: WitnessStore
    let take: RecordingBundle

    @State private var image: UIImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(WT.row)
                        .overlay {
                            Image(systemName: take.hasVideo ? "film" : "waveform")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: 68, height: 44)
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1) }
            .accessibilityHidden(true)
            .task(id: take.primaryVideoURL ?? take.url) {
                let picture = await store.backend?.loadThumbnail(for: take, maxSize: 240)
                if !Task.isCancelled, let picture { image = picture }
            }
    }
}
