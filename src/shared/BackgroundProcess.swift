import Foundation
import Darwin

let executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
let cacheDirectory = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Caches/CapsLock-Pro/Native", isDirectory: true)

func writeStderr(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func logFilePath(_ filename: String) throws -> String {
    let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/CapsLock-Pro", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(filename).path
}

// Keep background operations alive when the launcher exits.
func launchInBackground(executable: String = executableURL.path, arguments: [String],
                        logPath: String, workerFD: Int32? = nil) throws {
    var attributes: posix_spawnattr_t?
    var actions: posix_spawn_file_actions_t?
    func check(_ error: Int32) throws {
        if error != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
    }
    try check(posix_spawnattr_init(&attributes))
    defer { posix_spawnattr_destroy(&attributes) }
    try check(posix_spawn_file_actions_init(&actions))
    defer { posix_spawn_file_actions_destroy(&actions) }
    try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP)))
    try check(posix_spawnattr_setpgroup(&attributes, 0))
    try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
    try check(posix_spawn_file_actions_addopen(
        &actions, STDOUT_FILENO, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o600
    ))
    try check(posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO))

    // dup2 in the child clears CLOEXEC and retains the same flock across the handoff.
    if let workerFD { try check(posix_spawn_file_actions_adddup2(&actions, workerFD, 3)) }

    let strings = ([executable] + arguments).map { strdup($0) }
    let environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
    defer { (strings + environment).forEach { free($0) } }
    guard (strings + environment).allSatisfy({ $0 != nil }) else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOMEM))
    }
    var argv = strings + [nil]
    var envp = environment + [nil]
    var pid: pid_t = 0
    try check(posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp))
}
