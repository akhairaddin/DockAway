import AppKit
import ApplicationServices

/// Mission Control shows a desktop's close button only after the pointer has
/// rested on it for a moment, but every desktop's at once while Option is
/// held. With the pointer over the desktop strip, DockAway holds Option for
/// the person, so the close buttons show straight away, and lets go when the
/// pointer leaves the strip or Mission Control closes.
@MainActor
final class MissionControlDesktopCloseButtons {
    static let preferenceKey = "instantMissionControlDesktopCloseButtons"
    static let fallbackPollInterval: TimeInterval = 1.5
    /// Option, as the keyboard reports it.
    private static let optionKeyCode: CGKeyCode = 58

    private var timer: Timer?
    private var eventTap: EventTap?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var generation = 0
    /// Each display's desktop strip, in global display coordinates.
    private var strips: [CGRect] = []
    private var stripsCheckedAt: TimeInterval = -.infinity
    private var probing = false
    private var holdingOption = false
    private var isActive = false
    private let probeQueue = DispatchQueue(label: "com.dockaway.mission-control-close-buttons", qos: .userInitiated)

    nonisolated static func shouldPressOption(
        pointer: CGPoint,
        strips: [CGRect],
        buttonsPressed: UInt
    ) -> Bool {
        buttonsPressed == 0 && strips.contains { $0.insetBy(dx: 0, dy: -4).contains(pointer) }
    }

    func setActive(_ active: Bool) {
        if active, UserDefaults.standard.bool(forKey: Self.preferenceKey) {
            start()
        } else {
            stop()
        }
    }

    /// Lets go of Option, if it's held, and stops watching.
    func stop() {
        isActive = false
        generation &+= 1
        timer?.invalidate()
        timer = nil
        eventTap?.invalidate()
        eventTap = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        releaseOption()
        strips = []
        stripsCheckedAt = -.infinity
        probing = false
    }

    private func start() {
        guard !isActive else { return }
        isActive = true
        generation &+= 1
        let session = generation

        eventTap = EventTap(
            events: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp],
            options: .listenOnly
        ) { [weak self] type, event in
            guard let self, self.isActive, self.generation == session else { return false }
            if type != .tapDisabledByTimeout, type != .tapDisabledByUserInput {
                self.handlePointerEvent(at: event.location)
            }
            return false
        }
        if eventTap == nil {
            let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .leftMouseUp]
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                guard let self, self.isActive, self.generation == session,
                      let location = CGEvent(source: nil)?.location else { return }
                self.handlePointerEvent(at: location)
            }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                guard let self, self.isActive, self.generation == session else { return event }
                if let location = CGEvent(source: nil)?.location {
                    self.handlePointerEvent(at: location)
                }
                return event
            }
        }

        // Catch the desktop strip expanding during Mission Control entry.
        for delay in [0.35, 0.90] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.isActive, self.generation == session else { return }
                self.refreshStrips(now: ProcessInfo.processInfo.systemUptime)
            }
        }

        let timer = Timer(timeInterval: Self.fallbackPollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isActive, self.generation == session else { return }
                self.refreshStrips(now: ProcessInfo.processInfo.systemUptime)
                self.evaluatePointer()
            }
        }
        timer.tolerance = 0.3
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer

        refreshStrips(now: ProcessInfo.processInfo.systemUptime)
        evaluatePointer()
    }

    private func handlePointerEvent(at pointer: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        evaluatePointer(at: pointer)
        if (strips.isEmpty || Self.isNearTopOfAnyScreen(pointer)), now - stripsCheckedAt > 0.35 {
            refreshStrips(now: now)
        }
    }

    private func evaluatePointer(at explicitPointer: CGPoint? = nil) {
        guard let pointer = explicitPointer ?? CGEvent(source: nil)?.location else { return }
        if Self.shouldPressOption(pointer: pointer, strips: strips, buttonsPressed: UInt(NSEvent.pressedMouseButtons)) {
            pressOption()
        } else {
            releaseOption()
        }
    }

    private static func isNearTopOfAnyScreen(_ pointer: CGPoint) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { id in
            let bounds = CGDisplayBounds(id)
            return pointer.x >= bounds.minX && pointer.x <= bounds.maxX
                && pointer.y >= bounds.minY - 8 && pointer.y <= bounds.minY + 260
        }
    }

    private func refreshStrips(now: TimeInterval) {
        guard !probing else { return }
        probing = true
        stripsCheckedAt = now
        let session = generation
        let pids = NSWorkspace.shared.runningApplications
            .filter { $0.bundleIdentifier == "com.apple.dock" || $0.bundleIdentifier == "com.apple.WindowManager" }
            .map(\.processIdentifier)
        probeQueue.async { [weak self] in
            let found = Self.stripFrames(pids: pids)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.probing = false
                    guard self.isActive, self.generation == session else { return }
                    self.strips = found
                    self.evaluatePointer()
                }
            }
        }
    }

    /// The physical modifier keys, without anything DockAway posted.
    private static var hardwareFlags: CGEventFlags {
        CGEventSource.flagsState(.hidSystemState)
            .intersection([.maskCommand, .maskShift, .maskAlternate, .maskControl, .maskSecondaryFn])
    }

    private func pressOption() {
        guard !holdingOption else { return }
        // The person is holding Option already: nothing to add.
        guard !Self.hardwareFlags.contains(.maskAlternate) else { return }
        holdingOption = true
        Self.postOption(down: true, flags: Self.hardwareFlags.union(.maskAlternate))
    }

    private func releaseOption() {
        guard holdingOption else { return }
        holdingOption = false
        // Ends with the keys actually held, so no modifier is left stuck.
        Self.postOption(down: false, flags: Self.hardwareFlags)
    }

    private static func postOption(down: Bool, flags: CGEventFlags) {
        guard let event = CGEvent(keyboardEventSource: CGEventSource(stateID: .combinedSessionState),
                                  virtualKey: optionKeyCode, keyDown: down) else { return }
        event.type = .flagsChanged
        event.flags = flags
        event.post(tap: .cgSessionEventTap)
    }

    /// Mission Control's desktop strip on each display, found through the
    /// Dock's and Window Manager's accessibility, within a short time limit.
    nonisolated private static func stripFrames(pids: [pid_t]) -> [CGRect] {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        func value(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { return nil }
            AXUIElementSetMessagingTimeout(element, Float(min(remaining, 0.04)))
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success else { return nil }
            return result
        }
        func frame(_ element: AXUIElement) -> CGRect? {
            guard let p = value(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
                  let s = value(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
            var point = CGPoint.zero
            var size = CGSize.zero
            guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
                  AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
            return CGRect(origin: point, size: size)
        }
        var frames: [CGRect] = []
        var visited = 0
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth < 6, visited < 120, ProcessInfo.processInfo.systemUptime < deadline else { return }
            visited += 1
            let identifier = value(element, kAXIdentifierAttribute) as? String
            if identifier == "mc.spaces.list" {
                if let strip = frame(element), strip.width > 0, strip.height > 0 { frames.append(strip) }
                return
            }
            // Skip the ordinary Dock icon list.
            if depth == 1 && identifier != "mc" && identifier != "mc.display" { return }
            for child in value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
                walk(child, depth: depth + 1)
            }
        }
        for pid in pids { walk(AXUIElementCreateApplication(pid), depth: 0) }
        return frames
    }
}
