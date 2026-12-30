import Combine
import Foundation
import UIKit

public enum ShiftState: Equatable {
    case off
    case shifted
    case capsLock
}

/// Manages all live keyboard state, touch-point collection, bilingual switching,
/// confidence-gated auto-correction, instant Backspace undo, and local ML learning.
public final class KeyboardViewModel: ObservableObject {
    @Published public var language: KeyboardLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.languageDefaultsKey)
        }
    }
    @Published public var layer: KeyboardLayer = .letters
    @Published public var shiftState: ShiftState = .shifted
    @Published public var autoCorrectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCorrectEnabled, forKey: Self.autoCorrectDefaultsKey)
        }
    }
    @Published public var suggestionResult: SuggestionResult
    @Published public var lastAutoCorrection: AppliedAutoCorrection?
    @Published public var toastMessage: String?
    @Published public var showDictionaryDrawer: Bool = false
    @Published public var personalWords: [PersonalWordEntry] = []
    @Published public var statsSummary: (personalWords: Int, bigrams: Int, calibratedKeys: Int) = (0, 0, 0)
    @Published public var needsInputModeSwitchKey: Bool = true
    @Published public var returnKeyTitle: String = "return"

    public let engine: SmartKeyEngine
    public weak var textProxy: UITextDocumentProxy?
    public var onNextKeyboard: (() -> Void)?

    private var currentWordTouches: [KeyCoordinate] = []
    private var lastShiftTapTime: Date = .distantPast
    private var lastSpaceTapTime: Date = .distantPast
    private var toastWorkItem: DispatchWorkItem?

    private static let languageDefaultsKey = "smartkeyml.language"
    private static let autoCorrectDefaultsKey = "smartkeyml.autocorrect"

    private static let commitPunctuation: Set<String> = [".", ",", "!", "?", ";", ":", ")", "]", "}"]

    public init(engine: SmartKeyEngine = SmartKeyEngine()) {
        self.engine = engine

        let savedLangRaw = UserDefaults.standard.integer(forKey: Self.languageDefaultsKey)
        let initialLang = KeyboardLanguage(rawValue: savedLangRaw) ?? .english
        self.language = initialLang

        if UserDefaults.standard.object(forKey: Self.autoCorrectDefaultsKey) != nil {
            self.autoCorrectEnabled = UserDefaults.standard.bool(forKey: Self.autoCorrectDefaultsKey)
        } else {
            self.autoCorrectEnabled = true
        }

        self.suggestionResult = SuggestionResult(
            typedWord: "",
            isKnownWord: true,
            suggestions: initialLang.defaultNextWords.map { SuggestionItem(text: $0, kind: .nextWord) },
            autoCorrectCandidate: nil,
            confidence: .none
        )
        self.returnKeyTitle = initialLang.returnTitle
    }

    // MARK: - Context Sync

    public func syncWithTextProxy() {
        let before = textProxy?.documentContextBeforeInput
        updateReturnKeyLabel()

        // Reset tracked touches if external cursor move diverged from current word length
        let ctx = TextLanguageUtil.extractContext(beforeInput: before, language: language)
        if ctx.currentWord.count != currentWordTouches.count {
            currentWordTouches.removeAll()
        }

        updateShiftForContext(beforeInput: before)
        refreshSuggestions()
    }

    private func updateReturnKeyLabel() {
        guard let returnType = textProxy?.returnKeyType else {
            returnKeyTitle = language.returnTitle
            return
        }
        switch returnType {
        case .search:
            returnKeyTitle = language == .hebrew ? "חיפוש" : "search"
        case .send:
            returnKeyTitle = language == .hebrew ? "שלח" : "send"
        case .go:
            returnKeyTitle = language == .hebrew ? "עבור" : "go"
        case .done:
            returnKeyTitle = language == .hebrew ? "סיום" : "done"
        case .next:
            returnKeyTitle = language == .hebrew ? "הבא" : "next"
        default:
            returnKeyTitle = language.returnTitle
        }
    }

    private func updateShiftForContext(beforeInput: String?) {
        guard language == .english else {
            shiftState = .off
            return
        }
        if shiftState == .capsLock { return }
        shiftState = TextLanguageUtil.shouldAutoCapitalize(beforeInput: beforeInput, language: .english)
            ? .shifted
            : .off
    }

    // MARK: - Typing Actions

    public func handleCharacterTap(_ rawChar: String, normalizedTouch: KeyCoordinate?) {
        guard let proxy = textProxy else { return }
        lastAutoCorrection = nil

        // If typing a punctuation delimiter in numbers/symbols layer, commit current word first
        if Self.commitPunctuation.contains(rawChar) {
            handleCommitBoundary(trailingText: rawChar)
            return
        }

        var charToInsert = rawChar
        if language == .english && layer == .letters && shiftState != .off {
            charToInsert = rawChar.uppercased()
            if shiftState == .shifted {
                shiftState = .off
            }
        }

        proxy.insertText(charToInsert)

        if let first = charToInsert.first,
           TextLanguageUtil.isWordCharacter(first, language: language),
           let touch = normalizedTouch {
            currentWordTouches.append(touch)
        } else {
            currentWordTouches.removeAll()
        }

        refreshSuggestions()
    }

    public func handleSpaceTap() {
        guard let proxy = textProxy else { return }

        let now = Date()
        let before = proxy.documentContextBeforeInput ?? ""

        // Double-tap Space shortcut -> insert ". " when right after a word + single space
        if lastAutoCorrection == nil,
           now.timeIntervalSince(lastSpaceTapTime) < 0.34,
           before.hasSuffix(" "),
           before.count >= 2 {
            let prevIndex = before.index(before.endIndex, offsetBy: -2)
            let prevChar = before[prevIndex]
            if TextLanguageUtil.isAnyWordCharacter(prevChar) {
                proxy.deleteBackward()
                proxy.insertText(". ")
                currentWordTouches.removeAll()
                lastSpaceTapTime = .distantPast
                updateShiftForContext(beforeInput: proxy.documentContextBeforeInput)
                refreshSuggestions()
                return
            }
        }

        lastSpaceTapTime = now
        handleCommitBoundary(trailingText: " ")
        if layer != .letters {
            layer = .letters
        }
    }

    public func handleReturnTap() {
        guard let proxy = textProxy else { return }
        handleCommitBoundary(trailingText: "\n")
        if layer != .letters {
            layer = .letters
        }
    }

    private func handleCommitBoundary(trailingText: String) {
        guard let proxy = textProxy else { return }

        let before = proxy.documentContextBeforeInput
        let after = proxy.documentContextAfterInput ?? ""
        let cursorInMiddleOfWord = after.first.map { TextLanguageUtil.isWordCharacter($0, language: language) } ?? false

        let ctx = TextLanguageUtil.extractContext(beforeInput: before, language: language)
        let word = ctx.currentWord
        let touches = currentWordTouches
        currentWordTouches.removeAll()

        if !word.isEmpty && !cursorInMiddleOfWord {
            let decision = engine.commitWord(
                typedWord: word,
                previousWords: ctx.previousWords,
                touchPoints: touches,
                language: language,
                autoCorrectEnabled: autoCorrectEnabled
            )

            switch decision {
            case .autoCorrect(let original, let replacement, _):
                for _ in 0..<original.count {
                    proxy.deleteBackward()
                }
                proxy.insertText(replacement + trailingText)
                lastAutoCorrection = AppliedAutoCorrection(
                    originalWord: original,
                    correctedWord: replacement,
                    trailingText: trailingText,
                    language: language,
                    previousWords: ctx.previousWords
                )

            case .keepAsTyped(let learnedImplicitly):
                proxy.insertText(trailingText)
                lastAutoCorrection = nil
                if learnedImplicitly {
                    showLearnedToast(for: word)
                }
            }
        } else {
            proxy.insertText(trailingText)
            lastAutoCorrection = nil
        }

        updateShiftForContext(beforeInput: proxy.documentContextBeforeInput)
        refreshSuggestions()
    }

    public func handleBackspaceTap(isRepeat: Bool = false) {
        guard let proxy = textProxy else { return }

        // Instant Undo + Learn when tapping Backspace right after a high-confidence auto-correction!
        if !isRepeat, let applied = lastAutoCorrection {
            undoLastAutoCorrection(applied, keepTrailingText: false)
            return
        }

        lastAutoCorrection = nil
        proxy.deleteBackward()

        if !currentWordTouches.isEmpty {
            currentWordTouches.removeLast()
        }

        let before = proxy.documentContextBeforeInput
        let ctx = TextLanguageUtil.extractContext(beforeInput: before, language: language)
        if ctx.currentWord.isEmpty {
            currentWordTouches.removeAll()
        }
        updateShiftForContext(beforeInput: before)
        refreshSuggestions()
    }

    public func undoLastAutoCorrection(
        _ applied: AppliedAutoCorrection? = nil,
        keepTrailingText: Bool = true
    ) {
        guard let target = applied ?? lastAutoCorrection, let proxy = textProxy else { return }
        lastAutoCorrection = nil

        let charsToDelete = target.correctedWord.count + target.trailingText.count
        for _ in 0..<charsToDelete {
            proxy.deleteBackward()
        }
        proxy.insertText(target.originalWord + (keepTrailingText ? target.trailingText : ""))

        engine.undoAutoCorrection(target)
        showLearnedToast(for: target.originalWord)
        currentWordTouches.removeAll()
        refreshSuggestions()
    }

    // MARK: - Suggestion Bar Actions

    public func handleSuggestionTap(_ item: SuggestionItem) {
        guard let proxy = textProxy else { return }
        lastAutoCorrection = nil

        let before = proxy.documentContextBeforeInput
        let ctx = TextLanguageUtil.extractContext(beforeInput: before, language: language)
        let touches = currentWordTouches
        currentWordTouches.removeAll()

        switch item.kind {
        case .keepOriginal:
            // User explicitly rejected correction -> keep exact word and learn it immediately!
            engine.keepAndLearnWord(
                item.text,
                previousWords: ctx.previousWords,
                touchPoints: touches,
                language: language
            )
            proxy.insertText(" ")
            showLearnedToast(for: item.text)

        case .nextWord:
            let needsLeadingSpace = (before?.last.map { !$0.isWhitespace } ?? false)
            let insertion = (needsLeadingSpace ? " " : "") + item.text + " "
            proxy.insertText(insertion)
            engine.acceptSuggestion(
                item.text,
                previousWords: ctx.previousWords,
                touchPoints: [],
                language: language
            )

        case .correction, .completion, .personalWord:
            for _ in 0..<ctx.currentWord.count {
                proxy.deleteBackward()
            }
            proxy.insertText(item.text + " ")
            engine.acceptSuggestion(
                item.text,
                previousWords: ctx.previousWords,
                touchPoints: touches,
                language: language
            )
        }

        updateShiftForContext(beforeInput: proxy.documentContextBeforeInput)
        refreshSuggestions()
    }

    // MARK: - Modifier & Language Keys

    public func handleShiftTap() {
        guard language == .english else { return }
        let now = Date()
        if shiftState == .shifted && now.timeIntervalSince(lastShiftTapTime) < 0.35 {
            shiftState = .capsLock
        } else if shiftState == .off {
            shiftState = .shifted
        } else {
            shiftState = .off
        }
        lastShiftTapTime = now
    }

    public func toggleLanguage() {
        language = language.toggled
        layer = .letters
        lastAutoCorrection = nil
        currentWordTouches.removeAll()
        updateReturnKeyLabel()
        updateShiftForContext(beforeInput: textProxy?.documentContextBeforeInput)
        refreshSuggestions()
    }

    public func toggleNumberLayer() {
        layer = (layer == .letters) ? .numbers : .letters
    }

    public func toggleSymbolLayer() {
        layer = (layer == .symbols) ? .numbers : .symbols
    }

    // MARK: - Personal Dictionary Drawer

    public func toggleDictionaryDrawer() {
        showDictionaryDrawer.toggle()
        if showDictionaryDrawer {
            reloadPersonalDictionary()
        }
    }

    public func reloadPersonalDictionary() {
        personalWords = engine.personalStore.listPersonalWords(language: nil)
        statsSummary = engine.personalStore.learnedStatsSummary()
    }

    public func deletePersonalWord(_ entry: PersonalWordEntry) {
        engine.personalStore.removePersonalWord(entry.word, language: entry.language)
        reloadPersonalDictionary()
        refreshSuggestions()
    }

    // MARK: - Internal Helpers

    private func refreshSuggestions() {
        let before = textProxy?.documentContextBeforeInput
        let ctx = TextLanguageUtil.extractContext(beforeInput: before, language: language)
        suggestionResult = engine.suggestWhileTyping(
            typedWord: ctx.currentWord,
            previousWords: ctx.previousWords,
            touchPoints: currentWordTouches,
            language: language
        )
    }

    private func showLearnedToast(for word: String) {
        toastWorkItem?.cancel()
        if language == .hebrew {
            toastMessage = "נוסף למילון: \"\(word)\""
        } else {
            toastMessage = "Added \"\(word)\" to dictionary"
        }
        let work = DispatchWorkItem { [weak self] in
            self?.toastMessage = nil
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8, execute: work)
    }
}
