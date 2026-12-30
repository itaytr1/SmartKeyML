#!/usr/bin/env python3
"""
Comprehensive local end-to-end test suite for SmartKeyML on Windows.
Mirrors every test in `SmartKeyCoreTests/SmartKeyEngineTests.swift` plus
multi-sentence bilingual typing, undo-to-learn, custom-word fuzzy recovery,
n-gram next-word ML, adaptive 2D thumb-offset learning, and latency benchmarks
against the real compiled `Resources/dictionary.sqlite` and `personal_ml.sqlite` schemas.
"""

from __future__ import annotations

import math
import sqlite3
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from build_dictionaries import LANG_EN, LANG_HE, delete_variants, fnv1a_int64
from verify_ml_logic import (
    COORDS,
    key_distance,
    primary_hashes,
    secondary_hashes,
    spatial_distance,
)

EN_AUTO_CONTRACTIONS = {
    "dont": "don't",
    "cant": "can't",
    "wont": "won't",
    "didnt": "didn't",
    "doesnt": "doesn't",
    "im": "I'm",
    "ive": "I've",
    "youre": "you're",
    "thats": "that's",
}


def apply_case(typed: str, replacement: str, lang: int) -> str:
    if lang != LANG_EN or not typed or not replacement:
        return replacement
    low = replacement.lower()
    if low == "i" or low.startswith("i'"):
        return "I" + low[1:]
    letters = [c for c in typed if c.isalpha()]
    if len(letters) >= 2 and all(c.isupper() for c in letters):
        return replacement.upper()
    if typed[0].isupper():
        return replacement[0].upper() + replacement[1:]
    return replacement


@dataclass
class KeyTouchStats:
    sample_count: int = 0
    mean_dx: float = 0.0
    mean_dy: float = 0.0
    var_x: float = 0.0004
    var_y: float = 0.0012

    def observe(self, dx: float, dy: float) -> None:
        dx = max(-0.045, min(0.045, dx))
        dy = max(-0.10, min(0.10, dy))
        self.sample_count += 1
        alpha = max(0.05, 1.0 / min(self.sample_count, 20))
        prev_dx, prev_dy = self.mean_dx, self.mean_dy
        self.mean_dx += alpha * (dx - self.mean_dx)
        self.mean_dy += alpha * (dy - self.mean_dy)
        self.var_x = max(0.0001, (1.0 - alpha) * self.var_x + alpha * (dx - prev_dx) ** 2)
        self.var_y = max(0.0002, (1.0 - alpha) * self.var_y + alpha * (dy - prev_dy) ** 2)


