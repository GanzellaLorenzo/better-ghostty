import Cocoa
import SwiftUI

/// A lightweight reusable non-activating overlay panel that previews the exact
/// split half (left/right/top/bottom) when dragging a sidebar tab over a terminal pane.
@MainActor
final class SidebarSplitDropOverlay {
    static let shared = SidebarSplitDropOverlay()

    private var panel: NSPanel?

    private init() {}

    func show(rectInScreen: NSRect) {
        guard rectInScreen.width > 8, rectInScreen.height > 8 else {
            hide()
            return
        }

        let panel = ensurePanel()
        let insetRect = rectInScreen.insetBy(dx: 4, dy: 4)
        panel.setFrame(insetRect, display: true)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = NSHostingView(rootView: SplitDropHighlightView())
        self.panel = panel
        return panel
    }
}

private struct SplitDropHighlightView: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.accentColor.opacity(0.22))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.85), lineWidth: 2)
            )
    }
}
