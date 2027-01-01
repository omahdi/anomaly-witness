import SwiftUI
import UIKit
import QuickLookThumbnailing

// MARK: - Library

/// Every recording, as posters or a list. RootView owns the navigation stack, so this view only adds
/// its title, toolbar and search.
struct LibraryView: View {
    let store: WitnessStore
    @Bindable var router: WitnessRouter

    @AppStorage(WitnessRouter.libraryListKey) private var showsList = false
    @State private var query = ""
    @State private var refinement: LibraryRefinement = .none
    @State private var prompt = RecordingPromptState()
    @State private var confirmsDeleteEmpty = false
    @State private var isDeletingEmpty = false
    @State private var asksProjectName = false
    @State private var projectName = ""

    #if DEBUG || targetEnvironment(simulator)
    @State private var isSeedingDemo = false
    #endif

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showsProjects: Bool { router.librarySection == .projects }
    private var showsScripts: Bool { !showsProjects && router.libraryFilter == .scripts }

    private var isEmptyLibrary: Bool {
        store.recordings.isEmpty && store.projectSummaries.isEmpty && store.scripts.isEmpty
            && router.libraryFilter == .all
    }

    /// A search matches a project by its name or by any recording inside it.
    private var shownProjects: [ProjectSummary] {
        let tokens = searchTokens
        guard !tokens.isEmpty else { return store.projectSummaries }
        return store.projectSummaries.filter { summary in
            tokens.allSatisfy { token in
                summary.project.name.localizedCaseInsensitiveContains(token)
                    || summary.recordings.contains { matches(token, $0) }
            }
        }
    }

    private var searchPrompt: String {
        if showsProjects { return "Search projects" }
        return showsScripts ? "Search scripts" : "Search recordings"
    }

    private var emptyCount: Int {
        store.recordings.reduce(0) { $0 + (BundleLibrary.isEmptyBundle($1) ? 1 : 0) }
    }