class LocalSmartKeySimulator:
    """Faithful local mirror of SmartKeyCore (DictionaryStore + PersonalMLStore + SmartKeyEngine)."""

    def __init__(self, dict_db_path: Path, personal_db_path: str = ":memory:") -> None:
        self.dict_conn = sqlite3.connect(str(dict_db_path))
        self.ml_conn = sqlite3.connect(personal_db_path)
        self.touch_stats: Dict[int, Dict[str, KeyTouchStats]] = {LANG_EN: {}, LANG_HE: {}}
        self._init_personal_schema()

    def _init_personal_schema(self) -> None:
        self.ml_conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS personal_words (
                lang INTEGER NOT NULL,
                word TEXT NOT NULL,
                count INTEGER NOT NULL DEFAULT 1,
                explicit INTEGER NOT NULL DEFAULT 0,
                last_used REAL NOT NULL,
                PRIMARY KEY (lang, word)
            );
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
            CREATE TABLE IF NOT EXISTS trigrams (
                lang INTEGER NOT NULL,
                prev2 TEXT NOT NULL,
                prev1 TEXT NOT NULL,
                word TEXT NOT NULL,
                count REAL NOT NULL DEFAULT 1,
                last_used REAL NOT NULL,
                PRIMARY KEY (lang, prev2, prev1, word)
            );
            CREATE TABLE IF NOT EXISTS unseen_tracker (
                lang INTEGER NOT NULL,
                word TEXT NOT NULL,
                seen_count INTEGER NOT NULL DEFAULT 1,
                last_seen REAL NOT NULL,
                PRIMARY KEY (lang, word)
            );
            """
        )

    def normalize(self, word: str, lang: int) -> str:
        w = word.strip()
        if lang == LANG_EN:
            return w.replace("’", "'").lower()
        return w.replace("׳", "'").replace("״", '"')

    def learn_personal_word(self, raw_word: str, lang: int, explicit: bool = True) -> None:
        w = self.normalize(raw_word, lang)
        if len(w) < 2:
            return
        now = time.time()
        self.ml_conn.execute(
            """
            INSERT INTO personal_words (lang, word, count, explicit, last_used)
            VALUES (?, ?, 1, ?, ?)
            ON CONFLICT(lang, word) DO UPDATE SET
                count = count + 1,
                explicit = MAX(explicit, excluded.explicit),
                last_used = excluded.last_used;
            """,
            (lang, w, 1 if explicit else 0, now),
        )
        hashes = {fnv1a_int64(w)} | {fnv1a_int64(v) for v in delete_variants(w, 1)}
        self.ml_conn.executemany(
            "INSERT OR IGNORE INTO personal_deletes (lang, hash, word) VALUES (?, ?, ?);",
            [(lang, h, w) for h in hashes],
        )
        self.ml_conn.execute("DELETE FROM unseen_tracker WHERE lang = ? AND word = ?;", (lang, w))
        self.ml_conn.commit()

    def remove_personal_word(self, raw_word: str, lang: int) -> None:
        w = self.normalize(raw_word, lang)
        self.ml_conn.execute("DELETE FROM personal_words WHERE lang = ? AND word = ?;", (lang, w))
        self.ml_conn.execute("DELETE FROM personal_deletes WHERE lang = ? AND word = ?;", (lang, w))
        self.ml_conn.commit()

    def is_personal_word(self, raw_word: str, lang: int) -> bool:
        w = self.normalize(raw_word, lang)
        row = self.ml_conn.execute(
            "SELECT count FROM personal_words WHERE lang = ? AND word = ?;", (lang, w)
        ).fetchone()
        return row is not None

    def record_usage(self, raw_word: str, prev_words: List[str], lang: int) -> None:
        w = self.normalize(raw_word, lang)
        if not w:
            return
        now = time.time()
        self.ml_conn.execute(
            """
            INSERT INTO unigrams (lang, word, count, last_used) VALUES (?, ?, 1.0, ?)
            ON CONFLICT(lang, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;
            """,
            (lang, w, now),
        )
        if prev_words:
            p1 = self.normalize(prev_words[-1], lang)
            self.ml_conn.execute(
                """
                INSERT INTO bigrams (lang, prev1, word, count, last_used) VALUES (?, ?, ?, 1.0, ?)
                ON CONFLICT(lang, prev1, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;
                """,
                (lang, p1, w, now),
            )
            if len(prev_words) >= 2:
                p2 = self.normalize(prev_words[-2], lang)
                self.ml_conn.execute(
                    """
                    INSERT INTO trigrams (lang, prev2, prev1, word, count, last_used) VALUES (?, ?, ?, ?, 1.0, ?)
                    ON CONFLICT(lang, prev2, prev1, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;
                    """,
                    (lang, p2, p1, w, now),
                )
        self.ml_conn.commit()

    def record_touches(self, word: str, touches: List[Tuple[float, float]], lang: int) -> None:
        norm = self.normalize(word, lang)
        if len(norm) != len(touches):
            return
        coords = COORDS[lang]
        for ch, (tx, ty) in zip(norm, touches):
            if ch not in coords:
                continue
            bx, by = coords[ch]
            dx, dy = tx - bx, ty - by
            if math.hypot(dx * 10.0, dy * 3.15) > 1.4:
                continue
            st = self.touch_stats[lang].setdefault(ch, KeyTouchStats())
            st.observe(dx, dy)

    def context_boost(self, word: str, prev_words: List[str], lang: int) -> float:
        boost = 0.0
        row = self.ml_conn.execute(
            "SELECT count FROM unigrams WHERE lang = ? AND word = ?;", (lang, word)
        ).fetchone()
        if row:
            boost += min(1.4, math.log1p(row[0]) * 0.45)
        if prev_words:
            p1 = self.normalize(prev_words[-1], lang)
            row = self.ml_conn.execute(
                "SELECT count FROM bigrams WHERE lang = ? AND prev1 = ? AND word = ?;", (lang, p1, word)
            ).fetchone()
            if row:
                boost += min(2.2, math.log1p(row[0]) * 0.95)
            if len(prev_words) >= 2:
                p2 = self.normalize(prev_words[-2], lang)
                row = self.ml_conn.execute(
                    "SELECT count FROM trigrams WHERE lang = ? AND prev2 = ? AND prev1 = ? AND word = ?;",
                    (lang, p2, p1, word),
                ).fetchone()
                if row:
                    boost += min(2.8, math.log1p(row[0]) * 1.25)
        return boost

    def next_words(self, prev_words: List[str], lang: int) -> List[str]:
        scored: Dict[str, float] = {}
        if len(prev_words) >= 2:
            p2, p1 = self.normalize(prev_words[-2], lang), self.normalize(prev_words[-1], lang)
            for w, c in self.ml_conn.execute(
                "SELECT word, count FROM trigrams WHERE lang = ? AND prev2 = ? AND prev1 = ? ORDER BY count DESC LIMIT 6;",
                (lang, p2, p1),
            ):
                scored[w] = scored.get(w, 0.0) + 3.0 * math.log1p(c) + 2.0
        if prev_words:
            p1 = self.normalize(prev_words[-1], lang)
            for w, c in self.ml_conn.execute(
                "SELECT word, count FROM bigrams WHERE lang = ? AND prev1 = ? ORDER BY count DESC LIMIT 6;",
                (lang, p1),
            ):
                scored[w] = scored.get(w, 0.0) + 1.6 * math.log1p(c) + 0.8
        ranked = [w for w, _ in sorted(scored.items(), key=lambda kv: -kv[1])[:3]]
        starters = ["I", "The", "Thanks"] if lang == LANG_EN else ["אני", "מה", "שלום"]
        for s in starters:
            if len(ranked) < 3 and s.lower() not in [r.lower() for r in ranked]:
                ranked.append(s)
        return ranked

    def suggest(self, typed: str, prev_words: List[str], lang: int) -> dict:
        if not typed:
            return {"known": True, "confidence": "none", "auto": None, "suggestions": self.next_words(prev_words, lang)}

        norm = self.normalize(typed, lang)
        p_row = self.ml_conn.execute(
            "SELECT count FROM personal_words WHERE lang = ? AND word = ?;", (lang, norm)
        ).fetchone()
        b_row = self.dict_conn.execute(
            "SELECT freq FROM words WHERE lang = ? AND word = ?;", (lang, norm)
        ).fetchone()

        is_personal = p_row is not None
        is_known = is_personal or (b_row is not None)

        if lang == LANG_EN and not is_personal and norm in EN_AUTO_CONTRACTIONS:
            rep = apply_case(typed, EN_AUTO_CONTRACTIONS[norm], lang)
            return {"known": False, "confidence": "high", "auto": rep, "suggestions": [typed, rep]}

        p_hashes = primary_hashes(norm)
        s_hashes = secondary_hashes(norm) - p_hashes

        pool: Dict[str, Tuple[float, int]] = {}

        def add_base(hashes: set[int], diff: int, limit: int) -> None:
            if not hashes:
                return
            hl = list(hashes)
            ph = ",".join("?" for _ in hl)
            rows = self.dict_conn.execute(
                f"""
                SELECT DISTINCT w.word, w.freq FROM deletes d
                JOIN words w ON w.id = d.word_id
                WHERE d.lang = ? AND d.hash IN ({ph})
                  AND length(w.word) BETWEEN ? AND ?
                ORDER BY w.freq DESC LIMIT ?;
                """,
                [lang, *hl, max(1, len(norm) - diff), len(norm) + diff, limit],
            ).fetchall()
            for w, f in rows:
                if w != norm:
                    prev_f, prev_p = pool.get(w, (0.0, 0))
                    pool[w] = (max(prev_f, f), prev_p)

        add_base(p_hashes, 1, 60)
        add_base(s_hashes, 2, 40)

        all_h = list(p_hashes | s_hashes)
        if all_h:
            ph = ",".join("?" for _ in all_h)
            rows = self.ml_conn.execute(
                f"""
                SELECT DISTINCT p.word, p.count FROM personal_deletes d
                JOIN personal_words p ON p.lang = d.lang AND p.word = d.word
                WHERE d.lang = ? AND d.hash IN ({ph})
                ORDER BY p.count DESC LIMIT 16;
                """,
                [lang, *all_h],
            ).fetchall()
            for w, cnt in rows:
                if w != norm:
                    prev_f, prev_p = pool.get(w, (0.0, 0))
                    pool[w] = (prev_f, max(prev_p, cnt))

        scored = []
        max_allowed = 1.55 if len(norm) <= 4 else 2.15
        for cand, (bfreq, pcnt) in pool.items():
            if abs(len(cand) - len(norm)) > 2:
                continue
            cost = spatial_distance(norm, cand, lang)
            if cost > max_allowed:
                continue
            base_log = math.log10(bfreq + 1.0) if bfreq > 0 else 0.0
            pers_bonus = (4.6 + math.log1p(pcnt) * 1.1) if pcnt > 0 else 0.0
            fscore = max(base_log, pers_bonus)
            cboost = self.context_boost(cand, prev_words, lang)
            total = -4.6 * cost + 0.95 * fscore + 1.15 * cboost
            scored.append((total, cost, fscore, cand))
        scored.sort(reverse=True)

        if is_known or len(norm) < 2 or any(c.isdigit() for c in typed):
            conf, auto = "none", None
        elif not scored:
            conf, auto = "none", None
        else:
            top_total, top_cost, top_freq, top_word = scored[0]
            margin = (top_total - scored[1][0]) if len(scored) > 1 else 3.0
            if len(norm) <= 3:
                max_hc, min_m, min_f = 0.52, 1.25, 3.2
            elif len(norm) <= 5:
                max_hc, min_m, min_f = 0.88, 0.90, 2.4
            else:
                max_hc, min_m, min_f = 1.22, 0.65, 1.8

            is_he_final = lang == LANG_HE and top_cost <= 0.16 and top_freq >= 1.5
            if is_he_final or (top_cost <= max_hc and margin >= min_m and top_freq >= min_f):
                conf = "high"
                auto = apply_case(typed, top_word, lang)
            elif top_cost <= 1.45 and top_freq >= 1.2:
                conf = "medium"
                auto = None
            else:
                conf = "low"
                auto = None

        suggestions = ([typed] if not is_known else []) + [
            apply_case(typed, w, lang) for _, _, _, w in scored[:3]
        ]
        return {"known": is_known, "confidence": conf, "auto": auto, "suggestions": suggestions[:3]}

    def commit(self, typed: str, prev_words: List[str], lang: int, touches=None, auto_enabled=True) -> dict:
        res = self.suggest(typed, prev_words, lang)
        if auto_enabled and res["confidence"] == "high" and res["auto"] and res["auto"] != typed:
            rep = res["auto"]
            self.record_usage(rep, prev_words, lang)
            if touches:
                self.record_touches(rep, touches, lang)
            return {"action": "autocorrect", "original": typed, "output": rep, "learned": False}

        self.record_usage(typed, prev_words, lang)
        if touches:
            self.record_touches(typed, touches, lang)
        learned = False
        if not res["known"] and len(typed) >= 2 and not any(c.isdigit() for c in typed):
            norm = self.normalize(typed, lang)
            now = time.time()
            self.ml_conn.execute(
                """
                INSERT INTO unseen_tracker (lang, word, seen_count, last_seen) VALUES (?, ?, 1, ?)
                ON CONFLICT(lang, word) DO UPDATE SET seen_count = seen_count + 1, last_seen = excluded.last_seen;
                """,
                (lang, norm, now),
            )
            cnt = self.ml_conn.execute(
                "SELECT seen_count FROM unseen_tracker WHERE lang = ? AND word = ?;", (lang, norm)
            ).fetchone()[0]
            self.ml_conn.commit()
            if cnt >= 2:
                self.learn_personal_word(norm, lang, explicit=False)
                learned = True
        return {"action": "keep", "original": typed, "output": typed, "learned": learned}

    def undo_autocorrect(self, original: str, prev_words: List[str], lang: int) -> None:
        self.learn_personal_word(original, lang, explicit=True)
        self.record_usage(original, prev_words, lang)


def run_all_tests() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    db_path = repo_root / "Resources" / "dictionary.sqlite"
    if not db_path.exists():
        print("ERROR: dictionary.sqlite missing!", file=sys.stderr)
        return 1

    tests_passed = 0

    def check(name: str, condition: bool, detail: str = "") -> None:
        nonlocal tests_passed
        if not condition:
            print(f"  [FAIL] {name} — {detail}", file=sys.stderr)
            raise AssertionError(f"{name}: {detail}")
        tests_passed += 1
        print(f"  [PASS] {name}" + (f" ({detail})" if detail else ""))

    sim = LocalSmartKeySimulator(db_path)

    print("\n=== 1. English High vs Medium/Low Auto-Correct ===")
    c1 = sim.commit("teh", [], LANG_EN)
    check("EN transposition 'teh' -> 'the' (HIGH auto-correct)", c1["action"] == "autocorrect" and c1["output"] == "the", str(c1))

    c2 = sim.commit("Teh", [], LANG_EN)
    check("EN capitalization preserved 'Teh' -> 'The'", c2["action"] == "autocorrect" and c2["output"] == "The", str(c2))

    c3 = sim.commit("hwllo", [], LANG_EN)
    check("EN neighbor-key slip 'hwllo' -> 'hello' (HIGH auto-correct)", c3["action"] == "autocorrect" and c3["output"] == "hello", str(c3))

    c4 = sim.commit("dont", [], LANG_EN)
    check("EN contraction 'dont' -> \"don't\" (HIGH auto-correct)", c4["action"] == "autocorrect" and c4["output"] == "don't", str(c4))

    s5 = sim.suggest("definately", [], LANG_EN)
    c5 = sim.commit("definately", [], LANG_EN)
    check("EN far-key 'definately' -> MEDIUM suggest-only (keeps word, suggests 'definitely')",
          s5["confidence"] == "medium" and "definitely" in s5["suggestions"] and c5["action"] == "keep",
          f"suggestions={s5['suggestions']}")

    print("\n=== 2. Hebrew Spatial Auto-Correct & Final Letters ===")
    h1 = sim.commit("שלומ", [], LANG_HE)
    check("HE final-letter fix 'שלומ' -> 'שלום' (HIGH auto-correct)", h1["action"] == "autocorrect" and h1["output"] == "שלום", str(h1))

    h2 = sim.commit("שךום", [], LANG_HE)
    check("HE neighbor key 'שךום' -> 'שלום' (HIGH auto-correct)", h2["action"] == "autocorrect" and h2["output"] == "שלום", str(h2))

    h3 = sim.commit("תודב", [], LANG_HE)
    check("HE neighbor key 'תודב' -> 'תודה' (HIGH auto-correct)", h3["action"] == "autocorrect" and h3["output"] == "תודה", str(h3))

    h4 = sim.commit("בסדד", [], LANG_HE)
    check("HE neighbor key 'בסדד' -> 'בסדר' (HIGH auto-correct)", h4["action"] == "autocorrect" and h4["output"] == "בסדר", str(h4))

    hs5 = sim.suggest("בוכר", [], LANG_HE)
    h5 = sim.commit("בוכר", [], LANG_HE)
    check("HE far-key 'בוכר' -> MEDIUM suggest-only (keeps word, suggests 'בוקר')",
          hs5["confidence"] == "medium" and "בוקר" in hs5["suggestions"] and h5["action"] == "keep",
          f"suggestions={hs5['suggestions']}")

    h6 = sim.commit("שחום", [], LANG_HE)
    check("HE valid word 'שחום' is NOT overwritten", h6["action"] == "keep" and h6["output"] == "שחום", str(h6))

    print("\n=== 3. Reject / Undo -> Learn Into Local Dictionary ===")
    # Undo 'hwllo' -> 'hello'
    sim.undo_autocorrect("hwllo", [], LANG_EN)
    c_after_undo = sim.commit("hwllo", [], LANG_EN)
    check("Undo 'hwllo' adds to personal dictionary -> never auto-corrects again",
          sim.is_personal_word("hwllo", LANG_EN) and c_after_undo["action"] == "keep", str(c_after_undo))

    # Explicitly keep Hebrew slang 'סבבוש' -> then typo 'סבבש' suggests 'סבבוש'!
    sim.learn_personal_word("סבבוש", LANG_HE, explicit=True)
    slang_known = sim.suggest("סבבוש", [], LANG_HE)
    slang_typo = sim.suggest("סבבש", [], LANG_HE)
    check("Learned Hebrew slang 'סבבוש' recognized & recovers typo 'סבבש'",
          slang_known["known"] and "סבבוש" in slang_typo["suggestions"],
          f"typo suggestions={slang_typo['suggestions']}")

    # Deleting from Personal Dictionary restores original behavior
    sim.remove_personal_word("hwllo", LANG_EN)
    c_after_delete = sim.commit("hwllo", [], LANG_EN)
    check("Deleting 'hwllo' from personal dictionary re-enables autocorrect",
          not sim.is_personal_word("hwllo", LANG_EN) and c_after_delete["output"] == "hello")

    # Typing an unknown custom word twice auto-learns it
    u1 = sim.commit("antigravityx", [], LANG_EN)
    u2 = sim.commit("antigravityx", [], LANG_EN)
    check("Unknown word typed twice auto-learns into local dictionary",
          not u1["learned"] and u2["learned"] and sim.is_personal_word("antigravityx", LANG_EN))

    print("\n=== 4. Online N-Gram ML Next-Word Prediction ===")
    for _ in range(3):
        sim.commit("soon", ["see", "you"], LANG_EN)
        sim.commit("טוב", ["בוקר"], LANG_HE)
    en_pred = sim.suggest("", ["see", "you"], LANG_EN)["suggestions"]
    he_pred = sim.suggest("", ["בוקר"], LANG_HE)["suggestions"]
    check("EN trigram 'see you' -> predicts 'soon' first", en_pred[0] == "soon", str(en_pred))
    check("HE bigram 'בוקר' -> predicts 'טוב' first", he_pred[0] == "טוב", str(he_pred))

    print("\n=== 5. Adaptive 2D Thumb-Offset ML ===")
    ec = COORDS[LANG_EN]
    touches = [ec["h"], (ec["e"][0] + 0.025, ec["e"][1]), ec["l"], ec["l"], ec["o"]]
    for _ in range(6):
        sim.commit("hello", [], LANG_EN, touches=touches)
    st = sim.touch_stats[LANG_EN]["e"]
    check("Adaptive thumb model learns right-shifted bias on 'e'",
          st.sample_count >= 6 and st.mean_dx > 0.015,
          f"samples={st.sample_count}, mean_dx={st.mean_dx:+.4f}")

    print("\n=== 6. Full Bilingual Sentence Flow & Latency Benchmark ===")
    en_sentence_in = ["Hwllo", "teh", "wrold", "tommorow", "dont", "definately"]
    en_sentence_out = []
    t0 = time.perf_counter()
    prev: List[str] = []
    for w in en_sentence_in:
        r = sim.commit(w, prev[-2:], LANG_EN)
        en_sentence_out.append(r["output"])
        prev.append(r["output"])
    en_ms = (time.perf_counter() - t0) * 1000.0
    check(
        "EN sentence typing simulation",
        en_sentence_out == ["Hello", "the", "world", "tomorrow", "don't", "definately"],
        f"{' '.join(en_sentence_in)}  ==>  {' '.join(en_sentence_out)} ({en_ms:.2f} ms total)",
    )

    he_sentence_in = ["שלומ", "תודב", "בסדד", "בוכר", "סבבוש"]
    he_sentence_out = []
    t0 = time.perf_counter()
    prev = []
    for w in he_sentence_in:
        r = sim.commit(w, prev[-2:], LANG_HE)
        he_sentence_out.append(r["output"])
        prev.append(r["output"])
    he_ms = (time.perf_counter() - t0) * 1000.0
    check(
        "HE sentence typing simulation",
        he_sentence_out == ["שלום", "תודה", "בסדר", "בוכר", "סבבוש"],
        f"{' '.join(he_sentence_in)}  ==>  {' '.join(he_sentence_out)} ({he_ms:.2f} ms total)",
    )

    print(f"\nALL {tests_passed} END-TO-END LOCAL TESTS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(run_all_tests())
