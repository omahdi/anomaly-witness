import Darwin
import Foundation

final class ProjectStore: Sendable {
    static let folderName = "Projects"
    let rootURL: URL

    // The library and capture engine can use separate instances for the same directory.
    private static let lock = NSLock()

    enum Error: LocalizedError, Equatable {
        case invalidID(String)
        case notFound(String)
        case ioFailed

        var errorDescription: String? {
            switch self {
            case .invalidID: "Invalid project ID."
            case .notFound: "Project not found."
            case .ioFailed: "Could not access the project files."
            }
        }
    }

    convenience init(documentsRoot: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]) {
        self.init(projectsDirectory: documentsRoot.appending(path: Self.folderName, directoryHint: .isDirectory))
    }

    init(projectsDirectory: URL) {
        rootURL = projectsDirectory
    }

    func list() -> [Project] {
        do {
            return try withRoot {
                let files = try FileManager.default.contentsOfDirectory(
                    at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                )
                return files.compactMap { url -> Project? in
                    let id = url.deletingPathExtension().lastPathComponent
                    guard url.pathExtension == "json", Self.validID(id),
                          let project = SafeJSON.readDecodable(Project.self, from: url),
                          project.id == id else { return nil }
                    return project
                }.sorted {
                    if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                    return $0.id < $1.id
                }
            }
        } catch {
            AppLogger.warn("projects", "Could not read the projects folder.")
            return []
        }
    }

    @discardableResult
    func save(_ project: Project) throws -> Project {
        let url = try target(project.id)
        return try withRoot {
            guard !BundleFile.hasUnexpectedType(url) else { throw Error.invalidID(project.id) }
            let data = try ScriptJSON.encode(project)
            guard data.count <= SafeJSON.maxReadBytes else { throw Error.ioFailed }
            // Return the same fractional-second precision that a later list() will read.
            let stored = try ScriptJSON.decode(Project.self, from: data)
            try data.write(to: url, options: .atomic)
            return stored
        }
    }

    func delete(id: String) throws {
        let url = try target(id)
        try withRoot {
            guard BundleFile.isRegular(url) else { throw Error.notFound(id) }
            guard unlink(url.path) == 0 else { throw Error.ioFailed }
        }
    }

    private static func validID(_ id: String) -> Bool {
        id.utf8.count == 36 && UUID(uuidString: id) != nil
    }

    private func target(_ id: String) throws -> URL {
        guard Self.validID(id) else { throw Error.invalidID(id) }
        return rootURL.appending(path: "\(id).json", directoryHint: .notDirectory)
    }

    private func withRoot<T>(_ action: () throws -> T) throws -> T {
        try Self.lock.withLock {
            do {
                guard BundleFile.isDirectory(rootURL, orMissing: true) else { throw Error.ioFailed }
                try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
                guard BundleFile.isDirectory(rootURL) else { throw Error.ioFailed }
                return try action()
            } catch let error as Error {
                throw error
            } catch {
                throw Error.ioFailed
            }
        }
    }
}
