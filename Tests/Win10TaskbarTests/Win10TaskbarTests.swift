import CoreGraphics
import XCTest
@testable import Win10TaskbarCore

final class Win10TaskbarTests: XCTestCase {
    private let display1: (CGDirectDisplayID, CGRect) = (1, CGRect(x: 0, y: 0, width: 3360, height: 1418))

    private func makeApp(pid: pid_t, bundle: String, name: String, hidden: Bool = false) -> RunningAppRecord {
        RunningAppRecord(pid: pid, bundleIdentifier: bundle, localizedName: name, bundlePath: "/Applications/\(name).app", isRegular: true, isHidden: hidden)
    }

    private func makeCG(wid: CGWindowID, pid: pid_t, owner: String, bounds: CGRect = CGRect(x: 10, y: 40, width: 1200, height: 800), layer: Int = 0, onScreen: Bool = true) -> CGWindowRecord {
        CGWindowRecord(windowID: wid, pid: pid, ownerName: owner, title: "", layer: layer, bounds: bounds, alpha: 1.0, isOnScreen: onScreen)
    }

    private func makeAX(wid: CGWindowID, pid: pid_t, title: String, minimized: Bool = false) -> AXWindowRecord {
        AXWindowRecord(windowID: wid, pid: pid, title: title, role: "AXWindow", subrole: "AXStandardWindow", bounds: CGRect(x: 10, y: 40, width: 1200, height: 800), isMinimized: minimized, isFullScreen: false, isFocused: false)
    }

    // MARK: - P0-2: Slow/hung app preserves cached windows instead of vanishing

    func testAXTimeoutPreservesCachedWindow() {
        let app = makeApp(pid: 100, bundle: "com.test.slow", name: "SlowApp")
        let cg = makeCG(wid: 500, pid: 100, owner: "SlowApp")
        let cached = CachedAXMeta(title: "Important Doc", role: "AXWindow", subrole: "AXStandardWindow", isMinimized: false, isFullScreen: false)

        let input = ReconcileInput(
            ownPID: 999,
            frontmostPID: 100,
            focusedWindowIDForFrontApp: nil,
            isAccessibilityTrusted: true,
            runningAppsByPID: [100: app],
            cgWindows: [cg],
            axByWindowID: [:], // AX query timed out
            failedAXPIDs: [100],
            cachedAXByWindowID: [500: cached],
            spacesByWindowID: [500: [1]],
            activeSpaceIDs: [1],
            activeDisplays: [display1],
            settings: TaskbarSettingsState(),
            collectDebugEntries: true
        )

        let result = WindowReconciler.reconcile(input)
        XCTAssertEqual(result.windowsByID.count, 1)
        XCTAssertEqual(result.windowsByID["cg:500"]?.displayTitle, "Important Doc")
    }

    // MARK: - Active-Space CG-only helper is filtered when AX succeeded

    func testActiveSpaceCGOnlyHelperIsFilteredWhenAXSucceeded() {
        let app = makeApp(pid: 200, bundle: "com.anthropic.claudefordesktop", name: "Claude")
        let realCG = makeCG(wid: 55868, pid: 200, owner: "Claude")
        let ghostCG = makeCG(wid: 55870, pid: 200, owner: "Claude", bounds: CGRect(x: 200, y: 200, width: 900, height: 700), onScreen: false)
        let realAX = makeAX(wid: 55868, pid: 200, title: "Claude")

        let input = ReconcileInput(
            ownPID: 999,
            frontmostPID: 200,
            focusedWindowIDForFrontApp: 55868,
            isAccessibilityTrusted: true,
            runningAppsByPID: [200: app],
            cgWindows: [realCG, ghostCG],
            axByWindowID: [55868: realAX],
            failedAXPIDs: [],
            cachedAXByWindowID: [:],
            spacesByWindowID: [55868: [1], 55870: [1]],
            activeSpaceIDs: [1],
            activeDisplays: [display1],
            settings: TaskbarSettingsState(),
            collectDebugEntries: true
        )

        let result = WindowReconciler.reconcile(input)
        XCTAssertEqual(Array(result.windowsByID.keys), ["cg:55868"])
    }

    // MARK: - Step 4 Filter Bypass: rejected CG window cannot be resurrected as AX-only

    func testRejectedCGWindowIsNotResurrectedByAXOnlyPass() {
        let app = makeApp(pid: 300, bundle: "com.test.overlay", name: "OverlayApp")
        let floatingCG = makeCG(wid: 777, pid: 300, owner: "OverlayApp", layer: 25) // Rejected for layer != 0
        let floatingAX = makeAX(wid: 777, pid: 300, title: "Floating HUD")

        let input = ReconcileInput(
            ownPID: 999,
            frontmostPID: nil,
            focusedWindowIDForFrontApp: nil,
            isAccessibilityTrusted: true,
            runningAppsByPID: [300: app],
            cgWindows: [floatingCG],
            axByWindowID: [777: floatingAX],
            failedAXPIDs: [],
            cachedAXByWindowID: [:],
            spacesByWindowID: [777: [1]],
            activeSpaceIDs: [1],
            activeDisplays: [display1],
            settings: TaskbarSettingsState(),
            collectDebugEntries: true
        )

        let result = WindowReconciler.reconcile(input)
        XCTAssertTrue(result.windowsByID.isEmpty, "Layer != 0 CG window must not be resurrected by Pass 2")
    }

