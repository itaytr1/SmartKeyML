import Foundation

/// Deterministic 64-bit FNV-1a hasher and SymSpell delete generator.
/// Guaranteed bit-for-bit identical to `scripts/build_dictionaries.py`.
public enum SymSpellHasher {
    private static let fnvOffsetBasis: UInt64 = 0xcbf29ce484222325
    private static let fnvPrime: UInt64 = 0x100000001b3

    /// Signed 64-bit FNV-1a hash of UTF-8 bytes (matches SQLite INTEGER storage).
    public static func hash64(_ string: String) -> Int64 {
        var h = fnvOffsetBasis
        for byte in string.utf8 {
            h ^= UInt64(byte)
            h = h &* fnvPrime
        }
        return Int64(bitPattern: h)
    }

    /// Generates all delete variants of `word` at distance 1 (and optionally distance 2).
    /// Operates on Unicode scalars so Swift and Python produce identical index slices.
    public static func deleteVariants(of word: String, maxDistance: Int) -> Set<String> {
        let scalars = Array(word.unicodeScalars)
        let n = scalars.count
        var result = Set<String>()

        guard maxDistance >= 1, n > 1 else {
            return result
        }

        // Distance 1 deletes
        for i in 0..<n {
            var view = String.UnicodeScalarView()
            view.reserveCapacity(n - 1)
            for k in 0..<n where k != i {
                view.append(scalars[k])
            }
            result.insert(String(view))
        }

        // Distance 2 deletes (only for words of length >= 3)
        if maxDistance >= 2 && n > 2 {
            for i in 0..<(n - 1) {
                for j in (i + 1)..<n {
                    var view = String.UnicodeScalarView()
                    view.reserveCapacity(n - 2)
                    for k in 0..<n where k != i && k != j {
                        view.append(scalars[k])
                    }
                    result.insert(String(view))
                }
            }
        }

        return result
    }

    /// Generates all adjacent-character swaps (e.g. "teh" -> ["eth", "the"]).
    public static func adjacentTranspositions(of word: String) -> [String] {
        let scalars = Array(word.unicodeScalars)
        let n = scalars.count
        guard n >= 2 else { return [] }

        var swaps: [String] = []
        swaps.reserveCapacity(n - 1)
        for i in 0..<(n - 1) {
            if scalars[i] == scalars[i + 1] { continue }
            var copy = scalars
            copy.swapAt(i, i + 1)
            swaps.append(String(String.UnicodeScalarView(copy)))
        }
        return swaps
    }

    /// Primary lookup hashes (exact word + distance-1 deletes + adjacent transpositions).
    /// Guaranteed to retrieve all 1-edit substitutions, insertions, deletions, and transpositions
    /// without being crowded out by noisy 2-edit matches.
    public static func primaryQueryHashes(for normalizedWord: String) -> Set<Int64> {
        var hashes = Set<Int64>()
        hashes.insert(hash64(normalizedWord))

        for variant in deleteVariants(of: normalizedWord, maxDistance: 1) {
            hashes.insert(hash64(variant))
        }

        for transposed in adjacentTranspositions(of: normalizedWord) {
            hashes.insert(hash64(transposed))
        }

        return hashes
    }

    /// Secondary lookup hashes for 2-typo recovery on words of length >= 5
    /// (distance-2 deletes + distance-1 deletes of transpositions).
    public static func secondaryQueryHashes(for normalizedWord: String) -> Set<Int64> {
        let len = normalizedWord.unicodeScalars.count
        guard len >= 5 else { return [] }

        var hashes = Set<Int64>()
        for variant in deleteVariants(of: normalizedWord, maxDistance: 2) {
            hashes.insert(hash64(variant))
        }
        if len <= 10 {
            for transposed in adjacentTranspositions(of: normalizedWord) {
                for v in deleteVariants(of: transposed, maxDistance: 1) {
                    hashes.insert(hash64(v))
                }
            }
        }
        return hashes
    }

    /// Combined lookup hashes (used for compact personal dictionaries).
    public static func queryHashes(for normalizedWord: String, includeDistance2: Bool) -> Set<Int64> {
        var hashes = primaryQueryHashes(for: normalizedWord)
        if includeDistance2 {
            hashes.formUnion(secondaryQueryHashes(for: normalizedWord))
        }
        return hashes
    }
}
