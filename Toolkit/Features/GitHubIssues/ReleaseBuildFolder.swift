import Foundation

/// The git worktree of quick-search that "Upload new APK", "Generate AAB" and "Publish to F-Droid"
/// all build in. It's kept between runs, so Gradle only redoes what changed since the last build.
/// Safe to delete: the next build makes it again. The jobs never run at the same time.
enum ReleaseBuildFolder {
    /// Bash put before each job's script. Uses the script's `SRC` and `fail`.
    nonisolated static let functions = #"""
    BUILD="$HOME/Library/Caches/Toolkit/quick-search-build"

    # Puts commit $1 in $BUILD without its earlier edits. Ignored files, so Gradle's output, stay.
    reset_build_folder() {
      [ -e "$BUILD/.git" ] \
        && git -C "$BUILD" reset --quiet --hard \
        && git -C "$BUILD" checkout --quiet --detach "$1" \
        && git -C "$BUILD" clean --quiet -fd
    }
    prepare_build_folder() {
      if ! reset_build_folder "$1"; then
        # Missing or broken: start over.
        git -C "$SRC" worktree remove --force "$BUILD" >/dev/null 2>&1 || true
        rm -rf "$BUILD"
        git -C "$SRC" worktree prune
        mkdir -p "$(dirname "$BUILD")"
        git -C "$SRC" worktree add --quiet --detach "$BUILD" "$1" || fail "Couldn't set up the build folder ($BUILD)."
      fi
      cp "$SRC/local.properties" "$BUILD/local.properties" 2>/dev/null || true
    }

    """#
}
