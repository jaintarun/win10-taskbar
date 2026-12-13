import AppKit
import CoreGraphics
import Foundation

/// Isolated consumer that keeps visible non-fullscreen windows above the bottom taskbar.
/// Separated cleanly from window discovery so `--dump-windows` and passive scans remain 100% read-only.
@MainActor
public final class WindowClampController {
    private let store: TaskbarStore
    private var subscriptionID: UUID?
    private var pendingPostDragWork: DispatchWorkItem?
    /// Tracks frames that were already clamped (or refused resize by the app) so we never fight an app in a loop.
    private var clampedFrameByWID: [CGWindowID: CGRect] = [:]

    public init(store: TaskbarStore) {
        self.store = store
    }

    public func start() {
        subscriptionID = store.subscribe { [weak self] state, changes in
            guard changes.contains(.windows) || changes.contains(.panelLayout) else { return }
            self?.evaluateClamp(state: state)
        }
        evaluateClamp(state: store.state)
    }

    public func stop() {
        pendingPostDragWork?.cancel()
        pendingPostDragWork = nil
        if let subscriptionID {
            store.unsubscribe(subscriptionID)
            self.subscriptionID = nil
        }
        clampedFrameByWID.removeAll()
    }

    private func evaluateClamp(state: TaskbarState) {
        let settings = state.settings
        guard state.isAccessibilityTrusted,
              settings.isVisible,
              !settings.autoHide,
              settings.reserveTaskbarSpace else {
            return
        }

        // Never interfere while the user is actively dragging or resizing a window.
        if NSEvent.pressedMouseButtons != 0 {
            pendingPostDragWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.evaluateClamp(state: self.store.state)
                }
            }
            pendingPostDragWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22, execute: work)
            return
        }

        let displays = WindowScanner.fetchActiveDisplayBounds()
        let displayMap = Dictionary(uniqueKeysWithValues: displays)
        let primaryID = CGMainDisplayID()
        let taskbarHeight = settings.taskbarHeight

        // Prune closed windows
        let liveIDs = state.liveCGWindowIDs
        for wid in Array(clampedFrameByWID.keys) where !liveIDs.contains(wid) {
            clampedFrameByWID.removeValue(forKey: wid)
        }

        // Derive actual menu bar height per screen from NSScreen.visibleFrame instead of hardcoding 28px
        var menuBarHeightByDisplay: [CGDirectDisplayID: CGFloat] = [:]
        for screen in NSScreen.screens {
            let id = TaskbarPanel.displayID(for: screen)
            let topInset = max(24, screen.frame.maxY - screen.visibleFrame.maxY)
            menuBarHeightByDisplay[id] = topInset
        }

        for item in state.windows {
            guard !item.isMinimized,
                  !item.isHidden,
                  !item.isFullScreen,
                  !item.isOnOtherSpace,
                  item.isOnScreen,
                  let dispID = item.displayID,
                  let dispBounds = displayMap[dispID] else {
                continue
            }

            if settings.monitorMode == .primaryOnly && dispID != primaryID { continue }
            if settings.hideInFullScreen && state.fullScreenDisplayIDs.contains(dispID) { continue }

            let allowedMaxY = dispBounds.maxY - taskbarHeight
            let frame = item.bounds

            // Only act when CG bounds actually overlap beneath the taskbar (> 2px)
            guard frame.maxY > allowedMaxY + 2 else {
                clampedFrameByWID.removeValue(forKey: item.windowID)
                continue
            }
            guard frame.minY >= dispBounds.minY - 20 else { continue }

            // If we already tried clamping this exact geometry (e.g., app enforced a minHeight), don't retry forever
            if let lastAttempted = clampedFrameByWID[item.windowID],
               abs(lastAttempted.minY - frame.minY) < 2,
               abs(lastAttempted.height - frame.height) < 2 {
                continue
            }

            guard let axWin = store.scanner.exactAXElement(pid: item.pid, windowID: item.windowID) else {
                continue
            }

            let topInset = menuBarHeightByDisplay[dispID] ?? 32
            let usableTopY = dispBounds.minY + topInset
            let maxUsableHeight = allowedMaxY - usableTopY
            let targetHeight = floor(allowedMaxY - frame.minY)

            if targetHeight >= 220 && AXHelpers.isAttributeSettable(axWin, kAXSizeAttribute) {
                clampedFrameByWID[item.windowID] = frame
                AXHelpers.setSize(axWin, CGSize(width: frame.width, height: targetHeight))
            } else if frame.height <= maxUsableHeight && AXHelpers.isAttributeSettable(axWin, kAXPositionAttribute) {
                let newY = max(usableTopY, floor(allowedMaxY - frame.height))
                if abs(newY - frame.minY) > 2 {
                    clampedFrameByWID[item.windowID] = frame
                    AXHelpers.setFrame(axWin, CGRect(x: frame.minX, y: newY, width: frame.width, height: frame.height))
                }
            }
        }
    }
}
