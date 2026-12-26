import Foundation

struct ClaudeProbe: Sendable {
    private let credentialLoader: ClaudeCredentialLoader
    private let accountInfoResolver: ClaudeAccountInfoResolver
    let t3CacheURL: URL
    let t3LogsURL: URL
    private let apiClient: ClaudeAPIClient
    private let usageRequests = ClaudeUsageRequests()
    private let unsavedLogin = UnsavedClaudeLogin()
    let t3Match = T3AccountMatch()

    init(
        credentialLoader: ClaudeCredentialLoader = ClaudeCredentialLoader(),
        accountInfoResolver: ClaudeAccountInfoResolver = ClaudeAccountInfoResolver(),
        t3CacheURL: URL = T3ClaudeUsage.cacheURL,
        t3LogsURL: URL = T3LiveClaudeUsage.logsURL,
        apiClient: ClaudeAPIClient = ClaudeAPIClient()
    ) {
        self.credentialLoader = credentialLoader
        self.accountInfoResolver = accountInfoResolver
        self.t3CacheURL = t3CacheURL
        self.t3LogsURL = t3LogsURL
        self.apiClient = apiClient
    }

    func fetch() async -> ProviderSnapshot {
        await fetch(usageBlockedUntil: nil)
    }

    func fetch(usageBlockedUntil: Date?) async -> ProviderSnapshot {
        var saveWarning = await unsavedLogin.warning
        var loginRenewalAt: Date?
        do {
            let accountInfo = accountInfoResolver.resolve()
            let resolution = credentialLoader.resolveCredentials()

            guard var credentials = resolution.credentials else {
                if let issue = resolution.issue {
                    throw ProcessRunnerError.invalidResponse(issue.message)
                }
                if let statusData = try? await apiClient.fetchStatus(), statusData.loggedIn == true {
                    throw ProcessRunnerError.invalidResponse("Claude is logged in, but credentials could not be read from file, Keychain, or environment.")
                }
                throw ProcessRunnerError.invalidResponse("Claude credentials not found.")
            }

            var stored = credentials
            if let renewed = await unsavedLogin.login(replacing: stored) {
                credentials.oauth = renewed
                await save(credentials, replacing: &stored)
            }
            saveWarning = await unsavedLogin.warning

            if credentialLoader.needsRefresh(credentials.oauth) {
                if credentials.source == .environment {
                    // setup-token style credentials have no refresh flow; use them as-is
                } else if credentials.oauth.refreshToken != nil {
                    credentials = try await renew(credentials, replacing: &stored)
                    saveWarning = await unsavedLogin.warning
                } else {
                    throw ProcessRunnerError.invalidResponse("Claude session expired; log in again.")
                }
            }

            if credentials.source != .environment, credentials.oauth.refreshToken != nil {
                loginRenewalAt = credentialLoader.renewalDate(credentials.oauth)
            }
            // Keep renewal independent of which app owns the usage request.
            if credentials.source != .environment, var shared = await sharedUsage(for: accountInfo) {
                shared.loginRenewalAt = loginRenewalAt
                shared.warning = [saveWarning, shared.warning].compactMap { $0 }.joined(separator: " ").nilIfEmpty
                return shared
            }
            if let usageBlockedUntil { throw UsageRateLimit(retryAt: usageBlockedUntil) }
            let usage: ClaudeUsageResponse
            do {
                usage = try await usageRequests.fetch(credentials.oauth.accessToken, using: apiClient)
            } catch let error as ProcessRunnerError {
                if shouldRetryAfterAuthenticationError(error),
                   credentials.source != .environment,
                   credentials.oauth.refreshToken != nil {
                    credentials = try await renew(credentials, replacing: &stored)
                    saveWarning = await unsavedLogin.warning
                    loginRenewalAt = credentialLoader.renewalDate(credentials.oauth)
                    usage = try await usageRequests.fetch(credentials.oauth.accessToken, using: apiClient)
                } else if shouldRetryAfterAuthenticationError(error), credentials.source == .environment, let issue = resolution.issue {
                    // The token was only a fallback, so report why the real login couldn't be read.
                    throw ProcessRunnerError.invalidResponse(issue.message)
                } else {
                    throw error
                }
            }
            return ProviderSnapshot(
                provider: .claude,
                fiveHour: UsageWindow(
                    kind: .fiveHour,
                    usedPercentage: usage.fiveHour?.utilization,
                    resetsAt: parseISODate(usage.fiveHour?.resetsAt),
                    message: usage.fiveHour == nil ? "No 5h limit returned." : nil
                ),
                weekly: UsageWindow(
                    kind: .weekly,
                    usedPercentage: usage.sevenDay?.utilization,
                    resetsAt: parseISODate(usage.sevenDay?.resetsAt),
                    message: usage.sevenDay == nil ? "No weekly limit returned." : nil
                ),
                detail: detailText(from: credentials, accountInfo: accountInfo),
                warning: saveWarning,
                loginRenewalAt: loginRenewalAt
            )
        } catch {
            var failure = ProviderSnapshot.failure(.claude, error: error, warning: saveWarning)
            failure.loginRenewalAt = loginRenewalAt
            return failure
        }
    }

