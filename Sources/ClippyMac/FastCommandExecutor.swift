import AppKit
import ApplicationServices
import ClippyCore
import Foundation

/// High-speed executor for `FreefallCommand` across all 4 `ExecutionMode`s:
/// Dry-run, Background (AX-first / `CGEventPostToPid`), Drive (tagged HID
/// `CGEventPost`), and Guide (Win98 overlay annotations only).
@MainActor
final class FastCommandExecutor {
    private let screenAwareness: ScreenAwarenessService
    private let typingService: ScreenTypingService
    private let guideOverlay: GuideOverlayController
    let appTools = AppTools()
    private var liveAXElements: [Int: AXUIElement] = [:]
    /// The web page in the last scan, if any.
    private var webArea: AXUIElement?
    private var askedForContent: Set<Int32> = []
    /// Reading a slow app's controls stops here; what is nearest the window was read first.
    private static let scanBudget: TimeInterval = 0.7

    init(
        screenAwareness: ScreenAwarenessService,
        typingService: ScreenTypingService,
        guideOverlay: GuideOverlayController
    ) {
        self.screenAwareness = screenAwareness
        self.typingService = typingService
        self.guideOverlay = guideOverlay
    }

    typealias Scan = (table: IndexedElementTable, appName: String, windowTitle: String, pid: Int32)

    /// Captures a fast, prioritized `#1..#N` AX element table for the frontmost
    /// external app (or `privateAppBundleID` if set) and keeps live `AXUIElement`
    /// handles so `press #N` / `type #N` execute in Background mode without
    /// moving the user's pointer.
    func buildElementTable(
        generation: Int,
        privateAppBundleID: String? = nil
    ) -> Scan {
        liveAXElements.removeAll()
        webArea = nil

        let targetApp = ScreenAwarenessService.shared.commandTarget(privateAppBundleID: privateAppBundleID)

        guard let app = targetApp, AXIsProcessTrusted() else {
            let name = targetApp?.localizedName ?? ""
            let pid = targetApp?.processIdentifier ?? 0
            return (
                IndexedElementTable(generation: generation, appName: name, pid: pid, elements: []),
                name,
                "",
                pid
            )
        }

        let appName = app.localizedName ?? ""
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)

        var windowTitle = ""
        var windowFrame: CGRect?
        var focusedWindowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
           let winRef = focusedWindowRef {
            windowFrame = axFrame(of: winRef as! AXUIElement)
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(winRef as! AXUIElement, kAXTitleAttribute as CFString, &titleRef) == .success,
               let t = titleRef as? String {
                windowTitle = t
            }
        }

        // Fast BFS over actionable elements (capped for sub-30ms scans)
        var collected: [(summary: ScreenElementSummary, ax: AXUIElement, overlay: Bool)] = []
        var queue: [(el: AXUIElement, overlay: Bool)] = [(appElement, false)]
        var visited = 0
        let deadline = Date().addingTimeInterval(Self.scanBudget)
        let maxVisited = 1200

        let actionableRoles: Set<String> = [
            "AXButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
            "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
            "AXMenuItem", "AXLink", "AXTab", "AXSlider", "AXDisclosureTriangle",
            "AXCell", "AXRow"
        ]
        let overlayRoles: Set<String> = ["AXMenu", "AXPopover", "AXSheet", "AXDialog"]

        while visited < queue.count && visited < maxVisited && collected.count < 220 && Date() < deadline {
            let current = queue[visited]
            visited += 1

            // Every call is a round trip to the app, so ask for things together.
            let node = axValues(of: current.el, [kAXRoleAttribute, kAXChildrenAttribute])
            let rawRole = node[0] as? String ?? ""
            if rawRole == "AXWebArea", webArea == nil { webArea = current.el }
            let isOverlay = current.overlay || overlayRoles.contains(rawRole)

            if actionableRoles.contains(rawRole) {
                let details = axValues(of: current.el, [
                    kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute, kAXFocusedAttribute, kAXSubroleAttribute,
                    kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute
                ])
                if let frame = Self.rect(position: details[0], size: details[1]), frame.width >= 4, frame.height >= 4 {
                    let enabled = details[2] as? Bool ?? true
                    let focused = details[3] as? Bool ?? false
                    // Native password fields are an AXTextField with a secure subrole.
                    let secure = AutomationSafety.isSecureField(
                        role: rawRole, subrole: details[4] as? String ?? ""
                    )
                    let cleanRole = secure ? "SecureTextField" : rawRole.replacingOccurrences(of: "AX", with: "")
                    let label = Self.firstName(in: details[5...]) ?? cleanRole
                    let value = secure ? nil : axString(of: current.el, attr: kAXValueAttribute as CFString)
                    let summary = ScreenElementSummary(
                        id: UUID(),
                        label: label,
                        role: cleanRole,
                        frame: frame,
                        enabled: enabled,
                        value: value,
                        checked: nil,
                        focused: focused
                    )
                    collected.append((summary, current.el, isOverlay))
                }
            }

            if let children = node[1] as? [AXUIElement] {
                // A closed menu has no size. Its items can't be used, and there
                // are enough of them to crowd out the page.
                if rawRole == "AXMenu", axFrame(of: current.el)?.isEmpty ?? true { continue }
                for child in children.prefix(80) {
                    queue.append((child, isOverlay))
                }
            }
        }

