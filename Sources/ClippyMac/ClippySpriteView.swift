import AppKit
import ClippyCore
import ImageIO
import SwiftUI

/// One of the classic Office-assistant sprite sheets, all sharing the same
/// frame-atlas JSON schema so `ClippyAnimationController` needs no per-agent
/// special-casing beyond the resource name.
enum ClippyCharacter: String, CaseIterable, Codable {
    case clippy, bonzi, merlin, links, peedy, rocky, rover, genie, genius, f1

    var title: String {
        switch self {
        case .clippy: "Clippy"
        case .bonzi: "Bonzi"
        case .merlin: "Merlin"
        case .links: "Links"
        case .peedy: "Peedy"
        case .rocky: "Rocky"
        case .rover: "Rover"
        case .genie: "Genie"
        case .genius: "Genius"
        case .f1: "F1"
        }
    }

    /// Read directly from `UserDefaults` (rather than threading the value
    /// down from `ChatViewModel`) so a `@StateObject` controller can pick the
    /// right character on its very first load, before the environment object
    /// is available to a SwiftUI view's `init`. `ChatViewModel` writes to the
    /// same `"clippyCharacter"` key when the user changes it in Settings.
    static var persisted: ClippyCharacter {
        ClippyCharacter(rawValue: UserDefaults.standard.string(forKey: "clippyCharacter") ?? "") ?? .clippy
    }
}

enum ClippyMood: Equatable {
    case idle
    case greeting
    case thinking
    case talking
    case listening
    case success
    case alert
    /// Gesturing toward something on screen, in the viewer's direction.
    case pointing(PointDirection)
    /// Action-driven animation governed by what Clippy is currently doing.
    /// Falls back to the character's default idle/explain animation if a
    /// particular character sheet doesn't have the specific clip.
    case action(ActionVisual)
    /// A one-shot reaction the model picked for its own reply.
    case feeling(ClippyFeeling)

    enum PointDirection: Equatable { case left, right, up, down }

    enum ActionVisual: Equatable {
        case writing
        case searching
        case clicking
        case opening
    }

    /// Reactions play once and settle back to idle rather than looping for
    /// as long as the mood is held.
    var isOneShot: Bool {
        if case .feeling = self { return true }
        return false
    }

    var animationNames: [String] {
        switch self {
        case .feeling(let feeling): Self.reactions(for: feeling)
        case .action(.writing): ["Writing", "GetTechy", "Processing", "Explain"]
        case .action(.searching): ["Searching", "CheckingSomething", "LookLeft", "Thinking"]
        case .action(.clicking): ["GestureRight", "GetAttention", "Point", "Explain"]
        case .action(.opening): ["GetWizardy", "Show", "Wave", "GetAttention"]
        case .pointing(.left): ["GestureLeft", "LookLeft"]
        case .pointing(.right): ["GestureRight", "LookRight"]
        case .pointing(.up): ["GestureUp", "LookUp"]
        case .pointing(.down): ["GestureDown", "LookDown"]
        case .idle:
            ["Idle1_1", "IdleFingerTap", "IdleEyeBrowRaise", "IdleHeadScratch",
             "IdleSideToSide", "LookLeft", "LookRight", "RestPose"]
        case .greeting:
            ["Greeting", "Show", "Wave", "GetAttention"]
        case .thinking:
            ["Thinking", "Processing", "CheckingSomething", "Searching"]
        case .talking:
            ["Explain", "GetTechy", "GetAttention", "GestureRight", "GestureLeft"]
        case .listening:
            ["Hearing_1", "GetAttention", "LookUp"]
        case .success:
            ["Congratulate", "Wave", "GetArtsy"]
        case .alert:
            ["Alert", "GetAttention", "LookDown"]
        }
    }

    /// Candidates span both sprite families (Clippy-style and Peedy-style
    /// names); `pickAnimation` keeps whichever the current character has.
    static func reactions(for feeling: ClippyFeeling) -> [String] {
        switch feeling {
        case .neutral: ["Explain", "Acknowledge", "GestureRight"]
        case .happy: ["Pleased", "Wave", "GetArtsy", "Congratulate"]
        case .excited: ["Congratulate", "GetWizardy", "DoMagic1", "Celebrity", "GetAttention"]
        case .curious: ["IdleEyeBrowRaise", "LookUp", "Searching", "Thinking"]
        case .confused: ["Confused", "Uncertain", "IdleHeadScratch", "DontRecognize", "IdleScratch", "IdleLowersBrows", "LookUpLeft"]
        case .sad: ["Sad", "Embarrassed", "LookDown", "Decline"]
        case .surprised: ["Surprised", "Alert", "GetAttention"]
        case .proud: ["Congratulate", "GetTechy", "Pleased", "CharacterSucceeds"]
        }
    }
}