    private var shownRecordings: [RecordingBundle] {
        let tokens = searchTokens
        return store.recordings
            .filter { bundle in
                router.libraryFilter.matches(bundle)
                    && refinement.matches(bundle)
                    && tokens.allSatisfy { matches($0, bundle) }
            }
            .sorted { lhs, rhs in
                if lhs.date != rhs.date { return lhs.date > rhs.date }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedDescending
            }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .top, spacing: 0) {
                // Any filter but All keeps its way back, even with nothing to show.
                if !showsProjects, !store.recordings.isEmpty || !store.scripts.isEmpty || router.libraryFilter != .all {
                    filterBar
                }
            }
            .overlay(alignment: .top) { LibraryToast(store: store) }
            .navigationTitle("Library")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: Text(searchPrompt))
            .toolbar { toolbarContent }
            .modifier(RecordingPrompts(store: store, state: $prompt))
            .alert("Delete Empty Recordings?", isPresented: $confirmsDeleteEmpty) {
                Button("Delete", role: .destructive) { deleteEmpty() }
                Button("Cancel", role: .cancel) {}
            }
            .alert("New Project", isPresented: $asksProjectName) {
                TextField("Name", text: $projectName)
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("library.new_project.name")
                Button("Cancel", role: .cancel) {}
                Button("Create") { createProject() }
            }
            .task {
                store.backend?.refreshStorageTargets()
                await store.backend?.refreshLibrary()
            }
            .task { await store.backend?.refreshScripts() }
            .onChange(of: store.recordings) { _, recordings in
                leaveMissingRecordings(recordings)
            }
            .onChange(of: store.scripts) { old, scripts in
                leaveDeletedScripts(old, scripts)
            }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close", systemImage: "xmark") {
                router.activeSheet = nil
            }
            .accessibilityIdentifier("library.close")
        }
        if !isEmptyLibrary {
            ToolbarItem(placement: .principal) {
                Picker("Show", selection: $router.librarySection.animation(WT.motion(WT.quick, reduce: reduceMotion))) {
                    ForEach(LibrarySection.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("library.section")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            moreMenu
        }
    }

    private var moreMenu: some View {
        let empties = emptyCount

        return Menu {
            if showsProjects {
                Button("New Project", systemImage: "plus") {
                    projectName = ""
                    asksProjectName = true
                }
                .accessibilityIdentifier("library.new_project")
            }

            if !showsProjects, !showsScripts {
                Picker("View As", selection: $showsList.animation(WT.motion(WT.quick, reduce: reduceMotion))) {
                    Label("Grid", systemImage: "square.grid.2x2").tag(false)
                    Label("List", systemImage: "list.bullet").tag(true)
                }
                .pickerStyle(.inline)
            }

            if !showsProjects {
                Picker("Show Only", systemImage: "line.3.horizontal.decrease", selection: $refinement) {
                    ForEach(LibraryRefinement.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .pickerStyle(.menu)
            }

            if store.storageTargets.count > 1 {
                storageMenu
            }

            Section {
                Button(showsScripts ? "Manage Scripts" : "Scripts", systemImage: "text.alignleft") {
                    router.openScripts()
                }
                .accessibilityIdentifier("library.open_scripts")
                Button("Send to Mac", systemImage: "laptopcomputer.and.iphone") {
                    router.openOffload(nil)
                }
                .accessibilityIdentifier("library.offload")
            }

            if empties > 0 {
                Section {
                    Button("Delete Empty Recordings", systemImage: "trash", role: .destructive) {
                        confirmsDeleteEmpty = true
                    }
                    .disabled(isDeletingEmpty)
                    .accessibilityIdentifier("library.delete_empty")
                }
            }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .accessibilityIdentifier("library.more")
    }

    private var storageMenu: some View {
        Menu("Location", systemImage: "externaldrive") {
            ForEach(store.storageTargets) { target in
                let isCurrent = target.id == store.activeStorageTarget?.id
                let isSelectable = target.kind != .avExternal || target.url != nil
                Button {
                    guard !isCurrent else { return }
                    WT.hapticSelect()
                    store.backend?.selectStorageTarget(id: target.id)
                    Task { await store.backend?.refreshLibrary() }
                } label: {
                    if isCurrent { Image(systemName: "checkmark") }
                    Text(target.name)
                    Text(storageDetail(target, isSelectable: isSelectable))
                }
                .disabled(!isCurrent && (!target.isConnected || !isSelectable))
            }
        }
        .accessibilityIdentifier("library.storage")
    }

    private func storageDetail(_ target: StorageTarget, isSelectable: Bool) -> String {
        if !isSelectable { return "Add this drive in Settings" }
        return target.isConnected ? "\(Formatters.bytes(target.freeBytes)) free" : "Not connected"
    }

    // MARK: Filters

    private var filterBar: some View {
        VStack(spacing: 0) {
            Picker("Show", selection: $router.libraryFilter.animation(WT.motion(WT.quick, reduce: reduceMotion))) {
                ForEach(LibraryFilter.allCases) { item in
                    Text(item.label).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("library.filter")

            if refinement != .none {
                Button {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { refinement = .none }
                } label: {
                    HStack(spacing: 6) {
                        Text("Showing only: \(refinement.label)")
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .font(.footnote.weight(.medium))
                    .frame(minHeight: WT.hitMin)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Showing only \(refinement.label). Show everything")
                .accessibilityIdentifier("library.refinement.clear")
            }
        }
        .frame(maxWidth: 480)
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, refinement == .none ? 8 : 0)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if showsProjects {
            projectsContent
        } else if showsScripts {
            scriptsContent
        } else {
            recordingsContent(shownRecordings)
        }
    }

    @ViewBuilder
    private var projectsContent: some View {
        let shown = shownProjects
        if !shown.isEmpty {
            ProjectList(store: store, router: router, summaries: shown) { notices }
        } else if !trimmedQuery.isEmpty {
            noMatches
        } else if store.isLoadingLibrary {
            ProgressView()
                .accessibilityLabel("Loading projects")
        } else {
            emptyLibrary
        }
    }

    private func createProject() {
        let name = projectName
        Task {
            guard let project = await store.backend?.createProject(name: name) else { return }
            router.openProject(project.id)
        }
    }

    @ViewBuilder
    private func recordingsContent(_ shown: [RecordingBundle]) -> some View {
        if store.recordings.isEmpty {
            if store.isLoadingLibrary {
                ProgressView()
                    .accessibilityLabel("Loading recordings")
                    .accessibilityIdentifier("library.loading")
            } else {
                emptyLibrary
            }
        } else if shown.isEmpty {
            noMatches
        } else if showsList {
            list(shown)
        } else {
            grid(shown)
        }
    }

    private func grid(_ shown: [RecordingBundle]) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                notices

                LazyVGrid(
                    columns: PosterCard.columns(dynamicTypeSize: dynamicTypeSize, verticalSizeClass: verticalSizeClass),
                    spacing: 20
                ) {
                    ForEach(shown) { bundle in
                        PosterButton(store: store, router: router, bundle: bundle, prompt: $prompt)
                    }
                }

                footer(shown)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.backend?.refreshLibrary() }
        .accessibilityIdentifier("library.grid")
    }

    private func list(_ shown: [RecordingBundle]) -> some View {
        List {
            Group {
                notices

                ForEach(shown) { bundle in
                    row(bundle)
                        .listRowSeparator(bundle.id == shown.first?.id ? .hidden : .automatic, edges: .top)
                }

                footer(shown)
                    .listRowSeparator(.hidden)
            }
            .listRowBackground(Color.clear)
        }
        .listStyle(.plain)
        .witnessSheetForm()
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.backend?.refreshLibrary() }
        .accessibilityIdentifier("library.list")
    }

    private func row(_ bundle: RecordingBundle) -> some View {
        Button {
            router.pushTake(bundle)
        } label: {
            RecordingRow(store: store, bundle: bundle)
        }
        .buttonStyle(.plain)
        .contextMenu { RecordingActions(store: store, router: router, bundle: bundle, prompt: $prompt) }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            CircleTakeButton(store: store, bundle: bundle)
                .tint(.gray)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            // No destructive role here: the row must stay until the person confirms.
            Button("Delete", systemImage: "trash") { prompt.deleting = bundle }
                .tint(.red)
            Button("Export", systemImage: "square.and.arrow.up") { router.openExport(bundle) }
                .tint(.gray)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(RecordingFacts(bundle, setup: store.setupMode).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("library.row.\(bundle.name)")
    }

    private func footer(_ shown: [RecordingBundle]) -> some View {
        let bytes = shown.reduce(Int64(0)) { $0 + max(0, $1.sizeBytes) }
        return Text("\(shown.count) \(shown.count == 1 ? "recording" : "recordings") · \(Formatters.bytes(bytes))")
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .accessibilityIdentifier("library.footer")
    }

    // MARK: Scripts

    private var searchTokens: [String] {
        trimmedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Saved scripts with their takes, then takes whose script has been deleted.
    private var scriptGroups: (saved: [ScriptGroup], removed: [ScriptGroup]) {
        let tokens = searchTokens
        let linked = Dictionary(grouping: store.recordings.filter { $0.scriptID != nil }) { $0.scriptID ?? "" }

        func group(_ id: String, script: ScriptProject?) -> ScriptGroup? {
            let takes = ScriptTakeHelper.takes(for: id, in: linked[id] ?? [])
            let shown = takes.filter { refinement.matches($0) }
            guard refinement == .none || !shown.isEmpty else { return nil }
            let title = script?.title ?? takes.last?.scriptTitle ?? "Script"
            var words: [String] = [title, script?.body ?? "", script?.notes ?? ""]
            for take in takes {
                words.append(take.displayTitle(for: store.setupMode))
                words.append(take.notes)
            }
            guard tokens.allSatisfy({ token in
                words.contains { $0.localizedCaseInsensitiveContains(token) }
            }) else { return nil }
            return ScriptGroup(id: id, title: title, script: script, takes: takes, shownTakes: shown)
        }

        let saved = store.scripts.filter { !$0.isArchived }.compactMap { group($0.id, script: $0) }
        // Until scripts have loaded, every linked take would look like it lost its script.
        guard !(store.isLoadingScripts && store.scripts.isEmpty) else { return (saved, []) }
        let known = Set(store.scripts.map(\.id))
        let removed = linked.keys
            .filter { !known.contains($0) }
            .compactMap { group($0, script: nil) }
            .sorted { lhs, rhs in
                let left = lhs.takes.map(\.date).max() ?? .distantPast
                let right = rhs.takes.map(\.date).max() ?? .distantPast
                return left == right ? lhs.id < rhs.id : left > right
            }
        return (saved, removed)
    }

    @ViewBuilder
    private var scriptsContent: some View {
        let groups = scriptGroups
        if !groups.saved.isEmpty || !groups.removed.isEmpty {
            scriptShelves(saved: groups.saved, removed: groups.removed)
        } else if !trimmedQuery.isEmpty || refinement != .none {
            noMatches
        } else if store.isLoadingScripts {
            ProgressView()
                .accessibilityLabel("Loading scripts")
        } else {
            noScripts
        }
    }

    private func scriptShelves(saved: [ScriptGroup], removed: [ScriptGroup]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                notices
                    .padding(.horizontal, 16)

                ForEach(saved) { scriptShelf($0) }

                if !removed.isEmpty {
                    Text("Removed Scripts")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(removed) { scriptShelf($0) }
                }

                scriptsFooter(saved: saved, removed: removed)
            }
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .refreshable {
            await store.backend?.refreshLibrary()
            await store.backend?.refreshScripts()
        }
        .accessibilityIdentifier("library.scripts")
    }

    private func scriptShelf(_ group: ScriptGroup) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let script = group.script {
                Button {
                    router.libraryPath.append(.script(script.id))
                } label: {
                    HStack(spacing: 12) {
                        scriptHeader(group)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(group.spoken)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("library.script.\(script.id)")
                .padding(.horizontal, 16)

                if group.takes.isEmpty {
                    unrecordedRow(script)
                        .padding(.horizontal, 16)
                }
            } else {
                scriptHeader(group)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(group.spoken)
                    .padding(.horizontal, 16)
            }

            if !group.shownTakes.isEmpty {
                takeStrip(group.shownTakes)
            }
        }
    }

    private func scriptHeader(_ group: ScriptGroup) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(group.title)
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            group.factLine
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: WT.hitMin, alignment: .leading)
    }

    private func unrecordedRow(_ script: ScriptProject) -> some View {
        HStack(spacing: 12) {
            Text(script.openingPreview)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                store.backend?.activateScriptForRecording(script)
                router.dismissAll()
            } label: {
                Text("Record")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.quaternary, in: .capsule)
                    .frame(minHeight: WT.hitMin)
                    .contentShape(.rect)
            }
            .buttonStyle(WitnessPressStyle())
            .disabled(store.phase.isBusy)
            .accessibilityLabel("Record \(script.title)")
            .accessibilityIdentifier("library.script.record.\(script.id)")
        }
    }

    private func takeStrip(_ takes: [RecordingBundle]) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(alignment: .top, spacing: 10) {
                ForEach(takes) { bundle in
                    Button {
                        router.pushTake(bundle)
                    } label: {
                        ScriptTakeTile(store: store, bundle: bundle)
                    }
                    .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
                    .contextMenu { RecordingActions(store: store, router: router, bundle: bundle, prompt: $prompt) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(RecordingFacts(bundle, setup: store.setupMode).spoken)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityIdentifier("library.script.take.\(bundle.name)")
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollIndicators(.hidden)
    }

    private func scriptsFooter(saved: [ScriptGroup], removed: [ScriptGroup]) -> some View {
        let takes = (saved + removed).reduce(0) { $0 + $1.shownTakes.count }
        var parts: [String] = []
        if !saved.isEmpty { parts.append("\(saved.count) \(saved.count == 1 ? "script" : "scripts")") }
        if takes > 0 { parts.append("\(takes) \(takes == 1 ? "take" : "takes")") }
        return Text(parts.joined(separator: " · "))
            .font(.footnote)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .accessibilityIdentifier("library.scripts.footer")
    }

    private var noScripts: some View {
        ContentUnavailableView {
            Label("No Scripts", systemImage: "text.alignleft")
        } description: {
            Text("Takes you record with a script are grouped under it.")
        } actions: {
            Button("Open Scripts") { router.openScripts() }
                .witnessProminent()
                .accessibilityIdentifier("library.scripts.open")
        }
        .accessibilityIdentifier("library.scripts.empty")
    }

    // MARK: Notices

    /// Shown only when there is something to act on.
    @ViewBuilder
    private var notices: some View {
        if let storageWarning {
            LibraryNotice(symbol: "externaldrive.badge.exclamationmark", text: storageWarning)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("library.storage_warning")
        }
        if !store.recoveries.isEmpty {
            LibraryNotice(
                symbol: "arrow.counterclockwise",
                text: store.recoveries.count == 1
                    ? "1 recording was recovered after an interruption."
                    : "\(store.recoveries.count) recordings were recovered after an interruption.",
                onDismiss: {
                    withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                        store.recoveries.removeAll()
                    }
                }
            )
            .listRowSeparator(.hidden)
            .accessibilityIdentifier("library.recovery")
        }
    }

    private var storageWarning: String? {
        guard let target = store.activeStorageTarget else { return nil }
        if !target.isConnected { return "\(target.name) isn’t connected." }
        let lowSpace: Int64 = 5_000_000_000
        guard target.totalBytes > 0, target.freeBytes < lowSpace else { return nil }
        let place = target.kind == .internalDisk ? "this iPhone" : target.name
        return "Only \(Formatters.bytes(target.freeBytes)) left on \(place)."
    }

    // MARK: Empty states

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label(showsProjects ? "No projects yet" : "No recordings yet", systemImage: "film.stack")
        } description: {
            if showsProjects { Text("Your first take starts one.") }
        } actions: {
            Button("Start Recording") { router.activeSheet = nil }
                .witnessProminent()
                .accessibilityIdentifier("library.start")

            #if DEBUG || targetEnvironment(simulator)
            Button(isSeedingDemo ? "Loading Demo Takes…" : "Load Demo Takes") { seedDemo() }
                .buttonStyle(.glass)
                .controlSize(.large)
                .disabled(isSeedingDemo)
                .accessibilityIdentifier("library.seed_demo")
            #endif
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library.empty")
    }

    private var noMatches: some View {
        ContentUnavailableView {
            if !trimmedQuery.isEmpty {
                Label("No results for “\(trimmedQuery)”", systemImage: "magnifyingglass")
            } else {
                Label(showsScripts ? "No matching scripts" : "No matching recordings", systemImage: "square.stack")
            }
        } actions: {
            Button(showsProjects ? "Show All Projects" : showsScripts ? "Show All Scripts" : "Show All Recordings") {
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
                    query = ""
                    if !showsProjects, !showsScripts { router.libraryFilter = .all }
                    refinement = .none
                }
            }
            .accessibilityIdentifier("library.clear_filters")
        }
        .accessibilityIdentifier("library.empty_filtered")
    }

    // MARK: Actions

    private func deleteEmpty() {
        guard !isDeletingEmpty else { return }
        isDeletingEmpty = true
        Task {
            let removed = await store.backend?.deleteEmptyRecordings() ?? 0
            isDeletingEmpty = false
            store.showToast(removed == 1 ? "Deleted 1 empty recording" : "Deleted \(removed) empty recordings")
        }
    }

    /// Steps back when an open recording has gone, such as after Delete or unplugging a drive.
    private func leaveMissingRecordings(_ recordings: [RecordingBundle]) {
        guard !store.isLoadingLibrary, !router.libraryPath.isEmpty else { return }
        let ids = Set(recordings.map(\.id))
        leaveRoutes { route in
            switch route {
            case .take(let bundle), .files(let bundle): !ids.contains(bundle.id)
            // A project page follows its own project.
            case .script, .project: false
            }
        }
    }

    /// Steps back when an open script has been deleted.
    private func leaveDeletedScripts(_ old: [ScriptProject], _ new: [ScriptProject]) {
        guard !router.libraryPath.isEmpty else { return }
        let deleted = Set(old.map(\.id)).subtracting(new.map(\.id))
        leaveRoutes { route in
            if case .script(let id) = route { return deleted.contains(id) }
            return false
        }
    }

    /// Goes back to the screen before the first one that is gone.
    private func leaveRoutes(where isGone: (LibraryRoute) -> Bool) {
        guard let index = router.libraryPath.firstIndex(where: isGone) else { return }
        router.libraryPath = Array(router.libraryPath.prefix(index))
    }

    #if DEBUG || targetEnvironment(simulator)
    private func seedDemo() {
        guard !isSeedingDemo else { return }
        isSeedingDemo = true
        Task {
            await store.backend?.seedDemoBundlesIfNeeded(force: true)
            await store.backend?.refreshLibrary()
            isSeedingDemo = false
        }
    }
    #endif

    private func matches(_ token: String, _ bundle: RecordingBundle) -> Bool {
        let words = [
            bundle.displayTitle(for: store.setupMode), bundle.contentsLine, bundle.slateCode ?? "",
            bundle.notes, bundle.name, bundle.formatSummary, bundle.scriptTitle ?? "", bundle.scriptID ?? "",
        ]
        return words.contains { $0.localizedCaseInsensitiveContains(token) }
    }

    /// True when the audio folder holds a real sound file, such as a wild track with no flag of its own.
    static func hasAudioStems(in bundle: RecordingBundle) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: bundle.url.appending(path: "audio"),
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        )) ?? []
        return files.contains { file in
            guard ["wav", "caf"].contains(file.pathExtension.lowercased()),
                  let values = try? file.resourceValues(forKeys: keys) else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) > 44
        }
    }
}

