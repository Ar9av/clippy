import CoreGraphics
import Foundation

/// Compact one-command-per-line grammar modeled after Freefall's `commands.py`.
/// Because each command fits on a single line, Clippy parses, safety-checks,
/// and dispatches each command the instant `\n` streams in from the LLM.
public enum FreefallCommand: Equatable, Sendable {
    public enum MouseButton: String, Codable, Equatable, Sendable {
        case left
        case right
        case middle
    }

    case move(x: Double, y: Double)
    case click(x: Double, y: Double, button: MouseButton, count: Int)
    case doubleClick(x: Double, y: Double)
    case drag(x1: Double, y1: Double, x2: Double, y2: Double)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    case type(text: String)
    case press(chord: String)
    case pressElement(index: Int)
    case typeElement(index: Int, text: String)
    case focusElement(index: Int)
    case open(target: String)
    case app(AppToolCall)
    case wait(ms: Int)
    case say(text: String)
    case done(summary: String)

    // Guide / overlay annotations (non-acting)
    case point(x: Double, y: Double, label: String?)
    case pointElement(index: Int, label: String?)
    case circle(x: Double, y: Double, radius: Double)
    case arrow(x1: Double, y1: Double, x2: Double, y2: Double)
    case highlight(x: Double, y: Double, width: Double, height: Double)
    case clearOverlay

    /// Whether this command mutates OS state / posts input.
    public var isActingCommand: Bool {
        switch self {
        case .say, .done, .wait, .point, .pointElement, .circle, .arrow, .highlight, .clearOverlay:
            return false
        case .move, .click, .doubleClick, .drag, .scroll, .type, .press,
             .pressElement, .typeElement, .focusElement, .open:
            return true
        case .app(let call):
            return !call.isRead
        }
    }

    /// Text this command types, which must stay out of the log.
    private var typedText: String? {
        switch self {
        case .type(let text), .typeElement(_, let text): text
        case .app(let call): call.arguments.joined()
        default: nil
        }
    }

    /// `displaySummary` for the log: how much was typed, never what.
    public var logSummary: String {
        switch self {
        case .type(let text): "Type \(text.count) characters"
        case .typeElement(let index, let text): "Type \(text.count) characters into #\(index)"
        case .app(let call): "App tool \(call.kind.rawValue)"
        default: displaySummary
        }
    }

    /// A result, or the reason for a question, for the log.
    public func logDetail(_ detail: String) -> String? { typedText == nil ? detail : nil }

    public var displaySummary: String {
        switch self {
        case .move(let x, let y):
            "Move pointer to (\(Int(x)), \(Int(y)))"
        case .click(let x, let y, let button, let count):
            count > 1
                ? "Click \(button.rawValue) ×\(count) at (\(Int(x)), \(Int(y)))"
                : "\(button == .left ? "Click" : "\(button.rawValue.capitalized) click") at (\(Int(x)), \(Int(y)))"
        case .doubleClick(let x, let y):
            "Double-click at (\(Int(x)), \(Int(y)))"
        case .drag(let x1, let y1, let x2, let y2):
            "Drag (\(Int(x1)), \(Int(y1))) → (\(Int(x2)), \(Int(y2)))"
        case .scroll(_, _, let dx, let dy):
            if abs(dy) >= abs(dx) {
                "Scroll \(dy < 0 ? "down" : "up")"
            } else {
                "Scroll \(dx < 0 ? "right" : "left")"
            }
        case .type(let text):
            "Type “\(text.prefix(40))”"
        case .press(let chord):
            "Press \(chord)"
        case .pressElement(let index):
            "Press #\(index)"
        case .typeElement(let index, let text):
            "Type “\(text.prefix(40))” into #\(index)"
        case .focusElement(let index):
            "Focus #\(index)"
        case .open(let target):
            "Open \(target)"
        case .app(let call):
            call.displaySummary
        case .wait(let ms):
            "Wait \(ms)ms"
        case .say(let text):
            text
        case .done(let summary):
            summary.isEmpty ? "Done." : summary
        case .point(let x, let y, let label):
            label.map { "Point to “\($0)”" } ?? "Point at (\(Int(x)), \(Int(y)))"
        case .pointElement(let index, let label):
            label.map { "Point to #\(index): “\($0)”" } ?? "Point to #\(index)"
        case .circle(let x, let y, _):
            "Circle (\(Int(x)), \(Int(y)))"
        case .arrow(_, _, let x2, let y2):
            "Arrow to (\(Int(x2)), \(Int(y2)))"
        case .highlight(_, _, _, _):
            "Highlight region"
        case .clearOverlay:
            "Clear annotations"
        }
    }
}

