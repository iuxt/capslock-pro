import AppKit
import ApplicationServices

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

extension WindowPlacement {
    func resize(expectedWindow: WindowIdentity?) {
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
    }
}
