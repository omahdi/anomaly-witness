import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Scripts

/// Every saved script. RootView owns the navigation stack, so this view only adds its title, toolbar and search.
struct ScriptsListView: View {
    let store: WitnessStore
    let router: WitnessRouter
    var onClose: (() -> Void)? = nil

    private enum PresentedSheet: Identifiable {
        case newScript
        case edit(ScriptProject)
        case review(PendingScriptImport)

        var id: String {
            switch self {
            case .newScript: "new"
            case .edit(let script): "edit_\(script.id)"
            case .review(let pending): "review_\(pending.id.uuidString)"
            }
        }
    }

    private struct TakeCount {
        var total = 0
        var circled = 0
    }

    private static let fileTypes: [UTType] = [UTType(filenameExtension: "md") ?? .plainText, .plainText, .json]

    @State private var query = ""
    @State private var showArchived = false
    @State private var presented: PresentedSheet?
    @State private var deleting: ScriptProject?
    @State private var picksFiles = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hasArchived: Bool { store.scripts.contains(where: \.isArchived) }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Scripts")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
            .sheet(item: $presented) { sheet in
                sheetContent(sheet)
                    .presentationDetents([.large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(.dark)
                    .tint(WT.ink)
            }
            .fileImporter(
                isPresented: $picksFiles,
                allowedContentTypes: Self.fileTypes,
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls): importFiles(urls)
                case .failure(let error): store.showToast(error.localizedDescription)
                }
            }
            .modifier(ScriptDeletePrompt(store: store, script: $deleting))
            .task { await store.backend?.refreshScripts() }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: PresentedSheet) -> some View {
        switch sheet {
        case .newScript:
            ScriptEditorSheet(store: store) { saved in
                router.scriptsPath.append(.detail(saved.id))
            }
        case .edit(let script):
            ScriptEditorSheet(store: store, existing: script)
        case .review(let pending):
            ScriptImportSheet(store: store, router: router, pending: pending) { presented = nil }
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if let onClose {
            ToolbarItem(placement: .topBarLeading) {
                Button("Close", systemImage: "xmark", action: onClose)
                    .accessibilityIdentifier("scripts.close")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            moreMenu
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("New Script", systemImage: "plus") { presented = .newScript }
                .accessibilityIdentifier("scripts.new")
        }
    }

    private var moreMenu: some View {
        Menu {
            Button("Import File…", systemImage: "doc.badge.plus") { picksFiles = true }
                .accessibilityIdentifier("scripts.import")
            Button("Paste Script", systemImage: "doc.on.clipboard", action: pasteScript)
                .accessibilityIdentifier("scripts.paste")
            if hasArchived {
                Section {
                    Button(showArchived ? "Hide Archived" : "Show Archived", systemImage: "archivebox") {
                        setShowsArchived(!showArchived)
                    }
                    .accessibilityIdentifier("scripts.toggle_archived")
                }
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("scripts.more")
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if store.scripts.isEmpty {
            if store.isLoadingScripts {
                ProgressView()
                    .accessibilityLabel("Loading scripts")
            } else {
                emptyState
            }
        } else {
            results
                .searchable(text: $query, prompt: "Search scripts")
        }
    }

    @ViewBuilder
    private var results: some View {
        let isSearching = !trimmedQuery.isEmpty
        let shown = store.scripts.filter(matchesQuery)
        let current = shown.filter { !$0.isArchived }
        // A search always looks in the archive too.
        let archived = showArchived || isSearching ? shown.filter(\.isArchived) : []

        if !current.isEmpty || !archived.isEmpty {
            list(current: current, archived: archived)
        } else if isSearching {
            ContentUnavailableView.search(text: trimmedQuery)
        } else {
            onlyArchivedState
        }
    }

    private func list(current: [ScriptProject], archived: [ScriptProject]) -> some View {
        let counts = takeCounts
        let total = current.count + archived.count

        return List {
            if !current.isEmpty {
                Section {
                    ForEach(current) { row($0, counts[$0.id]) }
                }
            }
            if !archived.isEmpty {
                Section("Archived") {
                    ForEach(archived) { row($0, counts[$0.id]) }
                }
            }
            Section {
                Text(total == 1 ? "1 script" : "\(total) scripts")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    .accessibilityIdentifier("scripts.footer")
            }
        }
        .witnessSheetForm()
        .listSectionSpacing(.compact)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.backend?.refreshScripts() }
        .accessibilityIdentifier("scripts.list")
    }

    private func row(_ script: ScriptProject, _ count: TakeCount?) -> some View {
        NavigationLink(value: ScriptRoute.detail(script.id)) {
            ScriptRowView(
                script: script,
                takeCount: count?.total ?? 0,
                circledCount: count?.circled ?? 0,
                badge: isActive(script) ? "Active" : nil
            )
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !store.phase.isActivelyRecording {
                Button("Record", systemImage: "record.circle") { record(script) }
                    .tint(WT.tally)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // No destructive role here: the row must stay until the person confirms.
            Button("Delete", systemImage: "trash") { deleting = script }
                .tint(.red)
            Button(archiveTitle(script), systemImage: archiveSymbol(script)) { toggleArchived(script) }
                .tint(.gray)
        }
        .contextMenu {
            Button("Record Take \(store.nextTakeNumber(for: script.id))", systemImage: "record.circle") {
                record(script)
            }
            .disabled(store.phase.isActivelyRecording)
            Button("Edit", systemImage: "pencil") { presented = .edit(script) }
            Button(archiveTitle(script), systemImage: archiveSymbol(script)) { toggleArchived(script) }
            Divider()
            Button("Delete", systemImage: "trash", role: .destructive) { deleting = script }
        }
        .accessibilityIdentifier("scripts.row.\(script.id)")
    }

    // MARK: Empty states

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Scripts", systemImage: "text.alignleft")
        } description: {
            Text("Drop Markdown files into Witness/Scripts in Files.")
        } actions: {
            Button("New Script") { presented = .newScript }
                .witnessProminent()
                .accessibilityIdentifier("scripts.empty.new")
            HStack(spacing: 12) {
                Button("Import File") { picksFiles = true }
                    .accessibilityIdentifier("scripts.empty.import")
                Button("Paste", action: pasteScript)
                    .accessibilityIdentifier("scripts.empty.paste")
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("scripts.empty")
    }

    private var onlyArchivedState: some View {
        ContentUnavailableView {
            Label("No Active Scripts", systemImage: "archivebox")
        } actions: {
            Button("Show Archived") { setShowsArchived(true) }
                .buttonStyle(.glass)
                .controlSize(.large)
                .accessibilityIdentifier("scripts.empty.show_archived")
        }
    }

    // MARK: Data

    private var takeCounts: [String: TakeCount] {
        store.recordings.reduce(into: [:]) { counts, bundle in
            guard let id = bundle.scriptID else { return }
            counts[id, default: TakeCount()].total += 1
            if bundle.flagged { counts[id, default: TakeCount()].circled += 1 }
        }
    }

    private func matchesQuery(_ script: ScriptProject) -> Bool {
        let words = trimmedQuery.split(whereSeparator: \.isWhitespace)
        return words.allSatisfy { word in
            script.title.localizedStandardContains(word)
                || script.body.localizedStandardContains(word)
                || (script.notes?.localizedStandardContains(word) ?? false)
        }
    }

    private func isActive(_ script: ScriptProject) -> Bool {
        store.activeScriptID == script.id && store.setup.script.on
    }

    // MARK: Actions

    private func archiveTitle(_ script: ScriptProject) -> String {
        script.isArchived ? "Unarchive" : "Archive"
    }

    private func archiveSymbol(_ script: ScriptProject) -> String {
        script.isArchived ? "tray.and.arrow.up" : "archivebox"
    }

    private func setShowsArchived(_ shows: Bool) {
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { showArchived = shows }
    }

    private func toggleArchived(_ script: ScriptProject) {
        WT.hapticSelect()
        Task { await store.backend?.setScriptArchived(id: script.id, archived: !script.isArchived) }
    }

    private func record(_ script: ScriptProject) {
        WT.hapticLight()
        store.backend?.activateScriptForRecording(script)
        router.dismissAll()
    }

    private func pasteScript() {
        let pasteboard = UIPasteboard.general
        guard pasteboard.hasStrings else {
            store.showToast("Clipboard is empty")
            return
        }
        guard let text = pasteboard.string else {
            store.showToast("Paste wasn’t allowed")
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            store.showToast("Clipboard is empty")
            return
        }
        do {
            importDrafts(try ScriptText.drafts(fromPasted: text), source: "clipboard")
        } catch {
            store.showToast(error.localizedDescription)
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard let backend = store.backend, !urls.isEmpty else { return }
        Task {
            var drafts: [ScriptDraft] = []
            var problem: String?
            for url in urls {
                let hasAccess = url.startAccessingSecurityScopedResource()
                defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    drafts += try await backend.parseScriptFile(from: url)
                } catch {
                    problem = "\(url.lastPathComponent): \(error.localizedDescription)"
                }
            }
            if !drafts.isEmpty {
                let source = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) files"
                importDrafts(drafts, source: source, problem: problem)
            } else if let problem {
                store.showToast(problem)
            }
        }
    }

    /// Saves right away, unless that would replace a saved script. Then the person sees it first.
    private func importDrafts(_ drafts: [ScriptDraft], source: String, problem: String? = nil) {
        guard let backend = store.backend else { return }
        let savedIDs = Set(store.scripts.map(\.id))
        let replaces = drafts.contains { draft in
            guard let id = draft.scriptID else { return false }
            return savedIDs.contains(id)
        }
        if replaces {
            presented = .review(PendingScriptImport(drafts: drafts, sourceLabel: source))
            if let problem { store.showToast(problem) }
            return
        }
        Task {
            do {
                let saved = try await backend.importScriptDrafts(drafts)
                WT.hapticNotify(.success)
                if saved.count == 1, let script = saved.first {
                    store.showToast(problem ?? "Imported “\(script.title)”")
                    router.scriptsPath.append(.detail(script.id))
                } else {
                    store.showToast(problem ?? "Imported \(saved.count) scripts")
                }
            } catch {
                store.showToast(error.localizedDescription)
            }
        }
    }
}

// MARK: - Delete (shared with script detail)

struct ScriptDeletePrompt: ViewModifier {
    let store: WitnessStore
    @Binding var script: ScriptProject?
    /// Runs just before the script goes, so its own screen can step back.
    var willDelete: () -> Void = {}

    private var isPresented: Binding<Bool> {
        Binding(get: { script != nil }, set: { if !$0 { script = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert(
                script.map { "Delete “\($0.title)”?" } ?? "Delete Script?",
                isPresented: isPresented,
                presenting: script
            ) { script in
                Button("Delete", role: .destructive) {
                    willDelete()
                    Task { await store.backend?.deleteScript(id: script.id) }
                }
                .accessibilityIdentifier("script.delete.confirm")
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Recorded takes stay in your Library.")
            }
    }
}

// MARK: - Script text helpers

enum ScriptText {
    /// Reads pasted JSON or Markdown. A script may also open with a [cue], so only real JSON counts as JSON.
    static func drafts(fromPasted raw: String) throws -> [ScriptDraft] {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= ScriptDocumentParser.maxFileBytes else {
            throw ScriptError.payloadTooLarge(maxBytes: ScriptDocumentParser.maxFileBytes)
        }
        if text.hasPrefix("{") || text.hasPrefix("[") {
            let data = Data(text.utf8)
            if (try? JSONSerialization.jsonObject(with: data)) != nil {
                return try ScriptDocumentParser.parseJSON(data)
            }
        }
        return [draft(fromMarkdown: text)]
    }

    /// Markdown to draft, named after its first words when it has no title of its own.
    static func draft(fromMarkdown text: String) -> ScriptDraft {
        let untitled = ScriptDocumentParser.parseMarkdown("").title
        var draft = ScriptDocumentParser.parseMarkdown(text)
        if draft.title == untitled, let suggestion = suggestedTitle(for: draft.body) {
            draft.title = suggestion
        }
        return draft
    }

    static func suggestedTitle(for body: String) -> String? {
        let words = ScriptDocumentParser.parse(body).displayWords.prefix(6)
        let title = words.joined(separator: " ")
            .prefix(60)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        return title.isEmpty ? nil : title
    }

    static func wordCount(_ count: Int) -> String {
        count == 1 ? "1 word" : "\(count) words"
    }

    /// "~0:45 · 108 words · Front camera · 145 WPM"
    static func facts(for script: ScriptProject) -> String {
        let words = script.spokenWordCount
        var parts: [String] = []
        if words > 0 {
            let seconds = ScriptProject.estimatedSeconds(wordCount: words, wpm: script.effectiveWPM)
            parts.append(ScriptProject.formatReadTime(seconds: seconds))
            parts.append(wordCount(words))
        }
        if let camera = script.camera {
            parts.append(camera == .both ? "Both cameras" : "\(camera.label) camera")
        }
        if let wpm = script.wpm {
            parts.append("\(ScriptProject.clampWPM(wpm)) WPM")
        }
        if script.isArchived { parts.append("Archived") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Row

struct ScriptRowView: View {
    let script: ScriptProject
    /// nil leaves takes out, such as before a script is saved.
    var takeCount: Int? = nil
    var circledCount = 0
    var badge: String? = nil

    private var takes: String? {
        guard let takeCount else { return nil }
        switch takeCount {
        case 0: return "Not recorded"
        case 1: return "1 take"
        default: return "\(takeCount) takes"
        }
    }

    private func facts(seconds: Int) -> Text {
        let readTime = seconds > 0 ? ScriptProject.formatReadTime(seconds: seconds) : nil
        let lead = [readTime, takes].compactMap { $0 }.joined(separator: " · ")
        guard circledCount > 0 else {
            return Text(verbatim: [lead, script.camera?.label ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
        }
        let star = Text(Image(systemName: "star.fill")).font(.caption2)
        let camera = script.camera.map { " · \($0.label)" } ?? ""
        return Text("\(lead) · \(circledCount) \(star)\(camera)")
    }

    private func spoken(seconds: Int) -> String {
        var parts = [script.title]
        if let badge { parts.append(badge) }
        if seconds > 0 {
            let duration = Duration.seconds(seconds)
            parts.append("about " + duration.formatted(.units(allowed: [.minutes, .seconds], width: .wide)))
        }
        if let takes { parts.append(takes) }
        if circledCount > 0 { parts.append("\(circledCount) circled") }
        if let camera = script.camera { parts.append("\(camera.label) camera") }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let document = script.parsed
        let preview = document.openingPreview
        let seconds = ScriptProject.estimatedSeconds(wordCount: document.displayWords.count, wpm: script.effectiveWPM)

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(script.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.primary)
                if let badge {
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.white.opacity(0.14), in: .capsule)
                        .layoutPriority(1)
                }
            }
            if !preview.isEmpty {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            facts(seconds: seconds)
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, minHeight: WT.hitMin, alignment: .leading)
        .contentShape(.rect)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spoken(seconds: seconds))
    }
}

// MARK: - Formatted script

/// A script as it reads on the page: beat headings, spoken lines, and quieter [cues].
struct ScriptFormattedBodyView: View {
    let text: String
    var isCollapsed = false

    var body: some View {
        let paragraphs = ScriptDocumentParser.parse(text).paragraphs
        let isLarge = paragraphs.count > 200
        let visible = isLarge && isCollapsed ? Array(paragraphs.prefix(32)) : paragraphs
        let rows = ForEach(visible) { paragraph in
            Group {
                if paragraph.isHeading {
                    Text(Self.line(paragraph))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                } else {
                    Text(Self.line(paragraph))
                        .font(.body)
                        .lineSpacing(4)
                        .foregroundStyle(.primary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, topSpacing(paragraph, in: visible))
        }

        // The detail view uses the measured height to decide whether to offer expansion.
        Group {
            if isLarge && !isCollapsed {
                LazyVStack(alignment: .leading, spacing: 0) { rows }
            } else {
                VStack(alignment: .leading, spacing: 0) { rows }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func topSpacing(_ paragraph: ScriptParagraph, in all: [ScriptParagraph]) -> CGFloat {
        guard paragraph.id > 0 else { return 0 }
        if paragraph.isHeading { return 22 }
        return all[paragraph.id - 1].isHeading ? 5 : 10
    }

    private static func line(_ paragraph: ScriptParagraph) -> AttributedString {
        var line = AttributedString()
        for segment in paragraph.segments {
            var piece: AttributedString
            var hugsPrevious = false
            switch segment {
            case .heading(_, let title, _):
                piece = AttributedString(title)
            case .cue(let text, _, _):
                piece = AttributedString("[\(text)]")
                piece.swiftUI.font = Font.subheadline.italic()
                piece.swiftUI.foregroundColor = Color.white.opacity(0.50)
            case .spoken(let words, _):
                piece = AttributedString(words.joined(separator: " "))
                // "[cue], then" keeps its comma.
                hugsPrevious = words.first?.first.map { ".,;:!?)".contains($0) } ?? false
            }
            if !line.characters.isEmpty, !hugsPrevious { line += AttributedString(" ") }
            line += piece
        }
        return line
    }
}

// MARK: - Bottom buttons

/// Same placement as the button in Send to Mac.
struct ScriptBottomButtonLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 420)
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
    }
}

// MARK: - Editor

/// Writes a new script or changes a saved one. Nothing is saved until Save.
struct ScriptEditorSheet: View {
    let store: WitnessStore
    let existing: ScriptProject?
    let onSaved: (ScriptProject) -> Void

    private enum Field: Hashable { case title, script, notes }
    private enum Insertion { case beat, cue, ride, doors }

    private struct Fields: Equatable {
        var title = ""
        var script = ""
        var notes = ""
        var camera: ScriptCameraHint?
        var wpm: Int?
    }

    @State private var fields: Fields
    @State private var original: Fields
    @State private var selection: TextSelection?
    @State private var isSaving = false
    @State private var confirmsDiscard = false
    @State private var errorMessage: String?
    @FocusState private var focus: Field?

    @Environment(\.dismiss) private var dismiss

    init(
        store: WitnessStore,
        existing: ScriptProject? = nil,
        onSaved: @escaping (ScriptProject) -> Void = { _ in }
    ) {
        self.store = store
        self.existing = existing
        self.onSaved = onSaved
        var fields = Fields()
        if let existing {
            fields.title = existing.title
            fields.script = existing.body
            fields.notes = existing.notes ?? ""
            fields.camera = existing.camera
            fields.wpm = existing.wpm
        }
        _fields = State(initialValue: fields)
        _original = State(initialValue: fields)
    }

    private var hasChanges: Bool { fields != original }

    private var isBlank: Bool {
        Self.trimmed(fields.title).isEmpty && Self.trimmed(fields.script).isEmpty
    }

    private var hasError: Binding<Bool> {
        Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $fields.title)
                        .font(.headline)
                        .textInputAutocapitalization(.words)
                        .submitLabel(.next)
                        .focused($focus, equals: .title)
                        .onSubmit { focus = .script }
                        .accessibilityIdentifier("script.editor.title")
                }
                scriptSection
                Section("Notes") {
                    TextField("Props, framing, reminders", text: $fields.notes, axis: .vertical)
                        .lineLimit(1...8)
                        .focused($focus, equals: .notes)
                        .accessibilityLabel("Notes")
                        .accessibilityIdentifier("script.editor.notes")
                }
                deliverySection
            }
            .witnessSheetForm()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(existing == nil ? "New Script" : "Edit Script")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
        }
        .tint(WT.ink)
        .interactiveDismissDisabled(hasChanges || isSaving)
        .alert("Couldn’t Save Script", isPresented: hasError, presenting: errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .onAppear {
            if existing == nil, !hasChanges { focus = .title }
        }
    }

    // MARK: Fields

    private var scriptSection: some View {
        Section {
            TextEditor(text: $fields.script, selection: $selection)
                .lineSpacing(4)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 240, maxHeight: 420)
                .focused($focus, equals: .script)
                .overlay(alignment: .topLeading) {
                    if fields.script.isEmpty {
                        Text("Write or paste your script")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 8)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityLabel("Script")
                .accessibilityIdentifier("script.editor.body")
        } header: {
            Text("Script")
        } footer: {
            Text(length).monospacedDigit()
        }
    }

    private var deliverySection: some View {
        Section {
            Picker("Camera", selection: $fields.camera) {
                Text("None").tag(ScriptCameraHint?.none)
                ForEach(ScriptCameraHint.allCases) { camera in
                    Text(camera.label).tag(ScriptCameraHint?.some(camera))
                }
            }
            .accessibilityIdentifier("script.editor.camera")

            Picker("Pace", selection: $fields.wpm) {
                Text("Default").tag(Int?.none)
                ForEach(paces, id: \.self) { pace in
                    Text("\(pace) WPM").tag(Int?.some(pace))
                }
            }
            .monospacedDigit()
            .accessibilityIdentifier("script.editor.wpm")
        }
        .pickerStyle(.menu)
        .tint(.secondary)
    }

    /// Steps of 10, plus the script's own pace when it falls between them.
    private var paces: [Int] {
        var values = Set(stride(from: ScriptProject.minWPM, through: ScriptProject.maxWPM, by: 10))
        if let wpm = fields.wpm { values.insert(wpm) }
        if let wpm = original.wpm { values.insert(wpm) }
        return values.sorted()
    }

    private var length: String {
        let words = ScriptDocumentParser.parse(fields.script).displayWords.count
        guard words > 0 else { return "" }
        let wpm = ScriptProject.clampWPM(fields.wpm ?? ScriptProject.defaultWPM)
        let seconds = ScriptProject.estimatedSeconds(wordCount: words, wpm: wpm)
        return "\(ScriptText.wordCount(words)) · \(ScriptProject.formatReadTime(seconds: seconds))"
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Cancel") {
                if hasChanges { confirmsDiscard = true } else { dismiss() }
            }
            .disabled(isSaving)
            .accessibilityIdentifier("script.editor.cancel")
            .confirmationDialog(
                existing == nil ? "Discard this script?" : "Discard your changes?",
                isPresented: $confirmsDiscard,
                titleVisibility: .visible
            ) {
                Button("Discard", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button("Save", action: save)
                .fontWeight(.semibold)
                .disabled(isBlank || !hasChanges || isSaving)
                .accessibilityIdentifier("script.editor.save")
        }
        if focus == .script {
            ToolbarItem(placement: .keyboard) { insertMenu }
        }
        ToolbarSpacer(.flexible, placement: .keyboard)
        ToolbarItem(placement: .keyboard) {
            Button("Done") { focus = nil }
                .fontWeight(.semibold)
                .accessibilityIdentifier("script.editor.done")
        }
    }

    private var insertMenu: some View {
        Menu("Insert", systemImage: "plus") {
            Button("Beat", systemImage: "number") { insert(.beat) }
                .accessibilityIdentifier("script.editor.insert.beat")
            Button("Cue", systemImage: "curlybraces") { insert(.cue) }
                .accessibilityIdentifier("script.editor.insert.cue")
            Section("Light Cues") {
                Button("Start the practical light", systemImage: "lightbulb.max") { insert(.ride) }
                    .accessibilityIdentifier("script.editor.insert.ride")
                Button("Open the elevator doors", systemImage: "arrow.left.and.right") { insert(.doors) }
                    .accessibilityIdentifier("script.editor.insert.doors")
            }
        }
        .accessibilityIdentifier("script.editor.insert")
    }

    // MARK: Insert

    private func insert(_ item: Insertion) {
        let text = fields.script
        let range = insertionRange
        let head: String
        let tail: String

        switch item {
        case .cue:
            // Wraps the selected words, or leaves the cursor between the brackets.
            let before = String(text[..<range.lowerBound])
            let after = String(text[range.upperBound...])
            let words = Self.oneLine(text[range])
            let lead = before.last.map { $0.isWhitespace ? "" : " " } ?? ""
            let trail = after.first.map { $0.isWhitespace || $0.isPunctuation ? "" : " " } ?? ""
            head = before + lead + "[" + words + (words.isEmpty ? "" : "]")
            tail = (words.isEmpty ? "]" : "") + trail + after
        case .beat:
            let before = Self.trimmedEnd(text[..<range.lowerBound])
            let after = Self.trimmedStart(text[range.upperBound...])
            head = before + (before.isEmpty ? "" : "\n\n") + "## " + Self.oneLine(text[range])
            tail = after.isEmpty ? "" : "\n" + after
        case .ride, .doors:
            // Goes before the selection and never replaces it.
            let rawBefore = text[..<range.lowerBound]
            let rawAfter = text[range.lowerBound...]
            let before = Self.trimmedEnd(rawBefore)
            let gapBefore = rawBefore.reversed().prefix(while: \.isWhitespace).filter(\.isNewline).count
            let gapAfter = rawAfter.prefix(while: \.isWhitespace).filter(\.isNewline).count
            let lead = before.isEmpty ? "" : (gapBefore >= 2 ? "\n\n" : "\n")
            head = before + lead + (item == .ride ? "[ride]" : "[doors]") + "\n"
            tail = (gapAfter >= 2 ? "\n" : "") + Self.trimmedStart(rawAfter)
        }

        let updated = head + tail
        fields.script = updated
        let cursor = updated.index(updated.startIndex, offsetBy: head.count, limitedBy: updated.endIndex)
        selection = TextSelection(insertionPoint: cursor ?? updated.endIndex)
        WT.hapticSelect()
    }

    /// The cursor or selection, or the end when the editor has neither.
    private var insertionRange: Range<String.Index> {
        let text = fields.script
        guard let selection,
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

    private static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func oneLine(_ text: Substring) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func trimmedStart(_ text: Substring) -> String {
        String(text.drop(while: \.isWhitespace))
    }

    private static func trimmedEnd(_ text: Substring) -> String {
        var text = text
        while text.last?.isWhitespace == true { text.removeLast() }
        return String(text)
    }

    // MARK: Save

    private func save() {
        guard !isSaving, !isBlank, let backend = store.backend else { return }
        focus = nil
        isSaving = true
        Task {
            do {
                let saved = try await write(with: backend)
                WT.hapticNotify(.success)
                onSaved(saved)
                dismiss()
            } catch {
                isSaving = false
                errorMessage = error.localizedDescription
                WT.hapticNotify(.error)
            }
        }
    }

    private func write(with backend: any WitnessBackend) async throws -> ScriptProject {
        let title = Self.trimmed(fields.title)
        let notes = Self.trimmed(fields.notes)

        if let existing {
            // Start from the latest copy, so an archive or import made meanwhile is kept.
            var script = store.scripts.first { $0.id == existing.id } ?? existing
            script.title = title.isEmpty ? ScriptText.suggestedTitle(for: fields.script) ?? existing.title : title
            script.body = fields.script
            script.notes = notes.isEmpty ? nil : notes
            script.camera = fields.camera
            script.wpm = fields.wpm
            script.updatedAt = .now
            return try await backend.saveScript(script)
        }

        guard !Self.trimmed(fields.script).isEmpty else {
            // Only a title so far. The words can come later.
            await backend.refreshScripts()
            return try await backend.saveScript(ScriptProject(
                id: unusedID(for: title), title: title, body: "",
                notes: notes.isEmpty ? nil : notes, camera: fields.camera, wpm: fields.wpm
            ))
        }

        var draft = ScriptDraft(title: title, body: fields.script)
        if title.isEmpty {
            // Whole Markdown files get pasted here too, so use their own title and details.
            draft = ScriptText.draft(fromMarkdown: fields.script)
            draft.scriptID = nil
        }
        if !notes.isEmpty { draft.notes = notes }
        if let camera = fields.camera { draft.camera = camera }
        if let wpm = fields.wpm { draft.wpm = wpm }
        guard let saved = try await backend.importScriptDrafts([draft]).first else {
            throw ScriptError.emptyScript
        }
        return saved
    }

    private func unusedID(for title: String) -> String {
        let taken = Set(store.scripts.map { $0.id.lowercased() })
        let base = ScriptDocumentParser.slugify(title)
        var candidate = base
        var suffix = 2
        while taken.contains(candidate) {
            candidate = "\(base)-\(suffix)"
            suffix += 1
        }
        return candidate
    }
}
