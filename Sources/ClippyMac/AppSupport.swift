import AppKit
import ClippyCore
import Foundation
import ServiceManagement

/// Asks GitHub whether a newer release exists. It only tells; the user
/// downloads. Nothing about the user or this Mac is sent.
enum UpdateCheck {
    static let releasesPage = URL(string: "https://github.com/Ar9av/clippy/releases/latest")!
    private static let endpoint = URL(string: "https://api.github.com/repos/Ar9av/clippy/releases/latest")!

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    private struct Release: Decodable {
        let tag_name: String
    }

    static func latestVersion() async throws -> String {
        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return numbers(try JSONDecoder().decode(Release.self, from: data).tag_name)
            .map(String.init).joined(separator: ".")
    }

    static func isNewer(_ latest: String, than current: String) -> Bool {
        let a = numbers(latest), b = numbers(current)
        for index in 0..<max(a.count, b.count) {
            let left = index < a.count ? a[index] : 0
            let right = index < b.count ? b[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    /// "v0.4.0-beta" -> [0, 4, 0].
    private static func numbers(_ version: String) -> [Int] {
        let core = version.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "." }
        return core.split(separator: ".").compactMap { Int($0) }
    }
}

/// Whether macOS opens Clippy at login. macOS owns the setting, so it is read
/// back rather than stored.
enum LoginItem {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }
    static var needsApproval: Bool { SMAppService.mainApp.status == .requiresApproval }

    static func set(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

/// Plain text for a bug report. Leaves out keys, chats, server addresses, app
/// names, and what was said, typed or clicked.
@MainActor
enum DiagnosticReport {
    static func text(for viewModel: ChatViewModel) -> String {
        let permissions = viewModel.permissions
        permissions.refresh()
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        #if arch(arm64)
        let arch = "Apple silicon"
        #else
        let arch = "Intel"
        #endif
        let log = (try? String(contentsOf: ActionLogger.shared.currentLogURL(), encoding: .utf8)) ?? ""
        let recent = recentActivity(fromLog: log)
        return """
        Clippy \(UpdateCheck.currentVersion) (\(build))
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString), \(arch)
        Provider: \(viewModel.provider.rawValue)
        Mode: \(viewModel.executionMode.rawValue), fast engine \(viewModel.useFastStreamingEngine ? "on" : "off")
        Always-on mic: \(viewModel.continuousListeningEnabled ? "on" : "off")
        Speech: \(viewModel.speech.engine.rawValue), language \(viewModel.speech.language.isEmpty ? "automatic" : viewModel.speech.language), \(viewModel.speech.microphoneUID.isEmpty ? "default microphone" : "chosen microphone")
        Accessibility: \(permissions.accessibilityGranted ? "allowed" : "not allowed")
        Screen Recording: \(permissions.screenRecordingGranted ? "allowed" : "not allowed")
        Input Monitoring: \(ScreenTypingService.shared.canMonitorKeyboard ? "allowed" : "not allowed")

        Today's last actions:
        \(recent.isEmpty ? "none" : recent.joined(separator: "\n"))
        """
    }

    /// Only the time, kind, result and duration of each entry. `summary`,
    /// `detail` and `appName` can hold what the user said or typed.
    nonisolated static func recentActivity(fromLog log: String, limit: Int = 20) -> [String] {
        log.split(separator: "\n").suffix(limit).compactMap { line in
            guard let entry = try? JSONDecoder().decode(ActionLogger.Entry.self, from: Data(line.utf8)) else { return nil }
            let duration = entry.durationMs.map { " \($0) ms" } ?? ""
            return "\(entry.timestamp) \(entry.kind) \(entry.status)\(duration)"
        }
    }
}
