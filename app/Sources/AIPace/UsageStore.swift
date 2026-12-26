import AppKit
import Combine
import SwiftUI

protocol ProviderSnapshotFetching: Sendable {
    func fetch() async -> ProviderSnapshot
}

extension ClaudeProbe: ProviderSnapshotFetching {}
extension CodexProbe: ProviderSnapshotFetching {}
extension AntigravityProbe: ProviderSnapshotFetching {}

@MainActor
final class UsageStore: ObservableObject {
    @Published var claude = ProviderSnapshot.loading(.claude)
    @Published var codex = ProviderSnapshot.loading(.codex)
    @Published var antigravity = ProviderSnapshot.loading(.antigravity)
    @Published var lastUpdated: Date?
    @Published var isRefreshing = false
    @Published private(set) var refreshNotificationKeys: Set<String>
    @Published var autoRefreshInterval: AutoRefreshInterval
    @Published var notificationSound: NotificationSoundOption
    @Published private(set) var notificationsDisabledInSystem = false
    @Published private(set) var launchAtStartupState: LaunchAtStartupState
    @Published private(set) var launchAtStartupErrorMessage: String?

    private let claudeProbe: any ProviderSnapshotFetching
    private let codexProbe: any ProviderSnapshotFetching
    private let antigravityProbe: any ProviderSnapshotFetching
    private let notificationManager: any NotificationManaging
    private let launchAtStartupManager: any LaunchAtStartupManaging
    private let userDefaults: UserDefaults
    private var schedule = RefreshSchedule()
    private var refreshTask: Task<Void, Never>?
    private var screenObservers: Set<AnyCancellable> = []
    private var screensAreAsleep = false
    private var skippedRefresh = false
    private let wakeRefreshDelay: Duration
    private var preservedFailureCounts: [ProviderKind: Int] = [:]
    private let refreshNotificationDefaultsKey = "refreshNotificationKeys"
    private let autoRefreshIntervalDefaultsKey = "autoRefreshInterval"
    private let notificationSoundDefaultsKey = "notificationSound"

    init(
        claudeProbe: any ProviderSnapshotFetching = ClaudeProbe(),
        codexProbe: any ProviderSnapshotFetching = CodexProbe(),
        antigravityProbe: any ProviderSnapshotFetching = AntigravityProbe(),
        notificationManager: any NotificationManaging = NotificationManager(),
        launchAtStartupManager: any LaunchAtStartupManaging = LaunchAtStartupManager(),
        userDefaults: UserDefaults = .standard,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        wakeRefreshDelay: Duration = .seconds(5),
        startRefreshLoop: Bool = true
    ) {
        self.claudeProbe = claudeProbe
        self.codexProbe = codexProbe
        self.antigravityProbe = antigravityProbe
        self.notificationManager = notificationManager
        self.launchAtStartupManager = launchAtStartupManager
        self.userDefaults = userDefaults
        self.wakeRefreshDelay = wakeRefreshDelay
        refreshNotificationKeys = Set(userDefaults.stringArray(forKey: refreshNotificationDefaultsKey) ?? [])
        let storedInterval = userDefaults.object(forKey: autoRefreshIntervalDefaultsKey) as? Int
        autoRefreshInterval = storedInterval.flatMap(AutoRefreshInterval.init(rawValue:)) ?? .defaultValue
        notificationSound = NotificationSoundOption(
            rawValue: userDefaults.string(forKey: notificationSoundDefaultsKey) ?? NotificationSoundOption.systemDefault.rawValue
        ) ?? .systemDefault
        launchAtStartupState = launchAtStartupManager.currentState()
        launchAtStartupErrorMessage = nil
        observeScreenSleep(in: workspaceNotificationCenter)
        if startRefreshLoop {
            self.startRefreshLoop()
        }
    }

    deinit {
        refreshTask?.cancel()
    }

    var menuBarTitle: String {
        let claude = self.claude.forDisplay()
        let codex = self.codex.forDisplay()
        let claudeName = ProviderDisplayName.displayName(for: .claude, userDefaults: userDefaults)
        let codexName = ProviderDisplayName.displayName(for: .codex, userDefaults: userDefaults)
        return "\(claudeName) \(compactValue(for: claude.fiveHour))/\(compactValue(for: claude.weekly))  \(codexName) \(compactValue(for: codex.fiveHour))/\(compactValue(for: codex.weekly))"
    }

