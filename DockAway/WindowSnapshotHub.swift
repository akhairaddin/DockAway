import AppKit
import CoreGraphics

/// One window as the window server reports it, in global display coordinates
/// (origin at the top left of the main display).
struct MenuBarBlackoutWindow: Equatable {
    let bounds: CGRect
    let layer: Int
    let ownerPID: pid_t
    let alpha: Double
    var id: CGWindowID = 0
}

/// Coalesces on-screen WindowServer window-list snapshots across menu bar
/// overlay controllers so DockAway runs at most one background
/// `CGWindowListCopyWindowInfo` poll instead of separate per-feature timers.
@MainActor
final class WindowSnapshotHub {
    static let shared = WindowSnapshotHub()

    static let activePollInterval: TimeInterval = 0.15
    static let activePollTolerance: TimeInterval = 0.03
    static let idleBackstopInterval: TimeInterval = 3.0
    static let idleBackstopTolerance: TimeInterval = 0.6
    static let fallbackPollInterval: TimeInterval = 0.5
    static let fallbackPollTolerance: TimeInterval = 0.1
    static let eventCoalesceDelay: TimeInterval = 0.025
    static let defaultBurstDuration: TimeInterval = 1.0

    struct SubscriptionToken: Hashable {
        fileprivate let id: UInt64
    }

    var hasExternalWindowEvents = false {
        didSet {
            guard hasExternalWindowEvents != oldValue else { return }
            updateTimerCadence()
        }
    }

    var snapshotFetcher: @Sendable () -> [MenuBarBlackoutWindow] = WindowSnapshotHub.fetchOnScreenWindows

    private var subscribers: [UInt64: @MainActor ([MenuBarBlackoutWindow]) -> Void] = [:]
    private var nextSubscriberID: UInt64 = 1
    private var fastPollingReasons: [String: TimeInterval] = [:]
    private var timer: Timer?
    private var activeTimerInterval: TimeInterval?
    private var burstUntil: TimeInterval = 0
    private var pendingCoalesceWork: DispatchWorkItem?
    private var pollInFlight = false
    private var refreshPendingAfterInFlight = false
    private var isSystemAway = false

    var activeSubscriberCount: Int { subscribers.count }
    var currentTimerInterval: TimeInterval? { activeTimerInterval }
    var isFastPollingActive: Bool {
        !fastPollingReasons.isEmpty || ProcessInfo.processInfo.systemUptime < burstUntil
    }

    nonisolated static func fetchOnScreenWindows() -> [MenuBarBlackoutWindow] {
        let raw = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] ?? []
        return parseWindows(from: raw)
    }

    nonisolated static func parseWindows(from list: [[String: Any]]) -> [MenuBarBlackoutWindow] {
        list.compactMap { info in
            guard let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsInfo) else { return nil }
            return MenuBarBlackoutWindow(
                bounds: bounds,
                layer: info[kCGWindowLayer as String] as? Int ?? 0,
                ownerPID: info[kCGWindowOwnerPID as String] as? pid_t ?? 0,
                alpha: info[kCGWindowAlpha as String] as? Double ?? 1,
                id: info[kCGWindowNumber as String] as? CGWindowID ?? 0
            )
        }
    }

    func subscribe(
        handler: @escaping @MainActor ([MenuBarBlackoutWindow]) -> Void
    ) -> SubscriptionToken {
        let id = nextSubscriberID
        nextSubscriberID += 1
        subscribers[id] = handler
        updateTimerCadence()
        return SubscriptionToken(id: id)
    }

    func unsubscribe(_ token: SubscriptionToken) {
        subscribers.removeValue(forKey: token.id)
        if subscribers.isEmpty {
            pendingCoalesceWork?.cancel()
            pendingCoalesceWork = nil
            refreshPendingAfterInFlight = false
            stopTimer()
        } else {
            updateTimerCadence()
        }
    }

    func setSystemAway(_ away: Bool) {
        guard isSystemAway != away else { return }
        isSystemAway = away
        if away {
            pendingCoalesceWork?.cancel()
            pendingCoalesceWork = nil
            refreshPendingAfterInFlight = false
            stopTimer()
        } else if !subscribers.isEmpty {
            updateTimerCadence()
            requestRefresh()
        }
    }

    func setFastPolling(
        reason: String,
        active: Bool,
        interval: TimeInterval? = nil
    ) {
        if active {
            let clamped = max(0.05, interval ?? Self.activePollInterval)
            if fastPollingReasons[reason] == clamped { return }
            fastPollingReasons[reason] = clamped
        } else {
            if fastPollingReasons.removeValue(forKey: reason) == nil { return }
        }
        updateTimerCadence()
    }

    func noteActivity(
        burstDuration: TimeInterval = defaultBurstDuration,
        immediate: Bool = false
    ) {
        guard !subscribers.isEmpty, !isSystemAway else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, burstDuration)
        if deadline > burstUntil {
            burstUntil = deadline
        }
        updateTimerCadence()
        if immediate {
            pendingCoalesceWork?.cancel()
            pendingCoalesceWork = nil
            performFetch()
        } else if pendingCoalesceWork == nil {
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingCoalesceWork = nil
                    self.performFetch()
                }
            }
            pendingCoalesceWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.eventCoalesceDelay, execute: work)
        }
    }

    func requestRefresh() {
        guard !subscribers.isEmpty, !isSystemAway else { return }
        pendingCoalesceWork?.cancel()
        pendingCoalesceWork = nil
        performFetch()
    }

    private func desiredInterval(now: TimeInterval) -> TimeInterval? {
        guard !subscribers.isEmpty, !isSystemAway else { return nil }
        let leaseMin = fastPollingReasons.values.min()
        if now < burstUntil || NSEvent.pressedMouseButtons != 0 {
            return min(leaseMin ?? Self.activePollInterval, Self.activePollInterval)
        }
        if let leaseMin {
            return leaseMin
        }
        return hasExternalWindowEvents ? Self.idleBackstopInterval : Self.fallbackPollInterval
    }

    private func updateTimerCadence() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let desired = desiredInterval(now: now) else {
            stopTimer()
            return
        }
        if activeTimerInterval == desired, timer != nil {
            return
        }
        stopTimer()
        let tolerance: TimeInterval
        if desired >= Self.idleBackstopInterval {
            tolerance = Self.idleBackstopTolerance
        } else if desired == Self.activePollInterval {
            tolerance = Self.activePollTolerance
        } else if desired == Self.fallbackPollInterval {
            tolerance = Self.fallbackPollTolerance
        } else {
            tolerance = min(desired * 0.2, 0.1)
        }
        let timer = Timer(timeInterval: desired, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.updateTimerCadence()
                guard !ScrollActivity.isScrolling else { return }
                self.performFetch()
            }
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
        self.activeTimerInterval = desired
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        activeTimerInterval = nil
    }

    private func performFetch() {
        guard !subscribers.isEmpty, !isSystemAway else { return }
        if pollInFlight {
            refreshPendingAfterInFlight = true
            return
        }
        pollInFlight = true
        let fetcher = snapshotFetcher
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let windows = fetcher()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pollInFlight = false
                    if !self.isSystemAway, !self.subscribers.isEmpty {
                        let handlers = Array(self.subscribers.values)
                        for handler in handlers {
                            handler(windows)
                        }
                    }
                    let rerun = self.refreshPendingAfterInFlight
                    self.refreshPendingAfterInFlight = false
                    if rerun, !self.isSystemAway, !self.subscribers.isEmpty {
                        self.performFetch()
                    } else {
                        self.updateTimerCadence()
                    }
                }
            }
        }
    }
}
