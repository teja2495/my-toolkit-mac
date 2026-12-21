import Foundation

/// "Publish to F-Droid" on the latest release: the `fdroid-release` skill's steps. Test-builds the
/// F-Droid flavor of Quick Search's latest `main`, commits RELEASE_NOTES.md as that version code's
/// F-Droid changelog, and pushes it with a new `<version>-fdroid` tag. F-Droid finds the tag and
/// builds the app itself later. The version comes from main and is never changed here.
///
/// Like `ReleaseAPKUpdater`, it builds in `ReleaseBuildFolder`. The full log goes to
/// ~/Library/Logs/Toolkit/release-fdroid-publish.log.
enum ReleaseFDroidPublisher {
    /// What publishing the current main would send to F-Droid.
    struct Candidate: Equatable, Identifiable {
        let commit: String
        let version: String
        let versionCode: String
        /// `<version>-fdroid` is already on GitHub. Tags are never reused, so this version is done.
        let isSent: Bool
        let notes: String

        var id: String { commit }
        var tag: String { "\(version)-fdroid" }
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Toolkit/release-fdroid-publish.log")

    /// Reads the version and notes of GitHub's current main; nil if that fails. Doesn't move any
    /// refs in the checkout, so it can't get in the way of a running build.
    static func loadCandidate() async -> Candidate? {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", candidateScript]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let parts = String(decoding: data, as: UTF8.self)
                .split(separator: "\n", maxSplits: 4, omittingEmptySubsequences: false)
                .map(String.init)
            guard parts.count == 5 else { return nil }
            return Candidate(
                commit: parts[0],
                version: parts[1],
                versionCode: parts[2],
                isSent: parts[3] == "1",
                notes: parts[4].trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }.value
    }

    /// Publishes exactly the commit that was confirmed; if main has moved since, it stops.
    /// `notes` replaces RELEASE_NOTES.md as the F-Droid changelog when it differs from it.
    @MainActor
    static func run(
        _ candidate: Candidate,
        notes: String,
        report: @escaping @MainActor (ReleaseAPKUpdater.Progress) -> Void
    ) async {
        let edited = notes == candidate.notes ? "" : notes
        let outcome = await ReleaseAPKUpdater.runScript(
            script,
            arguments: ["release-fdroid-publish", candidate.commit, edited],
            logURL: logURL,
            finalStep: "Publishing tag",
            report: report
        )
        switch outcome {
        case .done(let message):
            report(.init(status: message, isRunning: false))
        case .stopped:
            report(.init(status: "Nothing was sent to F-Droid.", isRunning: false, stopped: true))
        case .failed(let message):
            report(.init(status: "", isRunning: false, error: message))
        }
    }

