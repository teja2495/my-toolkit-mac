import Foundation

/// Unsent comment and email reply text, kept in this Mac's UserDefaults until it's sent,
/// cleared, or left untouched for a week.
enum ReplyDraftStore {
    private static let key = "githubIssuesReplyDrafts"
    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60

    private struct Draft: Codable {
        var text: String
        var savedAt: Date
    }

    static func githubKey(_ issue: GitHubIssue) -> String { "github:\(issue.key)" }
    static func gmailKey(_ thread: GmailThread) -> String { "gmail:\(thread.id)" }

    static func text(for id: String) -> String {
        load()[id]?.text ?? ""
    }

    /// Empty (or whitespace-only) text removes the draft.
    static func save(_ text: String, for id: String) {
        var drafts = load()
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard drafts.removeValue(forKey: id) != nil else { return }
        } else {
            guard drafts[id]?.text != text else { return }
            drafts[id] = Draft(text: text, savedAt: Date())
        }
        store(drafts)
    }

    /// Drafts older than a week are dropped whenever drafts are read.
    private static func load() -> [String: Draft] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let drafts = try? JSONDecoder().decode([String: Draft].self, from: data)
        else { return [:] }
        let cutoff = Date().addingTimeInterval(-lifetime)
        let fresh = drafts.filter { $0.value.savedAt > cutoff }
        if fresh.count != drafts.count { store(fresh) }
        return fresh
    }

    private static func store(_ drafts: [String: Draft]) {
        if drafts.isEmpty {
            UserDefaults.standard.removeObject(forKey: key)
        } else if let data = try? JSONEncoder().encode(drafts) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
