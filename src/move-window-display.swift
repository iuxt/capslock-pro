// CapsLock Pro: macOS 窗口管理
//
// 用法: capslock-pro window [--background] [next|prev|1..9|fullscreen|resize|tile|tile-select]
//   next  移动到下一个屏幕 (默认)
//   prev  移动到上一个屏幕
//   1..9  移动到指定序号的屏幕
//   fullscreen  切换当前窗口的原生全屏状态
//   resize  在屏幕 80% 和 50% 两档大小之间切换，并保持居中
//   tile  平铺当前屏幕上的窗口，再执行一次恢复原位置和尺寸
//   tile-select  选择当前屏幕的窗口，按选择顺序平铺，再执行一次恢复

import AppKit
import SwiftUI
import ApplicationServices
import Foundation
import Darwin

// MARK: - Logging

let debug = ProcessInfo.processInfo.environment["MWD_DEBUG"] != nil
let startedAt = Date()

func dbg(_ message: String) {
    guard debug else { return }
    let elapsed = Int(Date().timeIntervalSince(startedAt) * 1_000)
    writeStderr("[\(elapsed)ms] \(message)")
}

// MARK: - Process lifecycle

/// 不排队，避免动画结束后对已经改变的焦点执行积压命令。退出时由内核释放锁。
func acquireOperationLock(at path: String) throws -> Int32? {
    let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return descriptor }
    let error = errno
    close(descriptor)
    if error == EWOULDBLOCK { return nil }
    throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
}

// MARK: - AX helpers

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

func nearlyEqual(_ lhs: CGSize, _ rhs: CGSize, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
}

func nearlyEqual(_ lhs: CGPoint, _ rhs: CGPoint, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.x - rhs.x) <= tolerance && abs(lhs.y - rhs.y) <= tolerance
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

func preferredWindow(in application: AXUIElement, allowUnfocused: Bool) -> AXUIElement? {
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
func shortcutWindowIdentity() -> WindowIdentity? {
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

func windowLogPath() throws -> String {
    let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/CapsLock-Pro", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent("window.log").path
}

func windowFrame(_ window: AXUIElement) -> CGRect? {
    guard let position = pointValue(copyAttribute(window, kAXPositionAttribute as String)),
          let size = sizeValue(copyAttribute(window, kAXSizeAttribute as String)),
          size.width > 0, size.height > 0 else { return nil }
    return CGRect(origin: position, size: size)
}

func failMove(
    _ message: String,
    window: AXUIElement,
    restoreFrame: CGRect?,
    restoreFullScreen: Bool
) -> Never {
    writeStderr(message)

    // 只恢复原窗口。原 AX 对象失效时让写入失败，不按当前焦点猜测替代窗口。
    let candidate = window
    // 先回到原屏，再恢复尺寸，避免尺寸被较小的目标屏幕限制。
    if let restoreFrame {
        setPoint(candidate, kAXPositionAttribute as String, restoreFrame.origin)
        _ = waitForPosition(candidate, expected: restoreFrame.origin)
        setSize(candidate, kAXSizeAttribute as String, restoreFrame.size)
        _ = waitForSize(candidate, previous: nil, expected: restoreFrame.size)
        setPoint(candidate, kAXPositionAttribute as String, restoreFrame.origin)
    }
    if restoreFullScreen {
        if boolValue(copyAttribute(candidate, "AXFullScreen")) != true,
           setBoolean(candidate, "AXFullScreen", true) == .success {
            _ = waitForBoolean(candidate, "AXFullScreen", expected: true, timeoutMs: 2_500)
        }
    }

    NSSound.beep()
    exit(1)
}

/// Only ordinary window geometry is safe to write back when an operation fails.
func ordinaryFrame(initial: CGRect, fullScreen: Bool, exitAndWait: () -> Void,
                   readFrame: () -> CGRect?) -> CGRect? {
    guard fullScreen else { return initial }
    exitAndWait()
    return readFrame()
}

func prepareWindowFrame(_ window: AXUIElement, initial: CGRect, fullScreen: Bool) -> CGRect {
    let frame = ordinaryFrame(initial: initial, fullScreen: fullScreen, exitAndWait: {
        guard setBoolean(window, "AXFullScreen", false) == .success,
              waitForBoolean(window, "AXFullScreen", expected: false, timeoutMs: 2_500) else {
            writeStderr("capslock-pro window: 无法退出全屏状态")
            NSSound.beep()
            exit(1)
        }
        usleep(650_000)  // AXFullScreen changes before the Space animation finishes.
    }, readFrame: { windowFrame(window) })
    guard let frame else {
        failMove("capslock-pro window: 无法读取退出全屏后的普通窗口尺寸",
                 window: window, restoreFrame: nil, restoreFullScreen: true)
    }
    return frame
}

// MARK: - Geometry

struct ScreenGeometry {
    let frame: CGRect
    let visibleFrame: CGRect
}

func axRect(_ cocoaRect: CGRect, primaryTop: CGFloat) -> CGRect {
    CGRect(
        x: cocoaRect.minX,
        y: primaryTop - cocoaRect.maxY,
        width: cocoaRect.width,
        height: cocoaRect.height
    )
}

func screenGeometries(_ screens: [NSScreen]) -> [ScreenGeometry] {
    guard let primary = screens.first else { return [] }
    // AppKit 是左下原点，AX 是主屏幕左上原点。
    return screens.map {
        ScreenGeometry(frame: axRect($0.frame, primaryTop: primary.frame.maxY),
                       visibleFrame: axRect($0.visibleFrame, primaryTop: primary.frame.maxY))
    }
}

func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
}

func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
    min(max(value, lower), upper)
}

/// 用窗口在可移动范围内的比例表示位置；贴边窗口跨屏后仍贴边。
func relativeOrigin(_ origin: CGFloat, length: CGFloat, in bounds: ClosedRange<CGFloat>) -> CGFloat {
    let available = bounds.upperBound - bounds.lowerBound - length
    guard available > 1 else { return 0.5 }
    return clamp((origin - bounds.lowerBound) / available, 0, 1)
}

func mappedOrigin(in rect: CGRect, size: CGSize, xRatio: CGFloat, yRatio: CGFloat) -> CGPoint {
    let availableWidth = max(0, rect.width - size.width)
    let availableHeight = max(0, rect.height - size.height)
    return CGPoint(
        x: (rect.minX + xRatio * availableWidth).rounded(),
        y: (rect.minY + yRatio * availableHeight).rounded()
    )
}

func fittedSize(_ size: CGSize, in destination: CGRect) -> CGSize {
    guard size.width > 0, size.height > 0,
          destination.width > 0, destination.height > 0 else {
        return size
    }

    // 跨屏时保持原尺寸；只有目标屏幕放不下时才等比缩小。
    let scale = min(
        1,
        destination.width / size.width,
        destination.height / size.height
    )

    return CGSize(
        width: max(1, (size.width * scale).rounded()),
        height: max(1, (size.height * scale).rounded())
    )
}

/// AppKit 没有可读写的 AXZoomed。按四边判断是否铺满可用区域，容忍终端字符网格留白。
func fillsVisibleFrame(_ window: CGRect, in visibleFrame: CGRect, tolerance: CGFloat = 24) -> Bool {
    abs(window.minX - visibleFrame.minX) <= tolerance
        && abs(window.minY - visibleFrame.minY) <= tolerance
        && abs(window.maxX - visibleFrame.maxX) <= tolerance
        && abs(window.maxY - visibleFrame.maxY) <= tolerance
}

func movedSize(_ size: CGSize, maximized: Bool, in destination: CGRect) -> CGSize {
    maximized ? destination.size : fittedSize(size, in: destination)
}

