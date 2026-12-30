import AppKit
@preconcurrency import ApplicationServices
import Darwin

private final class HoverFocusWithoutRaiseBridge {
    static let shared = HoverFocusWithoutRaiseBridge()

    private struct ProcessSerialNumberValue {
        var highLongOfPSN: UInt32 = 0
        var lowLongOfPSN: UInt32 = 0
    }

    private typealias GetProcessFunction = @convention(c) (
        pid_t,
        UnsafeMutableRawPointer
    ) -> OSStatus
    private typealias SetFrontProcessFunction = @convention(c) (
        UnsafeMutableRawPointer,
        UInt32,
        UInt32
    ) -> CGError
    private typealias PostEventFunction = @convention(c) (
        UnsafeMutableRawPointer,
        UnsafeMutablePointer<UInt8>
    ) -> CGError

    private let getProcess: GetProcessFunction?
    private let setFrontProcess: SetFrontProcessFunction?
    private let postEvent: PostEventFunction?
    /// Bumped by every focus request, so a delayed step from an older request
    /// never runs after a newer one.
    private var focusGeneration = 0

    private init() {
        let processHandle = dlopen(nil, RTLD_LAZY)
        let skyLightHandle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_LAZY
        )
        getProcess = Self.load(
            "GetProcessForPID",
            from: processHandle,
            as: GetProcessFunction.self
        )
        setFrontProcess = Self.load(
            "_SLPSSetFrontProcessWithOptions",
            from: skyLightHandle,
            as: SetFrontProcessFunction.self
        )
        postEvent = Self.load(
            "SLPSPostEventRecordTo",
            from: skyLightHandle,
            as: PostEventFunction.self
        )
    }

    func focus(_ window: AXUIElement, processIdentifier: pid_t, allowRaiseWithinApp: Bool) -> Bool {
        focusGeneration &+= 1
        let generation = focusGeneration
        guard let getProcess, let setFrontProcess, let postEvent,
              let windowID = window.windowID else {
            return false
        }

        var process = ProcessSerialNumberValue()
        let processLookupResult = withUnsafeMutablePointer(to: &process) {
            getProcess(processIdentifier, UnsafeMutableRawPointer($0))
        }
        guard processLookupResult == noErr else {
            return false
        }

        if MainActor.assumeIsolated({ FrontmostAppTracker.shared.frontmostPID }) == processIdentifier,
           let focusedWindow = Self.focusedWindow(for: processIdentifier) {
            if let focusedWindowID = focusedWindow.windowID {
                if focusedWindowID == windowID {
                    return true
                }
                Self.postWindowFocusChange(
                    windowID: focusedWindowID,
                    isActivation: false,
                    process: &process,
                    postEvent: postEvent
                )
                // WindowServer needs a moment between deactivating the old
                // window and activating the new one. Wait off the main thread's
                // clock so DockAway's event taps keep handling input meanwhile.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [self] in
                    // Skip if a newer request took over, or the user has
                    // switched to another app in the meantime.
                    guard generation == focusGeneration,
                          MainActor.assumeIsolated({ FrontmostAppTracker.shared.frontmostPID }) == processIdentifier
                    else { return }
                    var process = process
                    Self.postWindowFocusChange(
                        windowID: windowID,
                        isActivation: true,
                        process: &process,
                        postEvent: postEvent
                    )
                    if !makeFront(windowID: windowID, process: &process) {
                        MainActor.assumeIsolated {
                            FocusOnHoverController.focusWithAccessibility(
                                window,
                                processIdentifier: processIdentifier,
                                allowRaiseWithinApp: allowRaiseWithinApp
                            )
                        }
                    } else {
                        scheduleVerification(
                            window: window,
                            processIdentifier: processIdentifier,
                            generation: generation,
                            allowRaiseWithinApp: allowRaiseWithinApp
                        )
                    }
                }
                return true
            }
        }

        guard makeFront(windowID: windowID, process: &process) else {
            return false
        }
        scheduleVerification(
            window: window,
            processIdentifier: processIdentifier,
            generation: generation,
            allowRaiseWithinApp: allowRaiseWithinApp
        )
        return true
    }

    private func scheduleVerification(
        window: AXUIElement,
        processIdentifier: pid_t,
        generation: Int,
        allowRaiseWithinApp: Bool
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [self] in
            guard generation == focusGeneration,
                  MainActor.assumeIsolated({ FrontmostAppTracker.shared.frontmostPID }) == processIdentifier
            else { return }
            if !Self.focusedWindowMatches(window, processIdentifier: processIdentifier) {
                MainActor.assumeIsolated {
                    FocusOnHoverController.focusWithAccessibility(
                        window,
                        processIdentifier: processIdentifier,
                        allowRaiseWithinApp: allowRaiseWithinApp
                    )
                }
            }
        }
    }

    static func focusedWindowMatches(_ window: AXUIElement, processIdentifier: pid_t) -> Bool {
        guard let focused = focusedWindow(for: processIdentifier) else { return false }
        if CFEqual(focused, window) { return true }
        if let targetID = window.windowID, focused.windowID == targetID { return true }
        return false
    }

    private func makeFront(windowID: CGWindowID, process: inout ProcessSerialNumberValue) -> Bool {
        guard let setFrontProcess, let postEvent else { return false }
        // kCPSUserGenerated selects the target for keyboard input without
        // applying a WindowServer ordering operation. The synthesized key
        // events complete AppKit's active/key-window state transition.
        let userGeneratedEvent: UInt32 = 0x200
        let focusResult = withUnsafeMutablePointer(to: &process) {
            setFrontProcess(UnsafeMutableRawPointer($0), windowID, userGeneratedEvent)
        }
        guard focusResult == .success else {
            return false
        }
        postMakeKeyEvents(windowID: windowID, process: &process, postEvent: postEvent)
        return true
    }

    private static func postWindowFocusChange(
        windowID: CGWindowID,
        isActivation: Bool,
        process: inout ProcessSerialNumberValue,
        postEvent: PostEventFunction
    ) {
        var event = [UInt8](repeating: 0, count: 0xf8)
        event[0x04] = 0xf8
        event[0x08] = 0x0d
        event[0x8a] = isActivation ? 0x01 : 0x02
        write(windowID, into: &event, at: 0x3c)
        post(event: &event, process: &process, using: postEvent)
    }

    private func postMakeKeyEvents(
        windowID: CGWindowID,
        process: inout ProcessSerialNumberValue,
        postEvent: PostEventFunction
    ) {
        var event = [UInt8](repeating: 0, count: 0xf8)
        event[0x04] = 0xf8
        event[0x3a] = 0x10
        for index in 0x20..<0x30 { event[index] = 0xff }
        Self.write(windowID, into: &event, at: 0x3c)

        for eventType: UInt8 in [0x01, 0x02] {
            event[0x08] = eventType
            Self.post(event: &event, process: &process, using: postEvent)
        }
    }

    private static func post(
        event: inout [UInt8],
        process: inout ProcessSerialNumberValue,
        using postEvent: PostEventFunction
    ) {
        withUnsafeMutablePointer(to: &process) { processPointer in
            event.withUnsafeMutableBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                _ = postEvent(UnsafeMutableRawPointer(processPointer), baseAddress)
            }
        }
    }

    private static func focusedWindow(for processIdentifier: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.08)
        return application.element(kAXFocusedWindowAttribute)
            ?? application.element(kAXMainWindowAttribute)
    }

    private static func write(
        _ windowID: CGWindowID,
        into event: inout [UInt8],
        at offset: Int
    ) {
        withUnsafeBytes(of: windowID) { bytes in
            event.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }

    private static func load<Function>(
        _ symbol: String,
        from handle: UnsafeMutableRawPointer?,
        as type: Function.Type
    ) -> Function? {
        guard let handle, let pointer = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }
}

