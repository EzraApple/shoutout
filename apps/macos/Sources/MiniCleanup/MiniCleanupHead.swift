import Accelerate
import Foundation

/// Post-encoder word head and BIO-CRF decoder loaded from `head_and_crf.json`: mean subword pooling plus four
/// word features, LayerNorm, Linear(hidden + 4 -> 3), then exact float64 BIO-CRF decoding. CRF parameters are
/// pre-scaled by temperature with the hard BIO constraints re-applied, as the training-time decoder does.
struct MiniCleanupHead: Sendable {
    static let tagO = 0, tagB = 1, tagI = 2
    static let featureCount = 4

    let hiddenSize: Int
    let spanThreshold: Double
    let temperature: Double
    let buckets: [Int]
    let maxLength: Int
    let stride: Int
    let classID: Int32
    let separatorID: Int32
    let paddingID: Int32
    let transitions: [Double]  // from * 3 + to
    let startScores: [Double]
    let endScores: [Double]
    private let normWeight: [Float]
    private let normBias: [Float]
    private let normEpsilon: Float
    private let linearWeightTransposed: [Float]  // row-major (hidden + 4, 3) for vDSP_mmul
    private let linearBias: [Float]

    private struct File: Decodable {
        struct Tokenizer: Decodable {
            let padTokenId: Int32
            let clsTokenId: Int32
            let sepTokenId: Int32
            let maxLength: Int
            let stride: Int
        }

        let hiddenSize: Int
        let normWeight: [Double]
        let normBias: [Double]
        let normEps: Double
        let linearWeight: [[Double]]
        let linearBias: [Double]
        let crfTransitions: [[Double]]
        let crfStartTransitions: [Double]
        let crfEndTransitions: [Double]
        let temperature: Double
        let spanThreshold: Double
        let sequenceBuckets: [Int]
        let tokenizer: Tokenizer
    }

    init(json data: Data) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let file = try decoder.decode(File.self, from: data)
        let width = file.hiddenSize + Self.featureCount
        let buckets = file.sequenceBuckets.sorted()
        guard file.hiddenSize > 0, file.normWeight.count == width, file.normBias.count == width,
              file.linearWeight.count == 3, file.linearWeight.allSatisfy({ $0.count == width }),
              file.linearBias.count == 3, file.crfTransitions.count == 3,
              file.crfTransitions.allSatisfy({ $0.count == 3 }),
              file.crfStartTransitions.count == 3, file.crfEndTransitions.count == 3,
              file.temperature.isFinite, file.temperature > 0,
              file.spanThreshold > 0, file.spanThreshold <= 1,
              let firstBucket = buckets.first, firstBucket > 2, let lastBucket = buckets.last,
              lastBucket >= file.tokenizer.maxLength,
              file.tokenizer.stride >= 0, file.tokenizer.maxLength - 2 > file.tokenizer.stride else {
            throw MiniCleanupError.unexpectedModelAssets
        }
        let temperature = file.temperature
        var transitions = file.crfTransitions.flatMap { $0 }
        var start = file.crfStartTransitions
        transitions[Self.tagO * 3 + Self.tagI] = -1e4
        start[Self.tagI] = -1e4
        transitions = transitions.map { $0 / temperature }
        start = start.map { $0 / temperature }
        transitions[Self.tagO * 3 + Self.tagI] = -1e9
        start[Self.tagI] = -1e9

