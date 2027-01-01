import Foundation

extension LiveWitnessBackend {
    static let activeProjectDefaultsKey = "witness.activeProject.v1"

    struct ProjectState {
        let files: ProjectStore
        let defaults: UserDefaults
        var restored = false
        var revision: UInt64 = 0
        var write: Task<Project, Error>?
        var firstRecordings: [String: Set<URL>] = [:]
        var deletingID: String?
    }

    func rebuildProjectSummaries(projects: [Project]? = nil) {
        if let projects { store.projects = projects }
        store.projectSummaries = ProjectCatalog.summaries(
            projects: store.projects, recordings: store.recordings, gear: store.gear,
            hasLensCalibration: !store.calibrations.isEmpty
        )
        if store.activeProjectID != nil, store.activeProject == nil { rememberProject(nil) }
    }

    func refreshProjects() async {
        let projects = await readProjectFiles()
        rebuildProjectSummaries(projects: projects)
    }

    // Keep the visible recordings and summaries together until both disk reads have finished.
    func readProjectFiles() async -> [Project]? {
        projectState.revision &+= 1
        let revision = projectState.revision
        _ = await projectState.write?.result
        let projects = await Task.detached(priority: .userInitiated) { [files = projectState.files] in
            files.list()
        }.value
        return revision == projectState.revision ? projects : nil
    }

    func restoreActiveProjectIfNeeded() {
        guard !projectState.restored else { return }
        let last = projectState.defaults.string(forKey: Self.activeProjectDefaultsKey)
        setActiveProject(id: ProjectCatalog.activeProjectID(lastActiveID: last, summaries: store.projectSummaries))
        // The lookup also finishes if a busy recording prevents activating a recovered project.
        store.didRestoreProject = true
    }

    private func rememberProject(_ id: String?) {
        // A choice or a record press during launch takes precedence over the first library scan.
        projectState.restored = true
        store.activeProjectID = id
        store.didRestoreProject = true
        projectState.defaults.set(id, forKey: Self.activeProjectDefaultsKey)
    }

    func setActiveProject(id: String?) {
        guard let id else { rememberProject(nil); return }
        guard let summary = projectSummary(id) else { return }
        if store.projects.contains(where: { $0.id == id }) {
            rememberProject(id)
        } else {
            let project = ProjectCatalog.materialized(summary)
            let members = summary.isImplicit ? summary.recordings : []
            guard canEditRecordings(members) else { return }
            saveProject(project, linking: members)
            rememberProject(project.id)
        }
    }

    private func projectSummary(_ id: String) -> ProjectSummary? {
        guard id != projectState.deletingID, let summary = store.projectSummaries.first(where: { $0.id == id }) else {
            store.showToast("Project not found")
            return nil
        }
        return summary
    }

    private func newProject(name: String?) -> Project {
        let now = Date()
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = trimmed.isEmpty
            ? ProjectCatalog.defaultName(for: now, existing: store.projectSummaries.map(\.project))
            : trimmed
        return Project(id: UUID().uuidString, name: title, createdAt: now, updatedAt: now)
    }

    @discardableResult
    func createProject(name: String?) async -> Project? {
        let project = newProject(name: name)
        let saving = saveProject(project, isNew: true)
        rememberProject(project.id)
        return await saving.value
    }

    /// Only called after a new folder is allocated. Appends keep their own dictionary, even if unlinked.
    func stampProject(in info: inout [String: Any], at url: URL) {
        let project: Project
        if let active = store.activeProject {
            project = active.project
        } else {
            project = newProject(name: nil)
            saveProject(project, isNew: true)
            rememberProject(project.id)
        }
        info["project_id"] = project.id
        info["project_name"] = project.name
        projectState.firstRecordings[project.id]?.insert(url)
    }

    func confirmProjectRecording(at url: URL) {
        if let id = projectState.firstRecordings.first(where: { $0.value.contains(url) })?.key {
            projectState.firstRecordings[id] = nil
        }
    }