/// Stateful streaming parser for Freefall-style command lines.
/// Feeds arbitrary text deltas and emits parsed commands as soon as `\n` lands.
public final class LineCommandParser {
    private var buffer = ""
    private var inCodeFence = false
    /// When set (e.g. for Gemini's 0–1000 coordinate grid), pixel coordinates
    /// are transparently scaled from `[0, 1000]` into `frameSize`.
    public let norm1000FrameSize: CGSize?

    public init(norm1000FrameSize: CGSize? = nil) {
        self.norm1000FrameSize = norm1000FrameSize
    }

    public func feed(_ delta: String) -> [FreefallCommand] {
        buffer.append(delta)
        var emitted: [FreefallCommand] = []
        while let nl = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<nl])
            buffer.removeSubrange(...nl)
            if let cmd = parseLine(line) {
                emitted.append(cmd)
            }
        }
        return emitted
    }

    /// Flushes any trailing line at end-of-stream. If `truncated == true`
    /// (e.g. hit max_tokens mid-line), drops the unfinished buffer so a
    /// truncated `click 640 3` (meant to be `click 640 300`) never runs!
    public func flush(truncated: Bool = false) -> [FreefallCommand] {
        let remainder = buffer
        buffer = ""
        guard !truncated else { return [] }
        guard let cmd = parseLine(remainder) else { return [] }
        return [cmd]
    }

    public func parseLine(_ raw: String) -> FreefallCommand? {
        var line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        // Toggle / skip markdown code fences
        if line.hasPrefix("```") {
            inCodeFence.toggle()
            return nil
        }

        // Strip leading bullets, numbering ("1. ", "2) "), and inline backticks
        line = line.replacingOccurrences(
            of: #"^(?:[-*•]\s+|\d+[.)]\s+)"#,
            with: "",
            options: .regularExpression
        )
        if line.hasPrefix("`") && line.hasSuffix("`") && line.count >= 2 {
            line = String(line.dropFirst().dropLast())
        }
        // Normalize smart quotes to straight quotes
        line = line
            .replacingOccurrences(of: "\u{201C}", with: "\"")
            .replacingOccurrences(of: "\u{201D}", with: "\"")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !line.isEmpty, !line.hasPrefix("//"), !line.hasPrefix("# ") else {
            return nil
        }

        // Allow function-call style like `click(120, 340)` -> `click 120 340`
        if let openParen = line.firstIndex(of: "("),
           line.hasSuffix(")"),
           !line[..<openParen].contains(" "),
           !line[..<openParen].contains("\"") {
            let verbPart = String(line[..<openParen])
            let argsPart = String(line[line.index(after: openParen)..<line.index(before: line.endIndex)])
                .replacingOccurrences(of: ",", with: " ")
            line = "\(verbPart) \(argsPart)"
        }

        let tokens = tokenize(line)
        guard let first = tokens.first else { return nil }
        let verb = first.lowercased()
        let args = Array(tokens.dropFirst())

        func scaleX(_ v: Double) -> Double {
            guard let size = norm1000FrameSize else { return v }
            return (v / 1000.0) * Double(size.width)
        }
        func scaleY(_ v: Double) -> Double {
            guard let size = norm1000FrameSize else { return v }
            return (v / 1000.0) * Double(size.height)
        }
        func elementIndex(_ token: String) -> Int? {
            guard token.hasPrefix("#") else { return nil }
            return Int(token.dropFirst())
        }

        switch verb {
        case "move", "hover":
            guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { return nil }
            return .move(x: scaleX(x), y: scaleY(y))

        case "click":
            if let firstArg = args.first, let idx = elementIndex(firstArg) {
                return .pressElement(index: idx)
            }
            guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { return nil }
            var button: FreefallCommand.MouseButton = .left
            var count = 1
            for extra in args.dropFirst(2) {
                let lower = extra.lowercased()
                if let b = FreefallCommand.MouseButton(rawValue: lower) {
                    button = b
                } else if lower.hasPrefix("x"), let n = Int(lower.dropFirst()), n >= 1, n <= 3 {
                    count = n
                }
            }
            return .click(x: scaleX(x), y: scaleY(y), button: button, count: count)

        case "double", "doubleclick", "double_click":
            guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { return nil }
            return .doubleClick(x: scaleX(x), y: scaleY(y))

        case "rightclick", "right_click":
            guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { return nil }
            return .click(x: scaleX(x), y: scaleY(y), button: .right, count: 1)

        case "drag":
            guard args.count >= 4,
                  let x1 = Double(args[0]), let y1 = Double(args[1]),
                  let x2 = Double(args[2]), let y2 = Double(args[3]) else { return nil }
            return .drag(x1: scaleX(x1), y1: scaleY(y1), x2: scaleX(x2), y2: scaleY(y2))

        case "scroll":
            guard args.count >= 4,
                  let x = Double(args[0]), let y = Double(args[1]),
                  let dx = Double(args[2]), let dy = Double(args[3]) else { return nil }
            return .scroll(x: scaleX(x), y: scaleY(y), dx: dx, dy: dy)

        case "type", "write":
            if args.count >= 2, let idx = elementIndex(args[0]) {
                let text = args.dropFirst().joined(separator: " ")
                guard !text.isEmpty else { return nil }
                return .typeElement(index: idx, text: text)
            }
            let text = args.joined(separator: " ")
            guard !text.isEmpty else { return nil }
            return .type(text: text)

        case "press", "hotkey", "key":
            guard let firstArg = args.first else { return nil }
            if let idx = elementIndex(firstArg) {
                return .pressElement(index: idx)
            }
            return .press(chord: firstArg.lowercased())

        case "focus":
            guard let firstArg = args.first, let idx = elementIndex(firstArg) else { return nil }
            return .focusElement(index: idx)

        case "open", "launch":
            let target = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return nil }
            return .open(target: target)

        case _ where AppToolCall.Kind(rawValue: verb) != nil:
            return AppToolCall.Kind(rawValue: verb).flatMap { AppToolCall(kind: $0, arguments: args) }.map { .app($0) }

        case "wait", "sleep":
            guard let firstArg = args.first, let rawVal = Double(firstArg) else { return nil }
            // Treat <= 20 as seconds if decimal, otherwise ms; clamp to 50...8000ms
            let ms = rawVal <= 15 && firstArg.contains(".") ? Int(rawVal * 1000) : Int(rawVal)
            return .wait(ms: min(max(ms, 50), 8_000))

        case "say", "answer":
            let text = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return .say(text: text)

        case "done", "finish":
            let summary = args.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            return .done(summary: summary)

        case "point":
            if let firstArg = args.first, let idx = elementIndex(firstArg) {
                let label = args.count > 1 ? args.dropFirst().joined(separator: " ") : nil
                return .pointElement(index: idx, label: label)
            }
            guard args.count >= 2, let x = Double(args[0]), let y = Double(args[1]) else { return nil }
            let label = args.count > 2 ? args.dropFirst(2).joined(separator: " ") : nil
            return .point(x: scaleX(x), y: scaleY(y), label: label)

        case "circle":
            guard args.count >= 3,
                  let x = Double(args[0]), let y = Double(args[1]), let r = Double(args[2]) else { return nil }
            return .circle(x: scaleX(x), y: scaleY(y), radius: max(8, r))

        case "arrow":
            guard args.count >= 4,
                  let x1 = Double(args[0]), let y1 = Double(args[1]),
                  let x2 = Double(args[2]), let y2 = Double(args[3]) else { return nil }
            return .arrow(x1: scaleX(x1), y1: scaleY(y1), x2: scaleX(x2), y2: scaleY(y2))

        case "highlight", "box":
            guard args.count >= 4,
                  let x = Double(args[0]), let y = Double(args[1]),
                  let w = Double(args[2]), let h = Double(args[3]) else { return nil }
            return .highlight(x: scaleX(x), y: scaleY(y), width: max(8, w), height: max(8, h))

        case "clear", "erase":
            return .clearOverlay

        default:
            return nil
        }
    }

    private func tokenize(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        var escaped = false

        for ch in line {
            if escaped {
                switch ch {
                case "n": current.append("\n")
                case "t": current.append("\t")
                default: current.append(ch)
                }
                escaped = false
                continue
            }
            if ch == "\\" && inQuotes {
                escaped = true
                continue
            }
            if ch == "\"" {
                if inQuotes {
                    result.append(current)
                    current = ""
                    inQuotes = false
                } else {
                    if !current.isEmpty {
                        result.append(current)
                        current = ""
                    }
                    inQuotes = true
                }
                continue
            }
            if ch.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    result.append(current)
                    current = ""
                }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty {
            result.append(current)
        }
        return result
    }
}

