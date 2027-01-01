import Foundation

// MARK: - Errors

enum ScriptError: Error, LocalizedError, Equatable, Sendable {
    case invalidID(String)
    case invalidPayload(String)
    case payloadTooLarge(maxBytes: Int)
    case emptyScript
    case tooManyScripts(max: Int)
    case notFound(String)
    case unsupportedFile(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidID:
            "Script ID can only use letters, numbers, dots, hyphens, and underscores."
        case .invalidPayload(let detail):
            detail.isEmpty ? "The script data could not be read." : detail
        case .payloadTooLarge(let maxBytes):
            "Script is larger than the \(max(1, maxBytes / 1024)) KB limit."
        case .emptyScript:
            "The script has no text."
        case .tooManyScripts(let max):
            "Import up to \(max) scripts at a time."
        case .notFound:
            "Script not found."
        case .unsupportedFile:
            "Choose a .md, .txt or .json file."
        case .ioFailed(let detail):
            detail
        }
    }
}

// MARK: - Camera Hint

enum ScriptCameraHint: String, Codable, CaseIterable, Identifiable, Sendable {
    case front
    case back
    case both

    var id: String { rawValue }

    var label: String {
        switch self {
        case .front: "Front"
        case .back: "Back"
        case .both: "Both"
        }
    }

    var symbol: String {
        switch self {
        case .front: "person.crop.square"
        case .back: "camera"
        case .both: "camera.on.rectangle"
        }
    }

    var captureChoice: CaptureCameraChoice {
        switch self {
        case .front: .front
        case .back: .back
        case .both: .both
        }
    }

    init?(loose raw: String?) {
        guard let cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !cleaned.isEmpty else { return nil }
        switch cleaned {
        case "front", "selfie", "face", "truedepth": self = .front
        case "back", "rear", "main": self = .back
        case "both", "dual", "multicam": self = .both
        default: return nil
        }
    }
}

// MARK: - Parsed Script Structure

struct ScriptBeat: Codable, Equatable, Hashable, Identifiable, Sendable {
    var index: Int
    var title: String
    /// 0-based spoken display-word index where this beat begins.
    var wordIndex: Int

    var id: String { "\(index)-\(wordIndex)-\(title)" }

    enum CodingKeys: String, CodingKey {
        case index
        case title
        case wordIndex = "word_index"
    }
}

struct ScriptBeatTimestamp: Codable, Equatable, Hashable, Sendable {
    var index: Int
    var title: String
    var wordIndex: Int
    var tHost: Double
    var elapsedSeconds: Double

    enum CodingKeys: String, CodingKey {
        case index
        case title
        case wordIndex = "word_index"
        case tHost = "t_host"
        case elapsedSeconds = "elapsed_s"
    }
}

struct ScriptCue: Equatable, Hashable, Sendable {
    /// 0-based spoken display-word index where this cue occurs.
    var wordIndex: Int
    /// Original trimmed text inside `[...]`, preserving casing for display.
    var text: String
    /// Lowercased trimmed cue name (e.g. `"ride"`, `"doors"`).
    var normalized: String
}

enum ScriptSegment: Equatable, Hashable, Sendable {
    case heading(index: Int, title: String, wordIndex: Int)
    case cue(text: String, normalized: String, wordIndex: Int)
    case spoken(words: [String], startWordIndex: Int)
}

struct ScriptParagraph: Equatable, Hashable, Identifiable, Sendable {
    var id: Int
    var segments: [ScriptSegment]
    var isHeading: Bool
    var isCueOnly: Bool
    var startWordIndex: Int
    var endWordIndex: Int
}

struct ParsedScriptDocument: Equatable, Hashable, Sendable {
    var paragraphs: [ScriptParagraph]
    var displayWords: [String]
    var beats: [ScriptBeat]
    var cues: [ScriptCue]

    static let empty = ParsedScriptDocument(paragraphs: [], displayWords: [], beats: [], cues: [])

    /// First spoken paragraph, excluding headings and cues.
    var openingPreview: String {
        guard let first = paragraphs.first(where: { $0.startWordIndex < $0.endWordIndex }) else { return "" }
        return displayWords[first.startWordIndex..<first.endWordIndex].joined(separator: " ")
    }
}

// MARK: - Speech Model UI State

enum SpeechModelUIState: Equatable, Sendable {
    case unknown
    case unavailable
    case installed(localeID: String)
    case notInstalled(localeID: String)
    case downloading(localeID: String, fraction: Double?)
    case unsupported(localeID: String)
    case failed(message: String)

    var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    var canDownload: Bool {
        switch self {
        case .notInstalled, .failed: true
        default: false
        }
    }
}

// MARK: - Script Project (Canonical `Documents/Scripts/<id>.json`)

struct ScriptProject: Codable, Equatable, Hashable, Identifiable, Sendable {
    static let defaultWPM = 140
    static let minWPM = 100
    static let maxWPM = 220
    static let maxTitleLength = 120
    static let maxNotesLength = 2_000

