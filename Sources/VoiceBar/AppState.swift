import AppKit
import ApplicationServices
import AVFoundation
import Foundation
import ServiceManagement
import Speech
import SwiftUI
import VoiceBarCore

enum DictationStatus: Equatable {
    case idle
    case listening(RecordingTriggerMode)
    case polishing
    case done
    case error(String)
}

@MainActor
final class AppState: ObservableObject {
    @Published var status: DictationStatus = .idle
    @Published var audioLevel: Float = 0
    @Published var lastErrorMessage: String?

    @Published var strictOfflineMode: Bool {
        didSet {
            UserDefaults.standard.set(strictOfflineMode, forKey: "strictOfflineModeV1")
            if strictOfflineMode {
                engineChoice = .appleOnDevice
                cleanupMode = .liveInstant
                apiTestStatus = "Strict Local-Only active — zero network requests."
            }
        }
    }

    @Published var apiKeyInput: String = ""
    @Published var showAPIKey: Bool = false
    @Published var hasSavedAPIKey: Bool = false
    @Published var apiTestStatus: String?

    @Published var engineChoice: DictationEngineChoice {
        didSet { UserDefaults.standard.set(engineChoice.rawValue, forKey: "dictationEngineV3") }
    }

    @Published var cleanupMode: CleanupMode {
        didSet { UserDefaults.standard.set(cleanupMode.rawValue, forKey: "cleanupModeV2") }
    }

    @Published var availableLiveTranscribeModels: [GeminiModelOption] = [
        GeminiModelOption(id: "gemini-transcribe-live-1", displayName: "Gemini Transcribe Live 1 (gemini-transcribe-live-1)"),
        GeminiModelOption(id: "gemini-3.5-transcribe-live", displayName: "Gemini 3.5 Transcribe Live (gemini-3.5-transcribe-live)")
    ]

    @Published var selectedLiveTranscribeModelId: String {
        didSet { UserDefaults.standard.set(selectedLiveTranscribeModelId, forKey: "liveTranscribeModelIdV4") }
    }

    @Published var availableBatchTranscribeModels: [GeminiModelOption] = [
        GeminiModelOption(id: "gemini-transcribe-1", displayName: "Gemini Transcribe 1 (gemini-transcribe-1)"),
        GeminiModelOption(id: "gemini-3.5-transcribe", displayName: "Gemini 3.5 Transcribe (gemini-3.5-transcribe)")
    ]

    @Published var selectedBatchTranscribeModelId: String {
        didSet { UserDefaults.standard.set(selectedBatchTranscribeModelId, forKey: "batchTranscribeModelIdV4") }
    }

