import CoreML
import CryptoKit
import Foundation

enum MiniCleanupError: Error {
    case invalidTokenizer
    case invalidModelOutput
    case missingPrediction
    case unexpectedModelAssets
}

public struct MiniCleanupResult: Sendable {
    public let candidateText: String?
    public let finalText: String
    public let fallbackReason: String?
    public let elapsedMilliseconds: Double
    /// One entry per source word: its Viterbi-span-locked deletion probability (0 outside predicted spans).
    public let wordScores: [(word: String, deletionScore: Double)]?
    public let windows: [MiniCleanupWindow]

    public var wordDeleteProbabilities: [Double]? { wordScores?.map(\.deletionScore) }
    public var windowCount: Int { windows.count }
}

/// One encoder window: [CLS] + content tokens + [SEP], padded to `width` for the matching Core ML function.
public struct MiniCleanupWindow: Sendable, Encodable {
    public let inputIDs: [Int32]
    /// Window-local word index per position; -1 for special tokens and whitespace-only tokens.
    public let wordIDs: [Int]
    /// Global word index of each window-local word.
    public let globalWordIndices: [Int]
    public let width: Int
}

/// Ettin-17M word-span deletion: byte-level BPE, a multifunction FP16 Core ML encoder (64/128/256 buckets),
/// a pooled word head with a BIO-CRF decoder, and deterministic boundary repair. Any failure returns the source.
public actor MiniCleanupEngine {
    public static let modelID = "ettin-17m-crf-2026-11-21"
    public static let deletionThreshold = 0.8306745321370569
    /// Lower cutoff for CRF-predicted spans verified to be exact adjacent or periodic repeats
    /// (compensates for multi-word joint probability shrinkage while protecting emphasis words).
    public static let adjacentRepeatThreshold = 0.55

    static let packageName = "ettin17m-multi-fp16.mlpackage"
    static let headName = "head_and_crf.json"
    static let tokenizerName = "tokenizer/tokenizer.json"
    private static let packageSHA256 = "abb792ec250f375725f2b9a5fa5c805b566837ce37edcea6f86d37d60aeee47a"
    private static let headSHA256 = "9795ac969f649e77c4883bbfc09a3ca49e5c71cdb877c89e18c9b73a7b2231b1"
    private static let tokenizerSHA256 = "6c8aaa9a542084f2457eab775d4eeb51f92a70c0fd9de28d5edb0ddec3c08d30"

    /// Returns row-major (width, hiddenSize) hidden states for padded ids and mask.
    typealias Encoder = @Sendable (_ inputIDs: [Int32], _ attentionMask: [Int32]) throws -> [Float]

    private let modelDirectory: URL
    private let testEncoder: Encoder?
    private var tokenizer: MiniCleanupTokenizer?
    private var head: MiniCleanupHead?
    private var encoders: [Int: MLModel] = [:]
    private var compiledModelURL: URL?
    private var bpeCache = MiniCleanupTokenizer.Cache()

    public init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
        self.testEncoder = nil
    }

    init(tokenizer: MiniCleanupTokenizer, head: MiniCleanupHead, encoder: @escaping Encoder) {
        self.modelDirectory = URL(fileURLWithPath: "/")
        self.tokenizer = tokenizer
        self.head = head
        self.testEncoder = encoder
    }

    public func prepare() throws {
        if tokenizer != nil, head != nil, testEncoder != nil || !encoders.isEmpty { return }
        let headData = try Data(contentsOf: modelDirectory.appendingPathComponent(Self.headName))
        let tokenizerData = try Data(contentsOf: modelDirectory.appendingPathComponent(Self.tokenizerName))
        let packageURL = modelDirectory.appendingPathComponent(Self.packageName)
        guard Self.sha256(headData) == Self.headSHA256, Self.sha256(tokenizerData) == Self.tokenizerSHA256,
              try Self.packageSHA256(packageURL) == Self.packageSHA256 else {
            throw MiniCleanupError.unexpectedModelAssets
        }
        let head = try MiniCleanupHead(json: headData)
        guard head.spanThreshold == Self.deletionThreshold else { throw MiniCleanupError.unexpectedModelAssets }
        let tokenizer = try MiniCleanupTokenizer(tokenizerJSON: tokenizerData)
        let compiledURL = try MLModel.compileModel(at: packageURL)
        do {
            var encoders: [Int: MLModel] = [:]
            for width in head.buckets {
                let configuration = MLModelConfiguration()
                // CPU-only avoids the ~18-20 ms Neural Engine idle wake penalty between dictations (~0.6 ms warm).
                configuration.computeUnits = .cpuOnly
                configuration.functionName = "len\(width)"
                encoders[width] = try MLModel(contentsOf: compiledURL, configuration: configuration)
            }
            // Warm up each bucket function here so the first dictation pays no setup latency.
            for (width, model) in encoders {
                let ids = [head.classID, head.separatorID] + Array(repeating: head.paddingID, count: width - 2)
                let mask = [1, 1] + Array(repeating: Int32(0), count: width - 2)
                _ = try Self.hiddenStates(model: model, ids: ids, mask: mask, hiddenSize: head.hiddenSize)
            }
            self.encoders = encoders
        } catch {
            try? FileManager.default.removeItem(at: compiledURL)
            throw error
        }
        self.tokenizer = tokenizer
        self.head = head
        self.compiledModelURL = compiledURL
    }

    public func unload() {
        encoders = [:]
        if let compiledModelURL { try? FileManager.default.removeItem(at: compiledModelURL) }
        compiledModelURL = nil
        bpeCache = [:]
        if testEncoder == nil {
            tokenizer = nil
            head = nil
        }
    }

    deinit {
        if let compiledModelURL { try? FileManager.default.removeItem(at: compiledModelURL) }
    }

    public func cleanup(source: String) -> MiniCleanupResult {
        let start = ContinuousClock.now
        guard !source.isEmpty else {
            return MiniCleanupResult(candidateText: source, finalText: source, fallbackReason: nil,
                                     elapsedMilliseconds: 0, wordScores: [], windows: [])
        }
        do {
            try prepare()
            guard let tokenizer, let head else { throw MiniCleanupError.unexpectedModelAssets }
            let text = source.precomposedStringWithCanonicalMapping
            let words = MiniCleanupText.words(in: text)
            guard !words.isEmpty else {
                return MiniCleanupResult(candidateText: source, finalText: source, fallbackReason: nil,
                                         elapsedMilliseconds: elapsed(since: start), wordScores: [], windows: [])
            }
            let tokens = tokenizer.encode(text, cache: &bpeCache)
            let windows = try Self.windows(tokens: tokens, words: words, head: head)
            let spans = try decodedSpans(windows: windows, words: words, head: head)
            let wordTexts = words.map(\.text)
            var probabilities = [Double](repeating: 0, count: words.count)
            var deleted = Set<Int>()
            for span in spans {
                for index in span.range { probabilities[index] = span.probability }
                let qualifies = span.probability >= head.spanThreshold
                    || (span.probability >= Self.adjacentRepeatThreshold
                        && MiniCleanupText.isSafeAdjacentRepeat(words: wordTexts, span: span.range))
                if qualifies {
                    for index in span.range { deleted.insert(index) }
                }
            }
            let candidate = deleted.isEmpty ? source : MiniCleanupBoundaryRepair.apply(source: text, deleting: deleted)
            return MiniCleanupResult(candidateText: candidate, finalText: candidate, fallbackReason: nil,
                                     elapsedMilliseconds: elapsed(since: start),
                                     wordScores: zip(words, probabilities).map { ($0.text, $1) }, windows: windows)
        } catch {
            return MiniCleanupResult(candidateText: nil, finalText: source, fallbackReason: String(describing: error),
                                     elapsedMilliseconds: elapsed(since: start), wordScores: nil, windows: [])
        }
    }

    /// Splits content tokens into overlapping windows and assigns each token to the word containing its anchor.
    static func windows(tokens: [MiniCleanupToken], words: [MiniCleanupWord],
                        head: MiniCleanupHead) throws -> [MiniCleanupWindow] {
        guard !tokens.isEmpty, tokens.allSatisfy({ $0.id >= 0 }) else { throw MiniCleanupError.missingPrediction }
        let wordStarts = words.map(\.utf16Range.lowerBound)
        let tokenWords: [Int] = tokens.map { token in
            guard token.anchor >= 0 else { return -1 }
            var low = 0, high = wordStarts.count  // bisect_right(starts, anchor) - 1
            while low < high {
                let middle = (low + high) / 2
                if wordStarts[middle] <= token.anchor { low = middle + 1 } else { high = middle }
            }
            let index = low - 1
            return index >= 0 && token.anchor < words[index].utf16Range.upperBound ? index : -1
        }
        let contentLength = head.maxLength - 2
        var windows: [MiniCleanupWindow] = []
        var localIndexOf = [Int](repeating: -1, count: words.count)
        var begin = 0
        while true {
            let end = min(begin + contentLength, tokens.count)
            var ids: [Int32] = [head.classID]
            var localIDs: [Int] = [-1]
            var present: [Int] = []
            for index in begin..<end {
                ids.append(tokens[index].id)
                let word = tokenWords[index]
                guard word >= 0 else { localIDs.append(-1); continue }
                if localIndexOf[word] < 0 {
                    localIndexOf[word] = present.count
                    present.append(word)
                }
                localIDs.append(localIndexOf[word])
            }
            for word in present { localIndexOf[word] = -1 }
            ids.append(head.separatorID)
            localIDs.append(-1)
            if !present.isEmpty {
                guard let width = head.buckets.first(where: { $0 >= ids.count }) else {
                    throw MiniCleanupError.missingPrediction
                }
                windows.append(MiniCleanupWindow(inputIDs: ids, wordIDs: localIDs, globalWordIndices: present,
                                                 width: width))
            }
            if end >= tokens.count { break }
            begin += contentLength - head.stride
        }
        return windows
    }

    /// Averages each word's emissions across windows, then decodes Viterbi spans with exact marginal probabilities.
    private func decodedSpans(windows: [MiniCleanupWindow], words: [MiniCleanupWord],
                              head: MiniCleanupHead) throws -> [(range: Range<Int>, probability: Double)] {
        let features = MiniCleanupText.features(for: words.map(\.text))
        var sums = [Double](repeating: 0, count: words.count * 3)
        var counts = [Double](repeating: 0, count: words.count)
        for window in windows {
            let padding = window.width - window.inputIDs.count
            let ids = window.inputIDs + Array(repeating: head.paddingID, count: padding)
            let mask = Array(repeating: Int32(1), count: window.inputIDs.count) + Array(repeating: 0, count: padding)
            let hidden = try hiddenStates(ids: ids, mask: mask, head: head)
            guard hidden.count == window.width * head.hiddenSize else { throw MiniCleanupError.invalidModelOutput }
            let emissions = head.wordEmissions(hidden: hidden, localWordIDs: window.wordIDs,
                                               features: window.globalWordIndices.map { features[$0] })
            guard emissions.allSatisfy(\.isFinite) else { throw MiniCleanupError.invalidModelOutput }
            for (local, word) in window.globalWordIndices.enumerated() {
                for tag in 0..<3 { sums[word * 3 + tag] += Double(emissions[local * 3 + tag]) }
                counts[word] += 1
            }
        }
        guard !counts.contains(0) else { throw MiniCleanupError.missingPrediction }
        let spans = head.decodedSpans(sums.indices.map { sums[$0] / counts[$0 / 3] })
        guard spans.allSatisfy({ $0.probability.isFinite }) else {
            throw MiniCleanupError.invalidModelOutput
        }
        return spans
    }

    private func hiddenStates(ids: [Int32], mask: [Int32], head: MiniCleanupHead) throws -> [Float] {
        if let testEncoder { return try testEncoder(ids, mask) }
        guard let model = encoders[ids.count] else { throw MiniCleanupError.invalidModelOutput }
        return try Self.hiddenStates(model: model, ids: ids, mask: mask, hiddenSize: head.hiddenSize)
    }

    /// Runs one fixed-width encoder function and returns contiguous Float32 (width, hiddenSize) states.
    private static func hiddenStates(model: MLModel, ids: [Int32], mask: [Int32], hiddenSize: Int) throws -> [Float] {
        let width = ids.count
        // Core ML autoreleases its output buffers; drain them per prediction since dictation has no pool here.
        return try autoreleasepool {
            let idsArray = try MLMultiArray(shape: [1, NSNumber(value: width)], dataType: .int32)
            let maskArray = try MLMultiArray(shape: [1, NSNumber(value: width)], dataType: .int32)
            let idsPointer = idsArray.dataPointer.bindMemory(to: Int32.self, capacity: width)
            let maskPointer = maskArray.dataPointer.bindMemory(to: Int32.self, capacity: width)
            for position in 0..<width {
                idsPointer[position] = ids[position]
                maskPointer[position] = mask[position]
            }
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: idsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray),
            ])
            let prediction = try model.prediction(from: input)
            guard let states = prediction.featureValue(for: "last_hidden_state")?.multiArrayValue,
                  states.shape.map(\.intValue) == [1, width, hiddenSize] else {
                throw MiniCleanupError.invalidModelOutput
            }
            let rowStride = states.strides[1].intValue
            let columnStride = states.strides[2].intValue
            var result = [Float](repeating: 0, count: width * hiddenSize)
            switch states.dataType {
            case .float32:
                let pointer = states.dataPointer.assumingMemoryBound(to: Float.self)
                for row in 0..<width {
                    for column in 0..<hiddenSize {
                        result[row * hiddenSize + column] = pointer[row * rowStride + column * columnStride]
                    }
                }
            case .float16:
                let pointer = states.dataPointer.assumingMemoryBound(to: Float16.self)
                for row in 0..<width {
                    for column in 0..<hiddenSize {
                        result[row * hiddenSize + column] = Float(pointer[row * rowStride + column * columnStride])
                    }
                }
            default:
                throw MiniCleanupError.invalidModelOutput
            }
            return result
        }
    }

    private func elapsed(since start: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: .now)
        return Double(duration.components.seconds) * 1_000
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// SHA-256 over each regular file's package-relative path and bytes, in sorted path order.
    private static func packageSHA256(_ packageURL: URL) throws -> String {
        guard let enumerator = FileManager.default.enumerator(at: packageURL,
                                                               includingPropertiesForKeys: [.isRegularFileKey]) else {
            throw MiniCleanupError.unexpectedModelAssets
        }
        let files = enumerator.allObjects.compactMap { $0 as? URL }.sorted { $0.path < $1.path }
        var digest = SHA256()
        for file in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            let relativePath = String(file.path.dropFirst(packageURL.path.count + 1))
            digest.update(data: Data(relativePath.utf8))
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                digest.update(data: chunk)
            }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
