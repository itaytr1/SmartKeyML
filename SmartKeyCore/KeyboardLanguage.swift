import Foundation

public enum KeyboardLanguage: Int, CaseIterable, Codable, Identifiable, Sendable {
    case english = 1
    case hebrew = 2

    public var id: Int { rawValue }

    public var code: String {
        switch self {
        case .english: return "en"
        case .hebrew: return "he"
        }
    }

    public var displayName: String {
        switch self {
        case .english: return "English"
        case .hebrew: return "עברית"
        }
    }

    public var shortBadge: String {
        switch self {
        case .english: return "EN"
        case .hebrew: return "עב"
        }
    }

    public var spacebarTitle: String {
        switch self {
        case .english: return "English"
        case .hebrew: return "עברית"
        }
    }

    public var returnTitle: String {
        switch self {
        case .english: return "return"
        case .hebrew: return "שורה"
        }
    }

    public var isRTL: Bool {
        self == .hebrew
    }

    public var toggled: KeyboardLanguage {
        switch self {
        case .english: return .hebrew
        case .hebrew: return .english
        }
    }

    public var defaultNextWords: [String] {
        switch self {
        case .english: return ["I", "The", "Thanks"]
        case .hebrew: return ["אני", "מה", "שלום"]
        }
    }
}

public enum TextLanguageUtil {
    public static let hebrewNonFinalToFinal: [Character: Character] = [
        "כ": "ך",
        "מ": "ם",
        "נ": "ן",
        "פ": "ף",
        "צ": "ץ"
    ]

    public static let hebrewFinalToNonFinal: [Character: Character] = [
        "ך": "כ",
        "ם": "מ",
        "ן": "נ",
        "ף": "פ",
        "ץ": "צ"
    ]

    public static func isHebrewFinalPair(_ a: Character, _ b: Character) -> Bool {
        if hebrewNonFinalToFinal[a] == b { return true }
        if hebrewFinalToNonFinal[a] == b { return true }
        return false
    }

    public static func isHebrewScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x05D0 && scalar.value <= 0x05EA
    }

    public static func isHebrewNiqqudScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value >= 0x0591 && scalar.value <= 0x05C7
    }

    public static func isASCIIEnglishLetter(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A) ||
        (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    public static func isWordCharacter(_ ch: Character, language: KeyboardLanguage) -> Bool {
        guard let first = ch.unicodeScalars.first else { return false }
        switch language {
        case .english:
            return isASCIIEnglishLetter(first) || ch == "'" || ch == "’"
        case .hebrew:
            return isHebrewScalar(first) || ch == "'" || ch == "\"" || ch == "׳" || ch == "״"
        }
    }

    public static func isAnyWordCharacter(_ ch: Character) -> Bool {
        isWordCharacter(ch, language: .english) || isWordCharacter(ch, language: .hebrew)
    }

    public static func normalizeWord(_ word: String, language: KeyboardLanguage) -> String {
        let trimmed = word.trimmingCharacters(in: .whitespacesAndNewlines)
        switch language {
        case .english:
            let standardizedApostrophe = trimmed.replacingOccurrences(of: "’", with: "'")
            return standardizedApostrophe.lowercased()
        case .hebrew:
            var scalars = String.UnicodeScalarView()
            scalars.reserveCapacity(trimmed.unicodeScalars.count)
            for scalar in trimmed.unicodeScalars {
                if isHebrewNiqqudScalar(scalar) { continue }
                if scalar == "׳" {
                    scalars.append("'")
                } else if scalar == "״" {
                    scalars.append("\"")
                } else {
                    scalars.append(scalar)
                }
            }
            return String(scalars)
        }
    }

    public static func detectLanguage(of word: String) -> KeyboardLanguage? {
        var hebrewCount = 0
        var englishCount = 0
        for scalar in word.unicodeScalars {
            if isHebrewScalar(scalar) {
                hebrewCount += 1
            } else if isASCIIEnglishLetter(scalar) {
                englishCount += 1
            }
        }
        if hebrewCount > 0 && hebrewCount >= englishCount { return .hebrew }
        if englishCount > 0 { return .english }
        return nil
    }

    public static func containsDigits(_ word: String) -> Bool {
        word.unicodeScalars.contains { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    public static func isAllCapsAcronym(_ word: String, language: KeyboardLanguage) -> Bool {
        guard language == .english else { return false }
        let letters = word.unicodeScalars.filter { isASCIIEnglishLetter($0) }
        guard letters.count >= 2 else { return false }
        return letters.allSatisfy { $0.value >= 0x41 && $0.value <= 0x5A }
    }

    /// Preserves capitalization from what the user typed (e.g. "Teh" -> "The", "im" -> "I'm").
    public static func applyCasePattern(
        of typed: String,
        to replacement: String,
        language: KeyboardLanguage
    ) -> String {
        guard language == .english, !typed.isEmpty, !replacement.isEmpty else {
            return replacement
        }

        // Preserve canonical capitalization for English "I" contractions
        let lowerRep = replacement.lowercased()
        if lowerRep == "i" || lowerRep.hasPrefix("i'") {
            var chars = Array(lowerRep)
            chars[0] = "I"
            return String(chars)
        }

        let letters = typed.unicodeScalars.filter { isASCIIEnglishLetter($0) }
        if letters.count >= 2 && letters.allSatisfy({ $0.value >= 0x41 && $0.value <= 0x5A }) {
            return replacement.uppercased()
        }

        if let first = typed.unicodeScalars.first, first.value >= 0x41 && first.value <= 0x5A {
            return replacement.prefix(1).uppercased() + replacement.dropFirst()
        }

        return replacement
    }

    /// Extracts the active word right before the cursor plus up to 2 previous words for n-gram ML.
    public static func extractContext(
        beforeInput: String?,
        language: KeyboardLanguage
    ) -> (currentWord: String, previousWords: [String]) {
        guard let text = beforeInput, !text.isEmpty else {
            return ("", [])
        }

        let chars = Array(text)
        let end = chars.count

        // Scan backwards for current unfinished word at cursor
        var start = end
        while start > 0 && isWordCharacter(chars[start - 1], language: language) {
            start -= 1
        }
        let currentWord = start < end ? String(chars[start..<end]) : ""

        // Extract up to 2 preceding words before currentWord
        var prevWords: [String] = []
        var idx = start
        while idx > 0 && prevWords.count < 2 {
            // Skip delimiters; stop if sentence boundary encountered
            var sawSentenceBoundary = false
            while idx > 0 && !isWordCharacter(chars[idx - 1], language: language) {
                let c = chars[idx - 1]
                if c == "." || c == "!" || c == "?" || c == "\n" {
                    sawSentenceBoundary = true
                }
                idx -= 1
            }
            if sawSentenceBoundary || idx == 0 {
                break
            }
            let wordEnd = idx
            while idx > 0 && isWordCharacter(chars[idx - 1], language: language) {
                idx -= 1
            }
            if idx < wordEnd {
                let w = normalizeWord(String(chars[idx..<wordEnd]), language: language)
                if !w.isEmpty {
                    prevWords.insert(w, at: 0)
                }
            }
        }

        return (currentWord, prevWords)
    }

    /// Determines whether English auto-capitalization should engage before typing.
    public static func shouldAutoCapitalize(beforeInput: String?, language: KeyboardLanguage) -> Bool {
        guard language == .english else { return false }
        guard let text = beforeInput, !text.isEmpty else { return true }
        let trimmedRight = text.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression)
        if trimmedRight.isEmpty { return true }
        guard let last = trimmedRight.last else { return true }
        return last == "." || last == "!" || last == "?" || last == "\n"
    }
}
