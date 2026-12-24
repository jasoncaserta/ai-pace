import Foundation

struct CodexProbe: Sendable {
    private let appServer = CodexAppServer()

    func fetch() async -> ProviderSnapshot {
        do {
            let limits = try await fetchRateLimits()
            return ProviderSnapshot(
                provider: .codex,
                fiveHour: limits.window(.fiveHour),
                weekly: limits.window(.weekly),
                detail: limits.planType.map { "Plan: \($0)" }
            )
        } catch {
            return ProviderSnapshot(
                provider: .codex,
                fiveHour: UsageWindow(kind: .fiveHour, usedPercentage: nil, resetsAt: nil, message: error.localizedDescription),
                weekly: UsageWindow(kind: .weekly, usedPercentage: nil, resetsAt: nil, message: error.localizedDescription),
                detail: nil
            )
        }
    }

    private func fetchRateLimits() async throws -> CodexRateLimits {
        guard let executable = ProcessRunner.which("codex") else {
            throw ProcessRunnerError.executableNotFound("codex")
        }

        let payload = try await appServer.readRateLimits(executable: executable)
        guard
            let result = payload["result"] as? [String: Any],
            let rateLimits = result["rateLimits"] as? [String: Any]
        else {
            throw ProcessRunnerError.invalidResponse("Codex rate limit response was missing result.rateLimits.")
        }

        return CodexRateLimits(
            primary: parseWindow(rateLimits["primary"]),
            secondary: parseWindow(rateLimits["secondary"]),
            planType: rateLimits["planType"] as? String
        )
    }

    func parseWindow(_ value: Any?) -> CodexRateLimitWindow? {
        guard let window = value as? [String: Any] else {
            return nil
        }
        guard let usedPercent = numericValue(window["usedPercent"]) else {
            return nil
        }
        let resetsAt = numericValue(window["resetsAt"]).map(Date.init(timeIntervalSince1970:))
        let duration = numericValue(window["windowDurationMins"]).flatMap { $0 > 0 ? $0 * 60 : nil }
        return CodexRateLimitWindow(usedPercent: usedPercent, resetsAt: resetsAt, duration: duration)
    }

    func numericValue(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number.isFinite ? number : nil
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            return number.doubleValue.isFinite ? number.doubleValue : nil
        case let string as String:
            return Double(string).flatMap { $0.isFinite ? $0 : nil }
        default:
            return nil
        }
    }
}

enum CodexConnectionError: LocalizedError {
    case closed(Int)
    case timedOut

    var errorDescription: String? {
        switch self {
        case .closed(let id):
            return "Codex app-server closed before returning response id \(id)."
        case .timedOut:
            return "Codex app-server request timed out."
        }
    }
}

