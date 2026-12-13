import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Windows 10-style floating thumbnail preview panel shown above a taskbar tile on hover.
/// - Bounded LRU thumbnail cache keyed by `pid:windowID` (max 24 entries, pruned against live windows, purged on revocation)
/// - Parallel streaming thumbnail capture so each card updates the instant its capture completes
/// - Exposes `isVisible` and `panelFrame` so Auto-Hide never collapses the taskbar while hovering a preview
@MainActor
public final class WindowPreviewController {
    private struct CacheKey: Hashable {
        let pid: pid_t
        let windowID: CGWindowID
    }

    private let store: TaskbarStore
    private let actions: WindowActionController
    private var panel: NSPanel?
    private var showTimer: Timer?
    private var hideTimer: Timer?
    private var currentCaptureTask: Task<Void, Never>?
    private var isMouseInsidePreview = false
    private var isSuppressed = false
    private var currentTargetID: String?
    private var storeSubscriptionID: UUID?

    private var thumbnailCache: [CacheKey: NSImage] = [:]
    private var lruOrder: [CacheKey] = []
    private let maxCachedThumbnails = 24
    private var activeCardsByWID: [CGWindowID: PreviewCardView] = [:]
    private var activePIDByWID: [CGWindowID: pid_t] = [:]

    public var isVisible: Bool {
        panel?.isVisible == true
    }

    public var panelFrame: NSRect? {
        guard let panel, panel.isVisible else { return nil }
        return panel.frame
    }

    public init(store: TaskbarStore, actions: WindowActionController) {
        self.store = store
        self.actions = actions

        storeSubscriptionID = store.subscribe { [weak self] state, changes in
            guard changes.contains(.windows) else { return }
            self?.pruneCache(liveCGWindowIDs: state.liveCGWindowIDs)
        }
    }

    public func stop() {
        hideNow()
        if let storeSubscriptionID {
            store.unsubscribe(storeSubscriptionID)
            self.storeSubscriptionID = nil
        }
        thumbnailCache.removeAll()
        lruOrder.removeAll()
    }

    public func setSuppressed(_ suppressed: Bool) {
        isSuppressed = suppressed
        if suppressed {
            hideNow()
        }
    }

