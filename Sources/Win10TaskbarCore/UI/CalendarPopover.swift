import AppKit
import Foundation

/// Compact Windows 10-style Calendar & live clock flyout anchored above the taskbar clock.
/// Owns its NSPopover externally (zero retain cycles) and runs its 1-second clock timer ONLY while visible.
@MainActor
public final class CalendarPopoverCoordinator: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let contentVC: CalendarPopoverViewController

    public var isShown: Bool {
        popover.isShown
    }

    public init(onOpenCalendarApp: @escaping () -> Void) {
        self.contentVC = CalendarPopoverViewController(onOpenCalendarApp: onOpenCalendarApp)
        super.init()
        self.contentVC.onRequestClose = { [weak self] in
            self?.popover.performClose(nil)
        }
        popover.delegate = self
        popover.appearance = NSAppearance(named: .darkAqua)
        popover.contentViewController = contentVC
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 312, height: 368)
    }

    public func toggle(relativeTo anchorView: NSView) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        contentVC.prepareForPresentation()
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .maxY)
    }

    public func close() {
        if popover.isShown {
            popover.performClose(nil)
        }
        contentVC.stopLiveClock()
    }

    public func popoverDidClose(_ notification: Notification) {
        contentVC.stopLiveClock()
    }
}

@MainActor
private final class CalendarPopoverViewController: NSViewController {
    private let onOpenCalendarApp: () -> Void
    var onRequestClose: (() -> Void)?

    private var calendar: Calendar = .autoupdatingCurrent
    private var displayedMonthStart: Date = Date()
    private var selectedDate: Date?
    private var liveTimer: Timer?

    private let bigTimeLabel = NSTextField(labelWithString: "")
    private let fullDateLabel = NSTextField(labelWithString: "")
    private let monthYearLabel = NSTextField(labelWithString: "")
    private let weekdayStack = NSStackView()
    private let gridContainer = NSStackView()

    private static let win10Accent = NSColor(calibratedRed: 0.30, green: 0.76, blue: 1.0, alpha: 1.0)

