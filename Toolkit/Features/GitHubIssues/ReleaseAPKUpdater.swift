import Foundation

/// "Upload new APK" on a release: builds Quick Search's latest `main`, signs the APK with
/// the release key, and replaces the release's APK, named like `quick-search-v5.4.apk`. Same steps as the
/// `github-release` skill's update of an existing release, without touching version or tags. If
/// main's `RELEASE_NOTES.md` differs from the release body, the body is replaced with it. At the
/// end it closes the open `pending-release` issues, since the release now ships their fixes.
///
/// The build runs in a temporary git worktree of origin/main, so your quick-search checkout
/// (and any uncommitted work in it) is left alone. The full log goes to
/// ~/Library/Logs/Toolkit/release-apk-update.log.
enum ReleaseAPKUpdater {
    /// The release page's jobs, to tell their messages apart.
    enum Job: String {
        case apk, aab, fdroid
    }

    struct Progress: Equatable {
        var status: String
        var isRunning: Bool
        var error: String?
        /// Stop is offered until the upload starts; stopping later could leave the release without its APK.
        var canStop = true
        /// The run was stopped with Stop.
        var stopped = false
        /// On success: the commit the APK was built from, and the uploaded asset's ID.
        var commit: String?
        var assetID: Int?
        /// On success: the release body was replaced with main's RELEASE_NOTES.md.
        var notesUpdated = false
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Toolkit/release-apk-update.log")

    enum ScriptOutcome {
        /// The text after the script's DONE.
        case done(String)
        case stopped
        case failed(String)
    }

    /// Runs the script for `tag` (e.g. "v5.2"), reporting each step on the main actor.
    /// Cancelling the calling task stops the run (see `stop(pid:)`).
    @MainActor
    static func run(tag: String, report: @escaping @MainActor (Progress) -> Void) async {
        let outcome = await runScript(
            script,
            arguments: ["release-apk-update", tag],
            logURL: logURL,
            finalStep: "Uploading APK",
            report: report
        )
        switch outcome {
        case .stopped:
            report(.init(status: "Nothing was uploaded.", isRunning: false, stopped: true))
        case .done(let done):
            let parts = done.split(separator: " ")
            let commit = parts.first.map(String.init) ?? done
            let closed = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            let issues = closed == 0 ? "no pending-release issues to close"
                : "closed \(closed) pending-release issue\(closed == 1 ? "" : "s")"
            let assetID = parts.count > 2 ? Int(parts[2]).flatMap { $0 == 0 ? nil : $0 } : nil
            let notesUpdated = parts.count > 3 && parts[3] == "1"
            let notes = notesUpdated ? "release notes updated from main" : "release notes unchanged"
            report(.init(
                status: "APK replaced with a build of main @ \(commit); \(notes); \(issues).",
                isRunning: false,
                commit: commit,
                assetID: assetID,
                notesUpdated: notesUpdated
            ))
        case .failed(let message):
            report(.init(status: "", isRunning: false, error: message))
        }
    }

    /// Runs a bash script whose STEP / ERROR / DONE lines drive the UI; everything goes to `logURL`.
    /// `arguments` start with the script's name. Stop isn't offered from `finalStep` on.
    @MainActor
    static func runScript(
        _ script: String,
        arguments: [String],
        logURL: URL,
        finalStep: String,
        report: @escaping @MainActor (Progress) -> Void
    ) async -> ScriptOutcome {
        try? FileManager.default.createDirectory(
            at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        var lastLines: [String] = []
        var pending = ""
        var failure: String?
        var done: String?

        let lines = AsyncStream<String> { continuation in
            output.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    continuation.finish()
                    handle.readabilityHandler = nil
                    return
                }
                log?.write(data)
                continuation.yield(String(decoding: data, as: UTF8.self))
            }
        }

        do {
            try process.run()
        } catch {
            return .failed("Couldn't start the build: \(error.localizedDescription)")
        }

