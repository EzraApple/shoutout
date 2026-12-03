import Foundation

/// One content token and the UTF-16 offset of its first non-whitespace character (-1 when it has none).
struct MiniCleanupToken: Equatable, Sendable {
    let id: Int32
    let anchor: Int
}

/// Byte-level BPE matching the Hugging Face `tokenizer.json` used by Ettin/ModernBERT: NFC input, added-token
/// splitting (leftmost-longest), the GPT-2 ByteLevel pre-tokenizer (no prefix space), and BPE merges without
/// unknown tokens or dropout. Returns content tokens only; the engine adds [CLS]/[SEP] per window.
struct MiniCleanupTokenizer: Sendable {
    typealias Cache = [String: [Piece]]

    struct Piece: Sendable {
        let id: Int32
        let byteStart: Int
        let byteCount: Int
    }

    private let vocabulary: [String: Int32]
    private let mergeRanks: [String: Int]
    private let addedTokensByFirstUnit: [UInt16: [(units: [UInt16], id: Int32)]]
    private let byteToUnicode: [String]
    private let pretokenizer: NSRegularExpression

    init(tokenizerJSON data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any], model["type"] as? String == "BPE",
              let rawVocabulary = model["vocab"] as? [String: Int],
              let rawMerges = model["merges"] as? [Any],
              let addedTokens = root["added_tokens"] as? [[String: Any]] else {
            throw MiniCleanupError.invalidTokenizer
        }
        var vocabulary = rawVocabulary.mapValues(Int32.init)
        var ranks: [String: Int] = [:]
        for (rank, merge) in rawMerges.enumerated() {
            let pair = (merge as? [String]) ?? (merge as? String)?.split(separator: " ").map(String.init)
            guard let pair, pair.count == 2, vocabulary[pair[0] + pair[1]] != nil else {
                throw MiniCleanupError.invalidTokenizer
            }
            ranks[pair[0] + " " + pair[1]] = rank
        }
        var added: [UInt16: [(units: [UInt16], id: Int32)]] = [:]
        for entry in addedTokens {
            guard let content = entry["content"] as? String, let id = entry["id"] as? Int,
                  let firstUnit = content.utf16.first else { throw MiniCleanupError.invalidTokenizer }
            vocabulary[content] = Int32(id)
            added[firstUnit, default: []].append((Array(content.utf16), Int32(id)))
        }
        for key in added.keys { added[key]?.sort { $0.units.count > $1.units.count } }
        let byteToUnicode = Self.makeByteToUnicode()
        // Every byte that can occur in valid UTF-8 needs a token (0xC0, 0xC1, and 0xF5-0xFF never occur).
        let utf8Bytes = (0..<256).filter { $0 != 0xC0 && $0 != 0xC1 && $0 < 0xF5 }
        guard utf8Bytes.allSatisfy({ vocabulary[byteToUnicode[$0]] != nil }) else {
            throw MiniCleanupError.invalidTokenizer
        }

        self.vocabulary = vocabulary
        self.mergeRanks = ranks
        self.addedTokensByFirstUnit = added
        self.byteToUnicode = byteToUnicode
        self.pretokenizer = try NSRegularExpression(
            pattern: #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#)
    }

    /// `text` must already be NFC so token anchors and word offsets agree.
    func encode(_ text: String, cache: inout Cache) -> [MiniCleanupToken] {
        let units = Array(text.utf16)
        var tokens: [MiniCleanupToken] = []
        tokens.reserveCapacity(units.count / 3 + 4)
        var segmentStart = 0
        var position = 0
        while position < units.count {
            guard let match = addedToken(in: units, at: position) else {
                position += 1
                continue
            }
            if segmentStart < position { encodeSegment(units, segmentStart..<position, cache: &cache, into: &tokens) }
            let range = position..<(position + match.length)
            tokens.append(MiniCleanupToken(id: match.id, anchor: Self.firstNonSpaceOffset(units, range)))
            position = range.upperBound
            segmentStart = position
        }
        if segmentStart < units.count { encodeSegment(units, segmentStart..<units.count, cache: &cache, into: &tokens) }
        return tokens
    }

    func encode(_ text: String) -> [MiniCleanupToken] {
        var cache = Cache()
        return encode(text, cache: &cache)
    }

