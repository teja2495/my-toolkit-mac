import Foundation

struct GitHubUser: Decodable, Hashable {
    let login: String
    let avatarURL: URL?

    enum CodingKeys: String, CodingKey {
        case login
        case avatarURL = "avatar_url"
    }
}

struct GitHubLabel: Decodable, Hashable, Identifiable {
    let name: String
    let color: String

    var id: String { name }
}

struct GitHubIssue: Decodable, Identifiable, Hashable {
    let id: Int
    let number: Int
    var title: String
    let htmlURL: URL
    let repositoryURL: URL
    let user: GitHubUser
    var labels: [GitHubLabel]
    var comments: Int
    var state: String
    let createdAt: Date
    let updatedAt: Date
    var closedAt: Date?
    let pullRequest: PullRequestMarker?

    /// Present only on pull requests, which the issues API also returns.
    struct PullRequestMarker: Decodable, Hashable {}

    enum CodingKeys: String, CodingKey {
        case id, number, title, user, labels, comments, state
        case pullRequest = "pull_request"
        case htmlURL = "html_url"
        case repositoryURL = "repository_url"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case closedAt = "closed_at"
    }

    var isOpen: Bool { state == "open" }

    /// "owner/repo"
    var repositoryFullName: String {
        repositoryURL.pathComponents.suffix(2).joined(separator: "/")
    }

    var repositoryOwner: String {
        repositoryURL.deletingLastPathComponent().lastPathComponent
    }

    var repositoryName: String {
        repositoryURL.lastPathComponent
    }

    /// Stable key for local read state: "owner/repo#123".
    var key: String {
        "\(repositoryFullName)#\(number)"
    }
}

/// An issue with its rendered body, as GitHub returns it for the `full` media type.
struct GitHubIssueBody: Decodable {
    let state: String
    /// "completed", "not_planned", "duplicate", "reopened", or nil.
    let stateReason: String?
    /// Markdown source, for editing.
    let body: String?
    let bodyHTML: String?
    let authorAssociation: String?

    enum CodingKeys: String, CodingKey {
        case state, body
        case stateReason = "state_reason"
        case bodyHTML = "body_html"
        case authorAssociation = "author_association"
    }
}

struct GitHubComment: Decodable, Identifiable {
    let id: Int
    let user: GitHubUser
    let createdAt: Date
    /// Markdown source, for editing.
    let body: String?
    let bodyHTML: String?
    let htmlURL: URL
    let authorAssociation: String?

    enum CodingKeys: String, CodingKey {
        case id, user, body
        case createdAt = "created_at"
        case bodyHTML = "body_html"
        case htmlURL = "html_url"
        case authorAssociation = "author_association"
    }
}

struct GitHubRelease: Decodable, Identifiable, Hashable {
    struct Asset: Decodable, Identifiable, Hashable {
        let id: Int
        let name: String
        let size: Int
        let downloadCount: Int
        let contentType: String?
        let updatedAt: Date
        let browserDownloadURL: URL

        enum CodingKeys: String, CodingKey {
            case id, name, size
            case downloadCount = "download_count"
            case contentType = "content_type"
            case updatedAt = "updated_at"
            case browserDownloadURL = "browser_download_url"
        }
    }

    let id: Int
    let tagName: String
    let name: String?
    /// Markdown source of the notes, for editing.
    let body: String?
    let bodyHTML: String?
    let htmlURL: URL
    let draft: Bool
    let prerelease: Bool
    let createdAt: Date
    let publishedAt: Date?
    let targetCommitish: String?
    let author: GitHubUser?
    let assets: [Asset]
    let zipballURL: URL?
    let tarballURL: URL?

    enum CodingKeys: String, CodingKey {
        case id, name, body, draft, prerelease, author, assets
        case tagName = "tag_name"
        case bodyHTML = "body_html"
        case htmlURL = "html_url"
        case createdAt = "created_at"
        case publishedAt = "published_at"
        case targetCommitish = "target_commitish"
        case zipballURL = "zipball_url"
        case tarballURL = "tarball_url"
    }

