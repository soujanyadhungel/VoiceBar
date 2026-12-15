import SwiftUI
import VoiceBarCore

struct MenuBarView: View {
    @ObservedObject var state: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                // Header
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("VoiceBar")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Hold Fn/🌐 to talk · Double-tap hands-free")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(action: { state.toggleManualRecording() }) {
                        Label(
                            isListening ? "Stop" : "Dictate",
                            systemImage: isListening ? "stop.fill" : "mic.fill"
                        )
                        .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isListening ? .red : Color(red: 0.72, green: 0.525, blue: 0.043))
                    .controlSize(.small)
                }

                Divider()

                // Privacy / Zero-Retention Banner + Strict Offline Lock
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: $state.strictOfflineMode) {
                        HStack(spacing: 5) {
                            Image(systemName: state.strictOfflineMode ? "lock.shield.fill" : "shield.lefthalf.filled")
                                .foregroundStyle(isFullyLocalOffline ? .green : .orange)
                                .font(.system(size: 11.5))
                            Text("Strict Local-Only (Zero Cloud / Zero Google)")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                    }
                    .toggleStyle(.checkbox)

                    Text(privacyNotice)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .background((isFullyLocalOffline ? Color.green : Color.orange).opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: 6))

                // Speech-to-Text Engine Picker
                VStack(alignment: .leading, spacing: 6) {
                    Text("Speech-to-Text Engine")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("Engine", selection: $state.engineChoice) {
                        ForEach(DictationEngineChoice.allCases) { engine in
                            Text(engine.rawValue).tag(engine)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(state.strictOfflineMode)

                    if state.engineChoice == .geminiLive {
                        Picker("Live STT Model", selection: $state.selectedLiveTranscribeModelId) {
                            ForEach(state.availableLiveTranscribeModels) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(state.strictOfflineMode)
                    } else if state.engineChoice == .geminiTranscribe {
                        Picker("Batch STT Model", selection: $state.selectedBatchTranscribeModelId) {
                            ForEach(state.availableBatchTranscribeModels) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                        .disabled(state.strictOfflineMode)
                    }

                    Text(engineDescription)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                // Cleanup style
                VStack(alignment: .leading, spacing: 6) {
                    Text("Formatting")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Picker("Cleanup Mode", selection: $state.cleanupMode) {
                        Text("Smart Cleanup").tag(CleanupMode.liveGeminiPolish)
                        Text("Verbatim").tag(CleanupMode.liveInstant)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(state.strictOfflineMode)
                }

                if state.geminiAppConflict {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                                .font(.system(size: 11))
                            Text("Fn Key Conflict: Gemini Mac App Running")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                        Text("Gemini.app \"Speak to Window\" also hooks Fn — causing window glow, top (×/↻) pill, and doubled text.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Quit Gemini App") { state.quitConflictingGeminiApp() }
                            .controlSize(.mini)
                    }
                    .padding(8)
                    .background(Color.orange.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                if let err = state.lastErrorMessage {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .font(.system(size: 11))
                            Text("Last Error")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.red)
                            Spacer()
                            Button("Dismiss") { state.lastErrorMessage = nil }
                                .buttonStyle(.plain)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Text(err)
                            .font(.system(size: 10.5))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(8)
                    .background(Color.red.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                Divider()

                // Permissions
                VStack(alignment: .leading, spacing: 7) {
                    Text("Permissions")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)

                    PermissionRow(
                        title: "Microphone",
                        granted: state.micAuthorized,
                        actionTitle: "Allow",
                        action: { state.requestMicrophonePermission() }
                    )

                    PermissionRow(
                        title: "Accessibility (Fn & Live Typing)",
                        granted: state.accessibilityTrusted,
                        actionTitle: "Grant",
                        action: { state.requestAccessibilityPermission() }
                    )

                    if state.engineChoice == .appleOnDevice {
                        PermissionRow(
                            title: "Speech Recognition (Apple)",
                            granted: state.speechAuthorized,
                            actionTitle: "Allow",
                            action: { state.requestSpeechPermission() }
                        )
                    }

                    HStack {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("macOS Globe / 🌐 Key")
                                .font(.system(size: 12))
                            Text("Press 🌐 key to → Do Nothing")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Keyboard…") {
                            state.openKeyboardSettings()
                        }
                        .controlSize(.mini)
                    }
                }

                Divider()

                // Gemini API Key
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Gemini API Key")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if state.hasSavedAPIKey {
                            Text("In Keychain")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.green)
                        }
                    }

                    HStack(spacing: 6) {
                        Group {
                            if state.showAPIKey {
                                TextField("AIza…", text: $state.apiKeyInput)
                            } else {
                                SecureField("Paste Gemini API key (AIza…)", text: $state.apiKeyInput)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))

                        Button(state.showAPIKey ? "Hide" : "Show") {
                            state.showAPIKey.toggle()
                        }
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        Button("Paste & Test") { state.pasteAndSaveAPIKey() }
                            .buttonStyle(.borderedProminent)
                            .tint(Color(red: 0.72, green: 0.525, blue: 0.043))
                            .controlSize(.small)
                        Button("Save") { state.saveAPIKey() }
                            .controlSize(.small)
                        Spacer()
                        Link("Get Key ↗", destination: URL(string: "https://aistudio.google.com/apikey")!)
                            .font(.system(size: 11))
                    }

                    if state.hasSavedAPIKey && state.engineChoice == .appleOnDevice {
                        Picker("Polish Model", selection: $state.selectedModelId) {
                            ForEach(state.availableModels) { m in
                                Text(m.displayName).tag(m.id)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    if let msg = state.apiTestStatus {
                        Text(msg)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }

                // Custom vocabulary
                VStack(alignment: .leading, spacing: 5) {
                    Text("Custom Vocabulary")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    TextField("Names, jargon, acronyms…", text: $state.vocabulary)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                }

                Divider()

                // Footer
                HStack {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { state.launchAtLogin },
                        set: { state.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))

                    Spacer()

                    Button("Log") { state.openLogFile() }
                        .controlSize(.small)
                    Button("Quit") {
                        state.prepareForQuit()
                        NSApplication.shared.terminate(nil)
                    }
                        .controlSize(.small)
                }
            }
            .padding(16)
        }
        .frame(width: 375, height: 590)
    }

    private var engineDescription: String {
        switch state.engineChoice {
        case .geminiLive:
            return "Streaming live at cursor via \(state.selectedLiveTranscribeModelId) over WebSocket (auto-rescues with \(state.selectedBatchTranscribeModelId) if disconnected)."
        case .geminiTranscribe:
            return "Dedicated batch speech-to-text via \(state.selectedBatchTranscribeModelId) on release — highest accuracy for long monologues."
        case .appleOnDevice:
            return "100% offline Apple Neural Engine live streaming + optional Gemini Flash polish."
        }
    }

    private var isFullyLocalOffline: Bool {
        state.strictOfflineMode || (state.engineChoice == .appleOnDevice && state.cleanupMode == .liveInstant)
    }

    private var privacyNotice: String {
        if isFullyLocalOffline {
            return "100% on-device Apple Neural Engine. Zero audio or text leaves your Mac. Completely disabled in Google Chrome, password managers, and all username/password/login fields."
        }
        return "Zero local history (RAM wiped after typing) & completely disabled in Google Chrome, password managers, and all username/password/login fields. Note: Google AI Studio Free Tier trains on cloud inputs — use Paid Tier (~$0.009/min) or Strict Local-Only above."
    }

    private var isListening: Bool {
        if case .listening = state.status { return true }
        return false
    }
}

struct PermissionRow: View {
    let title: String
    let granted: Bool
    let actionTitle: String
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
                .font(.system(size: 12.5))
            Text(title)
                .font(.system(size: 12))
            Spacer()
            if granted {
                Text("Ready")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Button(actionTitle, action: action)
                    .controlSize(.mini)
            }
        }
    }
}
