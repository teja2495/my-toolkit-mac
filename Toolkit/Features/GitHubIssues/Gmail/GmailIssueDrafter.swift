import Foundation

/// Turns an email thread into a GitHub issue draft (title, description and kind) with the
/// Codex CLI, the same agent Writing Fix uses.
nonisolated struct GmailIssueDrafter {
    struct Draft: Decodable {
        var title: String
        var description: String
        /// "feature", "bug" or "enhancement": also the issue's label.
        var type: String
    }

    enum DraftError: LocalizedError {
        case codexNotFound
        case codexFailed(String)
        case unreadable

        var errorDescription: String? {
            switch self {
            case .codexNotFound:
                return "Codex CLI wasn't found. Install it and sign in: npm install -g @openai/codex"
            case .codexFailed(let message):
                return "Codex failed: \(message)"
            case .unreadable:
                return "Codex didn't return an issue draft. Try again."
            }
        }
    }

    static let kinds = ["feature", "bug", "enhancement"]

    func draft(from thread: GmailThread, myAddress: String, instructions: String = "") async throws -> Draft {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("gmail-issue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let schemaURL = folder.appendingPathComponent("schema.json")
        let outputURL = folder.appendingPathComponent("draft.json")
        try Data(Self.schema.utf8).write(to: schemaURL)

        try await run(log: folder.appendingPathComponent("codex.log"), [
            "exec",
            "--model", "gpt-5.6-luna",
            "--sandbox", "read-only",
            "--skip-git-repo-check",
            "--ephemeral",
            "--output-schema", schemaURL.path,
            "--output-last-message", outputURL.path,
            Self.prompt(for: thread, myAddress: myAddress, instructions: instructions),
        ])

        guard let data = try? Data(contentsOf: outputURL),
              var draft = try? JSONDecoder().decode(Draft.self, from: Self.jsonObject(in: data))
        else { throw DraftError.unreadable }
        draft.title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.description = draft.description.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.type = draft.type.lowercased()
        guard !draft.title.isEmpty, Self.kinds.contains(draft.type) else { throw DraftError.unreadable }
        return draft
    }

    // MARK: Prompt

    private static let schema = """
    {
      "type": "object",
      "properties": {
        "title": { "type": "string" },
        "description": { "type": "string" },
        "type": { "type": "string", "enum": ["feature", "bug", "enhancement"] }
      },
      "required": ["title", "description", "type"],
      "additionalProperties": false
    }
    """

    private static func prompt(for thread: GmailThread, myAddress: String, instructions: String) -> String {
        let me = myAddress.lowercased()
        let messages = thread.messages.filter { !$0.isReaction }.map { message in
            let who = message.from.email.lowercased() == me ? "App developer (me)" : "User"
            let date = message.date.formatted(date: .long, time: .omitted)
            let attachments = message.attachments.isEmpty
                ? ""
                : "\nAttachments: " + message.attachments.map(\.name).joined(separator: ", ")
            return "--- \(who), \(date) ---\n\(text(of: message))\(attachments)"
        }
        // Long threads are cut from the start: the latest messages matter most.
        var conversation = messages.joined(separator: "\n\n")
        if conversation.count > 60_000 { conversation = "…" + conversation.suffix(60_000) }
        let extra = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraSection = extra.isEmpty ? "" : "\nAdditional instructions from the app developer (follow these):\n\(extra)\n"

        return """
        You turn an app user's feedback email thread into one GitHub issue for the app's repository. Reply with JSON only, matching the given schema.

        - type: "bug" for something broken, "feature" for a request for new functionality, "enhancement" for an improvement to something that already exists.
        - title: short and specific, written as the problem or the requested change (for example "Widget doesn't refresh after reboot" or "Add option to hide app labels"). No "[Bug]"-style prefix.
        - description: GitHub Markdown. A clear rewrite of the report in your own words, with steps to reproduce, expected versus actual behavior, and device, OS and app version when the thread gives them. Mention screenshots or attachments the thread has (they aren't included). End with "Reported via email on <Month D, YYYY>." using the first user message's date.
        - Privacy: the repository is public. Never include the reporter's name, email address, phone number or other personal details.
        - If the thread reports several things, describe them all in the one issue and pick the type that fits the main one.
        \(extraSection)

        Email subject: \(thread.subject)

        \(conversation)
        """
    }

    /// The message as plain text: plain-text bodies are kept line for line.
    static func text(of message: GmailMessage) -> String {
        guard message.isPlainText else { return GmailMIME.plainText(fromHTML: message.html) }
        var text = message.html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        return text
    }

    /// The outermost {...} in the output, in case anything surrounds it.
    private static func jsonObject(in data: Data) -> Data {
        guard let text = String(data: data, encoding: .utf8),
              let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end
        else { return data }
        return Data(text[start...end].utf8)
    }

    // MARK: Running Codex

    /// Codex logs a lot to stderr, so it goes to a file (a pipe left unread would fill and stall it).
    private func run(log: URL, _ arguments: [String]) async throws {
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: log)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["codex"] + arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = logHandle
        process.environment = Self.environment()

        // Stopping the task (the Stop button) ends Codex too.
        do {
            try await withTaskCancellationHandler {
                try await wait(for: process, log: log, logHandle: logHandle)
            } onCancel: {
                if process.isRunning { process.terminate() }
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        try Task.checkCancellation()
    }

    private func wait(for process: Process, log: URL, logHandle: FileHandle) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { process in
                try? logHandle.close()
                let error = ((try? String(contentsOf: log, encoding: .utf8)) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                switch process.terminationStatus {
                case 0:
                    continuation.resume()
                case 127:
                    continuation.resume(throwing: DraftError.codexNotFound)
                default:
                    // Codex logs a lot to stderr; the last line is the reason.
                    let reason = error.components(separatedBy: "\n").last(where: { !$0.isEmpty })
                    continuation.resume(throwing: DraftError.codexFailed(reason ?? "exit status \(process.terminationStatus)"))
                }
            }
            do {
                try process.run()
                if Task.isCancelled { process.terminate() }
            } catch {
                try? logHandle.close()
                continuation.resume(throwing: DraftError.codexNotFound)
            }
        }
    }

    /// Apps launched from Finder don't get the shell's PATH, so add where CLIs usually live.
    private static func environment() -> [String: String] {
        let home = NSHomeDirectory()
        let paths = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.npm-global/bin", "\(home)/bin", "/usr/bin", "/bin"]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = (paths + [environment["PATH"] ?? ""]).filter { !$0.isEmpty }.joined(separator: ":")
        return environment
    }
}
