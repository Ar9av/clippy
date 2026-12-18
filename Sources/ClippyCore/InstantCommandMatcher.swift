import CoreGraphics
import Foundation

/// Zero-LLM instant command matcher modeled after Freefall's `instant.py`.
/// Matches everyday navigation, scroll, tab, zoom, click, type, and open
/// requests in < 1 ms with no model call and no API key, then feeds standard
/// `FreefallCommand` lines through the exact same safety gate and execution mode.
public enum InstantCommandMatcher {
    public struct ScrollMemory: Equatable, Sendable {
        public let dx: Double
        public let dy: Double
        public let timestamp: TimeInterval

        public init(dx: Double, dy: Double, timestamp: TimeInterval) {
            self.dx = dx
            self.dy = dy
            self.timestamp = timestamp
        }
    }

    public struct MatchResult: Equatable, Sendable {
        public let commands: [FreefallCommand]
        public let summary: String
        public let updatedScroll: ScrollMemory?

        public init(
            commands: [FreefallCommand],
            summary: String,
            updatedScroll: ScrollMemory? = nil
        ) {
            self.commands = commands
            self.summary = summary
            self.updatedScroll = updatedScroll
        }
    }

    public static let repeatWindowSeconds: TimeInterval = 15.0
    public static let notchPixels: Double = 120.0

    private static let browserNames: Set<String> = [
        "safari", "google chrome", "chrome", "chromium", "arc", "brave browser",
        "brave", "firefox", "microsoft edge", "edge", "opera", "vivaldi",
        "orion", "zen", "zen browser", "dia", "comet", "chatgpt atlas"
    ]

    public static func isBrowser(_ appName: String) -> Bool {
        let lower = appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if browserNames.contains(lower) { return true }
        return lower.contains("chrome") || lower.contains("safari")
            || lower.contains("firefox") || lower.contains("browser")
    }

