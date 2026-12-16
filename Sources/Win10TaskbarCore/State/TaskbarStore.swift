import AppKit
import CoreGraphics
import Foundation

/// Single source of truth for Win10Taskbar.
/// - Holds in-memory cached settings (zero hot-loop UserDefaults/JSON decoding)
/// - Runs off-main-thread coalesced scans via `WindowScanner`
/// - Preserves stable tile ordering across Space switches (prunes by live CG IDs, not visible windows)
/// - Publishes state transitions ONLY when state actually changes, tagged with `StateChangeKind`
@MainActor
public final class TaskbarStore {
    public typealias Subscriber = (TaskbarState, StateChangeKind) -> Void

    public private(set) var state: TaskbarState
    public private(set) var debugEntries: [WindowDebugEntry] = []
    public let scanner: WindowScanner

    private var subscribers: [UUID: Subscriber] = [:]
    private var stableOrder: [String] = []
    private var sessionSlotByWID: [CGWindowID: SavedSlot] = [:]
    private let defaults = UserDefaults.standard
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    private var axHub: AXObserverHub?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var reconciliationTimer: Timer?
    private var debounceWorkItem: DispatchWorkItem?
    private var lastEventDispatchTime: Date = .distantPast

    private var scanInFlight = false
    private var scanQueued = false
    private var debugInspectorRefCount = 0

    private enum Keys {
        static let combineMode = "combineMode"
        static let monitorMode = "monitorMode"
        static let taskbarHeight = "taskbarHeight"
        static let backgroundOpacity = "backgroundOpacity"
        static let isVisible = "isVisible"
        static let middleClickCloses = "middleClickCloses"
        static let clickActiveWindowMinimizes = "clickActiveWindowMinimizes"
        static let showOtherSpacesWindows = "showOtherSpacesWindows"
        static let hideWindowTitles = "hideWindowTitles"
        static let autoHide = "autoHide"
        static let hideInFullScreen = "hideInFullScreen"
        static let enableHoverPreviews = "enableHoverPreviews"
        static let reserveTaskbarSpace = "reserveTaskbarSpace"
        static let pinnedApps = "pinnedApps"
        static let ignoredApps = "ignoredApps"
        static let savedSlotOrder = "savedSlotOrder"
    }

    public init(scanner: WindowScanner = WindowScanner(), initialSettings: TaskbarSettingsState? = nil) {
        self.scanner = scanner
        let loadedSettings = initialSettings ?? Self.loadSettings(from: UserDefaults.standard)
        self.state = TaskbarState(
            isAccessibilityTrusted: AXHelpers.isAccessibilityTrusted(prompt: false),
            settings: loadedSettings
        )
    }

    // MARK: - Subscriptions

    @discardableResult
    public func subscribe(_ handler: @escaping Subscriber) -> UUID {
        let id = UUID()
        subscribers[id] = handler
        return id
    }

    public func unsubscribe(_ id: UUID) {
        subscribers.removeValue(forKey: id)
    }

    public func setDebugInspectorActive(_ active: Bool) {
        debugInspectorRefCount = max(0, debugInspectorRefCount + (active ? 1 : -1))
        if active {
            triggerScanNow()
        } else if debugInspectorRefCount == 0 {
            debugEntries.removeAll()
        }
    }

    // MARK: - Lifecycle

    public func start() {
        state.isAccessibilityTrusted = AXHelpers.isAccessibilityTrusted(prompt: false)

        axHub = AXObserverHub { [weak self] in
            self?.scheduleScan()
        }
        registerWorkspaceNotifications()
        syncAXObservers()
        triggerScanNow()
        updateReconciliationTimer()
    }

