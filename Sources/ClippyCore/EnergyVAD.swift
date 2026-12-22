import Foundation

/// Pure-Swift adaptive Voice Activity Detector modeled after Freefall's
/// `EnergyVAD` (`src/freefall/audio/vad.py`).
/// Consumes 16 kHz mono Float32 frames (~40 ms each), tracks an adaptive
/// room-noise floor, preserves a pre-roll buffer so opening syllables aren't
/// clipped, and includes noise-escape so steady fans/hums never hold an
/// utterance open forever.
public final class EnergyVAD {
    public struct Config: Sendable {
        public let sampleRate: Double
        public let speechMarginDB: Double
        public let minSpeechDB: Double
        public let startFrames: Int
        public let hangoverFrames: Int
        public let preRollFrames: Int
        public let noiseEscapeFrames: Int
        public let maxUtteranceSamples: Int

        public init(
            sampleRate: Double = 16_000,
            speechMarginDB: Double = 8.0,
            minSpeechDB: Double = -48.0,
            startFrames: Int = 3,          // ~120 ms
            hangoverFrames: Int = 13,      // ~520 ms
            preRollFrames: Int = 6,        // ~240 ms
            noiseEscapeFrames: Int = 19,   // ~760 ms
            maxUtteranceSeconds: Double = 20.0
        ) {
            self.sampleRate = sampleRate
            self.speechMarginDB = speechMarginDB
            self.minSpeechDB = minSpeechDB
            self.startFrames = startFrames
            self.hangoverFrames = hangoverFrames
            self.preRollFrames = preRollFrames
            self.noiseEscapeFrames = noiseEscapeFrames
            self.maxUtteranceSamples = Int(sampleRate * maxUtteranceSeconds)
        }
    }

    public enum Event: Equatable, Sendable {
        case idle
        case speechStarted
        case speechContinuing
        case utteranceComplete([Float])
    }

    public let config: Config
    private var noiseFloorDB: Double = -55.0
    private var hasNoiseFloor = false
    private var preRoll: [[Float]] = []
    private var inSpeech = false
    private var consecutiveSpeechFrames = 0
    private var silentFrames = 0
    private var steadyNoiseFrames = 0
    private var peakDB: Double = -96.0
    private var lastLowDB: Double = -96.0
    private var utterance: [Float] = []

    public init(config: Config = Config()) {
        self.config = config
    }

    /// What has been said so far in the open utterance, for live captions.
    public var currentUtterance: [Float] { utterance }

    /// Frames of real quiet since the last sound in the open utterance.
    /// Stricter than the speech threshold, so a softly spoken last word
    /// counts as sound even though it is too quiet to count as speech.
    public private(set) var quietFrames = 0
    /// Whether the last completed utterance ended in that quiet.
    public private(set) var endedQuietly = false

    public func reset() {
        inSpeech = false
        consecutiveSpeechFrames = 0
        silentFrames = 0
        steadyNoiseFrames = 0
        quietFrames = 0
        peakDB = -96.0
        lastLowDB = -96.0
        preRoll.removeAll()
        utterance.removeAll()
    }

    /// Computes RMS dBFS for a Float32 audio chunk (returns -96.0 for silence).
    public static func rmsDB(of samples: [Float]) -> Double {
        guard !samples.isEmpty else { return -96.0 }
        var sumSq: Double = 0
        for s in samples {
            let d = Double(s)
            sumSq += d * d
        }
        let rms = sqrt(sumSq / Double(samples.count))
        guard rms > 1e-6 else { return -96.0 }
        return max(-96.0, 20.0 * log10(rms))
    }

    /// Feeds one audio frame (typically 40 ms / 640 samples at 16 kHz).
    /// Returns `.utteranceComplete(samples)` as soon as speech ends cleanly.
    public func feed(_ frame: [Float]) -> Event {
        guard !frame.isEmpty else { return .idle }

        let db = Self.rmsDB(of: frame)
        if !hasNoiseFloor {
            noiseFloorDB = min(db, -42.0)
            hasNoiseFloor = true
        }

        let thresholdDB = max(config.minSpeechDB, noiseFloorDB + config.speechMarginDB)
        let isAboveThreshold = db >= thresholdDB

        if !inSpeech {
            preRoll.append(frame)
            if preRoll.count > config.preRollFrames {
                preRoll.removeFirst(preRoll.count - config.preRollFrames)
            }

            if isAboveThreshold {
                consecutiveSpeechFrames += 1
                if consecutiveSpeechFrames >= config.startFrames {
                    inSpeech = true
                    silentFrames = 0
                    steadyNoiseFrames = 0
                    peakDB = db
                    lastLowDB = db
                    utterance.removeAll(keepingCapacity: true)
                    for prev in preRoll {
                        utterance.append(contentsOf: prev)
                    }
                    preRoll.removeAll()
                    return .speechStarted
                }
            } else {
                consecutiveSpeechFrames = 0
                // Adaptive EMA noise floor while idle (0.95 / 0.05)
                noiseFloorDB = 0.95 * noiseFloorDB + 0.05 * db
            }
            return .idle
        }

        // Currently inside an utterance
        utterance.append(contentsOf: frame)
        quietFrames = db < max(-52.0, noiseFloorDB + 5.0) ? quietFrames + 1 : 0
        if db > peakDB {
            peakDB = db
        }

        if utterance.count >= config.maxUtteranceSamples {
            return finishUtterance()
        }

        if isAboveThreshold {
            silentFrames = 0
            // Noise-escape: if post-speech sound is steady within 6 dB and
            // >= 10 dB below utterance peak for ~750 ms, treat as background fan/hum.
            if (peakDB - db) >= 10.0 && abs(db - lastLowDB) <= 6.0 {
                steadyNoiseFrames += 1
                if steadyNoiseFrames >= config.noiseEscapeFrames {
                    return finishUtterance()
                }
            } else {
                steadyNoiseFrames = 0
            }
            lastLowDB = db
            return .speechContinuing
        } else {
            silentFrames += 1
            steadyNoiseFrames = 0
            if silentFrames >= config.hangoverFrames {
                return finishUtterance()
            }
            return .speechContinuing
        }
    }

