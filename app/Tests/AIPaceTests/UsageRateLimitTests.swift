import Foundation
import Testing
@testable import AIPace

struct UsageRateLimitTests {
    @Test
    @MainActor
    func lastSuccessfulUpdateSurvivesRestartAndIsProviderSpecific() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let retry = Date().addingTimeInterval(3600)
        func store(_ claude: ProviderSnapshot) -> UsageStore {
            UsageStore(
                claudeProbe: ProbeStub(queue: ProbeQueue([claude])),
                codexProbe: ProbeStub(queue: ProbeQueue([.failure(.codex, error: UsageRateLimit(retryAt: retry))])),
                antigravityProbe: ProbeStub(queue: ProbeQueue([.loading(.antigravity)])),
                notificationManager: NotificationManagerSpy(), userDefaults: defaults, startRefreshLoop: false
            )
        }
        let weeklyReset = Date().addingTimeInterval(86400)
        let usage = makeSnapshot(.claude, fiveHourUsed: 100, weeklyUsed: 33,
                                 fiveHourReset: Date().addingTimeInterval(7200), weeklyReset: weeklyReset)
        await store(usage).refresh()
        let restarted = store(.failure(.claude, error: UsageRateLimit(retryAt: retry)))
        await restarted.refresh()
        #expect(restarted.claude.fiveHour.usedPercentage == 100)
        #expect(restarted.claude.weekly.usedPercentage == 33)
        #expect(restarted.claude.weekly.resetsAt == weeklyReset)
        #expect(restarted.codex.weekly.usedPercentage == nil)
        let warning = try #require(restarted.claude.warning)
        #expect(warning.hasPrefix("Updated "))
        #expect(warning.contains(retry.formatted(date: .omitted, time: .shortened)))
        #expect(restarted.codex.warning?.contains("Updated ") == false)
        await restarted.refresh()
        #expect(restarted.claude.warning == warning)
        let later = store(.failure(.claude, error: UsageRateLimit(retryAt: nil)))
        await later.autoRefresh(now: weeklyReset.addingTimeInterval(-60))
        #expect(later.claude.fiveHour.usedPercentage == nil)
        #expect(later.claude.weekly.usedPercentage == 33)
    }

    @Test
    @MainActor
    func restartPreservesRetryTimesUntilExpiry() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let retry = Date().addingTimeInterval(600)
        let counter = ProbeCounter()
        func store(limited: Bool) -> UsageStore {
            func probe(_ provider: ProviderKind) -> CountingProbe {
                let result = limited ? ProviderSnapshot.failure(provider, error: UsageRateLimit(retryAt: retry))
                    : makeSnapshot(provider, fiveHourUsed: 5)
                return CountingProbe(snapshot: result, counter: counter)
            }
            return UsageStore(
                claudeProbe: probe(.claude), codexProbe: probe(.codex), antigravityProbe: probe(.antigravity),
                notificationManager: NotificationManagerSpy(), userDefaults: defaults, startRefreshLoop: false
            )
        }
        await store(limited: true).refresh()
        let restarted = store(limited: false)
        await restarted.autoRefresh()
        await restarted.refresh()
        #expect(await counter.value() == 3)
        #expect(restarted.visibleSnapshots.filter(\.isRateLimited).count == 3)
        await restarted.autoRefresh(now: retry.addingTimeInterval(1))
        #expect(await counter.value() == 6)
        #expect(restarted.visibleSnapshots.allSatisfy { !$0.isRateLimited })
        await store(limited: false).refresh()
        #expect(await counter.value() == 9)
    }

    @Test
    func retryAfterSupportsBothHTTPFormats() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(UsageRateLimit.retryDate("120", now: now) == now.addingTimeInterval(120))
        #expect(UsageRateLimit.retryDate("Thu, 01 Jan 1970 00:02:00 GMT", now: now) == now.addingTimeInterval(120))
        #expect(UsageRateLimit.retryDate("invalid", now: now) == nil)
    }

    @Test
    func detectsThrottleMessagesWithoutMistakingMissingLimitsForOne() {
        let now = Date()
        for message in ["HTTP 429", "Too many requests", "rate_limit_exceeded", "Rate limited"] {
            #expect(UsageRateLimit.fromCLI(message) != nil)
        }
        #expect(UsageRateLimit.fromCLI("Codex rate limit response was missing result.rateLimits.") == nil)
        #expect(UsageRateLimit.fromCLI("HTTP 429 Retry-After: 120", now: now)?.retryAt == now.addingTimeInterval(120))
        #expect(UsageRateLimit.fromCLI("Rate limited. Retry in 3 minutes", now: now)?.retryAt == now.addingTimeInterval(180))
    }

    @Test
    func codexServerReturnsThrottleDetails() async throws {
        let lines = AsyncStream<String> { stream in
            stream.yield(#"{"id":2,"error":{"code":429,"message":"Slow down","data":{"retryAfterSeconds":90}}}"#)
            stream.finish()
        }
        let start = Date()
        do {
            _ = try await readResponse(withID: 2, from: lines)
            Issue.record("Expected a rate limit")
        } catch {
            let result = ProviderSnapshot.failure(.codex, error: error)
            #expect(result.isRateLimited)
            let retry = try #require(result.retryAt)
            #expect(retry >= start.addingTimeInterval(90))
        }
    }

    @Test
    func antigravityHandlesJSONAndStderr() throws {
        let json = #"{"error":{"code":429,"message":"Too many requests","retry_after":60}}"#
        #expect(throws: ProcessRunnerError.self) {
            _ = try AntigravityProbe().parseSnapshot(Data(json.utf8))
        }
        let result = ProviderSnapshot.failure(.antigravity, error: ProcessRunnerError.terminated(1, json))
        #expect(result.isRateLimited)
        #expect(result.retryAt != nil)
        #expect(result.warning != nil)
    }

    @Test
    @MainActor
    func manualAndAutoRefreshRespectEachCLIRetryTime() async throws {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        func probe(_ provider: ProviderKind, delay: TimeInterval) -> ProbeStub {
            ProbeStub(queue: ProbeQueue([
                makeSnapshot(provider, fiveHourUsed: 100, weeklyUsed: 15, fiveHourReset: now.addingTimeInterval(-1)),
                .failure(provider, error: ProcessRunnerError.rateLimited(UsageRateLimit(retryAt: now.addingTimeInterval(delay)))),
                makeSnapshot(provider, fiveHourUsed: 1, weeklyUsed: 2)
            ]))
        }
        let store = UsageStore(
            claudeProbe: ProbeStub(queue: ProbeQueue([.loading(.claude)])),
            codexProbe: probe(.codex, delay: 600),
            antigravityProbe: probe(.antigravity, delay: 900),
            notificationManager: NotificationManagerSpy(), userDefaults: defaults, startRefreshLoop: false
        )
        await store.refresh()
        await store.refresh()
        await store.refresh()
        for provider in [ProviderKind.codex, .antigravity] {
            let visible = try #require(store.visibleSnapshots.first { $0.provider == provider })
            #expect(visible.isRateLimited)
            #expect(visible.fiveHour.usedPercentage == nil)
            #expect(visible.weekly.usedPercentage == 15)
            #expect(store.agentStatus(for: provider).availability == .rateLimited)
        }
        await store.autoRefresh(now: now.addingTimeInterval(600))
        #expect(store.codex.fiveHour.usedPercentage == 1)
        #expect(!store.codex.isRateLimited)
        #expect(store.antigravity.isRateLimited)
        await store.autoRefresh(now: now.addingTimeInterval(900))
        #expect(store.antigravity.fiveHour.usedPercentage == 1)
        #expect(store.antigravity.warning == nil)
    }
}
