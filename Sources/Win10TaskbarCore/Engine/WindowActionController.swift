import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Executes Windows 10-style window actions using exact (PID, CGWindowID) resolution.
/// Fixes:
/// - P0-1: Never falls back to an unrelated window (`windows.first`) on close/minimize/maximize/focus.
/// - Focus race: Cancels superseded delayed raises via `focusGeneration`.
/// - Show Desktop: Tracks workspace activations cleanly without discarding the restore set prematurely.
/// - Multi-monitor maximize: Only reserves taskbar height on displays where a taskbar is actually visible.
@MainActor
public final class WindowActionController {
    private let store: TaskbarStore
    private var focusGeneration: UInt64 = 0
    private var hiddenPIDsForShowDesktop: [pid_t] = []
    private var activationObserver: NSObjectProtocol?

    public init(store: TaskbarStore) {
        self.store = store
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // If user manually activates another app, Show Desktop state is no longer active
                self?.hiddenPIDsForShowDesktop.removeAll()
            }
        }
    }

    public func stop() {
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
    }

    /// Left-click taskbar button behavior:
    /// - If window is already active & visible: minimize only when `clickActiveWindowMinimizes` is enabled; otherwise do nothing.
    /// - Otherwise: focus/restore the window.
    public func toggleFocusOrMinimize(_ item: WindowSnapshot) {
        if item.isActive && !item.isMinimized && !item.isHidden {
            if store.state.settings.clickActiveWindowMinimizes {
                minimize(item)
            }
            return
        }
        focus(item)
    }

    public func focus(_ item: WindowSnapshot) {
        hiddenPIDsForShowDesktop.removeAll()
        focusGeneration &+= 1
        let gen = focusGeneration

        guard let app = NSRunningApplication(processIdentifier: item.pid) else { return }

        if app.isHidden {
            app.unhide()
        }

        if let axWin = store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) {
            if item.isMinimized || (AXHelpers.boolAttribute(axWin, kAXMinimizedAttribute) ?? false) {
                AXHelpers.setBool(axWin, kAXMinimizedAttribute, false)
            }
            app.activate()
            AXHelpers.setBool(axWin, kAXMainAttribute, true)
            AXHelpers.performAction(axWin, kAXRaiseAction)

            // Re-assert raise briefly for Chromium/Electron apps, guarded by generation token so rapid clicks never race
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.focusGeneration == gen else { return }
                    if let validated = self.store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) {
                        AXHelpers.setBool(validated, kAXMainAttribute, true)
                        AXHelpers.performAction(validated, kAXRaiseAction)
                    }
                    self.store.scheduleScan(delay: 0.04)
                }
            }
        } else {
            app.activate()
            let targetPID = item.pid
            let targetWID = item.windowID
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.focusGeneration == gen else { return }
                    if let resolved = self.store.scanner.exactAXElement(pid: targetPID, windowID: targetWID) {
                        if AXHelpers.boolAttribute(resolved, kAXMinimizedAttribute) ?? false {
                            AXHelpers.setBool(resolved, kAXMinimizedAttribute, false)
                        }
                        AXHelpers.setBool(resolved, kAXMainAttribute, true)
                        AXHelpers.performAction(resolved, kAXRaiseAction)
                    }
                    self.store.scheduleScan(delay: 0.04)
                }
            }
        }

        store.scheduleScan(delay: 0.06)
    }

    public func minimize(_ item: WindowSnapshot) {
        guard let axWin = store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) else {
            return
        }
        if !AXHelpers.setBool(axWin, kAXMinimizedAttribute, true) {
            if let minBtn = AXHelpers.elementAttribute(axWin, kAXMinimizeButtonAttribute) {
                AXHelpers.performAction(minBtn, kAXPressAction)
            }
        }
        store.scheduleScan(delay: 0.06)
    }

    public func maximizeAboveTaskbar(_ item: WindowSnapshot) {
        focus(item)
        guard let axWin = store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) else { return }
        guard let screen = screenForWindow(item) ?? NSScreen.main ?? NSScreen.screens.first else { return }

        let settings = store.state.settings
        let screenID = TaskbarPanel.displayID(for: screen)
        let taskbarShownOnThisDisplay = settings.isVisible
            && !settings.autoHide
            && (settings.monitorMode != .primaryOnly || screenID == CGMainDisplayID())
        let reserveBottom: CGFloat = taskbarShownOnThisDisplay ? settings.taskbarHeight : 0

        let cgFrame = quartzVisibleFrame(for: screen, reserveBottom: reserveBottom)
        AXHelpers.setFrame(axWin, cgFrame)
        store.scheduleScan(delay: 0.08)
    }

    /// P0-1 Safe close: ONLY closes if the exact `(pid, windowID)` AX handle is verified. Never closes an unrelated window.
    public func closeWindow(_ item: WindowSnapshot) {
        guard let axWin = store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) else {
            return
        }
        if let closeBtn = AXHelpers.elementAttribute(axWin, kAXCloseButtonAttribute) {
            AXHelpers.performAction(closeBtn, kAXPressAction)
            store.scheduleScan(delay: 0.10)
        }
    }

    public func quitApp(_ item: WindowSnapshot) {
        NSRunningApplication(processIdentifier: item.pid)?.terminate()
        store.scheduleScan(delay: 0.12)
    }

    public func launchOrFocusPinnedApp(_ pinned: PinnedApp) {
        hiddenPIDsForShowDesktop.removeAll()
        let running = NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == pinned.bundleIdentifier && !$0.isTerminated
        }
        if let running {
            if let existingWindow = store.state.windows.first(where: { $0.pid == running.processIdentifier }) {
                toggleFocusOrMinimize(existingWindow)
            } else {
                running.unhide()
                running.activate()
            }
            return
        }
        launchApp(at: URL(fileURLWithPath: pinned.appURLPath))
    }

    public func launchApp(at url: URL) {
        hiddenPIDsForShowDesktop.removeAll()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.store.scheduleScan(delay: 0.25)
                }
            }
        }
    }

    public func toggleShowDesktop() {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if !hiddenPIDsForShowDesktop.isEmpty {
            let pidsToRestore = hiddenPIDsForShowDesktop
            hiddenPIDsForShowDesktop.removeAll()
            for pid in pidsToRestore {
                NSRunningApplication(processIdentifier: pid)?.unhide()
            }
        } else {
            let visibleRegularApps = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isHidden && !$0.isTerminated
            }
            hiddenPIDsForShowDesktop = visibleRegularApps.map(\.processIdentifier)
            for app in visibleRegularApps {
                app.hide()
            }
        }
        store.scheduleScan(delay: 0.08)
    }

    // MARK: - Helpers

    private func screenForWindow(_ item: WindowSnapshot) -> NSScreen? {
        if let targetDisplayID = item.displayID {
            for screen in NSScreen.screens {
                if TaskbarPanel.displayID(for: screen) == targetDisplayID {
                    return screen
                }
            }
        }
        return NSScreen.main
    }

    private func quartzVisibleFrame(for screen: NSScreen, reserveBottom: CGFloat) -> CGRect {
        let primaryHeight = NSScreen.screens.first(where: { $0.frame.origin == .zero })?.frame.height
            ?? NSScreen.main?.frame.height
            ?? screen.frame.height

        let visible = screen.visibleFrame
        let bottomReserved = max(visible.minY, screen.frame.minY + reserveBottom)
        let height = max(120, visible.maxY - bottomReserved)
        let quartzY = primaryHeight - visible.maxY

        return CGRect(x: visible.minX, y: quartzY, width: visible.width, height: height)
    }
}
