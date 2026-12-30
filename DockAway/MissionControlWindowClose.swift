import Cocoa
import ApplicationServices
import OSLog

// The panel is visual only. A session-scoped event tap captures clicks inside
// its close button without activating DockAway or dismissing Mission Control.
@MainActor
final class MissionControlWindowClose {
    static let preferenceKey = "closeWindowsInMissionControl"
    static let keyboardPreferenceKey = "keyboardCommandsInMissionControl"
    enum Command: String { case close, minimize, quit, open }
    struct Shortcut {
        let command: Command
        let character: String
        let keyCode: Int64?
        let flags: CGEventFlags

        init?(_ entry: [String: Any]) {
            guard let action = entry["action"] as? String, let command = Command(rawValue: action),
                  let character = entry["character"] as? String, !character.isEmpty,
                  let modifiers = entry["modifiers"] as? NSNumber else { return nil }
            self.command = command
            self.character = character.lowercased()
            keyCode = (entry["keyCode"] as? NSNumber)?.int64Value
            var flags: CGEventFlags = []
            let mask = modifiers.uint32Value
            if mask & 8 == 0 { flags.insert(.maskCommand) }
            if mask & 1 != 0 { flags.insert(.maskShift) }
            if mask & 2 != 0 { flags.insert(.maskAlternate) }
            if mask & 4 != 0 { flags.insert(.maskControl) }
            self.flags = flags
        }
    }
    static func command(keyCode: Int64, character: String, flags: CGEventFlags, shortcuts: [Shortcut]) -> Command? {
        let modifiers = flags.intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl])
        let matches = shortcuts.filter {
            $0.flags == modifiers && ($0.keyCode.map { $0 == keyCode } ?? ($0.character == character.lowercased()))
        }
        if matches.count == 1 { return matches[0].command }
        if matches.isEmpty, modifiers.isEmpty, keyCode == 36 || keyCode == 76 { return .open }
        return nil
    }
    private var shortcuts: [pid_t: [Shortcut]] = [:]
    private var shortcutApplications: [pid_t: NSRunningApplication] = [:]
    private var shortcutRequest: UUID?
    private var consumedKeys = Set<Int64>()
    private var optionsEnabled: Bool {
        UserDefaults.standard.bool(forKey: Self.preferenceKey) || UserDefaults.standard.bool(forKey: Self.keyboardPreferenceKey)
    }
    private struct Target: Equatable {
        let pid: pid_t
        let id: CGWindowID
        let bounds: CGRect
    }

    private var timer: Timer?
    private var tap: EventTap?
    private var activeBadge: BadgeInstance?
    private var fadingBadges: [BadgeInstance] = []
    private var target: Target?
    private var pressedTarget: Target?
    private var buttonRect = CGRect.zero
    private var active = false
    private var suspended = false
    private var windowDragInProgress = false
    private var trackpadContacts = 0
    private var swipingDown = false
    private var swipeDownResetWorkItem: DispatchWorkItem?
    private var generation = 0
    private var busy = false
    private var readyAt: TimeInterval = 0
    private var lastMouseMoveRefresh: TimeInterval = 0
    private var pendingMouseMoveRefresh = false

    var isSuppressedByGesture: Bool {
        swipingDown || trackpadContacts >= 3
    }
    private let logger = Logger(subsystem: "AK.DockAway", category: "MissionControlClose")
    private var lastDiagnostic = ""
    private func report(_ state: String) {
        guard state != lastDiagnostic else { return }
        lastDiagnostic = state
        logger.notice("\(state, privacy: .public)")
    }
    private let actions = DispatchQueue(label: "com.dockaway.mission-control-close", qos: .userInitiated)
    private let shortcutDiscovery = DispatchQueue(label: "com.dockaway.mission-control-shortcuts", qos: .utility)

    func trackpadContactsChanged(_ count: Int) {
        trackpadContacts = count
        if count >= 3 {
            hide()
        } else if count == 0, swipingDown {
            scheduleSwipeDownReset(after: 0.6)
        }
    }

    func handleDownwardSwipe() {
        swipingDown = true
        swipeDownResetWorkItem?.cancel()
        swipeDownResetWorkItem = nil
        if active {
            hide()
            report("Downward swipe detected; close button suppressed")
        }
    }

    func cancelDownwardSwipe() {
        guard swipingDown else { return }
        swipingDown = false
        swipeDownResetWorkItem?.cancel()
        swipeDownResetWorkItem = nil
        readyAt = ProcessInfo.processInfo.systemUptime + 0.2
    }

    static let fallbackPollInterval: TimeInterval = 1.0

    private func scheduleDelayedRefresh(after delay: TimeInterval) {
        let request = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.active, self.generation == request else { return }
            self.refresh()
        }
    }

    private func scheduleSwipeDownReset(after delay: TimeInterval) {
        swipeDownResetWorkItem?.cancel()
        let request = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active, self.generation == request else { return }
            self.swipingDown = false
            self.readyAt = ProcessInfo.processInfo.systemUptime + 0.2
            self.refresh()
        }
        swipeDownResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func setActive(_ value: Bool) {
        if !value { stop(); return }
        guard !active else { return }
        guard optionsEnabled else { report("Entry blocked: options disabled"); return }
        guard AccessibilityTrust.isTrustedForAllApplications() else { report("Entry blocked: Accessibility unavailable"); return }
        for (pid, app) in shortcutApplications where app.isTerminated {
            shortcuts.removeValue(forKey: pid)
            shortcutApplications.removeValue(forKey: pid)
        }
        active = true
        suspended = false
        swipingDown = false
        swipeDownResetWorkItem?.cancel()
        swipeDownResetWorkItem = nil
        generation += 1
        readyAt = ProcessInfo.processInfo.systemUptime + 0.35
        guard installTap() else { stop(); report("Entry blocked: event tap creation failed"); return }
        report("Session started; event tap installed")
        let timer = Timer(timeInterval: Self.fallbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer.tolerance = 0.25
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        // Let the Mission Control entry animation finish before placing a button.
        let request = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.generation == request else { return }
            self.refresh()
        }
    }

    func stop() {
        if active { report("Session stopped") }
        active = false
        generation += 1
        timer?.invalidate()
        timer = nil
        tap?.invalidate()
        tap = nil
        pressedTarget = nil
        windowDragInProgress = false
        trackpadContacts = 0
        swipingDown = false
        swipeDownResetWorkItem?.cancel()
        swipeDownResetWorkItem = nil
        lastMouseMoveRefresh = 0
        pendingMouseMoveRefresh = false
        consumedKeys.removeAll()
        hide(animated: false)
    }

    private func scheduleMouseMoveRefresh() {
        guard active, !suspended, !busy, !windowDragInProgress,
              pressedTarget == nil, !isSuppressedByGesture,
              ProcessInfo.processInfo.systemUptime >= readyAt,
              !pendingMouseMoveRefresh else { return }
        pendingMouseMoveRefresh = true
        let request = generation
        let delay = max(0, 0.025 - (CACurrentMediaTime() - lastMouseMoveRefresh))
        let runRefresh: @MainActor () -> Void = { [weak self] in
            guard let self, self.active, self.generation == request else { return }
            self.pendingMouseMoveRefresh = false
            self.lastMouseMoveRefresh = CACurrentMediaTime()
            self.refresh()
        }
        if delay == 0 {
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated { runRefresh() }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { runRefresh() }
            }
        }
    }

    private func installTap() -> Bool {
        // A disabled tap fails closed in handle(_:_:) instead of re-enabling.
        tap = EventTap(
            events: [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .keyDown, .keyUp, .scrollWheel],
            reenablesWhenDisabled: false
        ) { [weak self] type, event in
            self?.handle(type, event) ?? false
        }
        return tap != nil
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Fail closed rather than keeping stale buttons on screen.
            suspended = true
            hide(animated: false)
            report("Session suspended: event tap disabled")
            return false
        }
        guard active else { return false }
        switch type {
        case .keyUp:
            return consumedKeys.remove(event.getIntegerValueField(.keyboardEventKeycode)) != nil
        case .keyDown:
            let key = event.getIntegerValueField(.keyboardEventKeycode)
            if consumedKeys.contains(key) { return true }
            guard !suspended, !busy, !windowDragInProgress, !isSuppressedByGesture,
                  !Self.mouseButtonIsDown, pressedTarget == nil,
                  ProcessInfo.processInfo.systemUptime >= readyAt,
                  UserDefaults.standard.bool(forKey: Self.keyboardPreferenceKey),
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
                  let hovered = hoveredTarget(),
                  let command = Self.command(keyCode: key,
                    character: NSEvent(cgEvent: event)?.charactersIgnoringModifiers ?? "",
                    flags: event.flags, shortcuts: shortcuts[hovered.pid] ?? []) else { return false }
            consumedKeys.insert(key)
            perform(command, on: hovered)
            return true
        case .mouseMoved:
            if isSuppressedByGesture {
                hide()
                return false
            }
            if let target, !Self.isHovering(event.location, thumbnail: target.bounds, keepingCurrentButton: true) {
                hide()
                scheduleMouseMoveRefresh()
            } else if target == nil {
                scheduleMouseMoveRefresh()
            } else if activeBadge?.panel.isVisible == true, pressedTarget == nil {
                updateButtonInteraction(hovered: buttonRect.contains(event.location), pressed: false, animated: true)
            }
            return false
        case .scrollWheel:
            let deltaY = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1)
            let fixedDeltaY = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            if deltaY != 0 || fixedDeltaY != 0 {
                hide()
                readyAt = max(readyAt, ProcessInfo.processInfo.systemUptime + 0.35)
                scheduleDelayedRefresh(after: 0.36)
            }
            return false
        case .leftMouseDown:
            if isSuppressedByGesture {
                hide()
                return false
            }
            guard !suspended, !busy, activeBadge?.panel.isVisible == true,
                  buttonRect.contains(event.location), let target else {
                // Let Mission Control own all ordinary clicks and drags.
                windowDragInProgress = true
                hide()
                return false
            }
            pressedTarget = target
            activeBadge?.button.highlight(true)
            updateButtonInteraction(hovered: true, pressed: true, animated: true)
            return true
        case .leftMouseDragged:
            guard pressedTarget != nil else {
                windowDragInProgress = true
                hide()
                return false
            }
            let inside = buttonRect.contains(event.location)
            activeBadge?.button.highlight(inside)
            updateButtonInteraction(hovered: inside, pressed: inside, animated: true)
            return true
        case .leftMouseUp:
            guard let pressed = pressedTarget else {
                windowDragInProgress = false
                readyAt = ProcessInfo.processInfo.systemUptime + 0.2
                scheduleDelayedRefresh(after: 0.21)
                return false
            }
            pressedTarget = nil
            let inside = buttonRect.contains(event.location)
            activeBadge?.button.highlight(false)
            updateButtonInteraction(hovered: inside, pressed: false, animated: true)
            if inside, target == pressed { close(pressed) }
            return true
        default:
            return false
        }
    }

    private static let fadeInDuration: TimeInterval = 0.24
    private static let fadeOutDuration: TimeInterval = 0.20
    private static let hiddenScale: CGFloat = 0.90

    private func hide(animated: Bool = true) {
        target = nil
        buttonRect = .zero
        if !animated {
            if let active = activeBadge {
                activeBadge = nil
                dismissBadge(active, animated: false)
            }
            let lingering = fadingBadges
            fadingBadges.removeAll()
            for badge in lingering {
                dismissBadge(badge, animated: false)
            }
            return
        }
        if let active = activeBadge {
            activeBadge = nil
            dismissBadge(active, animated: true)
        }
    }

    private func dismissBadge(_ badge: BadgeInstance, animated: Bool) {
        badge.fadeGeneration &+= 1
        let fadeID = badge.fadeGeneration
        badge.fadeAnimation?.invalidate()
        badge.fadeAnimation = nil
        let shouldAnimate = animated
            && badge.panel.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if !shouldAnimate {
            badge.cancelAnimations()
            badge.panel.alphaValue = 0
            badge.panel.orderOut(nil)
            badge.panel.close()
            fadingBadges.removeAll { $0 === badge }
            return
        }

        if !fadingBadges.contains(where: { $0 === badge }) {
            fadingBadges.append(badge)
        }
        let startAlpha = badge.panel.alphaValue
        let startScale = badge.badgeView.currentFadeScale
        let duration = max(0.06, Self.fadeOutDuration * Double(max(0, startAlpha)))
        badge.fadeAnimation = EasedAnimation(view: badge.badgeView, duration: duration, curve: easeOutSine) { [weak self, weak badge] progress, finished in
            guard let self, let badge, badge.fadeGeneration == fadeID else { return }
            badge.panel.alphaValue = startAlpha * (1 - progress)
            badge.badgeView.setFadeScale(startScale + (Self.hiddenScale - startScale) * progress)
            if finished {
                badge.cancelAnimations()
                badge.panel.orderOut(nil)
                badge.panel.close()
                self.fadingBadges.removeAll { $0 === badge }
            }
        }
    }

    private func updateButtonInteraction(hovered: Bool, pressed: Bool, animated: Bool) {
        activeBadge?.badgeView.setInteractionState(hovered: hovered, pressed: pressed, animated: animated)
    }

    private func refresh() {
        if pressedTarget == nil && Self.mouseButtonIsDown {
            windowDragInProgress = true
            hide()
            return
        }
        if windowDragInProgress {
            windowDragInProgress = false
            readyAt = ProcessInfo.processInfo.systemUptime + 0.2
        }
        if isSuppressedByGesture {
            hide()
            return
        }
        guard active, !suspended, !busy, pressedTarget == nil,
              ProcessInfo.processInfo.systemUptime >= readyAt else { return }
        guard optionsEnabled, AccessibilityTrust.isTrustedForAllApplications() else { stop(); return }
        guard let hovered = hoveredTarget(allowProximity: true) else { hide(); return }
        if UserDefaults.standard.bool(forKey: Self.keyboardPreferenceKey) { refreshShortcuts(for: hovered.pid) }
        if UserDefaults.standard.bool(forKey: Self.preferenceKey) { show(hovered) } else { hide() }
    }

    private func refreshShortcuts(for pid: pid_t) {
        // Retain both successful and empty results across Mission Control
        // sessions. A running-app reference prevents reuse after PID recycling.
        if shortcuts[pid] != nil, shortcutApplications[pid]?.isTerminated == false { return }
        guard shortcutRequest == nil,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
        let request = UUID()
        shortcutRequest = request
        shortcutDiscovery.async { [weak self] in
            let entries = DockAwayMissionControlShortcuts(pid)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shortcutRequest == request else { return }
                self.shortcutRequest = nil
                guard !app.isTerminated else { return }
                // Bound the cache even during unusually long app sessions.
                if self.shortcuts.count >= 64, self.shortcuts[pid] == nil,
                   let oldest = self.shortcuts.keys.first {
                    self.shortcuts.removeValue(forKey: oldest)
                    self.shortcutApplications.removeValue(forKey: oldest)
                }
                self.shortcuts[pid] = entries.compactMap { Shortcut($0) }
                self.shortcutApplications[pid] = app
            }
        }
    }

    func reloadKeyboardShortcuts() {
        shortcutRequest = nil
        shortcuts.removeAll()
        shortcutApplications.removeAll()
    }

    var keyboardCommandsToolTip: String {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = app?.processIdentifier ?? 0
        let bindings = shortcutApplications[pid]?.isTerminated == false ? shortcuts[pid] ?? [] : []
        return Self.shortcutHelp(appName: app?.localizedName, shortcuts: bindings)
    }

    static func shortcutHelp(appName: String?, shortcuts: [Shortcut]) -> String {
        let commands: [(Command, String, String)] = [
            (.close, "Close window", "⌘W"),
            (.minimize, "Minimize window", "⌘M"),
            (.quit, "Quit app", "⌘Q")
        ]
        var lines = ["In Mission Control, hover over a window."]
        if let appName { lines.append("Shortcuts for \(appName):") }
        for (command, title, fallback) in commands {
            let matches = shortcuts.filter { $0.command == command }
            guard matches.count == 1, let shortcut = matches.first else {
                lines.append("\(fallback)  \(title)")
                continue
            }
            var keys = ""
            if shortcut.flags.contains(.maskControl) { keys += "⌃" }
            if shortcut.flags.contains(.maskAlternate) { keys += "⌥" }
            if shortcut.flags.contains(.maskShift) { keys += "⇧" }
            if shortcut.flags.contains(.maskCommand) { keys += "⌘" }
            let special: [String: String] = ["\r": "↩", "\t": "⇥", " ": "Space", "\u{1b}": "⎋", "\u{7f}": "⌫"]
            keys += special[shortcut.character] ?? shortcut.character.uppercased()
            lines.append("\(keys)  \(title)")
        }
        lines.append("↩ Return  Open hovered window")
        lines.append("These bindings reflect the ones in your system settings.")
        return lines.joined(separator: "\n")
    }

    private func hoveredTarget(allowProximity: Bool = false) -> Target? {
        guard !isSuppressedByGesture else { return nil }
        // Verify Mission Control independently before ever showing a panel.
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              windows.contains(where: { ($0[kCGWindowOwnerName as String] as? String) == "WindowManager"
                  && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 14 }),
              let pointer = CGEvent(source: nil)?.location else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var hovered: Target?
        var nearest = CGFloat.greatestFiniteMagnitude
        for info in windows {
            guard let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  Self.isEligibleWindowLayer(layer),
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPID,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  bounds.width >= 60, bounds.height >= 40,
                  (allowProximity ? Self.isHovering(pointer, thumbnail: bounds, keepingCurrentButton: target?.id == id)
                      : bounds.contains(pointer)),
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1 > 0,
                  NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular else { continue }
            let overCurrentButton = target?.id == id && Self.closeButtonRect(in: bounds).contains(pointer)
            let dx = max(bounds.minX - pointer.x, 0, pointer.x - bounds.maxX)
            let dy = max(bounds.minY - pointer.y, 0, pointer.y - bounds.maxY)
            let distance: CGFloat = overCurrentButton && allowProximity ? -1 : hypot(dx, dy)
            if distance < nearest {
                nearest = distance
                hovered = Target(pid: pid, id: id, bounds: bounds)
            }
        }
        return hovered
    }

    private static var mouseButtonIsDown: Bool {
        CGEventSource.buttonState(.combinedSessionState, button: .left)
            || CGEventSource.buttonState(.combinedSessionState, button: .right)
            || CGEventSource.buttonState(.combinedSessionState, button: .center)
    }

    // Native Liquid Glass renders its rim, shadow, and hover lift slightly beyond layout bounds.
    static let glassOverflowInset: CGFloat = 10

    static func isEligibleWindowLayer(_ layer: Int) -> Bool {
        layer > Int(kCGBackstopMenuLevel) && layer <= Int(CGWindowLevelForKey(.floatingWindow))
    }

    static func closeButtonRect(in thumbnail: CGRect) -> CGRect {
        CGRect(x: thumbnail.minX - 16, y: thumbnail.minY - 16, width: 30, height: 30)
    }

    static func isHovering(_ point: CGPoint, thumbnail: CGRect, keepingCurrentButton: Bool) -> Bool {
        let approachMargin: CGFloat = keepingCurrentButton ? 12 : 8
        return thumbnail.insetBy(dx: -6, dy: -6).contains(point)
            || closeButtonRect(in: thumbnail).insetBy(dx: -approachMargin, dy: -approachMargin).contains(point)
    }

    static func makeCloseButton() -> NSButton {
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
        button.isBordered = false
        button.title = ""
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold)
        button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close window")?
            .withSymbolConfiguration(config)
        button.contentTintColor = .white
        button.toolTip = "Close window"
        button.setAccessibilityLabel("Close window")
        return button
    }

    /// Circular Liquid Glass container using pure `.clear` glass at rest on
    /// macOS 26+ and tinting bright `.systemRed` when hovered or pressed, with
    /// hover/press feedback driven by the Mission Control event tap.
    @MainActor
    private final class CloseBadgeView: NSView {
        private var glassView: NSView?
        private var fallbackTintView: NSView?
        private let closeButton: NSButton
        private var isHovered = false
        private var isPressed = false
        private(set) var currentFadeScale: CGFloat = 1
        private var interactionScale: CGFloat = 1
        private var interactionAnimation: EasedAnimation?

        init(button: NSButton) {
            self.closeButton = button
            let size = button.frame.size
            super.init(frame: NSRect(origin: .zero, size: size))
            wantsLayer = true
            let radius = size.height / 2

            button.frame = bounds
            button.autoresizingMask = [.width, .height]
            button.wantsLayer = true
            button.layer?.shadowColor = NSColor.black.cgColor
            button.layer?.shadowOpacity = 0.28
            button.layer?.shadowRadius = 1.5
            button.layer?.shadowOffset = CGSize(width: 0, height: -0.5)

            if #available(macOS 26.0, *) {
                // Pure `.clear` Liquid Glass with no inner fill view keeps full
                // live lensing, specular rim, and background refraction while
                // keeping `.systemRed` bright and vivid.
                let glass = NSGlassEffectView(frame: bounds)
                glass.style = .clear
                glass.cornerRadius = radius
                if #available(macOS 27.0, *) {
                    glass.effectIsInteractive = true
                }
                glass.contentView = button
                glass.autoresizingMask = [.width, .height]
                addSubview(glass)
                self.glassView = glass
            } else {
                let material = NSVisualEffectView(frame: bounds)
                material.material = .hudWindow
                material.blendingMode = .behindWindow
                material.state = .active
                material.maskImage = NSImage(size: size, flipped: false) { rect in
                    NSColor.black.setFill()
                    NSBezierPath(ovalIn: rect).fill()
                    return true
                }
                material.autoresizingMask = [.width, .height]
                addSubview(material)

                let tintFill = NSView(frame: bounds)
                tintFill.autoresizingMask = [.width, .height]
                tintFill.wantsLayer = true
                tintFill.layer?.cornerRadius = radius
                tintFill.layer?.masksToBounds = true
                tintFill.layer?.borderWidth = 0.5
                tintFill.layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
                addSubview(tintFill)
                self.fallbackTintView = tintFill
                addSubview(button)
            }
            applyColors(animated: false)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            applyColors(animated: false)
        }

        private func applyColors(animated: Bool = false) {
            let baseRed = isPressed
                ? (NSColor.systemRed.blended(withFraction: 0.16, of: .black) ?? .systemRed)
                : NSColor.systemRed
            if isPressed {
                closeButton.contentTintColor = NSColor.white.withAlphaComponent(0.88)
            } else if isHovered {
                closeButton.contentTintColor = .white
            } else {
                closeButton.contentTintColor = .labelColor
            }

            if #available(macOS 26.0, *), let glass = glassView as? NSGlassEffectView {
                if isPressed {
                    glass.tintColor = baseRed.withAlphaComponent(0.96)
                } else if isHovered {
                    glass.tintColor = NSColor.systemRed.withAlphaComponent(0.92)
                } else {
                    glass.tintColor = nil
                }
            } else if let fallbackTintView {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    fallbackTintView.layer?.backgroundColor = baseRed.cgColor
                }
                let targetAlpha: CGFloat = isPressed ? 0.94 : (isHovered ? 0.85 : 0)
                if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    NSAnimationContext.runAnimationGroup { context in
                        context.duration = 0.12
                        fallbackTintView.animator().alphaValue = targetAlpha
                    }
                } else {
                    fallbackTintView.alphaValue = targetAlpha
                }
            }
        }

        private func applyCombinedTransform() {
            guard let layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = Self.centeredScale(currentFadeScale * interactionScale, in: bounds)
            CATransaction.commit()
        }

        func setFadeScale(_ scale: CGFloat) {
            currentFadeScale = scale
            applyCombinedTransform()
        }

        func cancelInteractionAnimation() {
            interactionAnimation?.invalidate()
            interactionAnimation = nil
        }

        func setInteractionState(hovered: Bool, pressed: Bool, animated: Bool) {
            guard hovered != isHovered || pressed != isPressed || !animated else { return }
            isHovered = hovered
            isPressed = pressed
            applyColors(animated: animated)

            let targetScale: CGFloat = pressed ? 0.92 : (hovered ? 1.08 : 1.0)
            cancelInteractionAnimation()
            let shouldAnimate = animated
                && window?.isVisible == true
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

            guard shouldAnimate else {
                interactionScale = targetScale
                applyCombinedTransform()
                return
            }
            let startScale = interactionScale
            let duration: TimeInterval = pressed ? 0.09 : 0.16
            interactionAnimation = EasedAnimation(view: self, duration: duration, curve: easeOutCubic) { [weak self] progress, finished in
                guard let self else { return }
                self.interactionScale = startScale + (targetScale - startScale) * progress
                self.applyCombinedTransform()
                if finished { self.interactionAnimation = nil }
            }
        }

        private static func centeredScale(_ scale: CGFloat, in bounds: NSRect) -> CATransform3D {
            guard scale != 1 else { return CATransform3DIdentity }
            let cx = bounds.midX
            let cy = bounds.midY
            var transform = CATransform3DMakeTranslation(cx, cy, 0)
            transform = CATransform3DScale(transform, scale, scale, 1)
            transform = CATransform3DTranslate(transform, -cx, -cy, 0)
            return transform
        }
    }

    @MainActor
    private final class BadgeInstance {
        let targetID: CGWindowID
        let panel: NSPanel
        let badgeView: CloseBadgeView
        let button: NSButton
        var fadeGeneration = 0
        var fadeAnimation: EasedAnimation?

        func cancelAnimations() {
            fadeAnimation?.invalidate()
            fadeAnimation = nil
            badgeView.cancelInteractionAnimation()
        }

        init(targetID: CGWindowID, frame: CGRect) {
            self.targetID = targetID
            let panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.animationBehavior = .none
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            // Stationary and transient are mutually exclusive. Transient
            // windows are hidden by Mission Control even after orderFront.
            panel.collectionBehavior = MissionControlWindowClose.overlayCollectionBehavior

            let close = MissionControlWindowClose.makeCloseButton()
            let badge = CloseBadgeView(button: close)
            let inset = MissionControlWindowClose.glassOverflowInset
            let content = NSView(frame: NSRect(origin: .zero, size: frame.size))
            badge.frame = NSRect(origin: NSPoint(x: inset, y: inset), size: close.frame.size)
            content.addSubview(badge)
            panel.contentView = content

            self.panel = panel
            self.badgeView = badge
            self.button = close
        }
    }

    static let overlayCollectionBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces, .stationary, .ignoresCycle
    ]

    static func appKitRect(from rect: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
    }

    private func show(_ hovered: Target) {
        let newButtonRect = Self.closeButtonRect(in: hovered.bounds)
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let panelFrame = Self.appKitRect(from: newButtonRect, primaryTop: primaryTop)
            .insetBy(dx: -Self.glassOverflowInset, dy: -Self.glassOverflowInset)

        // Steady hover on the same visible window: only follow bounds shifts.
        if let active = activeBadge, active.targetID == hovered.id,
           target?.pid == hovered.pid, active.panel.isVisible {
            target = hovered
            buttonRect = newButtonRect
            if active.panel.frame != panelFrame {
                active.panel.setFrame(panelFrame, display: true, animate: false)
            }
            return
        }

        // Fade the previous window's badge out in place so it never glides to the next window.
        if let previous = activeBadge {
            activeBadge = nil
            dismissBadge(previous, animated: true)
        }

        let badge: BadgeInstance
        let resumingSameWindow: Bool
        if let reuseIndex = fadingBadges.firstIndex(where: { $0.targetID == hovered.id && $0.panel.isVisible }) {
            badge = fadingBadges.remove(at: reuseIndex)
            badge.fadeGeneration &+= 1
            badge.fadeAnimation?.invalidate()
            badge.fadeAnimation = nil
            resumingSameWindow = true
            if badge.panel.frame != panelFrame {
                badge.panel.setFrame(panelFrame, display: true, animate: false)
            }
        } else {
            badge = BadgeInstance(targetID: hovered.id, frame: panelFrame)
            resumingSameWindow = false
            // A full-screen desktop closing while the badge is hidden leaves it on
            // only one desktop, where Mission Control may not be.
            if DockAwayRestoreWindowToEverySpace(CGWindowID(badge.panel.windowNumber)) {
                report("Panel restored to every desktop")
            }
        }

        activeBadge = badge
        target = hovered
        buttonRect = newButtonRect
        let pointerOver = CGEvent(source: nil).map { newButtonRect.contains($0.location) } ?? false

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            badge.cancelAnimations()
            badge.badgeView.setFadeScale(1)
            badge.panel.alphaValue = 1
            updateButtonInteraction(hovered: pointerOver, pressed: false, animated: false)
            badge.panel.orderFrontRegardless()
        } else {
            if !resumingSameWindow {
                badge.panel.alphaValue = 0
                badge.badgeView.setFadeScale(Self.hiddenScale)
                badge.badgeView.setInteractionState(hovered: pointerOver, pressed: false, animated: false)
                // Order front before creating EasedAnimation so CADisplayLink attaches immediately.
                badge.panel.orderFrontRegardless()
            } else {
                badge.badgeView.setInteractionState(hovered: pointerOver, pressed: false, animated: true)
            }
            let startAlpha = resumingSameWindow ? badge.panel.alphaValue : 0
            let startScale = resumingSameWindow ? badge.badgeView.currentFadeScale : Self.hiddenScale
            let fadeID = badge.fadeGeneration
            let duration = max(0.06, Self.fadeInDuration * Double(max(0, 1 - startAlpha)))
            badge.fadeAnimation = EasedAnimation(view: badge.badgeView, duration: duration, curve: easeOutSine) { [weak badge] progress, finished in
                guard let badge, badge.fadeGeneration == fadeID else { return }
                badge.panel.alphaValue = startAlpha + (1 - startAlpha) * progress
                badge.badgeView.setFadeScale(startScale + (1 - startScale) * progress)
                if finished { badge.fadeAnimation = nil }
            }
        }
        report("Panel shown for window \(hovered.id); visible=\(badge.panel.isVisible)")
    }

    private func close(_ target: Target) {
        perform(.close, on: target)
    }

    private func perform(_ command: Command, on target: Target) {
        // Re-read membership immediately before dispatch; never substitute a
        // different window or send Cmd-W to whichever application is frontmost.
        guard let current = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
              current.contains(where: { ($0[kCGWindowOwnerName as String] as? String) == "WindowManager"
                  && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 14 }),
              current.contains(where: { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == target.id
                  && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == target.pid
                  && ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } == target.bounds
              }) else { hide(); return }
        if command == .open {
            let point = CGPoint(x: target.bounds.midX, y: target.bounds.midY)
            guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) else { return }
            suspended = true
            hide(animated: false)
            down.post(tap: .cghidEventTap)
            up.post(tap: .cghidEventTap)
            return
        }
        if command == .quit {
            hide()
            if NSRunningApplication(processIdentifier: target.pid)?.terminate() != true { NSSound.beep() }
            return
        }
        busy = true
        hide()
        let request = generation
        actions.async { [weak self] in
            let succeeded = command == .minimize
                ? DockAwayMinimizeWindow(target.pid, target.id)
                : DockAwayCloseWindow(target.pid, target.id)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.busy = false
                guard self.active, self.generation == request else { return }
                if !succeeded { NSSound.beep() }
                self.refresh()
            }
        }
    }
}