// MARK: - Filters

/// Less common filters, kept in the menu.
private enum LibraryRefinement: String, CaseIterable, Identifiable {
    case none, sound, circled, attention

    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: "Everything"
        case .sound: "Sound"
        case .circled: "Circled"
        case .attention: "Needs Attention"
        }
    }

    @MainActor
    func matches(_ bundle: RecordingBundle) -> Bool {
        switch self {
        case .none: true
        case .sound: bundle.hasRoomTone || bundle.hasIR || LibraryView.hasAudioStems(in: bundle)
        case .circled: bundle.flagged
        case .attention: RecordingFacts.needsAttention(bundle)
        }
    }
}

// MARK: - Actions

/// The same actions for posters, rows and script takes.
struct RecordingActions: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    @Binding var prompt: RecordingPromptState

    var body: some View {
        Button("Export", systemImage: "square.and.arrow.up") { router.openExport(bundle) }
        Button("Send to Mac", systemImage: "laptopcomputer.and.iphone") { router.openOffload(bundle) }
        CircleTakeButton(store: store, bundle: bundle)
        Button("Rename", systemImage: "pencil") { prompt.rename(bundle, setup: store.setupMode) }
        Button("Move to Project", systemImage: "rectangle.stack") { prompt.moving = bundle }
        Divider()
        Button("Delete", systemImage: "trash", role: .destructive) { prompt.deleting = bundle }
    }
}