        let pid = process.processIdentifier
        var canStop = true
        await withTaskCancellationHandler {
            for await chunk in lines {
                pending += chunk
                while let newline = pending.firstIndex(of: "\n") {
                    let line = String(pending[..<newline])
                    pending = String(pending[pending.index(after: newline)...])
                    if line.hasPrefix("STEP ") {
                        let step = String(line.dropFirst(5))
                        if step == finalStep { canStop = false }
                        report(.init(status: step, isRunning: true, canStop: canStop && !Task.isCancelled))
                    } else if line.hasPrefix("ERROR ") {
                        failure = String(line.dropFirst(6))
                    } else if line.hasPrefix("DONE ") {
                        done = String(line.dropFirst(5))
                    } else if !line.trimmingCharacters(in: .whitespaces).isEmpty {
                        lastLines = Array((lastLines + [line]).suffix(4))
                    }
                }
            }
        } onCancel: {
            stop(pid: pid)
        }
        process.waitUntilExit()
        try? log?.close()

        if Task.isCancelled && done == nil { return .stopped }
        if process.terminationStatus == 0, let done { return .done(done) }
        let detail = failure ?? (lastLines.isEmpty ? "The build failed." : lastLines.joined(separator: " "))
        return .failed("\(detail) Full log: ~/Library/Logs/Toolkit/\(logURL.lastPathComponent)")
    }

    /// Stops the script: its running command (git, Gradle's client, apksigner) first, so the
    /// script doesn't wait for it, then the script, whose EXIT trap removes the worktree.
    /// Once the upload has started the stop is ignored (see `UPLOADING` in the script).
    nonisolated private static func stop(pid: Int32) {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()
        kill(pid, SIGTERM)
    }

    /// `$1` is the release tag. Lines starting with STEP / ERROR / DONE drive the UI.
    private static let script = #"""
    set -euo pipefail
    TAG="$1"
    REPO="teja2495/quick-search"
    SRC="$HOME/Projects/quick-search"
    BUILT_NAME="app-standard-release.apk"
    APK_NAME="quick-search-$TAG.apk"
    RELEASE_DIGEST="2149d96b24b9f51467893c9bbc859d6c1833607e0a326e431af8e023ae075b8a"
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
    if [ -z "${JAVA_HOME:-}" ]; then
      JAVA_HOME="$(/usr/libexec/java_home 2>/dev/null || true)"
      [ -n "$JAVA_HOME" ] || JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
      export JAVA_HOME
    fi

    fail() { echo "ERROR $1"; exit 1; }

    [ -d "$SRC/.git" ] || fail "Quick Search isn't checked out at $SRC."
    KEYSTORE="$SRC/app/my-upload-key.keystore"
    [ -f "$KEYSTORE" ] || fail "The release keystore is missing ($KEYSTORE)."
    PROPS="$HOME/.gradle/gradle.properties"
    QS_KS_PASS="$(grep '^MYAPP_UPLOAD_STORE_PASSWORD=' "$PROPS" 2>/dev/null | cut -d= -f2- || true)"
    QS_KEY_PASS="$(grep '^MYAPP_UPLOAD_KEY_PASSWORD=' "$PROPS" 2>/dev/null | cut -d= -f2- || true)"
    [ -n "$QS_KS_PASS" ] && [ -n "$QS_KEY_PASS" ] || fail "The release key passwords aren't in ~/.gradle/gradle.properties."
    export QS_KS_PASS QS_KEY_PASS
    BT="$(ls -d "$HOME/Library/Android/sdk/build-tools/"* 2>/dev/null | sort -V | tail -1)"
    [ -x "$BT/apksigner" ] || fail "apksigner wasn't found in the Android SDK build-tools."
    command -v gh >/dev/null || fail "GitHub CLI (gh) isn't installed."

    WORK="$(mktemp -d "${TMPDIR:-/tmp}/qs-release-apk.XXXXXX")"
    cleanup() {
      git -C "$SRC" worktree remove --force "$WORK/src" >/dev/null 2>&1 || true
      rm -rf "$WORK"
    }
    trap cleanup EXIT
    UPLOADING=0
    # Stop: exit (running cleanup) unless the upload has started, which then runs to the end.
    trap '[ "$UPLOADING" = 1 ] || exit 143' TERM

    echo "STEP Fetching main"
    git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main."
    git -C "$SRC" worktree add --quiet --detach "$WORK/src" origin/main || fail "Couldn't check out origin/main."
    COMMIT="$(git -C "$WORK/src" rev-parse --short HEAD)"

    VERSION="$(grep -E 'versionName *= *"' "$WORK/src/app/build.gradle.kts" | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
    [ "v$VERSION" = "$TAG" ] || fail "main is at version $VERSION, not ${TAG#v}, so its build doesn't belong in $TAG."
    cp "$SRC/local.properties" "$WORK/src/local.properties" 2>/dev/null || true

