import AppKit

/// Authentic Windows 10 bottom taskbar view with keyed tile reuse (no full tear-down/rebuilds),
/// layout-driven adaptive tile widths, and shared minute-aligned clock subscription.
@MainActor
public final class TaskbarView: NSView {
    public let displayID: CGDirectDisplayID
    private let store: TaskbarStore
    private let actions: WindowActionController
    private let previews: WindowPreviewController

    public var onStartClicked: ((NSView) -> Void)?
    public var onClockClicked: ((NSView) -> Void)?
    public var onClockDoubleClicked: (() -> Void)?
    public var onOpenPreferences: (() -> Void)?
    public var onOpenInspector: (() -> Void)?
    public var onRequestAccessibility: (() -> Void)?

    private let effectView = NSVisualEffectView()
    private let darkTintOverlay = NSView()
    private let topBorder = NSView()

    private let startButton = FlatTaskbarButton()
    private let scrollView = NSScrollView()
    private let tilesStack = NSStackView()

    private let rightContainer = NSStackView()
    private let axWarningButton = FlatTaskbarButton()
    private let settingsButton = FlatTaskbarButton()
    private let clockContainer = FlatTaskbarButton()
    private let timeLabel = NSTextField(labelWithString: "")
    private let dateLabel = NSTextField(labelWithString: "")
    private let showDesktopSliver = FlatTaskbarButton()

