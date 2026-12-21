import AppKit
import Combine
import SwiftUI
import WebKit

private struct IssuesTextScaleKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

extension EnvironmentValues {
    /// ⌘⇧+ / ⌘⇧− text size for the GitHub Issues window.
    var issuesTextScale: CGFloat {
        get { self[IssuesTextScaleKey.self] }
        set { self[IssuesTextScaleKey.self] = newValue }
    }
}

struct ScaledFont: ViewModifier {
    @Environment(\.issuesTextScale) private var scale
    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        content.font(.system(size: size * scale, weight: weight))
    }
}

extension View {
    func scaledFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(ScaledFont(size: size, weight: weight))
    }
}

/// The GitHub Issues window. It loads data only when it opens (at most once a minute) or you refresh; nothing polls.
/// The Gmail side also listens for new mail while it's showing.
@MainActor
final class GitHubIssuesWindowController: NSWindowController, NSWindowDelegate {
    /// Created on first use, so a disabled feature never builds the window.
    private(set) static var existing: GitHubIssuesWindowController?

    static var shared: GitHubIssuesWindowController {
        if let existing { return existing }
        let controller = GitHubIssuesWindowController()
        existing = controller
        return controller
    }

    let model = GitHubIssuesModel()
    let gmail = GmailModel()
    let state = IssuesWindowState()

    private init() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1080, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        // No title text: the issue header sits in the title bar area instead. (Hiding the title
        // outright moves the toolbar buttons to the leading edge, over the header.)
        window.title = ""
        window.minSize = CGSize(width: 760 + IssuesWindowRoot.railWidth, height: 460)
        window.isReleasedWhenClosed = false
        // Stay open (and in the shot) when a screenshot is taken.
        window.identifier = BackgroundToolkitWindows.stayVisibleIdentifier
        window.setFrameAutosaveName("GitHubIssuesWindow")
        super.init(window: window)
        window.contentView = NSHostingView(rootView: IssuesWindowRoot(github: model, gmail: gmail, state: state))
        window.delegate = self
        fitRailToWindowButtons()
        if window.frame.origin == .zero { window.center() }
        sourceObserver = state.$source.sink { [weak self] source in
            guard let self else { return }
            self.gmail.isWatching = source == .gmail && self.window?.isVisible == true
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in self?.gmail.restartWatching() }
        // ⌘⇧+ and ⌘⇧− change the text size while this window is in front.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == [.command, .shift]
            else { return event }
            switch event.charactersIgnoringModifiers {
            case "=", "+":
                self.model.changeTextScale(by: 1)
                return nil
            case "-", "_":
                self.model.changeTextScale(by: -1)
                return nil
            default:
                return event
            }
        }
        contextMenuMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] event in
            guard let self else { return event }
            return self.showContextMenu(for: event)
        }
        // ⌘R refresh and ⌘N new issue, handled here so app menu shortcuts can't take them.
        commandMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command
            else { return event }
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "r":
                if self.state.source == .gmail {
                    self.gmail.refresh()
                } else {
                    self.model.refreshCurrent()
                }
                return nil
            case "n" where self.state.source == .github:
                self.model.startNewIssue()
                return nil
            default:
                return event
            }
        }
    }

    private var keyMonitor: Any?
    private var sourceObserver: AnyCancellable?
    private var wakeObserver: AnyCancellable?
    private var contextMenuMonitor: Any?

    /// Right-click anywhere (except in a text box) shows Reload and the GitHub links.
    private func showContextMenu(for event: NSEvent) -> NSEvent? {
        guard let window, event.window === window,
              let hit = window.contentView?.hitTest(event.locationInWindow) ?? window.contentView
        else { return event }
        // Text boxes keep their own menu (cut, copy, paste).
        if hit is NSTextView || hit is NSTextField { return event }
        if state.source == .gmail {
            // Over an opened picture: its own menu, not the email's underneath.
            if let preview = gmail.preview {
                NSMenu.popUpContextMenu(gmailImageMenu(for: preview), with: event, for: hit)
                return nil
            }
            // In the open email: Archive and Delete. List rows have their own menu (SwiftUI);
            // elsewhere there's none.
            var view: NSView? = hit
            while let current = view, !(current is WKWebView) { view = current.superview }
            guard view != nil, let menu = gmailContextMenu() else { return view == nil ? event : nil }
            NSMenu.popUpContextMenu(menu, with: event, for: hit)
            return nil
        }

        // Issue rows in the sidebar have their own menu (SwiftUI), with Delete.
        var ancestor: NSView? = hit
        while let current = ancestor, !(current is NSTableView) { ancestor = current.superview }
        if ancestor != nil { return event }

        let model = self.model
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(ClosureMenuItem("Reload", symbol: "arrow.clockwise") { model.refreshCurrent() })
        menu.addItem(.separator())
        let current: (title: String, url: URL)? = model.isShowingRelease
            ? model.latestRelease.map { ("Open \($0.title) on GitHub", $0.htmlURL) }
            : model.selectedIssue.map { ("Open Issue #\($0.number) on GitHub", $0.htmlURL) }
        let openCurrent = ClosureMenuItem(
            current?.title ?? "Open Issue on GitHub",
            symbol: "arrow.up.right.square"
        ) {
            if let url = current?.url { NSWorkspace.shared.open(url) }
        }
        openCurrent.isEnabled = current != nil
        menu.addItem(openCurrent)
        let copyLink = ClosureMenuItem(
            model.isShowingRelease ? "Copy Release Link" : "Copy Issue Link",
            symbol: "link"
        ) {
            guard let url = current?.url else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
        copyLink.isEnabled = current != nil
        menu.addItem(copyLink)
        menu.addItem(ClosureMenuItem("Open GitHub", symbol: "safari") {
            NSWorkspace.shared.open(GitHubIssuesAPI.issuesPageURL)
        })

        // Over a video in the issue: Download and Copy come first; over an image, Copy Image.
        // Finding it asks the page, so the menu opens once it answers (a moment).
        var webView: NSView? = hit
        while let current = webView, !(current is IssueVideoWebView) { webView = current.superview }
        guard let issueView = webView as? IssueVideoWebView else {
            NSMenu.popUpContextMenu(menu, with: event, for: hit)
            return nil
        }
        issueView.mediaSource(at: event) { media in
            if let media {
                let items = IssueVideoWebView.menuItems(for: media.kind, source: media.url)
                for (index, item) in items.enumerated() {
                    menu.insertItem(item, at: index)
                }
                menu.insertItem(.separator(), at: items.count)
            }
            NSMenu.popUpContextMenu(menu, with: event, for: hit)
        }
        return nil
    }
    private var commandMonitor: Any?

    /// Sizes the rail so the close, minimise and zoom buttons sit inside it, centred, with the
    /// rail's divider just past the zoom button instead of cutting through the buttons.
    private func fitRailToWindowButtons() {
        guard let window,
              let close = window.standardWindowButton(.closeButton),
              let zoom = window.standardWindowButton(.zoomButton)
        else { return }
        window.layoutIfNeeded()
        let left = close.convert(close.bounds, to: nil).minX
        let right = zoom.convert(zoom.bounds, to: nil).maxX
        guard left > 0, right > left else { return }
        // A little narrower than the buttons' margin on both sides.
        let width = (right + left * 0.6).rounded()
        state.railWidth = width
        window.minSize = CGSize(width: 760 + width, height: 460)
    }

    /// Copy to Clipboard and Download to Desktop for a picture opened from an email.
    private func gmailImageMenu(for preview: GmailModel.PreviewImage) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ClosureMenuItem("Copy to Clipboard", symbol: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([preview.image])
        })
        menu.addItem(ClosureMenuItem("Download to Desktop", symbol: "arrow.down.circle") {
            do {
                let saved = try GmailModel.copyToDesktop(preview.file)
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            } catch {
                NSSound.beep()
            }
        })
        return menu
    }

    /// Archive (or Move to Inbox) and Delete for the open conversation.
    private func gmailContextMenu() -> NSMenu? {
        let gmail = self.gmail
        guard let id = gmail.selection else { return nil }
        let menu = NSMenu()
        if gmail.isInInbox(id) {
            menu.addItem(ClosureMenuItem("Archive", symbol: "archivebox") {
                gmail.perform { try await gmail.archive(id) }
            })
        } else {
            menu.addItem(ClosureMenuItem("Move to Inbox", symbol: "tray.and.arrow.up") {
                gmail.perform { try await gmail.moveToInbox(id) }
            })
        }
        menu.addItem(ClosureMenuItem("Delete", symbol: "trash") {
            gmail.perform { try await gmail.trash(id) }
        })
        return menu
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present(filter: GitHubIssuesFilter) {
        let filterChanged = model.filter != filter
        model.filter = filter
        // Each time the window opens, start on the latest release rather than an issue.
        if window?.isVisible != true { model.showLatestRelease() }
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        // Fresh data when it opens, unless it loaded within the last minute (⌘R always reloads).
        if filterChanged {
            model.refresh()
        } else {
            model.refreshIfStale()
        }
        model.refreshReleases(force: false)
        if state.source == .gmail { gmail.refreshIfStale() }
        gmail.isWatching = state.source == .gmail
        GitHubIssuesDockIcon.windowDidOpen { [weak self] in self?.window?.close() }
    }

    func hide() {
        let wasVisible = window?.isVisible == true
        window?.orderOut(nil)
        gmail.isWatching = false
        if wasVisible { GitHubIssuesDockIcon.windowDidClose() }
    }

    func windowWillClose(_ notification: Notification) {
        gmail.isWatching = false
        GitHubIssuesDockIcon.windowDidClose()
    }
}