    public func stop() {
        reconciliationTimer?.invalidate()
        reconciliationTimer = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil

        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsCenter.removeObserver(token)
        }
        workspaceObservers.removeAll()
        axHub?.removeAll()
        axHub = nil
    }

    public func requestAccessibilityPermission() {
        let trusted = AXHelpers.isAccessibilityTrusted(prompt: true)
        if trusted != state.isAccessibilityTrusted {
            state.isAccessibilityTrusted = trusted
            syncAXObservers()
            notify(.permissions)
            triggerScanNow()
        }
    }

    // MARK: - Coalesced Off-Main Scanning

    /// Leading + trailing coalesced refresh so continuous drag/resize events never starve updates
    /// and never flood the background worker.
    public func scheduleScan(delay: TimeInterval = 0.05) {
        let now = Date()
        if now.timeIntervalSince(lastEventDispatchTime) > 0.25 && !scanInFlight {
            lastEventDispatchTime = now
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            triggerScanNow()
            return
        }

        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                self?.lastEventDispatchTime = Date()
                self?.triggerScanNow()
            }
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    public func triggerScanNow() {
        if scanInFlight {
            scanQueued = true
            return
        }
        scanInFlight = true
        scanQueued = false

        let workspace = captureWorkspaceSnapshot(collectDebug: debugInspectorRefCount > 0)
        scanner.scan(workspace: workspace) { [weak self] output in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.applyScanOutput(output)
                }
            }
        }
    }

    /// Read-only synchronous scan for CLI `--dump-windows` (no clamping, no timers, no disk writes).
    public func runReadOnlyDumpScan() -> ScanOutput {
        let workspace = captureWorkspaceSnapshot(collectDebug: true)
        let output = scanner.scanSync(workspace: workspace)
        applyReconcileResult(output.reconcile, isTrusted: output.isAccessibilityTrusted)
        return output
    }

    private func applyScanOutput(_ output: ScanOutput) {
        scanInFlight = false
        let previousState = state

        // Handle Accessibility permission transitions cleanly
        if output.isAccessibilityTrusted != state.isAccessibilityTrusted {
            state.isAccessibilityTrusted = output.isAccessibilityTrusted
            if !output.isAccessibilityTrusted {
                scanner.clearAXCaches()
            }
            syncAXObservers()
        }

        applyReconcileResult(output.reconcile, isTrusted: output.isAccessibilityTrusted)

        var changes: StateChangeKind = []
        if state.windows != previousState.windows || state.fullScreenDisplayIDs != previousState.fullScreenDisplayIDs {
            changes.insert(.windows)
        }
        if state.isAccessibilityTrusted != previousState.isAccessibilityTrusted {
            changes.insert(.permissions)
        }
        if debugInspectorRefCount > 0 && changes.isEmpty {
            // Inspector may want refreshed excluded-candidate entries even if visible tiles didn't change
            changes.insert(.discovery)
        }

        if !changes.isEmpty {
            notify(changes)
        }

        if scanQueued {
            scanQueued = false
            triggerScanNow()
        }
    }

    private func applyReconcileResult(_ result: ReconcileResult, isTrusted: Bool) {
        // Prune stableOrder & session slot cache ONLY against all live CG/AX window IDs
        // so switching macOS Spaces preserves each window's exact taskbar position when you return.
        var aliveKeys = Set(result.liveCGWindowIDs.map { "cg:\($0)" })
        aliveKeys.formUnion(result.windowsByID.keys)
        stableOrder.removeAll { !aliveKeys.contains($0) }

        let aliveWIDs = result.liveCGWindowIDs.union(result.windowsByID.values.map(\.windowID))
        for wid in Array(sessionSlotByWID.keys) where !aliveWIDs.contains(wid) {
            sessionSlotByWID.removeValue(forKey: wid)
        }

        // Resolve (and cache) reboot-proof slot identity for each window
        var slotByWindowID: [String: SavedSlot] = [:]
        slotByWindowID.reserveCapacity(result.windowsByID.count)
        for (id, win) in result.windowsByID {
            let slot = resolvedSlot(for: win)
            slotByWindowID[id] = slot
        }

        // Keep any existing non-visible keys in stableOrder, while ordering visible windows by savedSlotOrder
        let visibleOrdered = Self.computeOrderedWindowIDs(
            windowsByID: result.windowsByID,
            stableOrder: stableOrder,
            slotByWindowID: slotByWindowID,
            savedSlotOrder: state.settings.savedSlotOrder
        )

        let visibleSet = Set(visibleOrdered)
        let hiddenAlive = stableOrder.filter { !visibleSet.contains($0) }
        stableOrder = visibleOrdered + hiddenAlive

        state.windows = visibleOrdered.compactMap { result.windowsByID[$0] }
        state.liveCGWindowIDs = result.liveCGWindowIDs
        state.fullScreenDisplayIDs = result.fullScreenDisplayIDs
        state.isAccessibilityTrusted = isTrusted
        if debugInspectorRefCount > 0 || !result.debugEntries.isEmpty {
            debugEntries = result.debugEntries
        }
    }

    /// Resolves a window's stable `SavedSlot`, caching profile-specific slots for the session so transient
    /// blank titles during tab reloads never bounce a window out of its slot.
    public func resolvedSlot(for window: WindowSnapshot) -> SavedSlot {
        let fresh = WindowSlotResolver.slot(for: window)
        if let cached = sessionSlotByWID[window.windowID] {
            if WindowSlotResolver.isProfileSpecific(fresh.key) {
                sessionSlotByWID[window.windowID] = fresh
                return fresh
            }
            if WindowSlotResolver.isProfileSpecific(cached.key) {
                return cached
            }
        }
        sessionSlotByWID[window.windowID] = fresh
        return fresh
    }

    // MARK: - Persistent Smart Slot Ordering (Reboot-Proof)

    /// Pure, deterministic window ordering:
    /// 1. Windows matching `savedSlotOrder` always appear first in exact saved slot rank.
    /// 2. Unsaved/new windows appear after saved slots, preserving relative `stableOrder` (or app name + wid).
    public static func computeOrderedWindowIDs(
        windowsByID: [String: WindowSnapshot],
        stableOrder: [String],
        slotByWindowID: [String: SavedSlot],
        savedSlotOrder: [SavedSlot]
    ) -> [String] {
        var slotRank: [String: Int] = [:]
        slotRank.reserveCapacity(savedSlotOrder.count)
        for (idx, slot) in savedSlotOrder.enumerated() {
            if slotRank[slot.key] == nil {
                slotRank[slot.key] = idx
            }
        }

        var stableRank: [String: Int] = [:]
        stableRank.reserveCapacity(stableOrder.count)
        for (idx, id) in stableOrder.enumerated() {
            stableRank[id] = idx
        }

        return windowsByID.keys.sorted { lhs, rhs in
            let lSlotKey = slotByWindowID[lhs]?.key ?? ""
            let rSlotKey = slotByWindowID[rhs]?.key ?? ""
            let lSaved = slotRank[lSlotKey] ?? Int.max
            let rSaved = slotRank[rSlotKey] ?? Int.max
            if lSaved != rSaved { return lSaved < rSaved }

            let lStable = stableRank[lhs] ?? Int.max
            let rStable = stableRank[rhs] ?? Int.max
            if lStable != rStable { return lStable < rStable }

            let a = windowsByID[lhs]!
            let b = windowsByID[rhs]!
            let cmp = a.appName.localizedCaseInsensitiveCompare(b.appName)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return a.windowID < b.windowID
        }
    }

    /// Reorders `sourceID` relative to `targetID` AND persists the updated slot order to disk
    /// while preserving any currently-closed saved slots in their relative spots.
    public func reorderWindow(id sourceID: String, targetID: String) {
        let windowsBefore = state.windows
        guard let sourceWin = windowsBefore.first(where: { $0.id == sourceID }),
              let targetWin = windowsBefore.first(where: { $0.id == targetID }) else {
            return
        }

        let visibleSlotsBefore = uniqueSlots(from: windowsBefore)
        let sourceSlot = resolvedSlot(for: sourceWin)
        let targetSlot = resolvedSlot(for: targetWin)

        Self.reorderArray(&stableOrder, moving: sourceID, toTarget: targetID)

        if sourceSlot.key != targetSlot.key {
            let updatedSlots = Self.updateSavedSlotsAfterDrag(
                existing: state.settings.savedSlotOrder,
                visibleSlotsBeforeDrag: visibleSlotsBefore,
                moving: sourceSlot,
                toTarget: targetSlot
            )
            updateSettings(.windows) { s in
                s.savedSlotOrder = updatedSlots
            }
        }

        let byID = Dictionary(uniqueKeysWithValues: state.windows.map { ($0.id, $0) })
        let slotByID = Dictionary(uniqueKeysWithValues: state.windows.map { ($0.id, resolvedSlot(for: $0)) })
        let reorderedIDs = Self.computeOrderedWindowIDs(
            windowsByID: byID,
            stableOrder: stableOrder,
            slotByWindowID: slotByID,
            savedSlotOrder: state.settings.savedSlotOrder
        )
        let visibleSet = Set(reorderedIDs)
        stableOrder = reorderedIDs + stableOrder.filter { !visibleSet.contains($0) }

        let reordered = reorderedIDs.compactMap { byID[$0] }
        if reordered != state.windows {
            state.windows = reordered
            notify(.windows)
        }
    }

    /// Moves a window (and its persistent slot) directly to the extreme left (slot 0) and saves immediately.
    public func moveWindowToFarLeft(id windowID: String) {
        guard let win = state.windows.first(where: { $0.id == windowID }) else { return }
        let slot = resolvedSlot(for: win)

        if let idx = stableOrder.firstIndex(of: windowID) {
            let moved = stableOrder.remove(at: idx)
            stableOrder.insert(moved, at: 0)
        }

        updateSettings(.windows) { s in
            s.savedSlotOrder.removeAll { $0.key == slot.key }
            s.savedSlotOrder.insert(slot, at: 0)
        }

        applySavedOrderToCurrentWindows()
    }

    /// Snapshots the current left-to-right taskbar window order as your persistent saved slot layout,
    /// keeping any currently-closed remembered slots intact right after the open ones.
    public func saveCurrentWindowOrder() {
        let currentVisible = uniqueSlots(from: state.windows)
        let visibleKeys = Set(currentVisible.map(\.key))
        let preservedClosed = state.settings.savedSlotOrder.filter { !visibleKeys.contains($0.key) }
        updateSettings(.windows) { s in
            s.savedSlotOrder = currentVisible + preservedClosed
        }
    }

    public func moveSavedSlot(fromIndex: Int, toIndex: Int) {
        updateSettings(.windows) { s in
            guard fromIndex >= 0, fromIndex < s.savedSlotOrder.count,
                  toIndex >= 0, toIndex < s.savedSlotOrder.count,
                  fromIndex != toIndex else { return }
            let moved = s.savedSlotOrder.remove(at: fromIndex)
            s.savedSlotOrder.insert(moved, at: toIndex)
        }
        applySavedOrderToCurrentWindows()
    }

    public func removeSavedSlot(key: String) {
        updateSettings(.windows) { s in
            s.savedSlotOrder.removeAll { $0.key == key }
        }
        applySavedOrderToCurrentWindows()
    }

    public func clearSavedSlotOrder() {
        updateSettings(.windows) { s in
            s.savedSlotOrder.removeAll()
        }
        applySavedOrderToCurrentWindows()
    }

    private func applySavedOrderToCurrentWindows() {
        let byID = Dictionary(uniqueKeysWithValues: state.windows.map { ($0.id, $0) })
        let slotByID = Dictionary(uniqueKeysWithValues: state.windows.map { ($0.id, resolvedSlot(for: $0)) })
        let reorderedIDs = Self.computeOrderedWindowIDs(
            windowsByID: byID,
            stableOrder: stableOrder,
            slotByWindowID: slotByID,
            savedSlotOrder: state.settings.savedSlotOrder
        )
        let visibleSet = Set(reorderedIDs)
        stableOrder = reorderedIDs + stableOrder.filter { !visibleSet.contains($0) }
        let reordered = reorderedIDs.compactMap { byID[$0] }
        if reordered != state.windows {
            state.windows = reordered
            notify(.windows)
        }
    }

    private func uniqueSlots(from windows: [WindowSnapshot]) -> [SavedSlot] {
        var seen = Set<String>()
        var result: [SavedSlot] = []
        for win in windows {
            let slot = resolvedSlot(for: win)
            if seen.insert(slot.key).inserted {
                result.append(slot)
            }
        }
        return result
    }

    /// Pure, unit-testable slot merge for drag-and-drop:
    /// Preserves any currently-closed slots in `existing` while applying the user's drag move.
    public static func updateSavedSlotsAfterDrag(
        existing: [SavedSlot],
        visibleSlotsBeforeDrag: [SavedSlot],
        moving source: SavedSlot,
        toTarget target: SavedSlot
    ) -> [SavedSlot] {
        guard source.key != target.key else { return existing }

        var slots = existing
        var existingKeys = Set(slots.map(\.key))

        // Ensure all currently-visible slots preceding or including source/target are represented in order
        // while keeping closed saved slots undisturbed.
        for vis in visibleSlotsBeforeDrag {
            if let idx = slots.firstIndex(where: { $0.key == vis.key }) {
                slots[idx].displayName = vis.displayName
            } else if !existingKeys.contains(vis.key) {
                slots.append(vis)
                existingKeys.insert(vis.key)
            }
        }

        if !existingKeys.contains(source.key) {
            slots.append(source)
            existingKeys.insert(source.key)
        }
        if !existingKeys.contains(target.key) {
            slots.append(target)
            existingKeys.insert(target.key)
        }

        guard let fromIdx = slots.firstIndex(where: { $0.key == source.key }),
              let originalTargetIdx = slots.firstIndex(where: { $0.key == target.key }) else {
            return slots
        }
        let item = slots.remove(at: fromIdx)
        guard let newTargetIdx = slots.firstIndex(where: { $0.key == target.key }) else {
            slots.append(item)
            return slots
        }
        let insertIdx = (fromIdx < originalTargetIdx) ? (newTargetIdx + 1) : newTargetIdx
        slots.insert(item, at: insertIdx)
        return slots
    }

    /// Pure, unit-testable array reorder helper:
    /// - Moving left (`from > to`): places item immediately BEFORE `target`
    /// - Moving right (`from < to`): places item immediately AFTER `target`
    public static func reorderArray<T: Equatable>(_ array: inout [T], moving source: T, toTarget target: T) {
        guard source != target,
              let fromIdx = array.firstIndex(of: source),
              let originalTargetIdx = array.firstIndex(of: target) else {
            return
        }
        let item = array.remove(at: fromIdx)
        guard let newTargetIdx = array.firstIndex(of: target) else {
            array.append(item)
            return
        }
        let insertIdx = (fromIdx < originalTargetIdx) ? (newTargetIdx + 1) : newTargetIdx
        array.insert(item, at: insertIdx)
    }

    // MARK: - Settings Mutations (Cached In-Memory + Targeted Notifications)

    public func updateSettings(_ changeKind: StateChangeKind, mutate: (inout TaskbarSettingsState) -> Void) {
        var next = state.settings
        mutate(&next)
        next.rebuildIgnoreIndex()
        guard next != state.settings else { return }

        state.settings = next
        persistSettings(next)

        if changeKind.contains(.panelLayout) {
            updateReconciliationTimer()
        }

        notify(changeKind.union(.settings))

        if changeKind.contains(.discovery) {
            triggerScanNow()
        }
    }

    public func togglePin(bundleIdentifier: String?, displayName: String, bundlePath: String?) {
        guard let bundleID = bundleIdentifier, let path = bundlePath else { return }
        updateSettings(.windows) { s in
            if let idx = s.pinnedApps.firstIndex(where: { $0.bundleIdentifier == bundleID }) {
                s.pinnedApps.remove(at: idx)
            } else {
                s.pinnedApps.append(PinnedApp(bundleIdentifier: bundleID, displayName: displayName, appURLPath: path))
            }
        }
    }

    public func unpin(bundleIdentifier: String) {
        updateSettings(.windows) { s in
            s.pinnedApps.removeAll { $0.bundleIdentifier == bundleIdentifier }
        }
    }

    public func ignoreApp(bundleIdentifier: String?, displayName: String) {
        let key = (bundleIdentifier?.isEmpty == false) ? bundleIdentifier! : "name:\(displayName)"
        updateSettings([.discovery, .windows]) { s in
            guard !s.ignoredApps.contains(where: { $0.bundleIdentifier == key }) else { return }
            s.ignoredApps.append(IgnoredApp(bundleIdentifier: key, displayName: displayName))
            s.ignoredApps.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            if let bid = bundleIdentifier {
                s.pinnedApps.removeAll { $0.bundleIdentifier == bid }
            }
        }
    }

    public func unignoreApp(bundleIdentifier: String) {
        updateSettings([.discovery, .windows]) { s in
            s.ignoredApps.removeAll { $0.bundleIdentifier == bundleIdentifier }
        }
    }

    // MARK: - Private Helpers

    private func notify(_ kind: StateChangeKind) {
        let snapshot = state
        for handler in subscribers.values {
            handler(snapshot, kind)
        }
    }

    private func updateReconciliationTimer() {
        reconciliationTimer?.invalidate()
        reconciliationTimer = nil

        guard state.settings.isVisible else { return }

        let timer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileTick()
            }
        }
        timer.tolerance = 0.75
        reconciliationTimer = timer
    }

    private func reconcileTick() {
        guard state.settings.isVisible else { return }
        let trustedNow = AXHelpers.isAccessibilityTrusted(prompt: false)
        if trustedNow != state.isAccessibilityTrusted {
            state.isAccessibilityTrusted = trustedNow
            if !trustedNow { scanner.clearAXCaches() }
            syncAXObservers()
            notify(.permissions)
        } else if trustedNow {
            syncAXObservers()
        }
        triggerScanNow()
    }

    private func registerWorkspaceNotifications() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification
        ]

        for name in names {
            let token = wsCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let notifName = notification.name
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if notifName == NSWorkspace.didLaunchApplicationNotification ||
                        notifName == NSWorkspace.didTerminateApplicationNotification {
                        self.syncAXObservers()
                    }
                    self.scheduleScan(delay: 0.04)
                }
            }
            workspaceObservers.append(token)
        }
    }

    private func syncAXObservers() {
        let regularPIDs = Set(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && !$0.isTerminated }
                .map(\.processIdentifier)
        )
        axHub?.sync(regularPIDs: regularPIDs, isTrusted: state.isAccessibilityTrusted)
    }

    private func captureWorkspaceSnapshot(collectDebug: Bool) -> WorkspaceSnapshot {
        let runningApps = NSWorkspace.shared.runningApplications
        var appsByPID: [pid_t: RunningAppRecord] = [:]
        appsByPID.reserveCapacity(runningApps.count)
        var regularPIDs: [pid_t] = []

        for app in runningApps where !app.isTerminated {
            let isReg = (app.activationPolicy == .regular)
            appsByPID[app.processIdentifier] = RunningAppRecord(
                pid: app.processIdentifier,
                bundleIdentifier: app.bundleIdentifier,
                localizedName: app.localizedName ?? "App",
                bundlePath: app.bundleURL?.path,
                isRegular: isReg,
                isHidden: app.isHidden
            )
            if isReg && app.processIdentifier != ownPID {
                regularPIDs.append(app.processIdentifier)
            }
        }

        return WorkspaceSnapshot(
            ownPID: ownPID,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
            runningAppsByPID: appsByPID,
            regularPIDs: regularPIDs,
            isAccessibilityTrusted: AXHelpers.isAccessibilityTrusted(prompt: false),
            settings: state.settings,
            collectDebugEntries: collectDebug
        )
    }

    // MARK: - Persistence (Read Once, Write On Change)

    private static func loadSettings(from defaults: UserDefaults) -> TaskbarSettingsState {
        let combineMode = defaults.string(forKey: Keys.combineMode)
            .flatMap(TaskbarCombineMode.init(rawValue:)) ?? .never
        let monitorMode = defaults.string(forKey: Keys.monitorMode)
            .flatMap(TaskbarMonitorMode.init(rawValue:)) ?? .allMonitorsAllWindows
        let heightVal = defaults.double(forKey: Keys.taskbarHeight)
        let height = heightVal > 0 ? CGFloat(heightVal) : 40.0
        let opacity = defaults.object(forKey: Keys.backgroundOpacity) == nil
            ? 0.78
            : min(1.0, max(0.30, defaults.double(forKey: Keys.backgroundOpacity)))

        func boolKey(_ key: String, default fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }

        let pinned: [PinnedApp]
        if let data = defaults.data(forKey: Keys.pinnedApps),
           let decoded = try? JSONDecoder().decode([PinnedApp].self, from: data) {
            pinned = decoded
        } else {
            pinned = defaultPinnedApps()
        }

        let ignored: [IgnoredApp]
        if let data = defaults.data(forKey: Keys.ignoredApps),
           let decoded = try? JSONDecoder().decode([IgnoredApp].self, from: data) {
            ignored = decoded
        } else {
            ignored = []
        }

        let savedSlots: [SavedSlot]
        if let data = defaults.data(forKey: Keys.savedSlotOrder),
           let decoded = try? JSONDecoder().decode([SavedSlot].self, from: data) {
            savedSlots = decoded
        } else {
            savedSlots = []
        }

        return TaskbarSettingsState(
            combineMode: combineMode,
            monitorMode: monitorMode,
            taskbarHeight: height,
            backgroundOpacity: opacity,
            isVisible: boolKey(Keys.isVisible, default: true),
            middleClickCloses: boolKey(Keys.middleClickCloses, default: true),
            clickActiveWindowMinimizes: boolKey(Keys.clickActiveWindowMinimizes, default: false),
            showOtherSpacesWindows: boolKey(Keys.showOtherSpacesWindows, default: false),
            hideWindowTitles: boolKey(Keys.hideWindowTitles, default: false),
            autoHide: boolKey(Keys.autoHide, default: false),
            hideInFullScreen: boolKey(Keys.hideInFullScreen, default: true),
            enableHoverPreviews: boolKey(Keys.enableHoverPreviews, default: true),
            reserveTaskbarSpace: boolKey(Keys.reserveTaskbarSpace, default: true),
            pinnedApps: pinned,
            ignoredApps: ignored,
            savedSlotOrder: savedSlots
        )
    }

    private func persistSettings(_ s: TaskbarSettingsState) {
        defaults.set(s.combineMode.rawValue, forKey: Keys.combineMode)
        defaults.set(s.monitorMode.rawValue, forKey: Keys.monitorMode)
        defaults.set(Double(s.taskbarHeight), forKey: Keys.taskbarHeight)
        defaults.set(s.backgroundOpacity, forKey: Keys.backgroundOpacity)
        defaults.set(s.isVisible, forKey: Keys.isVisible)
        defaults.set(s.middleClickCloses, forKey: Keys.middleClickCloses)
        defaults.set(s.clickActiveWindowMinimizes, forKey: Keys.clickActiveWindowMinimizes)
        defaults.set(s.showOtherSpacesWindows, forKey: Keys.showOtherSpacesWindows)
        defaults.set(s.hideWindowTitles, forKey: Keys.hideWindowTitles)
        defaults.set(s.autoHide, forKey: Keys.autoHide)
        defaults.set(s.hideInFullScreen, forKey: Keys.hideInFullScreen)
        defaults.set(s.enableHoverPreviews, forKey: Keys.enableHoverPreviews)
        defaults.set(s.reserveTaskbarSpace, forKey: Keys.reserveTaskbarSpace)
        if let pinnedData = try? JSONEncoder().encode(s.pinnedApps) {
            defaults.set(pinnedData, forKey: Keys.pinnedApps)
        }
        if let ignoredData = try? JSONEncoder().encode(s.ignoredApps) {
            defaults.set(ignoredData, forKey: Keys.ignoredApps)
        }
        if let slotsData = try? JSONEncoder().encode(s.savedSlotOrder) {
            defaults.set(slotsData, forKey: Keys.savedSlotOrder)
        }
    }

    private static func defaultPinnedApps() -> [PinnedApp] {
        let candidates: [(String, String, String)] = [
            ("com.apple.Safari", "Safari", "/Applications/Safari.app"),
            ("com.apple.Terminal", "Terminal", "/System/Applications/Utilities/Terminal.app")
        ]
        return candidates.compactMap { bundleID, name, path in
            FileManager.default.fileExists(atPath: path)
                ? PinnedApp(bundleIdentifier: bundleID, displayName: name, appURLPath: path)
                : nil
        }
    }
}
