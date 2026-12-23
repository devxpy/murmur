import AppKit
import ApplicationServices

/// A snapshot of where the user's keyboard focus was. Captured the moment fn goes
/// down, so the transcript lands in that app/field even if the user switches away
/// while speaking.
struct FocusTarget {
    let app: NSRunningApplication
    let element: AXUIElement?
    let window: AXUIElement?
    let isTextInput: Bool
    /// Element frame in AppKit global coordinates, used to pick the overlay's screen.
    let frame: NSRect?

    var appName: String { app.localizedName ?? "app" }
    var pid: pid_t { app.processIdentifier }

    var screen: NSScreen? {
        if let frame, let s = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) { return s }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    func isSameElement(as other: FocusTarget) -> Bool {
        guard pid == other.pid, let a = element, let b = other.element else { return false }
        return CFEqual(a, b)
    }
}

enum FocusInspector {
    private static let textRoles: Set<String> = [
        kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField",
    ]

    /// Focus in the frontmost app, or nil when Murmur itself is frontmost / AX is unavailable.
    static func current() -> FocusTarget? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(axApp, 0.3)
        // Electron apps only build their accessibility tree when asked.
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)

        guard let element = elementAttr(axApp, kAXFocusedUIElementAttribute) else {
            return FocusTarget(app: app, element: nil, window: elementAttr(axApp, kAXFocusedWindowAttribute),
                               isTextInput: false, frame: nil)
        }
        let window = elementAttr(element, kAXWindowAttribute) ?? elementAttr(axApp, kAXFocusedWindowAttribute)
        return FocusTarget(app: app, element: element, window: window,
                           isTextInput: isTextInput(element), frame: frame(of: element))
    }

    static func isTextInput(_ element: AXUIElement) -> Bool {
        if let role = stringAttr(element, kAXRoleAttribute), textRoles.contains(role) { return true }
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success,
           settable.boolValue { return true }
        // Chromium marks nodes inside contenteditable regions with an editable ancestor.
        return elementAttr(element, "AXEditableAncestor") != nil
    }

    /// Brings `target`'s app to the front and puts keyboard focus back on its element.
    /// Returns false if the app is gone or refuses to come forward.
    static func restore(_ target: FocusTarget) async -> Bool {
        guard !target.app.isTerminated else { return false }
        let axApp = AXUIElementCreateApplication(target.pid)

        if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
            target.app.activate(options: [])
            // Activation requests from a background app can be ignored on macOS 14+;
            // the accessibility route is not subject to that.
            AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            if let window = target.window {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
            var waited = 0
            while NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
                if waited >= 1500 { return false }
                try? await Task.sleep(nanoseconds: 50_000_000)
                waited += 50
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        if let element = target.element {
            let focused = elementAttr(axApp, kAXFocusedUIElementAttribute)
            if focused == nil || !CFEqual(focused!, element) {
                AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
        return true
    }

    // MARK: AX helpers

    private static func elementAttr(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func stringAttr(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func frame(of element: AXUIElement) -> NSRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: point.x, y: primaryHeight - point.y - size.height, width: size.width, height: size.height)
    }
}
