import Combine
import Foundation

@MainActor
final class GitHubIssuesModel: ObservableObject {
    struct Detail {
        var issue: GitHubIssue
        var body: GitHubIssueBody
        var comments: [GitHubComment]
        /// Comments after this were unread when the issue was opened.
        let previouslySeen: Date
        let viewerLogin: String?

        var isOpen: Bool { body.state == "open" }

        /// People in the thread you can @mention, latest commenters first, without yourself.
        var participants: [GitHubUser] {
            var seen: Set<String> = []
            return (comments.reversed().map(\.user) + [issue.user]).filter { user in
                user.login != viewerLogin && seen.insert(user.login.lowercased()).inserted
            }
        }
    }

    enum DetailState {
        case none
        case loading
        case loaded(Detail)
        case failed(String)
    }

    static let closedLimit = 10

    /// Open issues with these labels are parked in the sidebar's Other section.
    static let otherLabels: Set<String> = ["pending-release", "evidence required / invalid", "low-priority"]

    static func isOther(_ issue: GitHubIssue) -> Bool {
        issue.labels.contains { otherLabels.contains($0.name.lowercased()) }
    }

    /// Open Quick Search issues that pass the label filter.
    @Published private(set) var issues: [GitHubIssue] = []
    @Published private(set) var unreadKeys: Set<String> = []
    /// Issues never opened in Toolkit, created since you started using it. Tracked on this Mac only.
    @Published private(set) var newKeys: Set<String> = []
    /// An image shown full size over the window.
    struct ViewedImage: Equatable {
        let url: URL
        /// Its position on the issue page, to find it again after a reload.
        let index: Int
        /// The URL came from a reload, so failing again is final.
        var isFresh = false
    }

    @Published var viewedImage: ViewedImage?
    /// Set while reloading the issue to get a fresh link for the viewed image.
    private var reopenImageIndex: Int?

    // MARK: Latest release

    /// The newest releases; the sidebar shows only the latest one, as a card above the issues.
    @Published private(set) var releases: [GitHubRelease] = []
    @Published private(set) var releasesError: String?
    private var releasesTask: Task<Void, Never>?

    /// The detail pane shows the latest release instead of an issue.
    @Published private(set) var isShowingRelease = false

    /// The newest published, non-prerelease release, which GitHub calls Latest.
    var latestRelease: GitHubRelease? {
        releases.first { !$0.draft && !$0.prerelease }
    }

    var latestReleaseID: GitHubRelease.ID? { latestRelease?.id }

    func showLatestRelease() {
        selection = nil
        isComposingIssue = false
        isShowingRelease = true
    }

    func refreshReleases() {
        releasesTask?.cancel()
        releasesError = nil
        releasesTask = Task { [weak self] in
            guard let self else { return }
            do {
                let found = try await self.client().releases()
                guard !Task.isCancelled else { return }
                self.releases = Array(found.prefix(5))
                self.saveCache()
            } catch {
                guard !Task.isCancelled else { return }
                self.releasesError = error.localizedDescription
            }
        }
    }

    func updateReleaseNotes(_ release: GitHubRelease, body: String) async throws {
        let updated = try await client().updateReleaseNotes(release, body: body)
        if let index = releases.firstIndex(where: { $0.id == release.id }) { releases[index] = updated }
    }

    /// "Update with latest code" runs, keyed by release ID.
    @Published private(set) var apkUpdates: [GitHubRelease.ID: ReleaseAPKUpdater.Progress] = [:]

    /// Builds the latest main, signs it with the release key and replaces the release's APK.
    func updateReleaseAPK(_ release: GitHubRelease) {
        guard apkUpdates[release.id]?.isRunning != true else { return }
        apkUpdates[release.id] = .init(status: "Starting…", isRunning: true)
        Task {
            await ReleaseAPKUpdater.run(tag: release.tagName) { [weak self] progress in
                self?.apkUpdates[release.id] = progress
            }
            if apkUpdates[release.id]?.error == nil { refreshReleases() }
        }
    }

    /// ⌘R and Reload: the issues and the latest release.
    func refreshCurrent() {
        refresh()
        refreshReleases()
    }

    /// Showing the new-issue form in the detail pane.
    @Published var isComposingIssue = false {
        didSet { if isComposingIssue { isShowingRelease = false } }
    }

    func startNewIssue() {
        selection = nil
        isComposingIssue = true
    }

