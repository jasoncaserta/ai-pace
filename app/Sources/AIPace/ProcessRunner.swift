import Foundation

enum ProcessRunnerError: LocalizedError {
    case executableNotFound(String)
    case terminated(Int32, String)
    case timedOut(String)
    case invalidResponse(String)
    case rateLimited(UsageRateLimit)

    var errorDescription: String? {
        switch self {
        case .executableNotFound(let name):
            return "\(name) is not installed or not on PATH."
        case .terminated(let status, let output):
            if output.isEmpty {
                return "Process exited with status \(status)."
            }
            return output
        case .timedOut(let output):
            // Keep what it said, which may be the reason, such as a sign-in prompt.
            let output = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return output.isEmpty ? "Took too long to respond." : "Took too long to respond: \(output)"
        case .rateLimited(let limit):
            return limit.errorDescription
        case .invalidResponse(let message):
            return message
        }
    }
}

enum ProcessRunner {
    static func which(_ executable: String) -> String? {
        // A miss may mean the cached PATH is outdated, so look it up again before giving up.
        which(executable, directories: pathDirectories())
            ?? which(executable, directories: pathDirectories(loginShellPath: loginShellPath.value(refreshing: true)))
    }

    static func environment() -> [String: String] {
        environment(base: ProcessInfo.processInfo.environment, pathDirectories: pathDirectories())
    }

    static func run(
        executable: String,
        arguments: [String],
        input: String? = nil,
        timeout: TimeInterval = 20,
        currentDirectory: URL? = nil
    ) async throws -> String {
        guard let resolved = which(executable) else {
            throw ProcessRunnerError.executableNotFound(executable)
        }

        return try await Task.detached(priority: .utility) {
            try runSync(
                executable: resolved,
                arguments: arguments,
                input: input,
                timeout: timeout,
                currentDirectory: currentDirectory
            )
        }.value
    }

    static func runSync(
        executable: String,
        arguments: [String],
        input: String?,
        timeout: TimeInterval?,
        currentDirectory: URL?
    ) throws -> String {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let stdin = Pipe()

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = stdin
        process.currentDirectoryURL = currentDirectory
        process.environment = environment()

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        try process.run()

        // Drain both pipes while the process runs so large output can't block it.
        let outputReader = PipeReader(stdout.fileHandleForReading)
        let errorReader = PipeReader(stderr.fileHandleForReading)

        if let input {
            stdin.fileHandleForWriting.write(Data(input.utf8))
        }
        try? stdin.fileHandleForWriting.close()

        let timedOut = exited.wait(timeout: timeout.map { .now() + $0 } ?? .distantFuture) == .timedOut
        if timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 0.1) == .timedOut {
                process.interrupt()
                if exited.wait(timeout: .now() + 1) == .timedOut {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        process.waitUntilExit()

        // A helper left running can hold the pipes open, so don't wait for them forever.
        let readDeadline = DispatchTime.now() + 2
        let output = String(decoding: outputReader.finish(by: readDeadline), as: UTF8.self)
        let error = String(decoding: errorReader.finish(by: readDeadline), as: UTF8.self)

        // Some commands exit normally when told to stop.
        if timedOut, process.terminationStatus != 0 || output.isEmpty {
            throw ProcessRunnerError.timedOut(error.isEmpty ? output : error)
        }
        guard process.terminationStatus == 0 else {
            throw ProcessRunnerError.terminated(process.terminationStatus, error.isEmpty ? output : error)
        }

        return output
    }

    static func which(_ executable: String, directories: [String]) -> String? {
        for directory in directories {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent(executable).path
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    static func environment(base: [String: String], pathDirectories: [String]) -> [String: String] {
        var env = base
        env["PATH"] = pathDirectories.joined(separator: ":")
        return env
    }

    static func pathDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        loginShellPath: String? = ProcessRunner.loginShellPath.value(),
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> [String] {
        var directories: [String] = []

        func appendPathEntries(from path: String?) {
            guard let path else { return }
            for entry in path.split(separator: ":") {
                let directory = expandUserPath(String(entry), homeDirectory: homeDirectory)
                guard !directory.isEmpty else { continue }
                guard !directories.contains(directory) else { continue }
                directories.append(directory)
            }
        }

        appendPathEntries(from: environment["PATH"])
        appendPathEntries(from: loginShellPath)

        for directory in [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
            "~/bin",
            "~/.local/bin",
        ] {
            let expanded = expandUserPath(directory, homeDirectory: homeDirectory)
            guard !directories.contains(expanded) else { continue }
            directories.append(expanded)
        }

        return directories
    }

    private static let loginShellPath = LoginShellPathCache(resolve: resolveLoginShellPath)

    private static func resolveLoginShellPath() -> String? {
        let shellCandidates = [
            ProcessInfo.processInfo.environment["SHELL"],
            "/bin/zsh",
            "/bin/bash",
        ].compactMap { $0 }

        for shell in shellCandidates where FileManager.default.isExecutableFile(atPath: shell) {
            let process = Process()
            let stdout = Pipe()

            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-l", "-c", "printf %s \"$PATH\""]
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.environment = ProcessInfo.processInfo.environment
            process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

            do {
                try process.run()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { continue }

                let data = stdout.fileHandleForReading.readDataToEndOfFile()
                let path = String(decoding: data, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty {
                    return path
                }
            } catch {
                continue
            }
        }

        return nil
    }

    static func expandUserPath(
        _ path: String,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> String {
        guard path.hasPrefix("~") else {
            return path
        }

        if path == "~" {
            return homeDirectory
        }
        if path.hasPrefix("~/") {
            return homeDirectory + String(path.dropFirst())
        }
        return path
    }
}

/// Keeps the login shell's PATH after the first successful lookup, because each lookup spawns a login shell.
final class LoginShellPathCache: @unchecked Sendable {
    private let resolve: @Sendable () -> String?
    private let lock = NSLock()
    private var cached: String?

    init(resolve: @escaping @Sendable () -> String?) {
        self.resolve = resolve
    }

    func value(refreshing: Bool = false) -> String? {
        lock.withLock {
            if refreshing || cached == nil {
                cached = resolve() ?? cached
            }
            return cached
        }
    }
}

/// Collects a pipe's output as it arrives, so what was read is available even if the pipe never closes.
private final class PipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private let closed = DispatchSemaphore(value: 0)
    private var data = Data()

    init(_ handle: FileHandle) {
        self.handle = handle
        handle.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                closed.signal()
                return
            }
            lock.withLock { data.append(chunk) }
        }
    }

    func finish(by deadline: DispatchTime) -> Data {
        _ = closed.wait(timeout: deadline)
        handle.readabilityHandler = nil
        return lock.withLock { data }
    }
}