/// Which side of the window is showing, chosen in the rail on its left.
@MainActor
final class IssuesWindowState: ObservableObject {
    enum Source: String {
        case github
        case gmail
    }

    private static let key = "githubIssues.source"

    /// Matches the window's traffic-light buttons; measured once the window exists.
    @Published var railWidth: CGFloat = IssuesWindowRoot.railWidth

    @Published var source: Source {
        didSet { UserDefaults.standard.set(source.rawValue, forKey: Self.key) }
    }

    init() {
        source = UserDefaults.standard.string(forKey: Self.key).flatMap(Source.init) ?? .github
    }
}

/// A narrow rail (GitHub, Gmail) beside whichever side is selected, like Noted's.
private struct IssuesWindowRoot: View {
    /// Fallback until the window buttons are measured.
    static let railWidth: CGFloat = 76

    @ObservedObject var github: GitHubIssuesModel
    @ObservedObject var gmail: GmailModel
    @ObservedObject var state: IssuesWindowState

    var body: some View {
        HStack(spacing: 0) {
            rail
                .frame(width: state.railWidth)
                .frame(maxHeight: .infinity, alignment: .top)
                .overlay(alignment: .trailing) {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                }
                .ignoresSafeArea(edges: .top)

            switch state.source {
            case .github:
                GitHubIssuesView(model: github)
            case .gmail:
                GmailView(model: gmail) { thread, instructions in
                    // Codex drafts it, the email is archived, and the issue opens on the GitHub side.
                    let draft = try await GmailIssueDrafter().draft(
                        from: thread, myAddress: gmail.address, instructions: instructions
                    )
                    try Task.checkCancellation()
                    _ = try await github.createIssue(
                        title: GitHubIssueKind.title(draft.title, kinds: [draft.type]),
                        body: draft.description,
                        labels: [draft.type]
                    )
                    // Handled: out of the inbox. A failure here isn't worth stopping for.
                    try? await gmail.archive(thread.id)
                    state.source = .github
                }
            }
        }
        .environment(\.issuesTextScale, github.textScale)
    }

    private var rail: some View {
        VStack(spacing: 12) {
            RailButton(isSelected: state.source == .github, label: "GitHub Issues", badge: github.issues.filter { github.newKeys.contains($0.key) || github.unreadKeys.contains($0.key) }.count) {
                state.source = .github
            } icon: {
                Image("GitHubMark")
                    .resizable()
                    .frame(width: 24, height: 24)
            }
            RailButton(isSelected: state.source == .gmail, label: "Gmail", badge: gmail.unreadCount) {
                state.source = .gmail
            } icon: {
                Image("GmailLogo")
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 28, height: 21)
            }
            if !RailApp.installed.isEmpty {
                Divider()
                    .frame(width: 32)
                ForEach(RailApp.installed) { app in
                    RailButton(isSelected: false, label: "Open \(app.name)") {
                        app.open()
                    } icon: {
                        Image(nsImage: app.icon)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 36, height: 36)
                    }
                }
            }
        }
        // Below the window's traffic-light buttons.
        .padding(.top, 52)
    }
}

/// Another app the rail opens; ones that aren't installed are left out.
private struct RailApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage

    static let installed: [RailApp] = [
        RailApp(bundleIdentifier: "com.anthropic.claudefordesktop", name: "Claude"),
        // Codex ships inside ChatGPT.app, whose own icon is ChatGPT's.
        RailApp(bundleIdentifier: "com.openai.codex", name: "Codex", iconResource: "icon-codex-light.png")
    ].compactMap { $0 }

    private init?(bundleIdentifier: String, name: String, iconResource: String? = nil) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return nil }
        id = bundleIdentifier
        self.name = name
        icon = iconResource
            .flatMap { NSImage(contentsOf: url.appendingPathComponent("Contents/Resources/\($0)")) }
            ?? NSWorkspace.shared.icon(forFile: url.path)
    }

    func open() {
        // Looked up again, as an update may have moved the app since launch.
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in }
    }
}

private struct RailButton<Icon: View>: View {
    let isSelected: Bool
    let label: String
    /// Unread count, shown as a red circle on the icon's corner; hidden at 0.
    var badge = 0
    let action: () -> Void
    @ViewBuilder let icon: () -> Icon

