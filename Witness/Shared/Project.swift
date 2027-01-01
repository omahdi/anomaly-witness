import Foundation

struct Project: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var skipped: Set<ProjectChecklistKind> = []
    var notes: String = ""
}

extension Project {
    private enum CodingKeys: String, CodingKey {
        case id, name, createdAt, updatedAt, skipped, notes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func date(_ key: CodingKeys) throws -> Date {
            let text = try c.decode(String.self, forKey: key)
            guard let value = ScriptJSON.parseDate(text) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: c, debugDescription: "Invalid project date.")
            }
            return value
        }
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        createdAt = try date(.createdAt)
        updatedAt = try c.contains(.updatedAt) ? date(.updatedAt) : createdAt
        // A checklist row introduced by a newer app must not hide the whole project.
        let kinds = (try? c.decode([String].self, forKey: .skipped)) ?? []
        skipped = Set(kinds.compactMap(ProjectChecklistKind.init(rawValue:)))
        notes = (try? c.decode(String.self, forKey: .notes)) ?? ""
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(ScriptJSON.formatDate(createdAt), forKey: .createdAt)
        try c.encode(ScriptJSON.formatDate(updatedAt), forKey: .updatedAt)
        try c.encode(skipped.map(\.rawValue).sorted(), forKey: .skipped)
        try c.encode(notes, forKey: .notes)
    }
}

enum ProjectChecklistKind: String, Codable, CaseIterable, Sendable {
    case footage, lighting, scan, cleanPlate, markers, lensCalibration
}

enum ProjectChecklistState: String, Sendable {
    case todo, partial, done, skipped
}

struct ProjectChecklistRow: Identifiable, Equatable, Sendable {
    var kind: ProjectChecklistKind
    var state: ProjectChecklistState
    var id: String { kind.rawValue }
}

enum ProjectExtra: String, CaseIterable, Sendable {
    case objectScan, faceScan, colorChart
}

struct ProjectSummary: Identifiable, Equatable, Sendable {
    var project: Project
    var isImplicit: Bool
    var recordings: [RecordingBundle]
    var checklist: [ProjectChecklistRow]
    var extras: [ProjectExtra]
    var lastActivity: Date
    var totalBytes: Int64
    var totalSeconds: Double
    var id: String { project.id }
}

enum ProjectCatalog {
    static func summaries(
        projects: [Project], recordings: [RecordingBundle], gear: Gear, hasLensCalibration: Bool,
        calendar: Calendar = .current, locale: Locale = .current
    ) -> [ProjectSummary] {
        let dayID = DateFormatter()
        dayID.locale = Locale(identifier: "en_US_POSIX")
        dayID.calendar = calendar
        dayID.timeZone = calendar.timeZone
        dayID.dateFormat = "'day-'yyyy-MM-dd"

        let saved = Dictionary(projects.map { ($0.id, $0) }, uniquingKeysWith: {
            $0.updatedAt >= $1.updatedAt ? $0 : $1
        })
        var groups = saved.mapValues { _ in [RecordingBundle]() }
        for recording in recordings {
            let id = recording.projectID ?? dayID.string(from: recording.date)
            groups[id, default: []].append(recording)
        }

        let supportsScan = gear.supports(.room) || gear.supports(.lidar)
        let extras = ProjectExtra.allCases.filter { extra in
            switch extra {
            case .objectScan: gear.supports(.object)
            case .faceScan: gear.supports(.face)
            case .colorChart: true
            }
        }
        return groups.compactMap { id, group -> ProjectSummary? in
            let takes = group.sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.id > $1.id
            }
            let project: Project
            let isImplicit: Bool
            if let stored = saved[id] {
                project = stored
                isImplicit = false
            } else {
                guard let newest = takes.first, let oldest = takes.last else { return nil }
                isImplicit = newest.projectID == nil
                let name = isImplicit ? nil : takes.lazy.compactMap(\.projectName).first
                project = Project(
                    id: id, name: name ?? dayName(newest.date, calendar: calendar, locale: locale),
                    createdAt: oldest.date, updatedAt: newest.date
                )
            }

            var done = Set<ProjectChecklistKind>()
            if hasLensCalibration { done.insert(.lensCalibration) }
            var hasProbe = false
            var bytes: Int64 = 0
            var seconds = 0.0
            for take in takes {
                if take.hasVideo { done.insert(.footage) }
                if take.hasHDRI && !take.hasScanLighting { done.insert(.lighting) }
                if take.hasScanLighting { hasProbe = true }
                if take.hasMesh || take.hasRoomPlan { done.insert(.scan) }
                if take.hasCleanPlate { done.insert(.cleanPlate) }
                if take.hasSurvey { done.insert(.markers) }
                let (sum, overflow) = bytes.addingReportingOverflow(take.sizeBytes)
                bytes = overflow ? .max : sum
                seconds += take.durationSeconds
            }
            let rows = ProjectChecklistKind.allCases.compactMap { kind -> ProjectChecklistRow? in
                if kind == .scan && !supportsScan { return nil }
                let state: ProjectChecklistState
                if done.contains(kind) { state = .done }
                else if project.skipped.contains(kind) { state = .skipped }
                else if kind == .lighting && hasProbe { state = .partial }
                else { state = .todo }
                return ProjectChecklistRow(kind: kind, state: state)
            }
            return ProjectSummary(
                project: project, isImplicit: isImplicit, recordings: takes, checklist: rows, extras: extras,
                lastActivity: takes.first?.date ?? project.updatedAt, totalBytes: bytes, totalSeconds: seconds
            )
        }.sorted {
            if $0.lastActivity != $1.lastActivity { return $0.lastActivity > $1.lastActivity }
            return $0.id < $1.id
        }
    }

    private static func dayName(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return date.formatted(style.month(.abbreviated).day())
    }

    static func defaultName(
        for date: Date, existing: [Project], calendar: Calendar = .current, locale: Locale = .current
    ) -> String {
        let base = dayName(date, calendar: calendar, locale: locale)
        let names = Set(existing.map(\.name))
        guard names.contains(base) else { return base }
        var suffix = 2
        while names.contains("\(base) (\(suffix))") { suffix += 1 }
        return "\(base) (\(suffix))"
    }

    static func activeProjectID(lastActiveID: String?, summaries: [ProjectSummary], now: Date = Date()) -> String? {
        guard let lastActiveID, let summary = summaries.first(where: { $0.id == lastActiveID }),
              !summary.isImplicit else { return nil }
        let age = now.timeIntervalSince(summary.lastActivity)
        return age >= 0 && age < 4 * 60 * 60 ? lastActiveID : nil
    }

    static func materialized(_ summary: ProjectSummary, now: Date = Date()) -> Project {
        var project = summary.project
        if summary.isImplicit { project.id = UUID().uuidString }
        project.createdAt = summary.recordings.last?.date ?? project.createdAt
        project.updatedAt = now
        return project
    }
}
