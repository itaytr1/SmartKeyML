import SwiftUI
import UIKit

/// Top 42pt predictive suggestion strip displaying:
/// - In-keyboard Personal Dictionary & settings toggle button
/// - Tap-to-keep `"typed" +` pill for unknown words
/// - High-confidence highlighted auto-correct target vs. medium/low passive suggestions
/// - One-tap Undo pill right after an auto-correction
public struct SuggestionBarView: View {
    @ObservedObject public var viewModel: KeyboardViewModel

    public init(viewModel: KeyboardViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        HStack(spacing: 4) {
            // In-keyboard Personal Dictionary & Settings toggle
            Button {
                viewModel.toggleDictionaryDrawer()
            } label: {
                Image(systemName: viewModel.showDictionaryDrawer ? "xmark.circle.fill" : "book.closed.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(viewModel.showDictionaryDrawer ? .accentColor : Color(UIColor.secondaryLabel))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Divider()
                .frame(height: 22)

            if let toast = viewModel.toastMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(.green)
                    Text(toast)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundColor(Color(UIColor.label))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            } else if let applied = viewModel.lastAutoCorrection {
                HStack(spacing: 6) {
                    Button {
                        viewModel.undoLastAutoCorrection(applied)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 12, weight: .bold))
                            Text(
                                viewModel.language == .hebrew
                                    ? "שמור \"\(applied.originalWord)\""
                                    : "Keep \"\(applied.originalWord)\""
                            )
                            .font(.system(size: 14, weight: .semibold))
                            .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(Color.orange.opacity(0.18))
                        )
                        .foregroundColor(.orange)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    // Show top 2 next-word ML predictions beside Undo pill
                    ForEach(viewModel.suggestionResult.suggestions.prefix(2)) { item in
                        suggestionButton(item, compact: true)
                    }
                }
                .frame(maxWidth: .infinity)
            } else {
                let items = Array(viewModel.suggestionResult.suggestions.prefix(3))
                if items.isEmpty {
                    Text(viewModel.language == .hebrew ? "SmartKey ML • עברית" : "SmartKey ML • English")
                        .font(.system(size: 13))
                        .foregroundColor(Color(UIColor.tertiaryLabel))
                        .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 0) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            if index > 0 {
                                Divider()
                                    .frame(height: 20)
                            }
                            suggestionButton(item, compact: false)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 42)
        .background(Color(UIColor.systemGray5))
    }

    @ViewBuilder
    private func suggestionButton(_ item: SuggestionItem, compact: Bool) -> some View {
        let isHighAutoTarget = (item.confidence == .high && viewModel.autoCorrectEnabled && item.kind != .keepOriginal)
        let isKeep = (item.kind == .keepOriginal)

        Button {
            viewModel.handleSuggestionTap(item)
        } label: {
            HStack(spacing: 3) {
                if isKeep {
                    Text("“\(item.text)”")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundColor(Color(UIColor.label))
                        .lineLimit(1)
                    Image(systemName: "plus.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.accentColor)
                } else {
                    if item.isFromPersonalDictionary {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10))
                            .foregroundColor(.accentColor)
                    }
                    Text(item.text)
                        .font(.system(size: compact ? 14 : 15, weight: isHighAutoTarget ? .semibold : .regular))
                        .foregroundColor(isHighAutoTarget ? .accentColor : Color(UIColor.label))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .padding(.horizontal, compact ? 8 : 6)
            .padding(.vertical, 6)
            .frame(maxWidth: compact ? nil : .infinity, maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHighAutoTarget ? Color.accentColor.opacity(0.14) : Color.clear)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 2)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
