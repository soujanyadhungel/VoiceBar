import Foundation

/// Pure diff and Unicode chunking logic for real-time streaming dictation.
public struct TextDiff: Equatable, Sendable {
    public let deleteCount: Int
    public let insertText: String

    public init(deleteCount: Int, insertText: String) {
        self.deleteCount = deleteCount
        self.insertText = insertText
    }

    public var isEmpty: Bool {
        deleteCount == 0 && insertText.isEmpty
    }
}

public enum TextDiffEngine {
    /// Computes minimal character-level backspace count + trailing insertion to transform `from` into `to`.
    /// When `minProtectedPrefix` > 0, guarantees `deleteCount` never deletes into locked committed text.
    public static func diff(from old: String, to new: String, minProtectedPrefix: Int = 0) -> TextDiff {
        guard old != new else { return TextDiff(deleteCount: 0, insertText: "") }

        let oldChars = Array(old)
        let newChars = Array(new)

        var common = 0
        let limit = min(oldChars.count, newChars.count)
        while common < limit && oldChars[common] == newChars[common] {
            common += 1
        }

        let protected = min(minProtectedPrefix, oldChars.count)
        if common < protected {
            // Never backspace into committed history; only append new suffix if possible
            let safeCommon = protected
            let deleteCount = oldChars.count - safeCommon
            let insertText = newChars.count > safeCommon ? String(newChars[safeCommon...]) : ""
            return TextDiff(deleteCount: deleteCount, insertText: insertText)
        }

        let deleteCount = oldChars.count - common
        let insertText = String(newChars[common...])
        return TextDiff(deleteCount: deleteCount, insertText: insertText)
    }

    /// Splits a string into UTF-16 chunks of at most `maxCodeUnits` (macOS CGEvent limit is 20)
    /// WITHOUT ever splitting a surrogate pair (emojis, etc.).
    public static func utf16Chunks(of string: String, maxCodeUnits: Int = 16) -> [[UInt16]] {
        guard !string.isEmpty, maxCodeUnits >= 2 else { return [] }

        var result: [[UInt16]] = []
        var current: [UInt16] = []

        for scalar in string.unicodeScalars {
            let units = Array(scalar.utf16)
            if current.count + units.count > maxCodeUnits && !current.isEmpty {
                result.append(current)
                current = []
            }
            current.append(contentsOf: units)
        }

        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}
