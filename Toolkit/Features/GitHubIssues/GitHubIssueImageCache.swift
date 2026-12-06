import Foundation
import WebKit

/// Keeps attached images across page loads. GitHub signs each image link with a token that
/// changes on every fetch (and expires in minutes), so the web view's own cache never matches and
/// every visit downloads the images again. Pages point images at `toolkit-cached-image:` instead;
/// this handler keys them by the link's path, which stays the same, and keeps them on disk.
@MainActor
final class GitHubIssueImageCache: NSObject, WKURLSchemeHandler {
    static let scheme = "toolkit-cached-image"
    static let shared = GitHubIssueImageCache()

    private let memory = NSCache<NSString, NSData>()
    private let directory: URL? = FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Toolkit", isDirectory: true)
        .appendingPathComponent("GitHubIssueImages", isDirectory: true)
    /// Tasks WebKit stopped; answering one of them raises an exception.
    private var stopped: Set<ObjectIdentifier> = []

    private override init() {
        memory.totalCostLimit = 64 * 1024 * 1024
        super.init()
        if let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            Task.detached(priority: .background) { Self.pruneFiles(in: directory) }
        }
    }

    /// Images not viewed for a month are dropped, so the folder doesn't grow forever.
    nonisolated private static func pruneFiles(in directory: URL) {
        let fileManager = FileManager.default
        let cutoff = Date().addingTimeInterval(-30 * 86_400)
        let files = (try? fileManager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentAccessDateKey, .contentModificationDateKey]
        )) ?? []
        for file in files {
            let values = try? file.resourceValues(forKeys: [.contentAccessDateKey, .contentModificationDateKey])
            let used = values?.contentAccessDate ?? values?.contentModificationDate ?? .distantPast
            if used < cutoff { try? fileManager.removeItem(at: file) }
        }
    }

    /// Hosts whose image links carry a changing token.
    private static let signedHosts: Set<String> = ["private-user-images.githubusercontent.com"]

    /// Points signed GitHub image sources at the cache. Other images are left alone.
    static func rewriteImageSources(in html: String) -> String {
        html.replacing(/(<img\b[^>]*?\bsrc=")([^"]+)(")/) { match in
            let src = String(match.output.2).replacingOccurrences(of: "&amp;", with: "&")
            guard let url = URL(string: src), let host = url.host, signedHosts.contains(host) else {
                return String(match.output.0)
            }
            var components = URLComponents()
            components.scheme = scheme
            components.host = "image"
            components.queryItems = [URLQueryItem(name: "src", value: src)]
            let cached = GitHubIssueHTML.escape(components.url?.absoluteString ?? src)
            return "\(match.output.1)\(cached)\(match.output.3)"
        }
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let id = ObjectIdentifier(task)
        stopped.remove(id)
        guard let requestURL = task.request.url,
              let src = URLComponents(url: requestURL, resolvingAgainstBaseURL: false)?
                  .queryItems?.first(where: { $0.name == "src" })?.value,
              let source = URL(string: src)
        else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let key = (source.host ?? "") + source.path
        if let data = cached(key) {
            respond(task, url: requestURL, data: data, mimeType: Self.mimeType(for: source))
            return
        }
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: source)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                store(data, for: key)
                guard !stopped.contains(id) else { return }
                respond(task, url: requestURL, data: data, mimeType: response.mimeType ?? Self.mimeType(for: source))
            } catch {
                guard !stopped.contains(id) else { return }
                task.didFailWithError(error)
            }
        }
    }

    /// An image's bytes: cached ones if this image was shown already, otherwise downloaded.
    func imageData(for source: URL) async throws -> Data {
        if let data = cached((source.host ?? "") + source.path) { return data }
        let (data, response) = try await URLSession.shared.data(from: source)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        stopped.insert(ObjectIdentifier(task))
    }

    private func respond(_ task: any WKURLSchemeTask, url: URL, data: Data, mimeType: String) {
        task.didReceive(URLResponse(url: url, mimeType: mimeType, expectedContentLength: data.count, textEncodingName: nil))
        task.didReceive(data)
        task.didFinish()
    }

    private func cached(_ key: String) -> Data? {
        if let data = memory.object(forKey: key as NSString) { return data as Data }
        guard let file = file(for: key), let data = try? Data(contentsOf: file) else { return nil }
        memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        return data
    }

    private func store(_ data: Data, for key: String) {
        memory.setObject(data as NSData, forKey: key as NSString, cost: data.count)
        if let file = file(for: key) { try? data.write(to: file, options: .atomic) }
    }

    /// The path made safe as a file name; GitHub's paths are already unique per upload.
    private func file(for key: String) -> URL? {
        let name = key.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" }
        return directory?.appendingPathComponent(String(name))
    }

    private static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "mp4", "mov": return "video/mp4"
        default: return "image/png"
        }
    }
}
