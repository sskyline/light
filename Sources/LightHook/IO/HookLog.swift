import Foundation

enum HookLog {
    static var directory: String {
        let env = ProcessInfo.processInfo.environment
        if let dir = env["TMPDIR"] ?? env["TMP"] ?? env["TEMP"], !dir.isEmpty { return dir }
        return NSTemporaryDirectory()
    }

    /// Record the delivery outcome only. Never write prompts, tool arguments or workspace paths.
    static func write(_ file: String, message: String) {
        let path = (directory as NSString).appendingPathComponent(file)
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 512 * 1024 {
            _ = rename(path, path + ".1")
        }
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return }
        let line = "\(Date.now.ISO8601Format()) \(message)\n"
        line.utf8CString.withUnsafeBytes { bytes in
            _ = Darwin.write(fd, bytes.baseAddress, bytes.count - 1)
        }
    }
}
