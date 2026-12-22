import AppKit
import ClippyCore
import SwiftUI

/// Click-through full-display overlay for Guide mode and Dry-run previews.
/// Draws crisp circles, arrows, highlight boxes, and Windows 98-style tooltip
/// callouts without ever intercepting mouse clicks.
@MainActor
final class GuideOverlayController {
    enum Shape: Identifiable, Equatable {
        case circle(id: UUID = UUID(), center: CGPoint, radius: CGFloat)
        case arrow(id: UUID = UUID(), start: CGPoint, end: CGPoint)
        case highlight(id: UUID = UUID(), rect: CGRect)
        case label(id: UUID = UUID(), point: CGPoint, text: String)

        var id: UUID {
            switch self {
            case .circle(let id, _, _),
                 .arrow(let id, _, _),
                 .highlight(let id, _),
                 .label(let id, _, _):
                return id
            }
        }

        /// The point that decides which display it is drawn on.
        var anchor: CGPoint {
            switch self {
            case .circle(_, let center, _): return center
            case .arrow(_, _, let end): return end
            case .highlight(_, let rect): return CGPoint(x: rect.midX, y: rect.midY)
            case .label(_, let point, _): return point
            }
        }
    }

    final class Model: ObservableObject {
        @Published var shapes: [Shape] = []
        /// Shapes are global; the canvas starts at its own display's corner.
        @Published var origin = CGPoint.zero
    }

    private let model = Model()
    private var panel: NSPanel?
    private var autoClearTask: Task<Void, Never>?

    func add(_ shape: Shape, autoClearAfter seconds: TimeInterval = 12) {
        ensurePanel(at: shape.anchor)
        model.shapes.append(shape)
        if model.shapes.count > 16 {
            model.shapes.removeFirst(model.shapes.count - 16)
        }
        panel?.level = .screenSaver
        panel?.ignoresMouseEvents = true
        panel?.orderFrontRegardless()

        autoClearTask?.cancel()
        autoClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.clear()
        }
    }

    func clear() {
        autoClearTask?.cancel()
        autoClearTask = nil
        model.shapes.removeAll()
        panel?.orderOut(nil)
    }

    private func ensurePanel(at point: CGPoint) {
        let screen = NSScreen.screens.first { $0.topLeftFrame.contains(point) } ?? NSScreen.main
        let screenFrame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        model.origin = screen?.topLeftFrame.origin ?? .zero
        if let existing = panel {
            if existing.frame != screenFrame {
                existing.setFrame(screenFrame, display: true)
            }
            return
        }

        let overlay = NSPanel(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Mark as an overlay so AppDelegate skips pointer-passthrough toggling
        // and compact-mode window resizing on this full-display panel.
        overlay.identifier = clippyOverlayWindowIdentifier
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.ignoresMouseEvents = true
        overlay.level = .screenSaver
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        overlay.contentView = NSHostingView(rootView: GuideOverlayCanvas(model: model))
        self.panel = overlay
    }
}

private struct GuideOverlayCanvas: View {
    @ObservedObject var model: GuideOverlayController.Model

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { ctx, _ in
                ctx.translateBy(x: -model.origin.x, y: -model.origin.y)
                for shape in model.shapes {
                    switch shape {
                    case .circle(_, let center, let radius):
                        let rect = CGRect(
                            x: center.x - radius,
                            y: center.y - radius,
                            width: radius * 2,
                            height: radius * 2
                        )
                        ctx.stroke(
                            Path(ellipseIn: rect),
                            with: .color(Color(red: 0.0, green: 0.0, blue: 0.5)),
                            lineWidth: 3
                        )
                        ctx.fill(
                            Path(ellipseIn: rect),
                            with: .color(Color.yellow.opacity(0.16))
                        )

                    case .highlight(_, let rect):
                        ctx.fill(
                            Path(rect),
                            with: .color(Color.yellow.opacity(0.22))
                        )
                        ctx.stroke(
                            Path(rect),
                            with: .color(Color(red: 0.0, green: 0.0, blue: 0.5)),
                            lineWidth: 2.5
                        )

                    case .arrow(_, let start, let end):
                        var line = Path()
                        line.move(to: start)
                        line.addLine(to: end)
                        ctx.stroke(
                            line,
                            with: .color(Color(red: 0.0, green: 0.0, blue: 0.5)),
                            lineWidth: 3
                        )
                        // Arrowhead
                        let angle = atan2(end.y - start.y, end.x - start.x)
                        let headLen: CGFloat = 14
                        let p1 = CGPoint(
                            x: end.x - headLen * cos(angle - .pi / 6),
                            y: end.y - headLen * sin(angle - .pi / 6)
                        )
                        let p2 = CGPoint(
                            x: end.x - headLen * cos(angle + .pi / 6),
                            y: end.y - headLen * sin(angle + .pi / 6)
                        )
                        var head = Path()
                        head.move(to: end)
                        head.addLine(to: p1)
                        head.addLine(to: p2)
                        head.closeSubpath()
                        ctx.fill(head, with: .color(Color(red: 0.0, green: 0.0, blue: 0.5)))

                    case .label:
                        break
                    }
                }
            }

            // Win98-style tooltip callouts for point labels
            ForEach(model.shapes) { shape in
                if case .label(_, let point, let text) = shape {
                    Text(text)
                        .font(.custom("Tahoma", size: 12))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color(red: 1.0, green: 1.0, blue: 0.88)) // Classic Win98 #FFFFE1 tooltip
                        .overlay(Rectangle().stroke(Color.black, lineWidth: 1))
                        .shadow(color: .black.opacity(0.25), radius: 2, x: 2, y: 2)
                        .position(x: point.x - model.origin.x, y: max(22, point.y - model.origin.y - 24))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}
