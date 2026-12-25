import Foundation
import Testing
@testable import AIPace

struct RefreshScheduleTests {
    @Test
    func flatUsageDoesNotDelayLoginRenewal() {
        let start = Date()
        var schedule = RefreshSchedule()
        var snapshot = makeSnapshot(.claude, fiveHourUsed: 20)
        snapshot.loginRenewalAt = start.addingTimeInterval(1260)
        schedule.record(previous: .loading(.claude), current: snapshot, at: start)
        schedule.record(previous: snapshot, current: snapshot, at: start.addingTimeInterval(1200))
        #expect(schedule.nextCheck == snapshot.loginRenewalAt)
    }

    @Test
    func backsOffWhenFlatAndSpeedsUpAfterACoupon() {
        var schedule = RefreshSchedule()
        let start = Date()
        let initial = makeSnapshot(.claude, fiveHourUsed: 90, weeklyUsed: 70)
        schedule.record(previous: .loading(.claude), current: initial, at: start)
        #expect(schedule.nextCheck == start.addingTimeInterval(300))
        schedule.record(previous: initial, current: initial, at: start.addingTimeInterval(300))
        #expect(schedule.nextCheck == start.addingTimeInterval(1200))
        schedule.record(previous: initial, current: initial, at: start.addingTimeInterval(1200))
        #expect(schedule.nextCheck == start.addingTimeInterval(3000))
        let reset = makeSnapshot(.claude, fiveHourUsed: 0, weeklyUsed: 0)
        schedule.record(previous: initial, current: reset, at: start.addingTimeInterval(3000))
        #expect(schedule.nextCheck == start.addingTimeInterval(3300))
    }

    @Test
    func wakesForEarliestResetAndRetry() {
        var schedule = RefreshSchedule()
        let now = Date()
        let usage = makeSnapshot(.claude, fiveHourUsed: 10, weeklyUsed: 50,
                                 fiveHourReset: now.addingTimeInterval(150), weeklyReset: now.addingTimeInterval(60))
        schedule.record(previous: .loading(.claude), current: usage, at: now)
        #expect(schedule.nextCheck == now.addingTimeInterval(65))
        var limited = makeSnapshot(.claude, fiveHourMessage: "Rate limited")
        limited.retryAt = now.addingTimeInterval(80)
        schedule.record(previous: usage, current: limited, at: now)
        #expect(schedule.nextCheck == limited.retryAt)
    }

    @Test
    @MainActor
    func autoChecksOnlyDueProvidersAndManualRefreshChecksAll() async {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let claude = ProbeCounter()
        let codex = ProbeCounter()
        let store = UsageStore(
            claudeProbe: CountingProbe(snapshot: makeSnapshot(.claude, fiveHourUsed: 10), counter: claude),
            codexProbe: CountingProbe(snapshot: makeSnapshot(.codex, fiveHourUsed: 10,
                fiveHourReset: now.addingTimeInterval(600)), counter: codex),
            antigravityProbe: ProbeStub(queue: ProbeQueue([.loading(.antigravity)])),
            notificationManager: NotificationManagerSpy(), userDefaults: defaults, startRefreshLoop: false
        )
        await store.autoRefresh(now: now)
        await store.autoRefresh(now: now.addingTimeInterval(300))
        await store.autoRefresh(now: now.addingTimeInterval(605))
        #expect(await claude.value() == 2)
        #expect(await codex.value() == 3)
        await store.refresh()
        #expect(await claude.value() == 3)
        #expect(await codex.value() == 4)
    }
}
