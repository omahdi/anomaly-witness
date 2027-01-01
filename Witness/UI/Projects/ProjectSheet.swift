import SwiftUI

/// Opened from the camera: where the next take goes, and what else this shot could use.
struct ProjectSheet: View {
    let store: WitnessStore
    let router: WitnessRouter

    @State private var prompt = ProjectPromptState()
    @State private var isRenaming = false
    @State private var showsNavigationTitle = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var active: ProjectSummary? { store.activeProject }

    /// What a new project would offer on this iPhone.
    private var blank: ProjectSummary? {
        let project = Project(id: "", name: "", createdAt: .now, updatedAt: .now)
        return ProjectCatalog.summaries(
            projects: [project], recordings: [], gear: store.gear, hasLensCalibration: !store.calibrations.isEmpty
        ).first
    }

    var body: some View {
        let shown = active ?? blank

        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        VStack(alignment: .leading, spacing: 4) {
                            ProjectHeader(
                                summary: active,
                                caption: active == nil ? "Next take starts" : "Next take goes to",
                                isRenaming: $isRenaming,
                                onRename: rename
                            )
                            .id(active?.id ?? "new")
                            .transition(.opacity)

                            if !store.projectSummaries.isEmpty {
                                ProjectSwitcher(store: store, router: router, onPick: pick)
                            }
                        }
                        if let shown {
                            ProjectChecklist(
                                store: store, router: router, rows: shown.checklist, projectID: active?.id,
                                onOpen: { reveal($0, with: reader) }
                            )
                            .padding(.horizontal, 16)
                            ProjectExtras(store: store, router: router, extras: shown.extras, projectID: active?.id)
                                .padding(.horizontal, 16)
                        }
                        if let active, !active.recordings.isEmpty {
                            ProjectRecordingStrip(store: store, router: router, summary: active)
                                .id(active.id)
                                .transition(.opacity)
                        }
                    }
                    .padding(.bottom, 24)
                    .animation(reduceMotion ? nil : WT.quick, value: shown?.checklist)
                    .modifier(ProjectRenameDismissal(isRenaming: $isRenaming))
                }
                #if DEBUG || targetEnvironment(simulator)
                .task {
                    await ProjectPreview.act(store.launch.tab, on: { active }, prompt: $prompt, isRenaming: $isRenaming) {
                        reader.scrollTo($0.id, anchor: .bottom)
                    }
                }
                #endif
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > 48
            } action: { _, isPastTitle in
                withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { showsNavigationTitle = isPastTitle }
            }
            .navigationTitle(active?.project.name ?? "New Project")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
            .modifier(ProjectShareSheet(state: $prompt))
            // A swipe would lose the file being packed. Close still works.
            .interactiveDismissDisabled(prompt.exportingID != nil)
            .accessibilityIdentifier("project.sheet")
        }
        .tint(WT.ink)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Close", systemImage: "xmark") { router.activeSheet = nil }
                .accessibilityIdentifier("project.close")
        }
        ToolbarItem(placement: .principal) {
            // The large name already says it until it scrolls away.
            Text(active?.project.name ?? "New Project")
                .font(.headline)
                .lineLimit(1)
                .opacity(showsNavigationTitle ? 1 : 0)
                .accessibilityHidden(!showsNavigationTitle)
        }
        if let active {
            ProjectToolbar(
                store: store, summary: active, state: $prompt,
                onShowInLibrary: { router.openProject(active.id) },
                onRename: { isRenaming = true }
            )
        }
    }

    /// Stays open: the next question is what the project just picked still needs. One swipe goes back to the camera.
    private func pick(_ id: String?) {
        guard id != store.activeProjectID else { return }
        WT.hapticSelect()
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) {
            isRenaming = false
            store.backend?.setActiveProject(id: id)
        }
    }

    private func rename(_ name: String) {
        Task {
            if let active {
                await store.backend?.renameProject(id: active.id, to: name)
            } else {
                await store.backend?.createProject(name: name)
            }
        }
    }

    private func reveal(_ kind: ProjectChecklistKind, with reader: ScrollViewProxy) {
        Task {
            await Task.yield()
            withAnimation(reduceMotion ? nil : WT.spring) { reader.scrollTo(kind) }
        }
    }
}

