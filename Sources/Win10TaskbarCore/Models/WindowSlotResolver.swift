import Foundation

/// A reboot-proof taskbar slot identity persisted across app restarts and Mac reboots.
public struct SavedSlot: Codable, Equatable, Hashable, Sendable {
    public let key: String
    public var displayName: String

    public init(key: String, displayName: String) {
        self.key = key
        self.displayName = displayName
    }
}

/// Derives a stable, reboot-proof `SavedSlot` identity for any window snapshot.
/// - Multi-profile Chromium browsers (Chrome, Brave, Edge, Chromium): extracts the profile suffix
///   from the window title (e.g. `"... - Google Chrome - Work"` -> profile `"Work"`).
/// - Standard apps (T3 Code, Claude, cmux, etc.): keyed cleanly by bundle identifier.
public enum WindowSlotResolver {
    private static let browserMarkers: [(bundlePrefixes: [String], marker: String)] = [
        (["com.google.Chrome"], " - Google Chrome - "),
        (["com.brave.Browser"], " - Brave - "),
        (["com.microsoft.edgemac"], " - Microsoft Edge - "),
        (["org.chromium.Chromium"], " - Chromium - ")
    ]

    public static func slot(for window: WindowSnapshot) -> SavedSlot {
        let baseKey: String
        if let bid = window.bundleIdentifier, !bid.isEmpty {
            baseKey = "app:\(bid)"
        } else {
            baseKey = "name:\(window.appName.lowercased())"
        }

        if let bid = window.bundleIdentifier,
           let profile = extractBrowserProfile(bundleIdentifier: bid, title: window.title) {
            return SavedSlot(
                key: "\(baseKey)::profile:\(profile)",
                displayName: "\(window.appName) — \(profile)"
            )
        }

        return SavedSlot(key: baseKey, displayName: window.appName)
    }

    public static func extractBrowserProfile(bundleIdentifier: String, title: String) -> String? {
        guard !title.isEmpty else { return nil }
        for entry in browserMarkers {
            guard entry.bundlePrefixes.contains(where: { bundleIdentifier.hasPrefix($0) }) else {
                continue
            }
            // Use the last occurrence so page titles containing the browser name don't confuse extraction
            if let range = title.range(of: entry.marker, options: .backwards) {
                let rawProfile = String(title[range.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawProfile.isEmpty {
                    return rawProfile
                }
            }
        }
        return nil
    }

    /// Computes whether a slot key represents a specific browser profile (more specific than generic app slot).
    public static func isProfileSpecific(_ key: String) -> Bool {
        key.contains("::profile:")
    }
}
