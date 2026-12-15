# VoiceBar

A lightweight, privacy-first native macOS menu-bar dictation app built in pure Swift. Hold **`Fn / 🌐`** to stream live speech-to-text directly into your cursor in any Mac app — powered by Google's **`gemini-transcribe-live-1`** / **`gemini-transcribe-1`** or **100% offline Apple Neural Engine** dictation.

## Features

- **Real-time live cursor typing** across every macOS app (Slack, Chrome, Gmail, Notes, Terminal, IDEs) with minimal backspace+insert diffing.
- **Simple `Fn / 🌐` ergonomics:**
  - **Hold `Fn`** to dictate, release to finish.
  - **Double-press `Fn`** for hands-free mode; press `Fn` again to finish.
  - **Press `Esc`** while dictating to cancel and undo typed text.
  - Suppresses `Fn + Arrow` / `Fn + Delete` shortcuts cleanly.
- **Three Speech-to-Text engines (with live `/v1beta/models` discovery):**
  - **Gemini Live STT:** Streams 16kHz PCM16 over WebSocket to **`gemini-transcribe-live-1`** (or `gemini-3.5-transcribe-live`) with `SMART` cleanup or `VERBATIM` mode and up to 1,000 custom vocabulary terms.
  - **Gemini Transcribe (Batch):** Records locally and transcribes on release with **`gemini-transcribe-1`** (or `gemini-3.5-transcribe`) + automatic fallback.
  - **Apple On-Device:** 100% local Apple Neural Engine streaming via `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`) with optional Gemini Flash polish or pure offline mode.
- **Strict Local-Only Privacy Lock:** One checkbox physically blocks all outbound network traffic and forces 100% local Apple On-Device `Verbatim` dictation.
- **Zero-retention local design:** No transcript history, no disk caches, immediate RAM zeroization of PCM/WAV/transcript buffers after every utterance.
- **Security-hardened:** Zero idle keylogging (`flagsChanged`-only while idle), **completely disabled in Google Chrome**, strict blocking of password managers and username/password/login/2FA/payment fields across browsers and native apps, static build-time guarantee that VoiceBar never reads text-box values, Hardened Runtime, ephemeral TLS 1.2+ sessions, and OWASP LLM prompt-injection & terminal command-injection defenses.

## Privacy Note (Cloud vs. Local)

- **Strict Local-Only (`Apple On-Device` + `Verbatim`):** Zero audio or text ever leaves your Mac.
- **Gemini Cloud modes:** VoiceBar uses stateless inline `BidiGenerateContent` / `generateContent` endpoints only (blocking `/files`, `/interactions`, and `/cachedContents`) and sends `Cache-Control: no-store`. However, per Google's Gemini API terms:
  - **Google AI Studio Free Tier** allows Google to store, review, and train on submitted audio/text.
  - **Google AI Studio Paid Tier** opts out of model training (`Used to improve our products: No`), with short-term abuse logs.
  - For absolute zero-cloud privacy where even Google cannot access your voice, check **Strict Local-Only (Zero Cloud / Zero Google)** in VoiceBar.

## Requirements

- macOS 14.0+ (Apple Silicon recommended)
- Swift 6.0+ (Xcode Command Line Tools are sufficient — full Xcode is not required)
- Optional: A [Google AI Studio API key](https://aistudio.google.com/apikey) stored locally in macOS Keychain (only needed for Gemini cloud modes; not required for Apple On-Device).

## Build & Install

```bash
git clone <repo-url>
cd VoiceBar
./build.sh
open -a "/Applications/VoiceBar.app"
```

### Tip: Disable macOS Globe Emoji Popup (optional)
If pressing `Fn / 🌐` opens the Emoji & Symbols picker, set **System Settings → Keyboard → Press 🌐 key to → Do Nothing**, or run:
```bash
defaults write com.apple.HIToolbox AppleFnUsageType -int 0
```

### Tip: Preserve Accessibility Permissions Across Rebuilds
Ad-hoc signing (`--sign -`) changes the binary hash on every compile, which causes macOS to reset Accessibility permissions after updates. To grant permissions **once** and keep them across rebuilds, create a local self-signed Code Signing certificate in your `login` keychain named `VoiceBar Local Signing`:

```bash
TMPDIR_CERT=$(mktemp -d)
chmod 700 "$TMPDIR_CERT"
P12_PASS=$(openssl rand -hex 24)

openssl req -x509 -newkey rsa:2048 -sha256 -days 3650 \
  -keyout "$TMPDIR_CERT/vb.key" -out "$TMPDIR_CERT/vb.crt" -nodes \
  -subj "/CN=VoiceBar Local Signing" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=codeSigning"

openssl pkcs12 -export -certpbe PBE-SHA1-3DES -keypbe PBE-SHA1-3DES -macalg sha1 \
  -in "$TMPDIR_CERT/vb.crt" -inkey "$TMPDIR_CERT/vb.key" \
  -out "$TMPDIR_CERT/vb.p12" -passout "pass:$P12_PASS"

security import "$TMPDIR_CERT/vb.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P "$P12_PASS" -T /usr/bin/codesign
rm -rf "$TMPDIR_CERT"
```

`build.sh` automatically detects `"VoiceBar Local Signing"` (or `VOICEBAR_SIGN_IDENTITY`) and signs `/Applications/VoiceBar.app` with Hardened Runtime + stable certificate identity.

## Testing

VoiceBar includes **43 automated unit, security, and fuzz tests** plus an **11-test live end-to-end suite** (which synthesizes real 16kHz speech with `say` + `afconvert` and streams it through the live engine):

```bash
# Run deterministic unit, security & 1,000-payload fuzz tests (no API key required)
swift run VoiceBarTests

# Build + run full live end-to-end & red-team suite (requires Gemini API key in Keychain or GEMINI_API_KEY)
./build.sh --e2e
```

## Architecture

- `Sources/VoiceBarCore/` — Pure, dependency-free testable library:
  - `FnKeyStateMachine.swift` — Hold / double-tap / combo-suppression / Esc cancel state machine
  - `TextDiffEngine.swift` — Minimal backspace+insert diff with surrogate-pair-safe UTF-16 chunking
  - `StreamingTranscriptAccumulator.swift` — Segment locking so long dictation never loses earlier sentences
  - `GeminiLiveProtocol.swift` — WebSocket protocol builder/parser (`gemini-transcribe-live-1` & `3.5`) and `SMART`/`VERBATIM` transcript buffer
  - `GeminiClient.swift` — Live model discovery, batch audio transcription, text polish, and fallback chains
  - `SecurityGuard.swift` — Host/endpoint allowlist, ephemeral TLS 1.2+ session factory, Unicode/ANSI/BiDi/Tag sanitizer, prompt-injection & shell-injection validator, and log secret redactor
- `Sources/VoiceBar/` — Native macOS AppKit / SwiftUI menu-bar app:
  - `FnKeyMonitor.swift`, `ContextReader.swift`, `LiveTextTyper.swift`, `GeminiLiveTranscribeEngine.swift`, `LiveSpeechEngine.swift`, `KeychainStore.swift`, `PrivacyCleaner.swift`, `FloatingHUD.swift`, `MenuBarView.swift`, `SelfTestRunner.swift`
- `Sources/VoiceBarTests/` — Standalone Swift 6 test runner (no Xcode/XCTest dependency)

## Security

See [SECURITY.md](SECURITY.md) for the full threat model, zero-keylogging architecture, encryption/containment details, and responsible disclosure guidelines.

## License

[MIT](LICENSE)
