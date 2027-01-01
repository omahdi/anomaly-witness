import SwiftUI

/// The Library's first screen: projects as cards, then recordings that never joined one, by day.
struct ProjectList<Notices: View>: View {
    let store: WitnessStore
    let router: WitnessRouter
    let summaries: [ProjectSummary]
    @ViewBuilder let notices: () -> Notices

    @State private var prompt = ProjectPromptState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let projects = summaries.filter { !$0.isImplicit }
        let days = summaries.filter(\.isImplicit)

        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                notices()
                ForEach(projects) { card($0) }
                if !days.isEmpty {
                    ProjectSectionTitle(title: "Not in a project")
                        .padding(.top, projects.isEmpty ? 0 : 16)
                    ForEach(days) { card($0) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .scrollDismissesKeyboard(.interactively)
        .refreshable { await store.backend?.refreshLibrary() }
        .modifier(ProjectShareSheet(state: $prompt))
        .accessibilityIdentifier("library.projects")
    }

    private func card(_ summary: ProjectSummary) -> some View {
        Button {
            router.openProject(summary.id)
        } label: {
            ProjectCard(store: store, summary: summary, isExporting: prompt.exportingID == summary.id)
        }
        .buttonStyle(WitnessPressStyle(pressedScale: 0.98))
        .contextMenu {
            Button("Export", systemImage: "square.and.arrow.up") {
                $prompt.export(summary, store: store, reduceMotion: reduceMotion)
            }
            .disabled(summary.recordings.isEmpty || prompt.exportingID != nil)
            Divider()
            Button(
                summary.isImplicit ? "Delete Recordings" : "Delete Project", systemImage: "trash", role: .destructive
            ) { prompt.deleting = summary }
        }
        .modifier(ProjectDeletePrompt(store: store, summary: summary, state: $prompt))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProjectCard.spoken(summary))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("library.project.\(summary.id)")
    }
}

/// A day of loose recordings has the same shape, with an outline instead of a surface.
private struct ProjectCard: View {
    let store: WitnessStore
    let summary: ProjectSummary
    let isExporting: Bool

    private let shape = RoundedRectangle(cornerRadius: WT.radiusXL, style: .continuous)
    @ScaledMetric(relativeTo: .body) private var pictureHeight: CGFloat = 92

    static func spoken(_ summary: ProjectSummary) -> String {
        [
            summary.project.name, ProjectText.facts(summary, showsSize: false),
            ProjectText.contents(summary)?.replacingOccurrences(of: " · ", with: ", "), ProjectText.date(summary),
        ]
        .compactMap { $0 }
        .joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !summary.recordings.isEmpty { pictures }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(summary.project.name)
                        .font(summary.isImplicit ? .body.weight(.medium) : .headline)
                        .foregroundStyle(WT.ink)
                    Spacer(minLength: 0)
                    if isExporting {
                        ProgressView()
                            .controlSize(.small)
                    } else if let date = ProjectText.date(summary) {
                        Text(date)
                            .font(.footnote)
                            .foregroundStyle(WT.inkSecondary)
                            .layoutPriority(1)
                    }
                }
                Text(ProjectText.facts(summary, showsSize: false))
                    .font(.footnote)
                    .foregroundStyle(WT.inkSecondary)
                if !summary.isImplicit, let contents = ProjectText.contents(summary) {
                    Text(contents)
                        .font(.footnote)
                        .foregroundStyle(WT.inkSecondary)
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, 4)
            .padding(.bottom, 2)
        }
        .padding(12)
        .background { if !summary.isImplicit { shape.fill(WT.row) } }
        .overlay { if summary.isImplicit { shape.strokeBorder(WT.hairline, lineWidth: 1) } }
        .contentShape(shape)
        .contentShape(.contextMenuPreview, shape)
    }

    /// One wide picture needs more height, or the crop loses the shot.
    private var isSingleShot: Bool { summary.recordings.count == 1 && summary.recordings[0].hasVideo }

    private var pictures: some View {
        HStack(spacing: 6) {
            ForEach(summary.recordings.prefix(4)) { recording in
                RecordingPicture(store: store, bundle: recording, cornerRadius: 12) { EmptyView() }
            }
        }
        .frame(height: pictureHeight * (summary.isImplicit ? 0.7 : 1) * (isSingleShot ? 1.35 : 1))
        // A take zooms out of its own tile, never out of a card.
        .environment(\.libraryZoom, nil)
    }
}