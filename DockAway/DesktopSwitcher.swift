import Cocoa
import ApplicationServices
import QuartzCore
import OSLog
import SwiftUI

func desktopInteractionTrace(_ phase: @autoclosure () -> String) {
#if DEBUG
    let phase = phase()
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
    let event = NSApp.currentEvent
    Logger(subsystem: "AK.DockAway", category: "DesktopInteraction")
        .notice("\(phase, privacy: .public) buttons=\(NSEvent.pressedMouseButtons) front=\(front) event=\(event?.type.rawValue ?? 0) eventTime=\(event?.timestamp ?? 0)")
#endif
}

#if DEBUG
@MainActor
enum DesktopReleaseDiagnostics {
    private static var monitor: Any?
    private static var stopTimer: Timer?

    static func start() {
        stopTimer?.invalidate()
        guard monitor == nil else { return }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? 0
            desktopInteractionTrace("external mouse type=\(event.type.rawValue) source=\(source) time=\(event.timestamp)")
        }
    }

    static func finish() {
        stopTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: false) { _ in
            MainActor.assumeIsolated {
                if let monitor { NSEvent.removeMonitor(monitor) }
                monitor = nil
                stopTimer = nil
            }
        }
        stopTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}
#endif

// Native menus run a nested event-tracking loop. Deliver IPC results and
// confirmation polling explicitly in that mode, without relying on MainActor tasks.
enum DesktopMenuOperation {
    static func run<Result: Sendable>(
        work: @escaping @Sendable () -> Result,
        attempts: Int,
        confirmed: @escaping @MainActor (Result) -> Bool,
        completion: @escaping @MainActor (Result, Bool) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = work()
            RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                MainActor.assumeIsolated {
                    var remaining = attempts
                    let timer = Timer(timeInterval: 0.1, repeats: true) { timer in
                        MainActor.assumeIsolated {
                            let success = confirmed(result)
                            remaining -= 1
                            if success || remaining <= 0 {
                                timer.invalidate()
                                completion(result, success)
                            }
                        }
                    }
                    RunLoop.main.add(timer, forMode: .common)
                    RunLoop.main.add(timer, forMode: .eventTracking)
                    timer.fire()
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}

struct DesktopSelectionSnapshot: Equatable {
    let displayID: CGDirectDisplayID
    let currentID: UInt64
    let orderedSpaceIDs: [UInt64]
    let desktopIDs: [UInt64]
    let fullscreenSpaceIDs: [UInt64]
    let fullscreenContentSpaceIDs: [UInt64: [UInt64]]
    let fullscreenApplicationNames: [UInt64: String]

    init(
        displayID: CGDirectDisplayID,
        currentID: UInt64,
        orderedSpaceIDs: [UInt64],
        desktopIDs: [UInt64],
        fullscreenSpaceIDs: [UInt64] = [],
        fullscreenContentSpaceIDs: [UInt64: [UInt64]] = [:],
        fullscreenApplicationNames: [UInt64: String] = [:]
    ) {
        self.displayID = displayID
        self.currentID = currentID
        self.orderedSpaceIDs = orderedSpaceIDs
        self.desktopIDs = desktopIDs
        self.fullscreenSpaceIDs = fullscreenSpaceIDs
        self.fullscreenContentSpaceIDs = fullscreenContentSpaceIDs
        self.fullscreenApplicationNames = fullscreenApplicationNames
    }

    var managerSpaceIDs: [UInt64] {
        let visible = Set(desktopIDs + fullscreenSpaceIDs)
        return orderedSpaceIDs.filter { visible.contains($0) }
    }

    func reorderedSpaceIDs(moving source: UInt64, onto target: UInt64) -> [UInt64]? {
        guard source != target, managerSpaceIDs.contains(source), managerSpaceIDs.contains(target),
              let from = orderedSpaceIDs.firstIndex(of: source),
              let to = orderedSpaceIDs.firstIndex(of: target) else { return nil }
        var result = orderedSpaceIDs
        result.remove(at: from)
        result.insert(source, at: to)
        return result
    }

    func needsDirectJump(to target: UInt64) -> Bool {
        guard let from = orderedSpaceIDs.firstIndex(of: currentID),
              let to = orderedSpaceIDs.firstIndex(of: target) else { return false }
        return abs(to - from) > 1
    }

    // Includes fullscreen Spaces in the route, but not in the numbered tiles.
    func nextSpace(toward target: UInt64) -> (id: UInt64, right: Bool)? {
        guard let from = orderedSpaceIDs.firstIndex(of: currentID),
              let to = orderedSpaceIDs.firstIndex(of: target), from != to
        else { return nil }
        let right = to > from
        return (orderedSpaceIDs[from + (right ? 1 : -1)], right)
    }

    func associatedDesktopIndex(for spaceID: UInt64) -> Int? {
        if let idx = desktopIDs.firstIndex(of: spaceID) {
            return idx
        }
        guard let spaceOrderIdx = orderedSpaceIDs.firstIndex(of: spaceID) else {
            return nil
        }
        for i in stride(from: spaceOrderIdx - 1, through: 0, by: -1) {
            if let idx = desktopIDs.firstIndex(of: orderedSpaceIDs[i]) {
                return idx
            }
        }
        for i in (spaceOrderIdx + 1)..<orderedSpaceIDs.count {
            if let idx = desktopIDs.firstIndex(of: orderedSpaceIDs[i]) {
                return idx
            }
        }
        return nil
    }

}

struct DesktopNavigationShortcut {
    static func decode(_ preferences: Any?, right: Bool) -> DockShortcut? {
        let fallback = DockShortcut(
            keyCode: right ? 124 : 123, modifiers: [.maskControl, .maskSecondaryFn]
        )
        guard let preferences else { return fallback }
        guard let entries = preferences as? [String: Any] else { return nil }
        guard let raw = entries[right ? "81" : "79"] else { return fallback }
        guard let entry = raw as? [String: Any],
              (entry["enabled"] as? NSNumber)?.boolValue == true else { return nil }
        guard let rawValue = entry["value"] else { return fallback }
        guard let value = rawValue as? [String: Any],
              value["type"] as? String == "standard",
              let parameters = value["parameters"] as? [NSNumber],
              parameters.count == 3 else { return nil }
        let key = parameters[1].intValue
        let flags = parameters[2].int64Value
        let allowed: CGEventFlags = [.maskControl, .maskAlternate, .maskShift,
                                     .maskCommand, .maskSecondaryFn, .maskNumericPad]
        guard (0...127).contains(key), flags >= 0,
              UInt64(flags) & ~allowed.rawValue == 0 else { return nil }
        var modifiers = CGEventFlags(rawValue: UInt64(flags))
        if (123...126).contains(key) { modifiers.insert(.maskSecondaryFn) }
        return DockShortcut(keyCode: CGKeyCode(key), modifiers: modifiers)
    }

    static func decodeDirectDesktop(_ preferences: Any?, desktopNumber: Int) -> DockShortcut? {
        guard (1...16).contains(desktopNumber),
              let entries = preferences as? [String: Any],
              let entry = entries[String(117 + desktopNumber)] as? [String: Any],
              (entry["enabled"] as? NSNumber)?.boolValue == true,
              let value = entry["value"] as? [String: Any],
              value["type"] as? String == "standard",
              let parameters = value["parameters"] as? [NSNumber],
              parameters.count == 3 else { return nil }
        let key = parameters[1].intValue
        let flags = parameters[2].int64Value
        let allowed: CGEventFlags = [.maskControl, .maskAlternate, .maskShift,
                                     .maskCommand, .maskSecondaryFn, .maskNumericPad]
        guard (0...127).contains(key), flags >= 0,
              UInt64(flags) & ~allowed.rawValue == 0 else { return nil }
        var modifiers = CGEventFlags(rawValue: UInt64(flags))
        if (123...126).contains(key) { modifiers.insert(.maskSecondaryFn) }
        return DockShortcut(keyCode: CGKeyCode(key), modifiers: modifiers)
    }

    static func current(right: Bool) -> DockShortcut? {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        return decode(CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain), right: right)
    }

    static func currentDirectDesktop(number: Int) -> DockShortcut? {
        let domain = "com.apple.symbolichotkeys" as CFString
        CFPreferencesAppSynchronize(domain)
        return decodeDirectDesktop(
            CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, domain),
            desktopNumber: number
        )
    }
}

enum DesktopNavigationInput {
    // Reuse the event source across steps and keep it alive with its events.
    private static let eventSource = CGEventSource(stateID: .hidSystemState)
    // Query actual modifier keys rather than the flags of the most recently
    // posted event. Our synthetic Control+Arrow also contributes event flags.
    static func heldModifiers(keyIsDown: (CGKeyCode) -> Bool) -> CGEventFlags {
        let keys: [(CGKeyCode, CGEventFlags)] = [
            (54, .maskCommand), (55, .maskCommand),
            (56, .maskShift), (60, .maskShift),
            (58, .maskAlternate), (61, .maskAlternate),
            (59, .maskControl), (62, .maskControl), (63, .maskSecondaryFn)
        ]
        return keys.reduce(into: CGEventFlags()) { flags, entry in
            if keyIsDown(entry.0) { flags.insert(entry.1) }
        }
    }

    static var hardwareModifiers: CGEventFlags {
        heldModifiers { CGEventSource.keyState(.hidSystemState, key: $0) }
    }

    static func events(for shortcut: DockShortcut, releaseFlags: CGEventFlags) -> (down: CGEvent, up: CGEvent)? {
        guard let source = eventSource,
              let down = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: false)
        else { return nil }
        source.localEventsSuppressionInterval = 0
        down.flags = shortcut.modifiers
        // Finish the chord. Keeping Control on key-up made the next route
        // step interpret our own shortcut as a modifier the user was holding.
        up.flags = releaseFlags
        return (down, up)
    }
}

/// How a desktop switch ended.
enum DesktopSwitchOutcome: Equatable {
    case arrived
    /// Stopped by the person's own click, key press, or scroll.
    case cancelled
    case failed(String)
}

// Neighbors use the native swipe; distant targets use one direct Space change.
// Never change
// Mission Control preferences or use screen capture, Dock injection, or AX clicks.
@MainActor
final class DesktopSwitcher {
    private var task: Task<Void, Never>?
    private var switchID: UInt64 = 0
    /// The last switch that reported how it ended. Any other that ends was
    /// cancelled, and reports that instead.
    private var reportedSwitchID: UInt64?
    nonisolated static let eventTag: Int64 = 0x4441575350414345
    var isSwitching: Bool { task != nil }

    func cancel() { task?.cancel() }

    private func finishSwitching(id: UInt64, with message: String?,
                                 completion: (DesktopSwitchOutcome) -> Void) {
        if switchID == id {
            task = nil
        }
        reportedSwitchID = id
        completion(message.map { .failed($0) } ?? .arrived)
    }

    func switchTo(
        _ target: UInt64,
        initial: DesktopSelectionSnapshot,
        forceDirectJump: Bool = false,
        allowDirectJump: Bool = true,
        canUseDirectDesktopShortcut: Bool = false,
        allowHeldOption: Bool = false,
        snapshot: @escaping () -> DesktopSelectionSnapshot?,
        teleport: @escaping (UInt64, UInt64) async -> Bool = { _, _ in false },
        instantSwipe: ((Bool) async -> Bool)? = nil,
        missionControlFallback: ((UInt64) async -> Bool)? = nil,
        completion: @escaping (DesktopSwitchOutcome) -> Void
    ) {
        guard task == nil, initial.managerSpaceIDs.contains(target) else { return }
        switchID &+= 1
        let currentSwitchID = switchID
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.switchID == currentSwitchID {
                    self.task = nil
                }
                if self.reportedSwitchID != currentSwitchID {
                    self.reportedSwitchID = currentSwitchID
                    completion(.cancelled)
                }
            }
            // The native menu must finish tracking before posting a shortcut.
            let usesDirectTeleport = allowDirectJump && (forceDirectJump || initial.needsDirectJump(to: target))
            let sleepTime: UInt64 = usesDirectTeleport ? 20_000_000 : (instantSwipe != nil ? 40_000_000 : 150_000_000)
            try? await Task.sleep(nanoseconds: sleepTime)
            guard !Task.isCancelled else { return }
            let inputMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
            let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: inputMask) { [weak self] event in
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.eventTag {
                    self?.cancel()
                }
            }
            let localMonitor = NSEvent.addLocalMonitorForEvents(matching: inputMask) { [weak self] event in
                if event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.eventTag {
                    self?.cancel()
                }
                return event
            }
            defer {
                if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
                if let localMonitor { NSEvent.removeMonitor(localMonitor) }
            }
            guard AccessibilityTrust.isTrustedForAllApplications() else {
                self.finishSwitching(id: currentSwitchID, with: "\(AccessibilityTrust.settingName) access is required to switch desktops.", completion: completion)
                return
            }
            if initial.currentID == target {
                self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                return
            }
            if usesDirectTeleport {
                let blockedModifiers: CGEventFlags = allowHeldOption
                    ? [.maskCommand, .maskControl, .maskShift]
                    : [.maskCommand, .maskControl, .maskAlternate, .maskShift]
                guard let live = snapshot(), live.displayID == initial.displayID,
                      live.orderedSpaceIDs == initial.orderedSpaceIDs,
                      (live.currentID == initial.currentID || forceDirectJump),
                      (forceDirectJump || Self.pointerIsOnDisplay(initial.displayID)),
                      NSEvent.pressedMouseButtons == 0,
                      DesktopNavigationInput.hardwareModifiers.intersection(blockedModifiers).isEmpty else {
                    self.finishSwitching(id: currentSwitchID, with: "The desktop layout or input changed. Open the menu and try again.", completion: completion)
                    return
                }
                if live.currentID == target {
                    self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                    return
                }
                guard await teleport(target, live.currentID) else {
                    self.finishSwitching(id: currentSwitchID, with: "Direct desktop switching is unavailable on this macOS version. No intermediate swipes were sent.", completion: completion)
                    return
                }
                if let observed = snapshot(), observed.currentID == target {
                    self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                    return
                }
                for _ in 0..<20 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    guard !Task.isCancelled else { return }
                    guard let observed = snapshot(), observed.displayID == initial.displayID,
                          observed.orderedSpaceIDs == initial.orderedSpaceIDs else { break }
                    if observed.currentID == target {
                        self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                        return
                    }
                }
                self.finishSwitching(id: currentSwitchID, with: "The direct desktop switch wasn't confirmed. No intermediate swipes were sent.", completion: completion)
                return
            }
            // On macOS 27.3+, prefer the synthetic high-velocity DockControl
            // gesture (~1-frame snap per step) when available. If any hop fails
            // to post or confirm quickly, fall through to native shortcuts or
            // Mission Control fallback starting from the live Space.
            if !allowDirectJump,
               let instantSwipe,
               Self.pointerIsOnDisplay(initial.displayID),
               NSEvent.pressedMouseButtons == 0,
               DesktopNavigationInput.hardwareModifiers.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty {
                for _ in 0..<initial.orderedSpaceIDs.count {
                    guard !Task.isCancelled else { return }
                    guard let live = snapshot(), live.displayID == initial.displayID,
                          live.orderedSpaceIDs == initial.orderedSpaceIDs else {
                        self.finishSwitching(id: currentSwitchID, with: "The desktop layout changed. Open the menu and try again.", completion: completion)
                        return
                    }
                    if live.currentID == target {
                        self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                        return
                    }
                    guard let next = live.nextSpace(toward: target) else {
                        self.finishSwitching(id: currentSwitchID, with: "The selected desktop is no longer available.", completion: completion)
                        return
                    }
                    guard Self.pointerIsOnDisplay(initial.displayID),
                          NSEvent.pressedMouseButtons == 0,
                          DesktopNavigationInput.hardwareModifiers.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty else {
                        break
                    }
                    guard await instantSwipe(next.right) else { break }
                    var arrived = false
                    // Poll tightly (4 ms) so intermediate Spaces clear immediately,
                    // with an 8 ms inter-hop settle verified stall-free on 27.3.1.
                    for _ in 0..<60 {
                        try? await Task.sleep(nanoseconds: 4_000_000)
                        guard !Task.isCancelled else { return }
                        guard let observed = snapshot(),
                              observed.displayID == initial.displayID,
                              observed.orderedSpaceIDs == initial.orderedSpaceIDs else {
                            self.finishSwitching(id: currentSwitchID, with: "The desktop layout changed. Open the menu and try again.", completion: completion)
                            return
                        }
                        if observed.currentID == target {
                            self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                            return
                        }
                        if observed.currentID == next.id {
                            arrived = true
                            break
                        }
                    }
                    guard arrived else { break }
                    try? await Task.sleep(nanoseconds: 8_000_000)
                }
                if !Task.isCancelled, snapshot()?.currentID == target {
                    self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                    return
                }
            }
            // When bridged jumps are unavailable (macOS 27.3+), use macOS's
            // direct "Switch to Desktop N" shortcut if enabled on a single display.
            if !allowDirectJump,
               canUseDirectDesktopShortcut,
               let desktopIndex = initial.desktopIDs.firstIndex(of: target),
               let directShortcut = DesktopNavigationShortcut.currentDirectDesktop(number: desktopIndex + 1),
               Self.pointerIsOnDisplay(initial.displayID),
               NSEvent.pressedMouseButtons == 0,
               DesktopNavigationInput.hardwareModifiers.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty,
               Self.post(directShortcut) {
                for _ in 0..<15 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled else { return }
                    guard let observed = snapshot(),
                          observed.displayID == initial.displayID,
                          observed.orderedSpaceIDs == initial.orderedSpaceIDs else { break }
                    if observed.currentID == target {
                        self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                        return
                    }
                }
            }
            for stepIndex in 0..<initial.orderedSpaceIDs.count {
                guard !Task.isCancelled else { return }
                guard let live = snapshot(), live.displayID == initial.displayID,
                      live.orderedSpaceIDs == initial.orderedSpaceIDs else {
                    self.finishSwitching(id: currentSwitchID, with: "The desktop layout changed. Open the menu and try again.", completion: completion)
                    return
                }
                if live.currentID == target {
                    self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                    return
                }
                guard let next = live.nextSpace(toward: target) else {
                    self.finishSwitching(id: currentSwitchID, with: "The selected desktop is no longer available.", completion: completion)
                    return
                }
                guard Self.pointerIsOnDisplay(initial.displayID) else {
                    if stepIndex == 0, !allowDirectJump, let fallback = missionControlFallback {
                        let switched = await fallback(target)
                        guard !Task.isCancelled else { return }
                        if switched || snapshot()?.currentID == target {
                            self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                            return
                        }
                    }
                    self.finishSwitching(id: currentSwitchID, with: "The pointer moved to a different display.", completion: completion)
                    return
                }
                guard NSEvent.pressedMouseButtons == 0,
                      DesktopNavigationInput.hardwareModifiers.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty else {
                    self.finishSwitching(id: currentSwitchID, with: "A mouse button or modifier key is being held. Release it and try again.", completion: completion)
                    return
                }
                guard let shortcut = DesktopNavigationShortcut.current(right: next.right) else {
                    if !allowDirectJump, let fallback = missionControlFallback {
                        let switched = await fallback(target)
                        guard !Task.isCancelled else { return }
                        if switched || snapshot()?.currentID == target {
                            self.finishSwitching(id: currentSwitchID, with: nil, completion: completion)
                            return
                        }
                    }
                    self.finishSwitching(id: currentSwitchID, with: "Enable Move left a space and Move right a space in System Settings > Keyboard > Keyboard Shortcuts > Mission Control.", completion: completion)
                    return
                }
                guard Self.post(shortcut) else {
                    self.finishSwitching(id: currentSwitchID, with: "macOS could not send the desktop shortcut.", completion: completion)
                    return
                }
                var arrived = false
                let isFinalStep = next.id == target
                // Poll only during a user-requested switch. Give intermediate slides
                // time to settle before sending another key; finish immediately on
                // the final destination.
                for attempt in 0..<15 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled, let observed = snapshot(),
                          observed.orderedSpaceIDs == initial.orderedSpaceIDs else { break }
                    if observed.currentID != live.currentID && observed.currentID != next.id { break }
                    if observed.currentID == next.id && (isFinalStep || attempt >= 6) {
                        arrived = true
                        break
                    }
                }
                guard arrived else {
                    guard !Task.isCancelled else { return }
                    self.finishSwitching(id: currentSwitchID, with: "The desktop switch wasn't confirmed. Navigation stopped without changing your settings.", completion: completion)
                    return
                }
            }
            self.finishSwitching(id: currentSwitchID, with: snapshot()?.currentID == target ? nil : "The selected desktop could not be reached.", completion: completion)
        }
    }

    private static func pointerIsOnDisplay(_ displayID: CGDirectDisplayID) -> Bool {
        guard let point = CGEvent(source: nil)?.location else { return false }
        return CGDisplayBounds(displayID).contains(point)
    }

    private static func post(_ shortcut: DockShortcut) -> Bool {
        let releaseFlags = DesktopNavigationInput.hardwareModifiers.union(
            CGEventSource.flagsState(.hidSystemState).intersection(.maskAlphaShift)
        )
        guard let (down, up) = DesktopNavigationInput.events(for: shortcut, releaseFlags: releaseFlags) else { return false }
        down.setIntegerValueField(.eventSourceUserData, value: eventTag)
        up.setIntegerValueField(.eventSourceUserData, value: eventTag)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }
}

struct DesktopApplicationIcon {
    let name: String
    let image: NSImage
    var bundleIdentifier: String? = nil
    var processIdentifier: pid_t? = nil
}

private final class DesktopNumberLabel: NSTextField {
    // The cell draws its own text and shadow. Menu vibrancy otherwise treats
    // both as foreground artwork and can turn the black shadow into a halo.
    override var allowsVibrancy: Bool { false }
}

final class DesktopLabelCell: NSTextFieldCell {
    var isPillActive: Bool = false {
        didSet {
            if oldValue != isPillActive { controlView?.needsDisplay = true }
        }
    }
    var isKeyboardSelected: Bool = false {
        didSet {
            if oldValue != isKeyboardSelected { controlView?.needsDisplay = true }
        }
    }
    var isDesktopHovered: Bool = false {
        didSet {
            if oldValue != isDesktopHovered { controlView?.needsDisplay = true }
        }
    }
    var representsFullscreenSpace: Bool = false {
        didSet {
            if oldValue != representsFullscreenSpace { controlView?.needsDisplay = true }
        }
    }
    var activePillColor: NSColor = .systemBlue {
        didSet {
            if oldValue != activePillColor { controlView?.needsDisplay = true }
        }
    }
    /// The current desktop's number sits on an accent pill; the keyboard-
    /// selected one is bold with a shadow.
    var showsPill: Bool { isPillActive }
    var isBoldWithShadow: Bool { isKeyboardSelected }

