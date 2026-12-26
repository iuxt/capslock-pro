import AppKit

let testArguments = Array(CommandLine.arguments.dropFirst())
let pickerRequest = DispatchSemaphore(value: 0)
switch testArguments[0] {
case "window-commands":
    precondition(WindowCommand([]) == .single(.move(.next)))
    precondition(WindowCommand(["next"]) == .single(.move(.next)))
    precondition(WindowCommand(["prev"]) == .single(.move(.previous)))
    for number in 1...9 {
        precondition(WindowCommand([String(number)]) == .single(.move(.index(number - 1))))
    }
    precondition(WindowCommand(["fullscreen"]) == .single(.toggleFullScreen))
    precondition(WindowCommand(["resize"]) == .single(.toggleWindowSize))
    precondition(WindowCommand(["tile"]) == .tile(select: false))
    precondition(WindowCommand(["tile-select"]) == .tile(select: true))
    for invalid in [["0"], ["10"], ["invalid"], ["next", "prev"]] {
        precondition(WindowCommand(invalid) == nil)
    }
case "picker-agent":
    let name = "local.capslock-pro.test.\(UUID().uuidString)" as CFString
    precondition(!notifyPicker(name))
    let port = CFMessagePortCreateLocal(nil, name, { _, message, _, _ in
        if message == 1 { pickerRequest.signal() }
        return nil
    }, nil, nil)!
    CFMessagePortSetDispatchQueue(port, DispatchQueue(label: "test.picker"))
    for _ in 0..<3 {
        precondition(notifyPicker(name))
        precondition(pickerRequest.wait(timeout: .now() + 1) == .success)
    }
    CFMessagePortInvalidate(port)
    var calls = 0
    for expected in 1...2 {
        schedulePicker { calls += 1 }
        schedulePicker { fatalError("Unexpected queued operation") }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(calls == expected)
    }
case "window-shortcuts":
    let queue = DispatchQueue(label: "test.window.shortcuts")
    let dispatcher = WindowShortcutDispatcher(queue: queue)
    let original = WindowIdentity(pid: 123, number: 42)
    var focus = original
    var clock = 10.0
    var launched: [[String]] = []
    func submit(_ command: String) -> Bool {
        dispatcher.submit(command, capture: { focus }, now: { clock }) { launched.append($0) }
    }
    // Delay the launch until after focus switches to another window of the same app.
    queue.suspend()
    precondition(submit("resize"))
    precondition(!submit("next"))
    focus = WindowIdentity(pid: 123, number: 43)
    queue.resume()
    queue.sync {}
    precondition(launched == [["window", "--window", "123", "42", "resize"]])
    precondition(targetWindow(expected: original, focused: focus, identify: { $0 }) == nil)

    // An expired or unidentifiable shortcut must not launch a worker or wedge the gate.
    queue.suspend()
    precondition(submit("next"))
    clock += 1
    queue.resume()
    queue.sync {}
    precondition(launched.count == 1)
    precondition(!dispatcher.submit("prev", capture: { nil }) { _ in fatalError("No focus") })

    let busy = DispatchSemaphore(value: 0)
    let finish = DispatchSemaphore(value: 0)
    precondition(dispatcher.submit("fullscreen", capture: { focus }, now: { clock }) { args in
        precondition(args == ["window", "--window", "123", "43", "fullscreen"])
        busy.signal()
        finish.wait()
    })
    precondition(busy.wait(timeout: .now() + 1) == .success)
    precondition(!submit("tile-select") && !submit("next"))
    finish.signal()
    queue.sync {}
    precondition(dispatcher.submit("tile-select", capture: { fatalError("Picker needs no focus") },
                                   now: { clock }) { launched.append($0) })
    queue.sync {}
    precondition(launched.count == 2 && launched.last == ["window", "--background", "tile-select"])
case "window-handoff":
    let original = WindowIdentity(pid: 123, number: 42)
    let otherWindow = WindowIdentity(pid: 123, number: 43)
    let otherApp = WindowIdentity(pid: 456, number: 42)
    func select(_ identity: WindowIdentity?) -> String? {
        targetWindow(expected: original, focused: "AX window", identify: { _ in identity })
    }
    precondition(select(original) == "AX window")
    precondition(select(otherWindow) == nil && select(otherApp) == nil && select(nil) == nil)
    precondition(targetWindow(expected: original, focused: nil as String?, identify: { _ in original }) == nil)
case "fullscreen-rollback":
    let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let normal = CGRect(x: 20, y: 50, width: 800, height: 600)
    var frame = screen
    let rollback = ordinaryFrame(initial: screen, fullScreen: true, exitAndWait: { frame = normal },
                                 readFrame: { frame })
    precondition(rollback == normal)
    // An invalid AX object must never substitute the fullscreen size for a failed read.
    precondition(ordinaryFrame(initial: screen, fullScreen: true, exitAndWait: {}, readFrame: { nil }) == nil)
    precondition(ordinaryFrame(initial: normal, fullScreen: false, exitAndWait: { fatalError("Unexpected exit") },
                               readFrame: { fatalError("Unexpected AX read") }) == normal)
case "geometry":
    let large = CGRect(x: -2560, y: -200, width: 2560, height: 1400)
    let small = CGRect(x: 0, y: 25, width: 1440, height: 875)
    assert(fillsVisibleFrame(large, in: large))
    // iTerm2 等应用按字符网格缩小几个点，往返后仍铺满目标显示器。
    let gridWindow = CGRect(x: large.minX, y: large.minY, width: 2548, height: 1384)
    assert(fillsVisibleFrame(gridWindow, in: large))
    let onSmall = movedSize(gridWindow.size, maximized: fillsVisibleFrame(gridWindow, in: large), in: small)
    assert(onSmall == small.size)
    let smallFrame = CGRect(origin: small.origin, size: onSmall)
    assert(movedSize(onSmall, maximized: fillsVisibleFrame(smallFrame, in: small), in: large) == large.size)
    assert(!fillsVisibleFrame(CGRect(x: large.minX, y: large.minY, width: 1280, height: 1400), in: large))
    assert(!fillsVisibleFrame(large.offsetBy(dx: 100, dy: 0), in: large))
    let normal = CGSize(width: 800, height: 600)
    assert(movedSize(normal, maximized: false, in: small) == normal)
    assert(movedSize(CGSize(width: 2000, height: 1000), maximized: false, in: small) == CGSize(width: 1440, height: 720))
    assert(axRect(CGRect(x: 0, y: 1080, width: 1440, height: 900), primaryTop: 1080).minY == -900)
    print("geometry passed")
case "tiling-delayed-size":
    let original = CGRect(x: 0, y: 25, width: 600, height: 400)
    let area = CGRect(x: 0, y: 25, width: 1400, height: 900)
    var clock = 0.0
    func simulate(_ updated: CGSize, after delay: TimeInterval) -> CGSize? {
        clock = 0
        return settledSize(previous: original.size, expected: area.size,
                           now: { clock }, wait: { clock += 0.015 }) {
            clock < delay ? original.size : updated
        }
    }
    // The old frame fits the slot, but is still stale at the old 60 ms cutoff.
    precondition(simulate(area.size, after: 0.2) == area.size && clock >= 0.2 && clock < 0.3)
    let constrained = CGSize(width: 1392, height: 896)
    precondition(simulate(constrained, after: 0.1) == constrained && clock < 0.3)
    precondition(simulate(original.size, after: 0) == original.size && clock >= 0.3)

    let slots = [(1, area)]
    let landed = CGRect(origin: area.origin, size: constrained)
    let verified = verifiedTileFrames(slots) { _ in landed }
    precondition(verified?.first?.1 == landed)
    precondition(verifiedTileFrames(slots) { _ in area.offsetBy(dx: 20, dy: 0) } == nil)
    precondition(verifiedTileFrames(slots) { _ in nil } == nil)
case "resize-toggle":
    let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let large = area.insetBy(dx: 100, dy: 80)
    let minimum = area.insetBy(dx: 150, dy: 120)
    let id = WindowIdentity(pid: 42, number: 1)
    let other = WindowIdentity(pid: 42, number: 2)
    let launch = Date(timeIntervalSinceReferenceDate: 321.5)
    var history = ResizeHistory()
    precondition(history.next(for: id, launchedAt: launch, frame: large, in: area) == .small)
    history.remember(.small, for: id, launchedAt: launch, frame: minimum, in: area)
    history.remember(.large, for: other, launchedAt: launch, frame: minimum, in: area)
    // Each command starts in a fresh process.
    history = try JSONDecoder().decode(ResizeHistory.self, from: JSONEncoder().encode(history))
    precondition(history.next(for: id, launchedAt: launch, frame: minimum, in: area) == .large)
    precondition(history.next(for: other, launchedAt: launch, frame: minimum, in: area) == .small)
    let moved = minimum.offsetBy(dx: 10, dy: 0)
    precondition(history.next(for: id, launchedAt: launch, frame: moved, in: area) == .small)
    precondition(history.next(for: id, launchedAt: launch, frame: large, in: area) == .small)
    precondition(history.next(for: id, launchedAt: launch.addingTimeInterval(1), frame: minimum, in: area) == .small)
    precondition(history.next(for: id, launchedAt: launch, frame: minimum, in: area.offsetBy(dx: 10, dy: 0)) == .small)
    history.remember(.large, for: id, launchedAt: launch, frame: large, in: area)
    precondition(history.next(for: id, launchedAt: launch, frame: large, in: area) == .small)
case "tiling-closed-windows":
    let area = CGRect(x: 0, y: 0, width: 1000, height: 800)
    let windows = [1, 2, 3].map { number in
        TileRecord(identity: WindowIdentity(pid: 42, number: CGWindowID(number)),
                   launchedAt: Date(timeIntervalSinceReferenceDate: 123),
                   original: area.insetBy(dx: 100, dy: 100), tiled: area)
    }
    var pending = [TileSnapshot(workArea: area, windows: windows)]
    var queries = 0
    // Same app still running, one window closed, two on another Space.
    let result = restoreTileSnapshots(&pending, in: area, allWindows: {
        queries += 1
        return [windows[1].identity, windows[2].identity, WindowIdentity(pid: 43, number: 1)]
    }) { _, _ in .unavailable }
    precondition(queries == 1 && !result.matched && !result.failed)
    precondition(pending.flatMap(\.windows).map(\.identity) == [windows[1].identity, windows[2].identity])
    _ = restoreTileSnapshots(&pending, in: area, allWindows: { nil }) { _, _ in .unavailable }
    precondition(pending.flatMap(\.windows).count == 2)
    _ = restoreTileSnapshots(&pending, in: area, allWindows: { fatalError("Unexpected query") }) { _, _ in .restored }
    precondition(pending.isEmpty)
case "tiling-display":
    let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let above = CGRect(x: -320, y: -1080, width: 1920, height: 1080)
    let screens = [main, above].map { ScreenGeometry(frame: $0, visibleFrame: $0) }
    let window = WindowIdentity(pid: 123, number: 42)
    let onscreen = [OnscreenTileWindow(identity: window, frame: main.insetBy(dx: 100, dy: 100))]
    let pointer = CGPoint(x: -200, y: -400)

    precondition(tilingScreenIndex(focused: window, onscreen: onscreen, pointer: pointer, screens: screens) == 0)
    precondition(tilingScreenIndex(focused: nil, onscreen: onscreen, pointer: pointer, screens: screens) == 1)
    precondition(tilingScreenIndex(focused: window, onscreen: [], pointer: pointer, screens: screens) == 1)
    precondition(tilingScreenIndex(focused: nil, onscreen: onscreen, pointer: pointer, screens: []) == nil)
    let other = WindowIdentity(pid: 456, number: 17)
    let behind = WindowIdentity(pid: 123, number: 44)
    let mixed = onscreen + [OnscreenTileWindow(identity: other, frame: above),
                            OnscreenTileWindow(identity: behind, frame: main)]
    precondition(OnscreenTileWindow.onDisplay(0, from: mixed, screens: screens).map(\.identity) == [window, behind])
    precondition(OnscreenTileWindow.onDisplay(1, from: mixed, screens: screens).map(\.identity) == [other])
case "tiling-selection":
    let selection = TileSelection(count: 10)
    precondition(selection.indices.isEmpty)
    for index in [9, 2, 7, 1, 4] { selection.toggle(index) }
    precondition(selection.indices == [9, 2, 7, 1])
    for index in [2, 4, -1, 10] { selection.toggle(index) }
    precondition(selection.indices == [9, 7, 1, 4])

    let area = CGRect(x: 0, y: 25, width: 1440, height: 900)
    let placed = applyTileLayout(selection.indices, in: area, place: { _, frame in .placed(frame) },
                                 restore: { _ in false })!
    precondition(placed.map { $0.0 } == [9, 7, 1, 4] && placed[0].1.origin == area.origin)
    let launched = Date(timeIntervalSinceReferenceDate: 12)
    let original = area.insetBy(dx: 100, dy: 160)
    let initial = placed.map { index, frame in
        TileRecord(identity: WindowIdentity(pid: 42, number: CGWindowID(index)),
                   launchedAt: launched, original: original, tiled: frame)
    }
    var snapshots = [TileSnapshot(workArea: area, windows: initial)]
    let moved = original.offsetBy(dx: 24, dy: 12)
    let again = [TileRecord(identity: initial[0].identity, launchedAt: launched,
                            original: initial[0].tiled, tiled: area),
                 TileRecord(identity: initial[2].identity, launchedAt: launched,
                            original: moved, tiled: original)]
    saveTileRecords(again, in: area, snapshots: &snapshots)
    precondition(snapshots.count == 2)
    precondition(snapshots[0].windows.map(\.identity) == [initial[1].identity, initial[3].identity])
    precondition(snapshots[1].windows.map(\.original) == [original, moved])
case "tiling":
    let area = CGRect(x: -1440, y: -105, width: 1365, height: 851)
    let limits = Array(repeating: CGSize(width: 1, height: 1), count: 4)
    precondition(tileFrames(for: [0], in: area, limits: limits) == [area])
    let split = tileFrames(for: [0, 1], in: area, limits: limits)!
    precondition(split[0].width == 683 && split[1].width == 682)
    let mainAndSecondary = tileFrames(for: [0, 1, 2], in: area, limits: limits)!
    precondition(mainAndSecondary[0] == CGRect(x: -1440, y: -105, width: 819, height: 851))
    precondition(mainAndSecondary[1] == CGRect(x: -621, y: -105, width: 546, height: 426))
    precondition(mainAndSecondary[2] == CGRect(x: -621, y: 321, width: 546, height: 425))
    let grid = tileFrames(for: [0, 1, 2, 3], in: area, limits: limits)!
    precondition(grid[0].minX == area.minX && grid[0].minY == area.minY)
    precondition(grid[3].maxX == area.maxX && grid[3].maxY == area.maxY)
    for frames in [split, mainAndSecondary, grid] {
        precondition(frames.reduce(.null) { $0.union($1) } == area)
        for (index, frame) in frames.enumerated() {
            precondition(!frames.prefix(index).contains { frame.intersects($0) })
        }
    }

    let launchedAt = Date(timeIntervalSinceReferenceDate: 123.5)
    let original = CGRect(x: -1320, y: 12, width: 900, height: 700)
    let record = TileRecord(identity: WindowIdentity(pid: 123, number: 42), launchedAt: launchedAt,
                            original: original, tiled: grid[0])
    let data = try JSONEncoder().encode(TileSnapshot(workArea: area, windows: [record]))
    let snapshot = try JSONDecoder().decode(TileSnapshot.self, from: data)
    let restored = snapshot.windows[0]
    precondition(snapshot.workArea == area && restored.identity == record.identity && restored.original == original)
    precondition(restored.matches(launchedAt: launchedAt, frame: grid[0]))
    precondition(!restored.matches(launchedAt: launchedAt, frame: grid[0].offsetBy(dx: 20, dy: 0)))
    precondition(!restored.matches(launchedAt: launchedAt, frame: grid[0].insetBy(dx: 0, dy: 8)))
    precondition(!restored.matches(launchedAt: launchedAt.addingTimeInterval(1), frame: grid[0]))
case "tiling-restore":
    let state = URL(fileURLWithPath: testArguments[1])
    let area = CGRect(x: -1000, y: 25, width: 1000, height: 800)
    let changedArea = CGRect(x: -940, y: 25, width: 940, height: 700)
    let launchedAt = Date(timeIntervalSinceReferenceDate: 123)
    let first = TileRecord(identity: WindowIdentity(pid: 123, number: 1), launchedAt: launchedAt,
                           original: CGRect(x: -980, y: 75, width: 520, height: 760), tiled: area)
    let second = TileRecord(identity: WindowIdentity(pid: 123, number: 2), launchedAt: launchedAt,
                            original: area.insetBy(dx: 100, dy: 150), tiled: area)
    let snapshots = [TileSnapshot(workArea: area, windows: [first])]
    precondition(try! TileSnapshot.load(from: state).isEmpty)
    try JSONEncoder().encode(snapshots).write(to: state)
    var pending = try TileSnapshot.load(from: state)
    precondition(pending.flatMap(\.windows).map(\.identity) == [first.identity])
    let otherSpace = restoreTileSnapshots(&pending, in: area) { _, _ in .unavailable }
    precondition(!otherSpace.matched && pending.count == 1)

    // Manually moved tiles must not consume a press if there is nothing left to restore.
    var adjusted = pending
    let skipped = restoreTileSnapshots(&adjusted, in: area) { _, _ in .skipped }
    precondition(!skipped.matched && !skipped.failed && adjusted.isEmpty)

    pending.append(TileSnapshot(workArea: area, windows: [second]))
    try JSONEncoder().encode(pending).write(to: state)
    pending = try TileSnapshot.load(from: state)
    let secondRestore = restoreTileSnapshots(&pending, in: area) { record, target in
        guard record.identity == second.identity else { return .unavailable }
        precondition(target == second.original)
        return .restored
    }
    precondition(secondRestore.matched && !secondRestore.failed)
    precondition(pending.flatMap(\.windows).map(\.identity) == [first.identity])

    let failed = restoreTileSnapshots(&pending, in: changedArea) { _, target in
        precondition(target == CGRect(x: -940, y: 25, width: 520, height: 700))
        return .failed(retry: true)
    }
    precondition(failed.matched && failed.failed && pending.count == 1 && pending[0].workArea == area)
    let firstRestore = restoreTileSnapshots(&pending, in: changedArea) { record, target in
        precondition(record.identity == first.identity)
        precondition(target == CGRect(x: -940, y: 25, width: 520, height: 700))
        return .restored
    }
    precondition(firstRestore.matched && !firstRestore.failed && pending.isEmpty)
case "tiling-fallback":
    let area = CGRect(x: 0, y: 33, width: 1512, height: 859)
    let split = tileFrames(for: [0, 1], in: area, limits: Array(repeating: .zero, count: 2))!
    var restored: [String] = []
    let secondaryRejects = applyTileLayout(["main", "limited", "other"], in: area, place: { window, frame in
        window == "limited" ? .rejected : .placed(frame)
    }, restore: { window in
        restored.append(window)
        return true
    })
    precondition(secondaryRejects?.map { $0.0 } == ["main", "other"])
    precondition(secondaryRejects?.map { $0.1 } == split)
    precondition(restored == ["limited"])

    restored.removeAll()
    let noneFit = applyTileLayout(["main"], in: area, place: { _, _ in .rejected }, restore: { window in
        restored.append(window)
        return true
    })
    precondition(noneFit == nil && restored == ["main"])

    let differentSplit = applyTileLayout(["main", "other"], in: area, place: { window, frame in
        window == "main" && frame.width < area.width ? .rejected : .placed(frame)
    }, restore: { _ in true })
    precondition(differentSplit?.map { $0.0 } == ["main", "other"])
    precondition(differentSplit?.first?.1.width == area.width)

    let onlyMain = applyTileLayout(["main", "other"], in: area, place: { window, frame in
        window == "main" && frame != area ? .rejected : .placed(frame)
    }, restore: { _ in true })
    precondition(onlyMain?.map { $0.0 } == ["main"] && onlyMain?.first?.1 == area)

    restored.removeAll()
    let rollback = applyTileLayout(["main", "limited", "other"], in: area, place: { window, frame in
        window == "limited" ? .rejected : .placed(frame)
    }, restore: { window in
        restored.append(window)
        return window != "limited"
    })
    precondition(rollback == nil && Set(restored) == ["limited", "main"])

    let target = CGSize(width: 756, height: 429)
    precondition(correctedTileSize(CGSize(width: 759, height: 438), target: target)
                 == CGSize(width: 744, height: 411))
    precondition(correctedTileSize(CGSize(width: 756, height: 400), target: target) == nil)
    precondition(correctedTileSize(CGSize(width: 900, height: 500), target: target) == nil)
case "tiling-adaptive":
    let area = CGRect(x: 0, y: 33, width: 1512, height: 859)
    let windows = [0, 1, 2, 3, 4]
    var limits = [CGSize(width: 705, height: 530), CGSize(width: 250, height: 160),
                  CGSize(width: 800, height: 490), CGSize(width: 600, height: 240),
                  CGSize(width: 320, height: 240)]
    var restored: [Int] = []
    var tried: Set<Int> = []
    func arrange() -> [(Int, CGRect)] {
        applyTileLayout(windows, in: area, place: { window, frame in
            tried.insert(window)
            let minimum = limits[window]
            if frame.width < minimum.width || frame.height < minimum.height {
                return .limited(CGSize(width: max(frame.width, minimum.width), height: max(frame.height, minimum.height)))
            }
            return .placed(frame)
        }, restore: { window in
            restored.append(window)
            return true
        })!
    }
    let four = arrange()
    precondition(four.map { $0.0 } == [0, 1, 2, 3])
    precondition(tried == [0, 1, 2, 3] && restored.isEmpty)
    precondition(four.reduce(.null) { $0.union($1.1) } == area)
    for (offset, placement) in four.enumerated() {
        let (index, frame) = placement
        precondition(area.contains(frame) && frame.width >= limits[index].width && frame.height >= limits[index].height)
        precondition(!four.prefix(offset).contains { $0.1.intersects(frame) })
    }

    limits[3] = CGSize(width: 1600, height: 240)
    restored.removeAll()
    let replacement = arrange()
    precondition(replacement.map { $0.0 } == [0, 1, 2, 4] && restored == [3])

    limits[4] = CGSize(width: 1600, height: 240)
    let three = arrange()
    precondition(three.map { $0.0 } == [0, 1, 2])
case "tiling-obstruction":
    let near = WindowIdentity(pid: 123, number: 1)
    let far = WindowIdentity(pid: 124, number: 2)
    let blocker = WindowIdentity(pid: 125, number: 3)
    let left = CGRect(x: 0, y: 33, width: 756, height: 858)
    let right = left.offsetBy(dx: 756, dy: 0)
    let leftTile = OnscreenTileWindow(identity: near, frame: left)
    let rightTile = OnscreenTileWindow(identity: far, frame: right)
    let covered = OnscreenTileWindow(identity: blocker, frame: left.union(right))
    precondition(obscuredTileWindows([near, far], in: [leftTile, covered, rightTile]) == [far])
    precondition(obscuredTileWindows([near, far], in: [leftTile, rightTile, covered]).isEmpty)
    let otherDisplay = OnscreenTileWindow(identity: blocker, frame: right.offsetBy(dx: 756, dy: 0))
    precondition(obscuredTileWindows([near, far], in: [otherDisplay, leftTile, rightTile]).isEmpty)
case "lock":
    if let descriptor = try acquireOperationLock(at: testArguments[1]) {
        print("acquired")
        fflush(stdout)
        if testArguments.count > 2 { sleep(30) }
        close(descriptor)
    } else {
        print("busy")
    }
case "spawn":
    try launchInBackground(executable: "/bin/sh", arguments: [testArguments[1]], logPath: testArguments[2])
    // 测试会杀掉此进程组，子进程应继续完成。
    sleep(30)
default:
    fatalError("unknown test")
}
