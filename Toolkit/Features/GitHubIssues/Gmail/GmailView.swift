import AppKit
import SwiftUI
import WebKit

/// The Gmail side of the issues window: threads on the left, the open conversation on the right.
struct GmailView: View {
    @ObservedObject var model: GmailModel
    /// Drafts an issue from a thread (with optional extra instructions for Codex) and creates it
    /// on GitHub. Nil hides the button.
    var convertToIssue: ((GmailThread, String) async throws -> Void)?
    @State private var columnVisibility = NavigationSplitViewVisibility.all

    var body: some View {
        Group {
            if model.isConfigured {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    sidebar
                        .toolbar(removing: .sidebarToggle)
                        .navigationSplitViewColumnWidth(min: 300, ideal: 360, max: 480)
                } detail: {
                    detail
                }
                .overlay {
                    if let preview = model.preview {
                        GmailImagePreview(item: preview) { model.preview = nil }
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: model.preview?.id)
                .onChange(of: model.selection) { model.preview = nil }
                .onDisappear { model.preview = nil }
            } else {
                MessageView(
                    systemImage: "envelope.badge.shield.half.filled",
                    title: "Connect Gmail",
                    message: "Add your Gmail address and an app password in Toolkit Settings › Quick Search Issues."
                ) {
                    Button("Check Again") { model.refresh() }
                }
            }
        }
        // Keeps the title bar the same height as the GitHub side.
        .toolbar {
            // A toolbar button, since the title bar strip above the conversation takes clicks
            // for dragging the window.
            if model.isConfigured, let convertToIssue, case .loaded(let thread) = model.detail {
                ToolbarItem(placement: .primaryAction) {
                    GmailConvertToIssueButton(thread: thread, convert: convertToIssue)
                        .id(thread.id)
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Color.clear.frame(width: 1, height: 1)
                }
                .sharedBackgroundVisibility(.hidden)
            }
        }
        .onAppear { model.refreshIfStale() }
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarHeader
                .padding(.horizontal, 10)
            threadList
        }
        // The header sits up in the title bar area; the window's buttons are in the rail beside it.
        .ignoresSafeArea(.container, edges: .top)
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
    }

    private var sidebarHeader: some View {
        HStack(alignment: .center, spacing: 9) {
            Image("GmailLogo")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 26, height: 20)
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text("Inbox")
                    .scaledFont(13, weight: .semibold)
                Text(model.address)
                    .scaledFont(11)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var threadList: some View {
        ZStack {
            threadListContent
        }
        .animation(.easeOut(duration: 0.2), value: model.lastRefreshed == nil)
    }

    @ViewBuilder
    private var threadListContent: some View {
        if let error = model.errorMessage, model.threads.isEmpty {
            MessageView(systemImage: "exclamationmark.triangle", title: "Couldn't load mail", message: error) {
                Button("Try Again") { model.refresh() }
            }
        } else if model.lastRefreshed == nil, model.threads.isEmpty {
            DelayedSpinner()
                .transition(.opacity)
        } else {
            List(selection: $model.selection) {
                Section {
                    if model.inboxThreads.isEmpty {
                        Text("Inbox is empty.")
                            .scaledFont(12)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 6)
                            .selectionDisabled()
                    }
                    ForEach(model.inboxThreads) { thread in
                        row(thread, isArchived: false)
                    }
                } header: {
                    Text("Inbox")
                        .background(SubtleScrollers())
                }

                if !model.moreThreads.isEmpty {
                    Section(isExpanded: $model.showsMore) {
                        ForEach(model.moreThreads) { thread in
                            row(thread, isArchived: false)
                        }
                    } header: {
                        Text("More (\(model.moreThreads.count))")
                    }
                }

                Section(isExpanded: $model.showsArchived) {
                    if model.archived.isEmpty {
                        HStack {
                            if model.isLoadingArchived {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Nothing archived.")
                                    .scaledFont(12)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 6)
                        .selectionDisabled()
                    }
                    ForEach(model.archived) { thread in
                        row(thread, isArchived: true)
                    }
                } header: {
                    Text("Archive")
                }
            }
            .listStyle(.sidebar)
            .scrollIndicators(.never)
            .animation(.smooth(duration: 0.28), value: model.threads.map(\.id) + model.archived.map(\.id))
            .transition(.opacity)
        }
    }

    private func row(_ thread: GmailThreadSummary, isArchived: Bool) -> some View {
        GmailThreadRow(
            thread: thread,
            isArchived: isArchived,
            toggleStar: { model.perform { try await model.setLabel("\\Starred", on: thread.id, isOn: !thread.isStarred) } },
            archive: { model.perform { try await model.archive(thread.id) } },
            moveToInbox: { model.perform { try await model.moveToInbox(thread.id) } },
            delete: { model.perform { try await model.trash(thread.id) } }
        )
        .tag(thread.id)
        .listRowBackground(
            rowBackground(for: thread)
                .animation(.easeOut(duration: 0.15), value: model.selection == thread.id)
                .animation(.easeOut(duration: 0.25), value: thread.isUnread)
        )
        .contextMenu {
            if isArchived {
                Button("Move to Inbox") { model.perform { try await model.moveToInbox(thread.id) } }
            } else {
                Button("Archive") { model.perform { try await model.archive(thread.id) } }
            }
            Button("Delete") { model.perform { try await model.trash(thread.id) } }
        }
    }

    private func rowBackground(for thread: GmailThreadSummary) -> some View {
        let fill: Color = model.selection == thread.id
            ? Color.primary.opacity(0.1)
            : (thread.isUnread ? Color.accentColor.opacity(0.08) : Color.clear)
        return RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(fill)
            .padding(.horizontal, 10)
            .padding(.vertical, 2)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if model.isLoading {
                ProgressView().controlSize(.mini)
                    .transition(.opacity)
            } else if model.errorMessage != nil {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(model.errorMessage ?? "")
                    .transition(.opacity)
            }
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(footerText(now: context.date))
            }
            Spacer()
        }
        .scaledFont(11)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
        .animation(.easeOut(duration: 0.2), value: model.isLoading)
        .animation(.easeOut(duration: 0.2), value: model.errorMessage)
    }

    private func footerText(now: Date) -> String {
        guard let date = model.lastRefreshed else { return "Loading…" }
        let minutes = max(0, Int(now.timeIntervalSince(date) / 60))
        let ago = minutes < 1 ? "just now" : (minutes < 60 ? "\(minutes) min ago" : "\(minutes / 60) hr ago")
        return "Last refreshed \(ago)"
    }

    // MARK: Detail

    /// Which kind of page the detail shows, so changing between them fades.
    private var detailPhase: Int {
        switch model.detail {
        case .none: 0
        case .loading: 1
        case .failed: 2
        case .loaded: 3
        }
    }

    private var detail: some View {
        ZStack {
            detailContent
                .transition(.opacity)
        }
        .animation(.easeOut(duration: 0.18), value: detailPhase)
    }

    @ViewBuilder
    private var detailContent: some View {
        switch model.detail {
        case .none:
            MessageView(systemImage: "envelope", title: "No email selected", message: "Pick a conversation to read it here.") {
                EmptyView()
            }
        case .loading:
            DelayedSpinner()
        case .failed(let message):
            MessageView(systemImage: "exclamationmark.triangle", title: "Couldn't load this email", message: message) {
                Button("Try Again") { model.reloadDetail() }
            }
        case .loaded(let thread):
            GmailThreadFeed(model: model, thread: thread)
        }
    }
}

