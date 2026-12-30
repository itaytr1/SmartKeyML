import SwiftUI
import UIKit

struct ContentView: View {
    var body: some View {
        TabView {
            PlaygroundView()
                .tabItem {
                    Label("Test & Inspect", systemImage: "keyboard")
                }

            SetupGuideView()
                .tabItem {
                    Label("Setup Guide", systemImage: "checklist")
                }
        }
    }
}

private final class InspectorViewModel: ObservableObject {
    @Published var inspectInput: String = ""
    @Published var inspectLang: KeyboardLanguage = .english
    @Published var inspectionResult: SuggestionResult?

    let engine: SmartKeyEngine
    let enWordCount: Int
    let heWordCount: Int

    init() {
        let eng = SmartKeyEngine()
        self.engine = eng
        self.enWordCount = eng.dictionaryStore.wordCount(for: .english)
        self.heWordCount = eng.dictionaryStore.wordCount(for: .hebrew)
    }

    func runInspection() {
        let trimmed = inspectInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            inspectionResult = nil
            return
        }
        inspectionResult = engine.suggestWhileTyping(
            typedWord: trimmed,
            previousWords: [],
            touchPoints: [],
            language: inspectLang
        )
    }
}

private struct PlaygroundView: View {
    @State private var scratchpadText: String = ""
    @StateObject private var inspector = InspectorViewModel()

    var body: some View {
        NavigationStack {
            List {
                Section("Live Keyboard Scratchpad") {
                    TextField("Tap here & switch to SmartKey ML...", text: $scratchpadText, axis: .vertical)
                        .lineLimit(3...6)
                        .padding(.vertical, 4)

                    if !scratchpadText.isEmpty {
                        Button("Clear Scratchpad", role: .destructive) {
                            scratchpadText = ""
                        }
                        .font(.footnote)
                    }
                }

                Section {
                    Picker("Language", selection: $inspector.inspectLang) {
                        Text("English").tag(KeyboardLanguage.english)
                        Text("עברית").tag(KeyboardLanguage.hebrew)
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: inspector.inspectLang) { _ in
                        inspector.runInspection()
                    }

                    TextField(
                        inspector.inspectLang == .english ? "Try a typo: teh, hwllo, helo..." : "נסה שגיאה: שלומ, שךום, תודב...",
                        text: $inspector.inspectInput
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .onChange(of: inspector.inspectInput) { _ in
                        inspector.runInspection()
                    }

                    if let res = inspector.inspectionResult, !inspector.inspectInput.isEmpty {
                        HStack {
                            Text("Confidence")
                                .foregroundColor(.secondary)
                            Spacer()
                            confidenceBadge(res.confidence, isKnown: res.isKnownWord)
                        }

                        if let auto = res.autoCorrectCandidate {
                            HStack {
                                Text("Auto-Correct on Space")
                                    .foregroundColor(.secondary)
                                Spacer()
                                Text(auto.text)
                                    .fontWeight(.semibold)
                                    .foregroundColor(.accentColor)
                            }
                        }

                        ForEach(res.suggestions) { item in
                            HStack {
                                Text(item.kind == .keepOriginal ? "“\(item.text)” (Keep & Learn)" : item.text)
                                    .fontWeight(item.confidence == .high ? .semibold : .regular)
                                Spacer()
                                if item.kind != .keepOriginal && item.spatialCost > 0 {
                                    Text(String(format: "dist %.2f", item.spatialCost))
                                        .font(.caption.monospacedDigit())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } header: {
                    Text("ML & Spatial Engine Inspector")
                } footer: {
                    Text("Tests the offline dictionary and keyboard-proximity model directly. Note: Personal words learned inside the keyboard extension are stored privately inside the extension's sandbox (no Full Access required).")
                }

                Section("Offline Dictionary Status") {
                    HStack {
                        Label("Dictionary Database", systemImage: inspector.engine.dictionaryStore.isLoaded ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(inspector.engine.dictionaryStore.isLoaded ? .green : .orange)
                        Spacer()
                        Text(inspector.engine.dictionaryStore.isLoaded ? "Loaded" : "Missing")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("English Words")
                        Spacer()
                        Text("\(inspector.enWordCount)")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("Hebrew Words (עברית)")
                        Spacer()
                        Text("\(inspector.heWordCount)")
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                    }
                }
            }
            .navigationTitle("SmartKey ML")
        }
    }

    @ViewBuilder
    private func confidenceBadge(_ confidence: CorrectionConfidence, isKnown: Bool) -> some View {
        let title: String
        let color: Color
        if isKnown {
            title = "In Dictionary"
            color = .green
        } else {
            switch confidence {
            case .high:
                title = "HIGH • Auto-Correct"
                color = .blue
            case .medium:
                title = "MEDIUM • Suggest Only"
                color = .orange
            case .low:
                title = "LOW • Suggest Only"
                color = .secondary
            case .none:
                title = "Unknown Word"
                color = .secondary
            }
        }
        Text(title)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.16)))
            .foregroundColor(color)
    }
}

private struct SetupGuideView: View {
    var body: some View {
        NavigationStack {
            List {
                Section("Enable SmartKey ML on iPhone") {
                    stepRow(
                        number: "1",
                        title: "Open iOS Settings",
                        detail: "Go to Settings → General → Keyboard → Keyboards → Add New Keyboard…"
                    )
                    stepRow(
                        number: "2",
                        title: "Select SmartKey ML",
                        detail: "Tap SmartKey ML under Third-Party Keyboards. Keep “Allow Full Access” OFF — everything runs 100% offline on your iPhone."
                    )
                    stepRow(
                        number: "3",
                        title: "Switch While Typing",
                        detail: "Hold the Globe (🌐) key in any app and pick SmartKey ML. Tap EN / עב inside the keyboard to flip between English and Hebrew instantly."
                    )
                }

                Section("How the On-Device ML Works") {
                    Label(
                        "High-confidence typos (neighboring keys, swapped letters, Hebrew final letters) auto-correct when you tap Space.",
                        systemImage: "wand.and.stars"
                    )
                    Label(
                        "Medium & low-confidence typos never overwrite your text — they appear as suggestions in the top bar.",
                        systemImage: "text.bubble"
                    )
                    Label(
                        "Tap “yourword” + in the bar, or hit Backspace right after an auto-correct, to immediately save that word to your local dictionary.",
                        systemImage: "book.closed.fill"
                    )
                    Label(
                        "Tap the book icon on the top-left of the keyboard anytime to inspect learned words, view ML stats, or toggle Auto-Correct.",
                        systemImage: "slider.horizontal.3"
                    )
                }

                Section("Privacy") {
                    Label(
                        "Zero internet access, zero cloud AI, zero telemetry. Your typing habits and custom words never leave your iPhone.",
                        systemImage: "lock.shield.fill"
                    )
                    .foregroundColor(.green)
                }
            }
            .navigationTitle("Setup Guide")
        }
    }

    private func stepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.headline)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.accentColor.opacity(0.16)))
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.headline)
                Text(detail)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