    var body: some View {
        Button(action: action) {
            icon()
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .frame(width: 48, height: 48)
                .background(
                    isSelected ? Color.primary.opacity(0.1) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous)
                )
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        Text(badge > 99 ? "99+" : "\(badge)")
                            .font(.system(size: 10, weight: .bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, badge > 9 ? 4 : 0)
                            .frame(minWidth: 17, minHeight: 17)
                            .background(Capsule().fill(Color.red))
                            // A ring in the rail's colour separates it from the icon's highlight.
                            .overlay(Capsule().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
                            .offset(x: 4, y: -3)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
                .animation(.spring(duration: 0.25), value: badge)
                .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(badge > 0 ? "\(label), \(badge) unread" : label)
        .help(label)
    }
}

private struct GitHubIssuesView: View {
    @ObservedObject var model: GitHubIssuesModel
    @State private var columnVisibility = NavigationSplitViewVisibility.all
    @AppStorage("githubIssues.showsOther") private var showsOther = false
    @State private var issueToDelete: GitHubIssue?
    @State private var deleteError: String?

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
        } detail: {
            detail
        }
        .overlay {
            if let image = model.viewedImage {
                ImageViewer(
                    image: image,
                    close: { model.viewedImage = nil },
                    refresh: { model.refreshViewedImage() }
                )
            }
        }
        .animation(.easeOut(duration: 0.18), value: model.viewedImage)
        // An invisible item keeps the toolbar (and so the title bar's height) the same in every
        // view; without it the layout jumps when the release or new-issue view has no toolbar items.
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Color.clear.frame(width: 1, height: 1)
            }
            .sharedBackgroundVisibility(.hidden)
        }
        .frame(minWidth: 760, minHeight: 460)
        .environment(\.issuesTextScale, model.textScale)
        .onChange(of: model.selection) { _, selection in
            if selection != nil { model.isComposingIssue = false }
        }
    }

    private var sidebar: some View {
        // The header sits above the list (not over it), so issues never scroll under it.
        VStack(spacing: 0) {
            sidebarHeader
                .padding(.horizontal, 10)
            openList
        }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                footer
            }
    }

    /// Title, latest release line and compose button; clicking the title or the release line
    /// shows the release page.
    private var sidebarHeader: some View {
        HStack(alignment: .center) {
            Button {
                model.showLatestRelease()
            } label: {
                HStack(alignment: .center, spacing: 9) {
                    Image("GitHubMark")
                        .resizable()
                        .frame(width: 28, height: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Quick Search")
                            .scaledFont(13, weight: .semibold)
                        if let subtitle = releaseSubtitle {
                            Text(subtitle)
                                .scaledFont(11)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.latestRelease == nil)
            .help("Show the latest release")
            Spacer()
            Button {
                model.startNewIssue()
            } label: {
                Image(systemName: "square.and.pencil")
                    .scaledFont(14)
                    .foregroundStyle(model.isComposingIssue ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("New issue (⌘N)")
            .keyboardShortcut("n", modifiers: .command)
        }
        .padding(.horizontal, 8)
        .padding(.top, 2)
        .padding(.bottom, 8)
    }

    /// "v5.2 · 2 days ago · 422 downloads", or the running release job's progress.
    private var releaseSubtitle: String? {
        guard let release = model.latestRelease else { return nil }
        if let update = model.apkUpdates[release.id], update.isRunning { return update.status }
        if let aab = model.aabBuild, aab.isRunning { return aab.status }
        if let fdroid = model.fdroidPublish, fdroid.isRunning { return fdroid.status }
        let downloads = release.assets.map(\.downloadCount).reduce(0, +)
        var parts = [release.tagName, GitHubIssueHTML.relative(release.date)]
        if downloads > 0 { parts.append(downloads == 1 ? "1 download" : "\(downloads.formatted()) downloads") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var openList: some View {
        if let error = model.errorMessage, model.issues.isEmpty {
            MessageView(systemImage: "exclamationmark.triangle", title: "Couldn't load issues", message: error) {
                Button("Try Again") { model.refresh() }
            }
        } else if model.lastRefreshed == nil && model.issues.isEmpty && model.closedIssues.isEmpty {
            // Nothing loaded yet (no cache either): wait rather than say there are no issues.
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List(selection: $model.selection) {
                if !newIssues.isEmpty {
                    Section {
                        ForEach(newIssues) { issue in
                            IssueRow(issue: issue, isUnread: false)
                                .tag(issue.id)
                                .listRowBackground(rowBackground(for: issue, isNew: true))
                        }
                    } header: {
                        Text("Unread")
                            .background(SubtleScrollers())
                    }
                }

                Section {
                    if seenIssues.isEmpty && newIssues.isEmpty && otherIssues.isEmpty {
                        Text("No open issues.")
                            .scaledFont(12)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                            .selectionDisabled()
                    }
                    ForEach(seenIssues) { issue in
                        IssueRow(issue: issue, isUnread: model.unreadKeys.contains(issue.key))
                            .tag(issue.id)
                            .listRowBackground(rowBackground(for: issue))
                    }
                } header: {
                    Text("Issues")
                        .background(SubtleScrollers())
                }

                if !otherIssues.isEmpty {
                    Section(isExpanded: $showsOther) {
                        ForEach(otherIssues) { issue in
                            IssueRow(issue: issue, isUnread: model.unreadKeys.contains(issue.key))
                                .tag(issue.id)
                                .listRowBackground(rowBackground(for: issue))
                        }
                    } header: {
                        Text("Other · \(otherIssues.count)")
                    }
                }

                Section(isExpanded: $model.showsClosed) {
                    if closedIssues.isEmpty {
                        HStack {
                            if model.isLoadingClosed {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("No closed issues.")
                                    .scaledFont(12)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        .selectionDisabled()
                    }
                    ForEach(closedIssues) { issue in
                        IssueRow(issue: issue, isUnread: false)
                            .tag(issue.id)
                            .listRowBackground(rowBackground(for: issue))
                    }
                } header: {
                    Text("Closed · Recent Activity")
                }
            }
            .listStyle(.sidebar)
            .scrollIndicators(.never)
            // Rows glide between sections when a refresh changes what's unread or new.
            .animation(.smooth(duration: 0.28), value: listSignature)
            .contextMenu(forSelectionType: Int.self) { ids in
                if let id = ids.first, ids.count == 1,
                   let issue = (model.issues + model.closedIssues).first(where: { $0.id == id }) {
                    Button("Open on GitHub") { NSWorkspace.shared.open(issue.htmlURL) }
                    Button("Copy Link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(issue.htmlURL.absoluteString, forType: .string)
                    }
                    Divider()
                    Button("Delete…", role: .destructive) { issueToDelete = issue }
                }
            }
            .confirmationDialog(
                "Delete this issue?",
                isPresented: Binding(get: { issueToDelete != nil }, set: { if !$0 { issueToDelete = nil } }),
                presenting: issueToDelete
            ) { issue in
                Button("Delete", role: .destructive) {
                    Task {
                        do {
                            try await model.deleteIssue(issue)
                        } catch {
                            deleteError = error.localizedDescription
                        }
                    }
                }
            } message: { issue in
                Text("“\(issue.title)” will be deleted from GitHub with its comments. This can't be undone.")
            }
            .alert(
                "Couldn't delete the issue",
                isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })
            ) {
                Button("OK") { deleteError = nil }
            } message: {
                Text(deleteError ?? "")
            }
        }
    }

    /// The list's own highlight is off (see `SubtleScrollers`); selection is this soft grey instead,
    /// like an unfocused sidebar. New issues get a faint accent tint.
    @ViewBuilder
    private func rowBackground(for issue: GitHubIssue, isNew: Bool = false) -> some View {
        let fill: Color? = model.selection == issue.id
            ? Color.primary.opacity(0.1)
            : (isNew ? Color.accentColor.opacity(0.1) : nil)
        if let fill {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(fill)
                .padding(.horizontal, 10)
                .padding(.vertical, 2)
        }
    }

    /// Changes only when rows move, appear or change, not on selection.
    private var listSignature: Int {
        var hasher = Hasher()
        hasher.combine(model.issues)
        hasher.combine(model.closedIssues)
        hasher.combine(model.newKeys)
        hasher.combine(model.unreadKeys)
        return hasher.finalize()
    }

    /// Open issues never opened in Toolkit, or with comments from others since you last read them.
    private var newIssues: [GitHubIssue] {
        model.issues.filter(isUnread)
    }

    private var seenIssues: [GitHubIssue] {
        model.issues.filter { !isUnread($0) && !isOther($0) }
    }

    /// Open issues parked with one of `otherLabels`, kept out of the way under Open.
    private var otherIssues: [GitHubIssue] {
        model.issues.filter { !isUnread($0) && isOther($0) }
    }

    private func isUnread(_ issue: GitHubIssue) -> Bool {
        model.newKeys.contains(issue.key) || model.unreadKeys.contains(issue.key)
    }

    private func isOther(_ issue: GitHubIssue) -> Bool {
        GitHubIssuesModel.isOther(issue)
    }

    private var closedIssues: [GitHubIssue] { model.closedIssues }

    private var footer: some View {
        HStack(spacing: 6) {
            if model.isLoading {
                ProgressView().controlSize(.mini)
            } else if model.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(model.errorMessage ?? "")
            }
            // Re-rendered every 30 s so "x min ago" stays current.
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(footerText(now: context.date))
            }
            if !model.unreadKeys.isEmpty {
                Text("·")
                Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                Text("\(model.unreadKeys.count) unread")
            }
            Spacer()
        }
        .scaledFont(11)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .animation(.easeInOut(duration: 0.2), value: model.isLoading)
        .animation(.easeInOut(duration: 0.2), value: model.unreadKeys.count)
        .background(.bar)
    }

    private func footerText(now: Date) -> String {
        let count = model.issues.count == 1 ? "1 open" : "\(model.issues.count) open"
        guard let date = model.lastRefreshed else { return count }
        return "\(count) · Last refreshed \(Self.ago(date, now: now))"
    }

    /// "just now", "5 min ago", "2 hr ago", "3 days ago".
    private static func ago(_ date: Date, now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) hr ago" }
        let days = hours / 24
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    private enum DetailPhase: Hashable {
        case release, compose, none, loading, loaded, failed
    }

    private var detailPhase: DetailPhase {
        if model.isShowingRelease, model.latestRelease != nil { return .release }
        if model.isComposingIssue { return .compose }
        switch model.detail {
        case .none: return .none
        case .loading: return .loading
        case .loaded: return .loaded
        case .failed: return .failed
        }
    }

    private var detail: some View {
        ZStack {
            detailContent
                .id(detailPhase)
                .transition(.opacity)
        }
        // Only switching between kinds of content fades; moving between issues swaps in place.
        .animation(.easeInOut(duration: 0.18), value: detailPhase)
    }

    @ViewBuilder
    private var detailContent: some View {
        if model.isShowingRelease, let release = model.latestRelease {
            ReleaseDetail(model: model, release: release)
        } else if model.isComposingIssue {
            NewIssueForm(model: model, close: { model.isComposingIssue = false })
        } else {
            issueDetail
        }
    }

    @ViewBuilder
    private var issueDetail: some View {
        switch model.detail {
        case .none:
            MessageView(systemImage: "tray", title: "No issue selected", message: "Pick an issue to read it here.") {
                EmptyView()
            }
        case .loading:
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let message):
            MessageView(systemImage: "exclamationmark.triangle", title: "Couldn't load this issue", message: message) {
                Button("Try Again") { model.reloadDetail() }
            }
        case .loaded(let detail):
            // Not keyed by issue: reusing the web view keeps switching issues smooth.
            IssueFeed(model: model, detail: detail)
        }
    }
}

/// The latest release, pinned above the issue list. Click it to see the notes and files.
/// A release's notes and files, rendered like issue posts. The notes can be edited in place, and
/// the latest release has "Upload new APK" (see `ReleaseAPKUpdater`), "Generate AAB" (see
/// `ReleaseAABBuilder`) and "Publish to F-Droid" (see `ReleaseFDroidPublisher`).
private struct ReleaseDetail: View {
    @ObservedObject var model: GitHubIssuesModel
    let release: GitHubRelease
    @State private var editor: GitHubIssueHTML.PostEditor?
    @State private var confirmsUpdate = false
    @State private var aabRequest: GenerateAABSheet.Request?
    @State private var fdroidRequest: ReleaseFDroidPublisher.Candidate?

    var body: some View {
        IssueWebView(
            html: GitHubIssueHTML.page(
                for: release,
                isLatest: release.id == model.latestReleaseID,
                editor: editor,
                update: model.apkUpdates[release.id],
                aab: model.aabBuild,
                fdroid: model.fdroidPublish,
                fdroidCandidate: model.fdroidCandidate,
                assetCommits: model.apkCommits
            ),
            issueID: release.id,
            postCount: 0,
            insets: NSEdgeInsets(top: 8, left: 0, bottom: 0, right: 0),
            zoom: model.textScale,
            onLink: handle
        )
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: release.id) { editor = nil }
        .sheet(isPresented: $confirmsUpdate) {
            UploadAPKSheet(tag: release.tagName) { model.updateReleaseAPK(release, options: $0) }
        }
        .sheet(item: $aabRequest) { request in
            GenerateAABSheet(request: request) { model.generateAAB($0) }
        }
        .sheet(item: $fdroidRequest) { candidate in
            PublishFDroidSheet(candidate: candidate) { notes in model.publishToFDroid(candidate, notes: notes) }
        }
        .task(id: release.id) { await model.loadFDroidCandidate() }
    }

    private func handle(_ link: GitHubIssueHTML.Link) {
        switch link {
        case .image(let url, let index):
            model.viewedImage = .init(url: url, index: index, isFresh: true)
        case .editDescription:
            editor = .init(target: .description, text: release.body ?? "")
        case .saveEdit(let text):
            save(text)
        case .cancelEdit:
            editor = nil
        case .updateRelease:
            confirmsUpdate = true
        case .stopUpdateRelease:
            model.stopReleaseAPK(release)
        case .generateAAB:
            Task { aabRequest = .init(branch: await ReleaseAABBuilder.currentBranch()) }
        case .stopGenerateAAB:
            model.stopAAB()
        case .publishFDroid:
            Task { fdroidRequest = await model.prepareFDroidPublish() }
        case .stopPublishFDroid:
            model.stopFDroidPublish()
        case .dismissStatus(let job):
            model.dismissReleaseStatus(job)
        case .editComment, .deleteComment:
            break
        }
    }

    private func save(_ text: String) {
        guard var current = editor, !current.isSaving else { return }
        current.text = text
        current.isSaving = true
        current.error = nil
        editor = current
        Task {
            do {
                try await model.updateReleaseNotes(release, body: text)
                editor = nil
            } catch {
                editor?.isSaving = false
                editor?.error = error.localizedDescription
            }
        }
    }
}

/// Asks what to build before "Generate AAB" starts.
private struct GenerateAABSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        /// The branch checked out in quick-search; nil if it couldn't be read.
        let branch: String?

        var isOnFeatureBranch: Bool { branch != nil && branch != "main" }
    }

    let request: Request
    let build: (ReleaseAABBuilder.Options) -> Void
    @State private var options = ReleaseAABBuilder.Options()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Generate AAB")
                .font(.headline)

            if request.isOnFeatureBranch {
                ReleaseOptionToggle(
                    title: "Checkout to main",
                    detail: "Quick Search is on \(request.branch == "HEAD" ? "a detached commit" : request.branch ?? ""). Uncheck to build that instead.",
                    isOn: $options.checkoutMain
                )
            }
            VersionCodeToggle(
                usesCheckout: request.isOnFeatureBranch && !options.checkoutMain,
                isOn: $options.bumpVersionCode
            )

            Text("The signed AAB goes to the Desktop and the release notes to the clipboard. Uncommitted changes aren't included.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Build AAB") {
                    dismiss()
                    build(options)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
    }
}

