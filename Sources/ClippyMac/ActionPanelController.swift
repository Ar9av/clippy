import AppKit
import SwiftUI

/// Puts the confirmation, or a Stop button, beside the thing Clippy is about
/// to act on, so it is where you are looking even when the balloon is hidden.
@MainActor
final class ActionPanelController {
    private var panel: NSPanel?
    private let hosting = FirstClickHostingView(rootView: AnyView(EmptyView()))

    /// `target` is in global top-left points, like Accessibility frames. Nil
    /// puts the panel at the top of the screen.
    /// Returns true when it had been covering the target.
    @discardableResult
    func show(_ content: some View, beside target: CGRect?) -> Bool {
        let panel = panel ?? makePanel()
        self.panel = panel
        hosting.rootView = AnyView(content.environment(\.colorScheme, .light))
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize

        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let flipped = target.map {
            CGRect(x: $0.minX, y: primaryHeight - $0.maxY, width: $0.width, height: $0.height)
        }
        let screen = flipped.flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return false }
        let wasCovering = panel.isVisible && flipped.map(panel.frame.intersects) == true
        panel.setFrame(Self.placement(size: size, beside: flipped, in: visible), display: true)
        panel.orderFrontRegardless()
        return wasCovering
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// AppKit coordinates. Tries right, left, below, then above the target.
    nonisolated static func placement(size: CGSize, beside target: CGRect?, in visible: CGRect) -> CGRect {
        let gap: CGFloat = 14
        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGRect {
            CGRect(
                x: min(max(x, visible.minX), max(visible.maxX - size.width, visible.minX)),
                y: min(max(y, visible.minY), max(visible.maxY - size.height, visible.minY)),
                width: size.width,
                height: size.height
            )
        }
        let top = clamped(visible.midX - size.width / 2, visible.maxY - size.height - 8)
        guard let target else { return top }
        let candidates = [
            clamped(target.maxX + gap, target.midY - size.height / 2),
            clamped(target.minX - gap - size.width, target.midY - size.height / 2),
            clamped(target.midX - size.width / 2, target.minY - gap - size.height),
            clamped(target.midX - size.width / 2, target.maxY + gap)
        ]
        return candidates.first { !$0.intersects(target) } ?? top
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.identifier = clippyOverlayWindowIdentifier
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = hosting
        return panel
    }
}

/// Clippy is never the active app here, and the first click has to count.
private final class FirstClickHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct ActionStopView: View {
    let summary: String
    let onStop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(summary)
                .font(RetroPalette.font(10))
                .foregroundStyle(RetroPalette.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 170)
            Button("Stop", action: onStop)
                .buttonStyle(RetroButtonStyle(minWidth: 44, compact: true))
        }
        .padding(5)
        .background(RetroPalette.face)
        .retroBevel(.raised)
        .fixedSize()
    }
}
