import CoreGraphics
import Carbon.HIToolbox

/// Push-to-talk key: a single modifier, two modifiers held together, or a function key.
/// Left/right modifiers are told apart by keycode plus the device-specific flag bit.
enum Hotkey: String, CaseIterable, Identifiable {
    case leftOption, rightOption, rightCommand, rightControl, rightShift, fn
    case controlOption, optionCommand, controlShift
    case f13, f18, f19

    enum Kind: Equatable {
        /// `deviceBit` is this key's own bit in the event flags; `family` the side-agnostic flag.
        case modifier(keyCode: Int, deviceBit: UInt64, family: CGEventFlags)
        /// Exactly these modifiers, either side, in any order.
        case combo(CGEventFlags)
        case key(Int)
    }

    static let groups: [(title: String, keys: [Hotkey])] = [
        ("Single Key", [.leftOption, .rightOption, .rightCommand, .rightControl, .rightShift, .fn]),
        ("Two Keys Together", [.controlOption, .optionCommand, .controlShift]),
        ("Function Key", [.f13, .f18, .f19]),
    ]

    var id: String { rawValue }

    var kind: Kind {
        switch self {
        case .leftOption: return .modifier(keyCode: kVK_Option, deviceBit: 0x20, family: .maskAlternate)
        case .rightOption: return .modifier(keyCode: kVK_RightOption, deviceBit: 0x40, family: .maskAlternate)
        case .rightCommand: return .modifier(keyCode: kVK_RightCommand, deviceBit: 0x10, family: .maskCommand)
        case .rightControl: return .modifier(keyCode: kVK_RightControl, deviceBit: 0x2000, family: .maskControl)
        case .rightShift: return .modifier(keyCode: kVK_RightShift, deviceBit: 0x4, family: .maskShift)
        case .fn: return .modifier(keyCode: kVK_Function, deviceBit: CGEventFlags.maskSecondaryFn.rawValue, family: .maskSecondaryFn)
        case .controlOption: return .combo([.maskControl, .maskAlternate])
        case .optionCommand: return .combo([.maskAlternate, .maskCommand])
        case .controlShift: return .combo([.maskControl, .maskShift])
        case .f13: return .key(kVK_F13)
        case .f18: return .key(kVK_F18)
        case .f19: return .key(kVK_F19)
        }
    }

    var displayName: String {
        switch self {
        case .leftOption: return "Left Option ⌥"
        case .rightOption: return "Right Option ⌥"
        case .rightCommand: return "Right Command ⌘"
        case .rightControl: return "Right Control ⌃"
        case .rightShift: return "Right Shift ⇧"
        case .fn: return "fn / 🌐"
        case .controlOption: return "Control + Option ⌃⌥"
        case .optionCommand: return "Option + Command ⌥⌘"
        case .controlShift: return "Control + Shift ⌃⇧"
        case .f13: return "F13"
        case .f18: return "F18"
        case .f19: return "F19"
        }
    }

    var shortName: String {
        switch self {
        case .leftOption: return "left ⌥"
        case .rightOption: return "right ⌥"
        case .rightCommand: return "right ⌘"
        case .rightControl: return "right ⌃"
        case .rightShift: return "right ⇧"
        case .fn: return "fn"
        case .controlOption: return "⌃⌥"
        case .optionCommand: return "⌥⌘"
        case .controlShift: return "⌃⇧"
        case .f13, .f18, .f19: return displayName
        }
    }
}