struct FocusOnHoverDecision {
    static func isAuthenticationPromptOwner(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        return ["com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent"].contains(bundleIdentifier)
    }

    static let interactiveAccessoryBundleIdentifiers: Set<String> = [
        "com.apple.CaptiveNetworkAssistant",
        "com.apple.wifi.WiFiAgent",
    ]

    static func isInteractiveAccessoryApp(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier else { return false }
        if interactiveAccessoryBundleIdentifiers.contains(bundleIdentifier) { return true }
        let lower = bundleIdentifier.lowercased()
        return lower.contains("captivenetwork")
            || lower.contains("wifiagent")
    }

    static func acceptsWindow(activationPolicy: NSApplication.ActivationPolicy,
                              bundleIdentifier: String? = nil,
                              role: String?, subrole: String?) -> Bool {
        guard isWindowContainerRole(role) else { return false }
        if activationPolicy == .regular { return true }
        // Accessory apps can own interactive login and utility dialogs without
        // appearing in the Dock. Support Wi-Fi onboarding (e.g. Captive Network Assistant)
        // and interactive login dialogs.
        guard activationPolicy == .accessory, role == kAXWindowRole as String else { return false }
        if isInteractiveAccessoryApp(bundleIdentifier: bundleIdentifier) {
            return true
        }
        return subrole == kAXDialogSubrole as String
            || subrole == kAXSystemDialogSubrole as String
    }

    enum FocusedWindowResolution: Equatable {
        case focused
        case notFocused
        case unknown
    }

    /// Decides whether `candidate` is already focused from the frontmost app's
    /// `kAXFocusedWindowAttribute` and `kAXMainWindowAttribute`. Returning
    /// `.notFocused` stops `isFocused` from falling back to WindowServer z-order,
    /// which remains stale under focus-without-raise.
    static func focusedWindowResolution(
        hasFocusedWindow: Bool,
        focusedMatchesCandidate: Bool,
        focusedIsRelatedToCandidate: Bool,
        focusedIsTransient: Bool,
        focusedOverlapsCandidate: Bool,
        hasMainWindow: Bool,
        mainMatchesCandidate: Bool,
        mainIsRelatedToCandidate: Bool
    ) -> FocusedWindowResolution {
        if hasFocusedWindow {
            if focusedMatchesCandidate || focusedIsRelatedToCandidate {
                return .focused
            }
            if focusedIsTransient {
                return focusedOverlapsCandidate ? .focused : .notFocused
            }
            return .notFocused
        }
        if hasMainWindow {
            return (mainMatchesCandidate || mainIsRelatedToCandidate) ? .focused : .notFocused
        }
        return .unknown
    }

    /// Whether the app's topmost window shows the hovered window is already
    /// focused. Only an overlay, such as Chromium's address-bar suggestions,
    /// sitting over the hovered window counts; another document window of the
    /// same app in front means the hovered one is still in the background.
    static func topWindowShowsCandidateFocused(topWindowIsCandidate: Bool,
                                               topWindowIsDocument: Bool,
                                               topWindowOverlapsCandidate: Bool) -> Bool {
        topWindowIsCandidate || (!topWindowIsDocument && topWindowOverlapsCandidate)
    }

    static func isMenuOrMenuBarRole(_ role: String?) -> Bool {
        guard let role else { return false }
        return role == kAXMenuRole as String
            || role == kAXMenuItemRole as String
            || role == kAXMenuBarRole as String
            || role == kAXMenuBarItemRole as String
            || role == kAXMenuButtonRole as String
            || role == kAXPopUpButtonRole as String
            || role == "AXMenuExtra"
    }

    static func isWindowContainerRole(_ role: String?) -> Bool {
        role == kAXWindowRole as String
            || role == kAXSheetRole as String
            || role == kAXDrawerRole as String
            || role == "AXPopover"
    }

    static func isTransientWindowRole(_ role: String?) -> Bool {
        role == kAXSheetRole as String
            || role == kAXDrawerRole as String
            || role == "AXPopover"
            || role == "AXHelpTag"
    }

    static func isTransientWindowSubrole(_ subrole: String?) -> Bool {
        guard let subrole else { return false }
        return subrole == kAXFloatingWindowSubrole as String
            || subrole == kAXDialogSubrole as String
            || subrole == kAXSystemDialogSubrole as String
            || subrole == (kAXUnknownSubrole as String)
    }

    static func pointerMovedAfterSpaceTransition(
        from origin: CGPoint?,
        to current: CGPoint,
        minimumDistance: CGFloat = 6
    ) -> Bool {
        guard let origin else { return true }
        let dx = current.x - origin.x
        let dy = current.y - origin.y
        return dx * dx + dy * dy >= minimumDistance * minimumDistance
    }

