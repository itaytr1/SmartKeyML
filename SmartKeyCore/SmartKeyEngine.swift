import Foundation

/// Main bilingual (English + Hebrew) on-device ML & spatial-dictionary keyboard engine.
///
/// Behavior:
/// - **High confidence** typos -> auto-corrected automatically on Space/punctuation (with 1-tap Backspace undo).
/// - **Medium / Low confidence** -> never auto-replaces; shows ranked suggestions alongside `"typed" +`.
/// - **Custom / unknown words** -> tapping `"typed" +`, undoing an auto-correction, or typing the word twice
///   automatically learns it into the local `PersonalMLStore` (complete with fuzzy typo correction!).
public final class SmartKeyEngine {
    public let dictionaryStore: DictionaryStore
    public let personalStore: PersonalMLStore

    /// Unambiguous English contraction shortcuts (never collides with real words like "ill", "id", "were").
    private static let englishAutoContractions: [String: String] = [
        "dont": "don't",
        "cant": "can't",
        "wont": "won't",
        "didnt": "didn't",
        "doesnt": "doesn't",
        "isnt": "isn't",
        "arent": "aren't",
        "wasnt": "wasn't",
        "werent": "weren't",
        "hasnt": "hasn't",
        "havent": "haven't",
        "hadnt": "hadn't",
        "shouldnt": "shouldn't",
        "wouldnt": "wouldn't",
        "couldnt": "couldn't",
        "im": "I'm",
        "ive": "I've",
        "youre": "you're",
        "theyre": "they're",
        "weve": "we've",
        "youve": "you've",
        "theyve": "they've",
        "youll": "you'll",
        "theyll": "they'll",
        "itll": "it'll",
        "thats": "that's",
        "whats": "what's",
        "heres": "here's",
        "theres": "there's"
    ]

    private struct ScoredCandidate {
        let word: String
        let spatialCost: Double
        let totalScore: Double
        let freqScore: Double
        let isPrefix: Bool
        let isPersonal: Bool
    }

    public init(dictionaryStore: DictionaryStore, personalStore: PersonalMLStore) {
        self.dictionaryStore = dictionaryStore
        self.personalStore = personalStore
    }

    public convenience init() {
        let dict = DictionaryStore(databaseURL: DictionaryStore.locateBundledDatabaseURL())
        let personal = PersonalMLStore()
        self.init(dictionaryStore: dict, personalStore: personal)
    }

    // MARK: - Live Suggestions While Typing

