import AppKit

func runBrightnessCommand(_ args: [String]) throws {
    let cache = cacheDirectory
    let usage = "Usage: capslock-pro brightness [--background] [list|get|up|down] [display-id]"
    var arguments = args
    let background = arguments.first == "--background"
    if background { arguments.removeFirst() }
    if arguments == ["--help"] || arguments == ["-h"] { print(usage); exit(0) }
    if !background, arguments.count == 2, arguments[0] == "--toast", let id = UInt32(arguments[1]) {
        return try runBrightnessToast(displayID: id, cache: cache)
    }
    if !background, arguments.count == 2, arguments[0] == "--apply", let id = UInt32(arguments[1]) {
        let path = BrightnessAdjustmentPaths(cache: cache, displayID: id).owner
        guard let lease = BrightnessWorkerLease(inherited: 3, path: path) else {
            throw BrightnessError("亮度后台进程缺少有效的锁")
        }
        return try runBrightnessAdjustmentWorker(displayID: id, cache: cache, lease: lease)
    }
    guard (1...2).contains(arguments.count), ["list", "get", "up", "down"].contains(arguments[0]),
          arguments.count == 1 || (arguments[0] != "list" && UInt32(arguments[1]) != nil) else {
        writeStderr(usage); exit(2)
    }

    #if !arch(arm64)
    throw BrightnessError("目前仅支持 Apple Silicon Mac")
    #else
    if ["up", "down"].contains(arguments[0]) {
        guard let id = shortcutDisplayID(explicitID: arguments.count == 2 ? UInt32(arguments[1]) : nil) else {
            throw BrightnessError("没有可调节的外接显示器，请检查显示器 ID 或鼠标位置")
        }
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let lease = try enqueueBrightnessAdjustment(direction: arguments[0] == "up" ? 1 : -1, displayID: id, cache: cache)
        let log = try logFilePath("brightness.log")
        if background, let lease {
            try launchInBackground(arguments: ["brightness", "--apply", String(id)],
                                   logPath: log, workerFD: lease.fd)
            withExtendedLifetime(lease) {}
        }
        do { try launchBrightnessToastIfNeeded(displayID: id, cache: cache) }
        catch { writeStderr("capslock-pro brightness: 无法启动亮度提示：\(error)") }
        if !background {
            if let lease { try runBrightnessAdjustmentWorker(displayID: id, cache: cache, lease: lease) }
            let paths = BrightnessAdjustmentPaths(cache: cache, displayID: id)
            let gate = try acquireBrightnessLock(at: paths.gate)
            defer { close(gate) }
            let state = try paths.load()
            if let target = state.target {
                print("Display \(id)\(state.pending ? " (pending)" : ""): \(target.current)/\(target.maximum)")
            }
        }
        return
    }
    if background {
        try launchInBackground(arguments: ["brightness"] + arguments,
                               logPath: logFilePath("brightness.log"))
        return
    }
    let screens = NSScreen.screens
    if arguments[0] == "list" {
        for screen in screens {
            if let id = screenID(screen), CGDisplayIsBuiltin(id) == 0 {
                print("\(id)\t\(screen.localizedName)")
            }
        }
        return
    }
    let screen = try selectExternalScreen(screens, explicitID: arguments.count == 2 ? UInt32(arguments[1]) : nil)
    guard let id = screenID(screen) else { throw BrightnessError("无法识别显示器") }
    try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
    let paths = BrightnessAdjustmentPaths(cache: cache, displayID: id)
    let lock = try acquireBrightnessLock(at: paths.hardwareLock)
    defer { close(lock) }
    let brightness = try DDCDisplay(displayID: id, api: DisplayAPI()).brightness()
    print("\(screen.localizedName): \(brightness.current)/\(brightness.maximum)")
    #endif
}

private func selectExternalScreen(_ screens: [NSScreen], explicitID: UInt32?) throws -> NSScreen {
    let external = screens.filter { screenID($0).map { CGDisplayIsBuiltin($0) == 0 } ?? false }
    if let explicitID {
        guard let screen = external.first(where: { screenID($0) == explicitID }) else {
            throw BrightnessError("指定的外接显示器不存在")
        }
        return screen
    }
    if external.count == 1 { return external[0] }
    if let screen = external.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) { return screen }
    throw BrightnessError(external.isEmpty ? "没有外接显示器" : "请将鼠标移到要调节的外接显示器")
}

/// The shortcut launcher can signal the UI before the DDC worker initializes AppKit/screens.
private func shortcutDisplayID(explicitID: UInt32?) -> UInt32? {
    var displays = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
    let external = displays.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 }
    if let explicitID { return external.contains(explicitID) ? explicitID : nil }
    if external.count == 1 { return external.first }
    guard let cursor = CGEvent(source: nil)?.location else { return nil }
    return external.first { CGDisplayBounds($0).contains(cursor) }
}