private struct CircleTakeButton: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    var body: some View {
        Button(
            bundle.flagged ? "Remove Circle" : "Circle Take",
            systemImage: bundle.flagged ? "star.slash" : "star"
        ) {
            WT.hapticSelect()
            Task { await store.backend?.toggleFlag(bundle) }
        }
    }
}

// MARK: - Facts shared by posters and rows

struct RecordingFacts {
    let bundle: RecordingBundle
    let title: String

    init(_ bundle: RecordingBundle, setup: AppSetupMode) {
        self.bundle = bundle
        title = bundle.displayTitle(for: setup)
    }

    static func needsAttention(_ bundle: RecordingBundle) -> Bool {
        bundle.health != .clean || bundle.unfinished
    }

    /// Keeps "Take 2" in view when a long script title is cut.
    var truncation: Text.TruncationMode { bundle.scriptID == nil ? .tail : .middle }

    var length: String? {
        guard bundle.durationSeconds.isFinite, bundle.durationSeconds > 0 else { return nil }
        return Formatters.duration(bundle.durationSeconds)
    }

    /// Bottom corner of a poster: what it is, or how long it runs.
    var badge: String? {
        if bundle.isScan { return "3D" }
        if bundle.isLightOnly { return "Light" }
        return length
    }

    var day: String { Self.day(bundle.date) }

    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    var factLine: String {
        [length, Formatters.bytes(bundle.sizeBytes), day].compactMap { $0 }.joined(separator: " · ")
    }

