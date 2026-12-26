import AppKit
import ApplicationServices

struct TileWindow {
    let element: AXUIElement
    let identity: WindowIdentity
    let launchedAt: Date
    let frame: CGRect
    let title: String?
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
    return screenID(screens[index])
}

func currentTilingScreen(focused: WindowIdentity?, onscreen: [OnscreenTileWindow],
                         appKitScreens: [NSScreen], screens: [ScreenGeometry]) -> Int? {
    guard let primary = appKitScreens.first else { return nil }
    let cursor = NSEvent.mouseLocation
    let pointer = CGPoint(x: cursor.x, y: primary.frame.maxY - cursor.y)
    return tilingScreenIndex(focused: focused, onscreen: onscreen, pointer: pointer, screens: screens)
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