    var id: String
    var title: String
    var body: String
    var notes: String?
    var camera: ScriptCameraHint?
    var wpm: Int?
    /// Optional explicit beat labels (e.g. from YAML frontmatter); `##` headings in `body` take precedence.
    var beats: [String]?
    var createdAt: Date
    var updatedAt: Date
    var isArchived: Bool

    init(
        id: String,
        title: String,
        body: String,
        notes: String? = nil,
        camera: ScriptCameraHint? = nil,
        wpm: Int? = nil,
        beats: [String]? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        isArchived: Bool = false
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.notes = notes
        self.camera = camera
        self.wpm = wpm
        self.beats = beats
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isArchived = isArchived
    }

    var effectiveWPM: Int {
        Self.clampWPM(wpm ?? Self.defaultWPM)
    }

    static func clampWPM(_ value: Int) -> Int {
        min(max(value, minWPM), maxWPM)
    }

    static func clampWPM(_ value: Double) -> Int? {
        guard value.isFinite else { return nil }
        let bounded = min(max(value.rounded(), Double(minWPM)), Double(maxWPM))
        return Int(bounded)
    }

    var parsed: ParsedScriptDocument {
        ScriptDocumentParser.parse(body)
    }

    var spokenWordCount: Int {
        parsed.displayWords.count
    }

    var estimatedSeconds: Int {
        Self.estimatedSeconds(wordCount: spokenWordCount, wpm: effectiveWPM)
    }

    var estimatedReadTimeLabel: String {
        Self.formatReadTime(seconds: estimatedSeconds)
    }

    static func estimatedSeconds(wordCount: Int, wpm: Int) -> Int {
        guard wordCount > 0 else { return 0 }
        let safeWPM = max(40, min(400, wpm))
        return max(1, Int((Double(wordCount) / Double(safeWPM) * 60.0).rounded()))
    }

    static func formatReadTime(seconds: Int) -> String {
        guard seconds > 0 else { return "0:00" }
        let m = seconds / 60
        let s = seconds % 60
        return String(format: "~%d:%02d", m, s)
    }

    /// Single-line opening preview taken from the first spoken text (excluding headings and cues).
    var openingPreview: String { parsed.openingPreview }

    /// Beats parsed from `##` headings in `body`, or fallback labels from `beats` frontmatter.
    var resolvedBeats: [ScriptBeat] {
        let docBeats = parsed.beats
        if !docBeats.isEmpty { return docBeats }
        guard let beats, !beats.isEmpty else { return [] }
        return beats.enumerated().map { idx, title in
            ScriptBeat(index: idx, title: title, wordIndex: 0)
        }
    }

    var trimmedNotes: String? {
        guard let n = notes?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty else { return nil }
        return n
    }

    // Canonical camelCase encoding; flexible camelCase/snake_case decoding.
    private enum CodingKeys: String, CodingKey {
        case id, title, body, notes, camera, wpm, beats, createdAt, updatedAt, isArchived
    }

    private enum AltKeys: String, CodingKey {
        case created_at, updated_at, is_archived, archived, done, text, note, pace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: AltKeys.self)
        id = try c.decode(String.self, forKey: .id)
        let rawTitle = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        let cleanTitle = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        title = cleanTitle.isEmpty ? "Untitled Script" : String(cleanTitle.prefix(Self.maxTitleLength))
        body = (try? c.decodeIfPresent(String.self, forKey: .body))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .text))
            ?? ""
        let rawNotes = (try? c.decodeIfPresent(String.self, forKey: .notes))
            ?? (try? alt.decodeIfPresent(String.self, forKey: .note))
        notes = rawNotes.flatMap {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? nil : String(t.prefix(Self.maxNotesLength))
        }
        if let camStr = try? c.decodeIfPresent(String.self, forKey: .camera) {
            camera = ScriptCameraHint(loose: camStr)
        } else {
            camera = nil
        }
        let intWPM = (try? c.decodeIfPresent(Int.self, forKey: .wpm))
            ?? (try? alt.decodeIfPresent(Int.self, forKey: .pace))
        let dblWPM = (try? c.decodeIfPresent(Double.self, forKey: .wpm)).flatMap(Self.clampWPM)
        wpm = intWPM.map(Self.clampWPM) ?? dblWPM
        beats = (try? c.decodeIfPresent([String].self, forKey: .beats))?
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if beats?.isEmpty == true { beats = nil }

        let now = Date.now
        createdAt = Self.decodeDate(c, key: .createdAt) ?? Self.decodeDate(alt, key: .created_at) ?? now
        updatedAt = Self.decodeDate(c, key: .updatedAt) ?? Self.decodeDate(alt, key: .updated_at) ?? createdAt
        isArchived = (try? c.decodeIfPresent(Bool.self, forKey: .isArchived))
            ?? (try? alt.decodeIfPresent(Bool.self, forKey: .is_archived))
            ?? (try? alt.decodeIfPresent(Bool.self, forKey: .archived))
            ?? (try? alt.decodeIfPresent(Bool.self, forKey: .done))
            ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(body, forKey: .body)
        try c.encodeIfPresent(trimmedNotes, forKey: .notes)
        try c.encodeIfPresent(camera, forKey: .camera)
        try c.encodeIfPresent(wpm.map(Self.clampWPM), forKey: .wpm)
        if let beats, !beats.isEmpty {
            try c.encode(beats, forKey: .beats)
        }
        try c.encode(ScriptJSON.formatDate(createdAt), forKey: .createdAt)
        try c.encode(ScriptJSON.formatDate(updatedAt), forKey: .updatedAt)
        try c.encode(isArchived, forKey: .isArchived)
    }

    private static func decodeDate<K: CodingKey>(_ container: KeyedDecodingContainer<K>, key: K) -> Date? {
        if let str = try? container.decodeIfPresent(String.self, forKey: key) {
            return ScriptJSON.parseDate(str)
        }
        if let secs = try? container.decodeIfPresent(Double.self, forKey: key), secs.isFinite {
            return Date(timeIntervalSince1970: secs)
        }
        return nil
    }
}

