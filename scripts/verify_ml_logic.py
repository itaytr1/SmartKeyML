#!/usr/bin/env python3
"""
Local verification harness for SmartKeyML's compiled SQLite dictionary database,
two-tier SymSpell lookup, spatial Damerau-Levenshtein scoring, and High vs Medium/Low
confidence calibration (runs on Windows, Linux, and macOS CI).
"""

from __future__ import annotations

import math
import sqlite3
import sys
import time
from pathlib import Path

from build_dictionaries import LANG_EN, LANG_HE, delete_variants, fnv1a_int64

EN_ROWS = [
    list("qwertyuiop"),
    list("asdfghjkl"),
    list("zxcvbnm"),
]
HE_ROWS = [
    list("קראטוןםפ"),
    list("שדגכעיחלךף"),
    list("זסבהנמצתץ"),
]
HE_FINAL_PAIRS = {("כ", "ך"), ("ך", "כ"), ("מ", "ם"), ("ם", "מ"), ("נ", "ן"), ("ן", "נ"), ("פ", "ף"), ("ף", "פ"), ("צ", "ץ"), ("ץ", "צ")}


def build_coords(lang: int) -> dict[str, tuple[float, float]]:
    row_y = [1.0 / 6.0, 3.0 / 6.0, 5.0 / 6.0]
    coords: dict[str, tuple[float, float]] = {}
    if lang == LANG_EN:
        for i, c in enumerate(EN_ROWS[0]):
            coords[c] = ((i + 0.5) / 10.0, row_y[0])
        for i, c in enumerate(EN_ROWS[1]):
            coords[c] = ((i + 1.0) / 10.0, row_y[1])
        for i, c in enumerate(EN_ROWS[2]):
            coords[c] = ((i + 2.0) / 10.0, row_y[2])
    else:
        for i, c in enumerate(HE_ROWS[0]):
            coords[c] = ((i + 0.5) / 9.0, row_y[0])
        for i, c in enumerate(HE_ROWS[1]):
            coords[c] = ((i + 0.5) / 10.0, row_y[1])
        for i, c in enumerate(HE_ROWS[2]):
            coords[c] = ((i + 0.5) / 9.0, row_y[2])
    return coords


COORDS = {LANG_EN: build_coords(LANG_EN), LANG_HE: build_coords(LANG_HE)}


def key_distance(a: str, b: str, lang: int) -> float:
    if a == b:
        return 0.0
    pa = COORDS[lang].get(a)
    pb = COORDS[lang].get(b)
    if not pa or not pb:
        return 2.5
    return math.hypot((pa[0] - pb[0]) * 10.0, (pa[1] - pb[1]) * 3.15)


def spatial_distance(typed: str, cand: str, lang: int) -> float:
    m, n = len(typed), len(cand)
    if typed == cand:
        return 0.0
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
        if d <= 1.08:
            c = 0.22 + 0.16 * d
        elif d <= 1.55:
            c = 0.40 + 0.30 * (d - 1.08)
        else:
            c = min(1.55, 0.54 + 0.45 * (d - 1.55))
        if i_idx == 0 and d > 1.25:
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
            if i >= 2 and j >= 2 and typed[i - 1] == cand[j - 2] and typed[i - 2] == cand[j - 1] and typed[i - 1] != typed[i - 2]:
                d = key_distance(typed[i - 1], typed[i - 2], lang)
                best = min(best, dp[i - 2][j - 2] + (0.34 if d <= 2.2 else 0.40))
            dp[i][j] = best
    return dp[m][n]


def primary_hashes(word: str) -> set[int]:
    hashes = {fnv1a_int64(word)}
    for v in delete_variants(word, 1):
        hashes.add(fnv1a_int64(v))
    for i in range(len(word) - 1):
        if word[i] != word[i + 1]:
            hashes.add(fnv1a_int64(word[:i] + word[i + 1] + word[i] + word[i + 2 :]))
    return hashes


def secondary_hashes(word: str) -> set[int]:
    if len(word) < 5:
        return set()
    hashes = {fnv1a_int64(v) for v in delete_variants(word, 2)}
    if len(word) <= 10:
        for i in range(len(word) - 1):
            if word[i] != word[i + 1]:
                swapped = word[:i] + word[i + 1] + word[i] + word[i + 2 :]
                for v in delete_variants(swapped, 1):
                    hashes.add(fnv1a_int64(v))
    return hashes


