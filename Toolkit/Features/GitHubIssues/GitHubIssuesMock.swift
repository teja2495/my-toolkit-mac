import Foundation

// TEMPORARY: remove this file and its two call sites before committing.
// While the snapshot folder exists, the GitHub Issues window reads saved API responses from it
// instead of calling GitHub, so UI work doesn't burn the API rate limit.
// The folder lives outside the repository, so no issue data is committed.
enum GitHubIssuesMock {
    static let folder = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Toolkit/GitHubIssuesMock", isDirectory: true)

    static var isEnabled: Bool {
        FileManager.default.fileExists(atPath: folder.path)
    }

    /// "repos/o/r/issues/5/comments" with page 1 → "repos_o_r_issues_5_comments_1.json".
    static func data(path: String, query: [String: String]) throws -> Data {
        var name = path.replacingOccurrences(of: "/", with: "_")
        if let state = query["state"] { name += "_\(state)" }
        if let page = query["page"] { name += "_\(page)" }
        return try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
    }
}