/// A spinner that appears only if loading takes a moment, so quick loads don't flash one.
private struct DelayedSpinner: View {
    @State private var isShown = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .opacity(isShown ? 1 : 0)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task {
                try? await Task.sleep(for: .milliseconds(180))
                withAnimation(.easeOut(duration: 0.2)) { isShown = true }
            }
    }
}

// MARK: - Rows

/// A conversation in the list. Hovering swaps the date for Star, Archive (or Move to Inbox) and Delete.
private struct GmailThreadRow: View {
    let thread: GmailThreadSummary
    let isArchived: Bool
    let toggleStar: () -> Void
    let archive: () -> Void
    let moveToInbox: () -> Void
    let delete: () -> Void
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Text(thread.from.displayName)
                    .scaledFont(13, weight: thread.isUnread ? .semibold : .medium)
                    .lineLimit(1)
                if thread.messageCount > 1 {
                    Text("\(thread.messageCount)")
                        .scaledFont(11)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(GmailFormat.shortDate(thread.date))
                    .scaledFont(11)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .opacity(isHovering ? 0 : 1)
                if thread.isUnread {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .transition(.scale.combined(with: .opacity))
                }
            }
            .frame(height: 18)
            .animation(.easeOut(duration: 0.12), value: isHovering)
            .animation(.easeOut(duration: 0.25), value: thread.isUnread)
            Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                .scaledFont(12, weight: thread.isUnread ? .medium : .regular)
                .foregroundStyle(thread.isUnread ? .primary : .secondary)
                .lineLimit(2)
            let userLabels = thread.labels.filter(GmailModel.isShown)
            if !userLabels.isEmpty {
                FlowLayout(spacing: 4) {
                    ForEach(userLabels, id: \.self) { label in
                        GmailLabelPill(name: label, isOn: true, size: 10.5)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 6)
        // On hover the actions float over the row's right edge, centred top to bottom.
        .overlay(alignment: .trailing) {
            if isHovering {
                HStack(spacing: 2) {
                    rowButton(
                        thread.isStarred ? "star.fill" : "star",
                        help: thread.isStarred ? "Unstar" : "Star",
                        tint: thread.isStarred ? .yellow : nil,
                        action: toggleStar
                    )
                    if isArchived {
                        rowButton("tray.and.arrow.up", help: "Move to Inbox", action: moveToInbox)
                    } else {
                        rowButton("archivebox", help: "Archive", action: archive)
                    }
                    rowButton("trash", help: "Delete", isDestructive: true, action: delete)
                }
                .padding(2)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08))
                )
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovering)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    private func rowButton(
        _ symbol: String, help: String, isDestructive: Bool = false, tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        GmailRowButton(symbol: symbol, help: help, isDestructive: isDestructive, tint: tint, action: action)
    }
}

/// Star / Archive / Delete on a hovered row: a 28pt target with its own hover fill, red for Delete.
private struct GmailRowButton: View {
    let symbol: String
    let help: String
    let isDestructive: Bool
    /// Replaces the usual grey, like yellow for a starred thread.
    let tint: Color?
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .scaledFont(13, weight: .medium)
                .foregroundStyle(tint ?? (isHovering && isDestructive ? Color.red : (isHovering ? Color.primary : Color.secondary)))
                .frame(width: 28, height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(isHovering ? (isDestructive ? Color.red.opacity(0.14) : Color.primary.opacity(0.1)) : .clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.1), value: isHovering)
        .help(help)
    }
}

