import Foundation
import Darwin

// Serialize DDC traffic, including reads and write verification, across processes.
// Bound the wait when another hardware operation stalls.
func acquireBrightnessLock(at path: String, timeout: Double = 3) throws -> Int32 {
    let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw BrightnessError("无法创建亮度锁：\(errno)") }
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        let error = errno
        if error != EWOULDBLOCK && error != EINTR {
            close(fd)
            throw BrightnessError("无法锁定亮度操作：\(error)")
        }
        if ProcessInfo.processInfo.systemUptime >= deadline {
            close(fd)
            throw BrightnessError("显示器忙，亮度请求等待超时")
        }
        usleep(10_000)
    }
    return fd
}

/// One open file description owns a burst, from its first enqueue through worker shutdown.
final class BrightnessWorkerLease {
    let fd: Int32

    init?(claiming path: String) throws {
        let handle = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard handle >= 0 else { throw BrightnessError("无法打开亮度后台进程锁") }
        if flock(handle, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            close(handle)
            if code == EWOULDBLOCK { return nil }
            throw BrightnessError("无法获取亮度后台进程锁：\(code)")
        }
        fd = handle
    }

    static func matches(_ handle: Int32, path: String) -> Bool {
        var inherited = stat(), expected = stat()
        return fstat(handle, &inherited) == 0 && lstat(path, &expected) == 0
            && inherited.st_dev == expected.st_dev && inherited.st_ino == expected.st_ino
    }

    init?(inherited handle: Int32, path: String) {
        guard Self.matches(handle, path: path),
              fcntl(handle, F_SETFD, FD_CLOEXEC) == 0, flock(handle, LOCK_EX | LOCK_NB) == 0 else { return nil }
        fd = handle
    }

    deinit { close(fd) }
}
