import Foundation
import XCTest
@testable import MiniCleanup

final class MiniCleanupTokenizerTests: XCTestCase {
    func testByteLevelMergesAndWordAnchors() throws {
        let tokenizer = try MiniCleanupTokenizer(tokenizerJSON: Fixtures.tokenizerJSON())
        let tokens = tokenizer.encode("hello world")
        XCTAssertEqual(tokens.map(\.id), [259, 264])
        XCTAssertEqual(tokens.map(\.anchor), [0, 6])
    }

    func testUnmergedMultibyteWhitespaceAndAddedTokens() throws {
        let tokenizer = try MiniCleanupTokenizer(tokenizerJSON: Fixtures.tokenizerJSON())
        let tokens = tokenizer.encode("héllo [MASK]")
        // "é" stays as its two UTF-8 byte tokens, both anchored to its offset; the lone space has no anchor.
        XCTAssertEqual(tokens.map(\.id), [104, 0xC3, 0xA9, 257, 111, 32, 303])
        XCTAssertEqual(tokens.map(\.anchor), [0, 1, 1, 2, 4, -1, 6])
    }

    func testMergeOutsideVocabularyFailsClosed() throws {
        XCTAssertThrowsError(try MiniCleanupTokenizer(tokenizerJSON: Fixtures.tokenizerJSON(extraMerges: ["w x"])))
        XCTAssertThrowsError(try MiniCleanupTokenizer(tokenizerJSON: Data("{}".utf8)))
    }
}

final class MiniCleanupCRFTests: XCTestCase {
    func testSpanProbabilitiesMatchBruteForceEnumeration() throws {
        let head = try MiniCleanupHead(json: Fixtures.headJSON(
            temperature: 1.9,
            transitions: [[0.4, -0.7, -2.0], [0.1, -0.3, 1.2], [0.5, -0.2, 0.9]],
            start: [0.3, -0.1, -0.5], end: [0.2, -0.4, 0.1]))
        var generator = SeededGenerator(seed: 7)
        for _ in 0..<40 {
            let count = Int.random(in: 1...6, using: &generator)
            let emissions = (0..<(count * 3)).map { _ in Double.random(in: -6...6, using: &generator) }
            let decoded = head.spanProbabilities(emissions)
            let expected = bruteForceSpanProbabilities(head: head, emissions: emissions)
            XCTAssertEqual(decoded.count, count)
            for (actual, reference) in zip(decoded, expected) { XCTAssertEqual(actual, reference, accuracy: 1e-9) }
        }
    }

    func testBIOConstraintsAndThresholdedSpans() throws {
        let head = try MiniCleanupHead(json: Fixtures.headJSON())
        // A strong I at the first word cannot start a path; strong B then I forms one two-word span.
        let probabilities = head.spanProbabilities([
            0, -9, 9,
            0, 9, -9,
            0, -9, 9,
            9, -9, -9,
        ])
        XCTAssertEqual(probabilities[0], 0)
        XCTAssertGreaterThan(probabilities[1], 0.99)
        XCTAssertEqual(probabilities[1], probabilities[2])
        XCTAssertEqual(probabilities[3], 0)
    }

