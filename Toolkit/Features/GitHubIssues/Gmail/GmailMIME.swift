import Foundation

nonisolated struct GmailAddress: Hashable, Sendable, Codable {
    var name: String
    var email: String

    /// The name, or the email when there's no name.
    var displayName: String { name.isEmpty ? email : name }

    /// For a header: `"Name" <email>` or just the email.
    var headerValue: String {
        guard !name.isEmpty else { return email }
        let safe = name.replacingOccurrences(of: "\"", with: "'")
        let shown = safe.unicodeScalars.allSatisfy(\.isASCII) ? "\"\(safe)\"" : GmailMIME.encodeWord(safe)
        return "\(shown) <\(email)>"
    }
}

/// Headers, addresses and MIME bodies of raw RFC 5322 messages.
nonisolated enum GmailMIME {
    struct Part {
        var headers: [(name: String, value: String)]
        var body: Data

        func header(_ name: String) -> String? {
            headers.first { $0.name == name }?.value
        }

        /// "text/html", lowercased; "text/plain" when there's none.
        var contentType: String {
            header("content-type").map { GmailMIME.mainValue($0).lowercased() } ?? "text/plain"
        }

        func parameter(_ name: String, in field: String = "content-type") -> String? {
            header(field).flatMap { GmailMIME.parameter(name, in: $0) }
        }
    }

    struct Body {
        /// HTML for the message itself (plain text is escaped into HTML).
        var html: String
        var isPlainText: Bool
        var attachments: [GmailAttachment]
    }

    // MARK: Headers

    static func split(_ raw: Data) -> Part {
        let separators = [Data("\r\n\r\n".utf8), Data("\n\n".utf8)]
        for separator in separators {
            if let range = raw.firstRange(of: separator) {
                let head = raw.subdata(in: raw.startIndex..<range.lowerBound)
                let body = raw.subdata(in: range.upperBound..<raw.endIndex)
                return Part(headers: parseHeaders(head), body: body)
            }
        }
        return Part(headers: parseHeaders(raw), body: Data())
    }

    static func parseHeaders(_ data: Data) -> [(name: String, value: String)] {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var headers: [(String, String)] = []
        for line in text.components(separatedBy: "\n") {
            let line = line.hasSuffix("\r") ? String(line.dropLast()) : line
            if let first = line.first, first == " " || first == "\t", !headers.isEmpty {
                headers[headers.count - 1].1 += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers.append((name, value))
            }
        }
        return headers.map { (name: $0.0, value: $0.1) }
    }

    /// Decodes `=?charset?B|Q?...?=` words.
    static func decodeWords(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let ns = value as NSString
        var result = ""
        var last = 0
        var previousWasWord = false
        for match in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)) {
            let between = ns.substring(with: NSRange(location: last, length: match.range.location - last))
            // Whitespace between two encoded words is dropped.
            if !(previousWasWord && between.trimmingCharacters(in: .whitespaces).isEmpty) {
                result += between
            }
            let charset = ns.substring(with: match.range(at: 1))
            let mode = ns.substring(with: match.range(at: 2)).uppercased()
            let payload = ns.substring(with: match.range(at: 3))
            let bytes: Data? = mode == "B"
                ? Data(base64Encoded: padded(payload))
                : decodeQuotedPrintable(Data(payload.replacingOccurrences(of: "_", with: " ").utf8))
            if let bytes, let text = string(from: bytes, charset: charset) {
                result += text
            } else {
                result += ns.substring(with: match.range)
            }
            last = match.range.location + match.range.length
            previousWasWord = true
        }
        result += ns.substring(from: last)
        return result
    }

    static func encodeWord(_ text: String) -> String {
        "=?UTF-8?B?\(Data(text.utf8).base64EncodedString())?="
    }

    static func addresses(_ value: String?) -> [GmailAddress] {
        guard let value = value.map(decodeWords), !value.isEmpty else { return [] }
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        var inAngle = false
        for character in value {
            switch character {
            case "\"": inQuotes.toggle()
            case "<" where !inQuotes: inAngle = true
            case ">" where !inQuotes: inAngle = false
            case "," where !inQuotes && !inAngle:
                parts.append(current)
                current = ""
                continue
            default: break
            }
            current.append(character)
        }
        parts.append(current)
        return parts.compactMap { part in
            let part = part.trimmingCharacters(in: .whitespaces)
            guard !part.isEmpty else { return nil }
            if let open = part.lastIndex(of: "<"), let close = part.lastIndex(of: ">"), open < close {
                let email = String(part[part.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
                let name = String(part[..<open])
                    .trimmingCharacters(in: .whitespaces)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return GmailAddress(name: name, email: email)
            }
            return GmailAddress(name: "", email: part.trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        }
    }

    static func date(_ value: String?) -> Date? {
        guard var value else { return nil }
        if let paren = value.firstIndex(of: "(") { value = String(value[..<paren]) }
        value = value.trimmingCharacters(in: .whitespaces)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z", "EEE, d MMM yy HH:mm:ss Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    /// IMAP's INTERNALDATE: "02-Dec-2026 09:41:00 +0000".
    static func internalDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return formatter.date(from: value.trimmingCharacters(in: .whitespaces))
    }

    static func mainValue(_ field: String) -> String {
        String(field.split(separator: ";", maxSplits: 1).first ?? "").trimmingCharacters(in: .whitespaces)
    }

    static func parameter(_ name: String, in field: String) -> String? {
        for piece in field.split(separator: ";").dropFirst() {
            let pair = piece.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            // filename*=UTF-8''name and filename*0= are folded into the plain name.
            let bare = key.split(separator: "*").first.map(String.init) ?? key
            guard bare == name.lowercased() else { continue }
            var value = pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if key.hasSuffix("*"), let quote = value.range(of: "''") {
                value = String(value[quote.upperBound...]).removingPercentEncoding ?? value
            }
            return decodeWords(value)
        }
        return nil
    }

    // MARK: Bodies

    /// The body from a whole raw message. Used only when the message's structure couldn't be
    /// read; normally just the text parts are fetched and passed to `compose`.
    static func body(of raw: Data, stripsQuote: Bool = false) -> Body {
        var html: String?
        var text: String?
        var images: [String: String] = [:]
        var inlineImages: [String: GmailAttachment] = [:]
        var attachments: [GmailAttachment] = []

        func walk(_ part: Part, depth: Int) {
            guard depth < 12 else { return }
            let type = part.contentType
            if type.hasPrefix("multipart/"), let boundary = part.parameter("boundary") {
                for child in children(of: part.body, boundary: boundary) {
                    walk(split(child), depth: depth + 1)
                }
                return
            }
            if type == "message/rfc822" {
                walk(split(decoded(part)), depth: depth + 1)
                return
            }
            let disposition = part.header("content-disposition").map { mainValue($0).lowercased() }
            let filename = part.parameter("filename", in: "content-disposition") ?? part.parameter("name")
            if let id = part.header("content-id"), type.hasPrefix("image/") {
                let cid = id.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
                images[cid] = "data:\(type);base64,\(decoded(part).base64EncodedString())"
                inlineImages[cid] = GmailAttachment(
                    uid: 0, section: "", name: filename ?? "image.\(type.dropFirst("image/".count))",
                    mimeType: type, encoding: "", encodedSize: part.body.count
                )
                if disposition != "attachment" { return }
            }
            let isAttachment = disposition == "attachment" || (filename != nil && !type.hasPrefix("text/"))
            if isAttachment {
                // No part number, so it's listed but can't be opened from here.
                attachments.append(GmailAttachment(
                    uid: 0, section: "", name: filename ?? type, mimeType: type,
                    encoding: "", encodedSize: part.body.count
                ))
                return
            }
            if type == "text/html", html == nil {
                html = string(from: decoded(part), charset: part.parameter("charset"))
            } else if type == "text/plain", text == nil {
                text = string(from: decoded(part), charset: part.parameter("charset"))
            }
        }

        walk(split(raw), depth: 0)
        return compose(
            html: html, text: text, images: images, inlineImages: inlineImages,
            attachments: attachments, stripsQuote: stripsQuote
        )
    }

    /// Builds the shown body from the message's text parts and inline images (cid → data URI).
    /// `stripsQuote` drops the quoted earlier messages a reply carries below its own text.
    static func compose(
        html: String?,
        text: String?,
        images: [String: String],
        inlineImages: [String: GmailAttachment] = [:],
        attachments: [GmailAttachment],
        stripsQuote: Bool
    ) -> Body {
        var attachments = attachments
        var html = html
        var text = text
        if stripsQuote {
            if let full = html, let cut = withoutQuote(html: full),
               !plainText(fromHTML: cut).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                html = cut
            }
            if let full = text {
                let cut = withoutQuote(text: full)
                if !cut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = cut }
            }
        }
        // Then the signature ("Sent from my Galaxy", a signature block), when it's the end of
        // the message, so a quote or forward kept below it stays.
        if let full = html, let cut = withoutSignature(html: full),
           !plainText(fromHTML: cut).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            html = cut
        }
        if let full = text, withoutQuote(text: full) == full {
            let cut = withoutSignature(text: full)
            if !cut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = cut }
        }

        // Inline images too big to embed are listed as attachments; their empty <img> tags
        // shouldn't make a personal note look like designed mail.
        if let full = html {
            html = withoutMissingImages(full, available: Set(images.keys))
        }
        // A note with pictures pasted into it still reads as text: the pictures move to the
        // attachments, in the order they appeared.
        var listedCIDs = Set<String>()
        if let full = html, !images.isEmpty {
            let textOnly = withoutMissingImages(full, available: [])
            if isSimple(textOnly) {
                let shown = images.keys
                    .compactMap { cid in full.range(of: "cid:\(cid)").map { (cid, $0.lowerBound) } }
                    .sorted { $0.1 < $1.1 }
                    .map(\.0)
                attachments = shown.compactMap { inlineImages[$0] } + attachments
                listedCIDs = Set(shown)
                html = textOnly
            }
        }
        // Pictures the shown text doesn't place (never referenced, or below a quote that was
        // cut) would otherwise vanish: they're listed as attachments too.
        let unplaced = images.keys.sorted().filter { cid in
            !listedCIDs.contains(cid) && html?.contains("cid:\(cid)") != true
        }
        attachments += unplaced.compactMap { inlineImages[$0] }

        // A personal note is read as text on the page; only designed mail (images, table
        // layouts, coloured backgrounds) keeps its own look in a frame.
        if var html, !isSimple(html) {
            for (cid, uri) in images {
                html = html.replacingOccurrences(of: "cid:\(cid)", with: uri)
            }
            return Body(html: html, isPlainText: false, attachments: attachments)
        }
        let source = (text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? text : nil)
            ?? html.map(plainText(fromHTML:))
            ?? ""
        let plain = escape(tidied(source))
        return Body(html: emphasized(linkified(plain)), isPlainText: true, attachments: attachments)
    }

    /// The HTML up to where Gmail, Apple Mail, Outlook or Thunderbird start the quoted message,
    /// or nil when there's no quote (or it's a forward, whose quote is the point).
    static func withoutQuote(html: String) -> String? {
        let lower = html.lowercased()
        let markers = [
            "<div class=\"gmail_quote", "<blockquote class=\"gmail_quote", "<blockquote type=\"cite\"",
            "<div id=\"appendonsend\"", "<div id=\"divrplyfwdmsg\"", "<div class=\"moz-cite-prefix\"",
            "<div class=\"yahoo_quoted\"", "<!-- originalmessage -->",
        ]
        var starts = markers.compactMap { lower.range(of: $0)?.lowerBound }
        // Samsung and Outlook put "-------- Original message --------" in an ordinary <div>.
        if let match = lower.range(of: Self.originalMessagePattern, options: .regularExpression) {
            starts.append(match.lowerBound)
        }
        guard let start = starts.min() else { return nil }
        let after = lower[start...].prefix(600)
        if after.contains("forwarded message") || after.contains("begin forwarded message") { return nil }
        return String(html[..<start])
    }

    /// Plain text up to the "On … wrote:" line, an Outlook reply header, or a closing run of
    /// ">" lines. Forwards are left whole.
    static func withoutQuote(text: String) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        func trimmed(_ index: Int) -> String {
            lines.indices.contains(index) ? lines[index].trimmingCharacters(in: .whitespaces) : ""
        }
        for index in lines.indices {
            let line = trimmed(index)
            if line.lowercased().contains("forwarded message") { return text }
            // "On Wed, Dec 2, 2026 at 12:35 PM Someone <a@b.com> wrote:", sometimes wrapped.
            if line.hasPrefix("On "), (0...2).contains(where: { trimmed(index + $0).hasSuffix("wrote:") }) {
                return lines[..<index].joined(separator: "\n")
            }
            // "-------- Original message --------", on its own line or run on after the reply.
            if let match = lines[index].range(of: Self.originalMessagePattern, options: [.regularExpression, .caseInsensitive]) {
                return (lines[..<index] + [String(lines[index][..<match.lowerBound])]).joined(separator: "\n")
            }
            if line.range(of: #"^_{10,}$"#, options: .regularExpression) != nil, trimmed(index + 1).hasPrefix("From:") {
                return lines[..<index].joined(separator: "\n")
            }
            if line.hasPrefix(">") {
                let rest = lines[index...].map { $0.trimmingCharacters(in: .whitespaces) }
                if rest.allSatisfy({ $0.isEmpty || $0.hasPrefix(">") }) {
                    return lines[..<attributionStart(before: index, in: lines)].joined(separator: "\n")
                }
            }
        }
        return text
    }

    /// Where the line introducing a quote starts, in any language ("El mar, 8 dic 2026, 23:15,
    /// Someone <a@b.com> escribió:"): up to three lines just above it, ending with ":" and
    /// carrying an address or a date. The quote's own start when there's none.
    private static func attributionStart(before quote: Int, in lines: [String]) -> Int {
        var end = quote
        while end > 0, lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty { end -= 1 }
        for count in 1...3 where end - count >= 0 {
            let start = end - count
            let joined = lines[start..<end].map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            if joined.hasSuffix(":"), joined.contains("@") || joined.contains(where: \.isNumber) {
                return start
            }
        }
        return quote
    }

    private static let originalMessagePattern = #"-{2,}\s*original message\s*-{2,}"#

    /// The HTML up to a marked signature block, or nil when there's none.
    static func withoutSignature(html: String) -> String? {
        let lower = html.lowercased()
        let markers = [
            "<div class=\"gmail_signature", "<div data-smartmail=\"gmail_signature", "<span class=\"gmail_signature",
            "<div id=\"composer_signature", "<div class=\"moz-signature", "<pre class=\"moz-signature",
            "<div id=\"signature", "<div id=\"appendonsend", "<div class=\"signature",
        ]
        guard let start = markers.compactMap({ lower.range(of: $0)?.lowerBound }).min() else { return nil }
        // Only a signature at the end: nothing quoted or forwarded after it.
        let tail = String(html[start...])
        if withoutQuote(html: tail) != nil || tail.lowercased().contains("forwarded message") { return nil }
        return String(html[..<start])
    }

    /// Plain text without a closing "-- " signature or "Sent from my …" line.
    static func withoutSignature(text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if let dash = lines.firstIndex(where: { $0 == "-- " || $0 == "--" }) {
            lines = Array(lines[..<dash])
        }
        // "Will do. Sent from my Galaxy" (the HTML version can run it on after the reply).
        if let index = lines.firstIndex(where: { $0.range(of: Self.sentFromPattern, options: [.regularExpression, .caseInsensitive]) != nil }),
           let match = lines[index].range(of: Self.sentFromPattern, options: [.regularExpression, .caseInsensitive]) {
            lines = Array(lines[..<index]) + [String(lines[index][..<match.lowerBound])]
        }
        return lines.joined(separator: "\n")
    }

    /// "Sent from my iPhone", "Sent from my Galaxy", "Sent from Outlook for Android" and the like,
    /// ending its line or followed only by a quote.
    private static let sentFromPattern = #"\s*(Sent from (my |Outlook|Yahoo|Mail for)|Get Outlook for )[^\n]{0,40}?(\s*$|(?=\s*-{2,}\s*original message))"#

    /// HTML with nothing that plain text would lose but links and emphasis. A signature's small
    /// layout table or a white background doesn't count as design; pictures, coloured backgrounds
    /// and real table layouts do.
    /// The HTML without `<img src="cid:…">` tags whose image wasn't downloaded.
    static func withoutMissingImages(_ html: String, available: Set<String>) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: #"<img\b[^>]*\bsrc\s*=\s*["']?cid:([^"'\s>]+)[^>]*>"#, options: .caseInsensitive
        ) else { return html }
        let ns = html as NSString
        var result = html
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)).reversed() {
            let cid = ns.substring(with: match.range(at: 1))
            guard !available.contains(cid), let range = Range(match.range, in: result) else { continue }
            result.removeSubrange(range)
        }
        return result
    }

    static func isSimple(_ html: String) -> Bool {
        let lower = html.lowercased()
        let designMarkers = ["<img", "bgcolor", "background-image", "url(", "<svg", "<video", "<form"]
        if designMarkers.contains(where: { lower.contains($0) }) { return false }
        if lower.components(separatedBy: "<table").count - 1 > 2 { return false }
        // background / background-color set to something other than white, transparent or none.
        let backgrounds = #"background(-color)?\s*:\s*([^;\"']+)"#
        if let regex = try? NSRegularExpression(pattern: backgrounds) {
            let ns = lower as NSString
            for match in regex.matches(in: lower, range: NSRange(location: 0, length: ns.length)) {
                let value = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                let plain = ["transparent", "none", "initial", "inherit", "white", "#fff", "#ffffff",
                             "rgb(255, 255, 255)", "rgb(255,255,255)", "rgba(0, 0, 0, 0)", "rgba(0,0,0,0)"]
                if !plain.contains(where: { value.hasPrefix($0) }) { return false }
            }
        }
        return true
    }

    /// Line endings unified, trailing spaces dropped, and long blank gaps closed up.
    private static func tidied(_ text: String) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { line in
                var line = line
                while let last = line.last, last == " " || last == "\t" { line.removeLast() }
                return line
            }
        var result: [String] = []
        for line in lines {
            if line.isEmpty, result.last?.isEmpty == true { continue }
            result.append(line)
        }
        return result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Text of a simple HTML email. Links whose text isn't the address keep it in brackets.
    static func plainText(fromHTML html: String) -> String {
        var text = html
        func replace(_ pattern: String, _ template: String) {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return }
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        replace(#"<(head|style|script|title)\b.*?</\1>"#, "")
        replace(#"<!--.*?-->"#, "")
        replace(#"\s*\n\s*"#, " ")
        replace(#"<a\b[^>]*href\s*=\s*["']([^"']+)["'][^>]*>(.*?)</a>"#, "$2 ⟨$1⟩")
        replace(#"<br\s*/?>"#, "\n")
        replace(#"</(p|h[1-6]|blockquote|ul|ol)>"#, "\n\n")
        replace(#"</(div|li|tr)>"#, "\n")
        replace(#"<li\b[^>]*>"#, "• ")
        replace(#"<[^>]+>"#, "")
        text = decodeEntities(text)
        // "https://x ⟨https://x⟩" → "https://x"; "Docs ⟨https://x⟩" → "Docs (https://x)".
        replace(#"(\S+) ⟨\1⟩"#, "$1")
        replace(#"⟨(mailto:)?([^⟩]*)⟩"#, "($2)")
        return text
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'", "&apos;": "'",
                     "&rsquo;": "’", "&lsquo;": "‘", "&rdquo;": "”", "&ldquo;": "“", "&hellip;": "…", "&mdash;": "—", "&ndash;": "–"]
        var result = text
        for (entity, value) in named where entity != "&amp;" {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        if let regex = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);") {
            let ns = result as NSString
            var output = ""
            var last = 0
            for match in regex.matches(in: result, range: NSRange(location: 0, length: ns.length)) {
                output += ns.substring(with: NSRange(location: last, length: match.range.location - last))
                let isHex = match.range(at: 1).length > 0
                let digits = ns.substring(with: match.range(at: 2))
                if let value = UInt32(digits, radix: isHex ? 16 : 10), let scalar = Unicode.Scalar(value) {
                    output += String(Character(scalar))
                } else {
                    output += ns.substring(with: match.range)
                }
                last = match.range.location + match.range.length
            }
            result = output + ns.substring(from: last)
        }
        // Last, so "&amp;lt;" becomes "&lt;" and not "<".
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    private static func children(of body: Data, boundary: String) -> [Data] {
        let marker = Data("--\(boundary)".utf8)
        var parts: [Data] = []
        var searchStart = body.startIndex
        var currentStart: Data.Index?
        while let range = body.range(of: marker, in: searchStart..<body.endIndex) {
            // A boundary must start a line.
            let atLineStart = range.lowerBound == body.startIndex || body[body.index(before: range.lowerBound)] == 10
            if atLineStart {
                if let start = currentStart {
                    var end = range.lowerBound
                    if end > start, body[body.index(before: end)] == 10 { end = body.index(before: end) }
                    if end > start, body[body.index(before: end)] == 13 { end = body.index(before: end) }
                    parts.append(body.subdata(in: start..<end))
                }
                let after = range.upperBound
                if body[after..<min(after + 2, body.endIndex)] == Data("--".utf8) { break }
                // Skip to the end of the boundary line.
                if let newline = body[after...].firstIndex(of: 10) {
                    currentStart = body.index(after: newline)
                    searchStart = currentStart!
                } else {
                    break
                }
            } else {
                searchStart = range.upperBound
            }
        }
        return parts
    }

    private static func decoded(_ part: Part) -> Data {
        decodeTransfer(part.body, encoding: part.header("content-transfer-encoding"))
    }

    /// Undoes a Content-Transfer-Encoding (base64 or quoted-printable).
    static func decodeTransfer(_ data: Data, encoding: String?) -> Data {
        switch encoding?.lowercased().trimmingCharacters(in: .whitespaces) {
        case "base64":
            let cleaned = String(decoding: data, as: UTF8.self).filter { !$0.isWhitespace }
            return Data(base64Encoded: padded(cleaned), options: .ignoreUnknownCharacters) ?? data
        case "quoted-printable":
            return decodeQuotedPrintable(data) ?? data
        default:
            return data
        }
    }

    static func decodeQuotedPrintable(_ data: Data) -> Data? {
        var output = Data()
        output.reserveCapacity(data.count)
        let bytes = [UInt8](data)
        var index = 0
        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: byte - 48
            case 65...70: byte - 55
            case 97...102: byte - 87
            default: nil
            }
        }
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "=") {
                if index + 1 < bytes.count, bytes[index + 1] == 10 {
                    index += 2
                    continue
                }
                if index + 2 < bytes.count, bytes[index + 1] == 13, bytes[index + 2] == 10 {
                    index += 3
                    continue
                }
                if index + 2 < bytes.count, let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2]) {
                    output.append(high << 4 | low)
                    index += 3
                    continue
                }
            }
            output.append(byte)
            index += 1
        }
        return output
    }

    static func string(from data: Data, charset: String?) -> String? {
        if let charset {
            let cf = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
            if cf != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252)
    }

    private static func padded(_ base64: String) -> String {
        var text = base64
        while text.count % 4 != 0 { text += "=" }
        return text
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// `*text*` in bold, the way Gmail marks bold in plain text. The stars must hug the words,
    /// so bullets ("* item") and arithmetic ("2 * 3") stay as they are.
    private static func emphasized(_ escaped: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?<![\w*])\*(?=\S)([^*\n]*?\S)\*(?![\w*])"#) else { return escaped }
        let ns = escaped as NSString
        return regex.stringByReplacingMatches(
            in: escaped, range: NSRange(location: 0, length: ns.length),
            withTemplate: "<b>$1</b>"
        )
    }

    /// Makes bare http(s) links in escaped plain text clickable.
    private static func linkified(_ escaped: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"https?://[^\s<>"()]*[^\s<>"().,;:!?']"#) else { return escaped }
        let ns = escaped as NSString
        return regex.stringByReplacingMatches(
            in: escaped, range: NSRange(location: 0, length: ns.length),
            withTemplate: "<a href=\"$0\">$0</a>"
        )
    }
}
