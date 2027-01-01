import SwiftUI

// MARK: - Delete and Export (shared by the sheet, the page and the Library)

struct ProjectPromptState {
    struct Archive: Identifiable {
        let url: URL
        var id: String { url.path }
    }

    var deleting: ProjectSummary?
    /// The project being packed.
    var exportingID: String?
    var archive: Archive?
}

/// Attach to the control that asks, so the question opens from it.
struct ProjectDeletePrompt: ViewModifier {
    let store: WitnessStore
    let summary: ProjectSummary
    @Binding var state: ProjectPromptState

    private var isPresented: Binding<Bool> {
        Binding(get: { state.deleting?.id == summary.id }, set: { if !$0 { state.deleting = nil } })
    }

    private var title: String {
        guard summary.isImplicit else { return "Delete “\(summary.project.name)”?" }
        return "Delete \(ProjectText.count(summary.recordings)) from \(summary.project.name)?"
    }

    func body(content: Content) -> some View {
        let isEmpty = summary.recordings.isEmpty

        content
            .confirmationDialog(title, isPresented: isPresented, titleVisibility: .visible) {
                if !summary.isImplicit {
                    Button(isEmpty ? "Delete Project" : "Delete Project, Keep Recordings", role: .destructive) {
                        delete(withRecordings: false)
                    }
                    .accessibilityIdentifier("project.delete.keep")
                }
                if !isEmpty {
                    Button(
                        summary.isImplicit ? "Delete Recordings" : "Delete Project and Recordings", role: .destructive
                    ) { delete(withRecordings: true) }
                        .accessibilityIdentifier("project.delete.all")
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if !summary.isImplicit, !isEmpty {
                    Text("Recordings you keep stay in the Library, under the day they were made.")
                }
            }
    }

    private func delete(withRecordings: Bool) {
        WT.hapticNotify(.warning)
        let id = summary.id
        Task { await store.backend?.deleteProject(id: id, deleteRecordings: withRecordings) }
    }
}

struct ProjectShareSheet: ViewModifier {
    @Binding var state: ProjectPromptState

    func body(content: Content) -> some View {
        content
            .sheet(item: $state.archive) { archive in
                ShareSheet(items: [archive.url]) { state.archive = nil }
                    .presentationDetents([.medium, .large])
                    .preferredColorScheme(.dark)
            }
    }
}

extension Binding where Value == ProjectPromptState {
    /// Packs every recording into one file and offers it to share.
    @MainActor
    func export(_ summary: ProjectSummary, store: WitnessStore, reduceMotion: Bool) {
        guard wrappedValue.exportingID == nil, let backend = store.backend else { return }
        withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { wrappedValue.exportingID = summary.id }
        Task {
            do {
                wrappedValue.archive = .init(url: try await backend.exportProject(id: summary.id))
            } catch {
                WT.hapticNotify(.error)
                store.showToast(error.localizedDescription)
            }
            withAnimation(WT.motion(WT.quick, reduce: reduceMotion)) { wrappedValue.exportingID = nil }
        }
    }
}

/// "…" and Export, the same pair a recording has in the same place.
struct ProjectToolbar: ToolbarContent {
    let store: WitnessStore
    let summary: ProjectSummary
    @Binding var state: ProjectPromptState
    var onShowInLibrary: (() -> Void)?
    let onRename: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button("Rename", systemImage: "pencil", action: onRename)
                if let onShowInLibrary {
                    Button("Show in Library", systemImage: "square.grid.2x2", action: onShowInLibrary)
                }
                Divider()
                Button(
                    summary.isImplicit ? "Delete Recordings" : "Delete Project", systemImage: "trash", role: .destructive
                ) { state.deleting = summary }
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .modifier(ProjectDeletePrompt(store: store, summary: summary, state: $state))
            .accessibilityIdentifier("project.more")
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            if state.exportingID != nil {
                ProgressView()
                    .accessibilityLabel("Preparing the project")
            } else {
                Button("Export") { $state.export(summary, store: store, reduceMotion: reduceMotion) }
                    .fontWeight(.semibold)
                    .disabled(summary.recordings.isEmpty)
                    .accessibilityLabel("Export Project")
                    .accessibilityIdentifier("project.export")
            }
        }
    }
}

// MARK: - Move to Project

struct ProjectMoveSheet: View {
    let store: WitnessStore
    let recording: RecordingBundle

    @Environment(\.dismiss) private var dismiss

    private var projects: [ProjectSummary] { store.projectSummaries.filter { !$0.isImplicit } }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("New Project", symbol: "plus") { moveToNewProject() }
                        .accessibilityIdentifier("move.new")
                }
                Section {
                    ForEach(projects) { summary in
                        row(
                            summary.project.name, detail: ProjectText.facts(summary, showsSize: false),
                            isCurrent: recording.projectID == summary.id
                        ) { move(to: summary.id, name: summary.project.name) }
                    }
                    row("No Project", isCurrent: recording.projectID == nil) { move(to: nil, name: nil) }
                        .accessibilityIdentifier("move.none")
                }
            }
            .witnessSheetForm()
            .navigationTitle("Move to Project")
            .navigationBarTitleDisplayMode(.inline)
            .containerBackground(.clear, for: .navigation)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                        .accessibilityIdentifier("move.close")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
        .tint(WT.ink)
    }

    private func row(
        _ title: String, detail: String? = nil, symbol: String? = nil, isCurrent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            WT.hapticSelect()
            dismiss()
            if !isCurrent { action() }
        } label: {
            HStack(spacing: 12) {
                if let symbol { Image(systemName: symbol) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                if isCurrent {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                }
            }
            .foregroundStyle(.primary)
            .contentShape(.rect)
        }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func move(to id: String?, name: String?) {
        let store = store, recording = recording
        Task {
            guard await store.backend?.moveRecording(recording, toProject: id) != nil else { return }
            store.showToast(name.map { "Moved to \($0)" } ?? "Removed from its project")
        }
    }

    private func moveToNewProject() {
        let store = store, recording = recording
        Task {
            // Creating a project also makes it the active one. Filing an old recording must not redirect the next take.
            let active = store.activeProjectID
            guard let backend = store.backend, let project = await backend.createProject(name: nil) else { return }
            backend.setActiveProject(id: active)
            guard await backend.moveRecording(recording, toProject: project.id) != nil else { return }
            store.showToast("Moved to \(project.name)")
        }
    }
}