// A minimum or maximum size can leave both requests closer to the same preset.
// Each resize runs in a new process, so keep the last successful result per window.
struct ResizeHistory: Codable {
    enum Preset: CGFloat, Codable { case small = 0.5, large = 0.8 }

    private struct Entry: Codable {
        let identity: WindowIdentity
        let launchedAt: Date
        let area: CGRect
        let frame: CGRect
        let preset: Preset
    }

    private var entries: [Entry] = []

    func next(for identity: WindowIdentity?, launchedAt: Date?, frame: CGRect, in area: CGRect) -> Preset {
        if let last = entries.first(where: { $0.identity == identity }),
           last.launchedAt == launchedAt, last.area == area,
           nearlyEqual(last.frame.origin, frame.origin), nearlyEqual(last.frame.size, frame.size) {
            return last.preset == .small ? .large : .small
        }
        func distance(to preset: Preset) -> CGFloat {
            abs(frame.width / area.width - preset.rawValue) + abs(frame.height / area.height - preset.rawValue)
        }
        return distance(to: .large) <= distance(to: .small) ? .small : .large
    }

    mutating func remember(_ preset: Preset, for identity: WindowIdentity, launchedAt: Date,
                           frame: CGRect, in area: CGRect) {
        entries.removeAll { $0.identity == identity }
        entries.append(Entry(identity: identity, launchedAt: launchedAt, area: area, frame: frame, preset: preset))
        // Bound the cache without querying every window on each keystroke.
        if entries.count > 64 { entries.removeFirst(entries.count - 64) }
    }
}

func screenIndex(containing point: CGPoint, screens: [ScreenGeometry]) -> Int? {
    if let index = screens.firstIndex(where: { $0.frame.contains(point) }) { return index }

    // 屏幕之间有间隙或窗口中心落在桌面外时，取到矩形边缘距离最近的屏幕。
    return screens.indices.min { lhs, rhs in
        func squaredDistance(to rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            return dx * dx + dy * dy
        }
        return squaredDistance(to: screens[lhs].frame) < squaredDistance(to: screens[rhs].frame)
    }
}

// MARK: - Window tiling

indirect enum TileDivision {
    case window(Int)
    case split(columns: Bool, share: CGFloat, first: TileDivision, second: TileDivision)

    static func preferred(for group: [Int]) -> Self {
        func rows(_ top: Int, _ bottom: Int) -> Self {
            .split(columns: false, share: 0.5, first: .window(top), second: .window(bottom))
        }
        switch group.count {
        case 1: return .window(group[0])
        case 2: return .split(columns: true, share: 0.5, first: .window(group[0]), second: .window(group[1]))
        case 3: return .split(columns: true, share: 0.6, first: .window(group[0]), second: rows(group[1], group[2]))
        default: return .split(columns: true, share: 0.5, first: rows(group[0], group[2]), second: rows(group[1], group[3]))
        }
    }

    /// Enumerate splits with the first window in the top or left branch. Swapping
    /// the branches does not change the total size needed to fit their windows.
    static func alternatives(for group: [Int]) -> [Self] {
        guard group.count > 1 else { return [.window(group[0])] }
        var divisions: [Self] = []
        for mask in 1..<((1 << group.count) - 1) where mask & 1 != 0 {
            let first = group.indices.filter { mask & (1 << $0) != 0 }.map { group[$0] }
            let second = group.indices.filter { mask & (1 << $0) == 0 }.map { group[$0] }
            for left in alternatives(for: first) {
                for right in alternatives(for: second) {
                    divisions.append(.split(columns: true, share: 0.5, first: left, second: right))
                    divisions.append(.split(columns: false, share: 0.5, first: left, second: right))
                }
            }
        }
        return divisions
    }

    func minimumSize(_ limits: [CGSize]) -> CGSize {
        switch self {
        case .window(let index): return limits[index]
        case let .split(columns, _, first, second):
            let a = first.minimumSize(limits)
            let b = second.minimumSize(limits)
            if columns { return CGSize(width: a.width + b.width, height: max(a.height, b.height)) }
            return CGSize(width: max(a.width, b.width), height: a.height + b.height)
        }
    }

    func frames(in area: CGRect, limits: [CGSize]) -> [Int: CGRect] {
        switch self {
        case .window(let index): return [index: area]
        case let .split(columns, share, first, second):
            let a = first.minimumSize(limits)
            let b = second.minimumSize(limits)
            let length = columns ? area.width : area.height
            let divider = clamp((length * share).rounded(), columns ? a.width : a.height,
                                length - (columns ? b.width : b.height))
            let (head, tail) = area.divided(atDistance: divider, from: columns ? .minXEdge : .minYEdge)
            return first.frames(in: head, limits: limits).merging(second.frames(in: tail, limits: limits)) { frame, _ in frame }
        }
    }
}

func tileFrames(for group: [Int], in area: CGRect, limits: [CGSize],
                avoiding rejected: [Int: [CGRect]] = [:]) -> [CGRect]? {
    func usableFrames(_ division: TileDivision) -> [CGRect]? {
        let size = division.minimumSize(limits)
        guard size.width <= area.width, size.height <= area.height else { return nil }
        let frames = division.frames(in: area, limits: limits)
        guard !group.contains(where: { index in
            frames[index].map { rejected[index]?.contains($0) == true } ?? false
        }) else { return nil }
        return group.compactMap { frames[$0] }
    }
    if let preferred = usableFrames(TileDivision.preferred(for: group)) { return preferred }

    var best: [CGRect]?
    var bestShortestSide: CGFloat = 0
    for division in TileDivision.alternatives(for: group) {
        guard let ordered = usableFrames(division) else { continue }
        // Leave room for windows whose minimum dimensions are still unknown.
        let shortestSide = ordered.map { min($0.width, $0.height) }.min() ?? 0
        if shortestSide > bestShortestSide {
            best = ordered
            bestShortestSide = shortestSide
        }
    }
    return best
}

/// Some apps round the requested size up to a row or column boundary.
func correctedTileSize(_ actual: CGSize, target: CGSize) -> CGSize? {
    func correctedLength(_ actual: CGFloat, _ target: CGFloat) -> CGFloat {
        let excess = actual - target
        guard excess > 2 && excess <= 24 else { return target }
        return max(1, target - max(12, excess * 2))
    }
    let size = CGSize(width: correctedLength(actual.width, target.width),
                      height: correctedLength(actual.height, target.height))
    return size == target ? nil : size
}

enum TilePlacement {
    case placed(CGRect)
    case limited(CGSize)
    case rejected
}

