import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DICT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private final class DictionaryBundleToken {}

/// Lightweight, read-only SQLite3 frequency & SymSpell dictionary store.
/// Keeps RAM usage under ~2 MB so the iOS keyboard extension never hits Apple's memory cap.
public final class DictionaryStore {
    private var db: OpaquePointer?
    private let lock = NSLock()
    public let isLoaded: Bool

    public init(databaseURL: URL?) {
        guard let url = databaseURL, FileManager.default.fileExists(atPath: url.path) else {
            self.isLoaded = false
            return
        }

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        if sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let opened = handle {
            // Restrict SQLite page cache to ~1.5 MB and disable mmap to stay strictly within keyboard RAM limits
            sqlite3_exec(opened, "PRAGMA cache_size = -1500;", nil, nil, nil)
            sqlite3_exec(opened, "PRAGMA mmap_size = 0;", nil, nil, nil)
            sqlite3_exec(opened, "PRAGMA temp_store = MEMORY;", nil, nil, nil)
            self.db = opened
            self.isLoaded = true
        } else {
            if let handle { sqlite3_close(handle) }
            self.isLoaded = false
        }
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        lock.unlock()
    }

    /// Finds the bundled `dictionary.sqlite` whether running in the Keyboard Extension,
    /// the Host App (reading inside its embedded `.appex` plugin), or Unit Tests.
    public static func locateBundledDatabaseURL() -> URL? {
        if let direct = Bundle.main.url(forResource: "dictionary", withExtension: "sqlite") {
            return direct
        }
        if let plugIns = Bundle.main.builtInPlugInsURL {
            let appexDB = plugIns
                .appendingPathComponent("SmartKeyKeyboardExtension.appex", isDirectory: true)
                .appendingPathComponent("dictionary.sqlite")
            if FileManager.default.fileExists(atPath: appexDB.path) {
                return appexDB
            }
        }
        if let classBundle = Bundle(for: DictionaryBundleToken.self)
            .url(forResource: "dictionary", withExtension: "sqlite") {
            return classBundle
        }
        return nil
    }

    public func exactFrequency(word: String, language: KeyboardLanguage) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }

        let sql = "SELECT freq FROM words WHERE lang = ? AND word = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_DICT)

        if sqlite3_step(stmt) == SQLITE_ROW {
            return sqlite3_column_double(stmt, 0)
        }
        return nil
    }

    public func contains(word: String, language: KeyboardLanguage) -> Bool {
        exactFrequency(word: word, language: language) != nil
    }

    public func prefixCandidates(
        prefix: String,
        language: KeyboardLanguage,
        limit: Int = 12
    ) -> [DictionaryEntry] {
        guard !prefix.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        // UTF-8 B-tree index range scan that works identically for English and Hebrew
        let upperBound = prefix + "\u{10FFFF}"
        let sql = """
            SELECT word, freq FROM words
            WHERE lang = ? AND word >= ? AND word < ?
            ORDER BY freq DESC
            LIMIT ?;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        sqlite3_bind_text(stmt, 2, prefix, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_text(stmt, 3, upperBound, -1, SQLITE_TRANSIENT_DICT)
        sqlite3_bind_int(stmt, 4, Int32(limit))

        var entries: [DictionaryEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                let word = String(cString: cStr)
                let freq = sqlite3_column_double(stmt, 1)
                entries.append(DictionaryEntry(word: word, frequency: freq))
            }
        }
        return entries
    }

    public func fuzzyCandidates(
        hashes: Set<Int64>,
        language: KeyboardLanguage,
        targetLength: Int,
        maxLengthDiff: Int = 2,
        maxCandidates: Int = 60
    ) -> [DictionaryEntry] {
        guard !hashes.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let minLen = max(1, targetLength - maxLengthDiff)
        let maxLen = targetLength + maxLengthDiff
        let hashList = Array(hashes)
        let placeholders = Array(repeating: "?", count: hashList.count).joined(separator: ",")
        let sql = """
            SELECT DISTINCT w.word, w.freq
            FROM deletes d
            JOIN words w ON w.id = d.word_id
            WHERE d.lang = ? AND d.hash IN (\(placeholders))
              AND length(w.word) BETWEEN ? AND ?
            ORDER BY w.freq DESC
            LIMIT ?;
            """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        for (idx, h) in hashList.enumerated() {
            sqlite3_bind_int64(stmt, Int32(idx + 2), h)
        }
        let baseIdx = Int32(hashList.count + 2)
        sqlite3_bind_int(stmt, baseIdx, Int32(minLen))
        sqlite3_bind_int(stmt, baseIdx + 1, Int32(maxLen))
        sqlite3_bind_int(stmt, baseIdx + 2, Int32(maxCandidates))

        var results: [DictionaryEntry] = []
        results.reserveCapacity(min(maxCandidates, 64))
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 0) {
                let word = String(cString: cStr)
                let freq = sqlite3_column_double(stmt, 1)
                results.append(DictionaryEntry(word: word, frequency: freq))
            }
        }
        return results
    }

    public func wordCount(for language: KeyboardLanguage) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0 }

        let sql = "SELECT COUNT(*) FROM words WHERE lang = ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return 0
        }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return 0
    }
}
