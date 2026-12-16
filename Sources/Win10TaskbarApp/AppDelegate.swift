import AppKit
import Win10TaskbarCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var store: TaskbarStore!
    private var actions: WindowActionController!
    private var clampController: WindowClampController!
    private var previews: WindowPreviewController!
    private var startMenu: StartMenuCoordinator!
    private var calendarPopover: CalendarPopoverCoordinator!
    private var taskbarController: TaskbarWindowController!
    private var inspectorController: DebugInspectorWindowController?
    private var preferencesController: PreferencesWindowController?
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store = TaskbarStore()
        actions = WindowActionController(store: store)
        clampController = WindowClampController(store: store)
        previews = WindowPreviewController(store: store, actions: actions)
        startMenu = StartMenuCoordinator(actions: actions)
        calendarPopover = CalendarPopoverCoordinator { [weak self] in
            self?.openMacCalendarApp()
        }
        taskbarController = TaskbarWindowController(store: store, actions: actions, previews: previews)

        taskbarController.onStartClicked = { [weak self] anchorView in
            self?.calendarPopover.close()
            self?.startMenu.toggle(relativeTo: anchorView)
        }
        taskbarController.onClockClicked = { [weak self] anchorView in
            self?.calendarPopover.toggle(relativeTo: anchorView)
        }
        taskbarController.onClockDoubleClicked = { [weak self] in
            self?.calendarPopover.close()
            self?.openMacCalendarApp()
        }
        taskbarController.onOpenPreferences = { [weak self] in
            self?.openPreferences()
        }
        taskbarController.onOpenInspector = { [weak self] in
            self?.openInspector()
        }
        taskbarController.onRequestAccessibility = { [weak self] in
            self?.requestAccessibilityAndOpenSettings()
        }
        taskbarController.isAuxiliaryOverlayOpen = { [weak self] in
            guard let self else { return false }
            return self.startMenu.isShown || self.calendarPopover.isShown
        }

        setupStatusItem()
        store.start()
        clampController.start()
        taskbarController.start()

        if !store.state.isAccessibilityTrusted {
            store.requestAccessibilityPermission()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        calendarPopover?.close()
        taskbarController?.stop()
        clampController?.stop()
        previews?.stop()
        actions?.stop()
        store?.stop()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            if let img = NSImage(systemSymbolName: "dock.rectangle", accessibilityDescription: "Win10Taskbar") {
                img.isTemplate = true
                button.image = img
            } else {
                button.title = "TB"
            }
            button.toolTip = "Win10Taskbar"
        }

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = store.state
        let settings = state.settings

        let header = NSMenuItem(
            title: "Win10Taskbar — \(state.windows.count) window(s)",
            action: nil,
            keyEquivalent: ""
        )
        header.isEnabled = false
        menu.addItem(header)

        if !state.isAccessibilityTrusted {
            let axItem = NSMenuItem(
                title: "Grant Accessibility Permission...",
                action: #selector(handleRequestAccessibility),
                keyEquivalent: ""
            )
            axItem.target = self
            menu.addItem(axItem)
        } else {
            let axOK = NSMenuItem(title: "Accessibility: Connected", action: nil, keyEquivalent: "")
            axOK.isEnabled = false
            menu.addItem(axOK)
        }

        menu.addItem(.separator())

        let prefItem = NSMenuItem(title: "Preferences...", action: #selector(handleOpenPreferences), keyEquivalent: ",")
        prefItem.target = self
        menu.addItem(prefItem)

        let toggleVis = NSMenuItem(
            title: settings.isVisible ? "Hide Taskbar" : "Show Taskbar",
            action: #selector(handleToggleVisibility),
            keyEquivalent: ""
        )
        toggleVis.target = self
        menu.addItem(toggleVis)

        // Combine Mode submenu
        let combineMenu = NSMenu()
        for mode in TaskbarCombineMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(handleSelectCombineMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (settings.combineMode == mode) ? .on : .off
            combineMenu.addItem(item)
        }
        let combineParent = NSMenuItem(title: "Taskbar Buttons", action: nil, keyEquivalent: "")
        combineParent.submenu = combineMenu
        menu.addItem(combineParent)

        // Monitor Mode submenu
        let monitorMenu = NSMenu()
        for mode in TaskbarMonitorMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(handleSelectMonitorMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (settings.monitorMode == mode) ? .on : .off
            monitorMenu.addItem(item)
        }
        let monitorParent = NSMenuItem(title: "Multi-Monitor Mode", action: nil, keyEquivalent: "")
        monitorParent.submenu = monitorMenu
        menu.addItem(monitorParent)

        // Ignored Apps submenu
        let ignoredMenu = NSMenu()
        let finderIgnored = settings.isIgnored(bundleIdentifier: "com.apple.finder", appName: "Finder")
        let finderToggle = NSMenuItem(
            title: finderIgnored ? "Un-ignore Finder" : "Ignore Finder",
            action: #selector(handleToggleIgnoreFinder),
            keyEquivalent: ""
        )
        finderToggle.target = self
        ignoredMenu.addItem(finderToggle)

        if !settings.ignoredApps.isEmpty {
            ignoredMenu.addItem(.separator())
            let subHeader = NSMenuItem(title: "Click to Un-ignore:", action: nil, keyEquivalent: "")
            subHeader.isEnabled = false
            ignoredMenu.addItem(subHeader)

            for app in settings.ignoredApps {
                let item = NSMenuItem(title: app.displayName, action: #selector(handleUnignoreApp(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = app.bundleIdentifier
                ignoredMenu.addItem(item)
            }
        }
        let ignoredParent = NSMenuItem(
            title: "Ignored Apps (\(settings.ignoredApps.count))",
            action: nil,
            keyEquivalent: ""
        )
        ignoredParent.submenu = ignoredMenu
        menu.addItem(ignoredParent)

        menu.addItem(.separator())

        let otherSpacesItem = NSMenuItem(
            title: "Show Windows from Other Spaces",
            action: #selector(handleToggleOtherSpaces),
            keyEquivalent: ""
        )
        otherSpacesItem.target = self
        otherSpacesItem.state = settings.showOtherSpacesWindows ? .on : .off
        menu.addItem(otherSpacesItem)

        let reserveSpaceItem = NSMenuItem(
            title: "Reserve Taskbar Space (Keep Windows Above Bar)",
            action: #selector(handleToggleReserveSpace),
            keyEquivalent: ""
        )
        reserveSpaceItem.target = self
        reserveSpaceItem.state = settings.reserveTaskbarSpace ? .on : .off
        menu.addItem(reserveSpaceItem)

        let autoHideItem = NSMenuItem(
            title: "Auto-Hide Taskbar",
            action: #selector(handleToggleAutoHide),
            keyEquivalent: ""
        )
        autoHideItem.target = self
        autoHideItem.state = settings.autoHide ? .on : .off
        menu.addItem(autoHideItem)

        let previewItem = NSMenuItem(
            title: "Hover Window Previews",
            action: #selector(handleTogglePreviews),
            keyEquivalent: ""
        )
        previewItem.target = self
        previewItem.state = settings.enableHoverPreviews ? .on : .off
        menu.addItem(previewItem)

        menu.addItem(.separator())

        let saveOrderItem = NSMenuItem(title: "Save Current Window Order", action: #selector(handleSaveCurrentOrder), keyEquivalent: "")
        saveOrderItem.target = self
        menu.addItem(saveOrderItem)

        let inspectorItem = NSMenuItem(title: "Window Debug Inspector...", action: #selector(handleOpenInspector), keyEquivalent: "d")
        inspectorItem.target = self
        menu.addItem(inspectorItem)

        let refreshItem = NSMenuItem(title: "Refresh Windows Now", action: #selector(handleRefreshNow), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Win10Taskbar", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleRequestAccessibility() { requestAccessibilityAndOpenSettings() }
    @objc private func handleOpenPreferences() { openPreferences() }
    @objc private func handleToggleVisibility() { store.updateSettings(.panelLayout) { $0.isVisible.toggle() } }
    @objc private func handleToggleOtherSpaces() { store.updateSettings([.discovery, .windows]) { $0.showOtherSpacesWindows.toggle() } }
    @objc private func handleToggleReserveSpace() { store.updateSettings(.panelLayout) { $0.reserveTaskbarSpace.toggle() } }
    @objc private func handleToggleAutoHide() { store.updateSettings(.panelLayout) { $0.autoHide.toggle() } }
    @objc private func handleTogglePreviews() { store.updateSettings(.settings) { $0.enableHoverPreviews.toggle() } }

    @objc private func handleToggleIgnoreFinder() {
        if store.state.settings.isIgnored(bundleIdentifier: "com.apple.finder", appName: "Finder") {
            store.unignoreApp(bundleIdentifier: "com.apple.finder")
        } else {
            store.ignoreApp(bundleIdentifier: "com.apple.finder", displayName: "Finder")
        }
    }

    @objc private func handleUnignoreApp(_ sender: NSMenuItem) {
        if let bid = sender.representedObject as? String {
            store.unignoreApp(bundleIdentifier: bid)
        }
    }

    @objc private func handleSelectCombineMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let mode = TaskbarCombineMode(rawValue: raw) {
            store.updateSettings(.windows) { $0.combineMode = mode }
        }
    }

    @objc private func handleSelectMonitorMode(_ sender: NSMenuItem) {
        if let raw = sender.representedObject as? String,
           let mode = TaskbarMonitorMode(rawValue: raw) {
            store.updateSettings(.panelLayout) { $0.monitorMode = mode }
        }
    }

    @objc private func handleSaveCurrentOrder() { store.saveCurrentWindowOrder() }
    @objc private func handleOpenInspector() { openInspector() }
    @objc private func handleRefreshNow() { store.triggerScanNow() }
    @objc private func handleQuit() { NSApp.terminate(nil) }

    private func requestAccessibilityAndOpenSettings() {
        store.requestAccessibilityPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func openMacCalendarApp() {
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal")
            ?? URL(fileURLWithPath: "/System/Applications/Calendar.app")
        actions.launchApp(at: url)
    }

    private func openPreferences() {
        if preferencesController == nil {
            preferencesController = PreferencesWindowController(store: store)
        }
        preferencesController?.present()
    }

    private func openInspector() {
        if inspectorController == nil {
            inspectorController = DebugInspectorWindowController(store: store)
        }
        inspectorController?.present()
    }
}