/// A label drawn the way GitHub draws them: a pill tinted with the label's colour, a thin border
/// in that colour, and the name in a readable shade of it. Off labels (in the header's toggle
/// row) are a quiet outline with a colour dot, so the applied ones stand out.
private struct GmailLabelPill: View {
    let name: String
    let isOn: Bool
    var isSaving = false
    var size: CGFloat = 12
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let color = GmailFormat.color(for: name)
        let text = colorScheme == .dark ? color.mix(with: .white, by: 0.3) : color.mix(with: .black, by: 0.35)
        HStack(spacing: size * 0.4) {
            if isSaving {
                ProgressView().controlSize(.mini).frame(width: size * 0.6, height: size * 0.6)
            } else if !isOn {
                Circle().fill(color).frame(width: size * 0.55, height: size * 0.55)
            }
            Text(name)
                .scaledFont(size, weight: .medium)
                .foregroundStyle(isOn ? AnyShapeStyle(text) : AnyShapeStyle(.secondary))
                .lineLimit(1)
        }
        .padding(.horizontal, size * 0.75)
        .padding(.vertical, size * 0.25)
        .background(Capsule().fill(isOn ? color.opacity(colorScheme == .dark ? 0.18 : 0.14) : Color.clear))
        .overlay(
            Capsule().strokeBorder(
                isOn ? color.opacity(colorScheme == .dark ? 0.45 : 0.4) : Color.primary.opacity(0.14),
                lineWidth: 1
            )
        )
        .contentShape(Capsule())
    }
}

enum GmailFormat {
    static func shortDate(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private static let palette = ["e5534b", "d29922", "3fb950", "2f81f7", "a371f7", "db61a2", "1f9fae", "8b949e"]

    /// The same colour for a label every time.
    static func hex(for label: String) -> String {
        let sum = label.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[sum % palette.count]
    }

    /// Labels whose colour means something: bugs red, fixed green.
    private static let fixedLabelHex = ["bug": "e5534b", "fixed": "3fb950"]

    static func color(for label: String) -> Color {
        Color(githubHex: fixedLabelHex[label.lowercased()] ?? hex(for: label)) ?? .secondary
    }
}

// MARK: - Thread

/// The conversation, with the subject and actions floating above and the reply box below,
/// laid out like the GitHub issue view.
private struct GmailThreadFeed: View {
    @ObservedObject var model: GmailModel
    let thread: GmailThread
    @Environment(\.issuesTextScale) private var textScale

    @State private var webFrame: CGRect = .zero
    @State private var headerBottom: CGFloat = 0
    @State private var composerTop: CGFloat = 0

    var body: some View {
        let page = model.page(for: thread)
        GmailWebView(
            pageKey: page.key,
            html: page.html,
            threadID: thread.id,
            openAttachment: openAttachment,
            copyMessage: copyMessage,
            insets: NSEdgeInsets(
                top: max(0, headerBottom - webFrame.minY),
                left: 0,
                bottom: composerTop > 0 ? max(0, webFrame.maxY - composerTop) : 0,
                right: 0
            ),
            zoom: textScale
        )
        .ignoresSafeArea(edges: [.top, .bottom])
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { webFrame = $0 }
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) {
            GmailThreadHeader(model: model, thread: thread)
                .id(thread.id)
                .transition(.opacity)
                .frame(maxWidth: 860, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                .padding(.top, 15)
                .padding(.bottom, 12)
                .background(Color(nsColor: .windowBackgroundColor))
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).maxY }) { headerBottom = $0 }
                .ignoresSafeArea(edges: .top)
        }
        .overlay(alignment: .bottom) {
            // The box can grow until it nearly reaches the header; 120 covers its padding and toggle row.
            GmailReplyComposer(
                model: model,
                thread: thread,
                maxTextHeight: max(160, webFrame.maxY - headerBottom - 120)
            )
                .id(thread.id)
                .transition(.opacity)
                .background(Color(nsColor: .windowBackgroundColor))
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minY }) { composerTop = $0 }
                .ignoresSafeArea(edges: .bottom)
        }
        .animation(.easeOut(duration: 0.18), value: thread.id)
    }
}

extension GmailThreadFeed {
    /// Copies a message's content as plain text. Returns whether there was a message to copy.
    fileprivate func copyMessage(_ id: UInt64) -> Bool {
        guard let message = thread.messages.first(where: { $0.id == id }) else { return false }
        let text = GmailIssueDrafter.text(of: message).trimmingCharacters(in: .whitespacesAndNewlines)
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.setString(text, forType: .string)
    }