/// Try the most windows first. Learn size limits from an application's response
/// before changing the window set, and keep the frontmost window in the layout.
func applyTileLayout<Window>(_ windows: [Window], in area: CGRect,
                             place: (Window, CGRect) -> TilePlacement,
                             restore: (Window) -> Bool) -> [(Window, CGRect)]? {
    guard !windows.isEmpty else { return nil }
    var groups: [[Int]] = []
    // Odd masks always include the frontmost window at index zero.
    for mask in stride(from: 1, to: 1 << windows.count, by: 2) where mask.nonzeroBitCount <= 4 {
        groups.append(windows.indices.filter { mask & (1 << $0) != 0 })
    }
    groups.sort {
        $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count > $1.count
    }
    var limits = windows.map { _ in CGSize(width: 1, height: 1) }
    var rejected: [Int: [CGRect]] = [:]
    var touched: Set<Int> = []
    func restoreRemoved(keeping: [Int]) -> Bool {
        var restored = true
        for index in windows.indices.reversed() where touched.contains(index) && !keeping.contains(index) {
            if restore(windows[index]) { touched.remove(index) } else { restored = false }
        }
        return restored
    }

    for group in groups {
        // Bound retries for apps whose constraints keep changing.
        for _ in 0...(2 * group.count) {
            guard let frames = tileFrames(for: group, in: area, limits: limits, avoiding: rejected) else { break }
            guard restoreRemoved(keeping: group) else {
                _ = restoreRemoved(keeping: [])
                return nil
            }
            var placed: [(Window, CGRect)] = []
            placement: for (index, target) in zip(group, frames) {
                touched.insert(index)
                switch place(windows[index], target) {
                case .placed(let actual):
                    placed.append((windows[index], actual))
                case .limited(let size):
                    limits[index] = CGSize(
                        width: size.width > target.width + 2 ? max(limits[index].width, size.width.rounded(.up)) : limits[index].width,
                        height: size.height > target.height + 2 ? max(limits[index].height, size.height.rounded(.up)) : limits[index].height
                    )
                    rejected[index, default: []].append(target)
                    break placement
                case .rejected:
                    rejected[index, default: []].append(target)
                    break placement
                }
            }
            if placed.count == group.count { return placed }
        }
    }
    _ = restoreRemoved(keeping: [])
    return nil
}

struct TileWindow {
    let element: AXUIElement
    let identity: WindowIdentity
    let launchedAt: Date
    let frame: CGRect
    let title: String?
}

struct TileRecord: Codable {
    let identity: WindowIdentity
    let launchedAt: Date
    let original: CGRect
    let tiled: CGRect

    func matches(launchedAt: Date, frame: CGRect) -> Bool {
        self.launchedAt == launchedAt && nearlyEqual(tiled.origin, frame.origin)
            && nearlyEqual(tiled.size, frame.size)
    }
}

struct TileSnapshot: Codable {
    let workArea: CGRect
    let windows: [TileRecord]

    static func load(from url: URL) throws -> [Self] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
}

func tileRestorationFrame(_ original: CGRect, previousArea: CGRect, area: CGRect) -> CGRect {
    guard previousArea != area else { return original }
    let width = min(original.width, area.width)
    let height = min(original.height, area.height)
    return CGRect(x: clamp(original.minX, area.minX, area.maxX - width),
                  y: clamp(original.minY, area.minY, area.maxY - height), width: width, height: height)
}

// Re-selecting an unchanged tile should still restore its pre-tiling frame.
func saveTileRecords(_ records: [TileRecord], in area: CGRect, snapshots: inout [TileSnapshot]) {
    var updated = records
    snapshots = snapshots.compactMap { snapshot in
        let remaining = snapshot.windows.filter { old in
            guard let index = updated.firstIndex(where: { $0.identity == old.identity }) else { return true }
            let new = updated[index]
            if old.matches(launchedAt: new.launchedAt, frame: new.original) {
                let original = tileRestorationFrame(old.original, previousArea: snapshot.workArea, area: area)
                updated[index] = TileRecord(identity: new.identity, launchedAt: new.launchedAt,
                                            original: original, tiled: new.tiled)
            }
            return false
        }
        return remaining.isEmpty ? nil : TileSnapshot(workArea: snapshot.workArea, windows: remaining)
    }
    snapshots.append(TileSnapshot(workArea: area, windows: updated))
}

enum TileRestoreResult {
    case unavailable
    case obsolete
    case skipped
    case restored
    case failed(retry: Bool)
}

/// Keep windows from other Spaces until that Space is visible again.
func restoreTileSnapshots(_ snapshots: inout [TileSnapshot], in area: CGRect,
                          allWindows: () -> Set<WindowIdentity>? = { nil },
                          restore: (TileRecord, CGRect) -> TileRestoreResult) -> (matched: Bool, failed: Bool) {
    var matched = false
    var failed = false
    lazy var openWindows = allWindows()
    snapshots = snapshots.compactMap { snapshot in
        let pending = snapshot.windows.filter { record in
            let target = tileRestorationFrame(record.original, previousArea: snapshot.workArea, area: area)
            switch restore(record, target) {
            case .unavailable:
                return openWindows?.contains(record.identity) ?? true
            case .obsolete, .skipped:
                return false
            case .restored:
                matched = true
                return false
            case .failed(let retry):
                matched = true
                failed = true
                return retry
            }
        }
        return pending.isEmpty ? nil : TileSnapshot(workArea: snapshot.workArea, windows: pending)
    }
    return (matched, failed)
}

struct OnscreenTileWindow {
    let identity: WindowIdentity
    let frame: CGRect

    var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    static func onDisplay(_ screen: Int, from windows: [Self], screens: [ScreenGeometry]) -> [Self] {
        windows.filter { screenIndex(containing: $0.center, screens: screens) == screen }
    }

    static func list() -> [Self] {
        let onscreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                  kCGNullWindowID) as? [[String: Any]] ?? []
        return onscreen.compactMap { info in
            guard info[kCGWindowLayer as String] as? Int == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let number = info[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            return Self(identity: WindowIdentity(pid: pid, number: number), frame: frame)
        }
    }
}

func tilingScreenIndex(focused: WindowIdentity?, onscreen: [OnscreenTileWindow],
                       pointer: CGPoint, screens: [ScreenGeometry]) -> Int? {
    let point = onscreen.first { $0.identity == focused }?.center ?? pointer
    return screenIndex(containing: point, screens: screens)
}

// Resolve the display at key-down without starting AppKit in both processes.
func shortcutTilingDisplay() -> CGDirectDisplayID? {
    let center = focusedTileWindow().flatMap { focused in
        OnscreenTileWindow.list().first { $0.identity == focused.identity }?.center
    }
    guard let point = center ?? CGEvent(source: nil)?.location else { return nil }
    var display: CGDirectDisplayID = 0
    var count: UInt32 = 0
    if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 { return display }
    // A straddling window's center can fall in a gap between displays.
    let screens = NSScreen.screens
    guard let index = screenIndex(containing: point, screens: screenGeometries(screens)) else { return nil }
    return displayID(screens[index])
}

func currentTilingScreen(focused: WindowIdentity?, onscreen: [OnscreenTileWindow],
                         appKitScreens: [NSScreen], screens: [ScreenGeometry]) -> Int? {
    guard let primary = appKitScreens.first else { return nil }
    let cursor = NSEvent.mouseLocation
    let pointer = CGPoint(x: cursor.x, y: primary.frame.maxY - cursor.y)
    return tilingScreenIndex(focused: focused, onscreen: onscreen, pointer: pointer, screens: screens)
}

func showTilingNotice(_ message: String, on display: CGDirectDisplayID?, cache: URL) {
    let screens = NSScreen.screens
    guard let screen = screens.first(where: { displayID($0) == display })
            ?? screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? screens.first,
          let id = displayID(screen),
          let lock = try? acquireOperationLock(at: cache.appendingPathComponent("window-busy-\(id).lock").path) else { return }
    NSApplication.shared.setActivationPolicy(.accessory)
    let label = NSTextField(labelWithString: message)
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.sizeToFit()
    label.setFrameOrigin(NSPoint(x: 16, y: 10))
    let view = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 32, height: label.frame.height + 20))
    view.material = .hudWindow
    view.state = .active
    view.wantsLayer = true
    view.layer?.cornerRadius = 10
    view.layer?.masksToBounds = true
    view.addSubview(label)

    let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
    panel.contentView = view
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = true
    panel.level = .statusBar
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
    panel.ignoresMouseEvents = true
    panel.hidesOnDeactivate = false
    panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.midX - view.frame.width / 2,
                                 y: screen.visibleFrame.minY + 72))
    panel.orderFrontRegardless()
    let duration = message.count > 12 ? 2.0 : 0.9
    if NSApp.isRunning {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            panel.orderOut(nil)
            close(lock)
        }
    } else {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        panel.orderOut(nil)
        close(lock)
    }
}