    // MARK: - Other Space filtering works consistently even without AX trust

    func testOtherSpaceWindowRespectsSetting() {
        let app = makeApp(pid: 400, bundle: "com.apple.finder", name: "Finder")
        let space1CG = makeCG(wid: 10, pid: 400, owner: "Finder")
        let space2CG = makeCG(wid: 20, pid: 400, owner: "Finder", onScreen: false)

        var currentOnlySettings = TaskbarSettingsState()
        currentOnlySettings.showOtherSpacesWindows = false

        let input1 = ReconcileInput(
            ownPID: 999, frontmostPID: nil, focusedWindowIDForFrontApp: nil,
            isAccessibilityTrusted: false,
            runningAppsByPID: [400: app],
            cgWindows: [space1CG, space2CG],
            axByWindowID: [:], failedAXPIDs: [], cachedAXByWindowID: [:],
            spacesByWindowID: [10: [1], 20: [379]],
            activeSpaceIDs: [1],
            activeDisplays: [display1],
            settings: currentOnlySettings,
            collectDebugEntries: false
        )
        XCTAssertEqual(Array(WindowReconciler.reconcile(input1).windowsByID.keys), ["cg:10"])

        var allSpacesSettings = currentOnlySettings
        allSpacesSettings.showOtherSpacesWindows = true
        let input2 = ReconcileInput(
            ownPID: 999, frontmostPID: nil, focusedWindowIDForFrontApp: nil,
            isAccessibilityTrusted: false,
            runningAppsByPID: [400: app],
            cgWindows: [space1CG, space2CG],
            axByWindowID: [:], failedAXPIDs: [], cachedAXByWindowID: [:],
            spacesByWindowID: [10: [1], 20: [379]],
            activeSpaceIDs: [1],
            activeDisplays: [display1],
            settings: allSpacesSettings,
            collectDebugEntries: false
        )
        XCTAssertEqual(Set(WindowReconciler.reconcile(input2).windowsByID.keys), ["cg:10", "cg:20"])
    }

    // MARK: - Drag-and-Drop Reorder Math (Forward & Backward)

    @MainActor
    func testDragReorderForwardAndBackward() {
        var order = ["A", "B", "C", "D"]
        // Dragging A rightward onto C puts A right after C -> [B, C, A, D]
        TaskbarStore.reorderArray(&order, moving: "A", toTarget: "C")
        XCTAssertEqual(order, ["B", "C", "A", "D"])

        // Dragging D leftward onto B puts D right before B -> [D, B, C, A]
        TaskbarStore.reorderArray(&order, moving: "D", toTarget: "B")
        XCTAssertEqual(order, ["D", "B", "C", "A"])
    }

    // MARK: - Ignore List O(1) Lookup

    func testIgnoredAppsO1Matching() {
        let settings = TaskbarSettingsState(ignoredApps: [
            IgnoredApp(bundleIdentifier: "com.apple.finder", displayName: "Finder")
        ])
        XCTAssertTrue(settings.isIgnored(bundleIdentifier: "com.apple.finder", appName: "Finder"))
        XCTAssertTrue(settings.isIgnored(bundleIdentifier: nil, appName: "finder"))
        XCTAssertFalse(settings.isIgnored(bundleIdentifier: "com.google.Chrome", appName: "Google Chrome"))
    }

    // MARK: - Persistent Smart Slots (Chrome Profiles & Reboot-Proof Ordering)