    private func renew(
        _ credentials: ClaudeCredentialResult,
        replacing stored: inout ClaudeCredentialResult
    ) async throws -> ClaudeCredentialResult {
        var renewed = try await apiClient.refreshToken(credentials)
        // The stored login may have changed during the request, such as after logging in again.
        let resolution = credentialLoader.resolveCredentials()
        if stored.source == .keychain, resolution.issue != nil {
            // Saving now could overwrite a newer login, so keep this one for the next fetch.
            await unsavedLogin.keep(
                renewed.oauth, replacing: stored, warning: ClaudeCredentialSaveError.keychain.localizedDescription)
            return renewed
        }
        if let latest = resolution.credentials, latest.source == stored.source {
            guard latest.hasSameTokens(as: stored) else {
                await unsavedLogin.clear()
                stored = latest
                return latest
            }
            renewed.fullData = latest.fullData
        }
        await save(renewed, replacing: &stored)
        return renewed
    }

    /// If the save fails, the login is kept in memory for the next fetch.
    private func save(_ credentials: ClaudeCredentialResult, replacing stored: inout ClaudeCredentialResult) async {
        do {
            try credentialLoader.saveCredentials(credentials)
        } catch {
            await unsavedLogin.keep(credentials.oauth, replacing: stored, warning: error.localizedDescription)
            return
        }
        await unsavedLogin.clear()
        stored = credentials
    }

    static func liveFetchStatus() async throws -> ClaudeAuthStatus {
        let output = try await ProcessRunner.run(
            executable: "claude",
            arguments: ["auth", "status", "--json"],
            timeout: 10
        )
        return try JSONDecoder().decode(ClaudeAuthStatus.self, from: Data(output.utf8))
    }

    static func liveRefreshToken(
        _ credentials: ClaudeCredentialResult
    ) async throws -> ClaudeCredentialResult {
        guard let refreshToken = credentials.oauth.refreshToken else {
            return credentials
        }

        var request = URLRequest(url: URL(string: "https://platform.claude.com/v1/oauth/token")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": "9d1c250a-e61b-44d9-88ed-5944d1962f5e",
            "scope": "user:profile user:inference user:sessions:claude_code",
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProcessRunnerError.invalidResponse("Claude refresh endpoint returned an invalid response.")
        }

        if http.statusCode == 400 || http.statusCode == 401 {
            if let payload = try? JSONDecoder().decode(ClaudeRefreshErrorResponse.self, from: data),
               payload.error == "invalid_grant" {
                throw ProcessRunnerError.invalidResponse("Claude session expired; log in again.")
            }
            throw ProcessRunnerError.invalidResponse("Claude session expired; log in again.")
        }

        guard (200 ..< 300).contains(http.statusCode) else {
            throw ProcessRunnerError.invalidResponse("Claude token refresh failed with HTTP \(http.statusCode).")
        }

        let payload = try JSONDecoder().decode(ClaudeRefreshResponse.self, from: data)
        guard let accessToken = payload.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines), !accessToken.isEmpty else {
            throw ProcessRunnerError.invalidResponse("Claude token refresh returned no access token.")
        }

