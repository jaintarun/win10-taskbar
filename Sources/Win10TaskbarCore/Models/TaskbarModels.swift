import CoreGraphics
import Foundation

public enum WindowDiscoverySource: String, Sendable, Equatable {
    case axAndCG = "AX+CG"
    case cgOnly = "CG-only"
    case axOnly = "AX-only"
}

public enum TaskbarCombineMode: String, CaseIterable, Sendable, Equatable {
    case never = "never"
    case byApp = "byApp"

    public var displayName: String {
        switch self {
        case .never: return "Never Combine (Win10 Tiles)"
        case .byApp: return "Combine by App"
        }
    }
}

public enum TaskbarMonitorMode: String, CaseIterable, Sendable, Equatable {
    case allMonitorsAllWindows = "allMonitorsAllWindows"
    case allMonitorsPerDisplay = "allMonitorsPerDisplay"
    case primaryOnly = "primaryOnly"

    public var displayName: String {
        switch self {
        case .allMonitorsAllWindows: return "All Monitors (Show All Windows)"
        case .allMonitorsPerDisplay: return "All Monitors (Per-Display Windows)"
        case .primaryOnly: return "Primary Monitor Only"
        }
    }
}

public struct PinnedApp: Codable, Equatable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let displayName: String
    public let appURLPath: String

    public init(bundleIdentifier: String, displayName: String, appURLPath: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
        self.appURLPath = appURLPath
    }
}

public struct IgnoredApp: Codable, Equatable, Hashable, Sendable {
    public let bundleIdentifier: String
    public let displayName: String

    public init(bundleIdentifier: String, displayName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.displayName = displayName
    }
}

/// Immutable, thread-safe, diffable value representing a tracked user window.
/// Holds no NSImage or AXUIElement references so discovery runs off the main thread
/// and UI reconciliation diffs cheaply by value equality.
public struct WindowSnapshot: Identifiable, Equatable, Sendable {
    public let id: String
    public let windowID: CGWindowID
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let appName: String
    public let appBundlePath: String?
    public let title: String
    public let bounds: CGRect
    public let displayID: CGDirectDisplayID?
    public let isActive: Bool
    public let isMinimized: Bool
    public let isHidden: Bool
    public let isOnScreen: Bool
    public let isOnOtherSpace: Bool
    public let isFullScreen: Bool
    public let source: WindowDiscoverySource

    public init(
        id: String,
        windowID: CGWindowID,
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        appBundlePath: String?,
        title: String,
        bounds: CGRect,
        displayID: CGDirectDisplayID?,
        isActive: Bool,
        isMinimized: Bool,
        isHidden: Bool,
        isOnScreen: Bool,
        isOnOtherSpace: Bool,
        isFullScreen: Bool,
        source: WindowDiscoverySource
    ) {
        self.id = id
        self.windowID = windowID
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.appBundlePath = appBundlePath
        self.title = title
        self.bounds = bounds
        self.displayID = displayID
        self.isActive = isActive
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.isOnScreen = isOnScreen
        self.isOnOtherSpace = isOnOtherSpace
        self.isFullScreen = isFullScreen
        self.source = source
    }

    public var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appName : trimmed
    }

    public var tooltipText: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var statusParts: [String] = []
        if isMinimized { statusParts.append("Minimized") }
        if isHidden { statusParts.append("Hidden") }
        if isOnOtherSpace { statusParts.append("Other Space") }
        let suffix = statusParts.isEmpty ? "" : " [\(statusParts.joined(separator: ", "))]"

        if trimmed.isEmpty || trimmed == appName {
            return "\(appName)\(suffix)"
        }
        return "\(trimmed) — \(appName)\(suffix)"
    }
}

/// Diagnostic record for candidate windows (only allocated when Debug Inspector or CLI dump requests it).
public struct WindowDebugEntry: Equatable, Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let appName: String
    public let title: String
    public let source: String
    public let layer: Int
    public let bounds: CGRect
    public let isOnScreen: Bool
    public let isMinimized: Bool
    public let isHidden: Bool
    public let included: Bool
    public let reason: String

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        appName: String,
        title: String,
        source: String,
        layer: Int,
        bounds: CGRect,
        isOnScreen: Bool,
        isMinimized: Bool,
        isHidden: Bool,
        included: Bool,
        reason: String
    ) {
        self.windowID = windowID
        self.pid = pid
        self.appName = appName
        self.title = title
        self.source = source
        self.layer = layer
        self.bounds = bounds
        self.isOnScreen = isOnScreen
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.included = included
        self.reason = reason
    }
}

