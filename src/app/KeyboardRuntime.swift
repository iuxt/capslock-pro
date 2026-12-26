import AppKit
import Carbon.HIToolbox

final class KeyboardRuntime {
    private var keyboard = Keyboard()
    private var tap: CFMachPort?
    private let work = DispatchQueue(label: "local.capslock-pro.native.actions")
    private let windows = WindowShortcutDispatcher()
    private var running = false
    private var failure: Error?
    private var secure = IsSecureEventInputEnabled()
    private var sleeping = false

    func installTap() throws {
        let mask = [CGEventType.keyDown, .keyUp, Stroke.mediaType].reduce(CGEventMask(0)) {
            $0 | (CGEventMask(1) << $1.rawValue)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: { proxy, type, event, context in
                let instance = Unmanaged<KeyboardRuntime>.fromOpaque(context!).takeUnretainedValue()
                return instance.filter(proxy, type, event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            throw Failure("无法安装键盘事件过滤器，请在系统设置的隐私与安全性中检查终端的系统控制和输入监控权限")
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    func uninstallTap() {
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        reset()
    }

    private func reset() {
        for action in keyboard.reset() {
            arrowEvent(action, down: false, repeated: false, flags: [])?.post(tap: .cgSessionEventTap)
        }
    }

    private static func runChild(_ arguments: [String]) {
        do {
            let child = Process()
            child.executableURL = executableURL
            child.arguments = arguments
            child.standardInput = FileHandle.nullDevice
            if arguments.first == "window" {
                let fd = open(try logFilePath("window.log"), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw Failure("无法打开窗口日志：\(errno)") }
                let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                child.standardOutput = log
                child.standardError = log
            }
            try child.run()
            child.waitUntilExit()
            if child.terminationStatus != 0 { writeStderr("\(arguments.joined(separator: " ")) 执行失败") }
        } catch { writeStderr("\(error)") }
    }

    private func dispatch(_ action: Action) {
        if case let .window(command) = action {
            windows.submit(command, run: Self.runChild)
            return
        }
        work.async {
            if action == .toggle {
                do { try toggleCapsLock() } catch { writeStderr("\(error)") }
            } else if let arguments = action.backgroundArguments {
                Self.runChild(arguments)
            }
        }
    }

    private func filter(_ proxy: CGEventTapProxy, _ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            reset()
            if type == .tapDisabledByTimeout, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            } else { stop(Failure("系统停用了事件过滤器")) }
            return nil
        }
        guard running, !sleeping, let stroke = Stroke.decode(type, event) else {
            return .passUnretained(event)
        }
        switch keyboard.handle(stroke) {
        case .pass: return .passUnretained(event)
        case .consume: return nil
        case .perform(let action):
            switch action {
            case .arrow:
                guard let replacement = arrowEvent(action, down: stroke.down,
                    repeated: stroke.repeated, flags: event.flags) else { return nil }
                return .passRetained(replacement)
            case .newLine:
                for key in newLineEvents(flags: event.flags) { key.tapPostEvent(proxy) }
            default: dispatch(action)
            }
            return nil
        }
    }

    private func stop(_ error: Error? = nil) {
        if let error { failure = error }
        running = false
        CFRunLoopStop(CFRunLoopGetMain())
    }

    func run(session: MappingSession, stopFile: URL) throws {
        let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { [weak self] in self?.stop() }
            source.resume()
            return source
        }
        defer { for source in signals { source.cancel() } }
        try installTap()
        defer { uninstallTap() }
        try session.apply(keyboards())
        running = true
        print("""
        CapsLock Pro 正在运行。

        快捷键（按住 CapsLock 再按以下任一键）
          输入  Esc            切换大写锁定（仅限本次按住后的首个快捷键）
          编辑  H / J / K / L  左 / 下 / 上 / 右（配合 Shift 扩展选区）
                U / I          跳到行首 / 行尾
                O              跳到行尾并换行
          窗口  F              进入或退出全屏
                R              居中并切换窗口大小（80% / 50%）
                G              选择窗口平铺，平铺后再按一次恢复
          跨屏  N / P          将窗口移到下一个 / 上一个屏幕
                1 / 2 / 3      将窗口移到第 1 / 2 / 3 个屏幕
          亮度  F1 / F2        降低 / 提高外接屏亮度（每次 5%，部分键盘需按 Fn）

        平铺选择器（松开 CapsLock，最多选 4 个窗口）
          1–9 切换对应窗口的勾选状态，或用 ↑ / ↓ 移动光标、空格切换勾选。
          回车确认平铺，Esc 取消。

        按 Ctrl+C 退出并恢复键位，或在另一终端运行 \(CommandLine.arguments[0]) restore。
        """)
        fflush(stdout)
        if secure { writeStderr("安全输入已开启，快捷键可能不可用") }
        let center = NSWorkspace.shared.notificationCenter
        let sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = true
            self?.reset()
        }
        let wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reset()
            self?.sleeping = false
        }
        let resign = center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification,
                                        object: nil, queue: .main) { [weak self] _ in self?.stop() }
        defer { [sleep, wake, resign].forEach(center.removeObserver) }

        var ticks = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            if FileManager.default.fileExists(atPath: stopFile.path) {
                self.stop()
                return
            }
            guard !self.sleeping else { return }
            let secure = IsSecureEventInputEnabled()
            if secure != self.secure {
                self.reset()
                self.secure = secure
                print(secure ? "安全输入已开启，快捷键可能不可用" : "安全输入已关闭")
            }
            ticks += 1
            if ticks % 8 == 0 {
                do { try session.apply(keyboards()) }
                catch { self.stop(error) }
            }
        }
        defer { timer.invalidate() }
        CFRunLoopRun()
        if let failure { throw failure }
    }
}
