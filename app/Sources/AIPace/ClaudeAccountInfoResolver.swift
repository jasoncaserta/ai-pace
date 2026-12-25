import Foundation

struct ClaudeAccountInfo: Sendable, Equatable {
    let email: String?
    let displayName: String?
    let organizationName: String?
    let organizationID: String?
    /// The Claude CLI's last usage answer for this account.
    var usage: Usage?

    struct Usage: Sendable, Equatable {
        struct Window: Sendable, Equatable {
            let usedPercent: Double
            let resetsAt: String?
        }
        let date: Date
        let windows: [String: Window]
    }
}

struct ClaudeAccountInfoResolver {
    private let configURL: URL

    init(configURL: URL? = nil) {
        self.configURL = configURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude.json")
    }

    func resolve() -> ClaudeAccountInfo? {
        guard
            FileManager.default.fileExists(atPath: configURL.path),
            let data = try? Data(contentsOf: configURL),
            let object = try? JSONSerialization.jsonObject(with: data),
            let root = object as? [String: Any],
            let oauthAccount = root["oauthAccount"] as? [String: Any]
        else {
            return nil
        }

        let email = oauthAccount["emailAddress"] as? String
        let displayName = oauthAccount["displayName"] as? String
        let organizationName = oauthAccount["organizationName"] as? String

        guard email != nil || displayName != nil || organizationName != nil else {
            return nil
        }

        var usage: ClaudeAccountInfo.Usage?
        if let cached = root["cachedUsageUtilization"] as? [String: Any],
           let accountID = oauthAccount["accountUuid"] as? String, cached["accountUuid"] as? String == accountID,
           let fetchedAt = cached["fetchedAtMs"] as? Double,
           let windows = cached["utilization"] as? [String: Any] {
            usage = .init(date: Date(timeIntervalSince1970: fetchedAt / 1000), windows: windows.compactMapValues {
                guard let window = $0 as? [String: Any], let used = window["utilization"] as? Double else { return nil }
                return .init(usedPercent: used, resetsAt: window["resets_at"] as? String)
            })
        }
        return ClaudeAccountInfo(email: email, displayName: displayName, organizationName: organizationName,
                                 organizationID: oauthAccount["organizationUuid"] as? String,
                                 usage: usage)
    }
}
