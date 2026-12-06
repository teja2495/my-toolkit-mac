import AppKit
import WebKit

/// The issue page's web view. Right-clicking a video adds "Download" (onto the Desktop, shown in
/// Finder) and "Copy" (the video file, ready to paste) to the window's right-click menu.
final class IssueVideoWebView: WKWebView {
    private enum Action { case download, copy }

    /// The video under a right-click, if any. Answers asynchronously: it asks the page, in the
    /// app's own script world, which works with page JavaScript off.
    func videoSource(at event: NSEvent, completion: @escaping (URL?) -> Void) {
        let local = convert(event.locationInWindow, from: nil)
        let x = local.x / pageZoom, y = (isFlipped ? local.y : bounds.height - local.y) / pageZoom
        let script = """
        (() => {
          const el = document.elementFromPoint(\(x), \(y));
          const v = el && el.closest ? el.closest('video') : null;
          if (!v) return '';
          const s = v.querySelector('source[src]');
          return v.currentSrc || v.src || (s ? s.src : '');
        })();
        """
        evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            guard case .success(let value) = result, let text = value as? String, var url = URL(string: text) else {
                completion(nil)
                return
            }
            // Sources served through the image cache carry the real link in `src`.
            if url.scheme == GitHubIssueImageCache.scheme,
               let src = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                   .queryItems?.first(where: { $0.name == "src" })?.value,
               let source = URL(string: src) {
                url = source
            }
            completion(["http", "https"].contains(url.scheme?.lowercased() ?? "") ? url : nil)
        }
    }

    /// Download and Copy for a video.
    static func menuItems(for source: URL) -> [NSMenuItem] {
        [
            ClosureMenuItem("Download", symbol: "arrow.down.circle") { run(.download, source) },
            ClosureMenuItem("Copy", symbol: "doc.on.doc") { run(.copy, source) },
        ]
    }

    private static func run(_ action: Action, _ source: URL) {
        Task { @MainActor in
            do { try await download(source, action: action) } catch { NSSound.beep() }
        }
    }

    /// Downloads into Caches (so a copied file is still there to paste), then saves it onto the
    /// Desktop or puts it on the clipboard.
    private static func download(_ source: URL, action: Action) async throws {
        let (temporary, response) = try await URLSession.shared.download(from: source)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        var name = response.suggestedFilename ?? source.lastPathComponent
        if name.isEmpty || name == "/" { name = "video" }
        if (name as NSString).pathExtension.isEmpty { name += ".mp4" }
        let fileManager = FileManager.default
        let folder = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GitHubIssueVideos", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name.replacingOccurrences(of: "/", with: "-"))
        try fileManager.moveItem(at: temporary, to: file)
        switch action {
        case .download:
            NSWorkspace.shared.activateFileViewerSelecting([try copyToDesktop(file)])
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([file as NSURL])
        }
    }

    /// Copies a file onto the Desktop, adding " 2", " 3"… to the name if one is already there.
    private static func copyToDesktop(_ file: URL) throws -> URL {
        let fileManager = FileManager.default
        let folder = fileManager.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let base = file.deletingPathExtension().lastPathComponent
        let ext = file.pathExtension
        var target = folder.appendingPathComponent(file.lastPathComponent)
        var number = 2
        while fileManager.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)"))
            number += 1
        }
        try fileManager.copyItem(at: file, to: target)
        return target
    }
}
