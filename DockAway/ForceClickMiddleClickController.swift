import AppKit

/// Decides what happens to a click that might become a force click.
///
/// A force click begins as an ordinary click, so a trackpad click's press is
/// held back for a moment. Pressing on to a force click in that moment makes
/// it a middle click instead, and the app never sees the ordinary click. Small
/// fingertip roll under pressure stays absorbed inside a drag-slop deadzone;
/// letting go, moving past the deadzone, or resting without pressing harder
/// sends the held press through as it was.
struct ForceClickMiddleClickTracker {
    enum Phase: Equatable {
        case idle
        /// The press is held back, waiting to see if it becomes a force click.
        case holding
        /// It became a middle click; the rest of this press is swallowed.
        case middle
        /// It went through as an ordinary click.
        case passing
    }

    enum Action: Equatable {
        /// Let the event through.
        case pass
        /// Hold or drop the event.
        case swallow
        /// Discard a stale held press without posting an orphaned mouse-down.
        case discardHeld
        /// Send the held press, then let things carry on.
        case replayHeld
        /// Send the held press, then this event after it, keeping their order.
        case replayHeldThenCurrent
        /// Drop this event and send a middle click instead.
        case middleClick
    }

    enum ReleaseReason: Equatable {
        case noTrackpadReport
        case settled
        case forceWindow
    }

    /// How far the pointer may wobble while pressing down before the press is
    /// treated as an intentional drag rather than fingertip squish into Stage 2.
    static let dragSlop: CGFloat = 6
    /// Long enough for the trackpad to report a press's pressure when neither
    /// `MultitouchSupport` nor `associatedEventsMask` identified the device.
    static let trackpadReportWait: TimeInterval = 0.06
    /// After this, a press that hasn't started pressing harder goes through.
    static let settleCheck: TimeInterval = 0.28
    /// Mid-window check so a press that ramped up and then backed off to a
    /// light hold releases promptly instead of waiting out the full window.
    static let midForceCheck: TimeInterval = 0.55
    static let settledPressure: Float = 0.15
    static let engagedPressure: Float = 0.25
    static let retainedPressure: Float = 0.10
    static let engagedStageTransition: Float = 0.08
    /// The longest a press waits while actively pressing harder to become a
    /// force click.
    static let forceWindow: TimeInterval = 0.90
    /// How long after the force window a lifted button's release may still
    /// be on its way before the held press is given up on.
    static let releaseGrace: TimeInterval = 0.10
    /// How long after a force click (or its release) a trailing macOS
    /// Quick Look / Look Up event is still swallowed so Dictionary never
    /// flashes open. Genuine 3-finger taps (`fingersOnTrackpad == 3`) are
    /// never suppressed by this window.
    static let trailingQuickLookGrace: TimeInterval = 0.30

    private(set) var phase: Phase = .idle
    private(set) var heldAt: TimeInterval = 0
    private(set) var heldOrigin: CGPoint = .zero
    private(set) var fromTrackpad = false
    private(set) var didDrag = false
    private(set) var latestPressure: Float = 0
    private(set) var maxPressure: Float = 0
    private(set) var latestStageTransition: Float = 0
    private(set) var lastReleaseReason: ReleaseReason?
    private var swallowedForceDuringPass = false
    private var suppressTrailingQuickLookUntil: TimeInterval = -.infinity

    /// Whether raw pressure reports (type 34) need inspection right now.
    var shouldInspectPressureEvents: Bool {
        phase != .idle
    }

    /// Whether wrapped gesture events (type 29) need `NSEvent` inspection.
    /// Staying `false` while idle keeps scrolling and swiping zero-cost.
    func shouldInspectGestureEvents(now: TimeInterval) -> Bool {
        switch phase {
        case .holding, .middle:
            return true
        case .passing:
            return fromTrackpad || !didDrag
        case .idle:
            return now <= suppressTrailingQuickLookUntil
        }
    }

    /// True while pressure or positive `stageTransition` indicates the user is
    /// pushing past Stage 1 toward a Stage 2 force click rather than resting on
    /// an ordinary long press.
    var isPressingHarder: Bool {
        latestPressure >= Self.settledPressure
            || latestStageTransition >= Self.engagedStageTransition
            || (maxPressure >= Self.engagedPressure
                && latestPressure >= Self.retainedPressure
                && latestStageTransition >= 0)
    }

