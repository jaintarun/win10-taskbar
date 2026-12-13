import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Safe dynamic bridge to macOS Accessibility and private window/space SPIs.
public enum PrivateAPIs {
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias CGSMainConnectionIDFn = @convention(c) () -> Int32
    private typealias CGSCopySpacesForWindowsFn = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let axGetWindowFn: AXUIElementGetWindowFn? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: AXUIElementGetWindowFn.self)
    }()

    private static let cgsMainConnectionFn: CGSMainConnectionIDFn? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "CGSMainConnectionID") else { return nil }
        return unsafeBitCast(symbol, to: CGSMainConnectionIDFn.self)
    }()

    private static let cgsCopySpacesForWindowsFn: CGSCopySpacesForWindowsFn? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "CGSCopySpacesForWindows") else { return nil }
        return unsafeBitCast(symbol, to: CGSCopySpacesForWindowsFn.self)
    }()

    private static let cgsCopyManagedDisplaySpacesFn: CGSCopyManagedDisplaySpacesFn? = {
        guard let symbol = dlsym(dlopen(nil, RTLD_LAZY), "CGSCopyManagedDisplaySpaces") else { return nil }
        return unsafeBitCast(symbol, to: CGSCopyManagedDisplaySpacesFn.self)
    }()

    public static var hasAXWindowIDBridge: Bool {
        axGetWindowFn != nil
    }

    public static func windowID(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        let err = fn(element, &wid)
        guard err == .success, wid != 0 else { return nil }
        return wid
    }

    /// Returns the currently active Space ID on each connected display.
    public static func activeSpaceIDs() -> Set<UInt64>? {
        guard let mainConn = cgsMainConnectionFn,
              let copyDisplaySpaces = cgsCopyManagedDisplaySpacesFn else {
            return nil
        }
        let cid = mainConn()
        guard let displays = copyDisplaySpaces(cid)?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }
        var active = Set<UInt64>()
        for d in displays {
            if let current = d["Current Space"] as? [String: Any],
               let sid = (current["ManagedSpaceID"] as? NSNumber)?.uint64Value {
                active.insert(sid)
            }
        }
        return active
    }

    /// Returns the macOS Space IDs containing this window (across all Spaces).
    /// Ordered-out / invisible AppKit placeholder windows return an empty array.
    public static func spacesForWindow(_ windowID: CGWindowID) -> [UInt64]? {
        guard let mainConn = cgsMainConnectionFn,
              let copySpaces = cgsCopySpacesForWindowsFn else {
            return nil
        }
        let cid = mainConn()
        let arr = [NSNumber(value: windowID)] as CFArray
        // 0x7 = kCGSAllSpacesMask (current + other + fullscreen Spaces)
        guard let raw = copySpaces(cid, 0x7, arr)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        return raw.map { $0.uint64Value }
    }
}

/// Distinguishes a genuine empty AX attribute from an IPC error / timeout so slow or hung apps
/// never cause taskbar tiles to vanish.
public enum AXQueryResult<T> {
    case success(T)
    case failed(AXError)
}

/// Batched window attributes fetched in a single cross-process AX IPC call.
public struct AXBatchedWindowAttributes {
    public let title: String
    public let role: String
    public let subrole: String
    public let isMinimized: Bool
    public let isFullScreen: Bool
    public let isFocused: Bool
}

/// Typed, low-overhead helpers around AXUIElement attribute queries and actions.
public enum AXHelpers {
    public static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    public static func copyAttributeResult(_ element: AXUIElement, _ attribute: String) -> AXQueryResult<CFTypeRef> {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if err == .success, let value {
            return .success(value)
        }
        return .failed(err)
    }