// MARK: - Draft & Pending Import

struct ScriptDraft: Equatable, Hashable, Identifiable, Sendable {
    var draftKey: UUID = UUID()
    /// Optional explicit ID for upsert. Validated strictly with `ScriptDocumentParser.isValidScriptID`.
    var scriptID: String?
    var title: String
    var body: String
    var notes: String?
    var camera: ScriptCameraHint?
    var wpm: Int?
    var beats: [String]?
    var isArchived: Bool?
    var createdAt: Date?
    var updatedAt: Date?

    var id: UUID { draftKey }

    init(
        draftKey: UUID = UUID(),
        scriptID: String? = nil,
        title: String,
        body: String,
        notes: String? = nil,
        camera: ScriptCameraHint? = nil,
        wpm: Int? = nil,
        beats: [String]? = nil,
        isArchived: Bool? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.draftKey = draftKey
        self.scriptID = scriptID
        self.title = title
        self.body = body
        self.notes = notes
        self.camera = camera
        self.wpm = wpm
        self.beats = beats
        self.isArchived = isArchived
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var effectiveWPM: Int { ScriptProject.clampWPM(wpm ?? ScriptProject.defaultWPM) }
    var spokenWordCount: Int { ScriptDocumentParser.parse(body).displayWords.count }
    var estimatedReadTimeLabel: String {
        ScriptProject.formatReadTime(
            seconds: ScriptProject.estimatedSeconds(wordCount: spokenWordCount, wpm: effectiveWPM)
        )
    }
}

struct PendingScriptImport: Identifiable, Equatable, Sendable {
    let id: UUID
    var drafts: [ScriptDraft]
    var sourceLabel: String

    init(id: UUID = UUID(), drafts: [ScriptDraft], sourceLabel: String) {
        self.id = id
        self.drafts = drafts
        self.sourceLabel = sourceLabel
    }

    var isBatch: Bool { drafts.count > 1 }
}

// MARK: - Bundle Snapshot (`slate/script.json`)

struct ScriptSnapshot: Codable, Equatable, Hashable, Sendable {
    static let relativePath = "slate/script.json"

    var schema: Int = 1
    var scriptID: String
    var scriptTitle: String
    var takeNumber: Int
    var body: String
    var notes: String?
    var camera: String?
    var wpm: Int?
    var beats: [ScriptBeat]
    var scrollMode: String?
    var beatTimestamps: [ScriptBeatTimestamp]?
    var capturedAt: String
    var scriptUpdatedAt: String?

    enum CodingKeys: String, CodingKey {
        case schema
        case scriptID = "script_id"
        case scriptTitle = "script_title"
        case takeNumber = "take_number"
        case body
        case notes
        case camera
        case wpm
        case beats
        case scrollMode = "scroll_mode"
        case beatTimestamps = "beat_timestamps"
        case capturedAt = "captured_at"
        case scriptUpdatedAt = "script_updated_at"
    }

    init(
        script: ScriptProject,
        takeNumber: Int,
        scrollMode: String? = nil,
        beatTimestamps: [ScriptBeatTimestamp]? = nil,
        capturedAt: Date = .now
    ) {
        self.schema = 1
        self.scriptID = script.id
        self.scriptTitle = script.title
        self.takeNumber = takeNumber
        self.body = script.body
        self.notes = script.trimmedNotes
        self.camera = script.camera?.rawValue
        self.wpm = script.effectiveWPM
        self.beats = script.resolvedBeats
        self.scrollMode = scrollMode
        self.beatTimestamps = (beatTimestamps?.isEmpty == false) ? beatTimestamps : nil
        self.capturedAt = ScriptJSON.formatDate(capturedAt)
        self.scriptUpdatedAt = ScriptJSON.formatDate(script.updatedAt)
    }
}

// MARK: - JSON & Date Helpers

enum ScriptJSON {
    static func formatDate(_ date: Date) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }

