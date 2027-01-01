import SwiftUI
import UniformTypeIdentifiers

/// Every monitoring look in one list, each with a swatch of what it does.
struct LookPickerView: View {
    let store: WitnessStore

    private struct SharedCube: Identifiable {
        let url: URL
        var id: URL { url }
    }

    @State private var isImporting = false
    @State private var importError: String?
    @State private var shared: SharedCube?
    @State private var isSaving = false

    /// Built-in looks are saved for the color the camera is recording now.
    private var space: ColorDescriptor.Space { store.telemetry.activeColor }

    var body: some View {
        Form {
            Section {
                ForEach(MonitorLook.standard) { row($0) }
            } header: {
                Text("Looks change this screen only. The recording stays clean.")
                    .font(.footnote)
                    .foregroundStyle(WT.inkSecondary)
                    .textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !store.luts.isEmpty {
                Section("Your looks") {
                    ForEach(store.luts) { row(.imported($0)) }
                }
            }

            Section {
                Button("Import .cube…", systemImage: "square.and.arrow.down") { isImporting = true }
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("pro.import_lut")
            } footer: {
                Text("A look file from your editor or colorist. Match it to the color you record.")
            }
        }
        .witnessSheetForm()
        .contentMargins(.top, 8, for: .scrollContent)
        .listSectionSpacing(.compact)
        .onAppear { store.backend?.refreshLUTs() }
        .fileImporter(
            isPresented: $isImporting,
            allowedContentTypes: [.witnessCubeLUT, .plainText, .data],
            allowsMultipleSelection: false,
            onCompletion: importLUT
        )
        .alert("Couldn’t import this look", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
        .sheet(item: $shared) { cube in
            ShareSheet(items: [cube.url]) { shared = nil }
                .presentationDetents([.medium, .large])
        }
        .accessibilityIdentifier("pro.look_picker")
    }

    private func row(_ look: MonitorLook) -> some View {
        let isShown = look.isShown(by: store.setup.screen)
        return HStack(spacing: 0) {
            Button {
                guard !isShown else { return }
                WT.hapticSelect()
                store.select(look)
            } label: {
                HStack(spacing: 12) {
                    LookSwatch(look: look, space: space)
                        .frame(width: CGFloat(LookSwatches.width), height: CGFloat(LookSwatches.height))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(look.name)
                                .lineLimit(1)
                            if isShown {
                                Image(systemName: "checkmark")
                                    .font(.subheadline.weight(.bold))
                                    .accessibilityHidden(true)
                            }
                        }
                        .fontWeight(isShown ? .semibold : .regular)
                        Text(look.summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(WitnessPressStyle(pressedScale: 1))
            .accessibilityAddTraits(isShown ? .isSelected : [])
            .accessibilityIdentifier("pro.look.\(look.id)")

            menu(look)
                .frame(width: WT.hitMin, height: WT.hitMin)
        }
        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 6))
        .alignmentGuide(.listRowSeparatorLeading) { _ in CGFloat(LookSwatches.width) + 12 }
    }

    @ViewBuilder
    private func menu(_ look: MonitorLook) -> some View {
        switch look {
        case .builtIn(let builtIn):
            moreMenu(for: look) {
                Button { save(builtIn) } label: {
                    Label("Save as .cube", systemImage: "square.and.arrow.up")
                    Text("For \(WT.colorSpaceLabel(space))")
                }
                .disabled(isSaving)
            }
        case .imported(let item):
            moreMenu(for: look) {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    LookSwatches.forget(item)
                    store.backend?.deleteLUT(item)
                }
            }
        case .shader:
            Color.clear
        }
    }

    private func moreMenu(for look: MonitorLook, @ViewBuilder _ content: () -> some View) -> some View {
        Menu(content: content) {
            Image(systemName: "ellipsis")
                .foregroundStyle(.secondary)
                .frame(width: WT.hitMin, height: WT.hitMin)
                .contentShape(.rect)
        }
        .accessibilityLabel("More for \(look.name)")
        .accessibilityIdentifier("pro.look.more.\(look.id)")
    }

    private func save(_ look: BuiltInLook) {
        let space = space
        let name = "\(look.name) for \(WT.colorSpaceLabel(space)).cube"
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                shared = SharedCube(url: try await Task.detached(priority: .userInitiated) {
                    let url = FileManager.default.temporaryDirectory.appending(path: name)
                    try Data(look.cubeFileText(for: space).utf8).write(to: url, options: .atomic)
                    return url
                }.value)
            } catch {
                store.showToast("Couldn’t save this look")
            }
        }
    }

    private func importLUT(_ result: Result<[URL], any Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            Task { @MainActor in
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                do {
                    guard let item = try await store.backend?.importLUT(from: url) else { return }
                    store.backend?.selectLUT(filename: item.filename)
                    WT.hapticNotify(.success)
                    store.showToast("Imported \(item.title)")
                } catch {
                    importError = error.localizedDescription
                    WT.hapticNotify(.error)
                }
            }
        }
    }
}