// MARK: - Switcher

/// Recent projects in one row. The filled one gets the next take.
private struct ProjectSwitcher: View {
    let store: WitnessStore
    let router: WitnessRouter
    let onPick: (String?) -> Void

    private let limit = 8
    /// The project the sheet opened on leads the row, and nothing moves under the finger after that.
    @State private var leadID: String?

    init(store: WitnessStore, router: WitnessRouter, onPick: @escaping (String?) -> Void) {
        self.store = store
        self.router = router
        self.onPick = onPick
        _leadID = State(initialValue: store.activeProjectID)
    }

    private var recent: [ProjectSummary] {
        let all = store.projectSummaries
        // Day groups of older recordings are not projects, so they are not offered as a destination.
        return Array((all.filter { $0.id == leadID } + all.filter { $0.id != leadID && !$0.isImplicit }).prefix(limit))
    }

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                chip("New Project", symbol: "plus", isSelected: store.activeProjectID == nil) { onPick(nil) }
                    .accessibilityIdentifier("project.pick.new")
                ForEach(recent) { summary in
                    chip(summary.project.name, isSelected: summary.id == store.activeProjectID) { onPick(summary.id) }
                        .accessibilityIdentifier("project.pick.\(summary.id)")
                }
                if store.projectSummaries.filter({ !$0.isImplicit }).count > limit {
                    chip("All Projects", isSelected: false) { router.openLibrary() }
                        .accessibilityIdentifier("project.pick.all")
                }
            }
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollIndicators(.hidden)
    }

    private func chip(
        _ title: String, symbol: String? = nil, isSelected: Bool, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.footnote.weight(.semibold))
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(isSelected ? WT.base : WT.inkSecondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .frame(maxWidth: 180)
            .background { Capsule().fill(isSelected ? WT.ink : .clear) }
            .overlay { Capsule().strokeBorder(isSelected ? .clear : WT.hairlineStrong, lineWidth: 1) }
            .fixedSize(horizontal: true, vertical: false)
            .frame(minHeight: WT.hitMin)
            .contentShape(.rect)
        }
        .buttonStyle(WitnessPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isSelected ? "" : "Sends the next take here")
    }
}

// MARK: - Recordings

private struct ProjectRecordingStrip: View {
    let store: WitnessStore
    let router: WitnessRouter
    let summary: ProjectSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ProjectSectionTitle(title: "Recordings")
                .padding(.horizontal, 16)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(summary.recordings) { recording in
                        Button {
                            router.openProjectTake(recording, projectID: summary.id)
                        } label: {
                            ProjectRecordingTile(store: store, recording: recording)
                        }
                        .buttonStyle(WitnessPressStyle(pressedScale: 0.97))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(RecordingFacts(recording, setup: store.setupMode).spoken)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("project.recording.\(recording.name)")
                    }
                }
            }
            .contentMargins(.horizontal, 16, for: .scrollContent)
            .scrollIndicators(.hidden)
        }
    }
}

private struct ProjectRecordingTile: View {
    let store: WitnessStore
    let recording: RecordingBundle

    @ScaledMetric(relativeTo: .footnote) private var width: CGFloat = 129

    /// "Both cameras". The rest of the line has its own marks and room on the take's page.
    private var kind: String { recording.contentsLine.components(separatedBy: " · ").first ?? "" }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RecordingPicture(store: store, bundle: recording, cornerRadius: 12) {
                PosterMarks(bundle: recording, badge: RecordingFacts(recording, setup: store.setupMode).badge)
            }
            .aspectRatio(4.0 / 3.0, contentMode: .fit)

            VStack(alignment: .leading, spacing: 1) {
                Text(kind)
                    .foregroundStyle(WT.ink)
                    .fontWeight(.medium)
                Text(RecordingFacts.day(recording.date))
                    .foregroundStyle(WT.inkSecondary)
            }
            .font(.footnote)
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 2)
        }
        .frame(width: width)
        .contentShape(.rect)
    }
}