    public func scheduleShow(for windows: [WindowSnapshot], anchorView: NSView) {
        guard !isSuppressed, store.state.settings.enableHoverPreviews, !windows.isEmpty else { return }

        hideTimer?.invalidate()
        hideTimer = nil

        let targetID = windows.map(\.id).joined(separator: ",")
        if currentTargetID == targetID, panel?.isVisible == true {
            return
        }

        showTimer?.invalidate()
        showTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isSuppressed else { return }
                self.presentPreview(for: windows, anchorView: anchorView, targetID: targetID)
            }
        }
    }

    public func scheduleHide() {
        showTimer?.invalidate()
        showTimer = nil

        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: 0.16, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isMouseInsidePreview else { return }
                self.hideNow()
            }
        }
    }

    public func hideNow() {
        showTimer?.invalidate()
        showTimer = nil
        hideTimer?.invalidate()
        hideTimer = nil
        currentCaptureTask?.cancel()
        currentCaptureTask = nil
        currentTargetID = nil
        isMouseInsidePreview = false
        activeCardsByWID.removeAll()
        activePIDByWID.removeAll()
        panel?.orderOut(nil)
    }

    // MARK: - Bounded LRU Thumbnail Cache

    private func cachedThumbnail(for item: WindowSnapshot) -> NSImage? {
        let key = CacheKey(pid: item.pid, windowID: item.windowID)
        guard let img = thumbnailCache[key] else { return nil }
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
            lruOrder.append(key)
        }
        return img
    }

    private func storeThumbnail(_ image: NSImage, pid: pid_t, windowID: CGWindowID) {
        let key = CacheKey(pid: pid, windowID: windowID)
        thumbnailCache[key] = image
        if let idx = lruOrder.firstIndex(of: key) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(key)

        while lruOrder.count > maxCachedThumbnails {
            let oldest = lruOrder.removeFirst()
            thumbnailCache.removeValue(forKey: oldest)
        }
    }

    private func pruneCache(liveCGWindowIDs: Set<CGWindowID>) {
        guard !thumbnailCache.isEmpty else { return }
        if !CGPreflightScreenCaptureAccess() {
            thumbnailCache.removeAll()
            lruOrder.removeAll()
            return
        }
        let deadKeys = thumbnailCache.keys.filter { !liveCGWindowIDs.contains($0.windowID) }
        for key in deadKeys {
            thumbnailCache.removeValue(forKey: key)
            lruOrder.removeAll { $0 == key }
        }
    }

    // MARK: - Presentation & Streaming Capture

    private func presentPreview(for windows: [WindowSnapshot], anchorView: NSView, targetID: String) {
        guard let anchorWindow = anchorView.window else { return }
        currentTargetID = targetID
        currentCaptureTask?.cancel()

        let hasScreenRecording = CGPreflightScreenCaptureAccess()
        if !hasScreenRecording && !thumbnailCache.isEmpty {
            thumbnailCache.removeAll()
            lruOrder.removeAll()
        }

        let cardWidth: CGFloat = 248
        let cardHeight: CGFloat = 178
        let spacing: CGFloat = 8
        let padding: CGFloat = 8
        let displayed = Array(windows.prefix(4))

        let totalWidth = CGFloat(displayed.count) * cardWidth + CGFloat(max(0, displayed.count - 1)) * spacing + padding * 2
        let totalHeight = cardHeight + padding * 2

        let anchorRectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorRectOnScreen = anchorWindow.convertToScreen(anchorRectInWindow)

        var originX = anchorRectOnScreen.midX - totalWidth / 2
        let originY = anchorRectOnScreen.maxY + 6

        let screen = anchorWindow.screen ?? NSScreen.main
        let backingScale = screen?.backingScaleFactor ?? 2.0
        if let screen {
            originX = max(screen.frame.minX + 6, min(originX, screen.frame.maxX - totalWidth - 6))
        }

        let frame = NSRect(x: originX, y: originY, width: totalWidth, height: totalHeight)
        let previewPanel = ensurePanel(frame: frame)

        let container = PreviewContainerView(frame: NSRect(origin: .zero, size: frame.size))
        container.onMouseEntered = { [weak self] in
            self?.isMouseInsidePreview = true
            self?.hideTimer?.invalidate()
        }
        container.onMouseExited = { [weak self] in
            self?.isMouseInsidePreview = false
            self?.scheduleHide()
        }

        activeCardsByWID.removeAll()
        activePIDByWID.removeAll()

        for (index, item) in displayed.enumerated() {
            let x = padding + CGFloat(index) * (cardWidth + spacing)
            let cached = cachedThumbnail(for: item)
            let card = PreviewCardView(
                item: item,
                cachedThumbnail: cached,
                needsScreenRecordingPermission: !hasScreenRecording,
                frame: NSRect(x: x, y: padding, width: cardWidth, height: cardHeight)
            )
            card.onSelect = { [weak self] win in
                self?.hideNow()
                self?.actions.focus(win)
            }
            card.onClose = { [weak self] win in
                self?.hideNow()
                self?.actions.closeWindow(win)
            }
            card.onRequestScreenRecording = { [weak self] in
                self?.hideNow()
                CGRequestScreenCaptureAccess()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
            container.addSubview(card)
            activeCardsByWID[item.windowID] = card
            activePIDByWID[item.windowID] = item.pid
        }

        previewPanel.setFrame(frame, display: true)
        previewPanel.contentView = container
        previewPanel.orderFrontRegardless()

        if hasScreenRecording {
            let targetWIDs = displayed.map(\.windowID)
            currentCaptureTask = Task { [weak self] in
                await Self.streamThumbnails(for: targetWIDs, backingScale: backingScale) { wid, cgImage in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self, self.currentTargetID == targetID else { return }
                            let img = NSImage(
                                cgImage: cgImage,
                                size: NSSize(
                                    width: CGFloat(cgImage.width) / backingScale,
                                    height: CGFloat(cgImage.height) / backingScale
                                )
                            )
                            if let pid = self.activePIDByWID[wid] {
                                self.storeThumbnail(img, pid: pid, windowID: wid)
                            }
                            self.activeCardsByWID[wid]?.setThumbnail(img)
                        }
                    }
                }
            }
        }
    }

    private func ensurePanel(frame: NSRect) -> NSPanel {
        if let existing = panel { return existing }
        let p = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 2)
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        panel = p
        return p
    }

    /// Captures all target thumbnails concurrently and streams each CGImage back as soon as it finishes.
    private nonisolated static func streamThumbnails(
        for windowIDs: [CGWindowID],
        backingScale: CGFloat,
        onCaptured: @escaping @Sendable (CGWindowID, CGImage) -> Void
    ) async {
        guard !windowIDs.isEmpty else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return
        }

        let targetSet = Set(windowIDs)
        let matching = content.windows.filter { targetSet.contains($0.windowID) && $0.frame.width > 10 && $0.frame.height > 10 }
        let pixelWidth = Int(236.0 * backingScale)

        await withTaskGroup(of: Void.self) { group in
            for scWin in matching {
                group.addTask {
                    if Task.isCancelled { return }
                    let filter = SCContentFilter(desktopIndependentWindow: scWin)
                    let config = SCStreamConfiguration()
                    let aspect = scWin.frame.width / max(1, scWin.frame.height)
                    let clampedAspect = max(0.5, min(3.2, aspect))
                    config.width = pixelWidth
                    config.height = max(140, min(Int(200.0 * backingScale), Int(Double(pixelWidth) / clampedAspect)))
                    config.showsCursor = false
                    config.scalesToFit = true

                    if let cgImage = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                       !Task.isCancelled {
                        onCaptured(scWin.windowID, cgImage)
                    }
                }
            }
        }
    }
}

