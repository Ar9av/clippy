import ClippyCore
@testable import ClippyMac
import CoreGraphics
import XCTest

final class FreefallEngineTests: XCTestCase {

    // MARK: - InstantCommandMatcher

    func testInstantScrollAndRepeatWindow() {
        let pointer = CGPoint(x: 500, y: 400)
        let frame = CGSize(width: 1440, height: 900)

        let first = InstantCommandMatcher.match(
            "Hey Clippy, scroll down please.",
            appName: "Safari",
            pointer: pointer,
            frameSize: frame,
            now: 100
        )
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.commands, [.scroll(x: 500, y: 400, dx: 0, dy: -360)])

        // Within 15s: "a little more" halves the previous scroll
        let half = InstantCommandMatcher.match(
            "a little more",
            appName: "Safari",
            pointer: pointer,
            frameSize: frame,
            lastScroll: first?.updatedScroll,
            now: 105
        )
        XCTAssertEqual(half?.commands, [.scroll(x: 500, y: 400, dx: 0, dy: -180)])

        // After 15s: repeat window expired -> falls through to LLM
        let expired = InstantCommandMatcher.match(
            "again",
            appName: "Safari",
            pointer: pointer,
            frameSize: frame,
            lastScroll: first?.updatedScroll,
            now: 120
        )
        XCTAssertNil(expired)
    }

    func testBrowserOnlyShortcutsRespectActiveApp() {
        let pointer = CGPoint(x: 100, y: 100)
        let frame = CGSize(width: 1280, height: 800)

        let inSafari = InstantCommandMatcher.match("reload", appName: "Safari", pointer: pointer, frameSize: frame)
        XCTAssertEqual(inSafari?.commands, [.press(chord: "cmd+r")])

        // Must NOT fire cmd+r in Xcode!
        let inXcode = InstantCommandMatcher.match("reload", appName: "Xcode", pointer: pointer, frameSize: frame)
        XCTAssertNil(inXcode)
    }

    @MainActor func testAnUnknownNameToOpenGoesToTheModel() async {
        let engine = FreefallEngine()
        let name = "open Zzqx Nowhere"
        let asked = await engine.tryInstantCommand(name, canAskModel: true, mode: .background, privateAppBundleID: nil, onSpeak: { _ in })
        XCTAssertNil(asked)
        XCTAssertTrue(engine.needsModelToOpen)
        let alone = await engine.tryInstantCommand(name, mode: .background, privateAppBundleID: nil, onSpeak: { _ in })
        XCTAssertEqual(alone, "I couldn’t find an app called “Zzqx Nowhere”.")
        XCTAssertFalse(engine.needsModelToOpen)
    }

    func testInstantOpenBareDomainAndApp() {
        let pointer = CGPoint(x: 100, y: 100)
        let frame = CGSize(width: 1280, height: 800)

        let site = InstantCommandMatcher.match("Open github.com/trending.", appName: "Finder", pointer: pointer, frameSize: frame)
        XCTAssertEqual(site?.commands, [.open(target: "https://github.com/trending")])

        let app = InstantCommandMatcher.match("open the Safari app", appName: "Finder", pointer: pointer, frameSize: frame)
        XCTAssertEqual(app?.commands, [.open(target: "Safari")])

        // Multi-step request must fall through to LLM
        let multi = InstantCommandMatcher.match("open Safari and search for swift", appName: "Finder", pointer: pointer, frameSize: frame)
        XCTAssertNil(multi)
    }

    // MARK: - LineCommandParser

    func testStreamingLineParserHandlesChunksAndTruncation() {
        let parser = LineCommandParser()
        XCTAssertEqual(parser.feed("1. press #3\n`type #4 "), [.pressElement(index: 3)])
        let cmds = parser.feed("“hello world”`\nclick(100, 200)\nsay \"Done!\"\nclick 640 ")
        XCTAssertEqual(cmds, [
            .typeElement(index: 4, text: "hello world"),
            .click(x: 100, y: 200, button: .left, count: 1),
            .say(text: "Done!")
        ])
        // Truncated tail `click 640 ` must be dropped when truncated == true
        XCTAssertEqual(parser.flush(truncated: true), [])
    }

    func testLineParserNorm1000Scaling() {
        let parser = LineCommandParser(norm1000FrameSize: CGSize(width: 1000, height: 500))
        let cmds = parser.feed("click 500 500\n")
        XCTAssertEqual(cmds, [.click(x: 500, y: 250, button: .left, count: 1)])
    }

    // MARK: - CommandSafetyGate

    func testSafetyGateModesAndGuardrails() {
        let table = IndexedElementTable(
            generation: 1,
            appName: "Mail",
            pid: 42,
            elements: [
                IndexedElement(id: 1, label: "Search", role: "SearchField", frame: CGRect(x: 10, y: 10, width: 200, height: 24), enabled: true),
                IndexedElement(id: 2, label: "Send", role: "Button", frame: CGRect(x: 300, y: 10, width: 60, height: 24), enabled: true),
                IndexedElement(id: 3, label: "Password", role: "AXSecureTextField", frame: CGRect(x: 10, y: 50, width: 200, height: 24), enabled: true, isSecure: true)
            ]
        )

        // Guide mode refuses acting commands, allows overlay/say
        if case .deny = CommandSafetyGate.evaluate(.pressElement(index: 1), mode: .guide, appName: "Mail", elements: table) {
            // expected
        } else {
            XCTFail("Guide mode must deny acting commands")
        }
        XCTAssertEqual(
            CommandSafetyGate.evaluate(.pointElement(index: 1, label: "Click here"), mode: .guide, appName: "Mail", elements: table),
            .allow
        )

        // Fast path: ordinary single-line text field allowed
        XCTAssertEqual(
            CommandSafetyGate.evaluate(.typeElement(index: 1, text: "invoice"), mode: .background, appName: "Mail", elements: table),
            .allow
        )

        // Final action ("Send") requires confirmation
        if case .confirm = CommandSafetyGate.evaluate(.pressElement(index: 2), mode: .background, appName: "Mail", elements: table) {
            // expected
        } else {
            XCTFail("Send button must require confirmation")
        }

        // Password field is unconditionally denied
        if case .deny = CommandSafetyGate.evaluate(.typeElement(index: 3, text: "secret"), mode: .background, appName: "Mail", elements: table) {
            // expected
        } else {
            XCTFail("Password field must be denied")
        }

        // Destructive shell command denied
        if case .deny = CommandSafetyGate.evaluate(.type(text: "rm -rf /"), mode: .drive, appName: "Terminal", elements: nil) {
            // expected
        } else {
            XCTFail("Destructive shell command must be denied")
        }

        // Hard-blocked lock chord denied
        if case .deny = CommandSafetyGate.evaluate(.press(chord: "control+cmd+q"), mode: .drive, appName: "Finder", elements: nil) {
            // expected
        } else {
            XCTFail("Lock screen chord must be denied")
        }
    }

    func testCoordinateClicksFollowTheSameRulesAsNamedButtons() {
        func verdict(_ command: FreefallCommand, _ target: ClickTarget?) -> String {
            switch CommandSafetyGate.evaluate(command, mode: .drive, appName: "Mail", elements: nil, clickTarget: target) {
            case .allow: "allow"
            case .confirm: "confirm"
            case .deny: "deny"
            }
        }
        let click = FreefallCommand.click(x: 5, y: 5, button: .left, count: 1)
        let send = ClickTarget(labels: ["arrow", "Send"], isIdentified: true)
        for command in [click, .doubleClick(x: 5, y: 5)] {
            XCTAssertEqual(verdict(command, send), "confirm")
            XCTAssertEqual(verdict(command, ClickTarget(labels: ["Search"], isIdentified: true)), "allow")
            XCTAssertEqual(verdict(command, ClickTarget(labels: ["Toolbar"], isIdentified: false)), "confirm")
            XCTAssertEqual(verdict(command, nil), "confirm", "an unanswered lookup must not pass")
            XCTAssertEqual(verdict(command, ClickTarget(labels: [], isIdentified: true, isSecure: true)), "deny")
        }
        let table = IndexedElementTable(generation: 1, appName: "Mail", pid: 1, elements: [
            IndexedElement(id: 1, label: "Row", role: "Row", frame: CGRect(x: 0, y: 0, width: 400, height: 40), enabled: true),
            IndexedElement(id: 2, label: "Delete", role: "Button", frame: CGRect(x: 350, y: 5, width: 30, height: 30), enabled: true)
        ])
        XCTAssertEqual(table.smallestElement(at: CGPoint(x: 360, y: 20))?.label, "Delete")
        XCTAssertEqual(table.smallestElement(at: CGPoint(x: 20, y: 20))?.label, "Row")
        XCTAssertNil(table.smallestElement(at: CGPoint(x: 20, y: 90)))

        // A drag with no movement is a click, but canvas drags have no name.
        XCTAssertEqual(verdict(.drag(x1: 5, y1: 5, x2: 5, y2: 5), send), "confirm")
        XCTAssertEqual(verdict(.drag(x1: 5, y1: 5, x2: 90, y2: 90), nil), "allow")
    }

    func testReturnAsksUnlessItOnlySearches() {
        func asks(_ chord: String, searching: Bool = false) -> Bool {
            CommandSafetyGate.evaluate(
                .press(chord: chord), mode: .drive, appName: "Slack", elements: nil, returnOnlySearches: searching
            ) != .allow
        }
        for chord in ["return", "Enter", "control+return", "cmd+shift+enter"] { XCTAssertTrue(asks(chord), chord) }
        for chord in ["shift+return", "alt+enter", "tab", "escape"] { XCTAssertFalse(asks(chord), chord) }
        XCTAssertFalse(asks("return", searching: true))
        XCTAssertTrue(asks("cmd+return", searching: true))
        // What was read could be carried away in the address.
        XCTAssertNotEqual(CommandSafetyGate.evaluate(
            .press(chord: "return"), mode: .drive, appName: "Safari", elements: nil,
            returnOnlySearches: true, hasReadPrivateData: true
        ), .allow)
    }

    func testTypingAsksOnlyForLinesInATerminalOrWhenWanted() {
        let labels = [("TextArea", "Send a message"), ("Button", "Send"), ("TextField", "Password"), ("TextArea", "Terminal 1, zsh")]
        let table = IndexedElementTable(generation: 1, appName: "App", pid: 1, elements: labels.enumerated().map { offset, item in
            IndexedElement(id: offset + 1, label: item.1, role: item.0, frame: CGRect(x: 0, y: 0, width: 90, height: 20), enabled: true)
        })
        func verdict(_ text: String, field: Int? = nil, app: String = "Slack", into: [String] = [], asks: Bool = false) -> String {
            let command = field.map { FreefallCommand.typeElement(index: $0, text: text) } ?? .type(text: text)
            switch CommandSafetyGate.evaluate(
                command, mode: .drive, appName: app, elements: table, asksBeforeTyping: asks, typingDestinations: into
            ) {
            case .allow: return "allow"
            case .confirm: return "confirm"
            case .deny: return "deny"
            }
        }
        XCTAssertEqual(verdict("a\nb"), "allow")
        XCTAssertEqual(verdict("a\nb", field: 1), "allow")
        XCTAssertEqual(verdict("a", field: 2), "confirm", "typing there may click it")
        XCTAssertEqual(verdict("a", field: 3), "deny")
        XCTAssertEqual(verdict("a\nb", field: 4), "confirm")
        for app in ["Terminal", "iTerm2", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "Ghostty"] {
            XCTAssertEqual(verdict("a\nb", app: app), "confirm", app)
            XCTAssertEqual(verdict("a\r\nb", into: [app]), "confirm", app)
            XCTAssertEqual(verdict("ls", app: app), "allow", app)
        }
        XCTAssertEqual(verdict("a", asks: true), "confirm")
        XCTAssertEqual(verdict("a", field: 1, asks: true), "confirm")
        XCTAssertEqual(verdict("a", field: 3, asks: true), "deny")
        XCTAssertEqual(verdict("a\nsudo rm x"), "deny")
    }

    func testAWriteCountsOnlyIfTheFieldChanged() {
        XCTAssertEqual(FastCommandExecutor.writeResult(before: "say hello", after: "say hello"), .ignored)
        XCTAssertEqual(FastCommandExecutor.writeResult(before: "", after: "(555) 010-0000"), .landed)
        XCTAssertEqual(FastCommandExecutor.writeResult(before: nil, after: ""), .ignored)
        XCTAssertEqual(FastCommandExecutor.writeResult(before: "a", after: nil), .unknown)
    }

    @MainActor func testScriptTextStartingWithADashStaysText() async throws {
        let tools = AppTools()
        for text in ["-e", "-e return 1", #"-ereturn "ran""#, "-l", "--"] {
            let result = try await tools.script("return item 1 of argv", [text])
            XCTAssertEqual(result, text)
        }
    }

    @MainActor func testTheSafetyMonitorTakesItsEventTapWithIt() throws {
        var monitor: GlobalSafetyMonitor? = GlobalSafetyMonitor()
        monitor?.start()
        guard let tap = monitor?.eventTap else { throw XCTSkip("Needs Input Monitoring") }
        XCTAssertTrue(CFMachPortIsValid(tap))
        monitor = nil
        XCTAssertFalse(CFMachPortIsValid(tap), "the next event would reach freed memory")
    }

    @MainActor
    func testBypassSkipsQuestionsButNotForTheAlwaysOnMic() async {
        let engine = FreefallEngine()
        /// Whether Send goes ahead when nobody approves it.
        func goesAhead() async -> Bool {
            let answer = Task { await engine.requestConfirmation(commandSummary: "Send", reason: "Send?", target: nil) }
            for _ in 0..<100 where engine.pendingConfirmation == nil { await Task.yield() }
            engine.denyConfirmation()
            return await answer.value
        }
        let byDefault = await goesAhead()
        XCTAssertFalse(byDefault)
        engine.skipsConfirmations = true
        let bypassed = await goesAhead()
        XCTAssertTrue(bypassed)
        engine.startedByAlwaysOnMic = true
        let fromMic = await goesAhead()
        XCTAssertFalse(fromMic)
    }

    // MARK: - SafetyKillSwitch & Takeover

    func testEscTwiceAndAssistivePointerTolerance() {
        let ks = SafetyKillSwitch(doubleEscapeWindow: 1.0, tolerance: .assistive)
        XCTAssertEqual(ks.recordEscape(at: 10.0), .singleEscape)
        XCTAssertEqual(ks.recordEscape(at: 10.4), .killAll)

        // Background mode lets user keep working without takeover
        XCTAssertEqual(ks.recordDirectUserInput(agentBusy: true, mode: .background), .none)
        // Drive mode interrupts immediately on key/click
        XCTAssertEqual(ks.recordDirectUserInput(agentBusy: true, mode: .drive), .userTakeover)

        // Assistive tolerance ignores tiny drift (< 48pt)
        XCTAssertEqual(ks.recordMouseMove(to: CGPoint(x: 100, y: 100), at: 20.0, agentBusy: true, mode: .drive), .none)
        XCTAssertEqual(ks.recordMouseMove(to: CGPoint(x: 105, y: 102), at: 20.1, agentBusy: true, mode: .drive), .none)
        XCTAssertEqual(ks.recordMouseMove(to: CGPoint(x: 110, y: 104), at: 20.2, agentBusy: true, mode: .drive), .none)
        // Deliberate travel >= 48pt triggers takeover
        XCTAssertEqual(ks.recordMouseMove(to: CGPoint(x: 200, y: 100), at: 20.3, agentBusy: true, mode: .drive), .userTakeover)
    }

    // MARK: - FrameGate & FrameHistory

    func testFrameGateDetectsChangesAndStalePixels() {
        let gate = FrameGate(gridWidth: 16, gridHeight: 16, lumaThreshold: 6, heartbeatInterval: 1.0)
        let width = 32
        let height = 32
        var buf = [UInt8](repeating: 40, count: width * height * 4)

        let first = buf.withUnsafeBufferPointer {
            gate.evaluateBGRA(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4, at: 1.0)
        }
        XCTAssertTrue(first.shouldEmit)
        XCTAssertFalse(first.isHeartbeat)

        // Unchanged frame before heartbeat -> suppressed
        let same = buf.withUnsafeBufferPointer {
            gate.evaluateBGRA(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4, at: 1.2)
        }
        XCTAssertFalse(same.shouldEmit)

        // Heartbeat after 1.0s -> emitted with nil changedRect
        let hb = buf.withUnsafeBufferPointer {
            gate.evaluateBGRA(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4, at: 2.1)
        }
        XCTAssertTrue(hb.shouldEmit)
        XCTAssertTrue(hb.isHeartbeat)

        // Mutate top-left pixel -> emitted with changedRect near (0,0)
        buf[0] = 250; buf[1] = 250; buf[2] = 250
        let changed = buf.withUnsafeBufferPointer {
            gate.evaluateBGRA(bytes: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4, at: 2.2)
        }
        XCTAssertTrue(changed.shouldEmit)
        XCTAssertNotNil(changed.changedRect)

        // FrameHistory stale check
        let history = FrameHistory(staleAgeSeconds: 1.5, staleRadiusPixels: 48)
        history.record(timestamp: 10.0, changedRect: CGRect(x: 95, y: 95, width: 20, height: 20))
        XCTAssertTrue(history.isStale(point: CGPoint(x: 100, y: 100), baseTimestamp: 8.0, now: 10.5))
        XCTAssertFalse(history.isStale(point: CGPoint(x: 500, y: 500), baseTimestamp: 8.0, now: 10.5))
    }

    // MARK: - New Providers & Regressions

    func testNewProvidersConfiguredCorrectly() {
        for provider in [AIProvider.gemini, .openRouter, .deepSeek] {
            XCTAssertTrue(provider.needsAPIKey)
            XCTAssertTrue(provider.supportsHTTPStreaming)
            XCTAssertFalse(provider.defaultModel.isEmpty)
            XCTAssertFalse(provider.suggestedModels.isEmpty)
        }
    }

    func testShorthandFeelingMarkerIsExtractedAndStripped() {
        let parsed = AIService.extractFeeling(from: "All set! [[CLIPPY_HAPPY]]")
        XCTAssertEqual(parsed.feeling, .happy)
        XCTAssertEqual(parsed.response, "All set!")

        // Non-feeling markers like [[CLIPPY_PLAN]] must remain untouched
        let untouched = AIService.extractFeeling(from: "[[CLIPPY_PLAN]]{}")
        XCTAssertNil(untouched.feeling)
        XCTAssertEqual(untouched.response, "[[CLIPPY_PLAN]]{}")
    }

    func testGuideSystemPromptRequiresGroundingInVisibleControls() {
        let prompt = StreamingCommandClient.systemPrompt(for: .guide, frameSize: CGSize(width: 1280, height: 800))
        XCTAssertTrue(prompt.contains("GROUNDING"))
        XCTAssertTrue(prompt.contains("NEVER invent"))
    }

    // MARK: - EnergyVAD & WakeWordFilter

    func testEnergyVADDetectsUtteranceAndHangover() {
        let vad = EnergyVAD(config: .init(startFrames: 2, hangoverFrames: 3, preRollFrames: 2))
        let quiet = [Float](repeating: 0.0005, count: 640) // ~ -66 dBFS
        let loud = [Float](repeating: 0.15, count: 640)    // ~ -16 dBFS

        // Establish room floor
        for _ in 0..<5 {
            XCTAssertEqual(vad.feed(quiet), .idle)
        }
        // Start speech
        XCTAssertEqual(vad.feed(loud), .idle)
        XCTAssertEqual(vad.feed(loud), .speechStarted)
        XCTAssertEqual(vad.feed(loud), .speechContinuing)

        // Hangover closes utterance after 3 quiet frames
        XCTAssertEqual(vad.feed(quiet), .speechContinuing)
        XCTAssertEqual(vad.feed(quiet), .speechContinuing)
        if case .utteranceComplete(let samples) = vad.feed(quiet) {
            XCTAssertGreaterThanOrEqual(samples.count, 640 * 5)
        } else {
            XCTFail("Expected utteranceComplete after hangover")
        }
    }

    func testWakeWordFilterDirectAndAddressedModes() {
        // Direct always-on mode passes commands straight through and drops tiny noise
        XCTAssertEqual(WakeWordFilter.extract("scroll down", characterName: "Rocky", requireWakeWord: false), "scroll down")
        XCTAssertNil(WakeWordFilter.extract("um", characterName: "Rocky", requireWakeWord: false))

        // Wake-word mode requires character name or Clippy
        XCTAssertNil(WakeWordFilter.extract("scroll down", characterName: "Rocky", requireWakeWord: true))
        XCTAssertEqual(
            WakeWordFilter.extract("Hey Rocky, close other tabs", characterName: "Rocky", requireWakeWord: true),
            "close other tabs"
        )
        XCTAssertEqual(
            WakeWordFilter.extract("Hey Clippy open Safari", characterName: "Rocky", requireWakeWord: true),
            "open Safari"
        )
    }

    // MARK: - ActionLogger

    func testActionLoggerWritesReadableJSONL() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clippy-actionlogger-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = ActionLogger(logsDirectory: dir)
        logger.logSync(
            kind: "instant_command",
            mode: .background,
            appName: "Safari",
            summary: "Scroll down",
            status: "ok",
            durationMs: 12,
            detail: "Scrolled down."
        )

        let url = logger.currentLogURL()
        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.split(separator: "\n")
        XCTAssertEqual(lines.count, 1)

        let decoded = try JSONDecoder().decode(ActionLogger.Entry.self, from: Data(lines[0].utf8))
        XCTAssertEqual(decoded.kind, "instant_command")
        XCTAssertEqual(decoded.mode, "background")
        XCTAssertEqual(decoded.appName, "Safari")
        XCTAssertEqual(decoded.summary, "Scroll down")
        XCTAssertEqual(decoded.durationMs, 12)
    }
}
