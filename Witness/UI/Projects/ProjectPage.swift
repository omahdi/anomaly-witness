import SwiftUI

/// One project in the Library: the same checklist as the camera's sheet, with its recordings as full tiles.
/// Pushed inside the Library's stack, so it only adds a title and toolbar.
struct ProjectPage: View {
    let store: WitnessStore
    let router: WitnessRouter
    let projectID: String

    @State private var prompt = ProjectPromptState()
    @State private var recordingPrompt = RecordingPromptState()
    @State private var isRenaming = false
    @State private var showsNavigationTitle = false
    /// The last version on screen. It keeps the page drawn while it slides away after Delete.
    @State private var last: ProjectSummary?
    @State private var didLook = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A day that becomes a real project gets a new id, so the page follows its recordings.
    private var current: ProjectSummary? {
        let all = store.projectSummaries
        let id = last?.id ?? projectID
        if let same = all.first(where: { $0.id == id }) { return same }
        guard let last, last.isImplicit else { return nil }
        let recordings = Set(last.recordings.map(\.id))
        return all.first { Set($0.recordings.map(\.id)) == recordings }
    }

    private var summary: ProjectSummary? { current ?? last }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(summary?.project.name ?? "Project")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar { toolbarContent }
            .modifier(ProjectShareSheet(state: $prompt))
            .modifier(RecordingPrompts(store: store, state: $recordingPrompt))
            .onChange(of: current, initial: true) { _, summary in
                if let summary { last = summary } else if last != nil { leave() }
            }
            .task {
                if current == nil { await store.backend?.refreshLibrary() }
                didLook = true
            }
    }

    @ViewBuilder
    private var content: some View {
        if let summary {
            page(summary)
        } else if didLook, !store.isLoadingLibrary {
            ContentUnavailableView("Project Not Found", systemImage: "folder")
                .accessibilityIdentifier("project.missing")
        } else {
            ProgressView()
                .accessibilityLabel("Loading project")
        }
    }

    private func page(_ summary: ProjectSummary) -> some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    ProjectHeader(summary: summary, isRenaming: $isRenaming) { name in
                        Task { await store.backend?.renameProject(id: summary.id, to: name) }
                    }
                    Group {
                        ProjectChecklist(
                            store: store, router: router, rows: summary.checklist, projectID: summary.id,
                            onOpen: { kind in
                                Task {
                                    await Task.yield()
                                    withAnimation(reduceMotion ? nil : WT.spring) { reader.scrollTo(kind) }
                                }
                            }
                        )
                        ProjectExtras(store: store, router: router, extras: summary.extras, projectID: summary.id)
                        if !summary.recordings.isEmpty { recordings(summary) }
                    }
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 24)
                .animation(reduceMotion ? nil : WT.quick, value: summary.checklist)
                .modifier(ProjectRenameDismissal(isRenaming: $isRenaming))
            }
            #if DEBUG || targetEnvironment(simulator)
            .task {
                await ProjectPreview.act(store.launch.tab, on: { current }, prompt: $prompt, isRenaming: $isRenaming) {
                    if let last = $0.recordings.last { reader.scrollTo(last.id, anchor: .bottom) }
                }
                if store.launch.tab?.contains("move") == true { recordingPrompt.moving = summary.recordings.first }
            }
            #endif
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.backend?.refreshLibrary() }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 48
        } action: { _, isPastTitle in
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { showsNavigationTitle = isPastTitle }
        }
        .accessibilityIdentifier("project.page")
    }

    private func recordings(_ summary: ProjectSummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ProjectSectionTitle(title: "Recordings")
            LazyVGrid(
                columns: PosterCard.columns(dynamicTypeSize: dynamicTypeSize, verticalSizeClass: verticalSizeClass),
                spacing: 20
            ) {
                ForEach(summary.recordings) { recording in
                    PosterButton(store: store, router: router, bundle: recording, prompt: $recordingPrompt)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            // The large name already says it until it scrolls away.
            Text(summary?.project.name ?? "")
                .font(.headline)
                .lineLimit(1)
                .opacity(showsNavigationTitle ? 1 : 0)
                .accessibilityHidden(!showsNavigationTitle)
        }
        if let summary {
            ProjectToolbar(store: store, summary: summary, state: $prompt) { isRenaming = true }
        }
    }

    /// Steps back once the project is gone, unless the Library already did.
    private func leave() {
        let index = router.libraryPath.lastIndex(of: .project(projectID))
        if let index { router.libraryPath = Array(router.libraryPath.prefix(index)) }
    }
}