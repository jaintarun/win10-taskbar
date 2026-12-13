import Foundation

/// Single shared minute-aligned clock shared across all monitors (replaces per-display 5-second timers).
@MainActor
public final class ClockController {
    public static let shared = ClockController()

    public private(set) var timeString: String = ""
    public private(set) var dateString: String = ""

    private var listeners: [UUID: (String, String) -> Void] = [:]
    private var nextMinuteTimer: Timer?
    private var calendarObserver: NSObjectProtocol?

    private let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = .autoupdatingCurrent
        f.dateStyle = .short
        f.timeStyle = .none
        return f
    }()

    private init() {
        updateNow()
        calendarObserver = NotificationCenter.default.addObserver(
            forName: .NSCalendarDayChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateNow()
                self?.scheduleNextMinuteTick()
            }
        }
    }

    @discardableResult
    public func subscribe(_ handler: @escaping (String, String) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = handler
        handler(timeString, dateString)
        if nextMinuteTimer == nil {
            scheduleNextMinuteTick()
        }
        return id
    }

    public func unsubscribe(_ id: UUID) {
        listeners.removeValue(forKey: id)
        if listeners.isEmpty {
            nextMinuteTimer?.invalidate()
            nextMinuteTimer = nil
        }
    }

    private func updateNow() {
        let now = Date()
        let newTime = timeFormatter.string(from: now)
        let newDate = dateFormatter.string(from: now)
        if newTime != timeString || newDate != dateString {
            timeString = newTime
            dateString = newDate
            for handler in listeners.values {
                handler(timeString, dateString)
            }
        }
    }

    private func scheduleNextMinuteTick() {
        nextMinuteTimer?.invalidate()
        let now = Date()
        let secondsIntoMinute = Calendar.current.component(.second, from: now)
        let delay = max(1.0, TimeInterval(60 - secondsIntoMinute) + 0.05)

        let timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateNow()
                self?.scheduleNextMinuteTick()
            }
        }
        timer.tolerance = 0.5
        nextMinuteTimer = timer
    }
}
