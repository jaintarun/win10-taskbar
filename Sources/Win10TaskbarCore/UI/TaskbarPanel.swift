import AppKit

/// Borderless, non-activating bottom panel styled as a persistent Windows 10 taskbar.
/// Avoids bleeding onto vertically stacked displays during auto-hide and coordinates fullscreen visibility cleanly.
@MainActor
public final class TaskbarPanel: NSPanel {
    public let displayID: CGDirectDisplayID
    public private(set) var isAutoHidden = false

    public init(screen: NSScreen, height: CGFloat, hideInFullScreen: Bool) {
        self.displayID = Self.displayID(for: screen)
        let frame = Self.bottomFrame(for: screen, height: height)

        super.init(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Level dock+1 (21): stays above normal windows & Dock (20), far below NSMenu (101)
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        applyFullScreenBehavior(hideInFullScreen: hideInFullScreen)
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public func applyFullScreenBehavior(hideInFullScreen: Bool) {
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        if !hideInFullScreen {
            behavior.insert(.fullScreenAuxiliary)
        }
        if collectionBehavior != behavior {
            collectionBehavior = behavior
        }
    }

    public func updateFrame(for screen: NSScreen, height: CGFloat, hidden: Bool = false, animated: Bool = false) {
        isAutoHidden = hidden
        let targetFrame = Self.bottomFrame(for: screen, height: height)
        let targetAlpha: CGFloat = hidden ? 0.0 : 1.0
        ignoresMouseEvents = hidden

        if frame != targetFrame {
            setFrame(targetFrame, display: true)
        }

        guard abs(alphaValue - targetAlpha) > 0.01 else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.14
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                self.animator().alphaValue = targetAlpha
            }
        } else {
            alphaValue = targetAlpha
        }
    }

    public static func bottomFrame(for screen: NSScreen, height: CGFloat) -> NSRect {
        NSRect(
            x: screen.frame.minX,
            y: screen.frame.minY,
            width: screen.frame.width,
            height: height
        )
    }

    public static func displayID(for screen: NSScreen) -> CGDirectDisplayID {
        if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(num.uint32Value)
        }
        return CGMainDisplayID()
    }
}
