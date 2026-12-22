import AppKit
import ClippyCore
@preconcurrency import Contacts
@preconcurrency import EventKit
import Foundation

struct AppToolError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Runs `AppToolCall`s through macOS itself. macOS asks the user before
/// Clippy may see each kind of data.
@MainActor
final class AppTools {
    private let store = EKEventStore()

    func run(_ call: AppToolCall) async throws -> String {
        switch call.kind {
        case .calendar:
            try await allowCalendar()
            let events = events(from: AppToolCall.date(call[0])!, to: AppToolCall.date(call[1])!)
            return Self.list(events.map(Self.line), empty: "No events then.")

        case .addEvent:
            try await allowCalendar()
            guard let calendar = store.defaultCalendarForNewEvents else { throw AppToolError("There is no calendar to add to.") }
            let event = EKEvent(eventStore: store)
            event.calendar = calendar
            event.title = call[0]
            event.startDate = AppToolCall.date(call[1])
            event.endDate = AppToolCall.date(call[2])
            event.location = call[3].isEmpty ? nil : call[3]
            try store.save(event, span: .thisEvent)
            return "Added “\(call[0])” to \(calendar.title)."

        case .reminders:
            try await allowReminders()
            let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
            let lines: [String] = await withCheckedContinuation { continuation in
                store.fetchReminders(matching: predicate) { found in
                    continuation.resume(returning: (found ?? []).map { reminder in
                        let due = reminder.dueDateComponents.flatMap(Calendar.current.date)
                        return (reminder.title ?? "Untitled") + (due.map { ", due " + Self.time($0) } ?? "")
                    })
                }
            }
            return Self.list(lines, empty: "No open reminders.")

        case .addReminder:
            try await allowReminders()
            guard let list = store.defaultCalendarForNewReminders() else { throw AppToolError("There is no reminders list to add to.") }
            let reminder = EKReminder(eventStore: store)
            reminder.title = call[0]
            reminder.calendar = list
            if let due = AppToolCall.date(call[1]) {
                reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
                reminder.addAlarm(EKAlarm(absoluteDate: due))
            }
            try store.save(reminder, commit: true)
            return "Added “\(call[0])” to \(list.title)."

        case .contact:
            let contacts = CNContactStore()
            guard (try? await contacts.requestAccess(for: .contacts)) == true else { throw Self.notAllowed("Contacts") }
            let keys = [
                CNContactFormatter.descriptorForRequiredKeys(for: .fullName),
                CNContactPhoneNumbersKey as NSString, CNContactEmailAddressesKey as NSString
            ] as [CNKeyDescriptor]
            let found = try contacts.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: call[0]), keysToFetch: keys)
            return Self.list(found.map { person in
                let ways = person.phoneNumbers.map(\.value.stringValue) + person.emailAddresses.map { $0.value as String }
                return "\(CNContactFormatter.string(from: person, style: .fullName) ?? "Unnamed"): \(ways.joined(separator: ", "))"
            }, empty: "No contact named “\(call[0])”.")

        case .findNote:
            let found = try await script("""
                set found to ""
                set total to 0
                tell application "Notes"
                    repeat with candidate in (notes whose name contains (item 1 of argv) or plaintext contains (item 1 of argv))
                        set body to plaintext of candidate
                        if length of body > 400 then set body to text 1 thru 400 of body
                        set found to found & "- " & body & linefeed
                        set total to total + 1
                        if total is 5 then exit repeat
                    end repeat
                end tell
                return found
                """, [call[0]])
            return found.isEmpty ? "No note mentions “\(call[0])”." : found

        case .addNote:
            func html(_ text: String) -> String {
                text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                    .replacingOccurrences(of: "\n", with: "<br>")
            }
            _ = try await script("""
                tell application "Notes" to make new note with properties {body:(item 1 of argv)}
                """, ["<h1>\(html(call[0]))</h1>\(html(call[1]))"])
            return "Added the note “\(call[0])”."

        case .draftMail:
            var mail = URLComponents()
            mail.scheme = "mailto"
            mail.path = call[0]
            mail.queryItems = [URLQueryItem(name: "subject", value: call[1]), URLQueryItem(name: "body", value: call[2])]
            guard let url = mail.url, NSWorkspace.shared.open(url) else { throw AppToolError("Couldn't open a mail draft.") }
            return "Opened a draft. It has not been sent."

