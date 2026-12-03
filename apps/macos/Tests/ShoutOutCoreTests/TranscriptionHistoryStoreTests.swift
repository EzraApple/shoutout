import XCTest
@testable import ShoutOutCore

final class TranscriptionHistoryStoreTests: XCTestCase {
    func testEmptyHistoryStartsEmpty() {
        let store = TranscriptionHistoryStore(fileURL: temporaryFileURL())
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(store.recentEntries.isEmpty)
    }

    func testRecordsAndPersistsTranscriptText() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL)

        try store.record(
            text: "hello from history",
            duration: 2.4,
            date: Date(timeIntervalSince1970: 10),
            model: "large"
        )

        let reloadedStore = TranscriptionHistoryStore(fileURL: fileURL)
        XCTAssertEqual(reloadedStore.recentEntries.first?.text, "hello from history")
        XCTAssertEqual(reloadedStore.recentEntries.first?.wordCount, 3)
        XCTAssertEqual(reloadedStore.recentEntries.first?.duration, 2.4)
        XCTAssertEqual(reloadedStore.recentEntries.first?.model, "large")
        XCTAssertNil(reloadedStore.recentEntries.first?.languagePassModel)
    }

    func testRecordsAndPersistsLanguagePassDetails() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL)

        try store.record(
            text: "Does this PR also make it actually register manage tabs?",
            duration: 2.4,
            date: Date(timeIntervalSince1970: 10),
            model: "large",
            languagePassInput: "Does this PR also make it a... actually register manage tabs?",
            languagePassCandidate: "Does this PR also make it a... actually register manage tabs?",
            languagePassOutput: "Does this PR also make it actually register manage tabs?",
            languagePassAccepted: true,
            languagePassFallbackReason: nil,
            languagePassStyle: "casual",
            languagePassModel: "native-mini-2026-10-21"
        )

        let entry = try XCTUnwrap(TranscriptionHistoryStore(fileURL: fileURL).recentEntries.first)
        XCTAssertEqual(
            entry.languagePassInput,
            "Does this PR also make it a... actually register manage tabs?"
        )
        XCTAssertEqual(
            entry.languagePassCandidate,
            "Does this PR also make it a... actually register manage tabs?"
        )
        XCTAssertEqual(
            entry.languagePassOutput,
            "Does this PR also make it actually register manage tabs?"
        )
        XCTAssertEqual(entry.languagePassAccepted, true)
        XCTAssertEqual(entry.languagePassStyle, "casual")
        XCTAssertEqual(entry.languagePassModel, "native-mini-2026-10-21")
        XCTAssertTrue(entry.hasLanguagePassDetails)
    }

    func testFormattedTranscriptKeepsRawMiniTraceSeparate() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL)
        let audit = MiniCleanupScoreAudit(
            deletionThreshold: 0.95,
            wordScores: [
                .init(word: "Um,", deletionScore: 0.97),
                .init(word: "we", deletionScore: 0.02),
                .init(word: "should", deletionScore: 0.01),
                .init(word: "send", deletionScore: 0.04),
                .init(word: "the", deletionScore: 0.005),
                .init(word: "notes", deletionScore: 0.001),
            ]
        )
        try store.record(text: "We should send the notes", duration: 2, model: "parakeet",
                         languagePassInput: "  Um, we should send the notes\n",
                         languagePassCandidate: "we should send the notes",
                         languagePassOutput: "we should send the notes",
                         languagePassAccepted: true,
                         languagePassModel: "native-mini-2026-10-21",
                         miniCleanupScoreAudit: audit)
        let entry = try XCTUnwrap(TranscriptionHistoryStore(fileURL: fileURL).recentEntries.first)
        XCTAssertEqual(entry.text, "We should send the notes")
        XCTAssertEqual(entry.languagePassInput, "  Um, we should send the notes\n")
        XCTAssertEqual(entry.languagePassOutput, "we should send the notes")
        XCTAssertEqual(entry.miniCleanupScoreAudit, audit)
    }

    func testIgnoresBlankTranscriptText() throws {
        let store = TranscriptionHistoryStore(fileURL: temporaryFileURL())

        try store.record(text: "   ", duration: 2, model: "large")

        XCTAssertTrue(store.entries.isEmpty)
    }

    func testRecentEntriesNewestFirst() throws {
        let store = TranscriptionHistoryStore(fileURL: temporaryFileURL())

        try store.record(text: "old", duration: 1, date: Date(timeIntervalSince1970: 1), model: "base")
        try store.record(text: "new", duration: 1, date: Date(timeIntervalSince1970: 2), model: "base")

        XCTAssertEqual(store.recentEntries.map(\.text), ["new", "old"])
    }

    func testCapsStoredEntries() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL, maxEntries: 2)

        try store.record(text: "one", duration: 1, date: Date(timeIntervalSince1970: 1), model: "base")
        try store.record(text: "two", duration: 1, date: Date(timeIntervalSince1970: 2), model: "base")
        try store.record(text: "three", duration: 1, date: Date(timeIntervalSince1970: 3), model: "base")

        XCTAssertEqual(store.recentEntries.map(\.text), ["three", "two"])

        let reloadedStore = TranscriptionHistoryStore(fileURL: fileURL, maxEntries: 2)
        XCTAssertEqual(reloadedStore.recentEntries.map(\.text), ["three", "two"])
    }

    func testClearRemovesHistory() throws {
        let store = TranscriptionHistoryStore(fileURL: temporaryFileURL())

        try store.record(text: "saved", duration: 1, model: "base")
        try store.clear()

        XCTAssertTrue(store.entries.isEmpty)
    }

    func testArchiveKeepsEveryEntryBeyondTheCap() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL, maxEntries: 3)
        let texts = ["one", "two", "three", "four", "five"]
        for (offset, text) in texts.enumerated() {
            try store.record(
                text: text, duration: 1, date: Date(timeIntervalSince1970: Double(offset + 1)), model: "base"
            )
        }

        XCTAssertEqual(store.recentEntries.map(\.text), ["five", "four", "three"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let saved = try decoder.decode([TranscriptionHistoryEntry].self, from: Data(contentsOf: fileURL))
        XCTAssertEqual(saved.map(\.text), ["five", "four", "three"])

        XCTAssertEqual(store.archiveURL.lastPathComponent, "transcription-history-archive.jsonl")
        XCTAssertEqual(store.archiveURL.deletingLastPathComponent(), fileURL.deletingLastPathComponent())
        let archive = try String(contentsOf: store.archiveURL, encoding: .utf8)
        XCTAssertTrue(archive.hasSuffix("\n"))
        let lines = archive.split(separator: "\n")
        XCTAssertEqual(lines.count, 5)
        let archived = try lines.map { try decoder.decode(TranscriptionHistoryEntry.self, from: Data($0.utf8)) }
        XCTAssertEqual(archived.map(\.text), texts)
        XCTAssertEqual(archived.map(\.date), (1...5).map { Date(timeIntervalSince1970: Double($0)) })
        XCTAssertTrue(lines[0].contains("\"date\":\"1970-01-01T00:00:01Z\""))
        XCTAssertEqual(Set(archived.map(\.id)).count, 5)
        XCTAssertEqual(Set(saved.map(\.id)), Set(archived.suffix(3).map(\.id)))
    }

    func testArchiveAppendsAcrossStoresAndSurvivesClear() throws {
        let fileURL = temporaryFileURL()
        try TranscriptionHistoryStore(fileURL: fileURL).record(text: "first\nline", duration: 1, model: "base")
        let store = TranscriptionHistoryStore(fileURL: fileURL)
        try store.clear()
        try store.record(text: "second", duration: 1, model: "base")

        let lines = try String(contentsOf: store.archiveURL, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[0].contains("first\\nline"))
        XCTAssertEqual(store.recentEntries.map(\.text), ["second"])
    }

    func testArchiveFailureDoesNotBlockRecording() throws {
        let fileURL = temporaryFileURL()
        let store = TranscriptionHistoryStore(fileURL: fileURL)
        try FileManager.default.createDirectory(at: store.archiveURL, withIntermediateDirectories: true)

        XCTAssertNoThrow(try store.record(text: "still saved", duration: 1, model: "base"))

        XCTAssertEqual(TranscriptionHistoryStore(fileURL: fileURL).recentEntries.map(\.text), ["still saved"])
    }

    private func temporaryFileURL() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("transcription-history.json")
    }
}