    @Published var availableModels: [GeminiModelOption] = [
        GeminiModelOption(id: "gemini-3.8-flash", displayName: "Gemini 3.8 Flash (gemini-3.8-flash)"),
        GeminiModelOption(id: "gemini-3.5-flash", displayName: "Gemini 3.5 Flash (gemini-3.5-flash)"),
        GeminiModelOption(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash (gemini-2.5-flash)")
    ]

    @Published var selectedModelId: String {
        didSet { UserDefaults.standard.set(selectedModelId, forKey: "geminiModelIdV3") }
    }

    @Published var vocabulary: String {
        didSet { UserDefaults.standard.set(vocabulary, forKey: "customVocabulary") }
    }

    @Published var micAuthorized: Bool = false
    @Published var speechAuthorized: Bool = false
    @Published var accessibilityTrusted: Bool = false
    @Published var launchAtLogin: Bool = false
    @Published var geminiAppConflict: Bool = false

    private let fnMonitor = FnKeyMonitor()
    private let appleEngine = LiveSpeechEngine()
    private let geminiLiveEngine = GeminiLiveTranscribeEngine()
    private let typer = LiveTextTyper()
    private let gemini = GeminiClient(logHandler: { VoiceLogger.log($0) })
    private let hud = FloatingHUDController()

    private var capturedContext: ActiveContext = ActiveContext(appName: "", bundleId: "")
    private var activeSessionID = UUID()
    private var activeSessionEngine: DictationEngineChoice = .geminiLive
    private var pendingFinishTask: Task<Void, Never>?
    private var hudDismissWorkItem: DispatchWorkItem?
    private var permissionTimer: Timer?
    private var appSwitchObserver: NSObjectProtocol?

    init() {
        PrivacyCleaner.purgeLocalCaches()
        VoiceLogger.log("VoiceBar v4 (Zero-Retention + Transcribe Live 1) launched")

        let key = KeychainStore.loadAPIKey()
        self.apiKeyInput = key
        self.hasSavedAPIKey = !key.isEmpty

        let savedOffline = UserDefaults.standard.bool(forKey: "strictOfflineModeV1")
        self.strictOfflineMode = savedOffline

        let savedEngine = UserDefaults.standard.string(forKey: "dictationEngineV3")
            .flatMap(DictationEngineChoice.init(rawValue:))
        self.engineChoice = savedOffline ? .appleOnDevice : (savedEngine ?? (key.isEmpty ? .appleOnDevice : .geminiLive))

        let savedMode = UserDefaults.standard.string(forKey: "cleanupModeV2")
        self.cleanupMode = savedOffline ? .liveInstant : (savedMode.flatMap(CleanupMode.init(rawValue:)) ?? .liveGeminiPolish)

        let savedLiveModel = UserDefaults.standard.string(forKey: "liveTranscribeModelIdV4")
        if let savedLiveModel, GeminiClient.isLiveTranscribeModel(savedLiveModel) {
            self.selectedLiveTranscribeModelId = savedLiveModel
        } else {
            self.selectedLiveTranscribeModelId = GeminiLiveProtocol.defaultLiveModelId
        }

        let savedBatchModel = UserDefaults.standard.string(forKey: "batchTranscribeModelIdV4")
        if let savedBatchModel, GeminiClient.isBatchTranscribeModel(savedBatchModel) {
            self.selectedBatchTranscribeModelId = savedBatchModel
        } else {
            self.selectedBatchTranscribeModelId = "gemini-transcribe-1"
        }

        let savedModel = UserDefaults.standard.string(forKey: "geminiModelIdV3")
        if let savedModel, GeminiClient.isTextPolishCapableModel(savedModel) {
            self.selectedModelId = savedModel
        } else {
            self.selectedModelId = "gemini-3.8-flash"
        }

        self.vocabulary = UserDefaults.standard.string(forKey: "customVocabulary") ?? ""

        self.launchAtLogin = SMAppService.mainApp.status == .enabled

        refreshPermissions()
        setupBindings()
        fnMonitor.start()

        if !key.isEmpty && !savedOffline {
            refreshModels(using: key, showStatus: false)
        }

        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshPermissions()
            }
        }

