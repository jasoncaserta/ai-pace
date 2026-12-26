import Foundation

struct ClaudeOAuthCredentials: Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Double?
    var subscriptionType: String?
}

enum ClaudeCredentialSource: Sendable, Equatable {
    case file
    case keychain
    case environment
}

enum ClaudeCredentialLoadIssue: Error, Sendable, Equatable {
    case keychainAccessDenied
    case keychainFailure(String)

    var message: String {
        switch self {
        case .keychainAccessDenied:
            return "Claude Keychain access denied."
        case .keychainFailure(let message):
            return message
        }
    }
}

/// Leaves out the underlying error, which could contain login data.
enum ClaudeCredentialSaveError: LocalizedError, Equatable {
    case file
    case keychain

    var errorDescription: String? {
        let destination = self == .file ? "~/.claude/.credentials.json" : "Keychain"
        return "Couldn't save the renewed Claude login to \(destination). AIPace will try again at the next refresh. If you quit first, you may need to log in again."
    }
}

struct ClaudeCredentialResult: @unchecked Sendable {
    var oauth: ClaudeOAuthCredentials
    let source: ClaudeCredentialSource
    var fullData: [String: Any]

    func hasSameTokens(as other: ClaudeCredentialResult) -> Bool {
        oauth.accessToken == other.oauth.accessToken && oauth.refreshToken == other.oauth.refreshToken
    }
}

struct ClaudeCredentialResolution {
    let credentials: ClaudeCredentialResult?
    /// Why Keychain couldn't be read, even if another source supplied the credentials.
    let issue: ClaudeCredentialLoadIssue?
}

/// Remembers an unanswered Keychain prompt so frequent refreshes don't keep opening new ones.
private final class KeychainLookupPause: @unchecked Sendable {
    private let lock = NSLock()
    private var end = Date.distantPast

    var isActive: Bool { lock.withLock { end > .now } }

    func pause(until date: Date) {
        lock.withLock { end = date }
    }
}

