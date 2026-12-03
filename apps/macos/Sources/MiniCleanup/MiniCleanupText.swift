import Foundation

/// A whitespace-delimited source word (Python `\S+`), with its UTF-16 offsets for token alignment.
struct MiniCleanupWord: Sendable {
    let range: Range<String.Index>
    let utf16Range: Range<Int>
    let text: String
}

enum MiniCleanupText {
    /// Python `str.isspace` for one code point.
    static func isPythonSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || (0x1C...0x1F).contains(scalar.value)
    }

    static func words(in text: String) -> [MiniCleanupWord] {
        var words: [MiniCleanupWord] = []
        let scalars = text.unicodeScalars
        var start: (index: String.Index, utf16: Int)?
        var utf16Offset = 0
        var index = scalars.startIndex
        while index < scalars.endIndex {
            let scalar = scalars[index]
            let isSpace = isPythonSpace(scalar)
            if isSpace, let wordStart = start {
                words.append(MiniCleanupWord(range: wordStart.index..<index, utf16Range: wordStart.utf16..<utf16Offset,
                                             text: String(text[wordStart.index..<index])))
                start = nil
            } else if !isSpace, start == nil {
                start = (index, utf16Offset)
            }
            utf16Offset += scalar.utf16.count
            index = scalars.index(after: index)
        }
        if let wordStart = start {
            words.append(MiniCleanupWord(range: wordStart.index..<text.endIndex,
                                         utf16Range: wordStart.utf16..<utf16Offset,
                                         text: String(text[wordStart.index...])))
        }
        return words
    }

    /// The four training-time word features: title-case, all-caps acronym, follows a sentence end,
    /// and ends with punctuation (Python `str.isalpha` / `isupper` per code point).
    static func features(for words: [String]) -> [[Float]] {
        var features: [[Float]] = []
        features.reserveCapacity(words.count)
        var previousLast: Unicode.Scalar?
        for word in words {
            var letters = 0
            var upperLetters = 0
            var firstLetterIsUpper = false
            var last: Unicode.Scalar = " "
            for scalar in word.unicodeScalars {
                last = scalar
                switch scalar.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                    let isUpper = scalar.properties.isUppercase
                    if letters == 0 { firstLetterIsUpper = isUpper }
                    letters += 1
                    if isUpper { upperLetters += 1 }
                default:
                    break
                }
            }
            let allUpper = upperLetters == letters
            let followsSentenceEnd = previousLast.map { $0 == "." || $0 == "?" || $0 == "!" } ?? true
            let endsWithPunctuation = [",", ".", "?", "!", ";", ":"].contains(last)
            features.append([
                letters > 0 && firstLetterIsUpper && !allUpper ? 1 : 0,
                letters >= 2 && allUpper ? 1 : 0,
                followsSentenceEnd ? 1 : 0,
                endsWithPunctuation ? 1 : 0,
            ])
            previousLast = last
        }
        return features
    }

    private static let emphasisWords: Set<String> = [
        "very", "really", "much", "so", "super", "way", "too", "far", "long", "many",
        "no", "yes", "ha", "bye", "hey", "wait", "please",
    ]

    /// Lowercased word with Unicode punctuation stripped (matches Python `normalized_word`).
    static func normalizedWord(_ word: String) -> String {
        String(String.UnicodeScalarView(word.lowercased().unicodeScalars.filter { !isPunctuation($0) }))
    }

    /// True when a CRF-predicted deletion span is an exact adjacent or periodic repeat of an adjacent copy
    /// (allowing hyphenated continuation on the final word of a multi-word repeat, e.g. "if you double" before
    /// "if you double-click"), while protecting single-word emphasis ("very, very", "much, much", "no, no").
    static func isSafeAdjacentRepeat(words: [String], span: Range<Int>) -> Bool {
        let length = span.count
        guard length > 0, span.lowerBound >= 0, span.upperBound <= words.count else { return false }
        let spanNorm = words[span].map(normalizedWord)
        guard spanNorm.allSatisfy({ !$0.isEmpty }) else { return false }
        if length == 1 && (emphasisWords.contains(spanNorm[0]) || words[span.lowerBound].hasSuffix(",")) {
            return false
        }

        func matchesCopy(_ unit: [String], at start: Int) -> Bool {
            let unitLength = unit.count
            guard start >= 0, start + unitLength <= words.count else { return false }
            let other = words[start..<(start + unitLength)].map(normalizedWord)
            if other == unit { return true }
            if unitLength >= 2, other.dropLast().elementsEqual(unit.dropLast()),
               words[start + unitLength - 1].lowercased().hasPrefix(unit[unitLength - 1] + "-") {
                return true
            }
            return false
        }

        if matchesCopy(spanNorm, at: span.upperBound) || matchesCopy(spanNorm, at: span.lowerBound - length) {
            return true
        }
        if length >= 2 {
            for unitLength in 1...(length / 2) where length.isMultiple(of: unitLength) {
                let unit = Array(spanNorm.prefix(unitLength))
                let repeats = length / unitLength
                let isPeriodic = (0..<repeats).allSatisfy { copy in
                    spanNorm[(copy * unitLength)..<((copy + 1) * unitLength)].elementsEqual(unit)
                }
                guard isPeriodic else { continue }
                if unitLength == 1 && emphasisWords.contains(unit[0]) { continue }
                if matchesCopy(unit, at: span.upperBound) || matchesCopy(unit, at: span.lowerBound - unitLength) {
                    return true
                }
            }
        }
        return false
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            return true
        default:
            return false
        }
    }
}
