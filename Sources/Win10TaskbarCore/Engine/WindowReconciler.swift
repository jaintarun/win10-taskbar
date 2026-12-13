import CoreGraphics
import Foundation

// MARK: - Pure Input Records (Value Types for Testable Reconciliation)

public struct RunningAppRecord: Sendable {
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let localizedName: String
    public let bundlePath: String?
    public let isRegular: Bool
    public let isHidden: Bool

    public init(
        pid: pid_t,
        bundleIdentifier: String?,
        localizedName: String,
        bundlePath: String?,
        isRegular: Bool,
        isHidden: Bool
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
        self.bundlePath = bundlePath
        self.isRegular = isRegular
        self.isHidden = isHidden
    }
}

public struct CGWindowRecord: Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let ownerName: String
    public let title: String
    public let layer: Int
    public let bounds: CGRect
    public let alpha: Double
    public let isOnScreen: Bool

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        ownerName: String,
        title: String,
        layer: Int,
        bounds: CGRect,
        alpha: Double,
        isOnScreen: Bool
    ) {
        self.windowID = windowID
        self.pid = pid
        self.ownerName = ownerName
        self.title = title
        self.layer = layer
        self.bounds = bounds
        self.alpha = alpha
        self.isOnScreen = isOnScreen
    }
}

public struct AXWindowRecord: Sendable {
    public let windowID: CGWindowID
    public let pid: pid_t
    public let title: String
    public let role: String
    public let subrole: String
    public let bounds: CGRect
    public let isMinimized: Bool
    public let isFullScreen: Bool
    public let isFocused: Bool

    public init(
        windowID: CGWindowID,
        pid: pid_t,
        title: String,
        role: String,
        subrole: String,
        bounds: CGRect,
        isMinimized: Bool,
        isFullScreen: Bool,
        isFocused: Bool
    ) {
        self.windowID = windowID
        self.pid = pid
        self.title = title
        self.role = role
        self.subrole = subrole
        self.bounds = bounds
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
        self.isFocused = isFocused
    }
}

public struct CachedAXMeta: Sendable {
    public let title: String
    public let role: String
    public let subrole: String
    public let isMinimized: Bool
    public let isFullScreen: Bool

    public init(title: String, role: String, subrole: String, isMinimized: Bool, isFullScreen: Bool) {
        self.title = title
        self.role = role
        self.subrole = subrole
        self.isMinimized = isMinimized
        self.isFullScreen = isFullScreen
    }
}

public struct ReconcileInput: Sendable {
    public let ownPID: pid_t
    public let frontmostPID: pid_t?
    public let focusedWindowIDForFrontApp: CGWindowID?
    public let isAccessibilityTrusted: Bool
    public let runningAppsByPID: [pid_t: RunningAppRecord]
    public let cgWindows: [CGWindowRecord]
    public let axByWindowID: [CGWindowID: AXWindowRecord]
    public let failedAXPIDs: Set<pid_t>
    public let cachedAXByWindowID: [CGWindowID: CachedAXMeta]
    public let spacesByWindowID: [CGWindowID: [UInt64]]
    public let activeSpaceIDs: Set<UInt64>?
    public let activeDisplays: [(CGDirectDisplayID, CGRect)]
    public let settings: TaskbarSettingsState
    public let collectDebugEntries: Bool

    public init(
        ownPID: pid_t,
        frontmostPID: pid_t?,
        focusedWindowIDForFrontApp: CGWindowID?,
        isAccessibilityTrusted: Bool,
        runningAppsByPID: [pid_t: RunningAppRecord],
        cgWindows: [CGWindowRecord],
        axByWindowID: [CGWindowID: AXWindowRecord],
        failedAXPIDs: Set<pid_t>,
        cachedAXByWindowID: [CGWindowID: CachedAXMeta],
        spacesByWindowID: [CGWindowID: [UInt64]],
        activeSpaceIDs: Set<UInt64>?,
        activeDisplays: [(CGDirectDisplayID, CGRect)],
        settings: TaskbarSettingsState,
        collectDebugEntries: Bool
    ) {
        self.ownPID = ownPID
        self.frontmostPID = frontmostPID
        self.focusedWindowIDForFrontApp = focusedWindowIDForFrontApp
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.runningAppsByPID = runningAppsByPID
        self.cgWindows = cgWindows
        self.axByWindowID = axByWindowID
        self.failedAXPIDs = failedAXPIDs
        self.cachedAXByWindowID = cachedAXByWindowID
        self.spacesByWindowID = spacesByWindowID
        self.activeSpaceIDs = activeSpaceIDs
        self.activeDisplays = activeDisplays
        self.settings = settings
        self.collectDebugEntries = collectDebugEntries
    }
}

