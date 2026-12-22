import AppKit
import ClippyCore
import SwiftUI

/// Compact Windows 98 mode switcher bar (`Dry-run | Background | Drive | Guide`)
/// placed inside Clippy's expanded window so switching execution modes is one click.
struct FreefallModeBar: View {
    @EnvironmentObject private var viewModel: ChatViewModel
    @ObservedObject var freefall: FreefallEngine
    @ObservedObject var voiceListener: ContinuousVoiceListener

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 4) {
                Text("Mode:")
                    .font(RetroPalette.font(10, bold: true))
                    .foregroundStyle(RetroPalette.text)

                ForEach(ExecutionMode.allCases) { mode in
                    let isSelected = viewModel.executionMode == mode
                    let disabled = (mode == .drive && !viewModel.allowDriveMode)
                    Button {
                        guard !disabled else { return }
                        viewModel.executionMode = mode
                    } label: {
                        Text(mode.title)
                            .font(RetroPalette.font(10, bold: isSelected))
                            .foregroundStyle(
                                disabled
                                    ? RetroPalette.disabledText
                                    : (isSelected ? RetroPalette.highlight : RetroPalette.text)
                            )
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(isSelected ? RetroPalette.titleBar : RetroPalette.face)
                            .retroBevel(isSelected ? .pressed : .thinRaised)
                    }
                    .buttonStyle(.plain)
                    .disabled(disabled)
                    .help(disabled ? "Enable “Allow Drive mode” in Settings first." : mode.detail)
                }

                Spacer(minLength: 4)

                // Always-on continuous microphone toggle (Win98 bevel button)
                Button {
                    viewModel.continuousListeningEnabled.toggle()
                } label: {
                    let active = voiceListener.isListening
                    let hearing = voiceListener.isHearingSpeech
                    HStack(spacing: 3) {
                        Text(active ? (hearing ? "● Hearing" : "● Mic On") : "Mic Off")
                            .font(RetroPalette.font(10, bold: active))
                            .foregroundStyle(active ? RetroPalette.highlight : RetroPalette.text)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        active
                            ? (hearing ? Color(red: 0.7, green: 0.0, blue: 0.0) : Color(red: 0.0, green: 0.45, blue: 0.0))
                            : RetroPalette.face
                    )
                    .retroBevel(active ? .pressed : .thinRaised)
                }
                .buttonStyle(.plain)
                .help("Toggle continuous hands-free microphone listening (tap Right ⌘ from any app, or Esc ×2 to stop).")

                if freefall.isStreamingScreen {
                    Text("● Live")
                        .font(RetroPalette.font(10))
                        .foregroundStyle(Color(red: 0.0, green: 0.45, blue: 0.0))
                        .help("Continuous change-gated ScreenCaptureKit stream is active.")
                }
            }

            if viewModel.skipsConfirmations {
                Button { viewModel.skipsConfirmations = false } label: {
                    Text("⚠ Full bypass on: not asking. Click to ask again.")
                        .font(RetroPalette.font(10, bold: true))
                        .foregroundStyle(RetroPalette.highlight)
                        .lineLimit(1)
                        .fixedSize()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 2)
                        .background(Color(red: 0.7, green: 0.0, blue: 0.0))
                        .retroBevel(.thinRaised)
                }
                .buttonStyle(.plain)
                .help("Clippy acts without asking, even before Send or Delete. Click to make it ask again.")
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(RetroPalette.face)
        .retroBevel(.etched)
        .padding(.horizontal, 5)
        .padding(.top, 3)
    }
}

/// Windows 98 10-second countdown confirmation banner for consequential actions
/// (Send, Delete, Quit, Pay, etc.). Timeout defaults to Cancel.
struct FreefallConfirmationBanner: View {
    @ObservedObject var freefall: FreefallEngine

    var body: some View {
        if let pending = freefall.pendingConfirmation {
            VStack(alignment: .leading, spacing: 6) {
                Text("⚠ Confirm Action (\(pending.secondsRemaining)s)")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)
                    .lineLimit(1)
                Text(pending.reason)
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(pending.commandSummary)
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    Button("Now") {
                        freefall.approveConfirmation()
                    }
                    .buttonStyle(RetroButtonStyle())
                    Button("Cancel") {
                        freefall.denyConfirmation()
                    }
                    .buttonStyle(RetroButtonStyle())
                }
            }
            .padding(8)
            .background(Color(red: 1.0, green: 1.0, blue: 0.88)) // Classic Win98 yellow alert
            .retroBevel(.raised)
            .padding(.horizontal, 5)
            .padding(.top, 4)
        }
    }
}