    var visibleSnapshots: [ProviderSnapshot] {
        [claude, codex, antigravity].filter { $0.warning != nil || agentStatus(for: $0.provider).availability.showsInPopover }.map { $0.forDisplay() }
    }

    var hasVisibleSnapshots: Bool {
        !visibleSnapshots.isEmpty
    }

    func refresh() async {
        guard !isRefreshing else { return }
        await refresh(dueOnly: false, now: .now)
        // A manual check can reveal an earlier reset than the sleeping loop expects.
        if autoRefreshInterval == .automatic, refreshTask != nil {
            startRefreshLoop()
        }
    }

    private func refresh(dueOnly: Bool, now: Date) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let probes: [(ProviderKind, any ProviderSnapshotFetching)] = [
            (.claude, claudeProbe), (.codex, codexProbe), (.antigravity, antigravityProbe)
        ]
        let snapshots = await withTaskGroup(of: ProviderSnapshot.self) { group in
            for (provider, probe) in probes where !dueOnly || schedule.isDue(provider, at: now) {
                let key = "usageRetryAt.\(provider.rawValue)"
                if let retry = userDefaults.object(forKey: key) as? Date, retry > now {
                    // Claude can still renew the login shared with T3 during a usage cooldown.
                    if let claude = probe as? ClaudeProbe {
                        group.addTask { await claude.fetch(usageBlockedUntil: retry) }
                    } else {
                        group.addTask { .failure(provider, error: UsageRateLimit(retryAt: retry)) }
                    }
                } else {
                    group.addTask { await probe.fetch() }
                }
            }
            var results: [ProviderSnapshot] = []
            for await var result in group {
                // Another provider's success must never advance this timestamp.
                let successKey = "usageLastSuccess.\(result.provider.rawValue)"
                let last = userDefaults.object(forKey: successKey) as? Date
                if let shared = result.sharedUsageAt, let last, shared < last {
                    // Keep a newer direct reading when T3 starts with an older cache.
                    result.fiveHour = .placeholder(.fiveHour, message: "—")
                    result.weekly = .placeholder(.weekly, message: "—")
                    result.sharedUsageAt = nil
                    if let data = userDefaults.data(forKey: "usageWindows.\(result.provider.rawValue)"),
                       let windows = try? PropertyListDecoder().decode([CachedUsageWindow].self, from: data) {
                        for window in windows {
                            switch window.kind {
                            case .fiveHour: result.fiveHour = window.value
                            case .weekly: result.weekly = window.value
                            }
                            result.sharedUsageAt = last
                        }
                    }
                    let waiting = ProviderSnapshot.waitingForT3Warning
                    let other = result.warning?.replacingOccurrences(of: waiting, with: "").trimmingCharacters(in: .whitespaces).nilIfEmpty
                    result.waitingForT3 = result.sharedUsageAt == nil || now.timeIntervalSince(last) > 600
                        || [result.fiveHour, result.weekly].contains { ($0.resetsAt ?? .distantFuture) <= now }
                    result.warning = result.waitingForT3 ? [other, waiting].compactMap { $0 }.joined(separator: " ") : other
                }
                if result.fiveHour.usedPercentage != nil || result.weekly.usedPercentage != nil {
                    let timestamp = result.sharedUsageAt ?? Date()
                    if timestamp != last {
                        userDefaults.set(timestamp, forKey: successKey)
                        let windows = [result.fiveHour, result.weekly].compactMap(CachedUsageWindow.init)
                        if let data = try? PropertyListEncoder().encode(windows) {
                            userDefaults.set(data, forKey: "usageWindows.\(result.provider.rawValue)")
                        }
                    }
                }
                if result.isDelayed, let updated = result.sharedUsageAt ?? last, let warning = result.warning {
                    let style: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(updated) ? .omitted : .abbreviated
                    result.warning = "Updated \(updated.formatted(date: style, time: .shortened)) · \(warning)"
                }

                // Save each deadline as soon as it arrives, even if a slower probe is still running.
                let key = "usageRetryAt.\(result.provider.rawValue)"
                let saved = userDefaults.object(forKey: key) as? Date
                if let retry = result.retryAt, retry > now, saved != retry {
                    userDefaults.set(retry, forKey: key)
                } else if let saved, saved <= now {
                    userDefaults.removeObject(forKey: key)
                }
                results.append(result)
            }
            return results
        }