public struct ReconcileResult: Sendable {
    public let windowsByID: [String: WindowSnapshot]
    public let liveCGWindowIDs: Set<CGWindowID>
    public let fullScreenDisplayIDs: Set<CGDirectDisplayID>
    public let debugEntries: [WindowDebugEntry]
}

// MARK: - Pure Window Reconciler

/// Deterministic, side-effect-free window classification and reconciliation engine.
/// Fixes:
/// - P0-2: Slow/hung apps (in `failedAXPIDs`) retain their cached windows instead of vanishing.
/// - Step 4 filter bypass: AX-only reconciliation only admits windows genuinely absent from `liveCGWindowIDs`.
/// - Consistent Space classification using Space intersection (for both AX and CG windows, with or without AX trust).
public enum WindowReconciler {
    private static let ignoredSystemProcessNames: Set<String> = [
        "Window Server",
        "Dock",
        "Control Center",
        "Notification Center",
        "SystemUIServer",
        "Spotlight",
        "Wallpaper",
        "WindowManager",
        "loginwindow",
        "ScreenSaverEngine",
        "TextInputMenuAgent",
        "CoreServicesUIAgent"
    ]

    private static let excludedAXSubroles: Set<String> = [
        "AXSheet",
        "AXDrawer",
        "AXPopover",
        "AXHelpTag",
        "AXSystemFloatingWindow"
    ]

    public static func reconcile(_ input: ReconcileInput) -> ReconcileResult {
        var discoveredByID: [String: WindowSnapshot] = [:]
        var debugEntries: [WindowDebugEntry] = []
        var liveCGWindowIDs = Set<CGWindowID>()
        liveCGWindowIDs.reserveCapacity(input.cgWindows.count)
        var fullScreenDisplays = Set<CGDirectDisplayID>()

        let frontmostWID: CGWindowID? = input.focusedWindowIDForFrontApp ?? {
            guard let frontPID = input.frontmostPID else { return nil }
            return input.cgWindows.first(where: {
                $0.pid == frontPID && $0.layer == 0 && $0.isOnScreen && $0.bounds.width >= 100 && $0.bounds.height >= 50
            })?.windowID
        }()

        func recordDebug(
            wid: CGWindowID, pid: pid_t, appName: String, title: String,
            source: String, layer: Int, bounds: CGRect,
            isOnScreen: Bool, isMinimized: Bool, isHidden: Bool,
            included: Bool, reason: String
        ) {
            guard input.collectDebugEntries else { return }
            debugEntries.append(WindowDebugEntry(
                windowID: wid, pid: pid, appName: appName, title: title,
                source: source, layer: layer, bounds: bounds,
                isOnScreen: isOnScreen, isMinimized: isMinimized, isHidden: isHidden,
                included: included, reason: reason
            ))
        }

        // Pass 1: Classify every CG window
        for cg in input.cgWindows {
            liveCGWindowIDs.insert(cg.windowID)
            if cg.pid == input.ownPID { continue }

            let app = input.runningAppsByPID[cg.pid]
            let appName = app?.localizedName ?? cg.ownerName
            let axMatch = input.axByWindowID[cg.windowID]
            let cachedAX = input.cachedAXByWindowID[cg.windowID]
            let axQueryFailed = input.failedAXPIDs.contains(cg.pid)
            let isHidden = app?.isHidden ?? false
            let isMinimized = axMatch?.isMinimized ?? (cachedAX?.isMinimized ?? false)
            let isFullScreen = axMatch?.isFullScreen ?? (cachedAX?.isFullScreen ?? false)
            let bestTitle = resolveTitle(axTitle: axMatch?.title, cachedTitle: cachedAX?.title, cgTitle: cg.title)
            let sourceTag = axMatch != nil ? WindowDiscoverySource.axAndCG.rawValue : WindowDiscoverySource.cgOnly.rawValue

            if ignoredSystemProcessNames.contains(cg.ownerName) || ignoredSystemProcessNames.contains(appName) {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "system process")
                continue
            }

            guard let app, app.isRegular else {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "non-regular app")
                continue
            }