    static func parseDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return d
        }
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed) {
            return d
        }
        return nil
    }

    static func encode<T: Encodable>(_ value: T, pretty: Bool = true) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try JSONDecoder().decode(type, from: data)
    }
}

// MARK: - Pure-Swift Parser, ID Validation & Slugifier

enum ScriptDocumentParser {
    static let maxIDLength = 80
    static let maxBatchCount = 100
    static let maxFileBytes = 1_048_576 // 1 MB

    /// Strict allowlist for script IDs used as `Documents/Scripts/<id>.json` filenames.
    /// Rejects `/`, `\`, `\0`, `..`, leading/trailing `.`, whitespace, and non-ASCII characters.
    static func isValidScriptID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.utf8.count <= maxIDLength else { return false }
        guard !raw.contains(".."), !raw.hasSuffix(".") else { return false }
        var isFirst = true
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            if isFirst {
                guard isAlphaNum else { return false }
                isFirst = false
            } else {
                let isAllowedPunct = (v == 0x2D || v == 0x5F || v == 0x2E) // - _ .
                guard isAlphaNum || isAllowedPunct else { return false }
            }
        }
        return true
    }

    /// Returns `raw` trimmed iff it passes `isValidScriptID`, otherwise `nil`.
    static func validatedID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValidScriptID(trimmed) ? trimmed : nil
    }

    /// Generates a safe, readable ASCII slug from a title (or a short UUID slug when empty).
    static func slugify(_ title: String) -> String {
        let folded = title
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased()
        var out = ""
        out.reserveCapacity(min(folded.count, 60))
        var lastWasDash = true
        for scalar in folded.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39) || (v >= 0x61 && v <= 0x7A)
            if isAlphaNum {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
            if out.count >= 60 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty || !isValidScriptID(out) {
            return "script-" + UUID().uuidString.prefix(8).lowercased()
        }
        return out
    }

    /// Turns a filename stem such as `"why-fake-backgrounds"` into `"Why fake backgrounds"`.
    static func titleFromFilenameStem(_ stem: String) -> String {
        let spaced = stem
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        guard let first = spaced.first else { return "Untitled Script" }
        let cased = String(first).uppercased() + spaced.dropFirst()
        return String(cased.prefix(ScriptProject.maxTitleLength))
    }

    /// Normalizes UTF-8 BOM and CRLF/CR line endings to LF.
    static func normalizeText(_ raw: String) -> String {
        var s = raw
        if s.hasPrefix("\u{FEFF}") {
            s.removeFirst()
        }
        return s
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    /// Parses a script body into paragraphs, spoken display words, `##` beats, and `[cue]` markers.
    /// Headings and single-line non-nested `[...]` cues are excluded from `displayWords`.
    static func parse(_ body: String) -> ParsedScriptDocument {
        let normalized = normalizeText(body)
        guard !normalized.isEmpty else { return .empty }

        var paragraphs: [ScriptParagraph] = []
        var displayWords: [String] = []
        var beats: [ScriptBeat] = []
        var cues: [ScriptCue] = []

        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        for rawLine in lines {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            if let heading = parseHeading(trimmed) {
                let beatIdx = beats.count
                let wordIdx = displayWords.count
                beats.append(ScriptBeat(index: beatIdx, title: heading.title, wordIndex: wordIdx))
                paragraphs.append(ScriptParagraph(
                    id: paragraphs.count,
                    segments: [.heading(index: beatIdx, title: heading.title, wordIndex: wordIdx)],
                    isHeading: true,
                    isCueOnly: false,
                    startWordIndex: wordIdx,
                    endWordIndex: wordIdx
                ))
                continue
            }

            let startWord = displayWords.count
            var segments: [ScriptSegment] = []
            var hasSpoken = false
            var hasCue = false

            func appendSpoken(_ chunk: Substring) {
                let words = chunk.split(whereSeparator: \.isWhitespace).map(String.init)
                guard !words.isEmpty else { return }
                let segStart = displayWords.count
                displayWords.append(contentsOf: words)
                segments.append(.spoken(words: words, startWordIndex: segStart))
                hasSpoken = true
            }

            var cursor = trimmed.startIndex
            // Nested opens share a closing bracket. endIndex means none remain on this line.
            var nextClose = trimmed.startIndex
            while cursor < trimmed.endIndex {
                guard let open = trimmed[cursor...].firstIndex(of: "[") else {
                    appendSpoken(trimmed[cursor...])
                    break
                }
                if open > cursor {
                    appendSpoken(trimmed[cursor..<open])
                }
                let afterOpen = trimmed.index(after: open)
                if nextClose <= open {
                    nextClose = trimmed[afterOpen...].firstIndex(of: "]") ?? trimmed.endIndex
                }
                if nextClose < trimmed.endIndex {
                    let inside = trimmed[afterOpen..<nextClose]
                    if !inside.contains("[") {
                        let cueText = inside.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cueText.isEmpty {
                            let norm = cueText.lowercased()
                            let wIdx = displayWords.count
                            cues.append(ScriptCue(wordIndex: wIdx, text: cueText, normalized: norm))
                            segments.append(.cue(text: cueText, normalized: norm, wordIndex: wIdx))
                            hasCue = true
                        }
                        cursor = trimmed.index(after: nextClose)
                        continue
                    }
                }
                // Unclosed or nested bracket: treat literal `[` token as spoken text.
                let nextSpace = trimmed[open...].firstIndex(where: \.isWhitespace) ?? trimmed.endIndex
                appendSpoken(trimmed[open..<nextSpace])
                cursor = nextSpace
            }

            guard !segments.isEmpty else { continue }
            paragraphs.append(ScriptParagraph(
                id: paragraphs.count,
                segments: segments,
                isHeading: false,
                isCueOnly: hasCue && !hasSpoken,
                startWordIndex: startWord,
                endWordIndex: displayWords.count
            ))
        }

        return ParsedScriptDocument(
            paragraphs: paragraphs,
            displayWords: displayWords,
            beats: beats,
            cues: cues
        )
    }

    /// Detects ATX Markdown headings (`# Title`, `## Beat`, up to 6 `#`).
    static func parseHeading(_ trimmedLine: String) -> (level: Int, title: String)? {
        var level = 0
        var idx = trimmedLine.startIndex
        while idx < trimmedLine.endIndex, trimmedLine[idx] == "#", level < 7 {
            level += 1
            idx = trimmedLine.index(after: idx)
        }
        guard (1...6).contains(level), idx < trimmedLine.endIndex else { return nil }
        guard trimmedLine[idx] == " " || trimmedLine[idx] == "\t" else { return nil }
        var rest = trimmedLine[idx...].trimmingCharacters(in: .whitespaces)
        if rest.hasSuffix("#") {
            var end = rest.endIndex
            while end > rest.startIndex, rest[rest.index(before: end)] == "#" {
                end = rest.index(before: end)
            }
            if end > rest.startIndex, rest[rest.index(before: end)].isWhitespace {
                rest = rest[..<end].trimmingCharacters(in: .whitespaces)
            }
        }
        guard !rest.isEmpty else { return nil }
        return (level, rest)
    }

    /// Parses Markdown or plain text with optional simple YAML frontmatter:
    /// `id`, `title`, `notes`, `camera`, `wpm`, `beats`, `archived`/`done`/`isArchived`.
    static func parseMarkdown(
        _ raw: String,
        fallbackTitle: String? = nil,
        fallbackID: String? = nil
    ) -> ScriptDraft {
        let text = normalizeText(raw)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var fmID: String?
        var fmTitle: String?
        var fmNotes: String?
        var fmCamera: ScriptCameraHint?
        var fmWPM: Int?
        var fmBeats: [String]?
        var fmArchived: Bool?
        var bodyStartIndex = 0

        if let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---" {
            var closeIdx: Int?
            for i in 1..<lines.count {
                let t = lines[i].trimmingCharacters(in: .whitespaces)
                if t == "---" || t == "..." {
                    closeIdx = i
                    break
                }
            }
            if let closeIdx {
                bodyStartIndex = closeIdx + 1
                var i = 1
                while i < closeIdx {
                    let line = lines[i]
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed.hasPrefix("#") {
                        i += 1
                        continue
                    }
                    guard let colon = line.firstIndex(of: ":") else {
                        i += 1
                        continue
                    }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let rawVal = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    i += 1

                    if key == "beats" {
                        if rawVal.hasPrefix("["), rawVal.hasSuffix("]") {
                            let inner = String(rawVal.dropFirst().dropLast())
                            let items = splitInlineYAMLList(inner)
                            if !items.isEmpty { fmBeats = items }
                        } else if rawVal.isEmpty {
                            var items: [String] = []
                            while i < closeIdx {
                                let sub = lines[i].trimmingCharacters(in: .whitespaces)
                                if sub.hasPrefix("- ") || sub.hasPrefix("-\t") {
                                    let item = unquoteYAML(String(sub.dropFirst(2)))
                                    if !item.isEmpty { items.append(item) }
                                    i += 1
                                } else if sub.isEmpty {
                                    i += 1
                                } else {
                                    break
                                }
                            }
                            if !items.isEmpty { fmBeats = items }
                        } else {
                            let items = splitInlineYAMLList(rawVal)
                            if !items.isEmpty { fmBeats = items }
                        }
                        continue
                    }

                    let value: String
                    if rawVal == "|" || rawVal == ">" || rawVal == "|-" || rawVal == ">-" {
                        let fold = rawVal.hasPrefix(">")
                        var block: [String] = []
                        while i < closeIdx {
                            let candidate = lines[i]
                            if candidate.trimmingCharacters(in: .whitespaces).isEmpty {
                                block.append("")
                                i += 1
                            } else if candidate.hasPrefix(" ") || candidate.hasPrefix("\t") {
                                block.append(candidate.trimmingCharacters(in: .whitespaces))
                                i += 1
                            } else {
                                break
                            }
                        }
                        let joined = fold ? block.filter { !$0.isEmpty }.joined(separator: " ") : block.joined(separator: "\n")
                        value = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        value = unquoteYAML(rawVal)
                    }

                    switch key {
                    case "id", "slug":
                        if !value.isEmpty { fmID = value }
                    case "title", "name":
                        if !value.isEmpty { fmTitle = value }
                    case "notes", "note":
                        if !value.isEmpty { fmNotes = String(value.prefix(ScriptProject.maxNotesLength)) }
                    case "camera", "cam":
                        fmCamera = ScriptCameraHint(loose: value)
                    case "wpm", "pace", "speed":
                        if let n = Int(value) {
                            fmWPM = ScriptProject.clampWPM(n)
                        } else if let d = Double(value) {
                            fmWPM = ScriptProject.clampWPM(d)
                        }
                    case "archived", "isarchived", "is_archived", "done":
                        switch value.lowercased() {
                        case "true", "yes", "1": fmArchived = true
                        case "false", "no", "0": fmArchived = false
                        default: break
                        }
                    default:
                        break
                    }
                }
            }
        }

        var bodyEndIndex = lines.endIndex
        func isBlank(_ line: String) -> Bool {
            line.isEmpty || line.trimmingCharacters(in: .whitespaces).isEmpty
        }
        func skipBlankLines() {
            while bodyStartIndex < bodyEndIndex, isBlank(lines[bodyStartIndex]) {
                bodyStartIndex += 1
            }
        }
        skipBlankLines()
        while bodyEndIndex > bodyStartIndex, isBlank(lines[bodyEndIndex - 1]) {
            bodyEndIndex -= 1
        }

        // If no frontmatter title, promote a leading single `# Title` H1 (leaving `## Beat` intact).
        if fmTitle == nil, bodyStartIndex < bodyEndIndex,
           let heading = parseHeading(lines[bodyStartIndex].trimmingCharacters(in: .whitespaces)),
           heading.level == 1 {
            fmTitle = heading.title
            bodyStartIndex += 1
            skipBlankLines()
        }

        let resolvedTitle: String = {
            let candidate = (fmTitle ?? fallbackTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return candidate.isEmpty ? "Untitled Script" : String(candidate.prefix(ScriptProject.maxTitleLength))
        }()

        let body = lines[bodyStartIndex..<bodyEndIndex].joined(separator: "\n")
        return ScriptDraft(
            scriptID: fmID ?? fallbackID,
            title: resolvedTitle,
            body: body,
            notes: fmNotes,
            camera: fmCamera,
            wpm: fmWPM,
            beats: fmBeats,
            isArchived: fmArchived
        )
    }

    /// Parses a single script JSON object, a JSON array of scripts, or `{"scripts": [...]}`.
    static func parseJSON(_ data: Data, allowEmptyBody: Bool = false) throws -> [ScriptDraft] {
        guard data.count <= maxFileBytes else {
            throw ScriptError.payloadTooLarge(maxBytes: maxFileBytes)
        }
        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            throw ScriptError.invalidPayload("Invalid JSON.")
        }

        let items: [[String: Any]]
        if let dict = obj as? [String: Any] {
            if let wrapped = dict["scripts"] {
                guard let arr = wrapped as? [[String: Any]] else {
                    throw ScriptError.invalidPayload("\"scripts\" must be an array of script objects.")
                }
                items = arr
            } else {
                items = [dict]
            }
        } else if let arr = obj as? [Any] {
            var parsed: [[String: Any]] = []
            parsed.reserveCapacity(arr.count)
            for el in arr {
                guard let d = el as? [String: Any] else {
                    throw ScriptError.invalidPayload("Every item in the array must be a script object.")
                }
                parsed.append(d)
            }
            items = parsed
        } else {
            throw ScriptError.invalidPayload("Expected a script object or array.")
        }

        guard !items.isEmpty else {
            throw ScriptError.emptyScript
        }
        guard items.count <= maxBatchCount else {
            throw ScriptError.tooManyScripts(max: maxBatchCount)
        }

        return try items.map { try draft(from: $0, allowEmptyBody: allowEmptyBody) }
    }

    private static func draft(from dict: [String: Any], allowEmptyBody: Bool) throws -> ScriptDraft {
        var explicitID: String?
        if let rawID = dict["id"] as? String {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard isValidScriptID(trimmed) else {
                    throw ScriptError.invalidID(trimmed)
                }
                explicitID = trimmed
            }
        } else if dict["id"] != nil, !(dict["id"] is NSNull) {
            throw ScriptError.invalidID("")
        }

        let rawBody = (dict["body"] as? String) ?? (dict["text"] as? String) ?? ""
        let body = normalizeText(rawBody).trimmingCharacters(in: .newlines)
        if !allowEmptyBody, body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ScriptError.emptyScript
        }

        let rawTitle = ((dict["title"] as? String) ?? (dict["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title: String
        if !rawTitle.isEmpty {
            title = String(rawTitle.prefix(ScriptProject.maxTitleLength))
        } else {
            title = parseMarkdown(body).title
        }

        let rawNotes = ((dict["notes"] as? String) ?? (dict["note"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = rawNotes.flatMap { $0.isEmpty ? nil : String($0.prefix(ScriptProject.maxNotesLength)) }

        let camera = ScriptCameraHint(loose: dict["camera"] as? String)

        let wpm: Int? = {
            let val = dict["wpm"] ?? dict["pace"]
            if let n = val as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() {
                return ScriptProject.clampWPM(n.doubleValue)
            }
            if let s = val as? String, let n = Int(s.trimmingCharacters(in: .whitespaces)) {
                return ScriptProject.clampWPM(n)
            }
            return nil
        }()

        let beats: [String]? = {
            guard let arr = dict["beats"] as? [String] else { return nil }
            let clean = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return clean.isEmpty ? nil : clean
        }()

        let isArchived: Bool? = {
            for key in ["isArchived", "is_archived", "archived", "done"] {
                if let n = dict[key] as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
                    return n.boolValue
                }
            }
            return nil
        }()

        let createdAt = ((dict["createdAt"] as? String) ?? (dict["created_at"] as? String)).flatMap(ScriptJSON.parseDate)
        let updatedAt = ((dict["updatedAt"] as? String) ?? (dict["updated_at"] as? String)).flatMap(ScriptJSON.parseDate)

        return ScriptDraft(
            scriptID: explicitID,
            title: title,
            body: body,
            notes: notes,
            camera: camera,
            wpm: wpm,
            beats: beats,
            isArchived: isArchived,
            createdAt: createdAt,
            updatedAt: updatedAt
        )
    }

    private static func unquoteYAML(_ raw: String) -> String {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.count >= 2 else { return s }
        if s.hasPrefix("\""), s.hasSuffix("\"") {
            let inner = String(s.dropFirst().dropLast())
            var out = ""
            var escaped = false
            for ch in inner {
                if escaped {
                    switch ch {
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    default: out.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else {
                    out.append(ch)
                }
            }
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasPrefix("'"), s.hasSuffix("'") {
            return String(s.dropFirst().dropLast())
                .replacingOccurrences(of: "''", with: "'")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func splitInlineYAMLList(_ inner: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        for ch in inner {
            if let q = quote {
                current.append(ch)
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
                current.append(ch)
            } else if ch == "," {
                let item = unquoteYAML(current)
                if !item.isEmpty { result.append(item) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        let last = unquoteYAML(current)
        if !last.isEmpty { result.append(last) }
        return result
    }
}

// MARK: - Deep Link (`witness://script?...`)

enum ScriptDeepLink {
    /// Maximum decoded script payload accepted from a `witness://` URL (64 KB).
    static let maxPayloadBytes = 64 * 1024
    /// Maximum raw URL length allowing base64url expansion of a 64 KB JSON payload.
    static let maxEncodedURLBytes = (maxPayloadBytes * 4 / 3) + 2048

    static func isScriptURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "witness" else { return false }
        let host = url.host(percentEncoded: false)?.lowercased() ?? ""
        return host == "script" || host == "scripts"
    }

    static func parse(_ url: URL) throws -> PendingScriptImport {
        guard isScriptURL(url) else {
            throw ScriptError.invalidPayload("Unsupported link.")
        }
        let rawCount = url.absoluteString.utf8.count
        guard rawCount <= maxEncodedURLBytes else {
            throw ScriptError.payloadTooLarge(maxBytes: maxPayloadBytes)
        }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ScriptError.invalidPayload("Malformed link.")
        }
        let path = components.path.lowercased()
        guard path.isEmpty || path == "/" || path == "/import" else {
            throw ScriptError.invalidPayload("Unsupported script link path.")
        }

        let items = components.queryItems ?? []
        func value(_ name: String) -> String? {
            items.first { $0.name.lowercased() == name }?.value
        }

        if let encoded = value("data"), !encoded.isEmpty {
            guard let decoded = decodeBase64URL(encoded) else {
                throw ScriptError.invalidPayload("Could not decode script link data.")
            }
            guard decoded.count <= maxPayloadBytes else {
                throw ScriptError.payloadTooLarge(maxBytes: maxPayloadBytes)
            }
            let drafts = try ScriptDocumentParser.parseJSON(decoded, allowEmptyBody: false)
            return PendingScriptImport(drafts: drafts, sourceLabel: "Link")
        }

        let totalDecodedBytes = items.reduce(0) { $0 + $1.name.utf8.count + ($1.value?.utf8.count ?? 0) }
        guard totalDecodedBytes <= maxPayloadBytes else {
            throw ScriptError.payloadTooLarge(maxBytes: maxPayloadBytes)
        }

        let rawBody = value("body") ?? value("text") ?? ""
        guard !rawBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScriptError.emptyScript
        }

        var explicitID: String?
        if let rawID = value("id")?.trimmingCharacters(in: .whitespacesAndNewlines), !rawID.isEmpty {
            guard ScriptDocumentParser.isValidScriptID(rawID) else {
                throw ScriptError.invalidID(rawID)
            }
            explicitID = rawID
        }

        let rawTitle = value("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = ScriptDocumentParser.parseMarkdown(
            rawBody,
            fallbackTitle: (rawTitle?.isEmpty == false) ? rawTitle : nil,
            fallbackID: explicitID
        )
        if let rawTitle, !rawTitle.isEmpty {
            draft.title = String(rawTitle.prefix(ScriptProject.maxTitleLength))
        }
        if let explicitID {
            draft.scriptID = explicitID
        } else if let fmID = draft.scriptID, !ScriptDocumentParser.isValidScriptID(fmID) {
            throw ScriptError.invalidID(fmID)
        }
        if let notes = value("notes")?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            draft.notes = String(notes.prefix(ScriptProject.maxNotesLength))
        }
        if let cam = ScriptCameraHint(loose: value("camera")) {
            draft.camera = cam
        }
        if let wpmRaw = value("wpm"), let wpm = Int(wpmRaw.trimmingCharacters(in: .whitespaces)) {
            draft.wpm = ScriptProject.clampWPM(wpm)
        }
        guard !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ScriptError.emptyScript
        }
        return PendingScriptImport(drafts: [draft], sourceLabel: "Link")
    }

    static func decodeBase64URL(_ input: String) -> Data? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var b64 = trimmed
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return nil }
        if rem > 0 {
            b64.append(String(repeating: "=", count: 4 - rem))
        }
        return Data(base64Encoded: b64)
    }
}

// MARK: - Derived Take Helpers (Single Source of Truth)

enum ScriptTakeHelper {
    /// Returns recordings linked to `scriptID`, ordered `Take 1, Take 2, Take 3…` (then by date).
    static func takes(for scriptID: String, in recordings: [RecordingBundle]) -> [RecordingBundle] {
        recordings
            .filter { $0.scriptID == scriptID }
            .sorted { lhs, rhs in
                switch (lhs.scriptTakeNumber, rhs.scriptTakeNumber) {
                case let (a?, b?) where a != b:
                    return a < b
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    if lhs.date != rhs.date { return lhs.date < rhs.date }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
    }

    /// Next monotonic take number, saturating at the largest supported value.
    static func nextTakeNumber(for scriptID: String, in recordings: [RecordingBundle]) -> Int {
        let valid = 1...999_999
        var count = 0
        var highest = 0
        for recording in recordings where recording.scriptID == scriptID {
            count += 1
            if let number = recording.scriptTakeNumber, valid.contains(number) {
                highest = max(highest, number)
            }
        }
        let last = max(highest, count)
        return last < valid.upperBound ? last + 1 : valid.upperBound
    }

    /// Default human-readable `info.json` title, e.g. `"Why Fake Backgrounds Look Fake · Take 2"`,
    /// keeping the ` · Take N` suffix intact within `maxLength` (matching `BundleLibrary.maxTitleLength`).
    static func defaultTitle(scriptTitle: String, takeNumber: Int, maxLength: Int = 80) -> String {
        let suffix = " · Take \(max(1, takeNumber))"
        let clean = scriptTitle
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return "Take \(max(1, takeNumber))" }
        let budget = max(1, maxLength - suffix.count)
        if clean.count <= budget {
            return clean + suffix
        }
        let trimmed = String(clean.prefix(max(1, budget - 1))).trimmingCharacters(in: .whitespaces)
        return trimmed + "…" + suffix
    }
}

// MARK: - AppIntents Bridge

@MainActor
enum ScriptIntentBridge {
    static var onScriptsChanged: (@MainActor () -> Void)?
    static var onOpenScript: (@MainActor (String) -> Void)?
    static var pendingOpenScriptID: String?

    static func notifyScriptsChanged() {
        onScriptsChanged?()
    }

    static func requestOpenScript(id: String) {
        if let onOpenScript {
            onOpenScript(id)
        } else {
            pendingOpenScriptID = id
        }
    }
}