    private func bruteForceSpanProbabilities(head: MiniCleanupHead, emissions: [Double]) -> [Double] {
        let count = emissions.count / 3
        let e = emissions.map { $0 / head.temperature }
        var paths: [[Int]] = [[]]
        for _ in 0..<count { paths = paths.flatMap { path in (0..<3).map { path + [$0] } } }
        func score(_ path: [Int]) -> Double {
            var total = head.startScores[path[0]] + e[path[0]]
            for t in path.indices.dropFirst() {
                total += head.transitions[path[t - 1] * 3 + path[t]] + e[t * 3 + path[t]]
            }
            return total + head.endScores[path[path.count - 1]]
        }
        let scores = paths.map(score)
        let peak = scores.max() ?? 0
        let partition = scores.reduce(0) { $0 + exp($1 - peak) }
        let best = paths[scores.indices.max { scores[$0] < scores[$1] }!]
        var locked = [Double](repeating: 0, count: count)
        var t = 0
        while t < count {
            guard best[t] == MiniCleanupHead.tagB else { t += 1; continue }
            var end = t + 1
            while end < count && best[end] == MiniCleanupHead.tagI { end += 1 }
            let mass = zip(paths, scores).filter { path, _ in
                path[t] == MiniCleanupHead.tagB && (t + 1..<end).allSatisfy { path[$0] == MiniCleanupHead.tagI }
                    && (end == count || path[end] != MiniCleanupHead.tagI)
            }.reduce(0) { $0 + exp($1.1 - peak) }
            for k in t..<end { locked[k] = mass / partition }
            t = end
        }
        return locked
    }
}

final class MiniCleanupEngineTests: XCTestCase {
    func testPooledHeadDeletesScoredWordAndReportsEveryWord() async throws {
        let engine = try makeEngine { ids, _ in
            ids.flatMap { $0 == 259 ? [Float(5), -5] : [-5, 5] }
        }
        let result = await engine.cleanup(source: "hello world")
        XCTAssertEqual(result.finalText, "world")
        XCTAssertEqual(result.candidateText, "world")
        XCTAssertNil(result.fallbackReason)
        XCTAssertEqual(result.wordScores?.map(\.word), ["hello", "world"])
        let scores = try XCTUnwrap(result.wordDeleteProbabilities)
        XCTAssertGreaterThan(scores[0], MiniCleanupEngine.deletionThreshold)
        XCTAssertEqual(scores[1], 0)
        XCTAssertEqual(result.windows.map(\.width), [8])
        XCTAssertEqual(result.windows[0].inputIDs, [300, 259, 264, 301])
        XCTAssertEqual(result.windows[0].wordIDs, [-1, 0, 1, -1])
    }

    func testNoDeletionReturnsSourceExactly() async throws {
        let engine = try makeEngine { ids, _ in ids.flatMap { _ in [Float(-5), 5] } }
        let source = "  hello\tworld \n"
        let result = await engine.cleanup(source: source)
        XCTAssertTrue(result.finalText == source)
        XCTAssertEqual(result.wordDeleteProbabilities, [0, 0])
    }

    func testOverlappingWindowsCoverEveryWordAndPickBuckets() async throws {
        let engine = try makeEngine { ids, _ in ids.flatMap { $0 == 259 ? [Float(5), -5] : [-5, 5] } }
        let source = Array(repeating: "hello", count: 40).joined(separator: " ")
        let result = await engine.cleanup(source: source)
        XCTAssertNil(result.fallbackReason)
        // 79 content tokens, 30 per window, stride 4: windows start at tokens 0, 26, and 52.
        XCTAssertEqual(result.windows.map(\.inputIDs.count), [32, 32, 29])
        XCTAssertEqual(result.windows.map(\.width), [32, 32, 32])
        XCTAssertEqual(Set(result.windows.flatMap(\.globalWordIndices)), Set(0..<40))
        XCTAssertEqual(result.wordScores?.count, 40)
        XCTAssertEqual(result.finalText, "")
    }

    func testInvalidEncoderOutputFallsBackToSource() async throws {
        let source = "hello world"
        let nanEngine = try makeEngine { ids, _ in Array(repeating: .nan, count: ids.count * 2) }
        let nanResult = await nanEngine.cleanup(source: source)
        XCTAssertEqual(nanResult.finalText, source)
        XCTAssertNil(nanResult.candidateText)
        XCTAssertNil(nanResult.wordScores)
        XCTAssertNotNil(nanResult.fallbackReason)

        let shortEngine = try makeEngine { _, _ in [0] }
        let shortResult = await shortEngine.cleanup(source: source)
        XCTAssertEqual(shortResult.finalText, source)
        XCTAssertNotNil(shortResult.fallbackReason)
    }

