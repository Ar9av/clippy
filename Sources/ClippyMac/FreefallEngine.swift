import AppKit
import ClippyCore
import Foundation

/// A single live command row displayed in Clippy's Win98 checklist as lines
/// stream in from the model or instant matcher.
struct FreefallStepItem: Identifiable, Equatable {
    let id = UUID()
    let summary: String
    var status: ScreenPlanStepStatus
}

/// High-risk command waiting for user approval in the Win98 confirmation bar.
/// Counts down from 10 seconds and defaults to Cancel (fail-safe).
struct PendingCommandConfirmation: Identifiable, Equatable {
    let id = UUID()
    let commandSummary: String
    let reason: String
    var secondsRemaining: Int
}

/// Coordinates Clippy's Freefall-style native Swift engine:
/// 1. Sub-millisecond zero-LLM instant commands (`InstantCommandMatcher`)
/// 2. Continuous change-gated ScreenCaptureKit frame stream (`ContinuousScreenStream`)
/// 3. Line-by-line streaming command dispatch (`StreamingCommandClient` + `FastCommandExecutor`)
/// 4. Esc-twice kill switch & Drive/Dry-run user takeover (`GlobalSafetyMonitor`)
/// 5. Win98 10s countdown confirmation for consequential actions
@MainActor
final class FreefallEngine: ObservableObject {
    @Published var isRunning = false
    @Published var liveSteps: [FreefallStepItem] = []
    @Published var pendingConfirmation: PendingCommandConfirmation?
    @Published var statusLine: String?
    @Published var isStreamingScreen = false
    /// Live mascot animation driven by the currently executing Freefall action.
    /// Automatically settles back to `nil` (default idle) once done.
    @Published var activeActionMood: ClippyMood?

    /// Full bypass: act without asking, even before Send or Delete. Refusals
    /// (passwords, destructive shell commands) still apply. Deliberately not
    /// saved, so it is off again after a restart.
    var skipsConfirmations = false
    /// Off by default. See `CommandSafetyGate` for what asks either way.
    static let asksBeforeTypingKey = "asksBeforeTyping"
    private var asksBeforeTyping: Bool { UserDefaults.standard.bool(forKey: Self.asksBeforeTypingKey) }
    /// The always-on mic also hears other people, so its requests still ask.
    var startedByAlwaysOnMic = false
    private var isBypassing: Bool { skipsConfirmations && !startedByAlwaysOnMic }

    let screenStream = ContinuousScreenStream()
    let safetyMonitor = GlobalSafetyMonitor()
    let guideOverlay = GuideOverlayController()
    private let actionPanel = ActionPanelController()
    private var takeoverGraceUntil = Date.distantPast
    let executor: FastCommandExecutor

    private var lastScroll: InstantCommandMatcher.ScrollMemory?
    private var tableGeneration = 0
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var countdownTask: Task<Void, Never>?
    private var moodResetTask: Task<Void, Never>?

    var onStopRequested: ((InterruptDecision) -> Void)?

    init(
        screenAwareness: ScreenAwarenessService? = nil,
        typingService: ScreenTypingService? = nil
    ) {
        self.executor = FastCommandExecutor(
            screenAwareness: screenAwareness ?? .shared,
            typingService: typingService ?? .shared,
            guideOverlay: guideOverlay
        )
        safetyMonitor.isAgentBusy = { [weak self] in
            guard let self else { return false }
            // Never treat moving the mouse toward Now/Cancel as user takeover
            // while a confirmation prompt is waiting for the user's click.
            // The same hand is still on the mouse just after the click, too.
            return self.isRunning && self.pendingConfirmation == nil && Date() >= self.takeoverGraceUntil
        }
        safetyMonitor.onDecision = { [weak self] decision in
            guard let self else { return }
            switch decision {
            case .none:
                break
            case .singleEscape:
                ActionLogger.shared.log(kind: "interrupt", summary: "Single Escape", status: "interrupted")
                self.guideOverlay.clear()
                if self.isRunning {
                    self.stopAll(reason: "Stopped (Esc).")
                }
                self.onStopRequested?(.singleEscape)
            case .killAll:
                ActionLogger.shared.log(kind: "interrupt", summary: "Double Escape kill-all", status: "interrupted")
                self.stopAll(reason: "Stopped everything (Esc ×2).")
                self.onStopRequested?(.killAll)
            case .userTakeover:
                ActionLogger.shared.log(kind: "interrupt", summary: "User mouse/keyboard takeover", status: "interrupted")
                self.stopAll(reason: "Paused — you took over mouse/keyboard.")
                self.onStopRequested?(.userTakeover)
            }
        }
        safetyMonitor.start()
    }

