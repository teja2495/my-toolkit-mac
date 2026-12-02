import Foundation

/// Reads the signed-in GitHub CLI (`gh`) account, so Toolkit never stores a token of its own.
/// The token is kept in memory only and is sent only to api.github.com.
enum GitHubCLI {
    enum Failure: LocalizedError {
        case notInstalled
        case notSignedIn

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                return "GitHub CLI isn't installed. Install it with `brew install gh`, then run `gh auth login`."
            case .notSignedIn:
                return "GitHub CLI isn't signed in. Run `gh auth login` in Terminal, then refresh."
            }
        }
    }

    nonisolated private static let candidatePaths = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh",
        "/usr/bin/gh",
    ]

    /// Runs `gh auth token` off the main thread.
    static func token() async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            guard let path = executablePath() else { throw Failure.notInstalled }
            guard
                let output = run(path, arguments: ["auth", "token", "--hostname", "github.com"]),
                !output.isEmpty
            else {
                throw Failure.notSignedIn
            }
            return output
        }.value
    }

    nonisolated private static func executablePath() -> String? {
        let fileManager = FileManager.default
        if let path = candidatePaths.first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return path
        }
        // Apps launched from Finder don't get the shell's PATH, so ask a login shell.
        guard let path = run("/bin/zsh", arguments: ["-lc", "command -v gh"]),
              fileManager.isExecutableFile(atPath: path) else {
            return nil
        }
        return path
    }

    nonisolated private static func run(_ path: String, arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
