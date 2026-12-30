#!/usr/bin/env python3
"""
Comprehensive 400+ Hebrew-only stress & accuracy benchmark for SmartKeyML.
Hammers Israeli SI-1452 iPhone Hebrew layout spatial typos, final letters (אותיות סופיות),
transpositions, double-taps, missed letters, valid-word protection, far-key Medium safety,
custom Hebrew slang learning + fuzzy typo recovery, undo-to-learn, Hebrew n-grams,
2D thumb-offset adaptation, Niqqud, geresh/gershayim, and UTF-8 prefix completion.
"""

from __future__ import annotations

import sqlite3
import sys
import tempfile
import time
from pathlib import Path
from typing import Dict, List, Set, Tuple

from build_dictionaries import LANG_HE
from run_200_plus_stress_tests import SmartKeyEngineMirror, spatial_distance_full
from verify_ml_logic import COORDS, key_distance


def build_hebrew_neighbor_map() -> Dict[str, List[str]]:
    """Direct physical neighbors (distance <= 1.25 key widths) on Israeli iPhone Hebrew layout."""
    coords = COORDS[LANG_HE]
    neighbors: Dict[str, List[str]] = {}
    for ch in coords:
        close = [
            other
            for other in coords
            if other != ch and key_distance(ch, other, LANG_HE) <= 1.25
        ]
        close.sort(key=lambda o: key_distance(ch, o, LANG_HE))
        neighbors[ch] = close
    return neighbors