    /// Attempts to match `rawText` to an instant local command.
    /// Returns `nil` for anything ambiguous, multi-step, or conversational so
    /// it falls through to the LLM planner.
    public static func match(
        _ rawText: String,
        appName: String,
        pointer: CGPoint,
        frameSize: CGSize,
        lastScroll: ScrollMemory? = nil,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> MatchResult? {
        let cleaned = stripPoliteness(rawText)
        guard !cleaned.isEmpty else { return nil }
        let lower = cleaned.lowercased()

        // 0. Instant voice/mic sanity checks (<1ms, works even offline).
        // Note: stripPoliteness removes "can you ", so "Can you hear me?" becomes "hear me".
        switch lower {
        case "hear me", "can you hear me", "do you hear me",
             "hear me now", "can you hear me now",
             "are you listening", "listening", "are you there", "you there":
            return MatchResult(
                commands: [.say(text: "Yes, I can hear you.")],
                summary: "Yes, I can hear you."
            )
        default:
            break
        }

        // 1. Repeat last scroll ("again", "a little more", "another page")
        if let prev = lastScroll, (now - prev.timestamp) <= repeatWindowSeconds {
            if lower == "again" || lower == "more" || lower == "keep going" || lower == "keep scrolling" {
                let cmd = FreefallCommand.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: prev.dx, dy: prev.dy)
                return MatchResult(
                    commands: [cmd],
                    summary: "Scrolled again.",
                    updatedScroll: ScrollMemory(dx: prev.dx, dy: prev.dy, timestamp: now)
                )
            }
            if lower == "a little more" || lower == "little more" || lower == "a bit more" || lower == "bit more" {
                let halfDX = prev.dx * 0.5
                let halfDY = prev.dy * 0.5
                let cmd = FreefallCommand.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: halfDX, dy: halfDY)
                return MatchResult(
                    commands: [cmd],
                    summary: "Scrolled a little more.",
                    updatedScroll: ScrollMemory(dx: halfDX, dy: halfDY, timestamp: now)
                )
            }
            if lower == "another page" || lower == "next page" {
                let pageDY = prev.dy < 0 ? -Double(frameSize.height) * 0.85 : Double(frameSize.height) * 0.85
                let cmd = FreefallCommand.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: 0, dy: pageDY)
                return MatchResult(
                    commands: [cmd],
                    summary: "Scrolled another page.",
                    updatedScroll: ScrollMemory(dx: 0, dy: pageDY, timestamp: now)
                )
            }
        }

        // 2. Quoted or explicit `type ...` (checked before multi-part guard)
        if lower.hasPrefix("type ") {
            let payload = String(cleaned.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty else { return nil }
            let unquoted: String
            if payload.hasPrefix("\"") && payload.hasSuffix("\"") && payload.count >= 2 {
                unquoted = String(payload.dropFirst().dropLast())
            } else {
                guard !looksTasky(payload.lowercased()) else { return nil }
                unquoted = payload
            }
            guard !unquoted.isEmpty else { return nil }
            return MatchResult(
                commands: [.type(text: unquoted)],
                summary: "Typed “\(unquoted)”."
            )
        }

        // Reject multi-part or tasky sentences for all remaining patterns
        guard !looksTasky(lower) else { return nil }

        // 3. Scroll commands
        if let scrollMatch = matchScroll(lower, pointer: pointer, frameSize: frameSize, now: now) {
            return scrollMatch
        }

        // 4. Tab / Zoom / Undo
        switch lower {
        case "next tab", "switch tab":
            return MatchResult(commands: [.press(chord: "control+tab")], summary: "Switched to next tab.")
        case "previous tab", "prev tab", "last tab":
            return MatchResult(commands: [.press(chord: "control+shift+tab")], summary: "Switched to previous tab.")
        case "zoom in", "bigger":
            return MatchResult(commands: [.press(chord: "cmd+=")], summary: "Zoomed in.")
        case "zoom out", "smaller":
            return MatchResult(commands: [.press(chord: "cmd+-")], summary: "Zoomed out.")
        case "reset zoom", "actual size":
            return MatchResult(commands: [.press(chord: "cmd+0")], summary: "Reset zoom.")
        case "undo":
            return MatchResult(commands: [.press(chord: "cmd+z")], summary: "Undid last action.")
        default:
            break
        }

        // 5. Browser-only shortcuts (never fire cmd+r in Xcode/Terminal!)
        if isBrowser(appName) {
            switch lower {
            case "new tab", "open a new tab", "open new tab":
                return MatchResult(commands: [.press(chord: "cmd+t")], summary: "Opened a new tab.")
            case "go back", "back":
                return MatchResult(commands: [.press(chord: "cmd+[")], summary: "Went back.")
            case "go forward", "forward":
                return MatchResult(commands: [.press(chord: "cmd+]")], summary: "Went forward.")
            case "reload", "refresh", "reload page", "refresh page", "reload this page":
                return MatchResult(commands: [.press(chord: "cmd+r")], summary: "Reloaded page.")
            case "find", "find on page", "search page":
                return MatchResult(commands: [.press(chord: "cmd+f")], summary: "Opened Find.")
            default:
                break
            }
        }

        // 6. Pointer click at current cursor
        switch lower {
        case "click", "click here", "left click":
            return MatchResult(
                commands: [.click(x: Double(pointer.x), y: Double(pointer.y), button: .left, count: 1)],
                summary: "Clicked at cursor."
            )
        case "double click", "double-click", "double click here":
            return MatchResult(
                commands: [.doubleClick(x: Double(pointer.x), y: Double(pointer.y))],
                summary: "Double-clicked at cursor."
            )
        case "right click", "right-click", "right click here":
            return MatchResult(
                commands: [.click(x: Double(pointer.x), y: Double(pointer.y), button: .right, count: 1)],
                summary: "Right-clicked at cursor."
            )
        default:
            break
        }

        // 7. Explicit key press: `press cmd+t`, `press escape`, `press tab`
        if lower.hasPrefix("press ") {
            let chord = String(lower.dropFirst(6))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: " + ", with: "+")
                .replacingOccurrences(of: " ", with: "+")
            if isValidChord(chord) {
                return MatchResult(
                    commands: [.press(chord: chord)],
                    summary: "Pressed \(chord)."
                )
            }
        }

        // 8. Open app / folder / URL: `open Safari`, `open github.com`
        if lower.hasPrefix("open ") || lower.hasPrefix("launch ") || lower.hasPrefix("switch to ") {
            let prefixLen = lower.hasPrefix("switch to ") ? 10 : (lower.hasPrefix("launch ") ? 7 : 5)
            var target = String(cleaned.dropFirst(prefixLen))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip leading "the " / "my " and trailing " app" / " folder"
            for lead in ["the ", "my "] where target.lowercased().hasPrefix(lead) {
                target = String(target.dropFirst(lead.count))
            }
            for trail in [" app", " application", " folder"] where target.lowercased().hasSuffix(trail) {
                target = String(target.dropLast(trail.count))
            }
            // Drop single trailing dictation period ("Open Amazon.com." -> "Amazon.com")
            if target.hasSuffix(".") {
                target = String(target.dropLast())
            }
            target = target.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty, target.split(separator: " ").count <= 4 else { return nil }
            let normalized = normalizeOpenTarget(target)
            return MatchResult(
                commands: [.open(target: normalized)],
                summary: "Opened \(target)."
            )
        }

        return nil
    }

    private static func matchScroll(
        _ lower: String,
        pointer: CGPoint,
        frameSize: CGSize,
        now: TimeInterval
    ) -> MatchResult? {
        if lower == "page down" || lower == "scroll down a page" || lower == "scroll a page down" {
            let dy = -Double(frameSize.height) * 0.85
            return MatchResult(
                commands: [.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: 0, dy: dy)],
                summary: "Scrolled down a page.",
                updatedScroll: ScrollMemory(dx: 0, dy: dy, timestamp: now)
            )
        }
        if lower == "page up" || lower == "scroll up a page" || lower == "scroll a page up" {
            let dy = Double(frameSize.height) * 0.85
            return MatchResult(
                commands: [.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: 0, dy: dy)],
                summary: "Scrolled up a page.",
                updatedScroll: ScrollMemory(dx: 0, dy: dy, timestamp: now)
            )
        }
        if lower == "scroll down half a page" || lower == "half a page down" {
            let dy = -Double(frameSize.height) * 0.42
            return MatchResult(
                commands: [.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: 0, dy: dy)],
                summary: "Scrolled down half a page.",
                updatedScroll: ScrollMemory(dx: 0, dy: dy, timestamp: now)
            )
        }
        if lower == "scroll up half a page" || lower == "half a page up" {
            let dy = Double(frameSize.height) * 0.42
            return MatchResult(
                commands: [.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: 0, dy: dy)],
                summary: "Scrolled up half a page.",
                updatedScroll: ScrollMemory(dx: 0, dy: dy, timestamp: now)
            )
        }

        guard lower.hasPrefix("scroll ") else { return nil }
        let rest = String(lower.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: " ").map(String.init)
        guard let dir = parts.first, ["up", "down", "left", "right"].contains(dir) else { return nil }

        let modifier = parts.dropFirst().joined(separator: " ")
        var notches = 3.0
        if let n = Double(modifier), n > 0, n <= 20 {
            notches = n
        } else if modifier == "a little" || modifier == "a bit" || modifier == "slightly" {
            notches = 1.5
        } else if modifier == "a lot" || modifier == "more" || modifier == "far" {
            notches = 6.0
        } else if !modifier.isEmpty {
            return nil
        }

        let mag = notches * notchPixels
        let (dx, dy): (Double, Double) = switch dir {
        case "up": (0, mag)
        case "down": (0, -mag)
        case "left": (mag, 0)
        default: (-mag, 0)
        }
        return MatchResult(
            commands: [.scroll(x: Double(pointer.x), y: Double(pointer.y), dx: dx, dy: dy)],
            summary: "Scrolled \(dir).",
            updatedScroll: ScrollMemory(dx: dx, dy: dy, timestamp: now)
        )
    }

    private static func stripPoliteness(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "hey clippy,", "hey clippy", "ok clippy,", "ok clippy",
            "clippy,", "clippy ",
            "please ", "can you ", "could you ", "would you "
        ]
        var changed = true
        while changed {
            changed = false
            let lower = s.lowercased()
            for p in prefixes where lower.hasPrefix(p) {
                s = String(s.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        // Drop single trailing `?`, `!`, or `.` before suffix stripping so
        // dictated phrases like "scroll down please." strip cleanly.
        if s.hasSuffix("?") || s.hasSuffix("!") {
            s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasSuffix(".") && !s.lowercased().hasPrefix("open ") {
            s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let suffixes = [" please", " thanks", " thank you"]
        for suf in suffixes where s.lowercased().hasSuffix(suf) {
            s = String(s.dropLast(suf.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func looksTasky(_ lower: String) -> Bool {
        if lower.contains(",") || lower.contains(";") || lower.contains("\n") { return true }
        let words = Set(lower.split(separator: " ").map(String.init))
        let multiStepMarkers: Set<String> = [
            "and", "then", "after", "before", "because", "while", "until", "into", "where", "which"
        ]
        return !words.isDisjoint(with: multiStepMarkers)
    }

    private static func isValidChord(_ chord: String) -> Bool {
        guard !chord.isEmpty, chord.count <= 32 else { return false }
        let parts = chord.split(separator: "+").map(String.init)
        guard !parts.isEmpty, parts.count <= 4 else { return false }
        let allowedMods: Set<String> = ["cmd", "command", "control", "ctrl", "option", "alt", "shift"]
        let allowedKeys: Set<String> = [
            "tab", "escape", "esc", "return", "enter", "space", "delete", "backspace",
            "up", "down", "left", "right", "home", "end", "pageup", "pagedown",
            "=", "-", "[", "]", "/", ".", ",", ";", "'", "`"
        ]
        for mod in parts.dropLast() where !allowedMods.contains(mod) {
            return false
        }
        guard let key = parts.last else { return false }
        if key.count == 1 && (key.first!.isLetter || key.first!.isNumber) {
            return true
        }
        if key.hasPrefix("f"), let fn = Int(key.dropFirst()), (1...12).contains(fn) {
            return true
        }
        return allowedKeys.contains(key)
    }

    private static func normalizeOpenTarget(_ target: String) -> String {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
            return target
        }
        // Bare domain like "github.com/trending" or "amazon.com"
        if !target.contains(" "),
           let dot = target.firstIndex(of: "."),
           dot > target.startIndex {
            let host = target.split(separator: "/").first.map(String.init) ?? target
            if let tld = host.split(separator: ".").last?.lowercased(),
               commonTLDs.contains(tld) {
                return "https://\(target)"
            }
        }
        return target
    }

    private static let commonTLDs: Set<String> = [
        "com", "org", "net", "io", "dev", "ai", "app", "co", "edu", "gov",
        "gg", "me", "tv", "uk", "de", "fr", "ca", "au", "jp", "in", "xyz", "so"
    ]
}