    /// Downloads (once) and opens the attachment a chip points to. Returns an error to show on it.
    fileprivate func openAttachment(_ url: URL) async -> String? {
        let ids = Array(url.pathComponents.dropFirst())
        guard ids.count == 2, let messageID = UInt64(ids[0]), let index = Int(ids[1]),
              let message = thread.messages.first(where: { $0.id == messageID }),
              message.attachments.indices.contains(index)
        else { return nil }
        do {
            let attachment = message.attachments[index]
            let file = try await model.attachmentFile(attachment, messageID: messageID)
            let type = attachment.mimeType.lowercased()
            if type.hasPrefix("image/"), let image = NSImage(contentsOf: file) {
                // Pictures open here, over the conversation.
                model.preview = GmailModel.PreviewImage(name: attachment.name, image: image, file: file)
            } else {
                // Videos and other files are saved to the Desktop and shown in Finder.
                let saved = try GmailModel.copyToDesktop(file)
                NSWorkspace.shared.activateFileViewerSelecting([saved])
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

extension GmailModel {
    /// Copies a file onto the Desktop, adding " 2", " 3"… to the name if one is already there.
    static func copyToDesktop(_ file: URL) throws -> URL {
        let fileManager = FileManager.default
        let folder = fileManager.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let base = file.deletingPathExtension().lastPathComponent
        let ext = file.pathExtension
        var target = folder.appendingPathComponent(file.lastPathComponent)
        var number = 2
        while fileManager.fileExists(atPath: target.path) {
            let name = "\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)")
            target = folder.appendingPathComponent(name)
            number += 1
        }
        try fileManager.copyItem(at: file, to: target)
        return target
    }
}

/// A picture from an email, shown over the conversation. Click outside it or press Escape to close.
/// Hovering it shows Copy and Download; its right-click menu comes from the window controller.
private struct GmailImagePreview: View {
    let item: GmailModel.PreviewImage
    let close: () -> Void
    /// The pointer is on the picture, which shows Copy and Download in its corner.
    @State private var isHovered = false

    private func copy() async -> Bool {
        NSPasteboard.general.clearContents()
        return NSPasteboard.general.writeObjects([item.image])
    }

    private func download() async -> Bool {
        (try? GmailModel.copyToDesktop(item.file)) != nil
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.opacity(0.82)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)

            Image(nsImage: item.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: item.image.size.width, maxHeight: item.image.size.height)
                .overlay(alignment: .topTrailing) {
                    MediaHoverButtons(copy: copy, download: download)
                        .padding(10)
                        .opacity(isHovered ? 1 : 0)
                        .animation(.easeOut(duration: 0.12), value: isHovered)
                }
                .onHover { isHovered = $0 }
                .shadow(radius: 18)
                .padding(48)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(.white.opacity(0.16), in: Circle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
            .help("Close")
            .padding(14)
        }
        .ignoresSafeArea()
    }
}

private struct GmailThreadHeader: View {
    @ObservedObject var model: GmailModel
    let thread: GmailThread

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(thread.subject.isEmpty ? "(no subject)" : thread.subject)
                .scaledFont(22, weight: .semibold)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)

            if let person = otherPerson {
                HStack(spacing: 5) {
                    Text(person.displayName)
                        .scaledFont(13, weight: .medium)
                    if !person.name.isEmpty {
                        Text(person.email)
                            .scaledFont(13)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .textSelection(.enabled)
                .padding(.top, -4)
            }

            GmailLabelRow(model: model, thread: thread)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Who the conversation is with: the first sender who isn't you.
    private var otherPerson: GmailAddress? {
        let me = model.address.lowercased()
        if let other = thread.messages.first(where: { $0.from.email.lowercased() != me }) { return other.from }
        return thread.messages.first?.to.first
    }
}

/// Asks for optional extra instructions, then sends the thread to Codex for an issue title,
/// description and kind, and creates the issue. While it works the button shows a spinner;
/// a failure shows its reason in an alert.
private struct GmailConvertToIssueButton: View {
    let thread: GmailThread
    let convert: (GmailThread, String) async throws -> Void
    @State private var task: Task<Void, Never>?
    @State private var asksPrompt = false
    @State private var error: String?

    var body: some View {
        HStack(spacing: 6) {
            Button {
                asksPrompt = true
            } label: {
                HStack(spacing: 6) {
                    if task != nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.up.forward.square")
                    }
                    Text(task != nil ? "Converting…" : "Convert to Issue")
                }
                .padding(.horizontal, 4)
            }
            .disabled(task != nil)
            .help("Draft a GitHub issue from this email with Codex and create it")

            if task != nil {
                Button {
                    task?.cancel()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                        .padding(.horizontal, 4)
                }
                .help("Stop converting")
            }
        }
        .sheet(isPresented: $asksPrompt) {
            GmailConvertPromptSheet { run(instructions: $0) }
        }
        .alert(
            "Couldn't convert to an issue",
            isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func run(instructions: String) {
        error = nil
        task = Task {
            do {
                try await convert(thread, instructions)
            } catch is CancellationError {
                // Stopped: nothing to report.
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            task = nil
        }
    }
}

/// Extra instructions for Codex before converting, or none.
private struct GmailConvertPromptSheet: View {
    let start: (String) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Convert to Issue")
                .font(.headline)

            ZStack(alignment: .topLeading) {
                TextEditor(text: $text)
                    .font(.system(size: 13))
                    .scrollContentBackground(.hidden)
                    .focused($isFocused)
                if text.isEmpty {
                    Text("Additional prompt…")
                        .font(.system(size: 13))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
            .padding(6)
            .frame(height: 110)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.05)))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.1))
            )

            HStack {
                Spacer()
                Button("Convert") { finish(trimmed) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { isFocused = true }
        .onExitCommand { dismiss() }
    }

    private func finish(_ instructions: String) {
        dismiss()
        start(instructions)
    }
}

/// Your labels as tap-to-toggle chips, like the GitHub label row. Each tap saves right away.
private struct GmailLabelRow: View {
    @ObservedObject var model: GmailModel
    let thread: GmailThread
    @State private var saving: Set<String> = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.labels.contains(where: GmailModel.isShown) {
                FlowLayout(spacing: 6) {
                    ForEach(model.labels.filter(GmailModel.isShown), id: \.self) { name in
                        let isOn = thread.labels.contains(name)
                        Button {
                            toggle(name, isOn: isOn)
                        } label: {
                            GmailLabelPill(name: name, isOn: isOn, isSaving: saving.contains(name))
                        }
                        .buttonStyle(.plain)
                        .disabled(saving.contains(name))
                        .help(isOn ? "Remove \(name)" : "Add \(name)")
                    }
                }
                .animation(.easeOut(duration: 0.15), value: thread.labels)
            }
            if let error {
                Text(error)
                    .scaledFont(11)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: error)
    }

    private func toggle(_ name: String, isOn: Bool) {
        saving.insert(name)
        error = nil
        Task {
            do {
                try await model.setLabel(name, on: thread.id, isOn: !isOn)
            } catch {
                self.error = error.localizedDescription
            }
            saving.remove(name)
        }
    }
}

/// Reply box. ⌘↩ sends a plain-text reply in the same thread.
private struct GmailReplyComposer: View {
    @ObservedObject var model: GmailModel
    let thread: GmailThread
    /// Room for the text in the window. The box fits its text up to this, then scrolls.
    let maxTextHeight: CGFloat

