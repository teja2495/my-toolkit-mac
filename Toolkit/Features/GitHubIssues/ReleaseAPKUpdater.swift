import Foundation

/// "Upload new APK" on a release: builds Quick Search's latest `main` and signs the APK with the
/// release key, named like `quick-search-v5.5-112.apk`. Same steps as the `github-release` skill's
/// update of an existing release.
///
/// With "Publish a new release" (the default) it raises the version code by 1, pushed to main once
/// the signed APK is ready, publishes a new release tagged `v<versionName>-<versionCode>` with the
/// same title and the APK, then deletes the old release and its tag. Otherwise it replaces the APK
/// in the same release and leaves the version code alone. Either way the notes are main's
/// `RELEASE_NOTES.md` (the old body if that file is empty). At the end it optionally closes the
/// open `pending-release` issues, since the release now ships their fixes.
///
/// The build runs in a separate git worktree of origin/main (see `ReleaseBuildFolder`), so your
/// quick-search checkout (and any uncommitted work in it) is left alone. The full log goes to
/// ~/Library/Logs/Toolkit/release-apk-update.log.
enum ReleaseAPKUpdater {
    struct Options: Equatable {
        var closePendingIssues = true
        var publishNewRelease = true
    }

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
        /// On success: the release the APK is in, which is a new one with "Publish a new release".
        var releaseID: Int?
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Toolkit/release-apk-update.log")

    enum ScriptOutcome {
        /// The text after the script's DONE.
        case done(String)
        case stopped
        case failed(String)
    }