/// Categorized settings mutations so UI / panels / discovery only do the minimal work required.
public struct StateChangeKind: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }

    public static let windows     = StateChangeKind(rawValue: 1 << 0)
    public static let appearance  = StateChangeKind(rawValue: 1 << 1)
    public static let panelLayout = StateChangeKind(rawValue: 1 << 2)
    public static let discovery   = StateChangeKind(rawValue: 1 << 3)
    public static let permissions = StateChangeKind(rawValue: 1 << 4)
    public static let settings    = StateChangeKind(rawValue: 1 << 5)
    public static let all: StateChangeKind = [.windows, .appearance, .panelLayout, .discovery, .permissions, .settings]
}

/// Pure, in-memory value-type settings snapshot (decoded once from UserDefaults, O(1) ignore lookups).
public struct TaskbarSettingsState: Equatable, Sendable {
    public var combineMode: TaskbarCombineMode
    public var monitorMode: TaskbarMonitorMode
    public var taskbarHeight: CGFloat
    public var backgroundOpacity: Double
    public var isVisible: Bool
    public var middleClickCloses: Bool
    public var clickActiveWindowMinimizes: Bool
    public var showOtherSpacesWindows: Bool
    public var hideWindowTitles: Bool
    public var autoHide: Bool
    public var hideInFullScreen: Bool
    public var enableHoverPreviews: Bool
    public var reserveTaskbarSpace: Bool
    public var pinnedApps: [PinnedApp]
    public var ignoredApps: [IgnoredApp]
    public var savedSlotOrder: [SavedSlot]

    // Pre-indexed O(1) lookup sets updated whenever ignoredApps changes
    public private(set) var ignoredBundleIDs: Set<String>
    public private(set) var ignoredLowercasedNames: Set<String>

    public init(
        combineMode: TaskbarCombineMode = .never,
        monitorMode: TaskbarMonitorMode = .allMonitorsAllWindows,
        taskbarHeight: CGFloat = 40.0,
        backgroundOpacity: Double = 0.78,
        isVisible: Bool = true,
        middleClickCloses: Bool = true,
        clickActiveWindowMinimizes: Bool = false,
        showOtherSpacesWindows: Bool = false,
        hideWindowTitles: Bool = false,
        autoHide: Bool = false,
        hideInFullScreen: Bool = true,
        enableHoverPreviews: Bool = true,
        reserveTaskbarSpace: Bool = true,
        pinnedApps: [PinnedApp] = [],
        ignoredApps: [IgnoredApp] = [],
        savedSlotOrder: [SavedSlot] = []
    ) {
        self.combineMode = combineMode
        self.monitorMode = monitorMode
        self.taskbarHeight = taskbarHeight
        self.backgroundOpacity = backgroundOpacity
        self.isVisible = isVisible
        self.middleClickCloses = middleClickCloses
        self.clickActiveWindowMinimizes = clickActiveWindowMinimizes
        self.showOtherSpacesWindows = showOtherSpacesWindows
        self.hideWindowTitles = hideWindowTitles
        self.autoHide = autoHide
        self.hideInFullScreen = hideInFullScreen
        self.enableHoverPreviews = enableHoverPreviews
        self.reserveTaskbarSpace = reserveTaskbarSpace
        self.pinnedApps = pinnedApps
        self.ignoredApps = ignoredApps
        self.savedSlotOrder = savedSlotOrder
        self.ignoredBundleIDs = Set(ignoredApps.map(\.bundleIdentifier))
        self.ignoredLowercasedNames = Set(ignoredApps.map { $0.displayName.lowercased() })
    }

    public mutating func rebuildIgnoreIndex() {
        ignoredBundleIDs = Set(ignoredApps.map(\.bundleIdentifier))
        ignoredLowercasedNames = Set(ignoredApps.map { $0.displayName.lowercased() })
    }

    public func isIgnored(bundleIdentifier: String?, appName: String) -> Bool {
        if let bid = bundleIdentifier, !bid.isEmpty, ignoredBundleIDs.contains(bid) {
            return true
        }
        return ignoredLowercasedNames.contains(appName.lowercased())
    }

    public func isPinned(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return pinnedApps.contains { $0.bundleIdentifier == bundleIdentifier }
    }
}

/// Single cohesive state published by TaskbarStore.
public struct TaskbarState: Equatable, Sendable {
    public var windows: [WindowSnapshot]
    public var liveCGWindowIDs: Set<CGWindowID>
    public var fullScreenDisplayIDs: Set<CGDirectDisplayID>
    public var isAccessibilityTrusted: Bool
    public var settings: TaskbarSettingsState

    public init(
        windows: [WindowSnapshot] = [],
        liveCGWindowIDs: Set<CGWindowID> = [],
        fullScreenDisplayIDs: Set<CGDirectDisplayID> = [],
        isAccessibilityTrusted: Bool = false,
        settings: TaskbarSettingsState = TaskbarSettingsState()
    ) {
        self.windows = windows
        self.liveCGWindowIDs = liveCGWindowIDs
        self.fullScreenDisplayIDs = fullScreenDisplayIDs
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.settings = settings
    }
}
