import Foundation
import Testing
@testable import AIPace

struct T3ClaudeUsageTests {
    @Test
    @MainActor
    func sharesOnlyMatchingActiveUsageAndRespectsCooldownOnFallback() async throws {
        let home = try makeTemporaryDirectory()
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            try? FileManager.default.removeItem(at: home)
            defaults.removePersistentDomain(forName: suite)
        }
        let dir = home.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(#"{"claudeAiOauth":{"accessToken":"token","refreshToken":"renew","expiresAt":9999999999999}}"#.utf8)
            .write(to: dir.appendingPathComponent(".credentials.json"))
        let config = home.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"emailAddress":"me@example.com","organizationUuid":"org"}}"#.utf8).write(to: config)
        let cache = home.appendingPathComponent("claudeAgent.json")
        let logs = home.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        func writeCache(age: Double, resetIn: Double = -1, health: Double = 0, workspace: String = "org", email: String = "me@example.com") throws {
            let json = """
            {"enabled":true,"checkedAt":"\(now.addingTimeInterval(-health).ISO8601Format())",
             "auth":{"status":"authenticated","email":"\(email)","workspaceId":"\(workspace)"},
             "usageLimits":{"checkedAt":"\(now.addingTimeInterval(-age).ISO8601Format())","windows":[
               {"id":"five_hour","usedPercent":100,"resetsAt":"\(now.addingTimeInterval(resetIn).ISO8601Format())"},
               {"id":"seven_day","usedPercent":33,"resetsAt":"\(now.addingTimeInterval(3600).ISO8601Format())"}]}}
            """
            try Data(json.utf8).write(to: cache)
        }
        let calls = ProbeCounter()
        let probe = ClaudeProbe(
            credentialLoader: ClaudeCredentialLoader(homeDirectory: home, environment: [:], keychainLoadOverride: .success(nil)),
            accountInfoResolver: ClaudeAccountInfoResolver(configURL: config), t3CacheURL: cache, t3LogsURL: logs,
            apiClient: ClaudeAPIClient(fetchUsage: { _ in
                await calls.increment()
                return ClaudeUsageResponse(fiveHour: ClaudeQuotaData(utilization: 4, resetsAt: Date.now.addingTimeInterval(9000).ISO8601Format()), sevenDay: nil)
            })
        )
        let store = UsageStore(claudeProbe: probe,
            codexProbe: ProbeStub(queue: ProbeQueue([.loading(.codex)])),
            antigravityProbe: ProbeStub(queue: ProbeQueue([.loading(.antigravity)])),
            notificationManager: NotificationManagerSpy(), userDefaults: defaults, startRefreshLoop: false)
        try writeCache(age: 3600)
        await store.refresh()
        #expect(store.claude.waitingForT3)
        #expect(store.claude.forDisplay().fiveHour.usedPercentage == nil)
        #expect(store.claude.weekly.usedPercentage == 33)
        #expect(store.claude.loginRenewalAt != nil)
        #expect(defaults.object(forKey: "usageLastSuccess.Claude") as? Date == now.addingTimeInterval(-3600))
        try writeCache(age: 60, resetIn: 500)
        defaults.set(now.addingTimeInterval(300), forKey: "usageRetryAt.Claude")
        await store.refresh()
        #expect(!store.claude.isDelayed)
        #expect(store.claude.fiveHour.usedPercentage == 100)
        // The CLI answered T3 from a reading fetched long before T3's own timestamp.
        func writeConfig(age: Double, used: Double = 100) throws {
            try Data("""
            {"oauthAccount":{"accountUuid":"a","emailAddress":"me@example.com","organizationUuid":"org"},
             "cachedUsageUtilization":{"accountUuid":"a","fetchedAtMs":\(Int(now.timeIntervalSince1970 - age) * 1000),"utilization":{
               "five_hour":{"utilization":\(used),"resets_at":null},"extra":null,
               "seven_day":{"utilization":33,"resets_at":"\(now.addingTimeInterval(3600).ISO8601Format())"}}}}
            """.utf8).write(to: config)
        }
        try writeConfig(age: 1800)
        #expect(await probe.fetch().sharedUsageAt == now.addingTimeInterval(-1800))
        // T3 hasn't picked up the CLI's newer reading, whose unused window has no reset.
        try writeConfig(age: 30, used: 0)
        #expect(await probe.fetch().fiveHour.usedPercentage == 0)
        try writeConfig(age: 1800)
        // A live session reading is newer, but only counts for the same account's week.
        let log = logs.appendingPathComponent("events.a.log")
        func writeLive(weekResetIn: Double) throws {
            let stamp = now.addingTimeInterval(-900).ISO8601Format(.init(includingFractionalSeconds: true))
            let week = Int(now.timeIntervalSince1970 + weekResetIn), five = Int(now.timeIntervalSince1970 + 9000)
            try Data("""
            [\(stamp)] NTIVE: {"event":{"payload":{"type":"rate_limit_event","rate_limit_info":{"unifiedWindows":{"five_hour":{"utilization":0.12,"resetsAt":\(five)},"seven_day":{"utilization":0.34,"resetsAt":\(week)}}}}}}
            [\(stamp)] NTIVE: {"event":{"payload":{"text":"\\"payload\\":{\\"type\\":\\"rate_limit_event\\""}}}

            """.utf8).write(to: log)
        }
        try writeLive(weekResetIn: 7200)
        #expect(await probe.fetch().fiveHour.usedPercentage == 100)
        try writeLive(weekResetIn: 3600)
        let live = await probe.fetch()
        #expect(live.fiveHour.usedPercentage == 12)
        #expect(live.weekly.usedPercentage == 34)
        #expect(!live.isDelayed)
        // T3 pauses its checks while the Mac is locked, but threads keep running.
        try writeCache(age: 3600, health: 1800)
        #expect(await probe.fetch().fiveHour.usedPercentage == 12)
        // Without a known weekly reset, the reading could be another account's.
        try Data(#"{"oauthAccount":{"emailAddress":"me@example.com","organizationUuid":"org"}}"#.utf8).write(to: config)
        try Data(#"{"enabled":true,"checkedAt":"\#(now.ISO8601Format())","auth":{"status":"authenticated","email":"me@example.com","workspaceId":"org"}}"#.utf8).write(to: cache)
        #expect(await probe.fetch().fiveHour.usedPercentage == nil)
        // T3 omits the account around login renewal.
        try Data(#"{"enabled":true,"checkedAt":"\#(now.ISO8601Format())","auth":{"status":"authenticated"}}"#.utf8).write(to: cache)
        #expect(await probe.fetch().waitingForT3)
        try FileManager.default.removeItem(at: log)
        try writeCache(age: 3600, health: 1800)
        await store.refresh()
        #expect(store.claude.isRateLimited)
        #expect(await calls.value() == 0)
        defaults.removeObject(forKey: "usageRetryAt.Claude")
        await store.refresh()
        #expect(store.claude.fiveHour.usedPercentage == 4)
        // An older shared reading must not make a fresh direct one look delayed.
        try writeCache(age: 60, resetIn: 500)
        await store.refresh()
        #expect(store.claude.fiveHour.usedPercentage == 4)
        #expect(!store.claude.isDelayed)
        #expect(store.agentStatus(for: .claude).availability == .available)
        try writeCache(age: 60, workspace: "other")
        _ = await probe.fetch()
        try writeCache(age: 60, email: "other@example.com")
        _ = await probe.fetch()
        #expect(await calls.value() == 3)
    }
}