/// Live streaming command checklist displayed while FreefallEngine dispatches
/// commands line-by-line.
struct FreefallLiveStepsBanner: View {
    @ObservedObject var freefall: FreefallEngine

    var body: some View {
        if freefall.isRunning && !freefall.liveSteps.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Streaming actions")
                        .font(RetroPalette.font(10, bold: true))
                        .foregroundStyle(RetroPalette.text)
                    Spacer()
                    Button("Stop") {
                        freefall.requestStop()
                    }
                }
                ForEach(freefall.liveSteps.suffix(5)) { step in
                    HStack(spacing: 5) {
                        Text(glyph(for: step.status))
                            .font(RetroPalette.font(10, bold: true))
                            .foregroundStyle(color(for: step.status))
                            .frame(width: 12, alignment: .center)
                        Text(step.summary)
                            .font(RetroPalette.font(10))
                            .foregroundStyle(RetroPalette.text)
                            .lineLimit(1)
                    }
                }
            }
            .padding(6)
            .background(RetroPalette.face)
            .retroBevel(.sunken)
            .padding(.horizontal, 5)
            .padding(.top, 4)
        }
    }

    private func glyph(for status: ScreenPlanStepStatus) -> String {
        switch status {
        case .pending: "•"
        case .running: "▸"
        case .done: "✓"
        case .failed: "✗"
        case .skipped: "–"
        }
    }

    private func color(for status: ScreenPlanStepStatus) -> Color {
        switch status {
        case .done: Color(red: 0.0, green: 0.45, blue: 0.0)
        case .failed: RetroPalette.errorText
        case .running: RetroPalette.titleBar
        case .pending, .skipped: RetroPalette.disabledText
        }
    }
}

/// Windows 98 Settings section for Freefall-style execution modes, continuous
/// screen capture, pointer takeover tolerance, and Private App Mode.
struct FreefallSettingsSection: View {
    @AppStorage(FreefallEngine.asksBeforeTypingKey) private var asksBeforeTyping = false
    @AppStorage(ActionLogger.savesScreenshotsKey) private var savesScreenshots = false
    @EnvironmentObject private var viewModel: ChatViewModel