    public func suggestWhileTyping(
        typedWord: String,
        previousWords: [String],
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage
    ) -> SuggestionResult {
        // Empty word -> predict next word using learned bigrams/trigrams
        if typedWord.isEmpty {
            let predictions = personalStore.nextWordPredictions(
                previousWords: previousWords,
                language: language,
                limit: 3
            )
            var items: [SuggestionItem] = predictions.map {
                SuggestionItem(
                    text: $0.word,
                    kind: .nextWord,
                    confidence: .none,
                    spatialCost: 0,
                    score: $0.score
                )
            }
            // Pad up to 3 suggestions with natural language starters if little history yet
            for starter in language.defaultNextWords where items.count < 3 {
                if !items.contains(where: { $0.text.lowercased() == starter.lowercased() }) {
                    items.append(SuggestionItem(text: starter, kind: .nextWord))
                }
            }
            return SuggestionResult(
                typedWord: "",
                isKnownWord: true,
                suggestions: items,
                autoCorrectCandidate: nil,
                confidence: .none
            )
        }

        let normalized = TextLanguageUtil.normalizeWord(typedWord, language: language)
        guard !normalized.isEmpty else {
            return SuggestionResult(
                typedWord: typedWord,
                isKnownWord: true,
                suggestions: [],
                autoCorrectCandidate: nil,
                confidence: .none
            )
        }

        // Check if exact word exists in Personal Dictionary, Base Dictionary,
        // or is a valid Hebrew prefixed form (מש"ה וכל"ב + known stem, e.g. בערב, באייפון, לעבודה).
        let personalExactCount = personalStore.personalWordCount(normalized, language: language)
        let baseExactFreq = dictionaryStore.exactFrequency(word: normalized, language: language)
        let isPersonalExact = personalExactCount != nil
        let isHebrewPrefixed = (language == .hebrew && !isPersonalExact && baseExactFreq == nil)
            ? isValidHebrewPrefixedWord(normalized)
            : false
        let isKnownWord = isPersonalExact || baseExactFreq != nil || isHebrewPrefixed

        // Fast-path unambiguous English contractions ("dont" -> "don't") unless user explicitly learned "dont"
        if language == .english,
           !isPersonalExact,
           let contraction = Self.englishAutoContractions[normalized] {
            let cased = TextLanguageUtil.applyCasePattern(of: typedWord, to: contraction, language: language)
            let top = SuggestionItem(
                text: cased,
                kind: .correction,
                confidence: .high,
                spatialCost: 0.18,
                score: 12.0
            )
            let keep = SuggestionItem(text: typedWord, kind: .keepOriginal)
            return SuggestionResult(
                typedWord: typedWord,
                isKnownWord: false,
                suggestions: [keep, top],
                autoCorrectCandidate: top,
                confidence: .high
            )
        }

        // Gather candidates from Base Dictionary + Personal Dictionary
        let touchStats = personalStore.touchStats(for: language)
        var candidatePool: [String: (baseFreq: Double, personalCount: Int, isPrefix: Bool)] = [:]

        // 1. Prefix completions (for autocomplete while typing)
        if normalized.count >= 2 {
            for entry in dictionaryStore.prefixCandidates(prefix: normalized, language: language, limit: 10) {
                if entry.word == normalized { continue }
                candidatePool[entry.word] = (entry.frequency, 0, true)
            }
            for pEntry in personalStore.prefixPersonalCandidates(prefix: normalized, language: language, limit: 6) {
                if pEntry.word == normalized { continue }
                let existing = candidatePool[pEntry.word]
                candidatePool[pEntry.word] = (existing?.baseFreq ?? 0, pEntry.count, true)
            }
        }

        // 2. Two-tier Fuzzy SymSpell candidates so 1-edit & transposition matches
        // are NEVER crowded out by noisier distance-2 matches in a 50k+ word dictionary.
        let targetLen = normalized.unicodeScalars.count
        let primaryHashes = SymSpellHasher.primaryQueryHashes(for: normalized)

        for entry in dictionaryStore.fuzzyCandidates(
            hashes: primaryHashes,
            language: language,
            targetLength: targetLen,
            maxLengthDiff: 1,
            maxCandidates: 60
        ) {
            if entry.word == normalized { continue }
            let existing = candidatePool[entry.word]
            candidatePool[entry.word] = (
                max(existing?.baseFreq ?? 0, entry.frequency),
                existing?.personalCount ?? 0,
                existing?.isPrefix ?? false
            )
        }

        let secondaryHashes = SymSpellHasher.secondaryQueryHashes(for: normalized)
            .subtracting(primaryHashes)
        if !secondaryHashes.isEmpty {
            for entry in dictionaryStore.fuzzyCandidates(
                hashes: secondaryHashes,
                language: language,
                targetLength: targetLen,
                maxLengthDiff: 2,
                maxCandidates: 40
            ) {
                if entry.word == normalized { continue }
                let existing = candidatePool[entry.word]
                candidatePool[entry.word] = (
                    max(existing?.baseFreq ?? 0, entry.frequency),
                    existing?.personalCount ?? 0,
                    existing?.isPrefix ?? false
                )
            }
        }

        let personalHashes = primaryHashes.union(secondaryHashes)
        for pEntry in personalStore.fuzzyPersonalCandidates(hashes: personalHashes, language: language, limit: 16) {
            if pEntry.word == normalized { continue }
            let existing = candidatePool[pEntry.word]
            candidatePool[pEntry.word] = (
                existing?.baseFreq ?? 0,
                max(existing?.personalCount ?? 0, pEntry.count),
                existing?.isPrefix ?? false
            )
        }

        // Score every candidate using Spatial ML Distance + Language Prior + Personal Context ML
        var correctionCandidates: [ScoredCandidate] = []
        var completionCandidates: [ScoredCandidate] = []

        for (word, meta) in candidatePool {
            // Compute frequency prior on a compact log scale (~0.0 to ~7.5)
            let baseLog = meta.baseFreq > 0 ? log10(meta.baseFreq + 1.0) : 0.0
            let personalBonus = meta.personalCount > 0 ? (4.6 + log1p(Double(meta.personalCount)) * 1.1) : 0.0
            let freqScore = max(baseLog, personalBonus)
            let contextBoost = personalStore.personalContextBoost(
                for: word,
                previousWords: previousWords,
                language: language
            )

            // Prefix completions (longer than typed word and start with typed word)
            if meta.isPrefix && word.hasPrefix(normalized) && word.count > normalized.count {
                let lenPenalty = Double(word.count - normalized.count) * 0.25
                let compScore = freqScore + contextBoost - lenPenalty
                completionCandidates.append(ScoredCandidate(
                    word: word,
                    spatialCost: 0.0,
                    totalScore: compScore,
                    freqScore: freqScore,
                    isPrefix: true,
                    isPersonal: meta.personalCount > 0
                ))
            }

            // Fuzzy spatial correction candidates (similar length to typed word)
            if abs(word.count - normalized.count) <= 2 {
                let spatialCost = SpatialErrorModel.weightedDistance(
                    typed: normalized,
                    candidate: word,
                    touchPoints: touchPoints,
                    language: language,
                    touchStats: touchStats
                )
                // Discard candidates that are physically too far away on the keyboard
                let maxAllowedCost = normalized.count <= 4 ? 1.55 : 2.15
                guard spatialCost <= maxAllowedCost else { continue }

                // Combined Bayesian log-posterior score:
                // Strong spatial likelihood weight (-5.2 * spatialCost) + log-frequency prior + ML context
                let totalScore = -5.2 * spatialCost + 0.78 * freqScore + 1.15 * contextBoost

                correctionCandidates.append(ScoredCandidate(
                    word: word,
                    spatialCost: spatialCost,
                    totalScore: totalScore,
                    freqScore: freqScore,
                    isPrefix: false,
                    isPersonal: meta.personalCount > 0
                ))
            }
        }

        correctionCandidates.sort { $0.totalScore > $1.totalScore }
        completionCandidates.sort { $0.totalScore > $1.totalScore }

        // Determine confidence level for auto-correction
        let (confidence, topCorrection) = calibrateConfidence(
            typedWord: typedWord,
            normalized: normalized,
            isKnownWord: isKnownWord,
            isPersonalExact: isPersonalExact,
            language: language,
            rankedCorrections: correctionCandidates
        )

        // Assemble clean 3-slot suggestion bar
        var barItems: [SuggestionItem] = []

        if !isKnownWord {
            // Always give the user 1-tap option on the left to keep & learn their exact word!
            barItems.append(SuggestionItem(text: typedWord, kind: .keepOriginal))
        }

        if let best = topCorrection {
            let cased = TextLanguageUtil.applyCasePattern(of: typedWord, to: best.word, language: language)
            barItems.append(SuggestionItem(
                text: cased,
                kind: best.isPersonal ? .personalWord : .correction,
                confidence: confidence,
                spatialCost: best.spatialCost,
                score: best.totalScore,
                isFromPersonalDictionary: best.isPersonal
            ))
        }

        // Fill remaining slots with next best corrections & prefix completions
        for cand in correctionCandidates where barItems.count < 3 {
            let cased = TextLanguageUtil.applyCasePattern(of: typedWord, to: cand.word, language: language)
            if !barItems.contains(where: { $0.text.lowercased() == cased.lowercased() }) {
                barItems.append(SuggestionItem(
                    text: cased,
                    kind: cand.isPersonal ? .personalWord : .correction,
                    confidence: .medium,
                    spatialCost: cand.spatialCost,
                    score: cand.totalScore,
                    isFromPersonalDictionary: cand.isPersonal
                ))
            }
        }

        for comp in completionCandidates where barItems.count < 3 {
            let cased = TextLanguageUtil.applyCasePattern(of: typedWord, to: comp.word, language: language)
            if !barItems.contains(where: { $0.text.lowercased() == cased.lowercased() }) {
                barItems.append(SuggestionItem(
                    text: cased,
                    kind: comp.isPersonal ? .personalWord : .completion,
                    confidence: .none,
                    spatialCost: 0,
                    score: comp.totalScore,
                    isFromPersonalDictionary: comp.isPersonal
                ))
            }
        }

        let autoCandidate: SuggestionItem?
        if confidence == .high, let best = topCorrection {
            let cased = TextLanguageUtil.applyCasePattern(of: typedWord, to: best.word, language: language)
            autoCandidate = SuggestionItem(
                text: cased,
                kind: best.isPersonal ? .personalWord : .correction,
                confidence: .high,
                spatialCost: best.spatialCost,
                score: best.totalScore,
                isFromPersonalDictionary: best.isPersonal
            )
        } else {
            autoCandidate = nil
        }

        return SuggestionResult(
            typedWord: typedWord,
            isKnownWord: isKnownWord,
            suggestions: barItems,
            autoCorrectCandidate: autoCandidate,
            confidence: confidence
        )
    }