    /// A left press. `fingersOnTrackpad` is nil when that isn't known.
    /// `supportsPressure` comes from `NSEvent.associatedEventsMask.contains(.pressure)`.
    mutating func mouseDown(
        fingersOnTrackpad: Int?,
        supportsPressure: Bool = false,
        at location: CGPoint = .zero,
        now: TimeInterval
    ) -> Action {
        lastReleaseReason = nil
        swallowedForceDuringPass = false
        didDrag = false
        latestPressure = 0
        maxPressure = 0
        latestStageTransition = 0
        heldOrigin = location
        heldAt = now

        // Three or more contacts (e.g. macOS Three-Finger Drag) never perform
        // a 1-finger Force Click, so let them pass with zero delay or slop.
        if let fingers = fingersOnTrackpad, fingers >= 3 {
            phase = .passing
            fromTrackpad = false
            return .pass
        }
        if !supportsPressure && fingersOnTrackpad == 0 {
            phase = .passing
            fromTrackpad = false
            return .pass
        }
        phase = .holding
        fromTrackpad = supportsPressure || (fingersOnTrackpad ?? 0) > 0
        return .swallow
    }

    /// A pressure report, stage 2 being a force click.
    mutating func pressure(
        stage: Int,
        pressure: Float,
        stageTransition: Float = 0,
        now: TimeInterval = 0
    ) -> Action {
        switch phase {
        case .holding:
            fromTrackpad = true
            latestPressure = pressure
            if pressure > maxPressure { maxPressure = pressure }
            latestStageTransition = stageTransition
            if stage >= 2 { return triggerMiddleClick(now: now) }
            return .swallow
        case .middle:
            if stage >= 2 { extendTrailingQuickLookSuppression(now: now) }
            return .swallow
        case .passing:
            if !didDrag {
                // Receiving a pressure event on a stationary press proves it
                // came from a Force Touch trackpad. Swallow stationary pressure
                // so a timed-out hold cannot trigger AppKit's Force Click Look Up.
                fromTrackpad = true
                if stage >= 2 {
                    swallowedForceDuringPass = true
                    extendTrailingQuickLookSuppression(now: now)
                }
                return .swallow
            }
            if fromTrackpad && stage >= 2 {
                // Keep passing stage-2 pressure during real drags (spring-loading /
                // drawing), while arming trailing Quick Look suppression so a >6 pt
                // wobbled force click cannot flash Dictionary right after release.
                swallowedForceDuringPass = true
                extendTrailingQuickLookSuppression(now: now)
            }
            return .pass
        case .idle:
            return .pass
        }
    }

    /// Defensive handling when a raw pressure (34) event could not be bridged
    /// to `NSEvent`.
    mutating func unparsedPressure() -> Action {
        switch phase {
        case .holding:
            fromTrackpad = true
            return .swallow
        case .middle:
            return .swallow
        case .passing where fromTrackpad && !didDrag:
            return .swallow
        case .passing, .idle:
            return .pass
        }
    }

    /// A Quick Look / Look Up gesture event (raw type 33 or wrapped in 29).
    /// Genuine 3-finger tap Look Up (`phase == .idle` outside trailing grace,
    /// or 3 fingers on the trackpad with no click held) passes untouched.
    mutating func quickLook(
        now: TimeInterval = 0,
        fingersOnTrackpad: Int? = nil
    ) -> Action {
        switch phase {
        case .holding:
            return triggerMiddleClick(now: now)
        case .middle:
            extendTrailingQuickLookSuppression(now: now)
            return .swallow
        case .passing:
            // A 3-finger tap Look Up never occurs with a trackpad click held.
            // Swallow Look Up for any trackpad press (or stationary press when
            // fingers != 3) so slow or wobbled force clicks never leak Look Up.
            if (fromTrackpad || !didDrag) && fingersOnTrackpad != 3 {
                swallowedForceDuringPass = true
                extendTrailingQuickLookSuppression(now: now)
                return .swallow
            }
            return .pass
        case .idle:
            if now <= suppressTrailingQuickLookUntil && fingersOnTrackpad != 3 {
                return .swallow
            }
            return .pass
        }
    }

    /// A force click Look Up gesture; delegates to `quickLook`.
    mutating func forceClick(
        now: TimeInterval = 0,
        fingersOnTrackpad: Int? = nil
    ) -> Action {
        quickLook(now: now, fingersOnTrackpad: fingersOnTrackpad)
    }

