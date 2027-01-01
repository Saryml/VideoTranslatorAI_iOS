# Video Translator AI by SARY — Standalone On-Device iOS App (SwiftUI)

No Mac required! Push this folder to a GitHub repository and GitHub Actions will build **`VideoTranslatorAI_by_SARY.ipa`**.

## Features
- Native **PhotosPicker** for multi-video selection & transparent PNG logo selection
- **Interactive Preview**: drag & resize both **Khmer subtitles** (native CoreText shaping!) and **PNG Logo**
- **Transcribe**: **Apple Speech (No API Key)** (`zh` default) OR **Google Gemini AI** (60s chunking + `[M]`/`[F]` speaker tags)
- **Translate**: **Google Translate Free** (first) OR **Google Gemini Auto** (with your exact PC Khmer terminology rules, `សិល្ប៍ -> សីល`, and duplicate-loop guard)
- **Khmer TTS**: **Azure Speech (`Piseth` & `Sreymom`, needs your own key and region)** with **Smart Rate (`+40%` max)**
- **Audio Ducking**: **40% original audio**, **muted ±1s** around every spoken Khmer line
- **Split-first**: `1 / 3 / 5 / 10 / 15 / 20 min`
- **Bilibili downloader**: cookie-free, no `SESSDATA`
- **MP4 only** saved directly to your iPhone **Photos** app
- **Keep Alive** always enabled while processing

## How to Build & Install
1. Upload all files in this folder to a new GitHub repo (branch `main`).
2. Open **Actions** tab → run **Build iOS IPA (Standalone On-Device)**.
3. Download **`VideoTranslatorAI-iOS-IPA`** artifact (`VideoTranslatorAI_by_SARY.ipa`).
4. Install onto your iPhone using **Sideloadly**, **AltStore**, **SideStore**, or **TrollStore**.
