/// Notices a model repeating itself: the same actions as last turn, which
/// changed nothing on screen. Pressing Next on page after page is not that.
public struct RepeatGuard {
    private var previous: [String] = []
    private var current: [String] = []
    private var controlsBefore: Int?
    private var pictureBefore: Int?
    private var needsPicture = false
    public private(set) var isStuck = false
    /// The last turn acted, and nothing looks different.
    public private(set) var changedNothing = false

    public init() {}

    /// Call before each turn with fingerprints of the screen. The picture only
    /// counts after an action on no particular control, such as a scroll,
    /// which can move a page without changing any control.
    public mutating func beginTurn(controls: Int, picture: Int) {
        isStuck = !current.isEmpty && current == previous && controls == controlsBefore
            && (!needsPicture || picture == pictureBefore)
        changedNothing = !current.isEmpty && controls == controlsBefore && picture == pictureBefore
        previous = current
        current = []
        controlsBefore = controls
        pictureBefore = picture
        needsPicture = false
    }

    /// Records an action; true when it would complete a third identical turn.
    public mutating func completesThirdRepeat(_ action: String, onControl: Bool) -> Bool {
        current.append(action)
        if !onControl { needsPicture = true }
        return isStuck && current == previous
    }
}
