import AppKit
import Combine
import Foundation

/// The Gmail side of the issues window. It loads when shown (at most once a minute) or when
/// you refresh, and while it's on screen Gmail says when the inbox changes; nothing polls.
///
/// Opened conversations are kept in memory, so going back to one shows it at once. Gmail is
/// still asked behind it for messages that aren't here yet, as the inbox list can't tell:
/// it leaves out replies you sent from elsewhere.
@MainActor
final class GmailModel: ObservableObject {
    static let addressKey = "gmail.address"
    static let moreSendersKey = "gmail.moreSenders"

    /// Labels never shown as chips, lowercased.
    static let hiddenLabels: Set<String> = ["gift"]

    static func isShown(_ label: String) -> Bool {
        !label.hasPrefix("\\") && !hiddenLabels.contains(label.lowercased())
    }

    enum DetailState {
        case none
        case loading
        case loaded(GmailThread)
        case failed(String)
    }

    /// Inbox threads, newest first, those under More included.
    @Published private(set) var threads: [GmailThreadSummary] = []
    @Published var showsMore = false
    /// Inbox threads from these senders (lowercased) are listed under More instead of Inbox.
    @Published private var moreSenders = GmailModel.savedMoreSenders()
    /// The latest archived threads, loaded when the Archive section is opened.
    @Published private(set) var archived: [GmailThreadSummary] = []
    @Published var showsArchived = false {
        didSet { if showsArchived, !oldValue { loadArchivedIfStale() } }
    }
    @Published private(set) var isLoadingArchived = false
    @Published private(set) var labels: [String] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var lastRefreshed: Date?
    @Published var selection: UInt64? {
        didSet { if selection != oldValue { loadDetail() } }
    }
    @Published private(set) var detail: DetailState = .none
    /// A picture opened from an attachment, shown over the whole window, sidebar included.
    @Published var preview: PreviewImage?

    struct PreviewImage: Identifiable {
        let id = UUID()
        let name: String
        let image: NSImage
        let file: URL
    }

    private var client: GmailClient?
    private var clientPassword: String?
    private var loadTask: Task<Void, Never>?
    private var archivedTask: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var watchTask: Task<Void, Never>?
    /// Asked to refresh while a load was running: load once more after it.
    private var needsRefresh = false
    private var labelsRefreshed: Date?
    private var archivedRefreshed: Date?

    /// Read from the keychain once, not on every redraw. Cleared when Settings change.
    private var cachedCredentials: (address: String, password: String)??

    // MARK: Thread cache

    private struct CachedThread: Codable {
        var thread: GmailThread
    }

    private static let cacheLimit = 60
    private var cache: [UInt64: CachedThread] = [:]
    /// Least recently opened first.
    private var cacheOrder: [UInt64] = []
    /// The page built for each thread, keyed by its messages, so redraws don't rebuild it.
    private var pages: [UInt64: (key: String, html: String)] = [:]

    private func store(_ thread: GmailThread) {
        cache[thread.id] = CachedThread(thread: thread)
        cacheOrder.removeAll { $0 == thread.id }
        cacheOrder.append(thread.id)
        while cacheOrder.count > Self.cacheLimit {
            let evicted = cacheOrder.removeFirst()
            cache[evicted] = nil
            pages[evicted] = nil
        }
        scheduleSave()
    }

    private func forget(_ threadID: UInt64) {
        cache[threadID] = nil
        pages[threadID] = nil
        cacheOrder.removeAll { $0 == threadID }
        scheduleSave()
    }

    // MARK: Disk cache
    //
    // Opened conversations, the inbox list and labels are kept in Caches, per address, so after
    // a restart they show at once and only new mail is downloaded.

    /// Bump when how bodies are built changes, so old copies are built again.
    private static let diskVersion = 6

    private struct DiskCache: Codable {
        var version: Int
        var threads: [CachedThread]
        var inbox: [GmailThreadSummary]
        var labels: [String]
    }

    private var diskLoadedFor: String?
    private var saveTask: Task<Void, Never>?

