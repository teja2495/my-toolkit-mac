import Combine
import Foundation

struct RewriteHistoryEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let originalText: String
    let rewrittenText: String
    let createdAt: Date
    let appName: String?
}

/// Keeps the last rewrites made with a Rewritely keyboard shortcut.
@MainActor
final class RewriteHistoryStore: ObservableObject {
    static let shared = RewriteHistoryStore()
    static let maxEntries = 100

    @Published private(set) var entries: [RewriteHistoryEntry] = []

    private let fileURL: URL

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let directoryURL = base.appendingPathComponent("Toolkit/Rewritely", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        fileURL = directoryURL.appendingPathComponent("rewrite-history.json")
        load()
    }

    func add(originalText: String, rewrittenText: String, appName: String?) {
        guard !rewrittenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        entries.insert(
            RewriteHistoryEntry(
                id: UUID(),
                originalText: originalText,
                rewrittenText: rewrittenText,
                createdAt: Date(),
                appName: appName
            ),
            at: 0
        )
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        save()
    }

    func remove(id: UUID) {
        entries.removeAll { $0.id == id }
        save()
    }

    func clear() {
        entries = []
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([RewriteHistoryEntry].self, from: data)
        else { return }
        entries = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