    override func drawingRect(forBounds rect: NSRect) -> NSRect { rect }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }

    func shadowForText(color: NSColor, bold: Bool, appearance: NSAppearance) -> NSShadow {
        if isDesktopHovered && !representsFullscreenSpace {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black
            shadow.shadowOffset = NSSize(width: 0, height: -1.25)
            shadow.shadowBlurRadius = 3.0
            return shadow
        }

        var luminance: CGFloat = 1.0
        appearance.performAsCurrentDrawingAppearance {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            luminance = 0.299 * resolved.redComponent + 0.587 * resolved.greenComponent + 0.114 * resolved.blueComponent
        }

        let shadow = NSShadow()
        // White text = Black Shadow. Black Text = White Shadow.
        if luminance > 0.5 {
            // Light / White text -> Crisp Black Shadow
            shadow.shadowColor = NSColor.black.withAlphaComponent(bold ? 0.85 : 0.45)
            shadow.shadowOffset = NSSize(width: 0, height: -1.0)
            shadow.shadowBlurRadius = bold ? 2.5 : 1.2
        } else {
            // Dark / Black text -> Crisp White Shadow
            shadow.shadowColor = NSColor.white.withAlphaComponent(bold ? 0.70 : 0.40)
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.shadowBlurRadius = bold ? 1.8 : 1.0
        }
        return shadow
    }

    /// A full-screen app's smaller name would sit high on the numbers' line.
    /// How far down its first line's capitals center on the digits; a second
    /// line hangs below.
    private func fullscreenNameOffset(_ text: NSAttributedString) -> CGFloat {
        guard representsFullscreenSpace, text.length > 0,
              let nameFont = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return 0 }
        let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        return (numberFont.ascender - numberFont.capHeight / 2) - (nameFont.ascender - nameFont.capHeight / 2)
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let activeAppearance = controlView.effectiveAppearance
        let isDark = (activeAppearance.bestMatch(from: [.darkAqua, .aqua])
            ?? NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua])
            ?? .aqua) == .darkAqua

        if showsPill {
            let pillText = NSMutableAttributedString(attributedString: attributedStringValue)
            let fullRange = NSRange(location: 0, length: pillText.length)
            pillText.removeAttribute(.shadow, range: fullRange)

            let textColor = NSColor.white
            pillText.addAttribute(.foregroundColor, value: textColor, range: fullRange)

            if isBoldWithShadow && !representsFullscreenSpace {
                pillText.addAttribute(
                    .font,
                    value: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                    range: fullRange
                )
            }

            let shadow = shadowForText(color: textColor, bold: isBoldWithShadow, appearance: activeAppearance)
            pillText.addAttribute(.shadow, value: shadow, range: fullRange)

            // A full-screen app's name may wrap, so its pill measures it within
            // the label; a second line makes the pill taller.
            let textSize = representsFullscreenSpace
                ? pillText.boundingRect(with: NSSize(width: cellFrame.width, height: .greatestFiniteMagnitude),
                                        options: [.usesLineFragmentOrigin, .usesFontLeading]).size
                : pillText.size()
            let pillWidth = min(cellFrame.width, max(17.0, ceil(textSize.width) + 6.0))
            let pillHeight = representsFullscreenSpace
                ? min(cellFrame.height, max(14.0, ceil(textSize.height) + 3.0))
                : 14.0
            let pillRect = NSRect(
                x: floor(cellFrame.midX - pillWidth / 2.0),
                y: floor(cellFrame.minY),
                width: pillWidth,
                height: pillHeight
            )

            activePillColor.setFill()
            let pill = NSBezierPath(roundedRect: pillRect, xRadius: 3.5, yRadius: 3.5)
            pill.fill()

            var textFrame = cellFrame
            textFrame.origin.y += fullscreenNameOffset(pillText)
            pillText.draw(with: textFrame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        } else {
            let styledText = NSMutableAttributedString(attributedString: attributedStringValue)
            let fullRange = NSRange(location: 0, length: styledText.length)
            styledText.removeAttribute(.shadow, range: fullRange)

            let textColor: NSColor
            if isBoldWithShadow {
                if !representsFullscreenSpace {
                    styledText.addAttribute(
                        .font,
                        value: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .bold),
                        range: fullRange
                    )
                }
                textColor = isDark ? NSColor.white : NSColor.labelColor
                styledText.addAttribute(.foregroundColor, value: textColor, range: fullRange)
            } else {
                textColor = isDark ? NSColor.white : NSColor.labelColor
                styledText.addAttribute(.foregroundColor, value: textColor, range: fullRange)
            }

            let shadow = shadowForText(color: textColor, bold: isBoldWithShadow, appearance: activeAppearance)
            styledText.addAttribute(.shadow, value: shadow, range: fullRange)
            var textFrame = cellFrame
            textFrame.origin.y += fullscreenNameOffset(styledText)
            styledText.draw(with: textFrame, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        }
    }
}

/// A departing tile's number label image during a deletion reflow; never takes clicks.
private final class DesktopReflowSnapshotView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Hosts a departing tile's live copy during a deletion reflow; never takes clicks.
private final class DesktopReflowReplicaHost: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class DesktopTileCell: NSButtonCell {
    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        frame // The number is displayed by the label above the button.
    }
}

private final class DesktopDragPreview: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Replaces the outline drawn around the dragged tile's image.
    func setOutline(_ outline: NSView?) {
        subviews.forEach { $0.removeFromSuperview() }
        guard let outline else { return }
        outline.frame = bounds
        addSubview(outline)
    }
}

/// A desktop box's measurements. Its app icons sit in its corners, and its
/// corners are shaped like theirs and run parallel to them.
/// Small pictures of each desktop's own wallpaper for its box, made in
/// the background. Only from places DockAway may read without macOS
/// stopping to ask; anywhere else, the boxes go without.
@MainActor
/// A desktop's wallpaper for its box, plain and slightly blurred: the
/// blurred one sits behind app icons so they stand out from it.
final class DesktopWallpaperPreview {
    let plain: NSImage
    let blurred: NSImage
    init(plain: NSImage, blurred: NSImage) {
        self.plain = plain
        self.blurred = blurred
    }
}

final class DesktopWallpaperThumbnails {
    static let shared = DesktopWallpaperThumbnails()
    static let didChangeNotification = Notification.Name("DesktopWallpaperThumbnailsDidChange")
    /// "Show Wallpaper in Desktop Boxes", off by default. While it's off,
    /// no wallpaper or record of them is read.
    static let preferenceKey = "showWallpaperInDesktopBoxes"
    static var isEnabled: Bool { UserDefaults.standard.bool(forKey: preferenceKey) }
    /// Whether DockAway may read a wallpaper file without macOS stopping to
    /// ask, set by the app delegate. Until then, nothing is read.
    var canRead: (URL) -> Bool = { _ in false }

    private struct Thumbnail: @unchecked Sendable { let image: CGImage?; let blurred: CGImage? }
    /// macOS's record of every desktop's wallpaper, as read from disk.
    private struct Store: @unchecked Sendable { let root: [String: Any]? }

    /// By file and its modification date, so an edited wallpaper is redrawn.
    private var thumbnails: [String: DesktopWallpaperPreview] = [:]
    private var loading = Set<String>()
    private var failed = Set<String>()
    /// Each box asks as the row refreshes, so one lookup serves a moment.
    private var recentURLs: [UInt64: (url: URL?, at: TimeInterval)] = [:]
    private var spaceUUIDs: (byID: [UInt64: String], at: TimeInterval) = ([:], -1)
    private var store: [String: Any]?
    private var storeModified: Date?
    private var storeLoading = false
    private var storeRead = false
    private var storeCheckedAt: TimeInterval = -1

    /// Clears cached unreadable/failed lookups after the person approves
    /// wallpaper folder access so desktop boxes immediately load thumbnails.
    func resetAccessCache() {
        recentURLs.removeAll()
        failed.removeAll()
        storeCheckedAt = -1
    }

    func purgeCaches() {
        thumbnails.removeAll()
        recentURLs.removeAll()
        failed.removeAll()
        spaceUUIDs = ([:], -1)
        store = nil
        storeModified = nil
        storeRead = false
        storeCheckedAt = -1
    }

    /// Triggers an immediate off-main-thread thumbnail read for the current
    /// desktop on each display so macOS presents any needed folder permission
    /// prompt right after the person clicks Proceed.
    func prefetchCurrentDisplays() {
        guard Self.isEnabled else { return }
        for screen in NSScreen.screens {
            guard let url = NSWorkspace.shared.desktopImageURL(for: screen),
                  let readableURL = readable(url) else { continue }
            let modified = (try? readableURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970 ?? 0
            let key = "\(readableURL.path)|\(modified)"
            guard thumbnails[key] == nil, !loading.contains(key), !failed.contains(key) else { continue }
            loading.insert(key)
            DispatchQueue.global(qos: .utility).async {
                let image = Self.thumbnail(at: readableURL)
                let thumbnail = Thumbnail(image: image, blurred: image.flatMap(Self.blurred))
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        let provider = DesktopWallpaperThumbnails.shared
                        provider.loading.remove(key)
                        guard let image = thumbnail.image, let blurred = thumbnail.blurred else {
                            provider.failed.insert(key)
                            return
                        }
                        if provider.thumbnails.count >= 16 { provider.thumbnails.removeAll() }
                        provider.thumbnails[key] = DesktopWallpaperPreview(
                            plain: NSImage(cgImage: image, size: .zero),
                            blurred: NSImage(cgImage: blurred, size: .zero))
                        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
                    }
                }
            }
        }
    }

    /// The picture for one desktop's box: that desktop's own wallpaper.
    func image(forSpace spaceID: UInt64, on displayID: CGDirectDisplayID,
               currentSpaceID: UInt64) -> DesktopWallpaperPreview? {
        guard Self.isEnabled else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        let url: URL?
        if let recent = recentURLs[spaceID], now - recent.at < 1 {
            url = recent.url
        } else {
            url = wallpaperURL(forSpace: spaceID, on: displayID, currentSpaceID: currentSpaceID, now: now)
                .flatMap { self.readable($0) }
            recentURLs[spaceID] = (url, now)
        }
        guard let url else { return nil }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)|\(modified)"
        if let image = thumbnails[key] { return image }
        guard !loading.contains(key), !failed.contains(key) else { return nil }
        loading.insert(key)
        DispatchQueue.global(qos: .utility).async {
            let image = Self.thumbnail(at: url)
            let thumbnail = Thumbnail(image: image, blurred: image.flatMap(Self.blurred))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let provider = DesktopWallpaperThumbnails.shared
                    provider.loading.remove(key)
                    guard let image = thumbnail.image, let blurred = thumbnail.blurred else {
                        provider.failed.insert(key)
                        return
                    }
                    if provider.thumbnails.count >= 16 { provider.thumbnails.removeAll() }
                    provider.thumbnails[key] = DesktopWallpaperPreview(
                        plain: NSImage(cgImage: image, size: .zero),
                        blurred: NSImage(cgImage: blurred, size: .zero))
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
                }
            }
        }
        return nil
    }

    /// The desktop showing now is asked about directly; the others come
    /// from macOS's record of each desktop's wallpaper.
    private func wallpaperURL(forSpace spaceID: UInt64, on displayID: CGDirectDisplayID,
                              currentSpaceID: UInt64, now: TimeInterval) -> URL? {
        let currentURL = {
            NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
            }.flatMap { NSWorkspace.shared.desktopImageURL(for: $0) }
        }
        if spaceID == currentSpaceID { return currentURL() }
        refreshStoreIfChanged(now: now)
        guard let store,
              let unmanagedDisplayUUID = CGDisplayCreateUUIDFromDisplayID(displayID) else { return nil }
        let displayUUID = CFUUIDCreateString(nil, unmanagedDisplayUUID.takeRetainedValue()) as String
        guard let choice = Self.choice(in: store, space: uuid(ofSpace: spaceID, now: now), display: displayUUID)
        else { return nil }
        // The same choice as the desktop showing now, such as one of macOS's
        // own wallpapers that the record names without a file: the same
        // picture macOS gives for this desktop.
        if let current = Self.choice(in: store, space: uuid(ofSpace: currentSpaceID, now: now), display: displayUUID),
           (choice as NSDictionary).isEqual(to: current) {
            return currentURL()
        }
        return Self.imageURL(of: choice)
    }

    /// The wallpaper chosen for a desktop: the most specific choice wins,
    /// this desktop on this display, then this desktop, then the display's
    /// own, then every desktop's.
    private static func choice(in store: [String: Any], space spaceUUID: String?,
                               display displayUUID: String) -> [String: Any]? {
        let space = spaceUUID.flatMap { (store["Spaces"] as? [String: Any])?[$0] as? [String: Any] }
        let candidates: [Any?] = [
            (space?["Displays"] as? [String: Any])?[displayUUID],
            space?["Default"],
            (store["Displays"] as? [String: Any])?[displayUUID],
            store["AllSpacesAndDisplays"],
            store["SystemDefault"]
        ]
        for candidate in candidates {
            guard let entry = candidate as? [String: Any],
                  let desktop = entry["Desktop"] as? [String: Any],
                  let content = desktop["Content"] as? [String: Any],
                  let first = (content["Choices"] as? [[String: Any]])?.first else { continue }
            return first
        }
        return nil
    }

    /// A picture wallpaper's file. Other kinds, such as aerials, have none.
    private static func imageURL(of choice: [String: Any]) -> URL? {
        guard choice["Provider"] as? String == "com.apple.wallpaper.choice.image",
              let data = choice["Configuration"] as? Data,
              let configuration = try? PropertyListSerialization.propertyList(from: data, format: nil)
                as? [String: Any],
              let relative = (configuration["url"] as? [String: Any])?["relative"] as? String,
              let url = URL(string: relative), url.isFileURL else { return nil }
        return url
    }

    private static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.apple.wallpaper/Store/Index.plist")
    }

    /// Reads the record again, in the background, once it has changed.
    private func refreshStoreIfChanged(now: TimeInterval) {
        guard now - storeCheckedAt >= 1, !storeLoading else { return }
        storeCheckedAt = now
        let url = Self.storeURL
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        // Read once per change, even if it can't be read, so a missing
        // record isn't tried again every second.
        guard modified != storeModified || !storeRead else { return }
        storeLoading = true
        DispatchQueue.global(qos: .utility).async {
            let root = (try? Data(contentsOf: url)).flatMap {
                try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
            }
            let loaded = Store(root: root)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let provider = DesktopWallpaperThumbnails.shared
                    provider.storeLoading = false
                    provider.storeRead = true
                    provider.storeModified = modified
                    provider.store = loaded.root
                    provider.recentURLs.removeAll()
                    guard loaded.root != nil else { return }
                    NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
                }
            }
        }
    }

    private func uuid(ofSpace spaceID: UInt64, now: TimeInterval) -> String? {
        if now - spaceUUIDs.at >= 1 || spaceUUIDs.byID[spaceID] == nil {
            spaceUUIDs = (Self.currentSpaceUUIDs(), now)
        }
        return spaceUUIDs.byID[spaceID]
    }

    private static func currentSpaceUUIDs() -> [UInt64: String] {
        typealias MainConnection = @convention(c) () -> Int32
        typealias CopySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let main = dlsym(handle, "SLSMainConnectionID") ?? dlsym(handle, "CGSMainConnectionID"),
              let copy = dlsym(handle, "SLSCopyManagedDisplaySpaces") ?? dlsym(handle, "CGSCopyManagedDisplaySpaces"),
              let displays = unsafeBitCast(copy, to: CopySpaces.self)(unsafeBitCast(main, to: MainConnection.self)())?
                .takeRetainedValue() as? [[String: Any]] else { return [:] }
        var uuids: [UInt64: String] = [:]
        for display in displays {
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let uuid = space["uuid"] as? String, !uuid.isEmpty,
                      let id = (space["id64"] as? NSNumber) ?? (space["ManagedSpaceID"] as? NSNumber) else { continue }
                uuids[id.uint64Value] = uuid
            }
        }
        return uuids
    }

    /// The file to read for a wallpaper, if DockAway may read it without
    /// macOS stopping to ask.
    private func readable(_ wallpaper: URL) -> URL? {
        guard wallpaper.isFileURL else { return nil }
        var url = wallpaper
        // "Black Out Menu Bar for Filled Screens" puts up a copy with a black
        // band; its plain twin is the same picture without it.
        if url.path.contains("/DockAway/Menu Bar Wallpapers/"), url.lastPathComponent.hasSuffix("-band.jpg") {
            let name = url.lastPathComponent.replacingOccurrences(of: "-band.jpg", with: "-plain.jpg")
            url = url.deletingLastPathComponent().appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        }
        return canRead(url) ? url : nil
    }

    /// A slight blur, about a point and a half once the picture is in its box.
    private nonisolated static func blurred(_ image: CGImage) -> CGImage? {
        autoreleasepool {
            let source = CIImage(cgImage: image)
            let blurred = source.clampedToExtent().applyingGaussianBlur(sigma: 2.4).cropped(to: source.extent)
            let context = CIContext(options: [
                .useSoftwareRenderer: true,
                .cacheIntermediates: false
            ])
            return context.createCGImage(blurred, from: source.extent)
        }
    }

    private nonisolated static func thumbnail(at url: URL) -> CGImage? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 192
            ] as CFDictionary)
        }
    }
}

enum DesktopBoxMetrics {
    /// The visible squircle of a macOS app icon within its image.
    static let iconBodyFraction: CGFloat = 824.0 / 1024.0
    /// A macOS 26 app icon's continuous corner, relative to its visible width.
    static let iconCornerFraction: CGFloat = 0.258
    static let outlineWidth: CGFloat = 1.5
    /// Between the outline and the icons.
    static let padding: CGFloat = 2
    /// Between neighboring icons, across and down alike.
    static let iconGap: CGFloat = 2
    static let width: CGFloat = 42
    /// Extra room around a desktop's only icon, which would look oversized
    /// filling the box.
    static let singleIconInset: CGFloat = 5
    /// Two columns of icons fill the box's width.
    static let iconSize = (width - 2 * (outlineWidth + padding) - iconGap) / 2
    static func height(rows: Int) -> CGFloat {
        CGFloat(rows) * iconSize + CGFloat(rows - 1) * iconGap + 2 * (outlineWidth + padding)
    }
    static let compactHeight = height(rows: 2)
    /// For a row holding a desktop with more than four apps.
    static let tallHeight = height(rows: 3)
    /// A corner icon's radius, plus the padding and the outline around it.
    static let cornerRadius = iconCornerFraction * iconSize + padding + outlineWidth

    /// A full-screen app's box: its icon's own shape, as big as a box and
    /// centered in it.
    static func iconShape(in rect: CGRect) -> (rect: CGRect, radius: CGFloat) {
        let side = min(rect.width, rect.height)
        return (CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side),
                iconCornerFraction * side)
    }

    /// The box's shape, with app-icon corners. An inset shape passes a
    /// radius reduced by the inset so it stays parallel.
    static func path(in rect: CGRect, radius: CGFloat = cornerRadius) -> CGPath {
        RoundedRectangle(cornerRadius: max(0, radius), style: .continuous).path(in: rect).cgPath
    }

    static func bezierPath(in rect: CGRect, radius: CGFloat = cornerRadius) -> NSBezierPath {
        NSBezierPath(cgPath: path(in: rect, radius: radius))
    }
}

