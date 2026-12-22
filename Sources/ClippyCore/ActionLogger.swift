import Foundation

/// Local JSONL action & timing logger modeled after Freefall's `runs/` JSONL
/// logs. Writes one structured JSON line per event under:
///   `~/Library/Application Support/Clippy/logs/actions-YYYY-MM-DD.jsonl`
/// Never writes API keys, password field contents or text Clippy types.
/// Only this user can read them.
public final class ActionLogger: @unchecked Sendable {
    public static let shared = ActionLogger()

    public struct Entry: Codable, Equatable, Sendable {
        public let timestamp: String
        public let kind: String
        public let mode: String?
        public let appName: String?
        public let summary: String
        public let status: String
        public let durationMs: Int?
        public let detail: String?

        public init(
            timestamp: String,
            kind: String,
            mode: String? = nil,
            appName: String? = nil,
            summary: String,
            status: String,
            durationMs: Int? = nil,
            detail: String? = nil
        ) {
            self.timestamp = timestamp
            self.kind = kind
            self.mode = mode
            self.appName = appName
            self.summary = summary
            self.status = status
            self.durationMs = durationMs
            self.detail = detail
        }
    }

    private let queue = DispatchQueue(label: "com.ar9av.clippy.actionlogger", qos: .utility)
    private let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return enc
    }()
    private let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    public let logsDirectory: URL

    public init(logsDirectory: URL? = nil) {
        if let logsDirectory {
            self.logsDirectory = logsDirectory
        } else if NSClassFromString("XCTestCase") != nil {
            // Tests must not write into the user's own log.
            self.logsDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ClippyTestLogs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.logsDirectory = appSupport
                .appendingPathComponent("Clippy", isDirectory: true)
                .appendingPathComponent("logs", isDirectory: true)
        }
    }

    public func currentLogURL(for date: Date = Date()) -> URL {
        let day = dayFormatter.string(from: date)
        return logsDirectory.appendingPathComponent("actions-\(day).jsonl")
    }

    // MARK: - Screenshots (off unless the user turns them on)

    public static let savesScreenshotsKey = "savesScreenshots"
    static let screenshotLifetime: TimeInterval = 24 * 60 * 60

    var screenshotsDirectory: URL { logsDirectory.appendingPathComponent("screenshots", isDirectory: true) }

    /// Keeps a copy of what the model is about to see, readable only by this
    /// user, and returns its name for the log. Old ones go at the same time.
    public func saveScreenshot(_ jpeg: Data, at date: Date = Date()) -> String {
        let name = isoFormatter.string(from: date).replacingOccurrences(of: ":", with: "-") + ".jpg"
        queue.async { [self] in
            deleteOldScreenshots(now: date)
            let files = FileManager.default
            try? files.createDirectory(
                at: screenshotsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            files.createFile(
                atPath: screenshotsDirectory.appendingPathComponent(name).path, contents: jpeg,
                attributes: [.posixPermissions: 0o600]
            )
        }
        return name
    }

    /// Also called at launch, so they go even if saving was turned off since.
    public func removeOldScreenshots() {
        queue.async { [self] in deleteOldScreenshots(now: Date()) }
    }

    public func removeAllScreenshots() {
        queue.async { [self] in try? FileManager.default.removeItem(at: screenshotsDirectory) }
    }

    /// Waits for everything queued so far to reach the disk.
    func flush() { queue.sync {} }

    private func deleteOldScreenshots(now: Date) {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: screenshotsDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for file in files where file.pathExtension == "jpg" {
            let saved = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let saved, now.timeIntervalSince(saved) > Self.screenshotLifetime {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Appends one JSONL record asynchronously (non-blocking for hot paths).
    public func log(
        kind: String,
        mode: ExecutionMode? = nil,
        appName: String? = nil,
        summary: String,
        status: String = "ok",
        durationMs: Int? = nil,
        detail: String? = nil
    ) {
        let now = Date()
        let entry = Entry(
            timestamp: isoFormatter.string(from: now),
            kind: kind,
            mode: mode?.rawValue,
            appName: appName?.isEmpty == true ? nil : appName,
            summary: summary,
            status: status,
            durationMs: durationMs,
            detail: detail
        )
        queue.async { [self] in
            write(entry, date: now)
        }
    }

    /// Synchronous write helper (used in unit tests to verify flushed output).
    public func logSync(
        kind: String,
        mode: ExecutionMode? = nil,
        appName: String? = nil,
        summary: String,
        status: String = "ok",
        durationMs: Int? = nil,
        detail: String? = nil
    ) {
        let now = Date()
        let entry = Entry(
            timestamp: isoFormatter.string(from: now),
            kind: kind,
            mode: mode?.rawValue,
            appName: appName?.isEmpty == true ? nil : appName,
            summary: summary,
            status: status,
            durationMs: durationMs,
            detail: detail
        )
        queue.sync { [self] in
            write(entry, date: now)
        }
    }

    private func write(_ entry: Entry, date: Date) {
        do {
            let files = FileManager.default
            try files.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
            // Also closes folders made by versions that left them open.
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logsDirectory.path)
            let url = currentLogURL(for: date)
            var data = try encoder.encode(entry)
            data.append(0x0A) // newline
            if files.fileExists(atPath: url.path),
               let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
            } else {
                files.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
            }
        } catch {
            // Logging must never crash or block execution.
        }
    }
}