/// Asks what else to do before "Upload new APK" starts.
private struct UploadAPKSheet: View {
    let tag: String
    let upload: (ReleaseAPKUpdater.Options) -> Void
    @State private var options = ReleaseAPKUpdater.Options()
    @State private var codes: ReleaseVersionCodes?
    @State private var isLoading = true
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Upload new APK to \(tag)")
                .font(.headline)

            ReleaseOptionToggle(
                title: "Publish a new release",
                detail: publishDetail,
                isOn: $options.publishNewRelease
            )
            ReleaseOptionToggle(
                title: "Close pending-release issues",
                detail: "Closes every open issue labeled pending-release once the APK is uploaded.",
                isOn: $options.closePendingIssues
            )

            Text(summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(options.publishNewRelease ? "Build and Publish" : "Build and Replace") {
                    dismiss()
                    upload(options)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 380)
        .task {
            codes = await ReleaseVersionCodes.load()
            isLoading = false
        }
    }

    /// "v5.5" from "v5.5-112" (or an older plain "v5.5").
    private var versionTag: String {
        String(tag.split(separator: "-", maxSplits: 1).first ?? Substring(tag))
    }

    private var publishDetail: String {
        guard let current = codes?.main else {
            return "Version code: \(isLoading ? "checking…" : "couldn't be read"). "
                + "Raises it by 1 and pushes it to main, publishes \(versionTag)-<code> with the same title, then deletes \(tag) and its tag."
        }
        return "Raises the version code from \(String(current)) to \(String(current + 1)) and pushes it to main, "
            + "publishes \(versionTag)-\(String(current + 1)) with the same title, then deletes \(tag) and its tag."
    }

    private var summary: String {
        options.publishNewRelease
            ? "Builds the latest Quick Search main and signs it with the release key. The new release's notes are main's RELEASE_NOTES.md."
            : "Builds the latest Quick Search main, signs it with the release key, and replaces the APK in \(tag) on GitHub, keeping the version code. The release notes are updated too if main's RELEASE_NOTES.md differs."
    }
}

/// "Update version code", with the current code, read from GitHub while the popup is open.
private struct VersionCodeToggle: View {
    /// Builds the commit checked out in quick-search instead of main.
    var usesCheckout = false
    @Binding var isOn: Bool
    @State private var codes: ReleaseVersionCodes?
    @State private var isLoading = true

    var body: some View {
        ReleaseOptionToggle(title: "Update version code", detail: detail, isOn: $isOn)
            .task {
                codes = await ReleaseVersionCodes.load()
                isLoading = false
            }
    }

    private var detail: String {
        guard let codes, let current = usesCheckout ? codes.checkout : codes.main else {
            return "Current version code: \(isLoading ? "checking…" : "couldn't be read").\n"
                + "Increases it by 1, then commits and pushes the change to main."
        }
        // A branch can be behind main; the build continues from the higher code.
        return "Current version code: \(String(current)).\n"
            + "Changes it to \(String(max(current, codes.main) + 1)), then commits and pushes the change to main."
    }
}

private struct ReleaseOptionToggle: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }
}

/// Shows exactly what "Publish to F-Droid" is about to send.
private struct PublishFDroidSheet: View {
    let candidate: ReleaseFDroidPublisher.Candidate
    /// Gets the notes to send as the changelog, edited or not.
    let publish: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var notes: String

    init(candidate: ReleaseFDroidPublisher.Candidate, publish: @escaping (String) -> Void) {
        self.candidate = candidate
        self.publish = publish
        _notes = State(initialValue: candidate.notes)
    }

    /// F-Droid cuts off longer changelogs.
    private static let changelogLimit = 500

    private var trimmedNotes: String { notes.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Publish to F-Droid")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                row("Version", candidate.version)
                row("Version code", candidate.versionCode)
                row("Tag", candidate.tag)
                row("Commit", "main @ \(candidate.commit.prefix(9))")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Release notes")
                    .foregroundStyle(.secondary)
                TextEditor(text: $notes)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 170)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                if trimmedNotes.count > Self.changelogLimit {
                    Text("\(trimmedNotes.count) characters. F-Droid cuts changelogs off at \(Self.changelogLimit).")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Text("Test-builds the F-Droid version, then pushes the changelog and the tag to GitHub. A published tag can't be reused for another build.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Publish") {
                    let sent = trimmedNotes
                    dismiss()
                    publish(sent)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedNotes.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }
}

private struct IssueRow: View {
    let issue: GitHubIssue
    let isUnread: Bool

    /// The one label still worth seeing in the list, while the issue is open.
    private var agentReady: GitHubLabel? {
        guard issue.isOpen else { return nil }
        return issue.labels.first { $0.name.lowercased() == "agent-ready" }
    }

    /// Issues you opened show "Me" instead of your login: the repository is yours.
    private var isMine: Bool {
        let owner = GitHubIssuesAPI.repository.split(separator: "/").first.map(String.init) ?? ""
        return issue.user.login.caseInsensitiveCompare(owner) == .orderedSame
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(issue.title)
                .scaledFont(13, weight: isUnread ? .semibold : .medium)
                .lineLimit(2)
                .lineSpacing(1.5)
                .foregroundStyle(.primary.opacity(isUnread ? 0.9 : 0.78))

            HStack(spacing: 5) {
                if isMine {
                    RowTag(text: "Me", color: .secondary)
                } else {
                    Text(issue.user.login)
                }
                if let agentReady {
                    RowTag(text: agentReady.name, color: Color(githubHex: agentReady.color) ?? .secondary)
                }
                Spacer(minLength: 4)
                if issue.comments > 0 {
                    Label("\(issue.comments)", systemImage: "bubble.left")
                        .labelStyle(.titleAndIcon)
                        .imageScale(.small)
                }
                Text(shortAge(issue.createdAt))
                    .monospacedDigit()
                if isUnread {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .help("New comments")
                }
            }
            .scaledFont(11)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(.vertical, 7)
    }

    private func shortAge(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        switch seconds {
        case ..<3600: return "\(max(1, Int(seconds / 60)))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(86_400 * 30): return "\(Int(seconds / 86_400))d"
        case ..<(86_400 * 365): return "\(Int(seconds / (86_400 * 30)))mo"
        default: return "\(Int(seconds / (86_400 * 365)))y"
        }
    }
}

/// A small capsule beside the author in an issue row.
private struct RowTag: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .scaledFont(10, weight: .medium)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Capsule().fill(color.opacity(0.18)))
    }
}

// MARK: - Detail

/// The issue and its comments, rendered from GitHub's HTML, with the issue header floating above
/// and the comment box below. The web view has to fill the whole pane by itself: next to other
/// views it makes the split view taller than the window, pushing everything off screen.
/// Its content insets keep the posts clear of the two floating bars.
private struct IssueFeed: View {
    @ObservedObject var model: GitHubIssuesModel
    let detail: GitHubIssuesModel.Detail
    /// The pane's width, to line the toolbar badge up with the centred column below it.
    @State private var paneWidth: CGFloat = 0

    /// Where the posts view, the header's bottom and the comment bar's top are, in window terms:
    /// the posts get exactly the room the two floating bars cover.
    @State private var webFrame: CGRect = .zero
    @State private var headerBottom: CGFloat = 0
    @State private var composerTop: CGFloat = 0
    /// The post being edited in place, if any.
    @State private var editor: GitHubIssueHTML.PostEditor?
    @State private var commentToDelete: GitHubComment?
    @State private var actionError: String?
    @State private var closeError: String?
    /// Goes up each time the comment box should offer the existing-feature reply.
    @State private var replyRequest = 0
    /// The page is rebuilt only when what it shows changes, not on every layout pass
    /// (resizing the window re-renders this view each frame).
    @State private var pageMemo = PageMemo()