    func testMismatchedOrMissingAssetsFailClosed() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("tokenizer"),
                                                withIntermediateDirectories: true)
        try Fixtures.headJSON().write(to: directory.appendingPathComponent(MiniCleanupEngine.headName))
        try Fixtures.tokenizerJSON().write(to: directory.appendingPathComponent(MiniCleanupEngine.tokenizerName))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent(MiniCleanupEngine.packageName),
                                                withIntermediateDirectories: true)
        let engine = MiniCleanupEngine(modelDirectory: directory)
        do {
            try await engine.prepare()
            XCTFail("Mismatched assets must not load")
        } catch {
            XCTAssertEqual(error as? MiniCleanupError, .unexpectedModelAssets)
        }
        let source = "Um, keep this exactly."
        let result = await engine.cleanup(source: source)
        XCTAssertEqual(result.finalText, source)
        XCTAssertNil(result.candidateText)
        XCTAssertEqual(result.fallbackReason, "unexpectedModelAssets")

        let missing = await MiniCleanupEngine(modelDirectory: directory.appendingPathComponent("missing"))
            .cleanup(source: source)
        XCTAssertEqual(missing.finalText, source)
        XCTAssertNotNil(missing.fallbackReason)
    }

    private func makeEngine(encoder: @escaping MiniCleanupEngine.Encoder) throws -> MiniCleanupEngine {
        MiniCleanupEngine(tokenizer: try MiniCleanupTokenizer(tokenizerJSON: Fixtures.tokenizerJSON()),
                          head: try MiniCleanupHead(json: Fixtures.headJSON()), encoder: encoder)
    }
}

/// Key cases from test_boundary_cleanup.py; brackets mark deleted words.
final class MiniCleanupBoundaryRepairTests: XCTestCase {
    func testStrandedCommasAfterWordsThatCannotEndAClause() {
        let cases = [
            ("the side shelf is, [uh,] 14.5 inches deep and the opening is just under 18 inches wide",
             "the side shelf is 14.5 inches deep and the opening is just under 18 inches wide"),
            ("send exactly eight blank postcards to booth twelve before, [um,] six",
             "send exactly eight blank postcards to booth twelve before six"),
            ("it's kind of slippery by the loading ramp so, [um,] take the path along the wall",
             "it's kind of slippery by the loading ramp so take the path along the wall"),
            ("put the words 'wait no wait no' on the first panel because, [uh,] that's the line the actor repeats",
             "put the words 'wait no wait no' on the first panel because that's the line the actor repeats"),
            ("can you, [um,] drop my library books at the return box on the way to the bakery",
             "can you drop my library books at the return box on the way to the bakery"),
            ("[um] leave the old meter by the boiler for now and, [uh,] take a photo of the reading",
             "leave the old meter by the boiler for now and take a photo of the reading"),
            ("put the missing dial on ticket 7601 so, [uh,] marta can look both of them up",
             "put the missing dial on ticket 7601 so marta can look both of them up"),
            ("Do you, [um,] want coffee?", "Do you want coffee?"),
            ("I guess is it just because, [like,] if it's going that long",
             "I guess is it just because if it's going that long"),
        ]
        for (marked, expected) in cases { XCTAssertEqual(clean(marked), expected, marked) }
    }

    func testGenuineCommasSurvive() {
        XCTAssertEqual(clean("If it rains, [um,] we'll stay inside."), "If it rains, we'll stay inside.")
        XCTAssertEqual(clean("Bring apples, [uh,] pears, and plums."), "Bring apples, pears, and plums.")
        XCTAssertEqual(clean("So, [uh,] NASA approved it."), "So, NASA approved it.")
        XCTAssertEqual(clean("Yes, I agree, [um] the first, second, and third points hold,"),
                       "Yes, I agree, the first, second, and third points hold,")
        XCTAssertEqual(clean("I did feel a little fried taking the interview, [but] and [a little bit] maybe a little "
                             + "bit rambly, but maybe I just wasn't looking for the exact answers"),
                       "I did feel a little fried taking the interview, and maybe a little bit rambly, but maybe I "
                       + "just wasn't looking for the exact answers")
    }