    // Keyed reusable tile pools (eliminates view/constraint/tracking-area churn on every state change)
    private var pinnedTilesByKey: [String: PinnedAppTileView] = [:]
    private var windowTilesByKey: [String: TaskbarWindowTileView] = [:]
    private var orderedWindowTileKeys: [String] = []
    private var orderedPinnedKeys: [String] = []
    private let dividerView: NSView = {
        let d = NSView()
        d.translatesAutoresizingMaskIntoConstraints = false
        d.wantsLayer = true
        d.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.16).cgColor
        NSLayoutConstraint.activate([
            d.widthAnchor.constraint(equalToConstant: 1),
            d.heightAnchor.constraint(equalToConstant: 20)
        ])
        return d
    }()

    private var clockSubscriptionID: UUID?
    private var lastAppliedScrollWidth: CGFloat = 0

    public init(
        displayID: CGDirectDisplayID,
        store: TaskbarStore,
        actions: WindowActionController,
        previews: WindowPreviewController
    ) {
        self.displayID = displayID
        self.store = store
        self.actions = actions
        self.previews = previews
        super.init(frame: .zero)
        wantsLayer = true
        setupLayout()

        clockSubscriptionID = ClockController.shared.subscribe { [weak self] time, date in
            self?.timeLabel.stringValue = time
            self?.dateLabel.stringValue = date
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func teardown() {
        if let clockSubscriptionID {
            ClockController.shared.unsubscribe(clockSubscriptionID)
            self.clockSubscriptionID = nil
        }
    }

    private func setupLayout() {
        effectView.translatesAutoresizingMaskIntoConstraints = false
        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.appearance = NSAppearance(named: .darkAqua)
        addSubview(effectView)

        darkTintOverlay.translatesAutoresizingMaskIntoConstraints = false
        darkTintOverlay.wantsLayer = true
        darkTintOverlay.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: store.state.settings.backgroundOpacity).cgColor
        addSubview(darkTintOverlay)

        topBorder.translatesAutoresizingMaskIntoConstraints = false
        topBorder.wantsLayer = true
        topBorder.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        addSubview(topBorder)

        // Left: Windows 10 Start button
        startButton.translatesAutoresizingMaskIntoConstraints = false
        startButton.toolTip = "Start — Quick App Launcher"
        startButton.setAccessibilityLabel("Start")
        startButton.onClick = { [weak self] view in
            self?.previews.hideNow()
            self?.onStartClicked?(view)
        }
        let startGlyph = NSImageView()
        startGlyph.translatesAutoresizingMaskIntoConstraints = false
        if let sym = NSImage(systemSymbolName: "square.grid.2x2.fill", accessibilityDescription: "Start") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            startGlyph.image = sym.withSymbolConfiguration(cfg)
            startGlyph.contentTintColor = NSColor.white.withAlphaComponent(0.92)
        }
        startButton.addSubview(startGlyph)
        NSLayoutConstraint.activate([
            startGlyph.centerXAnchor.constraint(equalTo: startButton.centerXAnchor),
            startGlyph.centerYAnchor.constraint(equalTo: startButton.centerYAnchor)
        ])
        addSubview(startButton)

        // Center-left: Scrollable window tiles strip
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false

        let clipView = NSClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView

        tilesStack.translatesAutoresizingMaskIntoConstraints = false
        tilesStack.orientation = .horizontal
        tilesStack.alignment = .centerY
        tilesStack.distribution = .fill
        tilesStack.spacing = 2
        tilesStack.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 4)
        scrollView.documentView = tilesStack
        addSubview(scrollView)

        // Right: Tray + Clock + Show Desktop sliver
        rightContainer.translatesAutoresizingMaskIntoConstraints = false
        rightContainer.orientation = .horizontal
        rightContainer.alignment = .centerY
        rightContainer.spacing = 0
        addSubview(rightContainer)

        axWarningButton.translatesAutoresizingMaskIntoConstraints = false
        axWarningButton.normalColor = NSColor(calibratedRed: 0.72, green: 0.42, blue: 0.05, alpha: 0.85)
        axWarningButton.hoverColor = NSColor(calibratedRed: 0.85, green: 0.50, blue: 0.08, alpha: 0.95)
        axWarningButton.layer?.backgroundColor = axWarningButton.normalColor.cgColor
        axWarningButton.toolTip = "Click to grant Accessibility permission for full window titles & controls"
        axWarningButton.onClick = { [weak self] _ in
            self?.onRequestAccessibility?()
        }
        let axLabel = NSTextField(labelWithString: "⚠ Grant Accessibility")
        axLabel.translatesAutoresizingMaskIntoConstraints = false
        axLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        axLabel.textColor = .white
        axWarningButton.addSubview(axLabel)
        NSLayoutConstraint.activate([
            axLabel.leadingAnchor.constraint(equalTo: axWarningButton.leadingAnchor, constant: 10),
            axLabel.trailingAnchor.constraint(equalTo: axWarningButton.trailingAnchor, constant: -10),
            axLabel.centerYAnchor.constraint(equalTo: axWarningButton.centerYAnchor)
        ])

        settingsButton.translatesAutoresizingMaskIntoConstraints = false
        settingsButton.toolTip = "Taskbar Preferences"
        settingsButton.setAccessibilityLabel("Taskbar Preferences")
        settingsButton.onClick = { [weak self] _ in
            self?.onOpenPreferences?()
        }
        let gearGlyph = NSImageView()
        gearGlyph.translatesAutoresizingMaskIntoConstraints = false
        if let sym = NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Preferences") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
            gearGlyph.image = sym.withSymbolConfiguration(cfg)
            gearGlyph.contentTintColor = NSColor.white.withAlphaComponent(0.80)
        }
        settingsButton.addSubview(gearGlyph)
        NSLayoutConstraint.activate([
            gearGlyph.centerXAnchor.constraint(equalTo: settingsButton.centerXAnchor),
            gearGlyph.centerYAnchor.constraint(equalTo: settingsButton.centerYAnchor),
            settingsButton.widthAnchor.constraint(equalToConstant: 32)
        ])

        clockContainer.translatesAutoresizingMaskIntoConstraints = false
        clockContainer.toolTip = "Click for Calendar • Double-click to open Calendar app"
        clockContainer.setAccessibilityLabel("Clock and Calendar")
        clockContainer.onClick = { [weak self] view in
            self?.previews.hideNow()
            self?.onClockClicked?(view)
        }
        clockContainer.onDoubleClick = { [weak self] _ in
            self?.previews.hideNow()
            self?.onClockDoubleClicked?()
        }

        timeLabel.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        timeLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        timeLabel.alignment = .center

        dateLabel.translatesAutoresizingMaskIntoConstraints = false
        dateLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        dateLabel.textColor = NSColor.white.withAlphaComponent(0.86)
        dateLabel.alignment = .center

        let clockStack = NSStackView(views: [timeLabel, dateLabel])
        clockStack.translatesAutoresizingMaskIntoConstraints = false
        clockStack.orientation = .vertical
        clockStack.alignment = .centerX
        clockStack.spacing = 0
        clockContainer.addSubview(clockStack)
        NSLayoutConstraint.activate([
            clockStack.leadingAnchor.constraint(equalTo: clockContainer.leadingAnchor, constant: 10),
            clockStack.trailingAnchor.constraint(equalTo: clockContainer.trailingAnchor, constant: -10),
            clockStack.centerYAnchor.constraint(equalTo: clockContainer.centerYAnchor)
        ])

        showDesktopSliver.translatesAutoresizingMaskIntoConstraints = false
        showDesktopSliver.toolTip = "Show Desktop"
        showDesktopSliver.setAccessibilityLabel("Show Desktop")
        showDesktopSliver.onClick = { [weak self] _ in
            self?.previews.hideNow()
            self?.actions.toggleShowDesktop()
        }
        let sliverSeparator = NSView()
        sliverSeparator.translatesAutoresizingMaskIntoConstraints = false
        sliverSeparator.wantsLayer = true
        sliverSeparator.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.28).cgColor
        showDesktopSliver.addSubview(sliverSeparator)
        NSLayoutConstraint.activate([
            sliverSeparator.leadingAnchor.constraint(equalTo: showDesktopSliver.leadingAnchor),
            sliverSeparator.topAnchor.constraint(equalTo: showDesktopSliver.topAnchor),
            sliverSeparator.bottomAnchor.constraint(equalTo: showDesktopSliver.bottomAnchor),
            sliverSeparator.widthAnchor.constraint(equalToConstant: 1),
            showDesktopSliver.widthAnchor.constraint(equalToConstant: 8)
        ])

        rightContainer.addArrangedSubview(axWarningButton)
        rightContainer.addArrangedSubview(settingsButton)
        rightContainer.addArrangedSubview(clockContainer)
        rightContainer.addArrangedSubview(showDesktopSliver)

        NSLayoutConstraint.activate([
            effectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            effectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            effectView.topAnchor.constraint(equalTo: topAnchor),
            effectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            darkTintOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            darkTintOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            darkTintOverlay.topAnchor.constraint(equalTo: topAnchor),
            darkTintOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            topBorder.leadingAnchor.constraint(equalTo: leadingAnchor),
            topBorder.trailingAnchor.constraint(equalTo: trailingAnchor),
            topBorder.topAnchor.constraint(equalTo: topAnchor),
            topBorder.heightAnchor.constraint(equalToConstant: 1),

            startButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            startButton.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            startButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            startButton.widthAnchor.constraint(equalToConstant: 46),

            rightContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            rightContainer.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            rightContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            axWarningButton.heightAnchor.constraint(equalTo: rightContainer.heightAnchor),
            settingsButton.heightAnchor.constraint(equalTo: rightContainer.heightAnchor),
            clockContainer.heightAnchor.constraint(equalTo: rightContainer.heightAnchor),
            showDesktopSliver.heightAnchor.constraint(equalTo: rightContainer.heightAnchor),

            scrollView.leadingAnchor.constraint(equalTo: startButton.trailingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: rightContainer.leadingAnchor, constant: -4),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tilesStack.heightAnchor.constraint(equalTo: scrollView.heightAnchor)
        ])
    }

    public override func layout() {
        super.layout()
        let currentScrollWidth = scrollView.bounds.width
        if abs(currentScrollWidth - lastAppliedScrollWidth) > 1 {
            lastAppliedScrollWidth = currentScrollWidth
            updateTileSizes(settings: store.state.settings)
        }
    }

    // MARK: - Targeted State Rendering (Fast-Path Appearance + Keyed Tile Reconciliation)

    public func applyAppearance(settings: TaskbarSettingsState) {
        darkTintOverlay.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: settings.backgroundOpacity).cgColor
        updateTileSizes(settings: settings)
    }

    public func applyPermissionState(isAccessibilityTrusted: Bool) {
        axWarningButton.isHidden = isAccessibilityTrusted
    }

    /// Reconciles tiles in place by stable key: inserts new tiles, removes closed tiles,
    /// updates existing tiles in place, and only rearranges `tilesStack` when ordering actually changes.
    public func reconcile(state: TaskbarState) {
        let settings = state.settings
        axWarningButton.isHidden = state.isAccessibilityTrusted
        darkTintOverlay.layer?.backgroundColor = NSColor(calibratedWhite: 0.06, alpha: settings.backgroundOpacity).cgColor

        let visibleWindows: [WindowSnapshot]
        if settings.monitorMode == .allMonitorsPerDisplay {
            visibleWindows = state.windows.filter { $0.displayID == nil || $0.displayID == displayID }
        } else {
            visibleWindows = state.windows
        }

        let runningBundleIDs = Set(visibleWindows.compactMap(\.bundleIdentifier))
        let idlePinnedApps = settings.pinnedApps.filter { pinned in
            !runningBundleIDs.contains(pinned.bundleIdentifier) &&
            !settings.isIgnored(bundleIdentifier: pinned.bundleIdentifier, appName: pinned.displayName)
        }

        let isCombined = settings.combineMode == .byApp
        let hideTitles = settings.hideWindowTitles

        // Build keyed window groups
        var nextWindowKeys: [String] = []
        var groupsByKey: [String: [WindowSnapshot]] = [:]

        if isCombined {
            for w in visibleWindows {
                let key = "app:\(w.pid)"
                if groupsByKey[key] == nil {
                    nextWindowKeys.append(key)
                    groupsByKey[key] = []
                }
                groupsByKey[key]?.append(w)
            }
        } else {
            for w in visibleWindows {
                nextWindowKeys.append(w.id)
                groupsByKey[w.id] = [w]
            }
        }

        let nextPinnedKeys = idlePinnedApps.map(\.bundleIdentifier)

        // 1. Update or create pinned tiles
        let pinnedKeySet = Set(nextPinnedKeys)
        for key in Array(pinnedTilesByKey.keys) where !pinnedKeySet.contains(key) {
            if let tile = pinnedTilesByKey.removeValue(forKey: key) {
                tilesStack.removeArrangedSubview(tile)
                tile.removeFromSuperview()
            }
        }
        for pinned in idlePinnedApps where pinnedTilesByKey[pinned.bundleIdentifier] == nil {
            let tile = PinnedAppTileView(pinnedApp: pinned)
            tile.onClick = { [weak self] app in self?.actions.launchOrFocusPinnedApp(app) }
            tile.onUnpin = { [weak self] app in self?.store.unpin(bundleIdentifier: app.bundleIdentifier) }
            tile.onIgnore = { [weak self] app in self?.store.ignoreApp(bundleIdentifier: app.bundleIdentifier, displayName: app.displayName) }
            pinnedTilesByKey[pinned.bundleIdentifier] = tile
        }

        // 2. Update in place or create window tiles (zero teardown of existing tiles!)
        let windowKeySet = Set(nextWindowKeys)
        for key in Array(windowTilesByKey.keys) where !windowKeySet.contains(key) {
            if let tile = windowTilesByKey.removeValue(forKey: key) {
                tilesStack.removeArrangedSubview(tile)
                tile.removeFromSuperview()
            }
        }
        for key in nextWindowKeys {
            guard let group = groupsByKey[key] else { continue }
            if let existing = windowTilesByKey[key] {
                existing.update(windows: group, isCombinedMode: isCombined, hideTitle: hideTitles)
            } else {
                let tile = makeWindowTile(windows: group, isCombined: isCombined, hideTitles: hideTitles)
                windowTilesByKey[key] = tile
            }
        }

        // 3. Reorder arrangedSubviews ONLY when structure or ordering changed
        let orderChanged = (nextPinnedKeys != orderedPinnedKeys) || (nextWindowKeys != orderedWindowTileKeys)
        orderedPinnedKeys = nextPinnedKeys
        orderedWindowTileKeys = nextWindowKeys

        if orderChanged {
            var desiredViews: [NSView] = []
            desiredViews.reserveCapacity(nextPinnedKeys.count + nextWindowKeys.count + 1)

            for key in nextPinnedKeys {
                if let v = pinnedTilesByKey[key] { desiredViews.append(v) }
            }
            if !nextPinnedKeys.isEmpty && !nextWindowKeys.isEmpty {
                desiredViews.append(dividerView)
            }
            for key in nextWindowKeys {
                if let v = windowTilesByKey[key] { desiredViews.append(v) }
            }

            // Diff arrangedSubviews minimally in-order
            for v in tilesStack.arrangedSubviews where !desiredViews.contains(v) {
                tilesStack.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            for (index, view) in desiredViews.enumerated() {
                if index < tilesStack.arrangedSubviews.count && tilesStack.arrangedSubviews[index] === view {
                    continue
                }
                if tilesStack.arrangedSubviews.contains(view) {
                    tilesStack.removeArrangedSubview(view)
                }
                tilesStack.insertArrangedSubview(view, at: min(index, tilesStack.arrangedSubviews.count))
            }
        }

        updateTileSizes(settings: settings)
    }

    private func updateTileSizes(settings: TaskbarSettingsState) {
        let tileHeight = max(30, settings.taskbarHeight - 1)
        for tile in pinnedTilesByKey.values {
            tile.tileHeightConstraint.constant = tileHeight
        }

        let isCompact = (settings.combineMode == .byApp) || settings.hideWindowTitles
        let pinnedWidth = CGFloat(orderedPinnedKeys.count) * 44 + (orderedPinnedKeys.isEmpty ? 0 : 8)
        let scrollWidth = scrollView.bounds.width > 0 ? scrollView.bounds.width : max(300, bounds.width - 200)
        let availableWidth = max(200, scrollWidth - pinnedWidth - 8)

        let tileWidth: CGFloat
        if isCompact {
            tileWidth = 46
        } else if orderedWindowTileKeys.isEmpty {
            tileWidth = 176
        } else {
            let spacingTotal = CGFloat(max(0, orderedWindowTileKeys.count - 1)) * 2
            let fitted = floor((availableWidth - spacingTotal) / CGFloat(orderedWindowTileKeys.count))
            tileWidth = min(176, max(104, fitted))
        }

        for key in orderedWindowTileKeys {
            guard let tile = windowTilesByKey[key] else { continue }
            if tile.sizeWidthConstraint.constant != tileWidth {
                tile.sizeWidthConstraint.constant = tileWidth
            }
            if tile.sizeHeightConstraint.constant != tileHeight {
                tile.sizeHeightConstraint.constant = tileHeight
            }
        }
    }

    private func makeWindowTile(windows: [WindowSnapshot], isCombined: Bool, hideTitles: Bool) -> TaskbarWindowTileView {
        let tile = TaskbarWindowTileView(windows: windows, isCombinedMode: isCombined, hideTitle: hideTitles)
        tile.isPinnedProvider = { [weak self] bid in
            self?.store.state.settings.isPinned(bundleIdentifier: bid) ?? false
        }
        tile.isMiddleClickCloseEnabled = { [weak self] in
            self?.store.state.settings.middleClickCloses ?? true
        }
        tile.indexForWindowID = { [weak self] id in
            self?.orderedWindowTileKeys.firstIndex(of: id)
        }
        tile.onLeftClick = { [weak self] items, anchorView in
            guard let self else { return }
            if items.count == 1 {
                self.actions.toggleFocusOrMinimize(items[0])
            } else {
                self.showGroupPickerMenu(for: items, anchorView: anchorView)
            }
        }
        tile.onMiddleClick = { [weak self] item in self?.actions.closeWindow(item) }
        tile.onFocus = { [weak self] item in self?.actions.focus(item) }
        tile.onMinimize = { [weak self] item in self?.actions.minimize(item) }
        tile.onMaximize = { [weak self] item in self?.actions.maximizeAboveTaskbar(item) }
        tile.onClose = { [weak self] item in self?.actions.closeWindow(item) }
        tile.onQuitApp = { [weak self] item in self?.actions.quitApp(item) }
        tile.onTogglePin = { [weak self] item in
            self?.store.togglePin(
                bundleIdentifier: item.bundleIdentifier,
                displayName: item.appName,
                bundlePath: item.appBundlePath
            )
        }
        tile.onMoveToFarLeft = { [weak self] item in
            self?.store.moveWindowToFarLeft(id: item.id)
        }
        tile.onIgnoreApp = { [weak self] item in
            self?.store.ignoreApp(bundleIdentifier: item.bundleIdentifier, displayName: item.appName)
        }
        tile.onHoverStart = { [weak self] items, view in
            self?.previews.scheduleShow(for: items, anchorView: view)
        }
        tile.onHoverEnd = { [weak self] in
            self?.previews.scheduleHide()
        }
        tile.onDismissPreviewNow = { [weak self] in
            self?.previews.hideNow()
        }
        tile.onContextMenuVisibilityChanged = { [weak self] isOpen in
            self?.previews.setSuppressed(isOpen)
        }
        tile.onReorderDrop = { [weak self] sourceID, targetID in
            self?.store.reorderWindow(id: sourceID, targetID: targetID)
        }
        return tile
    }

    // MARK: - Taskbar Empty-Area Context Menu

    public override func rightMouseDown(with event: NSEvent) {
        previews.setSuppressed(true)
        let menu = NSMenu(title: "Taskbar")
        let settings = store.state.settings

        let prefItem = NSMenuItem(title: "Taskbar Preferences...", action: #selector(handleOpenPreferences), keyEquivalent: "")
        prefItem.target = self
        menu.addItem(prefItem)

        let inspItem = NSMenuItem(title: "Window Debug Inspector...", action: #selector(handleOpenInspector), keyEquivalent: "")
        inspItem.target = self
        menu.addItem(inspItem)

        menu.addItem(.separator())

        let reserveSpaceItem = NSMenuItem(title: "Reserve Taskbar Space", action: #selector(handleToggleReserveSpace), keyEquivalent: "")
        reserveSpaceItem.target = self
        reserveSpaceItem.state = settings.reserveTaskbarSpace ? .on : .off
        menu.addItem(reserveSpaceItem)

        let autoHideItem = NSMenuItem(title: "Auto-Hide Taskbar", action: #selector(handleToggleAutoHide), keyEquivalent: "")
        autoHideItem.target = self
        autoHideItem.state = settings.autoHide ? .on : .off
        menu.addItem(autoHideItem)

        let otherSpacesItem = NSMenuItem(title: "Show Windows from Other Spaces", action: #selector(handleToggleOtherSpaces), keyEquivalent: "")
        otherSpacesItem.target = self
        otherSpacesItem.state = settings.showOtherSpacesWindows ? .on : .off
        menu.addItem(otherSpacesItem)

        menu.addItem(.separator())

        let showDesk = NSMenuItem(title: "Show the Desktop", action: #selector(handleShowDesktop), keyEquivalent: "")
        showDesk.target = self
        menu.addItem(showDesk)

        let saveOrderItem = NSMenuItem(title: "Save Current Window Order", action: #selector(handleSaveCurrentOrder), keyEquivalent: "")
        saveOrderItem.target = self
        menu.addItem(saveOrderItem)

        let refreshItem = NSMenuItem(title: "Refresh Windows", action: #selector(handleRefresh), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
        previews.setSuppressed(false)
    }

    @objc private func handleOpenPreferences() { onOpenPreferences?() }
    @objc private func handleOpenInspector() { onOpenInspector?() }
    @objc private func handleToggleReserveSpace() { store.updateSettings(.panelLayout) { $0.reserveTaskbarSpace.toggle() } }
    @objc private func handleToggleAutoHide() { store.updateSettings(.panelLayout) { $0.autoHide.toggle() } }
    @objc private func handleToggleOtherSpaces() { store.updateSettings([.discovery, .windows]) { $0.showOtherSpacesWindows.toggle() } }
    @objc private func handleShowDesktop() { actions.toggleShowDesktop() }
    @objc private func handleSaveCurrentOrder() { store.saveCurrentWindowOrder() }
    @objc private func handleRefresh() { store.triggerScanNow() }

    private func showGroupPickerMenu(for items: [WindowSnapshot], anchorView: NSView) {
        previews.setSuppressed(true)
        let menu = NSMenu(title: items.first?.appName ?? "Windows")
        for item in items {
            let menuItem = NSMenuItem(
                title: item.displayTitle,
                action: #selector(handlePickedWindow(_:)),
                keyEquivalent: ""
            )
            menuItem.target = self
            menuItem.representedObject = item
            menuItem.state = item.isActive ? .on : .off
            menu.addItem(menuItem)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorView.bounds.maxY + 4), in: anchorView)
        previews.setSuppressed(false)
    }

    @objc private func handlePickedWindow(_ sender: NSMenuItem) {
        if let item = sender.representedObject as? WindowSnapshot {
            actions.focus(item)
        }
    }
}
