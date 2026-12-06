import AppKit
import WebKit

/// The issue page's web view. Right-clicking a video adds "Download" (onto the Desktop, shown in
/// Finder) and "Copy" (the video file, ready to paste) to the window's right-click menu; an image
/// adds "Copy Image".
final class IssueVideoWebView: WKWebView {
    private enum Action { case download, copy }
    enum MediaKind { case video, image }

    /// The video or image under a right-click, if any. Answers asynchronously: it asks the page,
    /// in the app's own script world, which works with page JavaScript off.
    func mediaSource(at event: NSEvent, completion: @escaping ((kind: MediaKind, url: URL)?) -> Void) {
        let local = convert(event.locationInWindow, from: nil)
        let x = local.x / pageZoom, y = (isFlipped ? local.y : bounds.height - local.y) / pageZoom
        let script = """
        (() => {
          const el = document.elementFromPoint(\(x), \(y));
          if (!el || !el.closest) return '';
          const v = el.closest('video');
          if (v) {
            const s = v.querySelector('source[src]');
            const src = v.currentSrc || v.src || (s ? s.src : '');
            return src ? 'video ' + src : '';
          }
          const img = el.closest('img');
          if (img && !img.classList.contains('avatar')) {
            const src = img.currentSrc || img.src;
            return src ? 'image ' + src : '';
          }
          return '';
        })();
        """
        evaluateJavaScript(script, in: nil, in: .defaultClient) { result in
            guard case .success(let value) = result, let text = value as? String,
                  let space = text.firstIndex(of: " "),
                  var url = URL(string: String(text[text.index(after: space)...]))
            else {
                completion(nil)
                return
            }
            let kind: MediaKind = text[..<space] == "image" ? .image : .video
            // Sources served through the image cache carry the real link in `src`.
            if url.scheme == GitHubIssueImageCache.scheme,
               let src = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                   .queryItems?.first(where: { $0.name == "src" })?.value,
               let source = URL(string: src) {
                url = source
            }
            completion(["http", "https"].contains(url.scheme?.lowercased() ?? "") ? (kind, url) : nil)
        }
    }

    /// Download and Copy for a video; Copy Image for an image.
    static func menuItems(for kind: MediaKind, source: URL) -> [NSMenuItem] {
        switch kind {
        case .video:
            [
                ClosureMenuItem("Download", symbol: "arrow.down.circle") { run(.download, source) },
                ClosureMenuItem("Copy", symbol: "doc.on.doc") { run(.copy, source) },
            ]
        case .image:
            [ClosureMenuItem("Copy Image", symbol: "doc.on.doc") { copyImage(source) }]
        }
    }

    /// Puts the image on the clipboard, from the image cache when it's there (signed GitHub links
    /// expire in minutes), otherwise downloaded.
    private static func copyImage(_ source: URL) {
        Task { @MainActor in
            do {
                let data = try await GitHubIssueImageCache.shared.imageData(for: source)
                guard let image = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
            } catch {
                NSSound.beep()
            }
        }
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
