import CoreGraphics
import Foundation

/// How Clippy executes screen actions — modeled directly after Freefall's four
/// modes so the user can choose between zero-touch preview, background AX
/// automation, full HID driving, or non-destructive visual guidance.
public enum ExecutionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Plans commands and shows Clippy at the target, but posts no OS input.
    case dryRun
    /// Default: acts inside the target app through Accessibility (`AXPress`,
    /// `AXValue`) or `CGEventPostToPid` without moving the user's pointer.
    case background
    /// Uses the real mouse and keyboard (`CGEventPost`). Moving the mouse or
    /// pressing a key immediately interrupts and hands control back to the user.
    case drive
    /// Explains out loud, flies Clippy to targets, and draws overlay callouts
    /// (circles, arrows, highlights), but refuses every acting command.
    case guide

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dryRun: "Dry-run"
        case .background: "Background"
        case .drive: "Drive"
        case .guide: "Guide"
        }
    }

    public var shortTitle: String {
        switch self {
        case .dryRun: "Dry"
        case .background: "Bg"
        case .drive: "Drive"
        case .guide: "Guide"
        }
    }

    public var detail: String {
        switch self {
        case .dryRun:
            "Plans actions and shows where Clippy would act, without clicking or typing."
        case .background:
            "Acts inside the target app via Accessibility while your cursor stays put."
        case .drive:
            "Uses the real mouse and keyboard. Move the mouse or type to take over immediately."
        case .guide:
            "Explains, points, and draws callouts on screen — never clicks or types."
        }
    }

    public var postsInput: Bool {
        self == .background || self == .drive
    }

    public var movesPointer: Bool {
        self == .drive
    }

    public var allowsActing: Bool {
        self != .guide
    }

    public var allowsDrawing: Bool {
        self == .guide || self == .dryRun
    }
}

/// Sensitivity for detecting when the user takes over the mouse in Drive or
/// Dry-run mode. Assistive mode ignores small pointer drift from head pointers
/// or gamepads while still interrupting on deliberate travel, clicks, or keys.
public enum PointerTolerance: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case sensitive
    case assistive

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .standard: "Standard"
        case .sensitive: "Sensitive"
        case .assistive: "Assistive"
        }
    }

    public var detail: String {
        switch self {
        case .standard: "3 pointer moves within 0.25s pause Clippy."
        case .sensitive: "2 pointer moves within 0.25s pause Clippy."
        case .assistive: "Ignores pointer drift; requires 3 moves over 48pt within 0.5s."
        }
    }

    public var requiredMoves: Int {
        switch self {
        case .standard: 3
        case .sensitive: 2
        case .assistive: 3
        }
    }

    public var windowSeconds: TimeInterval {
        switch self {
        case .standard, .sensitive: 0.25
        case .assistive: 0.50
        }
    }

    public var minimumTravelPoints: CGFloat {
        switch self {
        case .standard, .sensitive: 0
        case .assistive: 48
        }
    }
}

/// Magic tag stamped onto `kCGEventSourceUserData` for every synthetic HID
/// event posted by Clippy, so our listen-only `CGEventTap` can ignore Clippy's
/// own events and only react to genuine human input.
public enum InjectedEventTag {
    public static let value: Int64 = 0x434C_4950_5059_4646 // "CLIPPYFF"
}

/// Action decided by `SafetyKillSwitch` / `UserTakeoverArbiter`.
public enum InterruptDecision: Equatable, Sendable {
    case none
    /// Single Esc: stop spoken audio, clear Guide ink, or interrupt active turn.
    case singleEscape
    /// Double Esc within 1.0s: hard kill all running actions & release held keys.
    case killAll
    /// User touched keyboard or mouse during Drive / Dry-run execution.
    case userTakeover
}

/// Pure-Swift Esc-twice kill switch + user pointer/keyboard takeover arbiter.
/// Keeping this in `ClippyCore` makes every edge case deterministic and unit
/// testable without needing a live `CGEventTap`.
public final class SafetyKillSwitch {
    public let doubleEscapeWindow: TimeInterval
    public var tolerance: PointerTolerance

    private var lastEscapeTime: TimeInterval?
    private var recentMoves: [(time: TimeInterval, point: CGPoint)] = []

    public init(
        doubleEscapeWindow: TimeInterval = 1.0,
        tolerance: PointerTolerance = .standard
    ) {
        self.doubleEscapeWindow = doubleEscapeWindow
        self.tolerance = tolerance
    }

    public func reset() {
        lastEscapeTime = nil
        recentMoves.removeAll()
    }

    /// Record an Escape key-down at `now` (monotonic seconds).
    public func recordEscape(at now: TimeInterval) -> InterruptDecision {
        defer { lastEscapeTime = now }
        if let previous = lastEscapeTime, (now - previous) <= doubleEscapeWindow {
            lastEscapeTime = nil
            return .killAll
        }
        return .singleEscape
    }

    /// Record a non-Escape user keyDown, mouseDown, scroll, or mouseDrag.
    public func recordDirectUserInput(agentBusy: Bool, mode: ExecutionMode) -> InterruptDecision {
        guard agentBusy else { return .none }
        // In Background and Guide modes, the user is expected to keep working
        // in other apps without interrupting Clippy; Esc twice still stops it.
        guard mode == .drive || mode == .dryRun else { return .none }
        return .userTakeover
    }

    /// Record a user mouseMoved event.
    public func recordMouseMove(
        to point: CGPoint,
        at now: TimeInterval,
        agentBusy: Bool,
        mode: ExecutionMode
    ) -> InterruptDecision {
        guard agentBusy, mode == .drive || mode == .dryRun else {
            recentMoves.removeAll()
            return .none
        }

        let cutoff = now - tolerance.windowSeconds
        recentMoves.removeAll { $0.time < cutoff }
        recentMoves.append((time: now, point: point))

        guard recentMoves.count >= tolerance.requiredMoves else {
            return .none
        }

        if tolerance.minimumTravelPoints > 0, let first = recentMoves.first?.point {
            let dx = point.x - first.x
            let dy = point.y - first.y
            let travel = hypot(dx, dy)
            guard travel >= tolerance.minimumTravelPoints else {
                return .none
            }
        }

        recentMoves.removeAll()
        return .userTakeover
    }
}
