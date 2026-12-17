import SwiftUI

struct WindowShortcutsSettingsView: View {
    @ObservedObject var bootstrapper: AppBootstrapper

    private var feature: FeatureDescriptor? {
        bootstrapper.availableFeatures.first(where: { $0.id == "window-shortcuts" })
    }

    private var permissionGranted: Bool {
        bootstrapper.accessibilityPermissionManager.isTrusted
    }

    var body: some View {
        SettingsPage(
            title: "Keyboard Shortcuts",
            subtitle: "Global shortcuts that snap the focused window of any app restart, quit or force quit the focused app, put the computer to sleep, open Enpass, or change display brightness.",
            systemImage: "command",
            isActive: feature?.isEnabled
        ) {
            if let feature {
                FeatureEnableToggle(isOn: feature.isEnabled, disabled: !permissionGranted) {
                    bootstrapper.toggleFeature(id: feature.id)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                if !permissionGranted {
                    PermissionRequiredBanner(bootstrapper: bootstrapper)
                }

                SettingsCard {
                    VStack(alignment: .leading, spacing: 0) {
                        let placements = WindowShortcutsFeature.Placement.allCases
                        ForEach(Array(placements.enumerated()), id: \.offset) { index, placement in
                            if index > 0 {
                                SettingsCardDivider()
                            }
                            SettingsRow(placement.title) {
                                ShortcutBadge(symbol: placement.symbol)
                            }
                        }
                    }
                }

                SettingsCard {
                    VStack(alignment: .leading, spacing: 0) {
                        SettingsRow(WindowShortcutsFeature.restartAppShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.restartAppShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(WindowShortcutsFeature.quitAppShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.quitAppShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(WindowShortcutsFeature.forceQuitAppShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.forceQuitAppShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(WindowShortcutsFeature.sleepShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.sleepShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(WindowShortcutsFeature.emojiPickerShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.emojiPickerShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(WindowShortcutsFeature.openEnpassShortcutTitle) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.openEnpassShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(
                            WindowShortcutsFeature.monitorBrightnessShortcutTitle,
                            description: "Brightness keys, while a monitor is connected."
                        ) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.monitorBrightnessShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(
                            WindowShortcutsFeature.builtInBrightnessShortcutTitle,
                            description: "⌘ + brightness keys, while a monitor is connected."
                        ) {
                            ShortcutBadge(symbol: WindowShortcutsFeature.builtInBrightnessShortcutSymbol)
                        }
                        SettingsCardDivider()
                        SettingsRow(
                            "Set monitor brightness on connect",
                            description: "Sets it once from the room light each time a monitor is connected. Needs the lid open."
                        ) {
                            Toggle("", isOn: $bootstrapper.monitorAutoBrightnessEnabled)
                                .labelsHidden()
                                .toggleStyle(.switch)
                        }
                    }
                }
            }
        }
    }
}

private struct ShortcutBadge: View {
    let symbol: String

    var body: some View {
        Text(symbol)
            .keycapStyle()
    }
}
