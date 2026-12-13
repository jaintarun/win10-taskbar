import AppKit
import ServiceManagement

/// Native Preferences window that automatically suspends store observation when closed.
@MainActor
public final class PreferencesWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let store: TaskbarStore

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
    private let hoverPreviewCheck = NSButton(checkboxWithTitle: "Show live window previews on hover", target: nil, action: nil)
    private let launchAtLoginCheck = NSButton(checkboxWithTitle: "Launch Win10Taskbar at login", target: nil, action: nil)

    private let ignoredTable = NSTableView()
    private let addRunningAppPopup = NSPopUpButton()
    private let removeIgnoredButton = NSButton(title: "Remove Selected", target: nil, action: nil)

    private let axStatusLabel = NSTextField(labelWithString: "")
    private let srStatusLabel = NSTextField(labelWithString: "")

    private var ignoredList: [IgnoredApp] = []
    private var storeSubscriptionID: UUID?

    public init(store: TaskbarStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 640),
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

        let rootStack = NSStackView()
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.orientation = .vertical
        rootStack.alignment = .leading
        rootStack.spacing = 12
        rootStack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        contentView.addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootStack.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor)
        ])

        rootStack.addArrangedSubview(sectionHeader("Layout & Appearance"))

        for mode in TaskbarCombineMode.allCases { combinePopup.addItem(withTitle: mode.displayName) }
        combinePopup.target = self
        combinePopup.action = #selector(handleCombineChanged)
        rootStack.addArrangedSubview(labeledRow("Taskbar buttons:", control: combinePopup))

        for mode in TaskbarMonitorMode.allCases { monitorPopup.addItem(withTitle: mode.displayName) }
        monitorPopup.target = self
        monitorPopup.action = #selector(handleMonitorChanged)
        rootStack.addArrangedSubview(labeledRow("Multi-monitor:", control: monitorPopup))

        heightSlider.target = self
        heightSlider.action = #selector(handleHeightChanged)
        heightSlider.widthAnchor.constraint(equalToConstant: 210).isActive = true
        heightValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let heightRow = NSStackView(views: [heightSlider, heightValueLabel])
        heightRow.orientation = .horizontal
        heightRow.spacing = 8
        rootStack.addArrangedSubview(labeledRow("Taskbar height:", control: heightRow))

        opacitySlider.target = self
        opacitySlider.action = #selector(handleOpacityChanged)
        opacitySlider.widthAnchor.constraint(equalToConstant: 210).isActive = true
        opacityValueLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        let opacityRow = NSStackView(views: [opacitySlider, opacityValueLabel])
        opacityRow.orientation = .horizontal
        opacityRow.spacing = 8
        rootStack.addArrangedSubview(labeledRow("Bar opacity:", control: opacityRow))

        rootStack.addArrangedSubview(sectionHeader("Behavior"))

        let checks: [(NSButton, Selector)] = [
            (hideTitlesCheck, #selector(handleToggleHideTitles)),
            (showOtherSpacesCheck, #selector(handleToggleOtherSpaces)),
            (reserveSpaceCheck, #selector(handleToggleReserveSpace)),
            (autoHideCheck, #selector(handleToggleAutoHide)),
            (hideFullScreenCheck, #selector(handleToggleHideFullScreen)),
            (middleClickCheck, #selector(handleToggleMiddleClick)),
            (hoverPreviewCheck, #selector(handleToggleHoverPreviews)),
            (launchAtLoginCheck, #selector(handleToggleLaunchAtLogin))
        ]
        for (btn, sel) in checks {
            btn.target = self
            btn.action = sel
            rootStack.addArrangedSubview(btn)
        }

        rootStack.addArrangedSubview(sectionHeader("Ignored Apps (Always Hidden from Taskbar)"))

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("ignoredApp"))
        col.title = "Application"
        col.width = 460
        ignoredTable.addTableColumn(col)
        ignoredTable.headerView = nil
        ignoredTable.dataSource = self
        ignoredTable.delegate = self
        ignoredTable.rowHeight = 22

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = ignoredTable
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.widthAnchor.constraint(equalToConstant: 500).isActive = true
        scroll.heightAnchor.constraint(equalToConstant: 96).isActive = true
        rootStack.addArrangedSubview(scroll)

        addRunningAppPopup.target = self
        addRunningAppPopup.action = #selector(handleAddIgnoredFromPopup)
        addRunningAppPopup.widthAnchor.constraint(equalToConstant: 250).isActive = true

        let ignoreFinderBtn = NSButton(title: "Ignore Finder", target: self, action: #selector(handleQuickIgnoreFinder))
        ignoreFinderBtn.bezelStyle = .rounded

        removeIgnoredButton.target = self
        removeIgnoredButton.action = #selector(handleRemoveIgnored)
        removeIgnoredButton.bezelStyle = .rounded

        let ignoreControls = NSStackView(views: [addRunningAppPopup, ignoreFinderBtn, removeIgnoredButton])
        ignoreControls.orientation = .horizontal
        ignoreControls.spacing = 8
        rootStack.addArrangedSubview(ignoreControls)

        rootStack.addArrangedSubview(sectionHeader("Permissions"))

        let axBtn = NSButton(title: "Open Accessibility Settings", target: self, action: #selector(handleOpenAX))
        axBtn.bezelStyle = .rounded
        let axRow = NSStackView(views: [axStatusLabel, axBtn])
        axRow.orientation = .horizontal
        axRow.spacing = 10
        rootStack.addArrangedSubview(axRow)

        let srBtn = NSButton(title: "Grant Screen Recording (Hover Previews)", target: self, action: #selector(handleOpenSR))
        srBtn.bezelStyle = .rounded
        let srRow = NSStackView(views: [srStatusLabel, srBtn])
        srRow.orientation = .horizontal
        srRow.spacing = 10
        rootStack.addArrangedSubview(srRow)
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
        hoverPreviewCheck.state = s.enableHoverPreviews ? .on : .off

        if refreshLoginItem {
            launchAtLoginCheck.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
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

    // MARK: - Actions (Targeted StateChangeKind -> Zero Redundant Work!)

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
        // Appearance-only change: updates one CALayer alpha without touching discovery or tiles!
        store.updateSettings(.appearance) { $0.backgroundOpacity = pct / 100.0 }
    }

    @objc private func handleToggleHideTitles() {
        let flag = (hideTitlesCheck.state == .on)
        store.updateSettings(.windows) { $0.hideWindowTitles = flag }
    }

    @objc private func handleToggleOtherSpaces() {
        let flag = (showOtherSpacesCheck.state == .on)
        store.updateSettings([.discovery, .windows]) { $0.showOtherSpacesWindows = flag }
    }

    @objc private func handleToggleReserveSpace() {
        let flag = (reserveSpaceCheck.state == .on)
        store.updateSettings(.panelLayout) { $0.reserveTaskbarSpace = flag }
    }

    @objc private func handleToggleAutoHide() {
        let flag = (autoHideCheck.state == .on)
        store.updateSettings(.panelLayout) { $0.autoHide = flag }
    }

    @objc private func handleToggleHideFullScreen() {
        let flag = (hideFullScreenCheck.state == .on)
        store.updateSettings(.panelLayout) { $0.hideInFullScreen = flag }
    }

    @objc private func handleToggleMiddleClick() {
        let flag = (middleClickCheck.state == .on)
        store.updateSettings(.settings) { $0.middleClickCloses = flag }
    }

    @objc private func handleToggleHoverPreviews() {
        let flag = (hoverPreviewCheck.state == .on)
        store.updateSettings(.settings) { $0.enableHoverPreviews = flag }
    }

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

    public func numberOfRows(in tableView: NSTableView) -> Int {
        ignoredList.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < ignoredList.count else { return nil }
        let entry = ignoredList[row]
        let cellID = NSUserInterfaceItemIdentifier("IgnoredCell")
        let label = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField)
            ?? NSTextField(labelWithString: "")
        label.identifier = cellID
        label.font = NSFont.systemFont(ofSize: 12)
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