@available(macOS 26.0, *)
private final class DesktopGlassOutlineView: NSGlassEffectView {
    var outlineWidth: CGFloat = 1.5 {
        didSet {
            if oldValue != outlineWidth { updateOutlineMask() }
        }
    }
    /// Follows a full-screen app's icon instead of a desktop box.
    var isIconShaped = false {
        didSet {
            if oldValue != isIconShaped { updateOutlineMask() }
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        style = .regular
        cornerRadius = DesktopBoxMetrics.cornerRadius
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateOutlineMask()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateOutlineMask() {
        guard bounds.width > outlineWidth * 2, bounds.height > outlineWidth * 2 else { return }
        let shape = isIconShaped
            ? DesktopBoxMetrics.iconShape(in: bounds)
            : (rect: bounds, radius: DesktopBoxMetrics.cornerRadius)
        if cornerRadius != shape.radius { cornerRadius = shape.radius }
        let path = CGMutablePath()
        path.addPath(DesktopBoxMetrics.path(in: shape.rect, radius: shape.radius))
        let inner = shape.rect.insetBy(dx: outlineWidth, dy: outlineWidth)
        path.addPath(DesktopBoxMetrics.path(in: inner, radius: shape.radius - outlineWidth))
        let mask = CAShapeLayer()
        mask.frame = bounds
        mask.path = path
        mask.fillRule = .evenOdd
        mask.fillColor = NSColor.black.cgColor
        layer?.mask = mask
    }
}

final class DesktopTileButton: NSButton {
    // Busy operations block input without flashing the native disabled bezel.
    var interactionBlocked = false

    override func mouseDown(with event: NSEvent) {
        guard !interactionBlocked else { return }
        super.mouseDown(with: event)
    }

    override func performClick(_ sender: Any?) {
        guard !interactionBlocked else { return }
        super.performClick(sender)
    }

    override func accessibilityPerformPress() -> Bool {
        guard !interactionBlocked else { return false }
        return super.accessibilityPerformPress()
    }

    override func isAccessibilityEnabled() -> Bool {
        !interactionBlocked && super.isAccessibilityEnabled()
    }

    private var suppressNextFocusAnimation = false

    var isKeyboardFocused = false {
        didSet {
            let animated = !suppressNextFocusAnimation
            suppressNextFocusAnimation = false
            if oldValue != isKeyboardFocused {
                applyFocusScale(animated: animated)
                (superview as? DesktopTilesView)?.updateFocusForTile(self, focused: isKeyboardFocused)
                needsDisplay = true
            }
        }
    }

    func setKeyboardFocused(_ focused: Bool, animated: Bool) {
        suppressNextFocusAnimation = !animated
        isKeyboardFocused = focused
        suppressNextFocusAnimation = false
    }
    var belongsToActiveDisplay = true
    var representsFullscreenSpace = false {
        didSet {
            needsDisplay = true
            if oldValue != representsFullscreenSpace { needsLayout = true }
        }
    }
    var showsFullscreenOutline = false { didSet { needsDisplay = true } }
    var canReorder = false
    var isDropTarget = false { didSet { needsDisplay = true } }
    var applicationIcons: [DesktopApplicationIcon] = [] {
        didSet {
            needsDisplay = true
            if oldValue.isEmpty != applicationIcons.isEmpty { needsLayout = true }
        }
    }
    /// A full-screen app's tile is its icon, as big as a desktop box, and its
    /// outline follows the icon's shape.
    private var showsIconAsBox: Bool { representsFullscreenSpace && !applicationIcons.isEmpty }
    /// Where the outline goes and how round its corners are.
    private var outlineShape: (rect: CGRect, radius: CGFloat) {
        showsIconAsBox ? DesktopBoxMetrics.iconShape(in: bounds) : (bounds, DesktopBoxMetrics.cornerRadius)
    }
    /// The display's wallpaper, drawn behind the icons.
    var wallpaper: DesktopWallpaperPreview? {
        didSet { if wallpaper !== oldValue { needsDisplay = true } }
    }
    var isTileHovered = false {
        didSet {
            guard oldValue != isTileHovered else { return }
            needsDisplay = true
            hoverStateChanged?(isTileHovered)
        }
    }
    var hoverStateChanged: ((Bool) -> Void)?
    var showsDesktopOutline: Bool {
        isTileHovered || isDropTarget || (representsFullscreenSpace && showsFullscreenOutline)
    }
    private weak var glassOutline: NSView?
    private let focusGlowLayer = CAShapeLayer()
    /// What the tile says when you point at it.
    var desktopToolTip: String? {
        didSet { applyToolTip() }
    }
    /// While a desktop is held or dragged, a tooltip would follow the
    /// pointer and cover the dragged desktop's number.
    var hidesToolTip = false {
        didSet { applyToolTip() }
    }

    private func applyToolTip() {
        let shown = hidesToolTip ? nil : desktopToolTip
        if toolTip != shown { toolTip = shown }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        focusGlowLayer.masksToBounds = false
        focusGlowLayer.opacity = 0
        focusGlowLayer.isHidden = true
        layer?.addSublayer(focusGlowLayer)
        installGlassOutlineIfAvailable()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.masksToBounds = false
        focusGlowLayer.masksToBounds = false
        focusGlowLayer.opacity = 0
        focusGlowLayer.isHidden = true
        layer?.addSublayer(focusGlowLayer)
        installGlassOutlineIfAvailable()
    }

    private func installGlassOutlineIfAvailable() {
        guard #available(macOS 26.0, *) else { return }
        let glass = DesktopGlassOutlineView(frame: bounds)
        glass.autoresizingMask = [.width, .height]
        addSubview(glass, positioned: .below, relativeTo: nil)
        glassOutline = glass
    }

    /// The tile as an image to drag. A snapshot draws glass as a solid black
    /// box, ignoring its mask and even its being hidden, so it's taken without
    /// the outline; `makeDragOutline()` gives the dragged image its own.
    func dragImage() -> NSImage? {
        let glass = glassOutline
        glass?.removeFromSuperview()
        defer { if let glass { addSubview(glass, positioned: .below, relativeTo: nil) } }
        guard let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: bitmap)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    /// A live glass outline matching this tile's, for the dragged image.
    func makeDragOutline() -> NSView? {
        guard #available(macOS 26.0, *), let source = glassOutline as? DesktopGlassOutlineView else { return nil }
        let outline = DesktopGlassOutlineView(frame: bounds)
        outline.tintColor = source.tintColor
        outline.outlineWidth = source.outlineWidth
        outline.isIconShaped = source.isIconShaped
        outline.autoresizingMask = [.width, .height]
        return outline
    }

    override func layout() {
        super.layout()
        let shape = outlineShape
        if #available(macOS 26.0, *), let glass = glassOutline as? DesktopGlassOutlineView {
            glass.isIconShaped = showsIconAsBox
            glass.frame = shape.rect
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusGlowLayer.frame = bounds
        focusGlowLayer.path = DesktopBoxMetrics.path(in: shape.rect.insetBy(dx: 0.75, dy: 0.75),
                                                     radius: shape.radius - 0.75)
        if isKeyboardFocused {
            applyFocusScale(animated: false)
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isKeyboardFocused = false
            layer?.removeAnimation(forKey: "focusScale")
            focusGlowLayer.removeAnimation(forKey: "focusGlow")
            layer?.setAffineTransform(.identity)
            layer?.zPosition = 0
            focusGlowLayer.opacity = 0
            focusGlowLayer.isHidden = true
            (superview as? DesktopTilesView)?.updateFocusForTile(self, focused: false)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isKeyboardFocused {
            applyFocusScale(animated: false)
        }
    }

    private func applyFocusScale(animated: Bool) {
        guard let layer else { return }
        let isFocused = isKeyboardFocused
        let scale: CGFloat = isFocused ? 1.08 : 1.0
        let transform: CGAffineTransform
        if isFocused {
            transform = CGAffineTransform(translationX: bounds.width / 2, y: bounds.height / 2)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.width / 2, y: -bounds.height / 2)
        } else {
            transform = .identity
        }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let targetGlowOpacity: Float = isFocused ? 1.0 : 0.0

        layer.zPosition = isFocused ? 3 : (showsDesktopOutline ? 1 : 0)

        let accent = NSColor.controlAccentColor
        focusGlowLayer.strokeColor = accent.cgColor
        focusGlowLayer.lineWidth = 2.0
        focusGlowLayer.fillColor = nil
        focusGlowLayer.shadowColor = accent.cgColor
        focusGlowLayer.shadowRadius = 4.0
        focusGlowLayer.shadowOffset = .zero
        focusGlowLayer.shadowOpacity = isDark ? 0.85 : 0.65

        if isFocused {
            focusGlowLayer.isHidden = false
        }

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            let duration: TimeInterval = isFocused ? 0.14 : 0.16
            let timing = CAMediaTimingFunction(name: isFocused ? .easeOut : .easeInEaseOut)

            let animTransform = CABasicAnimation(keyPath: "transform")
            animTransform.duration = duration
            animTransform.timingFunction = timing
            animTransform.fromValue = layer.transform
            animTransform.toValue = CATransform3DMakeAffineTransform(transform)
            layer.add(animTransform, forKey: "focusScale")

            let animGlow = CABasicAnimation(keyPath: "opacity")
            animGlow.duration = duration
            animGlow.timingFunction = timing
            animGlow.fromValue = focusGlowLayer.opacity
            animGlow.toValue = targetGlowOpacity
            focusGlowLayer.add(animGlow, forKey: "focusGlow")
        } else {
            layer.removeAnimation(forKey: "focusScale")
            focusGlowLayer.removeAnimation(forKey: "focusGlow")
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setAffineTransform(transform)
        focusGlowLayer.opacity = targetGlowOpacity
        if !isFocused {
            focusGlowLayer.isHidden = true
        }
        CATransaction.commit()
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        superview?.setNeedsDisplay(frame.insetBy(dx: -12, dy: -12))
    }

    /// Where each app icon's image goes. Icons sit in the box's corners,
    /// spaced as evenly as its outline: a pair side by side or stacked, and
    /// an odd one out centered on the last row. One app gets a large icon. In a
    /// tall box, up to four icons stay at its top.
    static func iconFrames(count: Int, in bounds: NSRect) -> [NSRect] {
        let metrics = DesktopBoxMetrics.self
        let visibleCount = min(6, max(0, count))
        let inset = metrics.outlineWidth + metrics.padding
        let inner = bounds.insetBy(dx: inset, dy: inset)
        let gap = metrics.iconGap
        let isTall = bounds.height > metrics.compactHeight + 0.5
        let bodies: [NSRect]
        switch visibleCount {
        case 0:
            return []
        case 1:
            let size = min(inner.width, inner.height) - 2 * metrics.singleIconInset
            bodies = [NSRect(x: inner.midX - size / 2, y: inner.midY - size / 2, width: size, height: size)]
        case 2 where isTall:
            let size = min(inner.width, (inner.height - gap) / 2)
            let top = inner.midY - size - gap / 2
            bodies = (0..<2).map {
                NSRect(x: inner.midX - size / 2, y: top + CGFloat($0) * (size + gap), width: size, height: size)
            }
        case 2:
            let size = min(inner.height, (inner.width - gap) / 2)
            bodies = [NSRect(x: inner.minX, y: inner.midY - size / 2, width: size, height: size),
                      NSRect(x: inner.maxX - size, y: inner.midY - size / 2, width: size, height: size)]
        default:
            let rows = (visibleCount + 1) / 2
            let size = min((inner.width - gap) / 2, (inner.height - CGFloat(rows - 1) * gap) / CGFloat(rows))
            // Rows keep the icons' spacing from the top corners down, even
            // when a tall box has fewer of them than it holds.
            let rowStep = min((inner.height - size) / CGFloat(rows - 1), size + gap)
            bodies = (0..<visibleCount).map { index in
                let y = inner.minY + CGFloat(index / 2) * rowStep
                let x: CGFloat
                if visibleCount % 2 == 1 && index == visibleCount - 1 { x = inner.midX - size / 2 }
                else { x = index % 2 == 0 ? inner.minX : inner.maxX - size }
                return NSRect(x: x, y: y, width: size, height: size)
            }
        }
        // An icon's image has a margin around its visible squircle.
        return bodies.map { body in
            let size = body.width / metrics.iconBodyFraction
            return NSRect(x: body.midX - size / 2, y: body.midY - size / 2, width: size, height: size)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let icons = applicationIcons
        if let preview = wallpaper, !representsFullscreenSpace,
           case let wallpaper = icons.isEmpty ? preview.plain : preview.blurred,
           wallpaper.size.width > 0, wallpaper.size.height > 0 {
            // A tiny desktop: the wallpaper fills the box, cropped like the
            // screen's own, with the apps on top of it.
            NSGraphicsContext.saveGraphicsState()
            DesktopBoxMetrics.bezierPath(in: bounds.insetBy(dx: 1, dy: 1),
                                         radius: DesktopBoxMetrics.cornerRadius - 1).addClip()
            let size = wallpaper.size
            let scale = max(bounds.width / size.width, bounds.height / size.height)
            let drawn = NSRect(x: bounds.midX - size.width * scale / 2, y: bounds.midY - size.height * scale / 2,
                               width: size.width * scale, height: size.height * scale)
            NSGraphicsContext.current?.imageInterpolation = .high
            wallpaper.draw(in: drawn, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        } else if !representsFullscreenSpace {
            // Every desktop's box gets a faint fill behind its apps, so it
            // reads as a desktop rather than an outline with icons in it.
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            NSColor.labelColor.withAlphaComponent(isDark ? 0.1 : 0.06).setFill()
            DesktopBoxMetrics.bezierPath(in: bounds.insetBy(dx: 1, dy: 1),
                                         radius: DesktopBoxMetrics.cornerRadius - 1).fill()
        }
        let frames: [NSRect]
        if showsIconAsBox {
            // The icon's visible squircle is the box; its image has a margin.
            let body = outlineShape.rect
            let size = body.width / DesktopBoxMetrics.iconBodyFraction
            frames = [NSRect(x: body.midX - size / 2, y: body.midY - size / 2, width: size, height: size)]
        } else {
            frames = Self.iconFrames(count: icons.count, in: bounds)
        }
        for (index, rect) in frames.enumerated() {
            if icons.count > 6 && index == 5 {
                let text = "+\(icons.count - 5)" as NSString
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.labelColor]
                let size = text.size(withAttributes: attributes)
                text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                          withAttributes: attributes)
            } else {
                NSGraphicsContext.current?.imageInterpolation = .high
                icons[index].image.draw(in: backingAlignedRect(rect, options: [.alignAllEdgesNearest]), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
        }
        if #available(macOS 26.0, *), let glass = glassOutline as? DesktopGlassOutlineView {
            let persistentFullscreen = representsFullscreenSpace && showsFullscreenOutline
            if isKeyboardFocused {
                glass.tintColor = NSColor.controlAccentColor
                glass.outlineWidth = 2.25
            } else if showsDesktopOutline {
                if persistentFullscreen || contentTintColor == .systemGreen {
                    glass.tintColor = .systemGreen
                } else if !belongsToActiveDisplay {
                    glass.tintColor = .white
                } else {
                    glass.tintColor = .systemBlue
                }
                glass.outlineWidth = isDropTarget ? 2.75 : (persistentFullscreen && !isTileHovered ? 1.5 : 2.0)
            } else {
                glass.tintColor = NSColor.secondaryLabelColor.withAlphaComponent(0.32)
                glass.outlineWidth = 1.5
            }
            glass.isHidden = false
            return
        }
        guard showsDesktopOutline else {
            // Idle desktops keep their shape without bringing back the old
            // blue-tinted button fill.
            NSColor.secondaryLabelColor.withAlphaComponent(0.62).setStroke()
            let shape = outlineShape
            let outline = DesktopBoxMetrics.bezierPath(in: shape.rect.insetBy(dx: 0.75, dy: 0.75),
                                                       radius: shape.radius - 0.75)
            outline.lineWidth = 1.0
            outline.stroke()
            return
        }
        let persistentFullscreen = representsFullscreenSpace && showsFullscreenOutline
        let isEmphasizedOutline = persistentFullscreen || isDropTarget

        // Outline color policy: Keep outlines independent from DockAway blue.
        // - Green for fullscreen spaces
        // - White for hovered/target desktops on secondary monitors
        // - Blue for drop targets and hover on active display
        let outlineColor: NSColor
        if persistentFullscreen || (contentTintColor == .systemGreen) {
            outlineColor = .systemGreen
        } else if !belongsToActiveDisplay {
            outlineColor = .white
        } else {
            outlineColor = .systemBlue
        }

        let alpha: CGFloat = (isEmphasizedOutline || !belongsToActiveDisplay) ? 1.0 : 0.8
        let strokeColor = outlineColor.withAlphaComponent(alpha)

        if isEmphasizedOutline {
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let activeLineWidth: CGFloat = 2.25
            // Expand outward rather than inward so interior icon padding remains spacious.
            let activeInset: CGFloat = -0.15
            let shape = outlineShape
            let outline = DesktopBoxMetrics.bezierPath(in: shape.rect.insetBy(dx: activeInset, dy: activeInset),
                                                       radius: shape.radius - activeInset)
            outline.lineWidth = activeLineWidth

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.28)
            shadow.shadowBlurRadius = 3.0
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.set()

            strokeColor.setStroke()
            outline.stroke()
            NSGraphicsContext.restoreGraphicsState()
        } else {
            strokeColor.setStroke()
            let shape = outlineShape
            let outline = DesktopBoxMetrics.bezierPath(in: shape.rect.insetBy(dx: 1, dy: 1),
                                                       radius: shape.radius - 1)
            outline.lineWidth = 1.0
            outline.stroke()
        }
    }
}

final class DesktopAddButton: NSButton {
    // Busy operations block input without flashing the native disabled bezel.
    var interactionBlocked = false

    override func mouseDown(with event: NSEvent) {
        guard !interactionBlocked else { return }
        super.mouseDown(with: event)
    }

    override func performClick(_ sender: Any?) {
        guard !interactionBlocked else { return }
        super.performClick(sender)
    }

    override func accessibilityPerformPress() -> Bool {
        guard !interactionBlocked else { return false }
        return super.accessibilityPerformPress()
    }

    override func isAccessibilityEnabled() -> Bool {
        !interactionBlocked && super.isAccessibilityEnabled()
    }

    var addToolTip: String? {
        didSet { applyToolTip() }
    }

    var hidesToolTip = false {
        didSet { applyToolTip() }
    }

    private func applyToolTip() {
        let shown = hidesToolTip ? nil : addToolTip
        if toolTip != shown { toolTip = shown }
    }

    private var suppressNextFocusAnimation = false

    var isKeyboardFocused = false {
        didSet {
            let animated = !suppressNextFocusAnimation
            suppressNextFocusAnimation = false
            if oldValue != isKeyboardFocused {
                applyHover(animated: animated)
                needsDisplay = true
            }
        }
    }

    func setKeyboardFocused(_ focused: Bool, animated: Bool) {
        suppressNextFocusAnimation = !animated
        isKeyboardFocused = focused
        suppressNextFocusAnimation = false
    }
    private(set) var isAddButtonHovered = false
    var onHoverChanged: ((Bool) -> Void)?
    var shouldAllowMouseHover: (() -> Bool)?
    private var hoverTrackingArea: NSTrackingArea?
    private weak var glassOutline: NSView?
    private let focusGlowLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        focusGlowLayer.masksToBounds = false
        focusGlowLayer.opacity = 0
        focusGlowLayer.isHidden = true
        layer?.addSublayer(focusGlowLayer)
        if #available(macOS 26.0, *) {
            let glass = DesktopGlassOutlineView(frame: bounds)
            glass.autoresizingMask = [.width, .height]
            glass.tintColor = NSColor.secondaryLabelColor.withAlphaComponent(0.32)
            addSubview(glass, positioned: .below, relativeTo: nil)
            glassOutline = glass
        }
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        glassOutline?.frame = bounds
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        focusGlowLayer.frame = bounds
        focusGlowLayer.path = DesktopBoxMetrics.path(in: bounds.insetBy(dx: 0.75, dy: 0.75),
                                                     radius: DesktopBoxMetrics.cornerRadius - 0.75)
        if isKeyboardFocused || isAddButtonHovered {
            applyHover(animated: false)
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isKeyboardFocused = false
            setHovered(false, animated: false)
            layer?.removeAnimation(forKey: "hoverScale")
            focusGlowLayer.removeAnimation(forKey: "focusGlow")
            layer?.setAffineTransform(.identity)
            layer?.zPosition = 0
            focusGlowLayer.opacity = 0
            focusGlowLayer.isHidden = true
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if isKeyboardFocused || isAddButtonHovered {
            applyHover(animated: false)
        }
    }

    override func setNeedsDisplay(_ invalidRect: NSRect) {
        super.setNeedsDisplay(invalidRect)
        superview?.setNeedsDisplay(frame.insetBy(dx: -12, dy: -12))
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let isFocusedOrHovered = isAddButtonHovered || isKeyboardFocused
        if #available(macOS 26.0, *), let glass = glassOutline as? DesktopGlassOutlineView {
            glass.tintColor = isFocusedOrHovered
                ? NSColor.controlAccentColor
                : NSColor.secondaryLabelColor.withAlphaComponent(0.32)
            glass.outlineWidth = isFocusedOrHovered ? 2.0 : 1.5
        } else {
            NSColor.secondaryLabelColor.withAlphaComponent(0.62).setStroke()
            let outline = DesktopBoxMetrics.bezierPath(in: bounds.insetBy(dx: 0.75, dy: 0.75),
                                                       radius: DesktopBoxMetrics.cornerRadius - 0.75)
            outline.lineWidth = 1.0
            outline.stroke()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        // Like the row's, so the plus loses its hover after sliding out from under the pointer.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside], owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled && !isHidden else { return }
        guard shouldAllowMouseHover?() ?? true else { return }
        setHovered(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false, animated: true)
    }

    func setHovered(_ hovered: Bool, animated: Bool) {
        guard isAddButtonHovered != hovered else { return }
        isAddButtonHovered = hovered
        applyHover(animated: animated)
        // The outline's color is drawn, so it needs a redraw to follow.
        needsDisplay = true
        onHoverChanged?(hovered)
    }

    private func applyHover(animated: Bool) {
        guard let layer else { return }
        let isFocused = isKeyboardFocused
        let isHovered = isAddButtonHovered
        let isElevated = isFocused || isHovered
        let scale: CGFloat = isFocused ? 1.08 : (isHovered ? 1.10 : 1.0)
        let transform: CGAffineTransform
        if isElevated {
            transform = CGAffineTransform(translationX: bounds.width / 2, y: bounds.height / 2)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.width / 2, y: -bounds.height / 2)
        } else {
            transform = .identity
        }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let targetGlowOpacity: Float = isFocused ? 1.0 : 0.0

        layer.zPosition = isFocused ? 3 : (isHovered ? 2 : 0)

        let accent = NSColor.controlAccentColor
        focusGlowLayer.strokeColor = accent.cgColor
        focusGlowLayer.lineWidth = 2.0
        focusGlowLayer.fillColor = nil
        focusGlowLayer.shadowColor = accent.cgColor
        focusGlowLayer.shadowRadius = 4.0
        focusGlowLayer.shadowOffset = .zero
        focusGlowLayer.shadowOpacity = isDark ? 0.85 : 0.65

        if isFocused {
            focusGlowLayer.isHidden = false
        }

        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if shouldAnimate {
            let duration: TimeInterval = isFocused ? 0.14 : (isHovered ? 0.12 : 0.16)
            let timing = CAMediaTimingFunction(name: isElevated ? .easeOut : .easeInEaseOut)

            let animTransform = CABasicAnimation(keyPath: "transform")
            animTransform.duration = duration
            animTransform.timingFunction = timing
            animTransform.fromValue = layer.transform
            animTransform.toValue = CATransform3DMakeAffineTransform(transform)
            layer.add(animTransform, forKey: "hoverScale")

            let animGlow = CABasicAnimation(keyPath: "opacity")
            animGlow.duration = duration
            animGlow.timingFunction = timing
            animGlow.fromValue = focusGlowLayer.opacity
            animGlow.toValue = targetGlowOpacity
            focusGlowLayer.add(animGlow, forKey: "focusGlow")
        } else {
            layer.removeAnimation(forKey: "hoverScale")
            focusGlowLayer.removeAnimation(forKey: "focusGlow")
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.setAffineTransform(transform)
        focusGlowLayer.opacity = targetGlowOpacity
        if !isFocused {
            focusGlowLayer.isHidden = true
        }
        CATransaction.commit()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled && !isHidden else { return nil }
        let local = convert(point, from: superview)
        let hitBounds = isAddButtonHovered ? bounds.insetBy(dx: -2, dy: -2) : bounds
        guard hitBounds.contains(local) else { return nil }
        return self
    }
}

struct DesktopDisplaySection {
    let name: String
    let snapshot: DesktopSelectionSnapshot
}

private final class ActiveDisplayDot: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemBlue.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }
}