    final class PageMemo {
        struct Key: Equatable {
            let issueID: Int
            let body: String?
            let commentIDs: [Int]
            let commentBodies: [String?]
            let previouslySeen: Date
            let viewer: String?
            let editor: GitHubIssueHTML.PostEditor?
            /// Keeps "5 minutes ago" current.
            let minute: Int
        }

        private var key: Key?
        private var html = ""

        func page(for detail: GitHubIssuesModel.Detail, editor: GitHubIssueHTML.PostEditor?) -> String {
            let key = Key(
                issueID: detail.issue.id,
                body: detail.body.bodyHTML,
                commentIDs: detail.comments.map(\.id),
                commentBodies: detail.comments.map(\.bodyHTML),
                previouslySeen: detail.previouslySeen,
                viewer: detail.viewerLogin,
                editor: editor,
                // Not while editing: rebuilding the page would reset the text being typed.
                minute: editor == nil ? Int(Date().timeIntervalSince1970 / 60) : 0
            )
            if key != self.key {
                self.key = key
                html = GitHubIssueHTML.page(for: detail, editor: editor)
            }
            return html
        }
    }

    var body: some View {
        IssueWebView(
            html: pageMemo.page(for: detail, editor: editor),
            issueID: detail.issue.id,
            postCount: detail.comments.count,
            insets: NSEdgeInsets(
                top: max(0, headerBottom - webFrame.minY),
                left: 0,
                bottom: composerTop > 0 ? max(0, webFrame.maxY - composerTop) : 0,
                right: 0
            ),
            zoom: model.textScale,
            onLink: handle
        )
        // Not the leading edge: the floating sidebar sits there.
        .ignoresSafeArea(edges: [.top, .bottom])
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { webFrame = $0 }
        .onChange(of: detail.issue.id) {
            editor = nil
            commentToDelete = nil
        }
        // Same colour as the header and comment bar, so posts sit on one plain surface.
        .background(Color(nsColor: .windowBackgroundColor))
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { paneWidth = $0 }
        .overlay(alignment: .top) {
            IssueHeader(
                model: model,
                detail: detail,
                onExistingFeature: { replyRequest += 1 },
                onCloseError: { closeError = $0 }
            )
                .id(detail.issue.id)
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                // Leaves room for the badge row, which sits in the toolbar.
                .padding(.top, 15)
                .padding(.bottom, 12)
                .background(Color(nsColor: .windowBackgroundColor))
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { headerBottom = $0 }
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 0) {
                CommentComposer(
                    model: model, issue: detail.issue, participants: detail.participants,
                    existingFeatureReplyRequest: replyRequest
                )
                    .id(detail.issue.id)
            }
            .background(Color(nsColor: .windowBackgroundColor))
            .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minY }) { composerTop = $0 }
            .ignoresSafeArea(edges: .bottom)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                IssueStateRow(model: model, detail: detail, leading: 29 + max(0, (paneWidth - 924) / 2))
            }
            .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .primaryAction) {
                IssueStateActions(model: model, detail: detail)
                    .id(detail.issue.id)
            }
        }
        .confirmationDialog(
            "Delete this comment?",
            isPresented: Binding(get: { commentToDelete != nil }, set: { if !$0 { commentToDelete = nil } }),
            presenting: commentToDelete
        ) { comment in
            Button("Delete", role: .destructive) {
                Task {
                    do {
                        try await model.deleteComment(comment, on: detail.issue)
                    } catch {
                        actionError = error.localizedDescription
                    }
                }
            }
        } message: { comment in
            Text("\(comment.user.login)'s comment will be deleted on GitHub. This can't be undone.")
        }
        .alert(
            "Couldn't delete the comment",
            isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })
        ) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .alert(
            "Label saved, but the issue couldn't be closed",
            isPresented: Binding(get: { closeError != nil }, set: { if !$0 { closeError = nil } })
        ) {
            Button("OK") { closeError = nil }
        } message: {
            Text(closeError ?? "")
        }
    }

    private func save(_ text: String) {
        guard var current = editor, !current.isSaving else { return }
        current.text = text
        current.isSaving = true
        current.error = nil
        editor = current
        let issue = detail.issue
        let target = current.target
        let comment: GitHubComment? = if case .comment(let id) = target {
            detail.comments.first { $0.id == id }
        } else {
            nil
        }
        // The edit shows at once; if GitHub refuses it, the editor comes back with the text.
        editor = nil
        Task {
            do {
                if let comment {
                    try await model.updateComment(comment, on: issue, body: text)
                } else {
                    try await model.updateDescription(text, on: issue)
                }
            } catch {
                guard editor == nil, model.selectedIssue?.id == issue.id else { return }
                editor = .init(target: target, text: text, error: error.localizedDescription)
            }
        }
    }

    private func handle(_ link: GitHubIssueHTML.Link) {
        switch link {
        case .image(let url, let index):
            model.viewedImage = GitHubIssuesModel.ViewedImage(url: url, index: index)
        case .editDescription:
            editor = .init(target: .description, text: detail.body.body ?? "")
        case .editComment(let id):
            guard let comment = detail.comments.first(where: { $0.id == id }) else { return }
            editor = .init(target: .comment(id: id), text: comment.body ?? "")
        case .saveEdit(let text):
            save(text)
        case .cancelEdit:
            editor = nil
        case .deleteComment(let id):
            commentToDelete = detail.comments.first { $0.id == id }
        case .updateRelease, .stopUpdateRelease, .generateAAB, .stopGenerateAAB,
             .publishFDroid, .stopPublishFDroid, .dismissStatus:
            break
        }
    }
}

/// An attached image shown large over the window. Click outside it, press Esc, or use × to close.
private struct ImageViewer: View {
    let image: GitHubIssuesModel.ViewedImage
    let close: () -> Void
    /// GitHub's signed image links expire after a few minutes. On a failed load this gets a fresh
    /// link (once) by reloading the issue, and the viewer shows the image again.
    let refresh: () -> Void
    /// The pointer is on the picture, which shows Copy and Download in its corner.
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Color.black.opacity(0.82)
                .ignoresSafeArea()
                .onTapGesture(perform: close)

            AsyncImage(url: image.url) { phase in
                switch phase {
                case .success(let picture):
                    let source = image.url
                    picture
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(alignment: .topTrailing) {
                            MediaHoverButtons(
                                copy: { await IssueVideoWebView.perform(.copy, kind: .image, source: source) },
                                download: { await IssueVideoWebView.perform(.download, kind: .image, source: source) }
                            )
                            .padding(10)
                            .opacity(isHovered ? 1 : 0)
                            .animation(.easeOut(duration: 0.12), value: isHovered)
                        }
                        .onHover { isHovered = $0 }
                        .shadow(radius: 24)
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                case .failure where !image.isFresh:
                    ProgressView().controlSize(.large).tint(.white)
                        .onAppear(perform: refresh)
                case .failure:
                    Label("Couldn't load the image", systemImage: "photo")
                        .foregroundStyle(.white.opacity(0.8))
                default:
                    ProgressView().controlSize(.large).tint(.white)
                }
            }
            .transaction { $0.animation = .easeOut(duration: 0.2) }
            .id(image.url)
            .padding(.horizontal, 60)
            .padding(.vertical, 56)
        }
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark")
                    .scaledFont(13, weight: .bold)
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(.white.opacity(0.18)))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close (Esc)")
            .padding(.top, 60)
            .padding(.trailing, 20)
        }
        .transition(.opacity)
    }
}

