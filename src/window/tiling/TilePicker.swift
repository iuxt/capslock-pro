import AppKit
import SwiftUI

struct TileChoice {
    let app: String
    let title: String
    let icon: NSImage?

    init(_ window: TileWindow) {
        let owner = NSRunningApplication(processIdentifier: window.identity.pid)
        app = owner?.localizedName ?? "应用"
        icon = owner?.icon
        let name = window.title ?? ""
        title = name.isEmpty ? "未命名窗口 #\(window.identity.number)" : name
    }
}

final class TileSelection: ObservableObject {
    @Published private(set) var indices: [Int] = []
    @Published var cursor = 0
    let count: Int

    init(count: Int) { self.count = count }

    func toggle(_ index: Int) {
        guard (0..<count).contains(index) else { return }
        cursor = index
        if let position = indices.firstIndex(of: index) {
            indices.remove(at: position)
        } else if indices.count < 4 {
            indices.append(index)
        }
    }
}

private struct TilePickerView: View {
    let choices: [TileChoice]
    @ObservedObject var selection: TileSelection

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("选择平铺窗口").font(.headline)
                Spacer()
                Text("已选 \(selection.indices.count) / 4").foregroundColor(.secondary)
            }.padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(choices.indices, id: \.self) { index in
                            row(index).id(index)
                        }
                    }.padding(.horizontal, 8)
                }
                .onChange(of: selection.cursor) { _, index in proxy.scrollTo(index) }
            }
            Divider()
            HStack {
                Text("数字键或点击选择，按选择顺序平铺").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button("取消") { NSApp.stopModal(withCode: .cancel) }
                Button("平铺") { NSApp.stopModal(withCode: .OK) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(selection.indices.isEmpty)
            }.padding(16)
        }
    }

    func row(_ index: Int) -> some View {
        let choice = choices[index]
        let position = selection.indices.firstIndex(of: index)
        return Button { selection.toggle(index) } label: {
            HStack(spacing: 10) {
                Text(index < 9 ? "\(index + 1)" : "").monospacedDigit().foregroundColor(.secondary)
                    .frame(width: 16)
                if let icon = choice.icon { Image(nsImage: icon).resizable().frame(width: 32, height: 32) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: choice.title).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: choice.app).font(.caption).foregroundColor(.secondary)
                }
                Spacer()
                Image(systemName: position.map { "\($0 + 1).circle.fill" } ?? "circle")
                    .font(.title2).foregroundColor(position == nil ? .secondary : .accentColor)
            }
            .padding(.horizontal, 10).frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 8)
                .fill(selection.cursor == index ? Color.accentColor.opacity(0.12) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(position == nil && selection.indices.count == 4)
        .help(choice.title)
    }
}

// Keep the frontmost app active while the panel handles keyboard input.
final class TilePickerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func resignKey() {
        super.resignKey()
        if NSApp.modalWindow === self { NSApp.stopModal(withCode: .cancel) }
    }

    static let shared: TilePickerPanel = {
        let size = NSSize(width: 500, height: 160)
        let panel = TilePickerPanel(contentRect: NSRect(origin: .zero, size: size),
                                    styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                                    backing: .buffered, defer: false)
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.animationBehavior = .none
        panel.contentView = NSHostingView(rootView: TilePickerView(choices: [], selection: TileSelection(count: 0)).ignoresSafeArea())
        return panel
    }()
}

func pickTiles(_ choices: [TileChoice], on screen: NSScreen) -> [Int]? {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let selection = TileSelection(count: choices.count)
    let area = screen.visibleFrame
    let size = NSSize(width: min(500, area.width), height: min(110 + 50 * CGFloat(min(9, choices.count)), area.height))
    let panel = TilePickerPanel.shared
    panel.setContentSize(size)
    panel.contentView = NSHostingView(rootView: TilePickerView(choices: choices, selection: selection).ignoresSafeArea())
    panel.setFrameOrigin(NSPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2))
    let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
        switch event.keyCode {
        case 53: app.stopModal(withCode: .cancel)
        case 36, 76:
            if !selection.indices.isEmpty { app.stopModal(withCode: .OK) }
        case 125: selection.cursor = min(selection.cursor + 1, choices.count - 1)
        case 126: selection.cursor = max(selection.cursor - 1, 0)
        case 49:
            if !event.isARepeat { selection.toggle(selection.cursor) }
        default:
            guard let digit = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(digit) else { return event }
            if !event.isARepeat { selection.toggle(digit - 1) }
        }
        return nil
    }
    defer {
        if let monitor { NSEvent.removeMonitor(monitor) }
        panel.orderOut(nil)
        panel.contentView = nil  // Release titles and icons until the next request.
    }
    panel.makeKeyAndOrderFront(nil)
    guard app.runModal(for: panel) == .OK, !selection.indices.isEmpty else { return nil }
    return selection.indices
}

func showTilingNotice(_ message: String, on display: CGDirectDisplayID?, cache: URL) {
    let screens = NSScreen.screens
    guard let screen = screens.first(where: { screenID($0) == display })
            ?? screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? screens.first,
          let id = screenID(screen),
          let lock = try? acquireOperationLock(at: cache.appendingPathComponent("window-busy-\(id).lock").path) else { return }
    NSApplication.shared.setActivationPolicy(.accessory)
    let label = NSTextField(labelWithString: message)
    label.font = .systemFont(ofSize: 13, weight: .medium)
    label.sizeToFit()
    label.setFrameOrigin(NSPoint(x: 16, y: 10))
    let view = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 32, height: label.frame.height + 20))
    view.material = .hudWindow
    view.state = .active
    view.wantsLayer = true
    view.layer?.cornerRadius = 10
    view.layer?.masksToBounds = true
    view.addSubview(label)

    let panel = makeNoticePanel(for: view, on: screen)
    panel.orderFrontRegardless()
    let duration = message.count > 12 ? 2.0 : 0.9
    if NSApp.isRunning {
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            panel.orderOut(nil)
            close(lock)
        }
    } else {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
        panel.orderOut(nil)
        close(lock)
    }
}