    mutating func drag(to location: CGPoint = CGPoint(x: dragSlop + 1, y: 0)) -> Action {
        let distance = hypot(location.x - heldOrigin.x, location.y - heldOrigin.y)
        switch phase {
        case .holding:
            guard distance > Self.dragSlop else { return .swallow }
            didDrag = true
            phase = .passing
            return .replayHeldThenCurrent
        case .middle:
            return .swallow
        case .passing:
            if distance > Self.dragSlop {
                didDrag = true
            }
            return .pass
        case .idle:
            return .pass
        }
    }

    mutating func mouseUp(now: TimeInterval = 0) -> Action {
        let previous = phase
        let hadSwallowedForce = swallowedForceDuringPass
        phase = .idle
        fromTrackpad = false
        didDrag = false
        swallowedForceDuringPass = false
        switch previous {
        case .holding:
            return .replayHeldThenCurrent
        case .middle:
            extendTrailingQuickLookSuppression(now: now)
            return .swallow
        case .passing:
            if hadSwallowedForce {
                extendTrailingQuickLookSuppression(now: now)
            }
            return .pass
        case .idle:
            return .pass
        }
    }

    /// A timed check while holding. Nil when nothing changes.
    mutating func tick(now: TimeInterval, isButtonStillDown: Bool = true) -> Action? {
        guard phase == .holding else { return nil }
        let held = now - heldAt
        if !isButtonStillDown {
            // The button reads up a moment before its release reaches the
            // tap, so wait for the release to replay the click. Only a
            // release that never arrives leaves the held press to discard.
            guard held >= Self.forceWindow + Self.releaseGrace else { return nil }
            phase = .idle
            fromTrackpad = false
            didDrag = false
            return .discardHeld
        }
        let reason: ReleaseReason?
        if !fromTrackpad && held >= Self.trackpadReportWait {
            reason = .noTrackpadReport
        } else if held >= Self.forceWindow {
            reason = .forceWindow
        } else if held >= Self.settleCheck && !isPressingHarder {
            reason = .settled
        } else {
            reason = nil
        }
        guard let reason else { return nil }
        lastReleaseReason = reason
        phase = .passing
        return .replayHeld
    }

    /// Lets a held press go only while the physical button is still down.
    /// Otherwise discards it so an orphaned press can never stick down.
    mutating func reset(isButtonStillDown: Bool = true, now: TimeInterval = 0) -> Action? {
        let previous = phase
        switch previous {
        case .holding where isButtonStillDown:
            phase = .passing
            return .replayHeld
        case .middle:
            extendTrailingQuickLookSuppression(now: now)
            phase = .idle
            fromTrackpad = false
            didDrag = false
            swallowedForceDuringPass = false
            return nil
        default:
            if previous == .passing && swallowedForceDuringPass {
                extendTrailingQuickLookSuppression(now: now)
            }
            phase = .idle
            fromTrackpad = false
            didDrag = false
            swallowedForceDuringPass = false
            return nil
        }
    }

    mutating func discard() {
        phase = .idle
        fromTrackpad = false
        didDrag = false
        swallowedForceDuringPass = false
    }

    private mutating func triggerMiddleClick(now: TimeInterval) -> Action {
        phase = .middle
        extendTrailingQuickLookSuppression(now: now)
        return .middleClick
    }

    private mutating func extendTrailingQuickLookSuppression(now: TimeInterval) {
        let deadline = now + Self.trailingQuickLookGrace
        if deadline > suppressTrailingQuickLookUntil {
            suppressTrailingQuickLookUntil = deadline
        }
    }
}

/// Extras: a force click on the trackpad, pressing on past an ordinary click,
/// makes a middle click.
@MainActor
final class ForceClickMiddleClickController {
    static let preferenceKey = "forceClickMiddleClick"
    /// macOS's pressure reports and its Look Up gesture on a force click.
    /// The trackpad's pressure arrives wrapped in a general gesture event.
    private static let gestureEventType: UInt32 = 29
    private static let pressureEventType: UInt32 = 34
    private static let quickLookEventType: UInt32 = 33

    /// How long after a replayed press its release follows.
    private static let releaseGap: TimeInterval = 0.015