private struct AgentAnimationData: Decodable {
    let framesize: [Int]
    let animations: [String: AgentAnimation]
}

private struct AgentAnimation: Decodable {
    let frames: [AgentFrame]
}

private struct AgentFrame: Decodable {
    let duration: Int
    let images: [[Int]]?
}

@MainActor
final class ClippyAnimationController: ObservableObject {
    @Published private(set) var frame: CGImage?
    @Published private(set) var currentAnimation = "RestPose"

    private var sheet: CGImage?
    private var data: AgentAnimationData?
    private var playbackTask: Task<Void, Never>?
    private var mood: ClippyMood = .idle
    /// Bumped by every `play(_:returnTo:)`. A cancelled playback task can still
    /// run a few lines past its last cancellation check — cancelling during the
    /// final frame's sleep lets it fall out of the frame loop and write
    /// `self.mood = returnTo`, clobbering the mood the *new* task is playing.
    /// `setMood` then sees the mood it was asked for already recorded and
    /// returns early, so the sprite stayed stuck on the superseded animation
    /// (most visibly: Clippy kept the listening headphones on long after
    /// dictation ended). Stale tasks compare generations before touching any
    /// shared state.
    private var playbackGeneration = 0
    private(set) var character: ClippyCharacter

    init(character: ClippyCharacter = .clippy) {
        self.character = character
        loadAssets()
    }

    deinit {
        playbackTask?.cancel()
    }

    func start() {
        play(.greeting, returnTo: .idle)
    }

    func setMood(_ newMood: ClippyMood) {
        guard newMood != mood else { return }
        mood = newMood
        if case .feeling(let feeling) = newMood {
            lingeringFeeling = (feeling, .now)
        }
        play(newMood, returnTo: newMood.isOneShot ? .idle : nil)
    }

    /// The last reaction keeps tinting idle fidgets for a few minutes, so a
    /// good exchange leaves Clippy a little brighter and a rough one a little
    /// quieter, instead of snapping straight back to a blank slate.
    private var lingeringFeeling: (feeling: ClippyFeeling, at: ContinuousClock.Instant)?
    private static let lingerDuration = Duration.seconds(180)
    /// Pause on the rest pose between idle fidgets. Back-to-back idles read
    /// as restless; a beat of stillness is what makes the next one charming.
    private static let idlePause = Duration.seconds(6)

    /// Swaps the sprite sheet/atlas and replays a greeting on the new
    /// character, mirroring `start()`. A no-op when the character hasn't
    /// actually changed, so re-selecting the same one in settings doesn't
    /// interrupt whatever's currently playing.
    func setCharacter(_ newCharacter: ClippyCharacter) {
        guard newCharacter != character else { return }
        character = newCharacter
        loadAssets()
        play(.greeting, returnTo: mood)
    }

    /// Decoding a ~200 KB animation JSON and a multi-MB sprite sheet is
    /// identical work for every instance of the same character —
    /// `ClippyPortrait` alone creates one `ClippyAnimationController` per
    /// message bubble, so a 40-message transcript used to repeat this decode
    /// 20+ times. Cached once per process, per character.
    private static var cachedAssets: [ClippyCharacter: (data: AgentAnimationData, sheet: CGImage)] = [:]

    /// The packaged .app (built via scripts/build-dmg.sh) copies the
    /// `Characters` directory directly into Contents/Resources, so
    /// `Bundle.main` finds it there. A plain `swift build`/`swift run` has no
    /// .app bundle at all — for that case SwiftPM generates a resource
    /// bundle for this target (`Bundle.module`), so fall back to it rather
    /// than silently rendering no sprite.
    private func loadAssets() {
        let decoded: AgentAnimationData
        let image: CGImage
        if let cached = Self.cachedAssets[character] {
            decoded = cached.data
            image = cached.sheet
        } else {
            let name = character.rawValue
            guard
                let jsonURL = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Characters")
                    ?? Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Characters"),
                let spriteURL = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Characters")
                    ?? Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "Characters"),
                let json = try? Data(contentsOf: jsonURL),
                let loadedData = try? JSONDecoder().decode(AgentAnimationData.self, from: json),
                let source = CGImageSourceCreateWithURL(spriteURL as CFURL, nil),
                let loadedImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else {
                return
            }
            decoded = loadedData
            image = loadedImage
            Self.cachedAssets[character] = (decoded, image)
        }

