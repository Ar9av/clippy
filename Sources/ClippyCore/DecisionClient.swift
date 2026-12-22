import Foundation

/// OpenAI's Decisions API: typed yes/no judgments, faster than a full reply.
/// Any failure is nil, and nil always means "carry on as if never asked".
public enum DecisionClient {
    public struct Question: Sendable {
        public let name: String
        public let instructions: String

        public static let requestIsComplete = Question(
            name: "complete",
            instructions: "This is a live transcript and the speaker may still be talking. Does it already contain a complete, actionable request (what to do and on what), so that an assistant could start now without the rest?"
        )
        public static let isAddressedToAssistant = Question(
            name: "addressed",
            instructions: "Is this transcript a request or instruction to a computer assistant, as opposed to background talk, a phone call, or someone talking to another person?"
        )
    }

    static func body(text: String, questions: [Question]) -> [String: Any] {
        [
            "model": "gpt-6-luna",
            "input": text,
            "questions": questions.map { ["type": "predicate", "name": $0.name, "instructions": $0.instructions] }
        ]
    }

    /// Probabilities by question name; nil unless every question was answered.
    static func probabilities(from data: Data, for questions: [Question]) -> [String: Double]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let answers = json["answers"] as? [[String: Any]] else { return nil }
        var result: [String: Double] = [:]
        for answer in answers where answer["type"] as? String == "predicate" {
            guard let name = answer["name"] as? String, let value = answer["probability"] as? Double,
                  (0...1).contains(value) else { return nil }
            result[name] = value
        }
        return questions.allSatisfy { result[$0.name] != nil } ? result : nil
    }

    public static func ask(_ questions: [Question], about text: String, apiKey: String) async -> [String: Double]? {
        var request = URLRequest(url: URL(string: "https://api.openai.com/v1/decisions")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 2
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: body(text: text, questions: questions))
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return probabilities(from: data, for: questions)
    }
}

public enum SpokenRequest {
    /// The same words, whatever the punctuation or a closing "please".
    public static func isSame(_ a: String, _ b: String) -> Bool {
        words(a) == words(b) && !words(a).isEmpty
    }

    private static func words(_ text: String) -> [String] {
        var words = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        while let last = words.last, ["please", "thanks"].contains(last) { words.removeLast() }
        return words
    }
}