    private var eventTap: EventTap?
    private var tracker = ForceClickMiddleClickTracker()
    private var heldPress: CGEvent?
    private var checks: [DispatchWorkItem] = []
    private var pendingRelease: (workItem: DispatchWorkItem, event: CGEvent)?
    /// How many fingers are on the trackpad, or nil when that isn't known.
    var fingersOnTrackpad: () -> Int? = { nil }
    var isSuppressed: () -> Bool = { false }
    var isLeftMouseButtonDown: () -> Bool = {
        CGEventSource.buttonState(.hidSystemState, button: .left)
    }

    isolated deinit {
        stop()
    }

    func setEnabled(_ enabled: Bool) {
        enabled ? start() : stop()
    }

    func stop() {
        flushPendingRelease()
        releaseHeldPress(stopping: true)
        eventTap?.invalidate()
        eventTap = nil
    }

    private func start() {
        guard eventTap == nil, AccessibilityTrust.isTrustedForAllApplications() else { return }
        // Lower priority ensures targeted chrome handlers (green window button,
        // Dock icon click, transient recorders) see left clicks first regardless
        // of launch, resume, or toggle order.
        eventTap = EventTap(events: [.leftMouseDown, .leftMouseUp, .leftMouseDragged],
                            rawEventTypes: [Self.gestureEventType, Self.pressureEventType,
                                            Self.quickLookEventType],
                            priority: -1) { [weak self] type, event in
            self?.handle(type: type, event: event) ?? false
        }
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            flushPendingRelease()
            releaseHeldPress(stopping: false)
            return false
        }

        guard event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else {
            return false
        }

