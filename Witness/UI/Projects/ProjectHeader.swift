import SwiftUI
import UIKit

/// The project's name and facts. Tapping the name edits it where it stands: Return saves, anything else cancels.
struct ProjectHeader: View {
    /// nil when the next take starts a new project.
    let summary: ProjectSummary?
    var caption: String?
    @Binding var isRenaming: Bool
    let onRename: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let caption {
                Text(caption)
                    .font(.subheadline)
                    .foregroundStyle(Color.projectQuiet)
            }
            ProjectNameField(name: summary?.project.name, isEditing: $isRenaming, onSubmit: onRename)
            // Always one line, so picking a project never moves the row of projects below.
            Text(summary.map { ProjectText.facts($0) } ?? ProjectText.nothingYet)
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(Color.projectQuiet)
                .accessibilityIdentifier("project.facts")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // Lines up with the words inside the cards below.
        .padding(.horizontal, 32)
    }
}

private struct ProjectNameField: View {
    let name: String?
    @Binding var isEditing: Bool
    let onSubmit: (String) -> Void

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    private let targetPadding: CGFloat = 8
    private var shown: String { name ?? "New Project" }

    var body: some View {
        Group {
            if isEditing {
                field
            } else {
                Button { isEditing = true } label: { label }
                    .buttonStyle(WitnessPressStyle(pressedScale: 1))
                    .accessibilityLabel(shown)
                    .accessibilityHint(name == nil ? "Names the new project" : "Renames the project")
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("project.name")
            }
        }
        .font(.title2.weight(.bold))
        // A full-size target without a taller header.
        .padding(.vertical, -targetPadding)
    }

    private var label: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(shown)
                .foregroundStyle(WT.ink)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Image(systemName: "pencil")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(WT.inkTertiary)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, targetPadding)
        .contentShape(.rect)
    }

    private var field: some View {
        TextField("Project name", text: $draft)
            .foregroundStyle(WT.ink)
            .textInputAutocapitalization(.words)
            .submitLabel(.done)
            .focused($isFocused)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, targetPadding)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(WT.hairlineStrong)
                    .frame(height: 1)
                    .padding(.bottom, targetPadding - 2)
            }
            .onAppear {
                draft = name ?? ""
                isFocused = true
            }
            // Typing replaces the old name, as when renaming a file.
            .onReceive(NotificationCenter.default.publisher(for: UITextField.textDidBeginEditingNotification)) {
                ($0.object as? UITextField)?.selectAll(nil)
            }
            .onSubmit(save)
            .onKeyPress(.escape) {
                isEditing = false
                return .handled
            }
            .onChange(of: isFocused) { _, focused in
                if !focused { isEditing = false }
            }
            .accessibilityIdentifier("project.name.field")
    }

    private func save() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        isEditing = false
        guard !trimmed.isEmpty, trimmed != name else { return }
        WT.hapticLight()
        onSubmit(trimmed)
    }
}

/// Tapping anywhere else puts the name back.
struct ProjectRenameDismissal: ViewModifier {
    @Binding var isRenaming: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if isRenaming {
                    Color.clear
                        .contentShape(.rect)
                        .onTapGesture { isRenaming = false }
                }
            }
    }
}