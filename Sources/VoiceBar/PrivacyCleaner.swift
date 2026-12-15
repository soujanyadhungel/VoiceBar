import Foundation

/// Enforces zero persistent local caching or leftover files for VoiceBar.
enum PrivacyCleaner {
    static let bundleId = "io.voicebar.app"

    /// Deletes any OS-generated URLSession cache or HTTP storage folders (from older builds or system frameworks)
    /// and clears obsolete v1/v2 preference keys. Never touches Keychain or Accessibility grants.
    static func purgeLocalCaches() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let pathsToRemove = [
            home.appendingPathComponent("Library/Caches/\(bundleId)", isDirectory: true),
            home.appendingPathComponent("Library/HTTPStorages/\(bundleId)", isDirectory: true),
            home.appendingPathComponent("Library/Saved Application State/\(bundleId).savedState", isDirectory: true)
        ]

        for url in pathsToRemove where fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }

        // Remove legacy preference keys from earlier prototypes
        let staleKeys = ["cleanupMode", "geminiModel", "geminiModelId", "geminiModelIdV2"]
        for key in staleKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
