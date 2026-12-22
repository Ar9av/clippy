import AVFoundation
import ClippyCore
import Foundation

/// Always-on hands-free microphone listener modeled after Freefall's
/// continuous voice pipeline.
/// Runs `AVAudioEngine` continuously, resamples hardware input to 16 kHz mono
/// Float32, gates utterances via `EnergyVAD` (adaptive noise floor + pre-roll
/// + fan/hum noise escape), skips Clippy's own spoken audio (echo guard), and
/// transcribes each finished utterance on-device.
@MainActor
final class ContinuousVoiceListener: ObservableObject {
    @Published private(set) var isListening = false
    @Published private(set) var isHearingSpeech = false
    @Published private(set) var isTranscribing = false
    @Published private(set) var audioLevel: Float = 0
    @Published private(set) var lastError: String?
    /// What Clippy is hearing, or just heard. Parakeet is quick enough to
    /// caption word by word; the other engines caption the finished sentence.
    @Published private(set) var caption: String?

    enum InputPolicy {
        /// Everything heard is a command.
        case commands
        /// Busy: only a request to stop counts.
        case stopOnly
        /// Clippy is talking, so the microphone hears Clippy as well.
        case speaking
        case off
    }

    private final class SampleChunker: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: [Float] = []
        let frameSize: Int

        init(frameSize: Int = 640) {
            self.frameSize = frameSize
        }

        func append(_ samples: [Float]) -> [[Float]] {
            lock.withLock {
                buffer.append(contentsOf: samples)
                var out: [[Float]] = []
                while buffer.count >= frameSize {
                    out.append(Array(buffer.prefix(frameSize)))
                    buffer.removeFirst(frameSize)
                }
                return out
            }
        }

