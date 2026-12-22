/// Notices a model going round in circles: the same one, two or three turns
/// again, from the same screens. Pressing Next on page after page is not that.
public struct RepeatGuard {
    private struct Turn {
        var controls: Int
        var picture: Int
        var needsPicture = false
        var usedAppTool = false
        var skippedClick = false
        var actions: [String] = []

        func looksLike(_ other: Turn, comparingPicture: Bool) -> Bool {
            controls == other.controls && (!comparingPicture || picture == other.picture)
        }
    }

    private static let longestCycle = 3
    private var turns: [Turn] = []
    /// How many turns the current cycle takes; nil when not repeating.
    private var cycle: Int?
    public var isStuck: Bool { cycle != nil }
    /// The last turn acted, and nothing looks different. Never so after an app
    /// tool: it works off screen, and doubting it would add an event twice.
    public private(set) var changedNothing = false

    public init() {}

    /// Call before each turn with fingerprints of the screen. The picture only
    /// counts after an action on no particular control, such as a scroll,
    /// which can move a page without changing any control.
    public mutating func beginTurn(controls: Int, picture: Int) {
        turns.append(Turn(controls: controls, picture: picture))
        turns = Array(turns.suffix(Self.longestCycle * 2 + 1))
        cycle = (1...Self.longestCycle).first(where: hasRepeated)
        let now = turns[turns.count - 1]
        changedNothing = turns.dropLast().last.map {
            !$0.actions.isEmpty && !$0.usedAppTool && now.looksLike($0, comparingPicture: true)
        } ?? false
    }

    /// Whether the last `length` finished turns did what the `length` before
    /// them did, from the same screens, and led back to where they started.
    private func hasRepeated(_ length: Int) -> Bool {
        let now = turns.count - 1
        guard now >= length * 2 else { return false }
        // A turn's screen is the result of the turn before it.
        return (now - length + 1...now).allSatisfy { index in
            let done = turns[index - 1], before = turns[index - 1 - length]
            return !done.actions.isEmpty && done.actions == before.actions
                && turns[index].looksLike(turns[index - length], comparingPicture: done.needsPicture)
        }
    }

    /// Records that this turn did something through macOS instead of the screen.
    public mutating func noteAppTool() {
        guard let last = turns.indices.last else { return }
        turns[last].usedAppTool = true
    }

    /// Records a click skipped because the screen changed; true when that has
    /// now happened three turns in a row.
    public mutating func skippedClickThreeTurnsRunning() -> Bool {
        guard let last = turns.indices.last else { return false }
        turns[last].skippedClick = true
        return turns.count >= 3 && turns.suffix(3).allSatisfy(\.skippedClick)
    }

    /// Records an action; true when it would complete a third identical round.
    public mutating func completesThirdRepeat(_ action: String, onControl: Bool) -> Bool {
        guard let last = turns.indices.last else { return false }
        turns[last].actions.append(action)
        if !onControl { turns[last].needsPicture = true }
        guard let cycle else { return false }
        return turns[last].actions == turns[last - cycle].actions
    }
}
