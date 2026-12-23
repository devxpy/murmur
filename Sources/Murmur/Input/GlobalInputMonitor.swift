import AppKit
import Carbon.HIToolbox

/// Listens (passively) to global keyboard and mouse events through a CGEvent tap.
///
/// - Hotkey down / up drive push-to-talk.
/// - Any other key or modifier pressed while the hotkey is held (⌥+letter, fn+arrow…)
///   cancels the dictation so normal shortcuts keep working. Escape cancels too.
/// - Mouse clicks and Tab presses are reported so a pending transcript can be
///   dropped into whichever text field the user selects next.
final class GlobalInputMonitor {
    var onHotkeyDown: (() -> Void)?
    var onHotkeyUp: (() -> Void)?
    /// Read on every event, so changing it in Settings takes effect immediately.
    var hotkey: () -> Hotkey = { .leftOption }
    /// Another key/modifier was pressed while the hotkey was held.
    var onChord: (() -> Void)?
    var onEscape: (() -> Void)?
    /// Location is in AppKit global coordinates (bottom-left origin).
    var onMouseDown: ((NSPoint) -> Void)?
    var onTab: (() -> Void)?

    private(set) var isRunning = false
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var hotkeyDown = false
    private var chorded = false
    private var heldModifiers: CGEventFlags = []

    @discardableResult
    func start() -> Bool {
        guard !isRunning else { return true }
        let types: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon {
                Unmanaged<GlobalInputMonitor>.fromOpaque(refcon).takeUnretainedValue().handle(type, event)
            }
            return Unmanaged.passUnretained(event)
        }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        isRunning = true
        return true
    }

    func handle(_ type: CGEventType, _ event: CGEvent) {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }

        case .flagsChanged:
            flagsChanged(keyCode: Int(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags)

        case .keyDown:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            if case .key(keyCode) = hotkey().kind {
                // Auto-repeat keeps sending keyDown while the key is held.
                guard !hotkeyDown else { return }
                press(asShortcut: !event.flags.intersection(Self.modifiers).isEmpty)
            } else if keyCode == kVK_Escape {
                onEscape?()
            } else if hotkeyDown && !chorded {
                chord()
            } else if keyCode == kVK_Tab {
                onTab?()
            }

        case .keyUp:
            if case .key(Int(event.getIntegerValueField(.keyboardEventKeycode))) = hotkey().kind { release() }

        case .leftMouseDown, .rightMouseDown:
            let p = event.location // top-left origin
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            onMouseDown?(NSPoint(x: p.x, y: primaryHeight - p.y))

        default:
            break
        }
    }

    // MARK: Hotkey state

    private static let modifiers: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]

    private func flagsChanged(keyCode: Int, flags: CGEventFlags) {
        let held = flags.intersection(Self.modifiers)
        let before = heldModifiers
        heldModifiers = held

        switch hotkey().kind {
        case .modifier(keyCode, let deviceBit, let family):
            if flags.rawValue & deviceBit == 0 {
                release()
            } else if !hotkeyDown {
                // Pressed on top of another modifier (⌘ then ⌥): a shortcut, not dictation.
                press(asShortcut: !held.subtracting(family).isEmpty)
            }
        case .combo(let combo):
            if hotkeyDown {
                if !held.isSuperset(of: combo) { release() } else if held != combo { chord() }
            } else if held == combo, combo.isSuperset(of: before) {
                // Only while pressing: letting go of ⌘ in ⌃⌥⌘ also leaves ⌃⌥ held.
                press(asShortcut: false)
            }
        case .modifier, .key:
            // Another modifier joined the hotkey: it's a shortcut, not dictation.
            chord()
        }
    }

    private func press(asShortcut: Bool) {
        hotkeyDown = true
        chorded = asShortcut
        if !asShortcut { onHotkeyDown?() }
    }

    private func release() {
        guard hotkeyDown else { return }
        hotkeyDown = false
        if !chorded { onHotkeyUp?() }
    }

    private func chord() {
        guard hotkeyDown, !chorded else { return }
        chorded = true
        onChord?()
    }
}