struct ClaudeCredentialLoader {
    private let homeDirectory: URL
    private let environment: [String: String]
    private let keychainService: String
    private let securityExecutable: String
    private let keychainLookupTimeout: TimeInterval
    private let keychainRetryDelay: TimeInterval
    private let keychainPause = KeychainLookupPause()
    private let keychainLoadOverride: @Sendable () -> Result<ClaudeCredentialResult?, ClaudeCredentialLoadIssue>?
    private let keychainSaveOverride: (@Sendable (ClaudeCredentialResult) throws -> Void)?
    private static let refreshBufferMs: Double = 5 * 60 * 1000

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        keychainService: String = "Claude Code-credentials",
        securityExecutable: String = "/usr/bin/security",
        // Long enough to type a password into the Keychain prompt.
        keychainLookupTimeout: TimeInterval = 30,
        // Just under the automatic refresh interval, so that refresh isn't skipped.
        keychainRetryDelay: TimeInterval = 240,
        keychainLoadOverride: @autoclosure @escaping @Sendable () -> Result<ClaudeCredentialResult?, ClaudeCredentialLoadIssue>? = nil,
        keychainSaveOverride: (@Sendable (ClaudeCredentialResult) throws -> Void)? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.environment = environment
        self.keychainService = keychainService
        self.securityExecutable = securityExecutable
        self.keychainLookupTimeout = keychainLookupTimeout
        self.keychainRetryDelay = keychainRetryDelay
        self.keychainLoadOverride = keychainLoadOverride
        self.keychainSaveOverride = keychainSaveOverride
    }

    func loadCredentials() -> ClaudeCredentialResult? {
        resolveCredentials().credentials
    }

    func resolveCredentials() -> ClaudeCredentialResolution {
        if let credentials = loadFromFile() {
            return ClaudeCredentialResolution(credentials: credentials, issue: nil)
        }

        let keychainResult = loadFromKeychain()
        if case .success(let credentials) = keychainResult, let credentials {
            return ClaudeCredentialResolution(credentials: credentials, issue: nil)
        }

        let credentials = loadFromEnvironment()
        switch keychainResult {
        case .success:
            return ClaudeCredentialResolution(credentials: credentials, issue: nil)
        case .failure(let issue):
            return ClaudeCredentialResolution(credentials: credentials, issue: issue)
        }
    }

    func renewalDate(_ oauth: ClaudeOAuthCredentials) -> Date? {
        oauth.expiresAt.map { Date(timeIntervalSince1970: ($0 - Self.refreshBufferMs) / 1000) }
    }

    func needsRefresh(_ oauth: ClaudeOAuthCredentials) -> Bool {
        guard let renewal = renewalDate(oauth) else { return true }
        return renewal <= .now
    }

    func saveCredentials(_ result: ClaudeCredentialResult) throws {
        switch result.source {
        case .file:
            do {
                try saveToFile(result)
            } catch {
                throw ClaudeCredentialSaveError.file
            }
        case .keychain:
            do {
                try saveToKeychain(result)
            } catch {
                throw ClaudeCredentialSaveError.keychain
            }
        case .environment:
            return
        }
    }

    private func credentialsFileURL() -> URL {
        homeDirectory.appendingPathComponent(".claude/.credentials.json")
    }

    private func loadFromFile() -> ClaudeCredentialResult? {
        let url = credentialsFileURL()
        guard
            FileManager.default.fileExists(atPath: url.path),
            let data = try? Data(contentsOf: url),
            let object = try? JSONSerialization.jsonObject(with: data),
            let root = object as? [String: Any]
        else {
            return nil
        }
        return makeCredentialResult(from: root, source: .file)
    }

    private func loadFromKeychain() -> Result<ClaudeCredentialResult?, ClaudeCredentialLoadIssue> {
        if let result = keychainLoadOverride() {
            return result
        }
        guard !keychainPause.isActive else {
            return mapKeychainError(.timedOut(""))
        }

        let start = Date()
        do {
            let output = try ProcessRunner.runSync(
                executable: securityExecutable,
                arguments: ["find-generic-password", "-s", keychainService, "-w"],
                input: nil,
                timeout: keychainLookupTimeout,
                currentDirectory: nil
            )

            guard
                let data = output.data(using: .utf8),
                let object = try? JSONSerialization.jsonObject(with: data),
                let root = object as? [String: Any]
            else {
                return .success(nil)
            }

            return .success(makeCredentialResult(from: root, source: .keychain))
        } catch let error as ProcessRunnerError {
            if case .timedOut = error {
                keychainPause.pause(until: start.addingTimeInterval(keychainRetryDelay))
            }
            return mapKeychainError(error)
        } catch {
            return .failure(.keychainFailure("Claude Keychain lookup failed: \(error.localizedDescription)"))
        }
    }

    private func loadFromEnvironment() -> ClaudeCredentialResult? {
        guard let rawToken = environment["CLAUDE_CODE_OAUTH_TOKEN"] else {
            return nil
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            return nil
        }

        return ClaudeCredentialResult(
            oauth: ClaudeOAuthCredentials(accessToken: token, refreshToken: nil, expiresAt: nil, subscriptionType: nil),
            source: .environment,
            fullData: [:]
        )
    }

    private func makeCredentialResult(from root: [String: Any], source: ClaudeCredentialSource) -> ClaudeCredentialResult? {
        guard
            let oauth = root["claudeAiOauth"] as? [String: Any],
            let rawToken = oauth["accessToken"] as? String
        else {
            return nil
        }

        let accessToken = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessToken.isEmpty else {
            return nil
        }

        return ClaudeCredentialResult(
            oauth: ClaudeOAuthCredentials(
                accessToken: accessToken,
                refreshToken: trimmed(oauth["refreshToken"] as? String),
                expiresAt: parseExpiresAt(oauth["expiresAt"]),
                subscriptionType: trimmed(oauth["subscriptionType"] as? String)
            ),
            source: source,
            fullData: root
        )
    }

    private func saveToFile(_ result: ClaudeCredentialResult) throws {
        let url = credentialsFileURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: updatedFullData(for: result), options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    private func saveToKeychain(_ result: ClaudeCredentialResult) throws {
        if let keychainSaveOverride {
            try keychainSaveOverride(result)
            return
        }

        guard let arguments = keychainSaveArguments(root: updatedFullData(for: result)) else {
            throw ClaudeCredentialSaveError.keychain
        }

        _ = try ProcessRunner.runSync(
            executable: securityExecutable,
            arguments: arguments,
            input: nil,
            timeout: 10,
            currentDirectory: nil
        )
    }

    // `security` requires an account, and `-U` updates in place so a failed save keeps the existing login.
    // The JSON stays on one line because `security -w` prints multi-line values as hex.
    func keychainSaveArguments(root: [String: Any], account: String = NSUserName()) -> [String]? {
        guard
            let data = try? JSONSerialization.data(withJSONObject: root),
            let json = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return ["add-generic-password", "-U", "-a", account, "-s", keychainService, "-w", json]
    }

    private func updatedFullData(for result: ClaudeCredentialResult) -> [String: Any] {
        var root = result.fullData
        var oauth = root["claudeAiOauth"] as? [String: Any] ?? [:]
        oauth["accessToken"] = result.oauth.accessToken
        if let refreshToken = result.oauth.refreshToken {
            oauth["refreshToken"] = refreshToken
        }
        if let expiresAt = result.oauth.expiresAt {
            oauth["expiresAt"] = expiresAt
        }
        if let subscriptionType = result.oauth.subscriptionType {
            oauth["subscriptionType"] = subscriptionType
        }
        root["claudeAiOauth"] = oauth
        return root
    }

    private func parseExpiresAt(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            return number.doubleValue
        case let string as String:
            return Double(string)
        default:
            return nil
        }
    }

    private func trimmed(_ value: String?) -> String? {
        guard let value else {
            return nil
        }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func mapKeychainError(_ error: ProcessRunnerError) -> Result<ClaudeCredentialResult?, ClaudeCredentialLoadIssue> {
        if case .timedOut = error {
            return .failure(.keychainFailure("Claude Keychain lookup timed out. AIPace will try again in a few minutes. If macOS asks for access, choose Always Allow."))
        }
        guard case .terminated(_, let output) = error else {
            return .failure(.keychainFailure(error.localizedDescription))
        }

        let normalized = output.lowercased()
        if normalized.contains("could not be found in the keychain") || normalized.contains("item could not be found") {
            return .success(nil)
        }

        if normalized.contains("user interaction is not allowed")
            || normalized.contains("authorization was denied")
            || normalized.contains("user canceled")
            || normalized.contains("user cancelled") {
            return .failure(.keychainAccessDenied)
        }

        let message = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if message.isEmpty {
            return .failure(.keychainFailure("Claude Keychain lookup failed."))
        }
        return .failure(.keychainFailure("Claude Keychain lookup failed: \(message)"))
    }
}
