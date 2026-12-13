import AppKit
import SwiftUI

/// Brief brightness indicator shown near the bottom of the display being changed.
@MainActor
final class MonitorBrightnessHUD {
    private static let size = NSSize(width: 230, height: 44)

    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    func show(level: Double, onBuiltInDisplay: Bool) {
        guard let screen = NSScreen.screens.first(where: { Self.isBuiltIn($0) == onBuiltInDisplay }) else { return }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: MonitorBrightnessHUDView(level: level))
        panel.setFrame(
            NSRect(
                x: screen.frame.midX - Self.size.width / 2,
                y: screen.visibleFrame.minY + 80,
                width: Self.size.width,
                height: Self.size.height
            ),
            display: true
        )
        panel.orderFrontRegardless()

        hideWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.hide() }
        hideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: workItem)
    }

    func hide() {
        hideWorkItem?.cancel()
        hideWorkItem = nil
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return panel
    }

    private static func isBuiltIn(_ screen: NSScreen) -> Bool {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = screen.deviceDescription[key] as? NSNumber else { return false }
        return CGDisplayIsBuiltin(number.uint32Value) != 0
    }
}

private struct MonitorBrightnessHUDView: View {
    let level: Double

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 14, weight: .medium))
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.15))
                    Capsule().fill(Color.primary.opacity(0.85))
                        .frame(width: proxy.size.width * level)
                }
            }
            .frame(height: 6)
            Text("\(Int((level * 100).rounded()))")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .frame(width: 26, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: Capsule())
    }
}
