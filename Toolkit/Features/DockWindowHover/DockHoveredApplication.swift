import Foundation

struct DockHoveredApplication: Equatable {
    let processIdentifier: pid_t
    let bundleIdentifier: String?
    let bundleURL: URL?
    let displayName: String
    let dockItemFrame: CGRect
    /// True for the Dock's Trash item (not a running app).
    var isTrash: Bool = false

    static func == (lhs: DockHoveredApplication, rhs: DockHoveredApplication) -> Bool {
        lhs.processIdentifier == rhs.processIdentifier
            && lhs.bundleIdentifier == rhs.bundleIdentifier
            && lhs.isTrash == rhs.isTrash
    }
}

/// Editors and coding agents that share the VS Code project popup (folder search, pins, git actions).
/// Projects open in whichever app's Dock icon was hovered.
enum ProjectEditorBundle {
    static let identifiers: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "dev.zed.Zed",
        "dev.zed.Zed-Preview",
        t3Code,
        "com.openai.codex", // ChatGPT
        "com.anthropic.claudefordesktop",
    ]

    /// T3 Code ignores folders opened through Launch Services; it needs its own CLI.
    static let t3Code = "com.t3tools.t3code"

    static func contains(_ bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return identifiers.contains(bundleIdentifier)
    }
}