    // MARK: - Confidence Calibration (High -> Auto-Correct, Medium/Low -> Suggest Only)

    private func calibrateConfidence(
        typedWord: String,
        normalized: String,
        isKnownWord: Bool,
        isPersonalExact: Bool,
        language: KeyboardLanguage,
        rankedCorrections: [ScoredCandidate]
    ) -> (CorrectionConfidence, ScoredCandidate?) {
        // Never auto-correct a word that is already valid or in the user's personal dictionary
        if isPersonalExact || isKnownWord {
            return (.none, nil)
        }

        // Never auto-correct single characters, numbers, or ALL-CAPS acronyms
        if normalized.count < 2
            || TextLanguageUtil.containsDigits(typedWord)
            || TextLanguageUtil.isAllCapsAcronym(typedWord, language: language) {
            return (.none, rankedCorrections.first)
        }

        guard let top = rankedCorrections.first else {
            return (.none, nil)
        }

        let runnerUp = rankedCorrections.count > 1 ? rankedCorrections[1] : nil
        let scoreMargin = runnerUp.map { top.totalScore - $0.totalScore } ?? 3.0

        // Thresholds scaled by word length (short words need tighter spatial accuracy + larger margin)
        let maxHighCost: Double
        let minHighMargin: Double
        let minHighFreq: Double

        if normalized.count <= 3 {
            maxHighCost = 0.52
            minHighMargin = 1.05
            minHighFreq = 3.2
        } else if normalized.count <= 5 {
            maxHighCost = 0.88
            minHighMargin = 0.85
            minHighFreq = 2.4
        } else {
            maxHighCost = 1.22
            minHighMargin = 0.65
            minHighFreq = 1.8
        }

        // Special ultra-high confidence boost for Hebrew final-letter normalization (שלומ -> שלום)
        let isHebrewFinalFix = language == .hebrew && top.spatialCost <= 0.16 && top.freqScore >= 1.5

        if isHebrewFinalFix
            || (top.spatialCost <= maxHighCost && scoreMargin >= minHighMargin && top.freqScore >= minHighFreq) {
            return (.high, top)
        }

        if top.spatialCost <= 1.45 && top.freqScore >= 1.2 {
            return (.medium, top)
        }

        return (.low, top)
    }

