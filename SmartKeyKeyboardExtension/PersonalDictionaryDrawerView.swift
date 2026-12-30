import SwiftUI
import UIKit

/// Compact in-keyboard drawer to inspect and delete locally learned words,
/// view on-device ML stats, and toggle high-confidence auto-correction.
public struct PersonalDictionaryDrawerView: View {
    @ObservedObject public var viewModel: KeyboardViewModel
    @State private var filterLanguage: KeyboardLanguage? = nil

    public init(viewModel: KeyboardViewModel) {
        self.viewModel = viewModel
    }

    private var filteredWords: [PersonalWordEntry] {
        if let filter = filterLanguage {
            return viewModel.personalWords.filter { $0.language == filter }
        }
        return viewModel.personalWords
    }

    public var body: some View {
        VStack(spacing: 8) {
            // Controls row: Auto-Correct toggle + Language Filter
            HStack(spacing: 8) {
                Toggle(isOn: $viewModel.autoCorrectEnabled) {
                    Text(viewModel.language == .hebrew ? "תיקון אוטומטי" : "Auto-Correct")
                        .font(.system(size: 13, weight: .semibold))
                }
                .toggleStyle(.switch)
                .tint(.accentColor)
                .fixedSize()

                Spacer()

                Picker("Language", selection: $filterLanguage) {
                    Text("All").tag(KeyboardLanguage?.none)
                    Text("EN").tag(KeyboardLanguage?.some(.english))
                    Text("עב").tag(KeyboardLanguage?.some(.hebrew))
                }
                .pickerStyle(.segmented)
                .frame(width: 120)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)

            // On-Device ML Summary Strip
            HStack(spacing: 12) {
                statPill(label: "Custom Words", value: "\(viewModel.statsSummary.personalWords)")
                statPill(label: "Phrases (ML)", value: "\(viewModel.statsSummary.bigrams)")
                statPill(label: "Thumb Keys", value: "\(viewModel.statsSummary.calibratedKeys)")
            }
            .padding(.horizontal, 10)

            Divider()

            // Learned Words List
            if filteredWords.isEmpty {
                VStack(spacing: 4) {
                    Text(
                        viewModel.language == .hebrew
                            ? "אין עדיין מילים שמורות במילון האישי"
                            : "No custom words learned yet"
                    )
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(Color(UIColor.secondaryLabel))

                    Text(
                        viewModel.language == .hebrew
                            ? "הקש על \"המילה\" + בשורת ההצעות או בטל תיקון כדי לשמור מילה"
                            : "Tap “word” + in the suggestion bar or undo a correction to learn it."
                    )
                    .font(.system(size: 11))
                    .foregroundColor(Color(UIColor.tertiaryLabel))
                    .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 16)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredWords) { entry in
                            HStack(spacing: 8) {
                                Text(entry.language.shortBadge)
                                    .font(.system(size: 10, weight: .bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                    .foregroundColor(.accentColor)

                                Text(entry.word)
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundColor(Color(UIColor.label))

                                Spacer()

                                Text("×\(entry.count)")
                                    .font(.system(size: 11))
                                    .foregroundColor(Color(UIColor.secondaryLabel))

                                Button {
                                    viewModel.deletePersonalWord(entry)
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.system(size: 13))
                                        .foregroundColor(.red)
                                        .padding(6)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color(UIColor.secondarySystemGroupedBackground))
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(UIColor.systemGray5))
    }

    private func statPill(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(value)
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(.accentColor)
            Text(label)
                .font(.system(size: 11))
                .foregroundColor(Color(UIColor.secondaryLabel))
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(UIColor.secondarySystemGroupedBackground))
        )
    }
}