        data = decoded
        sheet = image
        renderRestPose()
    }

    private func play(_ requestedMood: ClippyMood, returnTo: ClippyMood? = nil) {
        playbackTask?.cancel()
        playbackGeneration &+= 1
        let generation = playbackGeneration
        mood = requestedMood

        playbackTask = Task { [weak self] in
            guard let self else { return }
            var activeMood = requestedMood

            while !Task.isCancelled {
                guard generation == self.playbackGeneration else { return }
                guard let animation = self.pickAnimation(for: activeMood) else { return }
                self.currentAnimation = animation.name
                ChatViewModel.timingLog.debug("sprite: \(String(describing: activeMood), privacy: .public) -> \(animation.name, privacy: .public)")

                for frame in animation.value.frames {
                    guard !Task.isCancelled, generation == self.playbackGeneration else { return }
                    self.render(frame)
                    let milliseconds = max(frame.duration, 16)
                    try? await Task.sleep(for: .milliseconds(milliseconds))
                }
                // An animation with no frames (malformed data, or a mood
                // whose every candidate name is missing from the JSON) would
                // otherwise loop this outer `while` with no sleep at all —
                // a tight busy-spin pinning a core with nothing to show for it.
                if animation.value.frames.isEmpty {
                    try? await Task.sleep(for: .milliseconds(200))
                }

                if let returnTo {
                    guard generation == self.playbackGeneration else { return }
                    activeMood = returnTo
                    self.mood = returnTo
                }
                if activeMood == .idle {
                    guard generation == self.playbackGeneration else { return }
                    self.renderRestPose()
                    try? await Task.sleep(for: Self.idlePause)
                }
            }
        }
    }

    private func pickAnimation(for mood: ClippyMood) -> (name: String, value: AgentAnimation)? {
        guard let animations = data?.animations else { return nil }
        var candidates = mood.animationNames
        if mood == .idle, let lingering = lingeringFeeling, lingering.feeling != .neutral,
           ContinuousClock.now - lingering.at < Self.lingerDuration,
           Int.random(in: 0..<3) == 0 {
            candidates = ClippyMood.reactions(for: lingering.feeling)
        }
        let available = candidates.filter { animations[$0] != nil }
        let preferred: String?
        if case .pointing = mood { preferred = available.first } else { preferred = available.randomElement() }
        guard let name = preferred, let animation = animations[name] else {
            guard let fallback = animations["RestPose"] else { return nil }
            return ("RestPose", fallback)
        }
        return (name, animation)
    }

    private func renderRestPose() {
        if let rest = data?.animations["RestPose"]?.frames.first { render(rest) }
    }

    private func render(_ animationFrame: AgentFrame) {
        guard
            let sheet,
            let data,
            data.framesize.count >= 2,
            let point = animationFrame.images?.first,
            point.count >= 2
        else { return }

        let width = data.framesize[0]
        let height = data.framesize[1]
        let rect = CGRect(x: point[0], y: point[1], width: width, height: height)
        frame = sheet.cropping(to: rect)
    }
}

struct AnimatedClippyView: View {
    let mood: ClippyMood
    var showsStatus = false

    @EnvironmentObject private var viewModel: ChatViewModel
    @StateObject private var controller = ClippyAnimationController(character: .persisted)

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let frame = controller.frame {
                    Image(decorative: frame, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                } else {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .scaledToFit()
                }
            }
            .accessibilityLabel("Animated \(controller.character.title)")

            if showsStatus {
                Text(controller.currentAnimation)
                    .font(.system(size: 8, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .onAppear { controller.start() }
        .onChange(of: mood) { _, newMood in
            controller.setMood(newMood)
        }
        .onChange(of: viewModel.character) { _, newCharacter in
            controller.setCharacter(newCharacter)
        }
    }
}

struct ClippyPortrait: View {
    var body: some View {
        StaticClippyView()
            .frame(width: 34, height: 27)
    }
}

struct StaticClippyView: View {
    @EnvironmentObject private var viewModel: ChatViewModel
    @StateObject private var controller = ClippyAnimationController(character: .persisted)

    var body: some View {
        Group {
            if let frame = controller.frame {
                Image(decorative: frame, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .scaledToFit()
            }
        }
        .accessibilityLabel(controller.character.title)
        .onChange(of: viewModel.character) { _, newCharacter in
            controller.setCharacter(newCharacter)
        }
    }
}
