import Foundation

/// Quick Search's current version codes, shown in the "Upload new APK" and "Generate AAB" popups.
struct ReleaseVersionCodes: Equatable {
    /// On GitHub's current main.
    let main: Int
    /// On the commit checked out in ~/Projects/quick-search; nil if it couldn't be read.
    let checkout: Int?

    /// nil if main can't be read. Like `ReleaseFDroidPublisher.loadCandidate`, doesn't move any refs.
    static func load() async -> ReleaseVersionCodes? {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", script]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
            guard process.terminationStatus == 0, let main = lines.first.flatMap({ Int($0) }) else { return nil }
            return ReleaseVersionCodes(main: main, checkout: lines.count > 1 ? Int(lines[1]) : nil)
        }.value
    }

    /// Prints main's version code, then the checkout's.
    nonisolated private static let script = #"""
    set -euo pipefail
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
    cd "$HOME/Projects/quick-search"
    version_code() { git show "$1:app/build.gradle.kts" | sed -nE 's/^ *versionCode *= *([0-9]+).*/\1/p' | sed -n 1p; }
    COMMIT="$(git ls-remote origin refs/heads/main | cut -f1)"
    [ -n "$COMMIT" ]
    git cat-file -e "$COMMIT^{commit}" 2>/dev/null \
      || git fetch --quiet --no-tags --no-write-fetch-head --refmap= origin main
    version_code "$COMMIT"
    version_code HEAD || true
    """#
}