    private let bigTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateStyle = .none
        f.timeStyle = .medium
        return f
    }()

    private let fullDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateFormat = "EEEE, MMMM d, yyyy"
        return f
    }()

    private let monthYearFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateFormat = "MMMM yyyy"
        return f
    }()

    init(onOpenCalendarApp: @escaping () -> Void) {
        self.onOpenCalendarApp = onOpenCalendarApp
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 312, height: 368))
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

        // Header: Live Windows 10 clock + full date
        bigTimeLabel.translatesAutoresizingMaskIntoConstraints = false
        bigTimeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 28, weight: .light)
        bigTimeLabel.textColor = .white

        fullDateLabel.translatesAutoresizingMaskIntoConstraints = false
        fullDateLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        fullDateLabel.textColor = Self.win10Accent

        let topDivider = NSView()
        topDivider.translatesAutoresizingMaskIntoConstraints = false
        topDivider.wantsLayer = true
        topDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor

        // Month navigation row
        monthYearLabel.translatesAutoresizingMaskIntoConstraints = false
        monthYearLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
        monthYearLabel.textColor = NSColor.white.withAlphaComponent(0.94)

        let todayBtn = makeNavButton(title: "Today", action: #selector(handleToday))
        let prevBtn = makeNavButton(title: "‹", action: #selector(handlePrevMonth))
        let nextBtn = makeNavButton(title: "›", action: #selector(handleNextMonth))

        let navButtons = NSStackView(views: [todayBtn, prevBtn, nextBtn])
        navButtons.translatesAutoresizingMaskIntoConstraints = false
        navButtons.orientation = .horizontal
        navButtons.spacing = 4

        // Weekday headers (respects locale firstWeekday)
        weekdayStack.translatesAutoresizingMaskIntoConstraints = false
        weekdayStack.orientation = .horizontal
        weekdayStack.distribution = .fillEqually
        weekdayStack.spacing = 2

        // 6x7 day grid
        gridContainer.translatesAutoresizingMaskIntoConstraints = false
        gridContainer.orientation = .vertical
        gridContainer.distribution = .fillEqually
        gridContainer.spacing = 2

        let bottomDivider = NSView()
        bottomDivider.translatesAutoresizingMaskIntoConstraints = false
        bottomDivider.wantsLayer = true
        bottomDivider.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor

        let openCalendarBtn = NSButton(title: "", target: self, action: #selector(handleOpenCalendarApp))
        openCalendarBtn.translatesAutoresizingMaskIntoConstraints = false
        openCalendarBtn.isBordered = false
        openCalendarBtn.attributedTitle = NSAttributedString(
            string: "Open Calendar App",
            attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium),
                .foregroundColor: Self.win10Accent
            ]
        )

        let hintLabel = NSTextField(labelWithString: "Double-click clock anytime")
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.font = NSFont.systemFont(ofSize: 10.5)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.45)

        root.addSubview(bigTimeLabel)
        root.addSubview(fullDateLabel)
        root.addSubview(topDivider)
        root.addSubview(monthYearLabel)
        root.addSubview(navButtons)
        root.addSubview(weekdayStack)
        root.addSubview(gridContainer)
        root.addSubview(bottomDivider)
        root.addSubview(openCalendarBtn)
        root.addSubview(hintLabel)

        NSLayoutConstraint.activate([
            bigTimeLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            bigTimeLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            bigTimeLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            fullDateLabel.topAnchor.constraint(equalTo: bigTimeLabel.bottomAnchor, constant: 2),
            fullDateLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            fullDateLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

            topDivider.topAnchor.constraint(equalTo: fullDateLabel.bottomAnchor, constant: 12),
            topDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topDivider.heightAnchor.constraint(equalToConstant: 1),

            monthYearLabel.topAnchor.constraint(equalTo: topDivider.bottomAnchor, constant: 12),
            monthYearLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            navButtons.centerYAnchor.constraint(equalTo: monthYearLabel.centerYAnchor),
            navButtons.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            weekdayStack.topAnchor.constraint(equalTo: monthYearLabel.bottomAnchor, constant: 10),
            weekdayStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            weekdayStack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            weekdayStack.heightAnchor.constraint(equalToConstant: 18),

            gridContainer.topAnchor.constraint(equalTo: weekdayStack.bottomAnchor, constant: 4),
            gridContainer.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            gridContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            gridContainer.heightAnchor.constraint(equalToConstant: 186),

            bottomDivider.topAnchor.constraint(equalTo: gridContainer.bottomAnchor, constant: 10),
            bottomDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomDivider.heightAnchor.constraint(equalToConstant: 1),

            openCalendarBtn.topAnchor.constraint(equalTo: bottomDivider.bottomAnchor, constant: 8),
            openCalendarBtn.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),

            hintLabel.centerYAnchor.constraint(equalTo: openCalendarBtn.centerYAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16)
        ])

        self.view = root
        populateWeekdayHeaders()
    }

    func prepareForPresentation() {
        calendar = .autoupdatingCurrent
        let now = Date()
        displayedMonthStart = startOfMonth(for: now)
        selectedDate = now
        updateLiveClock()
        rebuildCalendarGrid()
        startLiveClock()
    }

    func stopLiveClock() {
        liveTimer?.invalidate()
        liveTimer = nil
    }

    private func startLiveClock() {
        stopLiveClock()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateLiveClock()
            }
        }
        timer.tolerance = 0.15
        liveTimer = timer
    }

    private func updateLiveClock() {
        let now = Date()
        bigTimeLabel.stringValue = bigTimeFormatter.string(from: now)
        fullDateLabel.stringValue = fullDateFormatter.string(from: now)
    }

    private func populateWeekdayHeaders() {
        for v in weekdayStack.arrangedSubviews {
            weekdayStack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        let symbols = calendar.shortWeekdaySymbols
        let firstIdx = max(0, calendar.firstWeekday - 1)
        let ordered = Array(symbols[firstIdx...] + symbols[..<firstIdx])
        for sym in ordered {
            let label = NSTextField(labelWithString: String(sym.prefix(2)))
            label.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
            label.textColor = NSColor.white.withAlphaComponent(0.60)
            label.alignment = .center
            weekdayStack.addArrangedSubview(label)
        }
    }

    private func rebuildCalendarGrid() {
        monthYearLabel.stringValue = monthYearFormatter.string(from: displayedMonthStart)

        for row in gridContainer.arrangedSubviews {
            gridContainer.removeArrangedSubview(row)
            row.removeFromSuperview()
        }

        let firstWeekdayOfMonth = calendar.component(.weekday, from: displayedMonthStart)
        let leadingOffset = (firstWeekdayOfMonth - calendar.firstWeekday + 7) % 7
        guard let gridStart = calendar.date(byAdding: .day, value: -leadingOffset, to: displayedMonthStart) else {
            return
        }

        let today = Date()
        let displayedMonthComp = calendar.component(.month, from: displayedMonthStart)

        for week in 0..<6 {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 2

            for dayOffset in 0..<7 {
                let totalOffset = week * 7 + dayOffset
                guard let cellDate = calendar.date(byAdding: .day, value: totalOffset, to: gridStart) else { continue }
                let dayNumber = calendar.component(.day, from: cellDate)
                let inCurrentMonth = calendar.component(.month, from: cellDate) == displayedMonthComp
                let isToday = calendar.isDate(cellDate, inSameDayAs: today)
                let isSelected = selectedDate.map { calendar.isDate(cellDate, inSameDayAs: $0) } ?? false

                let cell = CalendarDayCell(
                    dayNumber: dayNumber,
                    inCurrentMonth: inCurrentMonth,
                    isToday: isToday,
                    isSelected: isSelected
                )
                cell.onClick = { [weak self] in
                    guard let self else { return }
                    self.selectedDate = cellDate
                    if !inCurrentMonth {
                        self.displayedMonthStart = self.startOfMonth(for: cellDate)
                    }
                    self.rebuildCalendarGrid()
                }
                rowStack.addArrangedSubview(cell)
            }
            gridContainer.addArrangedSubview(rowStack)
        }
    }

    private func startOfMonth(for date: Date) -> Date {
        let comps = calendar.dateComponents([.year, .month], from: date)
        return calendar.date(from: comps) ?? date
    }

    private func makeNavButton(title: String, action: Selector) -> NSButton {
        let btn = NSButton(title: "", target: self, action: action)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.08).cgColor
        btn.layer?.cornerRadius = 3
        btn.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: title.count == 1 ? 15 : 11.5, weight: .medium),
                .foregroundColor: NSColor.white.withAlphaComponent(0.92)
            ]
        )
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: title.count == 1 ? 26 : 48).isActive = true
        btn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        return btn
    }

    @objc private func handlePrevMonth() {
        if let prev = calendar.date(byAdding: .month, value: -1, to: displayedMonthStart) {
            displayedMonthStart = startOfMonth(for: prev)
            rebuildCalendarGrid()
        }
    }

    @objc private func handleNextMonth() {
        if let next = calendar.date(byAdding: .month, value: 1, to: displayedMonthStart) {
            displayedMonthStart = startOfMonth(for: next)
            rebuildCalendarGrid()
        }
    }

    @objc private func handleToday() {
        let now = Date()
        displayedMonthStart = startOfMonth(for: now)
        selectedDate = now
        rebuildCalendarGrid()
    }

    @objc private func handleOpenCalendarApp() {
        onRequestClose?()
        onOpenCalendarApp()
    }
}

