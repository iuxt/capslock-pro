import AppKit
import ApplicationServices

enum WindowAction: Equatable {
    case move(Destination)
    case toggleFullScreen
    case toggleWindowSize
}

private let debug = ProcessInfo.processInfo.environment["MWD_DEBUG"] != nil
private let startedAt = Date()

func dbg(_ message: String) {
    guard debug else { return }
    let elapsed = Int(Date().timeIntervalSince(startedAt) * 1_000)
    writeStderr("[\(elapsed)ms] \(message)")
}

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

func acquireWindowLock() throws -> Int32? {
    try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    return try acquireOperationLock(at: cacheDirectory.appendingPathComponent("window.lock").path)
}

func performWindowAction(_ action: WindowAction, expectedWindow: WindowIdentity?) {
    let operationLock: Int32
    do {
        guard let descriptor = try acquireWindowLock() else {
            dbg("another window operation is still running; ignoring request")
            return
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
            return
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

    switch action {
    case .toggleFullScreen:
        toggleFullScreen(window)
    case .toggleWindowSize:
        WindowPlacement(window)?.resize(expectedWindow: expectedWindow)
    case .move(let destination):
        WindowPlacement(window)?.move(to: destination)
    }
}

// Capture the original geometry before either operation can leave full screen.
struct WindowPlacement {
    let window: AXUIElement
    let initialFrame: CGRect
    let screens: [ScreenGeometry]
    let currentIndex: Int

    init?(_ window: AXUIElement) {
        let screens = screenGeometries(NSScreen.screens)
        guard !screens.isEmpty else { return nil }
        dbg("screens=\(screens.map(\.visibleFrame))")
        guard let frame = windowFrame(window) else {
            writeStderr("capslock-pro window: 无法读取当前窗口的位置或尺寸")
            exit(1)
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard let index = screenIndex(containing: center, screens: screens) else { return nil }
        self.window = window
        initialFrame = frame
        self.screens = screens
        currentIndex = index
    }
}

private func toggleFullScreen(_ window: AXUIElement) {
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
