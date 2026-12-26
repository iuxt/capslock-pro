import AppKit
import ApplicationServices

enum WindowCommand: Equatable {
    case single(WindowAction)
    case tile(select: Bool)

    init?(_ arguments: [String]) {
        guard arguments.count <= 1 else { return nil }
        switch arguments.first ?? "next" {
        case "next": self = .single(.move(.next))
        case "prev": self = .single(.move(.previous))
        case "fullscreen": self = .single(.toggleFullScreen)
        case "resize": self = .single(.toggleWindowSize)
        case "tile": self = .tile(select: false)
        case "tile-select": self = .tile(select: true)
        case let value:
            guard let index = Int(value), (1...9).contains(index) else { return nil }
            self = .single(.move(.index(index - 1)))
        }
    }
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

    guard let command = WindowCommand(arguments) else {
        writeStderr(usage)
        exit(2)
    }

    if background && command == .tile(select: true) && notifyPicker(pickerPortName) { return }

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
                logPath: logFilePath("window.log")
            )
            exit(0)
        } catch {
            writeStderr("capslock-pro window: 无法启动后台操作：\(error)")
            exit(1)
        }
    }

    switch command {
    case .single(let action):
        performWindowAction(action, expectedWindow: expectedWindow)
    case .tile(let select):
        if select, let expectedDisplay {
            startPickerAgent(initialDisplay: expectedDisplay)
            exit(0)
        }
        exit(performTiling(select: select, expectedDisplay: expectedDisplay))
    }
}