/// Risk verdict produced by `CommandSafetyGate` before any `FreefallCommand`
/// reaches the executor. Combines Clippy's fail-closed Prismor policy with
/// Freefall's 4-tier fast-path / always-confirm / hard-deny model.
public enum CommandGateVerdict: Equatable, Sendable {
    case allow
    case confirm(reason: String)
    case deny(reason: String)
}

/// What Accessibility reports at the point a coordinate click would land on.
public struct ClickTarget: Equatable, Sendable {
    /// Every name found there: the control's own, its text, its groups'.
    public var labels: [String]
    /// Whether the control itself could be named, not just something around it.
    public var isIdentified: Bool
    public var isSecure: Bool

    public init(labels: [String], isIdentified: Bool, isSecure: Bool = false) {
        self.labels = labels
        self.isIdentified = isIdentified
        self.isSecure = isSecure
    }
}

public enum CommandSafetyGate {
    /// Hard-blocked OS chords that lock, log out, or force-quit.
    private static let hardBlockedChords: Set<String> = [
        "control+cmd+q", "ctrl+cmd+q", "cmd+control+q", "cmd+ctrl+q",
        "cmd+shift+q", "shift+cmd+q",
        "cmd+option+escape", "cmd+alt+escape", "option+cmd+escape",
        "control+eject", "cmd+option+eject"
    ]