    func testSentenceInitialCapitalization() {
        XCTAssertEqual(clean("[Like,] could we just take the initial frame?"), "Could we just take the initial frame?")
        XCTAssertEqual(clean("Right? [Like,] it looks like the original."), "Right? It looks like the original.")
        XCTAssertEqual(clean("[He,] he's just now really starting to get interested."),
                       "He's just now really starting to get interested.")
        XCTAssertEqual(clean("There's no leak code like the other ones. [Like,] or it's just Imbue."),
                       "There's no leak code like the other ones. Or it's just Imbue.")
        XCTAssertEqual(clean("[um] leave it by the door. [uh] take the key"), "leave it by the door. take the key")
        XCTAssertEqual(clean("we can [Like] just go"), "we can just go")
    }

    func testAcronymsMixedCaseAndNumbersStayUntouched() {
        XCTAssertEqual(clean("[Um,] iPhone builds need the API key."), "iPhone builds need the API key.")
        XCTAssertEqual(clean("[Uh,] eBay is fine. [Like,] shoutout.sh is down."), "eBay is fine. shoutout.sh is down.")
        XCTAssertEqual(clean("[Um,] 14.5 inches is enough."), "14.5 inches is enough.")
    }

    func testSeamsAndPunctuation() {
        XCTAssertEqual(clean("That works for me, [um.] Thanks"), "That works for me. Thanks")
        XCTAssertEqual(clean("I like it, [uh]"), "I like it")
        XCTAssertEqual(clean("Use [Opus 5.5. Actually, no,] Fable 5.2 for this."), "Use Fable 5.2 for this.")
        XCTAssertEqual(clean("I want — [um] — the red one"), "I want — the red one")
        XCTAssertEqual(clean("the plan , [uh] , is fine"), "the plan , is fine")
        XCTAssertEqual(MiniCleanupBoundaryRepair.apply(source: "First line, um,\nsecond   line  uh  here",
                                                       deleting: [2, 5]),
                       "First line,\nsecond line here")
        XCTAssertEqual(clean("Okay, after the Imbiew meeting, remind me to [go over] go over these companies again"),
                       "Okay, after the Imbiew meeting, remind me to go over these companies again")
    }

    func testIdentityAndFullDeletion() {
        let source = "  Keep   this, exactly.  "
        XCTAssertTrue(MiniCleanupBoundaryRepair.apply(source: source, deleting: []) == source)
        XCTAssertEqual(MiniCleanupBoundaryRepair.apply(source: "um uh", deleting: [0, 1]), "")
    }

    func testSafeAdjacentRepeatHelper() {
        XCTAssertTrue(MiniCleanupText.isSafeAdjacentRepeat(words: ["when", "it", "when", "it", "goes"], span: 0..<2))
        XCTAssertTrue(MiniCleanupText.isSafeAdjacentRepeat(words: ["if", "you", "double", "if", "you", "double-click"], span: 0..<3))
        XCTAssertTrue(MiniCleanupText.isSafeAdjacentRepeat(words: ["and", "then", "and", "then", "and", "then"], span: 0..<4))
        XCTAssertTrue(MiniCleanupText.isSafeAdjacentRepeat(words: ["the", "the", "fix"], span: 0..<1))
        XCTAssertFalse(MiniCleanupText.isSafeAdjacentRepeat(words: ["much,", "much", "better"], span: 0..<1))
        XCTAssertFalse(MiniCleanupText.isSafeAdjacentRepeat(words: ["very", "very", "good"], span: 0..<1))
        XCTAssertFalse(MiniCleanupText.isSafeAdjacentRepeat(words: ["get", "rid", "of", "like", "a"], span: 2..<4))
    }