/// Native labels over the existing desktop controls, without duplicating Spaces
/// when displays are mirrored or macOS uses one shared set of desktops.
final class DesktopDisplaySectionsView: NSView {
    enum NavigationTarget: Equatable {
        case desktop(UInt64)
        case add(CGDirectDisplayID)

        var spaceID: UInt64? {
            if case .desktop(let id) = self { return id }
            return nil
        }

        var displayID: CGDirectDisplayID? {
            if case .add(let id) = self { return id }
            return nil
        }
    }

    struct NavigationItem {
        let target: NavigationTarget
        let view: NSView
        let frame: NSRect
        let setFocused: (Bool, Bool) -> Void
        let isCurrent: Bool
    }

    static let pointerUnlockDistance: CGFloat = 6
    private var keyboardTarget: NavigationTarget?
    private var baseKeyboardTarget: NavigationTarget?
    private var hoveredTargetByRow: [CGDirectDisplayID: NavigationTarget] = [:]
    private var keyboardLockedPointerLocation: NSPoint?
    private var sectionHoverArea: NSTrackingArea?
    private var keyboardSpaceIndex: Int?
    private var pendingClosureFocus: (removed: UInt64, successor: UInt64)?
    var currentKeyboardSpaceID: UInt64? { keyboardTarget?.spaceID }
    var currentKeyboardTarget: NavigationTarget? { keyboardTarget }

    private func setKeyboardToolTipsHidden(_ hidden: Bool) {
        rows.forEach { row in
            row.tiles.setToolTipsHiddenForKeyboard(hidden)
            row.label.toolTip = hidden ? nil : row.label.stringValue
        }
    }

    /// Immediately orders out any visible AppKit tooltip and cancels pending
    /// tooltip delay timers so parked pointers cannot pop up stale tooltips
    /// during keyboard navigation.
    static func dismissActiveToolTip() {
        typealias ManagerGetter = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias VoidCall = @convention(c) (AnyObject, Selector) -> Void
        guard let managerClass = NSClassFromString("NSToolTipManager") else { return }
        let sharedSelector = NSSelectorFromString("sharedToolTipManager")
        guard let metaClass = object_getClass(managerClass),
              let sharedMethod = class_getMethodImplementation(metaClass, sharedSelector) else { return }
        guard let manager = unsafeBitCast(sharedMethod, to: ManagerGetter.self)(managerClass, sharedSelector)?
            .takeUnretainedValue() else { return }
        let abortSelector = NSSelectorFromString("abortToolTip")
        guard manager.responds(to: abortSelector),
              let cls = object_getClass(manager),
              let abortMethod = class_getMethodImplementation(cls, abortSelector) else { return }
        unsafeBitCast(abortMethod, to: VoidCall.self)(manager, abortSelector)
    }

    func lockPointerForKeyboardNavigation(at screenPoint: NSPoint = NSEvent.mouseLocation) {
        keyboardLockedPointerLocation = screenPoint
        setKeyboardToolTipsHidden(true)
        Self.dismissActiveToolTip()
        hoveredTargetByRow.removeAll()
        rows.forEach { $0.tiles.clearHoverForKeyboardNavigation() }
    }

    func unlockPointerHover() {
        keyboardLockedPointerLocation = nil
        setKeyboardToolTipsHidden(false)
    }

    /// Returns true if mouse hover may take over focus. While keyboard
    /// navigation owns focus, layout/animation passes never steal focus and
    /// pointer events stay ignored until the pointer moves at least
    /// `pointerUnlockDistance` pt from where it sat when a key was pressed.
    func allowPointerHover(atScreenPoint screenPoint: NSPoint = NSEvent.mouseLocation,
                           fromUserPointerEvent: Bool) -> Bool {
        guard let locked = keyboardLockedPointerLocation else { return true }
        guard fromUserPointerEvent else { return false }
        guard hypot(screenPoint.x - locked.x, screenPoint.y - locked.y) >= Self.pointerUnlockDistance else {
            return false
        }
        unlockPointerHover()
        return true
    }

    func endKeyboardNavigation() {
        pendingClosureFocus = nil
        keyboardLockedPointerLocation = nil
        setKeyboardToolTipsHidden(false)
        hoveredTargetByRow.removeAll()
        baseKeyboardTarget = nil
        keyboardTarget = nil
        keyboardSpaceIndex = nil
        rows.forEach { row in
            row.tiles.resetReportedHoverTarget()
            row.tiles.navigationTiles.forEach { $0.button.setKeyboardFocused(false, animated: false) }
            row.tiles.addNavigationButton?.setKeyboardFocused(false, animated: false)
            row.tiles.clearKeyboardFocusSelection()
        }
    }

    func focusCurrentDesktop(animated: Bool = false) {
        pendingClosureFocus = nil
        keyboardLockedPointerLocation = nil
        setKeyboardToolTipsHidden(false)
        hoveredTargetByRow.removeAll()
        rows.forEach { $0.tiles.resetReportedHoverTarget() }
        let items = navigationItems()
        guard let index = items.firstIndex(where: { $0.isCurrent }) ?? items.indices.first else { return }
        let target = items[index].target
        baseKeyboardTarget = target
        keyboardTarget = target
        keyboardSpaceIndex = index
        for item in items { item.setFocused(item.target == target, animated) }
        scrollToVisible(items[index].frame)
    }

    func restoreKeyboardFocus(to spaceID: UInt64) {
        pendingClosureFocus = nil
        hoveredTargetByRow.removeAll()
        rows.forEach { $0.tiles.resetReportedHoverTarget() }
        let target: NavigationTarget = .desktop(spaceID)
        baseKeyboardTarget = target
        keyboardTarget = target
        let items = navigationItems()
        if let index = items.firstIndex(where: { $0.target == target }) {
            keyboardSpaceIndex = index
            for item in items { item.setFocused(item.target == target, false) }
            scrollToVisible(items[index].frame)
        }
    }

    private func updateHoverTarget(_ target: NavigationTarget, for displayID: CGDirectDisplayID) {
        guard !hasActiveDesktopGesture, keyboardLockedPointerLocation == nil else { return }
        hoveredTargetByRow = [displayID: target]
        guard target != keyboardTarget else { return }
        let items = navigationItems()
        keyboardTarget = target
        keyboardSpaceIndex = items.firstIndex { $0.target == target }
        for item in items { item.setFocused(item.target == target, true) }
    }

    func clearSectionHover() {
        guard !hasActiveDesktopGesture else { return }
        hoveredTargetByRow.removeAll()
        rows.forEach { $0.tiles.resetReportedHoverTarget() }
        let nextTarget = baseKeyboardTarget
        guard nextTarget != keyboardTarget else { return }
        let items = navigationItems()
        keyboardTarget = nextTarget
        keyboardSpaceIndex = nextTarget.flatMap { t in items.firstIndex { $0.target == t } }
        for item in items { item.setFocused(item.target == nextTarget, true) }
    }

    fileprivate func clearSectionHoverIfPointerOutside() {
        guard allowPointerHover(fromUserPointerEvent: true) else { return }
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if !bounds.contains(point) {
            clearSectionHover()
        }
    }

    func handleDesktopClosure(_ idToClose: UInt64) {
        let row = rows.first(where: { $0.tiles.navigationTiles.contains(where: { $0.id == idToClose }) })
        let tiles = row?.tiles.navigationTiles ?? rows.flatMap { $0.tiles.navigationTiles }
        guard let closedIndex = tiles.firstIndex(where: { $0.id == idToClose }) else { return }
        let targetIndex: Int
        if closedIndex + 1 < tiles.count {
            // The following desktop slides into the deleted tile's position.
            targetIndex = closedIndex + 1
        } else if closedIndex > 0 {
            targetIndex = closedIndex - 1
        } else {
            return
        }
        let targetID = tiles[targetIndex].id
        // Keep the ring on the old slot until the confirmed snapshot renumbers
        // the successor. Focusing it now flashes the next row's first tile.
        pendingClosureFocus = (idToClose, targetID)
    }

    private func navigationItems() -> [NavigationItem] {
        rows.flatMap { row in
            var items: [NavigationItem] = row.tiles.navigationTiles.map { tile in
                NavigationItem(
                    target: .desktop(tile.id),
                    view: tile.button,
                    frame: tile.button.convert(tile.button.bounds, to: self),
                    setFocused: { tile.button.setKeyboardFocused($0, animated: $1) },
                    isCurrent: tile.button.belongsToActiveDisplay && tile.button.state == .on
                )
            }
            if let addBtn = row.tiles.addNavigationButton {
                items.append(NavigationItem(
                    target: .add(row.id),
                    view: addBtn,
                    frame: addBtn.convert(addBtn.bounds, to: self),
                    setFocused: { addBtn.setKeyboardFocused($0, animated: $1) },
                    isCurrent: false
                ))
            }
            return items
        }
    }

    func handleNavigationKey(_ key: UInt16, pointerScreenPoint: NSPoint = NSEvent.mouseLocation) -> Bool {
        guard !hasActiveDesktopGesture else { return false }
        let items = navigationItems()
        guard !items.isEmpty else { return false }
        let index = items.firstIndex { $0.target == keyboardTarget }
            ?? items.firstIndex { $0.isCurrent } ?? 0
        var next = index
        let prefs = KeyboardNavigationPreferences.current
        if prefs.isSelect(key) {
            switch items[index].target {
            case .desktop(let spaceID):
                onSelect?(spaceID)
            case .add(let displayID):
                lockPointerForKeyboardNavigation(at: pointerScreenPoint)
                onAdd?(displayID)
            }
            return true
        } else if prefs.isClose(key) {
            switch items[index].target {
            case .desktop(let spaceID):
                if onClose?(spaceID) == true {
                    lockPointerForKeyboardNavigation(at: pointerScreenPoint)
                    handleDesktopClosure(spaceID)
                    return true
                }
                return false
            case .add:
                let prevIndex = max(0, index - 1)
                guard items.indices.contains(prevIndex),
                      case .desktop(let spaceID) = items[prevIndex].target else { return false }
                lockPointerForKeyboardNavigation(at: pointerScreenPoint)
                restoreKeyboardFocus(to: spaceID)
                return true
            }
        } else if prefs.isLeft(key) {
            next = max(0, index - 1)
        } else if prefs.isRight(key) {
            next = min(items.count - 1, index + 1)
        } else if prefs.isUp(key) || prefs.isDown(key) {
            let isDown = prefs.isDown(key)
            let origin = items[index].frame
            let candidates = items.indices.filter {
                isDown ? items[$0].frame.midY > origin.maxY : items[$0].frame.midY < origin.minY
            }
            if let nearest = candidates.min(by: {
                let a = abs(items[$0].frame.midY - origin.midY)
                let b = abs(items[$1].frame.midY - origin.midY)
                return abs(a - b) > 1 ? a < b
                    : abs(items[$0].frame.midX - origin.midX) < abs(items[$1].frame.midX - origin.midX)
            }) { next = nearest }
        } else {
            return false
        }
        lockPointerForKeyboardNavigation(at: pointerScreenPoint)
        baseKeyboardTarget = items[next].target
        keyboardTarget = items[next].target
        keyboardSpaceIndex = next
        for item in items { item.setFocused(item.target == keyboardTarget, true) }
        scrollToVisible(items[next].frame)
        return true
    }
    private var applicationIconsBySpace: [UInt64: [DesktopApplicationIcon]] = [:]
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { frame.size }
    var onSelect: ((UInt64) -> Void)?
    var onAdd: ((CGDirectDisplayID) -> Void)?
    var onClose: ((UInt64) -> Bool)?
    var onReorder: ((UInt64, UInt64) -> Void)?
    var onAppend: ((UInt64, UInt64) -> Void)?
    var onHoverTargetChanged: ((DesktopDisplaySectionsView.NavigationTarget?) -> Void)?
    private var reportedHoverTarget: DesktopDisplaySectionsView.NavigationTarget?
    private var rows: [(id: CGDirectDisplayID, label: NSTextField, dot: ActiveDisplayDot, tiles: DesktopTilesView)] = []
    private var visibilityAnimation: EasedAnimation?
    private var menuResizeAnimation: EasedAnimation?
    private(set) var isAnimatingVisibility = false
    private(set) var isCollapsed: Bool = false

    var naturalHeight: CGFloat {
        var y: CGFloat = 0
        for row in rows {
            if !row.label.isHidden {
                y += 22
            }
            y += row.tiles.frame.height
        }
        return y
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityRole(.group)
        setAccessibilityLabel("Desktop Manager")
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer?.masksToBounds = false
        setAccessibilityRole(.group)
        setAccessibilityLabel("Desktop Manager")
    }

    var hasActiveDesktopGesture: Bool {
        rows.contains { $0.tiles.hasActiveDesktopGesture }
    }

    func update(_ sections: [DesktopDisplaySection], showLabels: Bool,
                enabled: Bool, canAdd: Bool, canClose: Bool, canReorder: Bool = true,
                maxDesktopsPerDisplay: Int? = nil,
                maxColumns: Int = 5,
                activeDisplayID: CGDirectDisplayID) {
        func sectionCanAdd(_ section: DesktopDisplaySection) -> Bool {
            guard canAdd else { return false }
            if let limit = maxDesktopsPerDisplay {
                return section.snapshot.desktopIDs.count < limit
            }
            return true
        }
        let needsWideRow = sections.contains { section in
            DesktopTilesView.requiresWideRow(
                desktopCount: section.snapshot.managerSpaceIDs.count,
                showsAddButton: sectionCanAdd(section),
                maxColumns: maxColumns
            )
        }
        let targetWidth: CGFloat = sections.isEmpty
            ? (bounds.width > 0 ? bounds.width : DesktopTilesView.compactRowWidth)
            : (needsWideRow ? DesktopTilesView.wideRowWidth : DesktopTilesView.compactRowWidth)
        let previousWidth = frame.width
        let previousWindowFrame = window?.frame
        let widthChanged = abs(previousWidth - targetWidth) > 0.5
        if widthChanged {
            frame.size.width = targetWidth
            invalidateIntrinsicContentSize()
        }
        let ids = sections.map { $0.snapshot.displayID }
        for row in rows where !ids.contains(row.id) {
            row.label.removeFromSuperview()
            row.dot.removeFromSuperview()
            row.tiles.removeFromSuperview()
        }
        rows = sections.map { section in
            let row = rows.first { $0.id == section.snapshot.displayID } ?? {
                let label = NSTextField(labelWithString: section.name)
                label.font = .systemFont(ofSize: 11, weight: .semibold)
                label.textColor = .secondaryLabelColor
                label.lineBreakMode = .byTruncatingTail
                label.alignment = .left
                let dot = ActiveDisplayDot()
                dot.identifier = NSUserInterfaceItemIdentifier("activeDisplayDot")
                dot.setAccessibilityElement(false)
                let tiles = DesktopTilesView(frame: NSRect(x: 0, y: 0, width: targetWidth, height: 0))
                tiles.onSelect = { [weak self] spaceID in
                    self?.baseKeyboardTarget = .desktop(spaceID)
                    self?.onSelect?(spaceID)
                }
                let rowDisplayID = section.snapshot.displayID
                tiles.onHoverTargetChanged = { [weak self] target in
                    self?.updateHoverTarget(target, for: rowDisplayID)
                }
                tiles.onAdd = { [weak self] in self?.onAdd?(section.snapshot.displayID) }
                tiles.onClose = { [weak self] idToClose in
                    if self?.onClose?(idToClose) == true {
                        self?.handleDesktopClosure(idToClose)
                    }
                }
                tiles.onReorder = { [weak self] in self?.onReorder?($0, $1) }
                tiles.onAppend = { [weak self] in self?.onAppend?($0, $1) }
                tiles.crossDisplayTarget = { [weak self, weak tiles] point in
                    guard let self else { return nil }
                    var target: DesktopTilesView.DropTarget?
                    for row in self.rows where row.tiles !== tiles {
                        let hit = row.tiles.desktopDropTarget(atWindowPoint: point)
                        row.tiles.highlightDesktopDrop(hit)
                        if let hit { target = hit }
                    }
                    return target
                }
                tiles.crossDisplayLane = { [weak self, weak tiles] point in
                    self?.rows.first {
                        $0.tiles !== tiles && $0.tiles.bounds.contains($0.tiles.convert(point, from: nil))
                    }?.tiles.dragLane(nearWindowPoint: point)
                }
                tiles.clearCrossDisplayTarget = { [weak self] animated in
                    self?.rows.forEach { $0.tiles.highlightDesktopDrop(nil, animated: animated) }
                }
                addSubview(label)
                addSubview(dot)
                addSubview(tiles)
                return (id: section.snapshot.displayID, label: label, dot: dot, tiles: tiles)
            }()
            if widthChanged || abs(row.tiles.frame.width - targetWidth) > 0.5 {
                row.tiles.frame.size.width = targetWidth
                row.tiles.needsLayout = true
            }
            row.label.stringValue = section.name
            row.dot.isHidden = !showLabels || section.snapshot.displayID != activeDisplayID
            row.dot.needsDisplay = true
            row.label.textColor = section.snapshot.displayID == activeDisplayID ? .labelColor : .secondaryLabelColor
            row.label.toolTip = section.name
            row.label.isHidden = !showLabels
            row.tiles.update(section.snapshot, enabled: enabled,
                             canAdd: sectionCanAdd(section), canClose: canClose, canReorder: canReorder,
                             maxColumns: maxColumns,
                             isActiveDisplay: section.snapshot.displayID == activeDisplayID)
            if keyboardLockedPointerLocation != nil {
                row.label.toolTip = nil
                row.tiles.setToolTipsHiddenForKeyboard(true)
            }
            // Desktop identity survives a monitor move. Seed rebuilt destination
            // controls before drawing rather than waiting for the next scan.
            row.tiles.updateApplicationIcons(applicationIconsBySpace)
            return row
        }
        arrangeSections()
        if widthChanged, let menu = enclosingMenuItem?.menu {
            menuResizeAnimation?.invalidate()
            menuResizeAnimation = nil
            if targetWidth > previousWidth {
                // AppKit widens the window to its final size as soon as the menu
                // updates, and it's set back to the start width below. Keep that
                // jump off screen so growing slides as smoothly as shrinking.
                window?.disableScreenUpdatesUntilFlush()
            }
            // Flexible rows retain their expanded frame after AppKit lays them out.
            // Reset every custom row so none imposes the old width on contraction.
            for item in menu.items where item.view !== self {
                item.view?.setFrameSize(NSSize(width: targetWidth, height: item.view?.frame.height ?? 0))
                item.view?.invalidateIntrinsicContentSize()
            }
            menu.update()
            if let window, let previousWindowFrame {
                var targetFrame = window.frame
                targetFrame.size.width = previousWindowFrame.width + targetWidth - previousWidth
                // Keep the left edge under the menu bar item and grow to the
                // right, shifting left only as far as the screen edge requires.
                targetFrame.origin.x = previousWindowFrame.minX
                if let screen = window.screen ?? NSScreen.main {
                    targetFrame.origin.x = max(screen.frame.minX, min(targetFrame.origin.x, screen.frame.maxX - targetFrame.width))
                }
                // The menu's scroll view does not normally resize with its
                // tracking window. Keep the native table and its single column
                // attached to the available width, including custom row hosts.
                var ancestor = superview
                while let host = ancestor, host !== window.contentView {
                    host.autoresizingMask.insert(.width)
                    if let table = host as? NSTableView {
                        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
                        for column in table.tableColumns {
                            column.minWidth = 0
                            column.resizingMask = .autoresizingMask
                        }
                    }
                    ancestor = host.superview
                }
                let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                if animate {
                    // AppKit can expand during update but retains the tracking
                    // window's width on shrink. Animate both directions explicitly.
                    var startFrame = targetFrame
                    startFrame.origin.x = previousWindowFrame.minX
                    startFrame.size.width = previousWindowFrame.width
                    window.setFrame(startFrame, display: false)
                    // Step the window and the rows together in both directions.
                    // When growing, AppKit would otherwise lay the rows out at the
                    // final width before the window catches up, revealing their
                    // contents instead of carrying them along.
                    let rows = menu.items.compactMap(\.view).filter { $0 !== self }
                    func apply(_ progress: CGFloat) {
                        var frame = targetFrame
                        frame.origin.x = startFrame.minX + (targetFrame.minX - startFrame.minX) * progress
                        frame.size.width = startFrame.width + (targetFrame.width - startFrame.width) * progress
                        for row in rows {
                            row.setFrameSize(NSSize(width: frame.width, height: row.frame.height))
                        }
                        window.setFrame(frame, display: true)
                    }
                    apply(0)
                    menuResizeAnimation = EasedAnimation(view: self, duration: 0.22, curve: easeInEaseOut) { [weak self] progress, finished in
                        apply(progress)
                        if finished { self?.menuResizeAnimation = nil }
                    }
                } else {
                    window.setFrame(targetFrame, display: true)
                }
            }
        }
        if let pending = pendingClosureFocus {
            let items = navigationItems()
            if keyboardTarget != .desktop(pending.removed) {
                pendingClosureFocus = nil
            } else if !items.contains(where: { $0.target == .desktop(pending.removed) }) {
                keyboardTarget = .desktop(pending.successor)
                baseKeyboardTarget = keyboardTarget
                pendingClosureFocus = nil
            }
        }
        if let target = keyboardTarget {
            let items = navigationItems()
            if let match = items.first(where: { $0.target == target }) {
                for item in items { item.setFocused(item.target == target, false) }
                keyboardSpaceIndex = items.firstIndex { $0.target == target }
                scrollToVisible(match.frame)
            } else if !items.isEmpty {
                let targetIndex = min(items.count - 1, max(0, keyboardSpaceIndex ?? 0))
                let newTarget = items[targetIndex].target
                keyboardTarget = newTarget
                if hoveredTargetByRow.isEmpty { baseKeyboardTarget = newTarget }
                keyboardSpaceIndex = targetIndex
                for item in items { item.setFocused(item.target == newTarget, false) }
                scrollToVisible(items[targetIndex].frame)
            }
        }
    }