    static func pointerIsMoving(
        from previous: CGPoint?,
        to current: CGPoint,
        minimumDistance: CGFloat = 0.5
    ) -> Bool {
        guard let previous else { return false }
        let dx = current.x - previous.x
        let dy = current.y - previous.y
        return dx * dx + dy * dy >= minimumDistance * minimumDistance
    }

    static func effectiveDelay(
        configuredDelay: TimeInterval,
        waitsForPointerToStop: Bool,
        stationaryFloor: TimeInterval
    ) -> TimeInterval {
        waitsForPointerToStop
            ? max(configuredDelay, stationaryFloor)
            : configuredDelay
    }

    static func shouldFocus(
        now: TimeInterval,
        candidateStartedAt: TimeInterval,
        delay: TimeInterval,
        mouseButtonsPressed: Bool,
        suppressed: Bool,
        frontmostApplicationIsProtected: Bool,
        menuIsOpen: Bool = false
    ) -> Bool {
        guard !mouseButtonsPressed,
              !suppressed,
              !frontmostApplicationIsProtected,
              !menuIsOpen else { return false }
        return now - candidateStartedAt >= max(0, delay)
    }

    struct StackedWindow {
        let id: CGWindowID
        let ownerPID: pid_t
        let layer: Int
        let alpha: Double
        let frame: CGRect
    }

    /// Apps outside Electron that also bring their own window forward when
    /// focused, from AutoRaise's list: JetBrains IDEs (including Android
    /// Studio, which shares their window code), Arc, and Dia.
    static func raisesItselfWhenFocused(bundleIdentifier: String?) -> Bool {
        guard let bundleIdentifier = bundleIdentifier?.lowercased() else { return false }
        return (bundleIdentifier.hasPrefix("com.jetbrains.") && bundleIdentifier != "com.jetbrains.toolbox")
            || bundleIdentifier.hasPrefix("com.google.android.studio")
            || bundleIdentifier.hasPrefix("company.thebrowser.")
    }

    /// Electron apps bring their own window forward whenever they're focused,
    /// even when DockAway focuses without raising.
    static func isElectronApp(bundleURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: bundleURL.appendingPathComponent("Contents/Frameworks/Electron Framework.framework").path
        )
    }

    /// Whether another app's ordinary window sits in front of the window and
    /// overlaps it, so a window that raises itself would cover that window.
    /// `windows` is in WindowServer's front-to-back order.
    static func isCoveredByAnotherApp(windowID: CGWindowID, ownerPID: pid_t, windows: [StackedWindow]) -> Bool {
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else { return false }
        let frame = windows[index].frame
        return windows[..<index].contains { window in
            let overlap = window.frame.intersection(frame)
            return window.layer == 0 && window.alpha > 0 && window.ownerPID != ownerPID
                && !overlap.isNull && overlap.width > 0 && overlap.height > 0
        }
    }
}

@MainActor
final class FocusOnHoverController {
    // Preference key strings are preserved for backwards compatibility with existing installs.
    static let enabledPreferenceKey = "activateWindowsOnHover"
    static let delayPreferenceKey = "activateWindowsOnHoverDelay"
    static let waitsForPointerToStopPreferenceKey = "activateWindowsOnHoverWaitForPointerToStop"
    static let raisesWindowPreferenceKey = "raiseWindowOnHoverActivation"
    static let protectedBundleIdentifiersPreferenceKey = "hoverActivationProtectedBundleIdentifiers"
    static let defaultDelay: TimeInterval = 0.5
    static let pointerStationaryFloor: TimeInterval = 0.15

    private enum CandidateWindowKey: Equatable {
        case windowID(CGWindowID)
        case hash(CFHashCode)
    }

    private struct CandidateToken: Equatable {
        let processIdentifier: pid_t
        let windowKey: CandidateWindowKey

        init(processIdentifier: pid_t, window: AXUIElement) {
            self.processIdentifier = processIdentifier
            if let windowID = window.windowID {
                self.windowKey = .windowID(windowID)
            } else {
                self.windowKey = .hash(CFHash(window))
            }
        }
    }

    private struct Candidate {
        let token: CandidateToken
        let application: NSRunningApplication
        let window: AXUIElement
    }

    private var timer: Timer?
    private var desiredEnabled = false
    private var isSuspended = false
    private var isRunning = false
    private var globalActivityMonitor: Any?
    private var localActivityMonitor: Any?
    private var frontmostObserverToken: UUID?
    private var pendingMoveCheck: DispatchWorkItem?
    private var nextMovePollAt: TimeInterval = 0
    private var lastPointerMoveAt: TimeInterval = 0
    private var candidate: Candidate?
    private var candidateStartedAt: TimeInterval = 0
    private var lastFocusedToken: CandidateToken?
    private static var electronAppsByBundlePath: [String: Bool] = [:]
    private var previousPointer: CGPoint?
    private var spaceTransitionSuppressUntil: TimeInterval = 0
    private var spaceTransitionPointer: CGPoint?
    private var authenticationWindowIDs: Set<CGWindowID> = []
    private var evaluationPolicy = HoverEvaluationPolicy()
    private var defaultsObserver: NSObjectProtocol?
    private var runningApplicationsObservation: NSKeyValueObservation?
    /// Reading bundleIdentifier costs a LaunchServices round trip per app, so
    /// the helper PIDs are rebuilt only when the running-app list changes.
    private var authenticationPromptOwners = AuthenticationOwnerCache()
    private var workspaceObservers: [NSObjectProtocol] = []
    var isSuppressed: (() -> Bool)?

    /// Preferences consulted on every tick, cached until UserDefaults changes.
    private struct Settings: Equatable {
        let delay: TimeInterval
        let waitsForPointerToStop: Bool
        let protectedBundleIdentifiers: Set<String>
    }
    private static var cachedSettings: Settings?
    private static var settings: Settings {
        if let cachedSettings { return cachedSettings }
        let settings = Settings(
            delay: delay,
            waitsForPointerToStop: waitsForPointerToStop,
            protectedBundleIdentifiers: protectedBundleIdentifiers
        )
        cachedSettings = settings
        return settings
    }

    static let builtInIgnoredBundleIdentifiers: Set<String> = [
        "com.apple.dock",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.lowtechguys.rcmd",
        "com.supercmd.SuperCmd",
    ]

