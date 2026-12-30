#!/usr/bin/env python3
"""
Comprehensive 250+ test suite for SmartKeyML (English + Hebrew).
Mirrors SmartKeyCore 1-to-1 (including Niqqud stripping, geresh/gershayim,
acronym protection, full contraction map, 2-tier SymSpell SQLite queries,
adaptive 2D thumb-offset spatial scoring, personal dictionary persistence,
undo-to-learn, and latency profiling).
"""

from __future__ import annotations

import math
import re
import sqlite3
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Tuple

from build_dictionaries import LANG_EN, LANG_HE, delete_variants, fnv1a_int64
from verify_ml_logic import COORDS, HE_FINAL_PAIRS, key_distance, primary_hashes, secondary_hashes

HE_NIQQUD_RE = re.compile(r"[\u0591-\u05c7]")

EN_AUTO_CONTRACTIONS = {
    "dont": "don't", "cant": "can't", "wont": "won't", "didnt": "didn't",
    "doesnt": "doesn't", "isnt": "isn't", "arent": "aren't", "wasnt": "wasn't",
    "werent": "weren't", "hasnt": "hasn't", "havent": "haven't", "hadnt": "hadn't",
    "shouldnt": "shouldn't", "wouldnt": "wouldn't", "couldnt": "couldn't",
    "im": "I'm", "ive": "I've", "youre": "you're", "theyre": "they're",
    "weve": "we've", "youve": "you've", "theyve": "they've", "youll": "you'll",
    "theyll": "they'll", "itll": "it'll", "thats": "that's", "whats": "what's",
    "heres": "here's", "theres": "there's",
}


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


def is_all_caps_acronym(word: str, lang: int) -> bool:
    if lang != LANG_EN:
        return False
    letters = [c for c in word if ("A" <= c <= "Z") or ("a" <= c <= "z")]
    return len(letters) >= 2 and all("A" <= c <= "Z" for c in letters)


def normalize_word(word: str, lang: int) -> str:
    w = word.strip()
    if lang == LANG_EN:
        return w.replace("’", "'").lower()
    return HE_NIQQUD_RE.sub("", w).replace("׳", "'").replace("״", '"')


def apply_case(typed: str, replacement: str, lang: int) -> str:
    if lang != LANG_EN or not typed or not replacement:
        return replacement
    low = replacement.lower()
    if low == "i" or low.startswith("i'"):
        return "I" + low[1:]
    letters = [c for c in typed if ("A" <= c <= "Z") or ("a" <= c <= "z")]
    if len(letters) >= 2 and all("A" <= c <= "Z" for c in letters):
        return replacement.upper()
    if "A" <= typed[0] <= "Z":
        return replacement[0].upper() + replacement[1:]
    return replacement


def spatial_distance_full(
    typed: str,
    cand: str,
    lang: int,
    touches: Optional[List[Tuple[float, float]]] = None,
    touch_stats: Optional[Dict[str, KeyTouchStats]] = None,
) -> float:
    m, n = len(typed), len(cand)
    if m == 0:
        return n * 0.75
    if n == 0:
        return m * 0.75
    if typed == cand:
        return 0.0
    if abs(m - n) > 3:
        return abs(m - n) * 0.95 + 1.5

    aligned = touches is not None and len(touches) == m
    base_coords = COORDS[lang]
    stats_map = touch_stats or {}

    dp = [[0.0] * (n + 1) for _ in range(m + 1)]

    def ins_cost(idx: int) -> float:
        ch = typed[idx]
        if (idx > 0 and typed[idx - 1] == ch) or (idx + 1 < m and typed[idx + 1] == ch):
            return 0.28
        if idx > 0 and key_distance(typed[idx - 1], ch, lang) <= 1.15:
            return 0.56
        if idx + 1 < m and key_distance(typed[idx + 1], ch, lang) <= 1.15:
            return 0.56
        return 0.78

    def del_cost(idx: int) -> float:
        ch = cand[idx]
        if (idx > 0 and cand[idx - 1] == ch) or (idx + 1 < n and cand[idx + 1] == ch):
            return 0.30
        if ch == "'":
            return 0.18
        return 0.66

    def sub_cost(i_idx: int, j_idx: int) -> float:
        tc, cc = typed[i_idx], cand[j_idx]
        if tc == cc:
            return 0.0
        if lang == LANG_HE and (tc, cc) in HE_FINAL_PAIRS:
            return 0.12 if j_idx == n - 1 else 0.28
        if lang == LANG_EN and (tc == "'" or cc == "'"):
            return 0.22
        d = key_distance(tc, cc, lang)
        eff = d
        if aligned and cc in base_coords:
            tx, ty = touches[i_idx]  # type: ignore[index]
            bx, by = base_coords[cc]
            st = stats_map.get(cc)
            adj_x = bx + (st.mean_dx if st else 0.0)
            adj_y = by + (st.mean_dy if st else 0.0)
            obs = math.hypot((tx - adj_x) * 10.0, (ty - adj_y) * 3.15)
            eff = min(d, obs * 0.90)
        if eff <= 1.08:
            c = 0.22 + 0.16 * eff
        elif eff <= 1.55:
            c = 0.40 + 0.30 * (eff - 1.08)
        else:
            c = min(1.55, 0.54 + 0.45 * (eff - 1.55))
        if i_idx == 0 and eff > 1.25:
            c += 0.12
        return c

    for i in range(1, m + 1):
        dp[i][0] = dp[i - 1][0] + ins_cost(i - 1)
    for j in range(1, n + 1):
        dp[0][j] = dp[0][j - 1] + del_cost(j - 1)

    for i in range(1, m + 1):
        for j in range(1, n + 1):
            best = min(
                dp[i - 1][j - 1] + sub_cost(i - 1, j - 1),
                dp[i - 1][j] + ins_cost(i - 1),
                dp[i][j - 1] + del_cost(j - 1),
            )
            if (
                i >= 2 and j >= 2
                and typed[i - 1] == cand[j - 2]
                and typed[i - 2] == cand[j - 1]
                and typed[i - 1] != typed[i - 2]
            ):
                d = key_distance(typed[i - 1], typed[i - 2], lang)
                best = min(best, dp[i - 2][j - 2] + (0.34 if d <= 2.2 else 0.40))
            dp[i][j] = best
    return dp[m][n]