    private func clean(_ marked: String) -> String {
        var words: [String] = []
        var deleted: Set<Int> = []
        var inside = false
        for token in marked.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
            let opens = token.hasPrefix("[")
            let closes = token.hasSuffix("]") && !token.hasSuffix("[]")
            var word = opens ? String(token.dropFirst()) : token
            if closes { word = String(word.dropLast()) }
            inside = inside || opens
            if inside { deleted.insert(words.count) }
            words.append(word)
            inside = inside && !closes
        }
        return MiniCleanupBoundaryRepair.apply(source: words.joined(separator: " "), deleting: deleted)
    }
}

/// Runs against real exported assets, such as the built app's Contents/Resources/MiniCleanup.
final class MiniCleanupExportedModelTests: XCTestCase {
    func testDictationSmokeCasesAndWarmLatency() async throws {
        let engine = try await preparedEngine()
        let cases: [(String, (String) -> Bool)] = [
            ("Okay, after the Imbiew meeting, remind me to go over go over these companies again",
             { $0.contains("remind me to go over these companies again") && !$0.contains("go go over")
                 && !$0.contains("go over go over") }),
            ("Got two more intros from the Jake guy. Is the Jake the guy who introduced me to Raindrop as well?",
             { $0.components(separatedBy: "Jake").count == 3 }),
            ("Do Ezra Apple, my email, use my engineering email", { $0.hasPrefix("Do Ezra") }),
            ("I guess is it just because, like, if it's going that long",
             { $0.contains("because if it's") && !$0.contains("like,") }),
            ("There's no leak code like the other ones. Like, or it's just Imbue.",
             { $0.contains("ones. Or it's just Imbue.") && !$0.contains("Like,") }),
            ("To clarify, if you double if you double-click, you shouldn't see it",
             { $0.contains("if you double-click") && !$0.contains("double if you") }),
            ("This is much, much better than before",
             { $0 == "This is much, much better than before" }),
        ]
        for (source, isExpected) in cases {
            let result = await engine.cleanup(source: source)
            XCTAssertNil(result.fallbackReason, source)
            var latencies: [Double] = []
            for _ in 0..<25 { latencies.append(await engine.cleanup(source: source).elapsedMilliseconds) }
            latencies.sort()
            let scores = (result.wordScores ?? []).filter { $0.deletionScore > 0 }
                .map { "\($0.word)=\(String(format: "%.3f", $0.deletionScore))" }
            print("SMOKE output=\(result.finalText.debugDescription) spans=\(scores) "
                  + "warm_median_ms=\(String(format: "%.3f", latencies[latencies.count / 2])) "
                  + "warm_max_ms=\(String(format: "%.3f", latencies.last ?? 0))")
            XCTAssertTrue(isExpected(result.finalText), "Unexpected output: \(result.finalText)")
        }
        await engine.unload()
    }

