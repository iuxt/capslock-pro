import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

enum Action: Equatable {
    case arrow(Int, command: Bool = false)
    case newLine, toggle, window(String), brightness(String)

    // Window shortcuts must go through WindowShortcutDispatcher to bind the target.
    var backgroundArguments: [String]? {
        guard case .brightness(let direction) = self else { return nil }
        return ["brightness", "--background", direction]
    }
}

struct Stroke {
    let key: Int
    let down: Bool
    let repeated: Bool

    init(_ key: Int, down: Bool = true, repeated: Bool = false) {
        self.key = key
        self.down = down
        self.repeated = repeated
    }

    static let mediaType = CGEventType(rawValue: UInt32(NSEvent.EventType.systemDefined.rawValue))!

    static func decode(_ type: CGEventType, _ event: CGEvent) -> Stroke? {
        if type == .keyDown || type == .keyUp {
            return Stroke(Int(event.getIntegerValueField(.keyboardEventKeycode)),
                          down: type == .keyDown,
                          repeated: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        }
        // NX_SUBTYPE_AUX_CONTROL_BUTTON: high word = media key, low word = state/repeat.
        guard type == mediaType, let e = NSEvent(cgEvent: event), e.subtype.rawValue == 8 else { return nil }
        let code = e.data1 >> 16
        let state = (e.data1 >> 8) & 0xff
        guard state == 0xa || state == 0xb,
              code == NX_KEYTYPE_BRIGHTNESS_DOWN || code == NX_KEYTYPE_BRIGHTNESS_UP else { return nil }
        return Stroke(code == NX_KEYTYPE_BRIGHTNESS_DOWN ? kVK_F1 : kVK_F2,
                      down: state == 0xa, repeated: e.data1 & 1 != 0)
    }
}

enum Decision: Equatable {
    case pass, consume, perform(Action)
}

struct Keyboard {
    static let bindings: [Int: Action] = [
        kVK_ANSI_H: .arrow(kVK_LeftArrow), kVK_ANSI_J: .arrow(kVK_DownArrow),
        kVK_ANSI_K: .arrow(kVK_UpArrow), kVK_ANSI_L: .arrow(kVK_RightArrow),
        kVK_ANSI_U: .arrow(kVK_LeftArrow, command: true),
        kVK_ANSI_I: .arrow(kVK_RightArrow, command: true),
        kVK_ANSI_O: .newLine, kVK_Escape: .toggle,
        kVK_F1: .brightness("down"), kVK_F2: .brightness("up"),
        kVK_ANSI_F: .window("fullscreen"), kVK_ANSI_R: .window("resize"),
        kVK_ANSI_G: .window("tile-select"), kVK_ANSI_N: .window("next"),
        kVK_ANSI_P: .window("prev"), kVK_ANSI_1: .window("1"),
        kVK_ANSI_2: .window("2"), kVK_ANSI_3: .window("3")
    ]

    private(set) var held = false
    private var armed = false
    private var active: [Int: Action] = [:]

    mutating func handle(_ stroke: Stroke) -> Decision {
        let key = stroke.key
        if key == kVK_F18 {
            if !stroke.down {
                held = false
                armed = false
            } else if !held && !stroke.repeated {
                held = true
                armed = true
            }
            return .consume
        }

        // Match releases to the original press even when CapsLock was released first.
        if !stroke.down {
            guard let action = active.removeValue(forKey: key) else { return .pass }
            if case .arrow = action { return .perform(action) }
            return .consume
        }
        if let action = active[key] {
            if held, case .arrow = action { return .perform(action) }
            return .consume
        }
        guard held, !stroke.repeated, let action = Self.bindings[key] else { return .pass }
        if action == .toggle && !armed { return .pass }
        armed = false
        active[key] = action
        return .perform(action)
    }

    mutating func reset() -> [Action] {
        let arrows = active.values.filter { if case .arrow = $0 { return true }; return false }
        self = Keyboard()
        return arrows
    }
}

// Build fresh events to avoid carrying the source key's Unicode text into editors.
func arrowEvent(_ action: Action, down: Bool, repeated: Bool, flags: CGEventFlags) -> CGEvent? {
    guard case let .arrow(code, command) = action,
          let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)
    else { return nil }
    var output = flags.union([.maskNumericPad, .maskSecondaryFn])
    if command { output.insert(.maskCommand) }
    event.flags = output
    event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
    return event
}

func newLineEvents(flags input: CGEventFlags) -> [CGEvent] {
    // Keep Caps Lock state, but never extend a selection or send a modified Return.
    let flags = input.intersection(.maskAlphaShift)
    var events = [CGEvent]()
    for down in [true, false] {
        guard let event = arrowEvent(.arrow(kVK_RightArrow, command: true), down: down,
                                     repeated: false, flags: flags) else { return [] }
        events.append(event)
    }
    for down in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Return),
                                  keyDown: down) else { return [] }
        event.flags = flags
        events.append(event)
    }
    return events
}
