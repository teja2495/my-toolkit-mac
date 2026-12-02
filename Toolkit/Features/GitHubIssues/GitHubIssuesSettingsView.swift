import SwiftUI

struct GitHubIssuesSettingsView: View {
    @ObservedObject var bootstrapper: AppBootstrapper
    @State private var account: AccountState = .checking

    private enum AccountState: Equatable {
        case checking
        case signedIn(String)
        case failed(String)
    }

    private var feature: FeatureDescriptor? {
        bootstrapper.availableFeatures.first(where: { $0.id == "github-issues" })
    }

    var body: some View {
        SettingsPage(
            title: "Quick Search Issues",
            subtitle: "A window that lists open Quick Search issues and the latest release. Issues that are new or have new comments are grouped under Unread. You can change labels and add comments from it.",
            systemImage: "checklist",
            isActive: feature?.isEnabled
        ) {
            if let feature {
                FeatureEnableToggle(isOn: feature.isEnabled, disabled: false) {
                    bootstrapper.toggleFeature(id: feature.id)
                }
            }
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                SettingsCard {
                    VStack(alignment: .leading, spacing: 0) {
                        SettingsRow(
                            "GitHub account",
                            description: "Uses the GitHub CLI login (`gh auth login`). The token stays in memory and is only sent to api.github.com."
                        ) {
                            accountStatus
                        }

                        SettingsCardDivider()

                        SettingsRow(
                            "Show issues",
                            description: "Also opens from \(GitHubIssuesFeature.openURL.absoluteString), for example from a launcher."
                        ) {
                            Button("Open") {
                                bootstrapper.showGitHubIssues()
                            }
                            .controlSize(.small)
                            .disabled(feature?.isEnabled != true)
                        }
                    }
                }

                SettingsCard {
                    VStack(alignment: .leading, spacing: 0) {
                        SettingsRow(
                            "Show labels",
                            description: "Comma-separated. An issue needs at least one of these labels. Leave empty to show every open issue."
                        ) {
                            TextField("bug, enhancement", text: $bootstrapper.githubIssuesIncludeLabels)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                        }

                        SettingsCardDivider()

                        SettingsRow(
                            "Hide labels",
                            description: "Comma-separated. Issues with any of these labels are hidden."
                        ) {
                            TextField("wontfix, duplicate", text: $bootstrapper.githubIssuesExcludeLabels)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 240)
                        }
                    }
                }
            }
        }
        .task {
            await checkAccount()
        }
    }

    @ViewBuilder
    private var accountStatus: some View {
        switch account {
        case .checking:
            ProgressView().controlSize(.small)
        case .signedIn(let login):
            HStack(spacing: 6) {
                StatusDot(state: .active)
                Text(login)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            HStack(spacing: 6) {
                StatusDot(state: .warning)
                Text("Not connected")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .help(message)
        }
    }

    private func checkAccount() async {
        do {
            let api = GitHubIssuesAPI(token: try await GitHubCLI.token())
            account = .signedIn(try await api.currentUser().login)
        } catch {
            account = .failed(error.localizedDescription)
        }
    }
}
