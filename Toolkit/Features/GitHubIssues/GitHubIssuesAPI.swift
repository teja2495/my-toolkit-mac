import Foundation

struct GitHubUser: Codable, Hashable {
    let login: String
    let avatarURL: URL?

    enum CodingKeys: String, CodingKey {
        case login
        case avatarURL = "avatar_url"
    }
}

struct GitHubLabel: Codable, Hashable, Identifiable {
    let name: String
    let color: String

    var id: String { name }
}

struct GitHubIssue: Codable, Identifiable, Hashable {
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
    struct PullRequestMarker: Codable, Hashable {}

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

struct GitHubRelease: Codable, Identifiable, Hashable {
    struct Asset: Codable, Identifiable, Hashable {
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
    /// Emoji reactions on the release. GitHub leaves it out when there are none.
    let reactions: Reactions?

    /// How many people reacted with each emoji.
    struct Reactions: Codable, Hashable {
        let plusOne: Int
        let minusOne: Int
        let laugh: Int
        let hooray: Int
        let confused: Int
        let heart: Int
        let rocket: Int
        let eyes: Int

        enum CodingKeys: String, CodingKey {
            case laugh, hooray, confused, heart, rocket, eyes
            case plusOne = "+1"
            case minusOne = "-1"
        }

        /// The emoji with at least one reaction, in GitHub's order.
        var counts: [(emoji: String, count: Int)] {
            [("👍", plusOne), ("👎", minusOne), ("😄", laugh), ("🎉", hooray),
             ("😕", confused), ("❤️", heart), ("🚀", rocket), ("👀", eyes)]
                .filter { $0.1 > 0 }
        }
    }

    enum CodingKeys: String, CodingKey {
        case id, name, body, draft, prerelease, author, assets, reactions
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
        /// GitHub asked us to slow down; nothing is sent until this time.
        case rateLimited(until: Date)

        var isUnauthorized: Bool {
            if case .http(401, _) = self { return true }
            return false
        }

