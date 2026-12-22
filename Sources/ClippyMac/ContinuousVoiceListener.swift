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
    var shouldIgnoreAudio: () -> Bool = { false }
    var characterName: () -> String = { "Clippy" }
    var requireWakeWord: () -> Bool = { false }
    var onUtterance: ((String) -> Void)?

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
        // Echo & busy guard: ignore audio while Clippy is speaking or already transcribing
        if shouldIgnoreAudio() || isTranscribing {
            if isHearingSpeech {
                vad.reset()
                isHearingSpeech = false
            }
            audioLevel = 0
            return
        }

        let db = EnergyVAD.rmsDB(of: frame)
        audioLevel = Float(max(0.0, min(1.0, (db + 60.0) / 50.0)))

        switch vad.feed(frame) {
        case .idle:
            isHearingSpeech = false
        case .speechStarted, .speechContinuing:
            isHearingSpeech = true
        case .utteranceComplete(let samples):
            isHearingSpeech = false
            handleCompletedUtterance(samples)
        }
    }

    private func handleCompletedUtterance(_ samples: [Float]) {
        guard let speech = speechService else { return }
        isTranscribing = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isTranscribing = false }
            guard let transcript = await speech.transcribeContinuousSamples(samples) else { return }
            guard let command = WakeWordFilter.extract(
                transcript,
                characterName: self.characterName(),
                requireWakeWord: self.requireWakeWord()
            ) else { return }
            ActionLogger.shared.log(kind: "voice_utterance", summary: command, status: "ok")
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
