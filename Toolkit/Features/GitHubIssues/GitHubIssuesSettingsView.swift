import SwiftUI

struct GitHubIssuesSettingsView: View {
    @ObservedObject var bootstrapper: AppBootstrapper
    @State private var account: AccountState = .checking
    @State private var gmailPassword = ""
    @State private var hasGmailPassword = GmailKeychain.password() != nil
    @State private var gmailCheck: GmailCheck = .idle

    private enum GmailCheck: Equatable {
        case idle
        case checking
        case ok
        case failed(String)
    }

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

                gmailCard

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

    private var gmailCard: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 0) {
                SettingsRow(
                    "Gmail address",
                    description: "Shown under the envelope in the window's left rail. Reads mail over IMAP and sends replies over SMTP, straight to Google."
                ) {
                    TextField("you@gmail.com", text: $bootstrapper.gmailAddress)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                }

                SettingsCardDivider()

                SettingsRow(
                    "App password",
                    description: "Create one at myaccount.google.com/apppasswords (needs 2-Step Verification). It's stored in your keychain."
                ) {
                    HStack(spacing: 6) {
                        SecureField(hasGmailPassword ? "Saved" : "xxxx xxxx xxxx xxxx", text: $gmailPassword)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                            .onSubmit(saveGmailPassword)
                        Button("Save", action: saveGmailPassword)
                            .controlSize(.small)
                            .disabled(gmailPassword.trimmingCharacters(in: .whitespaces).isEmpty)
                        if hasGmailPassword {
                            Button("Remove") {
                                GmailKeychain.removePassword()
                                hasGmailPassword = false
                                gmailCheck = .idle
                                GitHubIssuesWindowController.existing?.gmail.credentialsChanged()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                SettingsCardDivider()

                SettingsRow(
                    "More section",
                    description: "Comma-separated. Inbox emails from these addresses are listed under More."
                ) {
                    TextField("name@example.com", text: $bootstrapper.gmailMoreSenders)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 240)
                }

                SettingsCardDivider()

                SettingsRow("Connection", description: "Signs in to check the address and app password.") {
                    HStack(spacing: 8) {
                        gmailStatus
                        Button("Check", action: checkGmail)
                            .controlSize(.small)
                            .disabled(!hasGmailPassword || bootstrapper.gmailAddress.isEmpty || gmailCheck == .checking)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var gmailStatus: some View {
        switch gmailCheck {
        case .idle:
            EmptyView()
        case .checking:
            ProgressView().controlSize(.small)
        case .ok:
            HStack(spacing: 6) {
                StatusDot(state: .active)
                Text("Connected")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            HStack(spacing: 6) {
                StatusDot(state: .warning)
                Text("Failed")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .help(message)
        }
    }

    private func saveGmailPassword() {
        let password = gmailPassword.trimmingCharacters(in: .whitespaces)
        guard !password.isEmpty else { return }
        hasGmailPassword = GmailKeychain.setPassword(password)
        gmailPassword = ""
        GitHubIssuesWindowController.existing?.gmail.credentialsChanged()
        if hasGmailPassword, !bootstrapper.gmailAddress.isEmpty { checkGmail() }
    }

    private func checkGmail() {
        guard let password = GmailKeychain.password() else { return }
        gmailCheck = .checking
        let client = GmailClient(address: bootstrapper.gmailAddress.trimmingCharacters(in: .whitespaces), password: password)
        Task {
            do {
                try await client.verify()
                gmailCheck = .ok
            } catch {
                gmailCheck = .failed(error.localizedDescription)
            }
            await client.close()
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