    /// Text size for the window, changed with ⌘⇧+ / ⌘⇧−. Kept between launches.
    @Published private(set) var textScale: CGFloat = {
        let saved = UserDefaults.standard.double(forKey: GitHubIssuesModel.textScaleKey)
        return saved > 0 ? saved : 1
    }()
    private static let textScaleKey = "githubIssues.textScale"
    private static let textScales: [CGFloat] = [0.8, 0.9, 1, 1.1, 1.2, 1.35, 1.5, 1.7]

    func changeTextScale(by steps: Int) {
        let current = Self.textScales.firstIndex { $0 >= textScale - 0.001 } ?? 2
        let next = min(max(current + steps, 0), Self.textScales.count - 1)
        textScale = Self.textScales[next]
        UserDefaults.standard.set(Double(textScale), forKey: Self.textScaleKey)
    }

    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastRefreshed: Date?
    @Published private(set) var detail: DetailState = .none {
        didSet {
            if case .loaded(let loaded) = detail { detailCache[loaded.issue.id] = loaded }
        }
    }
    /// Issues already opened this session, shown straight away on return while a fresh copy loads.
    private var detailCache: [Int: Detail] = [:]

    /// The most recently closed issues, shown only on request.
    @Published private(set) var closedIssues: [GitHubIssue] = []
    @Published private(set) var isLoadingClosed = false
    @Published var showsClosed = false {
        didSet {
            guard showsClosed != oldValue else { return }
            if showsClosed { loadClosed() }
        }
    }

    @Published var selection: GitHubIssue.ID? {
        didSet {
            guard selection != oldValue else { return }
            if selection != nil { isShowingRelease = false }
            if let issue = (issues + closedIssues).first(where: { $0.id == selection }) {
                selectedIssue = issue
            } else if selection == nil {
                selectedIssue = nil
            }
            loadDetail()
        }
    }
    /// Kept separately so the open issue stays selected when the list it came from changes.
    @Published private(set) var selectedIssue: GitHubIssue?

    /// Every label in the repository, loaded the first time the label picker opens.
    @Published private(set) var availableLabels: [GitHubLabel] = []
    @Published private(set) var labelsError: String?
    private var labelsLoaded = false

    var filter = GitHubIssuesFilter()

    private let seenStore = GitHubIssuesSeenStore()
    private var api: GitHubIssuesAPI?
    private var viewerLogin: String?
    private var refreshTask: Task<Void, Never>?
    private var closedTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?

    init() {
        loadCache()
    }

    // MARK: - Cache

    /// The last list and release, saved so the window opens with them while fresh data loads.
    private struct Cache: Codable {
        var issues: [GitHubIssue]
        var unreadKeys: Set<String>
        var newKeys: Set<String>
        var releases: [GitHubRelease]
        var savedAt: Date
    }

    private static let cacheURL: URL? = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Toolkit", isDirectory: true)
        .appendingPathComponent("github-issues-cache.json")

    private func loadCache() {
        guard let url = Self.cacheURL, let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let cache = try? decoder.decode(Cache.self, from: data) else { return }
        issues = cache.issues
        unreadKeys = cache.unreadKeys
        newKeys = cache.newKeys
        releases = cache.releases
        lastRefreshed = cache.savedAt
        selection = issues.first(where: { !newKeys.contains($0.key) })?.id
    }