func focusedTileWindow() -> (element: AXUIElement, identity: WindowIdentity)? {
    guard let element = focusedWindow(allowUnfocused: false), let identity = WindowIdentity.capture(element) else {
        return nil
    }
    return (element, identity)
}

func obscuredTileWindows(_ tiles: Set<WindowIdentity>, in order: [OnscreenTileWindow]) -> [WindowIdentity] {
    var covering: [CGRect] = []
    var obscured: [WindowIdentity] = []
    for window in order {
        if !tiles.contains(window.identity) {
            covering.append(window.frame)
        } else if covering.contains(where: { cover in
            let overlap = cover.intersection(window.frame)
            return !overlap.isNull && overlap.width > 2 && overlap.height > 2
        }) {
            obscured.append(window.identity)
        }
    }
    return obscured
}

/// In automatic mode preserve focus. For explicit selection bring the first pick to the front.
func revealTiles(_ placed: [(TileWindow, CGRect)], focused: WindowIdentity?, selected: Bool) {
    if selected, let first = placed.first?.0 {
        for (window, _) in placed.reversed() {
            AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        }
        NSRunningApplication(processIdentifier: first.identity.pid)?.activate(options: [])
        return
    }
    guard let focused else { return }
    let windows = Dictionary(uniqueKeysWithValues: placed.map { ($0.0.identity, $0.0.element) })
    let obstructed = obscuredTileWindows(Set(windows.keys), in: OnscreenTileWindow.list())
    guard !obstructed.isEmpty, let original = windows[focused], focusedTileWindow()?.identity == focused else { return }
    for identity in obstructed.reversed() {
        guard let window = windows[identity] else { continue }
        let result = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        if result != .success { dbg("raising tile \(identity.number) failed: \(result.rawValue)") }
    }
    if let identity = focusedTileWindow()?.identity, identity != focused, obstructed.contains(identity) {
        NSRunningApplication(processIdentifier: focused.pid)?.activate(options: [])
        AXUIElementPerformAction(original, kAXRaiseAction as CFString)
    }
    let stillObstructed = obscuredTileWindows(Set(windows.keys), in: OnscreenTileWindow.list())
    if !stillObstructed.isEmpty {
        writeStderr("capslock-pro window: 平铺后仍有 \(stillObstructed.count) 个窗口被遮挡")
    }
}

/// Use WindowServer's front-to-back order and look up only the matching AX windows.
struct TileWindowList {
    let order: [WindowIdentity]
    let focused: (element: AXUIElement, identity: WindowIdentity)?
    private var applications: [pid_t: [WindowIdentity: AXUIElement]] = [:]

    init(onscreen: [OnscreenTileWindow], focused: (element: AXUIElement, identity: WindowIdentity)?) {
        self.focused = focused
        order = onscreen.map(\.identity)
    }

    mutating func window(_ identity: WindowIdentity, on screen: Int, screens: [ScreenGeometry],
                         includeTitle: Bool = false) -> TileWindow? {
        guard order.contains(identity),
              let app = NSRunningApplication(processIdentifier: identity.pid),
              !app.isHidden, let launchedAt = app.launchDate else { return nil }

        let element: AXUIElement
        if let focused, identity == focused.identity {
            element = focused.element
        } else {
            if applications[identity.pid] == nil {
                let application = AXUIElementCreateApplication(identity.pid)
                AXUIElementSetMessagingTimeout(application, 0.15)
                let values = copyAttribute(application, kAXWindowsAttribute as String) as? [AnyObject] ?? []
                var windows: [WindowIdentity: AXUIElement] = [:]
                for value in values {
                    guard let window = elementValue(value),
                          let windowID = WindowIdentity.capture(window) else { continue }
                    windows[windowID] = window
                }
                applications[identity.pid] = windows
            }
            guard let window = applications[identity.pid]?[identity] else { return nil }
            element = window
        }

        AXUIElementSetMessagingTimeout(element, 0.15)
        var names = [kAXSubroleAttribute, kAXMinimizedAttribute, "AXFullScreen",
                     kAXPositionAttribute, kAXSizeAttribute] as [String]
        if includeTitle { names.append(kAXTitleAttribute) }
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == names.count,
              stringValue(values[0]) == kAXStandardWindowSubrole,
              boolValue(values[1]) != true, boolValue(values[2]) != true,
              let origin = pointValue(values[3]), let size = sizeValue(values[4]),
              size.width > 0, size.height > 0 else { return nil }
        let frame = CGRect(origin: origin, size: size)
        guard screenIndex(containing: CGPoint(x: frame.midX, y: frame.midY), screens: screens) == screen,
              isAttributeSettable(element, kAXPositionAttribute as String),
              isAttributeSettable(element, kAXSizeAttribute as String) else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.3)
        return TileWindow(element: element, identity: identity, launchedAt: launchedAt, frame: frame,
                          title: includeTitle ? stringValue(values[5]) : nil)
    }
}

// MARK: - Window picker

struct TileChoice {
    let app: String
    let title: String
    let icon: NSImage?

    init(_ window: TileWindow) {
        let owner = NSRunningApplication(processIdentifier: window.identity.pid)
        app = owner?.localizedName ?? "应用"
        icon = owner?.icon
        let name = window.title ?? ""
        title = name.isEmpty ? "未命名窗口 #\(window.identity.number)" : name
    }
}

final class TileSelection: ObservableObject {
    @Published private(set) var indices: [Int] = []
    @Published var cursor = 0
    let count: Int

    init(count: Int) { self.count = count }

    func toggle(_ index: Int) {
        guard (0..<count).contains(index) else { return }
        cursor = index
        if let position = indices.firstIndex(of: index) {
            indices.remove(at: position)
        } else if indices.count < 4 {
            indices.append(index)
        }
    }
}

struct TilePickerView: View {
    let choices: [TileChoice]
    @ObservedObject var selection: TileSelection

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("选择平铺窗口").font(.headline)
                Spacer()
                Text("已选 \(selection.indices.count) / 4").foregroundColor(.secondary)
            }.padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices.indices, id: \.self) { index in
                            row(index).id(index)
                        }
                    }.padding(.horizontal, 8)
                }
                .onChange(of: selection.cursor) { _, index in proxy.scrollTo(index) }
            }
            Divider()
            HStack {
                Text("数字键或点击选择，按选择顺序平铺").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("取消") { NSApp.stopModal(withCode: .cancel) }
                Button("平铺") { NSApp.stopModal(withCode: .OK) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.indices.isEmpty)
            }.padding(16)
        }
    }

    func row(_ index: Int) -> some View {
        let choice = choices[index]
        let position = selection.indices.firstIndex(of: index)
        return Button { selection.toggle(index) } label: {
            HStack(spacing: 10) {
                Text(index < 9 ? "\(index + 1)" : "").monospacedDigit().foregroundColor(.secondary)
                    .frame(width: 16)
                if let icon = choice.icon { Image(nsImage: icon).resizable().frame(width: 32, height: 32) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: choice.title).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: choice.app).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: position.map { "\($0 + 1).circle.fill" } ?? "circle")
                    .font(.title2).foregroundColor(position == nil ? .secondary : .accentColor)
            }
            .padding(.horizontal, 10).frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selection.cursor == index ? Color.accentColor.opacity(0.12) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(position == nil && selection.indices.count == 4)
        .help(choice.title)
    }
}