    /// Recognizes valid Hebrew words formed by attaching standard Hebrew prefixes (מש"ה וכל"ב)
    /// to a known dictionary or personal stem (e.g., "בערב" = ב + ערב, "לעבודה" = ל + עבודה).
    private static let hebrewSinglePrefixes: Set<Character> = ["ב", "ה", "ו", "כ", "ל", "מ", "ש"]
    private static let hebrewDoublePrefixes: Set<String> = [
        "וב", "וה", "ול", "ומ", "וש", "וכ",
        "שב", "שה", "שמ", "של", "כש", "מה", "לה", "בה"
    ]

    private func isValidHebrewPrefixedWord(_ word: String) -> Bool {
        let chars = Array(word)
        guard chars.count >= 4 else { return false }

        // 1-letter Hebrew prefix + known stem (length >= 3), e.g. בערב, בבוקר, בבית, ממחר, ההודעה
        if Self.hebrewSinglePrefixes.contains(chars[0]) {
            let stem = String(chars.dropFirst())
            if dictionaryStore.contains(word: stem, language: .hebrew)
                || personalStore.isPersonalWord(stem, language: .hebrew) {
                return true
            }
        }

        // 2-letter Hebrew prefix + known stem (length >= 3), e.g. והיום, מהעבודה, כשהוא, ולהתראות
        if chars.count >= 5 {
            let prefix2 = String(chars.prefix(2))
            if Self.hebrewDoublePrefixes.contains(prefix2) {
                let stem = String(chars.dropFirst(2))
                if dictionaryStore.contains(word: stem, language: .hebrew)
                    || personalStore.isPersonalWord(stem, language: .hebrew) {
                    return true
                }
            }
        }

        return false
    }