    var title: String { (name?.isEmpty == false) ? name! : tagName }
    var date: Date { publishedAt ?? createdAt }
}

private struct NotificationThread: Decodable {
    struct Subject: Decodable {
        let url: URL?
    }

    let subject: Subject
    let lastReadAt: Date?

    enum CodingKeys: String, CodingKey {
        case subject
        case lastReadAt = "last_read_at"
    }
}

/// GitHub REST client for the Quick Search repository: reads issues, and edits their title, description, state, labels and comments.
final class GitHubIssuesAPI {
    /// The only repository this window shows.
    static let repository = "teja2495/quick-search"
    static let issuesPageURL = URL(string: "https://github.com/\(repository)/issues")!

    enum Failure: LocalizedError {
        case http(Int, String)

        var errorDescription: String? {
            switch self {
            case .http(401, _):
                return "GitHub rejected the CLI token. Run `gh auth login` in Terminal, then refresh."
            case .http(let status, let message):
                return message.isEmpty ? "GitHub returned an error (\(status))." : message
            }
        }
    }

    private static let baseURL = URL(string: "https://api.github.com")!
    private let token: String
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(token: String) {
        self.token = token
    }

    func currentUser() async throws -> GitHubUser {
        try await send("GET", "user")
    }

    /// Issues (not pull requests) in the Quick Search repository, newest activity first.
    func issues(state: String, maxPages: Int) async throws -> [GitHubIssue] {
        var all: [GitHubIssue] = []
        for page in 1...maxPages {
            let batch: [GitHubIssue] = try await send("GET", "repos/\(Self.repository)/issues", query: [
                "state": state,
                "sort": "updated",
                "direction": "desc",
                "per_page": "100",
                "page": String(page),
            ])
            all.append(contentsOf: batch.filter { $0.pullRequest == nil })
            if batch.count < 100 { break }
        }
        return all
    }

    /// The newest releases, with notes rendered as HTML.
    func releases() async throws -> [GitHubRelease] {
        try await send("GET", "repos/\(Self.repository)/releases", query: ["per_page": "5"], media: .full)
    }

    /// Replaces a release's notes and returns the release as it is now.
    func updateReleaseNotes(_ release: GitHubRelease, body: String) async throws -> GitHubRelease {
        try await send(
            "PATCH",
            "repos/\(Self.repository)/releases/\(release.id)",
            body: try JSONEncoder().encode(["body": body]),
            media: .full
        )
    }

    /// Every label defined in the Quick Search repository.
    func labels() async throws -> [GitHubLabel] {
        try await send("GET", "repos/\(Self.repository)/labels", query: ["per_page": "100"])
    }

    /// Replaces the issue's labels and returns the labels it has now.
    func setLabels(_ names: [String], on issue: GitHubIssue) async throws -> [GitHubLabel] {
        let body = try JSONEncoder().encode(["labels": names])
        return try await send("PUT", "repos/\(issue.repositoryFullName)/issues/\(issue.number)/labels", body: body)
    }

    func createIssue(title: String, body: String, labels: [String]) async throws -> GitHubIssue {
        struct NewIssue: Encodable {
            let title: String
            let body: String
            let labels: [String]
        }
        return try await send(
            "POST",
            "repos/\(Self.repository)/issues",
            body: try JSONEncoder().encode(NewIssue(title: title, body: body, labels: labels))
        )
    }

    func addComment(_ text: String, to issue: GitHubIssue) async throws -> GitHubComment {
        let body = try JSONEncoder().encode(["body": text])
        return try await send("POST", "repos/\(issue.repositoryFullName)/issues/\(issue.number)/comments", body: body, media: .full)
    }

