import Foundation

public struct KeyCoordinate: Hashable, Codable, Sendable {
    /// Normalized horizontal center in [0, 1] across the keyboard width
    public let x: Double
    /// Normalized vertical center in [0, 1] across the 3 letter rows
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum KeyboardLayer: Equatable, Sendable {
    case letters
    case numbers
    case symbols
}

public struct KeyboardLayoutSpec {
    // MARK: - English QWERTY Letter Rows

    public static let englishRows: [[String]] = [
        ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"],
        ["a", "s", "d", "f", "g", "h", "j", "k", "l"],
        ["z", "x", "c", "v", "b", "n", "m"]
    ]

    // MARK: - Standard Israeli iPhone Hebrew Letter Rows (SI-1452 / Apple iOS)
    // Row 0 has 8 letters + Backspace on the far right (9 slots total).
    // Row 1 has 10 letters (including final kaf ך and final pe ף).
    // Row 2 has 9 letters (including final tzadi ץ).

    public static let hebrewRows: [[String]] = [
        ["ק", "ר", "א", "ט", "ו", "ן", "ם", "פ"],
        ["ש", "ד", "ג", "כ", "ע", "י", "ח", "ל", "ך", "ף"],
        ["ז", "ס", "ב", "ה", "נ", "מ", "צ", "ת", "ץ"]
    ]

    // MARK: - Numbers & Symbols Layers

    public static let numbersRowsEnglish: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""],
        [".", ",", "?", "!", "'"]
    ]

    public static let numbersRowsHebrew: [[String]] = [
        ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"],
        ["-", "/", ":", ";", "(", ")", "₪", "&", "@", "\""],
        [".", ",", "?", "!", "'"]
    ]

    public static let symbolsRows: [[String]] = [
        ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="],
        ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"],
        [".", ",", "?", "!", "'"]
    ]

    // MARK: - Normalized Spatial Geometry for Typo Proximity ML

    public static let englishKeyCoordinates: [Character: KeyCoordinate] = {
        var map: [Character: KeyCoordinate] = [:]
        let rowY: [Double] = [1.0 / 6.0, 3.0 / 6.0, 5.0 / 6.0]

        // Row 0: 10 keys across full width
        for (i, label) in englishRows[0].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 0.5) / 10.0, y: rowY[0])
            }
        }
        // Row 1: 9 keys centered (0.5 key inset on each side)
        for (i, label) in englishRows[1].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 1.0) / 10.0, y: rowY[1])
            }
        }
        // Row 2: 7 keys centered between Shift (1.5 cols) and Backspace (1.5 cols)
        for (i, label) in englishRows[2].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 2.0) / 10.0, y: rowY[2])
            }
        }
        return map
    }()

    public static let hebrewKeyCoordinates: [Character: KeyCoordinate] = {
        var map: [Character: KeyCoordinate] = [:]
        let rowY: [Double] = [1.0 / 6.0, 3.0 / 6.0, 5.0 / 6.0]

        // Row 0: 8 letters occupy columns 0..7 out of 9 slots (slot 8 is Backspace on the right)
        for (i, label) in hebrewRows[0].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 0.5) / 9.0, y: rowY[0])
            }
        }
        // Row 1: 10 letters across full width
        for (i, label) in hebrewRows[1].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 0.5) / 10.0, y: rowY[1])
            }
        }
        // Row 2: 9 letters centered across width
        for (i, label) in hebrewRows[2].enumerated() {
            if let ch = label.first {
                map[ch] = KeyCoordinate(x: (Double(i) + 0.5) / 9.0, y: rowY[2])
            }
        }
        return map
    }()

    public static func letterRows(for language: KeyboardLanguage) -> [[String]] {
        switch language {
        case .english: return englishRows
        case .hebrew: return hebrewRows
        }
    }

    public static func numberRows(for language: KeyboardLanguage) -> [[String]] {
        switch language {
        case .english: return numbersRowsEnglish
        case .hebrew: return numbersRowsHebrew
        }
    }

    public static func coordinates(for language: KeyboardLanguage) -> [Character: KeyCoordinate] {
        switch language {
        case .english: return englishKeyCoordinates
        case .hebrew: return hebrewKeyCoordinates
        }
    }

    /// Distance in key-width units (1.0 = adjacent horizontal key, ~1.05 = adjacent vertical row).
    public static func keyDistance(
        _ a: Character,
        _ b: Character,
        language: KeyboardLanguage
    ) -> Double {
        if a == b { return 0.0 }
        let coords = coordinates(for: language)
        guard let pa = coords[a], let pb = coords[b] else {
            return 2.5
        }
        // Horizontal scale: ~10 keys across width 1.0 -> * 10.0
        // Vertical scale: 3 rows across height 1.0 -> row pitch is 1/3; scaled by 3.15 (~1.05 per row)
        let dx = (pa.x - pb.x) * 10.0
        let dy = (pa.y - pb.y) * 3.15
        return hypot(dx, dy)
    }

    /// Distance from an observed normalized touch point to a key's (optionally offset-adjusted) center.
    public static func touchDistance(
        from point: KeyCoordinate,
        to target: KeyCoordinate
    ) -> Double {
        let dx = (point.x - target.x) * 10.0
        let dy = (point.y - target.y) * 3.15
        return hypot(dx, dy)
    }
}
