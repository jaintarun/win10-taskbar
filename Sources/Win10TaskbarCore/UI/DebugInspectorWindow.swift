import AppKit

/// Live diagnostic window showing all discovered and filtered candidate windows.
/// Only activates debug-entry collection in `TaskbarStore` while the window is open,
/// eliminating wasted allocations during normal operation.
@MainActor
public final class DebugInspectorWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let store: TaskbarStore
    private let tableView = NSTableView()
    private let summaryLabel = NSTextField(labelWithString: "")
    private let showExcludedCheckbox = NSButton(checkboxWithTitle: "Show Excluded Windows", target: nil, action: nil)

    private var entries: [WindowDebugEntry] = []
    private var storeSubscriptionID: UUID?
    private var isActive = false

    public init(store: TaskbarStore) {
        self.store = store
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 520),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Win10Taskbar — Window Debug Inspector"
        window.center()
        super.init(window: window)
        window.delegate = self
        setupUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public func present() {
        if !isActive {
            isActive = true
            store.setDebugInspectorActive(true)
            storeSubscriptionID = store.subscribe { [weak self] _, changes in
                guard changes.contains(.windows) || changes.contains(.discovery) || changes.contains(.permissions) else {
                    return
                }
                self?.reloadData()
            }
        }
        reloadData()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public func windowWillClose(_ notification: Notification) {
        if isActive {
            isActive = false
            store.setDebugInspectorActive(false)
        }
        if let storeSubscriptionID {
            store.unsubscribe(storeSubscriptionID)
            self.storeSubscriptionID = nil
        }
    }

    private func setupUI() {
        guard let contentView = window?.contentView else { return }

        let topBar = NSView()
        topBar.translatesAutoresizingMaskIntoConstraints = false

        summaryLabel.translatesAutoresizingMaskIntoConstraints = false
        summaryLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .medium)

        showExcludedCheckbox.translatesAutoresizingMaskIntoConstraints = false
        showExcludedCheckbox.state = .off
        showExcludedCheckbox.target = self
        showExcludedCheckbox.action = #selector(toggleShowExcluded)

        let refreshButton = NSButton(title: "Refresh", target: self, action: #selector(handleRefresh))
        refreshButton.translatesAutoresizingMaskIntoConstraints = false
        refreshButton.bezelStyle = .rounded

        topBar.addSubview(summaryLabel)
        topBar.addSubview(showExcludedCheckbox)
        topBar.addSubview(refreshButton)

        let columns: [(String, String, CGFloat)] = [
            ("status", "State", 64),
            ("app", "App", 145),
            ("title", "Window Title", 240),
            ("source", "Source", 68),
            ("wid", "WID", 62),
            ("bounds", "Bounds", 125),
            ("reason", "Reason", 190)
        ]

        for (id, title, width) in columns {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            col.title = title
            col.width = width
            tableView.addTableColumn(col)
        }

        tableView.dataSource = self
        tableView.delegate = self
        tableView.usesAlternatingRowBackgroundColors = true
        tableView.rowHeight = 22
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.borderType = .bezelBorder

        contentView.addSubview(topBar)
        contentView.addSubview(scroll)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            topBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            topBar.heightAnchor.constraint(equalToConstant: 28),

            summaryLabel.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
            summaryLabel.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            refreshButton.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
            refreshButton.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            showExcludedCheckbox.trailingAnchor.constraint(equalTo: refreshButton.leadingAnchor, constant: -14),
            showExcludedCheckbox.centerYAnchor.constraint(equalTo: topBar.centerYAnchor),

            scroll.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 12),
            scroll.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -12),
            scroll.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12)
        ])
    }

    @objc private func toggleShowExcluded() { reloadData() }
    @objc private func handleRefresh() { store.triggerScanNow() }

    private func reloadData() {
        let showExcluded = showExcludedCheckbox.state == .on
        let all = store.debugEntries
        let includedCount = all.filter(\.included).count
        let excludedCount = all.count - includedCount
        let axStatus = store.state.isAccessibilityTrusted ? "Trusted" : "NOT Trusted"
        let srStatus = CGPreflightScreenCaptureAccess() ? "Granted" : "Off"

        summaryLabel.stringValue = "Shown: \(includedCount) | Filtered: \(excludedCount) | AX: \(axStatus) | ScreenRec: \(srStatus)"

        entries = showExcluded ? all : all.filter(\.included)
        tableView.reloadData()
    }

    public func numberOfRows(in tableView: NSTableView) -> Int {
        entries.count
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < entries.count, let colID = tableColumn?.identifier.rawValue else { return nil }
        let entry = entries[row]

        let cellID = NSUserInterfaceItemIdentifier("cell-\(colID)")
        let textField = (tableView.makeView(withIdentifier: cellID, owner: self) as? NSTextField)
            ?? {
                let tf = NSTextField(labelWithString: "")
                tf.identifier = cellID
                tf.font = NSFont.systemFont(ofSize: 12)
                tf.lineBreakMode = .byTruncatingTail
                return tf
            }()

        switch colID {
        case "status":
            textField.stringValue = entry.included ? "SHOWN" : "SKIP"
            textField.textColor = entry.included ? .systemGreen : .secondaryLabelColor
        case "app":
            textField.stringValue = entry.appName
            textField.textColor = .labelColor
        case "title":
            textField.stringValue = entry.title.isEmpty ? "(untitled)" : entry.title
            textField.textColor = entry.title.isEmpty ? .secondaryLabelColor : .labelColor
        case "source":
            textField.stringValue = entry.source
            textField.textColor = .labelColor
        case "wid":
            textField.stringValue = "\(entry.windowID)"
            textField.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            textField.textColor = .labelColor
        case "bounds":
            let b = entry.bounds
            textField.stringValue = "\(Int(b.width))x\(Int(b.height)) @(\(Int(b.minX)),\(Int(b.minY)))"
            textField.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            textField.textColor = .secondaryLabelColor
        case "reason":
            textField.stringValue = entry.reason
            textField.textColor = .secondaryLabelColor
        default:
            textField.stringValue = ""
        }

        return textField
    }
}
