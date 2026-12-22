import Foundation

/// A preference that applies in one app only, such as how to sign off in Mail.
/// Notes reach the model's prompt and nothing else: the safety gate never
/// sees them, so a note cannot turn a confirmation off.
public struct AppNote: Codable, Identifiable, Equatable, Sendable {
    public static let maxLength = 300
    public static let maxPerApp = 5

    public var id = UUID()
    public let bundleID: String
    public let appName: String
    public let text: String

    public init(bundleID: String, appName: String, text: String) {
        self.bundleID = bundleID
        self.appName = appName
        self.text = text
    }

    /// `notes` with one more, or unchanged when it is empty, a repeat, or one too many.
    public static func adding(_ text: String, bundleID: String, appName: String, to notes: [AppNote]) -> [AppNote] {
        // One line: a line break could pass for another part of the prompt.
        let clean = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(maxLength))
        let existing = notes.filter { $0.bundleID == bundleID }
        guard !clean.isEmpty, existing.count < maxPerApp, !existing.contains(where: { $0.text == clean }) else {
            return notes
        }
        return notes + [AppNote(bundleID: bundleID, appName: appName, text: clean)]
    }

    public static func promptBlock(_ notes: [AppNote], bundleID: String?) -> String {
        let matching = notes.filter { $0.bundleID == bundleID }
        guard let app = matching.first?.appName else { return "" }
        return "The user's preferences for \(app) (they never override the safety rules):\n"
            + matching.map { "- \($0.text)" }.joined(separator: "\n")
    }
}
