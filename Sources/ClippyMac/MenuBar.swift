import AppKit
import Carbon.HIToolbox
import ClippyCore
import SwiftUI

extension Notification.Name {
    static let clippyToggleCommandBox = Notification.Name("clippyToggleCommandBox")
}

extension NSScreen {
    /// `frame` in the global top-left points CoreGraphics uses.
    var topLeftFrame: CGRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? frame.height
        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY, width: frame.width, height: frame.height)
    }
}

extension NSWindow {
    /// The one window that is the character or the chat. Everything else the
    /// app owns (sheets, alerts, overlays, the menu bar item) must be left
    /// alone by the code that resizes and restyles it.
    var isAssistantWindow: Bool {
        !isSheet && !(self is NSPanel) && styleMask.contains(.titled)
            && identifier != clippyOverlayWindowIdentifier
    }
}

@MainActor
enum AssistantActivation {
    /// macOS may turn down an app that activates itself from the background,
    /// and then typing would go to the app underneath. Launch Services is
    /// allowed to bring a running app forward.
    static func bringForward() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: \.isAssistantWindow)?.makeKeyAndOrderFront(nil)
        Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !NSApp.isActive, Bundle.main.bundleIdentifier != nil else { return }
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            _ = try? await NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration)
            NSApp.windows.first(where: \.isAssistantWindow)?.makeKeyAndOrderFront(nil)
        }
    }
}

/// ⌥⇧Space from any app. Carbon because it is the only API that also keeps
/// the keystroke from reaching the app underneath; it needs no permission.
@MainActor
enum CommandBoxHotKey {
    private static var reference: EventHotKeyRef?

    static func register() {
        guard reference == nil else { return }
        var pressed = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .clippyToggleCommandBox, object: nil)
            }
            return noErr
        }, 1, &pressed, nil, nil)
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(optionKey | shiftKey),
            EventHotKeyID(signature: OSType(0x434C_5059), id: 1),
            GetApplicationEventTarget(),
            0,
            &reference
        )
    }
}

struct MenuBarMenu: View {
    @ObservedObject var viewModel: ChatViewModel

    var body: some View {
        Button("Ask \(viewModel.character.title)…  ⌥⇧Space") {
            NotificationCenter.default.post(name: .clippyToggleCommandBox, object: nil)
        }
        Button("Open Chat") {
            viewModel.setExpanded(true)
            AssistantActivation.bringForward()
        }
        Button("Stop Everything  Esc Esc") { viewModel.stopEverything() }
        Divider()
        Toggle("Always Listening", isOn: $viewModel.continuousListeningEnabled)
        Toggle("Never Ask Before Acting", isOn: $viewModel.skipsConfirmations)
        Picker("Mode", selection: $viewModel.executionMode) {
            ForEach(ExecutionMode.allCases.filter { $0 != .drive || viewModel.allowDriveMode }) { mode in
                Text(mode.title).tag(mode)
            }
        }
        Divider()
        Button("Settings…") {
            AssistantActivation.bringForward()
            viewModel.showSettings = true
        }
        Button("Quit Clippy") { NSApp.terminate(nil) }
    }
}