/// Keeps one `codex app-server` running across refreshes, because launching the binary reads a lot from disk.
/// The server exits by itself when its stdin closes, so it never outlives the app.
actor CodexAppServer {
    private struct Session {
        let process: Process
        let stdin: FileHandle
        let lines: AsyncStream<String>
        let endLines: @Sendable () -> Void
        let identity: [String]
        let startedAt = ContinuousClock.now
        var lastRequestID = 1
        var isInitialized = false
    }

    private let requestTimeout: Duration
    private let maximumAge: Duration
    private let codexHome: URL
    private var session: Session?

    /// `maximumAge` limits how long a login change can go unnoticed when Codex keeps its login in Keychain.
    init(
        requestTimeout: Duration = .seconds(20),
        maximumAge: Duration = .seconds(3600),
        codexHome: URL = CodexAppServer.defaultCodexHome
    ) {
        self.requestTimeout = requestTimeout
        self.maximumAge = maximumAge
        self.codexHome = codexHome
    }

    static var defaultCodexHome: URL {
        ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    private var authFile: String {
        codexHome.appendingPathComponent("auth.json").path
    }

    func readRateLimits(executable: String) async throws -> sending [String: Any] {
        // A Codex update, different login or config change needs a fresh server.
        let identity = [
            URL(fileURLWithPath: executable).resolvingSymlinksInPath().path,
            modificationDate(of: executable),
            modificationDate(of: authFile),
            modificationDate(of: codexHome.appendingPathComponent("config.toml").path),
        ]
        if let session,
           !session.process.isRunning
            || session.identity != identity
            || ContinuousClock.now - session.startedAt >= maximumAge {
            stop()
        }

        let isReused = session != nil
        do {
            return try await requestRateLimits(executable: executable, identity: identity)
        } catch where isReused && !Task.isCancelled && !(error is ProcessRunnerError) {
            return try await requestRateLimits(executable: executable, identity: identity)
        }
    }

    private func requestRateLimits(executable: String, identity: [String]) async throws -> sending [String: Any] {
        do {
            if session == nil {
                let started = try start(executable: executable, identity: identity)
                session = started
                try writeJSONLine([
                    "jsonrpc": "2.0",
                    "id": 1,
                    "method": "initialize",
                    "params": [
                        "clientInfo": [
                            "name": "aipace",
                            "version": "0.1.0",
                        ],
                    ],
                ], to: started.stdin)
                _ = try await response(withID: 1, from: started)
                try writeJSONLine([
                    "jsonrpc": "2.0",
                    "method": "initialized",
                    "params": [:],
                ], to: started.stdin)
                session?.isInitialized = true
            }

            session?.lastRequestID += 1
            guard let session else {
                throw ProcessRunnerError.invalidResponse("Codex app-server is not running.")
            }
            try writeJSONLine([
                "jsonrpc": "2.0",
                "id": session.lastRequestID,
                "method": "account/rateLimits/read",
                "params": [:],
            ], to: session.stdin)
            return try await response(withID: session.lastRequestID, from: session)
        } catch {
            // An error reply comes from a working server, so keep it. Without auth.json, though,
            // a later login couldn't be noticed, so start fresh next time.
            let isErrorReply = error is ProcessRunnerError && session?.isInitialized == true
            if !isErrorReply || !FileManager.default.fileExists(atPath: authFile) {
                stop()
            }
            throw error
        }
    }

    private func start(executable: String, identity: [String]) throws -> Session {
        let process = Process()
        let stdin = Pipe()
        let stdout = Pipe()

        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-s", "read-only", "-a", "never", "app-server"]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.environment = ProcessRunner.environment()

        // Writing to a server that has died should throw instead of killing the app with SIGPIPE.
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        try process.run()
        let (lines, endLines) = lineStream(from: stdout.fileHandleForReading)
        return Session(
            process: process,
            stdin: stdin.fileHandleForWriting,
            lines: lines,
            endLines: endLines,
            identity: identity
        )
    }

    private func response(withID id: Int, from session: Session) async throws -> sending [String: Any] {
        // Ends the read below even if the server ignores being terminated.
        let timeout = Task { [endLines = session.endLines, requestTimeout] in
            guard (try? await Task.sleep(for: requestTimeout)) != nil else {
                return false
            }
            endLines()
            return true
        }
        defer { timeout.cancel() }
        do {
            return try await readResponse(withID: id, from: session.lines)
        } catch let error as CodexConnectionError {
            timeout.cancel()
            throw await timeout.value ? .timedOut : error
        }
    }

    private func stop() {
        if let process = session?.process, process.isRunning {
            process.terminate()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        session = nil
    }

    private func modificationDate(of path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let date = try? FileManager.default.attributesOfItem(atPath: resolved)[.modificationDate] as? Date
        return date.map { "\($0.timeIntervalSince1970)" } ?? ""
    }
}

private func lineStream(from handle: FileHandle) -> (lines: AsyncStream<String>, end: @Sendable () -> Void) {
    let (lines, continuation) = AsyncStream.makeStream(of: String.self)
    // The handler is only ever called serially, so the buffer needs no lock.
    nonisolated(unsafe) var buffer = Data()
    continuation.onTermination = { _ in handle.readabilityHandler = nil }
    handle.readabilityHandler = { handle in
        let data = handle.availableData
        guard !data.isEmpty else {
            continuation.finish()
            return
        }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            continuation.yield(String(decoding: buffer[..<newline], as: UTF8.self))
            buffer.removeSubrange(...newline)
        }
    }
    return (lines, { continuation.finish() })
}

struct CodexRateLimits {
    let primary: CodexRateLimitWindow?
    let secondary: CodexRateLimitWindow?
    let planType: String?

    /// Some plans return only a weekly limit, as the primary one, so go by the length when there is one.
    func window(_ kind: UsageWindowKind) -> UsageWindow {
        func matches(_ limit: CodexRateLimitWindow?, default defaultKind: UsageWindowKind) -> Bool {
            guard let limit else { return false }
            return (limit.duration.map { $0 > 24 * 60 * 60 ? .weekly : .fiveHour } ?? defaultKind) == kind
        }

        let limit = matches(primary, default: .fiveHour) ? primary : matches(secondary, default: .weekly) ? secondary : nil
        return UsageWindow(
            kind: kind,
            usedPercentage: limit?.usedPercent,
            resetsAt: limit?.resetsAt,
            message: limit == nil ? "No \(kind == .fiveHour ? "5h" : "weekly") limit returned." : nil,
            duration: limit?.duration
        )
    }
}

struct CodexRateLimitWindow: Sendable, Equatable {
    let usedPercent: Double
    let resetsAt: Date?
    let duration: TimeInterval?
}

func writeJSONLine(_ object: [String: Any], to handle: FileHandle) throws {
    let data = try JSONSerialization.data(withJSONObject: object)
    try handle.write(contentsOf: data + [0x0A])
}

func readResponse<S: AsyncSequence>(
    withID id: Int,
    from lines: S
) async throws -> sending [String: Any] where S.Element == String {
    for try await line in lines {
        guard !line.isEmpty, let data = line.data(using: .utf8) else {
            continue
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }

        guard let lineID = integerValue(json["id"]), lineID == id else {
            continue
        }

        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            throw ProcessRunnerError.invalidResponse(message)
        }
        return json
    }
    throw CodexConnectionError.closed(id)
}

func integerValue(_ value: Any?) -> Int? {
    switch value {
    case let number as Int:
        return number
    case let number as NSNumber:
        return number.intValue
    case let string as String:
        return Int(string)
    default:
        return nil
    }
}
