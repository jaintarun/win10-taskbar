import AppKit
import Foundation
import ServiceManagement
import Win10TaskbarCore

@MainActor
func runReadOnlyWindowDump() {
    let store = TaskbarStore()
    let output = store.runReadOnlyDumpScan()

    print("Win10Taskbar Read-Only Window Discovery Dump")
    print("  Accessibility Trusted: \(output.isAccessibilityTrusted)")
    print("  Screen Recording Granted: \(CGPreflightScreenCaptureAccess())")
    print("  _AXUIElementGetWindow Bridge: \(PrivateAPIs.hasAXWindowIDBridge)")
    print("  Discovered Taskbar Windows: \(store.state.windows.count)")
    print("")
    for (idx, w) in store.state.windows.enumerated() {
        let flags = [
            w.isActive ? "ACTIVE" : nil,
            w.isMinimized ? "MINIMIZED" : nil,
            w.isHidden ? "HIDDEN" : nil,
            w.isOnOtherSpace ? "OTHER_SPACE" : nil,
            !w.isOnScreen ? "OFFSCREEN" : nil
        ].compactMap { $0 }.joined(separator: ",")
        let flagStr = flags.isEmpty ? "" : " [\(flags)]"
        print("  [\(idx + 1)] \(w.appName) — \"\(w.displayTitle)\" (wid=\(w.windowID), pid=\(w.pid), src=\(w.source.rawValue), \(Int(w.bounds.width))x\(Int(w.bounds.height)))\(flagStr)")
    }

    let skipped = output.reconcile.debugEntries.filter { !$0.included }
    print("\n  Filtered Candidates: \(skipped.count)")
}

if CommandLine.arguments.contains("--dump-windows") {
    MainActor.assumeIsolated {
        runReadOnlyWindowDump()
    }
} else if CommandLine.arguments.contains("--register-login-item") {
    do {
        try SMAppService.mainApp.register()
        print("Login item registered (status: \(SMAppService.mainApp.status.rawValue))")
    } catch {
        fputs("Failed to register login item: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