    /// Prints the commit, version, version code, 1 if its tag exists, then the release notes.
    nonisolated private static let candidateScript = #"""
    set -euo pipefail
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
    cd "$HOME/Projects/quick-search"
    REFS="$(git ls-remote origin refs/heads/main 'refs/tags/*-fdroid')"
    COMMIT="$(awk '$2 == "refs/heads/main" { print $1 }' <<< "$REFS")"
    [ -n "$COMMIT" ]
    git cat-file -e "$COMMIT^{commit}" 2>/dev/null \
      || git fetch --quiet --no-tags --no-write-fetch-head --refmap= origin main
    GRADLE="$(git show "$COMMIT:app/build.gradle.kts")"
    VERSION="$(sed -nE 's/^ *versionName *= *"([^"]+)".*/\1/p' <<< "$GRADLE" | head -1)"
    CODE="$(sed -nE 's/^ *versionCode *= *([0-9]+).*/\1/p' <<< "$GRADLE" | head -1)"
    [ -n "$VERSION" ] && [ -n "$CODE" ]
    SENT="$(awk -v ref="refs/tags/$VERSION-fdroid" '$2 == ref { found = 1 } END { print found + 0 }' <<< "$REFS")"
    printf '%s\n%s\n%s\n%s\n' "$COMMIT" "$VERSION" "$CODE" "$SENT"
    git show "$COMMIT:app/src/main/assets/RELEASE_NOTES.md"
    """#

    /// `$1` is the confirmed commit of main; `$2`, if not empty, is edited changelog text to use
    /// instead of RELEASE_NOTES.md. Lines starting with STEP / ERROR / DONE drive the UI.
    private static let script = ReleaseBuildFolder.functions + #"""
    set -euo pipefail
    COMMIT="$1"
    EDITED_NOTES="${2-}"
    SRC="$HOME/Projects/quick-search"
    METADATA_URL="https://gitlab.com/fdroid/fdroiddata/-/raw/master/metadata/com.tk.quicksearch.yml"
    UPDATE_RULE='UpdateCheckMode: Tags ^([0-9.]+)-fdroid$'
    export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
    if [ -z "${JAVA_HOME:-}" ]; then
      JAVA_HOME="$(/usr/libexec/java_home 2>/dev/null || true)"
      [ -n "$JAVA_HOME" ] || JAVA_HOME="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
      export JAVA_HOME
    fi

    fail() { echo "ERROR $1"; exit 1; }

    [ -e "$SRC/.git" ] || fail "Quick Search isn't checked out at $SRC."

    WORK="$(mktemp -d "${TMPDIR:-/tmp}/qs-release-fdroid.XXXXXX")"
    UNPUSHED_TAG=""
    cleanup() {
      [ -z "$UNPUSHED_TAG" ] || git -C "$SRC" tag -d "$UNPUSHED_TAG" >/dev/null 2>&1 || true
      rm -rf "$WORK"
    }
    trap cleanup EXIT
    PUBLISHING=0
    # Stop: exit (running cleanup) unless the tag is being pushed, which then runs to the end.
    trap '[ "$PUBLISHING" = 1 ] || exit 143' TERM

    echo "STEP Checking F-Droid"
    git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main."
    [ "$(git -C "$SRC" rev-parse origin/main)" = "$COMMIT" ] || fail "main changed since you confirmed. Publish again."
    AHEAD="$(git -C "$SRC" rev-list --count origin/main..main)"
    [ "$AHEAD" = 0 ] || fail "main has $AHEAD unpushed commit(s). Push them first, so F-Droid gets them."
    # Only committed code is published, so half-finished edits to these are probably meant to go too.
    git -C "$SRC" diff --quiet HEAD -- app/build.gradle.kts app/src/main/assets/RELEASE_NOTES.md \
      || fail "RELEASE_NOTES.md or app/build.gradle.kts has uncommitted changes. Commit and push or undo them first."
    prepare_build_folder "$COMMIT"
    cd "$BUILD"

    VERSION="$(sed -nE 's/^ *versionName *= *"([^"]+)".*/\1/p' app/build.gradle.kts | head -1)"
    CODE="$(sed -nE 's/^ *versionCode *= *([0-9]+).*/\1/p' app/build.gradle.kts | head -1)"
    [ -n "$VERSION" ] && [ -n "$CODE" ] || fail "Couldn't read the version from app/build.gradle.kts."
    [[ "$VERSION" =~ ^[0-9.]+$ ]] || fail "F-Droid only picks up versions made of numbers and dots, not $VERSION."
    TAG="$VERSION-fdroid"
    REMOTE_TAG="$(git ls-remote --tags origin "refs/tags/$TAG")" || fail "Couldn't read the tags on GitHub."
    [ -z "$REMOTE_TAG" ] || fail "$VERSION was already sent to F-Droid."
    ! git rev-parse --quiet --verify "refs/tags/$TAG" >/dev/null || fail "The tag $TAG already exists in your local quick-search."
    NOTES="app/src/main/assets/RELEASE_NOTES.md"
    [ -n "$EDITED_NOTES" ] || [ -s "$NOTES" ] || fail "RELEASE_NOTES.md is empty."

    METADATA="$(curl -fsSL --max-time 30 "$METADATA_URL")" || fail "Couldn't read F-Droid's metadata to check its update rule."
    grep -qxF "$UPDATE_RULE" <<< "$METADATA" || fail "F-Droid's update rule changed, so it may not pick up $TAG."
    FDROID_CODE="$(sed -nE 's/^CurrentVersionCode: *([0-9]+).*/\1/p' <<< "$METADATA" | head -1)"
    [ -n "$FDROID_CODE" ] || fail "Couldn't read F-Droid's current version code."
    [ "$CODE" -gt "$FDROID_CODE" ] || fail "Version code $CODE isn't higher than F-Droid's ($FDROID_CODE)."

    echo "STEP Adding changelog"
    CHANGELOG="fastlane/metadata/android/en-US/changelogs/$CODE.txt"
    mkdir -p "$(dirname "$CHANGELOG")"
    if [ -n "$EDITED_NOTES" ]; then
      printf '%s\n' "$EDITED_NOTES" > "$CHANGELOG"
    else
      cp "$NOTES" "$CHANGELOG"
    fi
    git add -- "$CHANGELOG" || fail "Couldn't add the changelog."
    git diff --cached --check || fail "The release notes have trailing spaces or conflict markers."

    echo "STEP Building F-Droid APK"
    ./gradlew --quiet --console=plain --build-cache assembleFdroidRelease || fail "The F-Droid build failed."
    OUT="app/build/outputs/apk/fdroid/release"
    [ -f "$OUT/app-fdroid-release.apk" ] || fail "The build didn't produce app-fdroid-release.apk."
    for FIELD in '"applicationId": "com.tk.quicksearch"' '"variantName": "fdroidRelease"' "\"versionCode\": $CODE" "\"versionName\": \"$VERSION\""; do
      grep -qE "^ *$(sed 's/\./\\./g' <<< "$FIELD"),?$" "$OUT/output-metadata.json" || fail "The built APK isn't the F-Droid build of $VERSION ($CODE)."
    done

    # Nothing to commit if main already has this exact changelog.
    git diff --cached --quiet -- "$CHANGELOG" \
      || git commit --quiet -m "Add F-Droid changelog for v$VERSION" -- "$CHANGELOG" || fail "Couldn't commit the changelog."
    # The tag must be the code that was just built, plus at most the changelog.
    EXTRA="$(git diff --name-only "$COMMIT" HEAD | grep -vxF "$CHANGELOG" || true)"
    [ -z "$EXTRA" ] && git diff --quiet HEAD || fail "The build changed files in the repository, so nothing was published."

    PUBLISHING=1
    echo "STEP Publishing tag"
    UNPUSHED_TAG="$TAG"
    git tag -a "$TAG" -m "F-Droid-ready release (flavor fdroid, version $VERSION / $CODE)" || fail "Couldn't create the tag $TAG."
    # Both or neither: if main moved during the build, the tag isn't pushed either.
    git push --quiet --atomic origin HEAD:refs/heads/main "refs/tags/$TAG" \
      || fail "Couldn't push to GitHub, so nothing was sent to F-Droid. main may have changed during the build."
    UNPUSHED_TAG=""

    PUSHED="$(git ls-remote --tags origin "refs/tags/$TAG" | cut -f1)"
    [ -n "$PUSHED" ] && [ "$PUSHED" = "$(git rev-parse "refs/tags/$TAG")" ] || fail "$TAG was pushed, but couldn't be verified on GitHub."
    git cat-file -e "$TAG:$CHANGELOG" || fail "$TAG was pushed, but its changelog is missing."

    # Bring the local main along; left alone if uncommitted changes are in the way.
    PULL=""
    if [ "$(git -C "$SRC" rev-parse --abbrev-ref HEAD)" = main ]; then
      git -C "$SRC" merge --quiet --ff-only origin/main || PULL=" Pull the changelog commit into your local main."
    else
      git -C "$SRC" fetch --quiet origin main:main || true
    fi
    echo "DONE Sent $VERSION ($CODE) to F-Droid as $TAG @ $(git rev-parse --short HEAD). It goes live once F-Droid builds it, which can take days.$PULL"
    """#
}
