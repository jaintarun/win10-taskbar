import AppKit

/// Manages one Windows 10 TaskbarPanel per active monitor.
/// Reacts selectively to `StateChangeKind` so appearance changes never rebuild panels,
/// and coordinates Auto-Hide with hover previews and the Start popover.
@MainActor
public final class TaskbarWindowController {
    private let store: TaskbarStore
    private let actions: WindowActionController
    private let previews: WindowPreviewController

    private var panels: [CGDirectDisplayID: TaskbarPanel] = [:]
    private var views: [CGDirectDisplayID: TaskbarView] = [:]

    public var onStartClicked: ((NSView) -> Void)?
    public var onClockClicked: ((NSView) -> Void)?
    public var onClockDoubleClicked: (() -> Void)?
    public var onOpenPreferences: (() -> Void)?
    public var onOpenInspector: (() -> Void)?
    public var onRequestAccessibility: (() -> Void)?
    /// Returns true if an anchored auxiliary UI (like Start popover) is open and should prevent auto-hide.
    public var isAuxiliaryOverlayOpen: (() -> Bool)?

    private var storeSubscriptionID: UUID?
    private var screenObserver: NSObjectProtocol?
    private var autoHideTimer: Timer?

    public init(store: TaskbarStore, actions: WindowActionController, previews: WindowPreviewController) {
        self.store = store
        self.actions = actions
        self.previews = previews

        storeSubscriptionID = store.subscribe { [weak self] state, changes in
            self?.handleStoreUpdate(state: state, changes: changes)
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rebuildPanels(state: self.store.state)
                self.reconcileAllViews(state: self.store.state)
            }
        }
    }

    public func start() {
        let state = store.state
        rebuildPanels(state: state)
        updateAutoHideTimer(state: state)
        reconcileAllViews(state: state)
    }

    public func stop() {
        autoHideTimer?.invalidate()
        autoHideTimer = nil
        previews.hideNow()
        if let storeSubscriptionID {
            store.unsubscribe(storeSubscriptionID)
            self.storeSubscriptionID = nil
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        closeAllPanels()
    }

    private func handleStoreUpdate(state: TaskbarState, changes: StateChangeKind) {
        if changes.contains(.panelLayout) {
            rebuildPanels(state: state)
            updateAutoHideTimer(state: state)
        }

        if changes.contains(.windows) || changes.contains(.panelLayout) {
            updateFullScreenVisibility(state: state)
            reconcileAllViews(state: state)
        } else if changes.contains(.appearance) {
            for view in views.values {
                view.applyAppearance(settings: state.settings)
            }
        } else if changes.contains(.permissions) {
            for view in views.values {
                view.applyPermissionState(isAccessibilityTrusted: state.isAccessibilityTrusted)
            }
        }
    }

    private func rebuildPanels(state: TaskbarState) {
        let settings = state.settings
        guard settings.isVisible else {
            previews.hideNow()
            closeAllPanels()
            return
        }

        let screens: [NSScreen]
        if settings.monitorMode == .primaryOnly {
            if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main {
                screens = [primary]
            } else {
                screens = []
            }
        } else {
            screens = NSScreen.screens
        }

        let targetIDs = Set(screens.map { TaskbarPanel.displayID(for: $0) })

        for id in Array(panels.keys) where !targetIDs.contains(id) {
            views.removeValue(forKey: id)?.teardown()
            panels.removeValue(forKey: id)?.close()
        }

        for screen in screens {
            let id = TaskbarPanel.displayID(for: screen)
            let isHiddenForFS = settings.hideInFullScreen && state.fullScreenDisplayIDs.contains(id)

            if let existing = panels[id] {
                existing.applyFullScreenBehavior(hideInFullScreen: settings.hideInFullScreen)
                let shouldAutoHide = settings.autoHide && existing.isAutoHidden
                existing.updateFrame(for: screen, height: settings.taskbarHeight, hidden: shouldAutoHide)
                if isHiddenForFS {
                    existing.orderOut(nil)
                } else {
                    existing.orderFrontRegardless()
                }
            } else {
                let panel = TaskbarPanel(
                    screen: screen,
                    height: settings.taskbarHeight,
                    hideInFullScreen: settings.hideInFullScreen
                )
                let taskbarView = TaskbarView(displayID: id, store: store, actions: actions, previews: previews)
                taskbarView.onStartClicked = { [weak self] anchor in self?.onStartClicked?(anchor) }
                taskbarView.onClockClicked = { [weak self] anchor in self?.onClockClicked?(anchor) }
                taskbarView.onClockDoubleClicked = { [weak self] in self?.onClockDoubleClicked?() }
                taskbarView.onOpenPreferences = { [weak self] in self?.onOpenPreferences?() }
                taskbarView.onOpenInspector = { [weak self] in self?.onOpenInspector?() }
                taskbarView.onRequestAccessibility = { [weak self] in self?.onRequestAccessibility?() }
                panel.contentView = taskbarView
                if !isHiddenForFS {
                    panel.orderFrontRegardless()
                }
                panels[id] = panel
                views[id] = taskbarView
            }
        }
    }

    private func reconcileAllViews(state: TaskbarState) {
        for view in views.values {
            view.reconcile(state: state)
        }
    }

    private func updateFullScreenVisibility(state: TaskbarState) {
        let settings = state.settings
        guard settings.isVisible else { return }

        for (displayID, panel) in panels {
            let shouldHideForFS = settings.hideInFullScreen && state.fullScreenDisplayIDs.contains(displayID)
            if shouldHideForFS {
                panel.orderOut(nil)
            } else if !panel.isVisible {
                panel.orderFrontRegardless()
            }
        }
    }

    private func updateAutoHideTimer(state: TaskbarState) {
        autoHideTimer?.invalidate()
        autoHideTimer = nil

        let settings = state.settings
        guard settings.autoHide && settings.isVisible else {
            for screen in NSScreen.screens {
                let id = TaskbarPanel.displayID(for: screen)
                panels[id]?.updateFrame(for: screen, height: settings.taskbarHeight, hidden: false, animated: true)
            }
            return
        }

        let timer = Timer.scheduledTimer(withTimeInterval: 0.14, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.evaluateAutoHide()
            }
        }
        timer.tolerance = 0.04
        autoHideTimer = timer
    }

    private func evaluateAutoHide() {
        let settings = store.state.settings
        guard settings.autoHide && settings.isVisible else { return }

        let mouse = NSEvent.mouseLocation
        let height = settings.taskbarHeight
        let overlayOpen = isAuxiliaryOverlayOpen?() == true
        let previewFrame = previews.panelFrame

        for screen in NSScreen.screens {
            let id = TaskbarPanel.displayID(for: screen)
            guard let panel = panels[id] else { continue }

            let insideX = mouse.x >= screen.frame.minX && mouse.x <= screen.frame.maxX
            let triggerZoneY = panel.isAutoHidden ? (screen.frame.minY + 4) : (screen.frame.minY + height + 10)
            let insideBarZone = insideX && mouse.y >= screen.frame.minY && mouse.y <= triggerZoneY
            let insidePreviewZone = previewFrame.map { $0.insetBy(dx: -8, dy: -10).contains(mouse) } ?? false

            let shouldReveal = insideBarZone || insidePreviewZone || overlayOpen

            if shouldReveal && panel.isAutoHidden {
                panel.updateFrame(for: screen, height: height, hidden: false, animated: true)
            } else if !shouldReveal && !panel.isAutoHidden {
                previews.hideNow()
                panel.updateFrame(for: screen, height: height, hidden: true, animated: true)
            }
        }
    }

    private func closeAllPanels() {
        for view in views.values {
            view.teardown()
        }
        for panel in panels.values {
            panel.close()
        }
        views.removeAll()
        panels.removeAll()
    }
}
