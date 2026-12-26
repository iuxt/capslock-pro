import AppKit

// The only request is "toggle the picker". No window titles, IDs or coordinates
// cross the port. Resolve the current Space and display each time.
let pickerPortName = "local.capslock-pro.native.picker.\(getuid())" as CFString
private let pickerGate = DispatchSemaphore(value: 1)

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