@MainActor
private final class CalendarDayCell: NSView {
    var onClick: (() -> Void)?

    private let inCurrentMonth: Bool
    private let isToday: Bool
    private let isSelected: Bool
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?
    private let label = NSTextField(labelWithString: "")

    private static let win10Accent = NSColor(calibratedRed: 0.20, green: 0.62, blue: 0.92, alpha: 1.0)

    init(dayNumber: Int, inCurrentMonth: Bool, isToday: Bool, isSelected: Bool) {
        self.inCurrentMonth = inCurrentMonth
        self.isToday = isToday
        self.isSelected = isSelected
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 2

        label.translatesAutoresizingMaskIntoConstraints = false
        label.stringValue = "\(dayNumber)"
        label.alignment = .center
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: isToday ? .semibold : .regular)
        addSubview(label)

        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])

        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func applyStyle() {
        if isToday {
            layer?.backgroundColor = Self.win10Accent.cgColor
            layer?.borderWidth = isSelected ? 1.5 : 0
            layer?.borderColor = NSColor.white.withAlphaComponent(0.9).cgColor
            label.textColor = .white
        } else {
            layer?.backgroundColor = isHovered
                ? NSColor.white.withAlphaComponent(0.14).cgColor
                : NSColor.clear.cgColor
            layer?.borderWidth = isSelected ? 1.5 : 0
            layer?.borderColor = Self.win10Accent.cgColor
            label.textColor = inCurrentMonth
                ? NSColor.white.withAlphaComponent(0.92)
                : NSColor.white.withAlphaComponent(0.32)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        guard bounds.contains(loc) else { return }
        onClick?()
    }
}