    public static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        if case .success(let value) = copyAttributeResult(element, attribute) {
            return value
        }
        return nil
    }

    public static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        copyAttribute(element, attribute) as? String
    }

    public static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        (copyAttribute(element, attribute) as? NSNumber)?.boolValue
    }

    public static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyAttribute(element, attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    /// Queries `kAXWindowsAttribute` while distinguishing IPC timeout/failure from an empty array.
    public static func windowElementsResult(_ appElement: AXUIElement) -> AXQueryResult<[AXUIElement]> {
        switch copyAttributeResult(appElement, kAXWindowsAttribute) {
        case .success(let value):
            guard let array = value as? [Any] else { return .success([]) }
            let elements: [AXUIElement] = array.compactMap { item in
                let cfObj = item as CFTypeRef
                guard CFGetTypeID(cfObj) == AXUIElementGetTypeID() else { return nil }
                return (cfObj as! AXUIElement)
            }
            return .success(elements)
        case .failed(let err):
            // `.noValue` / `.attributeUnsupported` means the app legitimately exposes no windows.
            // Timeouts / `.cannotComplete` / `.apiDisabled` indicate a transient/stalled IPC failure.
            if err == .noValue || err == .attributeUnsupported {
                return .success([])
            }
            return .failed(err)
        }
    }

    /// Fetches all window metadata in ONE cross-process IPC via `AXUIElementCopyMultipleAttributeValues`
    /// instead of 6–9 separate round-trips per window.
    public static func batchedWindowAttributes(
        _ winElement: AXUIElement,
        includeStaticRole: Bool
    ) -> AXBatchedWindowAttributes {
        let keys: [String] = includeStaticRole
            ? [kAXTitleAttribute, kAXMinimizedAttribute, "AXFullScreen", kAXFocusedAttribute, kAXRoleAttribute, kAXSubroleAttribute]
            : [kAXTitleAttribute, kAXMinimizedAttribute, "AXFullScreen", kAXFocusedAttribute]

        var rawValues: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(winElement, keys as CFArray, [], &rawValues)
        guard err == .success, let list = rawValues as? [Any] else {
            return AXBatchedWindowAttributes(
                title: "",
                role: "",
                subrole: "",
                isMinimized: false,
                isFullScreen: false,
                isFocused: false
            )
        }

        func validValue(at index: Int) -> Any? {
            guard index < list.count else { return nil }
            let cf = list[index] as CFTypeRef
            // AX returns an AXValue of type .axError for unsupported individual attributes
            if CFGetTypeID(cf) == AXValueGetTypeID() {
                let axVal = cf as! AXValue
                if AXValueGetType(axVal) == .axError { return nil }
            }
            return list[index]
        }

        let title = (validValue(at: 0) as? String) ?? ""
        let isMinimized = (validValue(at: 1) as? NSNumber)?.boolValue ?? false
        let isFullScreen = (validValue(at: 2) as? NSNumber)?.boolValue ?? false
        let isFocused = (validValue(at: 3) as? NSNumber)?.boolValue ?? false
        let role = includeStaticRole ? ((validValue(at: 4) as? String) ?? "") : ""
        let subrole = includeStaticRole ? ((validValue(at: 5) as? String) ?? "") : ""

        return AXBatchedWindowAttributes(
            title: title,
            role: role,
            subrole: subrole,
            isMinimized: isMinimized,
            isFullScreen: isFullScreen,
            isFocused: isFocused
        )
    }

    public static func pointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = (raw as! AXValue)
        var point = CGPoint.zero
        return AXValueGetValue(axVal, .cgPoint, &point) ? point : nil
    }

    public static func sizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let axVal = (raw as! AXValue)
        var size = CGSize.zero
        return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
    }

    public static func frame(of element: AXUIElement) -> CGRect? {
        guard let pos = pointAttribute(element, kAXPositionAttribute),
              let size = sizeAttribute(element, kAXSizeAttribute) else {
            return nil
        }
        return CGRect(origin: pos, size: size)
    }

    public static func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable: DarwinBoolean = false
        let err = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    @discardableResult
    public static func setBool(_ element: AXUIElement, _ attribute: String, _ value: Bool) -> Bool {
        let cfBool: CFBoolean = value ? kCFBooleanTrue : kCFBooleanFalse
        return AXUIElementSetAttributeValue(element, attribute as CFString, cfBool) == .success
    }

    @discardableResult
    public static func setSize(_ element: AXUIElement, _ size: CGSize) -> Bool {
        var mutableSize = size
        guard let sizeVal = AXValueCreate(.cgSize, &mutableSize) else { return false }
        return AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeVal) == .success
    }

    @discardableResult
    public static func setFrame(_ element: AXUIElement, _ rect: CGRect) -> Bool {
        var origin = rect.origin
        var size = rect.size
        guard let posVal = AXValueCreate(.cgPoint, &origin),
              let sizeVal = AXValueCreate(.cgSize, &size) else {
            return false
        }
        let r1 = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, posVal)
        let r2 = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeVal)
        return r1 == .success || r2 == .success
    }

    @discardableResult
    public static func performAction(_ element: AXUIElement, _ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }
}
