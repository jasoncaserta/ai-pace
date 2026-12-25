import Foundation

struct RefreshSchedule {
    private var deadlines: [ProviderKind: Date] = [:]
    private var lastChange: [ProviderKind: Date] = [:]

    var nextCheck: Date? { deadlines.values.min() }

    func isDue(_ provider: ProviderKind, at now: Date) -> Bool {
        deadlines[provider, default: .distantPast] <= now
    }

    mutating func record(previous: ProviderSnapshot, current: ProviderSnapshot, at now: Date) {
        let provider = current.provider
        let hasUsage = current.fiveHour.usedPercentage != nil || current.weekly.usedPercentage != nil
        let changed = previous.fiveHour.usedPercentage != current.fiveHour.usedPercentage
            || previous.weekly.usedPercentage != current.weekly.usedPercentage
            || previous.fiveHour.resetsAt != current.fiveHour.resetsAt
            || previous.weekly.resetsAt != current.weekly.resetsAt

        let resets = [current.fiveHour.resetsAt, current.weekly.resetsAt].compactMap { $0 }
        // An expired window can linger briefly after a reset. Check again at the active cadence.
        if !hasUsage || changed || lastChange[provider] == nil || resets.contains(where: { $0 <= now }) {
            lastChange[provider] = now
        }
        let idle = now.timeIntervalSince(lastChange[provider] ?? now)
        let interval: AutoRefreshInterval = switch idle {
        case 1200...: .thirtyMinutes
        case 300...: .fifteenMinutes
        default: .fiveMinutes
        }
        var next = now.addingTimeInterval(interval.duration)
        if current.sharedUsageAt != nil {
            next = min(next, now.addingTimeInterval(AutoRefreshInterval.fiveMinutes.duration))
        }
        if let renewal = current.loginRenewalAt, renewal > now {
            next = min(next, renewal)
        }
        // Keep checking the login during backoff. ClaudeUsageRequests holds off on the usage call.
        if let retry = current.retryAt, retry > now {
            next = provider == .claude ? min(next, retry) : retry
        }
        for reset in resets where reset > now {
            next = min(next, reset.addingTimeInterval(5))
        }
        deadlines[provider] = next
    }
}