/// Shows the issue's posts with page JavaScript off. The page's own action and image links
/// go to `onLink`; every other link opens in the default browser.
private struct IssueWebView: NSViewRepresentable {
    let html: String
    let issueID: Int
    let postCount: Int
    let insets: NSEdgeInsets
    let zoom: CGFloat
    let onLink: (GitHubIssueHTML.Link) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.setURLSchemeHandler(GitHubIssueImageCache.shared, forURLScheme: GitHubIssueImageCache.scheme)
        // Inline predictions compute a suggestion on every key, which holds typed characters
        // back until you pause in the inline editor.
        configuration.allowsInlinePredictions = false
        let webView = IssueVideoWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        // Set explicitly so WebKit doesn't add its own room for the toolbar on top of the page padding.
        webView.obscuredContentInsets = NSEdgeInsetsZero
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        // Room for the floating header and comment bar is page padding, not an obscured inset:
        // an inset makes macOS draw an edge line, and padding lets posts scroll under the blur.
        let coordinator = context.coordinator
        coordinator.onLink = onLink
        if webView.pageZoom != zoom { webView.pageZoom = zoom }
        if coordinator.topPadding != insets.top || coordinator.bottomPadding != insets.bottom || coordinator.zoom != zoom {
            coordinator.topPadding = insets.top
            coordinator.bottomPadding = insets.bottom
            coordinator.zoom = zoom
            coordinator.applyPadding(to: webView)
        }
        guard coordinator.loadedHTML != html else { return }
        // A new comment on the same issue: jump to it once the page reloads.
        coordinator.scrollsToEndOnLoad = coordinator.issueID == issueID && postCount > coordinator.postCount
        let isSameIssue = coordinator.issueID == issueID
        coordinator.loadedHTML = html
        coordinator.issueID = issueID
        coordinator.postCount = postCount
        // The page starts with the header's room already in it, so the posts don't jump after loading.
        var padded = html.replacingOccurrences(
            of: "</head>",
            with: "<style>body { \(coordinator.layoutCSS) }</style></head>"
        )
        // Only a newly opened issue eases its posts in.
        if isSameIssue { padded = padded.replacingOccurrences(of: "<body>", with: "<body class=\"settled\">") }
        let load = { webView.loadHTMLString(padded, baseURL: URL(string: "https://github.com/")) }
        guard isSameIssue, !coordinator.scrollsToEndOnLoad else {
            load()
            return
        }
        // Same issue, new content (opening the editor, a save, a deletion): swap the body in place.
        // A full reload fetches every avatar and image again, which makes Edit slow to open.
        guard let body = Self.bodyContent(of: html), let literal = Self.jsStringLiteral(body) else {
            webView.evaluateJavaScript("window.scrollY", in: nil, in: .defaultClient) { result in
                coordinator.restoreScrollY = (try? result.get()) as? Double
                load()
            }
            return
        }
        let script = """
        { const y = window.scrollY; document.body.classList.add('settled'); document.body.innerHTML = \(literal); window.scrollTo(0, y); }
        \(Coordinator.fitEditorScript)
        """
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            if case .failure = result { load() }
        }
    }

    /// What's between `<body>` and `</body>`.
    private static func bodyContent(of html: String) -> String? {
        guard let start = html.range(of: "<body>"), let end = html.range(of: "</body>", options: .backwards),
              start.upperBound <= end.lowerBound
        else { return nil }
        return String(html[start.upperBound..<end.lowerBound])
    }

    private static func jsStringLiteral(_ text: String) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loadedHTML: String?
        var issueID: Int?
        var postCount = 0
        var scrollsToEndOnLoad = false
        var onLink: ((GitHubIssueHTML.Link) -> Void)?
        var restoreScrollY: Double?
        var topPadding: CGFloat = 0
        var bottomPadding: CGFloat = 0
        var zoom: CGFloat = 1

        /// Page zoom scales CSS pixels, so the page's room for the bars, side margins and column
        /// width are divided by it to stay lined up with the (unzoomed) header and comment bar.
        var layoutCSS: String {
            func px(_ points: CGFloat) -> String { String(format: "%.2fpx", points / zoom) }
            return "padding: \(px(topPadding + 4)) \(px(32)) \(px(bottomPadding + 20)); max-width: \(px(924));"
        }

        /// Runs in the app's own script world, which works with page JavaScript off.
        func applyPadding(to webView: WKWebView) {
            let script = "document.body && (document.body.style.cssText = '\(layoutCSS)')"
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Copy and Download over an image or video.
            if let url = navigationAction.request.url, url.scheme == GitHubIssueHTML.mediaScheme {
                decisionHandler(.cancel)
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                guard navigationAction.targetFrame?.isMainFrame == true,
                      let action = url.host.flatMap(IssueVideoWebView.MediaAction.init(rawValue:)),
                      let kind = items.first(where: { $0.name == "kind" })?.value.flatMap(IssueVideoWebView.MediaKind.init(rawValue:)),
                      let source = items.first(where: { $0.name == "src" })?.value.flatMap(URL.init(string:))
                else { return }
                Self.markMediaButton(url, state: "busy", in: webView)
                Task { @MainActor [weak webView] in
                    let worked = await IssueVideoWebView.perform(action, kind: kind, source: source)
                    guard let webView else { return }
                    Self.markMediaButton(url, state: worked ? "done" : "failed", in: webView)
                }
                return
            }
            // The page's own links (including the inline editor's form submit) stay in the app.
            if let url = navigationAction.request.url, let link = GitHubIssueHTML.Link(url) {
                onLink?(link)
                decisionHandler(.cancel)
                return
            }
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        /// Shows a media button as working (`busy`), or a checkmark (`done`) or red (`failed`) for a moment.
        private static func markMediaButton(_ url: URL, state: String, in webView: WKWebView) {
            guard let data = try? JSONSerialization.data(withJSONObject: url.absoluteString, options: .fragmentsAllowed),
                  let href = String(data: data, encoding: .utf8)
            else { return }
            let script = """
            document.querySelectorAll('a.media-button').forEach(a => {
              if (a.href !== \(href)) return;
              a.classList.remove('busy', 'done', 'failed');
              a.classList.add('\(state)');
              clearTimeout(a.markTimer);
              if ('\(state)' !== 'busy') a.markTimer = setTimeout(() => a.classList.remove('\(state)'), 1400);
            });
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }

        /// The inline editor fits its text when it opens, then only grows. Resizing changes the
        /// height of the whole page, so shrinking on every Backspace (or measuring on every key)
        /// made editing lag on long issues.
        static let fitEditorScript = """
        document.querySelectorAll('.editor textarea').forEach(t => {
          t.style.height = t.scrollHeight + 'px';
          t.addEventListener('input', () => {
            if (t.scrollHeight > t.clientHeight) t.style.height = t.scrollHeight + 'px';
          });
          if (!t.disabled) { t.focus({ preventScroll: true }); t.setSelectionRange(t.value.length, t.value.length); }
        });
        """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            applyPadding(to: webView)
            webView.evaluateJavaScript(Self.fitEditorScript, in: nil, in: .defaultClient) { _ in }
            if let y = restoreScrollY {
                restoreScrollY = nil
                webView.evaluateJavaScript("window.scrollTo(0, \(y))", in: nil, in: .defaultClient) { _ in }
            }
            guard scrollsToEndOnLoad else { return }
            scrollsToEndOnLoad = false
            // Runs in the app's own script world, which works with page JavaScript off.
            webView.evaluateJavaScript(
                "window.scrollTo(0, document.body.scrollHeight)", in: nil, in: .defaultClient
            ) { _ in }
        }
    }
}

private struct Avatar: View {
    let user: GitHubUser
    let size: CGFloat

    var body: some View {
        AsyncImage(url: user.avatarURL.flatMap { URL(string: $0.absoluteString + "&s=\(Int(size * 2))") }) { image in
            image.resizable()
        } placeholder: {
            Color.secondary.opacity(0.2)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// [Open] #12 · someone opened 2 days ago, in the toolbar, lined up with the title.
private struct IssueStateRow: View {
    @ObservedObject var model: GitHubIssuesModel
    let detail: GitHubIssuesModel.Detail
    /// Lines the badge up with the title below it.
    let leading: CGFloat
    /// The issue whose link was just copied, which shows a checkmark for a moment.
    @State private var copiedIssueID: Int?

    var body: some View {
        HStack(spacing: 8) {
            IssueStateBadge(detail: detail)
            Button(action: copyLink) {
                Text("#\(detail.issue.number)")
                    .scaledFont(12, weight: .medium)
                    .foregroundStyle(.secondary)
                    .opacity(isCopied ? 0 : 1)
                    .overlay {
                        if isCopied {
                            Image(systemName: "checkmark")
                                .scaledFont(11, weight: .bold)
                                .foregroundStyle(.green)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Copy issue link")
            .accessibilityLabel("Copy link to issue \(detail.issue.number)")
            Text("·")
                .foregroundStyle(.tertiary)
            Text("\(detail.issue.user.login) opened \(GitHubIssueHTML.relative(detail.issue.createdAt))")
                .scaledFont(12)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.leading, leading)
        .task(id: copiedIssueID) {
            guard copiedIssueID != nil else { return }
            try? await Task.sleep(for: .seconds(1.2))
            if !Task.isCancelled { copiedIssueID = nil }
        }
    }

    private var isCopied: Bool { copiedIssueID == detail.issue.id }

    private func copyLink() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(detail.issue.htmlURL.absoluteString, forType: .string)
        copiedIssueID = detail.issue.id
    }
}

/// A menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func run() { handler() }
}

/// The Open / Closed / Not Planned badge. Changing it is done with the toolbar buttons.
private struct IssueStateBadge: View {
    let detail: GitHubIssuesModel.Detail

    private var isNotPlanned: Bool { !detail.isOpen && detail.body.stateReason == "not_planned" }

    private var title: String {
        detail.isOpen ? "Open" : (isNotPlanned ? "Not Planned" : "Closed")
    }

    private var color: Color {
        if detail.isOpen { return Color(red: 0.12, green: 0.53, blue: 0.24) }
        return isNotPlanned ? Color(white: 0.45) : Color(red: 0.51, green: 0.31, blue: 0.87)
    }

    var body: some View {
        Text(title)
            .scaledFont(11, weight: .semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(Capsule().fill(color))
            .fixedSize()
    }
}

/// The two ways the issue can go from its current state, as toolbar buttons:
/// open → Done, Not Planned; done → Reopen, Not Planned; not planned → Reopen, Done.
private struct IssueStateActions: View {
    @ObservedObject var model: GitHubIssuesModel
    let detail: GitHubIssuesModel.Detail

    private struct Action: Identifiable {
        let title: String
        let symbol: String
        let open: Bool
        let reason: String?
        var id: String { title }
    }

    private static let reopen = Action(title: "Reopen", symbol: "arrow.uturn.backward.circle", open: true, reason: nil)
    private static let done = Action(title: "Done", symbol: "checkmark.circle", open: false, reason: "completed")
    private static let notPlanned = Action(title: "Not Planned", symbol: "nosign", open: false, reason: "not_planned")

    private var actions: [Action] {
        if detail.isOpen { return [Self.done, Self.notPlanned] }
        if detail.body.stateReason == "not_planned" { return [Self.reopen, Self.done] }
        return [Self.reopen, Self.notPlanned]
    }

    @State private var saving: String?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 8) {
            ForEach(actions) { action in
                if action.id != actions.first?.id {
                    Divider().frame(height: 16)
                }
                Button {
                    change(action)
                } label: {
                    HStack(spacing: 6) {
                        if saving == action.id {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: action.symbol)
                        }
                        Text(action.title)
                    }
                    .padding(.horizontal, 4)
                }
                .disabled(saving != nil)
            }
        }
        .alert("Couldn't change the issue", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func change(_ action: Action) {
        saving = action.id
        Task {
            do {
                try await model.setState(open: action.open, reason: action.reason, on: detail.issue)
            } catch {
                self.error = error.localizedDescription
            }
            saving = nil
        }
    }
}

private struct IssueHeader: View {
    @ObservedObject var model: GitHubIssuesModel
    let detail: GitHubIssuesModel.Detail
    let onExistingFeature: () -> Void
    let onCloseError: (String) -> Void
    @State private var isEditingTitle = false
    @State private var titleDraft = ""
    @State private var isSavingTitle = false
    @State private var titleError: String?
    @FocusState private var titleFocused: Bool

    private var issue: GitHubIssue { detail.issue }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // The badge row lives in the toolbar (IssueFeed); this keeps its space.
            Color.clear.frame(height: 20)

            if isEditingTitle {
                titleEditor
            } else {
                Text(issue.title)
                    .scaledFont(22, weight: .semibold)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .onTapGesture { startEditingTitle() }
                    .help("Click to edit the title")
            }

            if detail.isOpen {
                LabelToggleRow(
                    model: model, issue: issue,
                    onExistingFeature: onExistingFeature, onCloseError: onCloseError
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.bottom, 0)
    }


    private var titleEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("Title", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .scaledFont(22, weight: .semibold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.6)))
                    .focused($titleFocused)
                    .disabled(isSavingTitle)
                    .onSubmit(saveTitle)
                    .onExitCommand(perform: cancelEditingTitle)
                if isSavingTitle {
                    ProgressView().controlSize(.small)
                }
                Button(action: saveTitle) {
                    Image(systemName: "checkmark")
                        .scaledFont(12, weight: .bold)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.accentColor))
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .help("Save title (Return)")
                .disabled(isSavingTitle || titleDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button(action: cancelEditingTitle) {
                    Image(systemName: "xmark")
                        .scaledFont(12, weight: .bold)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.primary.opacity(0.1)))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel (Esc)")
                .disabled(isSavingTitle)
            }
            if let titleError {
                Text(titleError)
                    .scaledFont(11)
                    .foregroundStyle(.red)
            }
        }
    }

    private func startEditingTitle() {
        titleDraft = issue.title
        titleError = nil
        isEditingTitle = true
        titleFocused = true
    }

    private func cancelEditingTitle() {
        isEditingTitle = false
        titleError = nil
    }

    private func saveTitle() {
        let title = titleDraft.trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty, !isSavingTitle else { return }
        guard title != issue.title else {
            cancelEditingTitle()
            return
        }
        isSavingTitle = true
        titleError = nil
        // The title shows at once; if GitHub refuses it, editing opens again with the error.
        isEditingTitle = false
        Task {
            do {
                try await model.updateTitle(title, on: issue)
            } catch {
                titleDraft = title
                titleError = error.localizedDescription
                isEditingTitle = true
            }
            isSavingTitle = false
        }
    }
}

/// Every repository label, in two fixed groups (each wraps when the pane is narrow). Tap a label
/// to add it to the issue or remove it; changes save together shortly after the last tap.
/// Adding `existing-feature` saves right away, closes the issue as not planned and fills in a reply to send.
private struct LabelToggleRow: View {
    @ObservedObject var model: GitHubIssuesModel
    let issue: GitHubIssue
    let onExistingFeature: () -> Void
    /// This row goes away when the issue closes, so a failure is shown by the parent.
    let onCloseError: (String) -> Void

    private static let existingFeature = "existing-feature"

    /// Labels picked but not saved yet; nil when nothing is pending.
    @State private var draft: Set<String>?
    @State private var draftIssue: GitHubIssue?
    @State private var saveTask: Task<Void, Never>?
    @State private var isSaving = false
    @State private var error: String?

    /// How long to wait after the last tap before saving, so several changes go in one request.
    private static let saveDelay: Duration = .seconds(1.5)

    private var selectedNames: Set<String> { draft ?? Set(issue.labels.map(\.name)) }

    /// Repository labels, plus any on the issue that the repository list doesn't have.
    private var labels: [GitHubLabel] {
        let known = Set(model.availableLabels.map(\.name))
        return model.availableLabels + issue.labels.filter { !known.contains($0.name) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.availableLabels.isEmpty, model.labelsError == nil {
                ProgressView().controlSize(.mini)
            }
            LabelChipGrid(labels: labels, selected: selectedNames) { label, isOn in
                toggle(label, isOn: isOn)
            }
            if isSaving {
                HStack(spacing: 5) {
                    ProgressView().controlSize(.mini)
                    Text("Saving labels…")
                        .scaledFont(11)
                        .foregroundStyle(.secondary)
                }
            }
            if let error {
                Text(error)
                    .scaledFont(11)
                    .foregroundStyle(.red)
                    .lineLimit(1)
            }
        }
        .task { await model.loadLabelsIfNeeded() }
        // Don't lose pending changes when switching issues or closing the window.
        .onChange(of: issue.id) { saveNow() }
        .onDisappear { saveNow() }
    }

    private func toggle(_ label: GitHubLabel, isOn: Bool) {
        var names = selectedNames
        if isOn { names.remove(label.name) } else { names.insert(label.name) }
        draft = names
        draftIssue = issue
        error = nil
        saveTask?.cancel()
        if !isOn, label.name.lowercased() == Self.existingFeature {
            saveNow(closing: true)
            onExistingFeature()
            return
        }
        saveTask = Task {
            try? await Task.sleep(for: Self.saveDelay)
            guard !Task.isCancelled else { return }
            saveNow()
        }
    }

    /// `closing` also closes the issue as not planned, once the labels are saved.
    private func saveNow(closing: Bool = false) {
        saveTask?.cancel()
        saveTask = nil
        guard let names = draft, let target = draftIssue else { return }
        draft = nil
        draftIssue = nil
        guard names != Set(target.labels.map(\.name)) else { return }
        let ordered = labels.map(\.name).filter { names.contains($0) }
        isSaving = true
        Task {
            do {
                try await model.setLabels(ordered, on: target)
                if closing {
                    do {
                        try await model.setState(open: false, reason: "not_planned", on: target)
                    } catch {
                        onCloseError(error.localizedDescription)
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
            isSaving = false
        }
    }
}

/// Every label as a tap-to-toggle chip: kinds of issue on the first line, status labels on the second.
private struct LabelChipGrid: View {
    let labels: [GitHubLabel]
    let selected: Set<String>
    let toggle: (GitHubLabel, _ isOn: Bool) -> Void

    /// Kinds of issue first; status labels second. Labels not listed go at the end of the second group.
    private static let firstGroup = ["feature", "enhancement", "bug", "question", "other"]
    private static let secondGroup = ["pending-release", "agent-ready", "evidence required / invalid", "need-more-info", "existing-feature", "low-priority"]
    private static let hidden: Set<String> = ["wontfix"]

    private var groups: [[GitHubLabel]] {
        func ordered(_ names: [String]) -> [GitHubLabel] {
            names.compactMap { name in labels.first { $0.name.lowercased() == name } }
        }
        let listed = Set(Self.firstGroup + Self.secondGroup)
        let rest = labels.filter { !listed.contains($0.name.lowercased()) && !Self.hidden.contains($0.name.lowercased()) }
        return [ordered(Self.firstGroup), ordered(Self.secondGroup) + rest].filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                FlowLayout(spacing: 6) {
                    ForEach(group) { label in
                        let isOn = selected.contains(label.name)
                        Button {
                            toggle(label, isOn)
                        } label: {
                            LabelToggleChip(label: label, isOn: isOn, isSaving: false)
                        }
                        .buttonStyle(.plain)
                        .help(isOn ? "Remove \(label.name)" : "Add \(label.name)")
                    }
                }
            }
        }
    }
}

/// A new issue in the detail pane. Nothing reaches GitHub until you press Create.
private struct NewIssueForm: View {
    @ObservedObject var model: GitHubIssuesModel
    let close: () -> Void

    @State private var title = ""
    @State private var description = ""
    @State private var labels: Set<String> = []
    @State private var isCreating = false
    @State private var error: String?
    @FocusState private var titleFocused: Bool

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The title without its kind prefixes, if it has any.
    private var titleWithoutPrefix: String { GitHubIssueKind.strippingPrefix(title) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("New Issue")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(.secondary)

                TextField("Title", text: $title)
                    .textFieldStyle(.plain)
                    .scaledFont(20, weight: .semibold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.05)))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(titleFocused ? 0.22 : 0.08)))
                    .focused($titleFocused)

                if model.availableLabels.isEmpty, model.labelsError == nil {
                    ProgressView().controlSize(.mini)
                }
                LabelChipGrid(labels: model.availableLabels, selected: labels, toggle: toggle)

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $description)
                        .scaledFont(13)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                    if description.isEmpty {
                        Text("Description")
                            .scaledFont(13)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .frame(minHeight: 220)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))

                HStack(spacing: 8) {
                    if let error {
                        Text(error)
                            .scaledFont(11)
                            .foregroundStyle(.red)
                            .lineLimit(2)
                    }
                    Spacer()
                    if isCreating {
                        ProgressView().controlSize(.small)
                    }
                    Button("Cancel", action: close)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isCreating)
                    Button("Create Issue", action: create)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.return, modifiers: .command)
                        .disabled(titleWithoutPrefix.isEmpty || isCreating)
                }
            }
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
            .padding(.vertical, 16)
        }
        .scrollIndicators(.never)
        .task { await model.loadLabelsIfNeeded() }
        .onAppear { titleFocused = true }
    }

    /// Picking kind labels puts their prefixes on the title, e.g. "[Enhancement] [Bug] ...".
    private func toggle(_ label: GitHubLabel, isOn: Bool) {
        if isOn { labels.remove(label.name) } else { labels.insert(label.name) }
        title = GitHubIssueKind.title(title, kinds: GitHubIssueKind.kinds(of: Array(labels)))
    }

    private func create() {
        guard !titleWithoutPrefix.isEmpty, !isCreating else { return }
        isCreating = true
        error = nil
        let ordered = model.availableLabels.map(\.name).filter { labels.contains($0) }
        Task {
            do {
                try await model.createIssue(title: trimmedTitle, body: description, labels: ordered)
                close()
            } catch {
                self.error = error.localizedDescription
            }
            isCreating = false
        }
    }
}

/// Lays children out left to right, starting a new line when the next one doesn't fit.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let width = rows.map { $0.width }.max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(0, rows.count - 1))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if needed > width, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}

struct LabelToggleChip: View {
    let label: GitHubLabel
    let isOn: Bool
    let isSaving: Bool

    var body: some View {
        let color = Color(githubHex: label.color) ?? .secondary
        HStack(spacing: 5) {
            if isSaving {
                ProgressView().controlSize(.mini).frame(width: 7, height: 7)
            } else if isOn {
                Image(systemName: "checkmark")
                    .scaledFont(8, weight: .heavy)
                    .foregroundStyle(color)
            } else {
                // Off: a quiet outline with a colour dot, like the Gmail labels.
                Circle().fill(color).frame(width: 6, height: 6)
            }
            Text(label.name)
                .scaledFont(11, weight: isOn ? .semibold : .medium)
                .foregroundStyle(isOn ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 3.5)
        .background(Capsule().fill(isOn ? color.opacity(0.24) : Color.clear))
        .overlay(Capsule().strokeBorder(isOn ? color.opacity(0.6) : Color.primary.opacity(0.14), lineWidth: 1))
        .contentShape(Capsule())
    }
}

/// Comment box. Typing "@" suggests people from the thread: a lone suggestion goes in right away;
/// otherwise Up/Down pick one and Return (or Tab, or a click) inserts it.
private struct CommentComposer: View {
    @ObservedObject var model: GitHubIssuesModel
    let issue: GitHubIssue
    let participants: [GitHubUser]
    /// A change fills in the existing-feature reply (never sent automatically) and focuses the box.
    let existingFeatureReplyRequest: Int

    private static let existingFeatureReply = "You can already do this."

    @State private var text = ""
    @State private var isPosting = false
    @State private var error: String?
    @State private var textHeight: CGFloat = 0
    @State private var highlightedSuggestion = 0
    @FocusState private var isFocused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The "@partial" word at the end of the text, if you're typing one.
    private var mention: (start: String.Index, query: String)? {
        let start = text.lastIndex(where: { $0.isWhitespace }).map { text.index(after: $0) } ?? text.startIndex
        let word = text[start...]
        guard word.hasPrefix("@") else { return nil }
        return (start, String(word.dropFirst()).lowercased())
    }

    private var suggestions: [GitHubUser] {
        guard let mention else { return [] }
        return Array(participants.filter { user in
            let login = user.login.lowercased()
            return login != mention.query && (mention.query.isEmpty || login.hasPrefix(mention.query))
        }.prefix(6))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !suggestions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.login) { index, user in
                        let isHighlighted = index == highlightedSuggestion
                        Button {
                            insert(user)
                        } label: {
                            HStack(spacing: 5) {
                                Avatar(user: user, size: 16)
                                Text("@\(user.login)")
                                    .scaledFont(12, weight: .medium)
                            }
                            .padding(.leading, 4)
                            .padding(.trailing, 9)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(isHighlighted ? Color.accentColor.opacity(0.25) : Color.primary.opacity(0.07)))
                            .overlay(Capsule().strokeBorder(isHighlighted ? Color.accentColor.opacity(0.6) : Color.clear))
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .scaledFont(13)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .focused($isFocused)
                        .disabled(isPosting)
                        .onKeyPress(.tab) {
                            guard let user = highlightedUser else { return .ignored }
                            insert(user)
                            return .handled
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow, .return]) { press in
                            guard press.modifiers.isEmpty, !suggestions.isEmpty else { return .ignored }
                            switch press.key {
                            case .return:
                                guard let user = highlightedUser else { return .ignored }
                                insert(user)
                            case .downArrow:
                                highlightedSuggestion = (highlightedSuggestion + 1) % suggestions.count
                            default:
                                highlightedSuggestion = (highlightedSuggestion - 1 + suggestions.count) % suggestions.count
                            }
                            return .handled
                        }
                    if text.isEmpty {
                        Text("Write a comment… Type @ to mention someone")
                            .scaledFont(13)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                // Three lines to start, growing with the text up to about fifteen, then it scrolls.
                .frame(height: min(max(textHeight, 50), 250), alignment: .topLeading)
                .frame(maxWidth: .infinity)
                // Invisible copy of the text measures how tall the box should be. It sits in the
                // background so its height can't push the editor out of the box.
                .background(alignment: .topLeading) {
                    Text(text.isEmpty ? " " : text + " ")
                        .scaledFont(13)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { textHeight = $0 }
                }
                .clipped()
                .padding(.vertical, 6)

                Button(action: post) {
                    ZStack {
                        Circle()
                            .fill(trimmed.isEmpty ? Color.primary.opacity(0.1) : Color.accentColor)
                        if isPosting {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "arrow.up")
                                .scaledFont(12, weight: .bold)
                                .foregroundStyle(trimmed.isEmpty ? Color.secondary : Color.white)
                        }
                    }
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(trimmed.isEmpty || isPosting)
                .help("Comment (⌘↩)")
            }
            .padding(.leading, 10)
            .padding(.trailing, 5)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(
                RoundedRectangle(cornerRadius: 17, style: .continuous)
                    .strokeBorder(Color.primary.opacity(isFocused ? 0.2 : 0.08))
            )
            .contentShape(Rectangle())
            .onTapGesture { isFocused = true }

            if let error {
                Text(error)
                    .scaledFont(11)
                    .foregroundStyle(.red)
                    .lineLimit(2)
                    .padding(.leading, 12)
            }
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .onAppear { text = ReplyDraftStore.text(for: ReplyDraftStore.githubKey(issue)) }
        .onChange(of: text) { oldValue, newValue in
            ReplyDraftStore.save(newValue, for: ReplyDraftStore.githubKey(issue))
            highlightedSuggestion = 0
            // Typing "@" when only one person can be mentioned puts them in without asking.
            if newValue == oldValue + "@", mention?.query.isEmpty == true, suggestions.count == 1 {
                insert(suggestions[0])
            }
        }
        .onChange(of: existingFeatureReplyRequest) {
            // Keep anything already typed.
            if trimmed.isEmpty { text = Self.existingFeatureReply }
            isFocused = true
        }
    }

    private var highlightedUser: GitHubUser? {
        suggestions.indices.contains(highlightedSuggestion) ? suggestions[highlightedSuggestion] : suggestions.first
    }

    private func insert(_ user: GitHubUser) {
        guard let mention else { return }
        text = String(text[..<mention.start]) + "@\(user.login) "
        isFocused = true
    }

    private func post() {
        let body = trimmed
        guard !body.isEmpty, !isPosting else { return }
        isPosting = true
        error = nil
        Task {
            do {
                try await model.postComment(body, on: issue)
                text = ""
                ReplyDraftStore.save("", for: ReplyDraftStore.githubKey(issue))
            } catch {
                self.error = error.localizedDescription
            }
            isPosting = false
        }
    }
}

struct MessageView<Action: View>: View {
    let systemImage: String
    let title: String
    let message: String
    @ViewBuilder let action: () -> Action

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .scaledFont(26, weight: .light)
                .foregroundStyle(.tertiary)
            Text(title)
                .scaledFont(13, weight: .semibold)
            Text(message)
                .scaledFont(12)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
                .frame(maxWidth: 320)
            action()
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Hides the sidebar list's scroller (it still scrolls), and turns off the
/// list's bright accent selection highlight (rows draw a grey one themselves).
/// Place it inside the list so it can find the list's scroll view.
struct SubtleScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ScrollerStyler() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ScrollerStyler: NSView {
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
            if observer == nil {
                // The system resets the style when the "Show scroll bars" setting or the mouse changes.
                observer = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    DispatchQueue.main.async { self?.apply() }
                }
            }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }

        private func apply() {
            guard let scrollView = enclosingScrollView else { return }
            scrollView.hasVerticalScroller = false
            scrollView.hasHorizontalScroller = false
            (scrollView.documentView as? NSTableView)?.selectionHighlightStyle = .none
        }
    }
}

extension Color {
    init?(githubHex hex: String) {
        guard hex.count == 6, let value = UInt32(hex, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
