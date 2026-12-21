import Foundation

/// "Generate AAB" on the latest release: builds Quick Search's app bundle, signs it with the upload
/// key and puts it on the Desktop, ready for Google Play. Optionally raises the version code by 1,
/// which is committed and pushed to main only once the signed bundle is ready. The release notes
/// are copied to the clipboard at the end.
///
/// Like `ReleaseAPKUpdater`, it builds committed code in `ReleaseBuildFolder`. The full log goes
/// to ~/Library/Logs/Toolkit/release-aab-build.log.
enum ReleaseAABBuilder {
    struct Options: Equatable {
        /// Switch the quick-search checkout to main and build that, instead of the current branch.
        var checkoutMain = true
        var bumpVersionCode = false
    }

    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Toolkit/release-aab-build.log")

    /// The branch checked out in ~/Projects/quick-search ("HEAD" when detached), or nil if git can't tell.
    static func currentBranch() async -> String? {
        await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", NSHomeDirectory() + "/Projects/quick-search", "rev-parse", "--abbrev-ref", "HEAD"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let branch = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return process.terminationStatus == 0 && !branch.isEmpty ? branch : nil
        }.value
    }

    @MainActor
    static func run(_ options: Options, report: @escaping @MainActor (ReleaseAPKUpdater.Progress) -> Void) async {
        let outcome = await ReleaseAPKUpdater.runScript(
            script,
            arguments: ["release-aab-build", options.checkoutMain ? "1" : "0", options.bumpVersionCode ? "1" : "0"],
            logURL: logURL,
            finalStep: "Finishing",
            report: report
        )
        switch outcome {
        case .done(let message):
            report(.init(status: message, isRunning: false))
        case .stopped:
            report(.init(status: "No AAB was created and nothing was pushed.", isRunning: false, stopped: true))
        case .failed(let message):
            report(.init(status: "", isRunning: false, error: message))
        }
    }

    /// `$1`: check out main first. `$2`: raise the version code. Lines starting with STEP / ERROR /
    /// DONE drive the UI.
    private static let script = ReleaseBuildFolder.functions + #"""
    set -euo pipefail
    CHECKOUT_MAIN="$1"
    BUMP="$2"
    SRC="$HOME/Projects/quick-search"
    GRADLE_FILE="app/build.gradle.kts"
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

    [ -e "$SRC/.git" ] || fail "Quick Search isn't checked out at $SRC."
    KEYSTORE="$SRC/app/my-upload-key.keystore"
    [ -f "$KEYSTORE" ] || fail "The upload keystore is missing ($KEYSTORE)."
    PROPS="$HOME/.gradle/gradle.properties"
    QS_KS_PASS="$(grep '^MYAPP_UPLOAD_STORE_PASSWORD=' "$PROPS" 2>/dev/null | cut -d= -f2- || true)"
    QS_KEY_PASS="$(grep '^MYAPP_UPLOAD_KEY_PASSWORD=' "$PROPS" 2>/dev/null | cut -d= -f2- || true)"
    [ -n "$QS_KS_PASS" ] && [ -n "$QS_KEY_PASS" ] || fail "The upload key passwords aren't in ~/.gradle/gradle.properties."
    export QS_KS_PASS QS_KEY_PASS
    [ -x "$JAVA_HOME/bin/jarsigner" ] || fail "jarsigner wasn't found in $JAVA_HOME."

    WORK="$(mktemp -d "${TMPDIR:-/tmp}/qs-release-aab.XXXXXX")"
    cleanup() {
      git -C "$SRC" worktree remove --force "$WORK/main" >/dev/null 2>&1 || true
      rm -rf "$WORK"
    }
    trap cleanup EXIT
    FINISHING=0
    # Stop: exit (running cleanup) unless the version code is being pushed, which then runs to the end.
    trap '[ "$FINISHING" = 1 ] || exit 143' TERM

    # Now rather than after the push: macOS may ask to allow access to the Desktop.
    PROBE="$(mktemp "$HOME/Desktop/.qs-aab.XXXXXX")" || fail "Toolkit can't write to the Desktop."
    rm -f "$PROBE"

    echo "STEP Fetching main"
    git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main."

    BRANCH="$(git -C "$SRC" rev-parse --abbrev-ref HEAD)"
    if [ "$CHECKOUT_MAIN" = 1 ] && [ "$BRANCH" != main ]; then
      echo "STEP Checking out main"
      [ -z "$(git -C "$SRC" status --porcelain --untracked-files=no)" ] \
        || fail "$BRANCH has uncommitted changes. Commit or stash them before checking out main."
      git -C "$SRC" checkout --quiet main || fail "Couldn't check out main."
      BRANCH=main
    fi

    if [ "$BRANCH" = main ]; then
      AHEAD="$(git -C "$SRC" rev-list --count origin/main..main)"
      [ "$AHEAD" = 0 ] || fail "main has $AHEAD unpushed commit(s). Push them first, so the AAB includes them."
      REF=origin/main
    else
      REF=HEAD
    fi
    COMMIT="$(git -C "$SRC" rev-parse "$REF")"
    prepare_build_folder "$COMMIT"
    git -C "$SRC" worktree add --quiet --detach "$WORK/main" origin/main || fail "Couldn't check out origin/main."

    VERSION="$(sed -nE 's/^ *versionName *= *"([^"]+)".*/\1/p' "$BUILD/$GRADLE_FILE" | head -1)"
    CODE="$(version_code "$BUILD")"
    MAIN_CODE="$(version_code "$WORK/main")"
    [ -n "$VERSION" ] && [ -n "$CODE" ] && [ -n "$MAIN_CODE" ] || fail "Couldn't read the version from $GRADLE_FILE."
    if [ "$BUMP" = 1 ]; then
      # A branch can be behind main, whose code may already be on Google Play.
      [ "$CODE" -ge "$MAIN_CODE" ] || CODE="$MAIN_CODE"
      CODE=$((CODE + 1))
      set_version_code "$BUILD" "$CODE"
      [ "$(version_code "$BUILD")" = "$CODE" ] || fail "Couldn't update the version code."
    fi

    # Google Play builds are the `googlePlay` flavor; commits before it was split out only have `standard`.
    if grep -q 'create("googlePlay")' "$BUILD/$GRADLE_FILE"; then
      GRADLE_TASK=bundleGooglePlayRelease
      BUILT_NAME=googlePlayRelease/app-googlePlay-release.aab
    else
      GRADLE_TASK=bundleStandardRelease
      BUILT_NAME=standardRelease/app-standard-release.aab
    fi

    echo "STEP Building AAB"
    cd "$BUILD"
    ./gradlew --quiet --console=plain --build-cache "$GRADLE_TASK" || fail "The Gradle build failed."
    BUILT="$BUILD/app/build/outputs/bundle/$BUILT_NAME"
    [ -f "$BUILT" ] || fail "The build didn't produce ${BUILT_NAME##*/}."
    AAB="$WORK/${BUILT_NAME##*/}"
    cp "$BUILT" "$AAB" || fail "Couldn't copy the AAB."

    # Gradle's release build is signed with the debug key; replace that with the upload key.
    echo "STEP Signing AAB"
    zip -q -d "$AAB" 'META-INF/*.SF' 'META-INF/*.RSA' 'META-INF/*.DSA' 'META-INF/*.EC' 'META-INF/MANIFEST.MF' >/dev/null 2>&1 || true
    "$JAVA_HOME/bin/jarsigner" -keystore "$KEYSTORE" -storepass:env QS_KS_PASS -keypass:env QS_KEY_PASS \
      -sigalg SHA256withRSA -digestalg SHA-256 "$AAB" my-key-alias || fail "Signing failed."
    "$JAVA_HOME/bin/jarsigner" -verify "$AAB" >/dev/null || fail "The AAB's signature couldn't be verified."
    DIGESTS="$("$JAVA_HOME/bin/keytool" -printcert -jarfile "$AAB" | sed -nE 's/^[[:space:]]*SHA256: *//p' | tr -d ':' | tr 'A-F' 'a-f')"
    [ "$DIGESTS" = "$RELEASE_DIGEST" ] || fail "The AAB isn't signed with the upload key."

    FINISHING=1
    echo "STEP Finishing"
    PUSHED="version code unchanged"
    if [ "$BUMP" = 1 ]; then
      git -C "$SRC" fetch --quiet origin main || fail "Couldn't fetch origin/main, so the version code wasn't pushed."
      git -C "$WORK/main" checkout --quiet --detach origin/main || fail "Couldn't check out the latest main."
      [ "$(version_code "$WORK/main")" = "$MAIN_CODE" ] || fail "main's version code changed during the build. Generate the AAB again."
      set_version_code "$WORK/main" "$CODE"
      git -C "$WORK/main" commit --quiet -m "Bump version code to $CODE" -- "$GRADLE_FILE" || fail "Couldn't commit the version code."
      git -C "$WORK/main" push --quiet origin HEAD:main || fail "Couldn't push the version code to main."
      PUSHED="version code $CODE pushed to main"
      # Bring the local main along; left alone if uncommitted changes are in the way.
      if [ "$BRANCH" = main ]; then
        git -C "$SRC" merge --quiet --ff-only origin/main || PUSHED="$PUSHED (pull it into your local main)"
      else
        git -C "$SRC" fetch --quiet origin main:main || true
      fi
    fi

    NAME="quick-search-v$VERSION-$CODE.aab"
    mv -f "$AAB" "$HOME/Desktop/$NAME" || fail "Couldn't move the AAB to the Desktop ($PUSHED)."
    NOTES="$BUILD/app/src/main/assets/RELEASE_NOTES.md"
    COPIED="no release notes to copy"
    if [ -s "$NOTES" ]; then
      if LC_ALL=en_US.UTF-8 pbcopy < "$NOTES"; then COPIED="release notes copied"; else COPIED="couldn't copy the release notes"; fi
    fi
    echo "DONE $NAME is on the Desktop, built from $BRANCH @ ${COMMIT:0:9}; $PUSHED; $COPIED."
    """#
}