def evaluate_word(conn: sqlite3.Connection, word: str, lang: int) -> tuple[str, str | None, float]:
    exact = conn.execute("SELECT freq FROM words WHERE lang = ? AND word = ? LIMIT 1;", (lang, word)).fetchone()
    if exact:
        return ("known", word, 0.0)

    def fetch(hashes: set[int], diff: int, limit: int) -> dict[str, float]:
        if not hashes:
            return {}
        hl = list(hashes)
        ph = ",".join("?" for _ in hl)
        rows = conn.execute(
            f"""
            SELECT DISTINCT w.word, w.freq FROM deletes d
            JOIN words w ON w.id = d.word_id
            WHERE d.lang = ? AND d.hash IN ({ph})
              AND length(w.word) BETWEEN ? AND ?
            ORDER BY w.freq DESC LIMIT ?;
            """,
            [lang, *hl, max(1, len(word) - diff), len(word) + diff, limit],
        ).fetchall()
        return {w: f for w, f in rows if w != word}

    p = primary_hashes(word)
    pool = fetch(p, 1, 60)
    s = secondary_hashes(word) - p
    for w, f in fetch(s, 2, 40).items():
        pool.setdefault(w, f)

    scored = []
    max_allowed = 1.55 if len(word) <= 4 else 2.15
    for cand, freq in pool.items():
        cost = spatial_distance(word, cand, lang)
        if cost > max_allowed:
            continue
        fscore = math.log10(freq + 1.0)
        total = -5.2 * cost + 0.78 * fscore
        scored.append((total, cost, fscore, cand))
    scored.sort(reverse=True)

    if not scored:
        return ("none", None, 9.9)

    top_total, top_cost, top_freq, top_word = scored[0]
    margin = (top_total - scored[1][0]) if len(scored) > 1 else 3.0

    if len(word) <= 3:
        max_hc, min_m, min_f = 0.52, 1.05, 3.2
    elif len(word) <= 5:
        max_hc, min_m, min_f = 0.88, 0.85, 2.4
    else:
        max_hc, min_m, min_f = 1.22, 0.65, 1.8

    is_he_final = lang == LANG_HE and top_cost <= 0.16 and top_freq >= 1.5
    if is_he_final or (top_cost <= max_hc and margin >= min_m and top_freq >= min_f):
        return ("high", top_word, top_cost)
    if top_cost <= 1.45 and top_freq >= 1.2:
        return ("medium", top_word, top_cost)
    return ("low", top_word, top_cost)


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    db_path = repo_root / "Resources" / "dictionary.sqlite"
    if not db_path.exists():
        print(f"ERROR: {db_path} does not exist. Run build_dictionaries.py first.", file=sys.stderr)
        return 1

    conn = sqlite3.connect(str(db_path))
    en_count = conn.execute("SELECT COUNT(*) FROM words WHERE lang = ?", (LANG_EN,)).fetchone()[0]
    he_count = conn.execute("SELECT COUNT(*) FROM words WHERE lang = ?", (LANG_HE,)).fetchone()[0]
    del_count = conn.execute("SELECT COUNT(*) FROM deletes").fetchone()[0]
    print(f"[verify] DB size: {db_path.stat().st_size / 1024:.1f} KB | EN={en_count}, HE={he_count}, deletes={del_count}")

    cases = [
        # (lang, typed, expected_confidence_set, expected_top_word)
        (LANG_EN, "teh", {"high"}, "the"),
        (LANG_EN, "hwllo", {"high"}, "hello"),
        (LANG_EN, "helo", {"high"}, "hello"),
        (LANG_EN, "wrold", {"high"}, "world"),
        (LANG_EN, "tommorow", {"high"}, "tomorrow"),
        (LANG_EN, "tommorw", {"medium"}, "tomorrow"),    # 3 edits -> suggest only, don't blindly overwrite
        (LANG_EN, "definately", {"medium"}, "definitely"),  # far-key spelling slip -> suggest only
        (LANG_EN, "zqxj", {"none", "low"}, None),        # gibberish/custom -> should NOT auto-correct
        (LANG_HE, "שלומ", {"high"}, "שלום"),             # Hebrew final-letter fix
        (LANG_HE, "שךום", {"high"}, "שלום"),             # Hebrew adjacent-key slip (ך next to ל)
        (LANG_HE, "תודב", {"high"}, "תודה"),             # Hebrew adjacent-key slip (ב next to ה)
        (LANG_HE, "בסדד", {"high"}, "בסדר"),             # Hebrew adjacent-key slip (ד below ר)
        (LANG_HE, "בוכר", {"medium"}, "בוקר"),           # far-key phonetic slip (כ vs ק) -> suggest only
        (LANG_HE, "שחום", {"known"}, "שחום"),            # Valid Hebrew word -> never overwrite
        (LANG_HE, "סבבוש", {"none", "low", "medium"}, None),  # Custom Hebrew slang -> never auto-replace
    ]

    for lang, typed, expected_confs, expected_word in cases:
        t0 = time.perf_counter()
        conf, top, cost = evaluate_word(conn, typed, lang)
        ms = (time.perf_counter() - t0) * 1000.0
        print(f"[verify] lang={lang} '{typed}' -> conf={conf.upper()} top='{top}' cost={cost:.2f} ({ms:.2f} ms)")
        assert conf in expected_confs, f"FAIL '{typed}': expected conf in {expected_confs}, got {conf} (top={top}, cost={cost:.2f})"
        if expected_word is not None:
            assert top == expected_word, f"FAIL '{typed}': expected top='{expected_word}', got '{top}'"

    # Verify UTF-8 prefix range scan for both English and Hebrew
    for lang, prefix, expected in [(LANG_EN, "tomor", "tomorrow"), (LANG_HE, "שלו", "שלום")]:
        rows = conn.execute(
            "SELECT word FROM words WHERE lang = ? AND word >= ? AND word < ? ORDER BY freq DESC LIMIT 10;",
            (lang, prefix, prefix + "\U0010FFFF"),
        ).fetchall()
        found = [r[0] for r in rows]
        assert expected in found, f"FAIL prefix '{prefix}' did not return '{expected}' (got {found})"
        print(f"[verify] OK prefix '{prefix}' -> {found[:5]}")

    conn.close()
    print("[verify] ALL DICTIONARY, SPATIAL ML & CONFIDENCE CHECKS PASSED!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
