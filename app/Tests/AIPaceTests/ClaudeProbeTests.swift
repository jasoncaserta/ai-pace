import Foundation
import Testing
@testable import AIPace

struct ClaudeProbeTests {
    @Test
    func restoredCooldownStillAllowsLoginRenewal() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLogin("old", expired: true, in: home.appendingPathComponent(".claude"))
        let loader = ClaudeCredentialLoader(homeDirectory: home, environment: [:], keychainLoadOverride: .success(nil))
        let renewals = ProbeCounter()
        let probe = makeRenewingProbe(loader: loader, homeDirectory: home, refreshes: renewals)
        let retry = Date().addingTimeInterval(900)
        let result = await probe.fetch(usageBlockedUntil: retry)
        #expect(await renewals.value() == 1)
        #expect(result.retryAt == retry)
        #expect(result.fiveHour.usedPercentage == nil)
    }

    @Test
    func respectsRetryAfterAndResumesUsageRequests() async throws {
        let requests = ClaudeUsageRequests()
        let calls = ProbeCounter()
        let now = Date()
        let retry = now.addingTimeInterval(3000)
        let client = ClaudeAPIClient(fetchUsage: { _ in
            await calls.increment()
            if await calls.value() == 1 { throw UsageRateLimit(retryAt: retry) }
            return ClaudeUsageResponse(fiveHour: ClaudeQuotaData(utilization: 2, resetsAt: nil), sevenDay: nil)
        })
        for date in [now, retry.addingTimeInterval(-1)] {
            await #expect(throws: UsageRateLimit.self) {
                try await requests.fetch("token", using: client, now: date)
            }
        }
        #expect(await calls.value() == 1)
        let usage = try await requests.fetch("token", using: client, now: retry)
        #expect(usage.fiveHour?.utilization == 2)
    }

    @Test
    func rateLimitedProbeReportsRetryTimeWithoutUsage() async throws {
        let home = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        try writeLogin("token", expired: false, in: home.appendingPathComponent(".claude"))
        let retry = Date().addingTimeInterval(3000)
        let probe = ClaudeProbe(
            credentialLoader: ClaudeCredentialLoader(homeDirectory: home, environment: [:], keychainLoadOverride: .success(nil)),
            accountInfoResolver: ClaudeAccountInfoResolver(configURL: home.appendingPathComponent(".missing")),
            apiClient: ClaudeAPIClient(fetchUsage: { _ in throw UsageRateLimit(retryAt: retry) })
        )
        let snapshot = await probe.fetch()
        #expect(snapshot.isRateLimited)
        #expect(snapshot.loginRenewalAt != nil)
        #expect(snapshot.warning?.contains(retry.formatted(date: .omitted, time: .shortened)) == true)
        #expect(snapshot.fiveHour.usedPercentage == nil)
    }

    @Test
    func fetchReturnsUsageSnapshotAndDetailText() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }

        let credentialsURL = homeDirectory.appendingPathComponent(".claude/.credentials.json")
        try FileManager.default.createDirectory(at: credentialsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(
            """
            {
              "claudeAiOauth": {
                "accessToken": "token",
                "refreshToken": "refresh",
                "expiresAt": 9999999999999,
                "subscriptionType": "claude_max"
              }
            }
            """.utf8
        ).write(to: credentialsURL)

        let configURL = homeDirectory.appendingPathComponent(".claude.json")
        try Data(
            """
            {
              "oauthAccount": {
                "displayName": "Ada Lovelace"
              }
            }
            """.utf8
        ).write(to: configURL)

        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: [:],
            keychainLoadOverride: .success(nil)
        )
        let resolver = ClaudeAccountInfoResolver(configURL: configURL)
        let apiClient = ClaudeAPIClient(
            fetchStatus: { ClaudeAuthStatus(loggedIn: nil) },
            refreshToken: { credentials in
                Issue.record("refreshToken should not be called for fresh credentials")
                return credentials
            },
            fetchUsage: { _ in
                ClaudeUsageResponse(
                    fiveHour: ClaudeQuotaData(utilization: 25, resetsAt: "2026-04-06T12:00:00Z"),
                    sevenDay: ClaudeQuotaData(utilization: 60, resetsAt: "2026-04-12T12:00:00Z")
                )
            }
        )

        let snapshot = await ClaudeProbe(
            credentialLoader: loader,
            accountInfoResolver: resolver,
            apiClient: apiClient
        ).fetch()

        #expect(snapshot.provider == .claude)
        #expect(snapshot.loginRenewalAt == Date(timeIntervalSince1970: (9999999999999 - 300000) / 1000.0))
        #expect(snapshot.fiveHour.usedPercentage == 25)
        #expect(snapshot.weekly.usedPercentage == 60)
        #expect(snapshot.detail == "Max · Ada Lovelace")
        #expect(snapshot.fiveHour.message == nil)
        #expect(snapshot.weekly.message == nil)
    }

    @Test
    func fetchReportsLoggedInWhenCredentialsCannotBeRead() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }

        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: [:],
            keychainLoadOverride: .success(nil)
        )
        let apiClient = ClaudeAPIClient(
            fetchStatus: { ClaudeAuthStatus(loggedIn: true) },
            refreshToken: { credentials in credentials },
            fetchUsage: { _ in
                Issue.record("fetchUsage should not be called when credentials are missing")
                return ClaudeUsageResponse(fiveHour: nil, sevenDay: nil)
            }
        )

        let snapshot = await ClaudeProbe(
            credentialLoader: loader,
            accountInfoResolver: ClaudeAccountInfoResolver(configURL: homeDirectory.appendingPathComponent(".missing")),
            apiClient: apiClient
        ).fetch()

        #expect(snapshot.fiveHour.message == "Claude is logged in, but credentials could not be read from file, Keychain, or environment.")
        #expect(snapshot.weekly.message == snapshot.fiveHour.message)
    }

    @Test
    func fetchRetriesAfterAuthenticationFailureForRefreshableCredentials() async throws {
        actor State {
            var usageTokens: [String] = []
            var refreshCalls = 0

            func recordUsageToken(_ token: String) -> Int {
                usageTokens.append(token)
                return usageTokens.count
            }

            func recordRefresh() {
                refreshCalls += 1
            }
        }

        let state = State()
        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }

        let credentialsURL = homeDirectory.appendingPathComponent(".claude/.credentials.json")
        try FileManager.default.createDirectory(at: credentialsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(
            """
            {
              "claudeAiOauth": {
                "accessToken": "old-token",
                "refreshToken": "refresh-token",
                "expiresAt": 9999999999999
              }
            }
            """.utf8
        ).write(to: credentialsURL)

        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: [:],
            keychainLoadOverride: .success(nil)
        )
        let apiClient = ClaudeAPIClient(
            fetchStatus: { ClaudeAuthStatus(loggedIn: nil) },
            refreshToken: { credentials in
                await state.recordRefresh()
                var updated = credentials
                updated.oauth.accessToken = "new-token"
                return updated
            },
            fetchUsage: { token in
                let call = await state.recordUsageToken(token)
                if call == 1 {
                    throw ProcessRunnerError.invalidResponse("Claude authentication failed.")
                }
                return ClaudeUsageResponse(
                    fiveHour: ClaudeQuotaData(utilization: 30, resetsAt: "2026-04-06T12:00:00Z"),
                    sevenDay: ClaudeQuotaData(utilization: 55, resetsAt: "2026-04-12T12:00:00Z")
                )
            }
        )

        let snapshot = await ClaudeProbe(
            credentialLoader: loader,
            accountInfoResolver: ClaudeAccountInfoResolver(configURL: homeDirectory.appendingPathComponent(".missing")),
            apiClient: apiClient
        ).fetch()

        #expect(snapshot.fiveHour.usedPercentage == 30)
        #expect(snapshot.weekly.usedPercentage == 55)
        let usageTokens = await state.usageTokens
        let refreshCalls = await state.refreshCalls
        #expect(usageTokens == ["old-token", "new-token"])
        #expect(refreshCalls == 1)
    }

    @Test
    func failedFileSaveKeepsRenewedLoginUntilItCanBeSaved() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        let claudeDirectory = homeDirectory.appendingPathComponent(".claude")
        defer {
            try? setWritable(true, claudeDirectory)
            try? FileManager.default.removeItem(at: homeDirectory)
        }
        try writeLogin("old", expired: true, in: claudeDirectory)
        let loader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(nil))
        let refreshes = ProbeCounter()
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: refreshes)

        try setWritable(false, claudeDirectory)
        let failed = await probe.fetch()

        #expect(failed.fiveHour.usedPercentage == 30)
        #expect(failed.warning == ClaudeCredentialSaveError.file.localizedDescription)
        #expect(loader.loadCredentials()?.oauth.refreshToken == "old-refresh")

        try setWritable(true, claudeDirectory)
        let recovered = await probe.fetch()

        #expect(recovered.fiveHour.usedPercentage == 30)
        #expect(recovered.warning == nil)
        #expect(await refreshes.value() == 1)
        let freshLoader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(nil))
        #expect(freshLoader.loadCredentials()?.oauth.accessToken == "renewed-1")
        #expect(freshLoader.loadCredentials()?.oauth.refreshToken == "renewed-1-refresh")
    }

    @Test
    func newLoginReplacesUnsavedRenewedLogin() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        let claudeDirectory = homeDirectory.appendingPathComponent(".claude")
        defer {
            try? setWritable(true, claudeDirectory)
            try? FileManager.default.removeItem(at: homeDirectory)
        }
        try writeLogin("old", expired: true, in: claudeDirectory)
        let loader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(nil))
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: ProbeCounter())

        try setWritable(false, claudeDirectory)
        #expect(await probe.fetch().warning != nil)

        try setWritable(true, claudeDirectory)
        try writeLogin("new", expired: false, in: claudeDirectory)

        #expect(await probe.fetch().warning == nil)
        #expect(loader.loadCredentials()?.oauth.accessToken == "new")
    }

    @Test
    func failedKeychainSaveIsReportedAndRetried() async throws {
        final class Keychain: @unchecked Sendable {
            var fails = true
            var stored = ClaudeCredentialResult(
                oauth: ClaudeOAuthCredentials(accessToken: "old", refreshToken: "old-refresh", expiresAt: 0, subscriptionType: nil),
                source: .keychain,
                fullData: [:]
            )
        }

        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }
        let keychain = Keychain()
        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: [:],
            keychainLoadOverride: .success(keychain.stored),
            keychainSaveOverride: { result in
                if keychain.fails {
                    throw ProcessRunnerError.terminated(1, "failed to save \(result.oauth.accessToken)")
                }
                keychain.stored = result
            }
        )
        let refreshes = ProbeCounter()
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: refreshes)

        let failed = await probe.fetch()

        #expect(failed.fiveHour.usedPercentage == 30)
        #expect(failed.warning == ClaudeCredentialSaveError.keychain.localizedDescription)
        #expect(failed.warning?.contains("renewed-1") == false)
        #expect(loader.loadCredentials()?.oauth.refreshToken == "old-refresh")

        keychain.fails = false
        #expect(await probe.fetch().warning == nil)
        #expect(await refreshes.value() == 1)
        let freshLoader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(keychain.stored))
        #expect(freshLoader.loadCredentials()?.oauth.refreshToken == "renewed-1-refresh")
    }

    @Test
    func saveWarningStaysWhileStoredLoginCannotBeRead() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        let claudeDirectory = homeDirectory.appendingPathComponent(".claude")
        defer {
            try? setWritable(true, claudeDirectory)
            try? FileManager.default.removeItem(at: homeDirectory)
        }
        try writeLogin("old", expired: true, in: claudeDirectory)
        let loader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(nil))
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: ProbeCounter())
        try setWritable(false, claudeDirectory)
        _ = await probe.fetch()

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: claudeDirectory.path)
        let unreadable = await probe.fetch()

        #expect(unreadable.fiveHour.usedPercentage == nil)
        #expect(unreadable.warning == ClaudeCredentialSaveError.file.localizedDescription)

        try setWritable(true, claudeDirectory)
        #expect(await probe.fetch().warning == nil)
        #expect(loader.loadCredentials()?.oauth.accessToken == "renewed-1")
    }

    @Test
    func loginChangedDuringRenewalIsNotOverwritten() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }
        let claudeDirectory = homeDirectory.appendingPathComponent(".claude")
        try writeLogin("old", expired: true, in: claudeDirectory)
        let loader = ClaudeCredentialLoader(homeDirectory: homeDirectory, environment: [:], keychainLoadOverride: .success(nil))
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: ProbeCounter()) {
            try writeLogin("new", expired: false, in: claudeDirectory)
        }

        let snapshot = await probe.fetch()

        #expect(snapshot.fiveHour.usedPercentage == 30)
        #expect(snapshot.warning == nil)
        #expect(loader.loadCredentials()?.oauth.accessToken == "new")
    }

    @Test(arguments: [[:], ["CLAUDE_CODE_OAUTH_TOKEN": "env-token"]])
    func renewedLoginIsKeptWhenKeychainCannotBeReadAgain(environment: [String: String]) async throws {
        final class Keychain: @unchecked Sendable {
            var issue: ClaudeCredentialLoadIssue?
            var saves = 0
            var stored = ClaudeCredentialResult(
                oauth: ClaudeOAuthCredentials(accessToken: "old", refreshToken: "old-refresh", expiresAt: 0, subscriptionType: nil),
                source: .keychain,
                fullData: [:]
            )
        }

        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }
        let keychain = Keychain()
        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: environment,
            keychainLoadOverride: keychain.issue.map { .failure($0) } ?? .success(keychain.stored),
            keychainSaveOverride: { result in
                keychain.saves += 1
                keychain.stored = result
            }
        )
        let refreshes = ProbeCounter()
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: refreshes) {
            keychain.issue = .keychainFailure("Claude Keychain lookup timed out.")
        }

        let unread = await probe.fetch()
        #expect(unread.fiveHour.usedPercentage == 30)
        #expect(unread.warning == ClaudeCredentialSaveError.keychain.localizedDescription)
        #expect(keychain.saves == 0)

        keychain.issue = nil
        #expect(await probe.fetch().warning == nil)
        #expect(keychain.saves == 1)
        #expect(keychain.stored.oauth.accessToken == "renewed-1")
        #expect(await refreshes.value() == 1)
    }

    @Test
    func newerKeychainLoginReplacesUnsavedRenewal() async throws {
        final class Keychain: @unchecked Sendable {
            var issue: ClaudeCredentialLoadIssue?
            var saves = 0
            var token = "old"
            var expiresAt = 0.0
            var stored: ClaudeCredentialResult {
                ClaudeCredentialResult(
                    oauth: ClaudeOAuthCredentials(accessToken: token, refreshToken: "\(token)-refresh", expiresAt: expiresAt, subscriptionType: nil),
                    source: .keychain,
                    fullData: [:]
                )
            }
        }

        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }
        let keychain = Keychain()
        let loader = ClaudeCredentialLoader(
            homeDirectory: homeDirectory,
            environment: [:],
            keychainLoadOverride: keychain.issue.map { .failure($0) } ?? .success(keychain.stored),
            keychainSaveOverride: { _ in keychain.saves += 1 }
        )
        let refreshes = ProbeCounter()
        let probe = makeRenewingProbe(loader: loader, homeDirectory: homeDirectory, refreshes: refreshes) {
            keychain.issue = .keychainFailure("Claude Keychain lookup timed out.")
        }
        #expect(await probe.fetch().warning == ClaudeCredentialSaveError.keychain.localizedDescription)

        keychain.issue = nil
        keychain.token = "new"
        keychain.expiresAt = 9999999999999
        let snapshot = await probe.fetch()

        #expect(snapshot.fiveHour.usedPercentage == 30)
        #expect(snapshot.warning == nil)
        #expect(keychain.saves == 0)
        #expect(await refreshes.value() == 1)
    }

    @Test
    func rejectedFallbackTokenReportsKeychainFailure() async throws {
        let homeDirectory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: homeDirectory) }
        let message = "Claude Keychain lookup timed out."
        for (keychain, expected) in [
            (Result<ClaudeCredentialResult?, ClaudeCredentialLoadIssue>.failure(.keychainFailure(message)), message),
            (.success(nil), "Claude authentication failed."),
        ] {
            let probe = ClaudeProbe(
                credentialLoader: ClaudeCredentialLoader(
                    homeDirectory: homeDirectory,
                    environment: ["CLAUDE_CODE_OAUTH_TOKEN": "env-token"],
                    keychainLoadOverride: keychain
                ),
                accountInfoResolver: ClaudeAccountInfoResolver(configURL: homeDirectory.appendingPathComponent(".missing")),
                apiClient: ClaudeAPIClient(fetchUsage: { _ in
                    throw ProcessRunnerError.invalidResponse("Claude authentication failed.")
                })
            )
            #expect(await probe.fetch().fiveHour.message == expected)
        }
    }

    private func makeRenewingProbe(
        loader: ClaudeCredentialLoader,
        homeDirectory: URL,
        refreshes: ProbeCounter,
        duringRenewal: @escaping @Sendable () throws -> Void = {}
    ) -> ClaudeProbe {
        ClaudeProbe(
            credentialLoader: loader,
            accountInfoResolver: ClaudeAccountInfoResolver(configURL: homeDirectory.appendingPathComponent(".missing")),
            apiClient: ClaudeAPIClient(
                fetchStatus: { ClaudeAuthStatus(loggedIn: nil) },
                refreshToken: { credentials in
                    await refreshes.increment()
                    try duringRenewal()
                    let token = await "renewed-\(refreshes.value())"
                    var updated = credentials
                    updated.oauth.accessToken = token
                    updated.oauth.refreshToken = "\(token)-refresh"
                    updated.oauth.expiresAt = 9999999999999
                    return updated
                },
                fetchUsage: { _ in
                    ClaudeUsageResponse(fiveHour: ClaudeQuotaData(utilization: 30, resetsAt: nil), sevenDay: nil)
                }
            )
        )
    }

    private func writeLogin(_ token: String, expired: Bool, in directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let login: [String: Any] = [
            "accessToken": token,
            "refreshToken": "\(token)-refresh",
            "expiresAt": expired ? 0 : 9999999999999,
        ]
        try JSONSerialization.data(withJSONObject: ["claudeAiOauth": login])
            .write(to: directory.appendingPathComponent(".credentials.json"))
    }

    private func setWritable(_ writable: Bool, _ directory: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: directory.path)
    }
}
