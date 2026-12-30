import Foundation
import Security

nonisolated struct GmailThreadSummary: Identifiable, Hashable, Sendable, Codable {
    /// Gmail's thread id (X-GM-THRID).
    let id: UInt64
    var from: GmailAddress
    var subject: String
    var date: Date
    var isUnread: Bool
    /// Every label on the thread's messages, Gmail's own (like `\Inbox`) included.
    var labels: [String]
    var messageCount: Int
    var isStarred: Bool { labels.contains("\\Starred") }
    /// The newest listed message (X-GM-MSGID), to tell whether a fetched thread has it yet.
    var latestMessageID: UInt64?

    /// The thread in Gmail on the web.
    var webURL: URL {
        URL(string: "https://mail.google.com/mail/u/0/#all/\(String(id, radix: 16))")!
    }
}

nonisolated struct GmailMessage: Identifiable, Hashable, Sendable, Codable {
    let id: UInt64
    var from: GmailAddress
    var to: [GmailAddress]
    var cc: [GmailAddress]
    var replyTo: [GmailAddress]
    var subject: String
    var date: Date
    var messageID: String?
    var references: String?
    var html: String
    var isPlainText: Bool
    var attachments: [GmailAttachment]
    var labels: [String]
    var wasUnread: Bool

    /// A Gmail emoji reaction ("… reacted via Gmail"), which links to Gmail's reaction campaign.
    var isReaction: Bool { html.contains("utm_campaign=emojireactionemail") }

    /// A reaction's emoji: the first emoji in the email.
    var reactionEmoji: String? {
        html.first { character in
            let scalars = character.unicodeScalars
            return scalars.contains { $0.properties.isEmojiPresentation }
                || (scalars.count > 1 && scalars.first?.properties.isEmoji == true)
        }.map(String.init)
    }

    /// The Message-IDs this one replies to, nearest last.
    var referencedIDs: [String] {
        (references ?? "").matches(of: /<[^>]+>/).map { $0.output.lowercased() }
    }
}

nonisolated struct GmailThread: Sendable, Codable {
    let id: UInt64
    var messages: [GmailMessage]

    var subject: String { messages.first?.subject ?? "" }
    var labels: [String] { GmailClient.union(messages.map(\.labels)) }
    var isInInbox: Bool { labels.contains("\\Inbox") }
}

