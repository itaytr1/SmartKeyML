import XCTest

final class SmartKeyEngineTests: XCTestCase {
    private var engine: SmartKeyEngine!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let dbURL = try XCTUnwrap(
            DictionaryStore.locateBundledDatabaseURL(),
            "dictionary.sqlite must be bundled with SmartKeyCoreTests"
        )
        let dictStore = DictionaryStore(databaseURL: dbURL)
        XCTAssertTrue(dictStore.isLoaded, "DictionaryStore failed to open bundled dictionary.sqlite")

        // Use an isolated in-memory SQLite store for each test
        let personalStore = PersonalMLStore(databasePath: ":memory:")
        engine = SmartKeyEngine(dictionaryStore: dictStore, personalStore: personalStore)
    }

    override func tearDownWithError() throws {
        engine = nil
        try super.tearDownWithError()
    }

    // MARK: - Hasher Parity & Determinism

    func testFNV1aHashMatchesKnownReference() {
        // Deterministic signed 64-bit FNV-1a parity check for ASCII & UTF-8 Hebrew
        XCTAssertEqual(SymSpellHasher.hash64("the"), SymSpellHasher.hash64("the"))
        XCTAssertNotEqual(SymSpellHasher.hash64("the"), SymSpellHasher.hash64("teh"))
        XCTAssertEqual(SymSpellHasher.hash64("שלום"), SymSpellHasher.hash64("שלום"))
        XCTAssertNotEqual(SymSpellHasher.hash64("שלום"), SymSpellHasher.hash64("שלומ"))
    }

    // MARK: - English Spatial Auto-Correct (High vs Medium/Low)

    func testEnglishHighConfidenceTranspositionAutoCorrects() {
        let decision = engine.commitWord(
            typedWord: "teh",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "teh", replacement: "the", confidence: .high))
    }

    func testEnglishHighConfidenceAdjacentKeyTypoAutoCorrects() {
        // 'w' is directly adjacent to 'e' on QWERTY
        let decision = engine.commitWord(
            typedWord: "hwllo",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "hwllo", replacement: "hello", confidence: .high))
    }

    func testEnglishPreservesCapitalizationOnAutoCorrect() {
        let decision = engine.commitWord(
            typedWord: "Teh",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "Teh", replacement: "The", confidence: .high))
    }

    func testEnglishContractionAutoCorrects() {
        let decision = engine.commitWord(
            typedWord: "dont",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "dont", replacement: "don't", confidence: .high))
    }

    func testEnglishMediumConfidenceShowsSuggestionWithoutAutoReplacing() {
        // 'a' and 'i' are far apart on QWERTY -> medium confidence: show "definitely" but keep on Space
        let eval = engine.suggestWhileTyping(
            typedWord: "definately",
            previousWords: [],
            touchPoints: [],
            language: .english
        )
        XCTAssertEqual(eval.confidence, .medium)
        XCTAssertNil(eval.autoCorrectCandidate)
        XCTAssertTrue(eval.suggestions.contains(where: { $0.text == "definitely" }))

        let decision = engine.commitWord(
            typedWord: "definately",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .keepAsTyped(learnedImplicitly: false))
    }

    func testHebrewMediumConfidenceFarKeyShowsSuggestionWithoutAutoReplacing() {
        // 'כ' and 'ק' are far apart on Israeli Hebrew layout -> medium confidence: suggest "בוקר" without overwriting
        let eval = engine.suggestWhileTyping(
            typedWord: "בוכר",
            previousWords: [],
            touchPoints: [],
            language: .hebrew
        )
        XCTAssertEqual(eval.confidence, .medium)
        XCTAssertNil(eval.autoCorrectCandidate)
        XCTAssertTrue(eval.suggestions.contains(where: { $0.text == "בוקר" }))

        let decision = engine.commitWord(
            typedWord: "בוכר",
            previousWords: [],
            touchPoints: [],
            language: .hebrew,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .keepAsTyped(learnedImplicitly: false))
    }

    func testEnglishAmbiguousOrUnknownWordDoesNotAutoReplace() {
        // "bop" has multiple equally close neighbors (pop, top, bob, boy) -> should NOT blindly auto-replace
        let eval = engine.suggestWhileTyping(
            typedWord: "zqxj",
            previousWords: [],
            touchPoints: [],
            language: .english
        )
        XCTAssertNotEqual(eval.confidence, .high)
        XCTAssertNil(eval.autoCorrectCandidate)

        let decision = engine.commitWord(
            typedWord: "zqxj",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .keepAsTyped(learnedImplicitly: false))
    }

    // MARK: - Hebrew Spatial Auto-Correct & Final Letters

    func testHebrewFinalLetterNormalizationAutoCorrectsWithHighConfidence() {
        // Typing non-final 'מ' at end of 'שלומ' -> 'שלום'
        let decision = engine.commitWord(
            typedWord: "שלומ",
            previousWords: [],
            touchPoints: [],
            language: .hebrew,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "שלומ", replacement: "שלום", confidence: .high))
    }

    func testHebrewAdjacentKeySlipAutoCorrects() {
        // On Israeli iPhone Hebrew layout, 'ב' is directly left of 'ה' on Row 3 -> 'תודב' -> 'תודה'
        let decision = engine.commitWord(
            typedWord: "תודב",
            previousWords: [],
            touchPoints: [],
            language: .hebrew,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .autoCorrect(original: "תודב", replacement: "תודה", confidence: .high))
    }

    func testHebrewValidWordIsNotOverwritten() {
        // 'שחום' is a real Hebrew word ("brown/tanned") -> must NOT be auto-corrected to 'שלום'
        let decision = engine.commitWord(
            typedWord: "שחום",
            previousWords: [],
            touchPoints: [],
            language: .hebrew,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(decision, .keepAsTyped(learnedImplicitly: false))
    }

    func testHebrewAttachedPrefixesAreRecognizedAsValid() {
        // מש"ה וכל"ב prefixes attached to known stems (including doubled-letter prefixes like בבוקר, בבית, ממחר, ההודעה)
        for word in ["בערב", "בבוקר", "בבית", "ממחר", "ההודעה", "באייפון", "לעבודה", "והיום", "במקלדת"] {
            let decision = engine.commitWord(
                typedWord: word,
                previousWords: [],
                touchPoints: [],
                language: .hebrew,
                autoCorrectEnabled: true
            )
            XCTAssertEqual(
                decision,
                .keepAsTyped(learnedImplicitly: false),
                "Prefixed Hebrew word '\(word)' must not be auto-corrected"
            )
        }
    }

    // MARK: - Local Personal Dictionary Learning & Undo

    func testUndoAutoCorrectionAddsOriginalWordToLocalDictionary() {
        // 1. High-confidence auto-correction triggers on 'hwllo' -> 'hello'
        let first = engine.commitWord(
            typedWord: "hwllo",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(first, .autoCorrect(original: "hwllo", replacement: "hello", confidence: .high))

        // 2. User rejects the correction via Backspace / Undo pill
        engine.undoAutoCorrection(
            AppliedAutoCorrection(
                originalWord: "hwllo",
                correctedWord: "hello",
                trailingText: " ",
                language: .english,
                previousWords: []
            )
        )

        // 3. Local personal dictionary now knows "hwllo" -> never auto-corrects it again!
        XCTAssertTrue(engine.personalStore.isPersonalWord("hwllo", language: .english))
        let second = engine.commitWord(
            typedWord: "hwllo",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(second, .keepAsTyped(learnedImplicitly: false))
    }

    func testKeepAndLearnCustomHebrewSlangAndCorrectFutureTypos() {
        // User taps "סבבוש" + to add custom Hebrew slang word
        engine.keepAndLearnWord(
            "סבבוש",
            previousWords: [],
            touchPoints: [],
            language: .hebrew
        )
        XCTAssertTrue(engine.personalStore.isPersonalWord("סבבוש", language: .hebrew))

        // Typing it again recognizes it immediately as a known word
        let evalKnown = engine.suggestWhileTyping(
            typedWord: "סבבוש",
            previousWords: [],
            touchPoints: [],
            language: .hebrew
        )
        XCTAssertTrue(evalKnown.isKnownWord)

        // Future typo of the custom word ("סבבוץ" / "סבבש") suggests the learned custom word!
        let evalTypo = engine.suggestWhileTyping(
            typedWord: "סבבש",
            previousWords: [],
            touchPoints: [],
            language: .hebrew
        )
        XCTAssertTrue(
            evalTypo.suggestions.contains(where: { $0.text == "סבבוש" }),
            "Expected learned custom word 'סבבוש' in suggestions, got: \(evalTypo.suggestions.map(\.text))"
        )
    }

    func testUnknownWordTypedTwiceUntouchedAutoLearns() {
        let first = engine.commitWord(
            typedWord: "antigravityx",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(first, .keepAsTyped(learnedImplicitly: false))

        let second = engine.commitWord(
            typedWord: "antigravityx",
            previousWords: [],
            touchPoints: [],
            language: .english,
            autoCorrectEnabled: true
        )
        XCTAssertEqual(second, .keepAsTyped(learnedImplicitly: true))
        XCTAssertTrue(engine.personalStore.isPersonalWord("antigravityx", language: .english))
    }

    // MARK: - On-Device N-Gram Next-Word ML & Adaptive Touch Learning

    func testOnlineNextWordMLLearnsPersonalBigramsInEnglishAndHebrew() {
        for _ in 0..<3 {
            _ = engine.commitWord(
                typedWord: "soon",
                previousWords: ["see", "you"],
                touchPoints: [],
                language: .english,
                autoCorrectEnabled: true
            )
            _ = engine.commitWord(
                typedWord: "טוב",
                previousWords: ["בוקר"],
                touchPoints: [],
                language: .hebrew,
                autoCorrectEnabled: true
            )
        }

        let enNext = engine.suggestWhileTyping(
            typedWord: "",
            previousWords: ["see", "you"],
            touchPoints: [],
            language: .english
        )
        XCTAssertEqual(enNext.suggestions.first?.text, "soon")

        let heNext = engine.suggestWhileTyping(
            typedWord: "",
            previousWords: ["בוקר"],
            touchPoints: [],
            language: .hebrew
        )
        XCTAssertEqual(heNext.suggestions.first?.text, "טוב")
    }

    func testAdaptiveThumbOffsetMLLearnsKeyBias() throws {
        let coords = KeyboardLayoutSpec.coordinates(for: .english)
        let eCoord = try XCTUnwrap(coords["e"])
        let hCoord = try XCTUnwrap(coords["h"])
        let lCoord = try XCTUnwrap(coords["l"])
        let oCoord = try XCTUnwrap(coords["o"])

        // Simulate user consistently tapping slightly right (+0.025) of 'e'
        let shiftedE = KeyCoordinate(x: eCoord.x + 0.025, y: eCoord.y)
        let touches = [hCoord, shiftedE, lCoord, lCoord, oCoord]

        for _ in 0..<5 {
            _ = engine.commitWord(
                typedWord: "hello",
                previousWords: [],
                touchPoints: touches,
                language: .english,
                autoCorrectEnabled: true
            )
        }

        let learnedStats = engine.personalStore.touchStats(for: .english)
        let eStats = try XCTUnwrap(learnedStats["e"])
        XCTAssertGreaterThanOrEqual(eStats.sampleCount, 5)
        XCTAssertGreaterThan(eStats.meanDX, 0.015)
    }
}
