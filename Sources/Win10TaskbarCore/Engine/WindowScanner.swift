import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Inputs captured cheaply on `@MainActor` from `NSWorkspace` before offloading
/// all CG/Space/AX cross-process IPCs to `WindowScanner`'s serial background queue.
public struct WorkspaceSnapshot: Sendable {
    public let ownPID: pid_t
    public let frontmostPID: pid_t?
    public let runningAppsByPID: [pid_t: RunningAppRecord]
    public let regularPIDs: [pid_t]
    public let isAccessibilityTrusted: Bool
    public let settings: TaskbarSettingsState
    public let collectDebugEntries: Bool
}

public struct ScanOutput: Sendable {
    public let reconcile: ReconcileResult
    public let isAccessibilityTrusted: Bool
    public let activeDisplays: [(CGDirectDisplayID, CGRect)]
}

/// Dedicated off-main-thread serial worker for CoreGraphics, Spaces, and batched Accessibility IPCs.
/// Owns cached `AXUIElement` handles and per-window static role/subrole metadata so the main thread never blocks.
public final class WindowScanner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.local.win10taskbar.scanner", qos: .userInteractive)
    private let handleLock = NSLock()

    // Protected by handleLock for fast exact lookups from WindowActionController / WindowClampController
    private var axElementByWID: [CGWindowID: AXUIElement] = [:]

    // Owned exclusively on `queue`
    private var cachedMetaByWID: [CGWindowID: CachedAXMeta] = [:]

    public init() {}

    /// Runs a full CG + Spaces + batched AX discovery pass asynchronously on the background worker.
    public func scan(
        workspace: WorkspaceSnapshot,
        completion: @escaping @Sendable (ScanOutput) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let output = self.performScanSync(workspace: workspace)
            completion(output)
        }
    }

    /// Synchronous scan used ONLY by `--dump-windows` CLI mode.
    public func scanSync(workspace: WorkspaceSnapshot) -> ScanOutput {
        queue.sync {
            performScanSync(workspace: workspace)
        }
    }

    /// Purges all cached AX handles and metadata (e.g. when Accessibility permission is revoked).
    public func clearAXCaches() {
        handleLock.lock()
        axElementByWID.removeAll()
        handleLock.unlock()

        queue.async { [weak self] in
            self?.cachedMetaByWID.removeAll()
        }
    }

    /// P0-1 Safe exact window handle lookup: validates that the returned `AXUIElement` belongs
    /// to the exact `windowID` and NEVER falls back to an unrelated window of the same app.
    public func exactAXElement(pid: pid_t, windowID: CGWindowID) -> AXUIElement? {
        handleLock.lock()
        let cached = axElementByWID[windowID]
        handleLock.unlock()

        if let cached, PrivateAPIs.windowID(for: cached) == windowID {
            return cached
        }

        // Live exact lookup via AX (strictly matching `windowID`, never returning `.first`)
        guard AXHelpers.isAccessibilityTrusted() else { return nil }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.12)
        guard case .success(let windows) = AXHelpers.windowElementsResult(appEl) else {
            return nil
        }
        for win in windows {
            if PrivateAPIs.windowID(for: win) == windowID {
                handleLock.lock()
                axElementByWID[windowID] = win
                handleLock.unlock()
                return win
            }
        }
        return nil
    }

    // MARK: - Background Worker Implementation

    private func performScanSync(workspace: WorkspaceSnapshot) -> ScanOutput {
        let activeDisplays = Self.fetchActiveDisplayBounds()
        let activeSpaces = PrivateAPIs.activeSpaceIDs()

        // 1. Collect CG windows (fast pre-filter unless debug inspector needs full excluded diagnostics)
        let cgRecords = collectCGWindows(
            runningAppsByPID: workspace.runningAppsByPID,
            ownPID: workspace.ownPID,
            collectDebug: workspace.collectDebugEntries
        )

        // 2. Collect batched AX metadata for running regular apps
        var axByWindowID: [CGWindowID: AXWindowRecord] = [:]
        var failedAXPIDs = Set<pid_t>()
        var focusedWindowIDForFrontApp: CGWindowID?
        var freshHandles: [CGWindowID: AXUIElement] = [:]

        if workspace.isAccessibilityTrusted {
            for pid in workspace.regularPIDs where pid != workspace.ownPID {
                let appEl = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(appEl, 0.12)

                if pid == workspace.frontmostPID {
                    if let focusedEl = AXHelpers.elementAttribute(appEl, kAXFocusedWindowAttribute)
                        ?? AXHelpers.elementAttribute(appEl, kAXMainWindowAttribute),
                       let wid = PrivateAPIs.windowID(for: focusedEl) {
                        focusedWindowIDForFrontApp = wid
                    }
                }

                switch AXHelpers.windowElementsResult(appEl) {
                case .failed:
                    // P0-2: Preserve previously known windows when an app is hung/slow
                    failedAXPIDs.insert(pid)
                case .success(let axWindows):
                    for winEl in axWindows {
                        AXUIElementSetMessagingTimeout(winEl, 0.10)
                        guard let wid = PrivateAPIs.windowID(for: winEl) else { continue }
                        freshHandles[wid] = winEl

                        let prevMeta = cachedMetaByWID[wid]
                        let needsStaticRole = (prevMeta == nil || prevMeta?.role.isEmpty == true)
                        let attrs = AXHelpers.batchedWindowAttributes(winEl, includeStaticRole: needsStaticRole)
                        let role = needsStaticRole ? attrs.role : (prevMeta?.role ?? "")
                        let subrole = needsStaticRole ? attrs.subrole : (prevMeta?.subrole ?? "")

                        // Only read AX frame when window is absent from CG or minimized
                        let cgMatchBounds = cgRecords.first(where: { $0.windowID == wid })?.bounds
                        let frame = cgMatchBounds ?? AXHelpers.frame(of: winEl) ?? .zero

                        axByWindowID[wid] = AXWindowRecord(
                            windowID: wid,
                            pid: pid,
                            title: attrs.title,
                            role: role,
                            subrole: subrole,
                            bounds: frame,
                            isMinimized: attrs.isMinimized,
                            isFullScreen: attrs.isFullScreen,
                            isFocused: attrs.isFocused
                        )

                        cachedMetaByWID[wid] = CachedAXMeta(
                            title: attrs.title,
                            role: role,
                            subrole: subrole,
                            isMinimized: attrs.isMinimized,
                            isFullScreen: attrs.isFullScreen
                        )
                    }
                }
            }
        } else {
            cachedMetaByWID.removeAll()
        }

        // 3. Query Space membership only for candidate layer-0 regular-app windows
        var spacesByWindowID: [CGWindowID: [UInt64]] = [:]
        for cg in cgRecords where cg.layer == 0 && cg.pid != workspace.ownPID {
            guard let app = workspace.runningAppsByPID[cg.pid], app.isRegular else { continue }
            if cg.bounds.width < 100 || cg.bounds.height < 50 { continue }
            if let spaces = PrivateAPIs.spacesForWindow(cg.windowID) {
                spacesByWindowID[cg.windowID] = spaces
            }
        }

        // 4. Pure deterministic reconciliation
        let input = ReconcileInput(
            ownPID: workspace.ownPID,
            frontmostPID: workspace.frontmostPID,
            focusedWindowIDForFrontApp: focusedWindowIDForFrontApp,
            isAccessibilityTrusted: workspace.isAccessibilityTrusted,
            runningAppsByPID: workspace.runningAppsByPID,
            cgWindows: cgRecords,
            axByWindowID: axByWindowID,
            failedAXPIDs: failedAXPIDs,
            cachedAXByWindowID: cachedMetaByWID,
            spacesByWindowID: spacesByWindowID,
            activeSpaceIDs: activeSpaces,
            activeDisplays: activeDisplays,
            settings: workspace.settings,
            collectDebugEntries: workspace.collectDebugEntries
        )
        let result = WindowReconciler.reconcile(input)

        // 5. Update handle table and prune dead window entries
        for wid in Array(cachedMetaByWID.keys) where !result.liveCGWindowIDs.contains(wid) && axByWindowID[wid] == nil {
            cachedMetaByWID.removeValue(forKey: wid)
        }

        handleLock.lock()
        if !workspace.isAccessibilityTrusted {
            axElementByWID.removeAll()
        } else {
            for (wid, el) in freshHandles {
                axElementByWID[wid] = el
            }
            for wid in Array(axElementByWID.keys) where !result.liveCGWindowIDs.contains(wid) && axByWindowID[wid] == nil {
                axElementByWID.removeValue(forKey: wid)
            }
        }
        handleLock.unlock()

        return ScanOutput(
            reconcile: result,
            isAccessibilityTrusted: workspace.isAccessibilityTrusted,
            activeDisplays: activeDisplays
        )
    }

    private func collectCGWindows(
        runningAppsByPID: [pid_t: RunningAppRecord],
        ownPID: pid_t,
        collectDebug: Bool
    ) -> [CGWindowRecord] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let cfList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) else { return [] }
        let count = CFArrayGetCount(cfList)

        var results: [CGWindowRecord] = []
        results.reserveCapacity(min(count, 128))

        for i in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfList, i) else { continue }
            let dict = Unmanaged<CFDictionary>.fromOpaque(rawPtr).takeUnretainedValue() as NSDictionary

            guard let widNumber = dict[kCGWindowNumber as String] as? NSNumber,
                  let pidNumber = dict[kCGWindowOwnerPID as String] as? NSNumber else {
                continue
            }

            let pid = pid_t(pidNumber.int32Value)
            if pid == ownPID { continue }

            let layer = (dict[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0

            // Fast-path skip non-layer-0 or non-regular PIDs before reading strings/rects when inspector is closed
            if !collectDebug {
                if layer != 0 { continue }
                guard let app = runningAppsByPID[pid], app.isRegular else { continue }
            }

            var bounds = CGRect.zero
            if let boundsDict = dict[kCGWindowBounds as String] as? NSDictionary {
                bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) ?? .zero
            }

            if !collectDebug && (bounds.width < 100 || bounds.height < 50) {
                continue
            }

            let wid = CGWindowID(widNumber.uint32Value)
            let ownerName = (dict[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (dict[kCGWindowName as String] as? String) ?? ""
            let alpha = (dict[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let isOnScreen = (dict[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false

            results.append(CGWindowRecord(
                windowID: wid,
                pid: pid,
                ownerName: ownerName,
                title: title,
                layer: layer,
                bounds: bounds,
                alpha: alpha,
                isOnScreen: isOnScreen
            ))
        }

        return results
    }

    public static func fetchActiveDisplayBounds() -> [(CGDirectDisplayID, CGRect)] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            let main = CGMainDisplayID()
            return [(main, CGDisplayBounds(main))]
        }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success else {
            let main = CGMainDisplayID()
            return [(main, CGDisplayBounds(main))]
        }
        return displayIDs.prefix(Int(displayCount)).map { ($0, CGDisplayBounds($0)) }
    }
}

// MARK: - AX Observer Hub (Main-Thread RunLoop Integration, Zero Global Unsafe State)

private func axHubCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let hub = Unmanaged<AXObserverHub>.fromOpaque(refcon).takeUnretainedValue()
    // AXObserver runloop source is registered on CFRunLoopGetMain(), so callback fires on main thread.
    MainActor.assumeIsolated {
        hub.handleAXEvent()
    }
}

@MainActor
public final class AXObserverHub {
    private var observers: [pid_t: AXObserver] = [:]
    private var incompletePIDs: Set<pid_t> = []
    private let onEvent: () -> Void

    private static let observedEvents: [String] = [
        kAXWindowCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXTitleChangedNotification,
        kAXWindowMiniaturizedNotification,
        kAXWindowDeminiaturizedNotification,
        kAXWindowMovedNotification,
        kAXWindowResizedNotification
    ]

    public init(onEvent: @escaping () -> Void) {
        self.onEvent = onEvent
    }

    fileprivate func handleAXEvent() {
        onEvent()
    }

    public func sync(regularPIDs: Set<pid_t>, isTrusted: Bool) {
        guard isTrusted else {
            removeAll()
            return
        }

        for pid in Array(observers.keys) where !regularPIDs.contains(pid) {
            removeObserver(for: pid)
        }

        for pid in regularPIDs where observers[pid] == nil || incompletePIDs.contains(pid) {
            attachOrRetryObserver(for: pid)
        }
    }

    public func removeAll() {
        for pid in Array(observers.keys) {
            removeObserver(for: pid)
        }
        incompletePIDs.removeAll()
    }

    private func attachOrRetryObserver(for pid: pid_t) {
        if observers[pid] != nil {
            removeObserver(for: pid)
        }

        var observer: AXObserver?
        guard AXObserverCreate(pid, axHubCallback, &observer) == .success, let observer else {
            incompletePIDs.insert(pid)
            return
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.12)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        var anyRegistered = false
        var hadTransientFailure = false
        for event in Self.observedEvents {
            let err = AXObserverAddNotification(observer, appElement, event as CFString, refcon)
            if err == .success || err == .notificationAlreadyRegistered {
                anyRegistered = true
            } else if err == .cannotComplete || err == .apiDisabled {
                hadTransientFailure = true
            }
        }

        if anyRegistered {
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            observers[pid] = observer
        }

        if hadTransientFailure || !anyRegistered {
            incompletePIDs.insert(pid)
        } else {
            incompletePIDs.remove(pid)
        }
    }

    private func removeObserver(for pid: pid_t) {
        incompletePIDs.remove(pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
}
