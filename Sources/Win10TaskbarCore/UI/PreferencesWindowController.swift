import AppKit
import ServiceManagement

/// Native tabbed Preferences window (General, Slot Order, Ignored & Permissions).
/// Automatically suspends store observation when closed.
@MainActor
public final class PreferencesWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let store: TaskbarStore

    private let tabView = NSTabView()

    // Tab 1: General
    private let combinePopup = NSPopUpButton()
    private let monitorPopup = NSPopUpButton()
    private let heightSlider = NSSlider(value: 40, minValue: 34, maxValue: 52, target: nil, action: nil)
    private let heightValueLabel = NSTextField(labelWithString: "40 px")
    private let opacitySlider = NSSlider(value: 78, minValue: 35, maxValue: 100, target: nil, action: nil)
    private let opacityValueLabel = NSTextField(labelWithString: "78%")

    private let hideTitlesCheck = NSButton(checkboxWithTitle: "Hide window titles (icons-only buttons)", target: nil, action: nil)
    private let showOtherSpacesCheck = NSButton(checkboxWithTitle: "Show windows from other macOS Spaces", target: nil, action: nil)
    private let reserveSpaceCheck = NSButton(checkboxWithTitle: "Reserve taskbar space (keep maximized windows above bar)", target: nil, action: nil)
    private let autoHideCheck = NSButton(checkboxWithTitle: "Auto-hide taskbar (reveal at bottom edge)", target: nil, action: nil)
    private let hideFullScreenCheck = NSButton(checkboxWithTitle: "Hide taskbar on displays with a fullscreen app", target: nil, action: nil)
    private let middleClickCheck = NSButton(checkboxWithTitle: "Middle-click taskbar button to close window", target: nil, action: nil)
    private let clickActiveMinimizesCheck = NSButton(checkboxWithTitle: "Click active taskbar button to minimize window", target: nil, action: nil)
    private let hoverPreviewCheck = NSButton(checkboxWithTitle: "Show live window previews on hover", target: nil, action: nil)
    private let launchAtLoginCheck = NSButton(checkboxWithTitle: "Launch Win10Taskbar at login", target: nil, action: nil)

    // Tab 2: Saved Slot Order
    private let slotsTable = NSTableView()
    private var savedSlots: [SavedSlot] = []

    // Tab 3: Ignored Apps & Permissions
    private let ignoredTable = NSTableView()
    private let addRunningAppPopup = NSPopUpButton()
    private let axStatusLabel = NSTextField(labelWithString: "")
    private let srStatusLabel = NSTextField(labelWithString: "")
    private var ignoredList: [IgnoredApp] = []

    private var storeSubscriptionID: UUID?

    public init(store: TaskbarStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 495),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Win10Taskbar Preferences"
        window.center()
        super.init(window: window)
        window.delegate = self
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func present() {
        attachSubscriptionIfNeeded()
        syncFromState(store.state, refreshLoginItem: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        if let storeSubscriptionID {
            store.unsubscribe(storeSubscriptionID)
            self.storeSubscriptionID = nil
        }
    }

    private func attachSubscriptionIfNeeded() {
        guard storeSubscriptionID == nil else { return }
        storeSubscriptionID = store.subscribe { [weak self] state, changes in
            guard changes.contains(.settings) || changes.contains(.permissions) else { return }
            self?.syncFromState(state, refreshLoginItem: false)
        }
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        tabView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(tabView)
        NSLayoutConstraint.activate([
            tabView.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            tabView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            tabView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            tabView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -14)
        ])

        let generalItem = NSTabViewItem(identifier: "general")
        generalItem.label = "General"
        generalItem.view = buildGeneralTab()
        tabView.addTabViewItem(generalItem)

        let slotsItem = NSTabViewItem(identifier: "slots")
        slotsItem.label = "Slot Order"
        slotsItem.view = buildSlotOrderTab()
        tabView.addTabViewItem(slotsItem)

        let ignoredItem = NSTabViewItem(identifier: "ignored")
        ignoredItem.label = "Ignored & Permissions"
        ignoredItem.view = buildIgnoredAndPermissionsTab()
        tabView.addTabViewItem(ignoredItem)
    }

    private func buildGeneralTab() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor)
        ])

        stack.addArrangedSubview(sectionHeader("Layout & Appearance"))

        for mode in TaskbarCombineMode.allCases { combinePopup.addItem(withTitle: mode.displayName) }
        combinePopup.target = self
        combinePopup.action = #selector(handleCombineChanged)
        stack.addArrangedSubview(labeledRow("Taskbar buttons:", control: combinePopup))

        for mode in TaskbarMonitorMode.allCases { monitorPopup.addItem(withTitle: mode.displayName) }
        monitorPopup.target = self
        monitorPopup.action = #selector(handleMonitorChanged)
        stack.addArrangedSubview(labeledRow("Multi-monitor:", control: monitorPopup))

        heightSlider.target = self
        heightSlider.action = #selector(handleHeightChanged)
        heightSlider.widthAnchor.constraint(equalToConstant: 210).isActive = true
        heightValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let heightRow = NSStackView(views: [heightSlider, heightValueLabel])
        heightRow.orientation = .horizontal
        heightRow.spacing = 8
        stack.addArrangedSubview(labeledRow("Taskbar height:", control: heightRow))

        opacitySlider.target = self
        opacitySlider.action = #selector(handleOpacityChanged)
        opacitySlider.widthAnchor.constraint(equalToConstant: 210).isActive = true
        opacityValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let opacityRow = NSStackView(views: [opacitySlider, opacityValueLabel])
        opacityRow.orientation = .horizontal
        opacityRow.spacing = 8
        stack.addArrangedSubview(labeledRow("Bar opacity:", control: opacityRow))

        stack.addArrangedSubview(sectionHeader("Behavior"))

        let checks: [(NSButton, Selector)] = [
            (hideTitlesCheck, #selector(handleToggleHideTitles)),
            (showOtherSpacesCheck, #selector(handleToggleOtherSpaces)),
            (reserveSpaceCheck, #selector(handleToggleReserveSpace)),
            (autoHideCheck, #selector(handleToggleAutoHide)),
            (hideFullScreenCheck, #selector(handleToggleHideFullScreen)),
            (middleClickCheck, #selector(handleToggleMiddleClick)),
            (clickActiveMinimizesCheck, #selector(handleToggleClickActiveMinimizes)),
            (hoverPreviewCheck, #selector(handleToggleHoverPreviews)),
            (launchAtLoginCheck, #selector(handleToggleLaunchAtLogin))
        ]
        for (btn, sel) in checks {
            btn.target = self
            btn.action = sel
            stack.addArrangedSubview(btn)
        }

        return container
    }

    private func buildSlotOrderTab() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        stack.addArrangedSubview(sectionHeader("Persistent Smart Slot Order (Reboot-Proof)"))

        let desc = NSTextField(wrappingLabelWithString: "Drag taskbar tiles into your preferred order or click Save Current Order. Apps and multi-profile Chrome sessions automatically snap back into these exact left-to-right slots across restarts and reboots.")
        desc.font = NSFont.systemFont(ofSize: 12)
        desc.textColor = .secondaryLabelColor
        desc.preferredMaxLayoutWidth = 490
        stack.addArrangedSubview(desc)

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("savedSlot"))
        col.title = "Slot"
        col.width = 480
        slotsTable.addTableColumn(col)
        slotsTable.headerView = nil
        slotsTable.dataSource = self
        slotsTable.delegate = self
        slotsTable.rowHeight = 24
        slotsTable.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = slotsTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.widthAnchor.constraint(equalToConstant: 495).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 240).isActive = true
        stack.addArrangedSubview(scroll)

        let upBtn = NSButton(title: "Move Up ↑", target: self, action: #selector(handleMoveSlotUp))
        upBtn.bezelStyle = .rounded

        let downBtn = NSButton(title: "Move Down ↓", target: self, action: #selector(handleMoveSlotDown))
        downBtn.bezelStyle = .rounded

        let saveBtn = NSButton(title: "Save Current Order", target: self, action: #selector(handleSaveCurrentOrder))
        saveBtn.bezelStyle = .rounded

        let removeBtn = NSButton(title: "Remove", target: self, action: #selector(handleRemoveSlot))
        removeBtn.bezelStyle = .rounded

        let clearBtn = NSButton(title: "Clear All", target: self, action: #selector(handleClearSlots))
        clearBtn.bezelStyle = .rounded

        let controls = NSStackView(views: [upBtn, downBtn, saveBtn, removeBtn, clearBtn])
        controls.orientation = .horizontal
        controls.spacing = 6
        stack.addArrangedSubview(controls)

        return container
    }

    private func buildIgnoredAndPermissionsTab() -> NSView {
        let container = NSView()
        let stack = NSStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor)
        ])

        stack.addArrangedSubview(sectionHeader("Ignored Apps (Always Hidden from Taskbar)"))

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ignoredApp"))
        col.title = "Application"
        col.width = 480
        ignoredTable.addTableColumn(col)
        ignoredTable.headerView = nil
        ignoredTable.dataSource = self
        ignoredTable.delegate = self
        ignoredTable.rowHeight = 22
        ignoredTable.usesAlternatingRowBackgroundColors = true

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = ignoredTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.widthAnchor.constraint(equalToConstant: 495).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 150).isActive = true
        stack.addArrangedSubview(scroll)

        addRunningAppPopup.target = self
        addRunningAppPopup.action = #selector(handleAddIgnoredFromPopup)
        addRunningAppPopup.widthAnchor.constraint(equalToConstant: 240).isActive = true

        let ignoreFinderBtn = NSButton(title: "Ignore Finder", target: self, action: #selector(handleQuickIgnoreFinder))
        ignoreFinderBtn.bezelStyle = .rounded

        let removeIgnoredBtn = NSButton(title: "Remove Selected", target: self, action: #selector(handleRemoveIgnored))
        removeIgnoredBtn.bezelStyle = .rounded

        let ignoreControls = NSStackView(views: [addRunningAppPopup, ignoreFinderBtn, removeIgnoredBtn])
        ignoreControls.orientation = .horizontal
        ignoreControls.spacing = 8
        stack.addArrangedSubview(ignoreControls)

        stack.addArrangedSubview(sectionHeader("Permissions"))

        let axBtn = NSButton(title: "Open Accessibility Settings", target: self, action: #selector(handleOpenAX))
        axBtn.bezelStyle = .rounded
        let axRow = NSStackView(views: [axStatusLabel, axBtn])
        axRow.orientation = .horizontal
        axRow.spacing = 10
        stack.addArrangedSubview(axRow)

        let srBtn = NSButton(title: "Grant Screen Recording (Hover Previews)", target: self, action: #selector(handleOpenSR))
        srBtn.bezelStyle = .rounded
        let srRow = NSStackView(views: [srStatusLabel, srBtn])
        srRow.orientation = .horizontal
        srRow.spacing = 10
        stack.addArrangedSubview(srRow)

        return container
    }

    private func syncFromState(_ state: TaskbarState, refreshLoginItem: Bool) {
        let s = state.settings
        if let idx = TaskbarCombineMode.allCases.firstIndex(of: s.combineMode) {
            combinePopup.selectItem(at: idx)
        }
        if let idx = TaskbarMonitorMode.allCases.firstIndex(of: s.monitorMode) {
            monitorPopup.selectItem(at: idx)
        }
        heightSlider.doubleValue = Double(s.taskbarHeight)
        heightValueLabel.stringValue = "\(Int(s.taskbarHeight)) px"

        let opacityPct = Int(round(s.backgroundOpacity * 100))
        opacitySlider.doubleValue = Double(opacityPct)
        opacityValueLabel.stringValue = "\(opacityPct)%"

        hideTitlesCheck.state = s.hideWindowTitles ? .on : .off
        showOtherSpacesCheck.state = s.showOtherSpacesWindows ? .on : .off
        reserveSpaceCheck.state = s.reserveTaskbarSpace ? .on : .off
        autoHideCheck.state = s.autoHide ? .on : .off
        hideFullScreenCheck.state = s.hideInFullScreen ? .on : .off
        middleClickCheck.state = s.middleClickCloses ? .on : .off
        clickActiveMinimizesCheck.state = s.clickActiveWindowMinimizes ? .on : .off
        hoverPreviewCheck.state = s.enableHoverPreviews ? .on : .off

        if refreshLoginItem {
            launchAtLoginCheck.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        }

        if savedSlots != s.savedSlotOrder {
            let prevSelection = slotsTable.selectedRow
            savedSlots = s.savedSlotOrder
            slotsTable.reloadData()
            if prevSelection >= 0 && prevSelection < savedSlots.count {
                slotsTable.selectRowIndexes(IndexSet(integer: prevSelection), byExtendingSelection: false)
            }
        }

        if ignoredList != s.ignoredApps {
            ignoredList = s.ignoredApps
            ignoredTable.reloadData()
        }
        reloadRunningAppPopup(settings: s)

        axStatusLabel.stringValue = state.isAccessibilityTrusted ? "Accessibility: Granted" : "Accessibility: Not Granted"
        axStatusLabel.textColor = state.isAccessibilityTrusted ? .systemGreen : .systemOrange

        let srOK = CGPreflightScreenCaptureAccess()
        srStatusLabel.stringValue = srOK ? "Screen Recording: Granted" : "Screen Recording: Optional (for thumbnails)"
        srStatusLabel.textColor = srOK ? .systemGreen : .secondaryLabelColor
    }

    private func reloadRunningAppPopup(settings: TaskbarSettingsState) {
        addRunningAppPopup.removeAllItems()
        addRunningAppPopup.addItem(withTitle: "Ignore a running app...")

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isTerminated }
            .filter { !settings.isIgnored(bundleIdentifier: $0.bundleIdentifier, appName: $0.localizedName ?? "") }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }

        var seen = Set<String>()
        for app in apps {
            let name = app.localizedName ?? "App"
            let key = app.bundleIdentifier ?? "name:\(name)"
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.representedObject = (app.bundleIdentifier, name)
            addRunningAppPopup.menu?.addItem(item)
        }
    }

    // MARK: - General Actions

    @objc private func handleCombineChanged() {
        let idx = combinePopup.indexOfSelectedItem
        if idx >= 0 && idx < TaskbarCombineMode.allCases.count {
            let mode = TaskbarCombineMode.allCases[idx]
            store.updateSettings(.windows) { $0.combineMode = mode }
        }
    }

    @objc private func handleMonitorChanged() {
        let idx = monitorPopup.indexOfSelectedItem
        if idx >= 0 && idx < TaskbarMonitorMode.allCases.count {
            let mode = TaskbarMonitorMode.allCases[idx]
            store.updateSettings(.panelLayout) { $0.monitorMode = mode }
        }
    }

    @objc private func handleHeightChanged() {
        let val = round(heightSlider.doubleValue)
        heightValueLabel.stringValue = "\(Int(val)) px"
        store.updateSettings([.panelLayout, .appearance]) { $0.taskbarHeight = CGFloat(val) }
    }

    @objc private func handleOpacityChanged() {
        let pct = round(opacitySlider.doubleValue)
        opacityValueLabel.stringValue = "\(Int(pct))%"
        store.updateSettings(.appearance) { $0.backgroundOpacity = pct / 100.0 }
    }

    @objc private func handleToggleHideTitles() { store.updateSettings(.windows) { $0.hideWindowTitles = (hideTitlesCheck.state == .on) } }
    @objc private func handleToggleOtherSpaces() { store.updateSettings([.discovery, .windows]) { $0.showOtherSpacesWindows = (showOtherSpacesCheck.state == .on) } }
    @objc private func handleToggleReserveSpace() { store.updateSettings(.panelLayout) { $0.reserveTaskbarSpace = (reserveSpaceCheck.state == .on) } }
    @objc private func handleToggleAutoHide() { store.updateSettings(.panelLayout) { $0.autoHide = (autoHideCheck.state == .on) } }
    @objc private func handleToggleHideFullScreen() { store.updateSettings(.panelLayout) { $0.hideInFullScreen = (hideFullScreenCheck.state == .on) } }
    @objc private func handleToggleMiddleClick() { store.updateSettings(.settings) { $0.middleClickCloses = (middleClickCheck.state == .on) } }
    @objc private func handleToggleClickActiveMinimizes() { store.updateSettings(.settings) { $0.clickActiveWindowMinimizes = (clickActiveMinimizesCheck.state == .on) } }
    @objc private func handleToggleHoverPreviews() { store.updateSettings(.settings) { $0.enableHoverPreviews = (hoverPreviewCheck.state == .on) } }

    @objc private func handleToggleLaunchAtLogin() {
        do {
            if launchAtLoginCheck.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginCheck.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
            let alert = NSAlert()
            alert.messageText = "Could not update Login Item"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
    }

    // MARK: - Slot Order Actions

    @objc private func handleMoveSlotUp() {
        let row = slotsTable.selectedRow
        guard row > 0, row < savedSlots.count else { return }
        store.moveSavedSlot(fromIndex: row, toIndex: row - 1)
        slotsTable.selectRowIndexes(IndexSet(integer: row - 1), byExtendingSelection: false)
    }

    @objc private func handleMoveSlotDown() {
        let row = slotsTable.selectedRow
        guard row >= 0, row < savedSlots.count - 1 else { return }
        store.moveSavedSlot(fromIndex: row, toIndex: row + 1)
        slotsTable.selectRowIndexes(IndexSet(integer: row + 1), byExtendingSelection: false)
    }

    @objc private func handleSaveCurrentOrder() {
        store.saveCurrentWindowOrder()
    }

    @objc private func handleRemoveSlot() {
        let row = slotsTable.selectedRow
        guard row >= 0, row < savedSlots.count else { return }
        store.removeSavedSlot(key: savedSlots[row].key)
    }

    @objc private func handleClearSlots() {
        store.clearSavedSlotOrder()
    }

    // MARK: - Ignored Apps & Permissions Actions

    @objc private func handleAddIgnoredFromPopup() {
        guard addRunningAppPopup.indexOfSelectedItem > 0,
              let pair = addRunningAppPopup.selectedItem?.representedObject as? (String?, String) else { return }
        store.ignoreApp(bundleIdentifier: pair.0, displayName: pair.1)
    }

    @objc private func handleQuickIgnoreFinder() {
        store.ignoreApp(bundleIdentifier: "com.apple.finder", displayName: "Finder")
    }

    @objc private func handleRemoveIgnored() {
        let row = ignoredTable.selectedRow
        guard row >= 0, row < ignoredList.count else { return }
        store.unignoreApp(bundleIdentifier: ignoredList[row].bundleIdentifier)
    }

    @objc private func handleOpenAX() {
        store.requestAccessibilityPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func handleOpenSR() {
        CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Table DataSource & Delegate

    public func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView === slotsTable {
            return savedSlots.count
        }
        return ignoredList.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === slotsTable {
            guard row < savedSlots.count else { return nil }
            let slot = savedSlots[row]
            let cellID = NSUserInterfaceItemIdentifier("SavedSlotCell")
            let label = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField)
                ?? NSTextField(labelWithString: "")
            label.identifier = cellID
            label.font = NSFont.systemFont(ofSize: 12.5)
            label.lineBreakMode = .byTruncatingTail
            label.stringValue = "\(row + 1).  \(slot.displayName)"
            return label
        }

        guard row < ignoredList.count else { return nil }
        let entry = ignoredList[row]
        let cellID = NSUserInterfaceItemIdentifier("IgnoredCell")
        let label = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField)
            ?? NSTextField(labelWithString: "")
        label.identifier = cellID
        label.font = NSFont.systemFont(ofSize: 12)
        label.lineBreakMode = .byTruncatingTail
        label.stringValue = "\(entry.displayName)  (\(entry.bundleIdentifier))"
        return label
    }

    private func sectionHeader(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    private func labeledRow(_ title: String, control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.font = NSFont.systemFont(ofSize: 12.5)
        label.widthAnchor.constraint(equalToConstant: 120).isActive = true
        let row = NSStackView(views: [label, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return row
    }
}
