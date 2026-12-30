import Foundation

public enum CorrectionConfidence: Int, Comparable, Codable, Sendable {
    case none = 0
    case low = 1
    case medium = 2
    case high = 3

    public static func < (lhs: CorrectionConfidence, rhs: CorrectionConfidence) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .none: return "None"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }
}

public enum SuggestionKind: Equatable, Sendable {
    case keepOriginal
    case correction
    case completion
    case nextWord
    case personalWord
}

public struct SuggestionItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let kind: SuggestionKind
    public let confidence: CorrectionConfidence
    public let spatialCost: Double
    public let score: Double
    public let isFromPersonalDictionary: Bool

    public init(
        text: String,
        kind: SuggestionKind,
        confidence: CorrectionConfidence = .none,
        spatialCost: Double = 0,
        score: Double = 0,
        isFromPersonalDictionary: Bool = false
    ) {
        self.id = "\(kind)-\(text)"
        self.text = text
        self.kind = kind
        self.confidence = confidence
        self.spatialCost = spatialCost
        self.score = score
        self.isFromPersonalDictionary = isFromPersonalDictionary
    }
}

public struct SuggestionResult: Equatable, Sendable {
    public let typedWord: String
    public let isKnownWord: Bool
    public let suggestions: [SuggestionItem]
    public let autoCorrectCandidate: SuggestionItem?
    public let confidence: CorrectionConfidence

    public init(
        typedWord: String,
        isKnownWord: Bool,
        suggestions: [SuggestionItem],
        autoCorrectCandidate: SuggestionItem?,
        confidence: CorrectionConfidence
    ) {
        self.typedWord = typedWord
        self.isKnownWord = isKnownWord
        self.suggestions = suggestions
        self.autoCorrectCandidate = autoCorrectCandidate
        self.confidence = confidence
    }
}

public struct AppliedAutoCorrection: Equatable, Sendable {
    public let originalWord: String
    public let correctedWord: String
    public let trailingText: String
    public let language: KeyboardLanguage
    public let previousWords: [String]

    public init(
        originalWord: String,
        correctedWord: String,
        trailingText: String,
        language: KeyboardLanguage,
        previousWords: [String]
    ) {
        self.originalWord = originalWord
        self.correctedWord = correctedWord
        self.trailingText = trailingText
        self.language = language
        self.previousWords = previousWords
    }
}

public enum CommitDecision: Equatable, Sendable {
    case keepAsTyped(learnedImplicitly: Bool)
    case autoCorrect(original: String, replacement: String, confidence: CorrectionConfidence)
}

public struct KeyTouchStats: Codable, Equatable, Sendable {
    public var sampleCount: Int
    public var meanDX: Double
    public var meanDY: Double
    public var varX: Double
    public var varY: Double

    public init(
        sampleCount: Int = 0,
        meanDX: Double = 0,
        meanDY: Double = 0,
        varX: Double = 0.0004,
        varY: Double = 0.0012
    ) {
        self.sampleCount = sampleCount
        self.meanDX = meanDX
        self.meanDY = meanDY
        self.varX = varX
        self.varY = varY
    }

    /// Online exponential moving average update for a user's thumb offset on this key.
    public mutating func observe(dx: Double, dy: Double) {
        // Clamp extreme outliers (e.g., accidental tap far away) so model stays stable
        let clampedDX = max(-0.045, min(0.045, dx))
        let clampedDY = max(-0.10, min(0.10, dy))

        sampleCount += 1
        let alpha = max(0.05, 1.0 / Double(min(sampleCount, 20)))
        let prevDX = meanDX
        let prevDY = meanDY

        meanDX = meanDX + alpha * (clampedDX - meanDX)
        meanDY = meanDY + alpha * (clampedDY - meanDY)

        let diffX = clampedDX - prevDX
        let diffY = clampedDY - prevDY
        varX = max(0.0001, (1.0 - alpha) * varX + alpha * diffX * diffX)
        varY = max(0.0002, (1.0 - alpha) * varY + alpha * diffY * diffY)
    }
}

public struct PersonalWordEntry: Identifiable, Equatable, Sendable {
    public var id: String { "\(language.rawValue)-\(word)" }
    public let word: String
    public let language: KeyboardLanguage
    public let count: Int
    public let explicit: Bool
    public let lastUsed: Date

    public init(word: String, language: KeyboardLanguage, count: Int, explicit: Bool, lastUsed: Date) {
        self.word = word
        self.language = language
        self.count = count
        self.explicit = explicit
        self.lastUsed = lastUsed
    }
}

public struct DictionaryEntry: Equatable, Sendable {
    public let word: String
    public let frequency: Double

    public init(word: String, frequency: Double) {
        self.word = word
        self.frequency = frequency
    }
}
