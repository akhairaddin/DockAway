import AppKit
import QuartzCore

/// Cubic ease-in-out over 0...1; input outside that range is clamped.
nonisolated func easeInOutCubic(_ progress: Double) -> Double {
    let t = min(1, max(0, progress))
    return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
}

/// Sine ease-out over 0...1: starts responding immediately and glides smoothly
/// to rest without the front-loaded pop of steeper cubic curves.
nonisolated func easeOutSine(_ progress: Double) -> Double {
    let t = min(1, max(0, progress))
    return sin(t * .pi / 2)
}

/// Cubic ease-out over 0...1: quick to start, settling gently. Core
/// Animation's matching timing is `easeOutCubicTiming`.
nonisolated func easeOutCubic(_ progress: Double) -> Double {
    let t = min(1, max(0, progress))
    return 1 - pow(1 - t, 3)
}

let easeOutCubicTiming = CAMediaTimingFunction(controlPoints: 0.33, 1, 0.68, 1)

/// Core Animation's standard ease-in-ease-out curve (control points 0.42, 0,
/// 0.58, 1), for main-thread animations that must match one Core Animation
/// or `NSAnimationContext` runs with that timing.
nonisolated func easeInEaseOut(_ progress: Double) -> Double {
    let t = min(1, max(0, progress))
    // Solve x(s) = t on the Bézier curve, then return y(s).
    func bezier(_ s: Double, _ p1: Double, _ p2: Double) -> Double {
        let inverse = 1 - s
        return 3 * inverse * inverse * s * p1 + 3 * inverse * s * s * p2 + s * s * s
    }
    var low = 0.0, high = 1.0, s = t
    for _ in 0..<24 {
        s = (low + high) / 2
        if bezier(s, 0.42, 0.58) < t { low = s } else { high = s }
    }
    return bezier(s, 0, 1)
}

extension CAFrameRateRange {
    /// The full refresh rate of the display showing `view` (120 Hz on
    /// ProMotion), so animations are not held to 60 Hz.
    @MainActor static func fullRefresh(for view: NSView?) -> CAFrameRateRange {
        let maximum = Float(view?.window?.screen?.maximumFramesPerSecond
            ?? NSScreen.main?.maximumFramesPerSecond ?? 60)
        return CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
    }
}

/// An eased main-thread animation for geometry Core Animation cannot drive,
/// such as resizing menu-hosted views. It steps once per display refresh, in
/// sync with Core Animation, and keeps running during NSMenu event tracking.
/// `step` receives eased progress; the final call has `finished == true` and
/// progress 1. Call `invalidate()` to cancel early.
@MainActor
final class EasedAnimation: NSObject {
    private let startTime = CACurrentMediaTime()
    private let duration: TimeInterval
    private let curve: (Double) -> Double
    private let step: (_ progress: CGFloat, _ finished: Bool) -> Void
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var deadlineTimer: Timer?

    init(view: NSView, duration: TimeInterval, curve: @escaping (Double) -> Double = easeInOutCubic,
         step: @escaping (_ progress: CGFloat, _ finished: Bool) -> Void) {
        self.duration = duration
        self.curve = curve
        self.step = step
        super.init()
        guard view.window?.isVisible == true else {
            // An off-screen view has no display to synchronize with.
            fallbackTimer = Self.scheduledTimer(interval: 1.0 / 60.0, repeats: true) { [weak self] in
                self?.advance(to: CACurrentMediaTime())
            }
            return
        }
        let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
        link.preferredFrameRateRange = .fullRefresh(for: view)
        link.add(to: .main, forMode: .common)
        link.add(to: .main, forMode: .eventTracking)
        displayLink = link
        // A display link pauses if its window leaves the screen mid-animation.
        // Always land on the final frame on time.
        deadlineTimer = Self.scheduledTimer(interval: duration + 0.05, repeats: false) { [weak self] in
            self?.advance(to: CACurrentMediaTime())
        }
    }