    echo "STEP Building APK"
    cd "$WORK/src"
    ./gradlew --quiet --console=plain assembleStandardRelease || fail "The Gradle build failed."
    BUILT="$WORK/src/app/build/outputs/apk/standard/release/$BUILT_NAME"
    [ -f "$BUILT" ] || fail "The build didn't produce $BUILT_NAME."
    APK="$WORK/$APK_NAME"
    mv "$BUILT" "$APK" || fail "Couldn't rename the APK to $APK_NAME."

    # Gradle's release build is signed with the debug key; re-sign with the release key.
    echo "STEP Signing APK"
    "$BT/apksigner" sign --ks "$KEYSTORE" --ks-key-alias my-key-alias \
      --ks-pass env:QS_KS_PASS --key-pass env:QS_KEY_PASS \
      --v1-signing-enabled false --v2-signing-enabled true --v3-signing-enabled false "$APK" \
      || fail "Signing failed."
    rm -f "$APK.idsig"
    DIGEST="$("$BT/apksigner" verify --print-certs "$APK" | grep 'certificate SHA-256 digest' | head -1 | awk '{print $NF}')"
    [ "$DIGEST" = "$RELEASE_DIGEST" ] || fail "The APK isn't signed with the release key, so it wasn't uploaded."

    UPLOADING=1
    echo "STEP Uploading APK"
    gh release upload "$TAG" "$APK" --repo "$REPO" --clobber || fail "Uploading to GitHub failed."

    echo "STEP Verifying upload"
    mkdir -p "$WORK/check"
    gh release download "$TAG" --repo "$REPO" -p "$APK_NAME" -D "$WORK/check" || fail "Couldn't download the uploaded APK to check it."
    UPLOADED="$("$BT/apksigner" verify --print-certs "$WORK/check/$APK_NAME" | grep 'certificate SHA-256 digest' | head -1 | awk '{print $NF}')"
    [ "$UPLOADED" = "$RELEASE_DIGEST" ] || fail "The uploaded APK isn't release-signed. Check $TAG on GitHub."

    # --clobber only replaces a same-named file, so remove an APK uploaded under Gradle's name.
    ASSETS="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[].name')" \
      || fail "The APK was uploaded, but listing the release's files failed."
    if printf '%s\n' "$ASSETS" | grep -qxF "$BUILT_NAME"; then
      gh release delete-asset "$TAG" "$BUILT_NAME" --repo "$REPO" --yes \
        || fail "The APK was uploaded, but removing the old $BUILT_NAME failed."
    fi

    # The APK ships main's RELEASE_NOTES.md, so the release body should match it.
    echo "STEP Checking release notes"
    NOTES="$WORK/src/app/src/main/assets/RELEASE_NOTES.md"
    NOTES_UPDATED=0
    if [ -s "$NOTES" ]; then
      BODY="$(gh release view "$TAG" --repo "$REPO" --json body --jq '.body')" \
        || fail "The APK was uploaded, but reading the release notes on GitHub failed."
      if [ "$(tr -d '[:space:]' < "$NOTES")" != "$(printf '%s' "$BODY" | tr -d '[:space:]')" ]; then
        echo "STEP Updating release notes"
        gh release edit "$TAG" --repo "$REPO" --notes-file "$NOTES" >/dev/null \
          || fail "The APK was uploaded, but updating the release notes failed."
        NOTES_UPDATED=1
      fi
    fi

    echo "STEP Closing issues"
    ISSUES="$(gh issue list --repo "$REPO" --label pending-release --state open --limit 200 --json number --jq '.[].number')" \
      || fail "The APK was uploaded, but listing the pending-release issues failed."
    CLOSED=0
    for N in $ISSUES; do
      gh issue close "$N" --repo "$REPO" --reason completed >/dev/null || fail "The APK was uploaded, but closing issue #$N failed."
      CLOSED=$((CLOSED + 1))
    done

    ASSET_ID="$(gh api "repos/$REPO/releases/tags/$TAG" --jq ".assets[] | select(.name == \"$APK_NAME\") | .id" 2>/dev/null || true)"

    echo "DONE $COMMIT $CLOSED ${ASSET_ID:-0} $NOTES_UPDATED"
    """#
}
