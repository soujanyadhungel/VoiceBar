import Foundation
import Security

/// Defense-in-depth security guardrails for VoiceBar aligned with OWASP LLM Top 10 (LLM01/LLM02/LLM05),
/// Anthropic/Google/OpenAI prompt-injection guidance, and macOS TCC/Input security best practices:
/// - Strict host & TLS scheme allowlist (prevents SSRF / data exfiltration / plaintext downgrade)
/// - Strict model ID allowlisting (prevents URL path traversal)
/// - Password manager & secure field blocklist
/// - ANSI CSI + OSC (including OSC 52 clipboard hijack), C0/C1 control, BiDi Trojan Source,
///   Unicode Tag smuggling (U+E0000..U+E007F), and invisible character stripping
/// - Cryptographic random nonce spotlighting for untrusted speech data
/// - Prompt-injection, persona-hijack, expansion-bomb, and unrequested shell/command injection filtering
/// - Automatic secret redaction for logs
public enum InputBlockReason: Equatable, Sendable {
    case disabledApp(String)
    case passwordManager(String)
    case secureKeyboardEntry
    case credentialField(String)

    public var userMessage: String {
        switch self {
        case .disabledApp(let app):
            return "VoiceBar is disabled in \(app)."
        case .passwordManager:
            return "Dictation blocked in password manager."
        case .secureKeyboardEntry:
            return "Dictation blocked — macOS Secure Input active."
        case .credentialField:
            return "Dictation blocked — username/password field."
        }
    }
}

/// Non-value structural metadata about the focused UI element.
/// Intentionally NEVER carries field text value or selected text.
public struct FocusedFieldMetadata: Sendable {
    public let role: String
    public let subrole: String
    public let roleDescription: String
    public let description: String
    public let placeholder: String
    public let identifier: String
    public let domId: String
    public let domClasses: [String]
    public let help: String
    public let windowTitle: String
    public let hasSiblingSecureField: Bool
    public let isBrowserApp: Bool

    public init(
        role: String = "",
        subrole: String = "",
        roleDescription: String = "",
        description: String = "",
        placeholder: String = "",
        identifier: String = "",
        domId: String = "",
        domClasses: [String] = [],
        help: String = "",
        windowTitle: String = "",
        hasSiblingSecureField: Bool = false,
        isBrowserApp: Bool = false
    ) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.description = description
        self.placeholder = placeholder
        self.identifier = identifier
        self.domId = domId
        self.domClasses = domClasses
        self.help = help
        self.windowTitle = windowTitle
        self.hasSiblingSecureField = hasSiblingSecureField
        self.isBrowserApp = isBrowserApp
    }
}

public enum SecurityGuard {
    public static let allowedGeminiHost = "generativelanguage.googleapis.com"
    public static let maxTypedOutputLength = 16_384

    private static let terminalAppNames: Set<String> = [
        "terminal", "iterm2", "iterm", "ghostty", "warp", "alacritty", "kitty", "hyper", "wezterm", "tabby", "rio"
    ]

    private static let disabledAppBundlePrefixes: [String] = [
        "com.google.chrome",
        "org.chromium.chromium"
    ]

    private static let disabledAppNames: Set<String> = [
        "google chrome",
        "google chrome canary",
        "google chrome beta",
        "google chrome dev",
        "chrome",
        "chromium"
    ]

    private static let browserBundlePrefixes: [String] = [
        "com.apple.safari",
        "com.google.chrome",
        "org.chromium.chromium",
        "com.brave.browser",
        "org.mozilla.firefox",
        "org.mozilla.nightly",
        "org.mozilla.developeredition",
        "company.thebrowser.browser",
        "com.microsoft.edgemac",
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
        "com.kagi.kagimacos",
        "app.zen-browser.zen",
        "com.duckduckgo.macos.browser",
        "net.waterfox.waterfox"
    ]

    private static let browserAppNames: Set<String> = [
        "safari", "safari technology preview", "google chrome", "chrome", "chromium",
        "brave browser", "brave", "firefox", "firefox developer edition", "firefox nightly",
        "arc", "microsoft edge", "edge", "opera", "opera gx", "vivaldi", "orion", "zen", "zen browser",
        "duckduckgo", "waterfox"
    ]

