import SwiftUI
import UIKit

/// Root SwiftUI view rendered inside `KeyboardViewController`.
/// Exact standard iPhone portrait/landscape proportions: 42pt suggestion bar + 216pt key area.
public struct KeyboardRootView: View {
    @ObservedObject public var viewModel: KeyboardViewModel

    private let keyHeight: CGFloat = 43
    private let rowSpacing: CGFloat = 10
    private let keySpacing: CGFloat = 5

    public init(viewModel: KeyboardViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            SuggestionBarView(viewModel: viewModel)

            if viewModel.showDictionaryDrawer {
                PersonalDictionaryDrawerView(viewModel: viewModel)
                    .frame(height: 218)
            } else {
                VStack(spacing: rowSpacing) {
                    // Top 3 character rows wrapped in a named coordinate space for adaptive touch ML
                    GeometryReader { geo in
                        VStack(spacing: rowSpacing) {
                            switch viewModel.layer {
                            case .letters:
                                if viewModel.language == .english {
                                    englishLetterRows(gridSize: geo.size)
                                } else {
                                    hebrewLetterRows(gridSize: geo.size)
                                }
                            case .numbers:
                                numberOrSymbolRows(
                                    rows: KeyboardLayoutSpec.numberRows(for: viewModel.language),
                                    toggleLabel: "#+=",
                                    gridSize: geo.size
                                )
                            case .symbols:
                                numberOrSymbolRows(
                                    rows: KeyboardLayoutSpec.symbolsRows,
                                    toggleLabel: "123",
                                    gridSize: geo.size
                                )
                            }
                        }
                        .coordinateSpace(name: "KeyboardGrid")
                    }
                    .frame(height: keyHeight * 3 + rowSpacing * 2)

                    bottomUtilityRow
                        .frame(height: keyHeight)
                }
                .padding(.horizontal, 4)
                .padding(.top, 6)
                .padding(.bottom, 8)
                .frame(height: 218)
                .background(Color(UIColor.systemGray5))
            }
        }
        .frame(height: 260)
        .background(Color(UIColor.systemGray5))
    }

    // MARK: - English QWERTY Letter Rows

    @ViewBuilder
    private func englishLetterRows(gridSize: CGSize) -> some View {
        let rows = KeyboardLayoutSpec.englishRows
        let isUpper = viewModel.shiftState != .off

        // Row 0: 10 keys
        HStack(spacing: keySpacing) {
            ForEach(rows[0], id: \.self) { key in
                KeyButtonView(
                    label: isUpper ? key.uppercased() : key,
                    gridSize: gridSize
                ) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }
        }
        .frame(height: keyHeight)

        // Row 1: 9 keys centered with half-key horizontal inset
        HStack(spacing: keySpacing) {
            ForEach(rows[1], id: \.self) { key in
                KeyButtonView(
                    label: isUpper ? key.uppercased() : key,
                    gridSize: gridSize
                ) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: keyHeight)

        // Row 2: Shift + 7 keys + Backspace
        HStack(spacing: keySpacing) {
            IconKeyButtonView(
                systemName: shiftIconName,
                isActive: viewModel.shiftState != .off
            ) {
                viewModel.handleShiftTap()
            }
            .frame(width: 44)

            ForEach(rows[2], id: \.self) { key in
                KeyButtonView(
                    label: isUpper ? key.uppercased() : key,
                    gridSize: gridSize
                ) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }

            BackspaceKeyView { isRepeat in
                viewModel.handleBackspaceTap(isRepeat: isRepeat)
            }
            .frame(width: 44)
        }
        .frame(height: keyHeight)
    }

    // MARK: - Israeli iPhone Hebrew Letter Rows (SI-1452 / Apple iOS)

    @ViewBuilder
    private func hebrewLetterRows(gridSize: CGSize) -> some View {
        let rows = KeyboardLayoutSpec.hebrewRows

        // Row 0: 8 Hebrew letters (ק ר א ט ו ן ם פ) + Backspace on the far right
        HStack(spacing: keySpacing) {
            ForEach(rows[0], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }
            BackspaceKeyView { isRepeat in
                viewModel.handleBackspaceTap(isRepeat: isRepeat)
            }
            .frame(width: 42)
        }
        .frame(height: keyHeight)

        // Row 1: 10 Hebrew letters (ש ד ג כ ע י ח ל ך ף)
        HStack(spacing: keySpacing) {
            ForEach(rows[1], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }
        }
        .frame(height: keyHeight)

        // Row 2: 9 Hebrew letters (ז ס ב ה נ מ צ ת ץ)
        HStack(spacing: keySpacing) {
            ForEach(rows[2], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { touch in
                    viewModel.handleCharacterTap(key, normalizedTouch: touch)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: keyHeight)
    }

    // MARK: - Numbers & Symbols Layers

    @ViewBuilder
    private func numberOrSymbolRows(
        rows: [[String]],
        toggleLabel: String,
        gridSize: CGSize
    ) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(rows[0], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { _ in
                    viewModel.handleCharacterTap(key, normalizedTouch: nil)
                }
            }
        }
        .frame(height: keyHeight)

        HStack(spacing: keySpacing) {
            ForEach(rows[1], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { _ in
                    viewModel.handleCharacterTap(key, normalizedTouch: nil)
                }
            }
        }
        .frame(height: keyHeight)

        HStack(spacing: keySpacing) {
            KeyButtonView(label: toggleLabel, gridSize: gridSize, isSpecial: true) { _ in
                viewModel.toggleSymbolLayer()
            }
            .frame(width: 48)

            ForEach(rows[2], id: \.self) { key in
                KeyButtonView(label: key, gridSize: gridSize) { _ in
                    viewModel.handleCharacterTap(key, normalizedTouch: nil)
                }
            }

            BackspaceKeyView { isRepeat in
                viewModel.handleBackspaceTap(isRepeat: isRepeat)
            }
            .frame(width: 48)
        }
        .frame(height: keyHeight)
    }

    // MARK: - Bottom Utility Row

    private var bottomUtilityRow: some View {
        HStack(spacing: keySpacing) {
            KeyButtonView(
                label: viewModel.layer == .letters ? "123" : (viewModel.language == .hebrew ? "אבג" : "ABC"),
                gridSize: .zero,
                isSpecial: true
            ) { _ in
                viewModel.toggleNumberLayer()
            }
            .frame(width: 46)

            // Instant 1-tap EN <-> עב bilingual switcher
            KeyButtonView(
                label: viewModel.language.toggled.shortBadge,
                gridSize: .zero,
                isSpecial: true
            ) { _ in
                viewModel.toggleLanguage()
            }
            .frame(width: 40)

            // System Globe key to switch to Emoji / other installed iOS keyboards
            if viewModel.needsInputModeSwitchKey {
                IconKeyButtonView(systemName: "globe") {
                    viewModel.onNextKeyboard?()
                }
                .frame(width: 38)
            }

            // Spacebar
            KeyButtonView(
                label: viewModel.language.spacebarTitle,
                gridSize: .zero,
                isSpecial: false
            ) { _ in
                viewModel.handleSpaceTap()
            }

            // Return / Action key
            KeyButtonView(
                label: viewModel.returnKeyTitle,
                gridSize: .zero,
                isSpecial: true,
                isHighlighted: true
            ) { _ in
                viewModel.handleReturnTap()
            }
            .frame(width: 78)
        }
    }

    private var shiftIconName: String {
        switch viewModel.shiftState {
        case .off: return "shift"
        case .shifted: return "shift.fill"
        case .capsLock: return "capslock.fill"
        }
    }
}
