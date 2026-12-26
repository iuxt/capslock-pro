import AppKit
import Carbon.HIToolbox
import IOKit.hidsystem

var count = 0
func check(_ value: Bool, _ message: String = #function, line: Int = #line) {
    guard value else { fputs("FAIL \(line): \(message)\n", stderr); exit(1) }
    count += 1
}
func mustFail(_ body: () throws -> Void, line: Int = #line) {
    do { try body(); check(false, "expected failure", line: line) }
    catch { count += 1 }
}

func testKeyboard() {
    let capsDown = Stroke(kVK_F18)
    let capsUp = Stroke(kVK_F18, down: false)
    let esc = Stroke(kVK_Escape)
    let escUp = Stroke(kVK_Escape, down: false)
    let cases: [(Int, Action)] = [
        (kVK_ANSI_H, .arrow(kVK_LeftArrow)), (kVK_ANSI_J, .arrow(kVK_DownArrow)),
        (kVK_ANSI_K, .arrow(kVK_UpArrow)), (kVK_ANSI_L, .arrow(kVK_RightArrow)),
        (kVK_ANSI_U, .arrow(kVK_LeftArrow, command: true)),
        (kVK_ANSI_I, .arrow(kVK_RightArrow, command: true)),
        (kVK_ANSI_O, .newLine), (kVK_Escape, .toggle),
        (kVK_F1, .brightness("down")), (kVK_F2, .brightness("up")),
        (kVK_ANSI_F, .window("fullscreen")), (kVK_ANSI_R, .window("resize")),
        (kVK_ANSI_G, .window("tile-select")), (kVK_ANSI_N, .window("next")),
        (kVK_ANSI_P, .window("prev")), (kVK_ANSI_1, .window("1")),
        (kVK_ANSI_2, .window("2")), (kVK_ANSI_3, .window("3"))
    ]
    check(Action.window("next").backgroundArguments == nil)
    check(Action.brightness("up").backgroundArguments == ["brightness", "--background", "up"])
    check(Keyboard.bindings.count == cases.count)
    for (key, action) in cases {
        var keyboard = Keyboard()
        let press = Stroke(key)
        let up = Stroke(key, down: false)
        let repeated = Stroke(key, repeated: true)
        check(keyboard.handle(press) == .pass)
        check(keyboard.handle(capsDown) == .consume)
        check(keyboard.handle(repeated) == .pass)
        check(keyboard.handle(up) == .pass)
        check(keyboard.handle(press) == .perform(action))
        let release: Decision
        if case .arrow = action { release = .perform(action) } else { release = .consume }
        check(keyboard.handle(repeated) == release)
        check(keyboard.handle(up) == release)
        check(keyboard.handle(Stroke(kVK_F18, repeated: true)) == .consume)
        check(keyboard.handle(esc) == .pass)
        check(keyboard.handle(escUp) == .pass)
        check(keyboard.handle(capsUp) == .consume)
        check(keyboard.handle(capsDown) == .consume)
        check(keyboard.handle(press) == .perform(action))
        check(keyboard.handle(capsUp) == .consume)
        check(keyboard.handle(repeated) == .consume)
        check(keyboard.handle(up) == release)
        check(keyboard.handle(press) == .pass)
    }
    var keyboard = Keyboard()
    check(keyboard.handle(capsDown) == .consume)
    check(keyboard.handle(Stroke(kVK_ANSI_A)) == .pass)
    check(keyboard.handle(Stroke(kVK_ANSI_H)) == .perform(.arrow(kVK_LeftArrow)))
    check(keyboard.handle(Stroke(kVK_ANSI_J)) == .perform(.arrow(kVK_DownArrow)))
    check(keyboard.reset().count == 2)
    check(keyboard.handle(Stroke(kVK_ANSI_H)) == .pass)
    check(keyboard.handle(Stroke(kVK_F18, repeated: true)) == .consume)
    check(!keyboard.held)
}

func testEvents() {
    let arrow = arrowEvent(.arrow(kVK_LeftArrow, command: true), down: true, repeated: true,
                           flags: [.maskShift, .maskAlternate])!
    check(arrow.flags.contains([.maskCommand, .maskShift, .maskAlternate]))
    let stroke = Stroke.decode(arrow.type, arrow)!
    check(stroke.key == kVK_LeftArrow && stroke.down && stroke.repeated)
    let line = newLineEvents(flags: [])
    check(line.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) } ==
          [kVK_RightArrow, kVK_RightArrow, kVK_Return, kVK_Return])
    check(line.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp])
    check(line.map { $0.flags.contains(.maskCommand) } == [true, true, false, false])
    for (code, key) in [(Int(NX_KEYTYPE_BRIGHTNESS_UP), kVK_F2),
                        (Int(NX_KEYTYPE_BRIGHTNESS_DOWN), kVK_F1), (0, -1)] {
        for state in [0xa00, 0xa01, 0xb00] {
            let event = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, subtype: 8,
                data1: (code << 16) | state, data2: -1)!.cgEvent!
            let result = Stroke.decode(event.type, event)
            if key == -1 { check(result == nil) }
            else {
                check(result?.key == key)
                check(result?.down == (state != 0xb00))
                check(result?.repeated == (state == 0xa01))
            }
        }
    }
}

