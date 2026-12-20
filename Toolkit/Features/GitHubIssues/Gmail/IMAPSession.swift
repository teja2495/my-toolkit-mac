import Foundation

/// One parsed piece of an IMAP response.
nonisolated indirect enum IMAPValue: Sendable {
    case atom(String)
    case string(Data)
    case list([IMAPValue])
    case none

    var text: String? {
        switch self {
        case .atom(let value): value
        case .string(let data): String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
        default: nil
        }
    }

    var data: Data? {
        switch self {
        case .string(let data): data
        case .atom(let value): Data(value.utf8)
        default: nil
        }
    }

    var list: [IMAPValue]? {
        if case .list(let values) = self { return values }
        return nil
    }
}

/// A minimal IMAP4rev1 client: enough for Gmail's search, fetch and label commands.
nonisolated final class IMAPSession: @unchecked Sendable {
    private let socket: MailSocket
    private var tagNumber = 0
    private(set) var selectedMailbox: String?

    private init(socket: MailSocket) {
        self.socket = socket
    }

    static func connect(address: String, password: String) async throws -> IMAPSession {
        let socket = MailSocket(host: "imap.gmail.com", port: 993)
        try await socket.open()
        let session = IMAPSession(socket: socket)
        let greeting = try await socket.readLine()
        guard String(decoding: greeting, as: UTF8.self).hasPrefix("* OK") else {
            socket.close()
            throw GmailError.server("Gmail didn't greet the connection.")
        }
        do {
            _ = try await session.run([.raw("LOGIN "), .string(address), .raw(" "), .string(password)])
        } catch GmailError.server(let message) {
            socket.close()
            throw GmailError.authentication(message)
        }
        return session
    }

    var isOpen: Bool { socket.isOpen }

    func close() {
        socket.close()
    }

    enum Part {
        case raw(String)
        /// Sent quoted, or as a literal when it isn't plain ASCII.
        case string(String)
    }

    /// Sends a command and returns its untagged responses. A NO or BAD answer throws.
    @discardableResult
    func run(_ parts: [Part]) async throws -> [[IMAPValue]] {
        tagNumber += 1
        let tag = "T\(tagNumber)"
        var pending = Data("\(tag) ".utf8)
        for part in parts {
            switch part {
            case .raw(let text):
                pending.append(Data(text.utf8))
            case .string(let text):
                if Self.canQuote(text) {
                    pending.append(Data(Self.quoted(text).utf8))
                } else {
                    let bytes = Data(text.utf8)
                    pending.append(Data("{\(bytes.count)}\r\n".utf8))
                    try await socket.send(pending)
                    pending = Data()
                    try await waitForContinuation()
                    pending.append(bytes)
                }
            }
        }
        pending.append(Data("\r\n".utf8))
        try await socket.send(pending)

        var untagged: [[IMAPValue]] = []
        while true {
            let (line, literals) = try await readResponse()
            if line.starts(with: Data("* ".utf8)) {
                var parser = IMAPParser(bytes: Array(line.dropFirst(2)), literals: literals)
                untagged.append(parser.values())
            } else if line.starts(with: Data("\(tag) ".utf8)) {
                let status = String(decoding: line.dropFirst(tag.count + 1), as: UTF8.self)
                if status.hasPrefix("OK") { return untagged }
                throw GmailError.server(Self.readableStatus(status))
            }
            // Anything else (a stray continuation) is ignored.
        }
    }

    /// Selects a mailbox (skipped when it's already selected) and returns its message count.
    @discardableResult
    func select(_ mailbox: String, force: Bool = false) async throws -> Int {
        if !force, selectedMailbox == mailbox, let count = lastExists { return count }
        selectedMailbox = nil
        let responses = try await run([.raw("SELECT "), .string(MailboxName.encode(mailbox))])
        var exists = 0
        for response in responses {
            if response.count >= 2, response[1].text?.uppercased() == "EXISTS", let count = response[0].text.flatMap(Int.init) {
                exists = count
            }
        }
        selectedMailbox = mailbox
        lastExists = exists
        return exists
    }

    private var lastExists: Int?

    /// Waits on the inbox (IMAP IDLE), calling `onChange` once it's listening and then each time
    /// mail arrives or leaves. Returns only by throwing: when the connection drops, when it's
    /// closed, or after 9 quiet minutes (Gmail drops idle connections at about 10).
    func idleOnInbox(onChange: @Sendable () async -> Void) async throws {
        try await select("INBOX", force: true)
        tagNumber += 1
        try await socket.send("T\(tagNumber) IDLE\r\n")
        try await waitForContinuation()
        // Mail that came in before it was listening is caught by this first call.
        await onChange()
        while true {
            let line = String(decoding: try await socket.readLine(timeout: 9 * 60), as: UTF8.self)
            if line.hasPrefix("T\(tagNumber) ") { throw GmailError.connection("Gmail stopped listening.") }
            if line.hasSuffix(" EXISTS") || line.hasSuffix(" EXPUNGE") { await onChange() }
        }
    }

    private func waitForContinuation() async throws {
        while true {
            let line = try await socket.readLine()
            if line.first == UInt8(ascii: "+") { return }
            if !line.starts(with: Data("* ".utf8)) {
                throw GmailError.server(String(decoding: line, as: UTF8.self))
            }
        }
    }

    /// One response, with any `{n}` literals read in. The literal's bytes are kept apart and
    /// the `{n}` marker stays in the line for the parser.
    private func readResponse() async throws -> (Data, [Data]) {
        var line = Data()
        var literals: [Data] = []
        while true {
            let part = try await socket.readLine()
            line.append(part)
            guard let count = Self.trailingLiteralLength(part) else { break }
            literals.append(try await socket.readBytes(count))
        }
        return (line, literals)
    }

    private static func trailingLiteralLength(_ line: Data) -> Int? {
        guard line.last == UInt8(ascii: "}"), let open = line.lastIndex(of: UInt8(ascii: "{")) else { return nil }
        let digits = line[line.index(after: open)..<line.index(before: line.endIndex)]
        return Int(String(decoding: digits, as: UTF8.self))
    }

    private static func canQuote(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.isASCII && $0 != "\r" && $0 != "\n" && $0 != "\0" }
    }

    private static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// "NO [AUTHENTICATIONFAILED] Invalid credentials (Failure)" → "Invalid credentials (Failure)"
    private static func readableStatus(_ status: String) -> String {
        var text = status
        for prefix in ["NO ", "BAD "] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        if text.hasPrefix("["), let end = text.firstIndex(of: "]") {
            text = String(text[text.index(after: end)...]).trimmingCharacters(in: .whitespaces)
        }
        return text.isEmpty ? status : text
    }
}