    @State private var text = ""
    @State private var replyAll = false
    @State private var isSending = false
    @State private var error: String?
    @State private var textHeight: CGFloat = 0
    @FocusState private var isFocused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Whom a plain reply goes to, for the placeholder.
    private var recipientName: String {
        let me = model.address.lowercased()
        let last = thread.messages.last { $0.from.email.lowercased() != me } ?? thread.messages.last
        return last?.from.displayName ?? ""
    }

    /// Reply All only matters when someone else was on the message.
    private var hasOthers: Bool {
        let me = model.address.lowercased()
        guard let last = thread.messages.last(where: { $0.from.email.lowercased() != me }) else { return false }
        return (last.to + last.cc).contains { $0.email.lowercased() != me }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: 8) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $text)
                        .scaledFont(13)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .focused($isFocused)
                        .disabled(isSending)
                        // Measured behind the editor: as a sibling, text taller than the cap would
                        // stretch the editor past the box instead of letting it scroll.
                        .background(alignment: .topLeading) {
                            Text(text.isEmpty ? " " : text + " ")
                                .scaledFont(13)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .fixedSize(horizontal: false, vertical: true)
                                .hidden()
                                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { textHeight = $0 }
                        }
                    if text.isEmpty {
                        Text(replyAll ? "Reply all…" : "Reply to \(recipientName)…")
                            .scaledFont(13)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: min(max(textHeight, 50), maxTextHeight), alignment: .topLeading)
                .clipped()
                .padding(.vertical, 6)

