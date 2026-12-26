import AppKit

struct BrightnessToastState: Codable {
    let percentage: Int?
    let updatedAt: Double
    let pending: Bool
    let failed: Bool

    init(percentage: Int?, updatedAt: Double, pending: Bool = false, failed: Bool = false) {
        self.percentage = percentage
        self.updatedAt = updatedAt
        self.pending = pending
        self.failed = failed
    }
}

struct BrightnessToastPaths {
    let state: URL
    let gate: String
    let owner: String

    init(directory: URL, displayID: UInt32) {
        let base = directory.appendingPathComponent("brightness-toast-\(displayID)").path
        state = URL(fileURLWithPath: base + ".json")
        gate = base + ".lock"
        owner = base + "-owner.lock"
    }
}

/// Reuse the viewer instead of launching an AppKit process per key.
func launchBrightnessToastIfNeeded(displayID: UInt32, cache: URL) throws {
    let paths = BrightnessToastPaths(directory: cache, displayID: displayID)
    let gate = try acquireBrightnessLock(at: paths.gate)
    defer { close(gate) }
    let owner = open(paths.owner, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard owner >= 0 else { throw BrightnessError("无法检查亮度提示进程") }
    defer { close(owner) }
    if flock(owner, LOCK_EX | LOCK_NB) != 0 {
        if errno == EWOULDBLOCK { return }
        throw BrightnessError("无法检查亮度提示锁")
    }
    // Release before the child claims ownership; the gate synchronizes startup and shutdown.
    flock(owner, LOCK_UN)
    try launchInBackground(arguments: ["brightness", "--toast", String(displayID)],
                           logPath: logFilePath("brightness.log"))
}

func brightnessOperationIsRunning(displayID: UInt32, cache: URL) -> Bool {
    let paths = BrightnessAdjustmentPaths(cache: cache, displayID: displayID)
    return [paths.hardwareLock, paths.owner].contains { path in
        let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return false }
        return errno == EWOULDBLOCK
    }
}

/// Pending percentages are previews; only a successful readback confirms them.
func showBrightnessToast(_ brightness: Brightness?, displayID: UInt32, cache: URL,
                         pending: Bool = false, failed: Bool = false) throws {
    let paths = BrightnessToastPaths(directory: cache, displayID: displayID)
    let gate = try acquireBrightnessLock(at: paths.gate)
    defer { close(gate) }
    let state = BrightnessToastState(percentage: brightness?.percentage,
                                     updatedAt: ProcessInfo.processInfo.systemUptime,
                                     pending: pending, failed: failed)
    try JSONEncoder().encode(state).write(to: paths.state, options: .atomic)
}

private final class BrightnessToastView: NSVisualEffectView {
    private let valueLabel = NSTextField(labelWithString: "")
    private let titleLabel = NSTextField(labelWithString: "亮度")
    private let fill = NSView()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 244, height: 100))
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 20
        layer?.masksToBounds = true

        let symbol = NSImageView(frame: NSRect(x: 24, y: 43, width: 27, height: 27))
        symbol.image = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "亮度")
        symbol.contentTintColor = .white
        addSubview(symbol)

        titleLabel.font = .systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = .white
        titleLabel.frame = NSRect(x: 62, y: 46, width: 64, height: 22)
        addSubview(titleLabel)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 24, weight: .semibold)
        valueLabel.textColor = .white
        valueLabel.alignment = .right
        valueLabel.frame = NSRect(x: 126, y: 40, width: 94, height: 33)
        addSubview(valueLabel)

        let track = NSView(frame: NSRect(x: 24, y: 23, width: 196, height: 6))
        track.wantsLayer = true
        track.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.2).cgColor
        track.layer?.cornerRadius = 3
        track.layer?.masksToBounds = true
        fill.wantsLayer = true
        fill.layer?.backgroundColor = NSColor.white.cgColor
        fill.layer?.cornerRadius = 3
        track.addSubview(fill)
        addSubview(track)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(percentage: Int?, pending: Bool = false, failed: Bool = false) {
        let percentage = percentage.map { min(100, max(0, $0)) }
        titleLabel.stringValue = failed ? "失败" : (pending ? "调节中" : "亮度")
        valueLabel.stringValue = percentage.map { "\($0)%" } ?? "…"
        fill.frame = NSRect(x: 0, y: 0, width: 196 * CGFloat(percentage ?? 0) / 100, height: 6)
        setAccessibilityLabel(failed ? "亮度调节失败" : (pending ? "正在调节亮度" : "亮度 \(percentage ?? 0)%"))
    }
}

// The viewer only lives while it has something to display. Bound stalled DDC activity too.
func shouldDisplayToast(age: Double, pending: Bool, operationIsRunning: @autoclosure () -> Bool) -> Bool {
    age >= 0 && (age < 1.3 || (pending && age < 5 && operationIsRunning()))
}

func runBrightnessToast(displayID: UInt32, cache: URL) throws {
    let paths = BrightnessToastPaths(directory: cache, displayID: displayID)
    let owner: Int32
    do {
        let gate = try acquireBrightnessLock(at: paths.gate)
        defer { close(gate) }
        owner = open(paths.owner, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard owner >= 0 else { throw BrightnessError("无法创建亮度提示锁") }
        if flock(owner, LOCK_EX | LOCK_NB) != 0 { close(owner); return }
    }
    defer { close(owner) }

    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    guard let screen = NSScreen.screens.first(where: { screenID($0) == displayID }) else { return }
    let view = BrightnessToastView()
    let panel = makeNoticePanel(for: view, on: screen)
    panel.animationBehavior = .none

    var lastUpdate: Double?
    var finished = false
    func refresh() {
        guard !finished else { return }
        // Synchronize shutdown with publishers so a request at the hide deadline isn't lost.
        guard let gate = try? acquireBrightnessLock(at: paths.gate) else { return }
        defer { close(gate) }
        let state = (try? Data(contentsOf: paths.state)).flatMap { try? JSONDecoder().decode(BrightnessToastState.self, from: $0) }
        let age = state.map { ProcessInfo.processInfo.systemUptime - $0.updatedAt } ?? .infinity
        guard let state, shouldDisplayToast(age: age, pending: state.pending,
                                            operationIsRunning: brightnessOperationIsRunning(displayID: displayID, cache: cache)) else {
            finished = true
            panel.orderOut(nil)
            flock(owner, LOCK_UN)
            app.stop(nil)
            // Wake NSApplication.run even when no user event is pending.
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero,
                                              modifierFlags: [], timestamp: 0, windowNumber: 0,
                                              context: nil, subtype: 0, data1: 0, data2: 0) {
                app.postEvent(event, atStart: true)
            }
            return
        }
        if lastUpdate != state.updatedAt {
            lastUpdate = state.updatedAt
            view.update(percentage: state.percentage, pending: state.pending, failed: state.failed)
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }
    refresh()
    guard !finished else { return }
    let timer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { _ in refresh() }
    defer { timer.invalidate(); panel.orderOut(nil) }
    app.run()
}
