//
//  My_Mac_AppApp.swift
//  My Mac App
//
//  Created by Teja Karlapudi on 4/28/26.
//

import AppKit
import SwiftUI

@main
struct ToolkitApp: App {
    static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("ToolkitMainWindow")
    static let mainWindowSceneID = "main"

    @NSApplicationDelegateAdaptor(ToolkitAppDelegate.self) private var appDelegate
    @StateObject private var bootstrapper = AppBootstrapper()

    var body: some Scene {
        WindowGroup(id: Self.mainWindowSceneID) {
            ContentView(bootstrapper: bootstrapper)
                .frame(minWidth: 780, minHeight: 540)
                .background(MainWindowOpenerCapture(appDelegate: appDelegate))
                .onAppear {
                    appDelegate.onOpenFiles = { urls in
                        bootstrapper.handleSharedFiles(urls)
                    }
                    appDelegate.onOpenShareURLPaths = { urls in
                        bootstrapper.handleSharedFiles(urls)
                    }
                    appDelegate.onOpenRoute = { route in
                        bootstrapper.handleOpenRoute(route)
                    }
                }
        }
    }
}

/// Hands SwiftUI's `openWindow` to the app delegate, so a Dock click can recreate the
/// main window after it was closed (the action stays valid once the window is gone).
private struct MainWindowOpenerCapture: View {
    let appDelegate: ToolkitAppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear.onAppear {
            let openWindow = openWindow
            appDelegate.openMainWindow = { openWindow(id: ToolkitApp.mainWindowSceneID) }
        }
    }
}

struct ToolkitMainWindowObserver: NSViewRepresentable {
    /// The live main window, if one is open (including minimized).
    @MainActor static weak var mainWindow: NSWindow?

    let onFocus: () -> Void

    func makeNSView(context: Context) -> WindowMarker {
        let view = WindowMarker()
        view.onFocus = onFocus
        return view
    }

    func updateNSView(_ view: WindowMarker, context: Context) {
        view.onFocus = onFocus
    }

    final class WindowMarker: NSView {
        var onFocus: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let notifications = NotificationCenter.default
            notifications.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            window.identifier = ToolkitApp.mainWindowIdentifier
            ToolkitMainWindowObserver.mainWindow = window
            notifications.addObserver(
                self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: window
            )
        }

        @objc private func windowDidBecomeKey(_ notification: Notification) {
            onFocus?()
        }
    }
}