    private func addedToken(in units: [UInt16], at position: Int) -> (id: Int32, length: Int)? {
        guard let candidates = addedTokensByFirstUnit[units[position]] else { return nil }
        for candidate in candidates where position + candidate.units.count <= units.count
            && units[position..<(position + candidate.units.count)].elementsEqual(candidate.units) {
            return (candidate.id, candidate.units.count)
        }
        return nil
    }

    private func encodeSegment(_ units: [UInt16], _ range: Range<Int>, cache: inout Cache,
                               into tokens: inout [MiniCleanupToken]) {
        let segment = String(utf16CodeUnits: Array(units[range]), count: range.count)
        let nsSegment = segment as NSString
        for match in pretokenizer.matches(in: segment, range: NSRange(location: 0, length: nsSegment.length)) {
            let piece = nsSegment.substring(with: match.range)
            let pieceStart = range.lowerBound + match.range.location
            // Each UTF-8 byte of the piece maps to its scalar's UTF-16 offset and whitespace-ness.
            var byteOffsets: [Int] = []
            var byteIsSpace: [Bool] = []
            var utf16Offset = 0
            for scalar in piece.unicodeScalars {
                let isSpace = MiniCleanupText.isPythonSpace(scalar)
                for _ in 0..<String(scalar).utf8.count {
                    byteOffsets.append(pieceStart + utf16Offset)
                    byteIsSpace.append(isSpace)
                }
                utf16Offset += scalar.utf16.count
            }
            for token in pieces(for: piece, cache: &cache) {
                let bytes = token.byteStart..<(token.byteStart + token.byteCount)
                let anchor = bytes.first { !byteIsSpace[$0] }.map { byteOffsets[$0] } ?? -1
                tokens.append(MiniCleanupToken(id: token.id, anchor: anchor))
            }
        }
    }

    /// Merges one pre-token; every merge result is validated against the vocabulary at load time.
    private func pieces(for piece: String, cache: inout Cache) -> [Piece] {
        if let cached = cache[piece] { return cached }
        var symbols = piece.utf8.map { (text: byteToUnicode[Int($0)], byteCount: 1) }
        while symbols.count > 1 {
            var bestRank = Int.max
            var bestIndex = -1
            for index in 0..<(symbols.count - 1) {
                if let rank = mergeRanks[symbols[index].text + " " + symbols[index + 1].text], rank < bestRank {
                    bestRank = rank
                    bestIndex = index
                }
            }
            if bestIndex < 0 { break }
            let left = symbols[bestIndex].text
            let right = symbols[bestIndex + 1].text
            var merged: [(text: String, byteCount: Int)] = []
            merged.reserveCapacity(symbols.count)
            var index = 0
            while index < symbols.count {
                if index + 1 < symbols.count, symbols[index].text == left, symbols[index + 1].text == right {
                    merged.append((left + right, symbols[index].byteCount + symbols[index + 1].byteCount))
                    index += 2
                } else {
                    merged.append(symbols[index])
                    index += 1
                }
            }
            symbols = merged
        }
        var result: [Piece] = []
        var start = 0
        for symbol in symbols {
            result.append(Piece(id: vocabulary[symbol.text] ?? -1, byteStart: start, byteCount: symbol.byteCount))
            start += symbol.byteCount
        }
        if cache.count < 50_000 { cache[piece] = result }
        return result
    }

    private static func makeByteToUnicode() -> [String] {
        var bytes = Array(33...126) + Array(161...172) + Array(174...255)
        var codes = bytes
        var next = 0
        for byte in 0..<256 where !bytes.contains(byte) {
            bytes.append(byte)
            codes.append(256 + next)
            next += 1
        }
        var table = [String](repeating: "", count: 256)
        for (byte, code) in zip(bytes, codes) {
            table[byte] = Unicode.Scalar(UInt32(code)).map { String(Character($0)) } ?? ""
        }
        return table
    }

    private static func firstNonSpaceOffset(_ units: [UInt16], _ range: Range<Int>) -> Int {
        var offset = range.lowerBound
        for scalar in String(utf16CodeUnits: Array(units[range]), count: range.count).unicodeScalars {
            if !MiniCleanupText.isPythonSpace(scalar) { return offset }
            offset += scalar.utf16.count
        }
        return -1
    }
}