        var updated = credentials
        updated.oauth.accessToken = accessToken
        if let refreshToken = payload.refreshToken {
            updated.oauth.refreshToken = refreshToken
        }
        if let expiresIn = payload.expiresIn {
            updated.oauth.expiresAt = Date().timeIntervalSince1970 * 1000 + Double(expiresIn) * 1000
        }
        return updated
    }

    static func liveFetchUsage(with accessToken: String) async throws -> ClaudeUsageResponse {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("Bearer \(accessToken.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("AIPace", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw ProcessRunnerError.invalidResponse("Claude usage endpoint returned an invalid response.")
            }

            switch http.statusCode {
            case 200 ..< 300:
                return try JSONDecoder().decode(ClaudeUsageResponse.self, from: data)
            case 429:
                let retry = http.value(forHTTPHeaderField: "Retry-After")
                throw UsageRateLimit(retryAt: UsageRateLimit.retryDate(retry))
            case 401, 403:
                throw ProcessRunnerError.invalidResponse("Claude authentication failed.")
            default:
                throw ProcessRunnerError.invalidResponse("Claude usage endpoint returned HTTP \(http.statusCode).")
            }
        } catch let limit as UsageRateLimit {
            throw limit
        } catch let error as ProcessRunnerError {
            throw error
        } catch {
            throw ProcessRunnerError.invalidResponse("Claude usage request failed: \(error.localizedDescription)")
        }
    }

    func parseISODate(_ isoString: String?) -> Date? {
        guard let isoString else {
            return nil
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: isoString) {
            return date
        }

        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: isoString)
    }

    func detailText(from credentials: ClaudeCredentialResult, accountInfo: ClaudeAccountInfo?) -> String? {
        let tier = credentials.oauth.subscriptionType
            .map(formatSubscriptionType(_:))
        let identity = accountInfo?.displayName ?? accountInfo?.email ?? accountInfo?.organizationName

        return [tier, identity].compactMap { $0 }.joined(separator: " · ").nilIfEmpty
    }

    func formatSubscriptionType(_ raw: String) -> String {
        switch raw.lowercased() {
        case "claude_max", "max":
            return "Max"
        case "claude_pro", "pro":
            return "Pro"
        case "api", "claude_api":
            return "API"
        default:
            return raw
        }
    }

    func shouldRetryAfterAuthenticationError(_ error: ProcessRunnerError) -> Bool {
        guard case .invalidResponse(let message) = error else {
            return false
        }
        return message == "Claude authentication failed."
    }
}

/// Holds a renewed login that couldn't be saved, because renewing can invalidate the stored one.
private actor UnsavedClaudeLogin {
    private var renewed: ClaudeOAuthCredentials?
    private var replaced: ClaudeCredentialResult?
    private(set) var warning: String?

    func keep(_ renewed: ClaudeOAuthCredentials, replacing stored: ClaudeCredentialResult, warning: String) {
        self.renewed = renewed
        replaced = stored
        self.warning = warning
    }

    func clear() {
        renewed = nil
        replaced = nil
        warning = nil
    }

    /// Returns nothing once the stored login has changed, such as after logging in again.
    func login(replacing stored: ClaudeCredentialResult) -> ClaudeOAuthCredentials? {
        guard let replaced, stored.source == replaced.source else {
            return nil
        }
        guard stored.hasSameTokens(as: replaced) else {
            clear()
            return nil
        }
        return renewed
    }
}

// Only pause usage requests. The login may still need to be renewed.
actor ClaudeUsageRequests {
    private var limit: UsageRateLimit?

    func fetch(_ token: String, using client: ClaudeAPIClient, now: Date = .now) async throws -> ClaudeUsageResponse {
        if let limit, let retryAt = limit.retryAt, retryAt > now { throw limit }
        limit = nil
        do {
            return try await client.fetchUsage(token)
        } catch let error as UsageRateLimit {
            limit = error
            throw error
        }
    }
}

struct ClaudeAPIClient: Sendable {
    let fetchStatus: @Sendable () async throws -> ClaudeAuthStatus
    let refreshToken: @Sendable (ClaudeCredentialResult) async throws -> ClaudeCredentialResult
    let fetchUsage: @Sendable (String) async throws -> ClaudeUsageResponse

    init(
        fetchStatus: @escaping @Sendable () async throws -> ClaudeAuthStatus = ClaudeProbe.liveFetchStatus,
        refreshToken: @escaping @Sendable (ClaudeCredentialResult) async throws -> ClaudeCredentialResult = ClaudeProbe.liveRefreshToken,
        fetchUsage: @escaping @Sendable (String) async throws -> ClaudeUsageResponse = ClaudeProbe.liveFetchUsage(with:)
    ) {
        self.fetchStatus = fetchStatus
        self.refreshToken = refreshToken
        self.fetchUsage = fetchUsage
    }
}

struct ClaudeAuthStatus: Decodable, Sendable {
    let loggedIn: Bool?
}

struct ClaudeUsageResponse: Decodable, Sendable {
    let fiveHour: ClaudeQuotaData?
    let sevenDay: ClaudeQuotaData?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
    }
}

struct ClaudeQuotaData: Decodable, Sendable {
    let utilization: Double?
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }
}

struct ClaudeRefreshResponse: Decodable, Sendable {
    let accessToken: String?
    let refreshToken: String?
    let expiresIn: Int?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
    }
}

struct ClaudeRefreshErrorResponse: Decodable, Sendable {
    let error: String?
}

extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
