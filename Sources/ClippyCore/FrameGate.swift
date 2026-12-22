import CoreGraphics
import Foundation

/// Dense luma-grid frame change detector modeled after Freefall's `FrameGate`.
/// Samples a `256 × 160` grid from raw BGRA pixel buffers so unchanged screens
/// emit zero frames and changed frames carry an exact `changedRect` for
/// stale-target detection.
public final class FrameGate {
    public let gridWidth: Int
    public let gridHeight: Int
    public let lumaThreshold: UInt8
    public let heartbeatInterval: TimeInterval

    private var baseline: [UInt8]?
    private var lastEmitTime: TimeInterval = 0

    public init(
        gridWidth: Int = 256,
        gridHeight: Int = 160,
        lumaThreshold: UInt8 = 6,
        heartbeatInterval: TimeInterval = 1.0
    ) {
        self.gridWidth = max(1, gridWidth)
        self.gridHeight = max(1, gridHeight)
        self.lumaThreshold = lumaThreshold
        self.heartbeatInterval = heartbeatInterval
    }

    public func reset() {
        baseline = nil
        lastEmitTime = 0
    }

    public struct Evaluation: Equatable, Sendable {
        public let shouldEmit: Bool
        public let changedRect: CGRect?
        public let isHeartbeat: Bool
    }

    /// Evaluates a BGRA pixel buffer (`bytesPerRow >= width * 4`).
    /// Keeps the previous baseline until a change is actually emitted so small
    /// progressive changes accumulate instead of drifting away silently.
    public func evaluateBGRA(
        bytes: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        at now: TimeInterval
    ) -> Evaluation {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else {
            return Evaluation(shouldEmit: false, changedRect: nil, isHeartbeat: false)
        }

        let cols = min(gridWidth, width)
        let rows = min(gridHeight, height)
        let count = cols * rows
        var sample = [UInt8](repeating: 0, count: count)

        for gy in 0..<rows {
            let py = (gy * height) / rows
            let rowPtr = bytes.advanced(by: py * bytesPerRow)
            let rowOffset = gy * cols
            for gx in 0..<cols {
                let px = (gx * width) / cols
                let pxPtr = rowPtr.advanced(by: px * 4)
                // BGRA -> Rec. 601 integer luma approximation: (29*B + 150*G + 77*R) >> 8
                let b = Int(pxPtr[0])
                let g = Int(pxPtr[1])
                let r = Int(pxPtr[2])
                sample[rowOffset + gx] = UInt8((29 * b + 150 * g + 77 * r) >> 8)
            }
        }

        guard let prev = baseline, prev.count == count else {
            baseline = sample
            lastEmitTime = now
            return Evaluation(
                shouldEmit: true,
                changedRect: CGRect(x: 0, y: 0, width: width, height: height),
                isHeartbeat: false
            )
        }

        var minGX = cols
        var maxGX = -1
        var minGY = rows
        var maxGY = -1
        let thresh = Int(lumaThreshold)

        for gy in 0..<rows {
            let rowOffset = gy * cols
            for gx in 0..<cols {
                let idx = rowOffset + gx
                let diff = abs(Int(sample[idx]) - Int(prev[idx]))
                if diff > thresh {
                    if gx < minGX { minGX = gx }
                    if gx > maxGX { maxGX = gx }
                    if gy < minGY { minGY = gy }
                    if gy > maxGY { maxGY = gy }
                }
            }
        }

        if maxGX >= minGX && maxGY >= minGY {
            baseline = sample
            lastEmitTime = now
            let x0 = CGFloat((minGX * width) / cols)
            let y0 = CGFloat((minGY * height) / rows)
            let x1 = CGFloat(((maxGX + 1) * width) / cols)
            let y1 = CGFloat(((maxGY + 1) * height) / rows)
            let rect = CGRect(
                x: x0,
                y: y0,
                width: max(1, x1 - x0),
                height: max(1, y1 - y0)
            )
            return Evaluation(shouldEmit: true, changedRect: rect, isHeartbeat: false)
        }

        if (now - lastEmitTime) >= heartbeatInterval {
            lastEmitTime = now
            return Evaluation(shouldEmit: true, changedRect: nil, isHeartbeat: true)
        }

        return Evaluation(shouldEmit: false, changedRect: nil, isHeartbeat: false)
    }
}

/// Rolling history of recent frame timestamps and changed rects so Clippy can
/// drop stale pixel clicks if the target area changed while the LLM was thinking.
public final class FrameHistory {
    public struct Entry: Equatable, Sendable {
        public let timestamp: TimeInterval
        public let changedRect: CGRect?
    }

    private var entries: [Entry] = []
    private let maxEntries: Int
    public let staleAgeSeconds: TimeInterval
    public let staleRadiusPixels: CGFloat

    public init(
        maxEntries: Int = 300,
        staleAgeSeconds: TimeInterval = 1.5,
        staleRadiusPixels: CGFloat = 48
    ) {
        self.maxEntries = maxEntries
        self.staleAgeSeconds = staleAgeSeconds
        self.staleRadiusPixels = staleRadiusPixels
    }

    public func record(timestamp: TimeInterval, changedRect: CGRect?) {
        entries.append(Entry(timestamp: timestamp, changedRect: changedRect))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    public func clear() {
        entries.removeAll()
    }

    /// Returns `true` when `baseTimestamp` is older than `staleAgeSeconds` AND
    /// a newer frame reported visual movement within `staleRadiusPixels` of
    /// `point`.
    public func isStale(
        point: CGPoint,
        baseTimestamp: TimeInterval,
        now: TimeInterval
    ) -> Bool {
        guard (now - baseTimestamp) > staleAgeSeconds else { return false }
        let probe = CGRect(
            x: point.x - staleRadiusPixels,
            y: point.y - staleRadiusPixels,
            width: staleRadiusPixels * 2,
            height: staleRadiusPixels * 2
        )
        for entry in entries where entry.timestamp > baseTimestamp {
            if let rect = entry.changedRect, rect.intersects(probe) {
                return true
            }
        }
        return false
    }
}
