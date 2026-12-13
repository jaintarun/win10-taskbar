import AppKit
import Foundation

/// Bounded main-actor icon cache keyed by bundle ID or file path to eliminate per-refresh NSImage allocations.
@MainActor
public final class IconCache {
    public static let shared = IconCache()

    private let cache = NSCache<NSString, NSImage>()
    private lazy var fallbackIcon: NSImage = {
        let icon = NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app")
        icon.size = NSSize(width: 32, height: 32)
        return icon
    }()

    private init() {
        cache.countLimit = 128
    }

    public func icon(for window: WindowSnapshot) -> NSImage {
        let key = (window.bundleIdentifier ?? window.appBundlePath ?? "pid:\(window.pid)") as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }

        let resolved: NSImage
        if let path = window.appBundlePath {
            resolved = NSWorkspace.shared.icon(forFile: path)
        } else if let app = NSRunningApplication(processIdentifier: window.pid), let appIcon = app.icon {
            resolved = appIcon
        } else {
            return fallbackIcon
        }

        cache.setObject(resolved, forKey: key)
        return resolved
    }

    public func icon(forFilePath path: String) -> NSImage {
        let key = "file:\(path)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(img, forKey: key)
        return img
    }
}