    private func saveCache() {
        guard let url = Self.cacheURL else { return }
        let cache = Cache(
            issues: issues, unreadKeys: unreadKeys, newKeys: newKeys,
            releases: releases, savedAt: lastRefreshed ?? Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(cache) else { return }
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    func refresh() {
        refreshTask?.cancel()
        isLoading = true
        errorMessage = nil
        labelsLoaded = false
        refreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let api = try await self.client()
                let filter = self.filter
                let found = try await api.issues(state: "open", maxPages: 5)
                    // The Other section's labels always show there, even if Settings hides them.
                    .filter { filter.matches($0) || Self.isOther($0) }
                    .sorted { $0.createdAt > $1.createdAt }
                guard !Task.isCancelled else { return }
                self.issues = found
                self.lastRefreshed = Date()
                self.isLoading = false
                self.seenStore.prune(keeping: Set(found.map(\.key)))
                let baseline = self.seenStore.baseline
                self.newKeys = Set(found.filter {
                    !self.seenStore.hasOpened($0.key) && $0.createdAt > baseline
                }.map(\.key))
                self.unreadKeys = await self.findUnread(in: found, api: api)
                self.saveCache()
                if self.selection == nil {
                    // Leave new issues unopened so they stay in the New section.
                    self.selection = found.first(where: { !self.newKeys.contains($0.key) })?.id
                } else if let selected = self.selectedIssue, self.unreadKeys.contains(selected.key) {
                    // New comments on the open issue: show them.
                    self.loadDetail()
                } else if case .failed = self.detail {
                    self.loadDetail()
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                // A failed token may have expired; ask the CLI again next time.
                self.api = nil
            }
        }
        if showsClosed { loadClosed() }
    }

    func reloadDetail() {
        loadDetail()
    }

    /// GitHub's signed image links expire after a few minutes. Reload the issue for fresh ones,
    /// then show the same image again.
    func refreshViewedImage() {
        guard let viewedImage, !viewedImage.isFresh else { return }
        reopenImageIndex = viewedImage.index
        loadDetail()
    }

    // MARK: - Closed

    private func loadClosed() {
        closedTask?.cancel()
        isLoadingClosed = true
        closedTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { self.isLoadingClosed = false } }
            guard let api = try? await self.client() else { return }
            // Closed issues with the most recent activity (comments, edits, closing), newest first.
            let found = (try? await api.issues(state: "closed", maxPages: 1)) ?? []
            guard !Task.isCancelled else { return }
            self.closedIssues = Array(
                found.sorted { $0.updatedAt > $1.updatedAt }.prefix(Self.closedLimit)
            )
        }
    }

    // MARK: - Detail

    private func loadDetail() {
        detailTask?.cancel()
        guard let issue = selectedIssue else {
            detail = .none
            return
        }
        let cached = detailCache[issue.id]
        if var cached {
            cached.issue = issue
            detail = .loaded(cached)
        } else {
            detail = .loading
        }
        let previouslySeen = effectiveLastSeen(issue.key, gitHubLastRead: nil)
        detailTask = Task { [weak self] in
            guard let self else { return }
            do {
                let api = try await self.client()
                async let body = api.issueBody(for: issue)
                async let comments = api.comments(for: issue)
                let loaded = Detail(
                    issue: issue,
                    body: try await body,
                    comments: try await comments,
                    previouslySeen: previouslySeen,
                    viewerLogin: self.viewerLogin
                )
                guard !Task.isCancelled, self.selectedIssue?.id == issue.id else { return }
                self.detail = .loaded(loaded)
                if let index = self.reopenImageIndex {
                    self.reopenImageIndex = nil
                    let urls = GitHubIssueHTML.imageURLs(for: loaded)
                    self.viewedImage = index < urls.count
                        ? ViewedImage(url: urls[index], index: index, isFresh: true)
                        : nil
                }
                self.seenStore.markSeen(issue.key)
                self.unreadKeys.remove(issue.key)
                self.newKeys.remove(issue.key)
            } catch {
                guard !Task.isCancelled, self.selectedIssue?.id == issue.id else { return }
                // Keep showing the earlier copy if there is one.
                if cached == nil { self.detail = .failed(error.localizedDescription) }
                if self.reopenImageIndex != nil {
                    // Couldn't get a fresh link either; let the viewer say so.
                    self.reopenImageIndex = nil
                    self.viewedImage?.isFresh = true
                }
            }
        }
    }

    // MARK: - Labels and comments

    func loadLabelsIfNeeded() async {
        guard !labelsLoaded else { return }
        do {
            let labels = try await client().labels()
            availableLabels = labels.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            labelsError = nil
            labelsLoaded = true
        } catch {
            labelsError = error.localizedDescription
        }
    }

    func setLabels(_ names: [String], on issue: GitHubIssue) async throws {
        let labels = try await client().setLabels(names, on: issue)
        var updated = currentCopy(of: issue)
        updated.labels = labels
        replace(updated)
    }

    /// Creates an issue, adds it to the top of the list and selects it.
    func createIssue(title: String, body: String, labels: [String]) async throws {
        let issue = try await client().createIssue(title: title, body: body, labels: labels)
        seenStore.markSeen(issue.key)
        issues.insert(issue, at: 0)
        selection = issue.id
    }

    func postComment(_ text: String, on issue: GitHubIssue) async throws {
        let comment = try await client().addComment(text, to: issue)
        var updated = currentCopy(of: issue)
        updated.comments += 1
        replace(updated)
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.comments.append(comment)
            detail = .loaded(loaded)
        }
        seenStore.markSeen(issue.key)
    }

    func updateTitle(_ title: String, on issue: GitHubIssue) async throws {
        _ = try await client().updateIssue(issue, title: title)
        var updated = currentCopy(of: issue)
        updated.title = title
        replace(updated)
    }

    /// Closes the issue ("completed" or "not_planned") or reopens it (`reason` nil).
    func setState(open: Bool, reason: String?, on issue: GitHubIssue) async throws {
        let body = try await client().updateIssue(
            issue,
            state: open ? "open" : "closed",
            stateReason: open ? nil : reason
        )
        var updated = currentCopy(of: issue)
        let wasOpen = updated.isOpen
        updated.state = body.state
        updated.closedAt = body.state == "open" ? nil : (updated.closedAt ?? Date())
        if wasOpen != updated.isOpen {
            // Move it between the Open and Closed lists.
            issues.removeAll { $0.id == issue.id }
            closedIssues.removeAll { $0.id == issue.id }
            if updated.isOpen { issues.insert(updated, at: 0) } else { closedIssues.insert(updated, at: 0) }
        }
        replace(updated)
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.body = body
            detail = .loaded(loaded)
        }
    }

    func updateDescription(_ text: String, on issue: GitHubIssue) async throws {
        let body = try await client().updateIssue(issue, body: text)
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.body = body
            detail = .loaded(loaded)
        }
    }

    func updateComment(_ comment: GitHubComment, on issue: GitHubIssue, body: String) async throws {
        let updated = try await client().updateComment(comment, on: issue, body: body)
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id,
           let index = loaded.comments.firstIndex(where: { $0.id == comment.id }) {
            loaded.comments[index] = updated
            detail = .loaded(loaded)
        }
    }

    func deleteComment(_ comment: GitHubComment, on issue: GitHubIssue) async throws {
        try await client().deleteComment(comment, on: issue)
        var updated = currentCopy(of: issue)
        updated.comments = max(0, updated.comments - 1)
        replace(updated)
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.comments.removeAll { $0.id == comment.id }
            detail = .loaded(loaded)
        }
    }

    private func currentCopy(of issue: GitHubIssue) -> GitHubIssue {
        (issues + closedIssues).first(where: { $0.id == issue.id }) ?? issue
    }

    /// Puts a changed issue everywhere it is shown.
    private func replace(_ issue: GitHubIssue) {
        if let index = issues.firstIndex(where: { $0.id == issue.id }) { issues[index] = issue }
        if let index = closedIssues.firstIndex(where: { $0.id == issue.id }) { closedIssues[index] = issue }
        if selectedIssue?.id == issue.id { selectedIssue = issue }
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.issue = issue
            detail = .loaded(loaded)
        }
    }

    private func client() async throws -> GitHubIssuesAPI {
        if let api { return api }
        let api = GitHubIssuesAPI(token: try await GitHubCLI.token())
        viewerLogin = try await api.currentUser().login
        self.api = api
        return api
    }

    // MARK: - Unread

    private func effectiveLastSeen(_ key: String, gitHubLastRead: Date?) -> Date {
        max(seenStore.lastSeen(key), gitHubLastRead ?? .distantPast)
    }

    /// An issue is unread when someone else commented after it was last opened here or read on GitHub.
    private func findUnread(in issues: [GitHubIssue], api: GitHubIssuesAPI) async -> Set<String> {
        let lastRead = await api.lastReadDates(since: seenStore.baseline)
        let viewer = viewerLogin
        let candidates = issues.compactMap { issue -> (GitHubIssue, String, Date)? in
            let seen = effectiveLastSeen(issue.key, gitHubLastRead: lastRead[issue.key])
            guard issue.comments > 0, issue.updatedAt > seen else { return nil }
            return (issue, issue.key, seen)
        }
        return await withTaskGroup(of: String?.self) { group in
            for (issue, key, seen) in candidates {
                group.addTask { @MainActor in
                    guard let comments = try? await api.comments(for: issue, since: seen) else { return nil }
                    let hasNew = comments.contains { $0.createdAt > seen && $0.user.login != viewer }
                    return hasNew ? key : nil
                }
            }
            var keys: Set<String> = []
            for await key in group {
                if let key { keys.insert(key) }
            }
            return keys
        }
    }
}
