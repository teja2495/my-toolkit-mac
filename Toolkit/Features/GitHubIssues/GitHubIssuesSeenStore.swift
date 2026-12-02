import Foundation

/// Remembers when each issue was last opened in Toolkit. Stored only in this Mac's UserDefaults.
final class GitHubIssuesSeenStore {
    private static let seenKey = "githubIssuesSeenDates"
    private static let baselineKey = "githubIssuesSeenBaseline"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Self.baselineKey) == nil {
            // Comments from before the first launch count as read, so the list doesn't start all dots.
            defaults.set(Date(), forKey: Self.baselineKey)
        }
    }

    /// Comments after this date are unread.
    func lastSeen(_ key: String) -> Date {
        let seen = defaults.dictionary(forKey: Self.seenKey) as? [String: Date]
        return seen?[key] ?? baseline
    }

    /// Whether the issue has ever been opened in Toolkit.
    func hasOpened(_ key: String) -> Bool {
        (defaults.dictionary(forKey: Self.seenKey) as? [String: Date])?[key] != nil
    }

    func markSeen(_ key: String, at date: Date = Date()) {
        var seen = defaults.dictionary(forKey: Self.seenKey) as? [String: Date] ?? [:]
        seen[key] = date
        defaults.set(seen, forKey: Self.seenKey)
    }

    /// Drops issues that no longer show up, so the dictionary doesn't grow forever.
    func prune(keeping keys: Set<String>) {
        guard var seen = defaults.dictionary(forKey: Self.seenKey) as? [String: Date] else { return }
        seen = seen.filter { keys.contains($0.key) }
        defaults.set(seen, forKey: Self.seenKey)
    }

    var baseline: Date {
        defaults.object(forKey: Self.baselineKey) as? Date ?? Date()
    }
}
