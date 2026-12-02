import AppKit

/// The issues window's own Dock icon: a small helper app with the GitHub mark, embedded at
/// `Toolkit.app/Contents/Library/Helpers/Quick Search Issues.app`. Clicking it opens this window;
/// right-click › Options › Keep in Dock pins it.
///
/// The helper runs while the window is open (so its icon shows), quits when the window closes,
/// and closes the window when it is quit from the Dock.
@MainActor
enum GitHubIssuesDockIcon {
    private static let helperURL = Bundle.main.bundleURL
        .appendingPathComponent("Contents/Library/Helpers/Quick Search Issues.app")

    private static var toolkitID: String { Bundle.main.bundleIdentifier ?? "com.tk.toolkit.mac" }
    /// Toolkit → helper: the window closed.
    private static var windowClosedName: Notification.Name { .init("\(toolkitID).githubIssues.windowClosed") }
    /// Helper → Toolkit: the Dock icon was quit.
    private static var helperQuitName: Notification.Name { .init("\(toolkitID).githubIssues.dockIconQuit") }

    private static var quitObserver: NSObjectProtocol?

    /// Shows the Dock icon, without taking focus from the window.
    static func windowDidOpen(onHelperQuit: @escaping () -> Void) {
        if quitObserver == nil {
            quitObserver = DistributedNotificationCenter.default().addObserver(
                forName: helperQuitName, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { onHelperQuit() }
            }
        }
        guard let helperID = Bundle(url: helperURL)?.bundleIdentifier,
              NSRunningApplication.runningApplications(withBundleIdentifier: helperID).isEmpty
        else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        // The window is already open; the helper only needs to show its icon.
        configuration.arguments = ["--attach"]
        NSWorkspace.shared.openApplication(at: helperURL, configuration: configuration)
    }

    static func windowDidClose() {
        DistributedNotificationCenter.default().postNotificationName(
            windowClosedName, object: nil, userInfo: nil, deliverImmediately: true
        )
    }
}