    private var runningRegularApps: [NSRunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.processIdentifier != ownPID && $0.bundleIdentifier != nil }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    var body: some View {
        GroupBox("Freefall Fast Engine & Safety") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Use fast streaming engine (continuous screen + instant commands)", isOn: $viewModel.useFastStreamingEngine)
                Text("Instant commands (“scroll down”, “next tab”, “zoom in”, “open Safari”, “again”) run locally in ~1ms with no model call. Complex requests stream one command per line without pausing for a plan approval banner.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)

                Divider()

                Text("Continuous Voice (Always-On Mic)")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)

                Toggle("Always-on microphone (hands-free listening)", isOn: $viewModel.continuousListeningEnabled)
                Toggle("Only listen when addressed (e.g. “Hey \(viewModel.character.title)”)", isOn: $viewModel.requireWakeWord)
                Text("Listens continuously using adaptive voice-activity detection, ignores \(viewModel.character.title)’s own spoken voice, and transcribes on-device. Tap Right ⌘ from any app to toggle listening on/off, or Esc twice to stop.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)
                Toggle("Start before I finish talking (OpenAI only)", isOn: $viewModel.startsBeforeSpeechEnds)
                    .disabled(viewModel.provider != .openAI)
                Text("When you pause while asking for something on screen, your words so far and a screenshot go to OpenAI to get the reply ready. A fast decision model drops it if the request isn't complete. \(viewModel.character.title) does nothing until you finish and your words match.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)
                if let voiceErr = viewModel.voiceListener.lastError {
                    Text(voiceErr)
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.errorText)
                }

                Divider()

                Text("Execution Mode")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)

                RetroRadioGroup(
                    options: ExecutionMode.allCases.map { mode in
                        let suffix = (mode == .drive && !viewModel.allowDriveMode) ? " [enable Drive below first]" : ""
                        return (mode, "\(mode.title) — \(mode.detail)\(suffix)")
                    },
                    selection: Binding(
                        get: { viewModel.executionMode },
                        set: { newMode in
                            // Require explicit opt-in via "Allow Drive mode" before switching to Drive.
                            guard newMode != .drive || viewModel.allowDriveMode else { return }
                            viewModel.executionMode = newMode
                        }
                    )
                )

                Toggle("Allow Drive mode (real mouse & keyboard control)", isOn: $viewModel.allowDriveMode)
                Text("In Drive and Dry-run modes, touching the mouse or keyboard pauses Clippy immediately. In every mode, pressing Esc twice within 1 second stops everything.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)

                Toggle("Ask before typing", isOn: $asksBeforeTyping)
                Text("When off, \(viewModel.character.title) types without asking, except for several lines into a terminal. Either way it asks before a Return that could send something, and never types into password fields.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)

                Toggle("Full bypass: never ask before acting", isOn: $viewModel.skipsConfirmations)
                Text("When on, Clippy won't ask before Send, Delete, Return, closing things, or clicks it can't identify, so a misheard command or misleading text on screen could send or delete something. Password fields and destructive shell commands are still refused, and the always-on mic still asks. Turns off when Clippy quits.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(viewModel.skipsConfirmations ? RetroPalette.errorText : RetroPalette.disabledText)

                Divider()

                Text("Pointer Takeover Tolerance")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)

                RetroRadioGroup(
                    options: PointerTolerance.allCases.map { ($0, "\($0.title) — \($0.detail)") },
                    selection: $viewModel.pointerTolerance
                )

                Divider()

                Text("Screen Scope (Privacy)")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)

                RetroRadioGroup(
                    options: [("", "Whole Screen (default)")]
                        + runningRegularApps.compactMap { app -> (String, String)? in
                            guard let bid = app.bundleIdentifier else { return nil }
                            return (bid, "Private: \(app.localizedName ?? bid)")
                        },
                    selection: Binding(
                        get: { viewModel.privateAppBundleID ?? "" },
                        set: { viewModel.privateAppBundleID = $0.isEmpty ? nil : $0 }
                    )
                )
                Text("In Private mode, only that single app's windows are captured and indexed (and if it isn't running, Clippy captures nothing). Password fields are always masked/held automatically.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)

                Divider()

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Action & Timing Logs (JSONL)")
                            .font(RetroPalette.font(11, bold: true))
                            .foregroundStyle(RetroPalette.text)
                        Text(ActionLogger.shared.logsDirectory.path)
                            .font(RetroPalette.font(9))
                            .foregroundStyle(RetroPalette.disabledText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Open Logs…") {
                        try? FileManager.default.createDirectory(
                            at: ActionLogger.shared.logsDirectory,
                            withIntermediateDirectories: true
                        )
                        NSWorkspace.shared.open(ActionLogger.shared.logsDirectory)
                    }
                }
                Toggle("Save screenshots with the logs", isOn: $savesScreenshots)
                    .onChange(of: savesScreenshots) { _, isOn in
                        if !isOn { ActionLogger.shared.removeAllScreenshots() }
                    }
                Text("Keeps each picture of your screen that \(viewModel.character.title) sends to the model, to help work out what went wrong. They can show anything on your screen, including private messages. They stay on this Mac. Any over a day old are deleted whenever you use \(viewModel.character.title), and all of them when you turn this off.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(8)
        }
    }
}

/// Compact floating Win98 LED mic badge rendered under the desktop mascot so
/// you can always tell at a glance when continuous listening is active and
/// toggle it with a click or `⌥⌃L`.
struct FloatingMicBadge: View {
    @EnvironmentObject private var viewModel: ChatViewModel
    @ObservedObject var voiceListener: ContinuousVoiceListener