    private static func scheduledTimer(interval: TimeInterval, repeats: Bool,
                                       _ block: @escaping @MainActor () -> Void) -> Timer {
        let timer = Timer(timeInterval: interval, repeats: repeats) { _ in
            MainActor.assumeIsolated { block() }
        }
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .eventTracking)
        return timer
    }

    func invalidate() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        deadlineTimer?.invalidate()
        deadlineTimer = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        // Position for the frame about to reach the screen, not the one
        // already there, so main-thread geometry matches Core Animation.
        advance(to: link.targetTimestamp)
    }

    private func advance(to time: CFTimeInterval) {
        guard displayLink != nil || fallbackTimer != nil else { return }
        // The owner may release this animation from inside its final step.
        withExtendedLifetime(self) {
            let rawProgress = min(max((time - startTime) / duration, 0), 1)
            let finished = rawProgress >= 1
            if finished { invalidate() }
            step(CGFloat(curve(rawProgress)), finished)
        }
    }
}

/// Damped harmonic oscillator scalar integrated with 4 substeps per frame for
/// smooth, velocity-preserving 120 Hz spring animations.
struct SpringScalar: Equatable {
    var value: CGFloat
    var velocity: CGFloat
    var target: CGFloat
    var stiffness: CGFloat
    var damping: CGFloat

    init(
        value: CGFloat,
        target: CGFloat? = nil,
        velocity: CGFloat = 0,
        stiffness: CGFloat = 320,
        damping: CGFloat = 25
    ) {
        self.value = value
        self.target = target ?? value
        self.velocity = velocity
        self.stiffness = stiffness
        self.damping = damping
    }

    var isSettled: Bool {
        abs(value - target) < 0.05 && abs(velocity) < 0.5
    }

    var isScaleSettled: Bool {
        abs(value - target) < 0.0005 && abs(velocity) < 0.005
    }

    mutating func step(dt: TimeInterval) {
        let clamped = CGFloat(min(max(dt, 0), 1.0 / 20.0))
        guard clamped > 0 else { return }
        let substeps = 4
        let h = clamped / CGFloat(substeps)
        for _ in 0..<substeps {
            let acceleration = -stiffness * (value - target) - damping * velocity
            velocity += acceleration * h
            value += velocity * h
        }
    }

    mutating func snapToTarget() {
        value = target
        velocity = 0
    }
}

/// Drives a per-frame callback at the display's full refresh rate (120 Hz on
/// ProMotion), falling back to a 60 Hz timer while off-screen. Stops
/// immediately when `onTick` returns `false`, leaving zero idle wakeups.
@MainActor
final class DisplayLinkDriver: NSObject {
    private let onTick: @MainActor (_ dt: TimeInterval) -> Bool
    private var displayLink: CADisplayLink?
    private var fallbackTimer: Timer?
    private var lastTimestamp: CFTimeInterval

    init(view: NSView, onTick: @escaping @MainActor (_ dt: TimeInterval) -> Bool) {
        self.onTick = onTick
        self.lastTimestamp = CACurrentMediaTime()
        super.init()
        if view.window?.isVisible == true {
            let link = view.displayLink(target: self, selector: #selector(displayLinkFired(_:)))
            link.preferredFrameRateRange = .fullRefresh(for: view)
            link.add(to: .main, forMode: .common)
            link.add(to: .main, forMode: .eventTracking)
            displayLink = link
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.advance(to: CACurrentMediaTime()) }
            }
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .eventTracking)
            fallbackTimer = timer
        }
    }

    func invalidate() {
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
    }

    @objc private func displayLinkFired(_ link: CADisplayLink) {
        advance(to: link.targetTimestamp)
    }

    private func advance(to time: CFTimeInterval) {
        guard displayLink != nil || fallbackTimer != nil else { return }
        let dt = min(max(time - lastTimestamp, 1.0 / 240.0), 1.0 / 20.0)
        lastTimestamp = time
        withExtendedLifetime(self) {
            if !onTick(dt) {
                invalidate()
            }
        }
    }
}
