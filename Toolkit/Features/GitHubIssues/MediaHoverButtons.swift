import SwiftUI

/// Copy to Clipboard and Download to Desktop, for the corner of an opened picture. Each action
/// returns whether it worked; the button shows a checkmark (or turns red) for a moment.
struct MediaHoverButtons: View {
    let copy: () async -> Bool
    let download: () async -> Bool

    var body: some View {
        HStack(spacing: 6) {
            MediaHoverButton(symbol: "doc.on.doc", help: "Copy to Clipboard", action: copy)
            MediaHoverButton(symbol: "arrow.down.to.line", help: "Download to Desktop", action: download)
        }
    }
}

private struct MediaHoverButton: View {
    let symbol: String
    let help: String
    let action: () async -> Bool

    private enum Phase { case idle, busy, done, failed }
    @State private var phase = Phase.idle
    @State private var isHovered = false

    var body: some View {
        Button {
            guard phase != .busy else { return }
            phase = .busy
            Task { @MainActor in
                phase = await action() ? .done : .failed
                try? await Task.sleep(for: .seconds(1.4))
                if phase != .busy { phase = .idle }
            }
        } label: {
            Image(systemName: phase == .done ? "checkmark" : phase == .failed ? "exclamationmark.triangle" : symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(phase == .done ? Color.green : phase == .failed ? Color.red : Color.white)
                .frame(width: 32, height: 32)
                .background(Color.black.opacity(isHovered ? 0.75 : 0.55), in: RoundedRectangle(cornerRadius: 9))
                .opacity(phase == .busy ? 0.6 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}