    private func finishUtterance() -> Event {
        let completed = utterance
        endedQuietly = quietFrames > 0
        reset()
        return .utteranceComplete(completed)
    }
}

/// Notices someone talking over Clippy's own voice. The microphone hears the
/// speakers too, so the bar is the loudest Clippy has been lately plus a
/// margin, not the room's noise floor.
public struct BargeInDetector {
    // ponytail: level-based. On loud speakers you must talk over Clippy; use
    // echo cancellation if that turns out to be too hard in practice.
    public var marginDB = 6.0
    public var minimumDB = -40.0
    private let calibrationFrames = 15 // 600 ms
    private let requiredFrames = 3     // 120 ms
    private var seen = 0
    private var run = 0
    private var echoPeakDB = -96.0
    private var loudestDB = -96.0

    public init() {}

    /// It was only Clippy, or a noise: do not fire at that level again.
    public mutating func falseAlarm() {
        echoPeakDB = max(echoPeakDB, loudestDB)
        loudestDB = -96
        run = 0
    }

    public mutating func feed(_ db: Double) -> Bool {
        seen += 1
        if seen > calibrationFrames, db >= max(minimumDB, echoPeakDB + marginDB) {
            run += 1
            loudestDB = max(loudestDB, db)
            return run >= requiredFrames
        }
        run = 0
        loudestDB = -96
        echoPeakDB = max(db, echoPeakDB - 0.02) // forgets 0.5 dB a second
        return false
    }
}

/// Matches an utterance that is only a request to stop. Whole-utterance on
/// purpose: "stop the music" is a command, "stop" is not.
public enum StopPhrase {
    private static let phrases: Set<String> = [
        "stop", "stop it", "stop that", "stop talking", "stop everything", "cancel", "cancel that",
        "never mind", "nevermind", "be quiet", "quiet", "enough", "shut up",
        "arrête", "para", "pare", "detente", "basta", "ferma", "fermati", "stopp", "halt",
        "стоп", "止めて", "やめて", "ストップ", "停止", "停", "그만", "멈춰", "रुको", "रुकिए"
    ]

    public static func matches(_ raw: String, characterName: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .subtracting(CharacterSet(charactersIn: "'’"))
        var words = raw.lowercased().components(separatedBy: separators).filter { !$0.isEmpty }
        let fillers: Set<String> = ["hey", "ok", "okay", "hi", "please", "now", "clippy", characterName.lowercased()]
        while let first = words.first, fillers.contains(first) { words.removeFirst() }
        while let last = words.last, fillers.contains(last) { words.removeLast() }
        // "stop, stop, stop"
        if let first = words.first, words.allSatisfy({ $0 == first }) { words = [first] }
        return phrases.contains(words.joined(separator: " "))
    }
}

/// Optional wake-word filter for always-on continuous listening.
public enum WakeWordFilter {
    /// Extracts the actionable command from a continuously transcribed utterance.
    /// - When `requireWakeWord == false`, returns the cleaned text directly
    ///   (dropping tiny filler/punctuation noise).
    /// - When `requireWakeWord == true`, requires `"hey <name>"`, `"ok <name>"`,
    ///   `"<name>"`, or `"clippy"` at the start of the utterance and strips it.
    public static func extract(
        _ raw: String,
        characterName: String,
        requireWakeWord: Bool
    ) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }

        let noiseSet: Set<String> = [".", "..", "...", "um", "uh", "hmm", "mm", "ah", "you", "thank you", "thanks."]
        let lower = trimmed.lowercased()
        if noiseSet.contains(lower) { return nil }

        guard requireWakeWord else {
            return trimmed
        }

        let names = Array(Set([characterName.lowercased(), "clippy"].filter { !$0.isEmpty }))
        var prefixes: [String] = []
        for name in names {
            prefixes.append("hey \(name)")
            prefixes.append("ok \(name)")
            prefixes.append("okay \(name)")
            prefixes.append("hi \(name)")
            prefixes.append(name)
        }

        for prefix in prefixes where lower.hasPrefix(prefix) {
            let afterIdx = trimmed.index(trimmed.startIndex, offsetBy: prefix.count)
            // Ensure word boundary after wake word
            if afterIdx < trimmed.endIndex {
                let nextChar = trimmed[afterIdx]
                if nextChar.isLetter || nextChar.isNumber { continue }
            }
            let remainder = String(trimmed[afterIdx...])
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.init(charactersIn: ",.:;!?")))
            return remainder.isEmpty ? nil : remainder
        }

        return nil
    }
}
