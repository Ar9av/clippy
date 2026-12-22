import AppKit
import ApplicationServices
import ClippyCore
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

/// Continuous, change-gated ScreenCaptureKit frame stream modeled after
/// Freefall's `Capture.swift` + `FrameGate` + fail-closed `SecureFieldMask`.
/// Keeps the latest downscaled JPEG frame in memory so requests start with
/// ~0ms capture latency instead of blocking on screenshot + PNG + disk + OCR.
final class ContinuousScreenStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct CapturedFrame: Sendable {
        let jpegData: Data
        let pixelSize: CGSize
        let displayFrame: CGRect
        let timestamp: TimeInterval
        let changedRect: CGRect?
        /// The Private-mode app this frame was limited to; nil is the whole screen.
        let scope: String?
    }

    private let lock = NSLock()
    private let gate = FrameGate(gridWidth: 256, gridHeight: 160, lumaThreshold: 6, heartbeatInterval: 1.0)
    private let history = FrameHistory(staleAgeSeconds: 1.5, staleRadiusPixels: 48)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let sampleQueue = DispatchQueue(label: "com.ar9av.clippy.screenstream", qos: .userInitiated)

    private var stream: SCStream?
    private var configuration: SCStreamConfiguration?
    private var latest: CapturedFrame?
    private var lastChange: TimeInterval?
    private var displayFrame: CGRect = .zero
    private var isRunning = false
    private var privateAppBundleID: String?

    let maxEdge: CGFloat = 1280
    let jpegQuality: CGFloat = 0.72

    var latestFrame: CapturedFrame? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    var running: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRunning
    }

    func isPixelStale(point: CGPoint, baseTimestamp: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return history.isStale(
            point: point,
            baseTimestamp: baseTimestamp,
            now: Date().timeIntervalSinceReferenceDate
        )
    }

    /// Starts (or restarts) the continuous change-gated screen stream.
    /// When `privateAppBundleID` is set, only that app's windows are captured.
    func start(privateAppBundleID: String? = nil) async {
        guard CGPreflightScreenCaptureAccess() else { return }

        let alreadySame = lock.withLock { isRunning && self.privateAppBundleID == privateAppBundleID }
        if alreadySame { return }

        await stop()

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
                return
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let filter: SCContentFilter
            if let bundleID = privateAppBundleID {
                // Fail closed in Private mode: if the chosen app isn't running,
                // never fall back to capturing the whole display.
                guard let targetApp = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                    lock.withLock {
                        self.latest = nil
                        self.privateAppBundleID = bundleID
                    }
                    return
                }
                filter = SCContentFilter(display: display, including: [targetApp], exceptingWindows: [])
            } else {
                let excluded = content.applications.filter { $0.processID == ownPID }
                filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            }

            let config = SCStreamConfiguration()
            let scale = min(1.0, maxEdge / max(CGFloat(display.width), CGFloat(display.height)))
            config.width = max(2, Int((CGFloat(display.width) * scale).rounded()) & ~1)
            config.height = max(2, Int((CGFloat(display.height) * scale).rounded()) & ~1)
            config.minimumFrameInterval = Self.idleInterval
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = true
            config.queueDepth = 3

            let newStream = SCStream(filter: filter, configuration: config, delegate: self)
            try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
            // Before capture starts, so every frame is stamped with its own scope.
            lock.withLock {
                self.stream = newStream
                self.configuration = config
                self.lastChange = nil
                self.displayFrame = display.frame
                self.privateAppBundleID = privateAppBundleID
                self.latest = nil
                self.gate.reset()
                self.history.clear()
            }
            try await newStream.startCapture()
            lock.withLock { self.isRunning = self.stream === newStream }
        } catch {
            // Stream startup can fail transiently if permissions aren't granted yet;
            // on-demand capture remains available as a fallback.
        }
    }

    func stop() async {
        let existing: SCStream? = lock.withLock {
            let s = stream
            stream = nil
            isRunning = false
            return s
        }

        if let existing {
            try? await existing.stopCapture()
        }
    }

    private static let idleInterval = CMTime(value: 1, timescale: 4) // 4 FPS like Freefall
    private static let workingInterval = CMTime(value: 1, timescale: 15)

    /// Watches closely while a task runs, to see at once when the screen has
    /// settled, and only now and then the rest of the time.
    func setWorking(_ working: Bool) async {
        let (stream, configuration) = lock.withLock { (self.stream, self.configuration) }
        guard let stream, let configuration else { return }
        configuration.minimumFrameInterval = working ? Self.workingInterval : Self.idleInterval
        try? await stream.updateConfiguration(configuration)
    }

    /// Waits until the screen has reacted to something done at `start` and
    /// stopped moving, or `timeout` has passed (a video never stops).
    func settle(
        since start: TimeInterval, quiet: TimeInterval = 0.15, noChange: TimeInterval = 0.3, timeout: TimeInterval = 0.9
    ) async throws {
        let deadline = Date().timeIntervalSinceReferenceDate + timeout
        while true {
            try Task.checkCancellation()
            let now = Date().timeIntervalSinceReferenceDate
            let (watching, changed) = lock.withLock { (isRunning, lastChange) }
            if now >= deadline || ScreenSettle.isSettled(
                since: start, lastChange: changed, now: now, quiet: quiet, noChange: noChange
            ) {
                // Nobody was watching, so the kept frame may be from before.
                if !watching { lock.withLock { latest = nil } }
                return
            }
            try await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Returns the cached live frame if fresh (< 3s old), otherwise captures a
    /// single fast JPEG frame on demand without touching disk.
    func freshFrame(privateAppBundleID: String? = nil) async -> CapturedFrame? {
        if Self.isFocusedElementSecure() {
            return nil
        }

        let now = Date().timeIntervalSinceReferenceDate
        if let cached = latestFrame, Self.canReuse(cached, scope: privateAppBundleID, now: now) {
            return cached
        }

        guard CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mainDisplayID = CGMainDisplayID()
            guard let display = content.displays.first(where: { $0.displayID == mainDisplayID }) ?? content.displays.first else {
                return nil
            }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let filter: SCContentFilter
            if let bundleID = privateAppBundleID {
                // Fail closed in Private mode: never fall back to whole-screen capture.
                guard let targetApp = content.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                    lock.withLock { self.latest = nil }
                    return nil
                }
                filter = SCContentFilter(display: display, including: [targetApp], exceptingWindows: [])
            } else {
                let excluded = content.applications.filter { $0.processID == ownPID }
                filter = SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: [])
            }

            let config = SCStreamConfiguration()
            let scale = min(1.0, maxEdge / max(CGFloat(display.width), CGFloat(display.height)))
            config.width = max(2, Int((CGFloat(display.width) * scale).rounded()) & ~1)
            config.height = max(2, Int((CGFloat(display.height) * scale).rounded()) & ~1)
            config.showsCursor = true

            let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let jpeg = encodeJPEG(cgImage: cgImage) else { return nil }
            let captured = CapturedFrame(
                jpegData: jpeg,
                pixelSize: CGSize(width: cgImage.width, height: cgImage.height),
                displayFrame: display.frame,
                timestamp: Date().timeIntervalSinceReferenceDate,
                changedRect: nil,
                scope: privateAppBundleID
            )
            lock.withLock {
                latest = captured
            }
            return captured
        } catch {
            // Never the cached frame: it may be old, or of the whole screen.
            return nil
        }
    }

    static func canReuse(_ frame: CapturedFrame, scope: String?, now: TimeInterval) -> Bool {
        frame.scope == scope && now - frame.timestamp < 3.0
    }

    // MARK: - SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen,
              sampleBuffer.isValid,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        // Fail-closed SecureFieldMask: never capture frames while a password
        // field holds keyboard focus.
        if Self.isFocusedElementSecure() {
            return
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        // When the screen looked like this, not when the frame got here.
        let shownAt = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let age = CMTimeSubtract(CMClockGetTime(CMClockGetHostTimeClock()), shownAt).seconds
        let now = Date().timeIntervalSinceReferenceDate - (age.isFinite ? min(max(age, 0), 1) : 0)

        let eval = gate.evaluateBGRA(
            bytes: baseAddress.assumingMemoryBound(to: UInt8.self),
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            at: now
        )
        guard eval.shouldEmit else { return }

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent),
              let jpeg = encodeJPEG(cgImage: cgImage) else { return }

        lock.lock()
        // A late frame from a stream that has been replaced.
        guard stream === self.stream else {
            lock.unlock()
            return
        }
        let frameRect = displayFrame
        history.record(timestamp: now, changedRect: eval.changedRect)
        if eval.changedRect != nil { lastChange = now }
        latest = CapturedFrame(
            jpegData: jpeg,
            pixelSize: CGSize(width: width, height: height),
            displayFrame: frameRect,
            timestamp: now,
            changedRect: eval.changedRect,
            scope: privateAppBundleID
        )
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if stream === self.stream {
            isRunning = false
            self.stream = nil
        }
        lock.unlock()
    }

    // MARK: - Helpers

    private func encodeJPEG(cgImage: CGImage) -> Data? {
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(
            using: .jpeg,
            properties: [.compressionFactor: jpegQuality]
        )
    }

    /// Fail-closed check: returns `true` when the currently focused AX element
    /// is a secure/password field.
    private static func isFocusedElementSecure() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard status == .success, let focusedRef else { return false }
        let element = focusedRef as! AXUIElement

        var roleRef: CFTypeRef?
        var subroleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)

        let role = (roleRef as? String) ?? ""
        let subrole = (subroleRef as? String) ?? ""
        return AutomationSafety.isSecureField(role: role, subrole: subrole)
    }
}
