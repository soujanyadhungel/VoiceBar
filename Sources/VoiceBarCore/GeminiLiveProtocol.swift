import Foundation

public enum DictationEngineChoice: String, CaseIterable, Identifiable, Sendable {
    case geminiLive = "Gemini Live STT"
    case geminiTranscribe = "Gemini Transcribe"
    case appleOnDevice = "Apple On-Device"

    public var id: String { rawValue }
}

public enum GeminiLiveServerEvent: Equatable, Sendable {
    case setupComplete
    case interimTranscript(String)
    case finalTranscript(String)
    case error(String)
    case ignored
}

/// Manages live streaming text for `gemini-3.5-transcribe-live`:
/// - `interimInputTranscription`: live speculative words for the current speaking turn.
/// - `inputTranscription`:
///   - In `SMART` mode: cumulative cleaned transcript for the entire session so far (replaces committed text).
///   - In `VERBATIM` mode: authoritative finalized segment for the current turn (appends to committed text).
public struct GeminiLiveTranscriptBuffer: Sendable {
    public private(set) var committedText: String = ""
    public private(set) var currentInterim: String = ""
    public let smartMode: Bool

    public init(smartMode: Bool) {
        self.smartMode = smartMode
    }

    public var displayText: String {
        if committedText.isEmpty { return currentInterim }
        if currentInterim.isEmpty { return committedText }
        return "\(committedText) \(currentInterim)"
    }

    public mutating func applyInterim(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return displayText }
        currentInterim = trimmed
        return displayText
    }

    public mutating func applyFinal(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        currentInterim = ""
        if smartMode {
            // In SMART mode, inputTranscription contains the full cumulative cleaned transcript
            committedText = trimmed
        } else if !trimmed.isEmpty {
            // In VERBATIM mode, inputTranscription contains the finalized segment for this turn
            if committedText.isEmpty {
                committedText = trimmed
            } else {
                committedText = "\(committedText) \(trimmed)"
            }
        }
        return displayText
    }
}

/// Pure, unit-tested protocol builder & parser verified against official Gemini Live Transcribe docs
/// (`gemini-transcribe-live-1` and `gemini-3.5-transcribe-live`).
public enum GeminiLiveProtocol {
    public static let webSocketURLString =
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"

    public static let defaultLiveModelId = "gemini-transcribe-live-1"
    public static let liveModelId = defaultLiveModelId

    public static func buildSetupJSON(
        modelId: String = GeminiLiveProtocol.defaultLiveModelId,
        vocabulary: [String],
        smartMode: Bool = true
    ) throws -> String {
        guard SecurityGuard.isValidModelId(modelId) else {
            throw GeminiError.invalidModelId(modelId)
        }
        var inputConfig: [String: Any] = [
            "mode": smartMode ? "SMART" : "VERBATIM",
            "languageCodes": []
        ]
        let cleanVocab = vocabulary
            .map { SecurityGuard.sanitizeForTyping($0, allowNewlines: false) }
            .filter { !$0.isEmpty }
        if !cleanVocab.isEmpty {
            // Official AudioTranscriptionConfig schema: customVocabulary is a flat string array (up to 1,000)
            inputConfig["customVocabulary"] = Array(cleanVocab.prefix(1000))
        }

        let payload: [String: Any] = [
            "setup": [
                "model": "models/\(modelId)",
                "generationConfig": [
                    "responseModalities": ["TEXT"]
                ],
                "inputAudioTranscription": inputConfig
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func buildAudioChunkJSON(pcm16Data: Data) throws -> String {
        // Official Live API WebSocket wire format: realtimeInput.audio { data, mimeType }
        let payload: [String: Any] = [
            "realtimeInput": [
                "audio": [
                    "data": pcm16Data.base64EncodedString(),
                    "mimeType": "audio/pcm;rate=16000"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func buildAudioStreamEndJSON() -> String {
        #"{"realtimeInput":{"audioStreamEnd":true}}"#
    }

    public static func parseServerMessage(_ data: Data) -> GeminiLiveServerEvent {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .ignored
        }

        if let err = json["error"] as? [String: Any],
           let msg = err["message"] as? String {
            return .error(msg)
        }

        if json["setupComplete"] != nil {
            return .setupComplete
        }

        guard let sc = json["serverContent"] as? [String: Any] else {
            return .ignored
        }

        // Low-latency speculative partial while speaker is actively talking
        if let interim = sc["interimInputTranscription"] as? [String: Any],
           let text = interim["text"] as? String, !text.isEmpty {
            return .interimTranscript(text)
        }

        // Authoritative finalized transcript (in SMART mode, an unset text means cleared "")
        if let inputTr = sc["inputTranscription"] as? [String: Any] {
            let text = (inputTr["text"] as? String) ?? ""
            let isInterim = (inputTr["isInterim"] as? Bool) ?? false
            return isInterim ? .interimTranscript(text) : .finalTranscript(text)
        }

        return .ignored
    }
}