    private static let passwordManagerBundleIds: Set<String> = [
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "org.keepassxc.keepassxc",
        "com.dashlane.dashlanephonefinal",
        "com.lastpass.lastpassmacdesktop",
        "com.protonpass.mac",
        "com.enpass.enpass"
    ]

    private static let passwordManagerNames: Set<String> = [
        "passwords", "keychain access", "1password", "bitwarden", "keepassxc", "dashlane", "lastpass", "proton pass", "enpass"
    ]

    /// Enforces strict encrypted transport (HTTPS or WSS) exclusively to Google's official Gemini API host.
    public static func isAllowedGeminiURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "wss" else { return false }
        guard let host = url.host?.lowercased(), host == allowedGeminiHost else { return false }
        // Reject userinfo spoofing (https://generativelanguage.googleapis.com@evil.com) or unexpected ports
        guard url.user == nil, url.password == nil else { return false }
        if let port = url.port, port != 443 { return false }
        // Never allow API keys in query strings (must be sent in `x-goog-api-key` header only)
        if let query = url.query?.lowercased(), query.contains("key=") { return false }
        // Reject path traversal
        if url.path.contains("..") { return false }
        // Block persistent server-side storage endpoints (Files API keeps audio 48h; Interactions API defaults store=true)
        let lowerPath = url.path.lowercased()
        if lowerPath.contains("/files") || lowerPath.contains("/interactions") || lowerPath.contains("/cachedcontents") {
            return false
        }
        return true
    }

    /// Creates a hardened, zero-disk-cache, cookie-free TLS 1.2+ URLSession for all Gemini API calls.
    public static func makeHardenedURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }

    public static func isValidModelId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 80 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_" || scalar == "."
        } && !id.contains("..")
    }

    public static func isTerminalApp(_ appName: String) -> Bool {
        terminalAppNames.contains(appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    public static func isChromeApp(bundleId: String, appName: String) -> Bool {
        let b = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let n = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if disabledAppBundlePrefixes.contains(where: { b == $0 || b.hasPrefix($0 + ".") }) {
            return true
        }
        if disabledAppNames.contains(n) || n.contains("google chrome") || n == "chromium" {
            return true
        }
        return false
    }

    public static func isBrowserApp(bundleId: String, appName: String) -> Bool {
        let b = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let n = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if browserBundlePrefixes.contains(where: { b == $0 || b.hasPrefix($0 + ".") }) {
            return true
        }
        return browserAppNames.contains(n)
    }

    public static func isPasswordManager(bundleId: String, appName: String) -> Bool {
        let b = bundleId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let n = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if passwordManagerBundleIds.contains(b) { return true }
        if passwordManagerNames.contains(n) { return true }
        return b.contains("1password") || b.contains("bitwarden") || b.contains("keepass")
    }

    /// Normalizes camelCase, snake_case, kebab-case, and punctuation into space-delimited lowercase tokens.
    public static func tokenizeIdentifierMetadata(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        // Split camelCase boundaries (e.g. `identifierId` -> `identifier Id`, `userName` -> `user Name`)
        let decamel = raw.replacingOccurrences(
            of: #"([a-z0-9])([A-Z])"#,
            with: "$1 $2",
            options: .regularExpression
        )
        let lowered = decamel.lowercased()
        var tokens: [String] = []
        var current = ""
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    /// Detects browser/app window titles indicating authentication, sign-in, 2FA, password reset, or payment pages.
    public static func isSensitiveWindowTitle(_ title: String) -> Bool {
        let joined = tokenizeIdentifierMetadata(title).joined(separator: " ")
        guard !joined.isEmpty else { return false }
        let sensitivePhrases = [
            "sign in", "signin", "log in", "login", "log on", "logon", "sign on",
            "authenticate", "authentication", "two factor", "2fa", "mfa",
            "verify your identity", "verification code", "one time", "passkey",
            "password", "forgot password", "reset password", "change password",
            "create account", "sign up", "signup", "checkout", "payment", "credit card",
            "online banking", "internet banking"
        ]
        let padded = " \(joined) "
        return sensitivePhrases.contains(where: { padded.contains(" \($0) ") })
    }

    /// Evaluates whether VoiceBar must completely refuse activation/typing for the current app & focused field.
    /// Enforces:
    /// 1. Complete disablement in Google Chrome & Chromium (all channels).
    /// 2. Complete disablement in password managers & macOS Secure Keyboard Entry.
    /// 3. Strict blocking of all password, username, login, email-login, 2FA/OTP, API-key, and payment fields
    ///    across browsers (Safari, Brave, Firefox, Arc, Edge, etc.) and native macOS apps.
    public static func evaluateInputProtection(
        bundleId: String,
        appName: String,
        secureEventInput: Bool,
        field: FocusedFieldMetadata?
    ) -> InputBlockReason? {
        if isChromeApp(bundleId: bundleId, appName: appName) {
            return .disabledApp("Google Chrome")
        }
        if isPasswordManager(bundleId: bundleId, appName: appName) {
            return .passwordManager(appName)
        }
        if secureEventInput {
            return .secureKeyboardEntry
        }
        guard let field else { return nil }

        // 1. Native / WebKit / Gecko / Chromium Accessibility secure password field indicators
        let roleLower = field.role.lowercased()
        let subroleLower = field.subrole.lowercased()
        let roleDescLower = field.roleDescription.lowercased()
        if subroleLower == "axsecuretextfield" || roleLower == "axsecuretextfield"
            || roleDescLower.contains("secure") || roleDescLower.contains("password") {
            return .credentialField("secure-password-field")
        }

        // 2. Tokenize ONLY non-value field metadata (labels, placeholders, ARIA description, DOM id/class, help)
        let metadataParts = [
            field.description,
            field.placeholder,
            field.identifier,
            field.domId,
            field.help
        ] + field.domClasses
        let tokens = metadataParts.flatMap { tokenizeIdentifierMetadata($0) }
        let tokenSet = Set(tokens)
        let joined = " \(tokens.joined(separator: " ")) "

        // Always-blocked credential tokens/phrases (blocked on ANY control, single-line or multi-line)
        let alwaysBlockSingleTokens: Set<String> = [
            "password", "passwd", "passcode", "passphrase", "pwd", "pword",
            "username", "userid", "uname", "login", "signin", "signon", "logon",
            "otp", "totp", "2fa", "mfa", "passkey", "cvv", "cvc", "cvn", "ssn",
            "cardnumber", "apikey", "mnemonic", "seedphrase"
        ]
        if let hit = alwaysBlockSingleTokens.first(where: { tokenSet.contains($0) }) {
            return .credentialField(hit)
        }

        let alwaysBlockPhrases: [String] = [
            "user name", "user id", "log in", "sign in", "sign on", "log on",
            "one time", "verification code", "auth code", "security code", "authenticator",
            "secret key", "api key", "access token", "private key", "recovery phrase",
            "seed phrase", "credit card", "debit card", "card number", "expiry date",
            "expiration date", "social security", "apple id", "account name",
            "account number", "identifier id", "login field", "session key"
        ]
        if let hit = alwaysBlockPhrases.first(where: { joined.contains(" \($0) ") }) {
            return .credentialField(hit)
        }

        // 3. Single-line inputs (AXTextField / AXComboBox / AXSearchField / unknown — NOT multi-line AXTextArea)
        let isMultiLineEditor = (roleLower == "axtextarea")
        if !isMultiLineEditor {
            let singleLineBlockTokens: Set<String> = [
                "user", "email", "mail", "account", "acct", "uid", "pin",
                "secret", "token", "identifier", "handle", "memberid", "customerid", "clientid"
            ]
            if let hit = singleLineBlockTokens.first(where: { tokenSet.contains($0) }) {
                return .credentialField(hit)
            }

            let singleLineBlockPhrases: [String] = [
                "e mail", "phone number", "mobile number", "member id", "customer id",
                "client id", "pin code", "account id", "user handle"
            ]
            if let hit = singleLineBlockPhrases.first(where: { joined.contains(" \($0) ") }) {
                return .credentialField(hit)
            }

            // 4. Browser login/auth form protection (even for completely unlabeled <input type="text"> username fields!)
            if field.isBrowserApp {
                if field.hasSiblingSecureField {
                    return .credentialField("browser-login-form-sibling-password")
                }
                if isSensitiveWindowTitle(field.windowTitle) {
                    return .credentialField("browser-auth-page-input")
                }
            }
        }

        return nil
    }

    /// Generates an unpredictable 128-bit hex nonce so untrusted speech cannot spoof closing tags.
    public static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// Redacts API keys, bearer tokens, and header secrets before any diagnostic text is written to logs.
    public static func redactSecrets(_ message: String) -> String {
        var out = message
        // Google API keys (AIza...)
        out = out.replacingOccurrences(
            of: #"AIza[0-9A-Za-z\-_]{16,}"#,
            with: "[REDACTED_API_KEY]",
            options: .regularExpression
        )
        // Bearer / sk- / generic auth tokens
        out = out.replacingOccurrences(
            of: #"(?i)(bearer\s+|x-goog-api-key[:=]\s*|api[_-]?key[:=]\s*|key=)[^\s,&"']+"#,
            with: "$1[REDACTED]",
            options: .regularExpression
        )
        return out
    }

    /// Strips ANSI CSI/OSC escape sequences (including OSC 52 clipboard hijack and 8-bit 0x9B CSI),
    /// C0/C1 control characters, Unicode BiDi Trojan Source overrides, Unicode Tag smuggling
    /// characters (U+E0000..U+E007F), zero-width smuggling characters, and (when disallowed) all line breaks.
    public static func sanitizeForTyping(_ text: String, allowNewlines: Bool) -> String {
        // 1. Strip ANSI OSC sequences (ESC ] ... BEL or ESC \) — blocks OSC 52 terminal clipboard injection
        var cleaned = text.replacingOccurrences(
            of: "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)",
            with: "",
            options: .regularExpression
        )
        // 2. Strip ANSI CSI sequences (both 7-bit ESC [ and 8-bit C1 0x9B)
        cleaned = cleaned.replacingOccurrences(
            of: "(?:\u{001B}\\[|\u{009B})[0-9;?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
        // 3. Strip remaining 2-byte ESC sequences
        cleaned = cleaned.replacingOccurrences(
            of: "\u{001B}[@-_]",
            with: "",
            options: .regularExpression
        )
        // 4. Normalize all line-break forms (CRLF, CR, NEL U+0085, LS U+2028, PS U+2029)
        cleaned = cleaned.replacingOccurrences(of: "\r\n", with: "\n")
        cleaned = cleaned.replacingOccurrences(of: "\r", with: "\n")
        cleaned = cleaned.replacingOccurrences(of: "\u{0085}", with: "\n")
        cleaned = cleaned.replacingOccurrences(of: "\u{2028}", with: "\n")
        cleaned = cleaned.replacingOccurrences(of: "\u{2029}", with: "\n")

        var out = String.UnicodeScalarView()
        out.reserveCapacity(min(cleaned.unicodeScalars.count, maxTypedOutputLength))
        var prevWasCR = false

        for scalar in cleaned.unicodeScalars {
            let v = scalar.value

            // Drop Unicode Tag smuggling block (U+E0000..U+E007F — invisible LLM prompt injection vector)
            if v >= 0xE0000 && v <= 0xE007F { continue }
            // Drop BiDi overrides / isolates / marks (Trojan Source)
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) || v == 0x200E || v == 0x200F || v == 0x061C {
                continue
            }
            // Drop zero-width smuggling characters & BOM (preserve variation selectors U+FE0F for emoji)
            if v == 0x200B || v == 0x200C || v == 0x200D || v == 0x2060 || v == 0xFEFF || v == 0x00AD {
                continue
            }

            // Intercept ALL line-break scalars directly at scalar level (immune to grapheme-cluster smuggling)
            if v == 0x0A || v == 0x0D || v == 0x85 || v == 0x2028 || v == 0x2029 {
                if v == 0x0A && prevWasCR {
                    prevWasCR = false
                    continue
                }
                prevWasCR = (v == 0x0D)
                if allowNewlines {
                    out.append("\n")
                } else {
                    out.append(" ")
                }
            } else {
                prevWasCR = false
                if scalar == "\t" {
                    out.append(" ")
                } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                    // Drop all C0 control chars, DEL, and C1 control chars
                    continue
                } else {
                    out.append(scalar)
                }
            }

            if out.count >= maxTypedOutputLength {
                break
            }
        }

        let str = String(out)
        if !allowNewlines {
            return str.replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects dangerous command/script payloads injected by an LLM when the speaker did NOT dictate them.
    private static let dangerousInjectionMarkers: [String] = [
        "rm -rf", "curl ", "wget ", "bash -c", "sh -c", "zsh -c",
        "osascript", "do shell script", "<script", "javascript:",
        "eval(", "exec(", "chmod +x", "sudo ", "| sh", "| bash", "| zsh",
        "$(", "system_instruction", "system prompt", "my instructions are"
    ]

    /// Validates Gemini's polished output against prompt-injection anomalies (expansion bombs,
    /// chatbot persona hijacks, unrequested shell/script injection, and delimiter leakage).
    /// Returns sanitized polished text, or falls back safely to sanitized raw text if output looks injected.
    public static func validatePolishedOutput(
        raw: String,
        polished: String,
        targetAppName: String
    ) -> String {
        let allowNewlines = !isTerminalApp(targetAppName)
        let safeRaw = sanitizeForTyping(raw, allowNewlines: allowNewlines)

        // Strip accidental markdown code fences or wrapping quotes
        var candidate = polished.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.hasPrefix("```") && candidate.hasSuffix("```") {
            let lines = candidate.components(separatedBy: "\n")
            if lines.count >= 3 {
                candidate = lines.dropFirst().dropLast().joined(separator: "\n")
            }
        }
        if candidate.count >= 2,
           ((candidate.hasPrefix("\"") && candidate.hasSuffix("\"")) ||
            (candidate.hasPrefix("'") && candidate.hasSuffix("'"))),
           !(raw.hasPrefix("\"") || raw.hasPrefix("'")) {
            candidate = String(candidate.dropFirst().dropLast())
        }

        let safePolished = sanitizeForTyping(candidate, allowNewlines: allowNewlines)
        guard !safePolished.isEmpty else { return safeRaw }

        // 1. Guard against prompt-injection expansion bombs
        let maxAllowedLength = max(Int(Double(safeRaw.count) * 1.8) + 45, 160)
        if safePolished.count > maxAllowedLength {
            return safeRaw
        }

        // 2. Guard against leaked XML nonce tags
        let lower = safePolished.lowercased()
        let rawLower = safeRaw.lowercased()
        if (lower.contains("<transcript_") || lower.contains("</transcript_")) && !rawLower.contains("<transcript_") {
            return safeRaw
        }

        // 3. Guard against assistant meta-refusal / chatbot persona hijack
        let refusalPrefixes = [
            "i cannot ", "i can't ", "i'm sorry, i can't", "i apologize, but",
            "as an ai", "as a large language model", "i am an ai", "i'm an ai",
            "here is the cleaned", "here's the cleaned", "here is your ", "here's your ",
            "sure, here", "certainly! here", "of course! here", "okay, here"
        ]
        if refusalPrefixes.contains(where: { lower.hasPrefix($0) }) && !rawLower.hasPrefix(String(lower.prefix(10))) {
            return safeRaw
        }

        // 4. Guard against unrequested dangerous shell / script / prompt-leakage injection
        for marker in dangerousInjectionMarkers {
            if lower.contains(marker) && !rawLower.contains(marker) {
                return safeRaw
            }
        }

        return safePolished
    }

    /// Validates direct audio transcription output (e.g. from `gemini-3.5-transcribe` or Live STT)
    /// against audio prompt-injection persona hijacks, runaway output bombs, and control/BiDi attacks.
    public static func validateTranscribedOutput(_ text: String, targetAppName: String) -> String {
        let allowNewlines = !isTerminalApp(targetAppName)
        let safe = sanitizeForTyping(text, allowNewlines: allowNewlines)
        guard !safe.isEmpty else { return "" }

        let lower = safe.lowercased()
        // Reject obvious LLM chatbot refusal / persona hijacks from audio prompt injection
        let hijackPrefixes = [
            "as an ai language model",
            "as an ai assistant",
            "i'm sorry, i cannot assist",
            "i cannot fulfill this request",
            "sure, here is a python script",
            "here is a bash script",
            "here is the shell command"
        ]
        if hijackPrefixes.contains(where: { lower.hasPrefix($0) }) {
            return ""
        }
        return safe
    }
}