    private func diskURL(for address: String) -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Toolkit", isDirectory: true)
            .appendingPathComponent("Gmail", isDirectory: true)
        let name = address.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "@" ? String($0) : "-" }.joined()
        return folder.appendingPathComponent(name + ".json")
    }

    /// Reads the saved copy once per address, before the first load.
    private func loadDiskCacheIfNeeded() {
        guard let address = credentials?.address, diskLoadedFor != address else { return }
        diskLoadedFor = address
        guard let data = try? Data(contentsOf: diskURL(for: address)),
              let saved = try? JSONDecoder().decode(DiskCache.self, from: data),
              saved.version == Self.diskVersion
        else { return }
        for item in saved.threads where cache[item.thread.id] == nil {
            cache[item.thread.id] = item
            cacheOrder.append(item.thread.id)
        }
        if threads.isEmpty { threads = saved.inbox }
        if labels.isEmpty { labels = saved.labels }
    }

    /// Writes the cache a moment after the last change, off the main thread.
    private func scheduleSave() {
        guard let address = diskLoadedFor else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let saved = DiskCache(
                version: Self.diskVersion,
                threads: cacheOrder.compactMap { cache[$0] },
                inbox: threads,
                labels: labels
            )
            let url = diskURL(for: address)
            Task.detached(priority: .utility) {
                guard let data = try? JSONEncoder().encode(saved) else { return }
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: url, options: .atomic)
            }
        }
    }

    /// Replies shown before Gmail has filed them, by their made-up local id.
    private var localReplies: Set<UInt64> = []

    /// `fetched` plus any just-sent reply Gmail hasn't filed yet, so a refresh doesn't drop it.
    private func keepingLocalReplies(_ fetched: GmailThread) -> GmailThread {
        let filed = Set(fetched.messages.compactMap(\.messageID))
        let waiting = (cache[fetched.id]?.thread.messages ?? []).filter { message in
            localReplies.contains(message.id) && !(message.messageID.map(filed.contains) ?? false)
        }
        var thread = fetched
        thread.messages += waiting
        return thread
    }

    /// Whether the list shows a message that `thread` doesn't have yet.
    private func isMissingLatest(_ thread: GmailThread) -> Bool {
        guard let latest = summary(thread.id)?.latestMessageID else { return false }
        return !thread.messages.contains { $0.id == latest }
    }

    /// The conversation's page and a key that changes only when its messages do.
    func page(for thread: GmailThread) -> (key: String, html: String) {
        let key = "\(thread.id):" + thread.messages.map { String($0.id) }.joined(separator: ",")
        if let page = pages[thread.id], page.key == key { return page }
        let page = (key, GmailHTML.page(for: thread, myAddress: address))
        pages[thread.id] = page
        return page
    }

    // MARK: State

    var isConfigured: Bool { credentials != nil }

    var address: String { credentials?.address ?? "" }

    /// The badge on the Gmail icon; threads under More are left out.
    var unreadCount: Int { inboxThreads.filter(\.isUnread).count }

    var inboxThreads: [GmailThreadSummary] { threads.filter { !isUnderMore($0) } }

    var moreThreads: [GmailThreadSummary] { threads.filter(isUnderMore) }

    private func isUnderMore(_ thread: GmailThreadSummary) -> Bool {
        moreSenders.contains(thread.from.email.lowercased())
    }

    private static func savedMoreSenders() -> Set<String> {
        let saved = UserDefaults.standard.string(forKey: moreSendersKey) ?? ""
        return Set(saved.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    func moreSendersChanged() {
        moreSenders = Self.savedMoreSenders()
    }

    var selectedThread: GmailThreadSummary? {
        guard let selection else { return nil }
        return summary(selection)
    }

    func summary(_ id: UInt64) -> GmailThreadSummary? {
        threads.first { $0.id == id } ?? archived.first { $0.id == id }
    }

    private var credentials: (address: String, password: String)? {
        if let cachedCredentials { return cachedCredentials }
        let address = (UserDefaults.standard.string(forKey: Self.addressKey) ?? "").trimmingCharacters(in: .whitespaces)
        let value: (address: String, password: String)?
        if !address.isEmpty, let password = GmailKeychain.password(), !password.isEmpty {
            value = (address, password)
        } else {
            value = nil
        }
        cachedCredentials = .some(value)
        return value
    }

    /// The client for the current address and password, made again when either changes.
    private func currentClient() throws -> GmailClient {
        guard let credentials else { throw GmailError.notConfigured }
        if let client, client.address == credentials.address, clientPassword == credentials.password {
            return client
        }
        let old = client
        Task { await old?.close() }
        let fresh = GmailClient(address: credentials.address, password: credentials.password)
        client = fresh
        clientPassword = credentials.password
        return fresh
    }

    // MARK: Watching

    /// Whether the Gmail side is on screen, so new mail should show as it arrives.
    var isWatching = false {
        didSet { if isWatching != oldValue { restartWatching() } }
    }

    /// Connects again, also after sleep, which can leave the old connection dead but open.
    func restartWatching() {
        watchTask?.cancel()
        watchTask = nil
        guard isWatching else { return }
        watchTask = Task { [weak self] in
            var delay = 1.0
            while true {
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let client = try? self?.currentClient() else { return }
                let started = Date()
                do {
                    try await client.watchInbox { [weak self] in await self?.inboxChanged() }
                } catch GmailError.authentication {
                    return
                } catch {}
                // Straight back after a normal drop; slower each time while Gmail is unreachable.
                delay = Date().timeIntervalSince(started) > 60 ? 1 : min(delay * 2, 60)
            }
        }
    }

    private func inboxChanged() {
        guard isWatching else { return }
        if isLoading { needsRefresh = true } else { refresh() }
    }

    /// Downloads unread conversations ahead of time (without marking them read), so opening one
    /// shows its new message at once.
    private func prefetchUnread() {
        prefetchTask?.cancel()
        let ids = threads.filter(\.isUnread).prefix(10).map(\.id)
        prefetchTask = Task {
            for id in ids {
                var retryDelays = Self.arrivalRetries
                while id != selection, summary(id) != nil,
                      cache[id].map({ isMissingLatest($0.thread) }) ?? true {
                    let changes = labelChanges
                    guard let fetched = try? await currentClient().thread(
                        id, rescan: true, known: cache[id]?.thread.messages ?? [], marksRead: false
                    ), !Task.isCancelled else { return }
                    // Opened, moved or trashed meanwhile: leave it to that.
                    guard changes == labelChanges, id != selection, summary(id) != nil else { break }
                    if !fetched.messages.isEmpty { store(keepingLocalReplies(fetched)) }
                    guard isMissingLatest(fetched), !retryDelays.isEmpty else { break }
                    try? await Task.sleep(for: .seconds(retryDelays.removeFirst()))
                    guard !Task.isCancelled else { return }
                }
            }
        }
    }

    /// New mail can reach the inbox a few seconds before the conversation, so it's asked for
    /// again after these waits until the message the list shows is there.
    private static let arrivalRetries = [0.5, 1.0, 1.5, 2.0, 3.0, 5.0]

    // MARK: Loading

    func refreshIfStale() {
        guard let lastRefreshed, Date().timeIntervalSince(lastRefreshed) < 60, errorMessage == nil else {
            refresh()
            return
        }
    }

    func refresh() {
        // One load at a time: pressing ⌘R again while one runs doesn't queue another.
        guard !isLoading else { return }
        if !isConfigured { cachedCredentials = nil }
        loadDiskCacheIfNeeded()
        isLoading = true
        loadTask = Task {
            defer {
                if !Task.isCancelled {
                    isLoading = false
                    if needsRefresh {
                        needsRefresh = false
                        refresh()
                    }
                }
            }
            do {
                let client = try currentClient()
                var changes = labelChanges
                var result = try await client.threads(in: "INBOX")
                // Something was archived, moved or trashed meanwhile: this list may predate it.
                while changes != labelChanges, !Task.isCancelled {
                    changes = labelChanges
                    result = try await client.threads(in: "INBOX")
                }
                guard !Task.isCancelled else { return }
                if threads != result { threads = result }
                // Labels rarely change: list them at most every 10 minutes.
                var fetchedLabels: [String]?
                if labels.isEmpty || labelsRefreshed.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                    fetchedLabels = try? await client.labels()
                }
                guard !Task.isCancelled else { return }
                // A thread with new mail is in the inbox even if older messages were archived.
                let inboxIDs = Set(result.map(\.id))
                if archived.contains(where: { inboxIDs.contains($0.id) }) {
                    archived.removeAll { inboxIDs.contains($0.id) }
                }
                if let fetchedLabels {
                    labelsRefreshed = Date()
                    if labels != fetchedLabels { labels = fetchedLabels }
                }
                scheduleSave()
                errorMessage = nil
                lastRefreshed = Date()
                // Archive is loaded behind the inbox (once, then with refreshes while it's open),
                // so opening the section is instant.
                if showsArchived || archivedRefreshed == nil { loadArchived() }
                // The open conversation is checked too; only new messages are downloaded.
                if case .loaded = detail { reloadDetail(quietly: true) }
                prefetchUnread()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadArchivedIfStale() {
        if let archivedRefreshed, Date().timeIntervalSince(archivedRefreshed) < 60 { return }
        loadArchived()
    }

    private func loadArchived() {
        archivedTask?.cancel()
        isLoadingArchived = true
        archivedTask = Task {
            do {
                let result = try await currentClient().archived()
                guard !Task.isCancelled else { return }
                // Each thread is listed once: inbox threads stay out of Archive.
                let inboxIDs = Set(threads.map(\.id))
                let filtered = result.filter { !inboxIDs.contains($0.id) }
                if archived != filtered { archived = filtered }
                archivedRefreshed = Date()
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            isLoadingArchived = false
        }
    }

    func reloadDetail(quietly: Bool = false) {
        if !quietly { detailID = nil }
        loadDetail(quietly: quietly, force: true)
    }

    /// The thread being loaded or shown, so asking for it again doesn't start another load.
    private var detailID: UInt64?
    /// Counts label changes, so a fetch that started before one isn't shown over it.
    private var labelChanges = 0

    private func loadDetail(quietly: Bool = false, force: Bool = false) {
        guard let id = selection else {
            detailTask?.cancel()
            detailID = nil
            detail = .none
            return
        }
        if !quietly, detailID == id { return }
        loadDiskCacheIfNeeded()

        var quietly = quietly
        if !force, let cached = cache[id] {
            // Shown straight away, then checked for new messages behind it.
            detailTask?.cancel()
            detailID = id
            detail = .loaded(cached.thread)
            cacheOrder.removeAll { $0 == id }
            cacheOrder.append(id)
            quietly = true
        }

        detailTask?.cancel()
        detailID = id
        if !quietly { detail = .loading }
        detailTask = Task {
            do {
                var retryDelays = Self.arrivalRetries
                while true {
                    // Only messages that aren't saved yet are downloaded.
                    let known = cache[id]?.thread.messages ?? []
                    let changes = labelChanges
                    let fetched = try await currentClient().thread(id, rescan: true, known: known)
                    guard !Task.isCancelled else { return }
                    if changes != labelChanges { continue }
                    let thread = keepingLocalReplies(fetched)
                    store(thread)
                    guard selection == id else { return }
                    detail = .loaded(thread)
                    guard isMissingLatest(thread), !retryDelays.isEmpty else { break }
                    try await Task.sleep(for: .seconds(retryDelays.removeFirst()))
                }
                // Opening it marked it read.
                setUnread(false, on: id)
            } catch {
                guard !Task.isCancelled, selection == id, !quietly else { return }
                detailID = nil
                detail = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: Attachments

    private var attachmentTasks: [String: Task<URL, Error>] = [:]

    /// The attachment as a file, downloaded the first time it's opened and kept in Caches after.
    func attachmentFile(_ attachment: GmailAttachment, messageID: UInt64) async throws -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Toolkit", isDirectory: true)
            .appendingPathComponent("GmailAttachments", isDirectory: true)
            .appendingPathComponent("\(messageID)-\(attachment.section)", isDirectory: true)
        let url = folder.appendingPathComponent(Self.safeFileName(attachment.name))
        if FileManager.default.fileExists(atPath: url.path) { return url }
        // Clicking again while it downloads waits for the same download.
        if let running = attachmentTasks[url.path] { return try await running.value }
        let client = try currentClient()
        let task = Task.detached {
            let data = try await client.attachmentData(attachment)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url
        }
        attachmentTasks[url.path] = task
        defer { attachmentTasks[url.path] = nil }
        return try await task.value
    }

    private static func safeFileName(_ name: String) -> String {
        let cleaned = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty || cleaned.hasPrefix(".") ? "attachment" + cleaned : cleaned
    }

    private func setUnread(_ isUnread: Bool, on id: UInt64) {
        if let index = threads.firstIndex(where: { $0.id == id }), threads[index].isUnread != isUnread {
            threads[index].isUnread = isUnread
        }
        if let index = archived.firstIndex(where: { $0.id == id }), archived[index].isUnread != isUnread {
            archived[index].isUnread = isUnread
        }
        scheduleSave()
    }

    // MARK: Actions
    //
    // Each action changes the list first, so it feels instant, then tells Gmail. If Gmail says
    // no, the error shows in the footer and the list is loaded again to match Gmail.

    /// Runs a row action, showing any failure in the footer.
    func perform(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch {
                let message = error.localizedDescription
                refresh()
                errorMessage = message
            }
        }
    }

    /// Archives the thread; it moves to the Archive section.
    func archive(_ threadID: UInt64) async throws {
        let client = try currentClient()
        updateLabels(threadID) { $0.removeAll { $0 == "\\Inbox" } }
        if let index = threads.firstIndex(where: { $0.id == threadID }) {
            let thread = threads[index]
            removeFromLists(threadID)
            archived.removeAll { $0.id == threadID }
            archived.insert(thread, at: 0)
            archived = Array(archived.sorted { $0.date > $1.date }.prefix(15))
        }
        try await client.archive(threadID)
    }

    func moveToInbox(_ threadID: UInt64) async throws {
        let client = try currentClient()
        updateLabels(threadID) { if !$0.contains("\\Inbox") { $0.append("\\Inbox") } }
        if let index = archived.firstIndex(where: { $0.id == threadID }) {
            let thread = archived[index]
            archived.remove(at: index)
            threads.append(thread)
            threads.sort { $0.date > $1.date }
        }
        try await client.moveToInbox(threadID)
    }

    /// Moves the thread to Gmail's Trash (kept there for 30 days).
    func trash(_ threadID: UInt64) async throws {
        let client = try currentClient()
        labelChanges += 1
        removeFromLists(threadID)
        forget(threadID)
        try await client.trash(threadID)
    }

    /// Takes a thread out of both lists, selecting the next one in its section if it was open.
    private func removeFromLists(_ threadID: UInt64) {
        let wasSelected = selection == threadID
        var next: UInt64?
        if let index = threads.firstIndex(where: { $0.id == threadID }) {
            let wasUnderMore = isUnderMore(threads.remove(at: index))
            let isInSection = { self.isUnderMore($0) == wasUnderMore }
            next = (threads[index...].first(where: isInSection) ?? threads.last(where: isInSection))?.id
        } else if let index = archived.firstIndex(where: { $0.id == threadID }) {
            archived.remove(at: index)
            next = archived.indices.contains(index) ? archived[index].id : archived.last?.id
        }
        if wasSelected { selection = next }
    }

    func isInInbox(_ threadID: UInt64) -> Bool {
        if threads.contains(where: { $0.id == threadID }) { return true }
        if archived.contains(where: { $0.id == threadID }) { return false }
        if case .loaded(let thread) = detail, thread.id == threadID { return thread.isInInbox }
        return true
    }

    /// Changes the chip at once; puts it back if Gmail refuses.
    func setLabel(_ label: String, on threadID: UInt64, isOn: Bool) async throws {
        let client = try currentClient()
        let change: (inout [String]) -> Void = { labels in
            if isOn {
                if !labels.contains(label) { labels.append(label) }
            } else {
                labels.removeAll { $0 == label }
            }
        }
        updateLabels(threadID, change)
        do {
            try await client.setLabel(label, on: threadID, isOn: isOn)
        } catch {
            updateLabels(threadID) { labels in
                if isOn {
                    labels.removeAll { $0 == label }
                } else if !labels.contains(label) {
                    labels.append(label)
                }
            }
            throw error
        }
    }

    /// Replies to the thread's latest message from someone else (or to whoever you last wrote to).
    func reply(_ text: String, to thread: GmailThread, all: Bool) async throws {
        let client = try currentClient()
        let me = client.address.lowercased()
        guard let last = thread.messages.last(where: { $0.from.email.lowercased() != me }) ?? thread.messages.last else { return }
        let fromMe = last.from.email.lowercased() == me
        var to = fromMe ? last.to : (last.replyTo.isEmpty ? [last.from] : last.replyTo)
        var cc: [GmailAddress] = []
        if all {
            let others = (fromMe ? last.cc : last.to + last.cc).filter { $0.email.lowercased() != me }
            cc = others.filter { other in !to.contains { $0.email.lowercased() == other.email.lowercased() } }
        }
        to = to.filter { $0.email.lowercased() != me || fromMe }
        guard !to.isEmpty else { throw GmailError.server("There's no one to reply to.") }
        let subject = last.subject.lowercased().hasPrefix("re:") ? last.subject : "Re: \(last.subject)"
        // Your name as other messages in the thread show it.
        let myName = thread.messages.first { $0.from.email.lowercased() == me }?.from.name ?? ""
        let sentID = try await client.send(
            to: to, cc: cc, subject: subject, body: text, fromName: myName,
            inReplyTo: last.messageID, references: last.references
        )
        // Shown right away; Gmail takes a few seconds to file the sent copy in the thread.
        let sent = GmailMessage(
            id: UInt64.random(in: 1...UInt64.max),
            from: GmailAddress(name: myName, email: client.address),
            to: to, cc: cc, replyTo: [],
            subject: subject,
            date: Date(),
            messageID: sentID,
            references: nil,
            html: GmailMIME.escape(text),
            isPlainText: true,
            attachments: [],
            labels: thread.labels,
            wasUnread: false
        )
        localReplies.insert(sent.id)
        var updated = (cache[thread.id]?.thread) ?? thread
        updated.messages.append(sent)
        store(updated)
        if selection == thread.id { detail = .loaded(updated) }
        confirmSent(sentID, localID: sent.id, in: thread.id, previousCount: thread.messages.count)
    }

    /// Swaps the locally shown reply for Gmail's copy once it's in the thread, checking a few
    /// times. If it never shows up, the local copy stays.
    private func confirmSent(_ messageID: String, localID: UInt64, in threadID: UInt64, previousCount: Int) {
        Task {
            for delay in [2.0, 3.0, 5.0, 10.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let client = try? currentClient(),
                      let fetched = try? await client.thread(
                          threadID, rescan: true, known: cache[threadID]?.thread.messages ?? []
                      )
                else { continue }
                let arrived = fetched.messages.contains { $0.messageID == messageID }
                    || fetched.messages.count > previousCount
                guard arrived else { continue }
                localReplies.remove(localID)
                let thread = keepingLocalReplies(fetched)
                store(thread)
                if selection == threadID { detail = .loaded(thread) }
                return
            }
        }
    }

    private func updateLabels(_ threadID: UInt64, _ change: (inout [String]) -> Void) {
        labelChanges += 1
        if let index = threads.firstIndex(where: { $0.id == threadID }) { change(&threads[index].labels) }
        if let index = archived.firstIndex(where: { $0.id == threadID }) { change(&archived[index].labels) }
        if var cached = cache[threadID] {
            for index in cached.thread.messages.indices { change(&cached.thread.messages[index].labels) }
            cache[threadID] = cached
            scheduleSave()
        }
        if case .loaded(var thread) = detail, thread.id == threadID {
            for index in thread.messages.indices { change(&thread.messages[index].labels) }
            detail = .loaded(thread)
        }
    }

    /// Settings changed: forget the old connection and load again.
    func credentialsChanged() {
        let old = client
        client = nil
        clientPassword = nil
        cachedCredentials = nil
        Task { await old?.close() }
        loadTask?.cancel()
        prefetchTask?.cancel()
        isLoading = false
        needsRefresh = false
        threads = []
        archived = []
        labels = []
        labelsRefreshed = nil
        archivedRefreshed = nil
        saveTask?.cancel()
        diskLoadedFor = nil
        cache = [:]
        cacheOrder = []
        localReplies = []
        pages = [:]
        detailID = nil
        selection = nil
        lastRefreshed = nil
        errorMessage = nil
        restartWatching()
    }
}