    func testReferenceParityWhenProvided() async throws {
        guard let referencePath = ProcessInfo.processInfo.environment["MINI_CLEANUP_REFERENCE"] else {
            throw XCTSkip("Set MINI_CLEANUP_REFERENCE to the exported reference.jsonl")
        }
        struct Window: Decodable {
            let input_ids: [Int32]
            let word_ids: [Int]
            let global_word_indices: [Int]
        }
        struct Row: Decodable {
            let id: String
            let source: String
            let windows: [Window]
            let delete: [Int]
        }
        let rows = try String(contentsOfFile: referencePath, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
        let engine = try await preparedEngine()
        var maskMatches = 0
        for row in rows {
            let result = await engine.cleanup(source: row.source)
            XCTAssertNil(result.fallbackReason, row.id)
            XCTAssertEqual(result.windows.map(\.inputIDs), row.windows.map(\.input_ids), row.id)
            XCTAssertEqual(result.windows.map(\.wordIDs), row.windows.map(\.word_ids), row.id)
            XCTAssertEqual(result.windows.map(\.globalWordIndices), row.windows.map(\.global_word_indices), row.id)
            let deleted = (result.wordDeleteProbabilities ?? []).indices.filter {
                (result.wordDeleteProbabilities ?? [])[$0] >= MiniCleanupEngine.deletionThreshold
            }
            if deleted == row.delete { maskMatches += 1 }
        }
        print("PARITY tokenization=\(rows.count)/\(rows.count) masks=\(maskMatches)/\(rows.count)")
        XCTAssertGreaterThanOrEqual(maskMatches, rows.count - 3)
        await engine.unload()
    }

    private func preparedEngine() async throws -> MiniCleanupEngine {
        guard let directory = ProcessInfo.processInfo.environment["MINI_CLEANUP_ASSET_DIR"] else {
            throw XCTSkip("Set MINI_CLEANUP_ASSET_DIR to an exported Ettin-17M MiniCleanup directory")
        }
        let engine = MiniCleanupEngine(modelDirectory: URL(fileURLWithPath: directory))
        let start = ContinuousClock.now
        try await engine.prepare()
        print("LOAD prepare=\(start.duration(to: .now))")
        return engine
    }
}

private enum Fixtures {
    /// Byte-level vocabulary (byte b -> id b) plus merges for "hello" and " world", and four added tokens.
    static func tokenizerJSON(extraMerges: [String] = []) throws -> Data {
        var bytes = Array(33...126) + Array(161...172) + Array(174...255)
        var codes = bytes
        var next = 0
        for byte in 0..<256 where !bytes.contains(byte) {
            bytes.append(byte)
            codes.append(256 + next)
            next += 1
        }
        var vocabulary: [String: Int] = [:]
        for (byte, code) in zip(bytes, codes) {
            vocabulary[String(Character(Unicode.Scalar(UInt32(code))!))] = byte
        }
        let merged = ["he", "ll", "hell", "hello", "Ġw", "or", "Ġwor", "ld", "Ġworld"]
        for (offset, token) in merged.enumerated() { vocabulary[token] = 256 + offset }
        let merges = ["h e", "l l", "he ll", "hell o", "Ġ w", "o r", "Ġw or", "l d", "Ġwor ld"] + extraMerges
        let added = ["[CLS]", "[SEP]", "[PAD]", "[MASK]"].enumerated().map { ["id": 300 + $0, "content": $1] as [String: Any] }
        return try JSONSerialization.data(withJSONObject: [
            "model": ["type": "BPE", "vocab": vocabulary, "merges": merges],
            "added_tokens": added,
        ])
    }

    /// Hidden size 2: B scores hidden[0] - hidden[1]; I is strongly disfavored; O is neutral.
    static func headJSON(temperature: Double = 1, transitions: [[Double]] = Array(repeating: [0, 0, 0], count: 3),
                         start: [Double] = [0, 0, 0], end: [Double] = [0, 0, 0]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "hidden_size": 2,
            "norm_weight": Array(repeating: 1.0, count: 6),
            "norm_bias": Array(repeating: 0.0, count: 6),
            "norm_eps": 1e-5,
            "linear_weight": [[0.0, 0, 0, 0, 0, 0], [4.0, -4, 0, 0, 0, 0], [0.0, 0, 0, 0, 0, 0]],
            "linear_bias": [0.0, 0, -10],
            "crf_transitions": transitions,
            "crf_start_transitions": start,
            "crf_end_transitions": end,
            "temperature": temperature,
            "span_threshold": MiniCleanupEngine.deletionThreshold,
            "sequence_buckets": [8, 16, 32],
            "tokenizer": ["pad_token_id": 302, "cls_token_id": 300, "sep_token_id": 301, "max_length": 32,
                          "stride": 4],
        ] as [String: Any])
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}
