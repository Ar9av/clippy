import Foundation

/// Decides when the screen has finished reacting to an action, so the next
/// look is of the result and not of what was there before.
public enum ScreenSettle {
    /// Settled once the screen has changed since `start` and then held still
    /// for `quiet`, or if nothing has changed for `noChange`.
    public static func isSettled(
        since start: TimeInterval, lastChange: TimeInterval?, now: TimeInterval,
        quiet: TimeInterval = 0.15, noChange: TimeInterval = 0.3
    ) -> Bool {
        if let lastChange, lastChange > start { return now - lastChange >= quiet }
        return now - start >= noChange
    }

    /// How still the screen must be to end a requested wait early. Longer
    /// waits expect slower things, so they ask for more.
    public static func quietForWait(ms: Int) -> TimeInterval {
        max(0.5, Double(ms) / 1000 * 0.35)
    }
}