// Keep the frontmost app active while the panel handles keyboard input.
final class TilePickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        if NSApp.modalWindow === self { NSApp.stopModal(withCode: .cancel) }
    }

    static let shared: TilePickerPanel = {
        let size = NSSize(width: 500, height: 160)
        let panel = TilePickerPanel(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.contentView = NSHostingView(rootView: TilePickerView(choices: [], selection: TileSelection(count: 0)).ignoresSafeArea())
        return panel
    }()
}

func pickTiles(_ choices: [TileChoice], on screen: NSScreen) -> [Int]? {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let selection = TileSelection(count: choices.count)
    let area = screen.visibleFrame
    let size = NSSize(width: min(500, area.width), height: min(110 + 50 * CGFloat(min(9, choices.count)), area.height))
    let panel = TilePickerPanel.shared
    panel.setContentSize(size)
    panel.contentView = NSHostingView(rootView: TilePickerView(choices: choices, selection: selection).ignoresSafeArea())
    panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        switch event.keyCode {
        case 53: app.stopModal(withCode: .cancel)
        case 36, 76:
            if !selection.indices.isEmpty { app.stopModal(withCode: .OK) }
        case 125: selection.cursor = min(selection.cursor + 1, choices.count - 1)
        case 126: selection.cursor = max(selection.cursor - 1, 0)
        case 49:
            if !event.isARepeat { selection.toggle(selection.cursor) }
        default:
            guard let digit = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(digit) else { return event }
            if !event.isARepeat { selection.toggle(digit - 1) }
        }
        return nil
    }
    defer {
        if let monitor { NSEvent.removeMonitor(monitor) }
        panel.orderOut(nil)
        panel.contentView = nil  // Release titles and icons until the next request.
    }
    panel.makeKeyAndOrderFront(nil)
    guard app.runModal(for: panel) == .OK, !selection.indices.isEmpty else { return nil }
    return selection.indices
}

// MARK: - Apply and restore tiling

func setTileFrame(_ window: AXUIElement, to target: CGRect, fit: Bool = false,
                  limitedBy: (CGSize) -> Void = { _ in }) -> CGRect? {
    guard let current = windowFrame(window) else { return nil }
    if nearlyEqual(current.origin, target.origin), nearlyEqual(current.size, target.size) { return current }

    func acceptsSize(_ size: CGSize) -> Bool {
        if fit { return size.width <= target.width + 2 && size.height <= target.height + 2 }
        return nearlyEqual(size, target.size)
    }

    // Give the app room to resize before placing the window at the final origin.
    let resizeOrigin = CGPoint(x: min(current.minX, target.minX), y: min(current.minY, target.minY))
    if !nearlyEqual(target.size, current.size) {
        if !nearlyEqual(resizeOrigin, current.origin) {
            setPoint(window, kAXPositionAttribute as String, resizeOrigin)
            _ = waitForPosition(window, expected: resizeOrigin)
        }
        setSize(window, kAXSizeAttribute as String, target.size)
        guard var size = waitForSize(window, previous: current.size, expected: target.size) else { return nil }
        if fit, !acceptsSize(size), let correction = correctedTileSize(size, target: target.size) {
            setSize(window, kAXSizeAttribute as String, correction)
            guard let corrected = waitForSize(window, previous: size, expected: correction) else { return nil }
            size = corrected
        }
        guard acceptsSize(size) else {
            limitedBy(size)
            dbg("tiling rejected size: requested \(target.size), got \(size)")
            return nil
        }
        // A resize often leaves the window exactly where it needs to be.
        if let origin = pointValue(copyAttribute(window, kAXPositionAttribute as String)),
           nearlyEqual(origin, target.origin) {
            let actual = CGRect(origin: origin, size: size)
            if !fit || target.insetBy(dx: -2, dy: -2).contains(actual) { return actual }
        }
    }
    setPoint(window, kAXPositionAttribute as String, target.origin)
    _ = waitForPosition(window, expected: target.origin, requireExpected: !fit)
    guard let actual = windowFrame(window) else { return nil }
    if fit && target.insetBy(dx: -2, dy: -2).contains(actual) { return actual }
    if !fit && nearlyEqual(actual.origin, target.origin) && acceptsSize(actual.size) { return actual }
    if fit && !acceptsSize(actual.size) { limitedBy(actual.size) }
    dbg("tiling rejected frame: requested \(target), got \(actual)")
    return nil
}

// Earlier AX writes can finish while other windows are being placed. Snapshot
// the final frames and reject the layout if a window no longer fits its slot.
func verifiedTileFrames<Window>(_ slots: [(Window, CGRect)],
                                read: (Window) -> CGRect?) -> [(Window, CGRect)]? {
    var frames: [(Window, CGRect)] = []
    for (window, slot) in slots {
        guard let actual = read(window), slot.insetBy(dx: -2, dy: -2).contains(actual) else { return nil }
        frames.append((window, actual))
    }
    return frames
}

func restoreTilingIfNeeded(_ snapshots: inout [TileSnapshot], windows: inout TileWindowList,
                           screen: Int, screens: [ScreenGeometry], state: URL) throws -> Bool {
    guard !snapshots.isEmpty else { return false }
    let previousCount = snapshots.reduce(0) { $0 + $1.windows.count }
    let area = screens[screen].visibleFrame
    let restoration = restoreTileSnapshots(&snapshots, in: area, allWindows: WindowIdentity.allWindows) { record, target in
        guard let candidate = windows.window(record.identity, on: screen, screens: screens) else {
            guard let app = NSRunningApplication(processIdentifier: record.identity.pid) else { return .obsolete }
            if let launchedAt = app.launchDate, record.launchedAt != launchedAt { return .obsolete }
            return .unavailable
        }
        guard record.launchedAt == candidate.launchedAt else { return .obsolete }
        guard record.matches(launchedAt: candidate.launchedAt, frame: candidate.frame) else { return .skipped }
        if setTileFrame(candidate.element, to: target) != nil { return .restored }
        writeStderr("capslock-pro window: 无法恢复窗口 \(record.identity.number) 的原始位置和尺寸")
        return .failed(retry: setTileFrame(candidate.element, to: record.tiled) != nil)
    }
    // Drop stale frames even when nothing was restored, then let this press open the picker.
    if snapshots.reduce(0, { $0 + $1.windows.count }) != previousCount {
        if snapshots.isEmpty {
            try FileManager.default.removeItem(at: state)
        } else {
            try JSONEncoder().encode(snapshots).write(to: state, options: .atomic)
        }
    }
    if restoration.failed { throw TilingError.restoreFailed }
    return restoration.matched
}

enum TilingError: Error { case noWindows, restoreFailed }

