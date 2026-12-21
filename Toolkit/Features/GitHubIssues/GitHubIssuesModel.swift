import Combine
import Foundation

/// The kind labels and the title prefix each one puts on an issue, e.g. "[Bug] Crash on launch".
enum GitHubIssueKind {
    static let prefixes: [(label: String, prefix: String)] = [
        ("feature", "[Feature]"),
        ("enhancement", "[Enhancement]"),
        ("bug", "[Bug]"),
        ("question", "[Question]"),
        ("other", "[Other]"),
    ]

    static func isKind(_ label: String) -> Bool {
        prefixes.contains { $0.label == label.lowercased() }
    }

    /// The kinds of the prefixes the title starts with, in title order, and the title after them.
    private static func splitPrefixes(_ title: String) -> (kinds: [String], rest: String) {
        var rest = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var kinds: [String] = []
        while let kind = prefixes.first(where: { rest.lowercased().hasPrefix($0.prefix.lowercased()) }) {
            if !kinds.contains(kind.label) { kinds.append(kind.label) }
            rest = String(rest.dropFirst(kind.prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        return (kinds, rest)
    }

    /// The title without its kind prefixes, if it has any.
    static func strippingPrefix(_ title: String) -> String {
        splitPrefixes(title).rest
    }

    /// The title with the prefixes for `labels` in `prefixes` order, e.g. "[Enhancement] [Bug] ...",
    /// or with no prefix when none of them is a kind.
    static func title(_ title: String, kinds labels: [String]) -> String {
        let rest = strippingPrefix(title)
        let lowered = Set(labels.map { $0.lowercased() })
        let prefix = prefixes.filter { lowered.contains($0.label) }.map(\.prefix).joined(separator: " ")
        guard !prefix.isEmpty else { return rest }
        return rest.isEmpty ? "\(prefix) " : "\(prefix) \(rest)"
    }

    /// The kind labels among `labels`, in `prefixes` order.
    static func kinds(of labels: [String]) -> [String] {
        let lowered = Set(labels.map { $0.lowercased() })
        return prefixes.map(\.label).filter(lowered.contains)
    }

    /// Kinds whose prefix is added to a loaded issue that lacks one.
    private static let autoPrefixed: Set<String> = ["feature", "enhancement", "bug"]

    /// The title an issue labelled feature, enhancement or bug should get, or nil if it's fine as is.
    /// Prefixes already there of those kinds, or of any kind the issue is labelled with, are kept.
    static func missingPrefixTitle(_ title: String, labels: [String]) -> String? {
        let labelled = kinds(of: labels)
        let wanted = labelled.filter(autoPrefixed.contains)
        let current = splitPrefixes(title).kinds
        guard !wanted.isEmpty, !Set(wanted).isSubset(of: current) else { return nil }
        let kept = current.filter { autoPrefixed.contains($0) || labelled.contains($0) }
        return self.title(title, kinds: kept + labelled)
    }
}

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
    static let otherLabels: Set<String> = ["pending-release", "evidence required / invalid", "need-more-info", "low-priority"]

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

    private var releasesFetchedAt: Date?

    /// `force` is for ⌘R; otherwise a copy younger than `freshness` is kept.
    func refreshReleases(force: Bool = true) {
        if !force, let fetched = releasesFetchedAt, Date().timeIntervalSince(fetched) < Self.freshness { return }
        releasesTask?.cancel()
        releasesError = nil
        releasesTask = Task { [weak self] in
            guard let self else { return }
            do {
                let found = try await self.client().releases()
                guard !Task.isCancelled else { return }
                self.releasesFetchedAt = Date()
                let latest = Array(found.prefix(5))
                if latest != self.releases { self.releases = latest }
                self.saveCache()
            } catch {
                guard !Task.isCancelled else { return }
                self.releasesError = error.localizedDescription
                // No release to show by default: fall back to the first issue.
                if self.isShowingRelease, self.latestRelease == nil, self.selection == nil {
                    self.selection = self.issues.first(where: { !self.newKeys.contains($0.key) })?.id
                }
            }
        }
    }

    func updateReleaseNotes(_ release: GitHubRelease, body: String) async throws {
        let updated = try await client().updateReleaseNotes(release, body: body)
        if let index = releases.firstIndex(where: { $0.id == release.id }) { releases[index] = updated }
    }

    private static let apkCommitsKey = "githubIssues.apkCommits"

    /// The commit each APK uploaded by "Upload new APK" was built from, keyed by asset ID.
    /// A new upload gets a new asset ID, so an entry never describes a different file.
    @Published private(set) var apkCommits: [GitHubRelease.Asset.ID: String] = {
        let saved = UserDefaults.standard.dictionary(forKey: "githubIssues.apkCommits") as? [String: String] ?? [:]
        return Dictionary(uniqueKeysWithValues: saved.compactMap { key, value in Int(key).map { ($0, value) } })
    }()

    /// "Upload new APK" runs, keyed by release ID.
    @Published private(set) var apkUpdates: [GitHubRelease.ID: ReleaseAPKUpdater.Progress] = [:]
    private var apkUpdateTasks: [GitHubRelease.ID: Task<Void, Never>] = [:]

    /// The "Generate AAB" run, or how the last one went.
    @Published private(set) var aabBuild: ReleaseAPKUpdater.Progress?
    private var aabBuildTask: Task<Void, Never>?

    /// The "Publish to F-Droid" run, or how the last one went.
    @Published private(set) var fdroidPublish: ReleaseAPKUpdater.Progress?
    private var fdroidPublishTask: Task<Void, Never>?
    /// What main would send to F-Droid; nil until it's been read.
    @Published private(set) var fdroidCandidate: ReleaseFDroidPublisher.Candidate?

    /// The APK upload, the AAB build and the F-Droid publish never run at the same time.
    private var isBuildingRelease: Bool {
        aabBuild?.isRunning == true || fdroidPublish?.isRunning == true || apkUpdates.values.contains(where: \.isRunning)
    }

    /// Builds a signed app bundle for Google Play and puts it on the Desktop.
    func generateAAB(_ options: ReleaseAABBuilder.Options) {
        guard !isBuildingRelease else { return }
        apkUpdates = [:]
        fdroidPublish = nil
        aabBuild = .init(status: "Starting", isRunning: true)
        aabBuildTask = Task {
            await ReleaseAABBuilder.run(options) { [weak self] progress in
                self?.aabBuild = progress
            }
            aabBuildTask = nil
        }
    }

    /// Stop on a running AAB build, offered only until the version code is pushed.
    func stopAAB() {
        guard var progress = aabBuild, progress.isRunning, progress.canStop else { return }
        progress.status = "Stopping"
        progress.canStop = false
        aabBuild = progress
        aabBuildTask?.cancel()
    }

    /// Checks whether main's version was already sent to F-Droid.
    func loadFDroidCandidate() async {
        if let candidate = await ReleaseFDroidPublisher.loadCandidate() { fdroidCandidate = candidate }
    }

    /// Re-reads main before asking to publish it; nil if there's nothing to publish.
    func prepareFDroidPublish() async -> ReleaseFDroidPublisher.Candidate? {
        guard !isBuildingRelease else { return nil }
        fdroidPublish = .init(status: "Checking main", isRunning: true, canStop: false)
        guard let candidate = await ReleaseFDroidPublisher.loadCandidate() else {
            fdroidPublish = .init(status: "", isRunning: false, error: "Couldn't read Quick Search's main from GitHub.")
            return nil
        }
        fdroidPublish = nil
        fdroidCandidate = candidate
        return candidate.isSent ? nil : candidate
    }

    /// Pushes the changelog and the `-fdroid` tag for `candidate`, after a test build.
    func publishToFDroid(_ candidate: ReleaseFDroidPublisher.Candidate, notes: String) {
        guard !isBuildingRelease else { return }
        apkUpdates = [:]
        aabBuild = nil
        fdroidPublish = .init(status: "Starting", isRunning: true)
        fdroidPublishTask = Task {
            await ReleaseFDroidPublisher.run(candidate, notes: notes) { [weak self] progress in
                self?.fdroidPublish = progress
            }
            fdroidPublishTask = nil
            await loadFDroidCandidate()
        }
    }

    /// Stop on a running F-Droid publish, offered only until the tag is pushed.
    func stopFDroidPublish() {
        guard var progress = fdroidPublish, progress.isRunning, progress.canStop else { return }
        progress.status = "Stopping"
        progress.canStop = false
        fdroidPublish = progress
        fdroidPublishTask?.cancel()
    }

    /// Builds the latest main, signs it with the release key and publishes it in a new release
    /// (or replaces the release's APK, see `ReleaseAPKUpdater.Options`).
    func updateReleaseAPK(_ release: GitHubRelease, options: ReleaseAPKUpdater.Options) {
        guard !isBuildingRelease else { return }
        aabBuild = nil
        fdroidPublish = nil
        apkUpdates[release.id] = .init(status: "Starting", isRunning: true)
        apkUpdateTasks[release.id] = Task {
            defer { apkUpdateTasks[release.id] = nil }
            await ReleaseAPKUpdater.run(tag: release.tagName, options: options) { [weak self] progress in
                self?.apkUpdates[release.id] = progress
            }
            // A new release has a new ID; keep the result showing on it.
            var key = release.id
            if let progress = apkUpdates[release.id], let newID = progress.releaseID, newID != release.id {
                apkUpdates[release.id] = nil
                apkUpdates[newID] = progress
                key = newID
            }
            if let progress = apkUpdates[key], let commit = progress.commit, let assetID = progress.assetID {
                apkCommits[assetID] = commit
                UserDefaults.standard.set(
                    Dictionary(uniqueKeysWithValues: apkCommits.map { (String($0.key), $0.value) }),
                    forKey: Self.apkCommitsKey
                )
            }
            // The run can also close pending-release issues, so reload the issue list too.
            guard apkUpdates[key]?.error == nil else { return }
            refreshCurrent()
        }
    }

    /// × on a finished job's message.
    func dismissReleaseStatus(_ job: ReleaseAPKUpdater.Job) {
        guard !isBuildingRelease else { return }
        switch job {
        case .apk: apkUpdates = [:]
        case .aab: aabBuild = nil
        case .fdroid: fdroidPublish = nil
        }
    }

    /// Stop on a running update, offered only until the upload starts.
    func stopReleaseAPK(_ release: GitHubRelease) {
        guard var progress = apkUpdates[release.id], progress.isRunning, progress.canStop else { return }
        progress.status = "Stopping"
        progress.canStop = false
        apkUpdates[release.id] = progress
        apkUpdateTasks[release.id]?.cancel()
    }

    /// ⌘R and Reload: the issues and the latest release.
    func refreshCurrent() {
        refresh()
        refreshReleases()
        if isShowingRelease { Task { await loadFDroidCandidate() } }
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
    private var titlePrefixTask: Task<Void, Never>?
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
        isShowingRelease = true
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

    /// Opening the window within this long of the last load reuses it; ⌘R always reloads.
    static let freshness: TimeInterval = 60
    /// When the list last came from GitHub in this run (not from the saved cache).
    private var fetchedAt: Date?

    /// Reloads unless the list loaded moments ago, so reopening the window doesn't hit GitHub again.
    func refreshIfStale() {
        if isLoading { return }
        if errorMessage == nil, let fetchedAt, Date().timeIntervalSince(fetchedAt) < Self.freshness { return }
        refresh()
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
                if found != self.issues { self.issues = found }
                self.fetchedAt = Date()
                self.lastRefreshed = Date()
                self.isLoading = false
                self.addMissingTitlePrefixes()
                self.seenStore.prune(keeping: Set(found.map(\.key)))
                let baseline = self.seenStore.baseline
                let newKeys = Set(found.filter {
                    !self.seenStore.hasOpened($0.key) && $0.createdAt > baseline
                }.map(\.key))
                if newKeys != self.newKeys { self.newKeys = newKeys }
                let unread = await self.findUnread(in: found, api: api)
                guard !Task.isCancelled else { return }
                if unread != self.unreadKeys { self.unreadKeys = unread }
                self.saveCache()
                if self.selection == nil, !self.isShowingRelease || (self.latestRelease == nil && self.releasesError != nil) {
                    // Leave new issues unopened so they stay in the New section.
                    self.selection = found.first(where: { !self.newKeys.contains($0.key) })?.id
                } else if let selected = self.selectedIssue, self.unreadKeys.contains(selected.key) {
                    // New comments on the open issue: show them.
                    self.loadDetail(force: true)
                } else if case .failed = self.detail {
                    self.loadDetail(force: true)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.errorMessage = error.localizedDescription
                // A rejected token may have expired; ask the CLI again next time.
                if (error as? GitHubIssuesAPI.Failure)?.isUnauthorized == true { self.api = nil }
            }
        }
        if showsClosed { loadClosed() }
    }

    func reloadDetail() {
        loadDetail(force: true)
    }

    /// GitHub's signed image links expire after a few minutes. Reload the issue for fresh ones,
    /// then show the same image again.
    func refreshViewedImage() {
        guard let viewedImage, !viewedImage.isFresh else { return }
        reopenImageIndex = viewedImage.index
        loadDetail(force: true)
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

    /// When each issue's detail last came from GitHub, and the issue's `updatedAt` then.
    private var detailFetched: [Int: (at: Date, updatedAt: Date)] = [:]

    /// Shows the cached copy at once. GitHub is asked again only if the issue changed or the copy
    /// is older than `freshness` (or `force`), and only once the selection settles, so arrowing
    /// through the list doesn't send two requests per row.
    private func loadDetail(force: Bool = false) {
        detailTask?.cancel()
        guard let issue = selectedIssue else {
            detail = .none
            return
        }
        let cached = detailCache[issue.id]
        if var cached {
            cached.issue = issue
            detail = .loaded(cached)
            if !force, let fetched = detailFetched[issue.id],
               issue.updatedAt <= fetched.updatedAt,
               Date().timeIntervalSince(fetched.at) < Self.freshness {
                markRead(issue)
                return
            }
        } else {
            detail = .loading
        }
        let previouslySeen = effectiveLastSeen(issue.key, gitHubLastRead: nil)
        detailTask = Task { [weak self] in
            guard let self else { return }
            do {
                if !force { try await Task.sleep(for: .milliseconds(cached == nil ? 80 : 200)) }
                let api = try await self.client()
                async let body = api.issueBody(for: issue)
                async let comments = api.comments(for: issue)
                let loaded = Detail(
                    // The title or labels may have changed while this loaded.
                    issue: self.currentCopy(of: issue),
                    body: try await body,
                    comments: try await comments,
                    previouslySeen: previouslySeen,
                    viewerLogin: self.viewerLogin
                )
                guard !Task.isCancelled, self.selectedIssue?.id == issue.id else { return }
                self.detailFetched[issue.id] = (Date(), issue.updatedAt)
                self.detail = .loaded(loaded)
                if let index = self.reopenImageIndex {
                    self.reopenImageIndex = nil
                    let urls = GitHubIssueHTML.imageURLs(for: loaded)
                    self.viewedImage = index < urls.count
                        ? ViewedImage(url: urls[index], index: index, isFresh: true)
                        : nil
                }
                self.markRead(issue)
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

    private func markRead(_ issue: GitHubIssue) {
        seenStore.markSeen(issue.key)
        if unreadKeys.contains(issue.key) { unreadKeys.remove(issue.key) }
        if newKeys.contains(issue.key) { newKeys.remove(issue.key) }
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

    /// Saves the labels; a change of kind labels (feature, bug, …) also changes the title's prefixes.
    /// Shown at once; put back if GitHub refuses.
    func setLabels(_ names: [String], on issue: GitHubIssue) async throws {
        let before = currentCopy(of: issue)
        let oldKinds = GitHubIssueKind.kinds(of: before.labels.map(\.name))
        let newKinds = GitHubIssueKind.kinds(of: names)
        var newTitle: String?
        if newKinds != oldKinds {
            let title = GitHubIssueKind.title(before.title, kinds: newKinds).trimmingCharacters(in: .whitespaces)
            if !title.isEmpty, title != before.title { newTitle = title }
        }

        var shown = before
        let known = availableLabels + before.labels
        shown.labels = names.map { name in
            known.first { $0.name == name } ?? GitHubLabel(name: name, color: "888888")
        }
        if let newTitle { shown.title = newTitle }
        replace(shown)
        do {
            let saved = try await client().updateIssue(issue, labels: names, title: newTitle)
            var updated = currentCopy(of: issue)
            updated.labels = saved.labels
            updated.title = saved.title
            replace(updated)
        } catch {
            var reverted = currentCopy(of: issue)
            reverted.labels = before.labels
            reverted.title = before.title
            replace(reverted)
            throw error
        }
    }

    /// Creates an issue, adds it to the top of the list and selects it.
    @discardableResult
    func createIssue(title: String, body: String, labels: [String]) async throws -> GitHubIssue {
        let issue = try await client().createIssue(title: title, body: body, labels: labels)
        seenStore.markSeen(issue.key)
        issues.insert(issue, at: 0)
        selection = issue.id
        return issue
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

    /// Shown at once; put back if GitHub refuses.
    func updateTitle(_ title: String, on issue: GitHubIssue) async throws {
        let oldTitle = currentCopy(of: issue).title
        var updated = currentCopy(of: issue)
        updated.title = title
        replace(updated)
        do {
            _ = try await client().updateIssue(issue, title: title)
        } catch {
            var reverted = currentCopy(of: issue)
            reverted.title = oldTitle
            replace(reverted)
            throw error
        }
    }

    /// Puts "[Feature]", "[Enhancement]" and/or "[Bug]" on loaded issues that have the labels but not
    /// the prefixes, and saves the titles to GitHub. Runs apart from the refresh, so a reload doesn't cut a
    /// save short. Stops at the first failure; the next load tries again.
    private func addMissingTitlePrefixes() {
        guard titlePrefixTask == nil else { return }
        titlePrefixTask = Task { [weak self] in
            guard let self else { return }
            defer { self.titlePrefixTask = nil }
            var changed = false
            for loaded in self.issues {
                // Re-read each time: the title or labels may have been edited meanwhile.
                let issue = self.currentCopy(of: loaded)
                guard let title = GitHubIssueKind.missingPrefixTitle(issue.title, labels: issue.labels.map(\.name))
                else { continue }
                do {
                    try await self.updateTitle(title, on: issue)
                    changed = true
                } catch {
                    break
                }
            }
            if changed { self.saveCache() }
        }
    }

    /// Closes the issue ("completed" or "not_planned") or reopens it (`reason` nil).
    /// Shown at once; put back if GitHub refuses.
    func setState(open: Bool, reason: String?, on issue: GitHubIssue) async throws {
        let before = currentCopy(of: issue)
        let beforeBody = loadedBody(of: issue)
        var shown = before
        shown.state = open ? "open" : "closed"
        shown.closedAt = open ? nil : (before.closedAt ?? Date())
        place(shown)
        if let body = beforeBody {
            setLoadedBody(GitHubIssueBody(
                state: shown.state, stateReason: open ? "reopened" : reason, body: body.body,
                bodyHTML: body.bodyHTML, authorAssociation: body.authorAssociation
            ), of: issue)
        }
        do {
            let body = try await client().updateIssue(
                issue,
                state: open ? "open" : "closed",
                stateReason: open ? nil : reason
            )
            var updated = currentCopy(of: issue)
            updated.state = body.state
            place(updated)
            setLoadedBody(body, of: issue)
        } catch {
            place(before)
            if let beforeBody { setLoadedBody(beforeBody, of: issue) }
            throw error
        }
    }

    /// Puts an issue in the Open or Closed list by its state, then everywhere else it's shown.
    private func place(_ issue: GitHubIssue) {
        let wasOpen = issues.contains { $0.id == issue.id }
        if wasOpen != issue.isOpen {
            issues.removeAll { $0.id == issue.id }
            closedIssues.removeAll { $0.id == issue.id }
            if issue.isOpen { issues.insert(issue, at: 0) } else { closedIssues.insert(issue, at: 0) }
        }
        replace(issue)
    }

    private func loadedBody(of issue: GitHubIssue) -> GitHubIssueBody? {
        if case .loaded(let loaded) = detail, loaded.issue.id == issue.id { return loaded.body }
        return nil
    }

    private func setLoadedBody(_ body: GitHubIssueBody, of issue: GitHubIssue) {
        if case .loaded(var loaded) = detail, loaded.issue.id == issue.id {
            loaded.body = body
            detail = .loaded(loaded)
        }
    }

    /// Until GitHub sends its rendering back, edited text shows as plain paragraphs.
    private static func provisionalHTML(_ text: String) -> String {
        let escaped = text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return escaped
            .components(separatedBy: "\n\n")
            .map { "<p>" + $0.replacingOccurrences(of: "\n", with: "<br>") + "</p>" }
            .joined()
    }

    /// Shown at once; put back if GitHub refuses.
    func updateDescription(_ text: String, on issue: GitHubIssue) async throws {
        let before = loadedBody(of: issue)
        if let before {
            setLoadedBody(GitHubIssueBody(
                state: before.state, stateReason: before.stateReason, body: text,
                bodyHTML: Self.provisionalHTML(text), authorAssociation: before.authorAssociation
            ), of: issue)
        }
        do {
            let body = try await client().updateIssue(issue, body: text)
            setLoadedBody(body, of: issue)
        } catch {
            if let before { setLoadedBody(before, of: issue) }
            throw error
        }
    }

    /// Shown at once; put back if GitHub refuses.
    func updateComment(_ comment: GitHubComment, on issue: GitHubIssue, body: String) async throws {
        func show(_ shown: GitHubComment) {
            if case .loaded(var loaded) = detail, loaded.issue.id == issue.id,
               let index = loaded.comments.firstIndex(where: { $0.id == comment.id }) {
                loaded.comments[index] = shown
                detail = .loaded(loaded)
            }
        }
        show(GitHubComment(
            id: comment.id, user: comment.user, createdAt: comment.createdAt, body: body,
            bodyHTML: Self.provisionalHTML(body), htmlURL: comment.htmlURL,
            authorAssociation: comment.authorAssociation
        ))
        do {
            show(try await client().updateComment(comment, on: issue, body: body))
        } catch {
            show(comment)
            throw error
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

    /// Deletes the issue on GitHub (it can't be undone), then takes it out of the lists.
    func deleteIssue(_ issue: GitHubIssue) async throws {
        try await client().deleteIssue(issue)
        if selection == issue.id { selection = nil }
        issues.removeAll { $0.id == issue.id }
        closedIssues.removeAll { $0.id == issue.id }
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

    /// Past answers, so an issue that hasn't changed isn't asked about again.
    private var unreadChecks: [String: (updatedAt: Date, seen: Date, isUnread: Bool)] = [:]

    /// An issue is unread when someone else commented after it was last opened here or read on GitHub.
    /// Asks one issue at a time: GitHub's guidance is serial requests, since bursts of parallel
    /// ones trip its secondary rate limit.
    private func findUnread(in issues: [GitHubIssue], api: GitHubIssuesAPI) async -> Set<String> {
        let lastRead = await api.lastReadDates(since: seenStore.baseline)
        let viewer = viewerLogin
        var keys: Set<String> = []
        for issue in issues {
            let seen = effectiveLastSeen(issue.key, gitHubLastRead: lastRead[issue.key])
            guard issue.comments > 0, issue.updatedAt > seen else { continue }
            if let check = unreadChecks[issue.key], check.updatedAt == issue.updatedAt, check.seen == seen {
                if check.isUnread { keys.insert(issue.key) }
                continue
            }
            // Low on requests or cancelled: keep what the list showed before.
            guard !Task.isCancelled, !GitHubRequestGate.isRunningLow,
                  let comments = try? await api.comments(for: issue, since: seen)
            else {
                if unreadKeys.contains(issue.key) { keys.insert(issue.key) }
                continue
            }
            let hasNew = comments.contains { $0.createdAt > seen && $0.user.login != viewer }
            unreadChecks[issue.key] = (issue.updatedAt, seen, hasNew)
            if hasNew { keys.insert(issue.key) }
        }
        return keys
    }
}
