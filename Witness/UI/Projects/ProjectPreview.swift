#if DEBUG || targetEnvironment(simulator)
import SwiftUI

/// Stages project states for simulator screenshots, in memory only. Compiled out of Release.
/// `-screen projects|project|library -tab <words>`, for example `-tab partial+explain`.
@MainActor
enum ProjectPreview {
    /// The seeded project when it is there, so shots don't depend on what else is on the simulator.
    static func project(in store: WitnessStore) -> ProjectSummary? {
        let saved = store.projectSummaries.filter { !$0.isImplicit }
        return saved.first { $0.id == "44444444-0400-4000-8000-000000000004" } ?? saved.first
    }

    /// Changes the published summaries. Nothing is written, and the next library refresh puts them back.
    static func stage(_ words: String?, in store: WitnessStore) {
        let words = words ?? ""
        if words.contains("none") {
            store.recordings = []
            store.scripts = []
            store.projects = []
            store.projectSummaries = []
            store.activeProjectID = nil
        }
        guard let id = project(in: store)?.id,
              let index = store.projectSummaries.firstIndex(where: { $0.id == id }) else { return }
        var summary = store.projectSummaries[index]
        if words.contains("partial") {
            set(.partial, for: .lighting, in: &summary)
        }
        if words.contains("todo") {
            for row in summary.checklist where row.kind != .footage { set(.todo, for: row.kind, in: &summary) }
        }
        if words.contains("skipped") {
            set(.skipped, for: .markers, in: &summary)
            set(.skipped, for: .lensCalibration, in: &summary)
        }
        if words.contains("long") {
            summary.project.name = "Kitchen table hologram, night version with the practical lamp"
        }
        if words.contains("blank") {
            summary.recordings = []
            summary.totalBytes = 0
            summary.totalSeconds = 0
            for row in summary.checklist { set(.todo, for: row.kind, in: &summary) }
        }
        if words.contains("many"), let source = summary.recordings.first {
            summary.recordings = (0..<30).map { number in
                var copy = store.recordings.isEmpty ? source : store.recordings[number % store.recordings.count]
                // Its picture still comes from the real recording.
                copy.url = copy.url.deletingLastPathComponent().appending(path: "Preview \(number).witness")
                return copy
            }
            summary.totalSeconds *= 15
            summary.totalBytes *= 15
        }
        store.projectSummaries[index] = summary
    }

    /// Opens a prompt the way a tap would.
    static func act(
        _ words: String?, on summary: () -> ProjectSummary?, prompt: Binding<ProjectPromptState>, isRenaming: Binding<Bool>,
        scrollToEnd: (ProjectSummary) -> Void
    ) async {
        guard let words else { return }
        try? await Task.sleep(for: .seconds(1.5))
        if words.contains("rename") { isRenaming.wrappedValue = true }
        if words.contains("delete") { prompt.wrappedValue.deleting = summary() }
        if words.contains("end"), let summary = summary() { scrollToEnd(summary) }
    }

    private static func set(
        _ state: ProjectChecklistState, for kind: ProjectChecklistKind, in summary: inout ProjectSummary
    ) {
        guard let row = summary.checklist.firstIndex(where: { $0.kind == kind }) else { return }
        summary.checklist[row].state = state
    }
}
#endif