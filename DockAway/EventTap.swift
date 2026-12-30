import AppKit

/// One session-level CGEvent tap whose source runs on the main run loop.
///
/// Re-enabling taps share two session multiplexers (one `.defaultTap` and one
/// `.listenOnly`) so DockAway keeps at most two background HID taps instead of
/// one per feature. Fail-closed taps (`reenablesWhenDisabled: false`) keep
/// their own dedicated `CFMachPort`.
///
/// The handler returns `true` to consume an event (`.defaultTap` only). It also
/// receives `.tapDisabledByTimeout` / `.tapDisabledByUserInput`, so an owner
/// can reset per-gesture state; by default the tap is re-enabled before that
/// call.
@MainActor
final class EventTap {
    typealias Handler = (CGEventType, CGEvent) -> Bool

    /// Marks a click DockAway held back and then sent on unchanged, so taps
    /// that skip synthetic clicks still treat it as the person's own.
    nonisolated static let replayedClickMarker: Int64 = 0x464F4345

    static var activeDefaultTapCount: Int {
        EventTapMultiplexer.activePool.hasLiveTap ? 1 : 0
    }

    static var activeListenOnlyTapCount: Int {
        EventTapMultiplexer.listenOnlyPool.hasLiveTap ? 1 : 0
    }

    static var activeRegisteredHandlerCount: Int {
        EventTapMultiplexer.activePool.handlerCount + EventTapMultiplexer.listenOnlyPool.handlerCount
    }

    private var pool: EventTapMultiplexer?
    private var registrationID: UInt64?

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    /// The dedicated tap's place in the event stream, valid only while `dispatch` is on the stack.
    private var activeProxy: CGEventTapProxy?
    private let modes: [CFRunLoopMode]
    private let reenablesWhenDisabled: Bool
    private let options: CGEventTapOptions
    private let handler: Handler

    /// Returns `nil` when macOS refuses the tap, usually because DockAway
    /// lacks Accessibility or Input Monitoring access.
    /// `rawEventTypes` adds event types with no `CGEventType` name, such as
    /// the trackpad's pressure reports.
    init?(
        events: [CGEventType],
        rawEventTypes: [UInt32] = [],
        includeEventTracking: Bool = false,
        reenablesWhenDisabled: Bool = true,
        options: CGEventTapOptions = .defaultTap,
        priority: Int = 0,
        handler: @escaping Handler
    ) {
        self.handler = handler
        self.reenablesWhenDisabled = reenablesWhenDisabled
        self.options = options
        var modes: [CFRunLoopMode] = [.commonModes]
        if includeEventTracking {
            // NSMenu and popover tracking loops do not always run common modes.
            modes.append(CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        }
        self.modes = modes

        let mask = (events.map(\.rawValue) + rawEventTypes).reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1) }
        if reenablesWhenDisabled, options == .defaultTap || options == .listenOnly {
            let targetPool = options == .listenOnly
                ? EventTapMultiplexer.listenOnlyPool
                : EventTapMultiplexer.activePool
            guard let id = targetPool.register(
                mask: mask,
                includeEventTracking: includeEventTracking,
                priority: priority,
                handler: handler
            ) else { return nil }
            self.pool = targetPool
            self.registrationID = id
            return
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: mask,
            callback: { proxy, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                // The source is only ever added to the main run loop. Handlers
                // may release their tap, so keep it alive through the dispatch.
                return MainActor.assumeIsolated {
                    let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
                    return withExtendedLifetime(tap) { tap.dispatch(type, event, from: proxy) }
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }

        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        for mode in modes {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, mode)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    isolated deinit {
        invalidate()
    }

    func invalidate() {
        if let pool, let registrationID {
            pool.unregister(registrationID)
        }
        pool = nil
        registrationID = nil

        if let source {
            for mode in modes {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, mode)
            }
        }
        source = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        activeProxy = nil
    }

    /// Sends an event on from this tap's place in the event stream when called
    /// synchronously inside an event callback. Asynchronous posts fall back to
    /// the session tap because `CGEventTapProxy` is only valid for the
    /// duration of that single callback invocation.
    func post(_ event: CGEvent) {
        if let pool, let registrationID {
            pool.post(event, from: registrationID)
            return
        }
        if let activeProxy {
            event.tapPostEvent(activeProxy)
        } else {
            event.post(tap: .cgSessionEventTap)
        }
    }

    private func dispatch(_ type: CGEventType, _ event: CGEvent, from proxy: CGEventTapProxy) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if reenablesWhenDisabled, let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return handler(type, event) ? nil : Unmanaged.passUnretained(event)
        }
        activeProxy = proxy
        defer { activeProxy = nil }
        let consumed = handler(type, event)
        if options == .listenOnly {
            return Unmanaged.passUnretained(event)
        }
        return consumed ? nil : Unmanaged.passUnretained(event)
    }
}

