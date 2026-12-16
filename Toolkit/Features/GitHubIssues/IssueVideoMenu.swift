import AppKit
import WebKit

/// The issue page's web view. Right-clicking a video adds "Download" (onto the Desktop, shown in
/// Finder) and "Copy" (the video file, ready to paste) to the window's right-click menu; an image
/// adds "Download" and "Copy Image". The same actions show as buttons over each one on hover.
final class IssueVideoWebView: WKWebView {
    enum MediaAction: String { case download, copy }
    enum MediaKind: String { case video, image }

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

    /// Download and Copy for a video; Download and Copy Image for an image.
    static func menuItems(for kind: MediaKind, source: URL) -> [NSMenuItem] {
        switch kind {
        case .video:
            [
                ClosureMenuItem("Download", symbol: "arrow.down.circle") { run(.download, .video, source) },
                ClosureMenuItem("Copy", symbol: "doc.on.doc") { run(.copy, .video, source) },
            ]
        case .image:
            [
                ClosureMenuItem("Download", symbol: "arrow.down.circle") { run(.download, .image, source) },
                ClosureMenuItem("Copy Image", symbol: "doc.on.doc") { run(.copy, .image, source) },
            ]
        }
    }

    /// From the right-click menu: a download is shown in Finder.
    private static func run(_ action: MediaAction, _ kind: MediaKind, _ source: URL) {
        Task { @MainActor in
            if !(await perform(action, kind: kind, source: source, revealsDownload: true)) { NSSound.beep() }
        }
    }

    /// Copies a video (the file, ready to paste) or an image to the clipboard, or saves it onto the
    /// Desktop. Returns whether it worked.
    @MainActor
    static func perform(_ action: MediaAction, kind: MediaKind, source: URL, revealsDownload: Bool = false) async -> Bool {
        do {
            switch (kind, action) {
            case (.image, .copy):
                // From the image cache when it's there (signed GitHub links expire in minutes).
                let data = try await GitHubIssueImageCache.shared.imageData(for: source)
                guard let image = NSImage(data: data) else { throw URLError(.cannotDecodeContentData) }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([image])
            case (.image, .download):
                let data = try await GitHubIssueImageCache.shared.imageData(for: source)
                var name = source.lastPathComponent
                if name.isEmpty || name == "/" { name = "image" }
                if (name as NSString).pathExtension.isEmpty { name += "." + imageExtension(of: data) }
                let file = try cacheFolder().appendingPathComponent(name.replacingOccurrences(of: "/", with: "-"))
                try data.write(to: file)
                let saved = try copyToDesktop(file)
                if revealsDownload { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
            case (.video, _):
                try await downloadVideo(source, action: action, reveals: revealsDownload)
            }
            return true
        } catch {
            return false
        }
    }

    /// The file type from an image's first bytes.
    private static func imageExtension(of data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0xFF, 0xD8]) { return "jpg" }
        if bytes.starts(with: [0x47, 0x49, 0x46]) { return "gif" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        return "png"
    }

    /// A new, empty folder in Caches (so a copied file is still there to paste).
    private static func cacheFolder() throws -> URL {
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GitHubIssueVideos", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Downloads into Caches, then saves it onto the Desktop or puts it on the clipboard.
    private static func downloadVideo(_ source: URL, action: MediaAction, reveals: Bool) async throws {
        let (temporary, response) = try await URLSession.shared.download(from: source)
        defer { try? FileManager.default.removeItem(at: temporary) }
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        var name = response.suggestedFilename ?? source.lastPathComponent
        if name.isEmpty || name == "/" { name = "video" }
        if (name as NSString).pathExtension.isEmpty { name += ".mp4" }
        let file = try cacheFolder().appendingPathComponent(name.replacingOccurrences(of: "/", with: "-"))
        try FileManager.default.moveItem(at: temporary, to: file)
        switch action {
        case .download:
            let saved = try copyToDesktop(file)
            if reveals { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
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
