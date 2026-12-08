<div align="center">

# AUREL

### Hear differently. Remember what matters.

An audio-first AI companion for the Bluetooth earbuds you already own — with a blind-first camera mode, real-time translation, and memory that waits for your approval.

[![Flutter](https://img.shields.io/badge/Flutter-3.41-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Android](https://img.shields.io/badge/Android-7.0%2B-3DDC84?logo=android&logoColor=white)](https://www.android.com)
[![FastAPI](https://img.shields.io/badge/FastAPI-Python-009688?logo=fastapi&logoColor=white)](https://fastapi.tiangolo.com)
[![LiveKit](https://img.shields.io/badge/LiveKit-WebRTC-1FD5A4?logo=livekit&logoColor=white)](https://livekit.io)
[![License](https://img.shields.io/badge/License-MIT-D9B873)](LICENSE)

[Features](#features) · [Architecture](#architecture) · [Run locally](#run-locally) · [Documentation](#documentation)

</div>

---

> **Hackathon submission.** AUREL asks one question: what if the AI came through the earbuds you already wear, instead of another screen? It is a working Android-first prototype, not a pitch deck. Live voice, Sarvam speech, DeepSeek reasoning, on-device vision, translation, authentication and metering are wired end to end.

**Try it:** [Demo site](https://vishruthsai123.github.io/Aurel/) · [Android demo APK](https://github.com/VishruthSai123/Aurel/releases/latest/download/aurel-demo-arm64.apk)

## The idea

Most assistants assume you are looking at a screen. AUREL starts from the opposite assumption: **your voice is the interface, your earbuds are the hardware, and the screen is optional.**

- **Screen-optional by default.** Live conversations, translation, notes and memory are designed to work while your phone stays in your pocket.
- **Blind-first, not blind-only.** AUREL Eyes is a camera mode that answers one useful question at a time, with no wake word and no always-on microphone.
- **Trust is a product feature.** Memory needs approval. Camera frames stay on the phone. Provider keys stay on the server.

## Screens

<p align="center">
  <img src="screenshots/04-home.png" width="23%" alt="AUREL home" />
  <img src="screenshots/08-voice-speaking.png" width="23%" alt="Live voice session" />
  <img src="screenshots/05-memory.png" width="23%" alt="Memory with consent" />
  <img src="screenshots/26-home-light.png" width="23%" alt="Light mode" />
</p>

<p align="center"><sub>AI home · Live voice · Memory · Light mode</sub></p>

## Features

### A voice conversation that can be interrupted

AUREL connects to a LiveKit room and a Python voice agent. Sarvam `saaras:v4` transcribes, DeepSeek V4.1 Flash reasons through Sarvam Token Factory, and Sarvam Bulbul speaks the answer.

- Connecting, listening, thinking, speaking, interrupted and muted states
- Barge-in and manual interrupt without stale audio continuing
- Live transcript with a clear “on this device” treatment
- Microphone released when the session ends; no raw audio retained by default

### AUREL Eyes: a blind-first camera mode

Eyes is deliberately small and button-free.

- **Hold anywhere on the screen**, ask “what’s in front of me?”, then release.
- **No wake word, no always-on microphone.** Recognition opens on press and closes on release.
- Answers stay short: the nearest one or two recognised objects with distance and direction.
- The torch turns on automatically when the scene is dark.
- On-device **EfficientDet-Lite0**, **ML Kit text recognition** (Latin + Devanagari) and **barcode scanning**. Camera frames never leave the phone.
- Answers use Sarvam voice through `POST /v1/vision/tts`, with Android TTS only as an offline fallback.
- A quick tap answers the scene question without opening the microphone.

Eyes is an assistive tool, not a replacement for a cane, guide dog or mobility training. Distances are estimates and AUREL does not claim a path is safe.

### A real-time interpreter

- One-phone and two-phone conversation modes
- Streaming Sarvam speech recognition with automatic language detection
- Direction-aware routing so each side hears the correct language
- Bounded conversation context for natural turn taking
- 11 Indian languages: English, Hindi, Bengali, Gujarati, Kannada, Malayalam, Marathi, Odia, Punjabi, Tamil and Telugu

### Capture, understand, remember

- **Voice notes:** native 16 kHz WAV capture, Sarvam transcription, editable transcript, raw audio discarded after save or discard.
- **Summaries and daily briefings:** real backend generation with read-aloud.
- **Memory with consent:** suggestions require explicit approval; memory can be paused, searched, edited or deleted. No silent profiling.
- **Read-aloud everywhere:** chat replies, translations, summaries and briefings.
- **Text fallback:** chat works without the microphone, and the app remains usable when the backend is offline.

### Device-aware audio

- Real Android `AudioManager` route and Bluetooth profile reporting
- Microphone-level probe with actual routed-input reporting
- Five-band equaliser preview and sound profiles
- Copyable diagnostics for earbud troubleshooting

### Accounts, quotas and AI Plus

- Guest mode metered by device, or Supabase email/password accounts
- Monthly allowances enforced by the FastAPI backend, not the client
- Server-side Google Play Billing verification for AI Plus
- Clear usage screens for voice, text and transcription

## Architecture

```mermaid
flowchart LR
  subgraph Phone["Android · Flutter"]
    UI[Flutter UI]
    Eyes[AUREL Eyes<br/>CameraX + on-device vision]
    Mic[Microphone]
  end

  subgraph LiveKit["LiveKit Cloud"]
    Room[WebRTC room]
    VoiceAgent[Voice agent]
    Interpreter[Interpreter agent]
  end

  subgraph Backend["FastAPI backend"]
    API[REST API]
    Auth[Supabase Auth]
    DB[(Postgres<br/>usage and sessions)]
  end

  Providers[Sarvam STT<br/>DeepSeek reasoning<br/>Sarvam TTS]

  Mic --> Room
  Room --> VoiceAgent --> Providers
  Providers --> VoiceAgent --> Room --> UI
  Room --> Interpreter --> Providers
  UI --> API
  API --> Auth
  API --> DB
  API --> Providers
  Eyes --> UI
```

### Stack

| Layer | Choice |
| --- | --- |
| App | Flutter 3.41, Dart 3.11, Material 3, `go_router`, `provider` |
| Voice transport | LiveKit Cloud + Python voice agents |
| Speech and reasoning | Sarvam Saaras v4, DeepSeek V4.1 Flash via Sarvam, Sarvam Bulbul v3 |
| On-device vision | CameraX, MediaPipe EfficientDet-Lite0, ML Kit OCR and barcode scanning |
| Backend | FastAPI, psycopg, Supabase Auth/Postgres |
| Billing | Google Play Billing with server verification |
| Deployment | Docker Compose, Caddy automatic HTTPS |

## Repository map

```text
lib/
  app/                 router and theme system
  core/                API client, app state, media, billing, languages
  features/
    vision/            AUREL Eyes controller, UI and models
    voice/             LiveKit live voice and demo session
    tools/             interpreter, summaries, daily briefing
    memory/            consent-based memories and notes
    notes/             native recording and transcript review
    device/            audio route, Bluetooth and diagnostics
    subscription/      AI Plus and usage
  shared/widgets/      reusable product controls

android/app/src/main/kotlin/ai/aurel/aurel/
  vision/              CameraX, detection, OCR and text-to-speech engine
  AurelAudioPlugin.kt  audio routing and microphone diagnostics

backend/
  main.py              FastAPI auth, token, chat, translation, TTS and billing
  agent.py             LiveKit voice agent
  translation_agent.py LiveKit interpreter agent
  providers.py         Sarvam and DeepSeek provider layer
  db.py                Postgres usage and session records
  schema.sql           database schema
```

## Run locally

### Prerequisites

- Flutter 3.41+ and Dart 3.11+
- Python 3.11+
- A LiveKit Cloud project
- A Sarvam API key
- Optional: Supabase project and Google Play service account for auth, quotas and billing

### 1. Backend

```bash
python -m venv backend/.venv
# Windows: backend\.venv\Scripts\activate
source backend/.venv/bin/activate
pip install -r backend/requirements.txt

cp .env.example .secrets/aurel.env
# Windows: Copy-Item .env.example .secrets/aurel.env
# Fill in LiveKit, Sarvam and Supabase values.

python -m uvicorn main:app --app-dir backend --host 0.0.0.0 --port 8000
python backend/agent.py dev
python backend/translation_agent.py dev
```

### 2. App

```bash
flutter pub get
flutter run
```

For a physical Android device on the same machine:

```bash
adb reverse tcp:8000 tcp:8000
flutter build apk --debug
adb install -r build/app/outputs/flutter-apk/app-debug.apk
```

Open **Settings → AUREL backend** to point the app at a LAN address or a public HTTPS API. Release builds require HTTPS and block cleartext traffic.

### 3. Verify the stack

```bash
flutter analyze
flutter test
backend/.venv/bin/python backend/test_live_session.py
backend/.venv/bin/python backend/test_translation_live.py
```

The detailed setup guides live in [`backend/README.md`](backend/README.md) and [`docs/real-device-test.md`](docs/real-device-test.md).

## Configuration

Copy [`.env.example`](.env.example) and fill only the services you need.

| Group | Keys | Used for |
| --- | --- | --- |
| LiveKit | `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` | Voice and interpreter transport |
| Sarvam | `SARVAM_API_KEY`, models and language defaults | STT, DeepSeek reasoning, TTS |
| Supabase | `SUPABASE_URL`, `SUPABASE_ANON_KEY`, `SUPABASE_DB_URL` | Auth, sessions, quotas |
| Google Play | `GOOGLE_PLAY_*` | Subscription verification |
| Allowances | `AUREL_*_SECONDS`, `AUREL_*_MESSAGES` | Server-side monthly caps |

Never put provider keys in the Flutter app. The backend issues short-lived LiveKit tokens and keeps all provider credentials server-side.

## Privacy and safety

- Camera frames and recognised text stay on the phone.
- Raw voice-note audio is discarded after the transcript is saved or discarded.
- Live audio is processed for the session; the default backend does not retain it.
- Memory is opt-in and reviewable. Deletion and pause are first-class actions.
- API keys, billing verification and quota enforcement stay on the backend.
- AUREL Eyes explicitly states its limits: it estimates distance, does not recognise every hazard and cannot guarantee a safe path.

## Deployment

The production stack is Docker Compose + Caddy + two LiveKit workers:

```bash
cp backend/.env.production.example backend/.env.production
# Set AUREL_DOMAIN and the provider keys.
docker compose -f docker-compose.production.yml up -d --build
```

Then build the Android release against the public HTTPS URL:

```powershell
.\tools\build-production.ps1
```

Step-by-step instructions, CORS/host settings and keystore requirements are in [`docs/production-deployment.md`](docs/production-deployment.md).

## Status

| Check | State |
| --- | --- |
| `flutter analyze` | Clean |
| `flutter test` | 34 passing tests |
| Android debug APK | Builds for arm64 |
| LiveKit voice + transcripts | Verified against the local stack |
| Interpreter routing | Verified with live two-phone tests |
| Production host / Play track | Next milestone |

Known next steps: cloud sync for notes, memories and conversations; foreground-service support for locked-screen sessions; scheduled reminder delivery; calendar/weather/news briefing sources; production deployment and a Play internal-testing track.

## Documentation

- [Backend setup and API](backend/README.md)
- [Real-device test checklist](docs/real-device-test.md)
- [AUREL Eyes design](docs/aurel-eyes.md)
- [Production deployment](docs/production-deployment.md)
- [LiveKit integration notes](docs/livekit-integration.md)
- [QA checklist](docs/qa-checklist.md)

## Credits

- UI direction inspired by the open-source [LiveKit Agent Starter Flutter](https://github.com/livekit-examples/agent-starter-flutter). No starter code is vendored.
- Instrument Serif and IBM Plex are licensed under the SIL Open Font License; see `assets/fonts/`.
- Built with LiveKit, Sarvam, DeepSeek, Supabase, TensorFlow Lite / MediaPipe and ML Kit.

## License

MIT. See [LICENSE](LICENSE).