        hiddenSize = file.hiddenSize
        spanThreshold = file.spanThreshold
        self.temperature = temperature
        self.buckets = buckets
        maxLength = file.tokenizer.maxLength
        stride = file.tokenizer.stride
        classID = file.tokenizer.clsTokenId
        separatorID = file.tokenizer.sepTokenId
        paddingID = file.tokenizer.padTokenId
        self.transitions = transitions
        startScores = start
        endScores = file.crfEndTransitions.map { $0 / temperature }
        normWeight = file.normWeight.map(Float.init)
        normBias = file.normBias.map(Float.init)
        normEpsilon = Float(file.normEps)
        linearWeightTransposed = (0..<width).flatMap { column in (0..<3).map { Float(file.linearWeight[$0][column]) } }
        linearBias = file.linearBias.map(Float.init)
    }

    /// Mean-pools subword states per local word, appends features, then LayerNorm and Linear.
    /// `hidden` is row-major (positions, hiddenSize). Returns row-major (words, 3) emissions.
    func wordEmissions(hidden: [Float], localWordIDs: [Int], features: [[Float]]) -> [Float] {
        let width = hiddenSize + Self.featureCount
        let wordCount = features.count
        let length = vDSP_Length(width)
        var pooled = [Float](repeating: 0, count: wordCount * width)
        var counts = [Float](repeating: 0, count: wordCount)
        var emissions = [Float](repeating: 0, count: wordCount * 3)
        hidden.withUnsafeBufferPointer { hiddenBuffer in
            pooled.withUnsafeMutableBufferPointer { pooledBuffer in
                guard let hidden = hiddenBuffer.baseAddress, let pooled = pooledBuffer.baseAddress else { return }
                for (position, word) in localWordIDs.enumerated() where word >= 0 {
                    let row = pooled + word * width
                    vDSP_vadd(row, 1, hidden + position * hiddenSize, 1, row, 1, vDSP_Length(hiddenSize))
                    counts[word] += 1
                }
                for word in 0..<wordCount {
                    let row = pooled + word * width
                    var divisor = max(counts[word], 1)
                    vDSP_vsdiv(row, 1, &divisor, row, 1, vDSP_Length(hiddenSize))
                    for feature in 0..<Self.featureCount { row[hiddenSize + feature] = features[word][feature] }
                    var mean: Float = 0
                    vDSP_meanv(row, 1, &mean, length)
                    var negativeMean = -mean
                    vDSP_vsadd(row, 1, &negativeMean, row, 1, length)
                    var variance: Float = 0
                    vDSP_measqv(row, 1, &variance, length)
                    var inverseDeviation = 1 / (variance + normEpsilon).squareRoot()
                    vDSP_vsmul(row, 1, &inverseDeviation, row, 1, length)
                    vDSP_vma(row, 1, normWeight, 1, normBias, 1, row, 1, length)
                }
                vDSP_mmul(pooled, 1, linearWeightTransposed, 1, &emissions, 1, vDSP_Length(wordCount), 3, length)
            }
        }
        for word in 0..<wordCount { for tag in 0..<3 { emissions[word * 3 + tag] += linearBias[tag] } }
        return emissions
    }

    /// Exact float64 forward-backward plus Viterbi on row-major (words, 3) emissions. Each word inside a Viterbi
    /// span gets that span's exact marginal probability; words outside spans get 0.
    func spanProbabilities(_ emissions: [Double]) -> [Double] {
        let count = emissions.count / 3
        if count == 0 { return [] }
        var locked = [Double](repeating: 0, count: count)
        for span in decodedSpans(emissions) {
            for k in span.range { locked[k] = span.probability }
        }
        return locked
    }

    /// Exact float64 forward-backward plus Viterbi returning each predicted deletion span and its exact marginal.
    func decodedSpans(_ emissions: [Double]) -> [(range: Range<Int>, probability: Double)] {
        let count = emissions.count / 3
        if count == 0 { return [] }
        let o = Self.tagO, b = Self.tagB, i = Self.tagI
        func logSumExp(_ x: Double, _ y: Double, _ z: Double) -> Double {
            let peak = max(x, max(y, z))
            return peak + log(exp(x - peak) + exp(y - peak) + exp(z - peak))
        }
        let e = emissions.map { $0 / temperature }
        var alpha = [Double](repeating: 0, count: count * 3)
        var beta = [Double](repeating: 0, count: count * 3)
        var viterbi = [Double](repeating: 0, count: count * 3)
        var backpointers = [Int](repeating: 0, count: count * 3)
        for tag in 0..<3 {
            alpha[tag] = startScores[tag] + e[tag]
            viterbi[tag] = alpha[tag]
        }
        for t in Swift.stride(from: 1, to: count, by: 1) {
            let previous = (t - 1) * 3
            for to in 0..<3 {
                alpha[t * 3 + to] = logSumExp(alpha[previous] + transitions[to],
                                              alpha[previous + 1] + transitions[3 + to],
                                              alpha[previous + 2] + transitions[6 + to]) + e[t * 3 + to]
                var best = viterbi[previous] + transitions[to]
                var argmax = 0  // first maximum wins, like torch.max
                for from in 1..<3 {
                    let score = viterbi[previous + from] + transitions[from * 3 + to]
                    if score > best { best = score; argmax = from }
                }
                viterbi[t * 3 + to] = best + e[t * 3 + to]
                backpointers[t * 3 + to] = argmax
            }
        }
        let last = (count - 1) * 3
        let logPartition = logSumExp(alpha[last] + endScores[0], alpha[last + 1] + endScores[1],
                                     alpha[last + 2] + endScores[2])
        for tag in 0..<3 { beta[last + tag] = endScores[tag] }
        for t in Swift.stride(from: count - 2, through: 0, by: -1) {
            let next = (t + 1) * 3
            let n0 = e[next] + beta[next], n1 = e[next + 1] + beta[next + 1], n2 = e[next + 2] + beta[next + 2]
            for from in 0..<3 {
                beta[t * 3 + from] = logSumExp(transitions[from * 3] + n0, transitions[from * 3 + 1] + n1,
                                               transitions[from * 3 + 2] + n2)
            }
        }
        var path = [Int](repeating: 0, count: count)
        var bestLast = viterbi[last] + endScores[0]
        for tag in 1..<3 where viterbi[last + tag] + endScores[tag] > bestLast {
            bestLast = viterbi[last + tag] + endScores[tag]
            path[count - 1] = tag
        }
        for t in Swift.stride(from: count - 2, through: 0, by: -1) {
            path[t] = backpointers[(t + 1) * 3 + path[t + 1]]
        }

        var spans: [(range: Range<Int>, probability: Double)] = []
        var t = 0
        while t < count {
            guard path[t] == b else { t += 1; continue }
            var end = t + 1
            while end < count && path[end] == i { end += 1 }
            var logProbability = alpha[t * 3 + b]
            var previousTag = b
            for k in Swift.stride(from: t + 1, to: end, by: 1) {
                logProbability += transitions[previousTag * 3 + i] + e[k * 3 + i]
                previousTag = i
            }
            if end == count {
                logProbability += endScores[previousTag]
            } else {
                let toO = transitions[previousTag * 3 + o] + e[end * 3 + o] + beta[end * 3 + o]
                let toB = transitions[previousTag * 3 + b] + e[end * 3 + b] + beta[end * 3 + b]
                let peak = max(toO, toB)
                logProbability += peak + log(exp(toO - peak) + exp(toB - peak))
            }
            let probability = min(1, max(0, exp(logProbability - logPartition)))
            spans.append((t..<end, probability))
            t = end
        }
        return spans
    }
}