func runTiling(windows: TileWindowList, screen: Int, appKitScreens: [NSScreen],
               state: URL, select: Bool) throws -> Bool {
    var windows = windows
    let focused = windows.focused?.identity
    let screens = screenGeometries(appKitScreens)
    var area = screens[screen].visibleFrame
    var snapshots = try TileSnapshot.load(from: state)
    if try restoreTilingIfNeeded(&snapshots, windows: &windows, screen: screen,
                                screens: screens, state: state) { return true }

    var candidates: [TileWindow] = []
    let ordered = [focused].compactMap { $0 } + windows.order.filter { $0 != focused }
    for id in ordered {
        if let candidate = windows.window(id, on: screen, screens: screens, includeTitle: select) {
            candidates.append(candidate)
        }
        if !select && candidates.count == 5 { break }
    }
    guard !candidates.isEmpty else { throw TilingError.noWindows }
    if select {
        let target = appKitScreens[screen]
        guard let display = displayID(target) else { return false }
        guard let indices = pickTiles(candidates.map(TileChoice.init), on: target) else { return true }

        // The user can close a window, change Spaces or disconnect a display while choosing.
        let current = NSScreen.screens
        guard let index = current.firstIndex(where: { displayID($0) == display }) else { return false }
        let geometry = screenGeometries(current)
        area = geometry[index].visibleFrame
        var fresh = TileWindowList(onscreen: OnscreenTileWindow.list(), focused: nil)
        var selected: [TileWindow] = []
        for choice in indices {
            let original = candidates[choice]
            guard let window = fresh.window(original.identity, on: index, screens: geometry),
                  window.launchedAt == original.launchedAt else { return false }
            selected.append(window)
        }
        candidates = selected
    }

    func restore(_ candidate: TileWindow) -> Bool {
        guard setTileFrame(candidate.element, to: candidate.frame) != nil else {
            writeStderr("capslock-pro window: 无法回滚窗口 \(candidate.identity.number) 的尺寸或位置")
            return false
        }
        return true
    }

    guard let slots = applyTileLayout(candidates, in: area, place: { candidate, target in
        var minimum: CGSize?
        if setTileFrame(candidate.element, to: target, fit: true, limitedBy: { minimum = $0 }) != nil {
            return .placed(target)
        }
        if let minimum {
            writeStderr("capslock-pro window: 窗口 \(candidate.identity.number) 在分区 \(target) 实际尺寸 \(minimum)，尝试调整布局")
            return .limited(minimum)
        }
        writeStderr("capslock-pro window: 窗口 \(candidate.identity.number) 无法移到分区 \(target)")
        return .rejected
    }, restore: restore) else { return false }

    guard let placed = verifiedTileFrames(slots, read: { windowFrame($0.element) }) else {
        for (candidate, _) in slots.reversed() { _ = restore(candidate) }
        return false
    }
    let records = placed.map { candidate, actual in
        TileRecord(identity: candidate.identity, launchedAt: candidate.launchedAt,
                   original: candidate.frame, tiled: actual)
    }
    do {
        saveTileRecords(records, in: area, snapshots: &snapshots)
        try JSONEncoder().encode(snapshots).write(to: state, options: .atomic)
    } catch {
        for (candidate, _) in placed.reversed() { _ = restore(candidate) }
        throw error
    }
    revealTiles(placed, focused: focused, selected: select)
    return true
}

func performTiling(select: Bool, expectedDisplay: CGDirectDisplayID?) -> Int32 {
    let operationLock: Int32
    do {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        guard let lock = try acquireOperationLock(at: cacheDirectory.appendingPathComponent("window.lock").path) else {
            showTilingNotice("窗口操作进行中", on: expectedDisplay, cache: cacheDirectory)
            return 0
        }
        operationLock = lock
    } catch {
        writeStderr("capslock-pro window: 无法锁定窗口操作：\(error)")
        return 1
    }
    var notice: (String, CGDirectDisplayID)?
    defer {
        close(operationLock)
        if let (message, display) = notice { showTilingNotice(message, on: display, cache: cacheDirectory) }
    }
    let appKitScreens = NSScreen.screens
    let screens = screenGeometries(appKitScreens)
    let focused = select && expectedDisplay != nil ? nil : focusedTileWindow()
    let onscreen = OnscreenTileWindow.list()
    let currentIndex: Int?
    if let expectedDisplay {
        // 后台进程沿用按键时选定的显示器，鼠标移动或焦点变化都不会使目标换屏。
        currentIndex = appKitScreens.firstIndex { displayID($0) == expectedDisplay }
    } else {
        currentIndex = currentTilingScreen(focused: focused?.identity, onscreen: onscreen,
                                           appKitScreens: appKitScreens, screens: screens)
    }
    guard let currentIndex, let display = displayID(appKitScreens[currentIndex]) else {
        writeStderr("capslock-pro window: 找不到用于窗口平铺的显示器")
        return 1
    }
    let state = cacheDirectory.appendingPathComponent("window-tiling-\(display).json")
    let visible = OnscreenTileWindow.onDisplay(currentIndex, from: onscreen, screens: screens)
    let windows = TileWindowList(onscreen: visible, focused: focused)
    do {
        if try runTiling(windows: windows, screen: currentIndex, appKitScreens: appKitScreens,
                         state: state, select: select) { return 0 }
        writeStderr("capslock-pro window: 当前显示器无法完成窗口平铺或恢复")
    } catch let error as TilingError {
        let message = error == .noWindows ? "当前屏幕没有可平铺的窗口，请退出全屏或切换桌面" : "部分窗口未能恢复原来的大小或位置"
        if select { notice = (message, display) }
        if error == .noWindows && select { return 0 }
        writeStderr("capslock-pro window: \(message)")
        return 1
    } catch {
        writeStderr("capslock-pro window: 无法保存或读取平铺状态：\(error)")
    }
    NSSound.beep()
    return 1
}

// MARK: - Resident window picker

// The only request is "toggle the picker". No window titles, IDs or coordinates
// cross the port. Resolve the current Space and display each time.
let pickerPortName = "local.capslock-pro.native.picker.\(getuid())" as CFString
let pickerGate = DispatchSemaphore(value: 1)

func notifyPicker(_ name: CFString) -> Bool {
    guard let port = CFMessagePortCreateRemote(nil, name) else { return false }
    return CFMessagePortSendRequest(port, 1, nil, 0.05, 0, nil, nil) == kCFMessagePortSuccess
}

func schedulePicker(_ action: @escaping () -> Void) {
    // Discard repeated presses during a modal session or layout, never queue a restore.
    guard pickerGate.wait(timeout: .now()) == .success else { return }
    CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
        defer { pickerGate.signal() }
        autoreleasepool(invoking: action)
    }
    CFRunLoopWakeUp(CFRunLoopGetMain())
}

func startPickerAgent(initialDisplay: CGDirectDisplayID) {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let port = CFMessagePortCreateLocal(nil, pickerPortName, { _, message, _, _ in
        if message == 1 {
            schedulePicker { _ = performTiling(select: true, expectedDisplay: nil) }
        }
        return nil
    }, nil, nil) else {
        if !notifyPicker(pickerPortName) {
            _ = performTiling(select: true, expectedDisplay: initialDisplay)
        }
        return
    }
    let queue = DispatchQueue(label: "local.capslock-pro.requests", qos: .userInteractive)
    CFMessagePortSetDispatchQueue(port, queue)
    defer { CFMessagePortInvalidate(port) }

    // Stop serving the old image after an upgrade. The next shortcut can start the new one.
    let fd = open(executableURL.path, O_EVTONLY)
    var watcher: DispatchSourceFileSystemObject?
    if fd >= 0 {
        watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.rename, .delete, .revoke], queue: .main)
        watcher?.setEventHandler { app.terminate(nil) }
        watcher?.setCancelHandler { close(fd) }
        watcher?.resume()
    }
    defer { watcher?.cancel() }

    // Realize the SwiftUI hierarchy without ordering a window on screen.
    _ = TilePickerPanel.shared.contentView?.fittingSize
    schedulePicker { _ = performTiling(select: true, expectedDisplay: initialDisplay) }
    app.run()
}

// MARK: - Arguments

enum Destination {
    case next
    case previous
    case index(Int)
}

enum WindowCommand {
    case move(Destination)
    case toggleFullScreen
    case toggleWindowSize
    case tile(select: Bool)
}

