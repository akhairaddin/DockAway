import Cocoa

struct RightOptionArrowSpaceSwitchDecision: Equatable {
    static let leftArrowKeyCode: Int64 = 123
    static let rightArrowKeyCode: Int64 = 124
    static let slashKeyCode: Int64 = 44
    static let leftOptionDeviceMask: UInt64 = 0x0000_0020
    static let rightOptionDeviceMask: UInt64 = 0x0000_0040
    private static let forbiddenModifiers: CGEventFlags = [
        .maskCommand,
        .maskControl,
        .maskShift
    ]

    enum Direction: Equatable {
        case left
        case right

        var moveRight: Bool { self == .right }
    }

    enum Action: Equatable {
        case switchSpace(Direction)
        case deleteDesktop
    }

    static func matchAction(
        keyCode: Int64,
        flags: CGEventFlags,
        allowsSwitch: Bool = true,
        allowsDelete: Bool = false,
        eventUserData: Int64 = 0,
        ignoredEventTag: Int64 = 0,
        suppressed: Bool = false
    ) -> Action? {
        guard !suppressed else { return nil }
        guard ignoredEventTag == 0 || eventUserData != ignoredEventTag else { return nil }
        guard flags.contains(.maskAlternate) else { return nil }
        guard (flags.rawValue & rightOptionDeviceMask) != 0,
              (flags.rawValue & leftOptionDeviceMask) == 0 else { return nil }
        guard flags.intersection(forbiddenModifiers).isEmpty else { return nil }

        switch keyCode {
        case leftArrowKeyCode where allowsSwitch: return .switchSpace(.left)
        case rightArrowKeyCode where allowsSwitch: return .switchSpace(.right)
        case slashKeyCode where allowsDelete: return .deleteDesktop
        default: return nil
        }
    }

    static func match(
        keyCode: Int64,
        flags: CGEventFlags,
        eventUserData: Int64 = 0,
        ignoredEventTag: Int64 = 0,
        suppressed: Bool = false
    ) -> Direction? {
        guard case .switchSpace(let direction)? = matchAction(
            keyCode: keyCode,
            flags: flags,
            allowsSwitch: true,
            allowsDelete: false,
            eventUserData: eventUserData,
            ignoredEventTag: ignoredEventTag,
            suppressed: suppressed
        ) else {
            return nil
        }
        return direction
    }
}

@MainActor
final class RightOptionArrowSpaceSwitchController {
    private var tap: EventTap?
    private var enabled = false
    private var consumedKeyCodes: Set<Int64> = []

    var allowsSwitch = true
    var allowsDelete = false
    var isSuppressed: (() -> Bool)?
    var onSwitch: ((RightOptionArrowSpaceSwitchDecision.Direction) -> Void)?
    var onDeleteDesktop: (() -> Void)?
    // Matches DesktopSwitcher.eventTag without pulling DesktopSwitcher into unit tests.
    var ignoredEventTag: Int64 = 0x4441575350414345

    var isRunning: Bool { tap != nil }

    func configure(allowsSwitch: Bool, allowsDelete: Bool) {
        self.allowsSwitch = allowsSwitch
        self.allowsDelete = allowsDelete
        setEnabled(allowsSwitch || allowsDelete)
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func start() {
        guard enabled, tap == nil else { return }
        tap = EventTap(events: [.keyDown, .keyUp]) { [weak self] type, event in
            self?.handle(type, event) ?? false
        }
    }

    func stop() {
        tap?.invalidate()
        tap = nil
        consumedKeyCodes.removeAll()
    }

    func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            consumedKeyCodes.removeAll()
            return false
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .keyUp {
            return consumedKeyCodes.remove(keyCode) != nil
        }

        guard type == .keyDown else { return false }
        guard let action = RightOptionArrowSpaceSwitchDecision.matchAction(
            keyCode: keyCode,
            flags: event.flags,
            allowsSwitch: allowsSwitch,
            allowsDelete: allowsDelete,
            eventUserData: event.getIntegerValueField(.eventSourceUserData),
            ignoredEventTag: ignoredEventTag,
            suppressed: isSuppressed?() ?? false
        ) else {
            return false
        }

        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        consumedKeyCodes.insert(keyCode)
        if !isRepeat {
            DispatchQueue.main.async { [weak self] in
                switch action {
                case .switchSpace(let direction):
                    self?.onSwitch?(direction)
                case .deleteDesktop:
                    self?.onDeleteDesktop?()
                }
            }
        }
        return true
    }
}
