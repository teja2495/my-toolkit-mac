import Foundation

/// Builds the posts part of the detail page: the issue and its comments, like a social feed.
/// The title, labels and comment box are native views around it.
/// Bodies are GitHub's own sanitized `body_html`; page JavaScript is off in the web view.
/// Clicks the app handles itself go to `toolkit-action:` and `toolkit-image:` links (see `Link`).
enum GitHubIssueHTML {
    /// A click on one of the page's own links, which the window handles instead of the browser.
    enum Link {
        case editDescription
        case editComment(id: Int)
        case deleteComment(id: Int)
        /// The inline editor's Save, with the text as typed.
        case saveEdit(String)
        case cancelEdit
        /// The release page's "Upload new APK" button.
        case updateRelease
        /// Stop, next to the running update.
        case stopUpdateRelease
        /// The release page's "Generate AAB" button, and Stop next to the running build.
        case generateAAB
        case stopGenerateAAB
        /// The release page's "Publish to F-Droid" button, and Stop next to the running job.
        case publishFDroid
        case stopPublishFDroid
        /// × on a finished job's message.
        case dismissStatus(ReleaseAPKUpdater.Job)
        /// `index` is the image's position on the page, to find it again after a reload.
        case image(URL, index: Int)

        init?(_ url: URL) {
            switch url.scheme {
            case "toolkit-image":
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let src = items.first(where: { $0.name == "src" })?.value
                let index = items.first(where: { $0.name == "index" })?.value.flatMap(Int.init) ?? 0
                guard let src, let imageURL = URL(string: src) else { return nil }
                self = .image(imageURL, index: index)
            case "toolkit-action":
                switch url.host {
                case "edit-description":
                    self = .editDescription
                case "edit-comment":
                    guard let id = Int(url.lastPathComponent) else { return nil }
                    self = .editComment(id: id)
                case "save-edit":
                    // A GET form submission: form encoding, so "+" means a space.
                    let field = (url.query ?? "").split(separator: "&")
                        .first { $0.hasPrefix("text=") }?.dropFirst("text=".count) ?? ""
                    let text = String(field).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? ""
                    self = .saveEdit(text.replacingOccurrences(of: "\r\n", with: "\n"))
                case "cancel-edit":
                    self = .cancelEdit
                case "update-release":
                    self = .updateRelease
                case "stop-update-release":
                    self = .stopUpdateRelease
                case "generate-aab":
                    self = .generateAAB
                case "stop-generate-aab":
                    self = .stopGenerateAAB
                case "publish-fdroid":
                    self = .publishFDroid
                case "stop-publish-fdroid":
                    self = .stopPublishFDroid
                case "dismiss-status":
                    guard let job = ReleaseAPKUpdater.Job(rawValue: url.lastPathComponent) else { return nil }
                    self = .dismissStatus(job)
                case "delete-comment":
                    guard let id = Int(url.lastPathComponent) else { return nil }
                    self = .deleteComment(id: id)
                default:
                    return nil
                }
            default:
                return nil
            }
        }
    }

    /// A post being edited in place: its body becomes a form whose Save the app intercepts
    /// (page JavaScript is off, so this is a plain form submission).
    struct PostEditor: Equatable {
        enum Target: Equatable {
            case description
            case comment(id: Int)
        }

        let target: Target
        var text: String
        var isSaving = false
        var error: String?
    }