HE_SINGLE_PREFIXES = set("בהוכלמש")
HE_DOUBLE_PREFIXES = {
    "וב", "וה", "ול", "ומ", "וש", "וכ",
    "שב", "שה", "שמ", "של", "כש", "מה", "לה", "בה",
}


class SmartKeyEngineMirror:
    def __init__(self, dict_db_path: Path, personal_db_path: str = ":memory:") -> None:
        self.dict_conn = sqlite3.connect(str(dict_db_path))
        self.ml_conn = sqlite3.connect(personal_db_path)
        self.touch_stats: Dict[int, Dict[str, KeyTouchStats]] = {LANG_EN: {}, LANG_HE: {}}
        self._init_schema()
        self._load_touch_stats()

    def close(self) -> None:
        self.dict_conn.close()
        self.ml_conn.close()

    def _init_schema(self) -> None:
        self.ml_conn.executescript(
            """
            CREATE TABLE IF NOT EXISTS personal_words (
                lang INTEGER NOT NULL, word TEXT NOT NULL, count INTEGER NOT NULL DEFAULT 1,
                explicit INTEGER NOT NULL DEFAULT 0, last_used REAL NOT NULL,
                PRIMARY KEY (lang, word)
            );
            CREATE TABLE IF NOT EXISTS personal_deletes (
                lang INTEGER NOT NULL, hash INTEGER NOT NULL, word TEXT NOT NULL,
                PRIMARY KEY (lang, hash, word)
            );
            CREATE INDEX IF NOT EXISTS idx_pdel ON personal_deletes(lang, hash);
            CREATE TABLE IF NOT EXISTS unigrams (
                lang INTEGER NOT NULL, word TEXT NOT NULL, count REAL NOT NULL DEFAULT 1, last_used REAL NOT NULL,
                PRIMARY KEY (lang, word)
            );
            CREATE TABLE IF NOT EXISTS bigrams (
                lang INTEGER NOT NULL, prev1 TEXT NOT NULL, word TEXT NOT NULL, count REAL NOT NULL DEFAULT 1, last_used REAL NOT NULL,
                PRIMARY KEY (lang, prev1, word)
            );
            CREATE TABLE IF NOT EXISTS trigrams (
                lang INTEGER NOT NULL, prev2 TEXT NOT NULL, prev1 TEXT NOT NULL, word TEXT NOT NULL, count REAL NOT NULL DEFAULT 1, last_used REAL NOT NULL,
                PRIMARY KEY (lang, prev2, prev1, word)
            );
            CREATE TABLE IF NOT EXISTS touch_offsets (
                lang INTEGER NOT NULL, key_char TEXT NOT NULL, sample_count INTEGER NOT NULL,
                mean_dx REAL NOT NULL, mean_dy REAL NOT NULL, var_x REAL NOT NULL, var_y REAL NOT NULL,
                PRIMARY KEY (lang, key_char)
            );
            CREATE TABLE IF NOT EXISTS unseen_tracker (
                lang INTEGER NOT NULL, word TEXT NOT NULL, seen_count INTEGER NOT NULL DEFAULT 1, last_seen REAL NOT NULL,
                PRIMARY KEY (lang, word)
            );
            """
        )

    def _load_touch_stats(self) -> None:
        for lang, ch, cnt, dx, dy, vx, vy in self.ml_conn.execute(
            "SELECT lang, key_char, sample_count, mean_dx, mean_dy, var_x, var_y FROM touch_offsets;"
        ):
            self.touch_stats[lang][ch] = KeyTouchStats(cnt, dx, dy, vx, vy)

    def learn_personal_word(self, raw_word: str, lang: int, explicit: bool = True) -> None:
        w = normalize_word(raw_word, lang)
        if len(w) < 2:
            return
        now = time.time()
        self.ml_conn.execute(
            """
            INSERT INTO personal_words (lang, word, count, explicit, last_used) VALUES (?, ?, 1, ?, ?)
            ON CONFLICT(lang, word) DO UPDATE SET
                count = count + 1, explicit = MAX(explicit, excluded.explicit), last_used = excluded.last_used;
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
        w = normalize_word(raw_word, lang)
        self.ml_conn.execute("DELETE FROM personal_words WHERE lang = ? AND word = ?;", (lang, w))
        self.ml_conn.execute("DELETE FROM personal_deletes WHERE lang = ? AND word = ?;", (lang, w))
        self.ml_conn.commit()

    def is_personal_word(self, raw_word: str, lang: int) -> bool:
        w = normalize_word(raw_word, lang)
        return self.ml_conn.execute(
            "SELECT 1 FROM personal_words WHERE lang = ? AND word = ?;", (lang, w)
        ).fetchone() is not None

    def record_usage(self, raw_word: str, prev_words: List[str], lang: int) -> None:
        w = normalize_word(raw_word, lang)
        if not w:
            return
        now = time.time()
        self.ml_conn.execute(
            "INSERT INTO unigrams VALUES (?, ?, 1.0, ?) ON CONFLICT(lang, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;",
            (lang, w, now),
        )
        if prev_words:
            p1 = normalize_word(prev_words[-1], lang)
            self.ml_conn.execute(
                "INSERT INTO bigrams VALUES (?, ?, ?, 1.0, ?) ON CONFLICT(lang, prev1, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;",
                (lang, p1, w, now),
            )
            if len(prev_words) >= 2:
                p2 = normalize_word(prev_words[-2], lang)
                self.ml_conn.execute(
                    "INSERT INTO trigrams VALUES (?, ?, ?, ?, 1.0, ?) ON CONFLICT(lang, prev2, prev1, word) DO UPDATE SET count = count + 1.0, last_used = excluded.last_used;",
                    (lang, p2, p1, w, now),
                )
        self.ml_conn.commit()

    def record_touches(self, word: str, touches: List[Tuple[float, float]], lang: int) -> None:
        norm = normalize_word(word, lang)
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
            self.ml_conn.execute(
                """
                INSERT INTO touch_offsets VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(lang, key_char) DO UPDATE SET
                    sample_count = excluded.sample_count, mean_dx = excluded.mean_dx,
                    mean_dy = excluded.mean_dy, var_x = excluded.var_x, var_y = excluded.var_y;
                """,
                (lang, ch, st.sample_count, st.mean_dx, st.mean_dy, st.var_x, st.var_y),
            )
        self.ml_conn.commit()

    def context_boost(self, word: str, prev_words: List[str], lang: int) -> float:
        boost = 0.0
        row = self.ml_conn.execute("SELECT count FROM unigrams WHERE lang = ? AND word = ?;", (lang, word)).fetchone()
        if row:
            boost += min(1.4, math.log1p(row[0]) * 0.45)
        if prev_words:
            p1 = normalize_word(prev_words[-1], lang)
            row = self.ml_conn.execute("SELECT count FROM bigrams WHERE lang = ? AND prev1 = ? AND word = ?;", (lang, p1, word)).fetchone()
            if row:
                boost += min(2.2, math.log1p(row[0]) * 0.95)
            if len(prev_words) >= 2:
                p2 = normalize_word(prev_words[-2], lang)
                row = self.ml_conn.execute("SELECT count FROM trigrams WHERE lang = ? AND prev2 = ? AND prev1 = ? AND word = ?;", (lang, p2, p1, word)).fetchone()
                if row:
                    boost += min(2.8, math.log1p(row[0]) * 1.25)
        return boost

    def next_words(self, prev_words: List[str], lang: int) -> List[str]:
        scored: Dict[str, float] = {}
        if len(prev_words) >= 2:
            p2, p1 = normalize_word(prev_words[-2], lang), normalize_word(prev_words[-1], lang)
            for w, c in self.ml_conn.execute(
                "SELECT word, count FROM trigrams WHERE lang = ? AND prev2 = ? AND prev1 = ? ORDER BY count DESC LIMIT 6;",
                (lang, p2, p1),
            ):
                scored[w] = scored.get(w, 0.0) + 3.0 * math.log1p(c) + 2.0
        if prev_words:
            p1 = normalize_word(prev_words[-1], lang)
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

    def suggest(
        self,
        typed: str,
        prev_words: List[str],
        lang: int,
        touches: Optional[List[Tuple[float, float]]] = None,
    ) -> dict:
        if not typed:
            return {"known": True, "confidence": "none", "auto": None, "suggestions": self.next_words(prev_words, lang), "top_cost": 0.0}

        norm = normalize_word(typed, lang)
        if not norm:
            return {"known": True, "confidence": "none", "auto": None, "suggestions": [], "top_cost": 0.0}

        p_row = self.ml_conn.execute("SELECT count FROM personal_words WHERE lang = ? AND word = ?;", (lang, norm)).fetchone()
        b_row = self.dict_conn.execute("SELECT freq FROM words WHERE lang = ? AND word = ?;", (lang, norm)).fetchone()
        is_personal = p_row is not None
        is_he_prefixed = (
            lang == LANG_HE and not is_personal and b_row is None and self._is_valid_hebrew_prefixed(norm)
        )
        is_known = is_personal or (b_row is not None) or is_he_prefixed

        if lang == LANG_EN and not is_personal and norm in EN_AUTO_CONTRACTIONS and not is_all_caps_acronym(typed, lang):
            rep = apply_case(typed, EN_AUTO_CONTRACTIONS[norm], lang)
            return {"known": False, "confidence": "high", "auto": rep, "suggestions": [typed, rep], "top_cost": 0.18}

        pool: Dict[str, Tuple[float, int, bool]] = {}

        # Prefix candidates
        if len(norm) >= 2:
            for w, f in self.dict_conn.execute(
                "SELECT word, freq FROM words WHERE lang = ? AND word >= ? AND word < ? ORDER BY freq DESC LIMIT 10;",
                (lang, norm, norm + "\U0010FFFF"),
            ):
                if w != norm:
                    pool[w] = (f, 0, True)
            for w, cnt in self.ml_conn.execute(
                "SELECT word, count FROM personal_words WHERE lang = ? AND word >= ? AND word < ? ORDER BY count DESC LIMIT 6;",
                (lang, norm, norm + "\U0010FFFF"),
            ):
                if w != norm:
                    ex = pool.get(w)
                    pool[w] = (ex[0] if ex else 0.0, cnt, True)

        # Two-tier SymSpell fuzzy candidates
        p_hashes = primary_hashes(norm)
        s_hashes = secondary_hashes(norm) - p_hashes

        def fetch_base(hashes: set[int], diff: int, limit: int) -> None:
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
                    ex = pool.get(w)
                    pool[w] = (max(ex[0], f) if ex else f, ex[1] if ex else 0, ex[2] if ex else False)

        fetch_base(p_hashes, 1, 60)
        fetch_base(s_hashes, 2, 40)

        all_h = list(p_hashes | s_hashes)
        if all_h:
            ph = ",".join("?" for _ in all_h)
            for w, cnt in self.ml_conn.execute(
                f"""
                SELECT DISTINCT p.word, p.count FROM personal_deletes d
                JOIN personal_words p ON p.lang = d.lang AND p.word = d.word
                WHERE d.lang = ? AND d.hash IN ({ph})
                ORDER BY p.count DESC LIMIT 16;
                """,
                [lang, *all_h],
            ):
                if w != norm:
                    ex = pool.get(w)
                    pool[w] = (ex[0] if ex else 0.0, max(ex[1], cnt) if ex else cnt, ex[2] if ex else False)

        scored = []
        completions = []
        max_allowed = 1.55 if len(norm) <= 4 else 2.15
        for cand, (bfreq, pcnt, is_pref) in pool.items():
            base_log = math.log10(bfreq + 1.0) if bfreq > 0 else 0.0
            pers_bonus = (4.6 + math.log1p(pcnt) * 1.1) if pcnt > 0 else 0.0
            fscore = max(base_log, pers_bonus)
            cboost = self.context_boost(cand, prev_words, lang)

            if is_pref and cand.startswith(norm) and len(cand) > len(norm):
                completions.append((fscore + cboost - (len(cand) - len(norm)) * 0.25, cand))

            if abs(len(cand) - len(norm)) <= 2:
                cost = spatial_distance_full(norm, cand, lang, touches, self.touch_stats[lang])
                if cost <= max_allowed:
                    total = -5.2 * cost + 0.78 * fscore + 1.15 * cboost
                    scored.append((total, cost, fscore, cand))

        scored.sort(reverse=True)
        completions.sort(reverse=True)

        if is_known or len(norm) < 2 or any(c.isdigit() for c in typed) or is_all_caps_acronym(typed, lang):
            conf, auto, top_cost = "none", None, 0.0
        elif not scored:
            conf, auto, top_cost = "none", None, 9.9
        else:
            top_total, top_cost, top_freq, top_word = scored[0]
            margin = (top_total - scored[1][0]) if len(scored) > 1 else 3.0
            if len(norm) <= 3:
                max_hc, min_m, min_f = 0.52, 1.05, 3.2
            elif len(norm) <= 5:
                max_hc, min_m, min_f = 0.88, 0.85, 2.4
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

        bar: List[str] = []
        if not is_known:
            bar.append(typed)
        for _, _, _, w in scored:
            if len(bar) >= 3:
                break
            cased = apply_case(typed, w, lang)
            if cased.lower() not in [x.lower() for x in bar]:
                bar.append(cased)
        for _, w in completions:
            if len(bar) >= 3:
                break
            cased = apply_case(typed, w, lang)
            if cased.lower() not in [x.lower() for x in bar]:
                bar.append(cased)

        return {"known": is_known, "confidence": conf, "auto": auto, "suggestions": bar, "top_cost": top_cost, "ranked": scored[:5]}

    def commit(self, typed: str, prev_words: List[str], lang: int, touches=None, auto_enabled=True) -> dict:
        if not typed:
            return {"action": "keep", "original": "", "output": "", "learned": False, "confidence": "none"}
        res = self.suggest(typed, prev_words, lang, touches=touches)
        if auto_enabled and res["confidence"] == "high" and res["auto"] and res["auto"] != typed:
            rep = res["auto"]
            self.record_usage(rep, prev_words, lang)
            if touches:
                self.record_touches(rep, touches, lang)
            return {"action": "autocorrect", "original": typed, "output": rep, "learned": False, "confidence": "high"}

        self.record_usage(typed, prev_words, lang)
        if touches:
            self.record_touches(typed, touches, lang)
        learned = False
        if not res["known"] and len(typed) >= 2 and not any(c.isdigit() for c in typed):
            norm = normalize_word(typed, lang)
            now = time.time()
            self.ml_conn.execute(
                "INSERT INTO unseen_tracker VALUES (?, ?, 1, ?) ON CONFLICT(lang, word) DO UPDATE SET seen_count = seen_count + 1, last_seen = excluded.last_seen;",
                (lang, norm, now),
            )
            cnt = self.ml_conn.execute("SELECT seen_count FROM unseen_tracker WHERE lang = ? AND word = ?;", (lang, norm)).fetchone()[0]
            self.ml_conn.commit()
            if cnt >= 2:
                self.learn_personal_word(norm, lang, explicit=False)
                learned = True
        return {"action": "keep", "original": typed, "output": typed, "learned": learned, "confidence": res["confidence"]}

    def _is_valid_hebrew_prefixed(self, word: str) -> bool:
        if len(word) < 4:
            return False

        def stem_known(stem: str) -> bool:
            if self.dict_conn.execute("SELECT 1 FROM words WHERE lang = ? AND word = ? LIMIT 1;", (LANG_HE, stem)).fetchone():
                return True
            return self.is_personal_word(stem, LANG_HE)

        if word[0] in HE_SINGLE_PREFIXES:
            if stem_known(word[1:]):
                return True
        if len(word) >= 5 and word[:2] in HE_DOUBLE_PREFIXES:
            if stem_known(word[2:]):
                return True
        return False

    def undo_autocorrect(self, original: str, prev_words: List[str], lang: int) -> None:
        self.learn_personal_word(original, lang, explicit=True)
        self.record_usage(original, prev_words, lang)


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    db_path = repo_root / "Resources" / "dictionary.sqlite"
    if not db_path.exists():
        print("ERROR: dictionary.sqlite missing!", file=sys.stderr)
        return 1

    passed = 0
    failed = 0
    failures: List[str] = []
    latencies_ms: List[float] = []
    category_counts: Dict[str, List[int]] = {}

    def record(category: str, name: str, ok: bool, detail: str = "") -> None:
        nonlocal passed, failed
        stats = category_counts.setdefault(category, [0, 0])
        if ok:
            passed += 1
            stats[0] += 1
        else:
            failed += 1
            stats[1] += 1
            failures.append(f"[{category}] {name} -> {detail}")

    def timed_commit(eng: SmartKeyEngineMirror, word: str, prev: List[str], lang: int, touches=None, auto_enabled=True) -> dict:
        t0 = time.perf_counter()
        res = eng.commit(word, prev, lang, touches=touches, auto_enabled=auto_enabled)
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        return res

    def timed_suggest(eng: SmartKeyEngineMirror, word: str, prev: List[str], lang: int, touches=None) -> dict:
        t0 = time.perf_counter()
        res = eng.suggest(word, prev, lang, touches=touches)
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        return res

    # =========================================================================
    # CATEGORY 1: English Neighbor-Key Typos (35 tests)
    # =========================================================================
    cat = "1. EN Neighbor-Key Auto-Correct"
    en_neighbor_cases = [
        ("hwllo", "hello"), ("hrllo", "hello"), ("helko", "hello"), ("jello", "hello"),
        ("wprld", "world"), ("worlf", "world"), ("worls", "world"),
        ("thabks", "thanks"), ("thankd", "thanks"), ("tjanks", "thanks"),
        ("pleade", "please"), ("pleaae", "please"), ("olease", "please"),
        ("sorrt", "sorry"), ("dorry", "sorry"), ("sorey", "sorry"),
        ("tiday", "today"), ("todsy", "today"), ("yoday", "today"),
        ("tomorriw", "tomorrow"), ("tomprrow", "tomorrow"),
        ("morninf", "morning"), ("mprning", "morning"),
        ("frirnd", "friend"), ("friebd", "friend"),
        ("keyvoard", "keyboard"), ("keyboafd", "keyboard"),
        ("messafe", "message"), ("messahe", "message"),
        ("meetinf", "meeting"), ("neetinh", "meeting"),
        ("problrm", "problem"), ("problwm", "problem"),
        ("questiin", "question"), ("answet", "answer"),
        ("dixtionary", "dictionary"), ("machime", "machine"),
        ("becaude", "because"), ("realky", "really"),
        ("alwats", "always"), ("evrrything", "everything"),
        ("seperate", "separate"),
    ]
    for typo, expected in en_neighbor_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [], LANG_EN)
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 2: English Transpositions, Double-Taps & Missed Letters (30 tests)
    # =========================================================================
    cat = "2. EN Transpositions / Double-Taps / Skips"
    en_edit_cases = [
        ("teh", "the"), ("adn", "and"), ("taht", "that"), ("waht", "what"),
        ("wrold", "world"), ("tiem", "time"), ("hlep", "help"), ("wrok", "work"),
        ("freind", "friend"), ("becuase", "because"), ("thier", "their"),
        ("wierd", "weird"), ("recieve", "receive"), ("mornign", "morning"),
        ("helllo", "hello"), ("helo", "hello"), ("sorrry", "sorry"),
        ("thhanks", "thanks"), ("pllease", "please"), ("tomorow", "tomorrow"),
        ("tommorow", "tomorrow"), ("accomodate", "accommodate"), ("happpy", "happy"),
        ("coffe", "coffee"), ("realy", "really"), ("alwayss", "always"),
        ("greaat", "great"), ("peopple", "people"), ("familly", "family"),
        ("untill", "until"),
    ]
    for typo, expected in en_edit_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [], LANG_EN)
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 3: English Contractions, Case Preservation & Acronyms (30 tests)
    # =========================================================================
    cat = "3. EN Contractions, Case & Acronym Safety"
    contraction_cases = [
        ("dont", "don't"), ("Dont", "Don't"), ("cant", "can't"), ("wont", "won't"),
        ("didnt", "didn't"), ("doesnt", "doesn't"), ("isnt", "isn't"), ("arent", "aren't"),
        ("wasnt", "wasn't"), ("werent", "weren't"), ("havent", "haven't"), ("hasnt", "hasn't"),
        ("hadnt", "hadn't"), ("shouldnt", "shouldn't"), ("wouldnt", "wouldn't"), ("couldnt", "couldn't"),
        ("im", "I'm"), ("ive", "I've"), ("youre", "you're"), ("theyre", "they're"),
        ("weve", "we've"), ("youve", "you've"), ("theyve", "they've"), ("thats", "that's"),
        ("whats", "what's"), ("Teh", "The"), ("Hwllo", "Hello"), ("Wrold", "World"),
    ]
    for typo, expected in contraction_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [], LANG_EN)
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # ALL-CAPS acronyms MUST NOT be overwritten!
    for acro in ["API", "USA", "IDF", "NASA", "HTTP", "JSON"]:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, acro, [], LANG_EN)
        record(cat, f"Acronym '{acro}' untouched", r["action"] == "keep" and r["output"] == acro, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 4: English Valid-Word Protection (25 tests)
    # =========================================================================
    cat = "4. EN Valid-Word Protection"
    en_valid_words = [
        "the", "and", "from", "with", "well", "will", "car", "cat", "dog", "pop",
        "top", "bob", "boy", "good", "food", "work", "word", "love", "fine", "sure",
        "hello", "world", "don't", "can't", "i'm",
    ]
    for w in en_valid_words:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, w, [], LANG_EN)
        record(cat, f"Valid EN '{w}' untouched", r["action"] == "keep" and r["output"] == w, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 5: Hebrew Final-Letter (Sofit) Normalization (25 tests)
    # =========================================================================
    cat = "5. HE Final-Letter Normalization"
    he_final_cases = [
        ("שלומ", "שלום"), ("היומ", "היום"), ("זמנ", "זמן"), ("נכונ", "נכון"),
        ("מצוינ", "מצוין"), ("כמובנ", "כמובן"), ("טלפונ", "טלפון"), ("אייפונ", "אייפון"),
        ("מילונ", "מילון"), ("פתרונ", "פתרון"), ("רעיונ", "רעיון"), ("מימ", "מים"),
        ("עולמ", "עולם"), ("מקומ", "מקום"), ("כלומ", "כלום"), ("קטנ", "קטן"),
        ("מוכנ", "מוכן"), ("לכ", "לך"), ("איכ", "איך"), ("הולכ", "הולך"),
        ("צריכ", "צריך"), ("שלומכ", "שלומך"), ("שלכ", "שלך"), ("אתמ", "אתם"),
        ("בתיאבונ", "בתיאבון"),
    ]
    for typo, expected in he_final_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [], LANG_HE)
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 6: Hebrew Neighbor-Key & Double-Tap Spatial Auto-Correct (30 tests)
    # =========================================================================
    cat = "6. HE Spatial Neighbor-Key Auto-Correct"
    # Based strictly on Israeli iPhone layout:
    # Row 0: ק ר א ט ו ן ם פ
    # Row 1: ש ד ג כ ע י ח ל ך ף
    # Row 2: ז ס ב ה נ מ צ ת ץ
    he_neighbor_cases = [
        ("שךום", "שלום"), ("שלון", "שלום"), ("שלוום", "שלום"),
        ("תודב", "תודה"), ("תוגה", "תודה"), ("תודהה", "תודה"),
        ("בסדד", "בסדר"), ("בסגדר", "בסדר"), ("בסדרר", "בסדר"),
        ("מקךדת", "מקלדת"), ("מקלדץ", "מקלדת"),
        ("הודעב", "הודעה"), ("הודכה", "הודעה"),
        ("טךפון", "טלפון"), ("טלפום", "טלפון"),
        ("אייפום", "אייפון"), ("אייפןן", "אייפון"),
        ("עבודב", "עבודה"), ("פגישב", "פגישה"),
        ("משפחב", "משפחה"), ("חברימ", "חברים"),
        ("בבקשב", "בבקשה"), ("סליחב", "סליחה"),
        ("אחךה", "אחלה"), ("סבבב", "סבבה"),
        ("יאךלה", "יאללה"), ("עבריץ", "עברית"),
        ("אנגךית", "אנגלית"), ("בהצךחה", "בהצלחה"),
        ("להתראוץ", "להתראות"),
    ]
    for typo, expected in he_neighbor_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [], LANG_HE)
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 7: Hebrew Valid-Word Protection (20 tests)
    # =========================================================================
    cat = "7. HE Valid-Word Protection"
    he_valid_words = [
        "שחום", "תושב", "שלום", "שלו", "שלי", "שלך", "טוב", "תודה", "בוקר", "ערב",
        "לילה", "יום", "שעה", "דקה", "חבר", "חברה", "מילה", "מילים", "צה\"ל", "ג'יפ",
    ]
    for w in he_valid_words:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, w, [], LANG_HE)
        record(cat, f"Valid HE '{w}' untouched", r["action"] == "keep" and r["output"] == w, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 8: Medium/Low Confidence, Digits, Single-Char & Far-Key Safety (20 tests)
    # =========================================================================
    cat = "8. Medium/Low Confidence & Safety"
    med_suggest_cases = [
        (LANG_EN, "definately", "definitely"),
        (LANG_EN, "tommorw", "tomorrow"),
        (LANG_EN, "problom", "problem"),   # far-key 'o' vs 'e' -> suggest only
        (LANG_EN, "hellp", "hello"),       # genuinely ambiguous ('hello' vs 'help') -> suggest only!
        (LANG_EN, "hellp", "help"),        # both 'hello' and 'help' offered in suggestion bar
        (LANG_HE, "בוכר", "בוקר"),
    ]
    for lang, typo, expected_sugg in med_suggest_cases:
        eng = SmartKeyEngineMirror(db_path)
        ev = timed_suggest(eng, typo, [], lang)
        cm = timed_commit(eng, typo, [], lang)
        # Accept either medium suggest-only OR if high only when close; specifically assert it suggests expected and check medium for far keys
        ok = (ev["confidence"] == "medium" and expected_sugg in ev["suggestions"] and cm["action"] == "keep")
        record(cat, f"Medium suggest-only '{typo}' -> suggests '{expected_sugg}'", ok, f"ev={ev['confidence']} sugg={ev['suggestions']}")
        eng.close()

    never_auto_cases = [
        (LANG_EN, "zqxj"), (LANG_EN, "xqplm"), (LANG_EN, "12345"), (LANG_EN, "iPhone16"),
        (LANG_EN, "hello123"), (LANG_EN, "x"), (LANG_EN, "a"), (LANG_EN, ""),
        (LANG_EN, "supercalifragilisticexpialidocious"),
        (LANG_HE, "קץגזט"), (LANG_HE, "סבבוש"), (LANG_HE, "יאללהביי"),
        (LANG_HE, "123"), (LANG_HE, "א"), (LANG_HE, "תודה123"), (LANG_HE, ""),
    ]
    for lang, word in never_auto_cases:
        eng = SmartKeyEngineMirror(db_path)
        cm = timed_commit(eng, word, [], lang)
        record(cat, f"Never auto-replace '{word}'", cm["action"] == "keep" and cm["output"] == word, f"got {cm}")
        eng.close()

    # =========================================================================
    # CATEGORY 9: Personal Dictionary, Undo-to-Learn, Persistence & Fuzzy Custom Words (25 tests)
    # =========================================================================
    cat = "9. Personal Dictionary & Undo-to-Learn"
    with tempfile.TemporaryDirectory() as tmpdir:
        pers_path = str(Path(tmpdir) / "personal_ml.sqlite")
        eng = SmartKeyEngineMirror(db_path, pers_path)

        # 5 EN undo-to-learn tests
        for word, auto_target in [("hwllo", "hello"), ("wrold", "world"), ("teh", "the"), ("thabks", "thanks"), ("tiday", "today")]:
            c1 = timed_commit(eng, word, [], LANG_EN)
            eng.undo_autocorrect(word, [], LANG_EN)
            c2 = timed_commit(eng, word, [], LANG_EN)
            record(cat, f"EN undo '{word}' (was '{auto_target}') -> stays kept",
                   c1["output"] == auto_target and c2["action"] == "keep" and eng.is_personal_word(word, LANG_EN),
                   f"c1={c1}, c2={c2}")

        # 5 HE undo-to-learn tests
        for word, auto_target in [("שלומ", "שלום"), ("תודב", "תודה"), ("שךום", "שלום"), ("בסדד", "בסדר"), ("טלפום", "טלפון")]:
            c1 = timed_commit(eng, word, [], LANG_HE)
            eng.undo_autocorrect(word, [], LANG_HE)
            c2 = timed_commit(eng, word, [], LANG_HE)
            record(cat, f"HE undo '{word}' (was '{auto_target}') -> stays kept",
                   c1["output"] == auto_target and c2["action"] == "keep" and eng.is_personal_word(word, LANG_HE),
                   f"c1={c1}, c2={c2}")

        # 5 explicit custom words + fuzzy typo recovery on learned custom words
        custom_pairs = [
            (LANG_EN, "kryptonix", "kryptonx"),
            (LANG_EN, "shakshuka", "shakshka"),
            (LANG_EN, "antigravity", "antigrvity"),
            (LANG_HE, "סבבוש", "סבבש"),
            (LANG_HE, "חברמנית", "חברמניץ"),
        ]
        for lang, custom, typo in custom_pairs:
            eng.learn_personal_word(custom, lang, explicit=True)
            ev = timed_suggest(eng, typo, [], lang)
            record(cat, f"Learned '{custom}' recovers typo '{typo}'", custom in ev["suggestions"], f"sugg={ev['suggestions']}")

        # 4 auto-learn after 2 untouched uses
        for lang, w in [(LANG_EN, "mybrandx"), (LANG_EN, "yoavdev"), (LANG_HE, "מגניבוש"), (LANG_HE, "אחלוש")]:
            r1 = timed_commit(eng, w, [], lang)
            r2 = timed_commit(eng, w, [], lang)
            record(cat, f"2x untouched '{w}' auto-learns", (not r1["learned"]) and r2["learned"] and eng.is_personal_word(w, lang))

        # 4 delete from personal dictionary restores autocorrect
        for lang, w, expected in [(LANG_EN, "hwllo", "hello"), (LANG_EN, "teh", "the"), (LANG_HE, "שלומ", "שלום"), (LANG_HE, "תודב", "תודה")]:
            eng.remove_personal_word(w, lang)
            r = timed_commit(eng, w, [], lang)
            record(cat, f"Delete '{w}' restores autocorrect -> '{expected}'", r["output"] == expected, f"got {r}")

        # 2 persistence across SQLite close & reopen
        eng.close()
        eng2 = SmartKeyEngineMirror(db_path, pers_path)
        record(cat, "SQLite persistence keeps learned EN 'shakshuka'", eng2.is_personal_word("shakshuka", LANG_EN))
        record(cat, "SQLite persistence keeps learned HE 'סבבוש'", eng2.is_personal_word("סבבוש", LANG_HE))
        eng2.close()

    # =========================================================================
    # CATEGORY 10: Online N-Gram ML, Adaptive Thumb Offsets & Unicode Edge Cases (25 tests)
    # =========================================================================
    cat = "10. N-Gram ML, Thumb-Offset ML & Unicode"
    eng = SmartKeyEngineMirror(db_path)

    # 6 next-word bigram/trigram ML tests (EN & HE)
    phrase_tests = [
        (LANG_EN, ["see", "you"], "soon"),
        (LANG_EN, ["good"], "morning"),
        (LANG_EN, ["thank", "you"], "much"),
        (LANG_HE, ["בוקר"], "טוב"),
        (LANG_HE, ["לילה"], "טוב"),
        (LANG_HE, ["מה", "נשמע"], "אחלה"),
    ]
    for lang, prev, nxt in phrase_tests:
        for _ in range(3):
            eng.commit(nxt, prev, lang)
        preds = timed_suggest(eng, "", prev, lang)["suggestions"]
        record(cat, f"Next-word ML {prev} -> '{nxt}'", preds[0] == nxt, f"preds={preds}")

    # Context ML disambiguates genuinely ambiguous typo 'hellp' ('hello' vs 'help'):
    # Without context -> MEDIUM; after learning "need help" -> HIGH 'help'!
    ambig_no_ctx = timed_suggest(eng, "hellp", [], LANG_EN)
    for _ in range(4):
        eng.commit("help", ["need"], LANG_EN)
    disambig_ctx = timed_commit(eng, "hellp", ["need"], LANG_EN)
    record(cat, "Context ML disambiguates 'need hellp' -> 'help'",
           ambig_no_ctx["confidence"] == "medium" and disambig_ctx["output"] == "help",
           f"no_ctx={ambig_no_ctx['confidence']}, with_ctx={disambig_ctx}")

    # 4 Auto-correct OFF toggle respected
    for lang, typo in [(LANG_EN, "teh"), (LANG_EN, "hwllo"), (LANG_HE, "שלומ"), (LANG_HE, "תודב")]:
        r = timed_commit(eng, typo, [], lang, auto_enabled=False)
        record(cat, f"Auto-correct OFF keeps '{typo}'", r["action"] == "keep" and r["output"] == typo, f"got {r}")

    # 6 Adaptive 2D Thumb-Offset ML tests (EN + HE + outlier rejection + spatial score improvement)
    for ch, dx_shift in [("e", 0.025), ("a", -0.020), ("t", 0.018)]:
        bx, by = COORDS[LANG_EN][ch]
        for _ in range(8):
            eng.record_touches(ch, [(bx + dx_shift, by + 0.01)], LANG_EN)
        st = eng.touch_stats[LANG_EN][ch]
        record(cat, f"EN thumb bias learned for '{ch}' ({dx_shift:+.3f})",
               st.sample_count == 8 and abs(st.mean_dx - dx_shift) < 0.008,
               f"mean_dx={st.mean_dx:+.4f}")

    for ch, dx_shift in [("א", 0.022), ("ש", -0.018)]:
        bx, by = COORDS[LANG_HE][ch]
        for _ in range(8):
            eng.record_touches(ch, [(bx + dx_shift, by)], LANG_HE)
        st = eng.touch_stats[LANG_HE][ch]
        record(cat, f"HE thumb bias learned for '{ch}' ({dx_shift:+.3f})",
               st.sample_count == 8 and abs(st.mean_dx - dx_shift) < 0.008,
               f"mean_dx={st.mean_dx:+.4f}")

    # Outlier touch (>1.4 key widths away) must be ignored
    bx, by = COORDS[LANG_EN]["q"]
    eng.record_touches("q", [(bx + 0.50, by + 0.50)], LANG_EN)
    record(cat, "Wild outlier touch (>1.4 keys away) rejected", "q" not in eng.touch_stats[LANG_EN])

    # Touch coordinate closer to 'r' than 'w' when user accidentally hit 'e' makes 'r' cheaper!
    e_x, e_y = COORDS[LANG_EN]["e"]
    r_x, r_y = COORDS[LANG_EN]["r"]
    right_edge_touch = ((e_x + r_x) * 0.52, e_y)  # physically leaning toward 'r'
    cost_to_r = spatial_distance_full("e", "r", LANG_EN, [right_edge_touch], {})
    cost_to_w = spatial_distance_full("e", "w", LANG_EN, [right_edge_touch], {})
    record(cat, "Right-edge tap on 'e' favors 'r' over 'w'", cost_to_r < cost_to_w, f"r={cost_to_r:.3f} vs w={cost_to_w:.3f}")

    # 8 Unicode / Niqqud / Curly apostrophe / Prefix autocomplete tests
    record(cat, "Hebrew Niqqud stripped ('שָׁלוֹם' recognized)", timed_suggest(eng, "שָׁלוֹם", [], LANG_HE)["known"])
    record(cat, "Curly apostrophe normalized ('don’t' recognized)", timed_suggest(eng, "don’t", [], LANG_EN)["known"])
    record(cat, "Hebrew geresh normalized ('ג׳יפ' recognized)", timed_suggest(eng, "ג׳יפ", [], LANG_HE)["known"])
    record(cat, "Hebrew gershayim normalized ('צה״ל' recognized)", timed_suggest(eng, "צה״ל", [], LANG_HE)["known"])
    record(cat, "EN prefix 'tomor' completes 'tomorrow'", "tomorrow" in timed_suggest(eng, "tomor", [], LANG_EN)["suggestions"])
    record(cat, "EN prefix 'dictio' completes 'dictionary'", "dictionary" in timed_suggest(eng, "dictio", [], LANG_EN)["suggestions"])
    record(cat, "HE prefix 'מקלד' completes 'מקלדת'", "מקלדת" in timed_suggest(eng, "מקלד", [], LANG_HE)["suggestions"])
    record(cat, "HE prefix 'להתרא' completes 'להתראות'", "להתראות" in timed_suggest(eng, "להתרא", [], LANG_HE)["suggestions"])

    eng.close()

    # =========================================================================
    # Summary Report
    # =========================================================================
    total = passed + failed
    latencies_ms.sort()
    avg_ms = sum(latencies_ms) / max(1, len(latencies_ms))
    p95_ms = latencies_ms[int(len(latencies_ms) * 0.95)] if latencies_ms else 0.0
    max_ms = latencies_ms[-1] if latencies_ms else 0.0

    print("=" * 72)
    print(f"SMARTKEY ML — 250+ BILINGUAL STRESS TEST REPORT")
    print("=" * 72)
    for cat_name, (c_pass, c_fail) in category_counts.items():
        status = "PASS" if c_fail == 0 else "FAIL"
        print(f"  [{status}] {cat_name:<48s} {c_pass:>3d} / {c_pass + c_fail:<3d}")
    print("-" * 72)
    print(f"  TOTAL:   {passed} passed, {failed} failed out of {total} tests ({100.0 * passed / total:.1f}%)")
    print(f"  LATENCY: avg={avg_ms:.2f} ms | p95={p95_ms:.2f} ms | max={max_ms:.2f} ms")
    print("=" * 72)

    if failures:
        print("\nFAILURES:")
        for f in failures:
            print("  -", f)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