        func reset() {
            lock.withLock { buffer.removeAll() }
        }
    }

    private var engine: AVAudioEngine?
    private let vad = EnergyVAD()
    private let chunker = SampleChunker(frameSize: 640) // 40 ms at 16 kHz

    private weak var speechService: SpeechService?
    var inputPolicy: () -> InputPolicy = { .commands }
    var onStop: (() -> Void)?
    var characterName: () -> String = { "Clippy" }
    var requireWakeWord: () -> Bool = { false }
    var onUtterance: ((String) -> Void)?
    /// What was said up to a short pause, which may not be the end.
    var onPause: ((String) -> Void)?

    private var bargeIn = BargeInDetector()
    private var recentFrames: [[Float]] = []
    /// Set while Clippy's voice is paused to hear what was said over it.
    private var isCheckingInterruption = false
    private var checkedFrames = 0
    private var framesSinceCaption = 0
    private var captionTask: Task<Void, Never>?
    private var captionClearTask: Task<Void, Never>?
    /// Transcription started during the pause that ends an utterance, so the
    /// wait for that pause is not followed by another wait for the text.
    private var earlyTranscript: Task<String?, Never>?
    private static let earlyAfterFrames = 4 // 160 ms of quiet

    func attach(speech: SpeechService) {
        self.speechService = speech
    }

    func toggle() {
        if isListening {
            stop()
        } else {
            Task { await start() }
        }
    }

    func start() async {
        guard !isListening else { return }
        lastError = nil

        let granted = await requestMicrophonePermission()
        guard granted else {
            lastError = "Microphone permission is required for always-on listening."
            return
        }

        let audioEngine = AVAudioEngine()
        let inputNode = audioEngine.inputNode
        MicrophoneInput.apply(to: inputNode)
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            lastError = "No active microphone input device found."
            return
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: hwFormat, to: targetFormat) else {
            lastError = "Could not initialize audio converter for continuous listening."
            return
        }

        vad.reset()
        chunker.reset()

        inputNode.installTap(onBus: 0, bufferSize: 2048, format: hwFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = 16_000.0 / hwFormat.sampleRate
            let outCapacity = max(1, AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64)
            guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else { return }

            var didProvide = false
            var convError: NSError?
            let status = converter.convert(to: converted, error: &convError) { _, outStatus in
                if didProvide {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                didProvide = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, convError == nil,
                  let channel = converted.floatChannelData?[0],
                  converted.frameLength > 0 else { return }

            let count = Int(converted.frameLength)
            let samples = Array(UnsafeBufferPointer(start: channel, count: count))
            self.enqueueSamples(samples)
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
            engine = audioEngine
            isListening = true
            isHearingSpeech = false
        } catch {
            inputNode.removeTap(onBus: 0)
            lastError = "Could not start continuous microphone: \(error.localizedDescription)"
        }
    }

    func stop() {
        if let audioEngine = engine {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
            engine = nil
        }
        vad.reset()
        chunker.reset()
        resumeSpeechIfPaused()
        show(caption: nil)
        isListening = false
        isHearingSpeech = false
        audioLevel = 0
    }

    private nonisolated func enqueueSamples(_ samples: [Float]) {
        let frames = chunker.append(samples)
        guard !frames.isEmpty else { return }

        Task { @MainActor [weak self] in
            guard let self, self.isListening else { return }
            for frame in frames {
                self.processFrame(frame)
            }
        }
    }

    private func processFrame(_ frame: [Float]) {
        let policy = inputPolicy()
        if policy == .off || isTranscribing {
            if isHearingSpeech {
                vad.reset()
                isHearingSpeech = false
            }
            if policy == .off { resumeSpeechIfPaused() }
            audioLevel = 0
            return
        }

        if policy == .speaking, !isCheckingInterruption {
            listenForInterruption(frame)
            return
        }
        if policy != .speaking {
            isCheckingInterruption = false
            bargeIn = BargeInDetector()
            recentFrames.removeAll()
        } else {
            // Nobody takes this long to say "stop": carry on talking.
            checkedFrames += 1
            if checkedFrames > 60 {
                vad.reset()
                isHearingSpeech = false
                show(caption: nil)
                resumeSpeechIfPaused()
                return
            }
        }

        let db = EnergyVAD.rmsDB(of: frame)
        audioLevel = Float(max(0.0, min(1.0, (db + 60.0) / 50.0)))

        switch vad.feed(frame) {
        case .idle:
            isHearingSpeech = false
        case .speechStarted, .speechContinuing:
            if !isHearingSpeech {
                isHearingSpeech = true
                framesSinceCaption = 0
                show(caption: "Hearing you…")
            }
            if vad.quietFrames == 0 {
                earlyTranscript?.cancel() // They went on talking.
                earlyTranscript = nil
                updateLiveCaption()
            } else if vad.quietFrames == Self.earlyAfterFrames {
                startEarlyTranscript()
            }
        case .utteranceComplete(let samples):
            isHearingSpeech = false
            let early = vad.endedQuietly ? earlyTranscript : nil
            earlyTranscript = nil
            handleCompletedUtterance(samples, early: early, stopOnly: policy != .commands)
        }
    }

    private func listenForInterruption(_ frame: [Float]) {
        if isHearingSpeech {
            vad.reset()
            isHearingSpeech = false
            show(caption: nil)
        }
        audioLevel = 0
        recentFrames.append(frame)
        if recentFrames.count > 4 { recentFrames.removeFirst() }
        guard bargeIn.feed(EnergyVAD.rmsDB(of: frame)) else { return }
        speechService?.pauseSpeaking()
        isCheckingInterruption = true
        checkedFrames = 0
        vad.reset()
        for recent in recentFrames { _ = vad.feed(recent) }
        recentFrames.removeAll()
    }

    private func resumeSpeechIfPaused() {
        guard isCheckingInterruption else { return }
        isCheckingInterruption = false
        bargeIn.falseAlarm()
        speechService?.continueSpeaking()
    }

    private func startEarlyTranscript() {
        // Only the on-device models: a run that gets thrown away costs nothing.
        guard let speech = speechService, speech.engine != .appleSpeech else { return }
        let samples = vad.currentUtterance
        let caption = captionTask
        earlyTranscript = Task { @MainActor [weak self] in
            await caption?.value
            let text = await speech.transcribeContinuousSamples(samples)
            if let text, !Task.isCancelled { self?.offerPause(text) }
            return text
        }
    }

    private func offerPause(_ text: String) {
        guard isHearingSpeech, inputPolicy() == .commands,
              let command = WakeWordFilter.extract(text, characterName: characterName(), requireWakeWord: requireWakeWord())
        else { return }
        onPause?(command)
    }

    private func updateLiveCaption() {
        framesSinceCaption += 1
        guard framesSinceCaption >= 12, captionTask == nil,
              let speech = speechService, speech.engine == .parakeet else { return }
        framesSinceCaption = 0
        let samples = vad.currentUtterance
        captionTask = Task { @MainActor [weak self] in
            let text = await speech.transcribeContinuousSamples(samples)
            guard let self else { return }
            self.captionTask = nil
            if let text, self.isHearingSpeech { self.show(caption: text) }
        }
    }

    private func show(caption text: String?, clearAfter seconds: Double? = nil) {
        captionClearTask?.cancel()
        caption = text
        guard let seconds else { return }
        captionClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.caption = nil
        }
    }

    private func handleCompletedUtterance(_ samples: [Float], early: Task<String?, Never>?, stopOnly: Bool) {
        guard let speech = speechService else { return }
        isTranscribing = true
        if caption == "Hearing you…" { show(caption: "Transcribing…") }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isTranscribing = false
                self.resumeSpeechIfPaused()
            }
            await self.captionTask?.value
            var text = await early?.value
            if text == nil { text = await speech.transcribeContinuousSamples(samples) }
            guard let transcript = text, self.isListening else {
                self.show(caption: nil)
                return
            }
            // Before the wake word filter: "stop" has to work without a name.
            if StopPhrase.matches(transcript, characterName: self.characterName()) {
                self.isCheckingInterruption = false
                self.show(caption: "Stopped", clearAfter: 2)
                ActionLogger.shared.log(kind: "interrupt", summary: "Voice stop", status: "interrupted")
                self.onStop?()
                return
            }
            self.show(caption: stopOnly ? nil : "“\(transcript)”", clearAfter: 4)
            guard !stopOnly else { return }
            guard let command = WakeWordFilter.extract(
                transcript,
                characterName: self.characterName(),
                requireWakeWord: self.requireWakeWord()
            ) else { return }
            ActionLogger.shared.log(kind: "voice_utterance", summary: "\(command.count) characters", status: "ok")
            self.onUtterance?(command)
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}
