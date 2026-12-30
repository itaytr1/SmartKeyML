# SmartKey ML — Bilingual English & Hebrew On-Device ML iOS Keyboard

An **offline, 100% private** iPhone keyboard for **English & Hebrew (עברית)** powered by on-device machine learning, keyboard-proximity spatial modeling, and a self-learning local personal dictionary — built to install directly onto your iPhone (and share with friends) **without an App Store listing or paid Apple Developer account**.

---

## Features

- **Bilingual English + Hebrew (SI-1452 iPhone Layout):** Instant 1-tap `EN / עב` switcher inside the keyboard plus dedicated numbers & symbols layers (`$` in EN, `₪` in HE).
- **Keyboard-Proximity Spatial Typo Model:**
  - Uses Keyboard-Weighted Damerau–Levenshtein distance over exact physical key positions on both QWERTY and Israeli Hebrew layouts.
  - Catches neighboring-key slips (`hwllo` → `hello`, `תודב` → `תודה`, `שךום` → `שלום`), swapped letters (`teh` → `the`), accidental double taps, missed duplicate letters (`helo` → `hello`), and **Hebrew final-letter normalization** (`שלומ` → `שלום`).
- **Confidence-Gated Auto-Correction:**
  - **High confidence:** Automatically corrects on Space/punctuation (highlighted in blue in the suggestion bar before you press Space).
  - **Medium / Low confidence:** Never overwrites what you typed — surfaces ranked suggestions in the top bar.
- **Self-Learning Local Personal Dictionary:**
  - Tap **`“yourword” +`** in the suggestion bar to keep any custom word (slang, names, jargon) and save it locally.
  - Press **Backspace** (or tap **`↩ Keep "original"`**) right after an auto-correction to instantly undo it **and** teach the keyboard never to override that word again.
  - Typing an unknown word untouched twice also promotes it automatically.
  - Learned custom words are SymSpell-indexed too, so future typos of *your* custom words correct back to them!
  - Tap the **book icon** on the top-left of the keyboard anytime to inspect/delete learned words or toggle Auto-Correct.
- **Online On-Device ML:**
  - **Personal Unigram / Bigram / Trigram Model:** Learns your phrases and next-word predictions live in both English and Hebrew.
  - **Adaptive 2D Thumb-Offset Model:** Tracks where your thumb actually lands relative to each key center and adapts spatial probabilities to your hands.
- **Zero Cloud, Zero API Keys, Zero "Allow Full Access":**
  - Runs strictly inside the keyboard's private sandbox (`RequestsOpenAccess = false`), keeping RAM usage tiny (~5–15 MB) and requiring no App Groups (so Free Apple ID sideloading works cleanly).

---

## How to Build the `.ipa` on GitHub (No Mac Required)

1. Create a new repository on your GitHub account (public or private) and push this folder to the `main` branch:
   ```bash
   git init
   git branch -M main
   git add .
   git commit -m "Initial SmartKey ML keyboard"
   git remote add origin https://github.com/<YOUR_USERNAME>/SmartKeyML.git
   git push -u origin main
   ```
2. Open your repository on GitHub → click the **Actions** tab → open the **"Build Unsigned iOS IPA"** run.
   - GitHub's `macos-15` runner automatically builds the full ~56,000-word English + Hebrew offline SymSpell SQLite dictionary, runs all Swift XCTest unit tests on an iPhone Simulator, and compiles **`SmartKeyML-Unsigned.ipa`**.
3. Download the **`SmartKeyML-Unsigned-IPA`** artifact from the completed workflow run and unzip it to get `SmartKeyML-Unsigned.ipa`.
   - *(Tip: Push a version tag like `git tag v1.0.0 && git push origin v1.0.0` to automatically attach the `.ipa` to a GitHub Release so you can share a direct link with your friend!)*

---

## How to Install on iPhone (Free Apple ID — No App Store)

### Option A: Sideloadly (Fastest from Windows)
1. Install **Sideloadly** on Windows and connect your iPhone via USB.
2. Drag `SmartKeyML-Unsigned.ipa` into Sideloadly, enter your Apple ID, and click **Start**.
3. On your iPhone:
   - Trust your Apple ID certificate in **Settings → General → VPN & Device Management**.
   - Enable **Settings → Privacy & Security → Developer Mode** (if prompted, restart iPhone).
4. Enable the keyboard:
   - **Settings → General → Keyboard → Keyboards → Add New Keyboard… → SmartKey ML**
   - Keep **Allow Full Access** **OFF** — it isn't needed!
5. Enable Sideloadly's Wi-Fi Auto-Refresh so the free 7-day signature renews automatically whenever your PC and iPhone share Wi-Fi.

### Option B: SideStore (Refresh Directly on iPhone Without a PC)
1. Set up **SideStore** once on your iPhone, then import `SmartKeyML-Unsigned.ipa` inside SideStore.
2. Tap **Refresh All** once a week directly on your iPhone (or automate it with an Apple Shortcut).

### Sharing With a Friend
Send your friend `SmartKeyML-Unsigned.ipa` (or your GitHub Release link). They install it using **Sideloadly** or **SideStore** with their own Apple ID — their keyboard starts with the full English + Hebrew dictionary and learns *their* personal vocabulary privately on their phone.

---

## Project Structure

- `SmartKeyCore/` — Shared Swift ML engine, spatial Damerau–Levenshtein error model, SymSpell hasher, SQLite3 base & personal ML stores.
- `SmartKeyKeyboardExtension/` — Native iOS `UIInputViewController` + SwiftUI bilingual keyboard UI & in-keyboard dictionary drawer.
- `SmartKeyHostApp/` — Companion iOS app with live typing scratchpad, real-time ML/confidence inspector, and setup guide.
- `SmartKeyCoreTests/` — XCTest unit test suite covering English & Hebrew autocorrect, Hebrew final letters, confidence thresholds, undo-to-learn, custom word fuzzy matching, n-gram predictions, and thumb-offset ML.
- `scripts/build_dictionaries.py` — Downloads & compiles `hermitdave/FrequencyWords` (EN + HE) + curated core wordlists into `Resources/dictionary.sqlite`.
- `project.yml` — XcodeGen specification (zero third-party SwiftPM dependencies).
