import Foundation

/// An attachment, listed from the message's structure and downloaded only when opened.
nonisolated struct GmailAttachment: Hashable, Sendable, Codable {
    /// The message's UID in All Mail.
    let uid: UInt32
    /// The IMAP part number, like "2" or "1.3".
    let section: String
    let name: String
    let mimeType: String
    let encoding: String
    /// Encoded size from the server (base64 is about a third larger than the file).
    let encodedSize: Int

    var approximateSize: Int {
        encoding == "base64" ? encodedSize * 3 / 4 : encodedSize
    }
}

/// One leaf of a message's BODYSTRUCTURE: enough to fetch just that part.
nonisolated struct GmailMIMEPart: Sendable {
    var section: String
    var type: String
    var subtype: String
    var parameters: [String: String]
    var contentID: String?
    var encoding: String
    var size: Int
    var disposition: String?
    var dispositionParameters: [String: String]

    var mimeType: String { "\(type)/\(subtype)" }
    var charset: String? { parameters["charset"] }
    var filename: String? { dispositionParameters["filename"] ?? parameters["name"] }
}

/// Reads IMAP's BODYSTRUCTURE (RFC 3501 §7.4.2) into a flat list of leaf parts.
nonisolated enum GmailBodyStructure {
    static func parts(_ value: IMAPValue) -> [GmailMIMEPart]? {
        guard let list = value.list, !list.isEmpty else { return nil }
        var result: [GmailMIMEPart] = []
        // A single-part message's body is part "1".
        walk(list, section: isMultipart(list) ? "" : "1", into: &result, depth: 0)
        return result.isEmpty ? nil : result
    }

    private static func isMultipart(_ list: [IMAPValue]) -> Bool {
        list.first?.list != nil
    }

    private static func walk(_ list: [IMAPValue], section: String, into result: inout [GmailMIMEPart], depth: Int) {
        guard depth < 12 else { return }
        if isMultipart(list) {
            var index = 0
            for item in list {
                guard let child = item.list else { break }
                index += 1
                let childSection = section.isEmpty ? "\(index)" : "\(section).\(index)"
                walk(child, section: childSection, into: &result, depth: depth + 1)
            }
            return
        }
        guard list.count >= 7 else { return }
        let type = (list[0].text ?? "").lowercased()
        let subtype = (list[1].text ?? "").lowercased()
        let encoding = (list[5].text ?? "7bit").lowercased()
        let size = list[6].text.flatMap(Int.init) ?? 0

        if type == "message", subtype == "rfc822", list.count > 8, let nested = list[8].list {
            // An attached email: its parts are numbered under this one.
            walk(nested, section: isMultipart(nested) ? section : "\(section).1", into: &result, depth: depth + 1)
            return
        }

        // Extension data after the fixed fields: text has a line count, the rest don't.
        let dispositionIndex = type == "text" ? 9 : 8
        var disposition: String?
        var dispositionParameters: [String: String] = [:]
        if list.count > dispositionIndex, let field = list[dispositionIndex].list {
            disposition = field.first?.text?.lowercased()
            if field.count > 1 { dispositionParameters = parameters(field[1]) }
        }
        result.append(GmailMIMEPart(
            section: section,
            type: type,
            subtype: subtype,
            parameters: parameters(list[2]),
            contentID: list[3].text?.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")),
            encoding: encoding,
            size: size,
            disposition: disposition,
            dispositionParameters: dispositionParameters
        ))
    }

    /// ("charset" "utf-8" "name" "x.pdf") → ["charset": "utf-8", "name": "x.pdf"]. RFC 2231
    /// names (`filename*`, `filename*0*`) are joined and decoded.
    private static func parameters(_ value: IMAPValue) -> [String: String] {
        guard let items = value.list else { return [:] }
        var plain: [String: String] = [:]
        var pieces: [String: [(Int, String, Bool)]] = [:]
        var index = 0
        while index + 1 < items.count {
            defer { index += 2 }
            guard let rawKey = items[index].text?.lowercased(), let rawValue = items[index + 1].text else { continue }
            let segments = rawKey.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
            if segments.count == 1 {
                plain[rawKey] = GmailMIME.decodeWords(rawValue)
            } else {
                let order = segments.count > 1 ? Int(segments[1]) ?? 0 : 0
                let isEncoded = rawKey.hasSuffix("*")
                pieces[segments[0], default: []].append((order, rawValue, isEncoded))
            }
        }
        for (key, parts) in pieces where plain[key] == nil {
            var joined = ""
            for (position, part) in parts.sorted(by: { $0.0 < $1.0 }).enumerated() {
                var text = part.1
                // The first encoded piece starts "charset'language'".
                if part.2, position == 0 {
                    let fields = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                    if fields.count == 3 { text = String(fields[2]) }
                }
                joined += part.2 ? (text.removingPercentEncoding ?? text) : text
            }
            plain[key] = joined
        }
        return plain
    }
}
