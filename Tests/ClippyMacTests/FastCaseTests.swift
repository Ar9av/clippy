import XCTest
@testable import ClippyCore

final class FastCaseTests: XCTestCase {
    func testDecisionAnswersAreAllOrNothing() {
        let asked: [DecisionClient.Question] = [.requestIsComplete, .isAddressedToAssistant]
        func parse(_ answers: String) -> [String: Double]? {
            DecisionClient.probabilities(from: Data("{\"answers\":[\(answers)]}".utf8), for: asked)
        }
        let complete = #"{"type":"predicate","name":"complete","probability":0.9}"#
        XCTAssertEqual(parse(complete + #",{"type":"predicate","name":"addressed","probability":1}"#), ["complete": 0.9, "addressed": 1])
        XCTAssertNil(parse(complete + #",{"type":"refusal","name":"addressed"}"#))
        XCTAssertNil(parse(complete + #",{"type":"predicate","name":"addressed","probability":7}"#))
        XCTAssertNil(parse(complete))
        XCTAssertNil(DecisionClient.probabilities(from: Data("oops".utf8), for: asked))
    }

    func testOnlyTheSameRequestUsesTheEarlyReply() {
        XCTAssertTrue(SpokenRequest.isSame("Turn on dark mode", "turn on dark mode, please."))
        XCTAssertFalse(SpokenRequest.isSame("Delete the draft", "Delete the draft from Sam"))
        XCTAssertFalse(SpokenRequest.isSame("Open the file", "Don't open the file"))
        XCTAssertFalse(SpokenRequest.isSame("...", "please"))
    }

    func testRepeatsStopOnlyWhenNothingChanged() {
        /// Whether a third identical round is stopped, given the screen before each.
        func stops(_ screens: [Int], pictures: [Int] = [1, 2, 3], onControl: Bool = true, _ third: [String] = ["click A", "type B"]) -> Bool {
            var guarded = RepeatGuard()
            for i in 0..<2 {
                guarded.beginTurn(controls: screens[i], picture: pictures[i])
                XCTAssertFalse(guarded.completesThirdRepeat("click A", onControl: onControl))
                XCTAssertFalse(guarded.completesThirdRepeat("type B", onControl: onControl))
            }
            guarded.beginTurn(controls: screens[2], picture: pictures[2])
            return third.map { guarded.completesThirdRepeat($0, onControl: onControl) }.contains(true)
        }
        XCTAssertTrue(stops([1, 1, 1]))
        XCTAssertTrue(stops([1, 2, 2]))
        XCTAssertFalse(stops([1, 2, 3]), "pressing Next through pages is progress")
        XCTAssertFalse(stops([1, 1, 1], onControl: false), "scrolling a page whose controls stay put is progress")
        XCTAssertTrue(stops([1, 1, 1], pictures: [1, 1, 1], onControl: false))
        XCTAssertFalse(stops([1, 1, 1], ["click A", "type C"]))
    }

    func testNotesReachOnlyTheirOwnApp() {
        var notes = AppNote.adding(" Sign off with\nBest, Sam ", bundleID: "mail", appName: "Mail", to: [])
        XCTAssertEqual(notes.first?.text, "Sign off with Best, Sam")
        XCTAssertEqual(AppNote.adding("Sign off with Best, Sam", bundleID: "mail", appName: "Mail", to: notes), notes)
        XCTAssertTrue(AppNote.promptBlock(notes, bundleID: "mail").contains("Best, Sam"))
        XCTAssertEqual(AppNote.promptBlock(notes, bundleID: "slack"), "")
        XCTAssertEqual(AppNote.promptBlock(notes, bundleID: nil), "")
        for i in 0..<9 { notes = AppNote.adding("note \(i)", bundleID: "mail", appName: "Mail", to: notes) }
        XCTAssertEqual(notes.count, AppNote.maxPerApp)
    }
}