    static func page(for detail: GitHubIssuesModel.Detail, editor: PostEditor? = nil) -> String {
        let issue = detail.issue
        var posts = [post(
            user: issue.user,
            date: issue.createdAt,
            association: detail.body.authorAssociation,
            bodyHTML: detail.body.bodyHTML,
            link: issue.htmlURL,
            isNew: false,
            actions: action("toolkit-action://edit-description", title: "Edit description", icon: pencilIcon),
            editor: editor?.target == .description ? editor : nil
        )]
        posts += detail.comments.map { comment in
            post(
                user: comment.user,
                date: comment.createdAt,
                association: comment.authorAssociation,
                bodyHTML: comment.bodyHTML,
                link: comment.htmlURL,
                isNew: comment.createdAt > detail.previouslySeen && comment.user.login != detail.viewerLogin,
                actions: action("toolkit-action://edit-comment/\(comment.id)", title: "Edit comment", icon: pencilIcon)
                    + action(
                        "toolkit-action://delete-comment/\(comment.id)",
                        title: "Delete comment",
                        icon: trashIcon,
                        isDestructive: true
                    ),
                editor: editor?.target == .comment(id: comment.id) ? editor : nil
            )
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="color-scheme" content="light dark">
        <style>\(css)</style>
        </head>
        <body>
        <main class="feed thread">
        \(openImagesInApp(posts.joined(separator: "\n")))
        </main>
        </body>
        </html>
        """
    }

    /// A release: its title and tag, the notes, then the files attached to it.
    static func page(
        for release: GitHubRelease,
        isLatest: Bool,
        editor: PostEditor? = nil,
        update: ReleaseAPKUpdater.Progress? = nil,
        aab: ReleaseAPKUpdater.Progress? = nil,
        fdroid: ReleaseAPKUpdater.Progress? = nil,
        fdroidCandidate: ReleaseFDroidPublisher.Candidate? = nil,
        assetCommits: [GitHubRelease.Asset.ID: String] = [:]
    ) -> String {
        var badges = "<span class=\"chip tag\">\(tagIcon)\(escape(release.tagName))</span>"
        if release.draft { badges += "<span class=\"chip draft\">Draft</span>" }
        if release.prerelease { badges += "<span class=\"chip pre\">Pre-release</span>" }
        if isLatest { badges += "<span class=\"chip latest\">Latest</span>" }
        // Only on the latest release: the build is from main, which carries the latest version.
        var updateControls = ""
        var updateStatus = ""
        if isLatest {
            // Only one runs at a time, so the other buttons are hidden meanwhile.
            if let update, update.isRunning {
                updateControls = runningControls(update, stop: "stop-update-release")
            } else if let aab, aab.isRunning {
                updateControls = runningControls(aab, stop: "stop-generate-aab")
            } else if let fdroid, fdroid.isRunning {
                updateControls = runningControls(fdroid, stop: "stop-publish-fdroid")
            } else {
                updateControls = "<a class=\"update-button\" href=\"toolkit-action://update-release\">Upload new APK</a>"
                    + "<a class=\"update-button\" href=\"toolkit-action://generate-aab\">Generate AAB</a>"
                if let fdroidCandidate, fdroidCandidate.isSent {
                    updateControls += "<span class=\"update-button disabled\" title=\"\(escape(fdroidCandidate.version)) was already sent to F-Droid\">Publish to F-Droid</span>"
                } else {
                    updateControls += "<a class=\"update-button\" href=\"toolkit-action://publish-fdroid\">Publish to F-Droid</a>"
                }
                if let update { updateStatus += statusCard(update, job: .apk) }
                if let aab { updateStatus += statusCard(aab, job: .aab) }
                if let fdroid { updateStatus += statusCard(fdroid, job: .fdroid) }
            }
            updateControls = "<span class=\"update-controls\">\(updateControls)</span>"
        }
        var byline: [String] = []
        if let author = release.author { byline.append(escape(author.login)) }
        byline.append("released <span title=\"\(escape(release.date.formatted(date: .abbreviated, time: .shortened)))\">\(relative(release.date))</span>")
        if let branch = release.targetCommitish, !branch.isEmpty { byline.append("from \(escape(branch))") }

        let notesHTML = (release.bodyHTML?.isEmpty == false) ? release.bodyHTML! : "<p class=\"empty\">No release notes.</p>"
        let notes = editor.map(editForm) ?? openImagesInApp(notesHTML)
        let notesActions = editor == nil
            ? "<span class=\"actions corner\">\(action("toolkit-action://edit-description", title: "Edit release notes", icon: pencilIcon))</span>"
            : ""

        var files = release.assets.map { asset in
            """
            <div class="asset">
              <span class="asset-icon">\(fileIcon)</span>
              <span class="asset-name">\(escape(asset.name))\(assetCommits[asset.id].map { "<span class=\"asset-commit\">Commit: \(escape($0))</span>" } ?? "")</span>
              <span class="muted">\(fileSize(asset.size))</span>
              <span class="muted">\(asset.downloadCount.formatted()) download\(asset.downloadCount == 1 ? "" : "s")</span>
              <span class="muted" title="\(escape(asset.updatedAt.formatted(date: .abbreviated, time: .shortened)))">updated \(relative(asset.updatedAt))</span>
            </div>
            """
        }
        for (label, url) in [("Source code (zip)", release.zipballURL), ("Source code (tar.gz)", release.tarballURL)] {
            guard url != nil else { continue }
            files.append("""
            <div class="asset source">
              <span class="asset-icon">\(fileIcon)</span>
              <span class="asset-name">\(label)</span>
            </div>
            """)
        }

        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta name="color-scheme" content="light dark">
        <style>\(css)</style>
        </head>
        <body>
        <main class="feed">
          <header class="release-head">
            <h1>\(escape(release.title))</h1>
            <div class="chips">\(badges)</div>
            <div class="muted byline">\(byline.joined(separator: " · "))</div>
          </header>
          <article class="post notes">\(notesActions)<div class="markdown">\(notes)</div>\(reactions(release.reactions))</article>
          <article class="post">
            <div class="section-title"><span>Assets</span>\(updateControls)</div>
            \(updateStatus)
            <div class="assets">\(files.joined(separator: "\n"))</div>
          </article>
        </main>
        </body>
        </html>
        """
    }

    /// The release's emoji reactions, each with its count, under the notes.
    private static func reactions(_ reactions: GitHubRelease.Reactions?) -> String {
        let counts = reactions?.counts ?? []
        guard !counts.isEmpty else { return "" }
        let pills = counts.map { "<span class=\"reaction\"><span class=\"emoji\">\($0.emoji)</span>\($0.count)</span>" }
        return "<div class=\"reactions\">\(pills.joined())</div>"
    }

    /// A running job's current step, with Stop while it can still be stopped.
    private static func runningControls(_ progress: ReleaseAPKUpdater.Progress, stop: String) -> String {
        "<span class=\"update-button running\"><span class=\"spinner\"></span>\(escape(progress.status))</span>"
            + (progress.canStop ? "<a class=\"update-button stop\" href=\"toolkit-action://\(stop)\">Stop</a>" : "")
    }

    /// How a finished job went, until it's dismissed or another job starts.
    private static func statusCard(_ progress: ReleaseAPKUpdater.Progress, job: ReleaseAPKUpdater.Job) -> String {
        let titles = switch job {
        case .apk: (done: "APK uploaded", failed: "APK upload failed", stopped: "APK upload stopped")
        case .aab: (done: "AAB ready", failed: "AAB build failed", stopped: "AAB build stopped")
        case .fdroid: (done: "Sent to F-Droid", failed: "F-Droid publish failed", stopped: "F-Droid publish stopped")
        }
        let (kind, title) = progress.stopped ? ("stopped", titles.stopped)
            : progress.error == nil ? ("done", titles.done) : ("failed", titles.failed)
        return """
        <div class="status-card \(kind)">
          <div class="status-text"><strong>\(title)</strong><span>\(escape(progress.error ?? progress.status))</span></div>
          <a class="status-dismiss" href="toolkit-action://dismiss-status/\(job.rawValue)" title="Dismiss">×</a>
        </div>
        """
    }

    /// "12.3 MB": one decimal place, in the 1024-based units GitHub shows.
    static func fileSize(_ bytes: Int) -> String {
        let units = ["bytes", "KB", "MB", "GB"]
        var value = Double(bytes)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(bytes) bytes" : String(format: "%.1f %@", value, units[unit])
    }

    private static let tagIcon = """
    <svg viewBox="0 0 16 16" width="12" height="12"><path fill="currentColor" d="M1 7.775V2.75C1 1.784 1.784 1 2.75 1h5.025c.464 0 .91.184 1.238.513l6.25 6.25a1.75 1.75 0 0 1 0 2.474l-5.026 5.026a1.75 1.75 0 0 1-2.474 0l-6.25-6.25A1.752 1.752 0 0 1 1 7.775Zm1.5 0c0 .066.026.13.073.177l6.25 6.25a.25.25 0 0 0 .354 0l5.025-5.025a.25.25 0 0 0 0-.354l-6.25-6.25a.25.25 0 0 0-.177-.073H2.75a.25.25 0 0 0-.25.25ZM6 5a1 1 0 1 1 0 2 1 1 0 0 1 0-2Z"/></svg>
    """

    private static let fileIcon = """
    <svg viewBox="0 0 16 16" width="14" height="14"><path fill="currentColor" d="M3.5 1.75v11.5c0 .09.048.173.126.217a.75.75 0 0 1-.752 1.298A1.748 1.748 0 0 1 2 13.25V1.75C2 .784 2.784 0 3.75 0h5.586c.464 0 .909.185 1.237.513l2.914 2.914c.329.328.513.773.513 1.237v8.586A1.75 1.75 0 0 1 12.25 15h-.5a.75.75 0 0 1 0-1.5h.5a.25.25 0 0 0 .25-.25V4.664a.25.25 0 0 0-.073-.177L9.513 1.573a.25.25 0 0 0-.177-.073H3.75a.25.25 0 0 0-.25.25Zm3.75 8.75h.5c.966 0 1.75.784 1.75 1.75v3a.75.75 0 0 1-.75.75h-2.5a.75.75 0 0 1-.75-.75v-3c0-.966.784-1.75 1.75-1.75ZM6 5.25a.75.75 0 0 1 .75-.75h.5a.75.75 0 0 1 0 1.5h-.5A.75.75 0 0 1 6 5.25Zm.75 2.25h.5a.75.75 0 0 1 0 1.5h-.5a.75.75 0 0 1 0-1.5ZM8 6.75A.75.75 0 0 1 8.75 6h.5a.75.75 0 0 1 0 1.5h-.5A.75.75 0 0 1 8 6.75ZM8.75 3h.5a.75.75 0 0 1 0 1.5h-.5a.75.75 0 0 1 0-1.5ZM8 9.75A.75.75 0 0 1 8.75 9h.5a.75.75 0 0 1 0 1.5h-.5A.75.75 0 0 1 8 9.75Zm-1 2.5v2.25h1v-2.25a.25.25 0 0 0-.25-.25h-.5a.25.25 0 0 0-.25.25Z"/></svg>
    """

    private static func post(
        user: GitHubUser,
        date: Date,
        association: String?,
        bodyHTML: String?,
        link: URL,
        isNew: Bool,
        actions: String,
        editor: PostEditor?
    ) -> String {
        let avatar = user.avatarURL.map { "<img class=\"avatar\" src=\"\(escape($0.absoluteString))&s=64\" alt=\"\">" }
            ?? "<span class=\"avatar\"></span>"
        let badge = associationBadge(association).map { "<span class=\"badge\">\($0)</span>" } ?? ""
        let newBadge = isNew ? "<span class=\"badge new\">New</span>" : ""
        let body = editor.map(editForm)
            ?? ((bodyHTML?.isEmpty == false) ? bodyHTML! : "<p class=\"empty\">No description provided.</p>")
        return """
        <article class="post\(isNew ? " is-new" : "")">
          <div class="post-head">
            \(avatar)
            <div class="who">
              <div class="name"><strong>\(escape(user.login))</strong>\(badge)</div>
              <a class="muted time" href="\(escape(link.absoluteString))" title="\(escape(date.formatted(date: .abbreviated, time: .shortened)))">\(relative(date))</a>
            </div>
            <span class="spacer"></span>
            \(newBadge)\(editor == nil ? "<span class=\"actions\">\(actions)</span>" : "")
          </div>
          <div class="markdown">\(body)</div>
        </article>
        """
    }

    private static func editForm(_ editor: PostEditor) -> String {
        let error = editor.error.map { "<p class=\"editor-error\">\(escape($0))</p>" } ?? ""
        let disabled = editor.isSaving ? " disabled" : ""
        return """
        <form class="editor" action="toolkit-action://save-edit" method="get">
          <textarea name="text" autofocus autocorrect="off" writingsuggestions="false"\(disabled)>\(escape(editor.text))</textarea>
          \(error)
          <div class="editor-buttons">
            <a class="editor-button" href="toolkit-action://cancel-edit">Cancel</a>
            <button class="editor-button primary" type="submit"\(disabled)>\(editor.isSaving ? "Saving…" : "Save")</button>
          </div>
        </form>
        """
    }

    private static func action(_ href: String, title: String, icon: String, isDestructive: Bool = false) -> String {
        "<a class=\"action\(isDestructive ? " destructive" : "")\" href=\"\(href)\" title=\"\(title)\">\(icon)</a>"
    }

    /// Attached images in the order they appear on the page: issue body first, then each comment.
    static func imageURLs(for detail: GitHubIssuesModel.Detail) -> [URL] {
        let html = ([detail.body.bodyHTML] + detail.comments.map(\.bodyHTML)).compactMap { $0 }.joined()
        return html.matches(of: linkedImage).compactMap {
            URL(string: String($0.output.2).replacingOccurrences(of: "&amp;", with: "&"))
        }
    }

    /// An image GitHub links to its full-size file. (Avatars aren't links, so they don't match.)
    private static let linkedImage = /<a\b[^>]*>(\s*<img\b[^>]*?\bsrc="([^"]+)"[^>]*>\s*)<\/a>/