/// Talks to Gmail over IMAP (reading, archiving, labels) and SMTP (replies), signed in with an
/// app password. One IMAP connection is kept open and reused; calls run one at a time.
actor GmailClient {
    nonisolated let address: String
    private let password: String
    private var session: IMAPSession?
    /// Gmail's special folders by their SPECIAL-USE flag ("\\all", "\\trash"), lowercased.
    private var specialMailboxes: [String: String] = [:]
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(address: String, password: String) {
        self.address = address
        self.password = password
    }

    deinit { session?.close() }

    func close() {
        session?.close()
        session = nil
    }

    // MARK: Watching

    /// Listens for inbox changes on a connection of its own, so it never holds up other work.
    /// Throws when that connection ends; cancelling the task closes it.
    nonisolated func watchInbox(onChange: @Sendable () async -> Void) async throws {
        let session = try await IMAPSession.connect(address: address, password: password)
        defer { session.close() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await session.idleOnInbox(onChange: onChange)
        } onCancel: {
            session.close()
        }
    }

    // MARK: Reading

    /// Checks the address and password by signing in.
    func verify() async throws {
        try await withSession { _ in }
    }

    /// Your own labels, sorted, without Gmail's system folders.
    func labels() async throws -> [String] {
        try await withSession { session in
            let (labels, _) = try await self.listMailboxes(session)
            return labels
        }
    }

    /// The latest threads in a mailbox ("INBOX" or a label), newest first.
    func threads(in mailbox: String, limit: Int = 80) async throws -> [GmailThreadSummary] {
        try await withSession { session in
            let count = try await session.select(mailbox, force: true)
            guard count > 0 else { return [] }
            let first = max(1, count - limit + 1)
            let responses = try await session.run([.raw("FETCH \(first):\(count) \(Self.summaryItems)")])
            return Self.summaries(from: responses, me: self.address)
        }
    }

    /// The latest archived threads: out of the inbox, and not sent, drafts or chats.
    func archived(limit: Int = 15) async throws -> [GmailThreadSummary] {
        try await withSession { session in
            try await session.select(try await self.special(session, "\\all"))
            // Searching all of All Mail returns every archived message ever, which is slow.
            // Look at recent mail first and widen only if that's too little.
            var uids: [UInt32] = []
            for window in ["newer_than:30d", "newer_than:1y"] {
                let query = "-in:inbox -in:sent -in:draft -in:chats \(window)"
                uids = try await self.searchUIDs(session, [.raw("UID SEARCH CHARSET UTF-8 X-GM-RAW "), .string(query)])
                if uids.count >= limit * 2 { break }
            }
            guard !uids.isEmpty else { return [] }
            // Several messages can share a thread, so fetch more than the threads wanted.
            let set = uids.suffix(limit * 4).map(String.init).joined(separator: ",")
            let responses = try await session.run([.raw("UID FETCH \(set) \(Self.summaryItems)")])
            return Array(Self.summaries(from: responses, me: self.address).prefix(limit))
        }
    }

    /// Every message in a thread (the latest 30), oldest first. Opening it marks it read.
    ///
    /// Only the text is downloaded: first each message's headers and structure, then just its
    /// HTML and plain-text parts (and small inline images). Attachments are listed and fetched
    /// only when opened, with `attachmentData`.
    /// `rescan` selects All Mail again first, so mail that arrived just now (like a reply you
    /// sent) is seen.
    /// `known` are messages already downloaded (kept on disk): a message never changes, so only
    /// their flags and labels are asked for again, and only new messages are downloaded.
    /// `marksRead` is off when a thread is only downloaded ahead of being opened.
    func thread(_ id: UInt64, rescan: Bool = false, known: [GmailMessage] = [], marksRead: Bool = true) async throws -> GmailThread {
        try await withSession { session in
            let uids = try await self.threadUIDs(session, id, rescan: rescan).suffix(30)
            guard !uids.isEmpty else { return GmailThread(id: id, messages: []) }
            let knownByID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

            // Which messages are already here: a light fetch of ids, flags and labels.
            var kept: [(uid: UInt32, fields: FetchFields, message: GmailMessage)] = []
            var newUIDs = Array(uids)
            if !knownByID.isEmpty {
                let light = try await session.run([
                    .raw("UID FETCH \(uids.map(String.init).joined(separator: ",")) (UID FLAGS X-GM-MSGID X-GM-LABELS)"),
                ])
                var keptUIDs = Set<UInt32>()
                for response in light {
                    guard let fields = Self.fetchFields(response), let uid = fields.uid,
                          let msgID = fields.messageID, let message = knownByID[msgID] else { continue }
                    kept.append((uid, fields, message))
                    keptUIDs.insert(uid)
                }
                newUIDs.removeAll { keptUIDs.contains($0) }
            }

            let set = newUIDs.map(String.init).joined(separator: ",")
            let responses = newUIDs.isEmpty ? [] : try await session.run([
                .raw("UID FETCH \(set) (UID FLAGS INTERNALDATE X-GM-MSGID X-GM-LABELS BODYSTRUCTURE BODY.PEEK[HEADER])"),
            ])

            struct Pending {
                var uid: UInt32
                var fields: FetchFields
                var headers: GmailMIME.Part
                var date: Date
                var plan: TextPlan?
            }
            var pending: [Pending] = []
            for response in responses {
                guard let fields = Self.fetchFields(response), let uid = fields.uid else { continue }
                let headers = GmailMIME.split(fields.body("BODY[HEADER") ?? Data())
                let date = GmailMIME.date(headers.header("date")) ?? fields.internalDate ?? .distantPast
                let plan = fields.values["BODYSTRUCTURE"]
                    .flatMap(GmailBodyStructure.parts)
                    .map { Self.textPlan($0, uid: uid) }
                pending.append(Pending(uid: uid, fields: fields, headers: headers, date: date, plan: plan))
            }
            pending.sort { $0.date < $1.date }

            // Messages laid out alike (the usual case) share one fetch.
            var groups: [[String]: [UInt32]] = [:]
            var rawUIDs: [UInt32] = []
            for item in pending {
                if let plan = item.plan {
                    if !plan.sections.isEmpty { groups[plan.sections, default: []].append(item.uid) }
                } else {
                    rawUIDs.append(item.uid)
                }
            }
            var parts: [UInt32: FetchFields] = [:]
            for (sections, group) in groups {
                let items = sections.map { "BODY.PEEK[\($0)]" }.joined(separator: " ")
                let fetched = try await session.run([
                    .raw("UID FETCH \(group.map(String.init).joined(separator: ",")) (UID \(items))"),
                ])
                for response in fetched {
                    if let fields = Self.fetchFields(response), let uid = fields.uid { parts[uid] = fields }
                }
            }
            // A structure that couldn't be read: the whole message, as before.
            if !rawUIDs.isEmpty {
                let fetched = try await session.run([
                    .raw("UID FETCH \(rawUIDs.map(String.init).joined(separator: ",")) (UID BODY.PEEK[])"),
                ])
                for response in fetched {
                    if let fields = Self.fetchFields(response), let uid = fields.uid { parts[uid] = fields }
                }
            }

            var messages: [GmailMessage] = []
            var unread: [String] = []
            for item in kept {
                var message = item.message
                let isUnread = !item.fields.flags.contains("\\seen")
                if isUnread { unread.append(String(item.uid)) }
                message.labels = item.fields.labels
                message.wasUnread = isUnread
                messages.append(message)
            }
            // Every message shows only what its sender wrote, never the messages it quotes.
            for item in pending {
                let body: GmailMIME.Body
                if let plan = item.plan {
                    let fetched = parts[item.uid]
                    func text(_ part: GmailMIMEPart?) -> String? {
                        guard let part, let data = fetched?.section(part.section) else { return nil }
                        return GmailMIME.string(from: GmailMIME.decodeTransfer(data, encoding: part.encoding), charset: part.charset)
                    }
                    var images: [String: String] = [:]
                    for image in plan.images {
                        guard let cid = image.contentID, let data = fetched?.section(image.section) else { continue }
                        let decoded = GmailMIME.decodeTransfer(data, encoding: image.encoding)
                        images[cid] = "data:\(image.mimeType);base64,\(decoded.base64EncodedString())"
                    }
                    var inlineImages: [String: GmailAttachment] = [:]
                    for image in plan.images {
                        guard let cid = image.contentID else { continue }
                        inlineImages[cid] = GmailAttachment(
                            uid: item.uid,
                            section: image.section,
                            name: image.filename ?? "image.\(image.subtype)",
                            mimeType: image.mimeType,
                            encoding: image.encoding,
                            encodedSize: image.size
                        )
                    }
                    body = GmailMIME.compose(
                        html: text(plan.html), text: text(plan.text), images: images,
                        inlineImages: inlineImages, attachments: plan.attachments, stripsQuote: true
                    )
                } else {
                    body = GmailMIME.body(of: parts[item.uid]?.section("") ?? Data(), stripsQuote: true)
                }
                let fields = item.fields
                let headers = item.headers
                let isUnread = !fields.flags.contains("\\seen")
                if isUnread { unread.append(String(item.uid)) }
                messages.append(GmailMessage(
                    id: fields.messageID ?? UInt64(item.uid),
                    from: GmailMIME.addresses(headers.header("from")).first ?? GmailAddress(name: "", email: ""),
                    to: GmailMIME.addresses(headers.header("to")),
                    cc: GmailMIME.addresses(headers.header("cc")),
                    replyTo: GmailMIME.addresses(headers.header("reply-to")),
                    subject: GmailMIME.decodeWords(headers.header("subject") ?? ""),
                    date: item.date,
                    messageID: headers.header("message-id"),
                    references: headers.header("references"),
                    html: body.html,
                    isPlainText: body.isPlainText,
                    attachments: body.attachments,
                    labels: fields.labels,
                    wasUnread: isUnread
                ))
            }
            if marksRead, !unread.isEmpty {
                try await session.run([.raw("UID STORE \(unread.joined(separator: ",")) +FLAGS.SILENT (\\Seen)")])
            }
            messages.sort { $0.date < $1.date }
            Self.dropRepeatedAttachments(&messages)
            return GmailThread(id: id, messages: messages)
        }
    }

    /// A reply carries copies of the pictures in the message it quotes. Each one stays only on
    /// the message that first sent it.
    private static func dropRepeatedAttachments(_ messages: inout [GmailMessage]) {
        struct Key: Hashable { var name: String; var mimeType: String }
        var seen: [Key: [Int]] = [:]
        for index in messages.indices {
            let own = messages[index].attachments
            messages[index].attachments = own.filter { attachment in
                let sizes = seen[Key(name: attachment.name, mimeType: attachment.mimeType)] ?? []
                // Re-encoding can shift the size a little.
                return !sizes.contains { abs($0 - attachment.approximateSize) <= max(2048, $0 / 50) }
            }
            for attachment in own {
                seen[Key(name: attachment.name, mimeType: attachment.mimeType), default: []].append(attachment.approximateSize)
            }
        }
    }

    /// Which parts of a message to download to show it.
    private struct TextPlan {
        var html: GmailMIMEPart?
        var text: GmailMIMEPart?
        var images: [GmailMIMEPart] = []
        var attachments: [GmailAttachment] = []

        var sections: [String] {
            ([html, text].compactMap { $0?.section } + images.map(\.section)).sorted()
        }
    }

    /// Inline images bigger than this are listed as attachments instead of downloaded.
    private static let inlineImageLimit = 1_500_000

    private static func textPlan(_ parts: [GmailMIMEPart], uid: UInt32) -> TextPlan {
        var plan = TextPlan()
        for part in parts {
            let isImage = part.type == "image"
            if isImage, part.contentID != nil, part.disposition != "attachment", part.size <= inlineImageLimit {
                plan.images.append(part)
                continue
            }
            let isAttachment = part.disposition == "attachment"
                || (part.filename != nil && part.type != "text")
                || (isImage && part.contentID != nil)
            if isAttachment {
                plan.attachments.append(GmailAttachment(
                    uid: uid,
                    section: part.section,
                    name: part.filename ?? part.mimeType,
                    mimeType: part.mimeType,
                    encoding: part.encoding,
                    encodedSize: part.size
                ))
            } else if part.mimeType == "text/html", plan.html == nil {
                plan.html = part
            } else if part.mimeType == "text/plain", plan.text == nil {
                plan.text = part
            }
        }
        return plan
    }

    /// Downloads one attachment. It uses a connection of its own, so a big file doesn't hold up
    /// opening other mail.
    func attachmentData(_ attachment: GmailAttachment) async throws -> Data {
        guard !attachment.section.isEmpty else {
            throw GmailError.server("This attachment can't be opened here. Open the email in Gmail.")
        }
        let allMail: String
        if let known = specialMailboxes["\\all"] {
            allMail = known
        } else {
            allMail = try await withSession { session in try await self.special(session, "\\all") }
        }
        let session = try await IMAPSession.connect(address: address, password: password)
        defer { session.close() }
        try await session.select(allMail)
        let responses = try await session.run([
            .raw("UID FETCH \(attachment.uid) (UID BODY.PEEK[\(attachment.section)])"),
        ])
        guard let fields = responses.compactMap(Self.fetchFields).first(where: { $0.uid == attachment.uid }),
              let data = fields.section(attachment.section)
        else {
            throw GmailError.server("Couldn't download \(attachment.name). It may have been deleted.")
        }
        _ = try? await session.run([.raw("LOGOUT")])
        return GmailMIME.decodeTransfer(data, encoding: attachment.encoding)
    }

    // MARK: Changing

    /// Takes the thread out of the inbox (Gmail's Archive).
    func archive(_ threadID: UInt64) async throws {
        try await storeLabels(on: threadID, "-X-GM-LABELS", ["\\Inbox"])
    }

    func moveToInbox(_ threadID: UInt64) async throws {
        try await storeLabels(on: threadID, "+X-GM-LABELS", ["\\Inbox"])
    }

    /// Moves the thread to Trash, where Gmail keeps it for 30 days.
    func trash(_ threadID: UInt64) async throws {
        try await withSession { session in
            let trash = try await self.special(session, "\\trash")
            let uids = try await self.threadUIDs(session, threadID)
            guard !uids.isEmpty else { return }
            try await session.run([
                .raw("UID MOVE \(uids.map(String.init).joined(separator: ",")) "),
                .string(MailboxName.encode(trash)),
            ])
        }
    }

    func setLabel(_ label: String, on threadID: UInt64, isOn: Bool) async throws {
        try await storeLabels(on: threadID, isOn ? "+X-GM-LABELS" : "-X-GM-LABELS", [label])
    }

    private func storeLabels(on threadID: UInt64, _ operation: String, _ labels: [String]) async throws {
        try await withSession { session in
            let uids = try await self.threadUIDs(session, threadID)
            guard !uids.isEmpty else { return }
            var parts: [IMAPSession.Part] = [.raw("UID STORE \(uids.map(String.init).joined(separator: ",")) \(operation) (")]
            for (index, label) in labels.enumerated() {
                if index > 0 { parts.append(.raw(" ")) }
                // System labels like \Inbox are sent as atoms; your own as strings.
                parts.append(label.hasPrefix("\\") ? .raw(label) : .string(MailboxName.encode(label)))
            }
            parts.append(.raw(")"))
            try await session.run(parts)
        }
    }

    // MARK: Sending

    /// Sends a plain-text message through smtp.gmail.com. Gmail files it in Sent and in the thread.
    /// Returns the message's Message-ID.
    @discardableResult
    func send(
        to: [GmailAddress],
        cc: [GmailAddress],
        subject: String,
        body: String,
        fromName: String,
        inReplyTo: String?,
        references: String?
    ) async throws -> String {
        let socket = MailSocket(host: "smtp.gmail.com", port: 465)
        try await socket.open()
        defer { socket.close() }

        func expect(_ codes: Set<Int>) async throws {
            var line = ""
            repeat {
                line = String(decoding: try await socket.readLine(), as: UTF8.self)
            } while line.count > 3 && line[line.index(line.startIndex, offsetBy: 3)] == "-"
            guard let code = Int(line.prefix(3)), codes.contains(code) else {
                if line.hasPrefix("535") { throw GmailError.authentication(String(line.dropFirst(4))) }
                throw GmailError.server("Gmail refused the message: \(line)")
            }
        }

        try await expect([220])
        try await socket.send("EHLO toolkit.local\r\n")
        try await expect([250])
        let credentials = Data("\0\(address)\0\(password)".utf8).base64EncodedString()
        try await socket.send("AUTH PLAIN \(credentials)\r\n")
        try await expect([235])
        try await socket.send("MAIL FROM:<\(address)>\r\n")
        try await expect([250])
        for recipient in to + cc {
            try await socket.send("RCPT TO:<\(recipient.email)>\r\n")
            try await expect([250, 251])
        }
        try await socket.send("DATA\r\n")
        try await expect([354])

        var headers = [
            "From: \(GmailAddress(name: fromName, email: address).headerValue)",
            "To: \(to.map(\.headerValue).joined(separator: ", "))",
        ]
        if !cc.isEmpty { headers.append("Cc: \(cc.map(\.headerValue).joined(separator: ", "))") }
        let encodedSubject = subject.unicodeScalars.allSatisfy(\.isASCII) ? subject : GmailMIME.encodeWord(subject)
        headers.append("Subject: \(encodedSubject)")
        let dateFormatter = DateFormatter()
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        dateFormatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        headers.append("Date: \(dateFormatter.string(from: Date()))")
        let messageID = "<\(UUID().uuidString)@\(address.split(separator: "@").last ?? "gmail.com")>"
        headers.append("Message-ID: \(messageID)")
        if let inReplyTo {
            headers.append("In-Reply-To: \(inReplyTo)")
            headers.append("References: \([references, inReplyTo].compactMap { $0 }.joined(separator: " "))")
        }
        headers += [
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: base64",
        ]
        let encodedBody = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        // Base64 lines never start with ".", so no dot-stuffing is needed.
        let message = headers.joined(separator: "\r\n") + "\r\n\r\n" + encodedBody + "\r\n.\r\n"
        try await socket.send(message)
        try await expect([250])
        try? await socket.send("QUIT\r\n")
        return messageID
    }

    // MARK: Helpers

    /// Runs `work` on the open connection, one call at a time. A dropped connection is
    /// reopened once and the work tried again.
    private func withSession<T: Sendable>(_ work: (IMAPSession) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        var attempt = 0
        while true {
            do {
                let session = try await openSession()
                return try await work(session)
            } catch let error as GmailError where error.dropsConnection && attempt == 0 {
                attempt += 1
                session?.close()
                session = nil
            } catch let error as GmailError where error.dropsConnection {
                session?.close()
                session = nil
                throw error
            }
        }
    }

    /// When the connection was last used. Gmail drops idle IMAP connections (and sleep can
    /// leave one half-open, which would hang until the read timeout), so an old one is replaced.
    private var lastUsed = Date.distantPast
    private static let idleLimit: TimeInterval = 8 * 60

    private func openSession() async throws -> IMAPSession {
        defer { lastUsed = Date() }
        if let session, session.isOpen, Date().timeIntervalSince(lastUsed) < Self.idleLimit { return session }
        session?.close()
        session = nil
        let fresh = try await IMAPSession.connect(address: address, password: password)
        session = fresh
        return fresh
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    private func listMailboxes(_ session: IMAPSession) async throws -> (labels: [String], special: [String: String]) {
        let responses = try await session.run([.raw("LIST \"\" \"*\"")])
        var labels: [String] = []
        var special: [String: String] = [:]
        let specialFlags: Set<String> = ["\\all", "\\sent", "\\drafts", "\\junk", "\\trash", "\\flagged", "\\important"]
        for response in responses where response.first?.text?.uppercased() == "LIST" && response.count >= 4 {
            let flags = Set((response[1].list ?? []).compactMap { $0.text?.lowercased() })
            guard let raw = response[3].text else { continue }
            let name = MailboxName.decode(raw)
            for flag in flags.intersection(specialFlags) { special[flag] = name }
            if flags.isDisjoint(with: specialFlags.union(["\\noselect"])), name.uppercased() != "INBOX",
               !name.hasPrefix("[Gmail]"), !name.hasPrefix("[Google Mail]") {
                labels.append(name)
            }
        }
        specialMailboxes = special
        return (labels.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, special)
    }

    /// A special folder's name, like All Mail ("\\all") or Trash ("\\trash").
    private func special(_ session: IMAPSession, _ flag: String) async throws -> String {
        if let name = specialMailboxes[flag] { return name }
        guard let name = try await listMailboxes(session).special[flag] else {
            throw GmailError.server("Couldn't find Gmail's \(flag.dropFirst()) folder. Is “Show in IMAP” on for it in Gmail's settings?")
        }
        return name
    }

    private func threadUIDs(_ session: IMAPSession, _ threadID: UInt64, rescan: Bool = false) async throws -> [UInt32] {
        try await session.select(try await special(session, "\\all"), force: rescan)
        return try await searchUIDs(session, [.raw("UID SEARCH X-GM-THRID \(threadID)")])
    }

    private func searchUIDs(_ session: IMAPSession, _ command: [IMAPSession.Part]) async throws -> [UInt32] {
        let responses = try await session.run(command)
        return responses
            .filter { $0.first?.text?.uppercased() == "SEARCH" }
            .flatMap { $0.dropFirst().compactMap { $0.text.flatMap(UInt32.init) } }
            .sorted()
    }

    private static let summaryItems = "(UID FLAGS INTERNALDATE X-GM-THRID X-GM-MSGID X-GM-LABELS BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])"

    private struct FetchFields {
        var values: [String: IMAPValue] = [:]

        var uid: UInt32? { values["UID"]?.text.flatMap(UInt32.init) }
        var threadID: UInt64? { values["X-GM-THRID"]?.text.flatMap(UInt64.init) }
        var messageID: UInt64? { values["X-GM-MSGID"]?.text.flatMap(UInt64.init) }
        var internalDate: Date? { GmailMIME.internalDate(values["INTERNALDATE"]?.text) }
        var flags: Set<String> { Set((values["FLAGS"]?.list ?? []).compactMap { $0.text?.lowercased() }) }
        var labels: [String] { (values["X-GM-LABELS"]?.list ?? []).compactMap { $0.text.map(MailboxName.decode) } }

        /// A body section by the start of its name, e.g. "BODY[HEADER" or "BODY[]".
        func body(_ prefix: String) -> Data? {
            values.first { $0.key.hasPrefix(prefix) }?.value.data
        }

        /// One part exactly, by its number ("1.2"); "" is the whole message.
        func section(_ section: String) -> Data? {
            values["BODY[\(section.uppercased())]"]?.data
        }
    }

    private static func fetchFields(_ response: [IMAPValue]) -> FetchFields? {
        guard response.count >= 3, response[1].text?.uppercased() == "FETCH", let items = response[2].list else { return nil }
        var fields = FetchFields()
        var index = 0
        while index + 1 < items.count {
            if let key = items[index].text?.uppercased() { fields.values[key] = items[index + 1] }
            index += 2
        }
        return fields
    }

    /// Groups fetched messages into threads, newest thread first. A thread's sender is the latest
    /// one who isn't you, so your own reply doesn't replace the other person's name.
    private static func summaries(from responses: [[IMAPValue]], me: String) -> [GmailThreadSummary] {
        let me = me.lowercased()
        var threads: [UInt64: GmailThreadSummary] = [:]
        var otherSenders: [UInt64: (from: GmailAddress, date: Date)] = [:]
        for response in responses {
            guard let fields = fetchFields(response), let threadID = fields.threadID else { continue }
            let headers = GmailMIME.split(fields.body("BODY[HEADER") ?? Data())
            let date = fields.internalDate ?? GmailMIME.date(headers.header("date")) ?? .distantPast
            let message = GmailThreadSummary(
                id: threadID,
                from: GmailMIME.addresses(headers.header("from")).first ?? GmailAddress(name: "", email: "(unknown)"),
                subject: GmailMIME.decodeWords(headers.header("subject") ?? ""),
                date: date,
                isUnread: !fields.flags.contains("\\seen"),
                labels: fields.labels,
                messageCount: 1,
                latestMessageID: fields.messageID
            )
            if message.from.email.lowercased() != me, date >= otherSenders[threadID]?.date ?? .distantPast {
                otherSenders[threadID] = (message.from, date)
            }
            if var existing = threads[threadID] {
                existing.messageCount += 1
                existing.isUnread = existing.isUnread || message.isUnread
                existing.labels = union([existing.labels, message.labels])
                if message.date > existing.date {
                    existing.from = message.from
                    existing.date = message.date
                    existing.latestMessageID = message.latestMessageID
                }
                threads[threadID] = existing
            } else {
                threads[threadID] = message
            }
        }
        for (id, sender) in otherSenders { threads[id]?.from = sender.from }
        return threads.values.sorted { $0.date > $1.date }
    }

    nonisolated static func union(_ lists: [[String]]) -> [String] {
        var seen: Set<String> = []
        return lists.flatMap { $0 }.filter { seen.insert($0).inserted }
    }
}

/// The Gmail app password, kept in the login keychain.
nonisolated enum GmailKeychain {
    private static let service = "com.tk.toolkit.mac.gmail"
    private static let account = "app-password"

    static func password() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func setPassword(_ password: String) -> Bool {
        // Google shows it in groups of four ("abcd efgh ..."); the spaces aren't part of it.
        let cleaned = password.filter { !$0.isWhitespace }
        removePassword()
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: "Toolkit Gmail app password",
            kSecValueData as String: Data(cleaned.utf8),
        ]
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func removePassword() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
