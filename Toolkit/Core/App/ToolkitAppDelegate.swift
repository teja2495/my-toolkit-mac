import AppKit
import Foundation
import OSLog

@MainActor
final class ToolkitAppDelegate: NSObject, NSApplicationDelegate {
    var onOpenFiles: (([URL]) -> Void)? {
        didSet {
            guard let onOpenFiles, !pendingOpenFileURLs.isEmpty else { return }
            onOpenFiles(pendingOpenFileURLs)
            pendingOpenFileURLs.removeAll()
        }
    }
    var onOpenShareURLPaths: (([URL]) -> Void)? {
        didSet {
            guard let onOpenShareURLPaths, !pendingShareURLPaths.isEmpty else { return }
            onOpenShareURLPaths(pendingShareURLPaths)
            pendingShareURLPaths.removeAll()
        }
    }
    var onOpenRoute: ((String) -> Void)? {
        didSet {
            guard let onOpenRoute, !pendingOpenRoutes.isEmpty else { return }
            pendingOpenRoutes.forEach(onOpenRoute)
            pendingOpenRoutes.removeAll()
        }
    }
    /// Opens a new main window; set once the first main window appears.
    var openMainWindow: (() -> Void)?
    private var pendingOpenFileURLs: [URL] = []
    private var pendingOpenRoutes: [String] = []
    private var pendingShareURLPaths: [URL] = []
    private let logger = Logger(subsystem: "com.tk.toolkit", category: "ToolkitAppDelegate")

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let urls = filenames.map { URL(fileURLWithPath: $0) }
        if let onOpenFiles {
            onOpenFiles(urls)
        } else {
            pendingOpenFileURLs.append(contentsOf: urls)
        }
        sender.reply(toOpenOrPrint: .success)
    }

    /// Set once AppKit has finished launching, so late subscribers know not to wait for the notification.
    private(set) static var hasFinishedLaunching = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.hasFinishedLaunching = true
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleReopenEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication)
        )
    }

    /// A Dock icon click always shows the main window, even when another window
    /// (such as Quick Search Issues) is the only one visible. SwiftUI's own app delegate
    /// doesn't reliably forward `applicationShouldHandleReopen`, so the reopen Apple event
    /// is handled directly (installed after launch so it replaces AppKit's handler).
    @objc
    private func handleReopenEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        showMainWindow()
    }

    private func showMainWindow() {
        // Unhide first: a hidden app's windows report isVisible == false.
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        // A closed SwiftUI window can linger in NSApp.windows; only reuse one that is still on screen or in the Dock.
        let candidates = [ToolkitMainWindowObserver.mainWindow].compactMap { $0 }
            + NSApp.windows.filter { $0.identifier == ToolkitApp.mainWindowIdentifier }
        if let window = candidates.first(where: { $0.isVisible || $0.isMiniaturized }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let openMainWindow {
            openMainWindow()
        } else {
            NSApp.sendAction(Selector(("newWindowForTab:")), to: nil, from: nil)
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURLEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    deinit {
        NSAppleEventManager.shared().removeEventHandler(
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc
    private func handleGetURLEvent(_ event: NSAppleEventDescriptor, withReplyEvent replyEvent: NSAppleEventDescriptor) {
        guard
            let urlString = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
            let url = URL(string: urlString)
        else {
            return
        }

        if let route = Self.openRoute(from: url) {
            logger.debug("Received open route \(route, privacy: .public)")
            if let onOpenRoute {
                onOpenRoute(route)
            } else {
                pendingOpenRoutes.append(route)
            }
            return
        }

        let sharedFileURLs = Self.sharedFileURLs(from: url)
        guard !sharedFileURLs.isEmpty else { return }

        logger.debug("Received share URL with \(sharedFileURLs.count) file(s)")
        if let onOpenShareURLPaths {
            onOpenShareURLPaths(sharedFileURLs)
        } else {
            pendingShareURLPaths.append(contentsOf: sharedFileURLs)
        }
    }

    /// `toolkit://open/github-issues` → "github-issues".
    private static func openRoute(from url: URL) -> String? {
        guard url.scheme == "toolkit", url.host == "open" else { return nil }
        let route = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return route.isEmpty ? nil : route
    }

    private static func sharedFileURLs(from url: URL) -> [URL] {
        guard url.scheme == "toolkit", url.host == "share-files" else { return [] }
        guard
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let payload = components.queryItems?.first(where: { $0.name == "payload" })?.value,
            let payloadData = Data(base64URLEncoded: payload),
            let paths = try? JSONDecoder().decode([String].self, from: payloadData)
        else {
            return []
        }

        return paths
            .map { URL(fileURLWithPath: $0) }
            .filter(\.isFileURL)
    }
}

private extension Data {
    init?(base64URLEncoded value: String) {
        let normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = (4 - (normalized.count % 4)) % 4
        let padded = normalized + String(repeating: "=", count: padding)
        self.init(base64Encoded: padded)
    }
}
