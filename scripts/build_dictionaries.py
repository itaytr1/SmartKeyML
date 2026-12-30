#!/usr/bin/env python3
"""
Compiles English and Hebrew word-frequency dictionaries into a compact,
SymSpell-indexed SQLite3 database (`Resources/dictionary.sqlite`) for SmartKeyML.

Hash & delete-key generation matches `SmartKeyCore/SymSpellHasher.swift` bit-for-bit.
"""

from __future__ import annotations

import argparse
import os
import re
import sqlite3
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Dict, Iterable, List, Set, Tuple

FNV_OFFSET = 0xCBF29CE484222325
FNV_PRIME = 0x100000001B3
MASK64 = 0xFFFFFFFFFFFFFFFF
SIGN_BIT = 1 << 63

LANG_EN = 1
LANG_HE = 2

DEFAULT_URLS = {
    LANG_EN: "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/en/en_50k.txt",
    LANG_HE: "https://raw.githubusercontent.com/hermitdave/FrequencyWords/master/content/2018/he/he_50k.txt",
}

EN_WORD_RE = re.compile(r"^[a-z]+(?:'[a-z]+)?$")
HE_WORD_RE = re.compile(r"^[\u05d0-\u05ea]+(?:['\"][\u05d0-\u05ea]+)*$")
HE_NIQQUD_RE = re.compile(r"[\u0591-\u05c7]")
REPEATED_CHAR_RE = re.compile(r"(.)\1{2,}")

# Common noise fragments sometimes seen in subtitle corpora that hurt autocorrect
EN_BLOCKLIST = {
    "teh", "helo", "hwllo", "wrold", "tommorw", "tommorow", "definately", "recieve",
    "thier", "wierd", "seperate", "occured", "untill", "becuase", "freind",
    "dont", "cant", "wont", "didnt", "doesnt", "isnt", "arent", "wasnt",
    "werent", "hasnt", "havent", "hadnt", "shouldnt", "wouldnt", "couldnt",
    "youre", "theyre", "weve", "youve", "theyve", "youll", "theyll", "thats",
    "whats", "heres", "theres", "im", "ive",
}

HE_BLOCKLIST = {
    "שלומ", "שךום", "תודב", "בסדד", "בוכר", "סבבוש",
}


def fnv1a_int64(text: str) -> int:
    """Deterministic signed 64-bit FNV-1a hash over UTF-8 bytes (matches Swift SymSpellHasher)."""
    h = FNV_OFFSET
    for byte in text.encode("utf-8"):
        h ^= byte
        h = (h * FNV_PRIME) & MASK64
    return h if h < SIGN_BIT else h - (1 << 64)


def delete_variants(word: str, max_distance: int) -> Set[str]:
    """Generate SymSpell delete keys at distance 1 (and optionally 2) over Unicode code points."""
    n = len(word)
    variants: Set[str] = set()
    if max_distance < 1 or n <= 1:
        return variants

    for i in range(n):
        variants.add(word[:i] + word[i + 1 :])

    if max_distance >= 2 and n > 2:
        for i in range(n - 1):
            prefix = word[:i]
            for j in range(i + 1, n):
                variants.add(prefix + word[i + 1 : j] + word[j + 1 :])

    return variants


def normalize_and_validate(raw_word: str, lang: int) -> str | None:
    word = raw_word.strip()
    if not word:
        return None

    if lang == LANG_EN:
        word = word.replace("’", "'").lower()
        if word in EN_BLOCKLIST:
            return None
        if len(word) == 1 and word not in ("i", "a"):
            return None
        if len(word) > 24:
            return None
        if not EN_WORD_RE.match(word):
            return None
        if REPEATED_CHAR_RE.search(word):
            return None
        return word

    if lang == LANG_HE:
        word = HE_NIQQUD_RE.sub("", word).replace("׳", "'").replace("״", '"')
        if word in HE_BLOCKLIST:
            return None
        if len(word) < 2 or len(word) > 24:
            return None
        if not HE_WORD_RE.match(word):
            return None
        if REPEATED_CHAR_RE.search(word):
            return None
        return word

    return None


def parse_frequency_lines(lines: Iterable[str], lang: int) -> Dict[str, float]:
    freq_map: Dict[str, float] = {}
    for line in lines:
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        norm = normalize_and_validate(parts[0], lang)
        if not norm:
            continue
        try:
            freq = float(parts[1])
        except ValueError:
            continue
        if freq <= 0:
            continue
        if norm not in freq_map or freq > freq_map[norm]:
            freq_map[norm] = freq
    return freq_map