    func updateApplicationIcons(_ icons: [UInt64: [DesktopApplicationIcon]]) {
        applicationIconsBySpace = icons
        rows.forEach { $0.tiles.updateApplicationIcons(icons) }
        arrangeSections()
    }

    func cancelActiveDrag(animated: Bool = false) {
        rows.forEach { $0.tiles.cancelActiveDrag(animated: animated) }
    }

    func cancelVisibilityAnimation() {
        visibilityAnimation?.invalidate()
        visibilityAnimation = nil
        isAnimatingVisibility = false
    }

    func prepareForExpand() {
        if !isAnimatingVisibility || frame.height <= 0.5 {
            cancelVisibilityAnimation()
            isCollapsed = false
            isAnimatingVisibility = true
            wantsLayer = true
            layer?.masksToBounds = true
            alphaValue = 0
            let currentW = bounds.width > 0 ? bounds.width : DesktopTilesView.compactRowWidth
            let nextFrame = Self.resizedFrame(NSRect(x: frame.minX, y: frame.minY, width: currentW, height: 0),
                                             height: 0,
                                             parentIsFlipped: superview?.isFlipped ?? true)
            preservingMenuTop {
                setFrameOrigin(nextFrame.origin)
                setFrameSize(nextFrame.size)
                invalidateIntrinsicContentSize()
            }
        } else {
            cancelVisibilityAnimation()
            isCollapsed = false
            isAnimatingVisibility = true
            wantsLayer = true
            layer?.masksToBounds = true
        }
    }

    func animateVisibility(expand: Bool, animated: Bool = true, duration: TimeInterval = 0.24,
                           onFrame: (() -> Void)? = nil, completion: (() -> Void)? = nil) {
        cancelVisibilityAnimation()
        isCollapsed = !expand

        let targetHeight = expand ? naturalHeight : 0
        let targetAlpha: CGFloat = expand ? 1.0 : 0.0

        guard animated, duration > 0,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            finishImmediateVisibility(targetHeight: targetHeight, targetAlpha: targetAlpha)
            onFrame?()
            completion?()
            return
        }

        let startHeight = frame.height
        let startAlpha = alphaValue

        guard abs(startHeight - targetHeight) > 0.5 || abs(startAlpha - targetAlpha) > 0.05 else {
            finishImmediateVisibility(targetHeight: targetHeight, targetAlpha: targetAlpha)
            onFrame?()
            completion?()
            return
        }

        isAnimatingVisibility = true
        wantsLayer = true
        layer?.masksToBounds = true

        visibilityAnimation = EasedAnimation(view: self, duration: duration) { [weak self] progress, finished in
            guard let self else { return }
            let currentHeight = startHeight + (targetHeight - startHeight) * progress
            let currentAlpha = startAlpha + (targetAlpha - startAlpha) * progress

            let nextFrame = Self.resizedFrame(self.frame, height: currentHeight,
                                             parentIsFlipped: self.superview?.isFlipped ?? true)
            self.alphaValue = currentAlpha
            self.preservingMenuTop {
                self.setFrameOrigin(nextFrame.origin)
                self.setFrameSize(nextFrame.size)
                self.invalidateIntrinsicContentSize()
            }
            onFrame?()

            if finished {
                self.cancelVisibilityAnimation()
                let finalFrame = Self.resizedFrame(self.frame, height: targetHeight,
                                                   parentIsFlipped: self.superview?.isFlipped ?? true)
                self.alphaValue = targetAlpha
                if expand {
                    self.layer?.masksToBounds = false
                }
                self.preservingMenuTop {
                    self.setFrameOrigin(finalFrame.origin)
                    self.setFrameSize(finalFrame.size)
                    self.invalidateIntrinsicContentSize()
                }
                onFrame?()
                completion?()
            }
        }
    }

    private func finishImmediateVisibility(targetHeight: CGFloat, targetAlpha: CGFloat) {
        cancelVisibilityAnimation()
        isCollapsed = (targetHeight == 0)
        let nextFrame = Self.resizedFrame(frame, height: targetHeight,
                                         parentIsFlipped: superview?.isFlipped ?? true)
        alphaValue = targetAlpha
        if targetHeight > 0 {
            layer?.masksToBounds = false
        }
        preservingMenuTop {
            setFrameOrigin(nextFrame.origin)
            setFrameSize(nextFrame.size)
            invalidateIntrinsicContentSize()
        }
    }

    func finishVisibilityTransition(enabled: Bool) {
        let targetHeight = enabled ? naturalHeight : 0
        let targetAlpha: CGFloat = enabled ? 1.0 : 0.0
        finishImmediateVisibility(targetHeight: targetHeight, targetAlpha: targetAlpha)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            // Own the cleanup even if the menu delegate callback is delayed.
            cancelActiveDrag(animated: false)
            cancelVisibilityAnimation()
        }
    }

    fileprivate func arrangeSections() {
        var y: CGFloat = 0
        for row in rows {
            if !row.label.isHidden {
                // Keep a fixed leading dot gutter, including on inactive displays.
                row.label.frame = NSRect(x: 18, y: y + 4,
                                         width: max(0, bounds.width - 22), height: 16)
                row.dot.frame = NSRect(x: 10, y: y + 9, width: 5, height: 5)
                y += 22
            }
            row.tiles.frame.origin = NSPoint(x: 0, y: y)
            row.tiles.frame.size.width = bounds.width
            row.tiles.layoutSubtreeIfNeeded()
            y += row.tiles.frame.height
        }
        guard !isAnimatingVisibility else { return }
        let targetY = isCollapsed ? 0 : y
        if frame.height != targetY {
            // Menu-hosted views may live in an unflipped superview. Changing
            // only the height there grows the grid upward over the prior item.
            // Preserve its top edge while adding or removing a preview row.
            let nextFrame = Self.resizedFrame(frame, height: targetY,
                                             parentIsFlipped: superview?.isFlipped ?? true)
            preservingMenuTop {
                setFrameOrigin(nextFrame.origin)
                setFrameSize(nextFrame.size)
                invalidateIntrinsicContentSize()
            }
        }
    }

    /// Changes this view's height without moving the menu's top edge. A
    /// menu-bar menu resizes its window around a fixed bottom edge, so every
    /// height step would otherwise slide the whole menu, including the current
    /// desktop and the status header, away from the menu bar.
    private func preservingMenuTop(_ change: () -> Void) {
        let menuTop = window?.frame.maxY
        change()
        guard let window, let menuTop, abs(window.frame.maxY - menuTop) > 0.25 else { return }
        // A growing menu must still fit above the bottom of the screen.
        let lowestTop = (window.screen?.visibleFrame.minY ?? -.greatestFiniteMagnitude) + window.frame.height
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: max(menuTop, lowestTop)))
    }

    static func resizedFrame(_ frame: NSRect, height: CGFloat, parentIsFlipped: Bool) -> NSRect {
        NSRect(x: frame.minX,
               y: parentIsFlipped ? frame.minY : frame.maxY - height,
               width: frame.width, height: height)
    }

    override func layout() {
        super.layout()
        arrangeSections()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let sectionHoverArea { removeTrackingArea(sectionHoverArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .assumeInside],
            owner: self
        )
        addTrackingArea(area)
        sectionHoverArea = area
    }

    override func mouseExited(with event: NSEvent) {
        guard allowPointerHover(fromUserPointerEvent: true) else { return }
        clearSectionHover()
    }
}

private final class DesktopCloseButton: NSButton {
    var onPressStateChanged: ((_ hovered: Bool, _ pressed: Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, let window else { return }
        let trackingBounds = bounds.insetBy(dx: -3, dy: -3)
        onPressStateChanged?(true, true)
        var completed = false
        while !completed {
            guard let next = window.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp],
                until: Date(timeIntervalSinceNow: 0.1),
                inMode: .eventTracking,
                dequeue: true
            ) else {
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                    let inside = trackingBounds.contains(point)
                    onPressStateChanged?(inside, false)
                    if inside {
                        sendAction(action, to: target)
                    }
                    completed = true
                }
                continue
            }
            let point = convert(next.locationInWindow, from: nil)
            let inside = trackingBounds.contains(point)
            if next.type == .leftMouseUp {
                onPressStateChanged?(inside, false)
                if inside {
                    sendAction(action, to: target)
                }
                completed = true
            } else {
                onPressStateChanged?(inside, inside)
            }
        }
    }
}

/// Circular Liquid Glass close badge mirroring `MissionControlWindowClose.CloseBadgeView`:
/// pure `.clear` glass at rest on macOS 26+, tinting bright `.systemRed` when hovered or pressed.
private final class DesktopCloseBadgeView: NSView {
    let button: DesktopCloseButton
    var targetSpaceID: UInt64?
    var fadeGeneration: UInt = 0
    var fadeAnimation: EasedAnimation?
    var isInteractive = true
    private var glassView: NSView?
    private var fallbackTintView: NSView?
    private var interactionAnimation: EasedAnimation?
    private(set) var currentFadeScale: CGFloat = 1
    private var interactionScale: CGFloat = 1
    private(set) var isHovered = false
    private(set) var isPressed = false

