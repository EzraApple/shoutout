import Combine
import Foundation
import os

public struct MiniCleanupScoreAudit: Codable, Equatable, Sendable {
    public struct WordScore: Codable, Equatable, Sendable {
        public let word: String
        public let deletionScore: Double

        public init(word: String, deletionScore: Double) {
            self.word = word
            self.deletionScore = deletionScore
        }
    }

    public let deletionThreshold: Double
    /// One entry per source word, in the order it appears in languagePassInput.
    public let wordScores: [WordScore]

    public init(deletionThreshold: Double, wordScores: [WordScore]) {
        self.deletionThreshold = deletionThreshold
        self.wordScores = wordScores
    }
}

public struct TranscriptionHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var date: Date
    public var text: String
    public var wordCount: Int
    public var duration: TimeInterval
    public var model: String
    public var languagePassInput: String?
    public var languagePassCandidate: String?
    public var languagePassOutput: String?
    public var languagePassAccepted: Bool?
    public var languagePassFallbackReason: String?
    public var languagePassStyle: String?
    public var languagePassModel: String?
    public var miniCleanupScoreAudit: MiniCleanupScoreAudit?

    public init(
        id: UUID = UUID(),
        date: Date,
        text: String,
        wordCount: Int,
        duration: TimeInterval,
        model: String,
        languagePassInput: String? = nil,
        languagePassCandidate: String? = nil,
        languagePassOutput: String? = nil,
        languagePassAccepted: Bool? = nil,
        languagePassFallbackReason: String? = nil,
        languagePassStyle: String? = nil,
        languagePassModel: String? = nil,
        miniCleanupScoreAudit: MiniCleanupScoreAudit? = nil
    ) {
        self.id = id
        self.date = date
        self.text = text
        self.wordCount = wordCount
        self.duration = duration
        self.model = model
        self.languagePassInput = languagePassInput
        self.languagePassCandidate = languagePassCandidate
        self.languagePassOutput = languagePassOutput
        self.languagePassAccepted = languagePassAccepted
        self.languagePassFallbackReason = languagePassFallbackReason
        self.languagePassStyle = languagePassStyle
        self.languagePassModel = languagePassModel
        self.miniCleanupScoreAudit = miniCleanupScoreAudit
    }

    public var hasLanguagePassDetails: Bool {
        languagePassInput != nil
            || languagePassCandidate != nil
            || languagePassOutput != nil
            || languagePassAccepted != nil
            || languagePassFallbackReason != nil
            || languagePassStyle != nil
            || languagePassModel != nil
    }
}

public final class TranscriptionHistoryStore: ObservableObject {
    @Published public private(set) var entries: [TranscriptionHistoryEntry]

    private let fileURL: URL
    /// Uncapped, append-only JSON Lines copy of every recorded entry, beside the capped history file.
    public let archiveURL: URL
    private let maxEntries: Int
    private static let logger = Logger(subsystem: "com.ezraapple.shoutout", category: "TranscriptionHistory")

    public var recentEntries: [TranscriptionHistoryEntry] {
        entries.sorted { $0.date > $1.date }
    }

    public init(fileURL: URL, maxEntries: Int = 200) {
        self.fileURL = fileURL
        self.archiveURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("transcription-history-archive.jsonl")
        self.maxEntries = max(1, maxEntries)
        self.entries = Self.loadEntries(fileURL: fileURL)
            .sorted { $0.date > $1.date }
            .prefix(self.maxEntries)
            .map { $0 }
    }

    public static func defaultStore(bundleIdentifier: String? = Bundle.main.bundleIdentifier)
        -> TranscriptionHistoryStore
    {
        TranscriptionHistoryStore(fileURL: defaultFileURL(bundleIdentifier: bundleIdentifier))
    }

    public static func defaultFileURL(bundleIdentifier: String?) -> URL {
        let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
        let bundleID = bundleIdentifier ?? "com.ezraapple.shoutout"
        return appSupport
            .appendingPathComponent(bundleID)
            .appendingPathComponent("transcription-history.json")
    }

    public func record(
        text: String,
        duration: TimeInterval,
        date: Date = Date(),
        model: String,
        languagePassInput: String? = nil,
        languagePassCandidate: String? = nil,
        languagePassOutput: String? = nil,
        languagePassAccepted: Bool? = nil,
        languagePassFallbackReason: String? = nil,
        languagePassStyle: String? = nil,
        languagePassModel: String? = nil,
        miniCleanupScoreAudit: MiniCleanupScoreAudit? = nil
    ) throws {
        let normalizedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedText.isEmpty else {
            return
        }

        let entry = TranscriptionHistoryEntry(
            date: date,
            text: normalizedText,
            wordCount: Self.countWords(in: normalizedText),
            duration: max(duration, 0),
            model: model,
            languagePassInput: miniCleanupScoreAudit == nil
                ? Self.normalizedOptionalText(languagePassInput)
                : languagePassInput,
            languagePassCandidate: Self.normalizedOptionalText(languagePassCandidate),
            languagePassOutput: Self.normalizedOptionalText(languagePassOutput),
            languagePassAccepted: languagePassAccepted,
            languagePassFallbackReason: Self.normalizedOptionalText(languagePassFallbackReason),
            languagePassStyle: Self.normalizedOptionalText(languagePassStyle),
            languagePassModel: Self.normalizedOptionalText(languagePassModel),
            miniCleanupScoreAudit: miniCleanupScoreAudit
        )
        entries.insert(entry, at: 0)
        entries = Array(entries.prefix(maxEntries))
        appendToArchive(entry)
        try save()
    }

    public func clear() throws {
        entries = []
        try save()
    }

    /// Archive failures are logged and never block dictation or the capped history save.
    private func appendToArchive(_ entry: TranscriptionHistoryEntry) {
        do {
            try FileManager.default.createDirectory(
                at: archiveURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            var line = try encoder.encode(entry)
            line.append(0x0A)
            let descriptor = open(archiveURL.path, O_WRONLY | O_APPEND | O_CREAT, S_IRUSR | S_IWUSR)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            try handle.write(contentsOf: line)
        } catch {
            Self.logger.error("history archive append failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func save() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(entries)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func loadEntries(fileURL: URL) -> [TranscriptionHistoryEntry] {
        guard let data = try? Data(contentsOf: fileURL) else {
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([TranscriptionHistoryEntry].self, from: data)) ?? []
    }

    private static func countWords(in text: String) -> Int {
        let pattern = "[\\p{L}\\p{N}]+(?:[-'][\\p{L}\\p{N}]+)*"
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return 0
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, range: range)
    }

    private static func normalizedOptionalText(_ text: String?) -> String? {
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized?.isEmpty == false ? normalized : nil
    }
}
