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

    func testAPressThatDidNothingIsNoticed() {
        var guarded = RepeatGuard()
        guarded.beginTurn(controls: 1, picture: 1)
        XCTAssertFalse(guarded.changedNothing, "nothing was tried yet")
        _ = guarded.completesThirdRepeat("click A", onControl: true)
        guarded.beginTurn(controls: 1, picture: 1)
        XCTAssertTrue(guarded.changedNothing)
        _ = guarded.completesThirdRepeat("click A", onControl: true)
        guarded.beginTurn(controls: 1, picture: 2)
        XCTAssertFalse(guarded.changedNothing)
    }

    func testAnAppToolIsNeverSaidToHaveDoneNothing() {
        var guarded = RepeatGuard()
        for usesTool in [true, false] {
            guarded.beginTurn(controls: 1, picture: 1)
            _ = guarded.completesThirdRepeat("\(usesTool)", onControl: false)
            if usesTool { guarded.noteAppTool() }
            var next = guarded
            next.beginTurn(controls: 1, picture: 1)
            XCTAssertEqual(next.changedNothing, !usesTool)
        }
    }

    func testThreeSkippedClicksRunningStop() {
        /// Whether each turn stops, given which turns skipped a click.
        func stops(_ skipped: [Bool]) -> [Bool] {
            var guarded = RepeatGuard()
            return skipped.enumerated().map { turn, skips in
                guarded.beginTurn(controls: turn, picture: turn)
                return skips && guarded.skippedClickThreeTurnsRunning()
            }
        }
        XCTAssertEqual(stops([true, true, true]), [false, false, true])
        XCTAssertEqual(stops([true, true, false, true, true, true]), [false, false, false, false, false, true])
    }

    func testRepeatsOfTwoTurnsAreNoticed() {
        var guarded = RepeatGuard()
        for turn in 0..<5 {
            guarded.beginTurn(controls: turn % 2, picture: 0)
            XCTAssertEqual(guarded.isStuck, turn == 4)
            XCTAssertEqual(guarded.completesThirdRepeat("click \(turn % 2)", onControl: true), turn == 4)
        }
    }

    func testTheScreenSettlesOnceItHasChangedAndHeldStill() {
        XCTAssertFalse(ScreenSettle.isSettled(since: 10, lastChange: 9, now: 10.2))
        XCTAssertTrue(ScreenSettle.isSettled(since: 10, lastChange: 9, now: 10.4), "nothing happened")
        XCTAssertFalse(ScreenSettle.isSettled(since: 10, lastChange: 10.35, now: 10.4), "still moving")
        XCTAssertTrue(ScreenSettle.isSettled(since: 10, lastChange: 10.2, now: 10.4))
    }

    func testAppToolLinesAreCheckedAsTheyAreRead() {
        func tool(_ line: String) -> AppToolCall? {
            guard case .app(let call)? = LineCommandParser().parseLine(line) else { return nil }
            return call
        }
        let event = tool(#"add_event "Lunch" "2026-12-22T12:00" "2026-12-22T13:00" "Cafe""#)
        XCTAssertEqual(event?.kind, .addEvent)
        XCTAssertEqual(event?.needsConfirmation, true)
        XCTAssertNil(tool(#"add_event "Lunch" "2026-12-22T13:00" "2026-12-22T12:00""#), "ends before it starts")
        XCTAssertNil(tool(#"calendar "today" "tomorrow""#))
        XCTAssertEqual(tool(#"calendar "2026-12-22" "2026-12-23""#)?.needsConfirmation, false)
        XCTAssertNil(tool("music louder"))
        XCTAssertFalse(FreefallCommand.app(event!).logSummary.contains("Lunch"))
        XCTAssertTrue(AppToolCall.isWanted(for: "Remind me to call Sam"))
        XCTAssertFalse(AppToolCall.isWanted(for: "What does this note mean?"))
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

    func testOnlyAPlainSearchBoxCountsAsOne() {
        for name in ["Search", "search youtube", "Search…"] { XCTAssertTrue(AutomationSafety.isSearchBox(named: name), name) }
        for name in ["", "Research", "Message", "Search people and send invite", "Email search", "Search submit order", "Search & Replace", "Search to add"] {
            XCTAssertFalse(AutomationSafety.isSearchBox(named: name), name)
        }
    }

    func testListedPositionsMatchTheScreenshot() {
        let element = IndexedElement(id: 1, label: "Rattle", role: "Link", frame: CGRect(x: 1512, y: 100, width: 756, height: 100), enabled: true)
        let table = IndexedElementTable(generation: 1, appName: "Chrome", pid: 1, elements: [element])
        let block = table.promptBlock(frameSize: CGSize(width: 756, height: 491), displayFrame: CGRect(x: 1512, y: 0, width: 1512, height: 982))
        XCTAssertTrue(block.contains("(189,75)"), block)
    }

    func testScreenshotsArePrivateAndExpire() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let logger = ActionLogger(logsDirectory: dir)
        let old = logger.screenshotsDirectory.appendingPathComponent(logger.saveScreenshot(Data([1])))
        logger.flush()
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: old.path)[.posixPermissions] as? Int, 0o600)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90_000)], ofItemAtPath: old.path)
        let new = logger.saveScreenshot(Data([2]))
        logger.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: logger.screenshotsDirectory.path), [new])
        logger.removeAllScreenshots()
        logger.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: logger.screenshotsDirectory.path))
    }

    func testTestsStayOutOfTheRealLog() {
        XCTAssertFalse(ActionLogger.shared.logsDirectory.path.contains("Application Support"))
    }
}