    /// Changes the title and/or description; returns the issue as it is now.
    func updateIssue(
        _ issue: GitHubIssue,
        title: String? = nil,
        body: String? = nil,
        state: String? = nil,
        stateReason: String? = nil
    ) async throws -> GitHubIssueBody {
        var fields: [String: String] = [:]
        fields["title"] = title
        fields["body"] = body
        fields["state"] = state
        fields["state_reason"] = stateReason
        return try await send(
            "PATCH",
            "repos/\(issue.repositoryFullName)/issues/\(issue.number)",
            body: try JSONEncoder().encode(fields),
            media: .full
        )
    }

    func updateComment(_ comment: GitHubComment, on issue: GitHubIssue, body: String) async throws -> GitHubComment {
        try await send(
            "PATCH",
            "repos/\(issue.repositoryFullName)/issues/comments/\(comment.id)",
            body: try JSONEncoder().encode(["body": body]),
            media: .full
        )
    }

    func deleteComment(_ comment: GitHubComment, on issue: GitHubIssue) async throws {
        _ = try await sendRaw("DELETE", "repos/\(issue.repositoryFullName)/issues/comments/\(comment.id)")
    }

    func issueBody(for issue: GitHubIssue) async throws -> GitHubIssueBody {
        try await send("GET", "repos/\(issue.repositoryFullName)/issues/\(issue.number)", media: .full)
    }

    func comments(for issue: GitHubIssue, since: Date? = nil) async throws -> [GitHubComment] {
        var all: [GitHubComment] = []
        var parameters = ["per_page": "100"]
        if let since {
            parameters["since"] = ISO8601DateFormatter().string(from: since)
        }
        for page in 1...5 {
            parameters["page"] = String(page)
            let batch: [GitHubComment] = try await send(
                "GET",
                "repos/\(issue.repositoryFullName)/issues/\(issue.number)/comments",
                query: parameters,
                media: .full
            )
            all.append(contentsOf: batch)
            if batch.count < 100 { break }
        }
        return all
    }

    /// When each issue thread was last read on GitHub, keyed like `GitHubIssue.key`.
    /// Best effort: an empty result just means GitHub's read state isn't used.
    func lastReadDates(since: Date) async -> [String: Date] {
        let threads: [NotificationThread]
        do {
            threads = try await send("GET", "notifications", query: [
                "all": "true",
                "since": ISO8601DateFormatter().string(from: since),
                "per_page": "50",
            ])
        } catch {
            return [:]
        }
        var result: [String: Date] = [:]
        for thread in threads {
            guard let url = thread.subject.url, let lastReadAt = thread.lastReadAt else { continue }
            // .../repos/{owner}/{repo}/issues/{number}
            let parts = url.pathComponents
            guard parts.count >= 6, parts[parts.count - 2] == "issues" else { continue }
            let key = "\(parts[parts.count - 4])/\(parts[parts.count - 3])#\(parts[parts.count - 1])"
            result[key] = max(result[key] ?? .distantPast, lastReadAt)
        }
        return result
    }

    private enum Media {
        case json, full

        var accept: String {
            switch self {
            case .json: return "application/vnd.github+json"
            case .full: return "application/vnd.github.full+json"
            }
        }
    }

    private func send<T: Decodable>(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        body: Data? = nil,
        media: Media = .json
    ) async throws -> T {
        try decoder.decode(T.self, from: try await sendRaw(method, path, query: query, body: body, media: media))
    }

    private func sendRaw(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        body: Data? = nil,
        media: Media = .json
    ) async throws -> Data {
        if GitHubIssuesMock.isEnabled, method == "GET" { // TEMPORARY mock data
            return try GitHubIssuesMock.data(path: path, query: query)
        }
        var components = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        // TEMPORARY: mock mode has no token, but writes still go to GitHub.
        let token = token.isEmpty ? try await GitHubCLI.token() : token
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(media.accept, forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Toolkit-macOS", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw Failure.http(status, message ?? "")
        }
        return data
    }
}