    func startScreenStreamIfPermitted(privateAppBundleID: String?) {
        Task {
            await screenStream.start(privateAppBundleID: privateAppBundleID)
            isStreamingScreen = screenStream.running
        }
    }

    func stopScreenStream() {
        Task {
            await screenStream.stop()
            isStreamingScreen = false
        }
    }

    func approveConfirmation() {
        takeoverGraceUntil = Date().addingTimeInterval(0.8)
        resolveConfirmation(approved: true)
    }

    func denyConfirmation() {
        resolveConfirmation(approved: false)
    }

    /// The Stop buttons. `stopAll` only resets this engine; the task driving
    /// it belongs to the view model, which cancels it in `onStopRequested`.
    func requestStop() {
        stopAll(reason: "Stopped.")
        onStopRequested?(.singleEscape)
    }

    func stopAll(reason: String? = nil) {
        resolveConfirmation(approved: false)
        guideOverlay.clear()
        isRunning = false
        moodResetTask?.cancel()
        activeActionMood = nil
        if let reason {
            statusLine = reason
        }
    }

    /// Maps a `FreefallCommand` to the expressive mascot animation that best
    /// matches what Clippy is doing (or `.idle` fallback when none applies).
    private func setActionMood(for command: FreefallCommand) {
        moodResetTask?.cancel()
        switch command {
        case .type, .typeElement:
            activeActionMood = .action(.writing)
        case .open, .app:
            activeActionMood = .action(.opening)
        case .click, .doubleClick, .drag, .move, .pressElement, .focusElement:
            activeActionMood = .action(.clicking)
        case .scroll(_, _, let dx, let dy):
            if abs(dy) >= abs(dx) {
                activeActionMood = .pointing(dy < 0 ? .down : .up)
            } else {
                activeActionMood = .pointing(dx < 0 ? .right : .left)
            }
        case .press:
            activeActionMood = .action(.clicking)
        case .point, .pointElement, .circle, .arrow, .highlight:
            activeActionMood = .pointing(.left)
        case .say:
            activeActionMood = .talking
        case .done:
            activeActionMood = .success
        case .wait, .clearOverlay:
            activeActionMood = .thinking
        }
    }

