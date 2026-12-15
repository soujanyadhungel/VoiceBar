import AVFoundation
import Foundation
import Speech
import VoiceBarCore

@MainActor
final class LiveSpeechEngine {
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer?
    private var activeVocabulary: [String] = []
    private var accumulator = StreamingTranscriptAccumulator()
    private var sessionToken: UUID = UUID()

    var onTranscriptUpdate: ((String, Int) -> Void)? // (fullText, committedCount)
    var onAudioLevel: ((Float) -> Void)?

    private(set) var isRunning = false

    var currentFullText: String {
        accumulator.fullText
    }

    var committedCharacterCount: Int {
        accumulator.committedCharacterCount
    }

    func start(vocabulary: [String]) throws {
        stopImmediately()

        guard let recognizer = SFSpeechRecognizer(locale: Locale.current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")) else {
            throw NSError(
                domain: "VoiceBar.Speech",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognizer unavailable for this locale."]
            )
        }
        guard recognizer.isAvailable else {
            throw NSError(
                domain: "VoiceBar.Speech",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Speech recognizer is temporarily unavailable."]
            )
        }

        speechRecognizer = recognizer
        activeVocabulary = vocabulary
        accumulator.reset()
        sessionToken = UUID()

        // Reset AVAudioEngine cleanly so rapid back-to-back rounds always restart CoreAudio reliably
        audioEngine.reset()
        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        guard recordingFormat.sampleRate > 0 else {
            throw NSError(
                domain: "VoiceBar.Speech",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "No active microphone input format found."]
            )
        }

        startRecognitionSegment()

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak self] buffer, _ in
            let level = LiveSpeechEngine.computeRMS(buffer: buffer)
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                self.recognitionRequest?.append(buffer)
                self.onAudioLevel?(level)
            }
        }

        audioEngine.prepare()
        try audioEngine.start()
        isRunning = true

        VoiceLogger.log("LiveSpeechEngine started (onDevice=\(recognizer.supportsOnDeviceRecognition), locale=\(recognizer.locale.identifier))")
    }

    /// Starts (or seamlessly rolls over to) a fresh SFSpeechAudioBufferRecognitionRequest
    /// while keeping the AVAudioEngine mic tap alive so long 5+ line speech never drops or resets.
    private func startRecognitionSegment() {
        guard let recognizer = speechRecognizer else { return }

        recognitionTask?.cancel()
        recognitionTask = nil

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        if recognizer.supportsOnDeviceRecognition {
            request.requiresOnDeviceRecognition = true
        }
        if !activeVocabulary.isEmpty {
            request.contextualStrings = activeVocabulary
        }

        recognitionRequest = request
        let currentSession = sessionToken

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.isRunning, self.sessionToken == currentSession else { return }

                if let result {
                    let partial = result.bestTranscription.formattedString
                    let full = self.accumulator.ingest(partial: partial, isFinal: result.isFinal)
                    self.onTranscriptUpdate?(full, self.accumulator.committedCharacterCount)

                    // If Apple Speech finalized this utterance while user is STILL dictating, roll over seamlessly!
                    if result.isFinal && self.isRunning {
                        VoiceLogger.log("Speech segment finalized mid-dictation — rolling over seamlessly (committed=\(self.accumulator.committedCharacterCount) chars)")
                        self.startRecognitionSegment()
                        return
                    }
                }

                if let error {
                    let ns = error as NSError
                    // Ignore benign cancellation codes; roll over cleanly on timeout/end-of-segment while still running
                    if ns.code != 216 && ns.code != 1110 {
                        VoiceLogger.log("Speech segment ended (\(ns.code)): \(error.localizedDescription) — rolling over")
                        self.accumulator.commitActiveSegment()
                        if self.isRunning {
                            self.startRecognitionSegment()
                        }
                    }
                }
            }
        }
    }

    /// Gracefully ends audio capture and lets the recognizer emit its last buffered word (~180ms).
    /// Uses sessionToken ownership so Round 1's finish can NEVER kill Round 2!
    func finish() async -> String {
        let myToken = sessionToken
        guard isRunning else { return accumulator.fullText }

        isRunning = false
        if audioEngine.isRunning {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        recognitionRequest?.endAudio()

        try? await Task.sleep(nanoseconds: 180_000_000)

        // If Round 2 already started while we waited, DO NOT stop Round 2!
        guard self.sessionToken == myToken else { return "" }

        accumulator.commitActiveSegment()
        let finalText = accumulator.fullText
        stopImmediately()
        return finalText
    }

    func stopImmediately() {
        isRunning = false
        sessionToken = UUID()
        accumulator.reset()
        if audioEngine.isRunning {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        onAudioLevel?(0)
    }

    private nonisolated static func computeRMS(buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData?[0] else { return 0 }
        let frameLength = Int(buffer.frameLength)
        guard frameLength > 0 else { return 0 }

        var sum: Float = 0
        for i in 0..<frameLength {
            let s = channelData[i]
            sum += s * s
        }
        let rms = sqrt(sum / Float(frameLength))
        let scaled = (rms - 0.004) / 0.12
        return max(0, min(1, scaled))
    }
}