            if isFullScreen && cg.isOnScreen && !isMinimized && !isHidden {
                if let disp = displayIDForRect(cg.bounds, displays: input.activeDisplays) {
                    fullScreenDisplays.insert(disp)
                }
            }

            if input.settings.isIgnored(bundleIdentifier: app.bundleIdentifier, appName: appName) {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "ignored by user")
                continue
            }

            if cg.layer != 0 {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "layer=\(cg.layer)")
                continue
            }

            if cg.bounds.width < 100 || cg.bounds.height < 50 {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "too small (\(Int(cg.bounds.width))x\(Int(cg.bounds.height)))")
                continue
            }

            if cg.alpha <= 0.01 && !isMinimized && !isHidden {
                recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: sourceTag, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "alpha=0")
                continue
            }

            // Unified Space classification (applies consistently regardless of AX trust)
            let windowSpaces = input.spacesByWindowID[cg.windowID]
            let isOnActiveSpace: Bool
            let isOnOtherSpaceOnly: Bool
            if let spaces = windowSpaces, let activeSpaces = input.activeSpaceIDs, !activeSpaces.isEmpty {
                let spaceSet = Set(spaces)
                isOnActiveSpace = !spaceSet.isDisjoint(with: activeSpaces)
                isOnOtherSpaceOnly = !spaceSet.isEmpty && !isOnActiveSpace
            } else {
                isOnActiveSpace = true
                isOnOtherSpaceOnly = false
            }

            if let axMatch {
                if !axMatch.role.isEmpty && axMatch.role != "AXWindow" {
                    recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "AX+CG", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "AX role=\(axMatch.role)")
                    continue
                }
                if excludedAXSubroles.contains(axMatch.subrole) {
                    recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "AX+CG", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "AX subrole=\(axMatch.subrole)")
                    continue
                }
                if isOnOtherSpaceOnly && !isMinimized && !input.settings.showOtherSpacesWindows {
                    recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "AX+CG", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "on other Space (hidden by setting)")
                    continue
                }
            } else {
                // CG-only window (not returned by AX in this sweep)
                if let spaces = windowSpaces {
                    if spaces.isEmpty {
                        recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "CG-only", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "no active Space (ordered-out/placeholder)")
                        continue
                    }

                    if isOnOtherSpaceOnly && !input.settings.showOtherSpacesWindows {
                        recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "CG-only", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "on other Space (hidden by setting)")
                        continue
                    }

                    // On an active Space with AX trusted and no AX failure:
                    // if AX succeeded for this PID and did NOT return this window, it's a hidden internal helper surface.
                    // If AX timed out/failed for this PID (P0-2), keep previously cached windows so hung apps never vanish!
                    if input.isAccessibilityTrusted && isOnActiveSpace {
                        if axQueryFailed && cachedAX != nil {
                            // Preserve known window across transient AX stall
                        } else if !axQueryFailed {
                            recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "CG-only", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "CG-only on active Space (hidden helper)")
                            continue
                        }
                    }

                    if cg.bounds.width < 150 || cg.bounds.height < 120 {
                        recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "CG-only", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "CG-only toolbar/strip (\(Int(cg.bounds.width))x\(Int(cg.bounds.height)))")
                        continue
                    }
                } else {
                    let isPlaceholder500 = (cg.bounds.width == 500 && cg.bounds.height == 500 && bestTitle.isEmpty && !cg.isOnScreen)
                    if isPlaceholder500 || (!cg.isOnScreen && cachedAX == nil && bestTitle.isEmpty) {
                        recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: "CG-only", layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: false, reason: "untitled offscreen CG helper")
                        continue
                    }
                }
            }

            let key = "cg:\(cg.windowID)"
            let source: WindowDiscoverySource = axMatch != nil ? .axAndCG : .cgOnly
            let isActive = (cg.pid == input.frontmostPID) && (cg.windowID == frontmostWID) && !isMinimized && !isHidden
            let displayID = displayIDForRect(cg.bounds, displays: input.activeDisplays)

            discoveredByID[key] = WindowSnapshot(
                id: key,
                windowID: cg.windowID,
                pid: cg.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: appName,
                appBundlePath: app.bundlePath,
                title: bestTitle,
                bounds: cg.bounds,
                displayID: displayID,
                isActive: isActive,
                isMinimized: isMinimized,
                isHidden: isHidden,
                isOnScreen: cg.isOnScreen,
                isOnOtherSpace: isOnOtherSpaceOnly,
                isFullScreen: isFullScreen,
                source: source
            )

            let reason: String
            if source == .axAndCG {
                reason = isMinimized ? "included (AX+CG, minimized)" : (isHidden ? "included (AX+CG, hidden app)" : "included (AX+CG)")
            } else if axQueryFailed && cachedAX != nil {
                reason = "included (preserved across AX stall)"
            } else if isOnOtherSpaceOnly {
                reason = "included (CG-only, other Space)"
            } else {
                reason = "included (CG-only)"
            }

            recordDebug(wid: cg.windowID, pid: cg.pid, appName: appName, title: bestTitle, source: source.rawValue, layer: cg.layer, bounds: cg.bounds, isOnScreen: cg.isOnScreen, isMinimized: isMinimized, isHidden: isHidden, included: true, reason: reason)
        }

        // Pass 2: Admit AX-only windows ONLY if completely absent from CGWindowList (fixes Step 4 filter bypass!)
        for (wid, ax) in input.axByWindowID where !liveCGWindowIDs.contains(wid) {
            guard let app = input.runningAppsByPID[ax.pid], app.isRegular else { continue }
            if input.settings.isIgnored(bundleIdentifier: app.bundleIdentifier, appName: app.localizedName) { continue }
            guard ax.role == "AXWindow" || ax.role.isEmpty else { continue }
            guard !excludedAXSubroles.contains(ax.subrole) else { continue }
            guard (ax.bounds.width >= 100 && ax.bounds.height >= 50) || ax.isMinimized else { continue }

            let key = "cg:\(wid)"
            let isHidden = app.isHidden
            let isActive = (ax.pid == input.frontmostPID) && (wid == frontmostWID || ax.isFocused) && !ax.isMinimized && !isHidden

            discoveredByID[key] = WindowSnapshot(
                id: key,
                windowID: wid,
                pid: ax.pid,
                bundleIdentifier: app.bundleIdentifier,
                appName: app.localizedName,
                appBundlePath: app.bundlePath,
                title: ax.title,
                bounds: ax.bounds,
                displayID: displayIDForRect(ax.bounds, displays: input.activeDisplays),
                isActive: isActive,
                isMinimized: ax.isMinimized,
                isHidden: isHidden,
                isOnScreen: !ax.isMinimized && !isHidden,
                isOnOtherSpace: false,
                isFullScreen: ax.isFullScreen,
                source: .axOnly
            )

            recordDebug(wid: wid, pid: ax.pid, appName: app.localizedName, title: ax.title, source: "AX-only", layer: 0, bounds: ax.bounds, isOnScreen: !ax.isMinimized && !isHidden, isMinimized: ax.isMinimized, isHidden: isHidden, included: true, reason: "included (AX-only)")
        }

        return ReconcileResult(
            windowsByID: discoveredByID,
            liveCGWindowIDs: liveCGWindowIDs,
            fullScreenDisplayIDs: fullScreenDisplays,
            debugEntries: debugEntries
        )
    }

    private static func resolveTitle(axTitle: String?, cachedTitle: String?, cgTitle: String) -> String {
        if let axTitle, !axTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return axTitle
        }
        if !cgTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cgTitle
        }
        if let cachedTitle, !cachedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return cachedTitle
        }
        return ""
    }

    public static func displayIDForRect(_ rect: CGRect, displays: [(CGDirectDisplayID, CGRect)]) -> CGDirectDisplayID? {
        guard !displays.isEmpty else { return nil }
        var bestID = displays[0].0
        var bestArea: CGFloat = -1
        for (displayID, dRect) in displays {
            let intersection = rect.intersection(dRect)
            let area = intersection.isNull ? 0 : (intersection.width * intersection.height)
            if area > bestArea {
                bestArea = area
                bestID = displayID
            }
        }
        if bestArea <= 0 {
            let center = CGPoint(x: rect.midX, y: rect.midY)
            return displays.min { a, b in
                hypot(a.1.midX - center.x, a.1.midY - center.y) < hypot(b.1.midX - center.x, b.1.midY - center.y)
            }?.0 ?? bestID
        }
        return bestID
    }
}
