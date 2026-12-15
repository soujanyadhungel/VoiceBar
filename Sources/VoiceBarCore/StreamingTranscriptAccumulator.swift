import Foundation

/// Accumulates streaming speech recognition partials across long multi-sentence / multi-paragraph
/// utterances without ever erasing previously spoken text when Apple's SFSpeechRecognizer
/// emits empty blips, resets `formattedString` at pauses, or hits its per-request duration cap.
public struct StreamingTranscriptAccumulator: Sendable {
    public private(set) var committedPrefix: String = ""
    public private(set) var activeSegment: String = ""

    public init() {}

    public var fullText: String {
        if committedPrefix.isEmpty { return activeSegment }
        if activeSegment.isEmpty { return committedPrefix }
        return "\(committedPrefix) \(activeSegment)"
    }

    /// Number of characters guaranteed locked-in and never eligible for backspacing.
    public var committedCharacterCount: Int {
        committedPrefix.count
    }

    public mutating func reset() {
        committedPrefix = ""
        activeSegment = ""
    }

    /// Commits the current active segment into `committedPrefix` (e.g. on task rollover or `isFinal`).
    public mutating func commitActiveSegment() {
        let trimmed = activeSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            activeSegment = ""
            return
        }
        if committedPrefix.isEmpty {
            committedPrefix = trimmed
        } else {
            committedPrefix = "\(committedPrefix) \(trimmed)"
        }
        activeSegment = ""
    }

    /// Ingests a partial or final string from the recognizer and returns the full accumulated text.
    @discardableResult
    public mutating func ingest(partial rawPartial: String, isFinal: Bool = false) -> String {
        let trimmed = rawPartial.trimmingCharacters(in: .whitespacesAndNewlines)

        // Never wipe active text on empty recognition blips emitted during pauses/resets
        if trimmed.isEmpty {
            if isFinal {
                commitActiveSegment()
            }
            return fullText
        }

        if !activeSegment.isEmpty {
            let common = Self.caseInsensitiveCommonPrefixLength(activeSegment, trimmed)

            // Detect mid-stream recognizer reset:
            // 1) Had substantial text (>= 12 chars), new partial diverges at start and is shorter
            // 2) OR had >= 16 chars and shares literally ZERO starting characters (fast multi-word reset)
            let isReset = activeSegment.count >= 12
                && common < min(5, max(2, activeSegment.count / 4))
                && (trimmed.count < activeSegment.count || (activeSegment.count >= 16 && common == 0))

            // Also guard against a sudden drastic drop (>55% lost with tiny overlap)
            let isDrasticShrink = activeSegment.count >= 20
                && trimmed.count * 10 < activeSegment.count * 4
                && common < 8

            if isReset || isDrasticShrink {
                commitActiveSegment()
            }
        }

        activeSegment = trimmed

        if isFinal {
            commitActiveSegment()
        }

        return fullText
    }

    private static func caseInsensitiveCommonPrefixLength(_ a: String, _ b: String) -> Int {
        let aChars = Array(a.lowercased())
        let bChars = Array(b.lowercased())
        let limit = min(aChars.count, bChars.count)
        var i = 0
        while i < limit && aChars[i] == bChars[i] {
            i += 1
        }
        return i
    }
}