    init(size: CGFloat, target: AnyObject?, action: Selector?) {
        let button = DesktopCloseButton(frame: NSRect(x: 0, y: 0, width: size, height: size))
        button.title = ""
        button.identifier = NSUserInterfaceItemIdentifier("desktopClose")
        button.isBordered = false
        button.setButtonType(.momentaryPushIn)
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close desktop")?
            .withSymbolConfiguration(.init(pointSize: 6.5, weight: .bold))
        button.contentTintColor = .labelColor
        button.target = target
        button.action = action
        button.autoresizingMask = [.width, .height]
        button.wantsLayer = true
        button.layer?.shadowColor = NSColor.black.cgColor
        button.layer?.shadowOpacity = 0.28
        button.layer?.shadowRadius = 1.5
        button.layer?.shadowOffset = CGSize(width: 0, height: -0.5)
        self.button = button

        super.init(frame: NSRect(origin: .zero, size: NSSize(width: size, height: size)))
        wantsLayer = true
        layer?.masksToBounds = false
        let radius = size / 2

        button.onPressStateChanged = { [weak self] hovered, pressed in
            self?.setInteractionState(hovered: hovered, pressed: pressed, animated: true)
        }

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
            material.blendingMode = .withinWindow
            material.state = .active
            material.maskImage = NSImage(size: bounds.size, flipped: false) { rect in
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

    override func hitTest(_ point: NSPoint) -> NSView? {
        isInteractive ? super.hitTest(point) : nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelAnimations() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors(animated: false)
    }

    private func applyColors(animated: Bool = false) {
        let baseRed = isPressed
            ? (NSColor.systemRed.blended(withFraction: 0.16, of: .black) ?? .systemRed)
            : NSColor.systemRed
        if isPressed {
            button.contentTintColor = NSColor.white.withAlphaComponent(0.88)
        } else if isHovered {
            button.contentTintColor = .white
        } else {
            button.contentTintColor = .labelColor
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

    func cancelAnimations() {
        fadeAnimation?.invalidate()
        fadeAnimation = nil
        interactionAnimation?.invalidate()
        interactionAnimation = nil
    }

    func setInteractionState(hovered: Bool, pressed: Bool, animated: Bool) {
        guard hovered != isHovered || pressed != isPressed || !animated else { return }
        isHovered = hovered
        isPressed = pressed
        applyColors(animated: animated)

        let targetScale: CGFloat = pressed ? 0.92 : (hovered ? 1.08 : 1.0)
        interactionAnimation?.invalidate()
        interactionAnimation = nil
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

    func resetToHidden() {
        fadeGeneration &+= 1
        cancelAnimations()
        isHovered = false
        isPressed = false
        targetSpaceID = nil
        isInteractive = true
        currentFadeScale = 1
        interactionScale = 1
        applyCombinedTransform()
        applyColors(animated: false)
        alphaValue = 0
        isHidden = true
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

final class DesktopTilesView: NSView {
    static let closeBadgeSize: CGFloat = 14
    static let closeBadgeCornerOffset: CGFloat = 5
    private static let closeFadeInDuration: TimeInterval = 0.24
    private static let closeFadeOutDuration: TimeInterval = 0.20
    private static let closeHiddenScale: CGFloat = 0.90
    /// How far above its box a desktop's number sits.
    static let numberLabelYOffset: CGFloat = 4.5
    private var numberLabelYOffset: CGFloat { Self.numberLabelYOffset }
    fileprivate var navigationTiles: [(id: UInt64, button: DesktopTileButton)] {
        Array(zip(desktopIDs, buttons)).map { (id: $0.0, button: $0.1) }
    }
    fileprivate var addNavigationButton: DesktopAddButton? {
        !addButton.isHidden ? addButton : nil
    }
    struct DropTarget: Equatable {
        let id: UInt64
        var after = false
    }
    var crossDisplayTarget: ((NSPoint) -> DropTarget?)?
    /// The other display's row of tiles under a window point; see `dragLane`.
    var crossDisplayLane: ((NSPoint) -> (midY: CGFloat, minX: CGFloat, maxX: CGFloat)?)?
    var clearCrossDisplayTarget: ((Bool) -> Void)?

    func desktopDropTarget(atWindowPoint point: NSPoint) -> DropTarget? {
        guard hoverEnabled else { return nil }
        let local = convert(point, from: nil)
        if externalDropTarget != nil {
            guard bounds.contains(local) else { return nil }
            let slots = dropSlots
            if let index = slots.firstIndex(where: { $0.contains(local) }),
               desktopIDs.indices.contains(index) {
                return DropTarget(id: desktopIDs[index])
            }
            if let last = lastManagedSpaceID,
               slots.dropFirst(desktopIDs.count).contains(where: { $0.contains(local) }) {
                return DropTarget(id: last, after: true)
            }
            return externalDropTarget
        }
        if addButton.frame.contains(local), let last = lastManagedSpaceID {
            return DropTarget(id: last, after: true)
        }
        guard let index = dragSlots.firstIndex(where: { $0.contains(local) }),
              desktopIDs.indices.contains(index) else { return nil }
        return DropTarget(id: desktopIDs[index])
    }

    /// Where tiles sit for a drop: as they were before the drag, or with room
    /// for one more while another display's desktop is dragged over. That
    /// uses the row capacity from before the drag, since NSMenu does not
    /// support changing a custom item's size while it is tracking.
    private var dropSlots: [NSRect] {
        guard externalDropTarget != nil else { return dragSlots }
        let heights = previewRowHeights
        return Self.tileFrames(count: min(desktopIDs.count + 2, heights.count * columns),
                               width: bounds.width, heights: heights, maxColumns: effectiveMaxColumns)
    }

    /// The row of tiles nearest a point, which a dragged desktop slides along
    /// without drifting up or down, from its first desktop to its last, never
    /// past them onto the plus button. In window coordinates.
    func dragLane(nearWindowPoint point: NSPoint) -> (midY: CGFloat, minX: CGFloat, maxX: CGFloat)? {
        let local = convert(point, from: nil)
        // Desktops only; another display's desktop gets the place it would take.
        let slots = externalDropTarget != nil ? Array(dropSlots.prefix(desktopIDs.count + 1)) : dragSlots
        guard let midY = slots.map(\.midY).min(by: { abs($0 - local.y) < abs($1 - local.y) }) else { return nil }
        let row = slots.filter { $0.minY <= midY && midY <= $0.maxY }
        guard let minX = row.map(\.minX).min(), let maxX = row.map(\.maxX).max() else { return nil }
        let lower = convert(NSPoint(x: minX, y: midY), to: nil)
        let upper = convert(NSPoint(x: maxX, y: midY), to: nil)
        return (lower.y, min(lower.x, upper.x), max(lower.x, upper.x))
    }

    func highlightDesktopDrop(_ identifier: DropTarget?, animated: Bool = true) {
        guard externalDropTarget != identifier else { return }
        externalDropTarget = identifier
        hideCloseBadge(animated: false)
        if identifier != nil { addButton.setHovered(false, animated: false) }
        applyExternalShuffle(animated: animated)
    }

    func cancelActiveDrag(animated: Bool = false) {
        gestureGeneration &+= 1
        pendingDropGeneration &+= 1
        pressedDesktopID = nil
        mouseDownLocationInWindow = nil
        desktopDragStarted = false
        if dragSourceID != nil {
            finishReorder(cancelled: true, animated: animated)
        }
    }
    private var externalDropTarget: DropTarget?
    private var externalLayoutWidth: CGFloat = 0
    private var externalLayoutHeights: [CGFloat] = []

    private var previewRowHeights: [CGFloat] {
        var heights = rowHeights
        // Resting capacity includes every desktop and, when shown, the plus button.
        // External drag previews must fit inside this geometry instead of growing NSMenu.
        let cellCount = buttons.count + (canAddDesktop ? 1 : 0)
        if !buttons.isEmpty && cellCount > heights.count * columns {
            // A plus-only row has no application icons to accommodate. Do not
            // inherit the expanded height of a populated desktop in another row.
            heights.append(DesktopBoxMetrics.compactHeight)
        }
        return heights
    }

    private func applyExternalShuffle(animated: Bool) {
        guard dragSlots.count == buttons.count else { return }
        let insertion = externalDropTarget.flatMap { target in
            desktopIDs.firstIndex(of: target.id).map { $0 + (target.after ? 1 : 0) }
        }
        let heights = previewRowHeights
        let requestedCellCount = buttons.count + (insertion == nil ? 1 : 2)
        let hidesAddButton = requestedCellCount > heights.count * columns
        let visibleCellCount = requestedCellCount - (hidesAddButton ? 1 : 0)
        externalLayoutWidth = bounds.width
        externalLayoutHeights = heights
        let slots = Self.tileFrames(count: visibleCellCount, width: bounds.width, heights: heights, maxColumns: effectiveMaxColumns)
        addButton.isHidden = desktopIDs.isEmpty || hidesAddButton
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.18 : 0
            for index in buttons.indices {
                let slot = index + ((insertion.map { index >= $0 } ?? false) ? 1 : 0)
                let frame = slots[slot]
                let labelMinX = max(0, frame.minX - 4)
                let labelWidth = min(bounds.width - labelMinX, frame.width + 8)
                let label = NSRect(x: labelMinX, y: frame.maxY + numberLabelYOffset, width: labelWidth, height: 20)
                if context.duration > 0 {
                    buttons[index].animator().frame = frame
                    numberLabels[index].animator().frame = label
                } else {
                    buttons[index].frame = frame
                    numberLabels[index].frame = label
                }
            }
            if !addButton.isHidden, let last = slots.last {
                if context.duration > 0 { addButton.animator().frame = last }
                else { addButton.frame = last }
            }
        }
    }

    /// Horizontal distance between neighboring tile slots.
    static let tilePitch: CGFloat = 48
    /// The row's width with four boxes or fewer, and with five.
    static let compactRowWidth: CGFloat = 206
    static let wideRowWidth: CGFloat = 254

    static func firstRowIncludesTrailingAdd(desktopCount: Int, showsAddButton: Bool, maxColumns: Int) -> Bool {
        // In the 4-column macOS 27.3+ layout, 4 desktops plus the + tile share
        // row 1 (5 boxes total) instead of putting + alone on row 2. Once a 5th
        // desktop exists, row 1 holds only 4 desktops and box 5 wraps to row 2.
        maxColumns == 4 && desktopCount == 4 && showsAddButton
    }

    static func requiresWideRow(desktopCount: Int, showsAddButton: Bool, maxColumns: Int) -> Bool {
        let totalBoxes = desktopCount + (showsAddButton ? 1 : 0)
        if maxColumns >= 5 {
            return totalBoxes >= 5
        }
        return firstRowIncludesTrailingAdd(desktopCount: desktopCount, showsAddButton: showsAddButton, maxColumns: maxColumns)
    }

    static func columnCount(forWidth width: CGFloat, maxColumns: Int = 5) -> Int {
        min(max(1, maxColumns), width >= 220 ? 5 : 4)
    }

    static func tileFrames(count: Int, width: CGFloat, heights: [CGFloat], maxColumns: Int = 5) -> [NSRect] {
        let cols = columnCount(forWidth: width, maxColumns: maxColumns)
        let tileWidth = DesktopBoxMetrics.width
        let pitch = tilePitch
        let margin = cols == 5 ? 10 : max(8, floor((width - CGFloat(cols - 1) * pitch - tileWidth) / 2))
        return (0..<count).map { index in
            let row = index / cols, column = index % cols
            return NSRect(x: margin + CGFloat(column) * pitch,
                          y: 8 + heights.prefix(row).reduce(0) { $0 + $1 + 26 },
                          width: tileWidth, height: heights[row])
        }
    }
    var onSelect: ((UInt64) -> Void)?
    var onAdd: (() -> Void)?
    var onClose: ((UInt64) -> Void)?
    var onReorder: ((UInt64, UInt64) -> Void)?
    var onAppend: ((UInt64, UInt64) -> Void)?
    var onHoverTargetChanged: ((DesktopDisplaySectionsView.NavigationTarget) -> Void)?
    private var reportedHoverTarget: DesktopDisplaySectionsView.NavigationTarget?
    private var dragAppends = false
    private var dragSourceID: UInt64?
    private var dragTargetID: UInt64?
    private var dragOriginalIDs: [UInt64] = []
    private var dragSlots: [NSRect] = []
    private var previewOrder: [UInt64] = []
    private var pendingDropGeneration: UInt = 0
    private let dragPreview = DesktopDragPreview()
    private let addButton = DesktopAddButton()
    private var portalExitButton: NSView?
    private var heightAnimation: EasedAnimation?

    private func cancelHeightAnimation() {
        heightAnimation?.invalidate()
        heightAnimation = nil
    }
    private var closeBadge: DesktopCloseBadgeView!
    private var closeButton: DesktopCloseButton { closeBadge.button }
    private var fadingCloseBadges: [DesktopCloseBadgeView] = []
    private var hoverArea: NSTrackingArea?
    private var hoveredID: UInt64?
    private var hoveredIndex: Int?
    private var closingEnabled = false
    private var canCloseRegularDesktops = false
    private var hoverEnabled = false
    private var desktopIDs: [UInt64] = []
    private var latestSnapshot: DesktopSelectionSnapshot?
    private var applicationIconsBySpace: [UInt64: [DesktopApplicationIcon]] = [:]
    private var buttons: [DesktopTileButton] = []
    internal private(set) var numberLabels: [NSTextField] = []
    private var pressedDesktopID: UInt64?
    private var mouseDownLocationInWindow: NSPoint?
    private var desktopDragStarted = false
    /// How far from the dragged desktop's middle it was grabbed.
    private var dragGrabOffset: CGFloat = 0
    /// The dragged desktop's number, which travels underneath it.
    private var draggedNumberLabel: NSTextField?
    /// Whether the pointer is a closed hand for a drag, to restore afterward.
    private var showsGrabCursor = false

    /// Keeps the dragged desktop's number underneath it, including when a
    /// layout pass puts every number back under its own place.
    private func placeDraggedNumberLabel() {
        guard let label = draggedNumberLabel else { return }
        label.frame = numberLabelFrame(under: convert(dragPreview.frame, from: dragPreview.superview))
    }

    /// Where a desktop's number sits under a tile in this row.
    private func numberLabelFrame(under frame: NSRect) -> NSRect {
        let minX = max(0, frame.minX - 4)
        return NSRect(x: minX, y: frame.maxY + numberLabelYOffset,
                      width: min(bounds.width - minX, frame.width + 8), height: 20)
    }

    /// Follows a pressed desktop until it's released, like a slider in a menu.
    /// Left to the menu, drags reach this row only while the pointer is over
    /// it; elsewhere the menu highlights its items and opens their submenus,
    /// and the dragged desktop stops following.
    private func trackPressedDesktop() {
        guard let window else { return }
        var dragged = false
        var lastEvent: NSEvent?
        // Holding a desktop still for a moment closes the hand too.
        let grabTime = Date(timeIntervalSinceNow: 0.5)
        while pressedDesktopID != nil {
            let wake = Date(timeIntervalSinceNow: 0.1)
            let event = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp],
                                         until: showsGrabCursor ? wake : min(wake, grabTime),
                                         inMode: .eventTracking, dequeue: true)
            if !showsGrabCursor, Date() >= grabTime, pressedDesktopCanReorder {
                showsGrabCursor = true
            }
            // The menu puts the arrow back, even while the pointer holds still.
            if showsGrabCursor { NSCursor.closedHand.set() }
            guard let event else {
                // A release can go missing; never hold the menu once the button is up.
                if NSEvent.pressedMouseButtons & 1 == 0 {
                    release(atWindowPoint: window.mouseLocationOutsideOfEventStream)
                }
                continue
            }
            lastEvent = event
            if event.type == .leftMouseUp {
                mouseUp(with: event)
            } else {
                mouseDragged(with: event)
                dragged = dragged || desktopDragStarted
            }
        }
        // The menu items the pointer crossed meanwhile would otherwise light
        // up as their queued hovers arrive after the drop.
        if dragged {
            NSApp.discardEvents(matching: [.mouseEntered, .mouseExited, .mouseMoved], before: lastEvent)
        }
    }

    private var pressedDesktopCanReorder: Bool {
        guard let id = pressedDesktopID, let index = desktopIDs.firstIndex(of: id),
              buttons.indices.contains(index) else { return false }
        return buttons[index].canReorder
    }

    private var gestureGeneration: UInt = 0
    private var animationGeneration: UInt = 0
    private var maxColumns: Int = 5
    private var canAddDesktop = false
    private var previousLayoutColumns: Int = 4
    private var effectiveMaxColumns: Int {
        Self.firstRowIncludesTrailingAdd(
            desktopCount: buttons.count,
            showsAddButton: canAddDesktop,
            maxColumns: maxColumns
        ) ? 5 : maxColumns
    }
    private var columns: Int { Self.columnCount(forWidth: bounds.width, maxColumns: effectiveMaxColumns) }
    private var isAnimatingChange = false
    private var viewsPendingRemoval: [NSView] = []

    private var lastManagedSpaceID: UInt64? { desktopIDs.last }

    var hasActiveDesktopGesture: Bool {
        // One row owns the complete pointer sequence. Child buttons must not
        // split a drag when the pointer crosses a neighboring desktop tile.
        pressedDesktopID != nil || dragSourceID != nil
    }

    // MARK: - Keyboard Selection Indicator
    func updateFocusForTile(_ button: DesktopTileButton, focused: Bool) {
        guard let index = buttons.firstIndex(of: button),
              numberLabels.indices.contains(index),
              let labelCell = numberLabels[index].cell as? DesktopLabelCell else { return }
        labelCell.isKeyboardSelected = focused
        if !button.representsFullscreenSpace {
            let isBold = focused || button.state == .on
            numberLabels[index].font = .monospacedDigitSystemFont(
                ofSize: isBold ? 12 : 11,
                weight: isBold ? .bold : .medium
            )
        }
        numberLabels[index].needsDisplay = true
        if !closeBadge.isHidden, let hoveredIndex, buttons.indices.contains(hoveredIndex) {
            closeBadge.frame = closeBadgeFrame(for: hoveredIndex)
            bringCloseBadgeToFront()
        }
    }

    func clearKeyboardFocusSelection() {
        for (index, label) in numberLabels.enumerated() {
            if let cell = label.cell as? DesktopLabelCell {
                cell.isKeyboardSelected = false
            }
            if buttons.indices.contains(index) && !buttons[index].representsFullscreenSpace {
                let isBold = buttons[index].state == .on
                label.font = .monospacedDigitSystemFont(
                    ofSize: isBold ? 12 : 11,
                    weight: isBold ? .bold : .medium
                )
            }
            label.needsDisplay = true
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Desktop Manager")
        wantsLayer = true
        layer?.masksToBounds = false
        addButton.bezelStyle = .regularSquare
        addButton.isBordered = false
        addButton.setButtonType(.momentaryPushIn)
        addButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Add desktop")
        addButton.imagePosition = .imageOnly
        addButton.title = ""
        addButton.target = self
        addButton.action = #selector(addDesktop)
        addButton.setAccessibilityLabel("Add desktop")
        addButton.isHidden = true
        addButton.shouldAllowMouseHover = { [weak self] in
            self?.shouldAllowPointerHover(fromUserPointerEvent: true) ?? true
        }
        addButton.onHoverChanged = { [weak self] hovered in
            guard let self else { return }
            if hovered, let displayID = self.latestSnapshot?.displayID {
                self.reportHoverTarget(.add(displayID))
            } else {
                self.reportedHoverTarget = nil
            }
        }
        addSubview(addButton)
        closeBadge = makeCloseBadge()
        addSubview(closeBadge)
        dragPreview.isHidden = true
        dragPreview.alphaValue = 1
        addSubview(dragPreview)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAccentColors),
            name: NSColor.systemColorsDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAccentColors),
            name: DesktopWallpaperThumbnails.didChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            cancelHeightAnimation()
            portalExitButton?.removeFromSuperview()
            portalExitButton = nil
            isAnimatingChange = false
            addButton.alphaValue = 1.0
            hoveredID = nil
            hoveredIndex = nil
            hideCloseBadge(animated: false)
            clearKeyboardFocusSelection()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        numberLabels.forEach { $0.needsDisplay = true }
    }

    override func mouseDown(with event: NSEvent) {
        gestureGeneration &+= 1
        pressedDesktopID = nil
        mouseDownLocationInWindow = nil
        desktopDragStarted = false

        let point = convert(event.locationInWindow, from: nil)
        guard let index = buttons.firstIndex(where: { $0.frame.contains(point) }) else { return }
        (superview as? DesktopDisplaySectionsView)?.unlockPointerHover()
        pressedDesktopID = desktopIDs[index]
        mouseDownLocationInWindow = event.locationInWindow
        hideCloseBadge(animated: false)
        addButton.setHovered(false, animated: false)
        // Holding a desktop clears its tooltip, which stays away until release.
        setTileToolTipsHidden(true)
        trackPressedDesktop()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let source = pressedDesktopID,
              let origin = mouseDownLocationInWindow,
              let index = desktopIDs.firstIndex(of: source),
              buttons.indices.contains(index), buttons[index].canReorder else { return }
        let beginning = !desktopDragStarted
        // The hand closes at the first movement, before the desktop itself
        // lifts, so a slightly unsteady click still selects it.
        if !showsGrabCursor, event.locationInWindow != origin {
            showsGrabCursor = true
            NSCursor.closedHand.set()
        }
        if beginning,
           hypot(event.locationInWindow.x - origin.x, event.locationInWindow.y - origin.y) < 5 {
            return
        }
        desktopDragStarted = true
        trackReorder(buttons[index], event: event, beginning: beginning)
    }

    override func mouseUp(with event: NSEvent) {
        desktopInteractionTrace("row mouseUp received")
        release(atWindowPoint: event.locationInWindow)
    }

    private func release(atWindowPoint location: NSPoint) {
        guard let source = pressedDesktopID else { return }
        let completedDrag = desktopDragStarted
        let generation = gestureGeneration
        pressedDesktopID = nil
        mouseDownLocationInWindow = nil
        desktopDragStarted = false

        if completedDrag {
            // Let AppKit finish delivering the physical release, but stay in
            // NSMenu's tracking mode so completion cannot wait for menu close.
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { [weak self] in
                guard let self, self.gestureGeneration == generation else { return }
                desktopInteractionTrace("row release completion")
                self.finishReorder(cancelled: self.window == nil)
            }
            return
        }

        if showsGrabCursor {
            showsGrabCursor = false
            NSCursor.arrow.set()
        }
        setTileToolTipsHidden(false)
        let point = convert(location, from: nil)
        guard let index = desktopIDs.firstIndex(of: source),
              buttons.indices.contains(index),
              buttons[index].frame.contains(point), buttons[index].isEnabled else { return }
        selectDesktop(buttons[index])
    }

    private var isActiveDisplay = true

    private func createTileButton(index: Int, identifier: UInt64, applicationIcons: [DesktopApplicationIcon]) -> (DesktopTileButton, NSTextField) {
        let button = DesktopTileButton(title: "\(index + 1)", target: self, action: #selector(selectDesktop(_:)))
        button.applicationIcons = applicationIcons
        let names = button.applicationIcons.map(\.name).joined(separator: ", ")
        button.desktopToolTip = names.isEmpty ? "Desktop \(index + 1)" : "Desktop \(index + 1): \(names)"
        button.cell = DesktopTileCell(textCell: "\(index + 1)")
        button.target = self
        button.action = #selector(selectDesktop(_:))
        button.tag = index
        // The manager draws its own active, hover, drop, and keyboard-focus
        // indicators. Suppress AppKit's square button bezel so idle desktops
        // do not sit on a permanent blue-tinted background.
        button.isBordered = false
        button.setButtonType(.pushOnPushOff)
        button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        button.setAccessibilityLabel("Desktop \(index + 1)")

        let label = DesktopNumberLabel(labelWithString: "\(index + 1)")
        label.wantsLayer = true
        label.cell = DesktopLabelCell(textCell: "\(index + 1)")
        label.isBordered = false
        label.isEditable = false
        label.drawsBackground = false
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.alignment = .center
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.cell?.wraps = true
        label.cell?.usesSingleLineMode = false
        label.setAccessibilityElement(false)
        button.hoverStateChanged = { [weak label] isHovered in
            (label?.cell as? DesktopLabelCell)?.isDesktopHovered = isHovered
        }
        return (button, label)
    }

    private func isTileClosable(at index: Int) -> Bool {
        guard buttons.indices.contains(index) else { return false }
        return buttons[index].representsFullscreenSpace
            || (canCloseRegularDesktops && (latestSnapshot?.desktopIDs.count ?? 0) > 1)
    }

    private func updateButtonProperties(snapshot: DesktopSelectionSnapshot?, ids: [UInt64],
                                        enabled: Bool, canAdd: Bool, canClose: Bool, canReorder: Bool) {
        let currentID = snapshot?.currentID
        let activeTileIndex = currentID.flatMap { id in
            ids.firstIndex(of: id) ?? snapshot?.associatedDesktopIndex(for: id)
        }

        for (index, button) in buttons.enumerated() {
            button.tag = index
            let isCurrent = index == activeTileIndex
            button.state = isCurrent ? .on : .off
            button.belongsToActiveDisplay = isActiveDisplay
            updateVisualState(at: index, snapshot: snapshot)

            // A current Space on another display remains a navigation target so
            // selecting it can transfer the pointer without changing Spaces.
            button.interactionBlocked = !enabled
            // Temporary work blocks input, not the tile's native appearance.
            button.isEnabled = true
            // A full-screen app moves among its own display's tiles, like in
            // Mission Control; a desktop needs another desktop beside it.
            button.canReorder = enabled && canReorder && (button.representsFullscreenSpace
                ? ids.count > 1
                : (snapshot?.desktopIDs.count ?? 0) > 1)
            // Keep the app inventory tooltip intact across status refreshes.
            if button.desktopToolTip == nil { button.desktopToolTip = "Desktop \(index + 1)" }
        }
        canAddDesktop = !ids.isEmpty && canAdd
        addButton.isHidden = !canAddDesktop
        if addButton.isHidden { addButton.setHovered(false, animated: false) }
        hoverEnabled = enabled
        canCloseRegularDesktops = canClose
        let hasClosableDesktops = (canClose && (snapshot?.desktopIDs.count ?? 0) > 1)
            || !(snapshot?.fullscreenSpaceIDs.isEmpty ?? true)
        closingEnabled = enabled && hasClosableDesktops
        closeButton.isEnabled = closingEnabled
        if !closingEnabled { hideCloseBadge(animated: false) }
        addButton.interactionBlocked = !enabled
        addButton.isEnabled = canAdd && !ids.isEmpty
        if !addButton.isEnabled { addButton.setHovered(false, animated: false) }
        addButton.addToolTip = canAdd ? "Add a new desktop" : "Desktop creation is unavailable on this macOS version"
    }

    func update(_ snapshot: DesktopSelectionSnapshot?, enabled: Bool, canAdd: Bool = true, canClose: Bool = false,
                canReorder: Bool = true, maxColumns: Int = 5, isActiveDisplay: Bool = true) {
        self.maxColumns = max(1, maxColumns)
        self.isActiveDisplay = isActiveDisplay
        latestSnapshot = snapshot
        let ids = snapshot?.managerSpaceIDs ?? []
        if dragSourceID == nil && enabled { previewOrder = [] }

        if isAnimatingChange {
            if ids != desktopIDs { cancelReflowAnimations() }
            if ids == desktopIDs {
                updateButtonProperties(snapshot: snapshot, ids: ids, enabled: enabled,
                                       canAdd: canAdd, canClose: canClose, canReorder: canReorder)
                needsLayout = true
                layoutSubtreeIfNeeded()
                return
            }
            animationGeneration &+= 1
            cancelHeightAnimation()
            if !viewsPendingRemoval.isEmpty {
                viewsPendingRemoval.forEach { $0.removeFromSuperview() }
                viewsPendingRemoval.removeAll()
            }
            portalExitButton?.removeFromSuperview()
            portalExitButton = nil
            isAnimatingChange = false
        } else {
            cancelHeightAnimation()
            if !viewsPendingRemoval.isEmpty {
                viewsPendingRemoval.forEach { $0.removeFromSuperview() }
                viewsPendingRemoval.removeAll()
            }
            portalExitButton?.removeFromSuperview()
            portalExitButton = nil
        }

        if ids != desktopIDs && Set(ids) == Set(desktopIDs) {
            // Preserve the controls participating in NSMenu's mouse tracking.
            // A reorder changes their positions, not their view identities.
            let existing = Dictionary(uniqueKeysWithValues: desktopIDs.enumerated().map {
                ($0.element, (buttons[$0.offset], numberLabels[$0.offset]))
            })
            if dragSourceID != nil { finishReorder(cancelled: true) }
            previewOrder = []
            buttons = ids.compactMap { existing[$0]?.0 }
            numberLabels = ids.compactMap { existing[$0]?.1 }
            desktopIDs = ids
            updateButtonProperties(snapshot: snapshot, ids: ids, enabled: enabled,
                                   canAdd: canAdd, canClose: canClose, canReorder: canReorder)
            refreshRowHeights()
            needsLayout = true
        } else if ids != desktopIDs {
            let isInitialSetup = desktopIDs.isEmpty
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let hasContinuity = !desktopIDs.isEmpty && !Set(desktopIDs).isDisjoint(with: Set(ids))
            let shouldAnimate = window != nil && !isInitialSetup && !ids.isEmpty && !reduceMotion && hasContinuity

            let previousIcons = Dictionary(uniqueKeysWithValues: zip(desktopIDs, buttons.map(\.applicationIcons)))
            finishReorder(cancelled: true)
            hoveredID = nil
            hoveredIndex = nil
            hideCloseBadge(animated: false)

            if !shouldAnimate {
                buttons.forEach { $0.removeFromSuperview() }
                numberLabels.forEach { $0.removeFromSuperview() }
                buttons = []
                numberLabels = []
                desktopIDs = ids
                for (index, identifier) in ids.enumerated() {
                    let (button, label) = createTileButton(index: index, identifier: identifier, applicationIcons: previousIcons[identifier] ?? [])
                    buttons.append(button)
                    numberLabels.append(label)
                    addSubview(button)
                    addSubview(label)
                }
                updateButtonProperties(snapshot: snapshot, ids: ids, enabled: enabled,
                                       canAdd: canAdd, canClose: canClose, canReorder: canReorder)
                refreshRowHeights()
                previousLayoutColumns = self.columns
                needsLayout = true
            } else {
                animationGeneration &+= 1
                let currentAnimGen = animationGeneration
                let oldColumns = previousLayoutColumns
                let oldPlusFrame = addButton.frame
                self.isAnimatingChange = true

                let oldIDs = desktopIDs
                let newIDs = ids
                let existingButtons = Dictionary(uniqueKeysWithValues: zip(oldIDs, buttons))
                let existingLabels = Dictionary(uniqueKeysWithValues: zip(oldIDs, numberLabels))
                let removedIDs = Set(oldIDs).subtracting(newIDs)
                let isDeletionOnly = Self.isDeletionOnly(from: oldIDs, to: newIDs)
                let isInsertionOnly = Self.isInsertionOnly(from: oldIDs, to: newIDs)
                let usesConveyor = isDeletionOnly || isInsertionOnly

                var newButtons: [DesktopTileButton] = []
                var newLabels: [NSTextField] = []
                var newAddedButtons: [(DesktopTileButton, NSTextField)] = []

                for (index, identifier) in newIDs.enumerated() {
                    if let button = existingButtons[identifier], let label = existingLabels[identifier] {
                        newButtons.append(button)
                        newLabels.append(label)
                    } else {
                        let (button, label) = createTileButton(index: index, identifier: identifier, applicationIcons: previousIcons[identifier] ?? [])
                        button.alphaValue = 0
                        label.alphaValue = 0
                        addSubview(button)
                        addSubview(label)
                        newButtons.append(button)
                        newLabels.append(label)
                        newAddedButtons.append((button, label))
                    }
                }

                var viewsToRemove: [NSView] = []
                for identifier in removedIDs {
                    if let button = existingButtons[identifier] { viewsToRemove.append(button) }
                    if let label = existingLabels[identifier] { viewsToRemove.append(label) }
                }

                self.buttons = newButtons
                self.numberLabels = newLabels
                self.desktopIDs = newIDs
                self.viewsPendingRemoval = viewsToRemove

                updateButtonProperties(snapshot: snapshot, ids: ids, enabled: enabled,
                                       canAdd: canAdd, canClose: canClose, canReorder: canReorder)

                // A tile changing rows leaves a copy to finish sliding off its
                // old row. The copy is made after renumbering, so it carries the
                // same number as the tile arriving in the other row and never
                // repeats the number of the neighbor that takes its place.
                var departingCopies: [Int: [NSView]] = [:]
                if usesConveyor {
                    let newColumns = self.columns
                    for (newIndex, identifier) in newIDs.enumerated() {
                        guard let oldIndex = oldIDs.firstIndex(of: identifier),
                              oldIndex / oldColumns != newIndex / newColumns,
                              let button = existingButtons[identifier],
                              let label = existingLabels[identifier] else { continue }
                        departingCopies[newIndex] = [Self.replica(of: button), Self.snapshot(of: label)].compactMap { $0 }
                    }
                }

                let heights = previewRowHeights
                let targetFrames = Self.tileFrames(
                    count: newButtons.count + (addButton.isHidden ? 0 : 1),
                    width: bounds.width,
                    heights: heights,
                    maxColumns: effectiveMaxColumns
                )
                previousLayoutColumns = self.columns

                let labelYOffset = numberLabelYOffset
                for (button, label) in newAddedButtons {
                    if let index = newButtons.firstIndex(of: button) {
                        let targetFrame = targetFrames[index]
                        button.frame = targetFrame
                        let labelMinX = max(0, targetFrame.minX - 4)
                        let labelWidth = min(bounds.width - labelMinX, targetFrame.width + 8)
                        label.frame = NSRect(x: labelMinX, y: targetFrame.maxY + labelYOffset, width: labelWidth, height: 20)
                    }
                }

                let targetPlusFrame = targetFrames.last ?? addButton.frame

                let isAddRowWrap = !addButton.isHidden
                    && newButtons.count > oldIDs.count
                    && oldPlusFrame.width > 0
                    && oldPlusFrame.minY < targetPlusFrame.minY
                    && oldPlusFrame.minX > targetPlusFrame.minX

                let isRemoveRowWrap = !addButton.isHidden
                    && newButtons.count < oldIDs.count
                    && oldPlusFrame.width > 0
                    && oldPlusFrame.minY > targetPlusFrame.minY
                    && oldPlusFrame.minX < targetPlusFrame.minX

                let isRowWrap = isAddRowWrap || isRemoveRowWrap

                if isRowWrap {
                    let exit = DesktopAddButton(frame: oldPlusFrame)
                    exit.bezelStyle = addButton.bezelStyle
                    exit.setButtonType(.momentaryPushIn)
                    exit.image = addButton.image
                    exit.imagePosition = addButton.imagePosition
                    exit.title = ""
                    exit.isEnabled = false
                    exit.setAccessibilityElement(false)
                    exit.setHovered(false, animated: false)
                    addSubview(exit)
                    self.portalExitButton = exit
                    addButton.setHovered(false, animated: false)

                    // The conveyor slides the add button between rows; other
                    // changes crossfade it in place.
                    if !usesConveyor {
                        let exitFade = CABasicAnimation(keyPath: "opacity")
                        exitFade.fromValue = 1.0
                        exitFade.toValue = 0.0
                        exitFade.duration = 0.24
                        exitFade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        exitFade.preferredFrameRateRange = .fullRefresh(for: self)
                        exit.layer?.add(exitFade, forKey: "crossfadeExit")
                        exit.layer?.opacity = 0.0

                        addButton.layer?.removeAllAnimations()
                        addButton.frame = targetPlusFrame

                        let enterFade = CABasicAnimation(keyPath: "opacity")
                        enterFade.fromValue = 0.0
                        enterFade.toValue = 1.0
                        enterFade.duration = 0.26
                        enterFade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                        enterFade.preferredFrameRateRange = .fullRefresh(for: self)
                        addButton.layer?.add(enterFade, forKey: "crossfadeEnter")
                        addButton.layer?.opacity = 1.0
                        addButton.alphaValue = 1.0
                    }
                }

                if usesConveyor {
                    animateHeight(to: expectedHeight, duration: 0.34)
                    animateConveyor(
                        isInsertion: isInsertionOnly,
                        changedViews: isInsertionOnly ? newAddedButtons.flatMap { [$0.0, $0.1] } : viewsToRemove,
                        tiles: Array(zip(newButtons, newLabels)),
                        targetFrames: targetFrames,
                        targetPlusFrame: targetPlusFrame,
                        plusExit: isRowWrap ? portalExitButton : nil,
                        departingCopies: departingCopies,
                        generation: currentAnimGen
                    )
                    return
                }

                let groupDuration: TimeInterval = isRowWrap ? 0.26 : 0.22
                animateHeight(to: expectedHeight, duration: groupDuration)

                NSAnimationContext.runAnimationGroup({ context in
                    context.duration = groupDuration
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    context.allowsImplicitAnimation = true

                    for view in viewsToRemove {
                        view.animator().alphaValue = 0
                    }

                    for (index, button) in newButtons.enumerated() {
                        let targetFrame = targetFrames[index]
                        button.animator().frame = targetFrame
                        newLabels[index].animator().frame = self.labelFrame(for: targetFrame)
                        button.animator().alphaValue = 1
                        newLabels[index].animator().alphaValue = 1
                    }

                    if !isRowWrap {
                        addButton.animator().frame = targetPlusFrame
                        addButton.animator().alphaValue = 1.0
                    }
                }, completionHandler: { [weak self] in
                    guard let self, self.animationGeneration == currentAnimGen else { return }
                    self.finishChangeAnimation(targetPlusFrame: targetPlusFrame)
                })
            }
        } else {
            updateButtonProperties(snapshot: snapshot, ids: ids, enabled: enabled,
                                   canAdd: canAdd, canClose: canClose, canReorder: canReorder)
            refreshRowHeights()
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
    }

    static func isDeletionOnly(from previous: [UInt64], to current: [UInt64]) -> Bool {
        guard current.count < previous.count else { return false }
        let surviving = Set(current)
        return previous.filter { surviving.contains($0) } == current
    }

    static func isInsertionOnly(from previous: [UInt64], to current: [UInt64]) -> Bool {
        isDeletionOnly(from: current, to: previous)
    }

    private func labelFrame(for tileFrame: NSRect) -> NSRect {
        let labelMinX = max(0, tileFrame.minX - 4)
        let labelWidth = min(bounds.width - labelMinX, tileFrame.width + 8)
        return NSRect(x: labelMinX, y: tileFrame.maxY + numberLabelYOffset, width: labelWidth, height: 20)
    }

    private static let reflowKey = "desktopReflow"
    private static let reflowOpacityKey = "desktopReflowOpacity"

    /// Desktops move like a conveyor. A removed desktop shrinks and fades in
    /// place while every tile after it glides one slot back. An added desktop
    /// grows into the slot that opens as every tile after it glides one slot
    /// forward. A tile or the add button that changes rows keeps sliding off
    /// the edge of its old row as a copy while the real one slides in from the
    /// opposite edge of its new row. Both halves run together, so no slot is
    /// ever empty and nothing crosses the grid diagonally.
    private func animateConveyor(
        isInsertion: Bool,
        changedViews: [NSView],
        tiles: [(DesktopTileButton, NSTextField)],
        targetFrames: [NSRect],
        targetPlusFrame: NSRect,
        plusExit: NSView?,
        departingCopies: [Int: [NSView]],
        generation: UInt
    ) {
        struct Move {
            let views: [NSView]
            let targets: [NSRect]
            let copies: [NSView]
            var changesRow: Bool { !copies.isEmpty }
        }
        var moves: [Move] = []
        for (index, (button, label)) in tiles.enumerated() {
            let target = targetFrames[index]
            guard !button.frame.equalTo(target) else { continue }
            moves.append(Move(views: [button, label], targets: [target, labelFrame(for: target)],
                              copies: departingCopies[index] ?? []))
        }
        if !addButton.frame.equalTo(targetPlusFrame) {
            moves.append(Move(views: [addButton], targets: [targetPlusFrame], copies: plusExit.map { [$0] } ?? []))
        }
        // The tile moving into the change goes first. After an insertion that is
        // the far end, so every slot empties before its next occupant arrives.
        if isInsertion { moves.reverse() }

        let frameRate = CAFrameRateRange.fullRefresh(for: self)
        // A gentle ripple, capped so long grids still settle promptly.
        let stagger: CFTimeInterval = min(0.025, 0.14 / CFTimeInterval(max(1, moves.count - 1)))
        // A closed tile is nearly gone before its successor arrives, so the two
        // never overlap semi-transparently. An added tile arrives as the tile
        // leaving its slot clears it.
        let firstDelay: CFTimeInterval = isInsertion ? 0 : 0.08
        let arrivalDelay = stagger * CFTimeInterval(max(0, moves.count - 1)) + 0.1
        // Tiles move back after a deletion and forward after an insertion.
        let exitOffset = isInsertion ? Self.tilePitch : -Self.tilePitch
        let entry: ReflowMotion = isInsertion ? .enterFromLeadingEdge : .enterFromTrailingEdge

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.animationGeneration == generation else { return }
                self.finishChangeAnimation(targetPlusFrame: targetPlusFrame)
            }
        }

        for view in changedViews {
            if isInsertion {
                appear(view, delay: arrivalDelay, frameRate: frameRate)
            } else {
                disappear(view, frameRate: frameRate)
            }
        }

        for (step, move) in moves.enumerated() {
            // After a deletion, a tile entering from the row's edge starts a
            // little earlier so it arrives as the closed tile fades, leaving no
            // empty frame between.
            let delay = firstDelay + stagger * CFTimeInterval(step) - (move.changesRow && !isInsertion ? 0.04 : 0)
            for copy in move.copies {
                if copy.superview == nil {
                    addSubview(copy, positioned: .below, relativeTo: closeBadge)
                    viewsPendingRemoval.append(copy)
                }
                slideOff(copy, by: exitOffset, delay: delay, frameRate: frameRate)
            }
            for (view, target) in zip(move.views, move.targets) {
                reflow(view, to: target, delay: delay, motion: move.changesRow ? entry : .glide, frameRate: frameRate)
            }
        }
        CATransaction.commit()
    }

    /// A transform that scales a layer about its center.
    private static func centeredScale(_ scale: CGFloat, in bounds: NSRect) -> CATransform3D {
        CATransform3DMakeAffineTransform(
            CGAffineTransform(translationX: bounds.width / 2, y: bounds.height / 2)
                .scaledBy(x: scale, y: scale)
                .translatedBy(x: -bounds.width / 2, y: -bounds.height / 2)
        )
    }

    /// Shrinks a closed tile and fades it and its label out in place.
    private func disappear(_ view: NSView, frameRate: CAFrameRateRange) {
        guard let layer = view.layer else { return }
        let duration: CFTimeInterval = 0.16
        layer.removeAllAnimations()
        layer.zPosition = -1
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.opacity
        fade.toValue = 0
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.preferredFrameRateRange = frameRate
        layer.add(fade, forKey: Self.reflowOpacityKey)
        layer.opacity = 0
        guard view is DesktopTileButton else { return }
        let shrunk = Self.centeredScale(0.85, in: view.bounds)
        let shrink = CABasicAnimation(keyPath: "transform")
        shrink.fromValue = layer.transform
        shrink.toValue = shrunk
        shrink.duration = duration
        shrink.timingFunction = CAMediaTimingFunction(name: .easeOut)
        shrink.preferredFrameRateRange = frameRate
        layer.add(shrink, forKey: Self.reflowKey)
        layer.transform = shrunk
    }

    /// Grows a new tile and fades it and its label in place.
    private func appear(_ view: NSView, delay: CFTimeInterval, frameRate: CAFrameRateRange) {
        view.alphaValue = 1
        guard let layer = view.layer else { return }
        let beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.22
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        var animations: [(CABasicAnimation, String)] = [(fade, Self.reflowOpacityKey)]
        if view is DesktopTileButton {
            let grow = CABasicAnimation(keyPath: "transform")
            grow.fromValue = Self.centeredScale(0.85, in: view.bounds)
            grow.toValue = CATransform3DIdentity
            grow.duration = 0.3
            grow.timingFunction = Self.reflowTiming
            animations.append((grow, Self.reflowKey))
        }
        for (animation, key) in animations {
            animation.beginTime = beginTime
            animation.fillMode = .backwards
            animation.preferredFrameRateRange = frameRate
            layer.add(animation, forKey: key)
        }
    }

    private enum ReflowMotion {
        /// Slides from the current position to the new slot.
        case glide
        /// Slides one slot in from the row's trailing edge while fading in.
        case enterFromTrailingEdge
        /// Slides one slot in from the row's leading edge while fading in.
        case enterFromLeadingEdge
    }

    private static let reflowDuration: CFTimeInterval = 0.36
    private static let reflowTiming = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)

    /// Moves a view's model frame immediately and animates its layer there.
    private func reflow(_ view: NSView, to target: NSRect, delay: CFTimeInterval, motion: ReflowMotion,
                        frameRate: CAFrameRateRange) {
        guard let layer = view.layer else {
            view.frame = target
            return
        }
        let start = layer.presentation()?.position ?? layer.position
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            view.frame = target
        }
        let end = layer.position
        guard start != end else { return }
        let beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay

        let slide = CABasicAnimation(keyPath: "position")
        slide.toValue = end
        slide.duration = Self.reflowDuration
        slide.timingFunction = Self.reflowTiming
        slide.beginTime = beginTime
        slide.fillMode = .backwards
        slide.preferredFrameRateRange = frameRate

        switch motion {
        case .glide:
            slide.fromValue = start
            layer.add(slide, forKey: Self.reflowKey)
        case .enterFromTrailingEdge, .enterFromLeadingEdge:
            let offset = motion == .enterFromTrailingEdge ? Self.tilePitch : -Self.tilePitch
            slide.fromValue = CGPoint(x: end.x + offset, y: end.y)
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.26
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fade.beginTime = beginTime
            fade.fillMode = .backwards
            fade.preferredFrameRateRange = frameRate
            layer.add(slide, forKey: Self.reflowKey)
            layer.add(fade, forKey: Self.reflowOpacityKey)
        }
    }

    /// Carries a departing copy one slot past the edge of its old row.
    private func slideOff(_ snapshot: NSView, by offset: CGFloat, delay: CFTimeInterval, frameRate: CAFrameRateRange) {
        guard let layer = snapshot.layer else { return }
        layer.zPosition = -0.5
        let start = layer.position
        let beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        let slide = CABasicAnimation(keyPath: "position")
        slide.fromValue = start
        slide.toValue = CGPoint(x: start.x + offset, y: start.y)
        slide.duration = Self.reflowDuration
        slide.timingFunction = Self.reflowTiming
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.26
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        for animation in [slide, fade] {
            animation.beginTime = beginTime
            animation.fillMode = .backwards
            animation.preferredFrameRateRange = frameRate
        }
        layer.add(slide, forKey: Self.reflowKey)
        layer.add(fade, forKey: Self.reflowOpacityKey)
        layer.position = slide.toValue as? CGPoint ?? start
        layer.opacity = 0
    }

    /// A live, non-interactive copy of `button` as currently drawn, at its
    /// frame. A cached bitmap cannot hold the tile's Liquid Glass outline,
    /// which would render as a solid dark square.
    private static func replica(of button: DesktopTileButton) -> NSView {
        let host = DesktopReflowReplicaHost(frame: button.frame)
        host.wantsLayer = true
        host.setAccessibilityElement(false)
        let replica = DesktopTileButton(frame: host.bounds)
        replica.cell = DesktopTileCell(textCell: button.title)
        replica.isBordered = false
        replica.setButtonType(.pushOnPushOff)
        replica.state = button.state
        replica.belongsToActiveDisplay = button.belongsToActiveDisplay
        replica.representsFullscreenSpace = button.representsFullscreenSpace
        replica.showsFullscreenOutline = button.showsFullscreenOutline
        replica.contentTintColor = button.contentTintColor
        replica.applicationIcons = button.applicationIcons
        replica.wallpaper = button.wallpaper
        replica.setAccessibilityElement(false)
        host.addSubview(replica)
        return host
    }

    /// A static, non-interactive image of `view` as currently drawn, at its frame.
    private static func snapshot(of view: NSView) -> NSView? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let representation = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: representation)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(representation)
        let snapshot = DesktopReflowSnapshotView(frame: view.frame)
        snapshot.image = image
        snapshot.imageScaling = .scaleAxesIndependently
        snapshot.wantsLayer = true
        snapshot.setAccessibilityElement(false)
        return snapshot
    }

    private func cancelReflowAnimations() {
        for view in buttons as [NSView] + numberLabels as [NSView] + [addButton] {
            view.layer?.removeAnimation(forKey: Self.reflowKey)
            view.layer?.removeAnimation(forKey: Self.reflowOpacityKey)
        }
    }

    private func finishChangeAnimation(targetPlusFrame: NSRect) {
        cancelHeightAnimation()
        portalExitButton?.removeFromSuperview()
        portalExitButton = nil
        addButton.layer?.removeAnimation(forKey: "crossfadeEnter")
        addButton.layer?.opacity = 1.0
        addButton.alphaValue = 1.0
        addButton.frame = targetPlusFrame
        viewsPendingRemoval.forEach { $0.removeFromSuperview() }
        viewsPendingRemoval.removeAll()
        isAnimatingChange = false
        refreshRowHeights()
        dragSlots = buttons.map(\.frame)
        bringCloseBadgeToFront()
        updateHover(fromUserPointerEvent: false)
    }

    private var rowHeights: [CGFloat] {
        stride(from: 0, to: buttons.count, by: columns).map { start in
            buttons[start..<min(start + columns, buttons.count)].contains { $0.applicationIcons.count > 4 }
                ? DesktopBoxMetrics.tallHeight : DesktopBoxMetrics.compactHeight
        }
    }

    private var isAddButtonAlone: Bool {
        !addButton.isHidden && buttons.count > 0 && buttons.count % columns == 0
    }

    private var expectedHeight: CGFloat {
        let heights = previewRowHeights
        let fullHeight: CGFloat = heights.isEmpty ? 0 : heights.reduce(6) { $0 + $1 + 26 }
        return isAddButtonAlone ? (fullHeight - 18) : fullHeight
    }

    private func refreshRowHeights() {
        cancelHeightAnimation()
        let height = expectedHeight
        if frame.height != height {
            frame.size.height = height
            (superview as? DesktopDisplaySectionsView)?.arrangeSections()
        }
        needsLayout = true
    }

    private func animateHeight(to targetHeight: CGFloat, duration: TimeInterval) {
        cancelHeightAnimation()

        let startHeight = frame.height
        guard duration > 0, abs(startHeight - targetHeight) > 0.5, window != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            if frame.height != targetHeight {
                frame.size.height = targetHeight
                (superview as? DesktopDisplaySectionsView)?.arrangeSections()
            }
            return
        }

        heightAnimation = EasedAnimation(view: self, duration: duration) { [weak self] progress, finished in
            guard let self else { return }
            let currentHeight = startHeight + (targetHeight - startHeight) * progress
            if abs(self.frame.height - currentHeight) > 0.01 {
                self.frame.size.height = currentHeight
                (self.superview as? DesktopDisplaySectionsView)?.arrangeSections()
            }

            if finished {
                self.frame.size.height = targetHeight
                (self.superview as? DesktopDisplaySectionsView)?.arrangeSections()
                self.cancelHeightAnimation()
            }
        }
    }

    override func layout() {
        super.layout()
        if isAnimatingChange { return }
        if externalDropTarget != nil {
            // Background icon refreshes must not reset an expanded drag row
            // to its pre-drop size or interrupt the wrap with old tile frames.
            if externalLayoutWidth != bounds.width || externalLayoutHeights != previewRowHeights {
                applyExternalShuffle(animated: false)
            }
            return
        }
        let heights = previewRowHeights

        let cellCount = buttons.isEmpty ? 0 : buttons.count + (addButton.isHidden ? 0 : 1)
        let frames = Self.tileFrames(count: cellCount, width: bounds.width, heights: heights, maxColumns: effectiveMaxColumns)
        let labelYOffset = numberLabelYOffset
        for (index, button) in buttons.enumerated() {
            button.frame = frames[index]
            let labelMinX = max(0, button.frame.minX - 4)
            let labelWidth = min(bounds.width - labelMinX, button.frame.width + 8)
            numberLabels[index].frame = NSRect(x: labelMinX, y: button.frame.maxY + labelYOffset, width: labelWidth, height: 20)
        }
        if !addButton.isHidden, let last = frames.last {
            addButton.frame = last
        }
        dragSlots = buttons.map(\.frame)
        previousLayoutColumns = self.columns
        applyShuffle(animated: false)
        if externalDropTarget != nil { applyExternalShuffle(animated: false) }
        // Keep the close control above all numbered buttons after a rebuild.
        bringCloseBadgeToFront()
        updateHover(fromUserPointerEvent: false)
    }

    func updateApplicationIcons(_ applications: [UInt64: [DesktopApplicationIcon]]) {
        applicationIconsBySpace = applications
        for index in buttons.indices {
            updateVisualState(at: index, snapshot: latestSnapshot)
        }
        if !isAnimatingChange {
            refreshRowHeights()
        }
    }

    @objc private func refreshAccentColors() {
        for index in buttons.indices { updateVisualState(at: index, snapshot: latestSnapshot) }
    }

    private func updateVisualState(at index: Int, snapshot: DesktopSelectionSnapshot?) {
        guard buttons.indices.contains(index), numberLabels.indices.contains(index),
              desktopIDs.indices.contains(index) else { return }
        let button = buttons[index]
        let spaceID = desktopIDs[index]
        // Fullscreen Spaces have their own tiles. A neighboring numbered
        // desktop must never inherit their marker, color, or label styling.
        let representsFullscreenSpace = snapshot?.fullscreenSpaceIDs.contains(spaceID) == true
        let isCurrentOnActiveDisplay = button.state == .on && isActiveDisplay
        let currentID = snapshot?.currentID
        let isCurrentOnFullscreen = currentID.map { snapshot?.desktopIDs.contains($0) == false } ?? false
        let isAssociatedFullscreen = !representsFullscreenSpace
            && button.state == .on
            && isCurrentOnFullscreen
            && isCurrentOnActiveDisplay

        button.wallpaper = snapshot.flatMap {
            DesktopWallpaperThumbnails.shared.image(forSpace: spaceID, on: $0.displayID, currentSpaceID: $0.currentID)
        }
        button.representsFullscreenSpace = representsFullscreenSpace
        let showsGreen = (representsFullscreenSpace || isAssociatedFullscreen)
            && DesktopBoxFullscreenPreference.greenOutlineEnabled
        button.showsFullscreenOutline = showsGreen
        let activeColor: NSColor = showsGreen ? .systemGreen : .systemBlue
        button.contentTintColor = (isCurrentOnActiveDisplay || representsFullscreenSpace)
            ? activeColor : .systemGray
        button.needsDisplay = true

        let displayedApps: [DesktopApplicationIcon]
        if representsFullscreenSpace, let snapshot {
            let contentIDs = snapshot.fullscreenContentSpaceIDs[spaceID] ?? []
            var seenNames = Set<String>()
            let contentApps = contentIDs
                .flatMap { self.applicationIconsBySpace[$0] ?? [] }
                .filter { seenNames.insert($0.name).inserted }
            displayedApps = contentApps.isEmpty
                ? (self.applicationIconsBySpace[spaceID] ?? [])
                : contentApps
        } else {
            displayedApps = applicationIconsBySpace[spaceID] ?? []
        }
        button.applicationIcons = displayedApps
        let textColor = isCurrentOnActiveDisplay ? activeColor : .labelColor
        let desktopNumber = snapshot?.desktopIDs.firstIndex(of: spaceID).map { $0 + 1 }
        let rawFullscreenName = snapshot?.fullscreenApplicationNames[spaceID]
            ?? displayedApps.first?.name
            ?? "Fullscreen"
        let bundleID = displayedApps.first?.bundleIdentifier
        let fullscreenName = DesktopBoxFullscreenPreference.displayFullscreenName(rawFullscreenName, bundleIdentifier: bundleID)
        if representsFullscreenSpace {
            numberLabels[index].lineBreakMode = .byWordWrapping
            numberLabels[index].attributedStringValue = DesktopBoxFullscreenPreference.formattedFullscreenName(
                fullscreenName, textColor: .labelColor, availableWidth: max(44.0, numberLabels[index].frame.width)
            )
        } else {
            numberLabels[index].lineBreakMode = .byTruncatingTail
            numberLabels[index].attributedStringValue = DesktopBoxFullscreenPreference.formattedLabel(
                desktopNumber: desktopNumber ?? index + 1,
                isFullscreen: isAssociatedFullscreen,
                textColor: textColor
            )
        }
        numberLabels[index].textColor = textColor
        if let labelCell = numberLabels[index].cell as? DesktopLabelCell {
            labelCell.isPillActive = isCurrentOnActiveDisplay
            // The full-screen app you're on is highlighted like a current
            // desktop, even while its box has a green outline.
            labelCell.activePillColor = representsFullscreenSpace ? .systemBlue : activeColor
            labelCell.representsFullscreenSpace = representsFullscreenSpace
            labelCell.isKeyboardSelected = button.isKeyboardFocused
            labelCell.isDesktopHovered = button.isTileHovered
        }
        numberLabels[index].needsDisplay = true
        if let desktopNumber, !representsFullscreenSpace {
            let isBold = button.isKeyboardFocused || button.state == .on
            numberLabels[index].font = .monospacedDigitSystemFont(
                ofSize: isBold ? 12 : 11,
                weight: isBold ? .bold : .medium
            )
            button.title = "\(desktopNumber)"
        } else {
            button.title = fullscreenName
        }

        let tooltip: String
        if representsFullscreenSpace {
            tooltip = "Fullscreen: \(fullscreenName)"
        } else {
            let names = displayedApps.map(\.name)
            let title = "Desktop \(desktopNumber ?? index + 1)"
            tooltip = title + ": " + (names.isEmpty ? "Empty" : names.joined(separator: ", "))
        }
        if button.desktopToolTip != tooltip { button.desktopToolTip = tooltip }
        button.setAccessibilityLabel(tooltip)
    }

    private func trackReorder(_ button: DesktopTileButton, event: NSEvent, beginning: Bool) {
        guard !isAnimatingChange, hoverEnabled, desktopIDs.indices.contains(button.tag) else { return }
        if beginning {
            pendingDropGeneration &+= 1
            layoutSubtreeIfNeeded()
            dragSourceID = desktopIDs[button.tag]
            dragOriginalIDs = desktopIDs
            previewOrder = desktopIDs
            hideCloseBadge(animated: false)
            addButton.setHovered(false, animated: false)
            if let image = button.dragImage() { dragPreview.image = image }
            dragPreview.frame.size = button.frame.size
            dragPreview.setOutline(button.makeDragOutline())
            dragPreview.isHidden = false
            (superview ?? self).addSubview(dragPreview, positioned: .above, relativeTo: nil)
            // The desktop itself moves, held where it was grabbed, leaving
            // its place empty rather than a faint copy behind. Its number
            // moves with it.
            button.alphaValue = 0
            draggedNumberLabel = numberLabels[button.tag]
            let grabbed = mouseDownLocationInWindow ?? event.locationInWindow
            dragGrabOffset = grabbed.x - convert(NSPoint(x: button.frame.midX, y: 0), to: nil).x
        }
        guard dragOriginalIDs == desktopIDs else { finishReorder(cancelled: true); return }
        // A full-screen app stays on its display: Mission Control won't move
        // one to another.
        let externalTarget = button.representsFullscreenSpace ? nil : crossDisplayTarget?(event.locationInWindow)
        // The dragged desktop slides along a row of tiles, never up or down
        // off it nor past its ends, and moves to another row only when you
        // point at that row.
        let lane = (externalTarget != nil ? crossDisplayLane?(event.locationInWindow) : nil)
            ?? dragLane(nearWindowPoint: event.locationInWindow)
        let size = dragPreview.frame.size
        var center = NSPoint(x: event.locationInWindow.x - dragGrabOffset, y: event.locationInWindow.y)
        if let lane {
            center.x = min(max(center.x, lane.minX + size.width / 2), lane.maxX - size.width / 2)
            center.y = lane.midY
        }
        let previewCenter = (dragPreview.superview ?? self).convert(center, from: nil)
        dragPreview.frame.origin = NSPoint(x: previewCenter.x - size.width / 2, y: previewCenter.y - size.height / 2)
        // Over another display's row, that row's own numbers show instead.
        draggedNumberLabel?.alphaValue = externalTarget == nil ? 1 : 0
        placeDraggedNumberLabel()
        // Hit-test stationary slots, not the tiles moving out of the way.
        // Otherwise an animated neighbor can repeatedly reverse the shuffle.
        // In its own row, the desktop goes to the place nearest where it is.
        var destination: Int?
        if externalTarget == nil, lane != nil {
            let point = convert(center, from: nil)
            destination = dragSlots.indices
                .filter { dragSlots[$0].minY <= point.y && point.y <= dragSlots[$0].maxY }
                .min { abs(dragSlots[$0].midX - point.x) < abs(dragSlots[$1].midX - point.x) }
        }
        dragAppends = externalTarget?.after ?? false
        let localTarget = destination.flatMap { desktopIDs.indices.contains($0) ? desktopIDs[$0] : nil }
        let target = externalTarget?.id ?? localTarget
        if target != dragTargetID {
            dragTargetID = target
            previewOrder = desktopIDs
            if let destination, let source = dragSourceID,
               let from = previewOrder.firstIndex(of: source) {
                previewOrder.remove(at: from)
                previewOrder.insert(source, at: destination)
            }
            applyShuffle(animated: true)
        }
    }

    private func applyShuffle(animated: Bool) {
        guard dragSlots.count == buttons.count, previewOrder.count == desktopIDs.count else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.18 : 0
            for (index, identifier) in desktopIDs.enumerated() {
                guard let slot = previewOrder.firstIndex(of: identifier) else { continue }
                let frame = dragSlots[slot]
                let labelFrame = numberLabelFrame(under: frame)
                // A dragged desktop's number stays underneath it instead (below).
                let label: NSTextField? = numberLabels[index] === draggedNumberLabel ? nil : numberLabels[index]
                if context.duration > 0 {
                    buttons[index].animator().frame = frame
                    label?.animator().frame = labelFrame
                } else {
                    buttons[index].frame = frame
                    label?.frame = labelFrame
                }
            }
        }
        placeDraggedNumberLabel()
    }

    func setToolTipsHiddenForKeyboard(_ hidden: Bool) {
        if !hidden && hasActiveDesktopGesture { return }
        buttons.forEach { $0.hidesToolTip = hidden }
        addButton.hidesToolTip = hidden
    }

    /// Every display's tiles, since a desktop can be dragged onto another display's row.
    private func setTileToolTipsHidden(_ hidden: Bool) {
        func visit(_ view: NSView) {
            (view as? DesktopTileButton)?.hidesToolTip = hidden
            view.subviews.forEach(visit)
        }
        visit(window?.contentView ?? self)
    }

    private func finishReorder(cancelled: Bool, animated: Bool = true) {
        pendingDropGeneration &+= 1
        let completionGeneration = pendingDropGeneration
        let appends = dragAppends
        dragAppends = false
        clearCrossDisplayTarget?(animated)
        let source = dragSourceID, target = dragTargetID
        let valid = !cancelled && dragOriginalIDs == desktopIDs
        dragSourceID = nil
        dragTargetID = nil
        dragOriginalIDs = []
        setTileToolTipsHidden(false)
        dragPreview.isHidden = true
        addSubview(dragPreview)
        buttons.forEach { $0.alphaValue = 1; $0.isDropTarget = false }
        numberLabels.forEach { $0.alphaValue = 1 }
        draggedNumberLabel = nil
        if showsGrabCursor {
            showsGrabCursor = false
            NSCursor.arrow.set()
        }
        if !valid || source == target || target == nil {
            previewOrder = desktopIDs
            applyShuffle(animated: animated)
            previewOrder = []
        }
        if valid, let source, let target, source != target {
            // The number settles under the desktop's new place.
            applyShuffle(animated: animated)
            let expectedIDs = desktopIDs
            // Complete on the menu's next tracking-loop turn. Main-queue work
            // waits for NSMenu to close, which would strand the drag preview and
            // make the user's next click fall through to the app underneath.
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { [weak self] in
                guard let self,
                      self.pendingDropGeneration == completionGeneration,
                      self.window != nil,
                      self.desktopIDs == expectedIDs else { return }
                if appends { self.onAppend?(source, target) }
                else { self.onReorder?(source, target) }
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        // A replaced area doesn't know the pointer is inside, so it would
        // never report leaving, and a desktop that appeared under the pointer
        // would keep its hover. Assuming inside reports every exit.
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect, .assumeInside], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { updateHover(fromUserPointerEvent: true) }
    override func mouseMoved(with event: NSEvent) { updateHover(fromUserPointerEvent: true) }
    override func mouseExited(with event: NSEvent) { clearHover() }

    fileprivate func resetReportedHoverTarget() {
        reportedHoverTarget = nil
    }

    private func reportHoverTarget(_ target: DesktopDisplaySectionsView.NavigationTarget) {
        guard reportedHoverTarget != target else { return }
        reportedHoverTarget = target
        onHoverTargetChanged?(target)
    }

    private func makeCloseBadge() -> DesktopCloseBadgeView {
        let badge = DesktopCloseBadgeView(size: Self.closeBadgeSize, target: self, action: #selector(closeDesktop))
        badge.identifier = NSUserInterfaceItemIdentifier("desktopCloseContainer")
        badge.button.isEnabled = closingEnabled
        badge.layer?.zPosition = 101
        badge.alphaValue = 0
        badge.isHidden = true
        return badge
    }

    private func closeBadgeFrame(for index: Int) -> NSRect {
        guard buttons.indices.contains(index) else { return .zero }
        let tile = buttons[index].frame
        let isFocused = buttons[index].isKeyboardFocused
        let xOffset: CGFloat = isFocused ? -(tile.width * 0.04) : 0
        let yOffset: CGFloat = isFocused ? -(tile.height * 0.04) : 0
        return NSRect(
            x: tile.minX - Self.closeBadgeCornerOffset + xOffset,
            y: tile.minY - Self.closeBadgeCornerOffset + yOffset,
            width: Self.closeBadgeSize,
            height: Self.closeBadgeSize
        )
    }

    private func isPointInActiveCloseButton(_ point: NSPoint, index: Int) -> Bool {
        closeHitbox(for: index).contains(point) || closeBadge.frame.contains(point)
    }

    private func bringCloseBadgeToFront() {
        closeBadge.layer?.zPosition = 101
        if subviews.last !== closeBadge {
            addSubview(closeBadge, positioned: .above, relativeTo: nil)
        }
    }

    private func hideCloseBadge(animated: Bool) {
        if !animated || window == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            closeBadge.resetToHidden()
            let lingering = fadingCloseBadges
            fadingCloseBadges.removeAll()
            for badge in lingering {
                badge.fadeGeneration &+= 1
                badge.cancelAnimations()
                badge.isHidden = true
                badge.removeFromSuperview()
            }
            return
        }
        guard !closeBadge.isHidden else { return }
        let outgoing = closeBadge!
        outgoing.identifier = nil
        outgoing.button.identifier = nil
        outgoing.isInteractive = false
        outgoing.button.isEnabled = false
        outgoing.layer?.zPosition = 100
        closeBadge = makeCloseBadge()
        addSubview(closeBadge, positioned: .above, relativeTo: nil)
        dismissCloseBadge(outgoing, animated: true)
    }

    private func dismissCloseBadge(_ badge: DesktopCloseBadgeView, animated: Bool) {
        badge.fadeGeneration &+= 1
        let fadeID = badge.fadeGeneration
        badge.fadeAnimation?.invalidate()
        badge.fadeAnimation = nil
        let shouldAnimate = animated
            && !badge.isHidden
            && window != nil
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            badge.cancelAnimations()
            badge.isHidden = true
            badge.removeFromSuperview()
            fadingCloseBadges.removeAll { $0 === badge }
            return
        }
        if !fadingCloseBadges.contains(where: { $0 === badge }) {
            fadingCloseBadges.append(badge)
        }
        let startAlpha = badge.alphaValue
        let startScale = badge.currentFadeScale
        let duration = max(0.06, Self.closeFadeOutDuration * Double(max(0, startAlpha)))
        badge.fadeAnimation = EasedAnimation(view: badge, duration: duration, curve: easeOutSine) { [weak self, weak badge] progress, finished in
            guard let self, let badge, badge.fadeGeneration == fadeID else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            badge.alphaValue = startAlpha * (1 - progress)
            badge.setFadeScale(startScale + (Self.closeHiddenScale - startScale) * progress)
            CATransaction.commit()
            if finished {
                badge.cancelAnimations()
                badge.isHidden = true
                badge.removeFromSuperview()
                self.fadingCloseBadges.removeAll { $0 === badge }
            }
        }
    }

    private func presentCloseBadge(for index: Int, spaceID: UInt64, isOverClose: Bool) {
        guard closingEnabled else {
            hideCloseBadge(animated: false)
            return
        }
        let targetFrame = closeBadgeFrame(for: index)
        let closeTitle: String
        if buttons[index].representsFullscreenSpace {
            if let appName = latestSnapshot?.fullscreenApplicationNames[spaceID], !appName.isEmpty {
                closeTitle = "Close \(appName)"
            } else {
                closeTitle = "Close Fullscreen Desktop"
            }
        } else {
            let desktopNumber = latestSnapshot?.desktopIDs.firstIndex(of: spaceID).map { $0 + 1 }
                ?? index + 1
            closeTitle = "Close Desktop \(desktopNumber)"
        }

        // Steady hover on the same desktop: follow focus offset and update clear-to-red tint.
        if !closeBadge.isHidden && closeBadge.targetSpaceID == spaceID {
            if closeBadge.frame != targetFrame {
                closeBadge.frame = targetFrame
            }
            closeBadge.button.isEnabled = closingEnabled
            closeBadge.button.toolTip = closeTitle
            closeBadge.button.setAccessibilityLabel(closeTitle)
            bringCloseBadgeToFront()
            closeBadge.setInteractionState(hovered: isOverClose, pressed: closeBadge.isPressed, animated: true)
            return
        }

        // Fade the previous desktop's badge out in place so it never glides to another box.
        if !closeBadge.isHidden && closeBadge.targetSpaceID != spaceID {
            hideCloseBadge(animated: true)
        }

        let resumingSameDesktop: Bool
        if let reuseIndex = fadingCloseBadges.firstIndex(where: { $0.targetSpaceID == spaceID && !$0.isHidden }) {
            let reused = fadingCloseBadges.remove(at: reuseIndex)
            reused.fadeGeneration &+= 1
            reused.isInteractive = true
            reused.button.isEnabled = closingEnabled
            reused.identifier = NSUserInterfaceItemIdentifier("desktopCloseContainer")
            reused.button.identifier = NSUserInterfaceItemIdentifier("desktopClose")
            closeBadge.removeFromSuperview()
            closeBadge = reused
            resumingSameDesktop = true
        } else {
            resumingSameDesktop = false
        }

        closeBadge.targetSpaceID = spaceID
        closeBadge.frame = targetFrame
        closeBadge.button.isEnabled = closingEnabled
        closeBadge.button.toolTip = closeTitle
        closeBadge.button.setAccessibilityLabel(closeTitle)
        bringCloseBadgeToFront()

        if window == nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            closeBadge.cancelAnimations()
            closeBadge.setFadeScale(1)
            closeBadge.alphaValue = 1
            closeBadge.isHidden = false
            closeBadge.setInteractionState(hovered: isOverClose, pressed: false, animated: false)
        } else {
            closeBadge.fadeGeneration &+= 1
            closeBadge.fadeAnimation?.invalidate()
            closeBadge.fadeAnimation = nil
            if !resumingSameDesktop {
                closeBadge.alphaValue = 0
                closeBadge.setFadeScale(Self.closeHiddenScale)
                closeBadge.setInteractionState(hovered: isOverClose, pressed: false, animated: false)
                closeBadge.isHidden = false
            } else {
                closeBadge.setInteractionState(hovered: isOverClose, pressed: false, animated: true)
            }
            let startAlpha = resumingSameDesktop ? closeBadge.alphaValue : 0
            let startScale = resumingSameDesktop ? closeBadge.currentFadeScale : Self.closeHiddenScale
            let fadeID = closeBadge.fadeGeneration
            let duration = max(0.06, Self.closeFadeInDuration * Double(max(0, 1 - startAlpha)))
            closeBadge.fadeAnimation = EasedAnimation(view: closeBadge, duration: duration, curve: easeOutSine) { [weak badge = closeBadge] progress, finished in
                guard let badge, badge.fadeGeneration == fadeID else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                badge.alphaValue = startAlpha + (1 - startAlpha) * progress
                badge.setFadeScale(startScale + (1 - startScale) * progress)
                CATransaction.commit()
                if finished { badge.fadeAnimation = nil }
            }
        }
    }

    func clearHoverForKeyboardNavigation() {
        hoveredID = nil
        hoveredIndex = nil
        hideCloseBadge(animated: true)
        buttons.forEach { $0.isTileHovered = false }
        reportedHoverTarget = nil
        addButton.setHovered(false, animated: true)
    }

    private func clearHover() {
        hoveredID = nil
        hoveredIndex = nil
        hideCloseBadge(animated: true)
        buttons.forEach { $0.isTileHovered = false }
        addButton.setHovered(false, animated: true)
        reportedHoverTarget = nil
        (superview as? DesktopDisplaySectionsView)?.clearSectionHoverIfPointerOutside()
    }

    private func shouldAllowPointerHover(atScreenPoint screenPoint: NSPoint = NSEvent.mouseLocation,
                                         fromUserPointerEvent: Bool) -> Bool {
        guard let sections = superview as? DesktopDisplaySectionsView else { return true }
        return sections.allowPointerHover(atScreenPoint: screenPoint, fromUserPointerEvent: fromUserPointerEvent)
    }

    func handlePointerHover(at point: NSPoint,
                            screenPoint: NSPoint = NSEvent.mouseLocation,
                            fromUserPointerEvent: Bool) {
        guard shouldAllowPointerHover(atScreenPoint: screenPoint, fromUserPointerEvent: fromUserPointerEvent) else {
            return
        }
        showCloseControl(at: point)
        updateAddButtonHover(at: point)
    }

    private func updateHover(fromUserPointerEvent: Bool) {
        guard let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        handlePointerHover(at: point, fromUserPointerEvent: fromUserPointerEvent)
    }

    private func updateAddButtonHover(at point: NSPoint) {
        guard !isAnimatingChange, dragSourceID == nil else {
            if addButton.isAddButtonHovered { addButton.setHovered(false, animated: false) }
            return
        }
        guard !addButton.isHidden, addButton.isEnabled else {
            if addButton.isAddButtonHovered { addButton.setHovered(false, animated: false) }
            return
        }
        let hitRect = addButton.isAddButtonHovered
            ? addButton.frame.insetBy(dx: -2, dy: -2)
            : addButton.frame
        let isOver = hitRect.contains(point)
        if addButton.isAddButtonHovered != isOver {
            addButton.setHovered(isOver, animated: true)
        }
    }

    func closeHitbox(for index: Int) -> NSRect {
        guard buttons.indices.contains(index) else { return .zero }
        let closeFrame = closeBadgeFrame(for: index)
        let leftLimit: CGFloat = (index % columns == 0) ? 0 : buttons[index - 1].frame.maxX
        let topLimit: CGFloat = (index < columns) ? 0 : buttons[index - columns].frame.maxY
        let margin: CGFloat = 2
        let minX = max(leftLimit, closeFrame.minX - margin)
        let minY = max(topLimit, closeFrame.minY - margin)
        let maxX = closeFrame.maxX + margin
        let maxY = closeFrame.maxY + margin
        return NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        // The press already belongs to this row until its release. Neither
        // the close badge nor the add button may take over midway through it.
        if pressedDesktopID != nil || dragSourceID != nil { return self }
        if closingEnabled && !isAnimatingChange {
            if !closeBadge.isHidden, let hoveredIndex, isPointInActiveCloseButton(local, index: hoveredIndex) {
                return closeButton
            }
            if shouldAllowPointerHover(fromUserPointerEvent: false),
               buttons.indices.contains(where: {
                   isTileClosable(at: $0) && closeHitbox(for: $0).contains(local)
               }) {
                showCloseControl(at: local)
                return closeButton
            }
        }
        if !addButton.isHidden, addButton.isEnabled, addButton.frame.contains(local) {
            return addButton
        }
        // Keep the entire desktop row as one responder. If each NSButton owns
        // its own hit region, NSMenu can hand an in-progress gesture to the
        // neighboring tile and the original tile never receives mouseUp.
        return self
    }

    // Shared by live tracking and layout tests. The badge appears when hovering
    // the tile or when the pointer is near its close hitbox in the corner.
    func showCloseControl(at point: NSPoint) {
        updateAddButtonHover(at: point)
        guard dragSourceID == nil else { return }
        guard !isAnimatingChange else { return }
        guard hoverEnabled else {
            hoveredID = nil
            hoveredIndex = nil
            hideCloseBadge(animated: false)
            return
        }
        if !closeBadge.isHidden, let hoveredIndex, isPointInActiveCloseButton(point, index: hoveredIndex) {
            closeBadge.setInteractionState(hovered: true, pressed: closeBadge.isPressed, animated: true)
            return
        }
        let targetIndex = buttons.indices.first(where: { closeHitbox(for: $0).contains(point) })
            ?? buttons.firstIndex(where: { $0.frame.contains(point) })
        guard let index = targetIndex else {
            hoveredID = nil
            hoveredIndex = nil
            hideCloseBadge(animated: true)
            buttons.forEach { $0.isTileHovered = false }
            if addButton.isAddButtonHovered, let displayID = latestSnapshot?.displayID {
                reportHoverTarget(.add(displayID))
            } else {
                reportedHoverTarget = nil
            }
            return
        }
        hoveredIndex = index
        hoveredID = desktopIDs[index]
        for (offset, button) in buttons.enumerated() { button.isTileHovered = offset == index }
        reportHoverTarget(.desktop(desktopIDs[index]))
        guard isTileClosable(at: index) else {
            hoveredID = nil
            hoveredIndex = nil
            hideCloseBadge(animated: true)
            return
        }
        let isOverClose = closeHitbox(for: index).contains(point)
            || (!closeBadge.isHidden && closeBadge.targetSpaceID == desktopIDs[index] && closeBadge.frame.contains(point))
        presentCloseBadge(for: index, spaceID: desktopIDs[index], isOverClose: isOverClose)
    }

    @objc private func closeDesktop() {
        guard !isAnimatingChange, closingEnabled, let hoveredID,
              let index = desktopIDs.firstIndex(of: hoveredID),
              buttons.indices.contains(index) else { return }
        guard isTileClosable(at: index) else { return }
        let idToClose = hoveredID
        self.hoveredID = nil
        self.hoveredIndex = nil
        hideCloseBadge(animated: true)
        onClose?(idToClose)
    }

    @objc private func selectDesktop(_ sender: NSButton) {
        guard hoverEnabled, !isAnimatingChange, desktopIDs.indices.contains(sender.tag) else { return }
        sender.state = .off // Selection follows the live Space, not the click.
        onSelect?(desktopIDs[sender.tag])
    }

    @objc private func addDesktop() {
        guard hoverEnabled, !isAnimatingChange, addButton.isEnabled else { return }
        onAdd?()
    }
}
