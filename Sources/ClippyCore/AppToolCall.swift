import Foundation

/// Something Clippy does through macOS itself instead of the screen:
/// `calendar "2026-12-22" "2026-12-23"`, `add_reminder "Call Sam"`.
public struct AppToolCall: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case calendar
        case addEvent = "add_event"
        case reminders
        case addReminder = "add_reminder"
        case contact
        case findNote = "find_note"
        case addNote = "add_note"
        case draftMail = "draft_mail"
        case music
        case shortcut
    }

    public let kind: Kind
    public let arguments: [String]

    /// Nil when something required is missing or is not a date.
    public init?(kind: Kind, arguments: [String]) {
        func has(_ index: Int) -> Bool {
            index < arguments.count && !arguments[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        func date(_ index: Int) -> Date? { has(index) ? Self.date(arguments[index]) : nil }
        switch kind {
        case .calendar:
            guard let from = date(0), let to = date(1), from < to else { return nil }
        case .addEvent:
            guard has(0), let start = date(1), let end = date(2), start < end else { return nil }
        case .reminders:
            break
        case .addReminder:
            guard has(0), !has(1) || date(1) != nil else { return nil }
        case .contact, .findNote, .addNote, .shortcut:
            guard has(0) else { return nil }
        case .draftMail:
            guard has(0) || has(1) || has(2) else { return nil }
        case .music:
            guard has(0), ["play", "pause", "next", "previous"].contains(arguments[0].lowercased()) else { return nil }
        }
        self.kind = kind
        self.arguments = arguments
    }

    public subscript(index: Int) -> String { index < arguments.count ? arguments[index] : "" }

    /// Reads bring something back for the model to use; the rest change something.
    public var isRead: Bool {
        switch kind {
        case .calendar, .reminders, .contact, .findNote: true
        case .addEvent, .addReminder, .addNote, .draftMail, .music, .shortcut: false
        }
    }

    /// Asked before anything is created or run. Music is as harmless as a scroll.
    public var needsConfirmation: Bool { !isRead && kind != .music }

    public var displaySummary: String {
        switch kind {
        case .calendar: "Check the calendar"
        case .addEvent: "Add “\(self[0].prefix(60))” to the calendar"
        case .reminders: "Check reminders"
        case .addReminder: "Add the reminder “\(self[0].prefix(60))”"
        case .contact: "Look up “\(self[0].prefix(40))” in Contacts"
        case .findNote: "Search Notes for “\(self[0].prefix(40))”"
        case .addNote: "Add the note “\(self[0].prefix(60))”"
        case .draftMail: "Draft an email\(self[0].isEmpty ? "" : " to \(self[0].prefix(60))")"
        case .music: "Music: \(self[0].lowercased())"
        case .shortcut: "Run the shortcut “\(self[0].prefix(60))”"
        }
    }

    /// "2026-12-22T15:00", "2026-12-22 15:00" or "2026-12-22", in the Mac's own time zone.
    public static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.isLenient = false
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for format in ["yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }

    /// Whether a request is about something these tools do, so it should go
    /// to the engine that has them and not to plain chat.
    public static func isWanted(for request: String) -> Bool {
        request.range(
            of: #"\b(my (calendar|schedule|reminders|contacts|notes)|on (the|my) calendar|(to|from|in) (the|my) (calendar|reminders|contacts|notes)|remind me (to|about|at|in|on)|(add|create|make|set) (a|an|another) (reminder|(calendar )?event|note)|schedule (a|an) (meeting|call|event)|draft (a|an) (new )?(email|mail)|(play|pause|resume|stop) (the |my )?music|(next|previous) (song|track)|run (the |my )?.{1,60} shortcut)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }
}