        let now = ProcessInfo.processInfo.systemUptime
        let action: ForceClickMiddleClickTracker.Action
        switch type.rawValue {
        case Self.quickLookEventType:
            // Raw type 33 is unambiguously Quick Look / Look Up; handle it
            // directly even if `NSEvent(cgEvent:)` returns nil or macOS tags
            // `eventSourceUserData`.
            let phaseBefore = tracker.phase
            let fingers = fingersOnTrackpad()
            action = tracker.quickLook(now: now, fingersOnTrackpad: fingers)
            logQuickLook(action: action, rawType: type.rawValue, phaseBefore: phaseBefore, fingers: fingers)

        case Self.pressureEventType:
            guard tracker.shouldInspectPressureEvents else { return false }
            let phaseBefore = tracker.phase
            if let gesture = NSEvent(cgEvent: event), gesture.type == .pressure {
                action = tracker.pressure(
                    stage: gesture.stage,
                    pressure: gesture.pressure,
                    stageTransition: Float(gesture.stageTransition),
                    now: now
                )
                logPressureTransition(action: action, rawType: type.rawValue,
                                      stage: gesture.stage, phaseBefore: phaseBefore)
            } else {
                action = tracker.unparsedPressure()
            }

        case Self.gestureEventType:
            guard tracker.shouldInspectGestureEvents(now: now),
                  let gesture = NSEvent(cgEvent: event) else { return false }
            let phaseBefore = tracker.phase
            switch gesture.type {
            case .pressure:
                action = tracker.pressure(
                    stage: gesture.stage,
                    pressure: gesture.pressure,
                    stageTransition: Float(gesture.stageTransition),
                    now: now
                )
                logPressureTransition(action: action, rawType: type.rawValue,
                                      stage: gesture.stage, phaseBefore: phaseBefore)
            case .quickLook:
                let fingers = fingersOnTrackpad()
                action = tracker.quickLook(now: now, fingersOnTrackpad: fingers)
                logQuickLook(action: action, rawType: type.rawValue, phaseBefore: phaseBefore, fingers: fingers)
            default:
                return false
            }

        case CGEventType.leftMouseDown.rawValue:
            // Only the trackpad's/mouse's own clicks. Clicks DockAway or another
            // tool posts, including the presses replayed here, go straight through.
            guard event.getIntegerValueField(.eventSourceUserData) == 0 else { return false }
            // Deliver any delayed release from the previous click before a new press starts.
            flushPendingRelease()
            discardHeldPress()
            if isSuppressed() || Self.landsOnHostedUI(event) {
                tracker.discard()
                return false
            }
            let fingers = fingersOnTrackpad()
            let supportsPressure = Self.supportsPressure(event)
            action = tracker.mouseDown(
                fingersOnTrackpad: fingers,
                supportsPressure: supportsPressure,
                at: event.location,
                now: now
            )
            if action == .swallow {
                heldPress = event.copy()
                scheduleChecks()
            }

        case CGEventType.leftMouseDragged.rawValue:
            guard event.getIntegerValueField(.eventSourceUserData) == 0 else { return false }
            let wasHolding = tracker.phase == .holding
            action = tracker.drag(to: event.location)
            if wasHolding && action == .replayHeldThenCurrent {
                let distance = hypot(event.location.x - tracker.heldOrigin.x,
                                     event.location.y - tracker.heldOrigin.y)
                let heldMs = Int((now - tracker.heldAt) * 1000)
                dockAwayDebugLog(
                    "Force click: exited hold on drag distance=\(String(format: "%.1f", distance))pt heldMs=\(heldMs)"
                )
            }

        case CGEventType.leftMouseUp.rawValue:
            guard event.getIntegerValueField(.eventSourceUserData) == 0 else { return false }
            action = tracker.mouseUp(now: now)

        default:
            return false
        }
        return perform(action, current: event)
    }

    private static func supportsPressure(_ event: CGEvent) -> Bool {
        guard let mouseEvent = NSEvent(cgEvent: event),
              mouseEvent.type == .leftMouseDown else { return false }
        return mouseEvent.associatedEventsMask.contains(.pressure)
    }

    private func logQuickLook(
        action: ForceClickMiddleClickTracker.Action,
        rawType: UInt32,
        phaseBefore: ForceClickMiddleClickTracker.Phase,
        fingers: Int?
    ) {
        let fingerLabel = fingers.map(String.init) ?? "nil"
        switch action {
        case .middleClick:
            let heldMs = Int((ProcessInfo.processInfo.systemUptime - tracker.heldAt) * 1000)
            dockAwayDebugLog(
                "Force click: quickLook(\(rawType)) triggered middle click heldMs=\(heldMs) fingers=\(fingerLabel)"
            )
        case .swallow:
            dockAwayDebugLog(
                "Force click: swallowed quickLook(\(rawType)) phase=\(phaseBefore) didDrag=\(tracker.didDrag) fingers=\(fingerLabel)"
            )
        case .pass:
            dockAwayDebugLog(
                "Force click: passed quickLook(\(rawType)) phase=\(phaseBefore) fingers=\(fingerLabel)"
            )
        default:
            break
        }
    }

    private func logPressureTransition(
        action: ForceClickMiddleClickTracker.Action,
        rawType: UInt32,
        stage: Int,
        phaseBefore: ForceClickMiddleClickTracker.Phase
    ) {
        if action == .middleClick {
            let heldMs = Int((ProcessInfo.processInfo.systemUptime - tracker.heldAt) * 1000)
            dockAwayDebugLog(
                "Force click: pressure(\(rawType)) stage=\(stage) triggered middle click heldMs=\(heldMs) maxPressure=\(String(format: "%.2f", tracker.maxPressure))"
            )
        } else if phaseBefore == .passing && action == .swallow && stage >= 2 {
            dockAwayDebugLog(
                "Force click: swallowed late stage=\(stage) pressure(\(rawType)) during stationary hold"
            )
        }
    }

    /// Whether a press lands on DockAway itself, System Settings, or on a window an
    /// out-of-process helper draws for an app, such as a settings page's
    /// pop-up menu or sheet, or an Open or Save dialog. Holding a press there
    /// and sending it on afterward could leave the helper's menu or sheet
    /// stuck, so System Settings stopped responding; those presses go
    /// through untouched.
    private static func landsOnHostedUI(_ event: CGEvent) -> Bool {
        let windowID = CGWindowID(truncatingIfNeeded: event.getIntegerValueField(.mouseEventWindowUnderMousePointer))
        guard windowID != 0,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return false }
        if pid == getpid() { return true }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.bundleIdentifier == "com.apple.systempreferences"
            || app.bundleIdentifier == "com.apple.dock"
            || app.activationPolicy == .prohibited
    }

    private func perform(_ action: ForceClickMiddleClickTracker.Action, current: CGEvent) -> Bool {
        switch action {
        case .pass:
            return false
        case .swallow:
            return true
        case .discardHeld:
            discardHeldPress()
            return false
        case .replayHeld:
            replayHeldPress()
            return false
        case .replayHeldThenCurrent:
            let clampTimestamp = current.timestamp > 0 ? current.timestamp : nil
            if current.type == .leftMouseUp {
                guard heldPress != nil else {
                    cancelChecks()
                    return false
                }
                guard let copy = current.copy() else {
                    replayHeldPress(maxTimestamp: clampTimestamp)
                    return false
                }
                replayHeldPress()
                // A release right on the heels of its press reads to some
                // apps as no click at all, so it follows a moment later.
                let workItem = DispatchWorkItem { [weak self] in
                    self?.flushPendingRelease()
                }
                pendingRelease = (workItem, copy)
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseGap, execute: workItem)
                return true
            } else {
                replayHeldPress(maxTimestamp: clampTimestamp)
                return false
            }
        case .middleClick:
            postMiddleClick(at: heldPress?.location ?? current.location)
            heldPress = nil
            cancelChecks()
            return true
        }
    }

    /// Checks the held press as time passes, since nothing else may arrive
    /// while a finger rests still.
    private func scheduleChecks() {
        cancelChecks()
        for delay in [ForceClickMiddleClickTracker.trackpadReportWait,
                      ForceClickMiddleClickTracker.settleCheck,
                      ForceClickMiddleClickTracker.midForceCheck,
                      ForceClickMiddleClickTracker.forceWindow,
                      ForceClickMiddleClickTracker.forceWindow + ForceClickMiddleClickTracker.releaseGrace] {
            let check = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                switch self.tracker.tick(now: now,
                                         isButtonStillDown: self.isLeftMouseButtonDown()) {
                case .replayHeld:
                    let heldMs = Int((now - self.tracker.heldAt) * 1000)
                    let reason = self.tracker.lastReleaseReason.map(String.init(describing:)) ?? "unknown"
                    dockAwayDebugLog(
                        "Force click: exited hold on timeout reason=\(reason) heldMs=\(heldMs) pressure=\(String(format: "%.2f", self.tracker.latestPressure)) maxPressure=\(String(format: "%.2f", self.tracker.maxPressure)) transition=\(String(format: "%.2f", self.tracker.latestStageTransition))"
                    )
                    self.replayHeldPress()
                case .discardHeld:
                    dockAwayDebugLog("Force click: discarded stale held press after release grace")
                    self.discardHeldPress()
                default:
                    break
                }
            }
            checks.append(check)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.005, execute: check)
        }
    }

    private func cancelChecks() {
        checks.forEach { $0.cancel() }
        checks.removeAll()
    }

    private func flushPendingRelease() {
        guard let pending = pendingRelease else { return }
        pendingRelease = nil
        pending.workItem.cancel()
        post(pending.event)
    }

    private func discardHeldPress() {
        cancelChecks()
        heldPress = nil
    }

    private func releaseHeldPress(stopping: Bool) {
        let stillDown = isLeftMouseButtonDown()
        let now = ProcessInfo.processInfo.systemUptime
        if tracker.reset(isButtonStillDown: stillDown, now: now) == .replayHeld {
            if stopping { tracker.discard() }
            replayHeldPress()
        } else {
            if stopping { tracker.discard() }
            discardHeldPress()
        }
    }

    private func replayHeldPress(maxTimestamp: CGEventTimestamp? = nil) {
        cancelChecks()
        guard let held = heldPress else { return }
        heldPress = nil
        post(held, maxTimestamp: maxTimestamp)
    }

    /// Sends a held event on. Sent while its original is being handled, it
    /// goes on from where it was held, so whatever saw it before DockAway,
    /// such as Klack's click sounds, doesn't see it twice. Sent later, as a
    /// delayed release is, it enters at the session like any posted event.
    private func post(_ event: CGEvent, maxTimestamp: CGEventTimestamp? = nil) {
        let now = DispatchTime.now().uptimeNanoseconds
        event.timestamp = maxTimestamp.map { min(now, $0) } ?? now
        event.setIntegerValueField(.eventSourceUserData, value: EventTap.replayedClickMarker)
        if let eventTap {
            eventTap.post(event)
        } else {
            event.post(tap: .cgSessionEventTap)
        }
    }

    private func postMiddleClick(at location: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.otherMouseDown, .otherMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: location, mouseButton: .center) else { continue }
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.eventSourceUserData, value: EventTap.replayedClickMarker)
            event.post(tap: .cghidEventTap)
        }
        dockAwayDebugLog("Force click: sent a middle click")
    }
}