func testNewLineModifiers() {
    // Shift+Command+Right would select the text that Return then overwrites.
    let modifiers: [CGEventFlags] = [
        .maskShift, .maskCommand, [.maskControl, .maskAlternate],
        [.maskShift, .maskCommand, .maskControl, .maskAlternate, .maskSecondaryFn, .maskAlphaShift]
    ]
    for held in modifiers {
        let modified = newLineEvents(flags: held)
        let plain = held.intersection(.maskAlphaShift)
        let arrow = plain.union([.maskCommand, .maskNumericPad, .maskSecondaryFn])
        check(modified.map(\.flags) == [arrow, arrow, plain, plain])
    }
    let select = arrowEvent(.arrow(kVK_RightArrow), down: true, repeated: false, flags: .maskShift)!
    check(select.flags.contains(.maskShift) && !select.flags.contains(.maskCommand))
}

final class Mock {
    var maps: [Mapping] = []
    var writable = true
    var writes = 0
    func device(_ id: UInt64, transport: String = "USB", isVirtual: Bool = false) -> Device {
        Device(id: id, name: "Keyboard", transport: transport, isVirtual: isVirtual, read: { self.maps }, write: { value in
            guard self.writable else { throw Failure("write failed") }
            self.maps = value
            self.writes += 1
        })
    }
}

func withMappingFile(_ test: (URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try test(dir.appendingPathComponent("mapping.json"))
}

func testMapping(_ url: URL) throws {
    let session = try MappingSession(url: url, boot: "one")
    let a = Mock(), b = Mock()
    let first = a.device(1, transport: "FIFO"), second = b.device(2)
    let other: Mapping = [srcKey: 0x700000004, dstKey: 0x700000005]
    a.maps = [other]
    let virtual = b.device(3, transport: "FIFO", isVirtual: true)
    mustFail { try session.apply([virtual]) }
    check(a.writes == 0 && b.writes == 0)
    try session.apply([first, virtual])
    check(b.writes == 0)
    try session.apply([first])
    check(a.maps == [other, layerMap] && a.writes == 1)
    try session.apply([first, second])
    check(b.maps == [layerMap])
    b.maps = []
    try session.apply([first, second])
    check(b.maps == [layerMap] && b.writes == 2)
    a.maps = [layerMap]
    b.maps.append(other)
    b.writable = false
    let recovered = try MappingSession(url: url, boot: "one")
    mustFail { try recovered.restore([first, second]) }
    check(a.maps == [] && b.maps == [layerMap, other])
    b.writable = true
    try MappingSession(url: url, boot: "one").restore([first, second])
    check(b.maps == [other] && !FileManager.default.fileExists(atPath: url.path))
    let fresh = try MappingSession(url: url, boot: "one")
    b.maps = [[srcKey: caps, dstKey: 1]]
    mustFail { try fresh.apply([first, second]) }
    try fresh.restore([first, second])
    check(a.maps.isEmpty && b.maps == [[srcKey: caps, dstKey: 1]])
    b.maps = [layerMap]
    mustFail { try fresh.apply([second]) }
    try fresh.restore([second])
    check(b.maps == [layerMap])
    try fresh.apply([first])
    try MappingSession(url: url, boot: "two").restore([first])
    check(a.maps == [layerMap])
}

func testMappingConflicts(_ url: URL) throws {
    let fresh = try MappingSession(url: url, boot: "one")
    let a = Mock()
    let first = a.device(1)
    let other: Mapping = [srcKey: 0x700000004, dstKey: 0x700000005]
    // The next poll must notice conflicting entries added alongside our own mapping.
    let conflicts: [Mapping] = [
        [srcKey: 0x700000004, dstKey: f18], [srcKey: f18, dstKey: 0x700000004],
        [srcKey: 0x700000004, dstKey: caps], [srcKey: caps, dstKey: 0x700000004],
        layerMap
    ]
    for conflict in conflicts {
        try fresh.apply([first])
        a.maps.insert(other, at: 0)
        let writes = a.writes
        try fresh.apply([first])
        check(a.maps == [other, layerMap] && a.writes == writes)
        a.maps.append(conflict)
        mustFail { try fresh.apply([first]) }
        check(a.maps == [other, layerMap, conflict] && a.writes == writes)
        try fresh.restore([first])
        check(a.maps == [other, conflict] && !FileManager.default.fileExists(atPath: url.path))
        a.maps = []
    }
}

switch CommandLine.arguments.dropFirst().first {
case "newline-modifiers": testNewLineModifiers()
case "mapping-conflicts": try withMappingFile(testMappingConflicts)
case nil:
    testNewLineModifiers()
    try withMappingFile(testMappingConflicts)
    fallthrough
case "core":
    testKeyboard()
    testEvents()
    try withMappingFile(testMapping)
default: fatalError("Unknown test")
}
print("通过 \(count) 项键盘检查。")