        var errorDescription: String? {
            switch self {
            case .rateLimited(let until):
                let minutes = max(1, Int((until.timeIntervalSinceNow / 60).rounded(.up)))
                return "GitHub's rate limit was reached. Try again in \(minutes == 1 ? "a minute" : "\(minutes) minutes")."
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

    /// Sets the labels, and the title when it changes with them, in one request.
    func updateIssue(_ issue: GitHubIssue, labels: [String], title: String?) async throws -> GitHubIssue {
        struct Fields: Encodable {
            let labels: [String]
            let title: String?
        }
        return try await send(
            "PATCH",
            "repos/\(issue.repositoryFullName)/issues/\(issue.number)",
            body: try JSONEncoder().encode(Fields(labels: labels, title: title))
        )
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

    /// Deletes the issue for good. The REST API can't; GraphQL's deleteIssue can, for admins.
    func deleteIssue(_ issue: GitHubIssue) async throws {
        struct NodeID: Decodable { let nodeID: String; enum CodingKeys: String, CodingKey { case nodeID = "node_id" } }
        let node: NodeID = try await send("GET", "repos/\(issue.repositoryFullName)/issues/\(issue.number)")
        let request: [String: Any] = [
            "query": "mutation($id: ID!) { deleteIssue(input: {issueId: $id}) { clientMutationId } }",
            "variables": ["id": node.nodeID],
        ]
        let data = try await sendRaw("POST", "graphql", body: try JSONSerialization.data(withJSONObject: request))
        // GraphQL reports failures with 200 and an "errors" list.
        if let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let errors = reply["errors"] as? [[String: Any]], !errors.isEmpty {
            let message = errors.compactMap { $0["message"] as? String }.joined(separator: " ")
            throw Failure.http(200, message.isEmpty ? "GitHub didn't delete the issue." : message)
        }
    }

    func issueBody(for issue: GitHubIssue) async throws -> GitHubIssueBody {
        try await send("GET", "repos/\(issue.repositoryFullName)/issues/\(issue.number)", media: .full)
    }

    func comments(for issue: GitHubIssue, since: Date? = nil) async throws -> [GitHubComment] {
        var all: [GitHubComment] = []
        var parameters = ["per_page": "100"]
        if let since {
            parameters["since"] = since.formatted(.iso8601)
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
                "since": since.formatted(.iso8601),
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
        var components = URLComponents(url: Self.baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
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

        let isRead = method == "GET"
        let cacheKey = "\(media.accept) \(request.url!.absoluteString)"
        try GitHubRequestGate.checkNotPaused()
        if isRead {
            // Conditional request: a 304 reply costs nothing against the rate limit.
            if let cached = GitHubRequestGate.cached(cacheKey) {
                request.setValue(cached.etag, forHTTPHeaderField: "If-None-Match")
            }
        } else {
            // GitHub asks for at least a second between requests that change things.
            let wait = GitHubRequestGate.reserveWriteSlot()
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        if let http { GitHubRequestGate.note(http) }
        if status == 304, let cached = GitHubRequestGate.cached(cacheKey) {
            return cached.data
        }
        guard (200..<300).contains(status) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            if let http, let until = GitHubRequestGate.pauseIfLimited(http, status: status, message: message ?? "") {
                throw Failure.rateLimited(until: until)
            }
            throw Failure.http(status, message ?? "")
        }
        if isRead, let etag = http?.value(forHTTPHeaderField: "ETag") {
            GitHubRequestGate.store(cacheKey, etag: etag, data: data)
        }
        return data
    }
}

/// Keeps Toolkit within GitHub's REST API rules (docs: "Best practices for using the REST API"):
/// conditional requests with ETags, a pause when GitHub reports a primary or secondary rate limit,
/// and writes spaced a second apart. Shared by every client, so a refreshed token keeps it.
enum GitHubRequestGate {
    private struct Cached {
        let etag: String
        let data: Data
        var lastUsed: Date
    }

    private static var responses: [String: Cached] = [:]
    private static let maxCachedResponses = 300
    private static var pausedUntil: Date?
    private static var nextWrite: Date = .distantPast

    /// Below this many requests left, optional background checks are skipped.
    private static let lowRemaining = 100
    private(set) static var remaining: Int?

    static var isRunningLow: Bool {
        if let pausedUntil, pausedUntil > Date() { return true }
        return (remaining ?? .max) < lowRemaining
    }

    static func checkNotPaused() throws {
        guard let until = pausedUntil else { return }
        if until > Date() { throw GitHubIssuesAPI.Failure.rateLimited(until: until) }
        pausedUntil = nil
    }

    static func cached(_ key: String) -> (etag: String, data: Data)? {
        guard var entry = responses[key] else { return nil }
        entry.lastUsed = Date()
        responses[key] = entry
        return (entry.etag, entry.data)
    }

    static func store(_ key: String, etag: String, data: Data) {
        responses[key] = Cached(etag: etag, data: data, lastUsed: Date())
        guard responses.count > maxCachedResponses else { return }
        // Drop the least recently used quarter.
        let stale = responses.sorted { $0.value.lastUsed < $1.value.lastUsed }.prefix(maxCachedResponses / 4)
        for (key, _) in stale { responses.removeValue(forKey: key) }
    }

    /// Seconds to wait before the next write may be sent.
    static func reserveWriteSlot() -> TimeInterval {
        let now = Date()
        let slot = max(now, nextWrite)
        nextWrite = slot.addingTimeInterval(1)
        return slot.timeIntervalSince(now)
    }

    static func note(_ response: HTTPURLResponse) {
        if let value = response.value(forHTTPHeaderField: "x-ratelimit-remaining"), let count = Int(value) {
            remaining = count
            if count == 0, let reset = resetDate(response) { pausedUntil = reset }
        }
    }

    /// For a rate-limit reply, pauses requests and returns until when. Other errors return nil.
    static func pauseIfLimited(_ response: HTTPURLResponse, status: Int, message: String) -> Date? {
        guard status == 403 || status == 429 else { return nil }
        let until: Date
        if let value = response.value(forHTTPHeaderField: "retry-after"), let seconds = Double(value) {
            until = Date().addingTimeInterval(seconds)
        } else if response.value(forHTTPHeaderField: "x-ratelimit-remaining") == "0", let reset = resetDate(response) {
            until = reset
        } else if status == 429 || message.localizedCaseInsensitiveContains("rate limit") {
            // A secondary limit without a time: GitHub says wait at least a minute.
            until = Date().addingTimeInterval(60)
        } else {
            return nil
        }
        pausedUntil = max(pausedUntil ?? .distantPast, until)
        return pausedUntil
    }

    private static func resetDate(_ response: HTTPURLResponse) -> Date? {
        response.value(forHTTPHeaderField: "x-ratelimit-reset")
            .flatMap(TimeInterval.init)
            .map { Date(timeIntervalSince1970: $0) }
    }
}