    /// Chords that close or quit an app/window/tab or submit/delete.
    private static let confirmChords: Set<String> = [
        "cmd+q", "cmd+w", "cmd+shift+w", "cmd+backspace", "cmd+delete",
        "cmd+return", "cmd+enter"
    ]

    /// Destructive shell patterns blocked unconditionally (Freefall tier 1).
    private static let destructiveShellPatterns: [String] = [
        #"\brm\s+-[a-zA-Z]*r[a-zA-Z]*f\b"#,
        #"\brm\s+-[a-zA-Z]*f[a-zA-Z]*r\b"#,
        #"\bsudo\s+"#,
        #"\bdiskutil\s+erase"#,
        #"\bmkfs\b"#,
        #"\bdd\s+if="#,
        #"curl\b.*\|\s*(?:ba)?sh\b"#,
        #"wget\b.*\|\s*(?:ba)?sh\b"#
    ]

    /// Apps, and panes inside editors, where a new line can run a command.
    /// Matched against app names, bundle identifiers and field labels.
    static func isTerminal(_ name: String) -> Bool {
        name.range(
            of: #"\b(terminal|iterm2?|warp|ghostty|kitty|alacritty|wezterm|hyper|tabby|rio|termius)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }

    private static func typingVerdict(
        _ text: String, into place: String, destinations: [String], asksBeforeTyping: Bool
    ) -> CommandGateVerdict {
        if asksBeforeTyping { return .confirm(reason: "Type “\(text.prefix(200))” into \(place)?") }
        if text.contains(where: \.isNewline), destinations.contains(where: isTerminal) {
            return .confirm(reason: "Type multi-line text into \(place)? A terminal can run each line.")
        }
        return .allow
    }

    /// `typingDestinations` names everything typed text might land in, which
    /// may no longer be `appName` if an earlier command switched apps.
    public static func evaluate(
        _ command: FreefallCommand,
        mode: ExecutionMode,
        appName: String,
        elements: IndexedElementTable?,
        clickTarget: ClickTarget? = nil,
        returnOnlySearches: Bool = false,
        hasReadPrivateData: Bool = false,
        asksBeforeTyping: Bool = false,
        typingDestinations: [String] = []
    ) -> CommandGateVerdict {
        // Guide mode refuses every acting command unconditionally.
        if mode == .guide && command.isActingCommand {
            return .deny(reason: "Guide mode never clicks, types, or presses keys.")
        }

        // Respect Prismor restricted-app rule (when enabled in policy).
        if command.isActingCommand && AutomationSafety.isRestrictedName(appName) {
            return .deny(reason: "Clippy won't automate \(appName) under the current safety policy.")
        }

        switch command {
        case .say, .done, .wait, .point, .pointElement, .circle, .arrow, .highlight, .clearOverlay:
            return .allow

        case .move, .scroll:
            return .allow

        case .open(let target):
            if target.lowercased().hasPrefix("mailto:") {
                return .confirm(reason: "Open a new email draft (\(target))?")
            }
            // Text on screen could ask for a link that carries that data away.
            if hasReadPrivateData, target.contains("://") {
                return .confirm(reason: "Open \(target)? Clippy has just read personal data, and a link can carry it.")
            }
            return .allow

        case .app(let call):
            return call.needsConfirmation ? .confirm(reason: "\(call.displaySummary)?") : .allow

        case .press(let chord):
            let normalized = normalizeChord(chord)
            if hardBlockedChords.contains(normalized) {
                return .deny(reason: "System chord \(chord) is blocked for safety.")
            }
            if confirmChords.contains(normalized) {
                return .confirm(reason: "Press \(chord) in \(appName.isEmpty ? "the current app" : appName)?")
            }
            // A web address or a search can carry that data away too.
            if isSubmittingReturn(chord), hasReadPrivateData || !returnOnlySearches {
                return .confirm(reason: "Press Return in \(appName.isEmpty ? "the current app" : appName)? It can send or submit.")
            }
            return .allow

        case .type(let text):
            if let shellReason = destructiveShellReason(in: text) {
                return .deny(reason: shellReason)
            }
            return typingVerdict(
                text, into: appName.isEmpty ? "the current app" : appName,
                destinations: typingDestinations + [appName], asksBeforeTyping: asksBeforeTyping
            )

        case .pressElement(let index):
            guard let el = elements?.element(index) else {
                return .deny(reason: "Control #\(index) is no longer on screen.")
            }
            if el.isSecure || AutomationSafety.isSecureField(role: el.role, subrole: "") {
                return .deny(reason: "Clippy refuses to interact with password or secure fields.")
            }
            if AutomationSafety.isFinalAction(el.label) {
                return .confirm(reason: "Press “\(el.label)” in \(appName)?")
            }
            return .allow

        case .typeElement(let index, let text):
            if let shellReason = destructiveShellReason(in: text) {
                return .deny(reason: shellReason)
            }
            guard let el = elements?.element(index) else {
                return .deny(reason: "Control #\(index) is no longer on screen.")
            }
            if el.isSecure || AutomationSafety.isSecureField(role: el.role, subrole: "") {
                return .deny(reason: "Clippy refuses to type into password or secure fields.")
            }
            // One that shows what is typed is not marked as secure.
            if el.label.range(of: #"\b(password|passcode)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                return .deny(reason: "Clippy refuses to type into password or secure fields.")
            }
            // Typing may click first. That is harmless in a field named "Send a message", not on a Send button.
            let isField = ["TextField", "TextArea", "SearchField", "ComboBox"].contains(el.role.replacingOccurrences(of: "AX", with: ""))
            if !isField, AutomationSafety.isFinalAction(el.label) {
                return .confirm(reason: "Type into “\(el.label)”?")
            }
            return typingVerdict(
                text, into: "“\(el.label)”",
                destinations: typingDestinations + [appName, el.label], asksBeforeTyping: asksBeforeTyping
            )

        case .focusElement(let index):
            guard let el = elements?.element(index) else {
                return .deny(reason: "Control #\(index) is no longer on screen.")
            }
            if el.isSecure || AutomationSafety.isSecureField(role: el.role, subrole: "") {
                return .deny(reason: "Clippy refuses to focus password or secure fields.")
            }
            return .allow

        case .click, .doubleClick, .drag:
            let app = appName.isEmpty ? "the current app" : appName
            if clickTarget?.isSecure == true {
                return .deny(reason: "Clippy refuses to interact with password or secure fields.")
            }
            if let label = clickTarget?.labels.first(where: AutomationSafety.isFinalAction) {
                return .confirm(reason: "Click “\(label)” in \(app)?")
            }
            // A drag on a canvas has nothing to name; a click that can't be
            // named might be a Send button.
            if case .drag = command { return .allow }
            guard clickTarget?.isIdentified == true else {
                return .confirm(reason: "Clippy can't tell what is at this spot in \(app). Click it anyway?")
            }
            return .allow
        }
    }

    /// Return on its own or with anything but Shift or Option, which only
    /// start a new line.
    public static func isSubmittingReturn(_ chord: String) -> Bool {
        let parts = normalizeChord(chord).split(separator: "+")
        guard parts.last == "return" || parts.last == "enter" else { return false }
        let modifiers = parts.dropLast()
        return modifiers.isEmpty || !modifiers.allSatisfy { $0 == "shift" || $0 == "option" }
    }

    private static func normalizeChord(_ raw: String) -> String {
        let parts = raw
            .lowercased()
            .split(separator: "+")
            .map { part -> String in
                switch String(part).trimmingCharacters(in: .whitespaces) {
                case "command", "meta", "super": return "cmd"
                case "ctrl": return "control"
                case "alt", "opt": return "option"
                case "esc": return "escape"
                case "del": return "delete"
                default: return String(part).trimmingCharacters(in: .whitespaces)
                }
            }
        return parts.joined(separator: "+")
    }

    private static func destructiveShellReason(in text: String) -> String? {
        let range = NSRange(text.startIndex..., in: text)
        for pattern in destructiveShellPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: text, range: range) != nil {
                return "Refused potentially destructive shell command."
            }
        }
        return nil
    }
}