    static func isProtected(bundleIdentifier: String) -> Bool {
        isProtected(bundleIdentifier: bundleIdentifier, userProtected: protectedBundleIdentifiers)
    }

    private static func isProtected(bundleIdentifier: String, userProtected: Set<String>) -> Bool {
        builtInIgnoredBundleIdentifiers.contains(bundleIdentifier)
            || userProtected.contains(bundleIdentifier)
    }

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledPreferenceKey)
    }

    static var delay: TimeInterval {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: delayPreferenceKey) != nil else {
            return defaultDelay
        }
        return min(2, max(0, defaults.double(forKey: delayPreferenceKey)))
    }

    static var raisesWindow: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: raisesWindowPreferenceKey) != nil else {
            return false
        }
        return defaults.bool(forKey: raisesWindowPreferenceKey)
    }

    static var waitsForPointerToStop: Bool {
        UserDefaults.standard.bool(forKey: waitsForPointerToStopPreferenceKey)
    }

    static var protectedBundleIdentifiers: Set<String> {
        Set(UserDefaults.standard.stringArray(
            forKey: protectedBundleIdentifiersPreferenceKey
        ) ?? [])
    }

    func setEnabled(_ enabled: Bool) {
        desiredEnabled = enabled
        enabled && !isSuspended ? start() : stopMonitoring()
    }

    func setSuspended(_ suspended: Bool) {
        guard isSuspended != suspended else { return }
        isSuspended = suspended
        if suspended {
            stopMonitoring()
        } else if desiredEnabled {
            start()
        }
    }

    func stop() {
        desiredEnabled = false
        stopMonitoring()
    }

    private func stopMonitoring() {
        isRunning = false
        disarmTimer()
        pendingMoveCheck?.cancel()
        pendingMoveCheck = nil
        nextMovePollAt = 0
        lastPointerMoveAt = 0
        if let globalActivityMonitor {
            NSEvent.removeMonitor(globalActivityMonitor)
            self.globalActivityMonitor = nil
        }
        if let localActivityMonitor {
            NSEvent.removeMonitor(localActivityMonitor)
            self.localActivityMonitor = nil
        }
        if let frontmostObserverToken {
            FrontmostAppTracker.shared.removeObserver(frontmostObserverToken)
            self.frontmostObserverToken = nil
        }
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        defaultsObserver = nil
        Self.cachedSettings = nil
        runningApplicationsObservation?.invalidate()
        runningApplicationsObservation = nil
        authenticationPromptOwners.invalidate()
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        spaceTransitionSuppressUntil = 0
        spaceTransitionPointer = nil
        previousPointer = nil
        authenticationWindowIDs.removeAll()
        resetCandidate()
    }

    private func disarmTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func scheduleWake(after delay: TimeInterval, tolerance: TimeInterval? = nil) {
        guard isRunning else { return }
        disarmTimer()
        let clamped = max(0.01, delay)
        let wakeTimer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timer = nil
                self.poll()
            }
        }
        wakeTimer.tolerance = tolerance ?? min(0.05, clamped * 0.2)
        timer = wakeTimer
        RunLoop.main.add(wakeTimer, forMode: .common)
    }

    private func scheduleImmediateWake() {
        guard isRunning, pendingMoveCheck == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let delay = max(0, nextMovePollAt - now)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isRunning else { return }
                self.pendingMoveCheck = nil
                self.nextMovePollAt = ProcessInfo.processInfo.systemUptime + 0.04
                self.poll()
            }
        }
        pendingMoveCheck = work
        if delay <= 0.005 {
            DispatchQueue.main.async(execute: work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func handlePointerOrInputEvent(_ event: NSEvent) {
        guard isRunning else { return }
        if event.type == .scrollWheel {
            // Do not poll at 25 Hz while scrolling; wake once after scroll settles.
            pendingMoveCheck?.cancel()
            pendingMoveCheck = nil
            candidate = nil
            candidateStartedAt = ProcessInfo.processInfo.systemUptime
            evaluationPolicy.invalidate()
            scheduleWake(after: ScrollActivity.rest + 0.02, tolerance: 0.05)
            return
        }
        if event.type == .mouseMoved, Self.settings.waitsForPointerToStop {
            // With "Wait for Pointer to Stop", skip WindowServer/AX hit-tests
            // while moving and fire once the pointer rests for effectiveDelay.
            let now = ProcessInfo.processInfo.systemUptime
            pendingMoveCheck?.cancel()
            pendingMoveCheck = nil
            previousPointer = nil
            lastPointerMoveAt = now
            candidate = nil
            candidateStartedAt = now
            evaluationPolicy.invalidate()
            let settleDelay = FocusOnHoverDecision.effectiveDelay(
                configuredDelay: Self.settings.delay,
                waitsForPointerToStop: true,
                stationaryFloor: Self.pointerStationaryFloor
            )
            scheduleWake(after: max(0.04, settleDelay), tolerance: 0.015)
            return
        }
        scheduleImmediateWake()
    }

    func beginSpaceTransition() {
        guard isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        spaceTransitionSuppressUntil = now + 1.0
        spaceTransitionPointer = CGEvent(source: nil)?.location
        resetCandidate()
        scheduleWake(after: 1.02, tolerance: 0.05)
    }

    private func start() {
        guard !isRunning, !isSuspended, AccessibilityTrust.isTrustedForAllApplications() else { return }
        isRunning = true
        // Every preference writer lives in this process.
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                let previousSettings = Self.cachedSettings
                Self.cachedSettings = nil
                if previousSettings != Self.settings {
                    self?.resetCandidate()
                    self?.scheduleImmediateWake()
                }
            }
        }
        runningApplicationsObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.authenticationPromptOwners.invalidate()
                    self?.resetCandidate()
                    self?.scheduleImmediateWake()
                }
            }
        }
        frontmostObserverToken = FrontmostAppTracker.shared.addObserver { [weak self] _ in
            self?.resetCandidate()
            self?.scheduleImmediateWake()
        }
        // Wake the cache immediately on helper launch/exit, even if the pointer
        // is stationary. Existing helpers presenting a new dialog are checked
        // gently only while such a helper process is actually running.
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didWakeNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name != NSWorkspace.activeSpaceDidChangeNotification {
                        self?.authenticationPromptOwners.invalidate()
                    }
                    self?.resetCandidate()
                    self?.scheduleImmediateWake()
                }
            })
        }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel]
        globalActivityMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handlePointerOrInputEvent(event)
            }
        }
        localActivityMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            MainActor.assumeIsolated {
                self?.handlePointerOrInputEvent(event)
            }
            return event
        }
        scheduleImmediateWake()
    }

    static func isAnyMenuOpen() -> Bool {
        isAnyMenuOpen(in: onScreenWindowInfo())
    }

    private static func onScreenWindowInfo() -> [[String: Any]]? {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
    }

    private static func isAnyMenuOpen(in windowInfo: [[String: Any]]?) -> Bool {
        guard let windowInfo else { return false }
        let popUpMenuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        for info in windowInfo {
            if let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
               layer == popUpMenuLevel {
                return true
            }
        }
        return false
    }

    private func isAuthenticationPromptVisible(in windowInfo: () -> [[String: Any]]?) -> Bool {
        // These helpers can outlive their dialogs. Block only while they own
        // an onscreen, visible window, including their elevated window levels.
        let owners = authenticationPromptOwners.owners {
            Set(NSWorkspace.shared.runningApplications.filter {
                FocusOnHoverDecision.isAuthenticationPromptOwner(bundleIdentifier: $0.bundleIdentifier)
            }.map(\.processIdentifier))
        }
        guard !owners.isEmpty else {
            authenticationWindowIDs.removeAll()
            return false
        }
        guard let windows = windowInfo() else {
            return !authenticationWindowIDs.isEmpty
        }
        let visible = AuthenticationWindowPolicy.visibleWindows(in: windows, owners: owners)
        for (windowID, pid) in visible {
            if !authenticationWindowIDs.contains(windowID) {
                // Restore native focus once on presentation. Never synthesize
                // input or repeatedly activate the authentication helper.
                _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [])
            }
        }
        authenticationWindowIDs = Set(visible.keys)
        return !visible.isEmpty
    }

    private func poll() {
        guard isRunning else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard let pointer = CGEvent(source: nil)?.location else {
            previousPointer = nil
            resetCandidate()
            disarmTimer()
            return
        }

        let pointerIsMoving = FocusOnHoverDecision.pointerIsMoving(
            from: previousPointer,
            to: pointer
        )
        previousPointer = pointer

        if now < spaceTransitionSuppressUntil {
            resetCandidate()
            scheduleWake(after: max(0.05, spaceTransitionSuppressUntil - now + 0.02), tolerance: 0.05)
            return
        }
        if !FocusOnHoverDecision.pointerMovedAfterSpaceTransition(
            from: spaceTransitionPointer,
            to: pointer
        ) {
            resetCandidate()
            disarmTimer()
            return
        }
        spaceTransitionPointer = nil

        // While scrolling, nothing receives focus and the window server isn't
        // asked; wake once after scroll settles instead of ticking at 25 Hz.
        if ScrollActivity.isScrolling {
            candidate = nil
            candidateStartedAt = now
            evaluationPolicy.invalidate()
            scheduleWake(after: ScrollActivity.rest + 0.02, tolerance: 0.05)
            return
        }

        let settings = Self.settings
        // With "Wait for Pointer to Stop", nothing receives focus while the
        // pointer moves, so the window snapshot and Accessibility hit-test
        // wait until it rests for effectiveDelay.
        if pointerIsMoving, settings.waitsForPointerToStop {
            candidate = nil
            lastPointerMoveAt = now
            candidateStartedAt = now
            evaluationPolicy.invalidate()
            let settleDelay = FocusOnHoverDecision.effectiveDelay(
                configuredDelay: settings.delay,
                waitsForPointerToStop: true,
                stationaryFloor: Self.pointerStationaryFloor
            )
            scheduleWake(after: max(0.04, settleDelay), tolerance: 0.015)
            return
        }

        let frontmostPID = FrontmostAppTracker.shared.frontmostPID
        let frontmostBundleID = FrontmostAppTracker.shared.frontmostBundleIdentifier
        let buttonsPressed = NSEvent.pressedMouseButtons != 0
        guard !buttonsPressed else {
            resetCandidate()
            disarmTimer()
            return
        }

        let protected = frontmostBundleID.map {
            Self.isProtected(bundleIdentifier: $0, userProtected: settings.protectedBundleIdentifiers)
        } ?? false
        // One WindowServer snapshot serves both window-level checks.
        var windowInfo: [[String: Any]]??
        let snapshot = {
            if let windowInfo { return windowInfo }
            let info = Self.onScreenWindowInfo()
            windowInfo = .some(info)
            return info
        }
        let externallySuppressed = isSuppressed?() == true
        let authPromptVisible = !externallySuppressed && isAuthenticationPromptVisible(in: snapshot)
        let suppressed = externallySuppressed || authPromptVisible
        let menuIsOpen = !suppressed && Self.isAnyMenuOpen(in: snapshot())

        func settleIdle(retryAfter: TimeInterval? = nil) {
            evaluationPolicy.becomeIdle(now: now, pid: frontmostPID, buttons: buttonsPressed)
            if let retryAfter {
                scheduleWake(after: retryAfter, tolerance: min(0.1, retryAfter * 0.25))
            } else {
                disarmTimer()
            }
        }

        guard !suppressed, !menuIsOpen, !protected else {
            resetCandidate()
            if externallySuppressed || authPromptVisible {
                settleIdle(retryAfter: 0.35)
            } else if menuIsOpen {
                // Escape closes a menu without moving the mouse.
                settleIdle(retryAfter: 0.25)
            } else {
                settleIdle()
            }
            return
        }

        guard let hovered = Self.window(at: pointer, protectedBundleIdentifiers: settings.protectedBundleIdentifiers) else {
            resetCandidate()
            settleIdle()
            return
        }

        let effectiveDelay = FocusOnHoverDecision.effectiveDelay(
            configuredDelay: settings.delay,
            waitsForPointerToStop: settings.waitsForPointerToStop,
            stationaryFloor: Self.pointerStationaryFloor
        )

        if candidate?.token != hovered.token {
            candidate = hovered
            candidateStartedAt = (settings.waitsForPointerToStop && lastPointerMoveAt > 0)
                ? lastPointerMoveAt
                : now
            lastFocusedToken = nil
            if effectiveDelay > 0, now - candidateStartedAt < effectiveDelay {
                let remaining = max(0.01, effectiveDelay - (now - candidateStartedAt))
                scheduleWake(after: remaining, tolerance: min(0.02, remaining * 0.15))
                return
            }
        }

        if settings.waitsForPointerToStop, pointerIsMoving {
            candidateStartedAt = now
            scheduleWake(after: max(0.04, effectiveDelay), tolerance: 0.015)
            return
        }

        guard FocusOnHoverDecision.shouldFocus(
            now: now,
            candidateStartedAt: candidateStartedAt,
            delay: effectiveDelay,
            mouseButtonsPressed: buttonsPressed,
            suppressed: suppressed,
            frontmostApplicationIsProtected: protected,
            menuIsOpen: menuIsOpen
        ) else {
            let remaining = max(0.01, effectiveDelay - (now - candidateStartedAt))
            scheduleWake(after: remaining, tolerance: min(0.02, remaining * 0.15))
            return
        }

        if lastFocusedToken == hovered.token {
            settleIdle()
            return
        }

        if Self.isFocused(hovered) {
            settleIdle()
            return
        }

        // Without Bring Window to Front, leave apps that raise themselves when
        // focused alone while another app's window overlaps them.
        let coveredByAnotherApp: Bool
        if !Self.raisesWindow, let windowID = hovered.window.windowID {
            coveredByAnotherApp = FocusOnHoverDecision.isCoveredByAnotherApp(
                windowID: windowID,
                ownerPID: hovered.application.processIdentifier,
                windows: Self.stackedWindows(in: snapshot())
            )
        } else {
            coveredByAnotherApp = false
        }
        if !Self.raisesWindow, Self.raisesItselfWhenFocused(hovered.application), coveredByAnotherApp {
            settleIdle()
            return
        }

        let allowRaiseWithinApp = Self.raisesWindow || (!coveredByAnotherApp && hovered.window.windowID != nil)
        focus(hovered, allowRaiseWithinApp: allowRaiseWithinApp)
        lastFocusedToken = hovered.token
        // Require a fresh dwell period if focusing failed or another utility
        // immediately restored focus.
        candidateStartedAt = now
        settleIdle()
    }

    private func focus(_ candidate: Candidate, allowRaiseWithinApp: Bool) {
        guard !candidate.application.isTerminated else {
            resetCandidate()
            return
        }

        if candidate.application.processIdentifier == getpid() {
            guard let windowID = candidate.window.windowID,
                  let nsWindow = NSApp.windows.first(where: { $0.windowNumber == Int(windowID) }) else {
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            if Self.raisesWindow {
                nsWindow.orderFrontRegardless()
            }
            nsWindow.makeKey()
            return
        }

        if candidate.application.activationPolicy == .accessory {
            if FocusOnHoverDecision.isInteractiveAccessoryApp(bundleIdentifier: candidate.application.bundleIdentifier) {
                _ = candidate.application.activate(options: [.activateIgnoringOtherApps])
                let applicationElement = AXUIElementCreateApplication(candidate.application.processIdentifier)
                AXUIElementSetMessagingTimeout(applicationElement, 0.12)
                _ = AXUIElementSetAttributeValue(
                    applicationElement,
                    kAXFocusedWindowAttribute as CFString,
                    candidate.window
                )
                _ = AXUIElementSetAttributeValue(
                    candidate.window,
                    kAXMainAttribute as CFString,
                    kCFBooleanTrue
                )
                if Self.raisesWindow {
                    _ = AXUIElementPerformAction(candidate.window, kAXRaiseAction as CFString)
                }
                return
            }
            // Accessory apps cannot be focused without raising via private WindowServer
            // ordering APIs without desynchronizing AppKit active state and bringing
            // panels forward. Only focus them if window raising is explicitly enabled.
            guard Self.raisesWindow else { return }
            _ = candidate.application.activate(options: [])
            return
        }

        if Self.raisesWindow {
            let applicationElement = AXUIElementCreateApplication(
                candidate.application.processIdentifier
            )
            AXUIElementSetMessagingTimeout(applicationElement, 0.12)
            _ = AXUIElementSetAttributeValue(
                applicationElement,
                kAXFocusedWindowAttribute as CFString,
                candidate.window
            )
            _ = AXUIElementSetAttributeValue(
                candidate.window,
                kAXMainAttribute as CFString,
                kCFBooleanTrue
            )
            _ = AXUIElementPerformAction(candidate.window, kAXRaiseAction as CFString)
            _ = candidate.application.activate(options: [])
            _ = AXUIElementPerformAction(candidate.window, kAXRaiseAction as CFString)
            return
        }

        if HoverFocusWithoutRaiseBridge.shared.focus(
            candidate.window,
            processIdentifier: candidate.application.processIdentifier,
            allowRaiseWithinApp: allowRaiseWithinApp
        ) {
            return
        }

        // Preserve the user's stacking order if a future macOS release no
        // longer exposes the focus-only WindowServer symbols.
        Self.focusWithAccessibility(
            candidate.window,
            processIdentifier: candidate.application.processIdentifier,
            allowRaiseWithinApp: allowRaiseWithinApp
        )
    }

    fileprivate static func focusWithAccessibility(
        _ window: AXUIElement,
        processIdentifier: pid_t,
        allowRaiseWithinApp: Bool = false
    ) {
        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(applicationElement, 0.12)
        _ = AXUIElementSetAttributeValue(
            applicationElement,
            kAXFocusedWindowAttribute as CFString,
            window
        )
        _ = AXUIElementSetAttributeValue(
            window,
            kAXMainAttribute as CFString,
            kCFBooleanTrue
        )
        if allowRaiseWithinApp,
           !HoverFocusWithoutRaiseBridge.focusedWindowMatches(window, processIdentifier: processIdentifier) {
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(
                window,
                kAXMainAttribute as CFString,
                kCFBooleanTrue
            )
        }
    }

    private func resetCandidate() {
        candidate = nil
        candidateStartedAt = 0
        lastPointerMoveAt = 0
        lastFocusedToken = nil
        evaluationPolicy.invalidate()
    }

    private static func window(at point: CGPoint, protectedBundleIdentifiers: Set<String>) -> Candidate? {
        let systemWide = AXUIElementCreateSystemWide()
        // A timeout on the system-wide element is process-global;
        // Click hit-tests use their own scoped budgets rather than changing it.
        AXUIElementSetMessagingTimeout(systemWide, 0.05)
        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            systemWide,
            Float(point.x),
            Float(point.y),
            &hitElement
        ) == .success,
        var element = hitElement else { return nil }

        // Deeply nested web content can place the AXWindow more than twenty
        // ancestors above the hit element. Keep walking to the application
        // boundary before falling back to WindowServer geometry.
        for _ in 0..<64 {
            let role = element.string(kAXRoleAttribute)
            if FocusOnHoverDecision.isMenuOrMenuBarRole(role) {
                return nil
            }
            if FocusOnHoverDecision.isWindowContainerRole(role) {
                if let candidate = candidate(for: element, protectedBundleIdentifiers: protectedBundleIdentifiers) {
                    return candidate
                }
                break
            }

            guard let parent = element.element(kAXParentAttribute) else { break }
            element = parent
        }
        // Embedded browser and web-app content can expose accessibility from a
        // helper process even though the visible window belongs to the
        // host app. Resolve the actual WindowServer owner as a native fallback.
        return visibleWindow(at: point, protectedBundleIdentifiers: protectedBundleIdentifiers)
    }

    private static func isDockAwayFocusableWindow(windowID: CGWindowID) -> Bool {
        guard let window = NSApp.windows.first(where: { $0.windowNumber == Int(windowID) }) else {
            return false
        }
        guard window.isVisible, window.canBecomeKey else { return false }
        if let panel = window as? NSPanel {
            return !panel.styleMask.contains(.nonactivatingPanel)
        }
        return true
    }

    private static func candidate(
        for window: AXUIElement,
        protectedBundleIdentifiers: Set<String>
    ) -> Candidate? {
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(window, &processIdentifier) == .success else { return nil }

        if processIdentifier == getpid() {
            guard let windowID = window.windowID,
                  isDockAwayFocusableWindow(windowID: windowID) else {
                return nil
            }
            return Candidate(
                token: CandidateToken(
                    processIdentifier: processIdentifier,
                    window: window
                ),
                application: NSRunningApplication.current,
                window: window
            )
        }

        guard let application = NSRunningApplication(processIdentifier: processIdentifier),
              !application.isTerminated,
              let bundleIdentifier = application.bundleIdentifier,
              !isProtected(bundleIdentifier: bundleIdentifier, userProtected: protectedBundleIdentifiers),
              FocusOnHoverDecision.acceptsWindow(
                activationPolicy: application.activationPolicy,
                bundleIdentifier: bundleIdentifier,
                role: window.string(kAXRoleAttribute),
                subrole: window.string(kAXSubroleAttribute)) else { return nil }
        return Candidate(
            token: CandidateToken(
                processIdentifier: processIdentifier,
                window: window
            ),
            application: application,
            window: window
        )
    }

    private static func visibleWindow(at point: CGPoint, protectedBundleIdentifiers: Set<String>) -> Candidate? {
        guard let windowInfo = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        let popUpMenuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let mainMenuLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))

        for info in windowInfo {
            guard let boundsDictionary = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(
                    dictionaryRepresentation: boundsDictionary as CFDictionary
                  ),
                  bounds.contains(point) else { continue }

            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0

            // System authentication and other elevated windows must occlude
            // the app underneath them. Otherwise hover can focus the dimmed
            // window behind a Touch ID/password prompt.
            if layer == popUpMenuLevel || layer == mainMenuLevel || layer == statusLevel {
                return nil
            }

            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { continue }
            let winID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0

            let isDockAwayTarget = ownerPID == getpid() && isDockAwayFocusableWindow(windowID: winID)
            let isInteractiveAccessory: Bool = {
                guard let app = NSRunningApplication(processIdentifier: ownerPID) else { return false }
                return FocusOnHoverDecision.isInteractiveAccessoryApp(bundleIdentifier: app.bundleIdentifier)
            }()
            guard layer == 0 || isDockAwayTarget || (layer <= 10 && isInteractiveAccessory) else {
                return nil
            }

            if isDockAwayTarget {
                let applicationElement = AXUIElementCreateApplication(ownerPID)
                if let windows = applicationElement.elements(kAXWindowsAttribute),
                   let matchingWindow = windows.first(where: {
                       $0.windowID == winID
                   }),
                   let result = candidate(for: matchingWindow, protectedBundleIdentifiers: protectedBundleIdentifiers) {
                    return result
                }
                return nil
            }

            guard ownerPID != getpid() else { continue }
            guard let application = NSRunningApplication(processIdentifier: ownerPID),
                  application.activationPolicy != .prohibited,
                  !application.isTerminated else { return nil }

            let applicationElement = AXUIElementCreateApplication(ownerPID)
            AXUIElementSetMessagingTimeout(applicationElement, 0.06)
            guard let windows = applicationElement.elements(kAXWindowsAttribute) else { return nil }

            let matchingWindow = windows.first { window in
                guard let position = window.point(kAXPositionAttribute),
                      let size = window.size(kAXSizeAttribute) else {
                    return false
                }
                return CGRect(origin: position, size: size).contains(point)
            }
            if let matchingWindow, let result = candidate(for: matchingWindow, protectedBundleIdentifiers: protectedBundleIdentifiers) {
                return result
            }
            // The topmost window under the pointer blocks windows behind it,
            // even when its owner cannot expose a focusable AX window.
            return nil
        }
        return nil
    }

    private static func raisesItselfWhenFocused(_ application: NSRunningApplication) -> Bool {
        if FocusOnHoverDecision.raisesItselfWhenFocused(bundleIdentifier: application.bundleIdentifier) {
            return true
        }
        guard let bundleURL = application.bundleURL else { return false }
        if let cached = electronAppsByBundlePath[bundleURL.path] { return cached }
        let isElectron = FocusOnHoverDecision.isElectronApp(bundleURL: bundleURL)
        electronAppsByBundlePath[bundleURL.path] = isElectron
        return isElectron
    }

    private static func stackedWindows(in windowInfo: [[String: Any]]?) -> [FocusOnHoverDecision.StackedWindow] {
        (windowInfo ?? []).compactMap { info in
            guard let number = info[kCGWindowNumber as String] as? NSNumber,
                  let owner = info[kCGWindowOwnerPID as String] as? NSNumber,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return FocusOnHoverDecision.StackedWindow(
                id: CGWindowID(number.uint32Value),
                ownerPID: owner.int32Value,
                layer: (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0,
                alpha: (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1,
                frame: frame
            )
        }
    }

    private static func isFocused(_ candidate: Candidate) -> Bool {
        if candidate.application.processIdentifier == getpid() {
            guard let windowID = candidate.window.windowID,
                  let nsWindow = NSApp.windows.first(where: { $0.windowNumber == Int(windowID) }) else {
                return false
            }
            return nsWindow.isKeyWindow
        }

        guard FrontmostAppTracker.shared.frontmostPID
                == candidate.application.processIdentifier else { return false }
        let applicationElement = AXUIElementCreateApplication(
            candidate.application.processIdentifier
        )
        AXUIElementSetMessagingTimeout(applicationElement, 0.12)
        let candidateWindowID = candidate.window.windowID
        func matchesCandidate(_ other: AXUIElement) -> Bool {
            CFEqual(other, candidate.window)
                || (candidateWindowID != nil && other.windowID == candidateWindowID)
        }
        func windowsOverlap(_ first: AXUIElement, _ second: AXUIElement) -> Bool {
            guard let p1 = first.point(kAXPositionAttribute),
                  let s1 = first.size(kAXSizeAttribute),
                  let p2 = second.point(kAXPositionAttribute),
                  let s2 = second.size(kAXSizeAttribute) else {
                return true
            }
            return CGRect(origin: p1, size: s1).intersects(CGRect(origin: p2, size: s2))
        }

        let focusedWindow = applicationElement.element(kAXFocusedWindowAttribute)
        let focusedMatches = focusedWindow.map(matchesCandidate) ?? false
        let focusedRelated = focusedWindow.map { !focusedMatches && isRelated(candidate.window, to: $0) } ?? false
        let focusedTransient = focusedWindow.map {
            FocusOnHoverDecision.isTransientWindowRole($0.string(kAXRoleAttribute))
                || FocusOnHoverDecision.isTransientWindowSubrole($0.string(kAXSubroleAttribute))
        } ?? false
        let focusedOverlaps = (focusedTransient && focusedWindow != nil)
            ? windowsOverlap(focusedWindow!, candidate.window)
            : false

        let mainWindow = applicationElement.element(kAXMainWindowAttribute)
        let mainMatches = mainWindow.map(matchesCandidate) ?? false
        let mainRelated = mainWindow.map { !mainMatches && isRelated(candidate.window, to: $0) } ?? false

        switch FocusOnHoverDecision.focusedWindowResolution(
            hasFocusedWindow: focusedWindow != nil,
            focusedMatchesCandidate: focusedMatches,
            focusedIsRelatedToCandidate: focusedRelated,
            focusedIsTransient: focusedTransient,
            focusedOverlapsCandidate: focusedOverlaps,
            hasMainWindow: mainWindow != nil,
            mainMatchesCandidate: mainMatches,
            mainIsRelatedToCandidate: mainRelated
        ) {
        case .focused:
            return true
        case .notFocused:
            return false
        case .unknown:
            break
        }

        let candidateRole = candidate.window.string(kAXRoleAttribute)
        let candidateSubrole = candidate.window.string(kAXSubroleAttribute)
        if FocusOnHoverDecision.isTransientWindowRole(candidateRole)
            || FocusOnHoverDecision.isTransientWindowSubrole(candidateSubrole) {
            return true
        }

        // If the frontmost application only exposes one main AX window, that window
        // is already active. Re-focusing it sends redundant focus transitions
        // and synthesized key events that dismiss popups and omnibox suggestions.
        if let windows = applicationElement.elements(kAXWindowsAttribute) {
            if windows.count <= 1, let first = windows.first, CFEqual(first, candidate.window) {
                return true
            }
        }

        // Fallback to WindowServer stacking order: if candidate.window is the
        // topmost on-screen window belonging to the frontmost application, it is
        // already the active window.
        if isTopmostWindowOfFrontmostApplication(candidate) {
            return true
        }

        return false
    }

    private static func isTopmostWindowOfFrontmostApplication(_ candidate: Candidate) -> Bool {
        guard let candidateWindowID = candidate.window.windowID else {
            return false
        }
        guard let windowInfo = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return false }

        let pid = candidate.application.processIdentifier
        for info in windowInfo {
            guard let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  ownerPID == pid else { continue }
            let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard layer == 0 else { continue }
            guard let winID = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value else { continue }

            if winID == candidateWindowID {
                return true
            }

            // An auxiliary dropdown or autocomplete overlay (such as Chromium's
            // Omnibox popup) can sit atop the active window. Overlapping another
            // of the app's document windows proves nothing.
            var overlaps = false
            if let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let overlayBounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               let candPos = candidate.window.point(kAXPositionAttribute),
               let candSize = candidate.window.size(kAXSizeAttribute) {
                overlaps = CGRect(origin: candPos, size: candSize).intersects(overlayBounds)
            }
            return FocusOnHoverDecision.topWindowShowsCandidateFocused(
                topWindowIsCandidate: false,
                topWindowIsDocument: overlaps && isDocumentWindow(windowID: winID, processIdentifier: pid),
                topWindowOverlapsCandidate: overlaps
            )
        }
        return false
    }

    private static func isDocumentWindow(windowID: CGWindowID, processIdentifier: pid_t) -> Bool {
        let application = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.12)
        guard let windows = application.elements(kAXWindowsAttribute) else { return false }
        return windows.contains {
            $0.windowID == windowID && $0.string(kAXSubroleAttribute) == kAXStandardWindowSubrole as String
        }
    }

    private static func isRelated(_ first: AXUIElement, to second: AXUIElement) -> Bool {
        func reaches(_ target: AXUIElement, from start: AXUIElement) -> Bool {
            var current = start
            for _ in 0..<64 {
                if CFEqual(current, target) { return true }
                guard let parent = current.element(kAXParentAttribute) else {
                    return false
                }
                current = parent
            }
            return false
        }
        return reaches(second, from: first) || reaches(first, from: second)
    }
}
