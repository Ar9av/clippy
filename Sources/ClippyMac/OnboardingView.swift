import AppKit
import ClippyCore
import Speech
import SwiftUI

/// First-run permission priming in authentic Windows 98 dialog style.
struct OnboardingView: View {
    @ObservedObject var permissions: PermissionsModel
    @ObservedObject var speech: SpeechService
    @EnvironmentObject private var viewModel: ChatViewModel
    let onFinish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to Clippy")
                    .font(RetroPalette.font(14, bold: true))
                    .foregroundStyle(RetroPalette.text)
                Text("Tell Clippy what to do by voice or text and it does it on your screen. Press Esc twice anytime to stop everything.")
                    .font(RetroPalette.font(11))
                    .foregroundStyle(RetroPalette.text)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    safetyGroup

                    permissionRow(
                        title: "Accessibility",
                        why: "Lets Clippy press buttons, type into fields in Background mode, and detect Esc×2 / mouse takeover.",
                        granted: permissions.accessibilityGranted,
                        enable: { ScreenTypingService.shared.requestAccessibilityPermission() },
                        openSettings: { ScreenTypingService.shared.openAccessibilitySettings() }
                    )

                    permissionRow(
                        title: "Screen Recording",
                        why: "Lets Clippy see what you're working on. Your screen is captured while Clippy runs; it is kept in memory until you ask for something.",
                        granted: permissions.screenRecordingGranted,
                        enable: { ScreenAwarenessService.shared.requestPermissions() },
                        openSettings: { ScreenAwarenessService.shared.openScreenRecordingSettings() }
                    )

                    permissionRow(
                        title: "Speech Recognition",
                        why: "Optional — lets you hold the push-to-talk shortcut or click Dictate to speak commands.",
                        granted: permissions.speechRecognitionStatus == .authorized,
                        enable: { SFSpeechRecognizer.requestAuthorization { _ in } },
                        openSettings: {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    )

                    dictationEngineGroup
                }
                .padding(.vertical, 2)
            }

            HStack {
                Text("You can change permissions, providers, and modes anytime in Settings.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)
                Spacer()
                Button("Get Started") {
                    onFinish()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 500, height: 580)
        .retroWindow(title: "Clippy Setup Wizard", onClose: onFinish)
        .retroDialog()
        .onAppear { permissions.refresh() }
    }

    private var safetyGroup: some View {
        GroupBox("Before you start") {
            VStack(alignment: .leading, spacing: 8) {
                Text("When you ask about your screen, a picture of it and your request go to \(viewModel.provider.title)\(viewModel.provider == .local ? ", on this Mac" : ""). You can limit Clippy to one app, or change where requests go, in Settings.")
                    .font(RetroPalette.font(11))
                    .foregroundStyle(RetroPalette.text)
                    .fixedSize(horizontal: false, vertical: true)

                Text("What may Clippy do?")
                    .font(RetroPalette.font(11, bold: true))
                    .foregroundStyle(RetroPalette.text)
                RetroRadioGroup(
                    options: [ExecutionMode.dryRun, .background, .drive].map { ($0, $0.title) },
                    selection: $viewModel.executionMode
                )
                Text(viewModel.executionMode.detail)
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.text)
                HStack {
                    Button("Practice") { viewModel.practiceDryRun() }
                    Text("Shows where a click would land. Nothing is clicked.")
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.text)
                }
            }
            .padding(6)
        }
    }

    private var dictationEngineGroup: some View {
        GroupBox("Voice & Dictation Engine (Optional)") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Local engines (Parakeet v3 / Whisper) keep your voice 100% on this Mac after a one-time download.")
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.disabledText)

                if speech.isPreparingModel {
                    RetroProgressBar(value: speech.modelDownloadProgress)
                    Text("Downloading speech model… \(Int(speech.modelDownloadProgress * 100))%")
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.text)
                } else {
                    RetroRadioGroup(
                        options: DictationEngine.allCases.map { ($0, $0.displayName) },
                        selection: Binding(
                            get: { speech.engine },
                            set: { newValue in
                                speech.engine = newValue
                                Task { await speech.prepareModel() }
                            }
                        )
                    )
                    Text(speech.engine.detail)
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.disabledText)
                }

                if speech.engine.needsModelDownload, let error = speech.authorizationError {
                    Text(error)
                        .font(RetroPalette.font(10))
                        .foregroundStyle(RetroPalette.errorText)
                }
            }
            .padding(6)
        }
    }

    private func permissionRow(
        title: String,
        why: String,
        granted: Bool,
        enable: @escaping () -> Void,
        openSettings: @escaping () -> Void
    ) -> some View {
        GroupBox(title) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(granted ? "✓ Granted" : "• Not granted yet")
                        .font(RetroPalette.font(11, bold: true))
                        .foregroundStyle(granted ? Color(red: 0.0, green: 0.45, blue: 0.0) : RetroPalette.text)
                    Spacer()
                    if !granted {
                        Button("Enable…") {
                            enable()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                permissions.refresh()
                            }
                        }
                        Button("Open Settings") { openSettings() }
                    }
                }
                Text(why)
                    .font(RetroPalette.font(10))
                    .foregroundStyle(RetroPalette.text)
            }
            .padding(6)
        }
    }
}