    /// Runs the script for `tag` (e.g. "v5.5-112"), reporting each step on the main actor.
    /// Cancelling the calling task stops the run (see `stop(pid:)`).
    @MainActor
    static func run(tag: String, options: Options, report: @escaping @MainActor (Progress) -> Void) async {
        let outcome = await runScript(
            script,
            arguments: ["release-apk-update", tag, options.closePendingIssues ? "1" : "0", options.publishNewRelease ? "1" : "0"],
            logURL: logURL,
            finalStep: options.publishNewRelease ? "Pushing version code" : "Uploading APK",
            report: report
        )
        switch outcome {
        case .stopped:
            report(.init(status: "Nothing was uploaded.", isRunning: false, stopped: true))
        case .done(let done):
            let parts = done.split(separator: " ")
            let commit = parts.first.map(String.init) ?? done
            let closed = parts.count > 1 ? Int(parts[1]) ?? 0 : 0
            let issues = !options.closePendingIssues ? "pending-release issues left open"
                : closed == 0 ? "no pending-release issues to close"
                : "closed \(closed) pending-release issue\(closed == 1 ? "" : "s")"
            let assetID = parts.count > 2 ? Int(parts[2]).flatMap { $0 == 0 ? nil : $0 } : nil
            let notesUpdated = parts.count > 3 && parts[3] == "1"
            let notes = notesUpdated ? "release notes updated from main" : "release notes unchanged"
            let releaseID = parts.count > 6 ? Int(parts[6]).flatMap { $0 == 0 ? nil : $0 } : nil
            let status: String
            if options.publishNewRelease, parts.count > 7 {
                let pull = parts[5] == "1" ? "" : " (pull it into your local main)"
                status = "Published \(parts[7]) with a build of main @ \(commit) and deleted \(tag); "
                    + "version code \(parts[4]) pushed to main\(pull); \(notes); \(issues)."
            } else {
                status = "APK replaced with a build of main @ \(commit); version code unchanged; \(notes); \(issues)."
            }
            report(.init(
                status: status,
                isRunning: false,
                commit: commit,
                assetID: assetID,
                notesUpdated: notesUpdated,
                releaseID: releaseID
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
    /// script doesn't wait for it, then the script, whose EXIT trap cleans up.
    /// Once the upload has started the stop is ignored (see `UPLOADING` in the script).
    nonisolated private static func stop(pid: Int32) {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-TERM", "-P", String(pid)]
        try? pkill.run()
        pkill.waitUntilExit()
        kill(pid, SIGTERM)
    }

    /// `$1` is the release tag. `$2`: close the pending-release issues. `$3`: raise the version code and
    /// publish a new release in place of `$1` (else replace the APK in `$1`). Lines starting with STEP / ERROR / DONE drive the UI.
    private static let script = ReleaseBuildFolder.functions + #"""
    set -euo pipefail
    TAG="$1"
    CLOSE_ISSUES="$2"
    NEW_RELEASE="$3"
    GRADLE_FILE="app/build.gradle.kts"
    REPO="teja2495/quick-search"
    SRC="$HOME/Projects/quick-search"
    RELEASE_DIGEST="2149d96b24b9f51467893c9bbc859d6c1833607e0a326e431af8e023ae075b8a"
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
    if [ -z "${JAVA_HOME:-}" ]; then
      JAVA_HOME="$(/usr/libexec/java_home 2>/dev/null || true)"
      [ -n "$JAVA_HOME" ] || JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
      export JAVA_HOME
    fi

    fail() { echo "ERROR $1"; exit 1; }
    version_code() { sed -nE 's/^ *versionCode *= *([0-9]+).*/\1/p' "$1/$GRADLE_FILE" | head -1; }
    set_version_code() { sed -i '' -E "s/^( *versionCode *= *)[0-9]+/\1$2/" "$1/$GRADLE_FILE"; }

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
      git -C "$SRC" worktree remove --force "$WORK/main" >/dev/null 2>&1 || true
      rm -rf "$WORK"
    }
    trap cleanup EXIT
    UPLOADING=0
    # Stop: exit (running cleanup) unless the version code push or upload has started, which then runs to the end.
    trap '[ "$UPLOADING" = 1 ] || exit 143' TERM

    echo "STEP Fetching main"
    git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main."
    prepare_build_folder origin/main
    BUILT_FROM="$(git -C "$BUILD" rev-parse HEAD)"
    COMMIT="$(git -C "$BUILD" rev-parse --short HEAD)"
    # GitHub releases are the `github` flavor; commits before it was split out only have `standard`.
    if grep -q 'create("github")' "$BUILD/$GRADLE_FILE"; then
      GRADLE_TASK=assembleGithubRelease
      BUILT_DIR=github/release
      BUILT_NAME="app-github-release.apk"
    else
      GRADLE_TASK=assembleStandardRelease
      BUILT_DIR=standard/release
      BUILT_NAME="app-standard-release.apk"
    fi

    VERSION="$(grep -E 'versionName *= *"' "$BUILD/app/build.gradle.kts" | head -1 | sed -E 's/.*"([^"]+)".*/\1/')"
    # Tags are v<versionName>-<versionCode>; older ones are plain v<versionName>.
    TAG_VERSION="${TAG#v}"
    TAG_VERSION="${TAG_VERSION%%-*}"
    [ "$VERSION" = "$TAG_VERSION" ] || fail "main is at version $VERSION, not $TAG_VERSION, so its build doesn't belong in $TAG."

    MAIN_CODE="$(version_code "$BUILD")"
    [ -n "$MAIN_CODE" ] || fail "Couldn't read the version code from $GRADLE_FILE."
    CODE="$MAIN_CODE"
    NEW_TAG=""
    if [ "$NEW_RELEASE" = 1 ]; then
      CODE=$((MAIN_CODE + 1))
      NEW_TAG="v$VERSION-$CODE"
      [ -z "$(git -C "$SRC" ls-remote --tags origin "refs/tags/$NEW_TAG")" ] || fail "The tag $NEW_TAG is already on GitHub."
      set_version_code "$BUILD" "$CODE"
      [ "$(version_code "$BUILD")" = "$CODE" ] || fail "Couldn't update the version code."
    fi
    APK_NAME="quick-search-v$VERSION-$CODE.apk"

    echo "STEP Building APK"
    cd "$BUILD"
    ./gradlew --quiet --console=plain --build-cache "$GRADLE_TASK" || fail "The Gradle build failed."
    BUILT="$BUILD/app/build/outputs/apk/$BUILT_DIR/$BUILT_NAME"
    [ -f "$BUILT" ] || fail "The build didn't produce $BUILT_NAME."
    APK="$WORK/$APK_NAME"
    cp "$BUILT" "$APK" || fail "Couldn't copy the APK to $APK_NAME."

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
    PUSHED=""
    LOCAL_SYNCED=1
    if [ "$NEW_RELEASE" = 1 ]; then
      # Before the upload, so a published APK never has a version code main doesn't know about.
      echo "STEP Pushing version code"
      git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main, so nothing was pushed or uploaded."
      git -C "$SRC" worktree add --quiet --detach "$WORK/main" origin/main || fail "Couldn't check out the latest main."
      [ "$(version_code "$WORK/main")" = "$MAIN_CODE" ] || fail "main's version code changed during the build. Upload the APK again."
      PARENT="$(git -C "$WORK/main" rev-parse HEAD)"
      set_version_code "$WORK/main" "$CODE"
      git -C "$WORK/main" commit --quiet -m "Bump version code to $CODE" -- "$GRADLE_FILE" || fail "Couldn't commit the version code."
      git -C "$WORK/main" push --quiet origin HEAD:main || fail "Couldn't push the version code to main, so the APK wasn't uploaded."
      PUSHED=" Version code $CODE is already on main; $TAG is unchanged."
      TARGET="$(git -C "$WORK/main" rev-parse HEAD)"
      # The pushed commit is what was built, unless main got other commits during the build.
      [ "$PARENT" != "$BUILT_FROM" ] || COMMIT="$(git -C "$WORK/main" rev-parse --short HEAD)"
      # Bring the local main along; left alone if local changes are in the way.
      if [ "$(git -C "$SRC" rev-parse --abbrev-ref HEAD)" = main ]; then
        git -C "$SRC" merge --quiet --ff-only origin/main || LOCAL_SYNCED=0
      else
        git -C "$SRC" fetch --quiet origin main:main || LOCAL_SYNCED=0
      fi
    fi

    # The APK ships main's RELEASE_NOTES.md, so the release body should match it.
    INFO="$(gh release view "$TAG" --repo "$REPO" --json name,body)" || fail "Couldn't read $TAG on GitHub.$PUSHED"
    BODY="$(printf '%s' "$INFO" | jq -r '.body // ""')"
    NOTES="$BUILD/app/src/main/assets/RELEASE_NOTES.md"
    if [ ! -s "$NOTES" ]; then
      NOTES="$WORK/old-notes.md"
      printf '%s\n' "$BODY" > "$NOTES"
    fi
    NOTES_UPDATED=0
    [ "$(tr -d '[:space:]' < "$NOTES")" = "$(printf '%s' "$BODY" | tr -d '[:space:]')" ] || NOTES_UPDATED=1

    if [ "$NEW_RELEASE" = 1 ]; then
      TITLE="$(printf '%s' "$INFO" | jq -r '.name // ""')"
      [ -n "$TITLE" ] || TITLE="$NEW_TAG"
      # The new release goes up before the old one is deleted, so there's always a latest release.
      echo "STEP Publishing $NEW_TAG"
      gh release create "$NEW_TAG" "$APK" --repo "$REPO" --title "$TITLE" --notes-file "$NOTES" \
        --target "$TARGET" --latest >/dev/null || fail "Publishing $NEW_TAG failed.$PUSHED"
      RELEASE_TAG="$NEW_TAG"
    else
      echo "STEP Uploading APK"
      gh release upload "$TAG" "$APK" --repo "$REPO" --clobber || fail "Uploading to GitHub failed."
      RELEASE_TAG="$TAG"
    fi

    echo "STEP Verifying upload"
    mkdir -p "$WORK/check"
    gh release download "$RELEASE_TAG" --repo "$REPO" -p "$APK_NAME" -D "$WORK/check" || fail "Couldn't download the uploaded APK to check it."
    UPLOADED="$("$BT/apksigner" verify --print-certs "$WORK/check/$APK_NAME" | grep 'certificate SHA-256 digest' | head -1 | awk '{print $NF}')"
    [ "$UPLOADED" = "$RELEASE_DIGEST" ] || fail "The uploaded APK isn't release-signed. Check $RELEASE_TAG on GitHub."

    if [ "$NEW_RELEASE" = 1 ]; then
      echo "STEP Deleting $TAG"
      gh release delete "$TAG" --repo "$REPO" --cleanup-tag --yes \
        || fail "$NEW_TAG was published, but deleting the old release $TAG failed."
      # --cleanup-tag can leave the tag behind on some gh versions.
      if [ -n "$(git -C "$SRC" ls-remote --tags origin "refs/tags/$TAG")" ]; then
        git -C "$SRC" push --quiet origin ":refs/tags/$TAG" || fail "$NEW_TAG was published, but deleting the tag $TAG failed."
      fi
      git -C "$SRC" tag -d "$TAG" >/dev/null 2>&1 || true
    else
      # --clobber only replaces a same-named file, so remove APKs uploaded under other names.
      ASSETS="$(gh release view "$TAG" --repo "$REPO" --json assets --jq '.assets[].name')" \
        || fail "The APK was uploaded, but listing the release's files failed."
      for OLD in $ASSETS; do
        case "$OLD" in
          "$APK_NAME") ;;
          app-github-release.apk|app-standard-release.apk|quick-search-*.apk)
            gh release delete-asset "$TAG" "$OLD" --repo "$REPO" --yes \
              || fail "The APK was uploaded, but removing the old $OLD failed." ;;
        esac
      done
      if [ "$NOTES_UPDATED" = 1 ]; then
        echo "STEP Updating release notes"
        gh release edit "$TAG" --repo "$REPO" --notes-file "$NOTES" >/dev/null \
          || fail "The APK was uploaded, but updating the release notes failed."
      fi
    fi

    CLOSED=0
    if [ "$CLOSE_ISSUES" = 1 ]; then
      echo "STEP Closing issues"
      ISSUES="$(gh issue list --repo "$REPO" --label pending-release --state open --limit 200 --json number --jq '.[].number')" \
        || fail "The APK was uploaded, but listing the pending-release issues failed."
      for N in $ISSUES; do
        gh issue close "$N" --repo "$REPO" --reason completed >/dev/null || fail "The APK was uploaded, but closing issue #$N failed."
        CLOSED=$((CLOSED + 1))
      done
    fi

    RELEASE="$(gh api "repos/$REPO/releases/tags/$RELEASE_TAG" 2>/dev/null || true)"
    ASSET_ID="$(printf '%s' "$RELEASE" | jq -r ".assets[]? | select(.name == \"$APK_NAME\") | .id" 2>/dev/null || true)"
    RELEASE_ID="$(printf '%s' "$RELEASE" | jq -r '.id // 0' 2>/dev/null || true)"

    echo "DONE $COMMIT $CLOSED ${ASSET_ID:-0} $NOTES_UPDATED $CODE $LOCAL_SYNCED ${RELEASE_ID:-0} ${NEW_TAG:-$TAG}"
    """#
}