    /// Points GitHub's image links at the in-app viewer instead of the browser.
    private static func openImagesInApp(_ html: String) -> String {
        var index = 0
        let linked = html.replacing(linkedImage) { match in
            let src = String(match.output.2).replacingOccurrences(of: "&amp;", with: "&")
            var components = URLComponents()
            components.scheme = "toolkit-image"
            components.host = "open"
            components.queryItems = [
                URLQueryItem(name: "src", value: src),
                URLQueryItem(name: "index", value: String(index)),
            ]
            index += 1
            let href = escape(components.url?.absoluteString ?? "")
            return "<span class=\"media\"><a class=\"image-link\" href=\"\(href)\">\(match.output.1)</a>\(mediaTools(kind: "image", src: src))</span>"
        }
        let videos = showVideosOpen(linked).replacing(video) { (match: Regex<Substring>.Match) -> String in
            let tag = String(match.output)
            guard let src = tag.firstMatch(of: /\bsrc="([^"]+)"/).map({ String($0.output.1) }) else { return tag }
            let source = src.replacingOccurrences(of: "&amp;", with: "&")
            return "<span class=\"media\">\(tag)\(mediaTools(kind: "video", src: source))</span>"
        }
        // After the links are made, which need the original sources.
        return GitHubIssueImageCache.rewriteImageSources(in: videos)
    }

    private static let video = /(?is)<video\b.*?<\/video>/

    /// The scheme of the Copy and Download buttons over each image and video, which the web view
    /// handles itself: `toolkit-media://copy?kind=image&src=…`.
    static let mediaScheme = "toolkit-media"

    /// Copy and Download, over an image or video's top-right corner while the pointer is on it.
    private static func mediaTools(kind: String, src: String) -> String {
        func button(_ action: String, title: String, icon: String) -> String {
            var components = URLComponents()
            components.scheme = mediaScheme
            components.host = action
            components.queryItems = [URLQueryItem(name: "kind", value: kind), URLQueryItem(name: "src", value: src)]
            let href = escape(components.url?.absoluteString ?? "")
            return "<a class=\"media-button\" href=\"\(href)\" title=\"\(title)\" draggable=\"false\">\(icon)\(checkIcon)</a>"
        }
        return "<span class=\"media-tools\">"
            + button("copy", title: "Copy to Clipboard", icon: copyIcon)
            + button("download", title: "Download to Desktop", icon: downloadIcon)
            + "</span>"
    }

    private static let copyIcon = """
    <svg class="icon" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linejoin="round" stroke-linecap="round"><rect x="5.5" y="5.5" width="8.5" height="8.5" rx="1.75"/><path d="M10.5 5.5V3.75A1.75 1.75 0 0 0 8.75 2h-5A1.75 1.75 0 0 0 2 3.75v5a1.75 1.75 0 0 0 1.75 1.75H5.5"/></svg>
    """

    private static let downloadIcon = """
    <svg class="icon" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round" stroke-linecap="round"><path d="M8 2v8.5M4.5 7 8 10.5 11.5 7M2.75 13.5h10.5"/></svg>
    """

    private static let checkIcon = """
    <svg class="check" width="14" height="14" viewBox="0 0 16 16" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linejoin="round" stroke-linecap="round"><path d="M3 8.5l3.5 3.5L13 4.5"/></svg>
    """

    /// GitHub puts each uploaded video in a fold titled with its file name; show just the video.
    private static func showVideosOpen(_ html: String) -> String {
        videoFold.stringByReplacingMatches(
            in: html, range: NSRange(html.startIndex..., in: html), withTemplate: "$1"
        )
    }

    private static let videoFold = try! NSRegularExpression(
        pattern: #"<details\b[^>]*>\s*<summary\b[^>]*>(?:(?!</summary>).)*</summary>\s*(<video\b.*?</video>)\s*</details>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )

    private static let pencilIcon = """
    <svg viewBox="0 0 16 16" width="13" height="13"><path fill="currentColor" d="M11.013 1.427a1.75 1.75 0 0 1 2.474 0l1.086 1.086a1.75 1.75 0 0 1 0 2.474l-8.61 8.61c-.21.21-.47.364-.756.445l-3.251.93a.75.75 0 0 1-.927-.928l.929-3.25c.081-.286.235-.547.445-.758l8.61-8.61Zm.176 4.823L9.75 4.81l-6.286 6.287a.253.253 0 0 0-.064.108l-.558 1.953 1.953-.558a.253.253 0 0 0 .108-.064Zm1.238-3.763a.25.25 0 0 0-.354 0L10.811 3.75l1.439 1.44 1.263-1.263a.25.25 0 0 0 0-.354Z"/></svg>
    """

    private static let trashIcon = """
    <svg viewBox="0 0 16 16" width="13" height="13"><path fill="currentColor" d="M11 1.75V3h2.25a.75.75 0 0 1 0 1.5H2.75a.75.75 0 0 1 0-1.5H5V1.75C5 .784 5.784 0 6.75 0h2.5C10.216 0 11 .784 11 1.75ZM4.496 6.675l.66 6.6a.25.25 0 0 0 .249.225h5.19a.25.25 0 0 0 .249-.225l.66-6.6a.75.75 0 0 1 1.492.149l-.66 6.6A1.748 1.748 0 0 1 10.595 15h-5.19a1.75 1.75 0 0 1-1.741-1.575l-.66-6.6a.75.75 0 1 1 1.492-.15ZM6.5 1.75V3h3V1.75a.25.25 0 0 0-.25-.25h-2.5a.25.25 0 0 0-.25.25Z"/></svg>
    """

    private static func associationBadge(_ association: String?) -> String? {
        switch association {
        case "OWNER": return "Owner"
        case "MEMBER": return "Member"
        case "COLLABORATOR": return "Collaborator"
        case "CONTRIBUTOR": return "Contributor"
        default: return nil
        }
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    static func relative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    static func escape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static let css = """
    :root {
      --fg: #1d1d1f; --text: #2c2c2e; --muted: #6e6e73; --card: rgba(0,0,0,0.035); --border: rgba(0,0,0,0.08);
      --rule: rgba(0,0,0,0.1); --code: rgba(0,0,0,0.05); --accent: #0a84ff; --new: rgba(10,132,255,0.08);
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --fg: #f2f2f7; --text: #dcdce1; --muted: #98989f; --card: rgba(255,255,255,0.045); --border: rgba(255,255,255,0.08);
        --rule: rgba(255,255,255,0.1); --code: rgba(255,255,255,0.07); --new: rgba(10,132,255,0.14);
      }
    }
    * { box-sizing: border-box; }
    html, body { margin: 0; background: transparent; color: var(--fg); overscroll-behavior: none; }
    body { font: 14px/1.6 -apple-system, BlinkMacSystemFont, sans-serif; padding: 4px 32px 20px; max-width: 924px; margin: 0 auto; }
    ::-webkit-scrollbar { width: 8px; height: 8px; }
    ::-webkit-scrollbar-track { background: transparent; }
    ::-webkit-scrollbar-thumb { background: rgba(128,128,128,0.3); border-radius: 4px; }
    ::-webkit-scrollbar-thumb:hover { background: rgba(128,128,128,0.5); }
    a { color: var(--accent); text-decoration: none; }
    a:hover { text-decoration: underline; }
    .muted { color: var(--muted); }
    .feed { display: flex; flex-direction: column; gap: 12px; }
    .post { background: var(--card); border: 1px solid var(--border); border-radius: 14px; padding: 14px 16px; }
    .post.is-new { background: var(--new); border-color: rgba(10,132,255,0.35); }
    .post-head { display: flex; align-items: center; gap: 10px; margin-bottom: 10px; }
    .avatar { width: 34px; height: 34px; border-radius: 50%; flex: none; background: var(--border); }
    .who { display: flex; flex-direction: column; line-height: 1.3; min-width: 0; }
    .name { display: flex; align-items: center; gap: 6px; font-size: 13px; }
    .name strong { font-weight: 600; }
    .time { font-size: 12px; }
    .time:hover { text-decoration: none; color: var(--fg); }
    .spacer { flex: 1; }
    .badge { font-size: 10.5px; font-weight: 600; color: var(--muted); border: 1px solid var(--border); padding: 0 7px; border-radius: 999px; }
    .badge.new { color: #fff; background: var(--accent); border-color: var(--accent); }
    .markdown { overflow-wrap: anywhere; }
    .markdown > :first-child { margin-top: 0; }
    .markdown > :last-child { margin-bottom: 0; }
    .markdown p, .markdown ul, .markdown ol, .markdown pre, .markdown blockquote, .markdown table { margin: 0 0 12px; }
    .markdown ul, .markdown ol { padding-left: 22px; }
    .markdown li + li, .markdown li > ul, .markdown li > ol { margin-top: 4px; }
    .markdown li::marker { color: var(--muted); }
    .markdown strong { font-weight: 600; color: var(--fg); }
    .markdown h1, .markdown h2, .markdown h3 { color: var(--fg); font-weight: 600; line-height: 1.3; margin: 20px 0 8px; }
    .markdown h1 { font-size: 18px; }
    .markdown h2 { font-size: 16px; }
    .markdown h3 { font-size: 14.5px; }
    .markdown hr { border: none; height: 1px; background: var(--rule); margin: 16px 0; }
    /* Keep screenshots small; GitHub links each one to its full-size file, which opens in the browser. */
    /* !important: GitHub puts its own inline max-height (as large as 2000px) on each image. */
    .markdown img, .markdown video {
      max-width: min(100%, 420px) !important; max-height: 320px !important; width: auto !important; height: auto !important;
      border-radius: 8px; vertical-align: top;
    }
    .markdown a:has(> img) { display: inline-block; margin: 0 6px 6px 0; cursor: zoom-in; }
    .markdown a:has(> img):hover img { opacity: 0.85; }
    .media { position: relative; display: inline-block; vertical-align: top; margin: 0 6px 6px 0; }
    .media > a:has(> img) { margin: 0; display: block; }
    .media > video { display: block; }
    .media-tools { position: absolute; top: 6px; right: 6px; display: flex; gap: 4px; opacity: 0; transition: opacity 0.12s; }
    .media:hover .media-tools, .media-tools:has(.done) { opacity: 1; }
    .media-button {
      display: inline-flex; align-items: center; justify-content: center; width: 28px; height: 28px; border-radius: 8px;
      color: #fff; background: rgba(0,0,0,0.55); -webkit-backdrop-filter: blur(8px); backdrop-filter: blur(8px);
    }
    .media-button:hover { background: rgba(0,0,0,0.75); text-decoration: none; }
    .media-button .check, .media-button.done .icon { display: none; }
    .media-button.done .check { display: block; }
    .media-button.done { color: #3fb950; }
    .media-button.busy { opacity: 0.6; pointer-events: none; }
    .media-button.failed { color: #ff6961; }
    .actions { display: flex; gap: 2px; opacity: 0; transition: opacity 0.12s; }
    .post:hover .actions { opacity: 1; }
    /* Posts ease in when an issue opens; edits on the same page (body.settled) don't replay it. */
    @keyframes post-in { from { opacity: 0; transform: translateY(4px); } to { opacity: 1; transform: none; } }
    body:not(.settled) .post { animation: post-in 0.22s ease-out both; }
    body:not(.settled) .post:nth-child(2) { animation-delay: 0.03s; }
    body:not(.settled) .post:nth-child(3) { animation-delay: 0.06s; }
    body:not(.settled) .post:nth-child(n+4) { animation-delay: 0.09s; }
    @media (prefers-reduced-motion: reduce) { body:not(.settled) .post { animation: none; } }
    .action { display: inline-flex; align-items: center; justify-content: center; width: 26px; height: 26px; border-radius: 7px; color: var(--muted); }
    .action:hover { background: var(--code); color: var(--fg); text-decoration: none; }
    .action.destructive:hover { color: #ff453a; }
    .editor textarea {
      width: 100%; min-height: 60px; resize: none; overflow: hidden; padding: 10px 12px; border-radius: 8px;
      font: 12.5px/1.5 ui-monospace, SFMono-Regular, Menlo, monospace; color: var(--fg);
      background: var(--code); border: none; outline: none;
    }
    .editor-error { color: #ff453a; font-size: 12px; margin: 6px 0 0; }
    .editor-buttons { display: flex; justify-content: flex-end; gap: 8px; margin-top: 8px; }
    .editor-button {
      font: 600 12px -apple-system, sans-serif; padding: 4px 12px; border-radius: 7px; cursor: default;
      border: 1px solid var(--border); background: var(--code); color: var(--fg);
    }
    .editor-button:hover { text-decoration: none; }
    .editor-button.primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    .editor-button:disabled { opacity: 0.6; }
    .markdown code { font: 12.5px ui-monospace, SFMono-Regular, Menlo, monospace; background: var(--code); padding: 1px 5px; border-radius: 5px; }
    .markdown pre { background: var(--code); padding: 12px; border-radius: 8px; overflow-x: auto; }
    .markdown pre code { background: none; padding: 0; }
    .markdown blockquote { border-left: 3px solid var(--border); margin-left: 0; padding-left: 12px; color: var(--muted); }
    .markdown table { border-collapse: collapse; display: block; overflow-x: auto; }
    .markdown th, .markdown td { border: 1px solid var(--border); padding: 5px 10px; }
    .markdown details { background: var(--code); border-radius: 8px; padding: 6px 10px; margin-bottom: 10px; }
    .markdown .task-list-item { list-style: none; }
    .markdown .task-list-item input { margin: 0 6px 0 -18px; }
    .markdown .anchor, .markdown .octicon { display: none; }
    .markdown .user-mention { font-weight: 600; }
    .empty { color: var(--muted); font-style: italic; }
    .release-head h1 { font-size: 22px; margin: 4px 0 10px; line-height: 1.25; }
    .chips { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 8px; }
    .chip { display: inline-flex; align-items: center; gap: 5px; font-size: 11px; font-weight: 600; padding: 2px 9px; border-radius: 999px; border: 1px solid var(--border); color: var(--muted); }
    .chip.tag { color: var(--fg); }
    .chip.latest { color: rgba(63,185,80,0.85); border-color: rgba(63,185,80,0.25); background: rgba(63,185,80,0.06); }
    .chip.pre { color: rgba(210,153,34,0.85); border-color: rgba(210,153,34,0.25); background: rgba(210,153,34,0.06); }
    .chip.draft { color: var(--muted); }
    .byline { font-size: 12px; }
    .section-title { font-weight: 600; margin-bottom: 8px; display: flex; align-items: center; justify-content: space-between; gap: 10px; }
    .assets { display: flex; flex-direction: column; }
    .asset { display: grid; grid-template-columns: 18px 1fr auto auto auto; gap: 14px; align-items: center; padding: 8px 6px; border-top: 1px solid var(--border); color: var(--fg); text-decoration: none; border-radius: 6px; }
    .asset:first-child { border-top: none; }
    .post.notes { position: relative; }
    .reactions { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 12px; }
    .reaction { display: inline-flex; align-items: center; gap: 5px; font-size: 12px; font-weight: 600; color: var(--muted); padding: 2px 9px; border-radius: 999px; border: 1px solid var(--border); background: var(--code); }
    .reaction .emoji { font-size: 14px; line-height: 1; }
    .actions.corner { position: absolute; top: 8px; right: 8px; }
    /* Fixed width so the button doesn't jump as its label changes to each step. */
    .update-button { box-sizing: border-box; width: 150px; display: inline-flex; align-items: center; justify-content: center; gap: 6px; white-space: nowrap; overflow: hidden; font-size: 11px; font-weight: 500; padding: 3px 10px; border-radius: 7px; border: 1px solid rgba(10,132,255,0.3); background: rgba(10,132,255,0.1); color: #4da3ff; text-decoration: none; }
    .update-button:hover { text-decoration: none; background: rgba(10,132,255,0.18); }
    .update-button.running { cursor: default; }
    .update-button.disabled, .update-button.disabled:hover { cursor: default; border-color: rgba(128,128,128,0.25); background: rgba(128,128,128,0.1); color: var(--muted); }
    .update-controls { display: inline-flex; flex-wrap: wrap; justify-content: flex-end; gap: 6px; }
    .update-button.stop { width: auto; border-color: rgba(255,69,58,0.35); background: rgba(255,69,58,0.1); color: #ff6961; }
    .update-button.stop:hover { background: rgba(255,69,58,0.18); }
    .spinner { flex: none; width: 9px; height: 9px; border-radius: 50%; border: 1.5px solid rgba(77,163,255,0.3); border-top-color: #4da3ff; animation: spin 0.8s linear infinite; }
    @keyframes spin { to { transform: rotate(360deg); } }
    .status-card { display: flex; align-items: flex-start; gap: 10px; margin: 0 0 10px; padding: 10px 12px; border-radius: 10px; border: 1px solid var(--border); background: var(--card); font-size: 12px; line-height: 1.45; }
    .status-card.done { border-color: rgba(63,185,80,0.35); background: rgba(63,185,80,0.09); }
    .status-card.failed { border-color: rgba(255,69,58,0.35); background: rgba(255,69,58,0.09); }
    .status-text { flex: 1; min-width: 0; overflow-wrap: anywhere; }
    .status-text strong { display: block; font-weight: 600; }
    .status-card.done strong { color: #3fb950; }
    .status-card.failed strong { color: #ff6961; }
    .status-dismiss { flex: none; width: 20px; height: 20px; border-radius: 6px; display: inline-flex; align-items: center; justify-content: center; font-size: 15px; line-height: 1; color: var(--muted); text-decoration: none; }
    .status-dismiss:hover { text-decoration: none; background: rgba(128,128,128,0.18); color: var(--fg); }
    .asset .muted { font-size: 12px; white-space: nowrap; }
    .asset-icon { color: var(--muted); display: inline-flex; }
    .asset-name { font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    .asset-commit { display: block; font-size: 11px; font-weight: 400; color: var(--muted); font-family: ui-monospace, Menlo, monospace; }
    /* Issue page: a conversation thread rather than a stack of cards. Avatars sit in a gutter
       joined by a line; each post's text lines up under its author's name. */
    .thread { gap: 0; }
    .thread .post { background: none; border: none; border-radius: 0; padding: 0 0 28px; position: relative; }
    .thread .post:not(:last-child)::before {
      content: ""; position: absolute; left: 17px; top: 46px; bottom: 8px; width: 2px; border-radius: 1px; background: var(--rule);
    }
    .thread .post-head { gap: 12px; margin-bottom: 4px; }
    .thread .avatar { width: 36px; height: 36px; }
    .thread .name { font-size: 13.5px; }
    .thread .markdown { padding-left: 48px; color: var(--text); max-width: calc(72ch + 48px); }
    .thread .post.is-new { background: none; border: none; }
    .thread .post.is-new .avatar { box-shadow: 0 0 0 2px var(--accent); }
    .thread .post.is-new .markdown { border-left: 2px solid var(--accent); margin-left: 17px; padding-left: 29px; }
    """
}
