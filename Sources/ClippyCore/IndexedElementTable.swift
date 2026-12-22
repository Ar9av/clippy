import CoreGraphics
import Foundation

/// One actionable accessibility control numbered `#1..#N` for compact,
/// pixel-independent LLM commands (`press #3`, `type #5 "hello"`, `focus #2`).
public struct IndexedElement: Identifiable, Equatable, Sendable {
    public let id: Int
    public let label: String
    public let role: String
    public let frame: CGRect
    public let enabled: Bool
    public let value: String?
    public let checked: Bool?
    public let focused: Bool
    public let isSecure: Bool
    /// True when the control belongs to an open menu, popover, sheet, or dialog
    /// so it gets prioritized ahead of background window chrome.
    public let isInOverlayLayer: Bool
    public let pid: Int32

    public init(
        id: Int,
        label: String,
        role: String,
        frame: CGRect,
        enabled: Bool,
        value: String? = nil,
        checked: Bool? = nil,
        focused: Bool = false,
        isSecure: Bool = false,
        isInOverlayLayer: Bool = false,
        pid: Int32 = 0
    ) {
        self.id = id
        self.label = label
        self.role = role
        self.frame = frame
        self.enabled = enabled
        self.value = value
        self.checked = checked
        self.focused = focused
        self.isSecure = isSecure
        self.isInOverlayLayer = isInOverlayLayer
        self.pid = pid
    }

    public var center: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }

    public var isEditable: Bool {
        let editable: Set<String> = [
            "TextField", "AXTextField",
            "TextArea", "AXTextArea",
            "SearchField", "AXSearchField",
            "ComboBox", "AXComboBox"
        ]
        return editable.contains(role)
    }

    public var isSingleLineField: Bool {
        let single: Set<String> = [
            "TextField", "AXTextField",
            "SearchField", "AXSearchField"
        ]
        return single.contains(role)
    }

    /// Compact single-line representation for the streaming command planner.
    /// Keeps prompt token count small while preserving state, focus, and coords.
    public var promptLine: String { promptLine(at: center) }

    func promptLine(at point: CGPoint) -> String {
        let cx = Int(point.x.rounded())
        let cy = Int(point.y.rounded())
        var out = "#\(id) [\(role)] \"\(label)\" (\(cx),\(cy))"
        if let value, !isSecure {
            let trimmed = value
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                out += " =(empty)"
            } else {
                let shown = trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed
                out += " =\"\(shown)\""
            }
        }
        if let checked { out += checked ? " [checked]" : " [unchecked]" }
        if focused { out += " [focused]" }
        if !enabled { out += " [disabled]" }
        if isInOverlayLayer { out += " [overlay]" }
        if isSecure { out += " [secure]" }
        return out
    }
}

/// Snapshot of indexed `#1..#N` elements for a target app at a point in time.
public struct IndexedElementTable: Equatable, Sendable {
    public let generation: Int
    public let appName: String
    public let pid: Int32
    public let capturedAt: TimeInterval
    public let elements: [IndexedElement]

    public init(
        generation: Int,
        appName: String,
        pid: Int32,
        capturedAt: TimeInterval = Date().timeIntervalSinceReferenceDate,
        elements: [IndexedElement]
    ) {
        self.generation = generation
        self.appName = appName
        self.pid = pid
        self.capturedAt = capturedAt
        self.elements = elements
    }

    public func element(_ index: Int) -> IndexedElement? {
        elements.first { $0.id == index }
    }

    /// The innermost listed control covering a global top-left point.
    public func smallestElement(at point: CGPoint) -> IndexedElement? {
        elements.filter { $0.frame.contains(point) }
            .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// Compact block included in the streaming planner prompt, with positions
    /// in the screenshot's pixels: that is what a click is given in, and the
    /// screenshot is usually smaller than the display.
    public func promptBlock(frameSize: CGSize, displayFrame: CGRect) -> String {
        guard !elements.isEmpty else { return "(no indexed controls)" }
        let sx = displayFrame.width > 0 ? frameSize.width / displayFrame.width : 1
        let sy = displayFrame.height > 0 ? frameSize.height / displayFrame.height : 1
        return elements.map {
            $0.promptLine(at: CGPoint(
                x: ($0.center.x - displayFrame.minX) * sx, y: ($0.center.y - displayFrame.minY) * sy
            ))
        }.joined(separator: "\n")
    }

    /// Builds a prioritized `#1..#N` table from raw `ScreenElementSummary`
    /// items: overlay elements first, then focused/editable/named controls,
    /// ordered in reading order and capped at `limit` (default 150, matching
    /// Freefall).
    public static func from(
        summaries: [ScreenElementSummary],
        appName: String,
        pid: Int32,
        generation: Int,
        limit: Int = 150
    ) -> IndexedElementTable {
        let ordered = ScreenElementSummary.promptOrdered(summaries, limit: limit)
        let indexed = ordered.enumerated().map { offset, item in
            let secure = AutomationSafety.isSecureField(role: item.role, subrole: "")
                || AutomationSafety.isSecureField(role: "AX" + item.role, subrole: "")
            return IndexedElement(
                id: offset + 1,
                label: item.label,
                role: item.role,
                frame: item.frame,
                enabled: item.enabled,
                value: secure ? nil : item.value,
                checked: item.checked,
                focused: item.focused,
                isSecure: secure,
                isInOverlayLayer: item.role == "MenuItem" || item.role == "Menu",
                pid: pid
            )
        }
        return IndexedElementTable(
            generation: generation,
            appName: appName,
            pid: pid,
            elements: indexed
        )
    }

    /// Re-verifies an element snapshot right before acting (`ElementCheck`).
    /// Returns `true` if the element moved, changed role/label, or changed PID.
    public static func hasElementChanged(
        expected: IndexedElement,
        liveRole: String?,
        liveLabel: String?,
        liveFrame: CGRect?,
        livePID: Int32,
        tolerance: CGFloat = 2.0
    ) -> Bool {
        guard livePID == expected.pid else { return true }
        if let liveRole, !liveRole.isEmpty {
            let normExpected = expected.role.replacingOccurrences(of: "AX", with: "")
            let normLive = liveRole.replacingOccurrences(of: "AX", with: "")
            if normExpected.caseInsensitiveCompare(normLive) != .orderedSame {
                return true
            }
        }
        if let liveLabel, !expected.label.isEmpty, liveLabel != expected.label {
            return true
        }
        if let liveFrame {
            if abs(liveFrame.origin.x - expected.frame.origin.x) > tolerance
                || abs(liveFrame.origin.y - expected.frame.origin.y) > tolerance
                || abs(liveFrame.size.width - expected.frame.size.width) > tolerance
                || abs(liveFrame.size.height - expected.frame.size.height) > tolerance {
                return true
            }
        }
        return false
    }
}
