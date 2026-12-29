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

## Public repository

This repository is public, including its commit history.

- Before writing anything private to a tracked file, stop and warn me, and suggest keeping it out of the repo (local settings, the keychain, or an ignored file). This holds even when I gave you the value myself and asked for it. Private means real names, email addresses, phone numbers, addresses, or account details of me or anyone else, as well as API keys, tokens, passwords, and personal data in tests, fixtures, screenshots, or logs.
- Before any commit or push, check the full diff and the commit message for the same things, and warn me before going ahead if you find any.
- If something private was already pushed, tell me right away. Removing it in a new commit isn't enough, as it stays in the history.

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
