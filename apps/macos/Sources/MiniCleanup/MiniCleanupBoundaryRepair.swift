import Foundation

/// Deterministic seam repair for whole-word deletion (port of `boundary_cleanup.clean_delete_text`). It removes
/// the deleted whitespace words, never adds, reorders, or rewrites retained words, and repairs only the
/// punctuation and casing seams a deletion leaves behind:
/// 1. Stranded commas: "is, uh, 14.5" -> "is 14.5", but a genuine clause comma survives.
/// 2. Lost sentence punctuation: "It works, um." -> "It works."
/// 3. Sentence-initial capitalization when the deleted opener was capitalized ("Like, could" -> "Could"),
///    never for mixed-case or technical tokens (iPhone, npm, shoutout.sh, 14.5).
/// 4. Seams: no dangling comma at the end, no duplicated punctuation-only tokens, no leading punctuation, and
///    runs of spaces collapse to one while newlines are preserved.
enum MiniCleanupBoundaryRepair {
    private static let continuationWords: Set<String> = Set("""
        a an the this that these those my your our their his her its
        to of in on at for with from by before after about into onto than as per via
        and or but nor so because if since unless until while whereas although though
        is are was were be been being am
        can could will would should shall may might must do does did have has had
        very really just
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let subjectPronouns: Set<String> = ["i", "you", "we", "they", "he", "she", "it"]
    private static let auxiliaries: Set<String> = Set(
        "can could will would should shall may might must do does did is are was were have has had"
            .split(separator: " ").map(String.init))
    private static let sentenceMarks: Set<Character> = [".", "?", "!", "…"]
    private static let sentenceClosers: Set<Character> = ["\"", "'", "\u{201D}", "\u{2019}", ")", "]"]
    private static let trailingMarks: Set<Character> = [",", ";", ":", ".", "?", "!", "…"]
    private static let softTrailingMarks: Set<Character> = [",", ";", ":"]
    private static let danglingTokens: Set<String> = ["-", "—", "–", ","]

    static func apply(source: String, deleting deleteIndices: Set<Int>) -> String {
        let matches = MiniCleanupText.words(in: source)
        let words = matches.map(\.text)
        let deleted = deleteIndices.filter { words.indices.contains($0) }
        if deleted.isEmpty { return source }
        let kept = words.indices.filter { !deleted.contains($0) }
        if kept.isEmpty { return "" }
        var text = words
        var positionOf: [Int: Int] = [:]
        for (position, index) in kept.enumerated() { positionOf[index] = position }

        for run in deletedRuns(deleted, count: words.count) {
            let before = run.lowerBound > 0 ? run.lowerBound - 1 : nil
            let after = run.upperBound < words.count ? run.upperBound : nil
            let firstDeleted = words[run.lowerBound]
            if let before {
                let terminal = sentenceEnd(of: words[run.upperBound - 1])
                if let terminal, sentenceEnd(of: text[before]) == nil,
                   after.map({ !startsLowercase(words[$0]) }) ?? true {
                    text[before] = removingSoftTrailing(text[before]) + terminal
                } else if text[before].hasSuffix(","),
                          after == nil || cannotEndClause(words, before, kept: kept, position: positionOf[before] ?? 0) {
                    text[before].removeLast()
                }
            }
            let isSentenceStart = before.map { sentenceEnd(of: text[$0]) != nil } ?? true
            if let after, isSentenceStart, startsUppercase(firstDeleted) {
                text[after] = capitalized(text[after])
            }
        }
        return join(source: source, matches: matches, kept: kept, text: text)
    }

    private static func join(source: String, matches: [MiniCleanupWord], kept: [Int], text: [String]) -> String {
        var tokens: [(gap: String, token: String)] = []
        for (position, index) in kept.enumerated() {
            var gap = position == 0 ? "" : String(source[matches[index - 1].range.upperBound..<matches[index].range.lowerBound])
            if !gap.unicodeScalars.contains("\n") { gap = position == 0 ? "" : " " }
            let token = text[index]
            let followsDeletion = index != (position == 0 ? 0 : kept[position - 1] + 1)
            if isPunctuationOnly(token) && followsDeletion {
                guard let previous = tokens.last?.token else { continue }  // no leading punctuation
                if isPunctuationOnly(previous)
                    || (previous.last.map(trailingMarks.contains) == true
                        && token.first.map(",;:.?!".contains) == true) {
                    continue  // ", ," / "— —" / "word, ,"
                }
            }
            tokens.append((gap, token))
        }
        if kept.last != matches.count - 1 {
            while let last = tokens.last?.token, danglingTokens.contains(last) { tokens.removeLast() }
        }
        guard let first = matches.first, let last = matches.last else { return source }
        return String(source[..<first.range.lowerBound])
            + tokens.map { $0.gap + $0.token }.joined()
            + String(source[last.range.upperBound...])
    }

    /// True when the kept word at `index` cannot end a clause, so a comma after it was filler-induced.
    private static func cannotEndClause(_ words: [String], _ index: Int, kept: [Int], position: Int) -> Bool {
        if position == 0 || sentenceEnd(of: words[kept[position - 1]]) != nil {
            return false  // sentence-initial "So," / "And," / "Well," keeps its discourse comma
        }
        let bare = bareWord(words[index])
        if continuationWords.contains(bare) { return true }
        if subjectPronouns.contains(bare) {
            return auxiliaries.contains(bareWord(words[kept[position - 1]]))  // "can you, um, drop"
        }
        return false
    }

    private static func deletedRuns(_ deleted: Set<Int>, count: Int) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        for index in 0...count {
            if index < count && deleted.contains(index) {
                if start == nil { start = index }
            } else if let runStart = start {
                runs.append(runStart..<index)
                start = nil
            }
        }
        return runs
    }

    /// The `[.?!…]["'”’)\]]*$` suffix, if the word ends a sentence.
    private static func sentenceEnd(of word: String) -> String? {
        var index = word.endIndex
        while index > word.startIndex, sentenceClosers.contains(word[word.index(before: index)]) {
            index = word.index(before: index)
        }
        guard index > word.startIndex else { return nil }
        let markIndex = word.index(before: index)
        return sentenceMarks.contains(word[markIndex]) ? String(word[markIndex...]) : nil
    }

    private static func removingSoftTrailing(_ word: String) -> String {
        var result = word
        while let last = result.last, softTrailingMarks.contains(last) { result.removeLast() }
        return result
    }

    /// Uppercases the first letter only of plain lowercase words (`[a-z][a-z']*[,;:.?!…]*`); leaves iPhone,
    /// paths, numbers, URLs, and already-capitalized words alone.
    private static func capitalized(_ word: String) -> String {
        var characters = word[...]
        guard let first = characters.first, ("a"..."z").contains(first) else { return word }
        characters = characters.dropFirst().drop { ("a"..."z").contains($0) || $0 == "'" }
        guard characters.allSatisfy(trailingMarks.contains) else { return word }
        return first.uppercased() + word.dropFirst()
    }

    private static func bareWord(_ word: String) -> String {
        String(String.UnicodeScalarView(word.unicodeScalars.filter { isWordScalar($0) || $0 == "'" })).lowercased()
    }

    private static func isPunctuationOnly(_ word: String) -> Bool {
        !word.unicodeScalars.contains { isAlphanumeric($0) }
    }

    private static func startsLowercase(_ word: String) -> Bool {
        word.unicodeScalars.first?.properties.isLowercase == true
    }

    private static func startsUppercase(_ word: String) -> Bool {
        word.unicodeScalars.first?.properties.isUppercase == true
    }

    /// Python regex `\w`: letters, numbers, and underscore.
    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        isAlphanumeric(scalar) || scalar == "_"
    }

    private static func isAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }
}
