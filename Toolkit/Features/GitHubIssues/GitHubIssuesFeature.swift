import Foundation

/// Which open issues the window lists, by label. Empty lists mean no filtering.
struct GitHubIssuesFilter: Equatable {
    /// Show a labelled issue only if it has at least one of these labels. Unlabelled ones always pass.
    var includeLabels: [String] = []
    /// Hide an issue if it has any of these labels.
    var excludeLabels: [String] = []

    init(includeLabels: [String] = [], excludeLabels: [String] = []) {
        self.includeLabels = includeLabels
        self.excludeLabels = excludeLabels
    }

    /// From comma-separated settings text, e.g. "bug, enhancement".
    init(include: String, exclude: String) {
        self.init(includeLabels: Self.parse(include), excludeLabels: Self.parse(exclude))
    }

    func matches(_ issue: GitHubIssue) -> Bool {
        let names = Set(issue.labels.map { $0.name.lowercased() })
        if excludeLabels.contains(where: { names.contains($0) }) { return false }
        return names.isEmpty || includeLabels.isEmpty || includeLabels.contains(where: { names.contains($0) })
    }

    static func parse(_ text: String) -> [String] {
        text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
    }
}

/// A window listing open issues in the Quick Search repository, using the signed-in GitHub CLI account.
/// Open it from Settings or with `toolkit://open/github-issues` (for example from a launcher).
@MainActor
final class GitHubIssuesFeature: AppFeature {
    static let openURL = URL(string: "toolkit://open/github-issues")!

    let id = "github-issues"
    var filter = GitHubIssuesFilter()
    private(set) var isRunning = false

    func start() {
        isRunning = true
    }

    func stop() {
        isRunning = false
        GitHubIssuesWindowController.existing?.hide()
    }

    func showWindow() {
        guard isRunning else { return }
        GitHubIssuesWindowController.shared.present(filter: filter)
    }
}