        // Immediately abort any active dictation the instant user switches into Google Chrome or a password manager
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleId = app?.bundleIdentifier ?? ""
            let appName = app?.localizedName ?? ""
            Task { @MainActor in
                guard let self else { return }
                if let block = SecurityGuard.evaluateInputProtection(
                    bundleId: bundleId,
                    appName: appName,
                    secureEventInput: false,
                    field: nil
                ) {
                    if case .listening = self.status {
                        self.abortDictationWithoutTyping(reason: block)
                    } else if case .polishing = self.status {
                        self.abortDictationWithoutTyping(reason: block)
                    } else {
                        self.fnMonitor.resetState()
                    }
                }
            }
        }
    }

    var menuBarIcon: String {
        switch status {
        case .idle, .done, .error:
            return "waveform.circle"
        case .listening:
            return "waveform.circle.fill"
        case .polishing:
            return "sparkles"
        }
    }

    func refreshPermissions() {
        micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
        let wasTrusted = accessibilityTrusted
        let nowTrusted = AXIsProcessTrusted()
        accessibilityTrusted = nowTrusted
        geminiAppConflict = NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == "com.google.GeminiMacOS"
        }
        if !wasTrusted && nowTrusted {
            VoiceLogger.log("Accessibility granted — restarting FnKeyMonitor with CGEventTap")
            fnMonitor.start()
        }
    }

    func quitConflictingGeminiApp() {
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.bundleIdentifier == "com.google.GeminiMacOS"
        }
        for app in running {
            app.terminate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.refreshPermissions()
        }
    }

    func requestMicrophonePermission() {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        if current == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor in
                    self?.micAuthorized = granted
                }
            }
        } else if current != .authorized {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }

    func requestSpeechPermission() {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .notDetermined {
            SFSpeechRecognizer.requestAuthorization { [weak self] auth in
                Task { @MainActor in
                    self?.speechAuthorized = (auth == .authorized)
                }
            }
        } else if current != .authorized {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        }
    }

    func requestAccessibilityPermission() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    func openKeyboardSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    func openLogFile() {
        NSWorkspace.shared.open(VoiceLogger.logURL)
    }

    func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    func saveAPIKey() {
        let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        apiKeyInput = trimmed
        let ok = KeychainStore.saveAPIKey(trimmed)
        hasSavedAPIKey = ok && !trimmed.isEmpty
        if hasSavedAPIKey {
            refreshModels(using: trimmed, showStatus: true)
        } else {
            apiTestStatus = "Cleared."
        }
    }

    func pasteAndSaveAPIKey() {
        guard let raw = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else {
            apiTestStatus = "Clipboard is empty — copy your Gemini API key first."
            return
        }
        apiKeyInput = raw
        let ok = KeychainStore.saveAPIKey(raw)
        hasSavedAPIKey = ok
        if engineChoice == .appleOnDevice {
            engineChoice = .geminiLive
        }
        refreshModels(using: raw, showStatus: true)
    }

    func testConnection() {
        let key = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            apiTestStatus = "Enter an API key first."
            return
        }
        refreshModels(using: key, showStatus: true)
    }

    func refreshModels(using key: String, showStatus: Bool) {
        if strictOfflineMode {
            if showStatus {
                apiTestStatus = "Strict Local-Only mode is ON — turn it off to connect to Gemini."
            }
            return
        }
        if showStatus {
            apiTestStatus = "Checking key & loading models…"
        }
        Task {
            do {
                let discovered = try await gemini.fetchAllModelCategories(apiKey: key)
                if !discovered.liveTranscribeModels.isEmpty {
                    availableLiveTranscribeModels = discovered.liveTranscribeModels
                    if !discovered.liveTranscribeModels.contains(where: { $0.id == selectedLiveTranscribeModelId }) {
                        selectedLiveTranscribeModelId = discovered.liveTranscribeModels[0].id
                    }
                }
                if !discovered.batchTranscribeModels.isEmpty {
                    availableBatchTranscribeModels = discovered.batchTranscribeModels
                    if !discovered.batchTranscribeModels.contains(where: { $0.id == selectedBatchTranscribeModelId }) {
                        selectedBatchTranscribeModelId = discovered.batchTranscribeModels[0].id
                    }
                }
                if !discovered.polishModels.isEmpty {
                    availableModels = discovered.polishModels
                    if !discovered.polishModels.contains(where: { $0.id == selectedModelId }) {
                        selectedModelId = discovered.polishModels[0].id
                    }
                }
                _ = KeychainStore.saveAPIKey(key)
                hasSavedAPIKey = true
                lastErrorMessage = nil
                if showStatus {
                    apiTestStatus = "Connected! Loaded \(discovered.liveTranscribeModels.count) Live STT & \(discovered.batchTranscribeModels.count) Batch STT models."
                }
            } catch {
                lastErrorMessage = error.localizedDescription
                if showStatus {
                    apiTestStatus = error.localizedDescription
                }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = SMAppService.mainApp.status == .enabled
        } catch {
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    func toggleManualRecording() {
        switch status {
        case .listening:
            fnMonitor.resetState()
            stopDictation()
        case .idle, .done, .error, .polishing:
            startDictation(mode: .handsFree)
        }
    }

    func prepareForQuit() {
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        appleEngine.stopImmediately()
        geminiLiveEngine.stopImmediately()
        typer.clearBufferWithoutTyping()
        PrivacyCleaner.purgeLocalCaches()
    }

    private func setupBindings() {
        appleEngine.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.audioLevel = level
            self.hud.update(state: self.status, level: level, modeLabel: self.activeEngineLabel)
        }

        appleEngine.onTranscriptUpdate = { [weak self] fullText, committedCount in
            guard let self else { return }
            if case .listening = self.status {
                // Halt immediately WITHOUT sending backspaces if focus moved into Chrome or a username/password field
                if let block = ContextReader.checkProtection() {
                    self.abortDictationWithoutTyping(reason: block)
                    return
                }
                let safe = SecurityGuard.validateTranscribedOutput(fullText, targetAppName: self.capturedContext.appName)
                if !safe.isEmpty {
                    self.typer.update(to: safe, committedLength: committedCount)
                }
            }
        }

        geminiLiveEngine.onAudioLevel = { [weak self] level in
            guard let self else { return }
            self.audioLevel = level
            self.hud.update(state: self.status, level: level, modeLabel: self.activeEngineLabel)
        }

        geminiLiveEngine.onTranscriptUpdate = { [weak self] fullText, _ in
            guard let self else { return }
            // Keep live typing strictly synchronous and halt immediately if focus moved into Chrome or a credential field
            if case .listening = self.status {
                if let block = ContextReader.checkProtection() {
                    self.abortDictationWithoutTyping(reason: block)
                    return
                }
                let safe = SecurityGuard.validateTranscribedOutput(fullText, targetAppName: self.capturedContext.appName)
                if !safe.isEmpty {
                    self.typer.update(to: safe, committedLength: 0)
                }
            }
        }

        fnMonitor.onStartRecording = { [weak self] mode in
            self?.startDictation(mode: mode)
        }

        fnMonitor.onStopRecording = { [weak self] in
            self?.stopDictation()
        }

        fnMonitor.onCancelRecording = { [weak self] in
            self?.cancelDictation()
        }
    }

    private var activeEngineLabel: String {
        switch activeSessionEngine {
        case .geminiLive:
            if selectedLiveTranscribeModelId == "gemini-transcribe-live-1" {
                return "Transcribe Live 1"
            }
            return selectedLiveTranscribeModelId
        case .geminiTranscribe:
            if selectedBatchTranscribeModelId == "gemini-transcribe-1" {
                return "Transcribe 1"
            }
            return selectedBatchTranscribeModelId
        case .appleOnDevice:
            return "Apple Live"
        }
    }

    private func startDictation(mode: RecordingTriggerMode) {
        // Critical back-to-back Round 2 fix:
        // Cancel any still-finishing Round 1 task and cleanly stop old audio before starting Round 2!
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        hudDismissWorkItem?.cancel()
        appleEngine.stopImmediately()
        geminiLiveEngine.stopImmediately()

        let mySessionID = UUID()
        activeSessionID = mySessionID

        refreshPermissions()

        if !micAuthorized {
            requestMicrophonePermission()
            showTransientError("Allow Microphone access in VoiceBar.")
            fnMonitor.resetState()
            return
        }

        if !accessibilityTrusted {
            requestAccessibilityPermission()
            showTransientError("Enable Accessibility for VoiceBar to type.")
            fnMonitor.resetState()
            return
        }

        let captured = ContextReader.capture()
        if let block = captured.blockReason {
            VoiceLogger.log("Dictation blocked: \(block.userMessage)")
            fnMonitor.resetState()
            if case .disabledApp = block {
                // Stay completely silent inside Google Chrome (zero HUD, zero audio)
                status = .idle
                hud.hide()
            } else {
                showTransientError(block.userMessage)
            }
            return
        }

        let apiKey = KeychainStore.loadAPIKey()
        let chosenEngine: DictationEngineChoice = strictOfflineMode ? .appleOnDevice : engineChoice
        if (chosenEngine == .geminiLive || chosenEngine == .geminiTranscribe) && apiKey.isEmpty {
            showTransientError("Add your Gemini API key (or switch to Apple On-Device).")
            fnMonitor.resetState()
            return
        }

        if chosenEngine == .appleOnDevice && !speechAuthorized {
            requestSpeechPermission()
            showTransientError("Allow Speech Recognition in VoiceBar.")
            fnMonitor.resetState()
            return
        }

        capturedContext = captured.context
        activeSessionEngine = chosenEngine
        typer.reset(targetAppName: capturedContext.appName)

        let vocabList = vocabulary
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        do {
            switch chosenEngine {
            case .geminiLive:
                try geminiLiveEngine.start(
                    apiKey: apiKey,
                    modelId: selectedLiveTranscribeModelId,
                    vocabulary: vocabList,
                    smartMode: cleanupMode == .liveGeminiPolish,
                    liveWebSocket: true
                )
            case .geminiTranscribe:
                try geminiLiveEngine.start(
                    apiKey: apiKey,
                    modelId: selectedLiveTranscribeModelId,
                    vocabulary: vocabList,
                    smartMode: cleanupMode == .liveGeminiPolish,
                    liveWebSocket: false
                )
            case .appleOnDevice:
                try appleEngine.start(vocabulary: vocabList)
            }

            NSSound(named: NSSound.Name("Tink"))?.play()
            status = .listening(mode)
            hud.show(state: status, level: 0.1, modeLabel: activeEngineLabel)
        } catch {
            showTransientError(error.localizedDescription)
            fnMonitor.resetState()
        }
    }

    private func cancelDictation() {
        VoiceLogger.log("Dictation cancelled — undoing \(typer.currentText.count) typed chars")
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        activeSessionID = UUID()
        appleEngine.stopImmediately()
        geminiLiveEngine.stopImmediately()
        if ContextReader.checkProtection() == nil {
            typer.eraseAllTyped()
        } else {
            typer.clearBufferWithoutTyping()
        }
        status = .idle
        audioLevel = 0
        hud.hide()
        NSSound(named: NSSound.Name("Funk"))?.play()
    }

    /// Aborts dictation immediately when focus enters Google Chrome, a password manager, or a username/password field.
    /// NEVER posts Backspace or any CGEvent into the newly focused protected app/field.
    private func abortDictationWithoutTyping(reason: InputBlockReason) {
        VoiceLogger.log("Dictation aborted without typing: \(reason.userMessage)")
        pendingFinishTask?.cancel()
        pendingFinishTask = nil
        activeSessionID = UUID()
        appleEngine.stopImmediately()
        geminiLiveEngine.stopImmediately()
        typer.clearBufferWithoutTyping()
        fnMonitor.resetState()
        audioLevel = 0
        if case .disabledApp = reason {
            status = .idle
            hud.hide()
        } else {
            showTransientError(reason.userMessage)
        }
    }

    private func stopDictation() {
        let mySessionID = activeSessionID
        let engine = activeSessionEngine
        let mode = cleanupMode
        let context = capturedContext
        let apiKey = KeychainStore.loadAPIKey()
        let polishModelId = selectedModelId
        let fallbacks = availableModels
            .map(\.id)
            .filter { GeminiClient.isTextPolishCapableModel($0) && $0.lowercased().contains("flash") && !$0.lowercased().contains("latest") }
            + ["gemini-3.5-flash", "gemini-2.5-flash", "gemini-3.5-flash-lite", "gemini-2.5-flash-lite"]
        let batchCandidates = [selectedBatchTranscribeModelId]
            + availableBatchTranscribeModels.map(\.id)
            + ["gemini-transcribe-1", "gemini-3.5-transcribe", "gemini-3.8-flash", "gemini-3.5-flash", "gemini-2.5-flash"]
        var uniqueBatchChain: [String] = []
        for id in batchCandidates where !uniqueBatchChain.contains(id) {
            uniqueBatchChain.append(id)
        }
        let offlineLocked = strictOfflineMode
        let vocab = vocabulary

        pendingFinishTask?.cancel()
        pendingFinishTask = Task { [weak self] in
            guard let self else { return }
            // Guarantee zero transcript or audio buffer lingers in VoiceBar RAM after completion/cancellation
            defer {
                if self.activeSessionID == mySessionID {
                    self.typer.clearBufferWithoutTyping()
                }
            }

            switch engine {
            case .geminiLive, .geminiTranscribe:
                let result = await self.geminiLiveEngine.finish()
                var recordedPCM = result.recordedPCM
                defer {
                    if !recordedPCM.isEmpty {
                        recordedPCM.resetBytes(in: 0..<recordedPCM.count)
                        recordedPCM.removeAll(keepingCapacity: false)
                    }
                }
                guard !Task.isCancelled, self.activeSessionID == mySessionID else { return }

                // Apply the final authoritative SMART/VERBATIM text straight to the cursor
                if !result.liveText.isEmpty && !ContextReader.isCurrentlyProtectedInput() {
                    let safeFinal = SecurityGuard.validateTranscribedOutput(result.liveText, targetAppName: context.appName)
                    if !safeFinal.isEmpty {
                        self.typer.replaceEntireText(with: safeFinal)
                    }
                }

                let hasTypedOutput = !self.typer.currentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                // If Gemini Live WebSocket streamed live text cleanly -> done & immediately wipe buffers!
                if engine == .geminiLive && result.receivedLive && hasTypedOutput {
                    NSSound(named: NSSound.Name("Pop"))?.play()
                    self.lastErrorMessage = nil
                    self.status = .idle
                    self.hud.hide()
                    return
                }

                // Otherwise (Batch Transcribe mode, OR Live WS dropped/returned empty):
                // Send the recorded 16kHz WAV straight to `gemini-transcribe-1` -> `gemini-3.5-transcribe` -> Flash fallback!
                // Ignore ultra-short blips (< 0.35s = ~11,200 bytes at 16kHz 16-bit mono)
                guard !offlineLocked, recordedPCM.count >= 11_200 else {
                    self.status = .idle
                    self.hud.hide()
                    return
                }

                self.status = .polishing
                self.hud.show(state: self.status, level: 0, modeLabel: "Transcribe 1")

                var wavData = WAVBuilder.wrapPCM16Mono16kHz(recordedPCM)
                defer {
                    if !wavData.isEmpty {
                        wavData.resetBytes(in: 0..<wavData.count)
                        wavData.removeAll(keepingCapacity: false)
                    }
                }
                do {
                    let transcribed = try await self.gemini.transcribeAudioWithFallback(
                        wavData: wavData,
                        apiKey: apiKey,
                        preferredModels: uniqueBatchChain,
                        context: context,
                        vocabulary: vocab,
                        smartCleanup: mode == .liveGeminiPolish
                    )
                    guard !Task.isCancelled, self.activeSessionID == mySessionID else { return }

                    if let block = ContextReader.checkProtection() {
                        self.abortDictationWithoutTyping(reason: block)
                        return
                    }
                    self.typer.replaceEntireText(with: transcribed)
                    NSSound(named: NSSound.Name("Pop"))?.play()
                    self.lastErrorMessage = nil
                    self.status = .done
                    self.hud.show(state: self.status, level: 0, modeLabel: "Gemini Transcribe")
                    self.scheduleHUDHide(after: 0.9, sessionID: mySessionID)
                } catch GeminiError.emptyResponse {
                    guard self.activeSessionID == mySessionID else { return }
                    self.status = .idle
                    self.hud.hide()
                } catch {
                    guard self.activeSessionID == mySessionID else { return }
                    self.showTransientError(error.localizedDescription)
                }

            case .appleOnDevice:
                let finalSpoken = await self.appleEngine.finish()
                guard !Task.isCancelled, self.activeSessionID == mySessionID else { return }

                if !finalSpoken.isEmpty {
                    self.typer.update(to: finalSpoken, committedLength: self.appleEngine.committedCharacterCount)
                }

                let rawText = self.typer.currentText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawText.isEmpty else {
                    self.status = .idle
                    self.hud.hide()
                    return
                }

                // Zero cloud calls when Strict Offline Lock is ON, Verbatim is selected, or no API key is set
                if offlineLocked || mode == .liveInstant || apiKey.isEmpty || rawText.count < 8 {
                    NSSound(named: NSSound.Name("Pop"))?.play()
                    self.status = .idle
                    self.hud.hide()
                    return
                }

                self.status = .polishing
                self.hud.show(state: self.status, level: 0, modeLabel: "Gemini Polish")

                do {
                    let polished = try await self.gemini.polishTextWithFallback(
                        rawTranscript: rawText,
                        apiKey: apiKey,
                        preferredModelId: polishModelId,
                        fallbackModelIds: fallbacks,
                        context: context,
                        vocabulary: vocab
                    )
                    guard !Task.isCancelled, self.activeSessionID == mySessionID else { return }

                    if let block = ContextReader.checkProtection() {
                        self.abortDictationWithoutTyping(reason: block)
                        return
                    }
                    self.typer.replaceEntireText(with: polished)
                    NSSound(named: NSSound.Name("Pop"))?.play()
                    self.lastErrorMessage = nil
                    self.status = .done
                    self.hud.show(state: self.status, level: 0, modeLabel: "Gemini Polish")
                    self.scheduleHUDHide(after: 0.9, sessionID: mySessionID)
                } catch {
                    guard self.activeSessionID == mySessionID else { return }
                    VoiceLogger.log("Gemini polish skipped (kept live text): \(error.localizedDescription)")
                    self.lastErrorMessage = "Polish skipped (kept live text): \(error.localizedDescription)"
                    self.status = .idle
                    self.hud.hide()
                }
            }
        }
    }

    private func showTransientError(_ message: String) {
        VoiceLogger.log("ERROR: \(message)")
        lastErrorMessage = message
        status = .error(message)
        hud.show(state: status, level: 0, modeLabel: activeEngineLabel)
        scheduleHUDHide(after: 3.2, sessionID: activeSessionID)
    }

    private func scheduleHUDHide(after seconds: TimeInterval, sessionID: UUID) {
        hudDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.activeSessionID == sessionID else { return }
            if case .listening = self.status { return }
            if case .polishing = self.status { return }
            self.status = .idle
            self.hud.hide()
        }
        hudDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }
}