def main() -> int:
    repo_root = Path(__file__).resolve().parent.parent
    db_path = repo_root / "Resources" / "dictionary.sqlite"
    if not db_path.exists():
        print("ERROR: dictionary.sqlite missing!", file=sys.stderr)
        return 1

    # Load all Hebrew words from compiled SQLite DB
    conn = sqlite3.connect(str(db_path))
    he_rows = conn.execute(
        "SELECT word, freq FROM words WHERE lang = ? ORDER BY freq DESC;", (LANG_HE,)
    ).fetchall()
    conn.close()
    he_dict: Dict[str, float] = {w: f for w, f in he_rows}
    he_words_set: Set[str] = set(he_dict.keys())
    neighbor_map = build_hebrew_neighbor_map()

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

    def timed_commit(eng: SmartKeyEngineMirror, word: str, prev: List[str], touches=None, auto_enabled=True) -> dict:
        t0 = time.perf_counter()
        res = eng.commit(word, prev, LANG_HE, touches=touches, auto_enabled=auto_enabled)
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        return res

    def timed_suggest(eng: SmartKeyEngineMirror, word: str, prev: List[str], touches=None) -> dict:
        t0 = time.perf_counter()
        res = eng.suggest(word, prev, LANG_HE, touches=touches)
        latencies_ms.append((time.perf_counter() - t0) * 1000.0)
        return res

    # =========================================================================
    # CATEGORY 1: Hand-Crafted Everyday Israeli Neighbor-Key Typos (50 tests)
    # =========================================================================
    cat = "1. HE Curated Everyday Neighbor Typos"
    curated_neighbors = [
        ("שךום", "שלום"), ("שלון", "שלום"), ("שלופ", "שלום"),
        ("תודב", "תודה"), ("תוגה", "תודה"), ("צודה", "תודה"),
        ("בסדד", "בסדר"), ("בסגדר", "בסדר"), ("בזדר", "בסדר"),
        ("מעויה", "מעולה"), ("מעוךה", "מעולה"), ("מעולב", "מעולה"),
        ("אחךה", "אחלה"), ("אחלב", "אחלה"),
        ("סבבב", "סבבה"), ("סבגב", "סבבה"),
        ("יאךלה", "יאללה"), ("יאללב", "יאללה"),
        ("מגניג", "מגניב"), ("מגנחב", "מגניב"),
        ("בבקשב", "בבקשה"), ("בבקדה", "בבקשה"),
        ("סליחב", "סליחה"), ("סלילב", "סליחה"),
        ("מקךדת", "מקלדת"), ("מקלדץ", "מקלדת"),
        ("הודעב", "הודעה"), ("הודכה", "הודעה"),
        ("טךפון", "טלפון"), ("טלפום", "טלפון"),
        ("אייפום", "אייפון"), ("אייפןן", "אייפון"),
        ("אפךיקציה", "אפליקציה"), ("אינטרנו", "אינטרנט"),
        ("עבריץ", "עברית"), ("אנגךית", "אנגלית"),
        ("משפחב", "משפחה"), ("פגישב", "פגישה"),
        ("עבודב", "עבודה"), ("מסעדב", "מסעדה"),
        ("ארוחב", "ארוחה"), ("תוכניץ", "תוכנית"),
        ("פרויקו", "פרויקט"), ("תשובב", "תשובה"),
        ("שאךה", "שאלה"), ("בעיב", "בעיה"),
        ("בהצךחה", "בהצלחה"), ("להתראוץ", "להתראות"),
        ("בתיאבום", "בתיאבון"), ("אתמוך", "אתמול"),
    ]
    for typo, expected in curated_neighbors:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [])
        record(cat, f"{typo} -> {expected}", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 2: Systematic SI-1452 Neighbor-Key Perturbations Across Corpus (80 tests)
    # =========================================================================
    cat = "2. HE Systematic SI-1452 Corpus Typos"
    generated_pairs: List[Tuple[str, str]] = []
    seen_typos: Set[str] = {t for t, _ in curated_neighbors}
    for word, _freq in he_rows:
        if len(generated_pairs) >= 80:
            break
        if len(word) < 4 or "'" in word or '"' in word:
            continue
        # Perturb middle character to its nearest physical SI-1452 neighbor
        mid = len(word) // 2
        ch = word[mid]
        for nb in neighbor_map.get(ch, []):
            typo = word[:mid] + nb + word[mid + 1 :]
            if typo not in he_words_set and typo not in seen_typos:
                seen_typos.add(typo)
                generated_pairs.append((typo, word))
                break

    for typo, expected in generated_pairs:
        eng = SmartKeyEngineMirror(db_path)
        ev = timed_suggest(eng, typo, [])
        # True word must be in top-2 suggestions (handles legitimately ambiguous pairs like 'בטטח' -> 'בטח' / 'בטוח')
        sugg_candidates = ev["suggestions"][1:3]
        ok = (expected in sugg_candidates) and (ev["confidence"] in ("high", "medium"))
        record(cat, f"SI-1452 typo '{typo}' -> top2 '{expected}'", ok, f"conf={ev['confidence']} sugg={ev['suggestions']}")
        eng.close()

    # =========================================================================
    # CATEGORY 3: Hebrew Final Letters (אותיות סופיות: כ↔ך, מ↔ם, נ↔ן, פ↔ף, צ↔ץ) (50 tests)
    # =========================================================================
    cat = "3. HE Final-Letter (Sofit) Normalization"
    final_to_nonfinal = {"ך": "כ", "ם": "מ", "ן": "נ", "ף": "פ", "ץ": "צ"}
    sofit_cases: List[Tuple[str, str]] = []
    for word, _freq in he_rows:
        if word[-1] in final_to_nonfinal:
            typo = word[:-1] + final_to_nonfinal[word[-1]]
            if typo not in he_words_set:
                sofit_cases.append((typo, word))
    # Add additional explicit final-letter-in-wrong-position cases to reach 50+
    extra_sofit = [
        ("מםש", "ממש"), ("ןכון", "נכון"), ("םחר", "מחר"), ("םים", "מים"),
        ("כךה", "ככה"),  # wait: check if ככה is in dict -> use dict words only!
    ]
    for typo, expected in [("מםש", "ממש"), ("ןכון", "נכון"), ("םחר", "מחר"), ("םים", "מים"), ("ךמה", "למה"), ("םקום", "מקום"), ("ןהדר", "נהדר")]:
        if expected in he_words_set and typo not in he_words_set:
            sofit_cases.append((typo, expected))
    sofit_cases = sofit_cases[:50]

    for typo, expected in sofit_cases:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [])
        record(cat, f"Sofit '{typo}' -> '{expected}'", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 4: Hebrew Transpositions (Swapped Adjacent Letters) (45 tests)
    # =========================================================================
    cat = "4. HE Adjacent Transpositions"
    transposition_cases = [
        ("שולם", "שלום"), ("תדוה", "תודה"), ("בדסר", "בסדר"), ("עכישו", "עכשיו"),
        ("מגנבי", "מגניב"), ("בבשקה", "בבקשה"), ("סלחיה", "סליחה"), ("מעלוה", "מעולה"),
        ("מצוין", "מצוין"),  # skip valid
    ]
    # Build 45 verified non-dictionary transpositions from real Hebrew words
    trans_pairs: List[Tuple[str, str]] = []
    seen_trans: Set[str] = set()
    preferred_trans = [
        ("שולם", "שלום"), ("תדוה", "תודה"), ("בדסר", "בסדר"), ("עכישו", "עכשיו"),
        ("מגנבי", "מגניב"), ("בבשקה", "בבקשה"), ("סלחיה", "סליחה"), ("מעלוה", "מעולה"),
        ("נהרד", "נהדר"), ("אלחה", "אחלה"), ("ילאלה", "יאללה"), ("מלקדת", "מקלדת"),
        ("הדועה", "הודעה"), ("טפלון", "טלפון"), ("אייופן", "אייפון"), ("פגיהש", "פגישה"),
        ("משחפה", "משפחה"), ("אינטנרט", "אינטרנט"), ("אפלקיציה", "אפליקציה"), ("אנלגית", "אנגלית"),
        ("להתראתו", "להתראות"), ("בהצחלה", "בהצלחה"), ("בתיבאון", "בתיאבון"), ("אתומל", "אתמול"),
        ("אנחונ", "אנחנו"), ("כמונב", "כמובן"), ("בלגל", "בגלל"), ("בשיבל", "בשביל"),
        ("לכתבו", "לכתוב"), ("לשולח", "לשלוח"), ("לעושת", "לעשות"), ("להיגע", "להגיע"),
        ("להיבן", "להבין"), ("לזכרו", "לזכור"), ("לאכלו", "לאכול"), ("לשתתו", "לשתות"),
        ("מעסדה", "מסעדה"), ("פרוקיט", "פרויקט"), ("תוכינת", "תוכנית"), ("אורחה", "ארוחה"),
        ("חביים", "חברים"), ("מילןו", "מילון"), ("ישארל", "ישראל"), ("תושבה", "תשובה"),
        ("שאלהה", "שאלה"),
    ]
    # Filter clean transpositions & auto-fill up to 45 from corpus
    for t, w in preferred_trans:
        if w in he_words_set and t not in he_words_set and len(t) == len(w) and t not in seen_trans:
            # Verify it really is a single adjacent transposition
            diffs = [i for i in range(len(t)) if t[i] != w[i]]
            if len(diffs) == 2 and diffs[1] == diffs[0] + 1 and t[diffs[0]] == w[diffs[1]] and t[diffs[1]] == w[diffs[0]]:
                seen_trans.add(t)
                trans_pairs.append((t, w))

    for word, _freq in he_rows:
        if len(trans_pairs) >= 45:
            break
        if len(word) < 4 or "'" in word or '"' in word:
            continue
        i = len(word) // 2 - 1
        if word[i] == word[i + 1]:
            continue
        swapped = word[:i] + word[i + 1] + word[i] + word[i + 2 :]
        if swapped not in he_words_set and swapped not in seen_trans:
            seen_trans.add(swapped)
            trans_pairs.append((swapped, word))

    for typo, expected in trans_pairs[:45]:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [])
        record(cat, f"Transpose '{typo}' -> '{expected}'", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 5: Hebrew Double-Taps & Missed Letters (45 tests)
    # =========================================================================
    cat = "5. HE Double-Taps & Skipped Letters"
    double_and_skip = [
        # 25 accidental double taps
        ("שלוום", "שלום"), ("תודהה", "תודה"), ("בסדדר", "בסדר"), ("בווקר", "בוקר"),
        ("עככשיו", "עכשיו"), ("אחללה", "אחלה"), ("סבבבה", "סבבה"), ("בבקששה", "בבקשה"),
        ("סליחחה", "סליחה"), ("מקלדדת", "מקלדת"), ("טלפפון", "טלפון"), ("אייפפון", "אייפון"),
        ("הודעעה", "הודעה"), ("פגיששה", "פגישה"), ("משפחחה", "משפחה"), ("עבודדה", "עבודה"),
        ("מיללון", "מילון"), ("עבריית", "עברית"), ("אנגליית", "אנגלית"), ("ישראאל", "ישראל"),
        ("להתראוות", "להתראות"), ("בהצלחחה", "בהצלחה"), ("בתיאבוון", "בתיאבון"),
        ("אתממול", "אתמול"), ("כמובבן", "כמובן"),
        # 20 skipped letters on common words (length >= 4 so unambiguous)
        ("יאלה", "יאללה"), ("איפון", "אייפון"), ("בבקש", "בבקשה"), ("סליח", "סליחה"),
        ("מקלד", "מקלדת"), ("טלפן", "טלפון"), ("אפליקצי", "אפליקציה"), ("אינטרנ", "אינטרנט"),
        ("להתראו", "להתראות"), ("בהצלח", "בהצלחה"), ("בתיאבן", "בתיאבון"), ("משפח", "משפחה"),
        ("אנגלי", "אנגלית"), ("פגיש", "פגישה"), ("מעול", "מעולה"), ("עכשו", "עכשיו"),
        ("אנחנ", "אנחנו"), ("כמבן", "כמובן"), ("תוכני", "תוכנית"), ("מגנב", "מגניב"),
    ]
    for typo, expected in double_and_skip:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, typo, [])
        record(cat, f"Double/Skip '{typo}' -> '{expected}'", r["action"] == "autocorrect" and r["output"] == expected, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 6: Hebrew Valid-Word + Attached Prefix (מש"ה וכל"ב) Protection (75 tests)
    # =========================================================================
    cat = "6. HE Valid Words & Prefixes (0 False Positives)"
    valid_he_75 = [
        "שחום", "תושב", "שלום", "שלו", "שלי", "שלך", "שלה", "שלנו", "שלהם", "טוב",
        "תודה", "בוקר", "צהריים", "ערב", "לילה", "יום", "שעה", "דקה", "רגע", "שבוע",
        "חבר", "חברה", "חברים", "מילה", "מילים", "משפט", "צה\"ל", "ג'יפ", "אני", "את",
        "אתה", "אתם", "הוא", "היא", "הם", "הן", "פה", "שם", "כאן", "יש",
        "אין", "בא", "באה", "יכול", "יכולה", "צריך", "צריכה", "יודע", "יודעת", "חושב",
        "חושבת", "הולך", "הולכת", "עייף", "עייפה", "מוכן", "מוכנה", "מגיע", "מגיעה", "שמח",
        # 18 attached Hebrew prefix forms (מש"ה וכל"ב + valid stem, incl. בבוקר, בבית, ממחר, ההודעה)
        "בערב", "בבוקר", "בבית", "ממחר", "ההודעה", "באייפון", "במקלדת", "לעבודה", "מהבית", "והיום", "ושלום",
        "בפגישה", "למסעדה", "שמחר", "ובסדר", "כשהוא", "מהעבודה", "ולהתראות",
    ]
    for w in valid_he_75:
        eng = SmartKeyEngineMirror(db_path)
        r = timed_commit(eng, w, [])
        record(cat, f"Valid HE '{w}' untouched", r["action"] == "keep" and r["output"] == w, f"got {r}")
        eng.close()

    # =========================================================================
    # CATEGORY 7: Hebrew Far-Key & Ambiguous Medium Safety, Slang & Digits (35 tests)
    # =========================================================================
    cat = "7. HE Far-Key/Ambiguous Medium, Slang & Safety"
    he_far_medium = [
        ("בוכר", "בוקר"),       # כ far from ק -> suggest only!
        ("טודה", "תודה"),       # ט far from ת -> suggest only!
        ("שלאם", "שלום"),       # א far from ו -> suggest only!
        ("מכום", "מקום"),       # כ far from ק -> suggest only!
        ("תלפון", "טלפון"),     # ת far from ט -> suggest only!
        ("אינטרנץ", "אינטרנט"), # ץ far from ט -> suggest only!
        ("פרויקץ", "פרויקט"),   # ץ far from ט -> suggest only!
        ("בטטח", "בטוח"),       # ambiguous (בטח vs בטוח) -> suggest only!
        ("תדה", "תודה"),        # 3-letter missing char -> suggest only!
        ("בסד", "בסדר"),        # 3-letter missing char (also בס"ד!) -> suggest only!
    ]
    for typo, expected in he_far_medium:
        eng = SmartKeyEngineMirror(db_path)
        ev = timed_suggest(eng, typo, [])
        cm = timed_commit(eng, typo, [])
        ok = (expected in ev["suggestions"]) and (cm["action"] == "keep")
        record(cat, f"Far-key '{typo}' keeps & suggests '{expected}'", ok, f"conf={ev['confidence']} sugg={ev['suggestions']}")
        eng.close()

    he_never_auto = [
        "סבבוש", "אחלוש", "מגניבוש", "חמודוש", "יוסיק", "דניאלוש", "יאללהביי",
        "תלאביבי", "קפהשחור", "פיצהפסטה", "במבהנוגט", "חומוסיה", "פלאפליה",
        "קץגזט", "צפגזח", "שלום123", "בסדר2", "טלפון050", "12345",
        "א", "ב", "ש", "ת", "ם", "",
    ]
    for w in he_never_auto:
        eng = SmartKeyEngineMirror(db_path)
        cm = timed_commit(eng, w, [])
        record(cat, f"Never auto-replace '{w}'", cm["action"] == "keep" and cm["output"] == w, f"got {cm}")
        eng.close()

    # =========================================================================
    # CATEGORY 8: Hebrew Personal Dictionary, Undo-to-Learn & Slang Recovery (35 tests)
    # =========================================================================
    cat = "8. HE Personal Dictionary & Undo-to-Learn"
    with tempfile.TemporaryDirectory() as tmpdir:
        p_path = str(Path(tmpdir) / "he_personal.sqlite")
        eng = SmartKeyEngineMirror(db_path, p_path)

        # 10 Hebrew Undo-to-Learn tests
        for typo, auto_target in [
            ("שלומ", "שלום"), ("תודב", "תודה"), ("שךום", "שלום"), ("בסדד", "בסדר"),
            ("טלפום", "טלפון"), ("אחךה", "אחלה"), ("סבבב", "סבבה"), ("עבריץ", "עברית"),
            ("היומ", "היום"), ("זמנ", "זמן"),
        ]:
            c1 = timed_commit(eng, typo, [])
            eng.undo_autocorrect(typo, [], LANG_HE)
            c2 = timed_commit(eng, typo, [])
            record(cat, f"HE undo '{typo}' (was '{auto_target}') -> stays kept",
                   c1["output"] == auto_target and c2["action"] == "keep" and eng.is_personal_word(typo, LANG_HE),
                   f"c1={c1}, c2={c2}")

        # 10 Hebrew custom slang/names learned + fuzzy typo recovery
        for slang, slang_typo in [
            ("סבבוש", "סבבש"), ("מגניבוש", "מגניבש"), ("חברמנית", "חברמניץ"),
            ("אחלוש", "אחלש"), ("פלאפליה", "פלאפליב"), ("שקשוקה", "שקשוקב"),
            ("חומוסיה", "חומוסיב"), ("במבהנוגט", "במבהנוגץ"), ("נתנייתי", "נתנייתו"),
            ("תלאביבי", "תלאביבו"),
        ]:
            eng.learn_personal_word(slang, LANG_HE, explicit=True)
            ev = timed_suggest(eng, slang_typo, [])
            record(cat, f"Learned '{slang}' recovers typo '{slang_typo}'", slang in ev["suggestions"], f"sugg={ev['suggestions']}")

        # 5 Auto-learn after 2 untouched uses
        for w in ["חמודוש", "יוסיק", "דניאלוש", "אלופוש", "מתוקוש"]:
            r1 = timed_commit(eng, w, [])
            r2 = timed_commit(eng, w, [])
            record(cat, f"2x untouched '{w}' auto-learns", (not r1["learned"]) and r2["learned"] and eng.is_personal_word(w, LANG_HE))

        # 5 Delete from personal dictionary restores autocorrect
        for w, expected in [("שלומ", "שלום"), ("תודב", "תודה"), ("שךום", "שלום"), ("בסדד", "בסדר"), ("היומ", "היום")]:
            eng.remove_personal_word(w, LANG_HE)
            r = timed_commit(eng, w, [])
            record(cat, f"Delete '{w}' restores -> '{expected}'", r["output"] == expected, f"got {r}")

        # 5 SQLite persistence across reopen
        eng.close()
        eng2 = SmartKeyEngineMirror(db_path, p_path)
        for w in ["סבבוש", "שקשוקה", "חומוסיה", "חמודוש", "דניאלוש"]:
            record(cat, f"SQLite persists learned HE '{w}'", eng2.is_personal_word(w, LANG_HE))
        eng2.close()

    # =========================================================================
    # CATEGORY 9: Hebrew Online N-Gram ML & Adaptive 2D Thumb Offsets (35 tests)
    # =========================================================================
    cat = "9. HE N-Gram ML & Adaptive Thumb Offsets"
    eng = SmartKeyEngineMirror(db_path)

    # 15 Hebrew bigram/trigram phrases
    he_phrases = [
        (["בוקר"], "טוב"),
        (["לילה"], "טוב"),
        (["שבת"], "שלום"),
        (["מזל"], "טוב"),
        (["מה"], "נשמע"),
        (["מה", "נשמע"], "אחלה"),
        (["מה", "קורה"], "חבר"),
        (["הכל"], "בסדר"),
        (["תודה"], "רבה"),
        (["אין"], "בעיה"),
        (["נדבר"], "מחר"),
        (["נתראה"], "בערב"),
        (["אני", "רוצה"], "קפה"),
        (["אני", "אוהב"], "עברית"),
        (["שלום", "לכולם"], "היום"),
    ]
    for prev, nxt in he_phrases:
        for _ in range(3):
            eng.commit(nxt, prev, LANG_HE)
        preds = timed_suggest(eng, "", prev)["suggestions"]
        record(cat, f"HE Next-Word {prev} -> '{nxt}'", preds[0] == nxt, f"preds={preds}")

    # 10 Hebrew keys adaptive 2D thumb drift learning
    for ch, dx in [("ק", 0.02), ("א", -0.02), ("ו", 0.018), ("פ", -0.015), ("ש", 0.022),
                   ("כ", -0.018), ("י", 0.015), ("ל", 0.025), ("ב", -0.022), ("מ", 0.019)]:
        bx, by = COORDS[LANG_HE][ch]
        for _ in range(8):
            eng.record_touches(ch, [(bx + dx, by + 0.008)], LANG_HE)
        st = eng.touch_stats[LANG_HE][ch]
        record(cat, f"HE thumb offset '{ch}' ({dx:+.3f})",
               st.sample_count == 8 and abs(st.mean_dx - dx) < 0.008,
               f"mean_dx={st.mean_dx:+.4f}")

    # 5 Hebrew physical touch-edge directional preference checks
    touch_edge_pairs = [
        ("ל", "ך", "ח"),  # right edge of ל leans toward ך over ח
        ("ה", "ב", "נ"),  # left edge of ה leans toward ב over נ
        ("ו", "ן", "ט"),  # right edge of ו leans toward ן over ט
        ("א", "ט", "ר"),  # right edge of א leans toward ט over ר
        ("מ", "צ", "נ"),  # right edge of מ leans toward צ over נ
    ]
    for center_ch, leaned_ch, opposite_ch in touch_edge_pairs:
        cx, cy = COORDS[LANG_HE][center_ch]
        lx, ly = COORDS[LANG_HE][leaned_ch]
        edge_pt = (cx * 0.45 + lx * 0.55, cy * 0.45 + ly * 0.55)
        c_lean = spatial_distance_full(center_ch, leaned_ch, LANG_HE, [edge_pt], {})
        c_opp = spatial_distance_full(center_ch, opposite_ch, LANG_HE, [edge_pt], {})
        record(cat, f"Edge tap on '{center_ch}' toward '{leaned_ch}' < '{opposite_ch}'",
               c_lean < c_opp, f"{leaned_ch}={c_lean:.3f} vs {opposite_ch}={c_opp:.3f}")

    # 5 Auto-correct OFF respected in Hebrew
    for typo in ["שלומ", "שךום", "תודב", "בסדד", "מקךדת"]:
        r = timed_commit(eng, typo, [], auto_enabled=False)
        record(cat, f"Auto-correct OFF keeps '{typo}'", r["action"] == "keep" and r["output"] == typo)

    # =========================================================================
    # CATEGORY 10: Hebrew Niqqud, Geresh/Gershayim & Prefix Completions (25 tests)
    # =========================================================================
    cat = "10. HE Niqqud, Punctuation & Prefix"
    niqqud_words = [
        "שָׁלוֹם", "תּוֹדָה", "בּוֹקֶר", "טוֹב", "עִבְרִית",
        "יִשְׂרָאֵל", "מִקְלֶדֶת", "אַהֲבָה", "חָבֵר", "שַׁבָּת",
    ]
    for nw in niqqud_words:
        record(cat, f"Niqqud '{nw}' recognized", timed_suggest(eng, nw, [])["known"])

    punct_words = ["ג׳יפ", "ג'יפ", "צה״ל", "צה\"ל", "  שלום  "]
    for pw in punct_words:
        record(cat, f"Punct/trim '{pw.strip()}' recognized", timed_suggest(eng, pw, [])["known"])

    he_prefixes = [
        ("שלו", "שלום"), ("תוד", "תודה"), ("מקלד", "מקלדת"), ("בבק", "בבקשה"),
        ("להתרא", "להתראות"), ("אפליק", "אפליקציה"), ("אינטר", "אינטרנט"),
        ("בתיא", "בתיאבון"), ("בהצל", "בהצלחה"), ("משפח", "משפחה"),
    ]
    for pref, expected in he_prefixes:
        ev = timed_suggest(eng, pref, [])
        record(cat, f"HE prefix '{pref}' -> '{expected}'", expected in ev["suggestions"], f"sugg={ev['suggestions']}")

    eng.close()

    # =========================================================================
    # Summary Report
    # =========================================================================
    total = passed + failed
    latencies_ms.sort()
    avg_ms = sum(latencies_ms) / max(1, len(latencies_ms))
    p95_ms = latencies_ms[int(len(latencies_ms) * 0.95)] if latencies_ms else 0.0
    max_ms = latencies_ms[-1] if latencies_ms else 0.0

    print("=" * 76)
    print(f"SMARTKEY ML — 400+ HEBREW-ONLY STRESS BENCHMARK")
    print("=" * 76)
    for cat_name, (c_pass, c_fail) in category_counts.items():
        status = "PASS" if c_fail == 0 else "FAIL"
        print(f"  [{status}] {cat_name:<50s} {c_pass:>3d} / {c_pass + c_fail:<3d}")
    print("-" * 76)
    print(f"  TOTAL:   {passed} passed, {failed} failed out of {total} Hebrew tests ({100.0 * passed / total:.1f}%)")
    print(f"  LATENCY: avg={avg_ms:.2f} ms | p95={p95_ms:.2f} ms | max={max_ms:.2f} ms")
    print("=" * 76)

    if failures:
        print(f"\nFAILURES ({len(failures)}):")
        for f in failures:
            print("  -", f)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