                Button(action: send) {
                    ZStack {
                        Circle()
                            .fill(trimmed.isEmpty ? Color.primary.opacity(0.1) : Color.accentColor)
                        if isSending {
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
                .disabled(trimmed.isEmpty || isSending)
                .help("Send (⌘↩)")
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

            HStack(spacing: 10) {
                if hasOthers {
                    Toggle("Reply all", isOn: $replyAll)
                        .toggleStyle(.checkbox)
                        .scaledFont(11)
                }
                if let error {
                    Text(error)
                        .scaledFont(11)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
            .padding(.leading, 12)
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 12)
        .padding(.bottom, 14)
        .onAppear { text = ReplyDraftStore.text(for: ReplyDraftStore.gmailKey(thread)) }
        .onChange(of: text) { _, newValue in
            ReplyDraftStore.save(newValue, for: ReplyDraftStore.gmailKey(thread))
        }
    }

    private func send() {
        let body = trimmed
        guard !body.isEmpty, !isSending else { return }
        isSending = true
        error = nil
        Task {
            do {
                try await model.reply(body, to: thread, all: replyAll)
                text = ""
                ReplyDraftStore.save("", for: ReplyDraftStore.gmailKey(thread))
            } catch {
                self.error = error.localizedDescription
            }
            isSending = false
        }
    }
}

// MARK: - Web view

/// The conversation's messages. Each HTML email sits in its own sandboxed frame (so its styles
/// can't touch the page), sized to its content by a script in the app's own script world.
private struct GmailWebView: NSViewRepresentable {
    /// Changes only when the messages do, so redraws compare this instead of the whole page.
    let pageKey: String
    let html: String
    let threadID: UInt64
    let openAttachment: (URL) async -> String?
    let copyMessage: (UInt64) -> Bool
    let insets: NSEdgeInsets
    let zoom: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.obscuredContentInsets = NSEdgeInsetsZero
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let coordinator = context.coordinator
        coordinator.openAttachment = openAttachment
        coordinator.copyMessage = copyMessage
        if webView.pageZoom != zoom { webView.pageZoom = zoom }
        if coordinator.topPadding != insets.top || coordinator.bottomPadding != insets.bottom || coordinator.zoom != zoom {
            coordinator.topPadding = insets.top
            coordinator.bottomPadding = insets.bottom
            coordinator.zoom = zoom
            coordinator.applyPadding(to: webView)
        }
        guard coordinator.loadedKey != pageKey else { return }
        let isSameThread = coordinator.threadID == threadID
        coordinator.loadedKey = pageKey
        coordinator.threadID = threadID
        // The same conversation with new messages (e.g. a reply just sent): swapped in place, as
        // reloading the page would blank it and re-size every email on screen.
        if isSameThread, coordinator.isLoaded, coordinator.replaceBody(with: html, in: webView) { return }
        coordinator.isLoaded = false
        // Open at the start of the latest message.
        coordinator.scrollsToEnd = true
        // Another conversation fades in once its emails are laid out, instead of flashing.
        coordinator.fadesIn = !isSameThread
        if !isSameThread { webView.alphaValue = 0 }
        let padded = html.replacingOccurrences(
            of: "</head>",
            with: "<style>body { \(coordinator.layoutCSS) }</style></head>"
        )
        webView.loadHTMLString(padded, baseURL: URL(string: "https://gmail.invalid/"))
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var loadedKey: String?
        /// The page finished loading, so its body can be swapped in place.
        var isLoaded = false
        var threadID: UInt64?
        var scrollsToEnd = false
        var fadesIn = false
        var openAttachment: ((URL) async -> String?)?
        var copyMessage: ((UInt64) -> Bool)?

        /// Shows a checkmark on a message's copy button for a moment.
        private func flashCopied(_ id: UInt64, in webView: WKWebView) {
            let script = """
            (() => { const a = document.getElementById('copy-\(id)'); if (!a) return;
              a.classList.add('copied'); clearTimeout(a.copiedTimer);
              a.copiedTimer = setTimeout(() => a.classList.remove('copied'), 1200); })();
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }

        /// Marks an attachment chip as downloading (it pulses) or failed (with the reason on hover).
        private func setChip(_ id: String, loading: Bool, error: String? = nil, in webView: WKWebView) {
            let message = (error ?? "").replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'").replacingOccurrences(of: "\n", with: " ")
            let script = """
            (() => { const a = document.getElementById('\(id)'); if (!a) return;
              a.classList.toggle('loading', \(loading)); a.classList.toggle('failed', \(error != nil));
              if (\(error != nil)) a.title = '\(message)'; })();
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }
        var topPadding: CGFloat = 0
        var bottomPadding: CGFloat = 0
        var zoom: CGFloat = 1

        var layoutCSS: String {
            func px(_ points: CGFloat) -> String { String(format: "%.2fpx", points / zoom) }
            return "padding: \(px(topPadding + 4)) \(px(32)) \(px(bottomPadding + 20)); max-width: \(px(924));"
        }

        func applyPadding(to webView: WKWebView) {
            // Keeps the page pinned to the end if it was there, so the padding change doesn't jump it.
            let script = """
            (() => { if (!document.body) return; const p = document.scrollingElement || document.documentElement;
              const pinned = p.scrollTop + window.innerHeight >= p.scrollHeight - 4;
              document.body.style.cssText = '\(layoutCSS)'; if (pinned) p.scrollTop = p.scrollHeight; })();
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
        }

        /// Writes each email into its frame and sizes the frame to it, again whenever its images
        /// load or a message opens. With page JavaScript off WebKit won't load `srcdoc`, so the
        /// email travels base64-encoded in `data-mail` and this script (in the app's own script
        /// world) writes it in. Scripts inside the email still don't run.
        /// Measuring a frame briefly shrinks it, which would knock the page's scroll position;
        /// each fit puts it back, staying pinned to the end when it was there. `toLatest` scrolls
        /// so the latest message starts just below the header.
        static func fitFramesScript(toLatest: Bool) -> String { """
        (() => {
          const page = document.scrollingElement || document.documentElement;
          const atEnd = () => page.scrollTop + window.innerHeight >= page.scrollHeight - 4;
          const fit = f => { const pinned = atEnd(), y = page.scrollTop; try { const d = f.contentDocument; if (d && d.documentElement) { f.style.height = '0px'; f.style.height = d.documentElement.scrollHeight + 'px'; } } catch (e) {} page.scrollTop = pinned ? page.scrollHeight : y; };
          const startedAtEnd = atEnd();
          document.querySelectorAll('iframe.mail').forEach(f => {
            if (!f.dataset.filled) {
              try {
                const d = f.contentDocument;
                const bytes = Uint8Array.from(atob(f.dataset.mail || ''), c => c.charCodeAt(0));
                d.open(); d.write(new TextDecoder().decode(bytes)); d.close();
                f.dataset.filled = '1';
                d.querySelectorAll('img').forEach(i => i.addEventListener('load', () => fit(f)));
                const details = f.closest('details');
                if (details) details.addEventListener('toggle', () => fit(f));
              } catch (e) {}
            }
            fit(f);
          });
          const posts = document.querySelectorAll('.post'), latest = posts[posts.length - 1];
          if (\(toLatest) && latest) {
            const pad = parseFloat(getComputedStyle(document.body).paddingTop) || 0;
            page.scrollTop = latest.getBoundingClientRect().top + page.scrollTop - pad;
          } else if (startedAtEnd) page.scrollTop = page.scrollHeight;
        })();
        """ }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            // Attachment chips: downloaded and opened only when clicked.
            if let url = navigationAction.request.url, url.scheme == GmailHTML.attachmentScheme {
                decisionHandler(.cancel)
                // Only the page's own chips, not links inside an email.
                guard navigationAction.targetFrame?.isMainFrame == true, let open = openAttachment else { return }
                let chip = "att-" + url.pathComponents.dropFirst().joined(separator: "-")
                setChip(chip, loading: true, in: webView)
                Task { @MainActor [weak webView] in
                    let error = await open(url)
                    guard let webView else { return }
                    self.setChip(chip, loading: false, error: error, in: webView)
                }
                return
            }
            // A message's copy button.
            if let url = navigationAction.request.url, url.scheme == GmailHTML.copyScheme {
                decisionHandler(.cancel)
                guard navigationAction.targetFrame?.isMainFrame == true,
                      let id = UInt64(url.lastPathComponent), copyMessage?(id) == true else { return }
                flashCopied(id, in: webView)
                return
            }
            // Links (in the page or inside an email) open in the browser.
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        /// Links with target="_blank" ask for a new window; open them in the browser instead.
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if let url = navigationAction.request.url { NSWorkspace.shared.open(url) }
            return nil
        }

        /// Never leaves the page hidden if it didn't load.
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            fadesIn = false
            webView.alphaValue = 1
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            fadesIn = false
            webView.alphaValue = 1
        }

        /// Puts the new page's messages in place of the old ones and sizes them in the same step,
        /// so nothing is drawn in between. False if `html` has no body to take.
        func replaceBody(with html: String, in webView: WKWebView) -> Bool {
            guard let start = html.range(of: "<body>"),
                  let end = html.range(of: "</body>", options: .backwards, range: start.upperBound..<html.endIndex)
            else { return false }
            let body = Data(html[start.upperBound..<end.lowerBound].utf8).base64EncodedString()
            let script = """
            (() => { const bytes = Uint8Array.from(atob('\(body)'), c => c.charCodeAt(0));
              document.body.innerHTML = new TextDecoder().decode(bytes); })();
            \(Self.fitFramesScript(toLatest: true))
            """
            webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
            // Again once images have had a moment to load.
            for delay in [0.4, 1.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak webView] in
                    webView?.evaluateJavaScript(Self.fitFramesScript(toLatest: false), in: nil, in: .defaultClient) { _ in }
                }
            }
            return true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoaded = true
            applyPadding(to: webView)
            let scroll = scrollsToEnd
            scrollsToEnd = false
            let fade = fadesIn
            fadesIn = false
            for delay in [0.0, 0.4, 1.5] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    // Sized and scrolled in one step, then faded in, so nothing jumps on screen.
                    let script = Self.fitFramesScript(toLatest: scroll && delay < 1)
                    webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in
                        guard fade, delay == 0 else { return }
                        NSAnimationContext.runAnimationGroup { context in
                            context.duration = 0.2
                            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                            webView.animator().alphaValue = 1
                        }
                    }
                }
            }
        }
    }
}

// MARK: - HTML

enum GmailHTML {
    /// `myAddress` is the signed-in account: its messages show as your own, to the right.
    static func page(for thread: GmailThread, myAddress: String = "") -> String {
        // Every message starts open; click a header to fold one.
        let shown = thread.messages.filter { !$0.isReaction }
        let reactions = reactions(in: thread.messages, shown: shown)
        let me = myAddress.lowercased()
        let posts = shown.map {
            post($0, isOpen: true, isMine: !me.isEmpty && $0.from.email.lowercased() == me, reactions: reactions[$0.id] ?? [])
        }.joined(separator: "\n")
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <style>\(css)</style>
        </head><body>
        \(posts.isEmpty ? "<p class=\"empty\">This conversation has no messages.</p>" : posts)
        </body></html>
        """
    }

    /// Each reaction email, as (emoji, who) on the message it reacts to: the one it replies to,
    /// or else the latest message before it.
    private static func reactions(in messages: [GmailMessage], shown: [GmailMessage]) -> [UInt64: [(emoji: String, who: String)]] {
        var byMessageID: [String: UInt64] = [:]
        for message in shown {
            if let id = message.messageID?.trimmingCharacters(in: .whitespaces).lowercased() { byMessageID[id] = message.id }
        }
        var result: [UInt64: [(emoji: String, who: String)]] = [:]
        for reaction in messages where reaction.isReaction {
            guard let emoji = reaction.reactionEmoji else { continue }
            let target = reaction.referencedIDs.reversed().lazy.compactMap { byMessageID[$0] }.first
                ?? shown.last { $0.date <= reaction.date }?.id
                ?? shown.last?.id
            guard let target else { continue }
            result[target, default: []].append((emoji, reaction.from.displayName))
        }
        return result
    }

    /// Reaction pills under a message: each emoji once, with a count when several people used it.
    private static func reactionRow(_ reactions: [(emoji: String, who: String)]) -> String {
        guard !reactions.isEmpty else { return "" }
        var order: [String] = []
        var people: [String: [String]] = [:]
        for reaction in reactions {
            if people[reaction.emoji] == nil { order.append(reaction.emoji) }
            people[reaction.emoji, default: []].append(reaction.who)
        }
        let pills = order.map { emoji in
            let who = people[emoji] ?? []
            let count = who.count > 1 ? "<span class=\"count\">\(who.count)</span>" : ""
            return "<span class=\"reaction\" title=\"\(GmailMIME.escape(who.joined(separator: ", ")))\">\(GmailMIME.escape(emoji))\(count)</span>"
        }
        return "<div class=\"reactions\">\(pills.joined())</div>"
    }

    private static func post(
        _ message: GmailMessage,
        isOpen: Bool,
        isMine: Bool = false,
        reactions: [(emoji: String, who: String)] = []
    ) -> String {
        let name = GmailMIME.escape(message.from.displayName)
        let initial = GmailMIME.escape(String(message.from.displayName.prefix(1)).uppercased())
        let color = GmailFormat.hex(for: message.from.email)
        let date = message.date.formatted(date: .abbreviated, time: .shortened)
        let content: String
        if message.isPlainText {
            content = "<div class=\"plain\">\(message.html)</div>"
        } else {
            let frameDoc = "<!DOCTYPE html><html><head><meta charset=\"utf-8\"><style>\(frameCSS)</style></head><body>\(message.html)</body></html>"
            content = "<iframe class=\"mail\" sandbox=\"allow-same-origin allow-popups\" data-mail=\"\(Data(frameDoc.utf8).base64EncodedString())\"></iframe>"
        }
        let chips = message.attachments.enumerated().map { index, attachment in
            attachmentChip(attachment, messageID: message.id, index: index)
        }
        let attachments = chips.isEmpty ? "" : "<div class=\"attachments\">\(chips.joined())</div>"
        return """
        <details class="post\(isMine ? " mine" : "")"\(isOpen ? " open" : "")>
          <summary>
            \(isMine ? "" : "<span class=\"avatar\" style=\"background:#\(color)\">\(initial)</span>")
            <span class="who"><b>\(isMine ? "You" : name)</b></span>
            <a class="copy" id="copy-\(message.id)" href="\(copyScheme)://message/\(message.id)" title="Copy email" aria-label="Copy email" draggable="false">\(copyIcon)\(checkIcon)</a>
            <span class="date">\(GmailMIME.escape(date))</span>
          </summary>
          <div class="content">\(content)\(attachments)\(reactionRow(reactions))</div>
        </details>
        """
    }

    static let attachmentScheme = "toolkit-attachment"
    static let copyScheme = "toolkit-copy"

    private static let copyIcon = """
    <svg class="copy-icon" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><rect x="5.5" y="5.5" width="8.5" height="8.5" rx="1.75"/><path d="M10.5 5.5V3.75A1.75 1.75 0 0 0 8.75 2h-5A1.75 1.75 0 0 0 2 3.75v5a1.75 1.75 0 0 0 1.75 1.75H5.5"/></svg>
    """

    private static let checkIcon = """
    <svg class="check-icon" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><path d="M3 8.5l3.5 3.5L13 4.5"/></svg>
    """

    /// A chip that downloads and opens the attachment when clicked.
    /// A plain document outline (page with a folded corner), drawn in the text color.
    private static let fileIcon = """
    <svg width="13" height="13" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.3" stroke-linejoin="round" stroke-linecap="round" aria-hidden="true"><path d="M4 1.75h5l3.5 3.5v8.25a.75.75 0 0 1-.75.75h-7.5a.75.75 0 0 1-.75-.75V2.5A.75.75 0 0 1 4 1.75Z"/><path d="M9 1.75v3.5h3.5"/></svg>
    """

    private static func attachmentChip(_ attachment: GmailAttachment, messageID: UInt64, index: Int) -> String {
        let name = GmailMIME.escape(attachment.name)
        let size = ByteCountFormatter.string(fromByteCount: Int64(attachment.approximateSize), countStyle: .file)
        let inner = "<span class=\"icon\">\(fileIcon)</span><span class=\"name\">\(name)</span><span class=\"size\">\(size)</span>"
        guard !attachment.section.isEmpty else { return "<span class=\"att\">\(inner)</span>" }
        return """
        <a class="att" id="att-\(messageID)-\(index)" href="\(attachmentScheme)://open/\(messageID)/\(index)" title="Open \(name)">\(inner)</a>
        """
    }

    private static let css = """
    :root { color-scheme: light dark; }
    html, body { margin: 0; }
    body { font: 13px -apple-system, BlinkMacSystemFont, sans-serif; color: #1f2328; margin: 0 auto; box-sizing: border-box; }
    @media (prefers-color-scheme: dark) { body { color: #e6edf3; } }
    .post { border: 1px solid rgba(127,127,127,.22); border-radius: 12px; margin: 0 0 12px; overflow: hidden; }
    summary { list-style: none; display: flex; align-items: center; gap: 10px; padding: 10px 14px; cursor: default; }
    summary::-webkit-details-marker { display: none; }
    .post[open] summary { border-bottom: 1px solid rgba(127,127,127,.14); }
    .avatar { flex: none; width: 28px; height: 28px; border-radius: 50%; color: #fff; font-weight: 600; display: flex; align-items: center; justify-content: center; }
    .who { flex: 1; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .date { color: rgba(127,127,127,1); font-size: 12px; }
    .date { flex: none; }
    .copy { flex: none; display: flex; align-items: center; justify-content: center; width: 26px; height: 26px; margin: 0 -4px; border-radius: 7px; color: rgba(127,127,127,1); opacity: 0; transition: opacity .12s ease, background .1s ease; }
    .post:hover .copy, .copy:focus-visible, .copy.copied { opacity: 1; }
    .copy:hover { background: rgba(127,127,127,.18); color: inherit; }
    .copy .check-icon, .copy.copied .copy-icon { display: none; }
    .copy.copied .check-icon { display: block; }
    .copy.copied { color: #3fb950; }
    .content { padding: 12px 14px 14px; }
    .plain { white-space: pre-wrap; word-wrap: break-word; line-height: 1.5; }
    a { color: #2f81f7; }
    iframe.mail { width: 100%; height: 160px; border: 0; display: block; background: #fff; border-radius: 8px; }
    .attachments { margin-top: 10px; display: flex; flex-wrap: wrap; gap: 6px; }
    .att { display: inline-flex; align-items: center; gap: 6px; max-width: 340px; font-size: 12px; padding: 4px 11px 4px 9px; border-radius: 99px; background: rgba(127,127,127,.12); color: inherit; text-decoration: none; transition: background .15s ease, opacity .2s ease, transform .15s ease; }
    a.att:hover { background: rgba(127,127,127,.22); }
    a.att:active { transform: scale(.97); }
    .att .icon { flex: none; display: flex; opacity: .75; }
    .att .name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .att .size { flex: none; color: rgba(127,127,127,1); font-size: 11px; }
    .att.loading { animation: att-pulse 1.1s ease-in-out infinite; pointer-events: none; }
    .att.failed { background: rgba(229,83,75,.16); }
    @keyframes att-pulse { 50% { opacity: .45; } }
    .empty { color: rgba(127,127,127,1); }
    .reactions { margin-top: 10px; display: flex; flex-wrap: wrap; gap: 6px; }
    .reaction { display: inline-flex; align-items: center; gap: 5px; font-size: 15px; line-height: 1; padding: 4px 9px; border-radius: 99px; background: rgba(127,127,127,.12); cursor: default; }
    .reaction .count { font-size: 12px; font-weight: 500; color: rgba(127,127,127,1); }
    .post.mine { margin-left: 72px; background: rgba(47,129,247,.09); border-color: rgba(47,129,247,.35); }
    .post.mine[open] summary { border-bottom-color: rgba(47,129,247,.22); }
    .post.mine .who { color: #2f81f7; }
    body:has(.post.mine) .post:not(.mine) { margin-right: 72px; }
    """

    private static let frameCSS = """
    html { overflow-x: auto; overflow-y: hidden; }
    body { margin: 10px 12px; font: 14px -apple-system, sans-serif; color: #222; background: #fff; word-wrap: break-word; }
    img { max-width: 100%; height: auto; }
    """
}
