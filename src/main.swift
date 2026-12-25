import AppKit
import Carbon.HIToolbox

func bootID() throws -> String {
    var buffer = [CChar](repeating: 0, count: 64)
    var len = buffer.count
    guard sysctlbyname("kern.bootsessionuuid", &buffer, &len, nil, 0) == 0 else {
        throw Failure("无法确定本次系统启动 ID")
    }
    return String(cString: buffer)
}

func withSession(stop: Bool, _ body: (MappingSession, URL) throws -> Void) throws {
    let fm = FileManager.default
    let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CapsLock-Pro/Native")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let stopFile = dir.appendingPathComponent("stop")
    let fd = open(dir.appendingPathComponent("lock").path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure("无法打开运行锁") }
    defer { close(fd) }
    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK, stop else { throw Failure("CapsLock Pro 可能已启动，请先运行 restore") }
        try Data().write(to: stopFile, options: .atomic)
        for _ in 0..<50 {
            usleep(100_000)
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { break }
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure("等待 CapsLock Pro 退出超时，请重试") }
    }
    if fm.fileExists(atPath: stopFile.path) { try fm.removeItem(at: stopFile) }
    let session = try MappingSession(url: dir.appendingPathComponent("mapping.json"), boot: bootID())
    try body(session, stopFile)
}

func main() throws {
    let usage = "用法：capslock-pro status | start | restore | window [参数] | brightness [参数]"
    let args = CommandLine.arguments.dropFirst()
    let mode = args.first ?? "status"
    let parameters = Array(args.dropFirst())
    switch mode {
    case "window":
        return runWindowCommand(parameters)
    case "brightness":
        return try runBrightnessCommand(parameters)
    case "-h", "--help":
        print(usage)
    case "status" where parameters.isEmpty:
        let devices = try keyboards()
        for device in devices {
            let count = try device.read().count
            print("\(device.name) (\(device.transport)) — \(count) 条用户映射")
        }
        print("系统控制 \(AXIsProcessTrusted())，发送事件 \(CGPreflightPostEventAccess())，监听事件 \(CGPreflightListenEventAccess())，安全输入 \(IsSecureEventInputEnabled())")
        _ = try bootID()
        if CGPreflightPostEventAccess() {
            let runtime = Runtime()
            try runtime.installTap()
            runtime.uninstallTap()
            print("事件过滤器创建成功，已立即释放，未改键")
        }
    case "start" where parameters.isEmpty:
        try withSession(stop: false) { session, stopFile in
            try session.restore(keyboards())
            do {
                try Runtime().run(session: session, stopFile: stopFile)
            } catch {
                do { try session.restore(keyboards()) }
                catch let restoreError { writeStderr("恢复失败：\(restoreError)，请重新运行 restore") }
                throw error
            }
            try session.restore(keyboards())
            print("已退出并恢复键位。")
        }
    case "restore" where parameters.isEmpty:
        try withSession(stop: true) { session, _ in try session.restore(keyboards()) }
        print("CapsLock Pro 已停止，键位恢复检查完成。")
    default: throw Failure(usage)
    }
}

do { try main() }
catch { writeStderr("\(error)"); exit(1) }