        func isInView(_ frame: CGRect) -> Bool { windowFrame?.intersects(frame) ?? true }
        // Prioritize overlay controls, then what is in view, then focused/editable/named controls, in reading order
        let ranked = collected.sorted { a, b in
            if a.overlay != b.overlay { return a.overlay }
            // What the user can see comes before what is scrolled away.
            let seenA = isInView(a.summary.frame), seenB = isInView(b.summary.frame)
            if seenA != seenB { return seenA }
            let rowA = Int(a.summary.frame.midY / 24)
            let rowB = Int(b.summary.frame.midY / 24)
            if rowA != rowB { return rowA < rowB }
            return a.summary.frame.midX < b.summary.frame.midX
        }.prefix(150)

        var indexed: [IndexedElement] = []
        for (offset, item) in ranked.enumerated() {
            let num = offset + 1
            liveAXElements[num] = item.ax
            let secure = AutomationSafety.isSecureField(role: "AX" + item.summary.role, subrole: "")
            indexed.append(IndexedElement(
                id: num,
                label: item.summary.label,
                role: item.summary.role,
                frame: item.summary.frame,
                enabled: item.summary.enabled,
                value: secure ? nil : item.summary.value,
                checked: item.summary.checked,
                focused: item.summary.focused,
                isSecure: secure,
                isInOverlayLayer: item.overlay,
                pid: pid
            ))
        }

