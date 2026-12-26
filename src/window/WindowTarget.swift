import AppKit
import ApplicationServices

private func preferredWindow(in application: AXUIElement, allowUnfocused: Bool) -> AXUIElement? {
    if let window = elementValue(copyAttribute(application, kAXFocusedWindowAttribute as String)) {
        return window
    }

    // 少数应用没有 AXFocusedWindow，优先找主窗口，然后回退到第一个有效窗口。
    guard allowUnfocused, let values = copyAttribute(application, kAXWindowsAttribute as String) as? [AnyObject] else {
        return nil
    }
    var firstWindow: AXUIElement?
    for value in values {
        guard let window = elementValue(value) else { continue }
        if firstWindow == nil { firstWindow = window }
        if boolValue(copyAttribute(window, kAXMainAttribute as String)) == true { return window }
    }
    return firstWindow
}

func focusedWindow(allowUnfocused: Bool = true) -> AXUIElement? {
    let systemWide = AXUIElementCreateSystemWide()
    if let application = elementValue(
        copyAttribute(systemWide, kAXFocusedApplicationAttribute as String)
    ), let window = preferredWindow(in: application, allowUnfocused: allowUnfocused) {
        return window
    }

    // AXFocusedApplication 返回 kAXErrorCannotComplete 时，通过 AppKit 查询前台应用。
    guard let application = NSWorkspace.shared.frontmostApplication else { return nil }
    dbg("falling back to frontmost application pid=\(application.processIdentifier)")
    return preferredWindow(in: AXUIElementCreateApplication(application.processIdentifier), allowUnfocused: allowUnfocused)
}

// AX objects are process-local. Match the owning PID and WindowServer ID across posix_spawn.
struct WindowIdentity: Codable, Hashable {
    let pid: pid_t
    let number: CGWindowID

    // Include hidden and minimized windows, and those on other Spaces. If
    // WindowServer cannot provide a complete list, keep the recovery records.
    static func allWindows() -> Set<Self>? {
        guard let info = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var identities: Set<Self> = []
        for entry in info {
            guard let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let number = entry[kCGWindowNumber as String] as? CGWindowID else { return nil }
            identities.insert(Self(pid: pid, number: number))
        }
        return identities
    }

    static func capture(_ window: AXUIElement) -> Self? {
        // AX has no public window-number attribute. Fail closed if the bridge is unavailable.
        typealias GetNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        var pid: pid_t = 0
        var number: CGWindowID = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0,
              unsafeBitCast(symbol, to: GetNumber.self)(window, &number) == .success, number != 0 else { return nil }
        return Self(pid: pid, number: number)
    }
}

// Never re-fetch focus after a successful match; return the exact object that was checked.
func targetWindow<T>(expected: WindowIdentity?, focused: T?, identify: (T) -> WindowIdentity?) -> T? {
    guard let focused else { return nil }
    if let expected, identify(focused) != expected { return nil }
    return focused
}

// Capture before leaving the key-down callback. Keep AX calls short and never
// substitute a main/first window if the focused window cannot be identified.
private func shortcutWindowIdentity() -> WindowIdentity? {
    guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
    let app = AXUIElementCreateApplication(pid)
    guard AXUIElementSetMessagingTimeout(app, 0.025) == .success,
          let window = preferredWindow(in: app, allowUnfocused: false),
          AXUIElementSetMessagingTimeout(window, 0.025) == .success else { return nil }
    return WindowIdentity.capture(window)
}

final class WindowShortcutDispatcher {
    private let gate = DispatchSemaphore(value: 1)
    private let queue: DispatchQueue

    init(queue: DispatchQueue = DispatchQueue(label: "local.capslock-pro.windows", qos: .userInitiated)) {
        self.queue = queue
    }

    // Hold the gate through worker exit. A busy window or brightness launcher must
    // never cause another key to be replayed against a later foreground window.
    @discardableResult
    func submit(_ command: String, capture: () -> WindowIdentity? = shortcutWindowIdentity,
                now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                run: @escaping ([String]) -> Void) -> Bool {
        guard gate.wait(timeout: .now()) == .success else { return false }
        let deadline = now() + 0.25
        let arguments: [String]
        if command == "tile-select" {
            // The resident picker has its own gate and resolves a display even without focus.
            arguments = ["window", "--background", command]
        } else {
            guard let id = capture() else { gate.signal(); return false }
            arguments = ["window", "--window", String(id.pid), String(id.number), command]
        }
        queue.async { [gate] in
            defer { gate.signal() }
            guard now() <= deadline else { return }
            run(arguments)
        }
        return true
    }
}
