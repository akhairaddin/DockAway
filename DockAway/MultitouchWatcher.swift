import Foundation
import os

// Reads raw trackpad contacts from the private MultitouchSupport framework —
// the only way to know fingers are resting on the trackpad before any motion
// has happened. AppKit does not emit a gesture event until a swipe starts.
//
// Everything is resolved with dlopen/dlsym at runtime rather than linked at
// build time. If Apple moves the framework or renames a symbol, `start` fails,
// logs, and the app carries on without the feature instead of refusing to
// launch. That matters on a beta OS.
//
// This is private API. It is not reviewed, not documented, and not promised to
// exist in the next build of macOS.
final class MultitouchWatcher {

    typealias FingerCountHandler = (Int) -> Void
    typealias FourFingerMotionHandler = (FourFingerMotion) -> Void
    typealias HorizontalSwipeHandler = (HorizontalSwipe) -> Void

    enum FourFingerMotion {
        case horizontalLeft
        case horizontalRight
        case upward
        case downward
    }

    struct HorizontalSwipe: Equatable {
        enum Direction: Equatable {
            case left
            case right
        }

        let direction: Direction
        let fingerCount: Int
    }

    enum HorizontalSwipeEvaluation: Equatable {
        case pending
        case horizontal(HorizontalSwipe.Direction)
        case verticalCommitted
    }

    nonisolated static let horizontalSwipeThreshold: Float = 0.022
    nonisolated static let horizontalSwipeAxisDominance: Float = 1.5

    nonisolated static func evaluateHorizontalSwipe(deltaX: Float, deltaY: Float) -> HorizontalSwipeEvaluation {
        let absX = abs(deltaX)
        let absY = abs(deltaY)
        if absY >= horizontalSwipeThreshold && absY > absX {
            return .verticalCommitted
        }
        if absX >= horizontalSwipeThreshold && absX >= absY * horizontalSwipeAxisDominance {
            return .horizontal(deltaX < 0 ? .left : .right)
        }
        return .pending
    }