// MARK: - Preview Container & Card Views

@MainActor
private final class PreviewContainerView: NSView {
    var onMouseEntered: (() -> Void)?
    var onMouseExited: (() -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.96).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        layer?.cornerRadius = 2
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) { onMouseEntered?() }
    override func mouseExited(with event: NSEvent) { onMouseExited?() }
}

@MainActor
private final class PreviewCardView: NSView {
    let item: WindowSnapshot
    let thumbnailImageView = NSImageView()
    var onSelect: ((WindowSnapshot) -> Void)?
    var onClose: ((WindowSnapshot) -> Void)?
    var onRequestScreenRecording: (() -> Void)?

    private var trackingAreaRef: NSTrackingArea?
    private let closeButton = NSButton()
    private let permissionButton = NSButton()
    private let needsScreenRecordingPermission: Bool

    init(
        item: WindowSnapshot,
        cachedThumbnail: NSImage?,
        needsScreenRecordingPermission: Bool,
        frame: NSRect
    ) {
        self.item = item
        self.needsScreenRecordingPermission = needsScreenRecordingPermission
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
        layer?.cornerRadius = 2
        setupCard(cachedThumbnail: cachedThumbnail)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setThumbnail(_ image: NSImage) {
        thumbnailImageView.imageScaling = .scaleProportionallyUpOrDown
        thumbnailImageView.image = image
        permissionButton.isHidden = true
    }

    private func setupCard(cachedThumbnail: NSImage?) {
        let appIcon = IconCache.shared.icon(for: item)

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = appIcon
        iconView.imageScaling = .scaleProportionallyUpOrDown

        let titleLabel = NSTextField(labelWithString: item.displayTitle)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.title = "×"
        closeButton.isBordered = false
        closeButton.font = NSFont.systemFont(ofSize: 15, weight: .regular)
        closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.75)
        closeButton.target = self
        closeButton.action = #selector(handleClose)

        thumbnailImageView.translatesAutoresizingMaskIntoConstraints = false
        thumbnailImageView.wantsLayer = true
        thumbnailImageView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        thumbnailImageView.layer?.cornerRadius = 2
        thumbnailImageView.layer?.masksToBounds = true

        if let cachedThumbnail {
            thumbnailImageView.imageScaling = .scaleProportionallyUpOrDown
            thumbnailImageView.image = cachedThumbnail
        } else {
            thumbnailImageView.imageScaling = .scaleNone
            let fallbackIcon = appIcon.copy() as? NSImage ?? appIcon
            fallbackIcon.size = NSSize(width: 44, height: 44)
            thumbnailImageView.image = fallbackIcon
        }

        permissionButton.translatesAutoresizingMaskIntoConstraints = false
        permissionButton.title = "Enable Live Previews..."
        permissionButton.bezelStyle = .rounded
        permissionButton.controlSize = .small
        permissionButton.target = self
        permissionButton.action = #selector(handleRequestPermission)
        permissionButton.isHidden = !needsScreenRecordingPermission || cachedThumbnail != nil

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(closeButton)
        addSubview(thumbnailImageView)
        addSubview(permissionButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            closeButton.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: 20),
            closeButton.heightAnchor.constraint(equalToConstant: 20),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: iconView.centerYAnchor),

            thumbnailImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            thumbnailImageView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            thumbnailImageView.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 6),
            thumbnailImageView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),

            permissionButton.centerXAnchor.constraint(equalTo: thumbnailImageView.centerXAnchor),
            permissionButton.bottomAnchor.constraint(equalTo: thumbnailImageView.bottomAnchor, constant: -8)
        ])
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
    }

    override func mouseExited(with event: NSEvent) {
        layer?.backgroundColor = NSColor.white.withAlphaComponent(0.05).cgColor
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        if closeButton.frame.contains(loc) { return }
        if !permissionButton.isHidden && permissionButton.frame.contains(loc) { return }
        onSelect?(item)
    }

    @objc private func handleClose() { onClose?(item) }
    @objc private func handleRequestPermission() { onRequestScreenRecording?() }
}
