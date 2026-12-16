import AppKit

private extension NSPasteboard.PasteboardType {
    static let taskbarWindowID = NSPasteboard.PasteboardType("com.local.win10taskbar.window-id")
}

// MARK: - Keyed, Reusable Windows 10 Flat Taskbar Button

@MainActor
public final class TaskbarWindowTileView: NSView, NSDraggingSource {
    public private(set) var windows: [WindowSnapshot]
    public private(set) var primaryWindow: WindowSnapshot
    public private(set) var isCombinedMode: Bool
    public private(set) var hideTitle: Bool

    public var onLeftClick: (([WindowSnapshot], NSView) -> Void)?
    public var onMiddleClick: ((WindowSnapshot) -> Void)?
    public var onFocus: ((WindowSnapshot) -> Void)?
    public var onMinimize: ((WindowSnapshot) -> Void)?
    public var onMaximize: ((WindowSnapshot) -> Void)?
    public var onClose: ((WindowSnapshot) -> Void)?
    public var onQuitApp: ((WindowSnapshot) -> Void)?
    public var onTogglePin: ((WindowSnapshot) -> Void)?
    public var onMoveToFarLeft: ((WindowSnapshot) -> Void)?
    public var onIgnoreApp: ((WindowSnapshot) -> Void)?
    public var onHoverStart: (([WindowSnapshot], NSView) -> Void)?
    public var onHoverEnd: (() -> Void)?
    public var onDismissPreviewNow: (() -> Void)?
    public var onContextMenuVisibilityChanged: ((Bool) -> Void)?
    public var onReorderDrop: ((String, String) -> Void)?
    public var isPinnedProvider: ((String?) -> Bool)?
    public var isMiddleClickCloseEnabled: (() -> Bool)?
    public var indexForWindowID: ((String) -> Int?)?

    public private(set) var sizeWidthConstraint: NSLayoutConstraint!
    public private(set) var sizeHeightConstraint: NSLayoutConstraint!

    private var isHovered = false
    private var dropEdge: NSRectEdge?
    private var trackingAreaRef: NSTrackingArea?
    private var mouseDownPoint: NSPoint?

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let countBadge = NSTextField(labelWithString: "")
    private let accentBar = NSView()
    private let leadingDropBar = NSView()
    private let trailingDropBar = NSView()

    private var titleModeConstraints: [NSLayoutConstraint] = []
    private var iconOnlyConstraints: [NSLayoutConstraint] = []
    private var accentLeadingConstraint: NSLayoutConstraint!
    private var accentTrailingConstraint: NSLayoutConstraint!
    private var accentHeightConstraint: NSLayoutConstraint!

    private static let win10Accent = NSColor(calibratedRed: 0.30, green: 0.76, blue: 1.0, alpha: 1.0)

    public init(windows: [WindowSnapshot], isCombinedMode: Bool, hideTitle: Bool) {
        self.windows = windows
        self.primaryWindow = windows.first(where: \.isActive) ?? windows[0]
        self.isCombinedMode = isCombinedMode
        self.hideTitle = hideTitle
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        registerForDraggedTypes([.taskbarWindowID])

        let w = widthAnchor.constraint(equalToConstant: 160)
        let h = heightAnchor.constraint(equalToConstant: 39)
        self.sizeWidthConstraint = w
        self.sizeHeightConstraint = h
        NSLayoutConstraint.activate([w, h])

        setupSubviews()
        applyModeAndContent(forceLayoutSwitch: true)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// In-place state update (zero view tear-down, preserves hover/drag/click state cleanly!).
    public func update(windows newWindows: [WindowSnapshot], isCombinedMode newCombined: Bool, hideTitle newHideTitle: Bool) {
        let modeChanged = (isCombinedMode != newCombined) || (hideTitle != newHideTitle)
        let dataChanged = (windows != newWindows)
        guard modeChanged || dataChanged else { return }

        self.windows = newWindows
        self.primaryWindow = newWindows.first(where: \.isActive) ?? newWindows[0]
        self.isCombinedMode = newCombined
        self.hideTitle = newHideTitle

        applyModeAndContent(forceLayoutSwitch: modeChanged)
    }

    private func setupSubviews() {
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        titleLabel.textColor = NSColor.white.withAlphaComponent(0.95)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        countBadge.translatesAutoresizingMaskIntoConstraints = false
        countBadge.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        countBadge.textColor = NSColor.white.withAlphaComponent(0.88)
        countBadge.alignment = .center
        countBadge.wantsLayer = true
        countBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        countBadge.layer?.cornerRadius = 2

        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.wantsLayer = true

        leadingDropBar.translatesAutoresizingMaskIntoConstraints = false
        leadingDropBar.wantsLayer = true
        leadingDropBar.layer?.backgroundColor = Self.win10Accent.cgColor
        leadingDropBar.isHidden = true

        trailingDropBar.translatesAutoresizingMaskIntoConstraints = false
        trailingDropBar.wantsLayer = true
        trailingDropBar.layer?.backgroundColor = Self.win10Accent.cgColor
        trailingDropBar.isHidden = true

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(countBadge)
        addSubview(accentBar)
        addSubview(leadingDropBar)
        addSubview(trailingDropBar)

        titleModeConstraints = [
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 18),
            iconView.heightAnchor.constraint(equalToConstant: 18),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]

        iconOnlyConstraints = [
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20),

            countBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
            countBadge.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            countBadge.widthAnchor.constraint(greaterThanOrEqualToConstant: 14),
            countBadge.heightAnchor.constraint(equalToConstant: 13)
        ]