    var spoken: String {
        var words = [title, bundle.contentsLine]
        if let length { words.append(length) }
        words.append(Formatters.bytes(bundle.sizeBytes))
        words.append(day)
        if bundle.flagged { words.append("Circled") }
        if Self.needsAttention(bundle) { words.append("Needs attention") }
        return words.joined(separator: ", ")
    }
}

// MARK: - Script groups

/// One script and the takes recorded for it.
private struct ScriptGroup: Identifiable {
    let id: String
    let title: String
    /// nil once the script has been deleted. Its takes stay.
    let script: ScriptProject?
    let takes: [RecordingBundle]
    /// The takes left after Show Only.
    let shownTakes: [RecordingBundle]

    private var circledCount: Int {
        takes.reduce(0) { $0 + ($1.flagged ? 1 : 0) }
    }

    private var facts: String {
        let count = takes.isEmpty ? "Not recorded" : "\(takes.count) \(takes.count == 1 ? "take" : "takes")"
        return [script?.estimatedReadTimeLabel, count].compactMap { $0 }.joined(separator: " · ")
    }

    /// "~0:45 · 3 takes · 1 ★"
    var factLine: Text {
        let circled = circledCount
        guard circled > 0 else { return Text(facts) }
        return Text("\(facts) · \(circled) \(Image(systemName: "star.fill"))")
    }

