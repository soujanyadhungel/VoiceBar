import Foundation
import VoiceBarCore

enum VoiceLogger {
    private static let maxLogBytes: UInt64 = 256 * 1024 // 256 KB cap

    static let logURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("VoiceBar.log")
    }()

    static func log(_ message: String) {
        let redacted = SecurityGuard.redactSecrets(message)
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(stamp)] \(redacted)\n"
        guard let data = line.data(using: .utf8) else { return }

        let fm = FileManager.default
        if fm.fileExists(atPath: logURL.path) {
            if let attrs = try? fm.attributesOfItem(atPath: logURL.path),
               let size = attrs[.size] as? UInt64,
               size > maxLogBytes {
                try? data.write(to: logURL)
            } else if let handle = try? FileHandle(forWritingTo: logURL) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
                try? handle.close()
            }
        } else {
            try? data.write(to: logURL)
        }

        // Restrict log file permissions strictly to owner read/write (0600)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logURL.path)
    }
}