/// Turns the bytes of one response into values.
nonisolated struct IMAPParser {
    private let bytes: [UInt8]
    private var literals: [Data]
    private var index = 0

    init(bytes: [UInt8], literals: [Data]) {
        self.bytes = bytes
        self.literals = literals
    }

    mutating func values() -> [IMAPValue] {
        var result: [IMAPValue] = []
        while let value = next() { result.append(value) }
        return result
    }

    private mutating func next() -> IMAPValue? {
        while index < bytes.count, bytes[index] == 32 { index += 1 }
        guard index < bytes.count else { return nil }
        switch bytes[index] {
        case UInt8(ascii: "("):
            index += 1
            var items: [IMAPValue] = []
            while true {
                while index < bytes.count, bytes[index] == 32 { index += 1 }
                if index >= bytes.count { break }
                if bytes[index] == UInt8(ascii: ")") {
                    index += 1
                    break
                }
                guard let item = next() else { break }
                items.append(item)
            }
            return .list(items)
        case UInt8(ascii: ")"):
            index += 1
            return nil
        case UInt8(ascii: "\""):
            index += 1
            var data = Data()
            while index < bytes.count, bytes[index] != UInt8(ascii: "\"") {
                if bytes[index] == UInt8(ascii: "\\"), index + 1 < bytes.count { index += 1 }
                data.append(bytes[index])
                index += 1
            }
            index += 1
            return .string(data)
        case UInt8(ascii: "{"):
            while index < bytes.count, bytes[index] != UInt8(ascii: "}") { index += 1 }
            index += 1
            return .string(literals.isEmpty ? Data() : literals.removeFirst())
        default:
            let start = index
            var depth = 0
            while index < bytes.count {
                let byte = bytes[index]
                if byte == UInt8(ascii: "[") { depth += 1 }
                if byte == UInt8(ascii: "]") { depth -= 1 }
                if depth == 0, byte == 32 || byte == UInt8(ascii: "(") || byte == UInt8(ascii: ")") {
                    // "BODY[...]<0>" and similar keep going; a "(" after an atom starts a new list.
                    break
                }
                index += 1
            }
            let atom = String(decoding: bytes[start..<index], as: UTF8.self)
            return atom.uppercased() == "NIL" ? IMAPValue.none : .atom(atom)
        }
    }
}

/// IMAP's "modified UTF-7" for mailbox and label names (RFC 3501 §5.1.3).
nonisolated enum MailboxName {
    static func decode(_ name: String) -> String {
        guard name.contains("&") else { return name }
        var result = ""
        var rest = Substring(name)
        while let amp = rest.firstIndex(of: "&") {
            result += rest[..<amp]
            rest = rest[rest.index(after: amp)...]
            guard let dash = rest.firstIndex(of: "-") else {
                result += "&" + rest
                return result
            }
            let encoded = rest[..<dash]
            rest = rest[rest.index(after: dash)...]
            if encoded.isEmpty {
                result += "&"
                continue
            }
            var base64 = encoded.replacingOccurrences(of: ",", with: "/")
            while base64.count % 4 != 0 { base64 += "=" }
            if let data = Data(base64Encoded: base64), let text = String(data: data, encoding: .utf16BigEndian) {
                result += text
            } else {
                result += "&" + encoded + "-"
            }
        }
        return result + rest
    }

    static func encode(_ name: String) -> String {
        var result = ""
        var run: [UInt16] = []
        func flush() {
            guard !run.isEmpty else { return }
            var data = Data()
            for unit in run { data.append(contentsOf: [UInt8(unit >> 8), UInt8(unit & 0xFF)]) }
            let base64 = data.base64EncodedString()
                .replacingOccurrences(of: "/", with: ",")
                .replacingOccurrences(of: "=", with: "")
            result += "&" + base64 + "-"
            run = []
        }
        for scalar in name.unicodeScalars {
            if scalar.value >= 0x20, scalar.value <= 0x7E {
                flush()
                result += scalar == "&" ? "&-" : String(scalar)
            } else {
                run.append(contentsOf: String(scalar).utf16)
            }
        }
        flush()
        return result
    }
}
