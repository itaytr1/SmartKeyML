import Foundation
import SQLite3

private let SQLITE_TRANSIENT_ML = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// On-device writable SQLite3 ML store living inside the keyboard extension's own private container.
/// Works 100% offline with `RequestsOpenAccess = false` and on Free Apple ID sideloaded builds.
///
/// Persists:
/// - Local personal dictionary (custom words, slang, names + SymSpell delete index for typo correction!)
/// - Personalized unigram, bigram, and trigram language model for online next-word & context scoring
/// - Per-key 2D adaptive thumb-offset ML statistics
/// - Unseen word counter (auto-promotes repeated custom words)
public final class PersonalMLStore {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private var touchStatsCache: [KeyboardLanguage: [Character: KeyTouchStats]] = [:]

    public init(databasePath: String) {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        if sqlite3_open_v2(databasePath, &handle, flags, nil) == SQLITE_OK, let opened = handle {
            self.db = opened
            sqlite3_exec(opened, "PRAGMA journal_mode = WAL;", nil, nil, nil)
            sqlite3_exec(opened, "PRAGMA synchronous = NORMAL;", nil, nil, nil)
            sqlite3_exec(opened, "PRAGMA cache_size = -1000;", nil, nil, nil)
            createSchemaIfNeeded(db: opened)
            loadTouchStatsCache(db: opened)
        } else {
            if let handle { sqlite3_close(handle) }
        }
    }

    public convenience init() {
        let fm = FileManager.default
        let baseDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = baseDir.appendingPathComponent("SmartKeyML", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("personal_ml.sqlite").path
        self.init(databasePath: dbPath)
    }

    deinit {
        lock.lock()
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
        lock.unlock()
    }

    private func createSchemaIfNeeded(db: OpaquePointer) {
        let schema = """
        CREATE TABLE IF NOT EXISTS personal_words (
            lang INTEGER NOT NULL,
            word TEXT NOT NULL,
            count INTEGER NOT NULL DEFAULT 1,
            explicit INTEGER NOT NULL DEFAULT 0,
            last_used REAL NOT NULL,
            PRIMARY KEY (lang, word)
        );
        CREATE INDEX IF NOT EXISTS idx_personal_words_lookup ON personal_words(lang, word);

        CREATE TABLE IF NOT EXISTS personal_deletes (
            lang INTEGER NOT NULL,
            hash INTEGER NOT NULL,
            word TEXT NOT NULL,
            PRIMARY KEY (lang, hash, word)
        );
        CREATE INDEX IF NOT EXISTS idx_personal_deletes_hash ON personal_deletes(lang, hash);

        CREATE TABLE IF NOT EXISTS unigrams (
            lang INTEGER NOT NULL,
            word TEXT NOT NULL,
            count REAL NOT NULL DEFAULT 1,
            last_used REAL NOT NULL,
            PRIMARY KEY (lang, word)
        );

        CREATE TABLE IF NOT EXISTS bigrams (
            lang INTEGER NOT NULL,
            prev1 TEXT NOT NULL,
            word TEXT NOT NULL,
            count REAL NOT NULL DEFAULT 1,
            last_used REAL NOT NULL,
            PRIMARY KEY (lang, prev1, word)
        );
        CREATE INDEX IF NOT EXISTS idx_bigrams_prev1 ON bigrams(lang, prev1, count DESC);

        CREATE TABLE IF NOT EXISTS trigrams (
            lang INTEGER NOT NULL,
            prev2 TEXT NOT NULL,
            prev1 TEXT NOT NULL,
            word TEXT NOT NULL,
            count REAL NOT NULL DEFAULT 1,
            last_used REAL NOT NULL,
            PRIMARY KEY (lang, prev2, prev1, word)
        );
        CREATE INDEX IF NOT EXISTS idx_trigrams_prev ON trigrams(lang, prev2, prev1, count DESC);

        CREATE TABLE IF NOT EXISTS touch_offsets (
            lang INTEGER NOT NULL,
            key_char TEXT NOT NULL,
            sample_count INTEGER NOT NULL,
            mean_dx REAL NOT NULL,
            mean_dy REAL NOT NULL,
            var_x REAL NOT NULL,
            var_y REAL NOT NULL,
            PRIMARY KEY (lang, key_char)
        );

        CREATE TABLE IF NOT EXISTS unseen_tracker (
            lang INTEGER NOT NULL,
            word TEXT NOT NULL,
            seen_count INTEGER NOT NULL DEFAULT 1,
            last_seen REAL NOT NULL,
            PRIMARY KEY (lang, word)
        );
        """
        sqlite3_exec(db, schema, nil, nil, nil)
    }

    // MARK: - Personal Dictionary (Custom Words)

    public func learnPersonalWord(
        _ rawWord: String,
        language: KeyboardLanguage,
        explicit: Bool
    ) {
        let word = TextLanguageUtil.normalizeWord(rawWord, language: language)
        guard word.count >= 2 else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let now = Date().timeIntervalSince1970
        let upsertSQL = """
            INSERT INTO personal_words (lang, word, count, explicit, last_used)
            VALUES (?, ?, 1, ?, ?)
            ON CONFLICT(lang, word) DO UPDATE SET
                count = count + 1,
                explicit = MAX(explicit, excluded.explicit),
                last_used = excluded.last_used;
            """
        if let stmt = prepare(db, upsertSQL) {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            sqlite3_bind_int(stmt, 3, explicit ? 1 : 0)
            sqlite3_bind_double(stmt, 4, now)
            sqlite3_step(stmt)
        }

        // Index exact hash + SymSpell distance-1 deletes so future typos of custom words also auto-correct!
        var hashes = Set<Int64>()
        hashes.insert(SymSpellHasher.hash64(word))
        for variant in SymSpellHasher.deleteVariants(of: word, maxDistance: 1) {
            hashes.insert(SymSpellHasher.hash64(variant))
        }

        let delSQL = "INSERT OR IGNORE INTO personal_deletes (lang, hash, word) VALUES (?, ?, ?);"
        if let stmt = prepare(db, delSQL) {
            defer { sqlite3_finalize(stmt) }
            for h in hashes {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_int64(stmt, 2, h)
                sqlite3_bind_text(stmt, 3, word, -1, SQLITE_TRANSIENT_ML)
                sqlite3_step(stmt)
            }
        }

        // Clear from unseen tracker now that it's promoted
        if let stmt = prepare(db, "DELETE FROM unseen_tracker WHERE lang = ? AND word = ?;") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            sqlite3_step(stmt)
        }
    }

