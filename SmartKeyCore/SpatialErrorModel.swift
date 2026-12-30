import Foundation

/// Keyboard-aware spatial Damerau–Levenshtein error model with online adaptive thumb-offset support.
public enum SpatialErrorModel {

    /// Computes keyboard-weighted Damerau–Levenshtein distance between `typed` and `candidate`.
    /// Lower cost = more plausible physical typing mistake on the active language keyboard.
    ///
    /// Typical reference costs:
    /// - Exact match: `0.0`
    /// - Hebrew non-final/final slip at word end (`שלומ` -> `שלום`): `~0.12`
    /// - Accidental double tap (`helllo` -> `hello`): `~0.28`
    /// - Missed duplicate letter (`helo` -> `hello`): `~0.30`
    /// - Adjacent transposition (`teh` -> `the`): `~0.36`
    /// - Direct neighboring key slip (`hwllo` -> `hello`, `תודב` -> `תודה`): `~0.35 - 0.42`
    /// - Diagonal neighbor slip: `~0.45 - 0.58`
    /// - Missing/extra unrelated letter: `~0.68 - 0.80`
    /// - Distant key substitution: `~1.05 - 1.55`
    public static func weightedDistance(
        typed: String,
        candidate: String,
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage,
        touchStats: [Character: KeyTouchStats]
    ) -> Double {
        let a = Array(typed)
        let b = Array(candidate)
        let m = a.count
        let n = b.count

        if m == 0 { return Double(n) * 0.75 }
        if n == 0 { return Double(m) * 0.75 }
        if a == b { return 0.0 }

        // Fast pruning for wildly different lengths
        if abs(m - n) > 3 {
            return Double(abs(m - n)) * 0.95 + 1.5
        }

        let hasAlignedTouches = (touchPoints.count == m)
        let baseCoords = KeyboardLayoutSpec.coordinates(for: language)

        var dp = Array(repeating: Array(repeating: 0.0, count: n + 1), count: m + 1)

        for i in 1...m {
            dp[i][0] = dp[i - 1][0] + insertionCost(
                typed: a,
                index: i - 1,
                language: language
            )
        }
        for j in 1...n {
            dp[0][j] = dp[0][j - 1] + deletionCost(
                candidate: b,
                index: j - 1
            )
        }

        for i in 1...m {
            for j in 1...n {
                let tc = a[i - 1]
                let cc = b[j - 1]

                let sub = substitutionCost(
                    typedChar: tc,
                    candidateChar: cc,
                    typedIndex: i - 1,
                    candidateIndex: j - 1,
                    candidateLength: n,
                    touchPoint: hasAlignedTouches ? touchPoints[i - 1] : nil,
                    language: language,
                    baseCoords: baseCoords,
                    touchStats: touchStats
                )

                let ins = insertionCost(typed: a, index: i - 1, language: language)
                let del = deletionCost(candidate: b, index: j - 1)

                var best = min(
                    dp[i - 1][j - 1] + sub,
                    min(dp[i - 1][j] + ins, dp[i][j - 1] + del)
                )

                // Adjacent transposition (Damerau–Levenshtein)
                if i >= 2 && j >= 2 && a[i - 1] == b[j - 2] && a[i - 2] == b[j - 1] && a[i - 1] != a[i - 2] {
                    let dist = KeyboardLayoutSpec.keyDistance(a[i - 1], a[i - 2], language: language)
                    let transposeCost = dist <= 2.2 ? 0.34 : 0.40
                    best = min(best, dp[i - 2][j - 2] + transposeCost)
                }

                dp[i][j] = best
            }
        }

        return dp[m][n]
    }

    private static func substitutionCost(
        typedChar: Character,
        candidateChar: Character,
        typedIndex: Int,
        candidateIndex: Int,
        candidateLength: Int,
        touchPoint: KeyCoordinate?,
        language: KeyboardLanguage,
        baseCoords: [Character: KeyCoordinate],
        touchStats: [Character: KeyTouchStats]
    ) -> Double {
        if typedChar == candidateChar {
            return 0.0
        }

        // Hebrew non-final vs final letter mistake (e.g. מ instead of ם at end of שלום)
        if language == .hebrew && TextLanguageUtil.isHebrewFinalPair(typedChar, candidateChar) {
            if candidateIndex == candidateLength - 1 {
                return 0.12
            }
            return 0.28
        }

        // Apostrophe omission/confusion in English contractions
        if language == .english && (typedChar == "'" || candidateChar == "'") {
            return 0.22
        }

        let keyDist = KeyboardLayoutSpec.keyDistance(typedChar, candidateChar, language: language)
        var effectiveDist = keyDist

        // Incorporate actual touch coordinate + learned per-key thumb offset when available
        if let touch = touchPoint, let baseTarget = baseCoords[candidateChar] {
            let stats = touchStats[candidateChar]
            let adjustedTarget = KeyCoordinate(
                x: baseTarget.x + (stats?.meanDX ?? 0.0),
                y: baseTarget.y + (stats?.meanDY ?? 0.0)
            )
            let observedDist = KeyboardLayoutSpec.touchDistance(from: touch, to: adjustedTarget)
            // If the user's thumb physically landed closer to the candidate key than key-center geometry predicts
            effectiveDist = min(keyDist, observedDist * 0.90)
        }

        var cost: Double
        if effectiveDist <= 1.08 {
            // Direct horizontal or vertical neighbor
            cost = 0.22 + 0.16 * effectiveDist
        } else if effectiveDist <= 1.55 {
            // Diagonal neighbor
            cost = 0.40 + 0.30 * (effectiveDist - 1.08)
        } else {
            // Distant key
            cost = min(1.55, 0.54 + 0.45 * (effectiveDist - 1.55))
        }

        // First-character typos are slightly rarer unless the keys are direct neighbors
        if typedIndex == 0 && effectiveDist > 1.25 {
            cost += 0.12
        }

        return cost
    }

    /// Cost of an extra character present in `typed` (user accidentally hit an extra key).
    private static func insertionCost(
        typed: [Character],
        index: Int,
        language: KeyboardLanguage
    ) -> Double {
        let ch = typed[index]
        // Accidental double tap ("helllo", "שלוום")
        if (index > 0 && typed[index - 1] == ch) || (index + 1 < typed.count && typed[index + 1] == ch) {
            return 0.28
        }
        // Fat-finger brush against a direct neighbor key while typing adjacent letter
        if index > 0 && KeyboardLayoutSpec.keyDistance(typed[index - 1], ch, language: language) <= 1.15 {
            return 0.56
        }
        if index + 1 < typed.count && KeyboardLayoutSpec.keyDistance(typed[index + 1], ch, language: language) <= 1.15 {
            return 0.56
        }
        return 0.78
    }

    /// Cost of a missing character in `typed` (user skipped a letter in `candidate`).
    private static func deletionCost(
        candidate: [Character],
        index: Int
    ) -> Double {
        let ch = candidate[index]
        // Skipped one letter of a double-letter pair ("helo" -> "hello", "accomodate" -> "accommodate")
        if (index > 0 && candidate[index - 1] == ch) || (index + 1 < candidate.count && candidate[index + 1] == ch) {
            return 0.30
        }
        // Skipped apostrophe in English ("dont" -> "don't")
        if ch == "'" {
            return 0.18
        }
        return 0.66
    }
}
