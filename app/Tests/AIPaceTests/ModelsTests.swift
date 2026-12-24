import Foundation
import Testing
@testable import AIPace

struct ModelsTests {
    @Test
    func weeklyPacingCalculatesDeltaAndFormattedValue() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let reset = now.addingTimeInterval(3.5 * 24 * 60 * 60)
        let window = makeWindow(.weekly, used: 40, resetsAt: reset)

        #expect(abs((WeeklyPacing.delta(for: window, now: now) ?? 0) - 10) < 0.001)
        #expect(WeeklyPacing.formattedDelta(for: window, now: now) == "+10%")
    }

    @Test
    func weeklyPacingReturnsNilForNonWeeklyWindows() {
        let window = makeWindow(.fiveHour, used: 50, resetsAt: Date())

        #expect(WeeklyPacing.delta(for: window) == nil)
        #expect(WeeklyPacing.formattedDelta(for: window) == nil)
    }

    @Test
    func elapsedPercentageCoversBothWindowsAndStaysInRange() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func elapsed(_ kind: UsageWindowKind, hoursLeft: Double) -> Double {
            makeWindow(kind, used: 10, resetsAt: now.addingTimeInterval(hoursLeft * 3600)).elapsedPercentage(now: now) ?? -1
        }

        #expect(abs(elapsed(.fiveHour, hoursLeft: 1) - 80) < 0.001)
        #expect(abs(elapsed(.weekly, hoursLeft: 42) - 75) < 0.001)
        #expect(elapsed(.fiveHour, hoursLeft: 6) == 0)
        #expect(elapsed(.fiveHour, hoursLeft: -1) == 100)
        #expect(UsageWindow.placeholder(.weekly).elapsedPercentage(now: now) == nil)

        let monthly = UsageWindow(
            kind: .weekly, usedPercentage: 10, resetsAt: now.addingTimeInterval(15 * 86400), duration: 30 * 86400
        )
        #expect(monthly.elapsedPercentage(now: now) == 50)
    }

    @Test
    func usageWindowKeyBuildsStableStorageKey() {
        let key = UsageWindowKey(provider: .codex, kind: .weekly)

        #expect(key.storageKey == "codex-week")
    }

    @Test
    func agentAvailabilityPopoverVisibilityMatchesExpectedStates() {
        #expect(AgentAvailability.loading.showsInPopover)
        #expect(AgentAvailability.available.showsInPopover)
        #expect(!AgentAvailability.notInstalled.showsInPopover)
        #expect(!AgentAvailability.error("boom").showsInPopover)
    }

    @Test
    func autoRefreshDefaults() {
        #expect(AutoRefreshInterval.defaultValue == .fiveMinutes)
        #expect(AutoRefreshInterval.manual.label == "Manual")
        #expect(AutoRefreshInterval.tenMinutes.label == "10 minutes")
        #expect(AutoRefreshInterval.thirtyMinutes.duration == 1800)
    }
}
