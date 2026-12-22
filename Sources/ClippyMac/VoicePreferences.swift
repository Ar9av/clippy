import AVFoundation
import CoreAudio
import Speech

/// The language the user speaks to Clippy, stored as a locale identifier
/// ("es-ES"). Empty is automatic: Apple dictation follows the Mac, Parakeet
/// detects it, and Whisper keeps to English as it always has.
enum SpeechLanguage {
    static let defaultsKey = "speechLanguage"
    static let choices = [
        "en-US", "en-GB", "en-IN", "es-ES", "es-MX", "fr-FR", "de-DE", "it-IT", "pt-BR",
        "nl-NL", "hi-IN", "zh-CN", "ja-JP", "ko-KR", "ar-SA", "ru-RU"
    ]

    static func title(_ identifier: String) -> String {
        Locale.current.localizedString(forIdentifier: identifier) ?? identifier
    }

    static func locale(_ identifier: String) -> Locale {
        identifier.isEmpty ? .current : Locale(identifier: identifier)
    }

    /// Whisper takes a bare language code.
    static func whisperCode(_ identifier: String) -> String {
        identifier.split(separator: "-").first.map(String.init) ?? "en"
    }

    /// `base.en` hears only English; every other language needs `base`.
    static func whisperVariant(_ identifier: String) -> String {
        whisperCode(identifier) == "en" ? "base.en" : "base"
    }
}

enum SpokenRate: String, CaseIterable {
    case slow, normal, fast

    var title: String { rawValue.capitalized }

    var value: Float {
        switch self {
        case .slow: 0.42
        case .normal: 0.49
        case .fast: 0.56
        }
    }
}

enum SpokenVoice {
    /// Installed voices for the spoken language, plus the chosen one so the
    /// picker never shows an empty selection. Novelty voices are left out.
    static func choices(language: String, selected: String) -> [AVSpeechSynthesisVoice] {
        let code = SpeechLanguage.locale(language).language.languageCode?.identifier ?? "en"
        return AVSpeechSynthesisVoice.speechVoices()
            .filter {
                $0.identifier == selected
                    || ($0.language.hasPrefix(code) && !$0.voiceTraits.contains(.isNoveltyVoice))
            }
            .sorted { ($0.name, $0.language) < ($1.name, $1.language) }
    }
}

/// The microphone every capture path opens. Empty is the system default.
enum MicrophoneInput {
    static let defaultsKey = "microphoneUID"

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    /// Points `node` at the chosen microphone. Call before reading the node's
    /// format. An unplugged microphone falls back to the system default.
    static func apply(to node: AVAudioInputNode) {
        guard let uid = UserDefaults.standard.string(forKey: defaultsKey), !uid.isEmpty,
              let device = deviceID(forUID: uid) else { return }
        try? node.auAudioUnit.setDeviceID(device)
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID = uid as CFString
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) {
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), $0, &size, &device
            )
        }
        return status == noErr && device != kAudioObjectUnknown ? device : nil
    }
}
