import Foundation

public enum DirectoryLock {
    public enum LockError: Error {
        case alreadyLocked
        case systemError(Int32)
    }

    /// Acquires a non-blocking exclusive Darwin directory lock (`O_EXLOCK`).
    /// Keeps the returned file descriptor open until `release(_:)` is called.
    public static func acquire(directory: String) throws -> Int32 {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let flags = O_DIRECTORY | O_RDONLY | O_NONBLOCK | O_EXLOCK | O_CLOEXEC
        let fd = open(directory, flags)
        if fd < 0 {
            let code = errno
            if code == EAGAIN || code == EWOULDBLOCK {
                throw LockError.alreadyLocked
            }
            throw LockError.systemError(code)
        }
        return fd
    }

    public static func release(_ fd: Int32) {
        if fd >= 0 {
            close(fd)
        }
    }
}
