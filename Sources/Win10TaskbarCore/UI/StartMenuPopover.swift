import AppKit

/// Lightweight Start menu coordinator owning the NSPopover externally (no VC <-> NSPopover retain cycle),
/// scanning installed apps asynchronously off-main and loading row icons lazily via `IconCache`.
@MainActor
public final class StartMenuCoordinator {
    private let popover = NSPopover()
    private let contentVC: StartMenuContentViewController

    public var isShown: Bool {
        popover.isShown
    }

    public init(actions: WindowActionController) {
        self.contentVC = StartMenuContentViewController(actions: actions)
        self.contentVC.onRequestClose = { [weak self] in
            self?.popover.performClose(nil)
        }
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = contentVC
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 320, height: 420)
    }

    public func toggle(relativeTo anchorView: NSView) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        contentVC.prepareForPresentation()
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
        contentVC.focusSearchField()
    }
}

@MainActor
private final class StartMenuContentViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct AppEntry: Sendable {
        let name: String
        let path: String
    }

    private let actions: WindowActionController
    var onRequestClose: (() -> Void)?

    private let searchField = NSSearchField()
    private let tableView = NSTableView()

    private var allApps: [AppEntry] = []
    private var filteredApps: [AppEntry] = []
    private var lastScanTime: Date = .distantPast
    private var isScanning = false

    init(actions: WindowActionController) {
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 420))
        root.wantsLayer = true
        root.appearance = NSAppearance(named: .darkAqua)

        let bgEffect = NSVisualEffectView()
        bgEffect.translatesAutoresizingMaskIntoConstraints = false
        bgEffect.material = .hudWindow
        bgEffect.blendingMode = .behindWindow
        bgEffect.state = .active
        bgEffect.appearance = NSAppearance(named: .darkAqua)

        let darkBacking = NSView()
        darkBacking.translatesAutoresizingMaskIntoConstraints = false
        darkBacking.wantsLayer = true
        darkBacking.layer?.backgroundColor = NSColor(calibratedWhite: 0.10, alpha: 0.94).cgColor

        root.addSubview(bgEffect)
        root.addSubview(darkBacking)
        NSLayoutConstraint.activate([
            bgEffect.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bgEffect.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bgEffect.topAnchor.constraint(equalTo: root.topAnchor),
            bgEffect.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            darkBacking.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            darkBacking.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            darkBacking.topAnchor.constraint(equalTo: root.topAnchor),
            darkBacking.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])

        let titleLabel = NSTextField(labelWithString: "Applications")
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .white

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = "Type to search apps..."
        searchField.delegate = self

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        col.width = 290
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.dataSource = self
        tableView.delegate = self
        tableView.rowHeight = 32
        tableView.backgroundColor = .clear
        tableView.target = self
        tableView.action = #selector(handleRowClick)

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder

        root.addSubview(titleLabel)
        root.addSubview(searchField)
        root.addSubview(scroll)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),

            searchField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),

            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -8)
        ])

        self.view = root
    }

    func prepareForPresentation() {
        searchField.stringValue = ""
        filteredApps = allApps
        tableView.reloadData()

        // Rescan asynchronously off-main only if cache is empty or older than 60s
        if allApps.isEmpty || Date().timeIntervalSince(lastScanTime) > 60 {
            refreshAppsAsync()
        }
    }

    func focusSearchField() {
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(searchField)
    }

    private func refreshAppsAsync() {
        guard !isScanning else { return }
        isScanning = true
        Task.detached(priority: .userInitiated) {
            let entries = Self.scanApplicationDirectories()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isScanning = false
                self.lastScanTime = Date()
                self.allApps = entries
                self.applyFilter()
            }
        }
    }

    private nonisolated static func scanApplicationDirectories() -> [AppEntry] {
        let fm = FileManager.default
        let searchDirs = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]

        var seen = Set<String>()
        var found: [AppEntry] = []

        for dir in searchDirs {
            guard let urls = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for url in urls where url.pathExtension == "app" {
                let name = url.deletingPathExtension().lastPathComponent
                guard !seen.contains(name) else { continue }
                seen.insert(name)
                found.append(AppEntry(name: name, path: url.path))
            }
        }

        return found.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func applyFilter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredApps = allApps
        } else {
            filteredApps = allApps.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        tableView.reloadData()
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if let first = filteredApps.first {
                launchAndClose(first)
                return true
            }
        }
        return false
    }

    @objc private func handleRowClick() {
        let row = tableView.clickedRow
        guard row >= 0, row < filteredApps.count else { return }
        launchAndClose(filteredApps[row])
    }

    private func launchAndClose(_ entry: AppEntry) {
        onRequestClose?()
        actions.launchApp(at: URL(fileURLWithPath: entry.path))
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredApps.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filteredApps.count else { return nil }
        let entry = filteredApps[row]

        let cellID = NSUserInterfaceItemIdentifier("StartAppRow")
        let container: NSView
        let imgView: NSImageView
        let label: NSTextField

        if let reused = tableView.makeView(withIdentifier: cellID, owner: self),
           let existingImg = reused.viewWithTag(1) as? NSImageView,
           let existingLabel = reused.viewWithTag(2) as? NSTextField {
            container = reused
            imgView = existingImg
            label = existingLabel
        } else {
            container = NSView(frame: NSRect(x: 0, y: 0, width: 290, height: 32))
            container.identifier = cellID

            imgView = NSImageView()
            imgView.tag = 1
            imgView.translatesAutoresizingMaskIntoConstraints = false
            imgView.imageScaling = .scaleProportionallyUpOrDown

            label = NSTextField(labelWithString: "")
            label.tag = 2
            label.translatesAutoresizingMaskIntoConstraints = false
            label.font = NSFont.systemFont(ofSize: 13)
            label.textColor = .white
            label.lineBreakMode = .byTruncatingTail

            container.addSubview(imgView)
            container.addSubview(label)

            NSLayoutConstraint.activate([
                imgView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
                imgView.centerYAnchor.constraint(equalTo: container.centerYAnchor),
                imgView.widthAnchor.constraint(equalToConstant: 20),
                imgView.heightAnchor.constraint(equalToConstant: 20),

                label.leadingAnchor.constraint(equalTo: imgView.trailingAnchor, constant: 10),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
        }

        // Lazy icon lookup via IconCache (only loads icons for visible rows!)
        imgView.image = IconCache.shared.icon(forFilePath: entry.path)
        label.stringValue = entry.name
        return container
    }
}