/// Shared session-level event-tap dispatcher used by `EventTap` and unit tests.
@MainActor
final class EventTapMultiplexer {
    static let activePool = EventTapMultiplexer(options: .defaultTap)
    static let listenOnlyPool = EventTapMultiplexer(options: .listenOnly)

    struct Registration {
        let id: UInt64
        let mask: CGEventMask
        let includeEventTracking: Bool
        let priority: Int
        let handler: EventTap.Handler
    }

    private let options: CGEventTapOptions
    private let createsSystemTap: Bool
    private var nextID: UInt64 = 1
    private var registrations: [Registration] = []
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var activeModes: [CFRunLoopMode] = []
    private var activeMask: CGEventMask = 0
    private var activeIncludeEventTracking = false
    private var activeProxy: CGEventTapProxy?
    private var isForwardingReplay = false

    var hasLiveTap: Bool { tap != nil }
    var handlerCount: Int { registrations.count }
    var unionMask: CGEventMask { registrations.reduce(CGEventMask(0)) { $0 | $1.mask } }
    var includesEventTracking: Bool { registrations.contains(where: \.includeEventTracking) }

    init(options: CGEventTapOptions, createsSystemTap: Bool = true) {
        self.options = options
        self.createsSystemTap = createsSystemTap
    }

    isolated deinit {
        destroyTap()
    }

    @discardableResult
    func register(
        mask: CGEventMask,
        includeEventTracking: Bool,
        priority: Int = 0,
        handler: @escaping EventTap.Handler
    ) -> UInt64? {
        let id = nextID
        nextID += 1
        let registration = Registration(
            id: id,
            mask: mask,
            includeEventTracking: includeEventTracking,
            priority: priority,
            handler: handler
        )
        // Store in dispatch order: higher priority first, and LIFO within the
        // same priority (matching `.headInsertEventTap` precedence).
        if let insertIndex = registrations.firstIndex(where: { $0.priority <= priority }) {
            registrations.insert(registration, at: insertIndex)
        } else {
            registrations.append(registration)
        }
        if createsSystemTap, !reconcileTap() {
            registrations.removeAll { $0.id == id }
            return nil
        }
        return id
    }

    func unregister(_ id: UInt64) {
        guard registrations.contains(where: { $0.id == id }) else { return }
        registrations.removeAll { $0.id == id }
        if createsSystemTap {
            _ = reconcileTap()
        }
    }

    func post(_ event: CGEvent, from sourceID: UInt64) {
        if options == .defaultTap, let activeProxy, !isForwardingReplay {
            isForwardingReplay = true
            defer { isForwardingReplay = false }
            if forwardToSiblings(event, excluding: sourceID) {
                return
            }
            event.tapPostEvent(activeProxy)
        } else {
            event.post(tap: .cgSessionEventTap)
        }
    }

    /// Deterministic test hook for verifying LIFO order, consumption,
    /// `.listenOnly` pass-through, and timeout broadcasts without HID events.
    @discardableResult
    func dispatchForTesting(_ type: CGEventType, _ event: CGEvent) -> Bool {
        dispatch(type, event, from: nil) == nil
    }

