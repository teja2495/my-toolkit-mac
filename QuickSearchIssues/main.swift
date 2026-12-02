import AppKit

/// Quick Search Issues: a Dock icon for Toolkit's issues window. It has no windows of its own;
/// activating it (a Dock click, ⌘Tab) asks Toolkit to show the window. It lives inside Toolkit.app
/// at Contents/Library/Helpers, and quits when the window closes or Toolkit quits.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// …/Toolkit.app/Contents/Library/Helpers/Quick Search Issues.app → …/Toolkit.app
    private let toolkitURL = Bundle.main.bundleURL
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .standardizedFileURL
    private lazy var toolkitID = Bundle(url: toolkitURL)?.bundleIdentifier ?? "com.tk.toolkit.mac"
    private static let openURL = URL(string: "toolkit://open/github-issues")!

    /// Quitting because the window closed, so Toolkit needn't be told to close it.
    private var quittingForWindow = false
    private var lastOpen = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(windowClosed),
            name: .init("\(toolkitID).githubIssues.windowClosed"), object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appTerminated(_:)),
            name: NSWorkspace.didTerminateApplicationNotification, object: nil
        )
        // Launched by Toolkit to show the icon for a window that is already open.
        if !CommandLine.arguments.contains("--attach") { openIssues() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        openIssues()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openIssues()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !quittingForWindow else { return }
        DistributedNotificationCenter.default().postNotificationName(
            .init("\(toolkitID).githubIssues.dockIconQuit"), object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    /// Hands focus to Toolkit's window, launching Toolkit if needed.
    private func openIssues() {
        // Launch and activation both arrive for one click.
        guard Date().timeIntervalSince(lastOpen) > 0.5 else { return }
        lastOpen = Date()
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        NSWorkspace.shared.open([Self.openURL], withApplicationAt: toolkitURL, configuration: configuration)
    }

    @objc private func windowClosed() {
        quittingForWindow = true
        NSApp.terminate(nil)
    }

    @objc private func appTerminated(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        guard app?.bundleURL?.standardizedFileURL == toolkitURL else { return }
        quittingForWindow = true
        NSApp.terminate(nil)
    }
}

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
NSApplication.shared.setActivationPolicy(.regular)
NSApplication.shared.run()