    // MARK: - Word Commit, Learning, and Undo

    /// Evaluates what to do when the user commits a word (Space or punctuation).
    public func commitWord(
        typedWord: String,
        previousWords: [String],
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage,
        autoCorrectEnabled: Bool
    ) -> CommitDecision {
        guard !typedWord.isEmpty else {
            return .keepAsTyped(learnedImplicitly: false)
        }

        let eval = suggestWhileTyping(
            typedWord: typedWord,
            previousWords: previousWords,
            touchPoints: touchPoints,
            language: language
        )

        if autoCorrectEnabled,
           eval.confidence == .high,
           let candidate = eval.autoCorrectCandidate,
           candidate.text != typedWord {
            // Record usage for the corrected word and learn thumb offsets against the intended word
            personalStore.recordWordUsage(
                word: candidate.text,
                previousWords: previousWords,
                language: language
            )
            personalStore.recordTouchSamples(
                confirmedWord: candidate.text,
                touchPoints: touchPoints,
                language: language
            )
            return .autoCorrect(
                original: typedWord,
                replacement: candidate.text,
                confidence: .high
            )
        }

        // Medium/low confidence or already known word -> keep exactly what the user typed
        personalStore.recordWordUsage(
            word: typedWord,
            previousWords: previousWords,
            language: language
        )
        personalStore.recordTouchSamples(
            confirmedWord: typedWord,
            touchPoints: touchPoints,
            language: language
        )

        var learnedImplicitly = false
        if !eval.isKnownWord
            && typedWord.count >= 2
            && !TextLanguageUtil.containsDigits(typedWord) {
            // After typing an unknown word untouched twice, automatically add to local personal dictionary
            learnedImplicitly = personalStore.observeUnseenWord(typedWord, language: language)
        }

        return .keepAsTyped(learnedImplicitly: learnedImplicitly)
    }

    /// Called when the user explicitly taps `"typedWord" +` in the suggestion bar to keep & learn it.
    public func keepAndLearnWord(
        _ word: String,
        previousWords: [String],
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage
    ) {
        personalStore.learnPersonalWord(word, language: language, explicit: true)
        personalStore.recordWordUsage(word: word, previousWords: previousWords, language: language)
        personalStore.recordTouchSamples(confirmedWord: word, touchPoints: touchPoints, language: language)
    }

    /// Called when the user taps Backspace immediately after an auto-correction (or taps the Undo pill).
    /// Reverts the correction and permanently teaches the local dictionary to accept the original word!
    public func undoAutoCorrection(_ applied: AppliedAutoCorrection) {
        personalStore.learnPersonalWord(
            applied.originalWord,
            language: applied.language,
            explicit: true
        )
        personalStore.recordWordUsage(
            word: applied.originalWord,
            previousWords: applied.previousWords,
            language: applied.language
        )
    }

    /// Called when the user taps a suggestion in the bar.
    public func acceptSuggestion(
        _ suggestion: String,
        previousWords: [String],
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage
    ) {
        personalStore.recordWordUsage(
            word: suggestion,
            previousWords: previousWords,
            language: language
        )
        personalStore.recordTouchSamples(
            confirmedWord: suggestion,
            touchPoints: touchPoints,
            language: language
        )
    }
}