        let table = IndexedElementTable(
            generation: generation,
            appName: appName,
            pid: pid,
            elements: indexed
        )
        return (table, appName, windowTitle, pid)
    }

    /// Electron apps list the controls inside their windows only once asked.
    /// True when this app was just asked, and so needs a moment before a scan.
    func askForContent(pid: Int32) -> Bool {
        guard pid > 0, askedForContent.insert(pid).inserted else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        let attribute = "AXManualAccessibility" as CFString
        if axBool(of: app, attr: attribute) == true { return false }
        return AXUIElementSetAttributeValue(app, attribute, kCFBooleanTrue) == .success
    }

    /// Whether the page in the last scan says it is still loading.
    func isPageLoading() -> Bool {
        guard let webArea else { return false }
        AXUIElementSetMessagingTimeout(webArea, 0.1)
        return axBool(of: webArea, attr: "AXLoaded" as CFString) == false
    }

    /// Where `command` will land, in global top-left points. Nil when it has
    /// no place on screen (typing, key chords, opening an app).
    nonisolated static func targetRect(
        for command: FreefallCommand,
        table: IndexedElementTable?,
        frameSize: CGSize,
        displayFrame: CGRect
    ) -> CGRect? {
        func around(_ x: Double, _ y: Double) -> CGRect {
            let point = screenPoint(x, y, frameSize: frameSize, displayFrame: displayFrame)
            return CGRect(x: point.x - 12, y: point.y - 12, width: 24, height: 24)
        }
        switch command {
        case .click(let x, let y, _, _), .doubleClick(let x, let y), .move(let x, let y), .scroll(let x, let y, _, _):
            return around(x, y)
        case .drag(let x1, let y1, let x2, let y2):
            return around(x1, y1).union(around(x2, y2))
        case .pressElement(let index), .focusElement(let index), .typeElement(let index, _):
            guard let element = table?.element(index) else { return nil }
            // Clicks go to the centre, and nothing fits beside a whole editor.
            if element.frame.width > 400 || element.frame.height > 200 {
                return CGRect(x: element.center.x - 20, y: element.center.y - 20, width: 40, height: 40)
            }
            return element.frame
        default:
            return nil
        }
    }

    /// Names what a coordinate click would press, read at the moment of the
    /// click because earlier steps may have changed the screen. `table` fills
    /// in for apps that answer with a bare container, as Chromium often does;
    /// pass nil once it may be out of date.
    func clickTarget(
        for command: FreefallCommand, mode: ExecutionMode, pid: Int32, table: IndexedElementTable?,
        frameSize: CGSize, displayFrame: CGRect
    ) -> ClickTarget? {
        let point: CGPoint
        var toApp = false
        switch command {
        case .click(let x, let y, _, _):
            point = Self.screenPoint(x, y, frameSize: frameSize, displayFrame: displayFrame)
            toApp = mode == .background && pid > 0 // Posted to that app, whatever covers it.
        case .doubleClick(let x, let y), .drag(let x, let y, _, _):
            point = Self.screenPoint(x, y, frameSize: frameSize, displayFrame: displayFrame)
        default:
            return nil
        }

        func hit(_ root: AXUIElement) -> AXUIElement? {
            var element: AXUIElement?
            AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &element)
            return element
        }
        var found = hit(toApp ? AXUIElementCreateApplication(pid) : AXUIElementCreateSystemWide())
        var owner: pid_t = 0
        if let found { AXUIElementGetPid(found, &owner) }
        if owner == ProcessInfo.processInfo.processIdentifier, pid > 0 {
            found = hit(AXUIElementCreateApplication(pid)) // Clippy steps aside before clicking.
        }

        let fields: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSlider", "AXScrollBar"]
        let controls: Set<String> = [
            "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXMenuItem",
            "AXMenuBarItem", "AXLink", "AXTab", "AXDisclosureTriangle", "AXDockItem", "AXCell", "AXRow"
        ]
        let containers: Set<String> = ["AXWindow", "AXSheet", "AXWebArea", "AXScrollArea", "AXApplication"]
        var target = ClickTarget(labels: [], isIdentified: false)
        for depth in 0..<8 {
            guard let element = found else { break }
            AXUIElementSetMessagingTimeout(element, 0.25)
            let role = axString(of: element, attr: kAXRoleAttribute as CFString) ?? ""
            let subrole = axString(of: element, attr: kAXSubroleAttribute as CFString) ?? ""
            if AutomationSafety.isSecureField(role: role, subrole: subrole) {
                return ClickTarget(labels: [], isIdentified: true, isSecure: true)
            }
            // Clicking into a field only places the cursor, whatever it says.
            if fields.contains(role) { return ClickTarget(labels: [], isIdentified: true) }
            if containers.contains(role) { break }

            var names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                .compactMap { axString(of: element, attr: $0 as CFString) }
            if role == "AXStaticText", let text = axString(of: element, attr: kAXValueAttribute as CFString) {
                names.append(text)
            }
            if names.isEmpty, controls.contains(role) { // A file row's name is on the text inside it.
                var children: CFTypeRef?
                AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
                for child in (children as? [AXUIElement] ?? []).prefix(8) {
                    let childRole = axString(of: child, attr: kAXRoleAttribute as CFString)
                    guard childRole == "AXStaticText" || childRole == "AXTextField",
                          let text = axString(of: child, attr: kAXValueAttribute as CFString) else { continue }
                    names.append(text)
                }
            }
            names = names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !names.isEmpty, depth == 0 || controls.contains(role) { target.isIdentified = true }
            // A paragraph that mentions sending is not a Send button.
            target.labels += names.filter { $0.count <= 80 }
            if controls.contains(role) { break }

            var parent: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent)
            found = parent.map { $0 as! AXUIElement }
        }
        if let listed = table?.smallestElement(at: point) {
            if listed.isSecure { return ClickTarget(labels: [], isIdentified: true, isSecure: true) }
            if listed.label != listed.role {
                target.isIdentified = true
                target.labels.append(listed.label)
            }
        }
        return target
    }

    /// Whether Return would go to a search field or a browser's address bar,
    /// where it only searches or navigates.
    func returnOnlySearches(for command: FreefallCommand, mode: ExecutionMode, pid: Int32) async -> Bool {
        guard case .press(let chord) = command, CommandSafetyGate.isSubmittingReturn(chord) else { return false }
        // An earlier click in this turn may still be moving the focus.
        try? await Task.sleep(for: .milliseconds(100))
        var receiver = pid
        if mode != .background, let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
           front != ProcessInfo.processInfo.processIdentifier {
            receiver = front // Real keys go to the active app.
        }
        guard receiver > 0 else { return false }
        let app = AXUIElementCreateApplication(receiver)
        AXUIElementSetMessagingTimeout(app, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused else { return false }
        let field = focused as! AXUIElement
        AXUIElementSetMessagingTimeout(field, 0.25)
        if axString(of: field, attr: kAXRoleAttribute as CFString) == "AXSearchField"
            || axString(of: field, attr: kAXSubroleAttribute as CFString) == "AXSearchField" { return true }
        // Web search boxes, YouTube's included, are ordinary fields named "Search".
        if ["AXTextField", "AXComboBox"].contains(axString(of: field, attr: kAXRoleAttribute as CFString) ?? ""),
           AutomationSafety.isSearchBox(named: axLabel(of: field) ?? "") { return true }
        return AutomationSafety.isSafeAddressBarSubmit(
            target: axLabel(of: field) ?? "",
            text: axString(of: field, attr: kAXValueAttribute as CFString) ?? ""
        )
    }

    /// Everything multi-line text might land in, by name, so a terminal among
    /// them is noticed. Empty for anything else.
    func typingDestinations(for command: FreefallCommand, mode: ExecutionMode, pid: Int32) -> [String] {
        switch command {
        case .type(let text), .typeElement(_, let text):
            guard text.contains(where: \.isNewline) else { return [] }
        default:
            return []
        }
        var apps = [NSRunningApplication(processIdentifier: pid)]
        var names: [String?] = []
        if mode != .background { // Real typing goes to the last field used, or the active app.
            apps.append(NSWorkspace.shared.frontmostApplication)
            names.append(typingService.targetDescription)
        }
        for app in apps.compactMap({ $0 }) where app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            names += [app.localizedName, app.bundleIdentifier]
            // An editor's own terminal pane says so in its label.
            let element = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(element, 0.25)
            var focused: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXFocusedUIElementAttribute as CFString, &focused)
            if let focused { names.append(axLabel(of: focused as! AXUIElement)) }
        }
        return names.compactMap { $0 }
    }

    private nonisolated static func screenPoint(
        _ x: Double, _ y: Double, frameSize: CGSize, displayFrame: CGRect
    ) -> CGPoint {
        let sx = frameSize.width > 0 ? displayFrame.width / frameSize.width : 1.0
        let sy = frameSize.height > 0 ? displayFrame.height / frameSize.height : 1.0
        return CGPoint(
            x: displayFrame.origin.x + CGFloat(x) * sx,
            y: displayFrame.origin.y + CGFloat(y) * sy
        )
    }

    /// Drive mode presses real keys, which go to whichever app is active.
    /// That is Clippy itself when the command was typed into Clippy.
    private func leaveClippy(for pid: Int32?) async {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier
                == ProcessInfo.processInfo.processIdentifier,
              let pid, let app = NSRunningApplication(processIdentifier: pid) else { return }
        NSApp.yieldActivation(to: app)
        app.activate()
        for _ in 0..<10 where !app.isActive {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    /// Executes a single validated `FreefallCommand` under `mode`.
    func execute(
        _ command: FreefallCommand,
        mode: ExecutionMode,
        table: IndexedElementTable?,
        frameSize: CGSize,
        displayFrame: CGRect
    ) async throws -> String {
        func screenPoint(px x: Double, py y: Double) -> CGPoint {
            Self.screenPoint(x, y, frameSize: frameSize, displayFrame: displayFrame)
        }

        // Overlay / non-acting commands run identically in every mode
        switch command {
        case .say(let text):
            return text
        case .done(let summary):
            return summary.isEmpty ? "Done." : summary
        case .wait(let ms):
            try await Task.sleep(for: .milliseconds(ms))
            return "Waited \(ms)ms."
        case .app(let call) where call.isRead:
            return try await appTools.run(call)
        case .clearOverlay:
            guideOverlay.clear()
            return "Cleared overlay."
        case .point(let x, let y, let label):
            let pt = screenPoint(px: x, py: y)
            guideOverlay.add(.circle(center: pt, radius: 22))
            if let label, !label.isEmpty {
                guideOverlay.add(.label(point: pt, text: label))
            }
            return command.displaySummary
        case .pointElement(let index, let label):
            if let el = table?.element(index) {
                guideOverlay.add(.highlight(rect: el.frame))
                guideOverlay.add(.label(point: el.center, text: label ?? el.label))
            }
            return command.displaySummary
        case .circle(let x, let y, let r):
            guideOverlay.add(.circle(center: screenPoint(px: x, py: y), radius: CGFloat(r)))
            return command.displaySummary
        case .arrow(let x1, let y1, let x2, let y2):
            guideOverlay.add(.arrow(start: screenPoint(px: x1, py: y1), end: screenPoint(px: x2, py: y2)))
            return command.displaySummary
        case .highlight(let x, let y, let w, let h):
            let p1 = screenPoint(px: x, py: y)
            let p2 = screenPoint(px: x + w, py: y + h)
            guideOverlay.add(.highlight(rect: CGRect(x: p1.x, y: p1.y, width: max(8, p2.x - p1.x), height: max(8, p2.y - p1.y))))
            return command.displaySummary
        default:
            break
        }

        // Guide mode refuses all acting commands
        guard mode.allowsActing else {
            throw ScreenAwarenessError.unsafeAction("Guide mode does not perform acting commands")
        }

        // Dry-run previews where Clippy would act on the overlay and posts nothing
        if mode == .dryRun {
            switch command {
            case .click(let x, let y, _, _), .doubleClick(let x, let y), .move(let x, let y):
                let pt = screenPoint(px: x, py: y)
                guideOverlay.add(.circle(center: pt, radius: 18), autoClearAfter: 5)
                guideOverlay.add(.label(point: pt, text: "Dry-run: \(command.displaySummary)"), autoClearAfter: 5)
            case .pressElement(let idx), .focusElement(let idx), .typeElement(let idx, _):
                if let el = table?.element(idx) {
                    guideOverlay.add(.highlight(rect: el.frame), autoClearAfter: 5)
                    guideOverlay.add(.label(point: el.center, text: "Dry-run: \(command.displaySummary)"), autoClearAfter: 5)
                }
            default:
                break
            }
            return "[Dry-run] \(command.displaySummary)"
        }

        // Acting modes: .background and .drive
        switch command {
        case .app(let call):
            return try await appTools.run(call)

        case .open(let target):
            return try openTarget(target, bringForward: mode == .drive)

        case .pressElement(let index):
            guard let el = table?.element(index) else {
                throw ScreenAwarenessError.targetNotFound("#\(index)")
            }
            if let ax = liveAXElements[index] {
                // Re-verify element didn't shift before pressing
                if IndexedElementTable.hasElementChanged(
                    expected: el,
                    liveRole: axString(of: ax, attr: kAXRoleAttribute as CFString),
                    liveLabel: axLabel(of: ax),
                    liveFrame: axFrame(of: ax),
                    livePID: el.pid
                ) {
                    throw ScreenAwarenessError.targetUnavailable
                }
                // Chrome answers "success" for a press the element doesn't
                // offer, as on YouTube's video links, and then does nothing.
                if offersPress(ax), AXUIElementPerformAction(ax, kAXPressAction as CFString) == .success {
                    return "Pressed “\(el.label)”."
                }
                try Task.checkCancellation()
                if ["Link", "Button"].contains(el.role), await focusAndPressReturn(ax, pid: el.pid) {
                    return "Pressed “\(el.label)”."
                }
            }
            if mode == .drive {
                postTaggedClick(at: el.center, button: .left, count: 1)
                return "Clicked “\(el.label)”."
            }
            // Background fallback: post click directly to PID without moving cursor
            postClickToPID(el.pid, at: el.center)
            return "Pressed “\(el.label)” in background."

        case .focusElement(let index):
            guard let el = table?.element(index), let ax = liveAXElements[index] else {
                throw ScreenAwarenessError.targetNotFound("#\(index)")
            }
            AXUIElementSetAttributeValue(ax, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return "Focused “\(el.label)”."

        case .typeElement(let index, let text):
            guard let el = table?.element(index) else {
                throw ScreenAwarenessError.targetNotFound("#\(index)")
            }
            if let ax = liveAXElements[index] {
                AXUIElementSetAttributeValue(ax, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                for attribute in [kAXValueAttribute, kAXSelectedTextAttribute] {
                    switch await write(text, to: attribute, of: ax) {
                    case .landed: return "Typed into “\(el.label)”."
                    case .unknown: return "Typed into “\(el.label)”, but it doesn't say what it contains, so check it."
                    case .alreadyThere: return "“\(el.label)” already contains exactly that, so nothing was typed."
                    case .ignored: continue
                    }
                }
                try Task.checkCancellation()
            }
            if mode == .drive {
                postTaggedClick(at: el.center, button: .left, count: 1)
                try await Task.sleep(for: .milliseconds(80))
                try await typingService.insert(text)
                return "Typed into “\(el.label)”."
            }
            throw ScreenAwarenessError.textNotAccepted(el.label)

        case .type(let text):
            if mode == .background {
                guard let pid = table?.pid, pid > 0 else {
                    throw ScreenAwarenessError.noExternalApp
                }
                guard await typeInBackground(text, targetPID: pid) else {
                    throw ScreenAwarenessError.textNotAccepted(table?.appName ?? "target app")
                }
                return "Typed “\(text)” in \(table?.appName ?? "target app")."
            }
            try await typingService.insert(text)
            return "Typed “\(text)”."

        case .press(let chord):
            if mode == .background {
                guard let pid = table?.pid, pid > 0 else {
                    throw ScreenAwarenessError.noExternalApp
                }
                if triggerMenuShortcutInBackground(chord: chord, targetPID: pid) {
                    return "Pressed \(chord) in \(table?.appName ?? "target app")."
                }
                postKeyChord(chord, targetPID: pid)
                return "Pressed \(chord) in \(table?.appName ?? "target app")."
            }
            await leaveClippy(for: table?.pid)
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier
                    != ProcessInfo.processInfo.processIdentifier else {
                throw ScreenAwarenessError.noExternalApp
            }
            try Task.checkCancellation()
            postKeyChord(chord, targetPID: nil)
            return "Pressed \(chord)."

        case .move(let x, let y):
            guard mode == .drive else { return "Skipped pointer move in Background mode." }
            let pt = screenPoint(px: x, py: y)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                ev.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
                ev.post(tap: .cghidEventTap)
            }
            return "Moved pointer."

        case .click(let x, let y, let button, let count):
            let pt = screenPoint(px: x, py: y)
            if mode == .background, let pid = table?.pid, pid > 0 {
                postClickToPID(pid, at: pt)
                return "Clicked in background."
            }
            postTaggedClick(at: pt, button: button, count: count)
            return command.displaySummary

        case .doubleClick(let x, let y):
            let pt = screenPoint(px: x, py: y)
            postTaggedClick(at: pt, button: .left, count: 2)
            return command.displaySummary

        case .drag(let x1, let y1, let x2, let y2):
            let p1 = screenPoint(px: x1, py: y1)
            let p2 = screenPoint(px: x2, py: y2)
            await postTaggedDrag(from: p1, to: p2)
            return command.displaySummary

        case .scroll(let x, let y, let dx, let dy):
            let pt = screenPoint(px: x, py: y)
            postTaggedScroll(at: pt, dx: dx, dy: dy)
            return command.displaySummary

        default:
            return command.displaySummary
        }
    }

    // MARK: - Open App / Folder / URL

    private func openTarget(_ target: String, bringForward: Bool) throws -> String {
        let lower = target.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:"),
           let url = URL(string: target) {
            NSWorkspace.shared.open(url)
            return "Opened \(target)."
        }

        // Common folders (Downloads, Desktop, Documents, Applications)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folderMap: [String: URL] = [
            "downloads": home.appendingPathComponent("Downloads"),
            "desktop": home.appendingPathComponent("Desktop"),
            "documents": home.appendingPathComponent("Documents"),
            "home": home
        ]
        if let folderURL = folderMap[lower] {
            NSWorkspace.shared.open(folderURL)
            return "Opened \(target) folder."
        }

        // Already running app match
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName ?? "").caseInsensitiveCompare(target) == .orderedSame
        }) {
            let name = running.localizedName ?? target
            if bringForward {
                running.activate(options: [.activateAllWindows])
                return "Switched to \(name)."
            } else {
                if running.isHidden {
                    running.unhide()
                }
                return "\(name) is already running (Background mode kept your focus)."
            }
        }

        // Launch installed application by name
        let searchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities", home.appendingPathComponent("Applications").path]
        for dir in searchDirs {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("\(target).app")
            if FileManager.default.fileExists(atPath: candidate.path) {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = bringForward
                NSWorkspace.shared.openApplication(at: candidate, configuration: config)
                return "Opened \(target)."
            }
        }

        throw ScreenAwarenessError.appNotFound(target)
    }

    // MARK: - Tagged HID & PID Input Posting

    private func postTaggedClick(at point: CGPoint, button: FreefallCommand.MouseButton, count: Int) {
        let (downType, upType, cgButton): (CGEventType, CGEventType, CGMouseButton) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
        for clickIndex in 1...max(1, count) {
            if let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: point, mouseButton: cgButton) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                down.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: point, mouseButton: cgButton) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                up.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func offersPress(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return (names as? [String] ?? []).contains(kAXPressAction)
    }

    /// Opens a web link or button from the keyboard, without the pointer.
    /// Return is sent only once the app says that very element has the focus.
    private func focusAndPressReturn(_ element: AXUIElement, pid: Int32) async -> Bool {
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(40))
            if Task.isCancelled { return false }
            var focused: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focused)
            if let focused, CFEqual(focused, element) {
                postKeyChord("return", targetPID: pid)
                return true
            }
        }
        return false
    }

    private func postClickToPID(_ pid: Int32, at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
           let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            up.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            down.postToPid(pid)
            up.postToPid(pid)
        }
    }

    /// Slow enough for apps to notice the drag start and follow it.
    private func postTaggedDrag(from p1: CGPoint, to p2: CGPoint) async {
        let steps = 15
        var last = p1
        if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p1, mouseButton: .left) {
            down.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            down.post(tap: .cghidEventTap)
        }
        for i in 1...steps {
            try? await Task.sleep(for: .milliseconds(12))
            if Task.isCancelled { break } // The button is still released below.
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(x: p1.x + (p2.x - p1.x) * t, y: p1.y + (p2.y - p1.y) * t)
            last = pt
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                drag.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
                drag.post(tap: .cghidEventTap)
            }
        }
        if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: last, mouseButton: .left) {
            up.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postTaggedScroll(at point: CGPoint, dx: Double, dy: Double) {
        if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            move.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            move.post(tap: .cghidEventTap)
        }
        // Convert pixel delta to wheel ticks (roughly 120px = 3 lines)
        let wheelY = Int32((dy / 40.0).rounded())
        let wheelX = Int32((dx / 40.0).rounded())
        if let scroll = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 2,
            wheel1: wheelY,
            wheel2: wheelX,
            wheel3: 0
        ) {
            scroll.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            scroll.post(tap: .cghidEventTap)
        }
    }

    private func postKeyChord(_ chord: String, targetPID: Int32?) {
        let parts = chord.lowercased().split(separator: "+").map(String.init)
        guard let keyPart = parts.last, let keyCode = virtualKeyCode(for: keyPart) else { return }

        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd", "command": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option", "alt": flags.insert(.maskAlternate)
            case "control", "ctrl": flags.insert(.maskControl)
            default: break
            }
        }

        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
           let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            down.flags = flags
            up.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            up.setIntegerValueField(.eventSourceUserData, value: InjectedEventTag.value)
            if let pid = targetPID, pid > 0 {
                down.postToPid(pid)
                up.postToPid(pid)
            } else {
                down.post(tap: .cghidEventTap)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    private func virtualKeyCode(for key: String) -> CGKeyCode? {
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
            "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
            "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
            "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43,
            "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
            "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "left": 123, "right": 124, "down": 125, "up": 126,
            "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
            "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
        ]
        return map[key]
    }

    // MARK: - Background AX Typing & Menu Shortcuts

    /// Types into `targetPID` purely via Accessibility without activating or
    /// touching any other app (never falls back to the frontmost app).
    private func typeInBackground(_ text: String, targetPID: Int32) async -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appEl = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(appEl, 0.35)

        // 1. Try the app's own focused UI element first
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
           let focused = focusedRef {
            let el = focused as! AXUIElement
            if await writeTextViaAX(text, into: el) {
                return true
            }
        }

        // 2. Otherwise find the first editable text area/field in the app's front/focused window
        var windowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &windowRef) != .success {
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement] {
                windowRef = windows.first
            }
        }
        guard let rootWin = windowRef else { return false }
        if let editable = findFirstEditableElement(in: rootWin as! AXUIElement) {
            return await writeTextViaAX(text, into: editable)
        }
        return false
    }

    private func writeTextViaAX(_ text: String, into element: AXUIElement) async -> Bool {
        let role = axString(of: element, attr: kAXRoleAttribute as CFString) ?? ""
        let subrole = axString(of: element, attr: kAXSubroleAttribute as CFString) ?? ""
        guard !AutomationSafety.isSecureField(role: role, subrole: subrole) else { return false }

        let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"]
        guard editableRoles.contains(role) else { return false }

        let existing = axString(of: element, attr: kAXValueAttribute as CFString) ?? ""
        if await write(text, to: kAXSelectedTextAttribute, of: element) != .ignored { return true }
        return await write(existing + text, to: kAXValueAttribute, of: element) != .ignored
    }

    enum WriteResult { case landed, ignored, unknown, alreadyThere }

    /// Writes, then reads the field back: Chrome reports success for things
    /// it did not do. Browsers apply a write a moment later, so it asks again
    /// before giving up, or the next attempt would type it twice.
    private func write(_ text: String, to attribute: String, of element: AXUIElement) async -> WriteResult {
        // Writing it again would change nothing, which looks like a write that
        // was ignored, and the next attempt would add a second copy.
        if axString(of: element, attr: attribute as CFString) == text { return .alreadyThere }
        let before = axString(of: element, attr: kAXValueAttribute as CFString)
        guard AXUIElementSetAttributeValue(element, attribute as CFString, text as CFTypeRef) == .success else { return .ignored }
        var result = WriteResult.ignored
        for attempt in 0..<8 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(40)) }
            let after = axString(of: element, attr: kAXValueAttribute as CFString)
            result = Self.writeResult(before: before, after: after)
            if result != .ignored || Task.isCancelled { break }
        }
        return result
    }

    /// A field may reformat what it is given, such as a phone number, so any
    /// change counts. Containing the text doesn't: it may have been there before.
    nonisolated static func writeResult(before: String?, after: String?) -> WriteResult {
        guard let after else { return .unknown }
        return after != before ?? "" ? .landed : .ignored
    }

    private func findFirstEditableElement(in root: AXUIElement) -> AXUIElement? {
        let editableRoles: Set<String> = ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"]
        var queue: [AXUIElement] = [root]
        var visited = 0
        while !queue.isEmpty && visited < 400 {
            let current = queue.removeFirst()
            visited += 1
            let role = axString(of: current, attr: kAXRoleAttribute as CFString) ?? ""
            if editableRoles.contains(role) {
                let subrole = axString(of: current, attr: kAXSubroleAttribute as CFString) ?? ""
                if !AutomationSafety.isSecureField(role: role, subrole: subrole) {
                    return current
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(60))
            }
        }
        return nil
    }

    /// Triggers standard menu shortcuts (cmd+a, cmd+z, cmd+c, cmd+w, cmd+f, etc.)
    /// directly via `targetPID`'s AX MenuBar so they reliably execute in
    /// Background mode without stealing focus.
    private func triggerMenuShortcutInBackground(chord: String, targetPID: Int32) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let normalized = chord.lowercased()
        let parts = normalized.split(separator: "+").map(String.init)
        guard parts.count >= 2, let key = parts.last, key.count == 1 else { return false }
        let mods = Set(parts.dropLast())
        guard mods.contains("cmd") || mods.contains("command") else { return false }

        let expectedKey = key.uppercased()
        // AXMenuItemCmdModifiers bitmask: 0 = Cmd only, 1 = Shift+Cmd, 2 = Option+Cmd, 4 = Control+Cmd
        var expectedModMask = 0
        if mods.contains("shift") { expectedModMask |= 1 }
        if mods.contains("option") || mods.contains("alt") { expectedModMask |= 2 }
        if mods.contains("control") || mods.contains("ctrl") { expectedModMask |= 4 }

        let appEl = AXUIElementCreateApplication(targetPID)
        AXUIElementSetMessagingTimeout(appEl, 0.35)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appEl, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else { return false }

        var queue: [AXUIElement] = [menuBar as! AXUIElement]
        var visited = 0
        while !queue.isEmpty && visited < 600 {
            let current = queue.removeFirst()
            visited += 1
            let role = axString(of: current, attr: kAXRoleAttribute as CFString) ?? ""
            if role == "AXMenuItem" {
                var cmdCharRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, "AXMenuItemCmdChar" as CFString, &cmdCharRef) == .success,
                   let cmdChar = cmdCharRef as? String,
                   cmdChar.uppercased() == expectedKey {
                    var modRef: CFTypeRef?
                    let modVal: Int
                    if AXUIElementCopyAttributeValue(current, "AXMenuItemCmdModifiers" as CFString, &modRef) == .success,
                       let num = modRef as? Int {
                        modVal = num
                    } else {
                        modVal = 0
                    }
                    if modVal == expectedModMask {
                        let enabled = axBool(of: current, attr: kAXEnabledAttribute as CFString) ?? true
                        if enabled && AXUIElementPerformAction(current, kAXPressAction as CFString) == .success {
                            return true
                        }
                    }
                }
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(current, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return false
    }

    // MARK: - AX Attribute Helpers

    /// Several attributes in one round trip, in order; nil where there is none.
    private func axValues(of element: AXUIElement, _ names: [String]) -> [AnyObject?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, AXCopyMultipleAttributeOptions(), &values) == .success,
              let found = values as? [AnyObject], found.count == names.count else {
            return [AnyObject?](repeating: nil, count: names.count)
        }
        return found.map { value in
            // A missing attribute comes back as an AXValue holding the error.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { return nil }
            return value
        }
    }

    private static func rect(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        AXValueGetValue(position as! AXValue, .cgPoint, &rect.origin)
        AXValueGetValue(size as! AXValue, .cgSize, &rect.size)
        return rect
    }

    private static func firstName(in values: ArraySlice<AnyObject?>) -> String? {
        values.lazy.compactMap { ($0 as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
    }

    private func axString(of element: AXUIElement, attr: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? String
    }

    private func axBool(of element: AXUIElement, attr: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr, &ref) == .success else { return nil }
        return ref as? Bool
    }

    private func axLabel(of element: AXUIElement) -> String? {
        for attr in [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute, kAXHelpAttribute] {
            if let s = axString(of: element, attr: attr as CFString)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty {
                return s
            }
        }
        return nil
    }

    private func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef else { return nil }
        var pos = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &pos)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        return CGRect(origin: pos, size: size)
    }
}