    private typealias MTDeviceRef = UnsafeMutableRawPointer
    private typealias MTContactCallback =
        @convention(c) (Int32, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32
    private typealias MTDeviceCreateDefaultFn = @convention(c) () -> MTDeviceRef?
    private typealias MTRegisterFn = @convention(c) (MTDeviceRef, MTContactCallback) -> Void
    private typealias MTDeviceStartFn = @convention(c) (MTDeviceRef, Int32) -> Void
    private typealias MTDeviceStopFn = @convention(c) (MTDeviceRef) -> Void
    private typealias MTDeviceReleaseFn = @convention(c) (MTDeviceRef) -> Void

    private(set) var isRunning = false
    private(set) var failureReason: String?
    // A missing trackpad is normal on mouse-only Macs. Only framework-level
    // failures should produce a user-facing degraded-support warning.
    private(set) var shouldWarnUser = false
    private var libHandle: UnsafeMutableRawPointer?
    private var device: MTDeviceRef?
    private var startedAt: TimeInterval?
    private var stopFn: MTDeviceStopFn?
    private var unregisterFn: MTRegisterFn?
    private var releaseFn: MTDeviceReleaseFn?

    private static let frameworkPath =
        "/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport"

    /// `MTDeviceStart` emits no frames until a finger touches the trackpad, so
    /// after a few 90–120 Hz scan periods with no frame we know zero fingers
    /// are resting on the trackpad (allowing external mouse clicks to pass
    /// immediately without waiting on a trackpad report).
    static let initialFrameGrace: TimeInterval = 0.05

    /// Resolves the live trackpad finger count from watcher state.
    nonisolated static func resolvedFingerCount(
        isRunning: Bool,
        liveCount: Int?,
        startedAt: TimeInterval?,
        now: TimeInterval
    ) -> Int? {
        guard isRunning else { return nil }
        if let liveCount { return liveCount }
        guard let startedAt, now - startedAt >= initialFrameGrace else { return nil }
        return 0
    }

    /// Most recent raw trackpad contact count observed by the multitouch
    /// callback, `0` once `initialFrameGrace` elapses after `start()` with no
    /// contact frames, or `nil` when stopped or still inside the initial grace.
    /// Read synchronously so click handlers never race queued main-thread work.
    var currentFingerCount: Int? {
        Self.resolvedFingerCount(
            isRunning: isRunning,
            liveCount: mtLiveFingerCountLock.withLock { $0 },
            startedAt: startedAt,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    func setReportsLowFingerCounts(_ enabled: Bool) {
        mtReportLowFingerCountsLock.withLock { state in
            if enabled && !state.enabled {
                state.needsResync = true
            } else if !enabled {
                state.needsResync = false
            }
            state.enabled = enabled
        }
    }

    func setWatchesHorizontalSwipe(_ enabled: Bool) {
        mtWatchHorizontalSwipeLock.withLock { $0 = enabled }
    }

    nonisolated static func shouldDispatchFingerCountChange(
        previous: Int32,
        current: Int32,
        gestureSequenceActive: Bool,
        reportLowFingerCounts: Bool
    ) -> Bool {
        reportLowFingerCounts || current >= 3 || previous >= 3 || (gestureSequenceActive && current == 0)
    }

    // Finger-count changes fire on contact. Once four contacts move far enough
    // to reject resting noise, their dominant direction is reported once.
    @discardableResult
    func start(
        onFingerCountChange handler: @escaping FingerCountHandler,
        onFourFingerMotion motionHandler: @escaping FourFingerMotionHandler,
        onHorizontalSwipe horizontalSwipeHandler: HorizontalSwipeHandler? = nil
    ) -> Bool {
        guard !isRunning else { return true }

        let lib: UnsafeMutableRawPointer
        if let existingHandle = libHandle {
            lib = existingHandle
        } else {
            guard let loadedHandle = dlopen(Self.frameworkPath, RTLD_LAZY) else {
                failureReason = "MultitouchSupport could not be loaded"
                shouldWarnUser = true
                dockAwayDebugLog("⚠️ MultitouchSupport: dlopen failed — feature disabled")
                return false
            }
            libHandle = loadedHandle
            lib = loadedHandle
        }

        guard
            let createSym   = dlsym(lib, "MTDeviceCreateDefault"),
            let registerSym = dlsym(lib, "MTRegisterContactFrameCallback"),
            let startSym    = dlsym(lib, "MTDeviceStart"),
            let stopSym     = dlsym(lib, "MTDeviceStop")
        else {
            failureReason = "MultitouchSupport symbols are unavailable"
            shouldWarnUser = true
            dockAwayDebugLog("⚠️ MultitouchSupport: symbols missing — feature disabled")
            return false
        }

        let createDevice = unsafeBitCast(createSym,   to: MTDeviceCreateDefaultFn.self)
        let registerCB   = unsafeBitCast(registerSym, to: MTRegisterFn.self)
        let startDevice  = unsafeBitCast(startSym,    to: MTDeviceStartFn.self)
        stopFn           = unsafeBitCast(stopSym,     to: MTDeviceStopFn.self)
        // Each start creates the device afresh, so each stop hands it back.
        unregisterFn = dlsym(lib, "MTUnregisterContactFrameCallback").map { unsafeBitCast($0, to: MTRegisterFn.self) }
        releaseFn = dlsym(lib, "MTDeviceRelease").map { unsafeBitCast($0, to: MTDeviceReleaseFn.self) }

        guard let dev = createDevice() else {
            failureReason = "No trackpad was found"
            shouldWarnUser = false
            dockAwayDebugLog("⚠️ MultitouchSupport: no trackpad found — feature disabled")
            return false
        }
        device = dev

        // A stop/resume can happen while fingers are still resting on the
        // trackpad. Force the first fresh frame through after every restart.
        mtLastFingerCount = -1
        mtLiveFingerCountLock.withLock { $0 = nil }
        mtGestureSequenceActive = false
        mtFourFingerOrigin = nil
        mtFourFingerMotionSent = false
        mtHorizontalSwipeOrigin = nil
        mtHorizontalSwipeResolved = false
        mtFingerHandler = handler
        mtMotionHandler = motionHandler
        mtHorizontalSwipeHandler = horizontalSwipeHandler
        registerCB(dev, mtContactCallback)
        startDevice(dev, 0)

        startedAt = ProcessInfo.processInfo.systemUptime
        isRunning = true
        failureReason = nil
        shouldWarnUser = false
        dockAwayDebugLog("✅ MultitouchSupport running — watching raw trackpad contacts")
        return true
    }

    func stop() {
        if let dev = device {
            unregisterFn?(dev, mtContactCallback)
            stopFn?(dev)
            releaseFn?(dev)
        }
        device = nil
        startedAt = nil
        mtLiveFingerCountLock.withLock { $0 = nil }
        mtFingerHandler = nil
        mtMotionHandler = nil
        mtHorizontalSwipeHandler = nil
        mtGestureSequenceActive = false
        mtFourFingerOrigin = nil
        mtFourFingerMotionSent = false
        mtHorizontalSwipeOrigin = nil
        mtHorizontalSwipeResolved = false
        isRunning = false
    }

    deinit {
        stop()
        if let libHandle {
            dlclose(libHandle)
        }
    }
}

// MARK: - C callback bridge
//
// A @convention(c) function pointer cannot capture context, so the callback has
// to route through file scope. It is invoked on MultitouchSupport's own thread
// at trackpad scan rate, so it computes only a four-contact centroid and hops
// to main when the count changes or a direction crosses the noise threshold.

private struct MTPoint {
    var x: Float
    var y: Float
}

private struct MTVector {
    var position: MTPoint
    var velocity: MTPoint
}

// Runtime layout used by MultitouchSupport's contact-frame callback. DockAway
// reads only `identifier` and `normalized.position`; the remaining fields
// preserve the native stride so each contact begins at the correct address.
private struct MTContact {
    var frame: Int32
    var timestamp: Double
    var identifier: Int32
    var state: Int32
    var unknown3: Int32
    var unknown4: Int32
    var normalized: MTVector
    var size: Float
    var zero1: Int32
    var angle: Float
    var majorAxis: Float
    var minorAxis: Float
    var millimeters: MTVector
    var zero2a: Int32
    var zero2b: Int32
    var unknown2: Float
}

private struct MTReportLowFingerCountsState {
    var enabled = false
    var needsResync = false
}

private var mtFingerHandler: MultitouchWatcher.FingerCountHandler?
private var mtMotionHandler: MultitouchWatcher.FourFingerMotionHandler?
private var mtHorizontalSwipeHandler: MultitouchWatcher.HorizontalSwipeHandler?
private var mtLastFingerCount: Int32 = -1
private var mtGestureSequenceActive = false
private let mtReportLowFingerCountsLock = OSAllocatedUnfairLock(initialState: MTReportLowFingerCountsState())
private let mtWatchHorizontalSwipeLock = OSAllocatedUnfairLock(initialState: false)
private let mtLiveFingerCountLock = OSAllocatedUnfairLock<Int?>(initialState: nil)
private var mtFourFingerOrigin: MTPoint?
private var mtFourFingerMotionSent = false
private var mtHorizontalSwipeOrigin: MTPoint?
private var mtHorizontalSwipeResolved = false
// 0.35% of the normalized trackpad surface: enough to reject resting noise,
// but early enough to hide before macOS visibly begins a Space transition.
private let mtMotionThreshold: Float = 0.0035
private let mtAmbiguousMotionThreshold: Float = 0.010
private let mtAxisDominance: Float = 1.35

private let mtContactCallback: @convention(c)
    (Int32, UnsafeMutableRawPointer?, Int32, Double, Int32) -> Int32 = {
        _, contactBytes, nFingers, _, _ in
        let countChanged = nFingers != mtLastFingerCount
        let hadGestureContact = mtLastFingerCount >= 3
        let hasGestureContact = nFingers >= 3
        var detectedMotion: MultitouchWatcher.FourFingerMotion?
        var detectedHorizontalSwipe: MultitouchWatcher.HorizontalSwipe?
        let (reportLowCounts, needsResync) = mtReportLowFingerCountsLock.withLock { state -> (Bool, Bool) in
            let resync = state.needsResync
            if resync { state.needsResync = false }
            return (state.enabled, resync)
        }
        let watchHorizontalSwipe = mtWatchHorizontalSwipeLock.withLock { $0 }

        // MultitouchSupport still delivers hardware frames, but after the
        // gesture direction is known—or while fewer than three fingers remain
        // unchanged—there is no useful work for DockAway to perform.
        let needsGestureTracking = hasGestureContact
            && (!mtFourFingerMotionSent || (watchHorizontalSwipe && !mtHorizontalSwipeResolved))
        if !countChanged,
           !needsResync,
           !needsGestureTracking {
            return 0
        }

        if countChanged {
            mtLiveFingerCountLock.withLock { $0 = Int(nFingers) }
        }

        if hasGestureContact, let contactBytes {
            let count = Int(nFingers)
            let contacts = contactBytes.assumingMemoryBound(to: MTContact.self)
            var x: Float = 0
            var y: Float = 0
            for index in 0..<count {
                x += contacts[index].normalized.position.x
                y += contacts[index].normalized.position.y
            }
            let centroid = MTPoint(x: x / Float(count), y: y / Float(count))

            if countChanged || mtFourFingerOrigin == nil {
                // Adding or removing a contact moves the centroid without a
                // gesture, so every stable finger-count begins a fresh sample.
                mtFourFingerOrigin = centroid
                // A finger joining, such as the fourth landing just after three
                // moved, makes a new gesture whose direction is reported too.
                if !hadGestureContact || nFingers > mtLastFingerCount {
                    mtFourFingerMotionSent = false
                }
            } else if !mtFourFingerMotionSent, let origin = mtFourFingerOrigin {
                let deltaX = centroid.x - origin.x
                let deltaY = centroid.y - origin.y
                let dominantDelta = max(abs(deltaX), abs(deltaY))
                let secondaryDelta = min(abs(deltaX), abs(deltaY))
                let hasClearAxis = dominantDelta >= secondaryDelta * mtAxisDominance
                let crossedThreshold = dominantDelta >= mtMotionThreshold
                    && (hasClearAxis || dominantDelta >= mtAmbiguousMotionThreshold)
                if crossedThreshold {
                    if abs(deltaX) > abs(deltaY) {
                        detectedMotion = deltaX < 0
                            ? .horizontalLeft
                            : .horizontalRight
                    } else {
                        detectedMotion = deltaY > 0 ? .upward : .downward
                    }
                    mtFourFingerMotionSent = true
                }
            }

            if countChanged || mtHorizontalSwipeOrigin == nil {
                mtHorizontalSwipeOrigin = centroid
                if !hadGestureContact || nFingers > mtLastFingerCount {
                    mtHorizontalSwipeResolved = false
                }
            } else if watchHorizontalSwipe && !mtHorizontalSwipeResolved, let origin = mtHorizontalSwipeOrigin {
                switch MultitouchWatcher.evaluateHorizontalSwipe(
                    deltaX: centroid.x - origin.x,
                    deltaY: centroid.y - origin.y
                ) {
                case .horizontal(let direction):
                    detectedHorizontalSwipe = MultitouchWatcher.HorizontalSwipe(
                        direction: direction,
                        fingerCount: count
                    )
                    mtHorizontalSwipeResolved = true
                case .verticalCommitted:
                    mtHorizontalSwipeResolved = true
                case .pending:
                    break
                }
            }
        } else {
            mtFourFingerOrigin = nil
            mtFourFingerMotionSent = false
            mtHorizontalSwipeOrigin = nil
            mtHorizontalSwipeResolved = false
        }

        let previousCount = mtLastFingerCount
        mtLastFingerCount = nFingers
        if nFingers >= 3 {
            mtGestureSequenceActive = true
        }
        // Also report three-finger Mission Control gestures and their release.
        let shouldDispatchCount = (countChanged || needsResync)
            && MultitouchWatcher.shouldDispatchFingerCountChange(
                previous: needsResync ? -1 : previousCount,
                current: nFingers,
                gestureSequenceActive: mtGestureSequenceActive,
                reportLowFingerCounts: reportLowCounts
            )
        if nFingers == 0 {
            mtGestureSequenceActive = false
        }
        if shouldDispatchCount {
            let count = Int(nFingers)
            DispatchQueue.main.async { mtFingerHandler?(count) }
        }
        if let detectedMotion {
            DispatchQueue.main.async { mtMotionHandler?(detectedMotion) }
        }
        if let detectedHorizontalSwipe {
            DispatchQueue.main.async { mtHorizontalSwipeHandler?(detectedHorizontalSwipe) }
        }
        return 0
    }
