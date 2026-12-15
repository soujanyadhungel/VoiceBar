# Security Policy

VoiceBar is designed with strict least-privilege macOS input handling, zero local retention, and defense-in-depth protections against LLM and audio prompt injection.

## Security Architecture

### 1. Zero Idle Keylogging
- While idle, `FnKeyMonitor` subscribes **only** to `CGEventType.flagsChanged` (modifier bitmasks). Normal character keystrokes never enter VoiceBar while you type.
- A scoped `keyDown` listener (to handle `Esc` cancel and suppress `Fn + Arrow` combos) is enabled **only** while `Fn` is physically held or a dictation session is actively running, and is immediately torn down on return to idle.
- Character values (`keyboardGetUnicodeString` / `event.characters`) are never read, buffered, or logged.
- All key listeners ignore events whenever macOS Secure Keyboard Entry (`IsSecureEventInputEnabled()`) is active.

### 2. Google Chrome Disablement, Password Field & Username Isolation
- **Completely disabled in Google Chrome:** VoiceBar blocks `com.google.Chrome` (Stable, Canary, Beta, Dev, Chrome PWAs, and Chromium) at four independent layers: `FnKeyMonitor` (mutes hotkey completely, never activates `keyDown` or mic), `ContextReader` (never queries Accessibility inside Chrome), `AppState` (instant abort on `didActivateApplicationNotification` without sending Backspace), and `LiveTextTyper` (final gate before any `CGEvent` or clipboard paste).
- **Zero text-field reading (enforced by static source-code audit test):** VoiceBar never calls `kAXValueAttribute`, `kAXSelectedTextAttribute`, `kAXStringForRangeParameterizedAttribute`, `kAXAttributedStringForRangeParameterizedAttribute`, `kAXNumberOfCharactersAttribute`, `CGEventKeyboardGetUnicodeString`, or `event.characters` anywhere in the codebase.
- **Username, password, login, 2FA & payment blocking (especially in browsers):** Dictation refuses to start — and aborts immediately without posting Backspace if focus switches mid-session — on:
  - macOS Secure Keyboard Entry (`IsSecureEventInputEnabled()`)
  - Password managers (`Passwords`, `Keychain Access`, `1Password`, `Bitwarden`, `KeePassXC`, `Dashlane`, `LastPass`, `Proton Pass`, `Enpass`)
  - `AXSecureTextField` / `"secure"` / `"password"` roles
  - Non-value field metadata matching password, username, login, email-login, account ID, OTP/2FA/TOTP, passkey, API key, seed phrase, credit card, CVV/CVC, or SSN identifiers/placeholders/DOM IDs/DOM classes
  - Browser-specific form heuristics (Safari, Brave, Firefox, Arc, Edge, Opera, Vivaldi, Orion, Zen, DuckDuckGo): blocks even completely unlabeled `<input type="text">` fields sitting alongside a sibling `AXSecureTextField` in the same form, or on any Sign-In / Log-In / 2FA / Banking / Checkout page.

### 3. Containment, Encryption & Zero Local Retention
- **Hardened Runtime (`--options runtime`):** Blocks `DYLD_INSERT_LIBRARIES` injection, unsigned libraries, and unauthorized process debugging/memory inspection. Only `com.apple.security.device.audio-input` is entitled.
- **Encrypted Transport & Endpoint Allowlist:** All network traffic uses `URLSessionConfiguration.ephemeral` (`urlCache = nil`, `httpCookieStorage = nil`, `TLSv12+`), strict App Transport Security (`NSAllowsArbitraryLoads = false`), `Cache-Control: no-store`, and `SecurityGuard.isAllowedGeminiURL` allowing only `https://` / `wss://` to `generativelanguage.googleapis.com` while blocking `/files`, `/interactions`, `/cachedContents`, path traversal, and key-in-URL leaks.
- **Keychain Protection:** Gemini API keys are stored in macOS Keychain with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and transmitted strictly via the `x-goog-api-key` TLS header.
- **Immediate RAM Zeroization:** No transcript history is kept. PCM audio buffers, WAV buffers, and shadow typing buffers are explicitly zero-filled and released immediately upon utterance completion or cancellation.
- **Zero Disk Caches & Redacted Logs:** `PrivacyCleaner` removes OS cache/HTTPStorage directories on launch and quit. Diagnostic logs (`~/Library/Logs/VoiceBar.log`) are locked to `0600`, contain zero spoken transcripts, and pass through `SecurityGuard.redactSecrets`.

### 4. Prompt Injection & Terminal Safety
- Untrusted dictation sent to text polish models is isolated with 128-bit cryptographic random XML nonce tags and `system_instruction` separation.
- Scalar-level output sanitization strips ANSI CSI, ANSI OSC (including OSC 52 clipboard hijacks), 8-bit C1 CSI (`0x9B`), C0/C1 control characters, Trojan Source BiDi overrides, Unicode Tag smuggling (`U+E0000..U+E007F`), zero-width smuggling characters, and all line-break forms (`\r`, `\n`, `U+0085`, `U+2028`, `U+2029`) in terminal emulators.
- Output validation rejects expansion bombs, chatbot persona hijacks, delimiter leaks, and unrequested shell/script payloads (`rm -rf`, `curl | bash`, `osascript`, `<script`, `$(...)`).

## Reporting a Vulnerability

Please open a private security advisory on GitHub or report issues directly through the repository's Security tab rather than posting exploit details publicly.