    /// Deterministic test hook for verifying synchronous replay forwarding
    /// to sibling handlers without re-entering the posting handler.
    @discardableResult
    func forwardReplayForTesting(_ event: CGEvent, from sourceID: UInt64) -> Bool {
        guard options == .defaultTap, !isForwardingReplay else { return false }
        isForwardingReplay = true
        defer { isForwardingReplay = false }
        return forwardToSiblings(event, excluding: sourceID)
    }

    private func forwardToSiblings(_ event: CGEvent, excluding sourceID: UInt64) -> Bool {
        let raw = event.type.rawValue
        guard raw < 64 else { return false }
        let bit = CGEventMask(1) << raw
        let sourcePriority = registrations.first(where: { $0.id == sourceID })?.priority
        let snapshot = registrations
        for entry in snapshot {
            guard entry.id != sourceID,
                  (entry.mask & bit) != 0,
                  registrations.contains(where: { $0.id == entry.id }) else { continue }
            // Never forward a lower-priority replay back upstream to higher-priority
            // handlers that already saw (and passed) the original event.
            if let sourcePriority, entry.priority > sourcePriority {
                continue
            }
            if entry.handler(event.type, event) {
                return true
            }
        }
        return false
    }

    private func reconcileTap() -> Bool {
        guard !registrations.isEmpty else {
            destroyTap()
            return true
        }
        let newMask = unionMask
        let newTracking = includesEventTracking
        if tap != nil && activeMask == newMask && activeIncludeEventTracking == newTracking {
            return true
        }

        var modes: [CFRunLoopMode] = [.commonModes]
        if newTracking {
            modes.append(CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        }
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: options,
            eventsOfInterest: newMask,
            callback: { proxy, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                return MainActor.assumeIsolated {
                    let pool = Unmanaged<EventTapMultiplexer>.fromOpaque(context).takeUnretainedValue()
                    return withExtendedLifetime(pool) { pool.dispatch(type, event, from: proxy) }
                }
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            return false
        }

        destroyTap()
        tap = newTap
        let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0)
        source = newSource
        activeModes = modes
        activeMask = newMask
        activeIncludeEventTracking = newTracking
        for mode in modes {
            CFRunLoopAddSource(CFRunLoopGetMain(), newSource, mode)
        }
        CGEvent.tapEnable(tap: newTap, enable: true)
        return true
    }

    private func destroyTap() {
        if let source {
            for mode in activeModes {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, mode)
            }
        }
        source = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        tap = nil
        activeModes.removeAll()
        activeMask = 0
        activeIncludeEventTracking = false
        activeProxy = nil
    }

    private func dispatch(_ type: CGEventType, _ event: CGEvent, from proxy: CGEventTapProxy?) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            let snapshot = registrations
            for entry in snapshot {
                guard registrations.contains(where: { $0.id == entry.id }) else { continue }
                _ = entry.handler(type, event)
            }
            return Unmanaged.passUnretained(event)
        }

        let raw = type.rawValue
        guard raw < 64 else { return Unmanaged.passUnretained(event) }
        let bit = CGEventMask(1) << raw
        activeProxy = proxy
        defer { activeProxy = nil }

        let isReplayedClick = options == .defaultTap
            && event.getIntegerValueField(.eventSourceUserData) == EventTap.replayedClickMarker

        // Stored in priority-then-LIFO order so targeted UI handlers and
        // transient recorders run deterministically ahead of lower-priority taps.
        let snapshot = registrations
        for entry in snapshot {
            guard (entry.mask & bit) != 0,
                  registrations.contains(where: { $0.id == entry.id }) else { continue }
            // Active handlers at priority >= 0 already inspected the original click
            // before any lower-priority hold/replay tap, so do not feed replayed
            // clicks back into them (preventing duplicate AX IPC, Option-click
            // green-button flag re-entry, and delayed-release Dock click races).
            if isReplayedClick && entry.priority >= 0 {
                continue
            }
            let consumed = entry.handler(type, event)
            if options == .defaultTap && consumed {
                return nil
            }
        }
        return Unmanaged.passUnretained(event)
    }
}