    public func removePersonalWord(_ rawWord: String, language: KeyboardLanguage) {
        let word = TextLanguageUtil.normalizeWord(rawWord, language: language)
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        if let stmt = prepare(db, "DELETE FROM personal_words WHERE lang = ? AND word = ?;") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            sqlite3_step(stmt)
        }
        if let stmt = prepare(db, "DELETE FROM personal_deletes WHERE lang = ? AND word = ?;") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            sqlite3_step(stmt)
        }
    }

    public func isPersonalWord(_ word: String, language: KeyboardLanguage) -> Bool {
        personalWordCount(word, language: language) != nil
    }

    public func personalWordCount(_ word: String, language: KeyboardLanguage) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return nil }

        let sql = "SELECT count FROM personal_words WHERE lang = ? AND word = ? LIMIT 1;"
        guard let stmt = prepare(db, sql) else { return nil }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int64(stmt, 0))
        }
        return nil
    }

    public func listPersonalWords(language: KeyboardLanguage? = nil) -> [PersonalWordEntry] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let sql: String
        if language != nil {
            sql = """
                SELECT lang, word, count, explicit, last_used
                FROM personal_words
                WHERE lang = ?
                ORDER BY last_used DESC, count DESC
                LIMIT 500;
                """
        } else {
            sql = """
                SELECT lang, word, count, explicit, last_used
                FROM personal_words
                ORDER BY last_used DESC, count DESC
                LIMIT 500;
                """
        }

        guard let stmt = prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }

        if let language {
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        }

        var entries: [PersonalWordEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let langVal = Int(sqlite3_column_int(stmt, 0))
            guard let lang = KeyboardLanguage(rawValue: langVal),
                  let cStr = sqlite3_column_text(stmt, 1) else { continue }
            let word = String(cString: cStr)
            let count = Int(sqlite3_column_int64(stmt, 2))
            let explicit = sqlite3_column_int(stmt, 3) != 0
            let ts = sqlite3_column_double(stmt, 4)
            entries.append(PersonalWordEntry(
                word: word,
                language: lang,
                count: count,
                explicit: explicit,
                lastUsed: Date(timeIntervalSince1970: ts)
            ))
        }
        return entries
    }

    public func prefixPersonalCandidates(
        prefix: String,
        language: KeyboardLanguage,
        limit: Int = 8
    ) -> [PersonalWordEntry] {
        guard !prefix.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let upperBound = prefix + "\u{10FFFF}"
        let sql = """
            SELECT word, count, explicit, last_used
            FROM personal_words
            WHERE lang = ? AND word >= ? AND word < ?
            ORDER BY count DESC, last_used DESC
            LIMIT ?;
            """
        guard let stmt = prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        sqlite3_bind_text(stmt, 2, prefix, -1, SQLITE_TRANSIENT_ML)
        sqlite3_bind_text(stmt, 3, upperBound, -1, SQLITE_TRANSIENT_ML)
        sqlite3_bind_int(stmt, 4, Int32(limit))

        var out: [PersonalWordEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            out.append(PersonalWordEntry(
                word: String(cString: cStr),
                language: language,
                count: Int(sqlite3_column_int64(stmt, 1)),
                explicit: sqlite3_column_int(stmt, 2) != 0,
                lastUsed: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            ))
        }
        return out
    }

    public func fuzzyPersonalCandidates(
        hashes: Set<Int64>,
        language: KeyboardLanguage,
        limit: Int = 20
    ) -> [PersonalWordEntry] {
        guard !hashes.isEmpty else { return [] }
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        let list = Array(hashes)
        let placeholders = Array(repeating: "?", count: list.count).joined(separator: ",")
        let sql = """
            SELECT DISTINCT p.word, p.count, p.explicit, p.last_used
            FROM personal_deletes d
            JOIN personal_words p ON p.lang = d.lang AND p.word = d.word
            WHERE d.lang = ? AND d.hash IN (\(placeholders))
            ORDER BY p.count DESC, p.last_used DESC
            LIMIT ?;
            """
        guard let stmt = prepare(db, sql) else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
        for (i, h) in list.enumerated() {
            sqlite3_bind_int64(stmt, Int32(i + 2), h)
        }
        sqlite3_bind_int(stmt, Int32(list.count + 2), Int32(limit))

        var out: [PersonalWordEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let cStr = sqlite3_column_text(stmt, 0) else { continue }
            out.append(PersonalWordEntry(
                word: String(cString: cStr),
                language: language,
                count: Int(sqlite3_column_int64(stmt, 1)),
                explicit: sqlite3_column_int(stmt, 2) != 0,
                lastUsed: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            ))
        }
        return out
    }

    /// Tracks unknown words typed without correction; auto-learns into personal dictionary on 2nd use.
    @discardableResult
    public func observeUnseenWord(_ rawWord: String, language: KeyboardLanguage) -> Bool {
        let word = TextLanguageUtil.normalizeWord(rawWord, language: language)
        guard word.count >= 2 else { return false }

        var newCount = 1
        lock.lock()
        if let db {
            let now = Date().timeIntervalSince1970
            let upsert = """
                INSERT INTO unseen_tracker (lang, word, seen_count, last_seen)
                VALUES (?, ?, 1, ?)
                ON CONFLICT(lang, word) DO UPDATE SET
                    seen_count = seen_count + 1,
                    last_seen = excluded.last_seen;
                """
            if let stmt = prepare(db, upsert) {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_double(stmt, 3, now)
                sqlite3_step(stmt)
            }
            if let stmt = prepare(db, "SELECT seen_count FROM unseen_tracker WHERE lang = ? AND word = ?;") {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    newCount = Int(sqlite3_column_int(stmt, 0))
                }
            }
        }
        lock.unlock()

        if newCount >= 2 {
            learnPersonalWord(word, language: language, explicit: false)
            return true
        }
        return false
    }

    // MARK: - Online Personalized N-Gram Language Model

    public func recordWordUsage(
        word rawWord: String,
        previousWords: [String],
        language: KeyboardLanguage
    ) {
        let word = TextLanguageUtil.normalizeWord(rawWord, language: language)
        guard !word.isEmpty else { return }

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        let now = Date().timeIntervalSince1970

        // 1. Update personal unigram frequency
        let uniSQL = """
            INSERT INTO unigrams (lang, word, count, last_used)
            VALUES (?, ?, 1.0, ?)
            ON CONFLICT(lang, word) DO UPDATE SET
                count = count + 1.0,
                last_used = excluded.last_used;
            """
        if let stmt = prepare(db, uniSQL) {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            sqlite3_bind_double(stmt, 3, now)
            sqlite3_step(stmt)
        }

        // 2. Update bigram (prev1 -> word)
        if let prev1 = previousWords.last, !prev1.isEmpty {
            let biSQL = """
                INSERT INTO bigrams (lang, prev1, word, count, last_used)
                VALUES (?, ?, ?, 1.0, ?)
                ON CONFLICT(lang, prev1, word) DO UPDATE SET
                    count = count + 1.0,
                    last_used = excluded.last_used;
                """
            if let stmt = prepare(db, biSQL) {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, prev1, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_text(stmt, 3, word, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_double(stmt, 4, now)
                sqlite3_step(stmt)
            }

            // 3. Update trigram (prev2, prev1 -> word)
            if previousWords.count >= 2 {
                let prev2 = previousWords[previousWords.count - 2]
                if !prev2.isEmpty {
                    let triSQL = """
                        INSERT INTO trigrams (lang, prev2, prev1, word, count, last_used)
                        VALUES (?, ?, ?, ?, 1.0, ?)
                        ON CONFLICT(lang, prev2, prev1, word) DO UPDATE SET
                            count = count + 1.0,
                            last_used = excluded.last_used;
                        """
                    if let stmt = prepare(db, triSQL) {
                        defer { sqlite3_finalize(stmt) }
                        sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                        sqlite3_bind_text(stmt, 2, prev2, -1, SQLITE_TRANSIENT_ML)
                        sqlite3_bind_text(stmt, 3, prev1, -1, SQLITE_TRANSIENT_ML)
                        sqlite3_bind_text(stmt, 4, word, -1, SQLITE_TRANSIENT_ML)
                        sqlite3_bind_double(stmt, 5, now)
                        sqlite3_step(stmt)
                    }
                }
            }
        }
    }

    public func personalContextBoost(
        for word: String,
        previousWords: [String],
        language: KeyboardLanguage
    ) -> Double {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return 0.0 }

        var boost = 0.0

        // Unigram personal frequency boost
        if let stmt = prepare(db, "SELECT count FROM unigrams WHERE lang = ? AND word = ?;") {
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, word, -1, SQLITE_TRANSIENT_ML)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let c = sqlite3_column_double(stmt, 0)
                boost += min(1.4, log1p(c) * 0.45)
            }
        }

        // Bigram boost
        if let prev1 = previousWords.last, !prev1.isEmpty {
            if let stmt = prepare(db, "SELECT count FROM bigrams WHERE lang = ? AND prev1 = ? AND word = ?;") {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, prev1, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_text(stmt, 3, word, -1, SQLITE_TRANSIENT_ML)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    let c = sqlite3_column_double(stmt, 0)
                    boost += min(2.2, log1p(c) * 0.95)
                }
            }

            // Trigram boost (strongest contextual signal)
            if previousWords.count >= 2 {
                let prev2 = previousWords[previousWords.count - 2]
                if !prev2.isEmpty,
                   let stmt = prepare(db, "SELECT count FROM trigrams WHERE lang = ? AND prev2 = ? AND prev1 = ? AND word = ?;") {
                    defer { sqlite3_finalize(stmt) }
                    sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                    sqlite3_bind_text(stmt, 2, prev2, -1, SQLITE_TRANSIENT_ML)
                    sqlite3_bind_text(stmt, 3, prev1, -1, SQLITE_TRANSIENT_ML)
                    sqlite3_bind_text(stmt, 4, word, -1, SQLITE_TRANSIENT_ML)
                    if sqlite3_step(stmt) == SQLITE_ROW {
                        let c = sqlite3_column_double(stmt, 0)
                        boost += min(2.8, log1p(c) * 1.25)
                    }
                }
            }
        }

        return boost
    }

    public func nextWordPredictions(
        previousWords: [String],
        language: KeyboardLanguage,
        limit: Int = 3
    ) -> [(word: String, score: Double)] {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return [] }

        var scored: [String: Double] = [:]

        // 1. Trigram predictions
        if previousWords.count >= 2 {
            let prev2 = previousWords[previousWords.count - 2]
            let prev1 = previousWords[previousWords.count - 1]
            let sql = """
                SELECT word, count FROM trigrams
                WHERE lang = ? AND prev2 = ? AND prev1 = ?
                ORDER BY count DESC, last_used DESC
                LIMIT ?;
                """
            if let stmt = prepare(db, sql) {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, prev2, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_text(stmt, 3, prev1, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_int(stmt, 4, Int32(limit * 2))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 0) {
                        let w = String(cString: cStr)
                        let c = sqlite3_column_double(stmt, 1)
                        scored[w, default: 0] += 3.0 * log1p(c) + 2.0
                    }
                }
            }
        }

        // 2. Bigram predictions
        if let prev1 = previousWords.last, !prev1.isEmpty {
            let sql = """
                SELECT word, count FROM bigrams
                WHERE lang = ? AND prev1 = ?
                ORDER BY count DESC, last_used DESC
                LIMIT ?;
                """
            if let stmt = prepare(db, sql) {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
                sqlite3_bind_text(stmt, 2, prev1, -1, SQLITE_TRANSIENT_ML)
                sqlite3_bind_int(stmt, 3, Int32(limit * 2))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cStr = sqlite3_column_text(stmt, 0) {
                        let w = String(cString: cStr)
                        let c = sqlite3_column_double(stmt, 1)
                        scored[w, default: 0] += 1.6 * log1p(c) + 0.8
                    }
                }
            }
        }

        return scored
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { (word: $0.key, score: $0.value) }
    }

    // MARK: - Adaptive Per-Key 2D Thumb-Offset ML

    public func touchStats(for language: KeyboardLanguage) -> [Character: KeyTouchStats] {
        lock.lock()
        defer { lock.unlock() }
        return touchStatsCache[language] ?? [:]
    }

    public func recordTouchSamples(
        confirmedWord: String,
        touchPoints: [KeyCoordinate],
        language: KeyboardLanguage
    ) {
        let chars = Array(TextLanguageUtil.normalizeWord(confirmedWord, language: language))
        guard chars.count == touchPoints.count, !chars.isEmpty else { return }

        let baseCoords = KeyboardLayoutSpec.coordinates(for: language)

        lock.lock()
        defer { lock.unlock() }
        guard let db else { return }

        var langCache = touchStatsCache[language] ?? [:]

        let upsertSQL = """
            INSERT INTO touch_offsets (lang, key_char, sample_count, mean_dx, mean_dy, var_x, var_y)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(lang, key_char) DO UPDATE SET
                sample_count = excluded.sample_count,
                mean_dx = excluded.mean_dx,
                mean_dy = excluded.mean_dy,
                var_x = excluded.var_x,
                var_y = excluded.var_y;
            """

        guard let stmt = prepare(db, upsertSQL) else { return }
        defer { sqlite3_finalize(stmt) }

        for (ch, touch) in zip(chars, touchPoints) {
            guard let base = baseCoords[ch] else { continue }
            let dx = touch.x - base.x
            let dy = touch.y - base.y
            // Ignore wild outliers (> 1.4 key widths away)
            if hypot(dx * 10.0, dy * 3.15) > 1.4 { continue }

            var stats = langCache[ch] ?? KeyTouchStats()
            stats.observe(dx: dx, dy: dy)
            langCache[ch] = stats

            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
            sqlite3_bind_int(stmt, 1, Int32(language.rawValue))
            sqlite3_bind_text(stmt, 2, String(ch), -1, SQLITE_TRANSIENT_ML)
            sqlite3_bind_int(stmt, 3, Int32(stats.sampleCount))
            sqlite3_bind_double(stmt, 4, stats.meanDX)
            sqlite3_bind_double(stmt, 5, stats.meanDY)
            sqlite3_bind_double(stmt, 6, stats.varX)
            sqlite3_bind_double(stmt, 7, stats.varY)
            sqlite3_step(stmt)
        }

        touchStatsCache[language] = langCache
    }

    private func loadTouchStatsCache(db: OpaquePointer) {
        let sql = "SELECT lang, key_char, sample_count, mean_dx, mean_dy, var_x, var_y FROM touch_offsets;"
        guard let stmt = prepare(db, sql) else { return }
        defer { sqlite3_finalize(stmt) }

        while sqlite3_step(stmt) == SQLITE_ROW {
            let langVal = Int(sqlite3_column_int(stmt, 0))
            guard let lang = KeyboardLanguage(rawValue: langVal),
                  let cStr = sqlite3_column_text(stmt, 1),
                  let ch = String(cString: cStr).first else { continue }

            let stats = KeyTouchStats(
                sampleCount: Int(sqlite3_column_int(stmt, 2)),
                meanDX: sqlite3_column_double(stmt, 3),
                meanDY: sqlite3_column_double(stmt, 4),
                varX: sqlite3_column_double(stmt, 5),
                varY: sqlite3_column_double(stmt, 6)
            )
            var dict = touchStatsCache[lang] ?? [:]
            dict[ch] = stats
            touchStatsCache[lang] = dict
        }
    }

    public func learnedStatsSummary() -> (personalWords: Int, bigrams: Int, calibratedKeys: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard let db else { return (0, 0, 0) }

        func count(_ table: String) -> Int {
            guard let stmt = prepare(db, "SELECT COUNT(*) FROM \(table);") else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }

        return (count("personal_words"), count("bigrams"), count("touch_offsets"))
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            return stmt
        }
        return nil
    }
}
