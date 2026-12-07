import AppKit
import AVFoundation
import SwiftUI

/// A screenshot or recording pinned as a borderless window that floats above every app.
/// Drag anywhere to move it; hover to reveal a close button that unpins it and a corner
/// handle that resizes it (keeping the aspect ratio).
@MainActor
final class PinnedCaptureWindowController: NSObject {
    enum Content {
        case image(NSImage)
        /// Recordings loop silently. `aspectSize` is any size with the video's aspect ratio.
        case video(URL, aspectSize: CGSize)
    }

    private let panel: NSPanel
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var dragStart: (mouse: CGPoint, origin: CGPoint)?
    private var resizeStart: (mouse: CGPoint, frame: CGRect)?
    private static let minWidth: CGFloat = 80
    private let onClose: () -> Void

    init(content: Content, onScreenAt point: CGPoint, onClose: @escaping () -> Void) {
        self.onClose = onClose
        panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        super.init()

        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)

        let media: PinnedMedia
        let preferredSize: CGSize
        switch content {
        case .image(let image):
            media = .image(image)
            // Screenshots keep their on-screen size unless that would cover too much of the display.
            preferredSize = image.size
        case .video(let url, let aspectSize):
            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            looper = AVPlayerLooper(player: player, templateItem: item)
            self.player = player
            media = .video(player)
            preferredSize = Self.fit(aspectSize, in: CGSize(width: 480, height: 480))
        }
        let size = Self.fit(preferredSize, in: CGSize(width: bounds.width * 0.5, height: bounds.height * 0.5))

        let view = PinnedCaptureView(
            media: media,
            onClose: { [weak self] in self?.close() },
            onDragChanged: { [weak self] in self?.dragChanged() },
            onDragEnded: { [weak self] in self?.dragStart = nil },
            onResizeChanged: { [weak self] in self?.resizeChanged() },
            onResizeEnded: { [weak self] in self?.resizeStart = nil }
        )
        let hostingView = NSHostingView(rootView: view)
        // The window decides the size; the SwiftUI content just fills it.
        hostingView.sizingOptions = []
        hostingView.frame.size = size
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        panel.setFrame(CGRect(
            x: (bounds.midX - size.width / 2).rounded(),
            y: (bounds.midY - size.height / 2).rounded(),
            width: size.width,
            height: size.height
        ), display: true)
    }

    func show() {
        panel.orderFrontRegardless()
        player?.play()
    }

    func close() {
        guard panel.isVisible || player != nil else { return }
        player?.pause()
        looper = nil
        player = nil
        panel.orderOut(nil)
        panel.contentView = nil
        onClose()
    }

    /// Scales `size` down (never up) to fit inside `bounds`, keeping its aspect ratio.
    private static func fit(_ size: CGSize, in bounds: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: 320, height: 200) }
        let scale = min(1, bounds.width / size.width, bounds.height / size.height)
        return CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    }

    /// Resizes from the bottom-right corner with the top-left corner fixed, keeping the aspect ratio.
    private func resizeChanged() {
        let mouse = NSEvent.mouseLocation
        guard let start = resizeStart else {
            resizeStart = (mouse: mouse, frame: panel.frame)
            return
        }
        let aspect = start.frame.width / max(start.frame.height, 1)
        // Follow whichever axis the pointer moved further along, so diagonal drags feel natural.
        let widthFromX = start.frame.width + (mouse.x - start.mouse.x)
        let widthFromY = (start.frame.height - (mouse.y - start.mouse.y)) * aspect
        var width = abs(widthFromX - start.frame.width) >= abs(widthFromY - start.frame.width) ? widthFromX : widthFromY
        let maxSize = panel.screen?.visibleFrame.size ?? CGSize(width: 4000, height: 4000)
        width = min(max(width, Self.minWidth), maxSize.width, maxSize.height * aspect).rounded()
        let height = (width / aspect).rounded()
        panel.setFrame(CGRect(
            x: start.frame.minX,
            y: start.frame.maxY - height,
            width: width,
            height: height
        ), display: true)
    }

    /// Same screen-coordinate dragging as the result popup, to avoid jitter while the window moves.
    private func dragChanged() {
        let mouse = NSEvent.mouseLocation
        guard let start = dragStart else {
            dragStart = (mouse: mouse, origin: panel.frame.origin)
            return
        }
        panel.setFrameOrigin(CGPoint(
            x: start.origin.x + (mouse.x - start.mouse.x),
            y: start.origin.y + (mouse.y - start.mouse.y)
        ))
    }
}

private enum PinnedMedia {
    case image(NSImage)
    case video(AVPlayer)
}

private struct PinnedCaptureView: View {
    let media: PinnedMedia
    let onClose: () -> Void
    let onDragChanged: () -> Void
    let onDragEnded: () -> Void
    let onResizeChanged: () -> Void
    let onResizeEnded: () -> Void

    @State private var isHovered = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Group {
                switch media {
                case .image(let image):
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.high)
                case .video(let player):
                    PinnedVideoView(player: player)
                }
            }
            // Transparent layer on top so the drag gesture also works over the AppKit video view.
            .overlay(Color.clear.contentShape(Rectangle()))
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { _ in onDragChanged() }
                    .onEnded { _ in onDragEnded() }
            )

            if isHovered {
                CaptureCloseButton(action: onClose)
                    .background(Circle().fill(.regularMaterial))
                    .help("Unpin")
                    .padding(6)
                    .transition(.opacity)

                PinnedResizeHandle(onChanged: onResizeChanged, onEnded: onResizeEnded)
                    .padding(4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.15))
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
    }
}

private struct PinnedResizeHandle: View {
    let onChanged: () -> Void
    let onEnded: () -> Void

    var body: some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 20, height: 20)
            .background(Circle().fill(.regularMaterial))
            .contentShape(Circle())
            .help("Resize")
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { _ in onChanged() }
                    .onEnded { _ in onEnded() }
            )
    }
}

private struct PinnedVideoView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspectFill
        view.layer = layer
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
