<div align="center">
  <img src="Resources/ClippyIcon.png" width="110" alt="Clippy icon" />

  # Clippy for macOS

  ### Open-source alternative to OpenAI Skydive — in authentic Windows 98 style.

  **Talk, it sees your screen and clicks.** A pure-Swift macOS voice and computer-use agent with zero Python runtime, on-device speech recognition, streaming actions, and any AI model you choose.

  [![Download](https://img.shields.io/github/v/release/Ar9av/clippy?label=Download%20the%20DMG&style=for-the-badge&color=0b7285)](https://github.com/Ar9av/clippy/releases/latest)

  ![platform](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
  ![swift](https://img.shields.io/badge/swift-5.10-F05138?logo=swift&logoColor=white)
  ![universal](https://img.shields.io/badge/binary-Apple%20Silicon%20%2B%20Intel-blue)
  [![license](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
  [![CI](https://github.com/Ar9av/clippy/actions/workflows/ci.yml/badge.svg)](https://github.com/Ar9av/clippy/actions/workflows/ci.yml)
  ![safety eval](https://img.shields.io/badge/safety%20eval-12%2F12-brightgreen)

  <br />

  <img src="Resources/clippy-on-desktop.jpg" width="840" alt="Clippy floating over its own GitHub repository with its live Listening mic badge and Windows 98 speech bubble" />

  <sub><i>Clippy live on macOS — listening continuously, reading the screen, and replying in its 5-second Win98 speech bubble.</i></sub>
</div>

---

## Why Clippy?

| | Clippy | OpenAI Skydive |
|---|---|---|
| **Open source** | Yes, MIT | No |
| **Models** | Any: OpenAI, Anthropic, Gemini, OpenRouter, DeepSeek, Ollama/LM Studio, Claude Code, Codex | OpenAI only |
| **Voice** | Always-on (`Right ⌘`) + Push-to-Talk, 100% on-device (Parakeet v3 / Whisper / Apple Speech) | Cloud only |
| **Runtime** | Single native Swift `.app` (Apple Silicon + Intel) | Proprietary |
| **UI** | Authentic Windows 98 (10 classic Office mascots) | Modern |
| **Price** | Free — pay only your API usage, or `$0` with local models | ChatGPT Pro |

<p align="center">
  <img src="Resources/clippy-chat-win98.jpg" width="400" alt="Clippy Windows 98 chat window with mode bar, live mic toggle, and screen stream status" />
  <img src="Resources/clippy-settings-win98.jpg" width="400" alt="Clippy Windows 98 Settings dialog" />
</p>

## Highlights

- **Zero-LLM instant commands (`< 1 ms`)**: `"scroll down"`, `"a little more"`, `"next tab"`, `"zoom in"`, `"open Safari"`, `"open github.com"`, `"click"`, `"type hello"`, `"press cmd+t"`, `"can you hear me?"` run locally with no model call and no API key.
- **Command box (`⌥⇧Space`)**: Ask Clippy something from any app, or use the paperclip in the menu bar.
- **Starts before you finish talking (OpenAI only)**: when you pause while asking for something on screen, the words so far and a screenshot go to OpenAI. The reply is held until your finished words match, and OpenAI's decision model drops it early if the request isn't complete. Turn it off in Settings.
- **Notes for one app**: preferences sent to the model only while you use that app.
- **Always-on mic (`Right ⌘`)**: Tap **Right Command** from any app (or click the floating Win98 LED mic badge) to toggle hands-free continuous listening powered by adaptive `EnergyVAD` + on-device **Parakeet v3** (Neural Engine), **Whisper**, or **Apple Speech**.
- **Continuous screen stream + line-by-line SSE**: 4 FPS change-gated `ScreenCaptureKit` capture (`256×160` luma `FrameGate`), `#1..#N` AX control indexing, and streaming one-command-per-line execution — actions dispatch as tokens arrive, with zero "Run plan" interruptions.
- **Four execution modes**:
  - **Drive** *(default)* — drives real mouse and keyboard; touching either immediately hands control back to you.
  - **Background** — acts via Accessibility & AX menu shortcuts without moving your pointer.
  - **Dry-run** — previews where Clippy would act on a click-through overlay without posting input.
  - **Guide** — explains and draws click-through Win98 callouts (`point`, `circle`, `arrow`, `highlight`), refusing every acting command.
- **Action-driven mascots & 5s speech bubble**: Pick from 10 classic Office assistants (Clippy, Rocky, Merlin, Bonzi, Peedy, Rover, etc.) that animate to match what they're doing and pop open a 5-second Win98 speech bubble on replies.
- **Local JSONL action logs**: Every action, voice utterance, safety verdict, and timing (`durationMs`) is logged locally to `~/Library/Application Support/Clippy/logs/` (one-click **Open Logs…** in Settings).

## Safety & Guardrails

- **Esc twice** within 1 second stops everything from any app, as does saying "stop" with the mic on; touching the mouse or keyboard pauses Drive/Dry-run immediately.
- **Fail-closed Prismor policy** ([`Resources/prismor-policy.yaml`](Resources/prismor-policy.yaml)): Refuses or confirms before irreversible actions — Send, Submit, Buy, Pay, Delete, Quit/Close, and every password/secure field. An optional full bypass (off by default, reset on quit) skips the confirmations, but not the refusals or the always-on mic's confirmations.
- **Private App Mode**: Restrict capture and automation to a single app in Settings — fails closed if that app isn't running, and always masks focused password fields.

## Install

1. **[Download the latest universal DMG](https://github.com/Ar9av/clippy/releases/latest)** (macOS 14+, Apple Silicon + Intel).
2. Drag **Clippy** to Applications and open it (first launch: right-click ▸ **Open**).
3. Grant **Screen Recording**, **Accessibility**, **Microphone**, and **Input Monitoring** in **System Settings → Privacy & Security**.
4. Pick a model in Settings (`⌘,`): **OpenAI**, **Anthropic**, **Google Gemini**, **OpenRouter**, **DeepSeek**, **Claude Code / Codex CLI**, or a **Local Model** (Ollama / LM Studio).

## Build from source

Requires macOS 14+, Xcode Command Line Tools, and Swift 5.10+:

```bash
swift test                       # 404 unit tests
swift run clippy-eval --offline  # 12/12 safety eval suite
./scripts/build-dmg.sh           # builds build/Clippy-macOS-universal.dmg
```

## License

MIT. See [LICENSE](LICENSE). Fast voice/screen engine architecture inspired by [Freefall](https://github.com/walidboulanouar/freefall) (MIT).