    /// A cancelled first capture can race its project save or a second, independent side capture.
    func discardNewBundle(at url: URL) async {
        let removed = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            if fm.fileExists(atPath: url.path) {
                do { try fm.removeItem(at: url) } catch { return false }
            }
            return true
        }.value
        guard removed, let id = projectState.firstRecordings.first(where: { $0.value.contains(url) })?.key else { return }
        projectState.firstRecordings[id]?.remove(url)
        guard projectState.firstRecordings[id]?.isEmpty == true,
              !store.recordings.contains(where: { $0.projectID == id && $0.url != url }) else { return }
        projectState.firstRecordings[id] = nil
        if store.activeProjectID == id { rememberProject(nil) }
        _ = await projectState.write?.result
        await deleteProjectFile(id: id)
        await refreshLibrary()
    }

    private func canEditRecordings(_ recordings: [RecordingBundle]) -> Bool {
        guard !store.phase.isBusy, !store.doItAll.active,
              !recordings.contains(where: { isBundleExcludedFromRecovery($0.url) }) else {
            store.showToast("Finish recording before changing this project")
            return false
        }
        return true
    }

    /// Publish the new identity before returning to the camera. A second tap can immediately record
    /// into this project while its file and any older recordings are being updated off the main thread.
    @discardableResult
    private func saveProject(
        _ project: Project, linking recordings: [RecordingBundle] = [], isNew: Bool = false
    ) -> Task<Project?, Never> {
        projectState.revision &+= 1
        store.projects.removeAll { $0.id == project.id }
        store.projects.insert(project, at: 0)
        if isNew {
            projectState.firstRecordings[project.id] = []
            // Record must not regroup the entire library on the shutter path.
            let summary = ProjectCatalog.summaries(
                projects: [project], recordings: [], gear: store.gear, hasLensCalibration: !store.calibrations.isEmpty
            )
            store.projectSummaries.insert(contentsOf: summary, at: 0)
        } else {
            if !recordings.isEmpty {
                store.isLoadingLibrary = true
                let ids = Set(recordings.map(\.id))
                var list = store.recordings
                for i in list.indices where ids.contains(list[i].id) {
                    list[i].projectID = project.id
                    list[i].projectName = project.name
                }
                store.recordings = list
            }
            rebuildProjectSummaries()
        }

        let previous = projectState.write
        let write = Task.detached(priority: .userInitiated) { [files = projectState.files] in
            _ = await previous?.result
            let saved = try files.save(project)
            for recording in recordings {
                guard await BundleLibrary.assignProject(recording, projectID: project.id, projectName: project.name) != nil else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "Could not update \(recording.name)"])
                }
            }
            return saved
        }
        projectState.write = write
        return Task { @MainActor [weak self] in
            let result = await write.result
            guard let self else { return nil }
            if self.projectState.write == write { self.projectState.write = nil }
            switch result {
            case .success(let saved):
                if !recordings.isEmpty {
                    await self.refreshLibrary()
                } else if let i = self.store.projects.firstIndex(of: project),
                          let j = self.store.projectSummaries.firstIndex(where: { $0.project == project }) {
                    // ProjectStore normalizes dates. Never replace a newer edit with this completion.
                    self.store.projects[i] = saved
                    self.store.projectSummaries[j].project = saved
                    if self.store.projectSummaries[j].recordings.isEmpty {
                        self.store.projectSummaries[j].lastActivity = saved.updatedAt
                    }
                }
                return saved
            case .failure(let error):
                await self.refreshLibrary()
                self.store.showToast(error.localizedDescription)
                return nil
            }
        }
    }

    private func projectForEdit(_ summary: ProjectSummary) -> Project {
        guard var project = store.projects.first(where: { $0.id == summary.id }) else {
            return ProjectCatalog.materialized(summary)
        }
        project.updatedAt = Date()
        return project
    }

    func renameProject(id: String, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let summary = projectSummary(id), canEditRecordings(summary.recordings) else { return }
        var project = projectForEdit(summary)
        project.name = name
        _ = await saveProject(project, linking: summary.recordings).value
    }

    func setChecklistRow(_ kind: ProjectChecklistKind, skipped: Bool, inProject id: String) async {
        guard let summary = projectSummary(id) else { return }
        let members = summary.isImplicit ? summary.recordings : []
        guard members.isEmpty || canEditRecordings(members) else { return }
        var project = projectForEdit(summary)
        if skipped { project.skipped.insert(kind) } else { project.skipped.remove(kind) }
        _ = await saveProject(project, linking: members).value
    }

    @discardableResult
    func moveRecording(_ bundle: RecordingBundle, toProject id: String?) async -> RecordingBundle? {
        _ = await projectState.write?.result
        guard canEditRecordings([bundle]) else { return nil }
        var destination: Project?
        if let id {
            guard let summary = projectSummary(id) else { return nil }
            if let saved = store.projects.first(where: { $0.id == id }) {
                destination = saved
            } else {
                let project = ProjectCatalog.materialized(summary)
                let members = summary.isImplicit ? summary.recordings : []
                guard canEditRecordings(members),
                      let saved = await saveProject(project, linking: members).value else { return nil }
                destination = saved
            }
        }
        let result = await BundleLibrary.assignProject(bundle, projectID: destination?.id, projectName: destination?.name)
        if result == nil { store.showToast("Could not move \(bundle.name)") }
        if let destination, result != nil { projectState.firstRecordings[destination.id] = nil }
        await refreshLibrary()
        return result
    }

    private func deleteProjectFile(id: String) async {
        do {
            try await Task.detached(priority: .userInitiated) { [files = projectState.files] in
                try files.delete(id: id)
            }.value
        } catch ProjectStore.Error.notFound {
            // Recovered projects have no file.
        } catch {
            store.showToast(error.localizedDescription)
        }
    }

    func deleteProject(id: String, deleteRecordings: Bool) async {
        _ = await projectState.write?.result
        guard projectState.deletingID == nil, let summary = projectSummary(id),
              canEditRecordings(summary.recordings) else { return }
        projectState.deletingID = id
        defer { projectState.deletingID = nil }
        if store.activeProjectID == id { rememberProject(nil) }
        store.isLoadingLibrary = true
        for recording in summary.recordings {
            if deleteRecordings {
                guard await removeRecording(recording) else { await refreshLibrary(); return }
            } else if recording.projectID != nil {
                guard await BundleLibrary.assignProject(recording, projectID: nil, projectName: nil) != nil else {
                    store.showToast("Could not remove \(recording.name) from the project")
                    await refreshLibrary()
                    return
                }
            }
        }
        projectState.firstRecordings[id] = nil
        if store.projects.contains(where: { $0.id == id }) { await deleteProjectFile(id: id) }
        await refreshLibrary()
    }

    func exportProject(id: String) async throws -> URL {
        _ = await projectState.write?.result
        guard let summary = projectSummary(id) else { throw ProjectStore.Error.notFound(id) }
        return try await exportScriptTakes(summary.recordings, scriptTitle: summary.project.name, label: "Project")
    }
}
