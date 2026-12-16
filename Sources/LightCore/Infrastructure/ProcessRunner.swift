import Foundation

public typealias ProcessExec = @Sendable (_ executable: String, _ args: [String], _ timeout: TimeInterval) throws -> String

public enum ProcessRunner {
    public static func run(
        executable: String, args: [String], timeout: TimeInterval = 15,
        environment: [String: String]? = nil
    ) throws -> String {
        guard timeout.isFinite, timeout > 0 else { throw NavigationError("命令执行超时。") }
        let deadline = DispatchTime.now() + timeout
        let stdout = Pipe()
        let stderr = Pipe()
        // FileHandle owns the descriptors. Only this thread drains the pipes.
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        let handles = [stdout.fileHandleForReading.fileDescriptor, stderr.fileHandleForReading.fileDescriptor]
        for fd in handles {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw systemError(errno)
            }
        }

        let pid = try spawn(executable: executable, args: args,
                            environment: environment ?? ProcessInfo.processInfo.environment,
                            stdout: stdout.fileHandleForWriting.fileDescriptor,
                            stderr: stderr.fileHandleForWriting.fileDescriptor)
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()

        var descriptors = handles.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var output = [Data(), Data()]
        var buffer = [UInt8](repeating: 0, count: 16384)
        var status: Int32 = 0
        var reaped = false
        defer {
            if !reaped { terminateAndReap(pid) }
        }
        while true {
            if !reaped {
                let result = waitpid(pid, &status, WNOHANG)
                if result < 0 {
                    if errno == EINTR { continue }
                    // ECHILD means there is no longer an owned child to signal.
                    reaped = errno == ECHILD
                    throw systemError(errno)
                }
                reaped = result == pid
            }
            let pipesClosed = descriptors.allSatisfy { $0.fd < 0 }
            if reaped && pipesClosed { break }
            let now = DispatchTime.now()
            guard now < deadline else { throw NavigationError("命令执行超时。") }
            let remaining = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
            // With both pipes closed the only possible event is the child's exit.
            let milliseconds = Int32(clamping: min(remaining, pipesClosed ? 10 : UInt64(Int32.max)))
            let ready = poll(&descriptors, nfds_t(descriptors.count), max(1, milliseconds))
            if ready < 0 {
                if errno == EINTR { continue }
                throw systemError(errno)
            }
            for i in descriptors.indices where descriptors[i].revents != 0 {
                let n = read(descriptors[i].fd, &buffer, buffer.count)
                if n > 0 { output[i].append(buffer, count: n) }
                else if n == 0 { descriptors[i].fd = -1 }
                else if errno != EAGAIN && errno != EINTR { throw systemError(errno) }
            }
        }
        guard status == 0 else {
            let reason = String(decoding: output[1], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw NavigationError(reason.isEmpty ? "系统未能打开目标。" : String(reason.prefix(500)))
        }
        return String(data: output[0], encoding: .utf8) ?? ""
    }

    /// A full-duplex descriptor for a short-lived, line-oriented CLI exchange.
    static func withStandardIO<T>(executable: String, args: [String], environment: [String: String],
                                  _ exchange: (Int32) throws -> T) throws -> T {
        var sockets = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw systemError(errno) }
        defer {
            close(sockets[0])
            if sockets[1] >= 0 { close(sockets[1]) }
        }
        var one: Int32 = 1
        guard setsockopt(sockets[0], SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw systemError(errno) }
        let errors = open("/dev/null", O_WRONLY)
        guard errors >= 0 else { throw systemError(errno) }
        defer { close(errors) }
        let pid = try spawn(executable: executable, args: args, environment: environment,
                            stdin: sockets[1], stdout: sockets[1], stderr: errors)
        close(sockets[1])
        sockets[1] = -1
        defer {
            shutdown(sockets[0], SHUT_RDWR)
            terminateAndReap(pid)
        }
        return try exchange(sockets[0])
    }

    private static func spawn(executable: String, args: [String], environment: [String: String],
                              stdin: Int32? = nil, stdout: Int32, stderr: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        func check(_ result: Int32) throws {
            if result != 0 { throw systemError(result) }
        }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
        if let stdin {
            try check(posix_spawn_file_actions_adddup2(&actions, stdin, STDIN_FILENO))
        } else {
            try check(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0))
        }
        try check(posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO))

        let argv = ([executable] + args).map { strdup($0) }
        let envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { for ptr in argv + envp { free(ptr) } }
        guard !argv.contains(nil), !envp.contains(nil) else { throw systemError(ENOMEM) }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executable, &actions, &attributes, argv + [nil], envp + [nil]))
        return pid
    }

    private static func terminateAndReap(_ pid: pid_t) {
        // We are the sole waiter. Until waitpid reaps it, this PID cannot be reused.
        func finished() -> Bool {
            let result = waitpid(pid, nil, WNOHANG)
            return result == pid || (result < 0 && errno == ECHILD)
        }
        guard !finished() else { return }
        kill(pid, SIGTERM)
        let deadline = DispatchTime.now() + .milliseconds(150)
        while DispatchTime.now() < deadline {
            if finished() { return }
            Thread.sleep(forTimeInterval: 0.005)
        }
        kill(pid, SIGKILL)
        // Reap even if the kernel takes time to deliver SIGKILL; the caller can return.
        DispatchQueue.global(qos: .utility).async {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR { }
        }
    }

    private static func systemError(_ code: Int32) -> NavigationError {
        NavigationError(String(cString: strerror(code)))
    }

}
