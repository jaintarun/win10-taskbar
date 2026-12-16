# Win10Taskbar

A lightweight, native **Swift 6 + pure AppKit** Windows 10-style bottom taskbar for macOS.

Built for speed, low idle CPU (~0%), and rock-solid window tracking—giving every open window its own flat Windows 10 tile along the bottom of your screen(s) without Electron or web-view bloat.

---

## Features

- **Authentic Windows 10 Bottom Bar:** Flat dark acrylic taskbar (`40 px` default, resizable `34–52 px`, adjustable opacity) with left-aligned window tiles, crisp bottom accent indicator for active/open/minimized state, stacked locale-aware clock/date (single-click for mini calendar flyout, double-click to open macOS Calendar), and a far-right **Show Desktop** sliver.
- **One Button Per Window (or Combine by App):** Full live window titles for multi-window apps (Chrome profiles, editors, terminals), or switch to *Combine by App* / *Icons-Only* mode anytime.
- **Classic Windows 10 Interactions:**
  - **Left-click:** Focus & raise the exact window (optional Preferences setting to minimize on re-clicking an already active window; off by default).
  - **Middle-click:** Close window (toggleable).
  - **Right-click:** Focus/Restore, Minimize, Maximize Above Taskbar, Pin/Unpin, Ignore App, Close Window, or Quit App.
  - **Drag & Drop + Persistent Smart Slots:** Drag tiles left or right (or right-click → **Move to Far Left**) to lock your exact layout—including individual Chrome/Brave/Edge browser profiles—so windows automatically snap back into the exact same left-to-right spots across restarts and Mac reboots.
- **Reserve Taskbar Space:** Automatically keeps maximized and bottom-aligned windows from sliding underneath the taskbar—without fighting you mid-drag.
- **Live Window Hover Previews:** Hover any tile to see a floating preview card with a live `ScreenCaptureKit` thumbnail, click-to-focus, and an inline close (`×`) button.
- **Ignore / Hide Apps:** Right-click any app (e.g., Finder) to permanently hide it from the taskbar, and manage ignored apps from the menu bar or Preferences.
- **Multi-Monitor & Spaces Support:** Choose *All Monitors (All Windows)*, *All Monitors (Per-Display Windows)*, or *Primary Monitor Only*, plus *Current Space Only* vs. *All Spaces*.
- **Start Menu Quick Launcher:** Searchable list of installed applications on the bottom-left Start button, scanned asynchronously off the main thread.
- **Auto-Hide & Fullscreen Integration:** Optional bottom-edge auto-hide (aware of hover previews and Start popover) and automatic hiding on fullscreen displays.
- **Built-In Window Debug Inspector:** Inspect every discovered and filtered window with exact inclusion/exclusion reasons.

---

## Architecture

```text
AXObserverHub / NSWorkspace / Display events
                     │
                     ▼
        WindowScanner (serial background queue)
        • CoreGraphics + Spaces + batched AXUIElementCopyMultipleAttributeValues
        • Distinguishes AX timeouts from empty window lists
        • Exact (pid, CGWindowID) handle verification
                     │
                     ▼
        WindowReconciler (pure, unit-tested)
                     │
                     ▼
        TaskbarStore (@MainActor single source of truth)
        • Immutable Sendable/Equatable WindowSnapshot
        • In-memory TaskbarSettingsState with O(1) ignore index
        • Targeted StateChangeKind publishing (no redundant work)
                     │
       ┌─────────────┼─────────────┬──────────────────┐
       ▼             ▼             ▼                  ▼
  TaskbarView   WindowClamp   WindowPreview     WindowAction
 (keyed reuse)  Controller    (LRU + stream)    Controller
```

---

## Requirements

- **macOS 14.0+** (Apple Silicon or Intel)
- **Swift 6.0+** / Xcode Command Line Tools

---

## Build, Test & Run

```bash
# Run unit tests
swift test

# Build a release .app bundle (outputs to dist/Win10Taskbar.app)
./scripts/build-app.sh

# Launch Win10Taskbar
open dist/Win10Taskbar.app
```

### Code Signing Note
`scripts/build-app.sh` automatically uses an available `Developer ID Application` certificate if installed in your Keychain (or you can specify one via `WIN10_TASKBAR_SIGN_IDENTITY="Your Identity" ./scripts/build-app.sh`), falling back to ad-hoc signing (`-`). Signing with a consistent certificate allows macOS **Accessibility** and **Screen Recording** grants to persist across rebuilds.

### CLI Diagnostics
Inspect live window discovery read-only from the terminal:
```bash
dist/Win10Taskbar.app/Contents/MacOS/Win10Taskbar --dump-windows
```

---

## Permissions & Privacy

Win10Taskbar runs **100% locally** with zero network requests, analytics, or telemetry.

1. **Accessibility (Recommended):** Required for live window titles, filtering hidden helper windows, exact multi-window switching, Reserve Taskbar Space clamping, and minimize/close actions. Click **⚠ Grant Accessibility** on the bar or open **System Settings → Privacy & Security → Accessibility**.
2. **Screen Recording (Optional):** Used only for live window thumbnails on hover (`ScreenCaptureKit`). Enable via **Preferences** or the **Enable Live Previews...** button in a preview card.

---

## License

MIT — see [LICENSE](LICENSE).
