import ApplicationServices
import Foundation

func copyAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
    if error != .success { dbg("read \(name) failed: \(error.rawValue)") }
    return error == .success ? value : nil
}

func elementValue(_ value: CFTypeRef?) -> AXUIElement? {
    guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
    return (value as! AXUIElement)
}

func pointValue(_ value: CFTypeRef?) -> CGPoint? {
    guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    return AXValueGetValue(value as! AXValue, .cgPoint, &point) ? point : nil
}

func sizeValue(_ value: CFTypeRef?) -> CGSize? {
    guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    var size = CGSize.zero
    return AXValueGetValue(value as! AXValue, .cgSize, &size) ? size : nil
}

func boolValue(_ value: CFTypeRef?) -> Bool? {
    guard let value, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return CFBooleanGetValue((value as! CFBoolean))
}

func stringValue(_ value: CFTypeRef?) -> String? {
    guard let value, CFGetTypeID(value) == CFStringGetTypeID() else { return nil }
    return (value as! String)
}

func isAttributeSettable(_ element: AXUIElement, _ name: String) -> Bool {
    var settable = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success
        && settable.boolValue
}

@discardableResult
func setPoint(_ element: AXUIElement, _ name: String, _ point: CGPoint) -> AXError {
    var point = point
    guard let value = AXValueCreate(.cgPoint, &point) else { return .failure }
    let error = AXUIElementSetAttributeValue(element, name as CFString, value)
    if error != .success { dbg("write \(name) failed: \(error.rawValue)") }
    return error
}

@discardableResult
func setSize(_ element: AXUIElement, _ name: String, _ size: CGSize) -> AXError {
    var size = size
    guard let value = AXValueCreate(.cgSize, &size) else { return .failure }
    let error = AXUIElementSetAttributeValue(element, name as CFString, value)
    if error != .success { dbg("write \(name) failed: \(error.rawValue)") }
    return error
}

@discardableResult
func setBoolean(_ element: AXUIElement, _ name: String, _ value: Bool) -> AXError {
    let boolean = value ? kCFBooleanTrue : kCFBooleanFalse
    let error = AXUIElementSetAttributeValue(element, name as CFString, boolean!)
    if error != .success { dbg("write \(name) failed: \(error.rawValue)") }
    return error
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
    guard let position = pointValue(copyAttribute(window, kAXPositionAttribute as String)),
          let size = sizeValue(copyAttribute(window, kAXSizeAttribute as String)),
          size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: position, size: size)
}

/// A delayed AX write can leave the old size unchanged for several reads. Only
/// accept a constrained size early if it differs from the pre-write value.
func settledSize(previous: CGSize?, expected: CGSize, timeout: TimeInterval = 0.3,
                 now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                 wait: () -> Void = { usleep(15_000) }, read: () -> CGSize?) -> CGSize? {
    let start = now()
    var last: CGSize?
    var stableReads = 0

    while true {
        let current = read()
        let elapsed = now() - start
        if let current {
            if elapsed >= 0.03, nearlyEqual(current, expected) { return current }
            if let last, nearlyEqual(current, last, tolerance: 0.5) {
                stableReads += 1
            } else {
                stableReads = 0
            }
            last = current

            if elapsed >= 0.06, stableReads >= 3, let previous,
               !nearlyEqual(previous, current, tolerance: 0.5) { return current }
        }
        if elapsed >= timeout { return last }
        wait()
    }
}

func waitForSize(_ element: AXUIElement, previous: CGSize?, expected: CGSize) -> CGSize? {
    settledSize(previous: previous, expected: expected) {
        sizeValue(copyAttribute(element, kAXSizeAttribute as String))
    }
}

// 居中要求到达目标；跨屏允许应用修正坐标，交由调用方验证目标屏幕。
func waitForPosition(
    _ element: AXUIElement,
    expected: CGPoint,
    timeoutMs: Int = 250,
    requireExpected: Bool = false
) -> CGPoint? {
    let start = Date()
    var last: CGPoint?
    var stableReads = 0

    while true {
        if let current = pointValue(copyAttribute(element, kAXPositionAttribute as String)) {
            let elapsedMs = Int(Date().timeIntervalSince(start) * 1_000)
            if elapsedMs >= 30, nearlyEqual(current, expected) { return current }
            if let last, nearlyEqual(current, last, tolerance: 0.5) {
                stableReads += 1
            } else {
                stableReads = 0
            }
            last = current

            if !requireExpected, elapsedMs >= 60, stableReads >= 3 { return current }
        }
        if Int(Date().timeIntervalSince(start) * 1_000) >= timeoutMs {
            return requireExpected ? nil : last
        }
        usleep(15_000)
    }
}

func waitForBoolean(
    _ element: AXUIElement,
    _ name: String,
    expected: Bool,
    timeoutMs: Int
) -> Bool {
    let start = Date()
    while true {
        if boolValue(copyAttribute(element, name)) == expected { return true }
        if Int(Date().timeIntervalSince(start) * 1_000) >= timeoutMs { return false }
        usleep(25_000)
    }
}
