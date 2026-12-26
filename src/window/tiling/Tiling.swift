import AppKit
import ApplicationServices

func performTiling(select: Bool, expectedDisplay: CGDirectDisplayID?) -> Int32 {
    let operationLock: Int32
    do {
        guard let lock = try acquireWindowLock() else {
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
        currentIndex = appKitScreens.firstIndex { screenID($0) == expectedDisplay }
    } else {
        currentIndex = currentTilingScreen(focused: focused?.identity, onscreen: onscreen,
                                           appKitScreens: appKitScreens, screens: screens)
    }
    guard let currentIndex, let display = screenID(appKitScreens[currentIndex]) else {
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

private enum TilingError: Error { case noWindows, restoreFailed }

private func runTiling(windows: TileWindowList, screen: Int, appKitScreens: [NSScreen],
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
        guard let display = screenID(target) else { return false }
        guard let indices = pickTiles(candidates.map(TileChoice.init), on: target) else { return true }

        // The user can close a window, change Spaces or disconnect a display while choosing.
        let current = NSScreen.screens
        guard let index = current.firstIndex(where: { screenID($0) == display }) else { return false }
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

private func restoreTilingIfNeeded(_ snapshots: inout [TileSnapshot], windows: inout TileWindowList,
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

private func setTileFrame(_ window: AXUIElement, to target: CGRect, fit: Bool = false,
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
