import AppKit
import ApplicationServices
import ClippyCore
import Foundation

/// Listen-only global input monitor providing Freefall's Esc-twice kill switch
/// and Drive/Dry-run user-takeover detection.
/// Events posted by Clippy carry `InjectedEventTag.value` in
/// `kCGEventSourceUserData` and are ignored so Clippy never interrupts itself.
@MainActor
final class GlobalSafetyMonitor {
    private let killSwitch = SafetyKillSwitch()
    private(set) var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var localKeyMonitor: Any?

    var isAgentBusy: () -> Bool = { false }
    var currentMode: () -> ExecutionMode = { .drive }
    var onDecision: ((InterruptDecision) -> Void)?
    /// Global shortcut `Right ⌘` (tap Right Command alone) toggles always-on listening from any app.
    var onToggleContinuousListening: (() -> Void)?

    private var rightCommandDown = false
    private var rightCommandInterrupted = false

    var tolerance: PointerTolerance {
        get { killSwitch.tolerance }
        set { killSwitch.tolerance = newValue }
    }

    /// The tap holds a plain pointer to this object, and the run loop keeps the
    /// tap alive, so the next key or mouse event would land in freed memory.
    deinit {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        if let eventTap { CFMachPortInvalidate(eventTap) }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
    }

    func start() {
        stop()

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        if let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<GlobalSafetyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                monitor.handleTapEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) {
            eventTap = tap
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            return
        }

        // Fallback when Input Monitoring isn't granted yet: still catch Esc and Right ⌘ in-app.
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if event.type == .flagsChanged {
                self.handleRightCommandFlags(keyCode: Int64(event.keyCode), commandDown: event.modifierFlags.contains(.command), otherMods: !event.modifierFlags.intersection([.option, .control, .shift]).isEmpty)
                return event
            }
            self.rightCommandInterrupted = true
            if event.keyCode == 53 { // Escape
                let decision = self.killSwitch.recordEscape(at: Date().timeIntervalSinceReferenceDate)
                if decision != .none {
                    self.onDecision?(decision)
                }
            }
            return event
        }
    }

    func stop() {
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        killSwitch.reset()
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return
        }

        // Ignore synthetic events posted by Clippy itself.
        let tag = event.getIntegerValueField(.eventSourceUserData)
        if tag == InjectedEventTag.value {
            return
        }

        let now = Date().timeIntervalSinceReferenceDate
        let busy = isAgentBusy()
        let mode = currentMode()

        let decision: InterruptDecision
        switch type {
        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let cmdDown = event.flags.contains(.maskCommand)
            let otherMods = !event.flags.intersection([.maskAlternate, .maskControl, .maskShift]).isEmpty
            handleRightCommandFlags(keyCode: keyCode, commandDown: cmdDown, otherMods: otherMods)
            return

        case .keyDown:
            rightCommandInterrupted = true
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == 53 { // Escape
                decision = killSwitch.recordEscape(at: now)
            } else {
                decision = killSwitch.recordDirectUserInput(agentBusy: busy, mode: mode)
            }

        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseDragged, .scrollWheel:
            decision = killSwitch.recordDirectUserInput(agentBusy: busy, mode: mode)

        case .mouseMoved:
            decision = killSwitch.recordMouseMove(
                to: event.location,
                at: now,
                agentBusy: busy,
                mode: mode
            )

        default:
            decision = .none
        }

        if decision != .none {
            DispatchQueue.main.async { [weak self] in
                self?.onDecision?(decision)
            }
        }
    }

    /// Tapping Right Command (`keyCode == 54`) alone toggles continuous listening
    /// without firing on chords like `R⌘+C` or `R⌘+Tab`.
    private func handleRightCommandFlags(keyCode: Int64, commandDown: Bool, otherMods: Bool) {
        if keyCode == 54 { // kVK_RightCommand
            if commandDown && !otherMods {
                rightCommandDown = true
                rightCommandInterrupted = false
            } else if !commandDown {
                let shouldToggle = rightCommandDown && !rightCommandInterrupted
                rightCommandDown = false
                rightCommandInterrupted = false
                if shouldToggle {
                    DispatchQueue.main.async { [weak self] in
                        self?.onToggleContinuousListening?()
                    }
                }
            } else {
                rightCommandInterrupted = true
            }
        } else if rightCommandDown {
            rightCommandInterrupted = true
        }
    }
}
