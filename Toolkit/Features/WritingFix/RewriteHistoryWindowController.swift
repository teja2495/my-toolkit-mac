import AppKit
import SwiftUI

/// Separate window for shortcut rewrite history, so the settings page stays short.
@MainActor
final class RewriteHistoryWindowController: NSWindowController {
    static let shared = RewriteHistoryWindowController()

    private init() {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "Rewrite History"
        window.minSize = CGSize(width: 420, height: 320)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RewriteHistoryView())
        window.center()
        super.init(window: window)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct RewriteHistoryView: View {
    @ObservedObject private var history = RewriteHistoryStore.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(history.entries.count) of \(RewriteHistoryStore.maxEntries) kept")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear All") { history.clear() }
                    .controlSize(.small)
                    .disabled(history.entries.isEmpty)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

            if history.entries.isEmpty {
                Text("Text you rewrite with a keyboard shortcut shows up here.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(history.entries) { entry in
                            row(for: entry)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .frame(minWidth: 420, minHeight: 320)
    }

    private func row(for entry: RewriteHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                if let appName = entry.appName {
                    Text("·")
                    Text(appName)
                }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.rewrittenText, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 11))
                }
                .buttonStyle(.borderless)
                .help("Copy rewritten text")

                Button {
                    history.remove(id: entry.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Remove")
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)

            Text(entry.rewrittenText)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(entry.originalText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.primary.opacity(0.04))
        )
    }
}