        accentLeadingConstraint = accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5)
        accentTrailingConstraint = accentBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5)
        accentHeightConstraint = accentBar.heightAnchor.constraint(equalToConstant: 2.0)

        NSLayoutConstraint.activate([
            accentLeadingConstraint,
            accentTrailingConstraint,
            accentBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            accentHeightConstraint,

            leadingDropBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            leadingDropBar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            leadingDropBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            leadingDropBar.widthAnchor.constraint(equalToConstant: 2),

            trailingDropBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            trailingDropBar.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            trailingDropBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            trailingDropBar.widthAnchor.constraint(equalToConstant: 2)
        ])

        setAccessibilityRole(.button)
    }

    private func applyModeAndContent(forceLayoutSwitch: Bool) {
        let showTitle = !isCombinedMode && !hideTitle
        let showBadge = isCombinedMode && windows.count > 1

        if forceLayoutSwitch {
            if showTitle {
                NSLayoutConstraint.deactivate(iconOnlyConstraints)
                NSLayoutConstraint.activate(titleModeConstraints)
            } else {
                NSLayoutConstraint.deactivate(titleModeConstraints)
                NSLayoutConstraint.activate(iconOnlyConstraints)
            }
        }

        titleLabel.isHidden = !showTitle
        countBadge.isHidden = !showBadge
        iconView.image = IconCache.shared.icon(for: primaryWindow)

        if showTitle {
            titleLabel.stringValue = primaryWindow.displayTitle
            toolTip = primaryWindow.tooltipText
            setAccessibilityLabel(primaryWindow.tooltipText)
        } else {
            let label = windows.count == 1
                ? primaryWindow.tooltipText
                : "\(primaryWindow.appName) (\(windows.count) windows)"
            toolTip = label
            setAccessibilityLabel(label)
            countBadge.stringValue = "\(windows.count)"
        }

        applyVisualState()
    }

    private func applyVisualState() {
        let hasActive = windows.contains(where: \.isActive)
        let allMinimized = windows.allSatisfy(\.isMinimized)
        let allHiddenOrOtherSpace = windows.allSatisfy { $0.isHidden || $0.isOnOtherSpace }

        let barInset: CGFloat = hasActive ? 0 : (allMinimized ? 12 : 5)
        accentLeadingConstraint.constant = barInset
        accentTrailingConstraint.constant = -barInset
        accentHeightConstraint.constant = hasActive ? 2.5 : 2.0

        let bgAlpha: CGFloat
        if hasActive {
            bgAlpha = isHovered ? 0.25 : 0.17
        } else if isHovered {
            bgAlpha = 0.13
        } else if allMinimized {
            bgAlpha = 0.03
        } else {
            bgAlpha = 0.06
        }
        layer?.backgroundColor = NSColor.white.withAlphaComponent(bgAlpha).cgColor

        let contentAlpha: CGFloat = hasActive ? 1.0 : (allMinimized ? 0.62 : (allHiddenOrOtherSpace ? 0.88 : 1.0))
        iconView.alphaValue = contentAlpha
        titleLabel.alphaValue = contentAlpha

        if hasActive {
            accentBar.layer?.backgroundColor = Self.win10Accent.cgColor
        } else if allMinimized {
            accentBar.layer?.backgroundColor = Self.win10Accent.withAlphaComponent(0.40).cgColor
        } else {
            accentBar.layer?.backgroundColor = Self.win10Accent.withAlphaComponent(0.75).cgColor
        }

        leadingDropBar.isHidden = (dropEdge != .minX)
        trailingDropBar.isHidden = (dropEdge != .maxX)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyVisualState()
        onHoverStart?(windows, self)
    }

    public override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyVisualState()
        onHoverEnd?()
    }

    public override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, !isCombinedMode else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - start.x, current.y - start.y) >= 8 else { return }

        mouseDownPoint = nil
        onDismissPreviewNow?()

        let pbItem = NSPasteboardItem()
        pbItem.setString(primaryWindow.id, forType: .taskbarWindowID)

        let dragItem = NSDraggingItem(pasteboardWriter: pbItem)
        dragItem.setDraggingFrame(bounds, contents: snapshotImage())
        beginDraggingSession(with: [dragItem], event: event, source: self)
    }

    public override func mouseUp(with event: NSEvent) {
        let wasMouseDown = mouseDownPoint != nil
        mouseDownPoint = nil
        guard wasMouseDown else { return }
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        onDismissPreviewNow?()
        onLeftClick?(windows, self)
    }

    public override func otherMouseUp(with event: NSEvent) {
        guard event.buttonNumber == 2, isMiddleClickCloseEnabled?() == true else { return }
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        onDismissPreviewNow?()
        onMiddleClick?(primaryWindow)
    }

    public override func rightMouseDown(with event: NSEvent) {
        onContextMenuVisibilityChanged?(true)
        let menu = buildContextMenu()
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        onContextMenuVisibilityChanged?(false)
    }

    // MARK: - Drag & Drop Reordering

    public func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !isCombinedMode,
              let draggedID = sender.draggingPasteboard.string(forType: .taskbarWindowID),
              draggedID != primaryWindow.id else {
            return []
        }
        // Show trailing indicator when dragging rightward, leading indicator when dragging leftward
        if let srcIdx = indexForWindowID?(draggedID),
           let dstIdx = indexForWindowID?(primaryWindow.id),
           srcIdx < dstIdx {
            dropEdge = .maxX
        } else {
            dropEdge = .minX
        }
        applyVisualState()
        return .move
    }

    public override func draggingExited(_ sender: NSDraggingInfo?) {
        dropEdge = nil
        applyVisualState()
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropEdge = nil
        applyVisualState()
        guard let draggedID = sender.draggingPasteboard.string(forType: .taskbarWindowID),
              draggedID != primaryWindow.id else {
            return false
        }
        onReorderDrop?(draggedID, primaryWindow.id)
        return true
    }

    private func snapshotImage() -> NSImage {
        let img = NSImage(size: bounds.size)
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return img }
        cacheDisplay(in: bounds, to: rep)
        img.addRepresentation(rep)
        return img
    }

    // MARK: - Context Menu

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: primaryWindow.appName)

        let header = NSMenuItem(title: primaryWindow.tooltipText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        if windows.count > 1 {
            for win in windows {
                let item = NSMenuItem(
                    title: win.displayTitle,
                    action: #selector(handleFocusSpecific(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = win
                item.state = win.isActive ? .on : .off
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let focusTitle = primaryWindow.isMinimized ? "Restore" : "Focus Window"
        let focusItem = NSMenuItem(title: focusTitle, action: #selector(handleFocus), keyEquivalent: "")
        focusItem.target = self
        menu.addItem(focusItem)

        let minItem = NSMenuItem(title: "Minimize", action: #selector(handleMinimize), keyEquivalent: "")
        minItem.target = self
        menu.addItem(minItem)

        let maxItem = NSMenuItem(title: "Maximize Above Taskbar", action: #selector(handleMaximize), keyEquivalent: "")
        maxItem.target = self
        menu.addItem(maxItem)

        menu.addItem(.separator())

        let moveLeftItem = NSMenuItem(
            title: "Move to Far Left (Slot 1)",
            action: #selector(handleMoveToFarLeft),
            keyEquivalent: ""
        )
        moveLeftItem.target = self
        menu.addItem(moveLeftItem)

        let isPinned = isPinnedProvider?(primaryWindow.bundleIdentifier) ?? false
        let pinItem = NSMenuItem(
            title: isPinned ? "Unpin from Taskbar" : "Pin to Taskbar",
            action: #selector(handleTogglePin),
            keyEquivalent: ""
        )
        pinItem.target = self
        menu.addItem(pinItem)

        let ignoreItem = NSMenuItem(
            title: "Ignore \(primaryWindow.appName) on Taskbar",
            action: #selector(handleIgnoreApp),
            keyEquivalent: ""
        )
        ignoreItem.target = self
        menu.addItem(ignoreItem)

        menu.addItem(.separator())

        let closeItem = NSMenuItem(title: "Close Window", action: #selector(handleClose), keyEquivalent: "")
        closeItem.target = self
        menu.addItem(closeItem)

        let quitItem = NSMenuItem(title: "Quit \(primaryWindow.appName)", action: #selector(handleQuit), keyEquivalent: "")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    @objc private func handleFocusSpecific(_ sender: NSMenuItem) {
        if let win = sender.representedObject as? WindowSnapshot {
            onFocus?(win)
        }
    }

    @objc private func handleFocus() { onFocus?(primaryWindow) }
    @objc private func handleMinimize() { onMinimize?(primaryWindow) }
    @objc private func handleMaximize() { onMaximize?(primaryWindow) }
    @objc private func handleClose() { onClose?(primaryWindow) }
    @objc private func handleQuit() { onQuitApp?(primaryWindow) }
    @objc private func handleTogglePin() { onTogglePin?(primaryWindow) }
    @objc private func handleMoveToFarLeft() { onMoveToFarLeft?(primaryWindow) }
    @objc private func handleIgnoreApp() { onIgnoreApp?(primaryWindow) }
}

// MARK: - Keyed Pinned App Tile

@MainActor
public final class PinnedAppTileView: NSView {
    public private(set) var pinnedApp: PinnedApp
    public var onClick: ((PinnedApp) -> Void)?
    public var onUnpin: ((PinnedApp) -> Void)?
    public var onIgnore: ((PinnedApp) -> Void)?

    public private(set) var tileHeightConstraint: NSLayoutConstraint!
    private var trackingAreaRef: NSTrackingArea?
    private let iconView = NSImageView()

    public init(pinnedApp: PinnedApp) {
        self.pinnedApp = pinnedApp
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        toolTip = "\(pinnedApp.displayName) (Pinned)"
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(pinnedApp.displayName) (Pinned)")

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.image = IconCache.shared.icon(forFilePath: pinnedApp.appURLPath)
        addSubview(iconView)

        let h = heightAnchor.constraint(equalToConstant: 39)
        self.tileHeightConstraint = h
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 42),
            h,
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 20),
            iconView.heightAnchor.constraint(equalToConstant: 20)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.13).cgColor
    }

    public override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    public override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        onClick?(pinnedApp)
    }

    public override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu(title: pinnedApp.displayName)
        let launchItem = NSMenuItem(title: "Open \(pinnedApp.displayName)", action: #selector(handleLaunch), keyEquivalent: "")
        launchItem.target = self
        menu.addItem(launchItem)

        let unpinItem = NSMenuItem(title: "Unpin from Taskbar", action: #selector(handleUnpin), keyEquivalent: "")
        unpinItem.target = self
        menu.addItem(unpinItem)

        let ignoreItem = NSMenuItem(title: "Ignore \(pinnedApp.displayName) on Taskbar", action: #selector(handleIgnore), keyEquivalent: "")
        ignoreItem.target = self
        menu.addItem(ignoreItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleLaunch() { onClick?(pinnedApp) }
    @objc private func handleUnpin() { onUnpin?(pinnedApp) }
    @objc private func handleIgnore() { onIgnore?(pinnedApp) }
}

// MARK: - Flat Windows 10 Utility Button

@MainActor
public final class FlatTaskbarButton: NSView {
    public var onClick: ((NSView) -> Void)?
    public var onDoubleClick: ((NSView) -> Void)?
    public var hoverColor: NSColor = NSColor.white.withAlphaComponent(0.14)
    public var normalColor: NSColor = .clear

    private var trackingAreaRef: NSTrackingArea?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = hoverColor.cgColor
    }

    public override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = normalColor.cgColor
    }

    public override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        if event.clickCount >= 2, let onDoubleClick {
            onDoubleClick(self)
        } else {
            onClick?(self)
        }
    }
}