    var spoken: String {
        let circled = circledCount
        return [title, facts, circled > 0 ? "\(circled) circled" : nil].compactMap { $0 }.joined(separator: ", ")
    }
}

private struct ScriptTakeTile: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    @ScaledMetric(relativeTo: .footnote) private var width: CGFloat = 129

    var body: some View {
        let facts = RecordingFacts(bundle, setup: store.setupMode)

        VStack(alignment: .leading, spacing: 6) {
            RecordingPicture(store: store, bundle: bundle, cornerRadius: 12) {
                PosterMarks(bundle: bundle, badge: facts.badge)
            }
            .aspectRatio(4.0 / 3.0, contentMode: .fit)

            Text(bundle.scriptTakeNumber.map { "Take \($0)" } ?? facts.title)
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 2)
        }
        .frame(width: width)
        .contentShape(.rect)
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Poster

/// A poster that opens its take, in All recordings and on a project's page.
struct PosterButton: View {
    let store: WitnessStore
    let router: WitnessRouter
    let bundle: RecordingBundle
    @Binding var prompt: RecordingPromptState

    var body: some View {
        Button {
            router.pushTake(bundle)
        } label: {
            PosterCard(store: store, bundle: bundle)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
        .contextMenu { RecordingActions(store: store, router: router, bundle: bundle, prompt: $prompt) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(RecordingFacts(bundle, setup: store.setupMode).spoken)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("library.card.\(bundle.name)")
    }
}

struct PosterCard: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    static func columns(dynamicTypeSize: DynamicTypeSize, verticalSizeClass: UserInterfaceSizeClass?) -> [GridItem] {
        let gap: CGFloat = 14
        if dynamicTypeSize.isAccessibilitySize {
            return [GridItem(.flexible(), spacing: gap)]
        }
        // Two big posters in portrait, three or four in landscape.
        let minimum: CGFloat = verticalSizeClass == .compact ? 190 : 150
        return [GridItem(.adaptive(minimum: minimum, maximum: 320), spacing: gap, alignment: .top)]
    }

    var body: some View {
        let facts = RecordingFacts(bundle, setup: store.setupMode)

        VStack(alignment: .leading, spacing: 8) {
            RecordingPicture(store: store, bundle: bundle, cornerRadius: 16) {
                PosterMarks(bundle: bundle, badge: facts.badge)
            }
            .aspectRatio(4.0 / 3.0, contentMode: .fit)

            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(facts.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .truncationMode(facts.truncation)
                    Spacer(minLength: 0)
                    Text(facts.day)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                }
                Text(bundle.contentsLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .contentShape(.rect)
        .contentShape(.contextMenuPreview, .rect(cornerRadius: 16, style: .continuous))
    }
}

/// Length and state over the bottom of a poster, on a soft scrim so they read over any picture.
struct PosterMarks: View {
    let bundle: RecordingBundle
    let badge: String?

    private var hasMarks: Bool {
        badge != nil || bundle.flagged || RecordingFacts.needsAttention(bundle)
    }

    var body: some View {
        if hasMarks {
            HStack(spacing: 6) {
                if bundle.flagged {
                    Image(systemName: "star.fill")
                        .foregroundStyle(.white)
                }
                if RecordingFacts.needsAttention(bundle) {
                    AttentionMark(grade: bundle.health)
                }
                Spacer(minLength: 0)
                if let badge {
                    Text(badge)
                        .monospacedDigit()
                        .foregroundStyle(.white)
                }
            }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.top, 22)
            .padding(.bottom, 8)
            .background {
                LinearGradient(colors: [.clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
    }
}

private struct AttentionMark: View {
    let grade: HealthGrade

    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .foregroundStyle(grade == .drops ? WT.tally : WT.caution)
    }
}

// MARK: - Row

private struct RecordingRow: View {
    let store: WitnessStore
    let bundle: RecordingBundle

    var body: some View {
        let facts = RecordingFacts(bundle, setup: store.setupMode)

        HStack(spacing: 14) {
            RecordingPicture(store: store, bundle: bundle, cornerRadius: 10) { EmptyView() }
                .frame(width: 84, height: 56)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(facts.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .truncationMode(facts.truncation)
                    if bundle.flagged {
                        Image(systemName: "star.fill")
                            .foregroundStyle(Color.primary)
                    }
                    if RecordingFacts.needsAttention(bundle) {
                        AttentionMark(grade: bundle.health)
                    }
                }
                .imageScale(.small)
                Text(bundle.contentsLine)
                Text(facts.factLine)
                    .monospacedDigit()
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
    }
}

// MARK: - Picture

struct RecordingPicture<Marks: View>: View {
    let store: WitnessStore
    let bundle: RecordingBundle
    let cornerRadius: CGFloat
    @ViewBuilder let marks: () -> Marks

    @Environment(\.libraryZoom) private var zoom
    @State private var loaded: (key: String, image: UIImage)?

    private var key: String { PosterCache.key(for: bundle) }

    private var image: UIImage? {
        if let loaded, loaded.key == key { return loaded.image }
        return PosterCache.shared.image(forKey: key)
    }

    private var symbol: String {
        if bundle.isScan { return "cube" }
        if bundle.hasVideo { return "film" }
        if bundle.isLightOnly { return "sun.max" }
        if bundle.hasDepth { return "square.3.layers.3d" }
        return "waveform"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Rectangle()
                        .fill(.quaternary)
                        .overlay {
                            Image(systemName: symbol)
                                .font(.title2)
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .overlay { marks() }
            .clipShape(shape)
            .overlay { shape.strokeBorder(Color.white.opacity(0.10), lineWidth: 1) }
            .modifier(ZoomSource(id: bundle.id, namespace: zoom, cornerRadius: cornerRadius))
            .accessibilityHidden(true)
            .task(id: key) { await load() }
    }

    /// Cancelled by SwiftUI when the cell scrolls away.
    private func load() async {
        let key = key
        if let cached = PosterCache.shared.image(forKey: key) {
            loaded = (key, cached)
            return
        }
        var picture = await store.backend?.loadThumbnail(for: bundle, maxSize: 512)
        guard !Task.isCancelled else { return }
        if picture == nil { picture = await ModelPoster.make(for: bundle) }
        guard !Task.isCancelled, let picture else { return }
        PosterCache.shared.setImage(picture, forKey: key)
        loaded = (key, picture)
    }
}

/// Lets a take zoom out of its own poster. Does nothing outside the Library's stack.
private struct ZoomSource: ViewModifier {
    let id: String
    let namespace: Namespace.ID?
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        if let namespace {
            content.matchedTransitionSource(id: id, in: namespace) {
                $0.clipShape(.rect(cornerRadius: cornerRadius, style: .continuous))
            }
        } else {
            content
        }
    }
}

/// Room and object scans have no photo of their own, so their poster is drawn from the 3D model.
private enum ModelPoster {
    static func make(for bundle: RecordingBundle) async -> UIImage? {
        guard bundle.hasRoomPlan || bundle.hasObjectScan else { return nil }
        let models = ["scan/object/object.usdz", "scan/roomplan/room.usdz", "scan/roomplan/room_parametric.usdz"]
        guard let url = models
            .map({ bundle.url.appending(path: $0) })
            .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { return nil }
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: CGSize(width: 512, height: 384),
            scale: 1,
            representationTypes: .thumbnail
        )
        return try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).uiImage
    }
}

private final class PosterCache: @unchecked Sendable {
    static let shared = PosterCache()
    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 200
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    /// Changes whenever something is added to the recording, so its poster is drawn again.
    static func key(for bundle: RecordingBundle) -> String {
        let flags = [
            bundle.hasVideo, bundle.hasHDRI, bundle.hasMesh, bundle.hasCleanPlate, bundle.hasObjectScan,
            bundle.hasRoomPlan, bundle.hasFaceScan, bundle.unfinished, bundle.recovered,
        ]
        let flagText = flags.map { $0 ? "1" : "0" }.joined()
        return "\(bundle.id)#\(bundle.primaryVideoURL?.lastPathComponent ?? "")#\(flagText)"
    }

    func image(forKey key: String) -> UIImage? {
        cache.object(forKey: key as NSString)
    }

    func setImage(_ image: UIImage, forKey key: String) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        cache.setObject(image, forKey: key as NSString, cost: max(1, Int(pixels * 4)))
    }
}

// MARK: - Notice

private struct LibraryNotice: View {
    let symbol: String
    let text: String
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(WT.caution)
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: WT.hitMin, height: WT.hitMin)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, onDismiss == nil ? 14 : 2)
        .frame(minHeight: WT.hitMin)
        .padding(.vertical, 4)
        .background(.quaternary, in: .rect(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Rename & Delete (shared with take detail)

struct RecordingPromptState {
    var renaming: RecordingBundle?
    var deleting: RecordingBundle?
    var moving: RecordingBundle?
    var name = ""

    mutating func rename(_ bundle: RecordingBundle, setup: AppSetupMode) {
        name = bundle.displayTitle(for: setup)
        renaming = bundle
    }
}

struct RecordingPrompts: ViewModifier {
    let store: WitnessStore
    @Binding var state: RecordingPromptState
    /// Runs just before the files go, so playback can let go of them.
    var willDelete: () -> Void = {}

    private var isRenaming: Binding<Bool> {
        Binding(get: { state.renaming != nil }, set: { if !$0 { state.renaming = nil } })
    }

    private var isDeleting: Binding<Bool> {
        Binding(get: { state.deleting != nil }, set: { if !$0 { state.deleting = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert("Rename Recording", isPresented: isRenaming, presenting: state.renaming) { bundle in
                TextField("Name", text: $state.name)
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("recording.rename.field")
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    let name = state.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    // Saving the suggested name unchanged should not turn it into a custom one.
                    guard name != bundle.displayTitle(for: store.setupMode) else { return }
                    Task { _ = await store.backend?.renameRecording(bundle, to: name) }
                }
            }
            .alert("Delete Recording?", isPresented: isDeleting, presenting: state.deleting) { bundle in
                Button("Delete", role: .destructive) {
                    willDelete()
                    Task { await store.backend?.deleteRecording(bundle) }
                }
                .accessibilityIdentifier("recording.delete.confirm")
                Button("Cancel", role: .cancel) {}
            } message: { bundle in
                Text("This recording will be deleted from your \(bundle.isExternal ? "drive" : "iPhone").")
            }
            .sheet(item: $state.moving) { ProjectMoveSheet(store: store, recording: $0) }
    }
}

// MARK: - Toast

/// RootView leaves toasts to the Library, so each of its screens shows its own.
struct LibraryToast: View {
    let store: WitnessStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let toast = store.statusToast, !toast.isEmpty {
                TimedToastView(message: toast) {
                    if store.statusToast == toast { store.statusToast = nil }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(.opacity)
            }
        }
        .animation(WT.motion(WT.quick, reduce: reduceMotion), value: store.statusToast)
    }
}