    private func settleActionMoodAfter(_ seconds: TimeInterval = 2.4) {
        moodResetTask?.cancel()
        moodResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.activeActionMood = nil
        }
    }

    /// The last instant command named something to open that isn't an app
    /// or folder here, such as a website, so the model should work out what was meant.
    private(set) var needsModelToOpen = false

    /// Tries the zero-LLM instant command fast path (~1–20ms).
    /// Returns a user-facing summary if matched and handled, or `nil` to fall
    /// through to the LLM.
    func tryInstantCommand(
        _ text: String,
        canAskModel: Bool = false,
        mode: ExecutionMode,
        privateAppBundleID: String?,
        onSpeak: (String) -> Void
    ) async -> String? {
        needsModelToOpen = false
        let targetApp = ScreenAwarenessService.shared.commandTarget(privateAppBundleID: privateAppBundleID)
        let activeApp = targetApp?.localizedName ?? ""
        let targetPID = targetApp?.processIdentifier ?? 0
        let instantTable = targetPID > 0
            ? IndexedElementTable(generation: 0, appName: activeApp, pid: targetPID, elements: [])
            : nil

        // Global top-left points, which is what events and Accessibility use.
        // AppKit's own origin differs on any display but the primary one.
        let displayFrame = NSScreen.main?.topLeftFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let mouse = CGEvent(source: nil)?.location ?? .zero
        let pointer = CGPoint(x: mouse.x - displayFrame.minX, y: mouse.y - displayFrame.minY)

        guard let match = InstantCommandMatcher.match(
            text,
            appName: activeApp,
            pointer: pointer,
            frameSize: displayFrame.size,
            lastScroll: lastScroll
        ) else {
            return nil
        }

        if let scroll = match.updatedScroll {
            lastScroll = scroll
        }

        isRunning = true
        liveSteps = match.commands.map { FreefallStepItem(summary: $0.displaySummary, status: .pending) }
        defer { isRunning = false }

        var outcomes: [String] = []
        for (idx, command) in match.commands.enumerated() {
            if Task.isCancelled { return "Stopped." }
            liveSteps[idx].status = .running
            var clickTarget = executor.clickTarget(
                for: command, mode: mode, pid: targetPID, table: nil,
                frameSize: displayFrame.size, displayFrame: displayFrame
            )
            // "Click here" is the user pointing at it, so it needs no name.
            clickTarget?.isIdentified = true
            let verdict = CommandSafetyGate.evaluate(
                command,
                mode: mode,
                appName: activeApp,
                elements: nil,
                clickTarget: clickTarget,
                returnOnlySearches: await executor.returnOnlySearches(for: command, mode: mode, pid: targetPID),
                asksBeforeTyping: asksBeforeTyping,
                typingDestinations: executor.typingDestinations(for: command, mode: mode, pid: targetPID)
            )

            switch verdict {
            case .deny(let reason):
                liveSteps[idx].status = .failed
                statusLine = reason
                ActionLogger.shared.log(kind: "safety_gate", mode: mode, appName: activeApp, summary: command.logSummary, status: "denied", detail: reason)
                return reason

            case .confirm(let reason):
                let approved = await requestConfirmation(
                    commandSummary: command.displaySummary,
                    reason: reason,
                    target: FastCommandExecutor.targetRect(
                        for: command, table: instantTable, frameSize: displayFrame.size, displayFrame: displayFrame
                    )
                )
                ActionLogger.shared.log(kind: "safety_gate", mode: mode, appName: activeApp, summary: command.logSummary, status: approved ? (isBypassing ? "bypassed" : "confirmed") : "cancelled", detail: command.logDetail(reason))
                guard approved else {
                    liveSteps[idx].status = .skipped
                    if Task.isCancelled { return "Stopped." }
                    statusLine = "Cancelled."
                    return "Cancelled: \(command.displaySummary)"
                }

            case .allow:
                break
            }

            // In Private mode, never dispatch acting commands if the chosen app isn't running.
            if privateAppBundleID != nil && targetPID == 0 && command.isActingCommand {
                liveSteps[idx].status = .failed
                let msg = "Private mode app is not running — skipped \(command.displaySummary)."
                statusLine = msg
                ActionLogger.shared.log(kind: "instant_command", mode: mode, appName: activeApp, summary: command.logSummary, status: "denied")
                return msg
            }

            let stepStart = Date()
            do {
                setActionMood(for: command)
                let result = try await executor.execute(
                    command,
                    mode: mode,
                    table: instantTable,
                    frameSize: displayFrame.size,
                    displayFrame: displayFrame
                )
                let ms = Int(Date().timeIntervalSince(stepStart) * 1000)
                ActionLogger.shared.log(kind: "instant_command", mode: mode, appName: activeApp, summary: command.logSummary, status: "ok", durationMs: ms, detail: command.logDetail(result))
                liveSteps[idx].status = .done
                outcomes.append(result)
            } catch is CancellationError {
                liveSteps[idx].status = .skipped
                return "Stopped."
            } catch {
                let ms = Int(Date().timeIntervalSince(stepStart) * 1000)
                ActionLogger.shared.log(kind: "instant_command", mode: mode, appName: activeApp, summary: command.logSummary, status: "failed", durationMs: ms, detail: error.localizedDescription)
                liveSteps[idx].status = .failed
                if canAskModel, case ScreenAwarenessError.appNotFound = error {
                    needsModelToOpen = true
                    return nil
                }
                activeActionMood = .alert
                settleActionMoodAfter(2.0)
                statusLine = error.localizedDescription
                return error.localizedDescription
            }
        }

        let hasActingCommand = match.commands.contains(where: \.isActingCommand)
        let finalSummary = (mode == .dryRun && hasActingCommand)
            ? "[Dry-run] \(match.summary)"
            : (outcomes.last ?? match.summary)
        settleActionMoodAfter(2.0)
        statusLine = finalSummary
        onSpeak(finalSummary)
        return finalSummary
    }

    /// Records what the model was shown, but not the request: always the sizes, and the picture
    /// itself only if the user asked for that.
    private func logModelRequest(
        goal: String, mode: ExecutionMode, frame: ContinuousScreenStream.CapturedFrame?, scan: FastCommandExecutor.Scan
    ) {
        ActionLogger.shared.removeOldScreenshots()
        var shown = "no screenshot"
        if let frame {
            shown = "screenshot \(Int(frame.pixelSize.width))x\(Int(frame.pixelSize.height))"
            if UserDefaults.standard.bool(forKey: ActionLogger.savesScreenshotsKey) {
                shown += " saved as \(ActionLogger.shared.saveScreenshot(frame.jpegData))"
            }
        }
        ActionLogger.shared.log(
            kind: "model_request", mode: mode, appName: scan.appName, summary: "\(goal.count) characters",
            detail: "\(shown), \(scan.table.elements.count) controls"
        )
    }

    private func scanControls(privateAppBundleID: String?) async -> FastCommandExecutor.Scan {
        let app = ScreenAwarenessService.shared.commandTarget(privateAppBundleID: privateAppBundleID)
        if executor.askForContent(pid: app?.processIdentifier ?? 0) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        tableGeneration += 1
        return executor.buildElementTable(generation: tableGeneration, privateAppBundleID: privateAppBundleID)
    }

    /// A first turn asked for while the user was still speaking. The reply
    /// waits unread, so nothing in it can run until `takeHeadStart` finds
    /// that the finished request is the one it answers.
    private struct HeadStart {
        let goal: String
        let mode: ExecutionMode
        let privateAppBundleID: String?
        let provider: AIProvider
        let model: String
        let frame: ContinuousScreenStream.CapturedFrame
        let scan: FastCommandExecutor.Scan
        let reply: AsyncThrowingStream<StreamingCommandEvent, Error>
    }
    private var headStart: HeadStart?
    private var headStartID = 0

    func beginHeadStart(
        goal: String, mode: ExecutionMode, privateAppBundleID: String?, provider: AIProvider, model: String,
        apiKey: String?, localBaseURL: String, memories: [String], appNotes: [AppNote]
    ) async {
        headStartID += 1
        let id = headStartID
        headStart = nil // Dropping the unread reply cancels its request.
        guard let frame = await screenStream.freshFrame(privateAppBundleID: privateAppBundleID),
              id == headStartID, !isRunning else { return }
        let scan = await scanControls(privateAppBundleID: privateAppBundleID)
        guard id == headStartID, !isRunning else { return }
        let reply = StreamingCommandClient.stream(StreamingCommandRequest(
            userGoal: goal, mode: mode, appName: scan.appName, windowTitle: scan.windowTitle,
            frameJPEG: frame.jpegData, frameSize: frame.pixelSize, displayFrame: frame.displayFrame,
            elements: scan.table, memories: memories,
            appNotes: AppNote.promptBlock(appNotes, bundleID: NSRunningApplication(processIdentifier: scan.pid)?.bundleIdentifier),
            provider: provider, model: model, apiKey: apiKey, localBaseURL: localBaseURL
        ))
        headStart = HeadStart(
            goal: goal, mode: mode, privateAppBundleID: privateAppBundleID, provider: provider, model: model,
            frame: frame, scan: scan, reply: reply
        )
        logModelRequest(goal: goal, mode: mode, frame: frame, scan: scan)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(5)) // Older than that, the screen has moved on.
            if self?.headStartID == id { self?.cancelHeadStart() }
        }
    }

    func cancelHeadStart() {
        headStartID += 1
        headStart = nil
    }

    private func takeHeadStart(
        goal: String, mode: ExecutionMode, privateAppBundleID: String?, provider: AIProvider, model: String
    ) -> HeadStart? {
        let ready = headStart
        cancelHeadStart()
        guard let ready, SpokenRequest.isSame(ready.goal, goal), ready.mode == mode,
              ready.privateAppBundleID == privateAppBundleID, ready.provider == provider, ready.model == model,
              // The numbered controls and the target must still be the ones it saw.
              ready.scan.table.generation == tableGeneration,
              ScreenAwarenessService.shared.commandTarget(privateAppBundleID: privateAppBundleID)?.processIdentifier == ready.scan.pid
        else { return nil }
        ActionLogger.shared.log(kind: "head_start", mode: mode, summary: "Used the early reply")
        return ready
    }

    /// Runs a multi-turn Freefall streaming command task:
    /// captures frame from `ContinuousScreenStream` (0ms) + `#1..#N` AX table,
    /// streams commands line-by-line, checks `CommandSafetyGate`, and dispatches
    /// each line the moment `\n` arrives.
    func runStreamingTask(
        goal: String,
        mode: ExecutionMode,
        privateAppBundleID: String?,
        provider: AIProvider,
        model: String,
        apiKey: String?,
        localBaseURL: String,
        memories: [String],
        appNotes: [AppNote],
        onSpeak: @escaping (String) -> Void,
        onStatus: @escaping (String) -> Void
    ) async throws -> String {
        isRunning = true
        liveSteps = []
        statusLine = nil
        defer {
            isRunning = false
            resolveConfirmation(approved: false)
            actionPanel.hide()
            Task { await screenStream.setWorking(false) }
        }
        await screenStream.setWorking(true)

        var history: [String] = []
        var spokenLines: [String] = []
        let maxTurns = 30
        var hasReadPrivateData = false
        var repeats = RepeatGuard()

        for turn in 1...maxTurns {
            try Task.checkCancellation()

            onStatus(turn == 1 ? "Looking at your screen…" : "Checking what changed…")
            let early = turn == 1
                ? takeHeadStart(goal: goal, mode: mode, privateAppBundleID: privateAppBundleID, provider: provider, model: model)
                : nil
            let frame: ContinuousScreenStream.CapturedFrame?
            if let early { frame = early.frame } else {
                frame = await screenStream.freshFrame(privateAppBundleID: privateAppBundleID)
            }
            if let privateAppBundleID, frame == nil {
                let msg = "Your Private-mode app (\(privateAppBundleID)) isn't running or has no visible window, so I didn't capture your screen."
                statusLine = msg
                onSpeak(msg)
                return msg
            }
            let displayFrame = frame?.displayFrame ?? NSScreen.main?.topLeftFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
            let frameSize = frame?.pixelSize ?? displayFrame.size
            let baseTimestamp = frame?.timestamp ?? Date().timeIntervalSinceReferenceDate

            let scan: FastCommandExecutor.Scan
            if let early { scan = early.scan } else {
                scan = await scanControls(privateAppBundleID: privateAppBundleID)
            }

            repeats.beginTurn(controls: Self.fingerprint(scan.table, title: scan.windowTitle), picture: frame?.jpegData.hashValue ?? 0)
            if repeats.isStuck {
                history.append("You are repeating the same steps and getting back to the same screen. Do something different, or say what is in the way and finish.")
            } else if repeats.changedNothing {
                history.append("The screen has not changed since that. It may still be loading, or it may not have worked, so don't report it as done yet.")
            }

            let request = StreamingCommandRequest(
                userGoal: goal,
                mode: mode,
                appName: scan.appName,
                windowTitle: scan.windowTitle,
                frameJPEG: frame?.jpegData,
                frameSize: frameSize,
                displayFrame: displayFrame,
                elements: scan.table,
                history: history,
                memories: memories,
                appNotes: AppNote.promptBlock(appNotes, bundleID: NSRunningApplication(processIdentifier: scan.pid)?.bundleIdentifier),
                provider: provider,
                model: model,
                apiKey: apiKey,
                localBaseURL: localBaseURL
            )

            // An early request was logged when it was sent.
            if early == nil { logModelRequest(goal: goal, mode: mode, frame: frame, scan: scan) }

            var didActThisTurn = false
            var doneSummary: String?
            var rejectedThisTurn = false
            var needsFreshLook = false // A click was skipped because the screen changed.
            var waited = false
            var readThisTurn = false // The answer only reaches the model next turn.
            var actedAt: TimeInterval?
            var opened: [String] = [] // An app may take a moment to come forward.

            for try await event in early?.reply ?? StreamingCommandClient.stream(request) {
                try Task.checkCancellation()

                switch event {
                case .rawText:
                    break

                case .finished:
                    break

                case .command(let cmd):
                    if rejectedThisTurn {
                        // Freefall post-reject guard: skip all remaining commands in this turn
                        liveSteps.append(FreefallStepItem(summary: cmd.displaySummary, status: .skipped))
                        continue
                    }

                    var isRead = false
                    if case .app(let call) = cmd { isRead = call.isRead }
                    if readThisTurn, !isRead {
                        liveSteps.append(FreefallStepItem(summary: cmd.displaySummary, status: .skipped))
                        continue
                    }

                    let repeatKey = Self.repeatKey(cmd, in: scan.table)
                    if cmd.isActingCommand || isRead, repeats.completesThirdRepeat(repeatKey ?? "\(cmd)", onControl: repeatKey != nil) {
                        liveSteps.append(FreefallStepItem(summary: cmd.displaySummary, status: .skipped))
                        ActionLogger.shared.log(kind: "action", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "skipped", detail: "repeating")
                        let msg = "I was repeating myself without getting anywhere, so I stopped. Last step: \(cmd.displaySummary)."
                        statusLine = msg
                        onSpeak(msg)
                        return msg
                    }

                    let stepIndex = liveSteps.count
                    liveSteps.append(FreefallStepItem(summary: cmd.displaySummary, status: .running))
                    onStatus(cmd.displaySummary)

                    let verdict = CommandSafetyGate.evaluate(
                        cmd,
                        mode: mode,
                        appName: scan.appName,
                        elements: scan.table,
                        clickTarget: executor.clickTarget(
                            for: cmd, mode: mode, pid: scan.table.pid, table: didActThisTurn ? nil : scan.table,
                            frameSize: frameSize, displayFrame: displayFrame
                        ),
                        returnOnlySearches: await executor.returnOnlySearches(for: cmd, mode: mode, pid: scan.table.pid),
                        hasReadPrivateData: hasReadPrivateData,
                        asksBeforeTyping: asksBeforeTyping,
                        typingDestinations: opened + executor.typingDestinations(for: cmd, mode: mode, pid: scan.table.pid)
                    )

                    let target = FastCommandExecutor.targetRect(
                        for: cmd, table: scan.table, frameSize: frameSize, displayFrame: displayFrame
                    )

                    // Before any question, so nobody approves a click that is
                    // already known to be out of date.
                    if case .click(let x, let y, _, _) = cmd,
                       screenStream.isPixelStale(point: CGPoint(x: x, y: y), baseTimestamp: baseTimestamp) {
                        liveSteps[stepIndex].status = .skipped
                        history.append("Skipped stale click at (\(Int(x)), \(Int(y))) — screen moved")
                        ActionLogger.shared.log(kind: "action", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "skipped", detail: "stale_pixel")
                        rejectedThisTurn = true
                        needsFreshLook = true
                        continue
                    }

                    switch verdict {
                    case .deny(let reason):
                        liveSteps[stepIndex].status = .failed
                        history.append("Refused \(cmd.displaySummary): \(reason)")
                        ActionLogger.shared.log(kind: "safety_gate", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "denied", detail: reason)
                        rejectedThisTurn = true
                        statusLine = reason
                        continue

                    case .confirm(let reason):
                        func spot() -> ClickTarget? {
                            executor.clickTarget(
                                for: cmd, mode: mode, pid: scan.table.pid, table: nil,
                                frameSize: frameSize, displayFrame: displayFrame
                            )
                        }
                        let asked = spot()
                        let askedAt = Date().timeIntervalSinceReferenceDate
                        var question = reason
                        if case .app(let call) = cmd { question = await executor.appTools.question(for: call) }
                        let approved = await requestConfirmation(
                            commandSummary: cmd.displaySummary,
                            reason: question,
                            target: target
                        )
                        try Task.checkCancellation()
                        ActionLogger.shared.log(kind: "safety_gate", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: approved ? (isBypassing ? "bypassed" : "confirmed") : "cancelled", detail: cmd.logDetail(reason))
                        guard approved else {
                            liveSteps[stepIndex].status = .skipped
                            history.append("Not approved by the user: \(cmd.displaySummary)")
                            rejectedThisTurn = true
                            statusLine = "Cancelled \(cmd.displaySummary)."
                            continue
                        }
                        // The approval was for what was there when it was asked.
                        // A spot with no name can only be compared by its picture.
                        var changed = spot() != asked
                        if case .click(let x, let y, _, _) = cmd, asked?.isIdentified != true {
                            changed = changed || screenStream.isPixelStale(point: CGPoint(x: x, y: y), baseTimestamp: askedAt)
                        }
                        guard !changed else {
                            liveSteps[stepIndex].status = .skipped
                            history.append("Skipped \(cmd.displaySummary): something else is there now")
                            ActionLogger.shared.log(kind: "action", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "skipped", detail: "target_changed")
                            rejectedThisTurn = true
                            needsFreshLook = true
                            continue
                        }

                    case .allow:
                        break
                    }

                    if mode.postsInput, cmd.isActingCommand {
                        let stop = ActionStopView(summary: Self.doing(cmd, in: scan.table)) { [weak self] in self?.requestStop() }
                        // Give the window server a moment, or the click
                        // about to be posted would land on the panel.
                        if actionPanel.show(stop, beside: target) {
                            try await Task.sleep(for: .milliseconds(40))
                        }
                    }

                    // Even if it then fails, which may be after it did its work.
                    if case .app = cmd { repeats.noteAppTool() }
                    if case .open(let name) = cmd { opened.append(name) }

                    let actionStart = Date()
                    do {
                        setActionMood(for: cmd)
                        let outcome: String
                        if case .wait(let ms) = cmd, mode.postsInput {
                            outcome = try await waitForScreen(upTo: ms, since: actedAt)
                        } else {
                            if cmd.isActingCommand { actedAt = Date().timeIntervalSinceReferenceDate }
                            outcome = try await executor.execute(
                                cmd,
                                mode: mode,
                                table: scan.table,
                                frameSize: frameSize,
                                displayFrame: displayFrame
                            )
                        }
                        let ms = Int(Date().timeIntervalSince(actionStart) * 1000)
                        ActionLogger.shared.log(kind: "action", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "ok", durationMs: ms, detail: cmd.logDetail(outcome))
                        liveSteps[stepIndex].status = .done
                        history.append("\(cmd.displaySummary) -> \(outcome)")

                        switch cmd {
                        case .say(let text):
                            spokenLines.append(text)
                            onSpeak(text)
                        case .done(let summary):
                            doneSummary = summary.isEmpty ? "Done." : summary
                            activeActionMood = .success
                            settleActionMoodAfter(2.6)
                        default:
                            if cmd.isActingCommand {
                                didActThisTurn = true
                            }
                            if case .wait = cmd { waited = true }
                            if isRead { readThisTurn = true; hasReadPrivateData = true }
                        }
                    } catch is CancellationError {
                        liveSteps[stepIndex].status = .skipped
                        throw CancellationError()
                    } catch {
                        let ms = Int(Date().timeIntervalSince(actionStart) * 1000)
                        ActionLogger.shared.log(kind: "action", mode: mode, appName: scan.appName, summary: cmd.logSummary, status: "failed", durationMs: ms, detail: error.localizedDescription)
                        liveSteps[stepIndex].status = .failed
                        activeActionMood = .alert
                        settleActionMoodAfter(2.2)
                        history.append("Failed \(cmd.displaySummary): \(error.localizedDescription)")
                        rejectedThisTurn = true
                    }
                }
            }

            if let doneSummary {
                statusLine = doneSummary
                if spokenLines.isEmpty {
                    onSpeak(doneSummary)
                }
                return spokenLines.isEmpty ? doneSummary : (spokenLines + [doneSummary]).joined(separator: "\n")
            }

            if needsFreshLook {
                statusLine = "The screen kept changing, so I didn't click."
                if repeats.skippedClickThreeTurnsRunning() || turn == maxTurns {
                    onSpeak(statusLine ?? "")
                    return statusLine ?? ""
                }
            } else if !readThisTurn, !(didActThisTurn || waited) || mode == .guide || mode == .dryRun { // It waited in order to look again.
                let summary = spokenLines.isEmpty
                    ? (statusLine ?? "Done.")
                    : spokenLines.joined(separator: "\n")
                return summary
            }

            // The next look must be of the result, not of the moment before it.
            if didActThisTurn || needsFreshLook {
                try await screenStream.settle(since: actedAt ?? Date().timeIntervalSinceReferenceDate)
                let deadline = Date().addingTimeInterval(2.5)
                while executor.isPageLoading(), Date() < deadline {
                    try await Task.sleep(for: .milliseconds(60))
                }
            }
        }

        let fallback = spokenLines.last ?? "I stopped after \(maxTurns) rounds. Tell me to keep going if it isn't finished."
        statusLine = fallback
        return fallback
    }

    /// A wait asked for by the model is a guess at how long something takes.
    /// It ends early once that something has appeared and held still.
    private func waitForScreen(upTo ms: Int, since acted: TimeInterval?) async throws -> String {
        let start = Date()
        let limit = Double(ms) / 1000
        let quiet = ScreenSettle.quietForWait(ms: ms)
        try await screenStream.settle(
            since: acted ?? start.timeIntervalSinceReferenceDate, quiet: quiet, noChange: .infinity, timeout: limit
        )
        while executor.isPageLoading(), Date().timeIntervalSince(start) < limit {
            try await Task.sleep(for: .milliseconds(60))
        }
        return "Waited \(Int(Date().timeIntervalSince(start) * 1000))ms."
    }

    /// Beside the Stop button. "Press #55" reads like something for the user to do.
    private static func doing(_ command: FreefallCommand, in table: IndexedElementTable) -> String {
        switch command {
        case .pressElement(let index): "Clicking “\(table.element(index)?.label ?? "it")”…"
        case .typeElement(let index, _): "Typing into “\(table.element(index)?.label ?? "it")”…"
        case .click: "Clicking here…"
        case .type: "Typing…"
        default: command.displaySummary
        }
    }

    /// Controls are renumbered on every scan, so `#4` alone doesn't say what was pressed.
    /// Nil for a command on no particular control.
    private static func repeatKey(_ command: FreefallCommand, in table: IndexedElementTable) -> String? {
        switch command {
        case .pressElement(let index), .focusElement(let index), .typeElement(let index, _):
            guard let element = table.element(index) else { return nil }
            var text = ""
            if case .typeElement(_, let typed) = command { text = typed }
            return "\(element.role)|\(element.label)|\(element.frame)|\(text)"
        default:
            return nil
        }
    }

    private static func fingerprint(_ table: IndexedElementTable, title: String) -> Int {
        var hasher = Hasher()
        hasher.combine(title)
        for element in table.elements {
            hasher.combine("\(element.role)|\(element.label)|\(element.value ?? "")|\(element.enabled)|\(element.focused)|\(element.frame)")
        }
        return hasher.finalize()
    }

    // MARK: - Confirmation Countdown (10s, Fail-Safe Cancel)

    func requestConfirmation(commandSummary: String, reason: String, target: CGRect?) async -> Bool {
        if isBypassing { return true }
        resolveConfirmation(approved: false)
        pendingConfirmation = PendingCommandConfirmation(
            commandSummary: commandSummary,
            reason: reason,
            secondsRemaining: 10
        )
        actionPanel.show(FreefallConfirmationBanner(freefall: self).frame(width: 270), beside: target)

        return await withCheckedContinuation { continuation in
            confirmationContinuation = continuation
            countdownTask?.cancel()
            countdownTask = Task { @MainActor [weak self] in
                for remaining in stride(from: 9, through: 0, by: -1) {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    if remaining == 0 {
                        self.resolveConfirmation(approved: false)
                        return
                    }
                    self.pendingConfirmation?.secondsRemaining = remaining
                }
            }
        }
    }

    private func resolveConfirmation(approved: Bool) {
        countdownTask?.cancel()
        countdownTask = nil
        pendingConfirmation = nil
        actionPanel.hide()
        if let continuation = confirmationContinuation {
            confirmationContinuation = nil
            continuation.resume(returning: approved)
        }
    }
}