        case .music:
            let action = ["play": "play", "pause": "pause", "next": "next track", "previous": "previous track"][call[0].lowercased()] ?? "pause"
            _ = try await script("tell application \"Music\" to \(action)", [])
            return "Music: \(call[0].lowercased())."

        case .shortcut:
            let output = try await process("/usr/bin/shortcuts", ["run", "--", call[0]])
            return "Ran “\(call[0])”." + (output.isEmpty ? "" : " It returned: \(output)")
        }
    }

    /// What to show with a question: for an event, when it is and what else is on then.
    func question(for call: AppToolCall) async -> String {
        switch call.kind {
        case .addEvent:
            guard let start = AppToolCall.date(call[1]), let end = AppToolCall.date(call[2]) else { break }
            let when = "“\(call[0])”, \(Self.time(start)) to \(Self.time(end))"
            guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return "Add \(when)?" }
            let clashes = events(from: start, to: end).filter { !$0.isAllDay }.prefix(3).compactMap(\.title)
            return "Add \(when)?" + (clashes.isEmpty ? " Nothing else is on then." : " It overlaps \(clashes.joined(separator: ", ")).")
        case .addReminder:
            return "Add the reminder “\(call[0])”" + (AppToolCall.date(call[1]).map { ", due \(Self.time($0))" } ?? "") + "?"
        case .addNote:
            return "Add the note “\(call[0])”: \(call[1].prefix(200))"
        case .draftMail:
            return "Open a draft to \(call[0].isEmpty ? "nobody yet" : call[0]): \(call[1])"
        default:
            break
        }
        return "\(call.displaySummary)?"
    }

    // MARK: - Calendar

    private func allowCalendar() async throws {
        guard (try? await store.requestFullAccessToEvents()) == true else { throw Self.notAllowed("Calendars") }
    }

    private func allowReminders() async throws {
        guard (try? await store.requestFullAccessToReminders()) == true else { throw Self.notAllowed("Reminders") }
    }

    private static func notAllowed(_ name: String) -> AppToolError {
        AppToolError("Clippy isn't allowed to use \(name). Turn it on in System Settings → Privacy & Security → \(name).")
    }

    private func events(from start: Date, to end: Date) -> [EKEvent] {
        store.events(matching: store.predicateForEvents(withStart: start, end: end, calendars: nil))
            .sorted { $0.startDate < $1.startDate }
    }

    private static func line(_ event: EKEvent) -> String {
        let when = event.isAllDay ? "\(event.startDate.formatted(date: .abbreviated, time: .omitted)), all day" : "\(time(event.startDate)) to \(time(event.endDate))"
        return "\(event.title ?? "Untitled"): \(when)" + ((event.location ?? "").isEmpty ? "" : ", at \(event.location!)")
    }

    nonisolated private static func time(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
    }

    private static func list(_ lines: [String], empty: String) -> String {
        guard !lines.isEmpty else { return empty }
        let shown = lines.prefix(50).joined(separator: "\n")
        return lines.count > 50 ? shown + "\n(\(lines.count - 50) more not shown)" : shown
    }

    // MARK: - Scripts

    /// `arguments` reach the script as data, so nothing in them can run. The
    /// `--` stops one that starts with a dash being read as an option.
    func script(_ body: String, _ arguments: [String]) async throws -> String {
        try await process("/usr/bin/osascript", ["-e", "on run argv\n\(body)\nend run", "--"] + arguments)
    }

    private func process(_ path: String, _ arguments: [String]) async throws -> String {
        let process = Process()
        let output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        // Long enough for the user to answer macOS's permission question.
        let limit = Task {
            try await Task.sleep(for: .seconds(60))
            process.terminate()
        }
        defer { limit.cancel() }
        let (text, problem) = await withTaskCancellationHandler {
            async let text = Self.read(output)
            async let problem = Self.read(errors)
            return await (text, problem)
        } onCancel: {
            process.terminate()
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        guard process.terminationStatus == 0 else {
            throw AppToolError(problem.contains("-1743")
                ? "Clippy isn't allowed to control that app. Turn it on in System Settings → Privacy & Security → Automation."
                : "That didn't work: \(problem.isEmpty ? "it took too long." : String(problem.prefix(200)))")
        }
        return String(text.prefix(4000))
    }

    nonisolated private static func read(_ pipe: Pipe) async -> String {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
