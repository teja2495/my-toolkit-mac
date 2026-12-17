# AGENTS.md

## Project Intent
- This is a personal macOS toolkit app.
- Features are added for personal day-to-day utility.
- The app contains multiple unrelated utilities bundled into one app.
- The phone integration companion app lives in the `/Users/teja2495/Projects/my-toolkit-android` repo.

## Non-Negotiables
- Never run `git add` or `git commit` commands.
- Follow existing architecture, folder structure, and UI patterns already present in the repo.
- Keep features independent. Avoid cross-feature coupling unless there is a strong reason.
- Don't add helper, hint, or instructional text to the UI (for example "Hold and drag to reorder"). I'm the only user and know how the app works. Add it only when I ask.
- After every completed code-related task (skip documentation-only tasks), build and install the Release app by running the `release-my-toolkit-mac` alias (defined in `~/.zshrc` as `release_my_toolkit_mac`) from repo root:
  `/bin/zsh -ic 'release_my_toolkit_mac'`
  It builds the Release configuration, quits the running `/Applications/Toolkit.app`, replaces it with the new build, and relaunches it.

## Feature Organization
- Put standalone utilities in `Toolkit/Features/<FeatureName>/`.
- Each feature should have a focused `AppFeature` implementation with:
  - stable `id`
  - `start()`
  - `stop()`
  - 
- Keep feature-specific models/controllers in that same feature folder.

## Settings + Wiring Checklist
- Add the feature descriptor in `Toolkit/Core/App/AppBootstrapper.swift` (`availableFeatures`).
- Create/start/stop lifecycle in `AppBootstrapper.updateFeatureLifecycle()`.
- Route feature settings in `Toolkit/Settings/SettingsDetail.swift`.
- Reuse the shared settings UI components:
  - `SettingsPage`
  - `FeatureEnableToggle`
  - `SettingsCard`
  - `SettingsRow`

## Miscellaneous Bucket Rule
- Simple toggle-style behaviors and small system tweaks should go in `Toolkit/Features/Miscellaneous/`.
- If a utility grows into a larger workflow (custom data model, complex UI, or multiple behaviors), move it into its own dedicated feature module.

## State and Persistence
- Keep feature toggles and lightweight settings in `AppBootstrapper` with `@Published` + `UserDefaults`, matching existing patterns.
- Keep default values conservative and reversible.

## Permissions and Safety
- Use accessibility permission gating only for features that truly require it.
- Ensure `start()`/`stop()` are safe to call multiple times.
- When changing system-level preferences, always restore original state when disabling/stopping (as done in `MiscellaneousFeature`).