func runWindowCommand(_ args: [String]) {
    let usage = "Usage: capslock-pro window [--background] [next|prev|1..9|fullscreen|resize|tile|tile-select]"
    var arguments = args
    let background = arguments.first == "--background"
    if background { arguments.removeFirst() }

    var expectedWindow: WindowIdentity?
    var expectedDisplay: CGDirectDisplayID?
    if !background && arguments.first == "--window" {
        guard arguments.count >= 3, let pid = pid_t(arguments[1]), pid > 0,
              let number = CGWindowID(arguments[2]), number != 0 else { writeStderr(usage); exit(2) }
        expectedWindow = WindowIdentity(pid: pid, number: number)
        arguments.removeFirst(3)
    } else if !background && arguments.first == "--display" {
        guard arguments.count == 3, let display = CGDirectDisplayID(arguments[1]), display != 0,
              ["tile", "tile-select"].contains(arguments[2]) else { writeStderr(usage); exit(2) }
        expectedDisplay = display
        arguments.removeFirst(2)
    }

    if arguments.first == "-h" || arguments.first == "--help" {
        print(usage)
        exit(0)
    }

    guard arguments.count <= 1 else {
        writeStderr(usage)
        exit(2)
    }

    let command: WindowCommand
    switch arguments.first ?? "next" {
    case "next":
        command = .move(.next)
    case "prev":
        command = .move(.previous)
    case "fullscreen":
        command = .toggleFullScreen
    case "resize":
        command = .toggleWindowSize
    case "tile", "tile-select":
        command = .tile(select: arguments.first == "tile-select")
    case let value:
        guard let index = Int(value), (1...9).contains(index) else {
            writeStderr(usage)
            exit(2)
        }
        command = .move(.index(index - 1))
    }

    // MARK: - Main

    if background && arguments == ["tile-select"] && notifyPicker(pickerPortName) { exit(0) }

    let trustOptions = [
        kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
    ] as CFDictionary
    guard AXIsProcessTrustedWithOptions(trustOptions) else {
        writeStderr("capslock-pro window: 缺少辅助功能权限")
        exit(1)
    }

    if case .tile = command {
        // Bound the initial focus query as well as AX calls on newly returned elements.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
    }

    if background {
        let targetArguments: [String]
        if case .tile = command {
            guard let display = shortcutTilingDisplay() else {
                writeStderr("capslock-pro window: 无法识别快捷键触发时的显示器")
                exit(1)
            }
            targetArguments = ["--display", String(display)]
        } else {
            guard let focused = focusedWindow(), let identity = WindowIdentity.capture(focused) else {
                writeStderr("capslock-pro window: 无法识别快捷键触发时的窗口")
                exit(1)
            }
            targetArguments = ["--window", String(identity.pid), String(identity.number)]
        }
        do {
            try launchInBackground(
                arguments: ["window"] + targetArguments + arguments,
                logPath: windowLogPath()
            )
            exit(0)
        } catch {
            writeStderr("capslock-pro window: 无法启动后台操作：\(error)")
            exit(1)
        }
    }

    if case .tile(let select) = command {
        if select, let expectedDisplay {
            startPickerAgent(initialDisplay: expectedDisplay)
            exit(0)
        }
        exit(performTiling(select: select, expectedDisplay: expectedDisplay))
    }

    let operationLock: Int32
    do {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        guard let descriptor = try acquireOperationLock(at: cacheDirectory.appendingPathComponent("window.lock").path) else {
            dbg("another window operation is still running; ignoring request")
            exit(0)
        }
        operationLock = descriptor
    } catch {
        writeStderr("capslock-pro window: 无法锁定窗口操作：\(error)")
        exit(1)
    }

    defer { close(operationLock) }

    // 整次操作绑定同一个 AX 窗口，动画期间焦点变化不能改变操作对象。
    guard let window = targetWindow(expected: expectedWindow, focused: focusedWindow(allowUnfocused: expectedWindow == nil),
                                    identify: WindowIdentity.capture) else {
        if expectedWindow != nil {
            dbg("target closed or focus changed before background worker started; ignoring request")
            exit(0)
        }
        writeStderr("capslock-pro window: 无法获取当前窗口")
        NSSound.beep()
        exit(1)
    }
    var focusedPID: pid_t = 0
    AXUIElementGetPid(window, &focusedPID)
    let windowTitle = stringValue(copyAttribute(window, kAXTitleAttribute as String)) ?? ""
    let windowRole = stringValue(copyAttribute(window, kAXRoleAttribute as String)) ?? ""
    dbg("got focused window pid=\(focusedPID) role=\(windowRole) title=\(windowTitle)")

    if case .toggleFullScreen = command {
        guard let isFullScreen = boolValue(copyAttribute(window, "AXFullScreen")),
              isAttributeSettable(window, "AXFullScreen") else {
            writeStderr("capslock-pro window: 当前窗口不支持原生全屏")
            NSSound.beep()
            exit(1)
        }

        let targetState = !isFullScreen
        dbg("setting full screen to \(targetState)")
        guard setBoolean(window, "AXFullScreen", targetState) == .success,
              waitForBoolean(window, "AXFullScreen", expected: targetState, timeoutMs: 2_500) else {
            writeStderr("capslock-pro window: 无法切换全屏状态")
            NSSound.beep()
            exit(1)
        }
        // 属性先更新，Space 动画随后结束；期间继续持锁。
        usleep(650_000)
        exit(0)
    }

    let screens = screenGeometries(NSScreen.screens)
    guard !screens.isEmpty else { exit(0) }
    dbg("screens=\(screens.map(\.visibleFrame))")

    // 先在原始状态下确定当前和目标显示器。目标无效或未变化时，不触碰全屏状态。
    guard let initialPosition = pointValue(copyAttribute(window, kAXPositionAttribute as String)),
          let initialSize = sizeValue(copyAttribute(window, kAXSizeAttribute as String)),
          initialSize.width > 0, initialSize.height > 0 else {
        writeStderr("capslock-pro window: 无法读取当前窗口的位置或尺寸")
        exit(1)
    }
    let initialCenter = CGPoint(
        x: initialPosition.x + initialSize.width / 2,
        y: initialPosition.y + initialSize.height / 2
    )
    guard let currentIndex = screenIndex(containing: initialCenter, screens: screens) else { exit(0) }
    let initialFrame = CGRect(origin: initialPosition, size: initialSize)

    if case .toggleWindowSize = command {
        let target = screens[currentIndex].visibleFrame
        let historyURL = cacheDirectory.appendingPathComponent("window-resize.json")
        var history = (try? JSONDecoder().decode(ResizeHistory.self, from: Data(contentsOf: historyURL))) ?? ResizeHistory()
        let identity = expectedWindow ?? WindowIdentity.capture(window)
        let launchedAt = identity.flatMap { NSRunningApplication(processIdentifier: $0.pid)?.launchDate }
        let preset = history.next(for: identity, launchedAt: launchedAt, frame: initialFrame, in: target)
        let targetRatio = preset.rawValue

        let wasFullScreen = boolValue(copyAttribute(window, "AXFullScreen")) == true
        let rollbackFrame = prepareWindowFrame(window, initial: initialFrame, fullScreen: wasFullScreen)

        guard isAttributeSettable(window, kAXSizeAttribute as String),
              isAttributeSettable(window, kAXPositionAttribute as String) else {
            failMove(
                "capslock-pro window: 当前窗口不允许调整大小或位置",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }

        let desiredSize = CGSize(
            width: max(1, (target.width * targetRatio).rounded()),
            height: max(1, (target.height * targetRatio).rounded())
        )
        let desiredOrigin = mappedOrigin(
            in: target,
            size: desiredSize,
            xRatio: 0.5,
            yRatio: 0.5
        )
        dbg(
            "resizing on display \(currentIndex + 1) ratio=\(targetRatio) "
                + "desiredOrigin=\(desiredOrigin) desiredSize=\(desiredSize)"
        )

        // 先移动到目标中心附近，再调整尺寸，最后按应用实际接受的尺寸精确居中。
        _ = setPoint(window, kAXPositionAttribute as String, desiredOrigin)
        guard setSize(window, kAXSizeAttribute as String, desiredSize) == .success else {
            failMove(
                "capslock-pro window: 当前窗口拒绝调整大小",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }
        let actualSize = waitForSize(window, previous: rollbackFrame.size, expected: desiredSize) ?? desiredSize
        let centeredOrigin = mappedOrigin(
            in: target,
            size: actualSize,
            xRatio: 0.5,
            yRatio: 0.5
        )
        guard setPoint(window, kAXPositionAttribute as String, centeredOrigin) == .success,
              waitForPosition(window, expected: centeredOrigin, requireExpected: true) != nil else {
            failMove(
                "capslock-pro window: 无法将窗口居中",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }
        if let identity, let launchedAt, let actual = windowFrame(window) {
            history.remember(preset, for: identity, launchedAt: launchedAt, frame: actual, in: target)
            do { try JSONEncoder().encode(history).write(to: historyURL, options: .atomic) }
            catch { writeStderr("capslock-pro window: 无法保存窗口尺寸记录：\(error)") }
        }
        dbg("resized successfully to \(actualSize)")
        exit(0)
    }

    guard case let .move(destination) = command else { exit(0) }
    guard screens.count >= 2 else {
        dbg("less than two screens")
        exit(0)
    }

    let targetIndex: Int
    switch destination {
    case .next:
        targetIndex = (currentIndex + 1) % screens.count
    case .previous:
        targetIndex = (currentIndex - 1 + screens.count) % screens.count
    case .index(let index):
        guard screens.indices.contains(index) else {
            writeStderr("capslock-pro window: 显示器 \(index + 1) 不存在（当前共 \(screens.count) 个）")
            exit(2)
        }
        targetIndex = index
    }
    guard targetIndex != currentIndex else { exit(0) }

    // 原生全屏会拦截位置/尺寸写入：先退出，移动完成后在目标显示器恢复全屏。
    let wasFullScreen = boolValue(copyAttribute(window, "AXFullScreen")) == true
    let wasMaximized = !wasFullScreen && fillsVisibleFrame(initialFrame, in: screens[currentIndex].visibleFrame)
    let rollbackFrame = prepareWindowFrame(window, initial: initialFrame, fullScreen: wasFullScreen)
    let originalPosition = rollbackFrame.origin
    let originalSize = rollbackFrame.size

    let source = screens[currentIndex].visibleFrame
    let target = screens[targetIndex].visibleFrame
    let xRatio = relativeOrigin(
        originalPosition.x,
        length: originalSize.width,
        in: source.minX...source.maxX
    )
    let yRatio = relativeOrigin(
        originalPosition.y,
        length: originalSize.height,
        in: source.minY...source.maxY
    )
    let desiredSize = movedSize(originalSize, maximized: wasMaximized, in: target)

    dbg(
        "window pos=\(originalPosition) size=\(originalSize) "
            + "screen=\(currentIndex + 1)->\(targetIndex + 1) ratio=(\(xRatio), \(yRatio)) "
            + "desiredSize=\(desiredSize)"
    )

    guard isAttributeSettable(window, kAXPositionAttribute as String) else {
        failMove(
            "capslock-pro window: 当前窗口不允许移动",
            window: window,
            restoreFrame: rollbackFrame,
            restoreFullScreen: wasFullScreen
        )
    }

    // 先把窗口交给目标屏幕管理。若先在小屏上放大，macOS/应用会把尺寸限制在原屏幕内。
    let transferOrigin = mappedOrigin(
        in: target,
        size: originalSize,
        xRatio: xRatio,
        yRatio: yRatio
    )
    setPoint(window, kAXPositionAttribute as String, transferOrigin)
    let transferredPosition = waitForPosition(window, expected: transferOrigin) ?? transferOrigin
    dbg("transfer position \(transferOrigin) -> \(transferredPosition)")

    var actualSize = sizeValue(copyAttribute(window, kAXSizeAttribute as String)) ?? originalSize
    if !nearlyEqual(actualSize, desiredSize) {
        if setSize(window, kAXSizeAttribute as String, desiredSize) == .success {
            actualSize = waitForSize(window, previous: actualSize, expected: desiredSize) ?? actualSize
            // 刚跨屏时窗口管理器偶尔只接受一个维度；稳定后补写一次即可。
            if !nearlyEqual(actualSize, desiredSize),
               setSize(window, kAXSizeAttribute as String, desiredSize) == .success {
                actualSize = waitForSize(window, previous: actualSize, expected: desiredSize) ?? actualSize
            }
            dbg("size \(desiredSize) -> \(actualSize)")
        } else {
            dbg("window rejected size change; moving without resizing")
        }
    }

    let finalOrigin = mappedOrigin(
        in: target,
        size: actualSize,
        xRatio: xRatio,
        yRatio: yRatio
    )
    setPoint(window, kAXPositionAttribute as String, finalOrigin)
    guard let actualPosition = waitForPosition(window, expected: finalOrigin) else {
        failMove(
            "capslock-pro window: 无法确认窗口移动结果",
            window: window,
            restoreFrame: rollbackFrame,
            restoreFullScreen: wasFullScreen
        )
    }
    dbg("final position \(finalOrigin) -> \(actualPosition)")

    // 应用可能因标题栏安全区或自身最小尺寸修正几像素；只要窗口中心进入目标屏幕就算成功。
    let verifiedSize = sizeValue(copyAttribute(window, kAXSizeAttribute as String)) ?? actualSize
    let finalCenter = CGPoint(
        x: actualPosition.x + verifiedSize.width / 2,
        y: actualPosition.y + verifiedSize.height / 2
    )
    if !screens[targetIndex].frame.contains(finalCenter) {
        failMove(
            "capslock-pro window: 窗口移动失败",
            window: window,
            restoreFrame: rollbackFrame,
            restoreFullScreen: wasFullScreen
        )
    }

    if wasMaximized && !fillsVisibleFrame(CGRect(origin: actualPosition, size: verifiedSize), in: target) {
        // 已确认窗口进入目标屏幕；应用限制尺寸时保留实际大小，不撤销跨屏移动。
        dbg("window cannot fill target visible frame; keeping it on target display")
    }

    if wasFullScreen {
        dbg("restoring full screen on display \(targetIndex + 1)")
        guard setBoolean(window, "AXFullScreen", true) == .success,
              waitForBoolean(window, "AXFullScreen", expected: true, timeoutMs: 2_500) else {
            writeStderr("capslock-pro window: 窗口已移动，但无法恢复全屏状态")
            NSSound.beep()
            exit(1)
        }

        // 等待全屏 Space 的切换动画结束，再确认全屏窗口确实落在目标显示器。
        usleep(650_000)
        guard let fullScreenPosition = pointValue(
            copyAttribute(window, kAXPositionAttribute as String)
        ), let fullScreenSize = sizeValue(
            copyAttribute(window, kAXSizeAttribute as String)
        ) else {
            writeStderr("capslock-pro window: 无法确认全屏窗口的位置")
            NSSound.beep()
            exit(1)
        }
        let fullScreenCenter = CGPoint(
            x: fullScreenPosition.x + fullScreenSize.width / 2,
            y: fullScreenPosition.y + fullScreenSize.height / 2
        )
        guard screens[targetIndex].frame.contains(fullScreenCenter) else {
            writeStderr("capslock-pro window: 全屏窗口未进入目标显示器")
            NSSound.beep()
            exit(1)
        }
        dbg("full screen restored at \(fullScreenPosition) size=\(fullScreenSize)")
    }

    dbg("moved successfully")
}