def fetch_remote_wordlist(url: str, timeout: int = 30) -> List[str]:
    req = urllib.request.Request(url, headers={"User-Agent": "SmartKeyML-DictBuilder/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        data = resp.read().decode("utf-8", errors="ignore")
    return data.splitlines()


def load_language_words(
    lang: int,
    fallback_path: Path,
    max_words: int,
    download: bool,
) -> List[Tuple[str, float]]:
    merged: Dict[str, float] = {}

    if download:
        url = DEFAULT_URLS[lang]
        try:
            print(f"[dict] Downloading {url} ...")
            lines = fetch_remote_wordlist(url)
            remote_words = parse_frequency_lines(lines, lang)
            merged.update(remote_words)
            print(f"[dict] Parsed {len(remote_words)} remote words for lang={lang}")
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            print(f"[dict] Warning: download failed for lang={lang} ({exc}); using fallback list.")

    if fallback_path.exists():
        with fallback_path.open("r", encoding="utf-8") as fh:
            fallback_words = parse_frequency_lines(fh, lang)
        for w, f in fallback_words.items():
            # Preserve higher frequency from remote corpus if already present
            if w not in merged or f > merged[w]:
                merged[w] = f
        print(f"[dict] Merged {len(fallback_words)} curated fallback words for lang={lang}")

    ranked = sorted(merged.items(), key=lambda kv: (-kv[1], kv[0]))[:max_words]
    return ranked


def build_sqlite(
    output_path: Path,
    en_words: List[Tuple[str, float]],
    he_words: List[Tuple[str, float]],
    dist2_top_n: int,
) -> None:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    if output_path.exists():
        output_path.unlink()

    conn = sqlite3.connect(str(output_path))
    cur = conn.cursor()
    cur.execute("PRAGMA page_size = 4096;")
    cur.execute("PRAGMA journal_mode = OFF;")
    cur.execute("PRAGMA synchronous = OFF;")

    cur.execute(
        """
        CREATE TABLE words (
            id INTEGER PRIMARY KEY,
            lang INTEGER NOT NULL,
            word TEXT NOT NULL,
            freq REAL NOT NULL
        );
        """
    )
    cur.execute(
        """
        CREATE TABLE deletes (
            lang INTEGER NOT NULL,
            hash INTEGER NOT NULL,
            word_id INTEGER NOT NULL
        );
        """
    )

    next_id = 1
    for lang, word_list in ((LANG_EN, en_words), (LANG_HE, he_words)):
        word_rows = []
        delete_rows = []

        for rank, (word, freq) in enumerate(word_list):
            word_id = next_id
            next_id += 1
            word_rows.append((word_id, lang, word, freq))

            # Always index exact hash + distance-1 deletes; add distance-2 for top-N frequent words of len >= 5
            max_dist = 2 if (rank < dist2_top_n and len(word) >= 5) else 1
            keys = {fnv1a_int64(word)}
            for variant in delete_variants(word, max_dist):
                keys.add(fnv1a_int64(variant))

            for h in keys:
                delete_rows.append((lang, h, word_id))

            if len(delete_rows) >= 50000:
                cur.executemany("INSERT INTO words VALUES (?, ?, ?, ?);", word_rows)
                cur.executemany("INSERT INTO deletes VALUES (?, ?, ?);", delete_rows)
                word_rows.clear()
                delete_rows.clear()

        if word_rows:
            cur.executemany("INSERT INTO words VALUES (?, ?, ?, ?);", word_rows)
        if delete_rows:
            cur.executemany("INSERT INTO deletes VALUES (?, ?, ?);", delete_rows)

        print(f"[dict] Inserted {len(word_list)} words for lang={lang}")

    print("[dict] Building B-tree indexes...")
    cur.execute("CREATE INDEX idx_words_lang_word ON words(lang, word);")
    cur.execute("CREATE INDEX idx_deletes_lang_hash ON deletes(lang, hash);")
    cur.execute("ANALYZE;")
    conn.commit()
    cur.execute("VACUUM;")
    conn.close()

    size_mb = output_path.stat().st_size / (1024 * 1024)
    print(f"[dict] Done -> {output_path} ({size_mb:.2f} MB)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build SmartKeyML SQLite dictionary database.")
    parser.add_argument(
        "--output",
        type=Path,
        default=Path("Resources/dictionary.sqlite"),
        help="Output SQLite database path",
    )
    parser.add_argument(
        "--max-words",
        type=int,
        default=28000,
        help="Max words per language",
    )
    parser.add_argument(
        "--dist2-top",
        type=int,
        default=5000,
        help="Index distance-2 deletes for top-N frequent words per language",
    )
    parser.add_argument(
        "--offline",
        action="store_true",
        help="Skip remote download and build from local data/*_core_fallback.txt only",
    )
    args = parser.parse_args()

    repo_root = Path(__file__).resolve().parent.parent
    en_fallback = repo_root / "data" / "en_core_fallback.txt"
    he_fallback = repo_root / "data" / "he_core_fallback.txt"
    output_path = args.output if args.output.is_absolute() else (repo_root / args.output)

    en_words = load_language_words(LANG_EN, en_fallback, args.max_words, download=not args.offline)
    he_words = load_language_words(LANG_HE, he_fallback, args.max_words, download=not args.offline)

    if not en_words or not he_words:
        print("[dict] Error: failed to load English or Hebrew dictionary words.", file=sys.stderr)
        return 1

    build_sqlite(output_path, en_words, he_words, dist2_top_n=args.dist2_top)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