    func testChromeProfileSlotExtraction() {
        let snap1 = WindowSnapshot(
            id: "cg:1", windowID: 1, pid: 10, bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome", appBundlePath: "/Applications/Google Chrome.app",
            title: "Inbox (12) - Work Mail - Google Chrome - WorkProfile",
            bounds: .zero, displayID: 1, isActive: false, isMinimized: false, isHidden: false,
            isOnScreen: true, isOnOtherSpace: false, isFullScreen: false, source: .axAndCG
        )
        let slot1 = WindowSlotResolver.slot(for: snap1)
        XCTAssertEqual(slot1.key, "app:com.google.Chrome::profile:WorkProfile")
        XCTAssertEqual(slot1.displayName, "Google Chrome — WorkProfile")

        // Page title containing " - Google Chrome - " should match the LAST occurrence
        let snap2 = WindowSnapshot(
            id: "cg:2", windowID: 2, pid: 10, bundleIdentifier: "com.google.Chrome",
            appName: "Google Chrome", appBundlePath: "/Applications/Google Chrome.app",
            title: "Docs - Google Chrome - Help - Google Chrome - Personal",
            bounds: .zero, displayID: 1, isActive: false, isMinimized: false, isHidden: false,
            isOnScreen: true, isOnOtherSpace: false, isFullScreen: false, source: .axAndCG
        )
        XCTAssertEqual(WindowSlotResolver.slot(for: snap2).key, "app:com.google.Chrome::profile:Personal")

        // Regular app keyed cleanly by bundleIdentifier
        let t3 = WindowSnapshot(
            id: "cg:3", windowID: 3, pid: 20, bundleIdentifier: "com.t3code.app",
            appName: "T3 Code", appBundlePath: nil, title: "Workspace",
            bounds: .zero, displayID: 1, isActive: true, isMinimized: false, isHidden: false,
            isOnScreen: true, isOnOtherSpace: false, isFullScreen: false, source: .axAndCG
        )
        XCTAssertEqual(WindowSlotResolver.slot(for: t3).key, "app:com.t3code.app")
    }

    @MainActor
    func testRebootProofSavedSlotOrdering() {
        let savedSlots = [
            SavedSlot(key: "app:com.t3code.app", displayName: "T3 Code"),
            SavedSlot(key: "app:com.google.Chrome::profile:Alpha", displayName: "Google Chrome — Alpha"),
            SavedSlot(key: "app:com.google.Chrome::profile:Beta", displayName: "Google Chrome — Beta"),
            SavedSlot(key: "app:com.google.Chrome::profile:Gamma", displayName: "Google Chrome — Gamma")
        ]

        func snap(_ wid: CGWindowID, bundle: String, app: String, title: String) -> WindowSnapshot {
            WindowSnapshot(
                id: "cg:\(wid)", windowID: wid, pid: 1, bundleIdentifier: bundle,
                appName: app, appBundlePath: nil, title: title, bounds: .zero, displayID: 1,
                isActive: false, isMinimized: false, isHidden: false, isOnScreen: true,
                isOnOtherSpace: false, isFullScreen: false, source: .axAndCG
            )
        }

        // Launched in scrambled order with brand-new window IDs after reboot + an unknown new app ("Notes")
        let windows = [
            snap(901, bundle: "com.google.Chrome", app: "Google Chrome", title: "News - Google Chrome - Gamma"),
            snap(902, bundle: "com.apple.Notes", app: "Notes", title: "Scratch"),
            snap(903, bundle: "com.google.Chrome", app: "Google Chrome", title: "Mail - Google Chrome - Alpha"),
            snap(904, bundle: "com.t3code.app", app: "T3 Code", title: "Repo"),
            snap(905, bundle: "com.google.Chrome", app: "Google Chrome", title: "Docs - Google Chrome - Beta")
        ]
        let byID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, $0) })
        let slotsByID = Dictionary(uniqueKeysWithValues: windows.map { ($0.id, WindowSlotResolver.slot(for: $0)) })

        let ordered = TaskbarStore.computeOrderedWindowIDs(
            windowsByID: byID,
            stableOrder: [],
            slotByWindowID: slotsByID,
            savedSlotOrder: savedSlots
        )

        XCTAssertEqual(ordered, ["cg:904", "cg:903", "cg:905", "cg:901", "cg:902"])
    }

    @MainActor
    func testDragPreservesClosedSavedSlots() {
        let t3 = SavedSlot(key: "app:com.t3code.app", displayName: "T3 Code")
        let c1 = SavedSlot(key: "app:com.google.Chrome::profile:Alpha", displayName: "Chrome — Alpha")
        let c2 = SavedSlot(key: "app:com.google.Chrome::profile:Beta", displayName: "Chrome — Beta")
        let c3 = SavedSlot(key: "app:com.google.Chrome::profile:Gamma", displayName: "Chrome — Gamma")
        let claude = SavedSlot(key: "app:com.anthropic.claude", displayName: "Claude")

        // Beta is closed right now; user drags Claude leftward before Gamma
        let existing = [t3, c1, c2, c3, claude]
        let visible = [t3, c1, c3, claude]
        let updated = TaskbarStore.updateSavedSlotsAfterDrag(
            existing: existing,
            visibleSlotsBeforeDrag: visible,
            moving: claude,
            toTarget: c3
        )

        // Beta stays preserved in its slot while Claude moves before Gamma
        XCTAssertEqual(updated.map(\.key), [t3.key, c1.key, c2.key, claude.key, c3.key])
    }

    func testClickActiveWindowMinimizesDefaultsOff() {
        XCTAssertFalse(TaskbarSettingsState().clickActiveWindowMinimizes)
    }
}