        // Cancelled probes report failures, which shouldn't replace good values.
        guard !Task.isCancelled else { return }
        var updates: [(ProviderSnapshot, ProviderSnapshot)] = []
        for current in snapshots {
            var previous = snapshot(for: current.provider)
            if current.isDelayed, current.sharedUsageAt == nil, previous.fiveHour.usedPercentage == nil, previous.weekly.usedPercentage == nil,
               let data = userDefaults.data(forKey: "usageWindows.\(current.provider.rawValue)"),
               let windows = try? PropertyListDecoder().decode([CachedUsageWindow].self, from: data) {
                previous = current
                for window in windows where window.reset > now {
                    switch window.kind {
                    case .fiveHour: previous.fiveHour = window.value
                    case .weekly: previous.weekly = window.value
                    }
                }
            }
            schedule.record(previous: previous, current: current, at: now)
            let (resolved, preserved) = mergedSnapshot(previous: previous, current: current)
            switch current.provider {
            case .claude: claude = resolved
            case .codex: codex = resolved
            case .antigravity: antigravity = resolved
            }
            if !preserved && !current.isDelayed {
                lastUpdated = max(lastUpdated ?? .distantPast, current.sharedUsageAt ?? Date())
            }
            updates.append((previous, resolved))
        }
        for (previous, resolved) in updates {
            await notifyIfWindowRefreshed(previous: previous, current: resolved)
        }
    }

    func setAutoRefreshInterval(_ interval: AutoRefreshInterval) {
        guard autoRefreshInterval != interval else {
            return
        }
        schedule = RefreshSchedule()
        autoRefreshInterval = interval
        userDefaults.set(interval.rawValue, forKey: autoRefreshIntervalDefaultsKey)
        startRefreshLoop()
    }

    func setNotificationSound(_ option: NotificationSoundOption) {
        guard notificationSound != option else {
            return
        }
        notificationSound = option
        userDefaults.set(option.rawValue, forKey: notificationSoundDefaultsKey)
    }

    func previewNotificationSound() {
        notificationManager.preview(sound: notificationSound)
    }

    var launchAtStartupEnabled: Bool {
        switch launchAtStartupState {
        case .enabled, .requiresApproval:
            return true
        case .disabled, .unsupported:
            return false
        }
    }

    var launchAtStartupNeedsApproval: Bool {
        launchAtStartupState == .requiresApproval
    }

    var launchAtStartupSupported: Bool {
        launchAtStartupState != .unsupported
    }

    func setLaunchAtStartupEnabled(_ enabled: Bool) {
        do {
            launchAtStartupState = try launchAtStartupManager.setEnabled(enabled)
            launchAtStartupErrorMessage = nil
        } catch {
            launchAtStartupState = launchAtStartupManager.currentState()
            launchAtStartupErrorMessage = error.localizedDescription
        }
    }

    private func compactValue(for window: UsageWindow) -> String {
        guard let used = window.usedPercentage else {
            return "--"
        }
        return String(Int(used.rounded()))
    }

    func refreshNotificationsEnabled(for key: UsageWindowKey) -> Bool {
        refreshNotificationKeys.contains(key.storageKey)
    }

    func refreshNotificationAuthorizationState() async {
        let disabledInSystem = await notificationManager.notificationsDisabledInSystem()
        applyNotificationAuthorizationState(disabledInSystem: disabledInSystem)
    }

    func agentStatus(for provider: ProviderKind) -> AgentStatus {
        let snapshot = snapshot(for: provider)
        if snapshot.waitingForT3 {
            let hasUsage = snapshot.fiveHour.usedPercentage != nil || snapshot.weekly.usedPercentage != nil
            return AgentStatus(provider: provider, availability: hasUsage ? .available : .loading, message: snapshot.warning)
        }
        if snapshot.isRateLimited {
            return AgentStatus(provider: provider, availability: .rateLimited, message: snapshot.warning)
        }
        if snapshot.fiveHour.usedPercentage != nil || snapshot.weekly.usedPercentage != nil {
            return AgentStatus(provider: provider, availability: .available, message: nil)
        }

        let message = snapshot.fiveHour.message ?? snapshot.weekly.message
        guard let message else {
            return AgentStatus(provider: provider, availability: .loading, message: nil)
        }

        if message == "Loading…" {
            return AgentStatus(provider: provider, availability: .loading, message: nil)
        }

        switch provider {
        case .claude:
            return classifyClaudeStatus(message: message)
        case .codex:
            return classifyCodexStatus(message: message)
        case .antigravity:
            return classifyAntigravityStatus(message: message)
        }
    }

    func setRefreshNotificationsEnabled(_ enabled: Bool, for key: UsageWindowKey) async {
        if enabled {
            let granted = await notificationManager.requestAuthorizationIfNeeded()
            await refreshNotificationAuthorizationState()
            guard granted else {
                return
            }
            var updatedKeys = refreshNotificationKeys
            updatedKeys.insert(key.storageKey)
            refreshNotificationKeys = updatedKeys
        } else {
            var updatedKeys = refreshNotificationKeys
            updatedKeys.remove(key.storageKey)
            refreshNotificationKeys = updatedKeys
        }
        persistRefreshNotificationKeys()
    }

    private func persistRefreshNotificationKeys() {
        userDefaults.set(Array(refreshNotificationKeys).sorted(), forKey: refreshNotificationDefaultsKey)
    }

    private func applyNotificationAuthorizationState(disabledInSystem: Bool) {
        notificationsDisabledInSystem = disabledInSystem

        guard disabledInSystem, !refreshNotificationKeys.isEmpty else {
            return
        }

        refreshNotificationKeys = []
        persistRefreshNotificationKeys()
    }

    private func notifyIfWindowRefreshed(previous: ProviderSnapshot, current: ProviderSnapshot) async {
        await notifyIfWindowRefreshed(
            key: UsageWindowKey(provider: current.provider, kind: .fiveHour),
            previous: previous.fiveHour,
            current: current.fiveHour
        )
        await notifyIfWindowRefreshed(
            key: UsageWindowKey(provider: current.provider, kind: .weekly),
            previous: previous.weekly,
            current: current.weekly
        )
    }

    private func notifyIfWindowRefreshed(key: UsageWindowKey, previous: UsageWindow, current: UsageWindow) async {
        guard refreshNotificationsEnabled(for: key) else {
            return
        }
        guard let previousReset = previous.resetsAt, let currentReset = current.resetsAt else {
            return
        }
        guard let previousUsed = previous.usedPercentage,
              let currentUsed = current.usedPercentage,
              previousUsed > currentUsed else {
            return
        }
        guard currentReset.timeIntervalSince(previousReset) > 60 else {
            return
        }

        await notificationManager.sendRefreshNotification(for: key, sound: notificationSound)
    }

    private func snapshot(for provider: ProviderKind) -> ProviderSnapshot {
        switch provider {
        case .claude:
            return claude
        case .codex:
            return codex
        case .antigravity:
            return antigravity
        }
    }

    private func mergedSnapshot(previous: ProviderSnapshot, current: ProviderSnapshot) -> (snapshot: ProviderSnapshot, wasPreserved: Bool) {
        guard shouldPreservePreviousSnapshot(
            previous: previous,
            current: current,
            preservedFailureCount: preservedFailureCounts[current.provider, default: 0]
        ) else {
            preservedFailureCounts[current.provider] = 0
            return (current, false)
        }
        preservedFailureCounts[current.provider, default: 0] += 1
        var preserved = previous
        preserved.warning = current.warning
        preserved.isRateLimited = current.isRateLimited
        preserved.waitingForT3 = current.waitingForT3
        preserved.retryAt = current.retryAt
        preserved.loginRenewalAt = current.loginRenewalAt
        return (preserved, true)
    }

    private func shouldPreservePreviousSnapshot(
        previous: ProviderSnapshot,
        current: ProviderSnapshot,
        preservedFailureCount: Int
    ) -> Bool {
        let hasCurrentData = current.fiveHour.usedPercentage != nil || current.weekly.usedPercentage != nil
        guard !hasCurrentData else {
            return false
        }

        let hadPreviousData = previous.fiveHour.usedPercentage != nil || previous.weekly.usedPercentage != nil
        guard hadPreviousData else {
            return false
        }

        if current.isDelayed {
            return true
        }

        guard current.provider == .claude, preservedFailureCount == 0 else {
            return false
        }

        return isTransientClaudeAuthFailure((current.fiveHour.message ?? current.weekly.message ?? "").lowercased())
    }

    private func isTransientClaudeAuthFailure(_ message: String) -> Bool {
        message.contains("credentials not found")
            || message.contains("credentials could not be read")
            || message.contains("authentication failed")
            || message.contains("session expired")
            || message.contains("keychain lookup timed out")
    }

    private func classifyClaudeStatus(message: String) -> AgentStatus {
        let normalized = message.lowercased()

        if normalized.contains("credentials not found")
            || normalized.contains("credentials could not be read") {
            return AgentStatus(provider: .claude, availability: .missingAuth, message: message)
        }
        if normalized.contains("keychain access denied") {
            return AgentStatus(provider: .claude, availability: .accessDenied, message: message)
        }
        if normalized.contains("session expired")
            || normalized.contains("authentication failed") {
            return AgentStatus(provider: .claude, availability: .sessionExpired, message: message)
        }

        return AgentStatus(provider: .claude, availability: .error(message), message: message)
    }

    private func classifyCodexStatus(message: String) -> AgentStatus {
        let normalized = message.lowercased()

        if normalized.contains("not installed or not on path") {
            return AgentStatus(provider: .codex, availability: .notInstalled, message: message)
        }
        if normalized.contains("not logged in")
            || normalized.contains("please log in") {
            return AgentStatus(provider: .codex, availability: .notLoggedIn, message: message)
        }

        return AgentStatus(provider: .codex, availability: .error(message), message: message)
    }

    private func classifyAntigravityStatus(message: String) -> AgentStatus {
        let normalized = message.lowercased()

        if normalized.contains("not installed or not on path") {
            return AgentStatus(provider: .antigravity, availability: .notInstalled, message: message)
        }
        if normalized.contains("please sign in") {
            return AgentStatus(provider: .antigravity, availability: .notLoggedIn, message: message)
        }

        return AgentStatus(provider: .antigravity, availability: .error(message), message: message)
    }

    private func startRefreshLoop(after delay: Duration = .zero) {
        let previousTask = refreshTask
        previousTask?.cancel()
        refreshTask = Task {
            await previousTask?.value
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else {
                return
            }
            await autoRefresh()
            guard autoRefreshInterval != .manual else {
                return
            }
            while !Task.isCancelled {
                var wait = autoRefreshInterval.duration
                if autoRefreshInterval == .automatic, !skippedRefresh, let next = schedule.nextCheck {
                    wait = max(1, next.timeIntervalSinceNow)
                }
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else {
                    break
                }
                await autoRefresh()
            }
        }
    }

    func autoRefresh(now: Date = .now) async {
        // Reset notifications rely on these refreshes, so keep going if any are enabled.
        guard !screensAreAsleep || !refreshNotificationKeys.isEmpty else {
            skippedRefresh = true
            return
        }
        await refresh(dueOnly: autoRefreshInterval == .automatic, now: now)
    }

    /// Nobody can see the usage while the screens are off, so auto refresh waits until they wake.
    private func observeScreenSleep(in center: NotificationCenter) {
        center.publisher(for: NSWorkspace.screensDidSleepNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.screensAreAsleep = true }
            }
            .store(in: &screenObservers)
        center.publisher(for: NSWorkspace.screensDidWakeNotification)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.screensDidWake() }
            }
            .store(in: &screenObservers)
    }

    private func screensDidWake() {
        screensAreAsleep = false
        guard skippedRefresh else {
            return
        }
        skippedRefresh = false
        // Give the network a moment to reconnect.
        startRefreshLoop(after: wakeRefreshDelay)
    }
}

// Persist only the readings and their validity windows, never account details or errors.
private struct CachedUsageWindow: Codable {
    let kind: UsageWindowKind
    let used: Double
    let reset: Date
    let duration: TimeInterval?

    init?(_ window: UsageWindow) {
        guard let used = window.usedPercentage, let reset = window.resetsAt else { return nil }
        kind = window.kind
        self.used = used
        self.reset = reset
        duration = window.duration
    }

    var value: UsageWindow {
        UsageWindow(kind: kind, usedPercentage: used, resetsAt: reset, message: nil, duration: duration)
    }
}