    var body: some View {
        let active = voiceListener.isListening
        let hearing = voiceListener.isHearingSpeech
        Button {
            viewModel.continuousListeningEnabled.toggle()
        } label: {
            HStack(spacing: 5) {
                if viewModel.skipsConfirmations {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Color(red: 0.8, green: 0.0, blue: 0.0))
                        .accessibilityLabel("Clippy is not asking before it acts")
                }
                Circle()
                    .fill(
                        hearing
                            ? Color(red: 0.9, green: 0.1, blue: 0.1)
                            : (active ? Color(red: 0.1, green: 0.72, blue: 0.18) : RetroPalette.shadow)
                    )
                    .frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color.black.opacity(0.6), lineWidth: 0.75))
                Image(systemName: active ? "mic.fill" : "mic.slash")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(RetroPalette.text)
                Text(voiceListener.caption ?? (active ? "Listening" : "Right ⌘"))
                    .font(RetroPalette.font(9, bold: active))
                    .foregroundStyle(RetroPalette.text)
                    .lineLimit(1)
                    // The newest words are the ones worth seeing.
                    .truncationMode(.head)
                    .frame(maxWidth: 130)
                    .fixedSize()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(RetroPalette.face)
            .retroBevel(active ? .pressed : .raised)
            .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
        }
        .buttonStyle(.plain)
        .help("Click or tap Right ⌘ to toggle continuous listening.")
    }
}

/// Directly observes `FreefallEngine` and `ContinuousVoiceListener` so action
/// animations (`writing`, `clicking`, `opening`, `pointing`, `listening`,
/// `success`, `alert`) update the mascot immediately on every command, falling
/// back to `baseMood` (`.idle` by default) when nothing is active.
struct FloatingMascotView: View {
    @ObservedObject var freefall: FreefallEngine
    @ObservedObject var voiceListener: ContinuousVoiceListener
    let animate: Bool
    let reduceMotion: Bool
    let baseMood: ClippyMood

    private var effectiveMood: ClippyMood {
        if voiceListener.isHearingSpeech { return .listening }
        if let actionMood = freefall.activeActionMood { return actionMood }
        return baseMood
    }

    var body: some View {
        if (animate || freefall.activeActionMood != nil || voiceListener.isHearingSpeech) && !reduceMotion {
            AnimatedClippyView(mood: effectiveMood)
        } else {
            StaticClippyView()
        }
    }
}

/// Notes that reach the model only while their app is the one being used.
struct AppNotesSection: View {
    @EnvironmentObject private var viewModel: ChatViewModel
    @State private var bundleID = ""
    @State private var text = ""

    private var apps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter {
                $0.activationPolicy == .regular && $0.bundleIdentifier != nil
                    && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
            }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    private var isFull: Bool {
        viewModel.appNotes.filter { $0.bundleID == bundleID }.count >= AppNote.maxPerApp
    }

    var body: some View {
        GroupBox("Notes for one app") {
            VStack(alignment: .leading, spacing: 10) {
                Text("How you like things done in a particular app, such as “Sign emails with Best, Sam” in Mail. A note is sent to your AI provider only while you use that app, and never changes what \(viewModel.character.title) asks you about first.")
                    .font(RetroPalette.font(11))
                    .foregroundStyle(RetroPalette.text)

                ForEach(viewModel.appNotes) { note in
                    HStack(alignment: .top, spacing: 8) {
                        Text("\(note.appName): \(note.text)")
                            .font(RetroPalette.font(11))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Button("Delete") { viewModel.removeAppNote(note) }
                            .buttonStyle(RetroButtonStyle(minWidth: 54))
                            .accessibilityLabel("Delete note for \(note.appName): \(note.text)")
                    }
                }

                Picker("App", selection: $bundleID) {
                    Text("Choose an open app…").tag("")
                    ForEach(apps, id: \.processIdentifier) { app in
                        Text(app.localizedName ?? "").tag(app.bundleIdentifier ?? "")
                    }
                }
                HStack(spacing: 8) {
                    TextField("Note", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(add)
                    Button("Add", action: add)
                        .buttonStyle(RetroButtonStyle(minWidth: 54))
                        .disabled(bundleID.isEmpty || isFull || text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if isFull {
                    Text("That app already has \(AppNote.maxPerApp) notes. Delete one to add another.")
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.disabledText)
                }
            }
            .padding(8)
        }
    }

    private func add() {
        guard !isFull, let app = apps.first(where: { $0.bundleIdentifier == bundleID }) else { return }
        viewModel.addAppNote(text, for: app)
        text = ""
    }
}
