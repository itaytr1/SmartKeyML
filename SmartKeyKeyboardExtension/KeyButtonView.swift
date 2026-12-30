import SwiftUI
import UIKit

/// Responsive key button that captures the exact normalized (x, y) touch coordinate
/// inside the keyboard grid for adaptive thumb-offset ML learning.
public struct KeyButtonView: View {
    public let label: String
    public let gridSize: CGSize
    public let isSpecial: Bool
    public let isHighlighted: Bool
    public let onTap: (KeyCoordinate?) -> Void

    @State private var isPressed: Bool = false

    public init(
        label: String,
        gridSize: CGSize,
        isSpecial: Bool = false,
        isHighlighted: Bool = false,
        onTap: @escaping (KeyCoordinate?) -> Void
    ) {
        self.label = label
        self.gridSize = gridSize
        self.isSpecial = isSpecial
        self.isHighlighted = isHighlighted
        self.onTap = onTap
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(backgroundColor)
                .shadow(color: Color.black.opacity(0.28), radius: 0, x: 0, y: 1)

            Text(label)
                .font(.system(size: fontSize, weight: isSpecial ? .medium : .regular))
                .foregroundColor(foregroundColor)
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .named("KeyboardGrid"))
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                    }
                }
                .onEnded { value in
                    isPressed = false
                    var normalized: KeyCoordinate?
                    if gridSize.width > 1 && gridSize.height > 1 {
                        let nx = max(0, min(1, Double(value.location.x / gridSize.width)))
                        let ny = max(0, min(1, Double(value.location.y / gridSize.height)))
                        normalized = KeyCoordinate(x: nx, y: ny)
                    }
                    onTap(normalized)
                }
        )
    }

    private var fontSize: CGFloat {
        if isSpecial { return 15 }
        return label.count > 1 ? 15 : 22
    }

    private var backgroundColor: Color {
        if isPressed {
            return Color(UIColor.systemGray3)
        }
        if isHighlighted {
            return Color.accentColor
        }
        if isSpecial {
            return Color(UIColor.systemGray4)
        }
        return Color(UIColor.secondarySystemGroupedBackground)
    }

    private var foregroundColor: Color {
        if isHighlighted {
            return .white
        }
        return Color(UIColor.label)
    }
}

/// System-icon key button (Shift, Globe, Return) with instant tap response.
public struct IconKeyButtonView: View {
    public let systemName: String
    public let isActive: Bool
    public let isPrimary: Bool
    public let onTap: () -> Void

    @State private var isPressed: Bool = false

    public init(
        systemName: String,
        isActive: Bool = false,
        isPrimary: Bool = false,
        onTap: @escaping () -> Void
    ) {
        self.systemName = systemName
        self.isActive = isActive
        self.isPrimary = isPrimary
        self.onTap = onTap
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(backgroundColor)
                .shadow(color: Color.black.opacity(0.28), radius: 0, x: 0, y: 1)

            Image(systemName: systemName)
                .font(.system(size: 17, weight: .medium))
                .foregroundColor(foregroundColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed { isPressed = true }
                }
                .onEnded { _ in
                    isPressed = false
                    onTap()
                }
        )
    }

    private var backgroundColor: Color {
        if isPressed {
            return Color(UIColor.systemGray2)
        }
        if isPrimary {
            return Color.accentColor
        }
        if isActive {
            return Color(UIColor.secondarySystemGroupedBackground)
        }
        return Color(UIColor.systemGray4)
    }

    private var foregroundColor: Color {
        if isPrimary { return .white }
        return Color(UIColor.label)
    }
}

/// Backspace key with instant single delete AND smooth press-and-hold auto-repeat deletion.
public struct BackspaceKeyView: View {
    public let onDelete: (Bool) -> Void

    @State private var isPressed: Bool = false
    @State private var holdTimer: Timer?
    @State private var repeatTimer: Timer?

    public init(onDelete: @escaping (Bool) -> Void) {
        self.onDelete = onDelete
    }

    public var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                .fill(isPressed ? Color(UIColor.systemGray2) : Color(UIColor.systemGray4))
                .shadow(color: Color.black.opacity(0.28), radius: 0, x: 0, y: 1)

            Image(systemName: "delete.left")
                .font(.system(size: 18, weight: .medium))
                .foregroundColor(Color(UIColor.label))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .scaleEffect(isPressed ? 0.96 : 1.0)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed {
                        isPressed = true
                        onDelete(false)
                        startRepeatTimers()
                    }
                }
                .onEnded { _ in
                    isPressed = false
                    stopRepeatTimers()
                }
        )
        .onDisappear {
            stopRepeatTimers()
        }
    }

    private func startRepeatTimers() {
        stopRepeatTimers()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.36, repeats: false) { _ in
            repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.07, repeats: true) { _ in
                onDelete(true)
            }
        }
    }

    private func stopRepeatTimers() {
        holdTimer?.invalidate()
        holdTimer = nil
        repeatTimer?.invalidate()
        repeatTimer = nil
    }
}
