import Cocoa
import IOKit.hid
import IOKit.hidsystem
import OSLog
import QuartzCore
import ServiceManagement
import Sparkle
import UniformTypeIdentifiers

// Debug builds keep the transition trace that makes Dock behavior easy to
// tune in Xcode, and mirror it to the unified log so it survives launches
// outside Xcode (`log show --predicate 'subsystem == "AK.DockAway"'`).
// Release builds compile the calls down to no-ops, including their
// interpolated-string work, so users do not pay for console logging.
@inline(__always)
func dockAwayDebugLog(_ message: @autoclosure () -> String) {
#if DEBUG
    let text = message()
    print(text)
    Logger(subsystem: "AK.DockAway", category: "Debug").notice("\(text, privacy: .public)")
#endif
}

/// Puts an all-desktops window back on every desktop. macOS takes a hidden
/// one off all but one when a full-screen desktop closes, and it would then
/// show only on that one.
func restoreWindowToEveryDesktop(_ window: NSWindow, _ name: String) {
    guard window.windowNumber > 0,
          DockAwayRestoreWindowToEverySpace(CGWindowID(window.windowNumber)) else { return }
    dockAwayDebugLog("🩹 \(name) was on one desktop only; put it back on every desktop")
}

private final class PulsingStatusDotView: NSView {
    private enum IndicatorState: Equatable {
        case active
        case inactive
        case warning
    }

    private let coreLayer = CALayer()
    private let pulseLayers = (0..<3).map { _ in CALayer() }
    private let animationDurationScale: CFTimeInterval = 1.25
    private var indicatorState: IndicatorState = .active
    /// Pausing lets the dot keep pulsing this long while it turns red, so the
    /// change reads as winding down rather than switching off.
    private static let pausePulseLinger: TimeInterval = 1
    /// Green fading to red, slower than the other color changes.
    private static let pauseColorDuration: CFTimeInterval = 0.8
    /// Resuming turns the dot green first, and its pulse follows this much
    /// later, once the color has settled.
    private static let resumePulseDelay: TimeInterval = 0.6
    /// A pulse waiting to stop after pausing, or to start after resuming.
    private var pendingPulseChange: DispatchWorkItem?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        for pulseLayer in pulseLayers {
            pulseLayer.backgroundColor = NSColor.clear.cgColor
            pulseLayer.borderWidth = 1
            pulseLayer.opacity = 0
            layer?.addSublayer(pulseLayer)
        }

        layer?.addSublayer(coreLayer)
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 18, height: 18)
    }

    override func layout() {
        super.layout()

        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        coreLayer.bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
        coreLayer.position = center
        coreLayer.cornerRadius = 2

        for pulseLayer in pulseLayers {
            pulseLayer.bounds = CGRect(x: 0, y: 0, width: 6, height: 6)
            pulseLayer.position = center
            pulseLayer.cornerRadius = 3
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePulseAnimation()
    }

    func setActive(_ active: Bool) {
        // Status text is refreshed frequently. If the activity state did not
        // change, leave the existing infinite pulse timeline untouched rather
        // than making the waves visibly restart from their first frame.
        setIndicatorState(active ? .active : .inactive)
    }

    func setWarning(_ warning: Bool, active: Bool) {
        setIndicatorState(warning ? .warning : (active ? .active : .inactive))
    }

    private func setIndicatorState(_ state: IndicatorState) {
        guard indicatorState != state else { return }

        let pausing = indicatorState == .active && state == .inactive
        let resuming = indicatorState != .active && state == .active
        indicatorState = state
        updateAppearance(animated: window != nil, pausing: pausing, resuming: resuming)
    }

    private func updateAppearance(animated: Bool = false, pausing: Bool = false, resuming: Bool = false) {
        let color: NSColor
        switch indicatorState {
        case .active:
            color = .systemGreen
        case .inactive:
            color = .systemRed
        case .warning:
            color = .systemYellow
        }
        let isActive = indicatorState == .active
        let pulseColor = color.withAlphaComponent(0.65)
        let animationDuration: CFTimeInterval = pausing
            ? Self.pauseColorDuration
            : 0.32 * animationDurationScale

        let previousBackgroundColor = coreLayer.presentation()?.backgroundColor ?? coreLayer.backgroundColor
        let previousShadowColor = coreLayer.presentation()?.shadowColor ?? coreLayer.shadowColor
        let previousShadowOpacity = coreLayer.presentation()?.shadowOpacity ?? coreLayer.shadowOpacity
        let previousShadowRadius = coreLayer.presentation()?.shadowRadius ?? coreLayer.shadowRadius
        let previousPulseColors = pulseLayers.map {
            $0.presentation()?.borderColor ?? $0.borderColor
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coreLayer.backgroundColor = color.cgColor
        coreLayer.shadowColor = color.cgColor
        coreLayer.shadowOpacity = isActive ? 0.9 : indicatorState == .warning ? 0.65 : 0.45
        coreLayer.shadowRadius = isActive ? 4 : indicatorState == .warning ? 3 : 2
        coreLayer.shadowOffset = .zero
        for pulseLayer in pulseLayers {
            pulseLayer.borderColor = pulseColor.cgColor
        }
        CATransaction.commit()

        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animate(
                coreLayer,
                keyPath: "backgroundColor",
                from: previousBackgroundColor,
                to: color.cgColor,
                duration: animationDuration
            )
            animate(
                coreLayer,
                keyPath: "shadowColor",
                from: previousShadowColor,
                to: color.cgColor,
                duration: animationDuration
            )
            animate(
                coreLayer,
                keyPath: "shadowOpacity",
                from: previousShadowOpacity,
                to: isActive ? Float(0.9) : indicatorState == .warning ? Float(0.65) : Float(0.45),
                duration: animationDuration
            )
            animate(
                coreLayer,
                keyPath: "shadowRadius",
                from: previousShadowRadius,
                to: isActive ? CGFloat(4) : indicatorState == .warning ? CGFloat(3) : CGFloat(2),
                duration: animationDuration
            )
            for (pulseLayer, previousColor) in zip(pulseLayers, previousPulseColors) {
                animate(
                    pulseLayer,
                    keyPath: "borderColor",
                    from: previousColor,
                    to: pulseColor.cgColor,
                    duration: animationDuration
                )
            }
        }

        updatePulseAnimation(animated: animated, lingering: pausing, delayed: resuming)
    }

    private func updatePulseAnimation(animated: Bool = false, lingering: Bool = false, delayed: Bool = false) {
        pendingPulseChange?.cancel()
        pendingPulseChange = nil
        if indicatorState != .active {
            if lingering, animated, window != nil,
               !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
               pulseLayers.contains(where: { $0.animation(forKey: "outwardPulse") != nil }) {
                let stop = DispatchWorkItem { [weak self] in
                    guard let self, self.indicatorState != .active else { return }
                    self.pendingPulseChange = nil
                    self.stopPulseAnimation(animated: self.window != nil, slowly: true)
                }
                pendingPulseChange = stop
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.pausePulseLinger, execute: stop)
                return
            }
            stopPulseAnimation(animated: animated)
            return
        }

        guard
            window != nil,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            for pulseLayer in pulseLayers {
                pulseLayer.removeAnimation(forKey: "outwardPulse")
                pulseLayer.removeAnimation(forKey: "pulseStop")
                pulseLayer.opacity = 0
            }
            return
        }

        // AppKit may notify us about the same window attachment more than once.
        // Preserve the shared phase of a healthy animation instead of resetting
        // all three waves.
        guard pulseLayers.contains(where: {
            $0.animation(forKey: "outwardPulse") == nil
        }) else { return }

        for pulseLayer in pulseLayers {
            pulseLayer.removeAnimation(forKey: "outwardPulse")
            pulseLayer.removeAnimation(forKey: "pulseStop")
            pulseLayer.opacity = 0
        }

        if delayed && animated {
            let start = DispatchWorkItem { [weak self] in
                guard let self, self.indicatorState == .active else { return }
                self.pendingPulseChange = nil
                self.updatePulseAnimation()
            }
            pendingPulseChange = start
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.resumePulseDelay, execute: start)
            return
        }

        let pulseDuration = 2.1 * animationDurationScale
        let waveInterval = pulseDuration / Double(pulseLayers.count)
        let timelineStart = CACurrentMediaTime()

        for (index, pulseLayer) in pulseLayers.enumerated() {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.9
            // 12 pt across at most, so the waves fade out before the title.
            scale.toValue = 2

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.58
            fade.toValue = 0

            let pulse = CAAnimationGroup()
            pulse.animations = [scale, fade]
            pulse.duration = pulseDuration
            pulse.beginTime = timelineStart + (Double(index) * waveInterval)
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeOut)
            pulseLayer.add(pulse, forKey: "outwardPulse")
        }
    }

    /// Fades out the pulse. Slowly, after pausing, the rings drift on
    /// outward as they fade, easing almost to a halt, like slow motion.
    private func stopPulseAnimation(animated: Bool, slowly: Bool = false) {
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        for pulseLayer in pulseLayers {
            let visibleOpacity = pulseLayer.presentation()?.opacity ?? pulseLayer.opacity
            let visibleTransform = pulseLayer.presentation()?.transform ?? pulseLayer.transform

            pulseLayer.removeAnimation(forKey: "outwardPulse")
            pulseLayer.removeAnimation(forKey: "pulseStop")

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pulseLayer.opacity = 0
            pulseLayer.transform = CATransform3DIdentity
            CATransaction.commit()

            guard shouldAnimate, visibleOpacity > 0.01 else { continue }

            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = visibleOpacity
            fade.toValue = 0

            let finishExpanding = CABasicAnimation(keyPath: "transform")
            finishExpanding.fromValue = visibleTransform
            let growth: CGFloat = slowly ? 1.3 : 1.12
            finishExpanding.toValue = CATransform3DScale(visibleTransform, growth, growth, 1)

            let stop = CAAnimationGroup()
            stop.animations = [fade, finishExpanding]
            stop.duration = slowly ? 1.4 : 0.24 * animationDurationScale
            stop.timingFunction = slowly
                ? CAMediaTimingFunction(controlPoints: 0.15, 0.7, 0.2, 1)
                : CAMediaTimingFunction(name: .easeOut)
            pulseLayer.add(stop, forKey: "pulseStop")
        }
    }

    private func animate(
        _ layer: CALayer,
        keyPath: String,
        from: Any?,
        to: Any,
        duration: CFTimeInterval
    ) {
        let transition = CABasicAnimation(keyPath: keyPath)
        transition.fromValue = from
        transition.toValue = to
        transition.duration = duration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: "statusTransition.\(keyPath)")
    }
}

private final class NonHitTestingImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

/// A circular button that brightens under the pointer, like the circular
/// controls in Control Center. Menus do not give buttons hover feedback, so
/// the button tracks the pointer itself and fades in a system fill.
private final class HoverHighlightButton: NSButton {
    var onHoverChange: ((Bool) -> Void)?
    private(set) var isHovered = false
    private var hoverArea: NSTrackingArea?
    private let hoverLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        hoverLayer.opacity = 0
        layer?.addSublayer(hoverLayer)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Keep the fill above any bezel layers AppKit adds during layout.
        if layer?.sublayers?.last !== hoverLayer {
            layer?.addSublayer(hoverLayer)
        }
        hoverLayer.frame = bounds
        hoverLayer.cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
        updateHoverColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateHoverColor()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
            owner: self
        )
        hoverArea = area
        addTrackingArea(area)
        let pointerInside = window.map {
            bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil))
        } ?? false
        setHovered(pointerInside, animated: false)
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true, animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false, animated: true)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Reopening the menu must not show a stale hover from last time.
        setHovered(false, animated: false)
    }

    private func setHovered(_ hovered: Bool, animated: Bool) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        CATransaction.begin()
        if animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            CATransaction.setAnimationDuration(0.15)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        hoverLayer.opacity = hovered ? 1 : 0
        CATransaction.commit()
        onHoverChange?(hovered)
    }

    private func updateHoverColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            hoverLayer.backgroundColor = NSColor.secondarySystemFill.cgColor
        }
    }
}

private final class PermissionAttentionRingView: NSView {
    private let ringLayers = (0..<2).map { _ in CAShapeLayer() }
    private var isEmitting = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = false

        for ringLayer in ringLayers {
            ringLayer.fillColor = NSColor.clear.cgColor
            ringLayer.strokeColor = NSColor.systemGreen.withAlphaComponent(0.68).cgColor
            ringLayer.lineWidth = 1.15
            ringLayer.opacity = 0
            layer?.addSublayer(ringLayer)
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for ringLayer in ringLayers {
            ringLayer.frame = bounds
            ringLayer.path = CGPath(
                ellipseIn: bounds.insetBy(dx: 4, dy: 4),
                transform: nil
            )
        }
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateEmissionAnimation()
    }

    func setEmitting(_ emitting: Bool) {
        guard isEmitting != emitting else { return }
        isEmitting = emitting
        updateEmissionAnimation()
    }

    private func updateEmissionAnimation() {
        guard
            isEmitting,
            window != nil,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else {
            for ringLayer in ringLayers {
                ringLayer.removeAnimation(forKey: "permissionAttentionRing")
                ringLayer.opacity = 0
            }
            return
        }

        guard ringLayers.contains(where: {
            $0.animation(forKey: "permissionAttentionRing") == nil
        }) else { return }

        let duration: CFTimeInterval = 2.4
        let interval = duration / Double(ringLayers.count)
        let timelineStart = CACurrentMediaTime()

        for (index, ringLayer) in ringLayers.enumerated() {
            ringLayer.removeAnimation(forKey: "permissionAttentionRing")
            ringLayer.opacity = 0

            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.82
            scale.toValue = 1.38

            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = [0, 0.52, 0]
            opacity.keyTimes = [0, 0.16, 1]

            let emission = CAAnimationGroup()
            emission.animations = [scale, opacity]
            emission.duration = duration
            emission.beginTime = timelineStart + (Double(index) * interval)
            emission.repeatCount = .infinity
            emission.timingFunction = CAMediaTimingFunction(name: .easeOut)
            emission.fillMode = .backwards
            ringLayer.add(emission, forKey: "permissionAttentionRing")
        }
    }
}

private final class DockAwayStatusView: NSView {
    private let contentView = NSView()
    private let statusDot = PulsingStatusDotView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let desktopLabel = NSTextField(labelWithString: "")
    private let titleRow = NSStackView()
    private let detailStack = NSStackView()
    private let labelStack = NSStackView()
    /// The title, app, and desktop lines share one leading edge, with the
    /// status dot in the margin before them, nearer the text than the edge.
    /// Its pulse grows to 12 pt across, ending clear of the text.
    private static let dotCenterInset: CGFloat = 11.5
    private static let textLeadingInset: CGFloat = 19
    private let permissionAttentionView = PermissionAttentionRingView(frame: .zero)
    private let pauseResumeImageView = NonHitTestingImageView()
    private var displayedActiveState: Bool?
    private var displayedWarning = false
    let pauseResumeButton = HoverHighlightButton()

    /// Cross-fades a label to the text set right after, rather than
    /// switching it all at once.
    private func fadeText(of label: NSTextField, if animated: Bool) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let layer = label.layer else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.25
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "textChange")
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        let backgroundView: NSView
        if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView()
            glassView.style = .regular
            // The menu's own corners, so the card's curve follows them.
            glassView.cornerRadius = 12
            glassView.contentView = contentView
            if #available(macOS 27.0, *) {
                glassView.effectIsInteractive = true
            }
            backgroundView = glassView
        } else {
            let visualEffectView = NSVisualEffectView()
            visualEffectView.material = .hudWindow
            visualEffectView.blendingMode = .withinWindow
            visualEffectView.state = .active
            visualEffectView.wantsLayer = true
            visualEffectView.layer?.cornerRadius = 8
            visualEffectView.layer?.borderWidth = 0.5
            visualEffectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            visualEffectView.layer?.shadowColor = NSColor.black.cgColor
            visualEffectView.layer?.shadowOpacity = 0.3
            visualEffectView.layer?.shadowRadius = 4
            visualEffectView.layer?.shadowOffset = .zero
            contentView.translatesAutoresizingMaskIntoConstraints = false
            visualEffectView.addSubview(contentView)
            NSLayoutConstraint.activate([
                contentView.leadingAnchor.constraint(equalTo: visualEffectView.leadingAnchor),
                contentView.trailingAnchor.constraint(equalTo: visualEffectView.trailingAnchor),
                contentView.topAnchor.constraint(equalTo: visualEffectView.topAnchor),
                contentView.bottomAnchor.constraint(equalTo: visualEffectView.bottomAnchor)
            ])
            backgroundView = visualEffectView
        }
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backgroundView)
        NSLayoutConstraint.activate([
            backgroundView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backgroundView.topAnchor.constraint(equalTo: topAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        statusDot.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .systemFont(ofSize: 10, weight: .regular)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail

        desktopLabel.font = .systemFont(ofSize: 9.5, weight: .regular)
        desktopLabel.textColor = .secondaryLabelColor
        desktopLabel.lineBreakMode = .byTruncatingTail
        // Layers of their own, so their text can fade when it changes.
        [titleLabel, detailLabel, desktopLabel].forEach { $0.wantsLayer = true }

        titleRow.translatesAutoresizingMaskIntoConstraints = false
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.addArrangedSubview(titleLabel)

        detailStack.translatesAutoresizingMaskIntoConstraints = false
        detailStack.orientation = .vertical
        detailStack.alignment = .leading
        detailStack.spacing = 1
        detailStack.addArrangedSubview(detailLabel)
        detailStack.addArrangedSubview(desktopLabel)

        labelStack.translatesAutoresizingMaskIntoConstraints = false
        labelStack.orientation = .vertical
        labelStack.alignment = .leading
        labelStack.spacing = 1
        labelStack.addArrangedSubview(titleRow)
        labelStack.addArrangedSubview(detailStack)

        pauseResumeButton.translatesAutoresizingMaskIntoConstraints = false
        pauseResumeButton.title = ""
        pauseResumeButton.imagePosition = .imageOnly
        pauseResumeButton.imageScaling = .scaleProportionallyDown
        pauseResumeButton.bezelStyle = .circular
        pauseResumeButton.setButtonType(.momentaryPushIn)
        pauseResumeButton.onHoverChange = { [weak self] _ in
            self?.updatePauseResumeTint()
        }

        pauseResumeImageView.translatesAutoresizingMaskIntoConstraints = false
        pauseResumeImageView.imageScaling = .scaleProportionallyDown
        permissionAttentionView.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(labelStack)
        contentView.addSubview(statusDot)
        contentView.addSubview(permissionAttentionView)
        contentView.addSubview(pauseResumeButton)
        contentView.addSubview(pauseResumeImageView)

        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 18),
            statusDot.heightAnchor.constraint(equalToConstant: 18),
            statusDot.centerXAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.dotCenterInset),
            statusDot.centerYAnchor.constraint(equalTo: titleRow.centerYAnchor),
            // As tall as the dot, so the lines keep their spacing.
            titleRow.heightAnchor.constraint(equalToConstant: 18),

            labelStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Self.textLeadingInset),
            labelStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            labelStack.trailingAnchor.constraint(lessThanOrEqualTo: pauseResumeButton.leadingAnchor, constant: -6),

            titleRow.trailingAnchor.constraint(lessThanOrEqualTo: labelStack.trailingAnchor),
            detailStack.trailingAnchor.constraint(lessThanOrEqualTo: labelStack.trailingAnchor),

            pauseResumeButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -8),
            pauseResumeButton.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            pauseResumeButton.widthAnchor.constraint(equalToConstant: 22),
            pauseResumeButton.heightAnchor.constraint(equalToConstant: 22),

            permissionAttentionView.centerXAnchor.constraint(equalTo: pauseResumeButton.centerXAnchor),
            permissionAttentionView.centerYAnchor.constraint(equalTo: pauseResumeButton.centerYAnchor),
            permissionAttentionView.widthAnchor.constraint(equalToConstant: 34),
            permissionAttentionView.heightAnchor.constraint(equalToConstant: 34),

            pauseResumeImageView.centerXAnchor.constraint(equalTo: pauseResumeButton.centerXAnchor),
            pauseResumeImageView.centerYAnchor.constraint(equalTo: pauseResumeButton.centerYAnchor),
            pauseResumeImageView.widthAnchor.constraint(equalToConstant: 12),
            pauseResumeImageView.heightAnchor.constraint(equalToConstant: 12)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(
        active: Bool,
        status: String,
        desktopStatus: String? = nil,
        activeTitle: String = "DockAway: Active",
        inactiveTitle: String = "DockAway: Paused",
        inactiveDetail: String = "App: ?",
        inactiveActionTitle: String = "Resume DockAway",
        warning: Bool = false,
        warningTitle: String = "No Multitouch Support:",
        warningDetail: String = "4-finger gestures off",
        warningActionTitle: String = "Retry Gesture Support"
    ) {
        let title = warning
            ? warningTitle
            : active ? activeTitle : inactiveTitle
        let isOnDesktop = status == "Desktop"
        // Without DockAway watching, which desktop is showing isn't known.
        let unknownDesktop = "Desktop: ? of ?"

        let detail: String
        if warning {
            detail = warningDetail
        } else if !active {
            detail = inactiveDetail
        } else if isOnDesktop {
            detail = desktopStatus ?? unknownDesktop
        } else {
            detail = "App: \(status)"
        }

        let desktopText: String
        if !active {
            desktopText = unknownDesktop
        } else if isOnDesktop && !warning {
            desktopText = "" // The line above names the desktop already.
        } else {
            desktopText = desktopStatus ?? (warning ? "" : unknownDesktop)
        }
        // On a desktop the header has two lines, and the menu item shrinks.
        let desktopLine = desktopText

        let permissionRequired = !active
            && !warning
            && inactiveTitle == "Permission Required"

        permissionAttentionView.setEmitting(permissionRequired)

        guard displayedActiveState != active
            || titleLabel.stringValue != title
            || detailLabel.stringValue != detail
            || desktopLabel.stringValue != desktopLine
        else { return }

        let previousActiveState = displayedActiveState
        displayedActiveState = active
        statusDot.setWarning(warning, active: active)
        // The first text appears as is; after that, each line fades over.
        let fades = previousActiveState != nil && window != nil
        let titleColor: NSColor = active || warning || inactiveTitle == "Permission Required"
            ? .labelColor
            : .secondaryLabelColor
        if titleLabel.stringValue != title || titleLabel.textColor != titleColor {
            fadeText(of: titleLabel, if: fades)
            titleLabel.stringValue = title
            titleLabel.textColor = titleColor
        }
        if detailLabel.stringValue != detail {
            fadeText(of: detailLabel, if: fades)
            detailLabel.stringValue = detail
        }
        if desktopLabel.stringValue != desktopLine {
            fadeText(of: desktopLabel, if: fades)
            desktopLabel.stringValue = desktopLine
        }
        desktopLabel.isHidden = desktopLine.isEmpty

        let actionTitle = warning
            ? warningActionTitle
            : active ? "Pause DockAway" : inactiveActionTitle
        let symbolName = active && !warning ? "pause.fill" : "play.fill"
        let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        let symbolImage = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: actionTitle
        )?.withSymbolConfiguration(symbolConfiguration)

        if let symbolImage {
            let shouldAnimate = previousActiveState.map { $0 != active } ?? false
            if shouldAnimate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                pauseResumeImageView.setSymbolImage(symbolImage, contentTransition: .replace)
            } else {
                pauseResumeImageView.image = symbolImage
            }
        }
        displayedActiveState = active
        displayedWarning = warning
        updatePauseResumeTint()
        pauseResumeButton.toolTip = actionTitle
        pauseResumeButton.setAccessibilityLabel(pauseResumeButton.toolTip ?? "Toggle DockAway")
    }

    /// How much shorter the header is without its third line.
    var hiddenLineHeight: CGFloat {
        guard desktopLabel.isHidden, let font = desktopLabel.font else { return 0 }
        return ceil(NSLayoutManager().defaultLineHeight(for: font)) + detailStack.spacing
    }

    /// The pause glyph rests at secondary emphasis and rises to full emphasis
    /// under the pointer. The resume glyph stays green in both states.
    private func updatePauseResumeTint() {
        let showsPause = displayedActiveState == true && !displayedWarning
        pauseResumeImageView.contentTintColor = showsPause
            ? (pauseResumeButton.isHovered ? .labelColor : .secondaryLabelColor)
            : .systemGreen
    }
}

private final class DockSliderTrackAccentView: NSView {
    override var isFlipped: Bool { true }
    weak var slider: DockSettingSlider?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        guard let slider, let sliderCell = slider.cell as? NSSliderCell else { return }
        let trackRect = sliderCell.barRect(flipped: slider.isFlipped)
        let knobRect = sliderCell.knobRect(flipped: slider.isFlipped)

        let fillWidth: CGFloat
        if slider.doubleValue <= slider.minValue {
            fillWidth = 0
        } else if slider.doubleValue >= slider.maxValue {
            fillWidth = trackRect.width
        } else {
            fillWidth = max(0, knobRect.midX - trackRect.minX)
        }

        if fillWidth > 0 {
            let fillRect = NSRect(x: trackRect.minX, y: trackRect.minY, width: fillWidth, height: trackRect.height)
            let radius = trackRect.height / 2
            let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let baseColor = slider.isEnabled
                ? NSColor.systemBlue
                : NSColor.systemBlue.withAlphaComponent(0.4)

            let accentColor: NSColor
            if let rgb = baseColor.usingColorSpace(.deviceRGB) {
                if isDark {
                    let alpha: CGFloat = 0.14
                    let r = max(0, min(1, (rgb.redComponent - alpha) / (1 - alpha)))
                    let g = max(0, min(1, (rgb.greenComponent - alpha) / (1 - alpha)))
                    let b = max(0, min(1, (rgb.blueComponent - alpha) / (1 - alpha)))
                    accentColor = NSColor(deviceRed: r, green: g, blue: b, alpha: rgb.alphaComponent)
                } else {
                    let alpha: CGFloat = 0.14
                    let r = max(0, min(1, rgb.redComponent / (1 - alpha)))
                    let g = max(0, min(1, rgb.greenComponent / (1 - alpha)))
                    let b = max(0, min(1, rgb.blueComponent / (1 - alpha)))
                    accentColor = NSColor(deviceRed: r, green: g, blue: b, alpha: rgb.alphaComponent)
                }
            } else {
                accentColor = baseColor
            }

            accentColor.setFill()
            fillPath.fill()
        }

        let knobTravelStart = trackRect.minX + sliderCell.knobThickness / 2
        let knobTravelWidth = max(0, trackRect.width - sliderCell.knobThickness)
        let knobTravelEnd = knobTravelStart + knobTravelWidth

        // Endpoint label dots (positioned between track and endpoint labels, matching stock macOS)
        let dotRadius: CGFloat = 1.0
        let dotCenterY = trackRect.maxY + 4.0
        NSColor.tertiaryLabelColor.setFill()
        for cx in [knobTravelStart, knobTravelEnd] {
            if abs(knobRect.midX - cx) <= (sliderCell.knobThickness / 2 - 1.0) {
                continue
            }
            let dotRect = NSRect(
                x: cx - dotRadius,
                y: dotCenterY - dotRadius,
                width: dotRadius * 2,
                height: dotRadius * 2
            )
            NSBezierPath(ovalIn: dotRect).fill()
        }

        let markerRadius: CGFloat = 1.6

        for pos in slider.snapMarkerPositions {
            let cx = knobTravelStart + knobTravelWidth * CGFloat(pos)
            let cy = trackRect.midY

            // Hide checkpoint if covered by the knob pill
            if abs(cx - knobRect.midX) <= (sliderCell.knobThickness / 2 - 1.0) {
                continue
            }

            let markerRect = NSRect(
                x: cx - markerRadius,
                y: cy - markerRadius,
                width: markerRadius * 2,
                height: markerRadius * 2
            )

            if fillWidth > 0 && cx <= knobRect.midX {
                NSColor.white.withAlphaComponent(0.85).setFill()
                NSBezierPath(ovalIn: markerRect).fill()
            } else {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let markerColor = isDark
                    ? NSColor.white.withAlphaComponent(0.45)
                    : NSColor.black.withAlphaComponent(0.30)
                markerColor.setFill()
                NSBezierPath(ovalIn: markerRect).fill()
            }
        }
    }
}

private final class DockSettingSlider: NSSlider {
    private let trackAccentView = DockSliderTrackAccentView()

    override var doubleValue: Double {
        didSet {
            trackAccentView.needsDisplay = true
            suppressNativeTrackFill()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupTrackAccentView()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupTrackAccentView()
    }

    convenience init(
        value: Double,
        minValue: Double,
        maxValue: Double,
        target: Any?,
        action: Selector?
    ) {
        self.init(frame: .zero)
        self.minValue = minValue
        self.maxValue = maxValue
        self.doubleValue = value
        self.target = target as AnyObject?
        self.action = action
    }

    private func setupTrackAccentView() {
        trackAccentView.slider = self
        trackAccentView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trackAccentView, positioned: .below, relativeTo: nil)
        NSLayoutConstraint.activate([
            trackAccentView.leadingAnchor.constraint(equalTo: leadingAnchor),
            trackAccentView.trailingAnchor.constraint(equalTo: trailingAnchor),
            trackAccentView.topAnchor.constraint(equalTo: topAnchor),
            trackAccentView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 6)
        ])
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        suppressNativeTrackFill()
        DispatchQueue.main.async { [weak self] in
            self?.suppressNativeTrackFill()
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        suppressNativeTrackFill()
        DispatchQueue.main.async { [weak self] in
            self?.suppressNativeTrackFill()
        }
    }

    override func layout() {
        super.layout()
        suppressNativeTrackFill()
    }

    private func suppressNativeTrackFill() {
        guard let root = layer else { return }
        func hideIn(_ layer: CALayer) {
            if let sublayers = layer.sublayers, sublayers.count == 3 {
                let h0 = sublayers[0].bounds.height
                let h1 = sublayers[1].bounds.height
                let h2 = sublayers[2].bounds.height
                if abs(h0 - 6.0) < 1.0 && abs(h1 - 6.0) < 1.0 && abs(h2 - 6.0) < 1.0 {
                    if !sublayers[1].isHidden {
                        sublayers[1].isHidden = true
                        sublayers[1].opacity = 0
                    }
                    if !sublayers[2].isHidden {
                        sublayers[2].isHidden = true
                        sublayers[2].opacity = 0
                    }
                    return
                }
            }
            for sub in layer.sublayers ?? [] {
                hideIn(sub)
            }
        }
        hideIn(root)
    }

    var commitHandler: ((Double) -> Void)?
    var interactionChangedHandler: ((Bool) -> Void)?
    var snapMarkerPositions: [Double] = [0.25, 0.50, 0.75]
    var snapMarkerValues: [Double] {
        get {
            snapMarkerPositions.map { minValue + (maxValue - minValue) * $0 }
        }
        set {
            guard maxValue > minValue else { return }
            snapMarkerPositions = newValue.map { ($0 - minValue) / (maxValue - minValue) }
        }
    }
    private var endpointHapticDistance: Double { (maxValue - minValue) * 0.01 }
    private var baseMarkerSnapEntryDistance: Double { (maxValue - minValue) * 0.0225 }
    private var baseMarkerSnapReleaseDistance: Double { (maxValue - minValue) * 0.0325 }
    private let minimumHapticInterval: CFTimeInterval = 0.05
    private var previousDragValue: Double?
    private var snappedMarkerValue: Double?
    private var pendingHapticCount = 0
    private var hapticDrainTimer: Timer?
    private var lastHapticTime: CFTimeInterval = -Double.greatestFiniteMagnitude
    private(set) var isDragging = false

    private func setInteractionActive(_ active: Bool) {
        interactionChangedHandler?(active)
    }

    override func mouseDown(with event: NSEvent) {
        resetHapticQueue()
        isDragging = true
        trackAccentView.needsDisplay = true
        previousDragValue = doubleValue
        snappedMarkerValue = nil
        setInteractionActive(true)
        super.mouseDown(with: event)
        if let previousDragValue {
            applyMarkerSnap()
            performMarkerHapticsIfNeeded(from: previousDragValue, to: doubleValue)
        }
        setInteractionActive(false)
        isDragging = false
        previousDragValue = nil
        snappedMarkerValue = nil
        trackAccentView.needsDisplay = true
        commitHandler?(doubleValue)
    }

    override func sendAction(_ action: Selector?, to target: Any?) -> Bool {
        suppressNativeTrackFill()
        if isDragging {
            if let previousDragValue {
                applyMarkerSnap()
                performMarkerHapticsIfNeeded(from: previousDragValue, to: doubleValue)
                self.previousDragValue = doubleValue
            }
            trackAccentView.needsDisplay = true
        }
        return super.sendAction(action, to: target)
    }

    override func keyDown(with event: NSEvent) {
        let previousValue = doubleValue
        setInteractionActive(true)
        super.keyDown(with: event)
        setInteractionActive(false)
        if doubleValue != previousValue {
            trackAccentView.needsDisplay = true
            commitHandler?(doubleValue)
        }
    }

    private func applyMarkerSnap() {
        let rawValue = doubleValue
        if let snappedMarkerValue {
            if abs(rawValue - snappedMarkerValue) <= markerSnapReleaseDistance(
                for: snappedMarkerValue
            ) {
                doubleValue = snappedMarkerValue
                return
            }
            self.snappedMarkerValue = nil
        }

        guard let nearestMarker = snapMarkerValues.min(by: {
            abs(rawValue - $0) < abs(rawValue - $1)
        }), abs(rawValue - nearestMarker) <= markerSnapEntryDistance(
            for: nearestMarker
        ) else {
            return
        }
        snappedMarkerValue = nearestMarker
        doubleValue = nearestMarker
    }

    private func markerSnapEntryDistance(for marker: Double) -> Double {
        min(baseMarkerSnapEntryDistance, nearestCheckpointDistance(to: marker) * 0.25)
    }

    private func markerSnapReleaseDistance(for marker: Double) -> Double {
        min(baseMarkerSnapReleaseDistance, nearestCheckpointDistance(to: marker) * 0.45)
    }

    private func nearestCheckpointDistance(to marker: Double) -> Double {
        let neighboringValues = [minValue, maxValue] + snapMarkerValues.filter {
            abs($0 - marker) > Double.ulpOfOne
        }
        return neighboringValues.map { abs($0 - marker) }.min()
            ?? (maxValue - minValue)
    }

    private func performMarkerHapticsIfNeeded(from previousValue: Double, to currentValue: Double) {
        guard previousValue != currentValue else { return }

        let crossedInteriorMarkers = snapMarkerValues.filter { marker in
            (previousValue < marker && currentValue >= marker)
                || (previousValue > marker && currentValue <= marker)
        }
        let enteredMinimumEndpoint = previousValue > minValue + endpointHapticDistance
            && currentValue <= minValue + endpointHapticDistance
        let enteredMaximumEndpoint = previousValue < maxValue - endpointHapticDistance
            && currentValue >= maxValue - endpointHapticDistance

        let orderedMarkers = currentValue > previousValue
            ? crossedInteriorMarkers.sorted()
                + (enteredMaximumEndpoint ? [maxValue] : [])
            : (enteredMinimumEndpoint ? [minValue] : [])
                + crossedInteriorMarkers.sorted(by: >)
        enqueueHaptics(orderedMarkers.count)
    }

    private func enqueueHaptics(_ count: Int) {
        guard count > 0 else { return }
        pendingHapticCount += count

        let elapsed = CACurrentMediaTime() - lastHapticTime
        if pendingHapticCount > 0, elapsed >= minimumHapticInterval {
            pendingHapticCount -= 1
            emitHaptic()
        }
        scheduleHapticDrainIfNeeded()
    }

    private func emitHaptic() {
        lastHapticTime = CACurrentMediaTime()

        NSHapticFeedbackManager.defaultPerformer.perform(
            .levelChange,
            performanceTime: .now
        )
    }

    private func scheduleHapticDrainIfNeeded() {
        guard pendingHapticCount > 0, hapticDrainTimer == nil else { return }

        let elapsed = CACurrentMediaTime() - lastHapticTime
        let delay = max(0.001, minimumHapticInterval - elapsed)
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] timer in
            guard let self, self.hapticDrainTimer === timer else {
                timer.invalidate()
                return
            }
            self.hapticDrainTimer = nil
            guard self.pendingHapticCount > 0 else { return }
            self.pendingHapticCount -= 1
            self.emitHaptic()
            self.scheduleHapticDrainIfNeeded()
        }
        hapticDrainTimer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .common)
    }

    private func resetHapticQueue() {
        hapticDrainTimer?.invalidate()
        hapticDrainTimer = nil
        pendingHapticCount = 0
        lastHapticTime = -Double.greatestFiniteMagnitude
    }
}

private final class DockSettingSliderView: NSView {
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { frame.size }

    let slider = DockSettingSlider(
        value: 50,
        minValue: 0,
        maxValue: 100,
        target: nil,
        action: nil
    )
    private let titleLabel: NSTextField
    private let leadingLabel: NSTextField
    private let trailingLabel: NSTextField
    private let valueLabel = NSTextField(labelWithString: "macOS Default")
    private(set) var helpButton: DockSettingHelpButton?
    var helpControl: NSView? { helpButton }

    init(
        title: String,
        leadingTitle: String,
        trailingTitle: String,
        accessibilityLabel: String,
        accessibilityHelp: String,
        width: CGFloat = 240,
        helpHeading: String? = nil,
        helpTextProvider: (() -> String)? = nil
    ) {
        titleLabel = NSTextField(labelWithString: title)
        leadingLabel = NSTextField(labelWithString: leadingTitle)
        trailingLabel = NSTextField(labelWithString: trailingTitle)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 66))
        autoresizingMask = [.width]

        titleLabel.font = .menuFont(ofSize: 0)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        // The ends mark the scale, quieter than the value between them.
        for label in [leadingLabel, trailingLabel] {
            label.font = .systemFont(ofSize: 10)
            label.textColor = .secondaryLabelColor
            label.setContentHuggingPriority(.required, for: .vertical)
            label.setContentCompressionResistancePriority(.required, for: .vertical)
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        trailingLabel.alignment = .right

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .center
        valueLabel.setContentHuggingPriority(.required, for: .vertical)
        valueLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        slider.minValue = 0
        slider.maxValue = 100
        slider.doubleValue = 50
        slider.controlSize = .regular
        slider.isContinuous = true
        slider.numberOfTickMarks = 0
        slider.trackFillColor = .systemBlue
        if #available(macOS 26.0, *) {
            // Ask the native renderer to show the accent-colored track even
            // in a menu, without replacing the interactive glass knob.
            slider.tintProminence = .primary
        }
        slider.setAccessibilityLabel(accessibilityLabel)
        slider.setAccessibilityHelp(accessibilityHelp)
        slider.interactionChangedHandler = { [weak self] active in
            self?.setInteractionAppearance(active)
        }
        slider.setContentHuggingPriority(.required, for: .vertical)
        slider.setContentCompressionResistancePriority(.required, for: .vertical)
        slider.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(slider)
        addSubview(leadingLabel)
        addSubview(valueLabel)
        addSubview(trailingLabel)

        let leadingInset: CGFloat = 20
        // At the far end the knob sits centered under the help button.
        let trailingInset: CGFloat = -10.5
        let helpTrailingInset: CGFloat = -12

        var constraints: [NSLayoutConstraint] = [
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: trailingInset),
            slider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),

            leadingLabel.leadingAnchor.constraint(equalTo: slider.leadingAnchor),
            leadingLabel.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 4),

            trailingLabel.trailingAnchor.constraint(equalTo: slider.trailingAnchor),
            trailingLabel.centerYAnchor.constraint(equalTo: leadingLabel.centerYAnchor),

            valueLabel.centerXAnchor.constraint(equalTo: slider.centerXAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: leadingLabel.centerYAnchor),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingLabel.trailingAnchor, constant: 4),
            valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingLabel.leadingAnchor, constant: -4)
        ]

        let bottomConstraint = leadingLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        bottomConstraint.priority = .defaultLow
        constraints.append(bottomConstraint)

        if let helpTextProvider {
            let button = DockSettingHelpButton(
                heading: helpHeading ?? title,
                textProvider: helpTextProvider
            )
            self.helpButton = button
            super.toolTip = nil
            slider.toolTip = nil
            addSubview(button)
            constraints.append(contentsOf: [
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: helpTrailingInset),
                button.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
                button.widthAnchor.constraint(equalToConstant: 16),
                button.heightAnchor.constraint(equalToConstant: 16),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: button.leadingAnchor, constant: -8)
            ])
        } else {
            constraints.append(titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: trailingInset))
        }

        NSLayoutConstraint.activate(constraints)

        setInteractionAppearance(false)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var toolTip: String? {
        get {
            if helpButton != nil { return nil }
            return super.toolTip
        }
        set {
            if helpButton != nil {
                super.toolTip = nil
                slider.toolTip = nil
            } else {
                super.toolTip = newValue
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        if let helpButton, helpButton.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return helpButton
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if let helpButton, helpButton.frame.insetBy(dx: -4, dy: -4).contains(localPoint) {
            helpButton.performHelpAction(self)
            return
        }
    }

    func setPercentage(_ percentage: Double, usesSystemDefault: Bool) {
        let roundedPercentage = min(100, max(0, percentage.rounded()))
        slider.doubleValue = roundedPercentage
        slider.needsDisplay = true
        valueLabel.stringValue = usesSystemDefault
            ? "macOS Default"
            : "\(Int(roundedPercentage))%"
    }

    func setValue(_ value: Double, displayText: String) {
        if !slider.isDragging {
            slider.doubleValue = min(slider.maxValue, max(slider.minValue, value))
            slider.needsDisplay = true
        }
        valueLabel.stringValue = displayText
    }

    private func setInteractionAppearance(_ active: Bool) {
        valueLabel.textColor = .labelColor
    }
}

private final class PillPaddingSlidersView: NSView {
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { frame.size }

    let slider = DockSettingSlider(
        value: 8,
        minValue: 0,
        maxValue: 24,
        target: nil,
        action: nil
    )
    var horizontalSlider: DockSettingSlider { slider }

    private let titleLabel = NSTextField(labelWithString: "Pill Padding")
    private let valueLabel = NSTextField(labelWithString: "8 pt")
    private let leadingLabel = NSTextField(labelWithString: "Compact")
    private let trailingLabel = NSTextField(labelWithString: "Spacious")
    private(set) var helpButton: DockSettingHelpButton?
    var helpControl: NSView? { helpButton }

    init(width: CGFloat = 280) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 66))
        autoresizingMask = [.width]

        titleLabel.font = .menuFont(ofSize: 0)
        titleLabel.textColor = .labelColor
        titleLabel.setContentHuggingPriority(.required, for: .vertical)
        titleLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        for label in [leadingLabel, trailingLabel] {
            label.font = .systemFont(ofSize: 9.5)
            label.textColor = .secondaryLabelColor
            label.setContentHuggingPriority(.required, for: .vertical)
            label.setContentCompressionResistancePriority(.required, for: .vertical)
            label.translatesAutoresizingMaskIntoConstraints = false
        }
        trailingLabel.alignment = .right

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        valueLabel.textColor = .labelColor
        valueLabel.alignment = .center
        valueLabel.setContentHuggingPriority(.required, for: .vertical)
        valueLabel.setContentCompressionResistancePriority(.required, for: .vertical)
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        slider.controlSize = .regular
        slider.isContinuous = true
        slider.numberOfTickMarks = 0
        slider.trackFillColor = .systemBlue
        if #available(macOS 26.0, *) {
            slider.tintProminence = .primary
        }
        slider.setContentHuggingPriority(.required, for: .vertical)
        slider.setContentCompressionResistancePriority(.required, for: .vertical)
        slider.translatesAutoresizingMaskIntoConstraints = false

        slider.minValue = 0
        slider.maxValue = 24
        slider.doubleValue = 8
        slider.snapMarkerValues = [8.0]
        slider.setAccessibilityLabel("Pill padding")
        slider.setAccessibilityHelp("Adjust padding inside the pill. Default is 8 points.")

        let help = DockSettingHelpButton(
            heading: "Pill Padding",
            textProvider: {
                "Fine-tunes the inner horizontal spacing inside the pill capsule.\n\n• Controls spacing to the left and right of the numbers.\n• Default padding is 8 pt."
            }
        )
        self.helpButton = help

        addSubview(titleLabel)
        addSubview(help)
        addSubview(slider)
        addSubview(leadingLabel)
        addSubview(valueLabel)
        addSubview(trailingLabel)

        let leadingInset: CGFloat = 20
        let helpTrailingInset: CGFloat = -12

        var constraints: [NSLayoutConstraint] = [
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: help.leadingAnchor, constant: -8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            help.trailingAnchor.constraint(equalTo: trailingAnchor, constant: helpTrailingInset),
            help.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            help.widthAnchor.constraint(equalToConstant: 16),
            help.heightAnchor.constraint(equalToConstant: 16),

            slider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10.5),
            slider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),

            leadingLabel.leadingAnchor.constraint(equalTo: slider.leadingAnchor),
            leadingLabel.topAnchor.constraint(equalTo: slider.bottomAnchor, constant: 4),

            trailingLabel.trailingAnchor.constraint(equalTo: slider.trailingAnchor),
            trailingLabel.centerYAnchor.constraint(equalTo: leadingLabel.centerYAnchor),

            valueLabel.centerXAnchor.constraint(equalTo: slider.centerXAnchor),
            valueLabel.centerYAnchor.constraint(equalTo: leadingLabel.centerYAnchor),
            valueLabel.leadingAnchor.constraint(greaterThanOrEqualTo: leadingLabel.trailingAnchor, constant: 4),
            valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingLabel.leadingAnchor, constant: -4)
        ]

        let bottomConstraint = leadingLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        bottomConstraint.priority = .defaultLow
        constraints.append(bottomConstraint)

        NSLayoutConstraint.activate(constraints)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var toolTip: String? {
        get {
            if helpButton != nil { return nil }
            return super.toolTip
        }
        set {
            if helpButton != nil {
                super.toolTip = nil
                slider.toolTip = nil
            } else {
                super.toolTip = newValue
            }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = superview != nil ? convert(point, from: superview) : point
        if let helpButton, helpButton.frame.insetBy(dx: -4, dy: -4).contains(local) {
            return helpButton
        }
        return super.hitTest(point)
    }

    override func mouseDown(with event: NSEvent) {
        let localPoint = convert(event.locationInWindow, from: nil)
        if let helpButton, helpButton.frame.insetBy(dx: -4, dy: -4).contains(localPoint) {
            helpButton.performHelpAction(self)
            return
        }
    }

    func update(horizontal: Double, vertical: Double = 3.0) {
        let h = min(24, max(0, horizontal.rounded()))
        if !slider.isDragging {
            slider.doubleValue = h
            slider.needsDisplay = true
        }
        valueLabel.stringValue = "\(Int(h)) pt"
    }
}


private final class BlacklistGroupSeparatorView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: NSRect(x: 0, y: 0, width: 190, height: 9))
        // Spans the whole menu, like the dividers around it.
        autoresizingMask = [.width]

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            separator.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }
}


private final class DockSettingSectionHeaderView: NSView {
    init(
        title: String,
        width: CGFloat = 232,
        leadingInset: CGFloat = 20,
        font: NSFont? = nil,
        centered: Bool = false
    ) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        autoresizingMask = [.width]

        let label = NSTextField(labelWithString: title)
        label.font = font ?? .menuFont(ofSize: 0)
        label.textColor = font != nil ? .secondaryLabelColor : .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        var constraints = [
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12)
        ]
        if centered {
            label.alignment = .center
            constraints.append(label.centerXAnchor.constraint(equalTo: centerXAnchor))
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset))
        }
        NSLayoutConstraint.activate(constraints)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func mouseDown(with event: NSEvent) {
        // Section headings intentionally consume clicks so the menu remains open.
    }
}

private final class DockSettingHandToggleHeaderView: NSView {
    private let toggle = DockMenuSwitch()
    private let changeHandler: (Bool) -> Void

    init(
        title: String,
        isOn: Bool,
        width: CGFloat,
        leadingInset: CGFloat = 18,
        trailingInset: CGFloat = 18,
        changeHandler: @escaping (Bool) -> Void
    ) {
        self.changeHandler = changeHandler
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        autoresizingMask = [.width]

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 11.5, weight: .semibold)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        toggle.controlSize = .small
        toggle.state = isOn ? .on : .off
        toggle.setAccessibilityLabel("Enable \(title.replacingOccurrences(of: ":", with: "")) Shortcuts")
        toggle.target = self
        toggle.action = #selector(toggleChanged(_:))
        toggle.translatesAutoresizingMaskIntoConstraints = false
        addSubview(toggle)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailingInset),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = superview != nil ? convert(point, from: superview) : point
        guard bounds.contains(localPoint) else { return nil }
        if toggle.frame.contains(localPoint) {
            return toggle.hitTest(localPoint) ?? toggle
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        // Only the switch is interactive; clicking the section title is inert.
    }

    func setOn(_ enabled: Bool) {
        toggle.state = enabled ? .on : .off
    }

    @objc private func toggleChanged(_ sender: DockMenuSwitch) {
        changeHandler(sender.state == .on)
    }
}

private final class BlacklistActionMenuItemView: NSView {
    private let highlightView = NSView()
    private let titleLabel: NSTextField
    private var iconView: NSImageView?
    private var controlEnabled: Bool
    private let actionHandler: () -> Void
    private var trackingAreaReference: NSTrackingArea?

    init(
        title: String,
        isEnabled: Bool = true,
        width: CGFloat = 190,
        titleLeadingInset: CGFloat = 22,
        icon: NSImage? = nil,
        iconTrailingInset: CGFloat = 8.5,
        iconOnLeading: Bool = false,
        iconLeadingInset: CGFloat? = nil,
        actionHandler: @escaping () -> Void
    ) {
        titleLabel = NSTextField(labelWithString: title)
        controlEnabled = isEnabled
        self.actionHandler = actionHandler
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 26))
        autoresizingMask = [.width]

        wantsLayer = true
        highlightView.wantsLayer = true
        highlightView.layer?.cornerRadius = 5
        highlightView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .menuFont(ofSize: 0)
        titleLabel.textColor = isEnabled ? .labelColor : .tertiaryLabelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(highlightView)
        addSubview(titleLabel)

        var constraints: [NSLayoutConstraint] = [
            highlightView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            highlightView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            highlightView.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            highlightView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ]

        if let icon {
            let iv = NSImageView()
            iv.image = icon
            iv.contentTintColor = isEnabled ? .labelColor : .tertiaryLabelColor
            iv.translatesAutoresizingMaskIntoConstraints = false
            self.iconView = iv
            addSubview(iv)
            if iconOnLeading {
                constraints.append(contentsOf: [
                    iv.leadingAnchor.constraint(equalTo: highlightView.leadingAnchor,
                                                constant: iconLeadingInset ?? iconTrailingInset),
                    iv.centerYAnchor.constraint(equalTo: centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: icon.size.width > 0 ? icon.size.width : 16),
                    iv.heightAnchor.constraint(equalToConstant: icon.size.height > 0 ? icon.size.height : 16),
                    titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: titleLeadingInset),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12)
                ])
            } else {
                constraints.append(contentsOf: [
                    iv.trailingAnchor.constraint(equalTo: highlightView.trailingAnchor, constant: -iconTrailingInset),
                    iv.centerYAnchor.constraint(equalTo: centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: icon.size.width > 0 ? icon.size.width : 16),
                    iv.heightAnchor.constraint(equalToConstant: icon.size.height > 0 ? icon.size.height : 16),
                    titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: iv.leadingAnchor, constant: -8)
                ])
            }
        } else {
            self.iconView = nil
            constraints.append(contentsOf: [
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: titleLeadingInset),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12)
            ])
        }

        NSLayoutConstraint.activate(constraints)

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityEnabled(isEnabled)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func updateTrackingAreas() {
        if let trackingAreaReference {
            removeTrackingArea(trackingAreaReference)
        }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        trackingAreaReference = trackingArea
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        setHighlighted(controlEnabled)
    }

    override func mouseExited(with event: NSEvent) {
        setHighlighted(false)
    }

    override func mouseDown(with event: NSEvent) {
        _ = accessibilityPerformPress()
    }

    override func accessibilityPerformPress() -> Bool {
        guard controlEnabled else { return false }
        actionHandler()
        return true
    }

    @objc func performMenuAction(_ sender: Any?) {
        _ = accessibilityPerformPress()
    }

    func setControlEnabled(_ enabled: Bool) {
        controlEnabled = enabled
        setHighlighted(false)
        let contentColor: NSColor = enabled ? .labelColor : .tertiaryLabelColor
        titleLabel.textColor = contentColor
        iconView?.contentTintColor = contentColor
        setAccessibilityEnabled(enabled)
    }

    private func setHighlighted(_ highlighted: Bool) {
        highlightView.layer?.backgroundColor = highlighted
            ? NSColor.selectedContentBackgroundColor.cgColor
            : NSColor.clear.cgColor
        let contentColor: NSColor = highlighted
            ? .white
            : controlEnabled ? .labelColor : .tertiaryLabelColor
        titleLabel.textColor = contentColor
        iconView?.contentTintColor = contentColor
    }
}

private typealias MenuActionItemView = BlacklistActionMenuItemView

private final class BlacklistHelpMenuItemView: NSView {
    private static let helpText = "A blacklisted app keeps the Dock shown while it is the frontmost app on the active display. When another app moves in front, DockAway hides the Dock normally."
    private var heading = "How 'Auto-Hide Blacklist' Works"
    private var textProvider: () -> String = { BlacklistHelpMenuItemView.helpText }

    private let highlightView = NSView()
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "About Auto-Hide Blacklist")
    private var hoverWorkItem: DispatchWorkItem?
    private var trackingAreaReference: NSTrackingArea?
    private var helpPopover: NSPopover?

    init(titleLeadingInset: CGFloat = 22, iconTrailingInset: CGFloat = 10) {
        super.init(frame: NSRect(x: 0, y: 0, width: 190, height: 28))
        autoresizingMask = [.width]
        wantsLayer = true
        highlightView.wantsLayer = true
        highlightView.layer?.cornerRadius = 5
        highlightView.translatesAutoresizingMaskIntoConstraints = false

        iconView.image = NSImage(
            systemSymbolName: "questionmark.circle",
            accessibilityDescription: "Auto-Hide Blacklist Help"
        )
        iconView.contentTintColor = .labelColor
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = .menuFont(ofSize: 0)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(highlightView)
        addSubview(titleLabel)
        addSubview(iconView)
        NSLayoutConstraint.activate([
            highlightView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            highlightView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            highlightView.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            highlightView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: titleLeadingInset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: iconView.leadingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: highlightView.centerYAnchor),
            iconView.trailingAnchor.constraint(equalTo: highlightView.trailingAnchor, constant: -iconTrailingInset),
            iconView.centerYAnchor.constraint(equalTo: highlightView.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16)
        ])

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("About Auto-Hide Blacklist")
        setAccessibilityHelp(Self.helpText)
        // Wide enough for the whole title, beside its help icon.
        frame.size.width = max(190, ceil(titleLabel.intrinsicContentSize.width) + 64)
    }

    required init?(coder: NSCoder) {
        nil
    }

    convenience override init(frame frameRect: NSRect) {
        self.init(titleLeadingInset: 22, iconTrailingInset: 10)
    }

    convenience init(
        title: String,
        heading: String,
        width: CGFloat? = nil,
        titleLeadingInset: CGFloat = 22,
        iconTrailingInset: CGFloat = 10,
        text: @escaping () -> String
    ) {
        self.init(titleLeadingInset: titleLeadingInset, iconTrailingInset: iconTrailingInset)
        titleLabel.stringValue = title
        self.heading = heading
        textProvider = text
        setAccessibilityLabel(title)
        iconView.setAccessibilityLabel(title)
        frame.size.width = max(
            width ?? 190,
            ceil(titleLabel.intrinsicContentSize.width) + 64
        )
    }

    override func updateTrackingAreas() {
        if let trackingAreaReference {
            removeTrackingArea(trackingAreaReference)
        }
        let trackingArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        trackingAreaReference = trackingArea
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        setHighlighted(true)
        schedulePopover()
    }

    override func mouseExited(with event: NSEvent) {
        hoverWorkItem?.cancel()
        hoverWorkItem = nil
        helpPopover?.performClose(nil)
        setHighlighted(false)
    }

    override func mouseDown(with event: NSEvent) {
        _ = accessibilityPerformPress()
    }

    override func accessibilityPerformPress() -> Bool {
        hoverWorkItem?.cancel()
        hoverWorkItem = nil
        showPopover()
        return true
    }

    @objc func performMenuAction(_ sender: Any?) {
        _ = accessibilityPerformPress()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            hoverWorkItem?.cancel()
            hoverWorkItem = nil
            helpPopover?.performClose(nil)
            helpPopover = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func schedulePopover() {
        hoverWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            self?.showPopover()
        }
        hoverWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: workItem)
    }

    private func showPopover() {
        guard window != nil, helpPopover?.isShown != true else { return }
        let popover = makeHelpPopover()
        helpPopover = popover
        setAccessibilityHelp(textProvider())
        popover.show(relativeTo: bounds, of: self, preferredEdge: .maxX)
    }

    private func setHighlighted(_ highlighted: Bool) {
        highlightView.layer?.backgroundColor = highlighted
            ? NSColor.selectedContentBackgroundColor.cgColor
            : NSColor.clear.cgColor
        let contentColor: NSColor = highlighted ? .white : .labelColor
        iconView.contentTintColor = contentColor
        titleLabel.textColor = contentColor
    }

    private func makeHelpPopover() -> NSPopover {
        let title = NSTextField(labelWithString: heading)
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = .labelColor

        let text = textProvider()
        let detail = NSTextField(wrappingLabelWithString: text)
        detail.font = .systemFont(ofSize: 11.5)
        detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 0

        let stack = NSStackView(views: [title, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false

        let detailHeight = (text as NSString).boundingRect(
            with: NSSize(width: 282, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 11.5)]).height
        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 310, height: max(96, ceil(detailHeight) + 46)))
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -14),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -12)
        ])

        let viewController = NSViewController()
        viewController.view = contentView

        let popover = NSPopover()
        popover.animates = true
        popover.behavior = .applicationDefined
        popover.contentSize = contentView.frame.size
        popover.contentViewController = viewController
        return popover
    }
}

private func laterEmphasizedText(
    _ text: String,
    font: NSFont,
    color: NSColor,
    alignment: NSTextAlignment = .left
) -> NSAttributedString {
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.alignment = alignment
    let attributedText = NSMutableAttributedString(
        string: text,
        attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraphStyle
        ]
    )
    for phrase in [
        "“Later”",
        "“Continue”",
        "“+”",
        "“Override System Protections”",
        "“Control Your Entire Mac and All Apps”"
    ] {
        let range = (text as NSString).range(of: phrase)
        if range.location != NSNotFound {
            attributedText.addAttribute(
                .font,
                value: NSFont.systemFont(ofSize: font.pointSize, weight: .bold),
                range: range
            )
        }
    }
    return attributedText
}

/// Walks through setting Sound to Show When Active for "Show Sound Icon When
/// Muted". After Continue opens System Settings, the explanation becomes a
/// checklist that ticks itself off once Sound is set, then the option turns
/// on by itself. It floats beside System Settings rather than blocking it.
@MainActor
private final class MutedSoundSetupPrompt: NSObject {
    private var panel: NSPanel?
    private var row: PermissionSetupRowView?
    private var timer: Timer?
    private var completed = false
    private var openSettings: () -> Void = {}
    private var onReady: () -> Void = {}
    var isShowing: Bool { panel?.isVisible == true }

    /// Shows the explanation, or brings it forward if it's showing.
    func show(openSettings: @escaping () -> Void, onReady: @escaping () -> Void) {
        self.openSettings = openSettings
        self.onReady = onReady
        if let panel, panel.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            return
        }
        present(
            title: "Set Sound to Show When Active",
            message: "DockAway shows the Sound icon while you’re muted by switching macOS’s own Sound icon, which needs Sound set to \"Show When Active\" in System Settings.\n\nClick Continue to open the right page. DockAway checks for you and turns this option on as soon as it’s set.",
            accessory: nil,
            buttons: [("Not Now", #selector(cancel), "\u{1b}"), ("Continue", #selector(continueToSettings), "\r")],
            beside: false
        )
    }

    /// Opens System Settings and turns the explanation into a checklist.
    @objc private func continueToSettings() {
        let row = PermissionSetupRowView(
            title: "Sound: Show When Active",
            detail: "Lets DockAway show the Sound icon while you’re muted.",
            grantedTitle: "Set",
            actionTitle: "Open",
            requestAction: { [weak self] in self?.openSettings() }
        )
        self.row = row
        present(
            title: "Checking Your Sound Setting",
            message: "In System Settings, find Sound under Menu Bar (Control Center on macOS 15) and choose \"Show When Active\".",
            accessory: row,
            buttons: [("Cancel", #selector(cancel), "\u{1b}")],
            beside: true
        )
        openSettings()
        startChecking()
    }

    @objc private func cancel() {
        close()
    }

    /// An alert of DockAway's own, built like macOS's: a real alert's window
    /// can't be dragged unless it blocks the app, and this one waits beside
    /// System Settings, so it moves from anywhere on its background instead.
    private func makePanel() -> NSPanel {
        let panel = PermissionSetupPanel(contentRect: NSRect(x: 0, y: 0, width: 260, height: 200),
                                         styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        // An accessory app has no Dock icon to bring it back with, so it
        // stays up when System Settings comes forward, on whichever desktop.
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace]
        return panel
    }

    /// The alert's background: glass on macOS 26 and later, like macOS's own
    /// alerts, and the blurred material before that, or a solid color in a
    /// virtual machine, where the blur is too much for its graphics.
    private static func makeBackground(holding content: NSView, size: NSSize) -> NSView {
        let radius: CGFloat = 26
        let frame = NSRect(origin: .zero, size: size)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: frame)
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = content
            return glass
        }
        let background: NSView
        if PermissionSetupPanel.isVirtualMachine {
            background = OnboardingSolidBackgroundView(frame: frame, cornerRadius: radius)
        } else {
            let effect = NSVisualEffectView(frame: frame)
            effect.material = .popover
            effect.blendingMode = .behindWindow
            effect.state = .active
            effect.maskImage = PermissionSetupPanel.roundedMask(radius: radius)
            background = effect
        }
        content.frame = frame
        content.autoresizingMask = [.width, .height]
        background.addSubview(content)
        return background
    }

    private func present(title: String, message: String, accessory: NSView?,
                         buttons: [(String, Selector, String)], beside: Bool) {
        let panel = self.panel ?? makePanel()
        self.panel = panel
        // As wide as macOS's alerts, a little wider with the checklist.
        let width: CGFloat = accessory == nil ? 260 : 400
        let inset: CGFloat = 20
        let textWidth = width - 2 * inset

        let icon = NSImageView(image: NSApp.applicationIconImage)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.widthAnchor.constraint(equalToConstant: 64).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 64).isActive = true

        let titleLabel = NSTextField(wrappingLabelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .bold)
        titleLabel.textColor = .labelColor
        titleLabel.preferredMaxLayoutWidth = textWidth
        let messageLabel = NSTextField(wrappingLabelWithString: message)
        messageLabel.font = .systemFont(ofSize: 13)
        messageLabel.textColor = .labelColor
        messageLabel.preferredMaxLayoutWidth = textWidth

        var views: [NSView] = [icon, titleLabel, messageLabel]
        if let accessory {
            accessory.translatesAutoresizingMaskIntoConstraints = false
            accessory.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
            views.append(accessory)
        }
        // Buttons share the width, the main one on the right, as in macOS's alerts.
        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.distribution = .fillEqually
        buttonRow.spacing = 8
        for (title, action, key) in buttons {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .push
            button.controlSize = .large
            button.keyEquivalent = key
            // The main button in the accent color, as in macOS's alerts.
            if key == "\r" {
                if #available(macOS 26.0, *) {
                    button.tintProminence = .primary
                } else {
                    button.bezelColor = .controlAccentColor
                }
            }
            buttonRow.addArrangedSubview(button)
        }
        buttonRow.translatesAutoresizingMaskIntoConstraints = false
        buttonRow.widthAnchor.constraint(equalToConstant: textWidth).isActive = true
        views.append(buttonRow)

        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.setCustomSpacing(16, after: icon)
        stack.setCustomSpacing(8, after: titleLabel)
        stack.setCustomSpacing(18, after: views[views.count - 2])
        stack.edgeInsets = NSEdgeInsets(top: inset + 4, left: inset, bottom: inset, right: inset)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: width)
        ])
        let size = NSSize(width: width, height: ceil(content.fittingSize.height))
        let wasVisible = panel.isVisible
        let oldTop = NSPoint(x: panel.frame.minX, y: panel.frame.maxY)
        panel.contentView = Self.makeBackground(holding: content, size: size)
        panel.setContentSize(size)

        if beside, let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            // Beside System Settings rather than over it.
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - size.width - 40, y: visible.maxY - 80))
        } else if wasVisible {
            panel.setFrameTopLeftPoint(oldTop)
        } else {
            panel.center()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }

    /// Reading the setting is a quick local lookup, so twice a second keeps
    /// the check feeling immediate.
    private func startChecking() {
        timer?.invalidate()
        completed = false
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        check()
    }

    private func check() {
        guard !completed, let row else { return }
        let ready = MutedVolumeMenuBarController.readMode() == 2
        row.setGranted(ready)
        guard ready else { return }
        completed = true
        timer?.invalidate()
        timer = nil
        // Long enough to see the check land.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self, self.completed, self.panel != nil else { return }
            let onReady = self.onReady
            self.close()
            onReady()
        }
    }

    private func close() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        panel = nil
        row = nil
        completed = false
    }
}

private final class PermissionSetupRowView: NSView {
    private let statusCircleImageView = NSImageView()
    private let statusGrantedCircleImageView = NSImageView()
    private let statusCheckmarkImageView = NSImageView()
    private let titleLabel: NSTextField
    private let detailLabel: NSTextField
    private let actionButton = NSButton(title: "Allow", target: nil, action: nil)
    private let requestAction: () -> Void
    private let grantedTitle: String
    private let actionTitle: String
    private var grantedState: Bool?
    private var actionAvailable = true
    private var checkmarkAnimationGeneration = 0
    private var circleAnimationGeneration = 0

    init(title: String, detail: String, grantedTitle: String = "Granted", actionTitle: String = "Allow",
         requestAction: @escaping () -> Void) {
        titleLabel = NSTextField(labelWithString: title)
        detailLabel = NSTextField(wrappingLabelWithString: detail)
        self.requestAction = requestAction
        self.grantedTitle = grantedTitle
        self.actionTitle = actionTitle
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
        layer?.backgroundColor = rowBackgroundColor(granted: false).cgColor

        for imageView in [
            statusCircleImageView,
            statusGrantedCircleImageView,
            statusCheckmarkImageView
        ] {
            imageView.imageScaling = .scaleProportionallyDown
            imageView.translatesAutoresizingMaskIntoConstraints = false
            imageView.setAccessibilityElement(false)
        }
        statusCircleImageView.image = NSImage(
            systemSymbolName: "circle",
            accessibilityDescription: "Permission required"
        )
        statusCircleImageView.contentTintColor = .secondaryLabelColor
        statusGrantedCircleImageView.image = NSImage(
            systemSymbolName: "circle.fill",
            accessibilityDescription: grantedTitle
        )
        statusGrantedCircleImageView.contentTintColor = .systemGreen
        statusGrantedCircleImageView.alphaValue = 0
        statusCheckmarkImageView.image = NSImage(
            systemSymbolName: "checkmark",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        )
        statusCheckmarkImageView.contentTintColor = .white
        statusCheckmarkImageView.isHidden = true

        titleLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        titleLabel.textColor = .labelColor

        let detailFont = NSFont.systemFont(ofSize: 11.5)
        detailLabel.font = detailFont
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 2
        detailLabel.attributedStringValue = laterEmphasizedText(
            detail,
            font: detailFont,
            color: .secondaryLabelColor
        )

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3
        textStack.translatesAutoresizingMaskIntoConstraints = false

        actionButton.bezelStyle = .rounded
        actionButton.controlSize = .large
        actionButton.target = self
        actionButton.action = #selector(requestPermission)
        actionButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(statusCircleImageView)
        addSubview(statusGrantedCircleImageView)
        addSubview(statusCheckmarkImageView)
        addSubview(textStack)
        addSubview(actionButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 78),
            statusCircleImageView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            statusCircleImageView.centerYAnchor.constraint(equalTo: centerYAnchor),
            statusCircleImageView.widthAnchor.constraint(equalToConstant: 30),
            statusCircleImageView.heightAnchor.constraint(equalToConstant: 30),
            statusGrantedCircleImageView.centerXAnchor.constraint(equalTo: statusCircleImageView.centerXAnchor),
            statusGrantedCircleImageView.centerYAnchor.constraint(equalTo: statusCircleImageView.centerYAnchor),
            statusGrantedCircleImageView.widthAnchor.constraint(equalTo: statusCircleImageView.widthAnchor),
            statusGrantedCircleImageView.heightAnchor.constraint(equalTo: statusCircleImageView.heightAnchor),
            statusCheckmarkImageView.centerXAnchor.constraint(equalTo: statusCircleImageView.centerXAnchor),
            statusCheckmarkImageView.centerYAnchor.constraint(equalTo: statusCircleImageView.centerYAnchor),
            statusCheckmarkImageView.widthAnchor.constraint(equalToConstant: 10),
            statusCheckmarkImageView.heightAnchor.constraint(equalToConstant: 10),
            textStack.leadingAnchor.constraint(equalTo: statusCircleImageView.trailingAnchor, constant: 11),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: actionButton.leadingAnchor, constant: -12),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 88)
        ])

        setGranted(false)
    }

    required init?(coder: NSCoder) {
        nil
    }

    func setGranted(_ granted: Bool) {
        guard grantedState != granted else { return }
        let shouldAnimate = grantedState != nil
        grantedState = granted

        guard shouldAnimate else {
            applyGrantedAppearance(granted)
            return
        }

        let oldBackgroundColor = layer?.backgroundColor
        let newBackgroundColor = rowBackgroundColor(granted: granted).cgColor
        let backgroundAnimation = CABasicAnimation(keyPath: "backgroundColor")
        backgroundAnimation.fromValue = oldBackgroundColor
        backgroundAnimation.toValue = newBackgroundColor
        backgroundAnimation.duration = 0.36
        backgroundAnimation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer?.add(backgroundAnimation, forKey: "permissionBackgroundTransition")
        layer?.backgroundColor = newBackgroundColor

        if granted {
            applyCircleAppearance(false)
            setCheckmarkVisible(false, animated: false)
        } else {
            applyCircleAppearance(true)
            setCheckmarkVisible(true, animated: false)
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            actionButton.animator().alphaValue = 0.55
        } completionHandler: { [weak self] in
            guard let self, self.grantedState == granted else { return }
            self.applyActionAppearance(granted)
            if granted {
                self.transitionCircleAppearance(toGranted: true) { [weak self] in
                    guard let self, self.grantedState == true else { return }
                    self.setCheckmarkVisible(true, animated: true)
                }
            } else {
                self.setCheckmarkVisible(false, animated: true) { [weak self] in
                    guard let self, self.grantedState == false else { return }
                    self.transitionCircleAppearance(toGranted: false)
                }
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.actionButton.animator().alphaValue = 1
            }
        }
    }

    func setActionAvailable(_ available: Bool) {
        guard actionAvailable != available else { return }
        actionAvailable = available
        applyGrantedAppearance(grantedState == true)
    }

    private func applyGrantedAppearance(
        _ granted: Bool,
        animateCheckmark: Bool = false
    ) {
        applyCircleAppearance(granted)
        setCheckmarkVisible(granted, animated: animateCheckmark)
        applyActionAppearance(granted)
    }

    private func applyCircleAppearance(_ granted: Bool) {
        circleAnimationGeneration += 1
        statusCircleImageView.alphaValue = granted ? 0 : 1
        statusGrantedCircleImageView.alphaValue = granted ? 1 : 0
    }

    private func transitionCircleAppearance(
        toGranted granted: Bool,
        completion: (() -> Void)? = nil
    ) {
        circleAnimationGeneration += 1
        let generation = circleAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        guard !reduceMotion else {
            applyCircleAppearance(granted)
            completion?()
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.40
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            statusCircleImageView.animator().alphaValue = granted ? 0 : 1
            statusGrantedCircleImageView.animator().alphaValue = granted ? 1 : 0
        } completionHandler: { [weak self] in
            guard
                let self,
                self.grantedState == granted,
                self.circleAnimationGeneration == generation
            else { return }
            self.statusCircleImageView.alphaValue = granted ? 0 : 1
            self.statusGrantedCircleImageView.alphaValue = granted ? 1 : 0
            completion?()
        }
    }

    func setDetail(_ detail: String) {
        guard detailLabel.stringValue != detail else { return }
        detailLabel.attributedStringValue = laterEmphasizedText(
            detail,
            font: detailLabel.font ?? .systemFont(ofSize: 11.5),
            color: .secondaryLabelColor
        )
    }

    private func applyActionAppearance(_ granted: Bool) {
        actionButton.title = granted ? grantedTitle : (actionAvailable ? actionTitle : "Next")
        actionButton.isEnabled = !granted && actionAvailable
        actionButton.alphaValue = granted || actionAvailable ? 1 : 0.55
        layer?.backgroundColor = rowBackgroundColor(granted: granted).cgColor
    }

    private func setCheckmarkVisible(
        _ visible: Bool,
        animated: Bool,
        completion: (() -> Void)? = nil
    ) {
        checkmarkAnimationGeneration += 1
        let generation = checkmarkAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        guard animated, !reduceMotion else {
            statusCheckmarkImageView.isHidden = !visible
            statusCheckmarkImageView.layer?.mask = nil
            completion?()
            return
        }

        statusCheckmarkImageView.isHidden = false
        statusCheckmarkImageView.wantsLayer = true
        guard let markLayer = statusCheckmarkImageView.layer else {
            completion?()
            return
        }
        let markSize = markLayer.bounds.size
        let mask = CALayer()
        mask.backgroundColor = NSColor.white.cgColor
        mask.anchorPoint = CGPoint(x: 0, y: 0.5)
        mask.position = CGPoint(x: 0, y: markSize.height / 2)
        let fullBounds = CGRect(
            x: 0,
            y: -markSize.height / 2,
            width: markSize.width,
            height: markSize.height
        )
        let hiddenBounds = CGRect(
            x: 0,
            y: -markSize.height / 2,
            width: 0,
            height: markSize.height
        )
        mask.bounds = visible ? hiddenBounds : fullBounds
        markLayer.mask = mask

        let reveal = CABasicAnimation(keyPath: "bounds.size.width")
        reveal.fromValue = visible ? 0 : markSize.width
        reveal.toValue = visible ? markSize.width : 0
        reveal.duration = 0.38
        reveal.timingFunction = CAMediaTimingFunction(
            controlPoints: 0.2,
            0.75,
            0.25,
            1
        )
        mask.bounds = visible ? fullBounds : hiddenBounds
        mask.add(reveal, forKey: "checkmarkDraw")

        guard !visible else {
            completion?()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + reveal.duration) { [weak self] in
            guard
                let self,
                self.checkmarkAnimationGeneration == generation,
                self.grantedState == false
            else { return }
            self.statusCheckmarkImageView.isHidden = true
            completion?()
        }
    }

    private func rowBackgroundColor(granted: Bool) -> NSColor {
        granted
            ? NSColor.systemGreen.withAlphaComponent(0.08)
            : NSColor.controlBackgroundColor.withAlphaComponent(0.38)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            layer?.backgroundColor = rowBackgroundColor(granted: grantedState ?? false).cgColor
        }
    }

    @objc private func requestPermission() {
        requestAction()
    }
}

private final class PermissionSetupView: NSView {
    private let accessibilityRow: PermissionSetupRowView
    private let inputMonitoringRow: PermissionSetupRowView
    private let instructionLabel = NSTextField(
        wrappingLabelWithString: AccessibilityTrust.usesSystemProtectionOverride
            ? "Start with System & App Protection Override (all apps) so DockAway can manage Dock visibility."
            : "Start with Accessibility so DockAway can manage Dock visibility."
    )
    private var setupStateCode = 0

    var instructionView: NSTextField {
        instructionLabel
    }

    var accessibilityRowView: NSView {
        accessibilityRow
    }

    init(
        requestAccessibility: @escaping () -> Void,
        requestInputMonitoring: @escaping () -> Void
    ) {
        accessibilityRow = PermissionSetupRowView(
            title: AccessibilityTrust.settingName,
            detail: "Allows DockAway to detect window changes and manage Dock visibility.",
            requestAction: requestAccessibility
        )
        inputMonitoringRow = PermissionSetupRowView(
            title: "Input Access",
            detail: "Checks whether macOS allows the input access used by DockAway.",
            grantedTitle: "Available",
            requestAction: requestInputMonitoring
        )
        super.init(frame: NSRect(x: 0, y: 0, width: 460, height: 165))

        instructionLabel.font = .systemFont(ofSize: 11.5)
        instructionLabel.textColor = .secondaryLabelColor
        instructionLabel.alignment = .center

        let stack = NSStackView(views: [accessibilityRow, inputMonitoringRow])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 9
        stack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    func update(
        accessibilityGranted: Bool,
        accessibilityPartiallyGranted: Bool = false,
        accessibilitySettingsOpen: Bool = false,
        inputMonitoringGranted: Bool,
        inputMonitoringRestartPending: Bool,
        inputMonitoringSettingsOpen: Bool,
        checkingPermissions: Bool = false
    ) {
        accessibilityRow.setGranted(accessibilityGranted)
        if !accessibilityGranted && accessibilityPartiallyGranted {
            accessibilityRow.setDetail("Open DockAway in Settings and turn on “Control Your Entire Mac and All Apps”.")
        } else if !accessibilityGranted && accessibilitySettingsOpen && AccessibilityTrust.usesSystemProtectionOverride {
            accessibilityRow.setDetail("Click “+” at the bottom, pick DockAway, then choose “Override System Protections”.")
        } else {
            accessibilityRow.setDetail("Allows DockAway to detect window changes and manage Dock visibility.")
        }
        inputMonitoringRow.setGranted(
            inputMonitoringGranted || inputMonitoringRestartPending
        )
        let inputMonitoringReady = inputMonitoringGranted || inputMonitoringRestartPending
        if checkingPermissions {
            inputMonitoringRow.setDetail("Checking input access…")
        } else if inputMonitoringReady {
            inputMonitoringRow.setDetail("Input access is already available. No additional permission is needed.")
        } else if accessibilityGranted {
            inputMonitoringRow.setDetail("Enable Input Monitoring in System Settings. Choose “Later” if macOS asks to quit and reopen.")
        } else {
            inputMonitoringRow.setDetail("Checks whether macOS allows the input access used by DockAway.")
        }
        accessibilityRow.setActionAvailable(true)
        inputMonitoringRow.setActionAvailable(
            accessibilityGranted || inputMonitoringReady
        )

        let newStateCode: Int
        if checkingPermissions {
            newStateCode = -1
        } else if !accessibilityGranted && accessibilityPartiallyGranted {
            newStateCode = 5
        } else if !accessibilityGranted && accessibilitySettingsOpen && AccessibilityTrust.usesSystemProtectionOverride {
            newStateCode = 6
        } else if !accessibilityGranted {
            // Recovery can leave Input Monitoring granted already. Never
            // block repairing Accessibility or imply both permissions are ready.
            newStateCode = 0
        } else if inputMonitoringGranted {
            newStateCode = 4
        } else if inputMonitoringRestartPending {
            newStateCode = 3
        } else if inputMonitoringSettingsOpen {
            newStateCode = 1
        } else {
            newStateCode = 2
        }
        guard newStateCode != setupStateCode else { return }
        setupStateCode = newStateCode

        if instructionLabel.alphaValue < 0.01 {
            applyInstruction(for: newStateCode)
            return
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            instructionLabel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            guard let self, self.setupStateCode == newStateCode else { return }
            self.applyInstruction(for: newStateCode)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                self.instructionLabel.animator().alphaValue = 1
            }
        }
    }

    private func applyInstruction(for stateCode: Int) {
        switch stateCode {
        case -1:
            instructionLabel.stringValue = "Checking access… Please wait."
            instructionLabel.textColor = .secondaryLabelColor
        case 0:
            instructionLabel.stringValue = AccessibilityTrust.usesSystemProtectionOverride
                ? "Start with System & App Protection Override (all apps) so DockAway can manage Dock visibility."
                : "Start with Accessibility so DockAway can manage Dock visibility."
            instructionLabel.textColor = .secondaryLabelColor
        case 5:
            let instruction =
                "Limited to selected apps. Open DockAway in System Settings and turn on “Control Your Entire Mac and All Apps”."
            instructionLabel.attributedStringValue = laterEmphasizedText(
                instruction,
                font: NSFont.systemFont(ofSize: 11.5),
                color: .secondaryLabelColor,
                alignment: .center
            )
        case 6:
            let instruction =
                "In System Settings: click “+” → DockAway → “Override System Protections” → confirm and allow."
            instructionLabel.attributedStringValue = laterEmphasizedText(
                instruction,
                font: NSFont.systemFont(ofSize: 11.5),
                color: .secondaryLabelColor,
                alignment: .center
            )
        case 1:
            let instruction =
                "Enable Input Monitoring, then choose “Later” if macOS asks to quit and reopen."
            instructionLabel.attributedStringValue = laterEmphasizedText(
                instruction,
                font: NSFont.systemFont(ofSize: 11.5),
                color: .secondaryLabelColor,
                alignment: .center
            )
        case 2:
            let instruction = AccessibilityTrust.usesSystemProtectionOverride
                ? "App control is ready. Enable Input Monitoring in System Settings."
                : "Accessibility is ready. Enable Input Monitoring in System Settings."
            instructionLabel.attributedStringValue = laterEmphasizedText(
                instruction,
                font: NSFont.systemFont(ofSize: 11.5),
                color: .secondaryLabelColor,
                alignment: .center
            )
        default:
            let instruction = "Click “Continue” to set up keyboard navigation and Extras."
            instructionLabel.attributedStringValue = laterEmphasizedText(
                instruction,
                font: NSFont.systemFont(ofSize: 11.5),
                color: .systemGreen,
                alignment: .center
            )
        }
    }
}


final class OnboardingPrimaryButton: NSButton {
    private var isMouseDown = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    convenience init(title: String, target: Any?, action: Selector?) {
        self.init(frame: .zero)
        self.title = title
        self.target = target as AnyObject?
        self.action = action
        updateVisualState(animated: false)
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: 88, height: 28)
    }

    private func configure() {
        wantsLayer = true
        isBordered = false
        focusRingType = .none
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        updateVisualState(animated: false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateVisualState(animated: true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        isMouseDown = false
        updateVisualState(animated: true)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isMouseDown = true
        updateVisualState(animated: false)
        super.mouseDown(with: event)
        isMouseDown = false
        updateVisualState(animated: true)
    }

    override var isEnabled: Bool {
        didSet { updateVisualState(animated: true) }
    }

    override var title: String {
        didSet { updateVisualState(animated: false) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateVisualState(animated: false)
        }
    }

    private func updateVisualState(animated: Bool = true) {
        guard let layer else { return }
        let targetBgColor: CGColor
        let targetTitle: NSAttributedString

        if isEnabled {
            let baseColor = NSColor.systemBlue
            let color: NSColor
            if isMouseDown {
                color = baseColor.blended(withFraction: 0.25, of: .black) ?? baseColor
            } else if isHovered {
                color = baseColor.blended(withFraction: 0.15, of: .white) ?? baseColor
            } else {
                color = baseColor
            }
            targetBgColor = color.cgColor
            targetTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: NSColor.white,
                    .font: NSFont.systemFont(ofSize: 13, weight: .semibold)
                ]
            )
        } else {
            targetBgColor = NSColor.quaternaryLabelColor.cgColor
            targetTitle = NSAttributedString(
                string: title,
                attributes: [
                    .foregroundColor: NSColor.disabledControlTextColor,
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium)
                ]
            )
        }

        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = CABasicAnimation(keyPath: "backgroundColor")
            anim.fromValue = layer.backgroundColor
            anim.toValue = targetBgColor
            anim.duration = 0.30
            anim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(anim, forKey: "colorTransition")
        }
        layer.backgroundColor = targetBgColor
        attributedTitle = targetTitle
    }
}


@objc class AppDelegate: NSObject, NSApplicationDelegate {
    private weak var aboutPanelWindow: NSWindow?
    private static let ignoredWindowBundleIdentifiersKey = "IgnoredWindowBundleIdentifiers"
    private static let checkForUpdatesAtLaunchKey = "CheckForUpdatesAtLaunch"
    private static let desktopIndicatorAppearanceKey = "DesktopIndicatorAppearance"
    private static let desktopIndicatorTextBadgeKey = "DesktopIndicatorTextBadge"
    private static let desktopIndicatorHierarchyKey = "DesktopIndicatorTextHierarchy"
    private static let desktopIndicatorAccentKey = "DesktopIndicatorTextAccent"
    private static let desktopIndicatorSlashKey = "DesktopIndicatorTextSlash"
    private static let desktopIndicatorSeparatorKey = "DesktopIndicatorTextSeparator"
    private static let desktopIndicatorPillKey = "DesktopIndicatorTextPill"
    private static let desktopIndicatorEncapsulateKey = "DesktopIndicatorEncapsulate"
    private static let desktopIndicatorRoundPillKey = "DesktopIndicatorRoundPill"
    /// The All Displays pill corner radius, 0...1. Absent keeps the round or rounded-rectangle choice.
    private static let desktopIndicatorPillCornerRadiusKey = "DesktopIndicatorPillCornerRadius"
    /// Extra room on each side of the indicator in the menu bar, in points.
    private static let menuBarPaddingKey = "menuBarIndicatorPadding"
    private static let menuBarPaddingRange: ClosedRange<Double> = 0...12
    /// macOS adds 2 pt each side of a variable-length item's content; a fixed
    /// length has to include them to keep the same spacing.
    private static let statusItemVariableInset: CGFloat = 4
    private static let desktopManagerEnabledKey = "desktopManagerEnabled"
    static let openDockAwayShortcutEnabledKey = DockAwayHotKey.preferenceKey
    private static let keepDockSettingsAfterQuitKey = "KeepDockSettingsAfterQuit"
    private static let keepDockPositionAfterQuitKey = "KeepDockPositionAfterQuit"
    private static let keepDockAnimationAfterQuitKey = "KeepDockAnimationAfterQuit"
    private static let keepDockRevealDelayAfterQuitKey = "KeepDockRevealDelayAfterQuit"
    private static let permissionSetupCompletedKey = "PermissionSetupCompleted"
    private static let initialRevealDelayHandledKey = "InitialRevealDelayHandled"
    private static let automaticPermissionRelaunchAttemptedKey =
        "AutomaticPermissionRelaunchAttempted"
    private static let permissionRelaunchWasPausedKey = "PermissionRelaunchWasPaused"
    /// "Pause DockAway" lasts through a quit and relaunch until Resume.
    private static let dockAwayPausedKey = "dockAwayPaused"
    private static let dockPreferencesDomain = "com.apple.dock" as CFString
    private static let dockOrientationKey = "orientation"
    private static let dockAnimationDurationKey = "autohide-time-modifier"
    private static let dockRevealDelayKey = "autohide-delay"
    private static let maximumDockAnimationDuration: Double = 2.0
    private static let maximumDockRevealDelay: Double = 1.0
    private static let defaultDockSliderPercentage: Double = 50

    private enum UpdateFrequency: Int, CaseIterable {
        case daily = 86_400
        case everyThreeDays = 259_200
        case weekly = 604_800
        case manualOnly = 0

        var title: String {
            switch self {
            case .daily: "Daily"
            case .everyThreeDays: "Every 3 Days"
            case .weekly: "Weekly"
            case .manualOnly: "Manual Only"
            }
        }
    }

    private enum DesktopIndicatorAppearance: Int, CaseIterable {
        case none = 0
        case systemText = 1
        case compactSlash = 2
        case pillBadge = 3
        case activeBadge = 4
        case hierarchical = 5

        var title: String {
            switch self {
            case .none: "None"
            case .systemText: "Desktop Number"
            case .compactSlash: "Compact Slash"
            case .pillBadge: "Pill Badge"
            case .activeBadge: "Active Desktop Badge"
            case .hierarchical: "Hierarchical Typography"
            }
        }
    }

    private enum DockPosition: Int, CaseIterable {
        case bottom
        case left
        case right

        var title: String {
            switch self {
            case .bottom: "Bottom"
            case .left: "Left"
            case .right: "Right"
            }
        }

        var preferenceValue: String {
            switch self {
            case .bottom: "bottom"
            case .left: "left"
            case .right: "right"
            }
        }
    }

    private enum DockSettingPersistenceOption: Int, CaseIterable {
        case position
        case animationSpeed
        case revealDelay

        var title: String {
            switch self {
            case .position: "Dock Position"
            case .animationSpeed: "Animation Speed"
            case .revealDelay: "Reveal Delay"
            }
        }

        var userDefaultsKey: String {
            switch self {
            case .position: AppDelegate.keepDockPositionAfterQuitKey
            case .animationSpeed: AppDelegate.keepDockAnimationAfterQuitKey
            case .revealDelay: AppDelegate.keepDockRevealDelayAfterQuitKey
            }
        }

        var dockPreferenceKey: String {
            switch self {
            case .position: AppDelegate.dockOrientationKey
            case .animationSpeed: AppDelegate.dockAnimationDurationKey
            case .revealDelay: AppDelegate.dockRevealDelayKey
            }
        }
    }

    private struct DockPreferenceChange {
        let key: String
        let value: Any?
    }

    private enum AutomaticSuspensionReason: Hashable {
        case screenLocked
        case displayAsleep
        case systemAsleep
        case sessionInactive
    }

    private struct BlacklistApplication {
        let bundleIdentifier: String
        let name: String
        let icon: NSImage?
    }

    var isQuitting = false
    private var statusItem: NSStatusItem!
    private var quitRestorationCompleted = false
    private lazy var quitDockRestoration = DockQuitRestoration(environment: .live(
        sendShortcut: { [weak self] in self?.dockWatcher?.simulateOptionCommandDPublic() ?? false },
        restarter: dockRestartController,
        allowsFullscreenHiding: { [weak self] in self?.currentDesktopInfo().isFS == true }
    ))
    private lazy var statusItemSpaceRefresh = StatusItemSpaceRefresh(
        canRefresh: { [weak self] in
            guard let self else { return false }
            return !self.isQuitting && !self.statusMenuIsOpen
        },
        refresh: { [weak self] in self?.repaintStatusItemAfterSpaceChange() }
    )
    private var startedPopover: NSPopover?
    private var startedPopoverAnchor: PopoverPresentationAnchor?
    private lazy var startedPopoverCooldown = PopoverInteractionCooldown { [weak self] in
        dockAwayDebugLog("Startup popover idle cooldown expired")
        self?.closeStartedPopover()
    }
    private var startedPopoverLocalEventMonitor: Any?
    private var startedPopoverGlobalEventMonitor: Any?
    private weak var startedPopoverContentView: NSView?
    private weak var startedPopoverCelebrationButton: NSButton?
    private var startedPopoverConfettiWindows: [NSPanel] = []
    private var startedPopoverConfettiCloseWorkItems: [DispatchWorkItem] = []
    private var dockWatcher: DockWatcher! {
        didSet {
            dockWatcher?.onRunningStateChanged = { running in
                WindowSnapshotHub.shared.hasExternalWindowEvents = running
            }
            dockWatcher?.onMissionControlStateChanged = { [weak self] isActive in
                if isActive {
                    self?.desktopChangeTooltip.stepAsideIfNeeded()
                }
                self?.menuBarBlackoutController.refreshSuspensionState()
                WindowSnapshotHub.shared.noteActivity(burstDuration: 1.0, immediate: true)
            }
            dockWatcher?.onMissionControlAssistantSuppressionChanged = { [weak self] suppressed in
                if suppressed {
                    self?.desktopChangeTooltip.stepAsideIfNeeded()
                }
                self?.menuBarBlackoutController.refreshSuspensionState()
                WindowSnapshotHub.shared.noteActivity(burstDuration: 1.0, immediate: true)
            }
            dockWatcher?.onAccessibilityEvent = { [weak self] pid, element, notification in
                WindowSnapshotHub.shared.noteActivity(burstDuration: 0.8)
                self?.cursorTeleportManager?.handleAccessibilityEvent(
                    processIdentifier: pid,
                    windowElement: element,
                    notification: notification
                )
                if notification == kAXWindowCreatedNotification || notification == kAXWindowDeminiaturizedNotification {
                    self?.chromiumWebAppPlacementController.handleWindowCreated(
                        processIdentifier: pid,
                        windowElement: element
                    )
                }
                if notification == kAXWindowResizedNotification || notification == kAXWindowCreatedNotification,
                   pid == NSWorkspace.shared.frontmostApplication?.processIdentifier {
                    self?.fullscreenVideoKeyboardLightController.frontmostWindowChanged()
                }
            }
        }
    }
    private var updaterController: SPUStandardUpdaterController?
    private var updateMenuItem: NSMenuItem!
    private weak var updateFrequencyMenu: NSMenu?
    private weak var checkForUpdatesAtLaunchItem: NSMenuItem?
    private weak var autoUpdateRowView: DockSettingPersistenceRowView?
    private weak var desktopIndicatorAppearanceMenu: NSMenu?
    private var desktopIndicatorPreviewContext: String?
    private var availableUpdateVersion: String?
    private weak var blacklistMenu: NSMenu?
    private weak var pauseAutoHideRowView: DockSettingToggleRowView?
    private static let autoHidePausedKey = "autoHidePaused"
    /// "Pause Auto-Hide" keeps the Dock shown while the rest of DockAway runs.
    /// Unlike "Pause DockAway", it's saved, so it lasts until turned off.
    private var autoHidePaused: Bool {
        UserDefaults.standard.bool(forKey: Self.autoHidePausedKey)
    }
    private weak var blacklistClearActionView: DockSettingResetControlsRowView?
    private var currentBlacklistBundleIdentifier: String?
    private weak var focusOnHoverBlacklistMenu: NSMenu?
    private weak var focusOnHoverBlacklistClearActionView: DockSettingResetControlsRowView?
    private weak var dockSettingsMenu: NSMenu?
    private weak var dockPositionRowView: DockPositionRowView?
    private weak var dockAnimationSliderView: DockSettingSliderView?
    private weak var dockRevealDelaySliderView: DockSettingSliderView?
    private var dockSettingsPersistenceItems = [NSMenuItem]()
    private weak var dockSettingsPersistenceNoneRowView: DockSettingPersistenceRowView?
    private weak var restoreDockDefaultsRowView: DockSettingResetControlsRowView?
    private weak var dockIconClickMinimizeRowView: DockSettingPersistenceRowView?
    private weak var dockIconClickHideRowView: DockSettingPersistenceRowView?
    private weak var dockIconClickCycleRowView: DockSettingPersistenceRowView?
    private weak var launchAtLoginRowView: DockSettingPersistenceRowView?
    private var dockSettingsRestartInProgress = false
    private var dockRestartGeneration = 0
    private let dockRestartController = DockRestartController()
    private enum DockRestartReason: String {
        case preferences, manual, startup
    }
    private var dockRestartReason = DockRestartReason.preferences
    private lazy var startupDockRestart = DockStartupRestartCoordinator(environment: .init(
        isReady: { [weak self] in
            guard let self else { return false }
            return !self.isQuitting && !self.permissionRelaunchScheduled
                && !self.permissionSetupInProgress && !self.permissionContinuePending
                && !self.permissionRecovery.isRecovering
                && self.completedPermissionOnboarding
                && self.permissionMonitor.snapshot?.allGranted == true
                && self.accessibilityAccessGranted && self.inputMonitoringAccessGranted
                && self.automaticSuspensionReasons.isEmpty
                && self.dockAwayEnabled
        }, canRestart: { [weak self] in
            self?.dockSettingsCanRestartDock == true
        }, restart: { [weak self] in
            guard let self else { return }
            let generation = self.beginDockRestart(reason: .startup)
            self.restartDock(generation: generation)
        }, schedule: { delay, work in
            DockLifecycleRunLoop.schedule(after: delay, work)
        }
    ))
    private weak var restartDockMenuItem: NSMenuItem?
    private weak var restartDockRowView: DockAwayMenuRowView?
    private var dockAwayStatusView: DockAwayStatusView!
    private var dockAwayEnabled = true
    private var activeStatusText = "Detecting…"
    private var activeDesktopStatusText: String?
    private let desktopSwitcher = DesktopSwitcher()
    private var desktopCreationInProgress = false
    private var suspendingBlackoutForNewDesktop = false
    private var statusMenuIsOpen = false
    /// The app a wallpaper explanation offered as the menu closes goes back to.
    private var wallpaperAccessReturnApplication: NSRunningApplication?
    private var settingsMenuPreviousApplication: NSRunningApplication?
    private var desktopTilesView: DesktopDisplaySectionsView?
    private var desktopDisplaySections: [DesktopDisplaySection] = []
    private var pendingDisplayLayoutRefresh = false
    private var displayAccentGlobalMonitor: Any?
    private var displayAccentLocalMonitor: Any?
    private var cachedAccentDisplayFrames: [(id: CGDirectDisplayID, frame: NSRect)] = []
    private var lastAccentDisplayFrame: NSRect?
    private var lastAccentDisplayID: CGDirectDisplayID?
    private var pendingSwipeEndRefreshWorkItem: DispatchWorkItem?
    private var desktopTilesMenuItem: NSMenuItem?
    private var desktopTileSnapshot: DesktopSelectionSnapshot?
    private var desktopIconRefreshGeneration: UInt = 0
    private var desktopIconRefreshTimer: Timer?
    private var desktopMenuRestoreTimer: Timer?
    private var desktopMenuRestoreGeneration: UInt = 0
    private var pendingDesktopMenuRestoreGeneration: UInt?
    private var pendingRestoredKeyboardSpaceID: UInt64?
    private weak var dockAwaySettingsMenu: NSMenu?
    private weak var desktopManagerRowView: DockSettingToggleRowView?
    private weak var desktopChangeTooltipMenu: NSMenu?
    private weak var desktopChangeTooltipRowView: DockSettingToggleRowView?
    private weak var desktopChangeTooltipDurationSliderView: DockSettingSliderView?
    private weak var menuBarPaddingSliderView: DockSettingSliderView?
    private weak var desktopChangeTooltipAppIconsRowView: DockSettingToggleRowView?
    /// Desktop app icons drawn once per app, shared by Desktop Manager and the pill.
    private let desktopTileIconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 48
        return cache
    }()
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private let desktopChangeTooltip = DesktopChangeTooltip()
    private static let keepMenuOpenOnDesktopSwitchKey = "keepMenuOpenOnDesktopSwitch"
    private weak var keepMenuOpenOnDesktopSwitchRowView: DockSettingPersistenceRowView?
    private var keepMenuOpenOnDesktopSwitch: Bool {
        get { UserDefaults.standard.bool(forKey: Self.keepMenuOpenOnDesktopSwitchKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.keepMenuOpenOnDesktopSwitchKey) }
    }
    private static let keepMenuOpenOnNewDesktopKey = "keepMenuOpenOnNewDesktop"
    private weak var keepMenuOpenOnNewDesktopRowView: DockSettingPersistenceRowView?
    private var keepMenuOpenOnNewDesktop: Bool {
        get { UserDefaults.standard.bool(forKey: Self.keepMenuOpenOnNewDesktopKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.keepMenuOpenOnNewDesktopKey) }
    }
    private weak var teleportCursorRowView: DockSettingPersistenceRowView?
    private weak var teleportWindowMoveRowView: DockSettingPersistenceRowView?
    private weak var lockSoundRowView: DockSettingPersistenceRowView?
    private weak var unlockSoundRowView: DockSettingPersistenceRowView?
    private weak var screenshotClipboardRowView: DockSettingPersistenceRowView?
    private weak var screenshotInstantCopyRowView: DockSettingPersistenceRowView?
    private weak var greenButtonFillRowView: DockSettingPersistenceRowView?
    private weak var menuBarBlackoutRowView: DockSettingPersistenceRowView?
    private weak var menuBarBlackoutAccessItem: NSMenuItem?
    private weak var desktopBoxWallpaperRowView: DockSettingPersistenceRowView?
    private weak var rainbowAppleMenuBarRowView: DockSettingPersistenceRowView?
    private weak var menuBarHoverMenusRowView: DockSettingPersistenceRowView?
    private let wallpaperAccessPrompt = WallpaperAccessPrompt()
    private let wallpaperPermissionConsentPrompt = WallpaperPermissionConsentPrompt()
    private weak var finderDeleteKeyRowView: DockSettingPersistenceRowView?
    private weak var forceClickMiddleClickRowView: DockSettingPersistenceRowView?
    private weak var quickLookCopyOrientationRowView: DockSettingPersistenceRowView?
    private weak var focusOnHoverEnabledRowView: DockSettingToggleRowView?
    private weak var focusOnHoverPointerStopRowView: DockSettingToggleRowView?
    private weak var focusOnHoverRaiseRowView: DockSettingToggleRowView?
    private weak var focusOnHoverDelaySliderView: DockSettingSliderView?
    private var keyboardNavigationRowViews: [DockSettingKeyRebindRowView] = []
    private weak var keyboardNavigationEnabledRowView: DockSettingToggleRowView?
    private weak var rightOptionArrowSwitchRowView: DockSettingToggleRowView?
    private weak var rightOptionSlashDeleteRowView: DockSettingToggleRowView?
    private var keyboardNavigationHandToggleRows: [NavigationHand: DockSettingHandToggleHeaderView] = [:]
    private weak var resetKeyboardControlsRowView: DockSettingResetControlsRowView?
    private weak var keyboardNavigationMenu: NSMenu?
    private weak var displayOrderMenu: NSMenu?
    private var displayOrderRows: [DisplayListOrder: DockSettingPersistenceRowView] = [:]
    private weak var missionControlMenu: NSMenu?
    private weak var focusOnHoverMenu: NSMenu?
    private weak var extrasMenu: NSMenu?
    private weak var advancedMenu: NSMenu?
    private var openShortcutHotKey: DockAwayHotKey?
    private var cursorTeleportManager: CursorTeleportManager?
    private let lockscreenSoundPlayer = LockscreenSoundPlayer()
    private let mutedVolumeMenuBarController = MutedVolumeMenuBarController()
    private let mutedSoundSetupPrompt = MutedSoundSetupPrompt()
    private weak var mutedVolumeMenuBarRow: DockSettingPersistenceRowView?
    private lazy var fullscreenVideoKeyboardLightController = FullscreenVideoKeyboardLightController { [weak self] in
        self?.dockWatcher?.currentFullscreenApplicationPIDs() ?? []
    }
    private weak var fullscreenVideoKeyboardLightRowView: DockSettingPersistenceRowView?
    private weak var keyboardLightTimeoutRowView: DockAwayMenuRowView?
    private var keyboardLightTimeoutChoiceRows: [(seconds: TimeInterval, row: DockSettingPersistenceRowView)] = []
    private let screenshotClipboardManager = ScreenshotClipboardManager.shared
    private let greenButtonFillController = GreenButtonFillController()
    private let menuBarBlackoutController = MenuBarBlackoutController()
    private let rainbowAppleMenuBarController = RainbowAppleMenuBarController()
    private let menuBarHoverMenusController = MenuBarHoverMenusController()
    private let finderDeleteKeyController = FinderDeleteKeyController()
    private let forceClickMiddleClickController = ForceClickMiddleClickController()
    private let rightOptionArrowSpaceSwitchController = RightOptionArrowSpaceSwitchController()
    private let quickLookCopyOrientationManager = QuickLookCopyOrientationManager()
    private let focusOnHoverController = FocusOnHoverController()
    private let dockIconClickMinimizeController = DockIconClickMinimizeController()
    private let chromiumWebAppPlacementController = ChromiumWebAppPlacementController()
    private weak var chromiumWebAppPlacementRowView: DockSettingPersistenceRowView?
    private let desktopKeyboardCapture = DesktopMenuKeyboardCapture()
    private var menuPointerLockMonitor: Any?
    private var isTeleportCursorEnabled: Bool {
        get {
            CursorTeleportPreference.isAppActivationTeleportEnabled
        }
        set {
            CursorTeleportPreference.isAppActivationTeleportEnabled = newValue
        }
    }
    private var isTeleportWindowMoveEnabled: Bool {
        get {
            CursorTeleportPreference.isWindowMoveTeleportEnabled
        }
        set {
            CursorTeleportPreference.isWindowMoveTeleportEnabled = newValue
        }
    }
    private var isDesktopManagerEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: Self.desktopManagerEnabledKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.desktopManagerEnabledKey)
        }
    }
    private var isOpenShortcutEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: Self.openDockAwayShortcutEnabledKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.openDockAwayShortcutEnabledKey)
        }
    }
    private var desktopMenuStatus: String? {
        guard let snapshot = desktopTileSnapshot else { return activeDesktopStatusText }
        guard let index = snapshot.desktopIDs.firstIndex(of: snapshot.currentID) else {
            return "Desktop: Fullscreen"
        }
        return "Desktop: \(index + 1) of \(snapshot.desktopIDs.count)"
    }
    private var automaticSuspensionReasons = Set<AutomaticSuspensionReason>()
    private var accessibilityPermissionMissing = false
    private var accessibilityPermissionPartiallyGranted = false
    private var accessibilitySettingsVisitInProgress = false
    private var inputMonitoringPermissionMissing = false
    private let sapoSetupGuidePopover = SapoSetupGuidePopover()
    private var multitouchUnavailable = false
    private var dockShortcutWarning: String?

    private var dockShortcutWarningVisible: Bool {
        statusAppearsActive && dockShortcutWarning != nil
    }

    func updateDockShortcutWarning(_ message: String?) {
        guard dockShortcutWarning != message else { return }
        dockShortcutWarning = message
        updateDockAwayMenuState()
    }
    private var permissionSetupInProgress = false
    private var permissionSetupWindow: NSPanel?
    private weak var permissionSetupView: PermissionSetupView?
    private let permissionMonitor = PermissionMonitor()
    private let runtimePermissionAccess = RuntimePermissionAccess()
    private let permissionConfirmation = PermissionCompletionConfirmation()
    private var permissionRecovery = PermissionRecoveryState(
        relaunchAlreadyAttempted: UserDefaults.standard.bool(
            forKey: AppDelegate.automaticPermissionRelaunchAttemptedKey
        )
    )
    private var permissionContinuePending = false
    /// Set once a Continue check has run long enough to say so on screen.
    private var permissionContinueCheckIsSlow = false
    private var permissionContinueGeneration = 0
    private var permissionSetupRequested = false
    private var permissionSetupTimer: Timer?
    private weak var permissionSetupContinueButton: NSButton?
    private weak var permissionSetupLaunchAtLoginRowView: DockSettingPersistenceRowView?
    private weak var permissionSetupDesktopManagerRowView: OnboardingDesktopManagerRowView?
    private lazy var separateSpacesPreferenceController = SeparateSpacesPreferenceController()
    private weak var permissionSetupSeparateSpacesRowView: OnboardingSeparateSpacesRowView?
    private var nextSeparateSpacesRefresh: TimeInterval = 0
    private weak var permissionSetupKeyboardSettingsView: OnboardingKeyboardSettingsView?
    /// The welcome page's Launch at Login, Quit and Continue.
    private weak var permissionSetupFooterRow: NSView?
    private weak var permissionSetupExtrasView: OnboardingExtrasView?
    private var menuBarAppearanceObservation: NSKeyValueObservation?
    /// Whether the menu bar indicator was last drawn for a dark menu bar.
    private var renderedMenuBarIsDark: Bool?
    /// The indicator is a template image macOS tints itself, so it needs no
    /// redraw when the menu bar turns light or dark.
    private var statusIndicatorIsTemplate = false
    /// Lets a newer page transition supersede one still animating.
    private var onboardingTransitionGeneration = 0
    private weak var permissionSetupFirstPageView: OnboardingPermissionsPageView?
    private var permissionSetupFirstPageConstraints = [NSLayoutConstraint]()
    private var permissionSetupKeyboardPageConstraints = [NSLayoutConstraint]()
    private var onboardingCurrentStep = 1
    private var inputMonitoringSettingsVisitInProgress = false
    private var inputMonitoringRestartPending: Bool {
        permissionMonitor.snapshot?.inputMonitoringGranted == true
            && !processInputMonitoringAccessGranted
    }
    private var permissionRelaunchScheduled = false
    private var permissionRelaunchIsAutomatic = false
    private var isPermissionRelaunching = false
    private var permissionHealthTimer: Timer?
    private var frontmostAppObserverToken: UUID?
    private var lastFrontmostBundleIdentifier: String?
    private var hasAppliedPermissionSnapshot = false
    private var lastAppliedPermissionSnapshot: PermissionSnapshot?
    private var lastAppliedEffectiveAccess: (accessibility: Bool, inputMonitoring: Bool)?
    
    // The Unix signal trapper
    private var sigtermSource: DispatchSourceSignal?

    // DockWatcher publishes its existing live state reads here. This keeps the
    // menu-bar glyph current without a permanent cosmetic polling timer.
    private var glyphShowsDockVisible: Bool?
    /// Three or more fingers rest on the trackpad.
    private var desktopSwipeContactsActive = false
    private var desktopSwipeStartSnapshot: DesktopSelectionSnapshot?
    private var desktopBoundarySwipeHandledForCurrentGesture = false
    private var dockSwipeEventTap: EventTap?
    private var dockSwipeStartSnapshot: DesktopSelectionSnapshot?
    private var dockSwipeHandledForCurrentGesture = false
    /// The Dock arrows, kept apart from the status item's image, which holds
    /// the whole indicator once it's drawn as one template.
    private var statusGlyph: NSImage?

    // Four-finger pre-hide via private MultitouchSupport.
    // Set to false to keep the finger-count logging without acting on it.
    private let hideOnFourFingerTouch = true
    private let fourFingerThreshold = 4
    // Keep SHOW suppressed while the destination Space finishes landing.
    private let preHideRelease: TimeInterval = 0.60
    private var fourFingersDown = false
    private var fourFingerStartedWithKnownState = false
    private var fourFingerStartedInMissionControl = false
    private let multitouch = MultitouchWatcher()

    private var processInputMonitoringAccessGranted: Bool {
        runtimePermissionAccess.snapshot?.inputMonitoringGranted == true
    }

    private var inputMonitoringAccessGranted: Bool {
        permissionMonitor.snapshot?.inputMonitoringGranted == true
            && processInputMonitoringAccessGranted
    }

    private var accessibilityAccessGranted: Bool {
        permissionMonitor.snapshot?.accessibilityGranted == true
            && runtimePermissionAccess.snapshot?.accessibilityGranted == true
    }

    private var permissionRestartRequired: Bool {
        permissionMonitor.snapshot?.allGranted == true
            && (!accessibilityAccessGranted || !inputMonitoringAccessGranted)
    }

    private var permissionRecoveryRequired: Bool {
        permissionMonitor.snapshot == nil || accessibilityPermissionMissing
            || inputMonitoringPermissionMissing || permissionRestartRequired
    }

    private var completedPermissionOnboarding: Bool {
        UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey)
            && !MajorReleaseOnboarding.needsPresentation()
    }

    private var canRecoverPermissionsWithoutOnboarding: Bool {
        PermissionRecoveryState.canRecoverWithoutOnboarding(
            setupCompleted: UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey),
            onboardingRequired: MajorReleaseOnboarding.needsPresentation(),
            onboardingInProgress: permissionSetupInProgress
        )
    }


    func applicationDidFinishLaunching(_ notification: Notification) {
        // DockAway follows the system's Light or Dark appearance. Drop the
        // Theme choice saved by 2.1.1 and earlier.
        UserDefaults.standard.removeObject(forKey: "dockAwayTheme")
        dockAwayDebugLog("🚀 APP LAUNCHED")
        if UserDefaults.standard.bool(forKey: Self.permissionRelaunchWasPausedKey) {
            dockAwayEnabled = false
            UserDefaults.standard.removeObject(forKey: Self.permissionRelaunchWasPausedKey)
        }
        if UserDefaults.standard.bool(forKey: Self.dockAwayPausedKey) {
            dockAwayEnabled = false
        }
        screenshotClipboardManager.isPaused = !dockAwayEnabled
        mutedVolumeMenuBarController.recoverPreviousSession()
        mutedVolumeMenuBarController.onDisabled = { [weak self] reason in
            guard let self else { return }
            self.mutedVolumeMenuBarRow?.setOn(false)
            self.extrasDidChange()
            // Only after moving away from Show When Active, such as to Always
            // Show: choosing Show When Active itself, while muted, is what
            // turned it off, so that can't be the cue to turn it on again.
            if case .changedInSettings(let mode) = reason, let mode, mode != 2 {
                self.watchForMutedSoundReturn()
            }
            self.showMutedSoundDisabledPopover(reason)
        }
        if dockAwayEnabled {
            mutedVolumeMenuBarController.setEnabled(UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey))
        }
        // Still waiting from before a relaunch for Sound to come back.
        if UserDefaults.standard.bool(forKey: Self.mutedSoundAwaitingReturnKey),
           !UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey) {
            watchForMutedSoundReturn()
        }
        fullscreenVideoKeyboardLightController.recoverPreviousSession()
        if dockAwayEnabled {
            fullscreenVideoKeyboardLightController.setEnabled(
                UserDefaults.standard.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey)
            )
        }
        // Desktop boxes show wallpapers only from places DockAway may read
        // without macOS asking: anywhere ordinary, or a protected folder the
        // black menu bar has already let macOS ask about.
        DesktopWallpaperThumbnails.shared.canRead = { url in
            var removable = false, network = false
            if url.path.hasPrefix("/Volumes/"),
               let volume = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey,
                                                              .volumeIsLocalKey]) {
                removable = volume.volumeIsRemovable == true || volume.volumeIsEjectable == true
                network = volume.volumeIsLocal == false
            }
            guard let location = MenuBarBlackoutDecision.askingLocation(
                of: url.path, home: NSHomeDirectory(), volumeIsRemovable: removable, volumeIsNetwork: network
            ) else { return true }
            let allowed = UserDefaults.standard.stringArray(forKey: "menuBarBlackoutWallpaperLocationsAsked") ?? []
            return allowed.contains(location.rawValue)
        }
        menuBarBlackoutController.isSuspended = { [weak self] in
            guard let self else { return false }
            return self.dockWatcher?.isMissionControlActive == true
                || self.dockWatcher?.suppressMissionControlAssistants == true
                || self.suspendingBlackoutForNewDesktop
        }
        menuBarBlackoutController.currentSpaceID = { [weak self] display in
            self?.dockWatcher?.desktopSelection(on: display)?.currentID
        }
        menuBarBlackoutController.currentDesktopIsFullscreen = { [weak self] display in
            guard let selection = self?.dockWatcher?.desktopSelection(on: display) else { return false }
            return selection.fullscreenSpaceIDs.contains(selection.currentID)
        }
        menuBarBlackoutController.restoreToEveryDesktop = { restoreWindowToEveryDesktop($0, "Black menu bar") }
        menuBarBlackoutController.isSwitchingDesktops = { [weak self] in
            self?.desktopSwitcher.isSwitching == true
        }
        menuBarBlackoutController.adjacentDesktops = { [weak self] display in
            self?.dockWatcher?.adjacentDesktops(on: display) ?? (previous: nil, next: nil)
        }
        menuBarBlackoutController.windowIDsOnDesktop = { [weak self] desktop in
            self?.dockWatcher?.windowIDs(onDesktop: desktop)
        }
        // DockAway's own menu bar item shows which text color its menu bar has.
        menuBarBlackoutController.menuBarTextIsWhite = { [weak self] display in
            // While its menu is open, the highlighted button may not report the
            // menu bar's appearance.
            guard let self, let button = self.statusItem?.button, button.window?.screen?.displayID == display,
                  !self.statusMenuIsOpen, !button.isHighlighted else { return nil }
            return Self.isDark(button.effectiveAppearance)
        }
        menuBarBlackoutController.wallpaperAccessNeeded = { [weak self] blocked in
            self?.offerWallpaperAccess(blocked)
        }
        menuBarBlackoutController.wallpaperPermissionNeeded = { [weak self] blocked in
            self?.offerWallpaperAccess(blocked)
        }
        wallpaperAccessPrompt.onClose = { [weak self] in
            self?.menuBarBlackoutController.offerHeldBackExplanations()
        }
        menuBarBlackoutController.recoverPreviousSession()
        menuBarBlackoutController.setEnabled(
            UserDefaults.standard.bool(forKey: MenuBarBlackoutController.preferenceKey) && dockAwayEnabled
        )
        rainbowAppleMenuBarController.isSuspended = { [weak self] in
            self?.dockWatcher?.isMissionControlActive == true
        }
        rainbowAppleMenuBarController.currentDesktopIsFullscreen = { [weak self] display in
            guard let selection = self?.dockWatcher?.desktopSelection(on: display) else { return false }
            return selection.fullscreenSpaceIDs.contains(selection.currentID)
        }
        rainbowAppleMenuBarController.restoreToEveryDesktop = { restoreWindowToEveryDesktop($0, "Rainbow Apple logo") }
        rainbowAppleMenuBarController.setEnabled(
            UserDefaults.standard.bool(forKey: RainbowAppleMenuBarController.preferenceKey) && dockAwayEnabled
        )
        NSApp.setActivationPolicy(.accessory)

        // These are first-run defaults only. UserDefaults preserves any later
        // choice the user makes in the Update Frequency menu.
        UserDefaults.standard.register(defaults: [
            Self.checkForUpdatesAtLaunchKey: true,
            Self.desktopIndicatorAppearanceKey: DesktopIndicatorAppearance.systemText.rawValue,
            Self.desktopManagerEnabledKey: true,
            Self.openDockAwayShortcutEnabledKey: true,
            LockscreenSoundPlayer.Event.lock.preferenceKey: false,
            LockscreenSoundPlayer.Event.unlock.preferenceKey: false,
            FullscreenVideoKeyboardLightController.preferenceKey: false,
            ScreenshotClipboardManager.preferenceKey: false,
            GreenButtonFillController.preferenceKey: false,
            MenuBarBlackoutController.preferenceKey: false,
            RainbowAppleMenuBarController.preferenceKey: false,
            FinderDeleteKeyController.preferenceKey: false,
            ForceClickMiddleClickController.preferenceKey: false,
            QuickLookCopyOrientationManager.preferenceKey: false,
            FocusOnHoverController.enabledPreferenceKey: false,
            FocusOnHoverController.delayPreferenceKey: FocusOnHoverController.defaultDelay,
            FocusOnHoverController.waitsForPointerToStopPreferenceKey: false,
            FocusOnHoverController.raisesWindowPreferenceKey: false,
            FocusOnHoverController.protectedBundleIdentifiersPreferenceKey: [String](),
            DockIconClickMinimizeController.preferenceKey: false,
            DockIconClickMinimizeController.hidePreferenceKey: false,
            DockIconClickMinimizeController.cyclePreferenceKey: false,
            CursorTeleportPreference.appActivationPreferenceKey: true,
            CursorTeleportPreference.windowMovePreferenceKey: true,
            "moveCursorToSelectedDisplay": true,
            Self.keepMenuOpenOnDesktopSwitchKey: false,
            Self.keepMenuOpenOnNewDesktopKey: false,
            KeyboardNavigationPreferences.rightOptionArrowSwitchKey: false,
            KeyboardNavigationPreferences.rightOptionSlashDeleteKey: false,
            ChromiumWebAppPlacementController.preferenceKey: true,
            DisplayListOrder.preferenceKey: DisplayListOrder.activeFirst.rawValue
        ])

        // One display and two or more each keep their own indicator look and
        // switches, starting from what one display showed before.
        MenuBarIndicatorPreference.separateSingleDisplayLayout()
        MenuBarIndicatorPreference.ensureOneIsShown()
        separateSingleDisplayIndicatorStyle()

        desktopChangeTooltip.appIconProvider = { [weak self] spaceID, completion in
            self?.fetchDesktopApplicationIcons(for: spaceID, completion: completion)
        }
        desktopChangeTooltip.currentSpaceIDProvider = { [weak self] displayID in
            guard let watcher = self?.dockWatcher else { return nil }
            watcher.invalidateDesktopSelectionCache()
            return watcher.desktopSelection(on: displayID)?.currentID
        }
        desktopChangeTooltip.onAppIconClick = { [weak self] processIdentifier in
            self?.focusApplicationFromPill(processIdentifier)
        }
        desktopChangeTooltip.mustStepAside = { [weak self] in
            self?.dockWatcher?.isMissionControlActive == true
                || self?.dockWatcher?.suppressMissionControlAssistants == true
        }
        desktopChangeTooltip.restoreToEveryDesktop = { restoreWindowToEveryDesktop($0, "Desktop Change Pill") }
        #if DEBUG
        observeDebugDesktopSwipes()
        #endif

        if screenshotClipboardManager.isEnabled {
            screenshotClipboardManager.startMonitoring()
        }
        screenshotClipboardManager.updateThumbnailSuppression()

        setupSleepAndLockAwareness()
        setupMemoryPressureHandler()
        
        // Sparkle keeps scheduled checks gentle, while its updater delegate
        // reports every valid update path (manual, gentle, or automatic) so
        // DockAway can always surface the available version in its menu.
        // Defer initializing Sparkle when automatic checks are explicitly off.
        let automaticChecksExplicitlyDisabled =
            UserDefaults.standard.object(forKey: "SUEnableAutomaticChecks") != nil
            && !UserDefaults.standard.bool(forKey: "SUEnableAutomaticChecks")
        if !automaticChecksExplicitlyDisabled {
            _ = ensureUpdaterController()
        }

        checkForUpdatesAtLaunchIfEnabled()

        // Sparkle owns the selected schedule and remembers the last check date.
        // The independent launch toggle can request an immediate silent check.

        accessibilityPermissionMissing = true
        inputMonitoringPermissionMissing = !inputMonitoringAccessGranted
        setupMenuBar()
        updateStatusItemPausedLook()
        setupOpenShortcutHotKey()
        finderDeleteKeyController.isSuppressed = { [weak self] in
            self?.statusMenuIsOpen == true
        }
        rightOptionArrowSpaceSwitchController.isSuppressed = { [weak self] in
            guard let self else { return true }
            return self.statusMenuIsOpen
                || NSApp.modalWindow != nil
                || StatusMenuFocus.keepsFocusForWindow
                || DockSettingKeyRebindRowView.isRecording
                || !self.dockAwayEnabled
                || !self.automaticSuspensionReasons.isEmpty
                || self.dockWatcher?.isMissionControlActive == true
        }
        rightOptionArrowSpaceSwitchController.onSwitch = { [weak self] direction in
            self?.switchAdjacentDesktopFromRightOptionArrow(direction)
        }
        rightOptionArrowSpaceSwitchController.onDeleteDesktop = { [weak self] in
            self?.deleteCurrentDesktopFromRightOptionSlash()
        }
        // Mission Control's clicks and DockAway's own modal alerts go straight through.
        forceClickMiddleClickController.isSuppressed = { [weak self] in
            self?.statusMenuIsOpen == true
                || NSApp.modalWindow != nil
                || StatusMenuFocus.keepsFocusForWindow
                || self?.dockWatcher?.isMissionControlActive == true
        }
        // Tells a trackpad click from a mouse's. Reads synchronously from the
        // multitouch watcher so quick clicks never race a queued main-thread
        // update, and returns nil while the watcher is stopped or warming up.
        forceClickMiddleClickController.fingersOnTrackpad = { [weak self] in
            self?.multitouch.currentFingerCount
        }
        let teleportManager = CursorTeleportManager()
        teleportManager.isMissionControlActive = { [weak self] in
            self?.dockWatcher?.isMissionControlActive == true
        }
        teleportManager.onWindowMoveTransitionStarted = { [weak self] in
            self?.dockWatcher?.protectWindowMoveTransition()
        }
        DockStuckHoverController.shared.isMissionControlActiveOverride = { [weak self] in
            self?.dockWatcher?.isMissionControlActive == true
        }
        if dockAwayEnabled { teleportManager.start() }
        self.cursorTeleportManager = teleportManager
        dockIconClickMinimizeController.onWillHideApplication = { [weak self] in
            self?.cursorTeleportManager?.suppressNextApplicationActivationTeleport()
        }
        chromiumWebAppPlacementController.cursorTeleportManager = cursorTeleportManager
        chromiumWebAppPlacementController.currentSpaceProvider = { [weak self] displayID in
            self?.dockWatcher?.desktopSelection(on: displayID)?.currentID
        }
        dockIconClickMinimizeController.shouldPassThroughClick = { [weak self] pid in
            self?.chromiumWebAppPlacementController.recentlyRelocated(pid) == true
        }
        refreshChromiumWebAppPlacementController()
        refreshFinderDeleteKeyController()
        refreshForceClickMiddleClickController()
        refreshRightOptionArrowSpaceSwitchController()
        refreshDesktopBoundarySwipeObserver()
        refreshQuickLookCopyOrientationManager()
        focusOnHoverController.isSuppressed = { [weak self] in
            guard let self else { return true }
            // A DockAway alert keeps focus until it's answered; activating
            // another app under the pointer would also take the alert's
            // text field's I-beam away.
            return self.statusMenuIsOpen
                || NSApp.modalWindow != nil
                || StatusMenuFocus.keepsFocusForWindow
                || !self.dockAwayEnabled
                || !self.automaticSuspensionReasons.isEmpty
                || self.dockWatcher?.isMissionControlActive == true
        }
        refreshFocusOnHoverController()
        ScrollActivity.startWatching()
        startPermissionHealthMonitoring()
        if !automaticSuspensionReasons.isEmpty {
            applyAutomaticSuspensionToControllers(suspended: true)
        }
        runtimePermissionAccess.start { [weak self] in
            guard let self, !self.isQuitting else { return }
            // A local capability result must never replace the independently
            // observed System Settings state, or force an early setup decision.
            if self.permissionMonitor.snapshot != nil || !self.permissionMonitor.state.isChecking {
                self.applyPermissionSnapshot(self.permissionMonitor.snapshot)
            }
        }
        requestAccessibilityPermission()
        
        // Arm the signal trapper
        setupSignalHandler()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshSeparateSpacesOnboardingRow()
        if !permissionContinuePending {
            permissionMonitor.refresh(force: true)
        }
        if dockShortcutWarning != nil, DockShortcut.current() != nil {
            updateDockShortcutWarning(nil)
            dockWatcher?.resetState()
        }

        // A trackpad or private-framework failure can be corrected while
        // DockAway is running. Retry when the app becomes active again so the
        // warning can clear without requiring a full relaunch.
        if monitoringShouldRun,
           !inputMonitoringPermissionMissing,
           dockWatcher?.isRunning == true,
           !multitouch.isRunning {
            startMultitouchPreHide()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard permissionSetupInProgress else { return false }
        NSApp.activate(ignoringOtherApps: true)
        permissionSetupWindow?.makeKeyAndOrderFront(nil)
        return true
    }

    // MARK: - Sleep & Session Awareness

    private var monitoringShouldRun: Bool {
        dockAwayEnabled
            && !accessibilityPermissionMissing
            && !inputMonitoringPermissionMissing
            && accessibilityAccessGranted
            && inputMonitoringAccessGranted
            && !permissionSetupInProgress
            && !permissionRelaunchScheduled
            && automaticSuspensionReasons.isEmpty
            && !dockSettingsRestartInProgress
            && !isQuitting
    }

    // Both permissions are required. The menu remains available for recovery
    // while the watcher and gesture monitoring are stopped.
    private var statusAppearsActive: Bool {
        monitoringShouldRun && !inputMonitoringPermissionMissing
    }

    private var multitouchWarningVisible: Bool {
        monitoringShouldRun
            && !inputMonitoringPermissionMissing
            && multitouchUnavailable
    }

    private var automaticSuspensionDetail: String {
        if dockSettingsRestartInProgress {
            return dockRestartReason == .preferences ? "Applying Dock settings" : "Restarting the macOS Dock"
        }
        if permissionMonitor.snapshot == nil {
            return "Unable to confirm permissions. Checking again…"
        }
        if permissionRestartRequired {
            if permissionRecovery.isRecovering || permissionRelaunchScheduled {
                return "Restoring permission access…"
            }
            return completedPermissionOnboarding
                ? "Restart DockAway to activate access"
                : "Finish setup to activate access"
        }
        if accessibilityPermissionMissing {
            if accessibilityPermissionPartiallyGranted {
                return "App control is limited to selected apps"
            }
            return AccessibilityTrust.usesSystemProtectionOverride
                ? "System & App Protection Override is off"
                : "Accessibility access is off"
        }
        if inputMonitoringPermissionMissing {
            return "Input Monitoring is off"
        }
        if automaticSuspensionReasons.contains(.screenLocked)
            || automaticSuspensionReasons.contains(.sessionInactive) {
            return "Screen locked"
        }
        if automaticSuspensionReasons.contains(.systemAsleep) {
            return "Mac sleeping"
        }
        if automaticSuspensionReasons.contains(.displayAsleep) {
            return "Display asleep"
        }
        if permissionSetupInProgress {
            return "Onboarding window is open"
        }
        return "App: ?"
    }

    /// Still "Active" while "Pause Auto-Hide" is on: everything else keeps working.
    private var activeStatusTitle: String { "DockAway: Active" }

    private var inactiveStatusTitle: String {
        if dockSettingsRestartInProgress {
            return dockRestartReason == .preferences ? "DockAway: Applying" : "DockAway: Restarting Dock"
        }
        if permissionRecoveryRequired && dockAwayEnabled {
            return "Permission Required"
        }
        if permissionSetupInProgress && dockAwayEnabled {
            return "Setup In Progress"
        }
        return "DockAway: Paused"
    }

    private var permissionActionTitle: String {
        permissionRestartRequired && !completedPermissionOnboarding
            ? "Finish Permission Setup" : "Restore Permissions"
    }

    // Stops all of DockAway's active monitoring while nobody can interact
    // with the desktop. Reasons are tracked independently because a Mac often
    // wakes while its display is still asleep or its user session is locked.
    private func setupSleepAndLockAwareness() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(macWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(macDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(displayDidSleep(_:)),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(displayDidWake(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidResignActive(_:)),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(sessionDidBecomeActive(_:)),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )

        // macOS has public sleep and user-session notifications, but no public
        // notification dedicated specifically to Lock Screen. loginwindow's
        // distributed notifications provide the immediate lock/unlock edge.
        let distributedCenter = DistributedNotificationCenter.default()
        distributedCenter.addObserver(
            self,
            selector: #selector(screenDidLock(_:)),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        distributedCenter.addObserver(
            self,
            selector: #selector(screenDidUnlock(_:)),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )

        // Cover an app launch that occurs while this user session is already
        // locked or switched out, before a fresh notification can arrive.
        refreshCurrentSessionState()
    }

    private func refreshCurrentSessionState() {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return }

        if session["CGSSessionScreenIsLocked"] as? Bool == true {
            automaticSuspensionReasons.insert(.screenLocked)
        }
        if session[kCGSessionOnConsoleKey as String] as? Bool == false {
            automaticSuspensionReasons.insert(.sessionInactive)
        }
    }

    @objc private func macWillSleep(_ notification: Notification) {
        suspendMonitoring(for: .systemAsleep)
    }

    @objc private func macDidWake(_ notification: Notification) {
        clearAutomaticSuspension(.systemAsleep)
    }

    @objc private func displayDidSleep(_ notification: Notification) {
        suspendMonitoring(for: .displayAsleep)
    }

    @objc private func displayDidWake(_ notification: Notification) {
        clearAutomaticSuspension(.displayAsleep)
    }

    @objc private func sessionDidResignActive(_ notification: Notification) {
        suspendMonitoring(for: .sessionInactive)
    }

    @objc private func sessionDidBecomeActive(_ notification: Notification) {
        clearAutomaticSuspension(.sessionInactive)
    }

    @objc private func screenDidLock(_ notification: Notification) {
        if dockAwayEnabled { lockscreenSoundPlayer.playIfEnabled(.lock) }
        suspendMonitoring(for: .screenLocked)
    }

    @objc private func screenDidUnlock(_ notification: Notification) {
        clearAutomaticSuspension(.screenLocked)
        if dockAwayEnabled { lockscreenSoundPlayer.playIfEnabled(.unlock) }
    }

    private func suspendMonitoring(for reason: AutomaticSuspensionReason) {
        desktopChangeTooltip.dismiss()
        let wasMonitoringAllowed = automaticSuspensionReasons.isEmpty
        automaticSuspensionReasons.insert(reason)

        guard wasMonitoringAllowed else {
            updateDockAwayMenuState()
            return
        }

        fourFingersDown = false
        fourFingerStartedInMissionControl = false
        pendingSwipeEndRefreshWorkItem?.cancel()
        pendingSwipeEndRefreshWorkItem = nil
        dockWatcher?.stop()
        multitouch.stop()
        stopDesktopBoundarySwipeObserver()
        permissionMonitor.stop()
        permissionRecovery.cancel()
        cancelAutomaticPermissionRelaunch()
        permissionContinueGeneration += 1
        if runtimePermissionAccess.isChecking {
            runtimePermissionAccess.invalidate()
        }
        permissionContinuePending = false
        permissionSetupTimer?.invalidate()
        permissionSetupTimer = nil
        applyAutomaticSuspensionToControllers(suspended: true)
        updatePermissionHealthTimerState()
        renderPermissionSetupState()
        updateDockAwayMenuState()
        dockAwayDebugLog("🌙 DockAway monitoring suspended: \(automaticSuspensionDetail)")
    }

    private func applyAutomaticSuspensionToControllers(suspended: Bool) {
        focusOnHoverController.setSuspended(suspended)
        quickLookCopyOrientationManager.setSuspended(suspended)
        screenshotClipboardManager.setSuspended(suspended)
        menuBarBlackoutController.setSystemAway(suspended)
        rainbowAppleMenuBarController.setSystemAway(suspended)
        WindowSnapshotHub.shared.setSystemAway(suspended)
        if suspended {
            pauseMutedSoundReturnTimer()
            mutedVolumeMenuBarController.stop()
            fullscreenVideoKeyboardLightController.stop()
            forceClickMiddleClickController.stop()
            rightOptionArrowSpaceSwitchController.setEnabled(false)
            stopDesktopBoundarySwipeObserver()
            cursorTeleportManager?.stop()
            if let monitor = displayAccentGlobalMonitor { NSEvent.removeMonitor(monitor) }
            if let monitor = displayAccentLocalMonitor { NSEvent.removeMonitor(monitor) }
            displayAccentGlobalMonitor = nil
            displayAccentLocalMonitor = nil
            cachedAccentDisplayFrames.removeAll()
            lastAccentDisplayFrame = nil
            lastAccentDisplayID = nil
        } else {
            resumeMutedSoundReturnTimerIfNeeded()
            if dockAwayEnabled {
                cursorTeleportManager?.start()
                refreshForceClickMiddleClickController()
                refreshRightOptionArrowSpaceSwitchController()
                refreshDesktopBoundarySwipeObserver()
                if UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey) {
                    let accepted = mutedVolumeMenuBarController.setEnabled(true)
                    mutedVolumeMenuBarRow?.setOn(accepted)
                }
                if UserDefaults.standard.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey) {
                    fullscreenVideoKeyboardLightController.setEnabled(true)
                }
            }
            configureDisplayAccentTracking()
        }
    }

    private func setupMemoryPressureHandler() {
        guard memoryPressureSource == nil else { return }
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.desktopTileIconCache.removeAllObjects()
                DesktopWallpaperThumbnails.shared.purgeCaches()
                self.desktopChangeTooltip.purgeCaches()
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func clearAutomaticSuspension(_ reason: AutomaticSuspensionReason) {
        guard automaticSuspensionReasons.remove(reason) != nil else { return }

        // A wake event can arrive while loginwindow is still presenting the
        // Lock Screen. Re-read the session for wake events, but trust explicit
        // unlock/session-active notifications: the session dictionary can lag
        // those notifications briefly and would otherwise re-suspend forever.
        if reason != .screenLocked, reason != .sessionInactive {
            refreshCurrentSessionState()
        }
        guard automaticSuspensionReasons.isEmpty else {
            updateDockAwayMenuState()
            return
        }

        applyAutomaticSuspensionToControllers(suspended: false)
        if permissionSetupInProgress {
            startPermissionSetupTimerIfNeeded()
        }
        updatePermissionHealthTimerState()

        guard dockAwayEnabled, !isQuitting else {
            updateDockAwayMenuState()
            return
        }

        permissionMonitor.refresh(force: true)

        // Window Server can still be settling immediately after unlock. The
        // first check is instant; this quiet second pass corrects a stale list.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.monitoringShouldRun else { return }
            self.dockWatcher?.resetState()
        }
        dockAwayDebugLog("☀️ DockAway monitoring resumed")
    }

    private func startMonitoringIfAllowed(resetState: Bool = false) {
        guard monitoringShouldRun else { return }
        guard accessibilityAccessGranted else {
            accessibilityPermissionWasRevoked()
            return
        }

        if dockWatcher == nil {
            dockWatcher = DockWatcher()
        }
        dockWatcher.autoHidePaused = autoHidePaused
        dockWatcher.start()
        startMultitouchPreHide()
        applyStatusIcon(dockVisible: isDockCurrentlyVisible())
        refreshDesktopTiles()
        updateMenuBarDesktopBadge()
        updateDockAwayMenuState()

        if resetState {
            dockWatcher.resetState()
        }
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        // variableLength, not squareLength: the glyph is 22x16pt, so a square
        // status item clips the wider chevron lockup.
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        // The menu bar turns light or dark with the wallpaper behind it, not
        // just with dark mode, so redraw the indicator whenever it flips.
        menuBarAppearanceObservation = statusItem.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async {
                self?.menuBarAppearanceDidChange()
                self?.menuBarBlackoutController.menuBarAppearanceDidChange()
            }
        }
        applyStatusIcon(dockVisible: isDockCurrentlyVisible())
        updateMenuBarDesktopBadge()
        buildMenu()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleSpaceDidChange),
            name: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(self, selector: #selector(handleSpaceDidChange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    @objc private func handleSpaceDidChange() {
        focusOnHoverController.beginSpaceTransition()
        refreshDesktopTiles()
        updateMenuBarDesktopBadge()
        refreshDesktopIndicatorAppearanceMenu()
        refreshDisplayOrderMenu()
        statusItemSpaceRefresh.spaceDidChange()
    }

    private func repaintStatusItemAfterSpaceChange() {
        guard !isQuitting, !statusMenuIsOpen, let button = statusItem?.button else { return }
        // Rebuild the current content, not a captured desktop number. Invalidate
        // the existing native button after the destination presentation settles;
        // never hide/recreate the status item or change its system-owned window.
        updateMenuBarDesktopBadge(refreshMenu: false)
        button.invalidateIntrinsicContentSize()
        button.needsLayout = true
        button.needsDisplay = true
        button.layoutSubtreeIfNeeded()
        button.displayIfNeeded()
        button.window?.displayIfNeeded()
    }

    /// One desktop count or one per display. Each remembers its own look and
    /// switches, and the menu edits whichever is showing.
    private var indicatorLayout: MenuBarIndicatorLayout {
        MenuBarIndicatorLayout(indicatorCount: desktopDisplaySections.count)
    }

    private var currentDesktopIndicatorAppearance: DesktopIndicatorAppearance {
        DesktopIndicatorPreference.isEnabled(for: indicatorLayout) ? .systemText : .none
    }

    private var indicatorEditingDisplay: String?

    private func indicatorDisplayKey(_ id: CGDirectDisplayID) -> String {
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            return CFUUIDCreateString(nil, uuid) as String
        }
        return "display-\(id)"
    }

    private func displayTextStyle(_ key: String) -> DesktopIndicatorTextStyle {
        guard let data = UserDefaults.standard.dictionary(forKey: "displayIndicatorStyles")?[key] as? Data,
              var style = try? JSONDecoder().decode(DesktopIndicatorTextStyle.self, from: data) else { return globalDesktopTextStyle }
        if style.accentOnlyWhenActive == nil { style.accentOnlyWhenActive = globalDesktopTextStyle.accentOnlyWhenActive }
        if style.fillOnlyWhenActive == nil { style.fillOnlyWhenActive = globalDesktopTextStyle.fillOnlyWhenActive }
        if style.pillOnlyWhenActive == nil { style.pillOnlyWhenActive = globalDesktopTextStyle.pillOnlyWhenActive }
        if style.pillPaddingHorizontal == nil { style.pillPaddingHorizontal = globalDesktopTextStyle.pillPaddingHorizontal }
        if style.pillPaddingVertical == nil { style.pillPaddingVertical = globalDesktopTextStyle.pillPaddingVertical }
        return style
    }

    private var cleanDesktopTextStyle: DesktopIndicatorTextStyle {
        if indicatorLayout == .singleDisplay { return singleDisplayIndicatorStyle }
        return indicatorEditingDisplay.map { displayTextStyle($0) } ?? globalDesktopTextStyle
    }

    private var singleDisplayTextStyle: DesktopIndicatorTextStyle {
        singleDisplayIndicatorStyle.resolvedForDisplay(isActive: true)
    }

    /// The one-display look, separate from the All Displays and per-display
    /// styles used with two or more displays.
    private var singleDisplayIndicatorStyle: DesktopIndicatorTextStyle {
        if let data = UserDefaults.standard.data(forKey: SingleDisplayIndicatorStyle.key),
           let style = try? JSONDecoder().decode(DesktopIndicatorTextStyle.self, from: data) {
            return style
        }
        return desktopDisplaySections.first.map { displayTextStyle(indicatorDisplayKey($0.snapshot.displayID)) }
            ?? globalDesktopTextStyle
    }

    /// Gives the one-display layout its own look the first time, starting
    /// from what one display showed before.
    private func separateSingleDisplayIndicatorStyle() {
        let defaults = UserDefaults.standard
        guard defaults.data(forKey: SingleDisplayIndicatorStyle.key) == nil else { return }
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var online = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &online, &count)
        online = Array(online.prefix(Int(count)))
        let overrides = Set((defaults.dictionary(forKey: "displayIndicatorStyles") ?? [:]).keys)
        let start = SingleDisplayIndicatorStyle.startingOverrideKey(
            overrideKeys: overrides,
            builtInKey: online.first { CGDisplayIsBuiltin($0) != 0 }.map(indicatorDisplayKey),
            onlineKeys: online.map(indicatorDisplayKey))
        let style = start.map { displayTextStyle($0) } ?? globalDesktopTextStyle
        if let data = try? JSONEncoder().encode(style) {
            defaults.set(data, forKey: SingleDisplayIndicatorStyle.key)
        }
    }

    private var globalDesktopTextStyle: DesktopIndicatorTextStyle {
        let defaults = UserDefaults.standard
        let legacy = defaults.integer(forKey: Self.desktopIndicatorAppearanceKey)
        let badge = (defaults.object(forKey: Self.desktopIndicatorTextBadgeKey) as? Int)
            .flatMap(DesktopIndicatorTextStyle.Badge.init(rawValue:)) ?? (legacy == 4 ? .filled : .none)
        let hierarchical = defaults.object(forKey: Self.desktopIndicatorHierarchyKey) as? Bool ?? (legacy == 5)
        let accent = defaults.object(forKey: Self.desktopIndicatorAccentKey) as? Bool ?? true
        let slash = defaults.object(forKey: Self.desktopIndicatorSlashKey) as? Bool ?? (legacy == 2)
        let separator = defaults.string(forKey: Self.desktopIndicatorSeparatorKey)
            .flatMap(DesktopIndicatorTextStyle.Separator.init(rawValue:)) ?? (slash ? .slash : .of)
        let pill = defaults.object(forKey: Self.desktopIndicatorPillKey) as? Bool ?? (legacy == 3)
        let encapsulate = defaults.bool(forKey: Self.desktopIndicatorEncapsulateKey)
        let round = defaults.bool(forKey: Self.desktopIndicatorRoundPillKey)
        let opacity = defaults.object(forKey: "desktopIndicatorPillOpacity") as? Double ?? 0.08
        let paddingH = defaults.object(forKey: "desktopIndicatorPillPaddingH") as? Double ?? 8.0
        let paddingV = defaults.object(forKey: "desktopIndicatorPillPaddingV") as? Double ?? 3.0
        let cornerRadius = defaults.object(forKey: Self.desktopIndicatorPillCornerRadiusKey) as? Double
        return DesktopIndicatorTextStyle(badge: badge, hierarchical: hierarchical, usesAccentColor: accent, separator: separator, usesPill: pill, pillOpacity: opacity, encapsulatesDockIndicator: encapsulate, pillCornerRadius: cornerRadius, usesRoundPill: round,
            accentOnlyWhenActive: defaults.bool(forKey: "accentActiveDisplayCount"),
            fillOnlyWhenActive: defaults.bool(forKey: "fillActiveDisplayCount"),
            pillOnlyWhenActive: defaults.bool(forKey: "pillActiveDisplayOnly"),
            pillPaddingHorizontal: paddingH,
            pillPaddingVertical: paddingV)
    }

    private func saveCleanDesktopTextStyle(_ style: DesktopIndicatorTextStyle) {
        if indicatorLayout == .singleDisplay {
            // One display's look never touches the styles for two or more.
            if let data = try? JSONEncoder().encode(style) {
                UserDefaults.standard.set(data, forKey: SingleDisplayIndicatorStyle.key)
            }
            return
        }
        var overrides = UserDefaults.standard.dictionary(forKey: "displayIndicatorStyles") ?? [:]
        if let key = indicatorEditingDisplay {
            overrides[key] = try? JSONEncoder().encode(style)
            UserDefaults.standard.set(overrides, forKey: "displayIndicatorStyles")
            return
        }
        // All Displays changes only the edited properties, preserving other differences.
        if let oldData = try? JSONEncoder().encode(globalDesktopTextStyle),
           let newData = try? JSONEncoder().encode(style),
           let old = try? JSONSerialization.jsonObject(with: oldData) as? [String: Any],
           let new = try? JSONSerialization.jsonObject(with: newData) as? [String: Any] {
            for (key, value) in overrides {
                guard let data = value as? Data,
                      var fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                for (field, value) in new where !NSDictionary(dictionary: [field: value]).isEqual(to: [field: old[field] as Any]) {
                    fields[field] = value
                }
                overrides[key] = try? JSONSerialization.data(withJSONObject: fields)
            }
            UserDefaults.standard.set(overrides, forKey: "displayIndicatorStyles")
        }
        UserDefaults.standard.set(style.badge.rawValue, forKey: Self.desktopIndicatorTextBadgeKey)
        UserDefaults.standard.set(style.fillOnlyWhenActive ?? false, forKey: "fillActiveDisplayCount")
        UserDefaults.standard.set(style.accentOnlyWhenActive ?? false, forKey: "accentActiveDisplayCount")
        UserDefaults.standard.set(style.accentOnlyWhenActive ?? false, forKey: "accentedActiveDisplayCount")
        UserDefaults.standard.set(style.hierarchical, forKey: Self.desktopIndicatorHierarchyKey)
        UserDefaults.standard.set(style.usesAccentColor, forKey: Self.desktopIndicatorAccentKey)
        UserDefaults.standard.set(style.separator.rawValue, forKey: Self.desktopIndicatorSeparatorKey)
        UserDefaults.standard.set(style.usesPill, forKey: Self.desktopIndicatorPillKey)
        UserDefaults.standard.set(style.pillOpacity, forKey: "desktopIndicatorPillOpacity")
        UserDefaults.standard.set(style.encapsulatesDockIndicator, forKey: Self.desktopIndicatorEncapsulateKey)
        UserDefaults.standard.set(style.usesRoundPill, forKey: Self.desktopIndicatorRoundPillKey)
        UserDefaults.standard.set(style.pillCornerRadius, forKey: Self.desktopIndicatorPillCornerRadiusKey)
        UserDefaults.standard.set(style.pillOnlyWhenActive ?? false, forKey: "pillActiveDisplayOnly")
        UserDefaults.standard.set(style.pillPaddingHorizontal ?? 8.0, forKey: "desktopIndicatorPillPaddingH")
        UserDefaults.standard.set(style.pillPaddingVertical ?? 3.0, forKey: "desktopIndicatorPillPaddingV")
    }

    private func currentDesktopInfo() -> (current: Int, total: Int, isFS: Bool) {
        if let snapshot = desktopTileSnapshot {
            let total = max(1, snapshot.desktopIDs.count)
            if let index = snapshot.desktopIDs.firstIndex(of: snapshot.currentID) {
                return (index + 1, total, false)
            } else {
                return (1, total, true)
            }
        } else if let text = activeDesktopStatusText {
            if text == "Desktop: Fullscreen" {
                return (1, 1, true)
            } else if text.hasPrefix("Desktop: ") {
                let rest = text.dropFirst("Desktop: ".count)
                let parts = rest.components(separatedBy: " of ")
                if parts.count == 2, let c = Int(parts[0]), let t = Int(parts[1]) {
                    return (c, max(1, t), false)
                }
            }
        }
        // Without desktop data, for example before access is granted, the
        // counts are unknown and the indicator shows "? of ?".
        return (0, 0, false)
    }

    private static func makePillBadgeImage(text: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold)
        let textSize = (text as NSString).size(withAttributes: [.font: font])
        let width = max(30, textSize.width + 12)
        let height: CGFloat = 16
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            NSColor(white: 0.35, alpha: 0.7).setFill()
            path.fill()

            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = .center
            let str = NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: NSColor.white,
                .paragraphStyle: pStyle
            ])
            str.draw(in: NSRect(x: 0, y: (height - textSize.height) / 2 - 0.5, width: width, height: textSize.height))
            return true
        }
    }

    private static func makeActiveBoxImage(numberText: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        let textSize = (numberText as NSString).size(withAttributes: [.font: font])
        let width = max(15, textSize.width + 6)
        let height: CGFloat = 15
        return NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: 3.5, yRadius: 3.5)
            NSColor.systemBlue.setFill()
            path.fill()

            let pStyle = NSMutableParagraphStyle()
            pStyle.alignment = .center
            let str = NSAttributedString(string: numberText, attributes: [
                .font: font,
                .foregroundColor: NSColor.white,
                .paragraphStyle: pStyle
            ])
            str.draw(in: NSRect(x: 0, y: (height - textSize.height) / 2 - 0.5, width: width, height: textSize.height))
            return true
        }
    }

    /// The Dock arrows in the menu bar. MenuBarIndicatorPreference never lets
    /// both indicators be off; the fallback only guards an unexpected state.
    private var showsMenuBarDockIndicator: Bool {
        MenuBarIndicatorPreference.isDockIndicatorEnabled(for: indicatorLayout)
            || currentDesktopIndicatorAppearance == .none
    }

    private func menuBarAppearanceDidChange() {
        guard !statusIndicatorIsTemplate, let button = statusItem?.button,
              Self.isDark(button.effectiveAppearance) != renderedMenuBarIsDark else { return }
        // While its menu is open, the highlighted button may not report the
        // menu bar's appearance, and redrawing the status item can close the
        // menu. Check again once it closes.
        guard !statusMenuIsOpen, !button.isHighlighted else {
            dockAwayDebugLog("Menu bar appearance changed while the menu was open; redraw deferred")
            return
        }
        updateMenuBarDesktopBadge(refreshMenu: false)
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private var menuBarPadding: Double {
        min(Self.menuBarPaddingRange.upperBound,
            max(Self.menuBarPaddingRange.lowerBound, UserDefaults.standard.double(forKey: Self.menuBarPaddingKey)))
    }

    /// Widens the indicator's place in the menu bar by the padding on each
    /// side, its content centered. None leaves macOS to size it as usual.
    private func applyMenuBarPadding(_ padding: Double? = nil) {
        guard let statusItem, let button = statusItem.button else { return }
        let padding = padding ?? menuBarPadding
        guard padding > 0 else {
            if statusItem.length != NSStatusItem.variableLength { statusItem.length = NSStatusItem.variableLength }
            return
        }
        let length = button.intrinsicContentSize.width + Self.statusItemVariableInset + 2 * CGFloat(padding)
        if statusItem.length != length { statusItem.length = length }
    }

    private static func menuBarPaddingText(_ padding: Double) -> String {
        padding == 0 ? "None" : "\(Int(padding)) pt"
    }

    @objc private func previewMenuBarPadding(_ sender: NSSlider) {
        let padding = sender.doubleValue.rounded()
        menuBarPaddingSliderView?.setValue(padding, displayText: Self.menuBarPaddingText(padding))
        applyMenuBarPadding(padding)
    }

    private func setMenuBarPadding(_ value: Double) {
        let padding = min(Self.menuBarPaddingRange.upperBound, max(Self.menuBarPaddingRange.lowerBound, value.rounded()))
        UserDefaults.standard.set(padding, forKey: Self.menuBarPaddingKey)
        menuBarPaddingSliderView?.setValue(padding, displayText: Self.menuBarPaddingText(padding))
        applyMenuBarPadding()
    }

    private func updateMenuBarDesktopBadge(liveCustomization: Bool = false, refreshMenu: Bool = true) {
        // Keep the status item's anchor stable while a desktop drop settles.
        // menuDidClose applies the deferred appearance and number update.
        if refreshMenu { refreshDesktopIndicatorAppearanceMenu() }
        // Explicit appearance edits must remain visible while customizing, even
        // when an unrelated display-list update is waiting for tracking to end.
        if statusMenuIsOpen && pendingDisplayLayoutRefresh && !liveCustomization { return }
        guard let button = statusItem?.button else { return }
        defer { applyMenuBarPadding() }

        // Built in white ink, the indicator becomes a template image that
        // macOS tints along with the other menu bar icons, the moment the menu
        // bar turns light or dark. One with color can't be a template, so its
        // colors are chosen for the menu bar's own appearance instead.
        let menuBarAppearance = button.effectiveAppearance
        renderedMenuBarIsDark = Self.isDark(menuBarAppearance)
        if let ink = NSAppearance(named: .darkAqua) {
            var isTemplate = false
            ink.performAsCurrentDrawingAppearance {
                renderMenuBarDesktopBadge(on: button)
                isTemplate = drawIndicatorAsTemplate(on: button)
            }
            statusIndicatorIsTemplate = isTemplate
            if isTemplate { return }
        }
        menuBarAppearance.performAsCurrentDrawingAppearance {
            renderMenuBarDesktopBadge(on: button)
        }
    }

    /// Replaces the button's Dock arrows and text with one template image of
    /// both, laid out as the button would draw them. False, leaving them as
    /// they are, if the indicator has color.
    private func drawIndicatorAsTemplate(on button: NSStatusBarButton) -> Bool {
        let title = button.attributedTitle
        let glyph = button.imagePosition == .noImage ? nil : button.image
        // The arrows alone are a template already.
        guard title.length > 0 else { return glyph?.isTemplate ?? true }
        guard let cell = button.cell as? NSButtonCell else { return false }
        // Text without a color of its own draws in the menu bar's text color.
        let ink = NSMutableAttributedString(attributedString: title)
        ink.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: ink.length)) { color, range, _ in
            if color == nil { ink.addAttribute(.foregroundColor, value: NSColor.white, range: range) }
        }
        let height = button.bounds.height > 0 ? button.bounds.height : NSStatusBar.system.thickness
        let bounds = NSRect(x: 0, y: 0, width: ceil(cell.cellSize.width), height: height)
        let imageRect = cell.imageRect(forBounds: bounds)
        let titleRect = cell.titleRect(forBounds: bounds)
        let scales = Set(NSScreen.screens.map(\.backingScaleFactor) + [2])
        guard let image = StatusItemTemplate.image(width: bounds.width, height: height, scales: Array(scales), draw: {
            if let glyph {
                glyph.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1)
                NSColor.white.setFill()
                imageRect.fill(using: .sourceIn)
            }
            _ = cell.drawTitle(ink, withFrame: titleRect, in: button)
        }) else { return false }
        image.accessibilityDescription = [glyph?.accessibilityDescription,
            title.string.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespaces)]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        button.attributedTitle = NSAttributedString()
        button.imagePosition = .imageOnly
        // Already the menu bar's height, so it sits exactly where it was drawn.
        button.imageScaling = .scaleNone
        button.image = image
        return true
    }

    private func renderMenuBarDesktopBadge(on button: NSStatusBarButton) {
        let appearance = currentDesktopIndicatorAppearance
        let style = singleDisplayTextStyle
        let showsDockIndicator = showsMenuBarDockIndicator
        button.image = statusGlyph
        button.imagePosition = !showsDockIndicator
            || (appearance != .none && style.usesPill && style.encapsulatesDockIndicator) ? .noImage : .imageLeading
        guard appearance != .none else {
            button.title = ""
            button.attributedTitle = NSAttributedString()
            return
        }

        if let group = groupedDisplayIndicatorText() {
            // With more than one display, the Dock arrows lead the whole group.
            button.imagePosition = showsDockIndicator ? .imageLeading : .noImage
            button.attributedTitle = group
            return
        }

        let (currentNum, totalNum, isFS) = currentDesktopInfo()

        switch appearance {
        case .none:
            button.title = ""
            button.attributedTitle = NSAttributedString()

        case .systemText:
            button.attributedTitle = style.text(current: currentNum, total: totalNum, isFullscreen: isFS,
                                                dockIndicator: showsDockIndicator ? statusGlyph : nil)

        case .compactSlash:
            let text = isFS ? "FS" : "\(desktopCountText(currentNum))/\(desktopCountText(totalNum))"
            let font = NSFont.monospacedDigitSystemFont(ofSize: 12.0, weight: .medium)
            button.attributedTitle = NSAttributedString(string: text, attributes: [.font: font])

        case .pillBadge:
            let text = isFS ? "FS" : "\(desktopCountText(currentNum)) of \(desktopCountText(totalNum))"
            let pill = Self.makePillBadgeImage(text: text)
            let att = NSTextAttachment()
            att.image = pill
            att.bounds = CGRect(x: 0, y: -3, width: pill.size.width, height: pill.size.height)
            button.attributedTitle = NSAttributedString(attachment: att)

        case .activeBadge:
            if isFS {
                let box = Self.makeActiveBoxImage(numberText: "FS")
                let att = NSTextAttachment()
                att.image = box
                att.bounds = CGRect(x: 0, y: -3, width: box.size.width, height: box.size.height)
                button.attributedTitle = NSAttributedString(attachment: att)
            } else {
                let box = Self.makeActiveBoxImage(numberText: desktopCountText(currentNum))
                let att = NSTextAttachment()
                att.image = box
                att.bounds = CGRect(x: 0, y: -3, width: box.size.width, height: box.size.height)
                let str = NSMutableAttributedString(attachment: att)
                str.append(NSAttributedString(string: " of \(desktopCountText(totalNum))", attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular)
                ]))
                button.attributedTitle = str
            }

        case .hierarchical:
            if isFS {
                let font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold)
                button.attributedTitle = NSAttributedString(string: "FS", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.labelColor
                ])
            } else {
                let str = NSMutableAttributedString()
                str.append(NSAttributedString(string: desktopCountText(currentNum), attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .bold),
                    .foregroundColor: NSColor.labelColor
                ]))
                str.append(NSAttributedString(string: " of \(desktopCountText(totalNum))", attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]))
                button.attributedTitle = str
            }
        }
    }

    // MARK: - Four-Finger Pre-Hide

    private var orderedIndicatorSections: [DesktopDisplaySection] {
        let active = desktopDisplaySections.firstIndex { $0.snapshot.displayID == pointerDisplayID() }
        return DisplayIndicatorGroup.orderedIndices(count: desktopDisplaySections.count, activeIndex: active,
            activeFirst: UserDefaults.standard.bool(forKey: "activeDisplayIndicatorFirst"))
            .map { desktopDisplaySections[$0] }
    }

    private func groupedDisplayIndicatorText() -> NSAttributedString? {
        guard desktopDisplaySections.count > 1 else { return nil }
        let externalIDs = desktopDisplaySections.filter { CGDisplayIsBuiltin($0.snapshot.displayID) == 0 }.map { $0.snapshot.displayID }
        let pointerID = pointerDisplayID()
        let active = orderedIndicatorSections.firstIndex { $0.snapshot.displayID == pointerID }
        let entries = orderedIndicatorSections.map { section in
            let snapshot = section.snapshot
            let index = snapshot.desktopIDs.firstIndex(of: snapshot.currentID)
            let appearance = displayTextStyle(indicatorDisplayKey(snapshot.displayID))
                .resolvedForDisplay(isActive: snapshot.displayID == pointerID)
            return DisplayIndicatorGroup.Entry(name: section.name,
                builtIn: CGDisplayIsBuiltin(snapshot.displayID) != 0,
                current: (index ?? 0) + 1, total: snapshot.desktopIDs.count, fullscreen: index == nil,
                appearance: appearance, monitorNumber: externalIDs.firstIndex(of: snapshot.displayID).map { $0 + 1 })
        }
        let height = max(1, floor(statusItem.button?.bounds.height ?? NSStatusBar.system.thickness))
        let stacked = UserDefaults.standard.object(forKey: "stackDisplayIndicators") as? Bool ?? true
        return DisplayIndicatorGroup.text(entries: entries, style: globalDesktopTextStyle,
            maximumHeight: height, stacked: stacked, accentedIndex: active)
    }

    private func pointerDisplayID() -> CGDirectDisplayID? {
        guard let point = CGEvent(source: nil)?.location else { return nil }
        return desktopDisplaySections.first { CGDisplayBounds($0.snapshot.displayID).contains(point) }?.snapshot.displayID
    }

    private func configureDisplayAccentTracking() {
        let enabled = automaticSuspensionReasons.isEmpty && desktopDisplaySections.count > 1 && (DisplayListOrder.current != .numerical || UserDefaults.standard.bool(forKey: "activeDisplayIndicatorFirst") || globalDesktopTextStyle.hierarchical || desktopDisplaySections.contains {
            let style = displayTextStyle(indicatorDisplayKey($0.snapshot.displayID))
            return style.hierarchical || style.accentOnlyWhenActive == true || style.fillOnlyWhenActive == true || style.pillOnlyWhenActive == true
        })
        guard enabled else {
            if let monitor = displayAccentGlobalMonitor { NSEvent.removeMonitor(monitor) }
            if let monitor = displayAccentLocalMonitor { NSEvent.removeMonitor(monitor) }
            displayAccentGlobalMonitor = nil
            displayAccentLocalMonitor = nil
            cachedAccentDisplayFrames.removeAll()
            lastAccentDisplayFrame = nil
            lastAccentDisplayID = nil
            return
        }
        cachedAccentDisplayFrames = desktopDisplaySections.compactMap { section in
            let id = section.snapshot.displayID
            return NSScreen.screen(withDisplayID: id).map { (id, $0.frame) }
        }
        guard displayAccentGlobalMonitor == nil else {
            lastAccentDisplayFrame = cachedAccentDisplayFrames.first { $0.id == lastAccentDisplayID }?.frame
            return
        }
        lastAccentDisplayID = pointerDisplayID()
        lastAccentDisplayFrame = cachedAccentDisplayFrames.first { $0.id == lastAccentDisplayID }?.frame
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        displayAccentGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            self?.refreshPointerDisplayAccent()
        }
        displayAccentLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.refreshPointerDisplayAccent()
            return event
        }
    }

    private func refreshPointerDisplayAccent() {
        let location = NSEvent.mouseLocation
        if let frame = lastAccentDisplayFrame, frame.contains(location) {
            return
        }
        let matched = cachedAccentDisplayFrames.first { $0.frame.contains(location) }
        let displayID = matched?.id ?? pointerDisplayID()
        lastAccentDisplayFrame = matched?.frame ?? cachedAccentDisplayFrames.first { $0.id == displayID }?.frame
        guard displayID != lastAccentDisplayID else { return }
        lastAccentDisplayID = displayID
        if let displayID { recordDisplayUsage(displayID) }
        // Only repaint on a display boundary crossing. Never rebuild an open menu.
        if statusMenuIsOpen {
            pendingDisplayLayoutRefresh = true
            refreshDesktopIndicatorAppearanceMenu()
        } else if currentDesktopIndicatorAppearance != .none, desktopDisplaySections.count > 1 {
            updateMenuBarDesktopBadge(refreshMenu: false)
        }
    }

    private func startMultitouchPreHide() {
        guard
            monitoringShouldRun,
            !inputMonitoringPermissionMissing,
            dockWatcher?.isRunning == true
        else { return }

        multitouch.start(
            onFingerCountChange: { [weak self] fingers in
                guard let self else { return }
                guard self.monitoringShouldRun else { return }
                self.dockWatcher?.missionControlTrackpadContactsChanged(fingers)
                // Ahead of the icon lookups: the black settles before macOS
                // pictures the desktops for the swipe.
                self.menuBarBlackoutController.desktopGestureContactsChanged(fingers)
                let wasSwipe = self.desktopSwipeContactsActive
                if fingers >= 3 {
                    self.pendingSwipeEndRefreshWorkItem?.cancel()
                    self.pendingSwipeEndRefreshWorkItem = nil
                    if !wasSwipe {
                        self.desktopBoundarySwipeHandledForCurrentGesture = false
                        if UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey) {
                            self.desktopSwipeStartSnapshot = self.captureLiveSwipeStartSnapshot(
                                prefetchBoundaryCurrent: true
                            )
                        } else {
                            self.desktopSwipeStartSnapshot = nil
                            self.prefetchDesktopSwipeIcons()
                        }
                    }
                }
                self.desktopSwipeContactsActive = fingers >= 3
                self.desktopChangeTooltip.desktopGestureContactsChanged(fingers)
                if fingers < 3 {
                    self.desktopSwipeStartSnapshot = nil
                    self.desktopBoundarySwipeHandledForCurrentGesture = false
                }
                if fingers < 3, wasSwipe {
                    // Refresh even when the gesture was cancelled and macOS
                    // didn't post a changed-Space notification.
                    self.pendingSwipeEndRefreshWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        self.pendingSwipeEndRefreshWorkItem = nil
                        self.refreshDesktopTiles()
                    }
                    self.pendingSwipeEndRefreshWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
                }

                guard
                    self.hideOnFourFingerTouch,
                    !self.autoHidePaused,
                    let watcher = self.dockWatcher
                else { return }

                if fingers >= self.fourFingerThreshold {
                    guard !self.fourFingersDown else { return }
                    self.fourFingersDown = true
                    self.fourFingerStartedWithKnownState = false
                    // Do not guess which direction this gesture means while
                    // the initial/changed Mission Control state is unresolved.
                    // Keep the contact latched and skip its motion until lift.
                    guard let beganInMissionControl =
                        watcher.missionControlActiveAtGestureStart() else { return }
                    self.fourFingerStartedWithKnownState = true
                    self.fourFingerStartedInMissionControl = beganInMissionControl
                    dockAwayDebugLog(
                        self.fourFingerStartedInMissionControl
                            ? "  🧭 Four-finger gesture began in Mission Control"
                            : "  🧭 Four-finger gesture began on Desktop"
                    )
                    if !self.fourFingerStartedInMissionControl {
                        watcher.prepareHorizontalSpacePredictionAtGestureStart()
                    }
                } else if self.fourFingersDown {
                    self.fourFingersDown = false
                    self.fourFingerStartedWithKnownState = false
                    self.fourFingerStartedInMissionControl = false
                    watcher.endHorizontalSpacePredictionAtGestureEnd()
                    let releasingPreHide = watcher.endHoldHidden(
                        after: self.preHideRelease
                    )
                    let releasingVisibleHold = watcher.endHoldVisible(
                        after: self.preHideRelease
                    )
                    dockAwayDebugLog(
                        releasingPreHide
                            ? "  ✋ Fingers lifted → hidden hold releases in \(self.preHideRelease)s"
                            : releasingVisibleHold
                                ? "  ✋ Fingers lifted → visible hold releases in \(self.preHideRelease)s"
                                : "  ✋ Fingers lifted → no Dock hold to release"
                    )
                }
            },
            onFourFingerMotion: { [weak self] motion in
                guard
                    let self,
                    self.monitoringShouldRun
                else { return }

                self.dockWatcher?.missionControlTrackpadMotionDetected(motion)

                if (motion == .horizontalLeft || motion == .horizontalRight),
                   UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey) {
                    let config = DesktopSwipePreview.TrackpadSwipeConfiguration.current()
                    let fingers = self.multitouch.currentFingerCount ?? (self.desktopSwipeContactsActive ? 4 : 0)
                    if config.allowsHorizontalSpaceSwipe(fingerCount: fingers) {
                        let forward = config.movesForward(movingFingersLeft: motion == .horizontalLeft)
                        let startSnapshot = self.desktopSwipeStartSnapshot
                            ?? self.captureLiveSwipeStartSnapshot(prefetchBoundaryCurrent: false)
                        let isBoundary = startSnapshot.map {
                            DesktopSwipePreview.isBoundarySwipe(
                                in: $0.orderedSpaceIDs,
                                from: $0.currentID,
                                forward: forward
                            )
                        } ?? false
                        if !isBoundary {
                            self.desktopChangeTooltip.desktopHorizontalSwipeStarted()
                        }
                    }
                }

                guard
                    self.hideOnFourFingerTouch,
                    self.fourFingersDown,
                    self.fourFingerStartedWithKnownState,
                    let watcher = self.dockWatcher
                else { return }

                let shouldPreHide: Bool
                let movingToNextSpace: Bool?
                switch motion {
                case .horizontalLeft:
                    shouldPreHide = !self.fourFingerStartedInMissionControl
                    movingToNextSpace = true
                case .horizontalRight:
                    shouldPreHide = !self.fourFingerStartedInMissionControl
                    movingToNextSpace = false
                case .upward:
                    shouldPreHide = false
                    movingToNextSpace = nil
                case .downward:
                    shouldPreHide = self.fourFingerStartedInMissionControl
                    movingToNextSpace = nil
                }

                dockAwayDebugLog("  🧭 Four-finger motion=\(motion)")

                if let movingToNextSpace,
                   !self.fourFingerStartedInMissionControl,
                   watcher.beginVisibleHoldForHorizontalSwipeIfNeeded(
                        movingToNextSpace: movingToNextSpace
                   ) {
                    dockAwayDebugLog("  ✨ Dock-visible source confirmed → visible hold armed")
                    return
                }

                if motion == .downward,
                   self.fourFingerStartedInMissionControl,
                   watcher.beginVisibleHoldForMissionControlExitIfNeeded() {
                    dockAwayDebugLog("  ✨ Empty Mission Control destination → visible hold armed")
                    return
                }

                guard shouldPreHide else { return }

                let armedPreHide = watcher.beginHoldHidden(
                    missionControlWasActiveAtContact:
                        self.fourFingerStartedInMissionControl
                )
                dockAwayDebugLog(
                    armedPreHide
                        ? "  ⚡ Motion confirmed → hidden hold armed"
                        : "  ⚡ Motion confirmed → pre-hide suppressed"
                )
            },
            onHorizontalSwipe: { [weak self] swipe in
                guard
                    let self,
                    self.monitoringShouldRun,
                    UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
                    !self.desktopBoundarySwipeHandledForCurrentGesture
                else { return }
                let config = DesktopSwipePreview.TrackpadSwipeConfiguration.current()
                guard config.allowsHorizontalSpaceSwipe(fingerCount: swipe.fingerCount) else { return }
                let forward = config.movesForward(movingFingersLeft: swipe.direction == .left)
                self.handleDesktopBoundarySwipe(forward: forward, startSnapshot: self.desktopSwipeStartSnapshot)
            }
        )

        let unavailable = !multitouch.isRunning && multitouch.shouldWarnUser
        if multitouchUnavailable != unavailable {
            multitouchUnavailable = unavailable
            if unavailable {
                dockAwayDebugLog("⚠️ Four-finger gesture support unavailable")
            } else {
                dockAwayDebugLog("✅ Four-finger gesture support restored")
            }
            updateDockAwayMenuState()
        }
    }

    private func retryMultitouchSupport() {
        guard
            monitoringShouldRun,
            !inputMonitoringPermissionMissing,
            dockWatcher?.isRunning == true
        else { return }

        multitouch.stop()
        startMultitouchPreHide()
    }

    // MARK: - Dynamic Glyph

    // The Dock's live autohide setting, synchronized via CFPreferences so
    // cached values from another app's domain cannot report a stale state.
    private func isDockCurrentlyVisible() -> Bool {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        let isHidden = (CFPreferencesCopyAppValue("autohide" as CFString, domain) as? NSNumber)?.boolValue ?? false
        return !isHidden
    }

    // DockWatcher calls this from its existing state-read and command paths.
    // A main-queue hop keeps AppKit isolated even if a future detector callback
    // arrives off-main. `applyStatusIcon` ignores unchanged values.
    func updateDockVisibilityGlyph(_ dockVisible: Bool) {
        let applyUpdate: () -> Void = { [weak self] in
            guard let self else { return }
            self.applyStatusIcon(dockVisible: dockVisible)
        }
        if Thread.isMainThread {
            applyUpdate()
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

    // Dock up (visible)  -> up chevron at full strength.
    // Dock down (hidden) -> down chevron at full strength.
    private func applyStatusIcon(dockVisible: Bool) {
        guard glyphShowsDockVisible != dockVisible else { return }

        let name = dockVisible ? "DockAwayStatus-Up" : "DockAwayStatus-Down"
        guard let image = NSImage(named: name) else {
            dockAwayDebugLog("⚠️ Missing menu bar image asset: \(name)")
            return
        }

        glyphShowsDockVisible = dockVisible
        image.isTemplate = true
        image.accessibilityDescription = dockVisible ? "Dock visible" : "Dock hidden"
        statusGlyph = image
        statusItem.button?.imagePosition = .imageLeading
        updateMenuBarDesktopBadge()
    }

    private func buildMenu() {
        let menu = NSMenu()

        let statusMenuItem = NSMenuItem()
        let statusContainer = NSView(frame: NSRect(x: 0, y: 0, width: 190, height: Self.statusHeaderHeight))
        statusContainer.autoresizingMask = [.width]
        let statusView = DockAwayStatusView(frame: .zero)
        statusView.translatesAutoresizingMaskIntoConstraints = false
        statusView.pauseResumeButton.target = self
        statusView.pauseResumeButton.action = #selector(toggleDockAway)
        statusView.update(
            active: statusAppearsActive,
            status: activeStatusText,
            desktopStatus: activeDesktopStatusText,
            activeTitle: activeStatusTitle,
            inactiveTitle: inactiveStatusTitle,
            inactiveDetail: dockAwayEnabled
                ? automaticSuspensionDetail
                : "App: ?",
            inactiveActionTitle: permissionRecoveryRequired
                && dockAwayEnabled
                ? permissionActionTitle
                : (permissionSetupInProgress && dockAwayEnabled ? "Show Setup" : "Resume DockAway"),
            warning: multitouchWarningVisible
        )
        statusContainer.addSubview(statusView)
        NSLayoutConstraint.activate([
            statusView.leadingAnchor.constraint(equalTo: statusContainer.leadingAnchor, constant: 5),
            statusView.trailingAnchor.constraint(equalTo: statusContainer.trailingAnchor, constant: -5),
            statusView.topAnchor.constraint(equalTo: statusContainer.topAnchor, constant: 3),
            statusView.bottomAnchor.constraint(equalTo: statusContainer.bottomAnchor, constant: -3)
        ])
        statusMenuItem.view = statusContainer
        dockAwayStatusView = statusView
        fitStatusHeader()
        menu.addItem(statusMenuItem)

        let tilesItem = NSMenuItem()
        tilesItem.title = "Desktop Manager"
        tilesItem.setAccessibilityLabel("Desktop Manager")
        let initialSnapshot = dockWatcher?.desktopSelection(on: CGMainDisplayID())
        let initialDesktopCount = initialSnapshot?.managerSpaceIDs.count ?? 0
        let initialRegularCount = initialSnapshot?.desktopIDs.count ?? 0
        let canAddInitial = MissionControlSpaceAutomation.canAddDesktop(
            regularDesktopCount: initialRegularCount,
            bridgedCreationAvailable: DockAwayDesktopCreationAvailable(),
            automationAvailable: MissionControlSpaceAutomation.isAvailable
        )
        let maxDesktopColumns = DockAwayDesktopCreationAvailable() ? 5 : 4
        let initialTilesWidth = DesktopTilesView.requiresWideRow(
            desktopCount: initialDesktopCount,
            showsAddButton: canAddInitial,
            maxColumns: maxDesktopColumns
        ) ? DesktopTilesView.wideRowWidth : DesktopTilesView.compactRowWidth
        let tiles = DesktopDisplaySectionsView(frame: NSRect(x: 0, y: 0, width: initialTilesWidth, height: 0))
        tiles.onSelect = { [weak self] identifier in self?.selectDesktop(identifier) }
        tiles.onAdd = { [weak self] displayID in self?.addDesktop(on: displayID) }
        tiles.onClose = { [weak self] in self?.closeDesktop($0) ?? false }
        tiles.onReorder = { [weak self] source, target in self?.reorderDesktop(source, onto: target) }
        tiles.onAppend = { [weak self] source, target in self?.reorderDesktop(source, onto: target, after: true) }
        tilesItem.view = tiles
        tilesItem.isHidden = true
        menu.addItem(tilesItem)
        desktopTilesView = tiles
        desktopTilesMenuItem = tilesItem

        let blacklistItem = NSMenuItem(title: "Auto-Hide Blacklist", action: nil, keyEquivalent: "")
        blacklistItem.view = DockAwayMenuRowView(
            title: "Auto-Hide Blacklist",
            icon: NSImage(
                systemSymbolName: "hand.raised",
                accessibilityDescription: "Auto-Hide Blacklist"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 2
        )
        let blacklistMenu = NSMenu(title: "Auto-Hide Blacklist")
        blacklistMenu.autoenablesItems = false
        blacklistMenu.delegate = self
        blacklistItem.submenu = blacklistMenu
        self.blacklistMenu = blacklistMenu

        let dockSettingsItem = NSMenuItem(
            title: "Dock Settings",
            action: nil,
            keyEquivalent: ""
        )
        dockSettingsItem.view = DockAwayMenuRowView(
            title: "Dock Settings",
            icon: NSImage(
                systemSymbolName: "slider.horizontal.3",
                accessibilityDescription: "Dock Settings"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 2
        )
        dockSettingsItem.state = .on
        dockSettingsItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "slider.horizontal.3",
            accessibilityDescription: "Dock Settings"
        ))

        let dockSettingsMenu = NSMenu(title: "Dock Settings")
        dockSettingsMenu.autoenablesItems = false
        dockSettingsMenu.delegate = self
        dockSettingsItem.submenu = dockSettingsMenu
        self.dockSettingsMenu = dockSettingsMenu
        menu.addItem(wideMenuSeparator(width: 190, leadingInset: 14, trailingInset: 14))
        menu.addItem(dockSettingsItem)
        menu.addItem(blacklistItem)
        menu.addItem(wideMenuSeparator(width: 190, leadingInset: 14, trailingInset: 14))

        // --- SPARKLE UPDATE MENU ITEM  ---
        let updateMenuItem = NSMenuItem(
            title: "Check for Updates…",
            action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
            keyEquivalent: ""
        )
        let updateRowView = DockAwayMenuRowView(
            title: "Check for Updates…",
            icon: NSImage(
                systemSymbolName: "arrow.triangle.2.circlepath",
                accessibilityDescription: "Check for Updates"
            ),
            leadingInset: 12,
            titleLeadingAdjustment: 2,
            actionHandler: { [weak self] in
                self?.ensureUpdaterController().checkForUpdates(nil)
            }
        )
        updateMenuItem.view = updateRowView
        updateMenuItem.target = updaterController
        updateMenuItem.isEnabled = true
        self.updateMenuItem = updateMenuItem
        refreshUpdateMenuItem()

        menu.addItem(updateMenuItem)

        // DockAway Settings
        menu.addItem(wideMenuSeparator(width: 190, leadingInset: 14, trailingInset: 14))
        let dockAwaySettingsItem = NSMenuItem(title: "DockAway Settings", action: nil, keyEquivalent: "")
        dockAwaySettingsItem.view = DockAwayMenuRowView(
            title: "DockAway Settings",
            icon: NSImage(
                systemSymbolName: "gearshape",
                accessibilityDescription: "DockAway Settings"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 2
        )
        dockAwaySettingsItem.state = .on
        dockAwaySettingsItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: "DockAway Settings"
        ))
        let dockAwaySettingsMenu = NSMenu(title: "DockAway Settings")
        dockAwaySettingsMenu.autoenablesItems = false
        dockAwaySettingsMenu.delegate = self
        self.dockAwaySettingsMenu = dockAwaySettingsMenu
        dockAwaySettingsItem.submenu = dockAwaySettingsMenu
        menu.addItem(dockAwaySettingsItem)

        let aboutMenuItem = NSMenuItem(title: "About DockAway", action: #selector(showAbout), keyEquivalent: "")
        aboutMenuItem.target = self
        let aboutRowView = DockAwayMenuRowView(
            title: "About",
            leadingInset: 12,
            titleLeadingAdjustment: 2,
            actionHandler: { [weak self] in
                self?.showAbout()
            }
        )
        // The version you have, in gray at the trailing edge.
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
            aboutRowView.detail = "v\(version)"
            aboutRowView.setAccessibilityLabel("About DockAway, version \(version)")
        }
        aboutMenuItem.view = aboutRowView
        menu.addItem(aboutMenuItem)

        let quitMenuItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitMenuItem.target = self
        quitMenuItem.state = .on
        quitMenuItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "power",
            accessibilityDescription: "Quit DockAway"
        ))
        quitMenuItem.view = DockAwayMenuRowView(
            title: "Quit",
            icon: NSImage(
                systemSymbolName: "power",
                accessibilityDescription: "Quit DockAway"
            ),
            shortcut: "⌘Q",
            leadingInset: 12,
            titleLeadingAdjustment: 2,
            actionHandler: { [weak self] in
                self?.quit()
            }
        )
        menu.addItem(quitMenuItem)

        installDesktopMenuDelegates(in: menu)
        statusItem.menu = menu
    }

    // MARK: - Lazy Submenu Population & Pruning

    private func populateDockSettingsMenuIfNeeded(_ dockSettingsMenu: NSMenu) {
        guard dockSettingsMenu.items.isEmpty else { return }
        let positionItem = NSMenuItem()
        positionItem.view = DockSettingSectionHeaderView(title: "Dock Position")
        let dockPositionDisplayOrder: [DockPosition] = [.left, .bottom, .right]
        let positionRowView = DockPositionRowView(
            options: dockPositionDisplayOrder.map {
                (title: $0.title, tag: $0.rawValue)
            },
            selectedTag: DockPosition.bottom.rawValue
        ) { [weak self] rawValue in
            self?.selectDockPosition(rawValue: rawValue)
        }
        let positionRowItem = NSMenuItem()
        positionRowItem.view = positionRowView

        let animationSliderView = DockSettingSliderView(
            title: "Animation Speed",
            leadingTitle: "Slow",
            trailingTitle: "Instant",
            accessibilityLabel: "Dock animation speed",
            accessibilityHelp: "Adjust from zero percent slow to one hundred percent instant",
            helpHeading: "Animation Speed",
            helpTextProvider: {
                "Controls how fast the Dock slides onto your screen when you move your mouse to the edge, and how fast it glides away.\n\n• Slide right toward “Instant” to make the Dock appear and disappear without any animation delay.\n• Slide left toward “Slow” for a slower, more gradual sliding motion.\n• The center position restores the standard macOS animation speed.\n• Works whenever the Dock is set to automatically hide and show."
            }
        )
        animationSliderView.slider.target = self
        animationSliderView.slider.action = #selector(previewDockAnimationSlider(_:))
        animationSliderView.slider.commitHandler = { [weak self] percentage in
            self?.commitDockAnimationSlider(percentage)
        }
        let animationSliderItem = NSMenuItem()
        animationSliderItem.view = animationSliderView

        let revealDelaySliderView = DockSettingSliderView(
            title: "Reveal Delay",
            leadingTitle: "None",
            trailingTitle: "Long",
            accessibilityLabel: "Dock reveal delay",
            accessibilityHelp: "Adjust from zero percent no delay to one hundred percent long delay",
            helpHeading: "Reveal Delay",
            helpTextProvider: {
                "Controls how long your mouse must pause at the edge of the screen before a hidden Dock starts to appear.\n\n• Slide left toward “None” (0 sec) to make the Dock reveal itself the instant your pointer reaches the edge.\n• Slide right toward “Long” to require holding your pointer at the edge longer, preventing accidental triggers.\n• The center position restores the standard macOS reveal pause.\n• Helps keep your Dock out of the way while clicking buttons or scrollbars near the screen edge."
            }
        )
        revealDelaySliderView.slider.snapMarkerValues = [20, 40, 60, 80]
        revealDelaySliderView.slider.target = self
        revealDelaySliderView.slider.action = #selector(previewDockRevealDelaySlider(_:))
        revealDelaySliderView.slider.commitHandler = { [weak self] percentage in
            self?.commitDockRevealDelaySlider(percentage)
        }
        let revealDelaySliderItem = NSMenuItem()
        revealDelaySliderItem.view = revealDelaySliderView

        let keepDockSettingsAfterQuitItem = NSMenuItem()
        keepDockSettingsAfterQuitItem.view = DockSettingSectionHeaderView(
            title: "Keep Dock Settings After Quit"
        )
        var dockSettingsPersistenceItems = [NSMenuItem]()
        for option in DockSettingPersistenceOption.allCases {
            let item = NSMenuItem()
            item.tag = option.rawValue
            item.view = DockSettingPersistenceRowView(
                title: option.title,
                isOn: shouldKeepDockSettingAfterQuit(option)
            ) { [weak self] shouldKeepSetting in
                self?.setDockSettingPersistence(
                    option,
                    shouldKeepSetting: shouldKeepSetting
                )
            }
            dockSettingsPersistenceItems.append(item)
        }
        let dockSettingsPersistenceNoneRowView = DockSettingPersistenceRowView(
            title: "None",
            isOn: false
        ) { [weak self] _ in
            self?.clearDockSettingsPersistence()
        }
        let dockSettingsPersistenceNoneItem = NSMenuItem()
        dockSettingsPersistenceNoneItem.view = dockSettingsPersistenceNoneRowView

        // Asks in place first, like "Reset Shortcuts to Defaults".
        let restoreDockDefaultsRowView = DockSettingResetControlsRowView(
            title: "Restore Default macOS Dock Settings",
            iconPointSize: 15,
            prompt: "Restore Defaults?",
            promptAccessibilityLabel: "Restore Default macOS Dock Settings?",
            confirmTitle: "Restore",
            successTitle: "Dock Settings Reset to Default",
            highlightInset: 8,
            titleLeadingAdjustment: 0,
            width: 190
        ) { [weak self] finished in
            self?.restoreDefaultDockSettings()
            finished()
        }
        let restoreDockDefaultsItem = NSMenuItem()
        restoreDockDefaultsItem.view = restoreDockDefaultsRowView

        let dockIconClickMinimizeTitle = "Minimize & Restore"
        let dockIconClickHideTitle = "Hide & Show"
        let dockIconClickCycleTitle = "Cycle Through Windows"
        // 305 pt, or wider if a row needs it: the inset, checkbox, title,
        // a "Secondary" label, and help button, with the gaps between.
        let dockIconRoleWidth = ("Secondary" as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium)
        ]).width
        let dockIconActionsWidth = max(CGFloat(305), ceil([
            dockIconClickMinimizeTitle, dockIconClickHideTitle, dockIconClickCycleTitle
        ].map {
            ($0 as NSString).size(withAttributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
            ]).width + dockIconRoleWidth + 84
        }.max() ?? 305))
        let dockIconActionsHeaderItem = NSMenuItem()
        dockIconActionsHeaderItem.view = DockSettingSectionHeaderView(
            title: "When You Click a Dock Icon",
            width: dockIconActionsWidth
        )
        let dockIconClickMinimizeItem = NSMenuItem(
            title: dockIconClickMinimizeTitle,
            action: nil,
            keyEquivalent: ""
        )
        let dockIconClickMinimizeRow = DockSettingPersistenceRowView(
            title: dockIconClickMinimizeTitle,
            isOn: UserDefaults.standard.bool(
                forKey: DockIconClickMinimizeController.preferenceKey
            ),
            width: dockIconActionsWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: dockIconClickMinimizeTitle,
            helpTextProvider: {
                "Click the Dock icon of the app you are using to minimize its open windows. Click it again to restore only the windows DockAway minimized.\n\n\(Self.dockIconCycleFallbackNote)• Turning this on turns off Hide & Show.\n• Windows minimized another way stay minimized.\n• Dragging Dock icons and modifier-click actions keep their normal macOS behavior."
            }
        ) { [weak self] enabled in
            self?.setDockIconClickOption(DockIconClickMinimizeController.preferenceKey, enabled: enabled)
        }
        dockIconClickMinimizeRow.autoresizingMask = [.width]
        dockIconClickMinimizeItem.view = dockIconClickMinimizeRow

        let dockIconClickHideItem = NSMenuItem(
            title: dockIconClickHideTitle,
            action: nil,
            keyEquivalent: ""
        )
        let dockIconClickHideRow = DockSettingPersistenceRowView(
            title: dockIconClickHideTitle,
            isOn: UserDefaults.standard.bool(
                forKey: DockIconClickMinimizeController.hidePreferenceKey
            ),
            width: dockIconActionsWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: dockIconClickHideTitle,
            helpTextProvider: {
                "Click the Dock icon of the app you are using to hide the entire app. Click its Dock icon again to unhide and reactivate it.\n\n\(Self.dockIconCycleFallbackNote)• Turning this on turns off Minimize & Restore.\n• Clicking an app that is not currently active keeps the normal macOS activation behavior.\n• Dragging Dock icons and modifier-click actions keep their normal macOS behavior."
            }
        ) { [weak self] enabled in
            self?.setDockIconClickOption(DockIconClickMinimizeController.hidePreferenceKey, enabled: enabled)
        }
        dockIconClickHideRow.autoresizingMask = [.width]
        dockIconClickHideItem.view = dockIconClickHideRow

        let dockIconClickCycleItem = NSMenuItem(title: dockIconClickCycleTitle,
                                               action: nil, keyEquivalent: "")
        let dockIconClickCycleRow = DockSettingPersistenceRowView(
            title: dockIconClickCycleTitle,
            isOn: UserDefaults.standard.bool(forKey: DockIconClickMinimizeController.cyclePreferenceKey),
            width: dockIconActionsWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: dockIconClickCycleTitle,
            helpTextProvider: {
                "Click an active app's Dock icon to bring its next window forward. Repeated clicks cycle through its windows in a stable order.\n\n• Windows on the current desktop are included, across displays.\n• Minimized windows stay minimized, and fullscreen windows and dialogs are not cycled.\n• The first click on a background app activates it normally.\n• For an app with only one window to show, turn on Hide & Show or Minimize & Restore as the secondary action.\n• Dragging Dock icons and modifier-click actions keep their normal macOS behavior."
            }
        ) { [weak self] enabled in
            self?.setDockIconClickOption(DockIconClickMinimizeController.cyclePreferenceKey, enabled: enabled)
        }
        dockIconClickCycleItem.view = dockIconClickCycleRow

        let restartItem = NSMenuItem(title: "Restart Dock", action: nil, keyEquivalent: "")
        let restartRow = DockAwayMenuRowView(
            title: "Restart Dock",
            icon: NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Restart Dock"),
            leadingInset: 18,
            titleLeadingAdjustment: 1,
            width: dockIconActionsWidth,
            helpHeading: "Restart Dock",
            helpTextProvider: {
                "Use this if the Dock stops appearing or responding. DockAway also restarts the Dock after startup and when you quit. Startup waits until setup is complete and desktop transitions are idle. The Dock and Mission Control briefly disappear while macOS relaunches them.\n\n• Only the Dock for your current login is restarted.\n• Restart Dock and the startup restart preserve your Dock preferences, open apps, and desktops.\n• Quitting respects your Dock preference persistence choices and restores Dock visibility.\n• DockAway pauses its Dock monitoring and resumes when the replacement is ready."
            }
        ) { [weak self] in self?.restartDockFromPreferences() }
        restartItem.view = restartRow
        restartItem.target = restartRow
        restartItem.action = #selector(DockAwayMenuRowView.performMenuAction(_:))
        restartDockMenuItem = restartItem
        restartDockRowView = restartRow
        self.dockPositionRowView = positionRowView
        self.dockAnimationSliderView = animationSliderView
        self.dockRevealDelaySliderView = revealDelaySliderView
        self.dockSettingsPersistenceItems = dockSettingsPersistenceItems
        self.dockSettingsPersistenceNoneRowView = dockSettingsPersistenceNoneRowView
        self.restoreDockDefaultsRowView = restoreDockDefaultsRowView
        self.dockIconClickMinimizeRowView = dockIconClickMinimizeRow
        self.dockIconClickHideRowView = dockIconClickHideRow
        self.dockIconClickCycleRowView = dockIconClickCycleRow
        refreshDockSettingsMenu()
        dockSettingsMenu.addItem(positionItem)
        dockSettingsMenu.addItem(positionRowItem)
        dockSettingsMenu.addItem(wideMenuSeparator(width: 240, leadingInset: 18, trailingInset: 14))
        dockSettingsMenu.addItem(animationSliderItem)
        dockSettingsMenu.addItem(revealDelaySliderItem)
        let moreSettingsItem = NSMenuItem()
        moreSettingsItem.title = "More Dock Settings…"
        let moreSettingsView = MenuActionItemView(
            title: "More Dock Settings…",
            titleLeadingInset: 20
        ) { [weak self, weak dockSettingsMenu] in
            dockSettingsMenu?.cancelTracking()
            self?.openDesktopAndDockSettings()
        }
        moreSettingsItem.view = moreSettingsView
        moreSettingsItem.target = moreSettingsView
        moreSettingsItem.action = #selector(MenuActionItemView.performMenuAction(_:))
        dockSettingsMenu.addItem(moreSettingsItem)
        dockSettingsMenu.addItem(wideMenuSeparator(width: dockIconActionsWidth, leadingInset: 18, trailingInset: 14))
        dockSettingsMenu.addItem(dockIconActionsHeaderItem)
        dockSettingsMenu.addItem(dockIconClickCycleItem)
        dockSettingsMenu.addItem(dockIconClickMinimizeItem)
        dockSettingsMenu.addItem(dockIconClickHideItem)
        dockSettingsMenu.addItem(wideMenuSeparator(width: dockIconActionsWidth, leadingInset: 18, trailingInset: 14))
        dockSettingsMenu.addItem(keepDockSettingsAfterQuitItem)
        dockSettingsPersistenceItems.forEach { dockSettingsMenu.addItem($0) }
        dockSettingsMenu.addItem(dockSettingsPersistenceNoneItem)
        dockSettingsMenu.addItem(wideMenuSeparator(width: 240, leadingInset: 18, trailingInset: 14))
        dockSettingsMenu.addItem(restoreDockDefaultsItem)
        dockSettingsMenu.addItem(restartItem)
    }

    private func populateUpdateFrequencyMenuIfNeeded(_ updateFrequencyMenu: NSMenu) {
        guard updateFrequencyMenu.items.isEmpty else { return }
        let checkForUpdatesAtLaunchItem = NSMenuItem()
        checkForUpdatesAtLaunchItem.tag = -1
        checkForUpdatesAtLaunchItem.toolTip =
            "Check for a new DockAway version whenever DockAway opens"
        let checkForUpdatesAtLaunchRowView = DockSettingPersistenceRowView(
            title: "Check at Launch",
            isOn: UserDefaults.standard.bool(forKey: Self.checkForUpdatesAtLaunchKey),
            width: 170,
            leadingInset: 20
        ) { [weak self] enabled in
            self?.setCheckForUpdatesAtLaunch(enabled)
        }
        checkForUpdatesAtLaunchRowView.toolTip = checkForUpdatesAtLaunchItem.toolTip
        checkForUpdatesAtLaunchItem.view = checkForUpdatesAtLaunchRowView
        updateFrequencyMenu.addItem(checkForUpdatesAtLaunchItem)

        // The same setting as the checkbox in Sparkle's update window.
        let autoUpdateItem = NSMenuItem()
        autoUpdateItem.tag = -2
        autoUpdateItem.toolTip = "Download and install new DockAway versions automatically when they're found"
        let autoUpdateRowView = DockSettingPersistenceRowView(
            title: "Auto Update",
            isOn: updaterController?.updater.automaticallyDownloadsUpdates ?? UserDefaults.standard.bool(forKey: "SUAutomaticallyUpdate"),
            width: 170,
            leadingInset: 20
        ) { [weak self] enabled in
            self?.setAutoUpdate(enabled)
        }
        autoUpdateRowView.toolTip = autoUpdateItem.toolTip
        autoUpdateItem.view = autoUpdateRowView
        updateFrequencyMenu.addItem(autoUpdateItem)
        self.autoUpdateRowView = autoUpdateRowView
        updateFrequencyMenu.addItem(wideMenuSeparator(width: 170, leadingInset: 20, trailingInset: 14))
        self.checkForUpdatesAtLaunchItem = checkForUpdatesAtLaunchItem

        for frequency in UpdateFrequency.allCases {
            let item = NSMenuItem()
            item.tag = frequency.rawValue
            item.view = DockSettingPersistenceRowView(
                title: frequency.title,
                isOn: false,
                width: 170,
                leadingInset: 20
            ) { [weak self] _ in
                self?.selectUpdateFrequency(frequency)
            }
            updateFrequencyMenu.addItem(item)
        }
    }

    private func populateDockAwaySettingsMenuIfNeeded(_ dockAwaySettingsMenu: NSMenu) {
        guard dockAwaySettingsMenu.items.isEmpty else { return }
        let settingsRowWidth: CGFloat = 300
        let desktopManagerItem = NSMenuItem(title: "Desktop Manager", action: nil, keyEquivalent: "")
        let desktopManagerRow = DockSettingToggleRowView(
            title: "Desktop Manager",
            isOn: isDesktopManagerEnabled,
            width: settingsRowWidth,
            leadingInset: 34,
            trailingInset: 12
        ) { [weak self] enabled in
            self?.setDesktopManagerEnabled(enabled)
        }
        desktopManagerRow.autoresizingMask = [.width]
        desktopManagerItem.view = desktopManagerRow
        self.desktopManagerRowView = desktopManagerRow

        // DockAway's own settings lead: whether it opens at login, and how
        // often it checks for updates.
        let launchAtLogin = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")
        launchAtLogin.tag = 200
        // A checkbox, like the Teleport Pointer rows below it.
        let launchAtLoginRowView = DockSettingPersistenceRowView(
            title: "Launch at Login",
            isOn: isLaunchAtLoginEnabled(),
            width: settingsRowWidth,
            leadingInset: 12, trailingInset: 7, titleLeadingAdjustment: 2,
            indicatorSize: 14
        ) { [weak self] _ in
            self?.toggleLaunchAtLogin()
        }
        launchAtLoginRowView.autoresizingMask = [.width]
        launchAtLogin.view = launchAtLoginRowView
        self.launchAtLoginRowView = launchAtLoginRowView
        dockAwaySettingsMenu.addItem(launchAtLogin)
        let updateFrequencyItem = NSMenuItem(
            title: "Update Frequency",
            action: nil,
            keyEquivalent: ""
        )
        updateFrequencyItem.state = .on
        updateFrequencyItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "clock.arrow.circlepath",
            accessibilityDescription: "Update Frequency"
        ))
        let updateFrequencyMenu = NSMenu(title: "Update Frequency")
        updateFrequencyMenu.autoenablesItems = false
        updateFrequencyMenu.delegate = self
        updateFrequencyItem.submenu = updateFrequencyMenu
        self.updateFrequencyMenu = updateFrequencyMenu
        updateFrequencyItem.view = DockAwayMenuRowView(
            title: "Update Frequency",
            icon: NSImage(
                systemSymbolName: "clock.arrow.circlepath",
                accessibilityDescription: "Update Frequency"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 0,
            width: settingsRowWidth
        )
        dockAwaySettingsMenu.addItem(updateFrequencyItem)
        dockAwaySettingsMenu.addItem(wideMenuSeparator(width: settingsRowWidth, leadingInset: 14, trailingInset: 14))
        dockAwaySettingsMenu.addItem(desktopManagerItem)

        let managerPointerTitle = "Teleport Pointer in Desktop Manager"
        let managerPointerItem = NSMenuItem(title: managerPointerTitle, action: nil, keyEquivalent: "")
        let managerPointerRow = DockSettingPersistenceRowView(
            title: managerPointerTitle,
            isOn: UserDefaults.standard.bool(forKey: "moveCursorToSelectedDisplay"),
            width: settingsRowWidth,
            leadingInset: 12, trailingInset: 7, titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: managerPointerTitle,
            helpTextProvider: {
                "After a successful desktop selection on another display, moves your pointer to the center of that display.\n\n• Works with mouse and keyboard selection in Desktop Manager.\n• Selecting a desktop on the same display leaves the pointer where it is.\n• Does not change native macOS Mission Control."
            }
        ) { enabled in
            UserDefaults.standard.set(enabled, forKey: "moveCursorToSelectedDisplay")
        }
        managerPointerRow.autoresizingMask = [.width]
        managerPointerItem.view = managerPointerRow

        let keepMenuOpenTitle = "Keep Menu Open on Desktop Switch"
        let keepMenuOpenItem = NSMenuItem(title: keepMenuOpenTitle, action: nil, keyEquivalent: "")
        let keepMenuOpenRow = DockSettingPersistenceRowView(
            title: keepMenuOpenTitle,
            isOn: keepMenuOpenOnDesktopSwitch,
            width: settingsRowWidth,
            leadingInset: 12, trailingInset: 7, titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: keepMenuOpenTitle,
            helpTextProvider: {
                "Reopens the DockAway menu automatically after you switch to another desktop in Desktop Manager.\n\n• Off by default: the menu closes as soon as you land on the desktop you chose.\n• Turn this on if you frequently hop across multiple desktops in a row."
            }
        ) { [weak self] enabled in
            self?.keepMenuOpenOnDesktopSwitch = enabled
            self?.keepMenuOpenOnDesktopSwitchRowView?.setOn(enabled)
        }
        keepMenuOpenRow.autoresizingMask = [.width]
        keepMenuOpenItem.view = keepMenuOpenRow
        self.keepMenuOpenOnDesktopSwitchRowView = keepMenuOpenRow

        let keepMenuOpenOnNewDesktopTitle = "Keep Menu Open on New Desktop"
        let keepMenuOpenOnNewDesktopItem = NSMenuItem(title: keepMenuOpenOnNewDesktopTitle, action: nil, keyEquivalent: "")
        let keepMenuOpenOnNewDesktopRow = DockSettingPersistenceRowView(
            title: keepMenuOpenOnNewDesktopTitle,
            isOn: keepMenuOpenOnNewDesktop,
            width: settingsRowWidth,
            leadingInset: 12, trailingInset: 7, titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: keepMenuOpenOnNewDesktopTitle,
            helpTextProvider: {
                "Keeps or reopens the DockAway menu automatically after you create a new desktop in Desktop Manager.\n\n• Off by default: creates the new desktop, switches to it, and closes the menu.\n• Turn this on to stay on the current desktop with the menu open while adding multiple desktops in a row."
            }
        ) { [weak self] enabled in
            self?.keepMenuOpenOnNewDesktop = enabled
            self?.keepMenuOpenOnNewDesktopRowView?.setOn(enabled)
        }
        keepMenuOpenOnNewDesktopRow.autoresizingMask = [.width]
        keepMenuOpenOnNewDesktopItem.view = keepMenuOpenOnNewDesktopRow
        self.keepMenuOpenOnNewDesktopRowView = keepMenuOpenOnNewDesktopRow

        let boxWallpaperTitle = "Show Wallpaper in Desktop Boxes"
        let boxWallpaperItem = NSMenuItem(title: boxWallpaperTitle, action: nil, keyEquivalent: "")
        let boxWallpaperRow = DockSettingPersistenceRowView(
            title: boxWallpaperTitle,
            isOn: DesktopWallpaperThumbnails.isEnabled,
            width: settingsRowWidth,
            leadingInset: 12, trailingInset: 7, titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: boxWallpaperTitle,
            helpTextProvider: {
                "Shows each desktop's own wallpaper in its box in Desktop Manager, slightly blurred behind app icons, so empty desktops are easy to spot.\n\n• If your wallpaper is in a protected folder such as Downloads or Desktop, DockAway explains why before macOS asks for access.\n• While it's off, DockAway doesn't look at your wallpapers for the boxes at all."
            }
        ) { [weak self] enabled in
            self?.setDesktopBoxWallpaperEnabled(enabled)
        }
        boxWallpaperRow.autoresizingMask = [.width]
        boxWallpaperItem.view = boxWallpaperRow
        self.desktopBoxWallpaperRowView = boxWallpaperRow

        let keyboardNavItem = NSMenuItem(title: "Keyboard Navigation", action: nil, keyEquivalent: "")
        keyboardNavItem.view = SubmenuLabelView.keyboardNavigation()
        keyboardNavItem.state = .on
        keyboardNavItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "keyboard",
            accessibilityDescription: "Keyboard Navigation"
        ))
        let keyboardNavMenu = NSMenu(title: "Keyboard Navigation")
        keyboardNavMenu.autoenablesItems = false
        keyboardNavMenu.delegate = self
        self.keyboardNavigationMenu = keyboardNavMenu
        keyboardNavItem.submenu = keyboardNavMenu
        dockAwaySettingsMenu.addItem(keyboardNavItem)
        dockAwaySettingsMenu.addItem(boxWallpaperItem)
        dockAwaySettingsMenu.addItem(managerPointerItem)
        dockAwaySettingsMenu.addItem(keepMenuOpenItem)
        dockAwaySettingsMenu.addItem(keepMenuOpenOnNewDesktopItem)
        dockAwaySettingsMenu.addItem(wideMenuSeparator(width: settingsRowWidth, leadingInset: 14, trailingInset: 14))

        let teleportCursorItem = NSMenuItem(title: "Teleport Pointer to Dock Icon's Window", action: nil, keyEquivalent: "")
        let teleportCursorRow = DockSettingPersistenceRowView(
            title: "Teleport Pointer to Dock Icon's Window",
            isOn: isTeleportCursorEnabled,
            width: settingsRowWidth,
            leadingInset: 12,
            trailingInset: 7,
            titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: "Teleport Pointer to Dock Icon's Window",
            helpTextProvider: {
                "When switching to an application on another display, automatically moves the mouse pointer to that app's frontmost window.\n\n• Waits for the click to finish and the window to settle before moving your pointer.\n• Eliminates long pointer travel across multi-monitor workspaces.\n• Only teleports when switching to an app on a different display."
            }
        ) { [weak self] enabled in
            self?.setTeleportCursorEnabled(enabled)
        }
        teleportCursorRow.autoresizingMask = [.width]
        teleportCursorItem.view = teleportCursorRow
        self.teleportCursorRowView = teleportCursorRow
        dockAwaySettingsMenu.addItem(teleportCursorItem)

        let teleportWindowMoveTitle = "Teleport Pointer on “Move to Display”"
        let teleportWindowMoveItem = NSMenuItem(title: teleportWindowMoveTitle, action: nil, keyEquivalent: "")
        let teleportWindowMoveRow = DockSettingPersistenceRowView(
            title: teleportWindowMoveTitle,
            isOn: isTeleportWindowMoveEnabled,
            width: settingsRowWidth,
            leadingInset: 12,
            trailingInset: 7,
            titleLeadingAdjustment: 2,
            indicatorSize: 14,
            helpHeading: "Teleport Pointer on “Move to Display”",
            helpTextProvider: {
                "When moving a window to another monitor via macOS window controls, automatically teleports your mouse pointer along with the window.\n\n• Works when clicking “Move to [Display]” in the green window button options.\n• Keeps your focus immediately on the window in its new location.\n• Continues your workflow uninterrupted without searching for your pointer."
            }
        ) { [weak self] enabled in
            self?.setTeleportWindowMoveEnabled(enabled)
        }
        teleportWindowMoveRow.autoresizingMask = [.width]
        teleportWindowMoveItem.view = teleportWindowMoveRow
        self.teleportWindowMoveRowView = teleportWindowMoveRow
        dockAwaySettingsMenu.addItem(teleportWindowMoveItem)
        dockAwaySettingsMenu.addItem(wideMenuSeparator(width: settingsRowWidth, leadingInset: 14, trailingInset: 14))
        let focusOnHoverTitle = "Focus on Hover"
        let focusOnHoverItem = NSMenuItem(
            title: focusOnHoverTitle,
            action: nil,
            keyEquivalent: ""
        )
        let focusOnHoverIcon = NSImage(
            systemSymbolName: "cursorarrow.motionlines",
            accessibilityDescription: focusOnHoverTitle
        ) ?? NSImage(
            systemSymbolName: "cursorarrow",
            accessibilityDescription: focusOnHoverTitle
        )
        focusOnHoverItem.view = DockAwayMenuRowView(
            title: focusOnHoverTitle,
            icon: focusOnHoverIcon,
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 0,
            width: settingsRowWidth
        )
        focusOnHoverItem.state = .on
        focusOnHoverItem.onStateImage = menuIcon(from: focusOnHoverIcon)
        let focusOnHoverMenu = NSMenu(title: focusOnHoverTitle)
        focusOnHoverMenu.autoenablesItems = false
        focusOnHoverMenu.delegate = self
        self.focusOnHoverMenu = focusOnHoverMenu
        focusOnHoverItem.submenu = focusOnHoverMenu
        let displayOrderItem = NSMenuItem(title: "List Active Display on Top", action: nil, keyEquivalent: "")
        displayOrderItem.view = SubmenuLabelView.displayOrder()
        displayOrderItem.state = .on
        displayOrderItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "display",
            accessibilityDescription: "List Active Display on Top"
        ))
        let displayOrderMenu = NSMenu(title: displayOrderItem.title)
        displayOrderMenu.autoenablesItems = false
        displayOrderMenu.delegate = self
        self.displayOrderMenu = displayOrderMenu
        displayOrderItem.submenu = displayOrderMenu
        let desktopIndicatorAppearanceItem = NSMenuItem(title: "Menu Bar Indicator", action: nil, keyEquivalent: "")
        desktopIndicatorAppearanceItem.view = SubmenuLabelView.desktopIndicatorAppearance()
        desktopIndicatorAppearanceItem.state = .on
        desktopIndicatorAppearanceItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "menubar.rectangle",
            accessibilityDescription: "Menu Bar Indicator"
        ))
        let desktopIndicatorAppearanceMenu = NSMenu(title: "Menu Bar Indicator")
        desktopIndicatorAppearanceMenu.autoenablesItems = false
        desktopIndicatorAppearanceMenu.delegate = self
        self.desktopIndicatorAppearanceMenu = desktopIndicatorAppearanceMenu
        desktopIndicatorAppearanceItem.submenu = desktopIndicatorAppearanceMenu
        let missionControlItem = NSMenuItem(title: "Mission Control", action: nil, keyEquivalent: "")
        missionControlItem.view = SubmenuLabelView.missionControl()
        missionControlItem.state = .on
        missionControlItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "rectangle.3.group",
            accessibilityDescription: "Mission Control"
        ))
        let missionControlMenu = NSMenu(title: "Mission Control")
        missionControlMenu.delegate = self
        missionControlMenu.autoenablesItems = false
        self.missionControlMenu = missionControlMenu
        missionControlItem.submenu = missionControlMenu
        dockAwaySettingsMenu.addItem(desktopIndicatorAppearanceItem)
        dockAwaySettingsMenu.addItem(displayOrderItem)
        dockAwaySettingsMenu.addItem(missionControlItem)
        dockAwaySettingsMenu.addItem(focusOnHoverItem)
        let extrasItem = NSMenuItem(title: "Extras", action: nil, keyEquivalent: "")
        extrasItem.view = DockAwayMenuRowView(
            title: "Extras",
            icon: NSImage(
                systemSymbolName: "ellipsis.circle",
                accessibilityDescription: "Extras"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 0,
            width: settingsRowWidth
        )
        extrasItem.state = .on
        extrasItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "ellipsis.circle",
            accessibilityDescription: "Extras"
        ))
        let extrasMenu = NSMenu(title: "Extras")
        extrasMenu.autoenablesItems = false
        extrasMenu.delegate = self
        self.extrasMenu = extrasMenu
        extrasItem.submenu = extrasMenu
        dockAwaySettingsMenu.addItem(extrasItem)
        let advancedItem = NSMenuItem(title: "Advanced", action: nil, keyEquivalent: "")
        advancedItem.view = DockAwayMenuRowView(
            title: "Advanced",
            icon: NSImage(
                systemSymbolName: "gearshape.2",
                accessibilityDescription: "Advanced"
            ),
            hasSubmenu: true,
            leadingInset: 12,
            titleLeadingAdjustment: 0,
            width: settingsRowWidth
        )
        advancedItem.state = .on
        advancedItem.onStateImage = menuIcon(from: NSImage(
            systemSymbolName: "gearshape.2",
            accessibilityDescription: "Advanced"
        ))
        let advancedMenu = NSMenu(title: "Advanced")
        advancedMenu.autoenablesItems = false
        advancedMenu.delegate = self
        self.advancedMenu = advancedMenu
        advancedItem.submenu = advancedMenu
        dockAwaySettingsMenu.addItem(advancedItem)
    }

    private func populateKeyboardNavigationMenuIfNeeded(_ keyboardNavMenu: NSMenu) {
        guard keyboardNavMenu.items.isEmpty else { return }
        let navSubmenuWidth: CGFloat = 320

        let enableNavTitle = "Keyboard Navigation"
        let enableNavItem = NSMenuItem(title: enableNavTitle, action: nil, keyEquivalent: "")
        let enableNavRow = DockSettingToggleRowView(
            title: enableNavTitle,
            isOn: KeyboardNavigationPreferences.isEnabled,
            width: navSubmenuWidth,
            leadingInset: 18,
            // Lines up with the Right Hand and Left Hand switches below.
            trailingInset: 18
        ) { [weak self] enabled in
            self?.setKeyboardNavigationEnabled(enabled)
        }
        enableNavRow.autoresizingMask = [.width]
        enableNavItem.view = enableNavRow
        self.keyboardNavigationEnabledRowView = enableNavRow
        keyboardNavMenu.addItem(enableNavItem)
        keyboardNavMenu.addItem(wideMenuSeparator(width: navSubmenuWidth, leadingInset: 18, trailingInset: 14))

        // Each hand can be disabled independently without changing its bindings.
        let rightHandHeaderItem = NSMenuItem(title: "Right Hand", action: nil, keyEquivalent: "")
        let rightHandToggleRow = DockSettingHandToggleHeaderView(
            title: "Right Hand",
            isOn: KeyboardNavigationPreferences.isRightHandEnabled,
            width: navSubmenuWidth,
        ) { [weak self] enabled in
            self?.setKeyboardNavigationHandEnabled(.rightHand, enabled: enabled)
        }
        rightHandHeaderItem.view = rightHandToggleRow
        self.keyboardNavigationHandToggleRows[.rightHand] = rightHandToggleRow
        keyboardNavMenu.addItem(rightHandHeaderItem)

        var navRows: [DockSettingKeyRebindRowView] = []
        let currentSettings = KeyboardNavigationPreferences.current
        let isNavEnabled = KeyboardNavigationPreferences.isEnabled

        for action in NavigationAction.allCases {
            let item = NSMenuItem()
            let sc = currentSettings.shortcut(for: .rightHand, action: action, slot: 1)
            let isDual = (action == .close || action == .select)
            let secSc = isDual ? currentSettings.shortcut(for: .rightHand, action: action, slot: 2) : nil
            let row = DockSettingKeyRebindRowView(
                hand: .rightHand,
                action: action,
                keyCode: sc.keyCode,
                modifiers: sc.modifiers,
                secondaryKeyCode: secSc?.keyCode,
                secondaryModifiers: secSc?.modifiers ?? 0,
                width: navSubmenuWidth
            ) { [weak self] slot, newCode, newMods in
                var settings = KeyboardNavigationPreferences.current
                settings.setShortcut(keyCode: newCode, modifiers: newMods, for: .rightHand, action: action, slot: slot)
                KeyboardNavigationPreferences.current = settings
                self?.openShortcutHotKey?.reloadHotKeys()
                self?.refreshKeyboardNavigationMenu()
            }
            row.setControlEnabled(isNavEnabled && KeyboardNavigationPreferences.isRightHandEnabled)
            item.view = row
            keyboardNavMenu.addItem(item)
            navRows.append(row)
        }

        let rightOptionArrowTitle = "Switch Desktops (Right ⌥ + ←/→)"
        let rightOptionArrowItem = NSMenuItem(title: rightOptionArrowTitle, action: nil, keyEquivalent: "")
        let rightOptionArrowRow = DockSettingToggleRowView(
            title: rightOptionArrowTitle,
            isOn: KeyboardNavigationPreferences.isRightOptionArrowSwitchEnabled,
            width: navSubmenuWidth,
            leadingInset: 18,
            trailingInset: 18
        ) { [weak self] enabled in
            KeyboardNavigationPreferences.isRightOptionArrowSwitchEnabled = enabled
            self?.refreshRightOptionArrowSpaceSwitchController()
            self?.refreshKeyboardNavigationMenu()
            self?.permissionSetupKeyboardSettingsView?.refreshRows()
        }
        rightOptionArrowRow.setControlEnabled(isNavEnabled && KeyboardNavigationPreferences.isRightHandEnabled)
        rightOptionArrowRow.autoresizingMask = [.width]
        rightOptionArrowItem.view = rightOptionArrowRow
        self.rightOptionArrowSwitchRowView = rightOptionArrowRow
        keyboardNavMenu.addItem(rightOptionArrowItem)

        let rightOptionSlashTitle = "Delete Desktop (Right ⌥ + /)"
        let rightOptionSlashItem = NSMenuItem(title: rightOptionSlashTitle, action: nil, keyEquivalent: "")
        let rightOptionSlashRow = DockSettingToggleRowView(
            title: rightOptionSlashTitle,
            isOn: KeyboardNavigationPreferences.isRightOptionSlashDeleteEnabled,
            width: navSubmenuWidth,
            leadingInset: 18,
            trailingInset: 18
        ) { [weak self] enabled in
            KeyboardNavigationPreferences.isRightOptionSlashDeleteEnabled = enabled
            self?.refreshRightOptionArrowSpaceSwitchController()
            self?.refreshKeyboardNavigationMenu()
            self?.permissionSetupKeyboardSettingsView?.refreshRows()
        }
        rightOptionSlashRow.setControlEnabled(isNavEnabled && KeyboardNavigationPreferences.isRightHandEnabled)
        rightOptionSlashRow.autoresizingMask = [.width]
        rightOptionSlashItem.view = rightOptionSlashRow
        self.rightOptionSlashDeleteRowView = rightOptionSlashRow
        keyboardNavMenu.addItem(rightOptionSlashItem)

        keyboardNavMenu.addItem(wideMenuSeparator(width: navSubmenuWidth, leadingInset: 18, trailingInset: 14))

        // Left Hand Section (Below)
        let leftHandHeaderItem = NSMenuItem(title: "Left Hand", action: nil, keyEquivalent: "")
        let leftHandToggleRow = DockSettingHandToggleHeaderView(
            title: "Left Hand",
            isOn: KeyboardNavigationPreferences.isLeftHandEnabled,
            width: navSubmenuWidth,
        ) { [weak self] enabled in
            self?.setKeyboardNavigationHandEnabled(.leftHand, enabled: enabled)
        }
        leftHandHeaderItem.view = leftHandToggleRow
        self.keyboardNavigationHandToggleRows[.leftHand] = leftHandToggleRow
        keyboardNavMenu.addItem(leftHandHeaderItem)

        for action in NavigationAction.allCases {
            let item = NSMenuItem()
            let sc = currentSettings.shortcut(for: .leftHand, action: action, slot: 1)
            let row = DockSettingKeyRebindRowView(
                hand: .leftHand,
                action: action,
                keyCode: sc.keyCode,
                modifiers: sc.modifiers,
                width: navSubmenuWidth
            ) { [weak self] slot, newCode, newMods in
                var settings = KeyboardNavigationPreferences.current
                settings.setShortcut(keyCode: newCode, modifiers: newMods, for: .leftHand, action: action, slot: slot)
                KeyboardNavigationPreferences.current = settings
                self?.openShortcutHotKey?.reloadHotKeys()
                self?.refreshKeyboardNavigationMenu()
            }
            row.setControlEnabled(isNavEnabled && KeyboardNavigationPreferences.isLeftHandEnabled)
            item.view = row
            keyboardNavMenu.addItem(item)
            navRows.append(row)
        }

        self.keyboardNavigationRowViews = navRows

        keyboardNavMenu.addItem(wideMenuSeparator(width: navSubmenuWidth, leadingInset: 18, trailingInset: 14))

        // Reset Keyboard Binds to Default
        let resetControlsItem = NSMenuItem(title: "Reset Shortcuts to Defaults", action: nil, keyEquivalent: "")
        let resetControlsRow = DockSettingResetControlsRowView(
            leadingInset: 18,
            titleLeadingAdjustment: 1.5,
            width: navSubmenuWidth
        ) { [weak self] cascadeFinished in
            // Start beside Reset and travel upward through both hand sections.
            guard let self else {
                cascadeFinished()
                return
            }
            let rows = Array(self.keyboardNavigationRowViews.reversed())
            let defaults = KeyboardNavigationSettings()
            if rows.isEmpty {
                KeyboardNavigationPreferences.resetToDefaults()
                self.openShortcutHotKey?.reloadHotKeys()
                cascadeFinished()
                return
            }
            let rowCount = rows.count
            for (index, row) in rows.enumerated() {
                row.animateResetFeedback(
                    rowIndex: index,
                    onRedReached: { [weak self, weak row] in
                        guard let self, let row else { return }
                        self.resetKeyboardNavigationRowToDefault(
                            row,
                            defaults: defaults,
                            isFinalRow: index == rowCount - 1
                        )
                    },
                    onComplete: index == rowCount - 1 ? cascadeFinished : nil
                )
            }
        }
        resetControlsRow.setControlEnabled(isNavEnabled)
        resetControlsItem.view = resetControlsRow
        self.resetKeyboardControlsRowView = resetControlsRow
        keyboardNavMenu.addItem(resetControlsItem)
    }

    private func populateFocusOnHoverMenuIfNeeded(_ focusOnHoverMenu: NSMenu) {
        guard focusOnHoverMenu.items.isEmpty else { return }
        let settingsRowWidth: CGFloat = 300
        let focusOnHoverRowWidth = max(settingsRowWidth, 330)

        let hoverEnabledTitle = "Focus on Hover"
        let hoverEnabledItem = NSMenuItem(
            title: hoverEnabledTitle,
            action: nil,
            keyEquivalent: ""
        )
        let hoverEnabledRow = DockSettingToggleRowView(
            title: hoverEnabledTitle,
            isOn: FocusOnHoverController.isEnabled,
            width: focusOnHoverRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: hoverEnabledTitle,
            helpTextProvider: {
                "Focuses the window under your pointer after the delay below, without a click, so what you type goes where you're pointing.\n\n• Bring Window to Front decides whether it also comes above the windows overlapping it.\n• Wait for Pointer to Stop holds off until the pointer settles.\n• Nothing changes while a menu is open, a mouse button is held, or a desktop is switching.\n• Apps in the Focus Prevention Blacklist aren't focused this way, and keep focus while they're in front."
            }
        ) { [weak self] enabled in
            UserDefaults.standard.set(
                enabled,
                forKey: FocusOnHoverController.enabledPreferenceKey
            )
            self?.focusOnHoverEnabledRowView?.setOn(enabled)
            self?.refreshFocusOnHoverController()
        }
        hoverEnabledItem.view = hoverEnabledRow
        self.focusOnHoverEnabledRowView = hoverEnabledRow
        focusOnHoverMenu.addItem(hoverEnabledItem)
        focusOnHoverMenu.addItem(wideMenuSeparator(
            width: focusOnHoverRowWidth,
            leadingInset: 18,
            trailingInset: 14
        ))

        let hoverDelayItem = NSMenuItem(title: "Focus Delay", action: nil, keyEquivalent: "")
        let hoverDelayView = DockSettingSliderView(
            title: "Focus Delay",
            leadingTitle: "Instant",
            trailingTitle: "2 sec",
            accessibilityLabel: "Hover focus delay",
            accessibilityHelp: "Set how long the pointer must remain over a window before it receives focus.",
            width: focusOnHoverRowWidth,
            helpHeading: "Focus Delay",
            helpTextProvider: {
                "Controls how long your pointer must remain over a window before DockAway focuses it.\n\n• Slide left for immediate focus.\n• A short delay prevents windows from taking focus while you simply pass over them.\n• Changes apply immediately."
            }
        )
        hoverDelayView.slider.minValue = 0
        hoverDelayView.slider.maxValue = 2
        hoverDelayView.slider.snapMarkerValues = [0.05, 0.1, 0.25, 0.5, 0.75, 1.0, 1.5]
        hoverDelayView.slider.target = self
        hoverDelayView.slider.action = #selector(previewFocusOnHoverDelay(_:))
        hoverDelayView.slider.commitHandler = { [weak self] delay in
            UserDefaults.standard.set(
                delay,
                forKey: FocusOnHoverController.delayPreferenceKey
            )
            self?.refreshFocusOnHoverMenu()
        }
        hoverDelayItem.view = hoverDelayView
        self.focusOnHoverDelaySliderView = hoverDelayView
        focusOnHoverMenu.addItem(hoverDelayItem)

        let pointerStopTitle = "Wait for Pointer to Stop"
        let pointerStopItem = NSMenuItem(
            title: pointerStopTitle,
            action: nil,
            keyEquivalent: ""
        )
        let pointerStopRow = DockSettingToggleRowView(
            title: pointerStopTitle,
            isOn: FocusOnHoverController.waitsForPointerToStop,
            width: focusOnHoverRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: pointerStopTitle,
            helpTextProvider: {
                "Waits until the pointer stops moving before focusing or bringing a window forward.\n\n• The Focus Delay starts over whenever the pointer moves.\n• Windows you pass over on the way somewhere else are left alone."
            }
        ) { [weak self] enabled in
            UserDefaults.standard.set(
                enabled,
                forKey: FocusOnHoverController.waitsForPointerToStopPreferenceKey
            )
            self?.focusOnHoverPointerStopRowView?.setOn(enabled)
        }
        pointerStopRow.toggleControl.setAccessibilityHelp(
            "Waits until the pointer stops moving before focusing or bringing a window forward. The hover focus delay restarts whenever the pointer moves."
        )
        pointerStopItem.view = pointerStopRow
        self.focusOnHoverPointerStopRowView = pointerStopRow
        focusOnHoverMenu.addItem(pointerStopItem)

        let raiseTitle = "Bring Window to Front"
        let raiseItem = NSMenuItem(title: raiseTitle, action: nil, keyEquivalent: "")
        let raiseRow = DockSettingToggleRowView(
            title: raiseTitle,
            isOn: FocusOnHoverController.raisesWindow,
            width: focusOnHoverRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: raiseTitle,
            helpTextProvider: {
                "Raises the exact hovered window above overlapping windows when it receives focus.\n\nTurn this off when you want keyboard focus to follow the pointer with the least possible change to window order."
            }
        ) { [weak self] enabled in
            UserDefaults.standard.set(
                enabled,
                forKey: FocusOnHoverController.raisesWindowPreferenceKey
            )
            self?.focusOnHoverRaiseRowView?.setOn(enabled)
        }
        raiseItem.view = raiseRow
        self.focusOnHoverRaiseRowView = raiseRow
        focusOnHoverMenu.addItem(raiseItem)
        focusOnHoverMenu.addItem(wideMenuSeparator(
            width: focusOnHoverRowWidth,
            leadingInset: 18,
            trailingInset: 14
        ))

        let focusBlacklistItem = NSMenuItem(
            title: "Focus Prevention Blacklist",
            action: nil,
            keyEquivalent: ""
        )
        focusBlacklistItem.view = DockAwayMenuRowView(
            title: "Focus Prevention Blacklist",
            icon: NSImage(
                systemSymbolName: "hand.raised",
                accessibilityDescription: "Focus Prevention Blacklist"
            ),
            hasSubmenu: true,
            leadingInset: 18,
            titleLeadingAdjustment: 1,
            width: focusOnHoverRowWidth
        )
        let focusBlacklistMenu = NSMenu(title: "Focus Prevention Blacklist")
        focusBlacklistMenu.autoenablesItems = false
        focusBlacklistMenu.delegate = self
        focusBlacklistItem.submenu = focusBlacklistMenu
        self.focusOnHoverBlacklistMenu = focusBlacklistMenu
        focusOnHoverMenu.addItem(focusBlacklistItem)
    }

    private func populateDisplayOrderMenuIfNeeded(_ displayOrderMenu: NSMenu) {
        guard displayOrderMenu.items.isEmpty else { return }
        let displayRowWidth: CGFloat = 210

        let numericalItem = NSMenuItem(title: DisplayListOrder.numerical.title, action: #selector(selectDisplayListOrder(_:)), keyEquivalent: "")
        numericalItem.representedObject = DisplayListOrder.numerical.rawValue
        let numericalRow = DockSettingPersistenceRowView(
            title: DisplayListOrder.numerical.title,
            isOn: DisplayListOrder.current == .numerical,
            width: displayRowWidth,
            leadingInset: 18,
            titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13),
            indicatorSize: 16,
            multiline: false,
            helpHeading: DisplayListOrder.numerical.title,
            helpTextProvider: {
                "Maintains standard numerical order for all displays in Desktop Manager:\n[> Display 1 > Display 2 > Display 3]\n\n• Displays are always listed in ascending numerical order.\n• Keeps display order fixed and predictable regardless of pointer movement.\n• Turning this on turns off Active First ordering."
            }
        ) { [weak self] _ in
            self?.applyDisplayListOrderSelection(.numerical)
        }
        numericalItem.view = numericalRow
        displayOrderRows[.numerical] = numericalRow
        displayOrderMenu.addItem(numericalItem)

        let activeFirstItem = NSMenuItem(title: DisplayListOrder.activeFirst.title, action: #selector(selectDisplayListOrder(_:)), keyEquivalent: "")
        activeFirstItem.representedObject = DisplayListOrder.activeFirst.rawValue
        let activeFirstRow = DockSettingPersistenceRowView(
            title: DisplayListOrder.activeFirst.title,
            isOn: DisplayListOrder.current != .numerical,
            width: displayRowWidth,
            leadingInset: 18,
            titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13),
            indicatorSize: 16,
            multiline: false,
            helpHeading: DisplayListOrder.activeFirst.title,
            helpTextProvider: {
                "Places the active display on top, with remaining displays in numerical order:\n[> Active Display > Display 1 > Display 2]\n\n• Positions the display containing your pointer at the top of Desktop Manager.\n• Remaining secondary displays follow in standard numerical sequence.\n• Automatically reorders as you move your pointer between monitors."
            }
        ) { [weak self] _ in
            self?.applyDisplayListOrderSelection(.activeFirst)
        }
        activeFirstItem.view = activeFirstRow
        displayOrderRows[.activeFirst] = activeFirstRow
        displayOrderMenu.addItem(activeFirstItem)

        displayOrderMenu.addItem(wideMenuSeparator(width: displayRowWidth, leadingInset: 18, trailingInset: 14))

        let lastUsedItem = NSMenuItem(title: DisplayListOrder.lastUsed.title, action: #selector(selectDisplayListOrder(_:)), keyEquivalent: "")
        lastUsedItem.representedObject = DisplayListOrder.lastUsed.rawValue
        let lastUsedRow = DockSettingPersistenceRowView(
            title: DisplayListOrder.lastUsed.title,
            isOn: DisplayListOrder.current == .lastUsed,
            width: displayRowWidth,
            leadingInset: 18,
            titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13),
            indicatorSize: 16,
            multiline: false,
            helpHeading: DisplayListOrder.lastUsed.title,
            helpTextProvider: { [weak self] in
                guard let self else { return "" }
                let screenCount = max(NSScreen.screens.count, self.desktopDisplaySections.count)
                let hasThreeOrMore = screenCount >= 3
                let isActiveFirstOn = DisplayListOrder.current != .numerical
                if !isActiveFirstOn {
                    return "Orders remaining displays below the active display by recency:\n[> Active Display > Last Used (Display 2) > Last Used (Display 1)]\n\n• Currently disabled: Requires “Active First” to be enabled first.\n• With 3 or more displays connected, secondary displays sort by most recent focus."
                } else if !hasThreeOrMore {
                    return "Orders remaining displays below the active display by recency:\n[> Active Display > Last Used (Display 2) > Last Used (Display 1)]\n\n• Currently disabled: Requires 3 or more connected displays (currently \(screenCount)).\n• With 3 or more displays, secondary displays appear in order of last use."
                } else {
                    return "Orders remaining displays below the active display by recency:\n[> Active Display > Last Used (Display 2) > Last Used (Display 1)]\n\n• The most recently focused secondary display appears right below the active display.\n• Keeps your most relevant desktop spaces immediately accessible.\n• Automatically updates whenever you switch between displays."
                }
            }
        ) { [weak self] _ in
            self?.applyDisplayListOrderSelection(.lastUsed)
        }
        lastUsedItem.view = lastUsedRow
        displayOrderRows[.lastUsed] = lastUsedRow
        displayOrderMenu.addItem(lastUsedItem)
    }

    private func populateDesktopIndicatorAppearanceMenuIfNeeded(_ desktopIndicatorAppearanceMenu: NSMenu) {
        guard desktopIndicatorAppearanceMenu.items.isEmpty else { return }
        let desktopTooltipTitle = "Desktop Change Popup"
        let desktopChangeTooltipMenu = NSMenu(title: desktopTooltipTitle)
        desktopChangeTooltipMenu.autoenablesItems = false
        desktopChangeTooltipMenu.delegate = self
        self.desktopChangeTooltipMenu = desktopChangeTooltipMenu
        for appearance in [DesktopIndicatorAppearance.systemText] {
            let item = NSMenuItem()
            item.tag = -105
            let indicatorRow = DesktopIndicatorPreviewRow(title: "Desktop Number")
            indicatorRow.onPreviewClick = { [weak self] point in
                // One display has a single look of its own, nothing to pick.
                guard let self, self.desktopDisplaySections.count > 1 else { return }
                let sections = self.orderedIndicatorSections
                let count = sections.count
                let stacked = UserDefaults.standard.object(forKey: "stackDisplayIndicators") as? Bool ?? true
                let rows = stacked && count > 1 ? DisplayIndicatorGroup.rowIndices(count: count) : [Array(0..<count)]
                let row = rows[min(rows.count - 1, max(0, Int(point.y * CGFloat(rows.count))))]
                var column = min(row.count - 1, max(0, Int(point.x * CGFloat(row.count))))
                if !stacked || count == 1 {
                    let widths = sections.map { section -> CGFloat in
                        let snapshot = section.snapshot
                        let number = snapshot.desktopIDs.firstIndex(of: snapshot.currentID)
                        let entry = DisplayIndicatorGroup.Entry(name: section.name,
                            builtIn: CGDisplayIsBuiltin(snapshot.displayID) != 0,
                            current: (number ?? 0) + 1, total: snapshot.desktopIDs.count, fullscreen: number == nil,
                            appearance: self.displayTextStyle(self.indicatorDisplayKey(snapshot.displayID)))
                        return DisplayIndicatorGroup.text(entries: [entry], style: self.globalDesktopTextStyle, stacked: false).size().width
                    }
                    let gap = (" " as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 9)]).width
                    let total = widths.reduce(0, +) + gap * CGFloat(max(0, count - 1))
                    let x = point.x * (total + 16) - 8
                    var right: CGFloat = 0
                    for (index, width) in widths.enumerated() {
                        right += width + gap
                        if x < right { column = index; break }
                    }
                }
                let index = row[column]
                self.indicatorEditingDisplay = self.indicatorDisplayKey(sections[index].snapshot.displayID)
                self.refreshDesktopIndicatorAppearanceMenu()
            }
            indicatorRow.onToggle = { [weak self] enabled in
                guard let self else { return }
                self.saveCleanDesktopTextStyle(self.cleanDesktopTextStyle)
                MenuBarIndicatorPreference.setDesktopIndicatorEnabled(enabled, for: self.indicatorLayout)
                self.desktopChangeTooltip.dismiss(animated: true)
                self.pendingDisplayLayoutRefresh = true
                self.updateMenuBarDesktopBadge(liveCustomization: true)
            }
            indicatorRow.onDockIndicatorToggle = { [weak self] enabled in
                guard let self else { return }
                let layout = self.indicatorLayout
                let desktopWasShown = DesktopIndicatorPreference.isEnabled(for: layout)
                MenuBarIndicatorPreference.setDockIndicatorEnabled(enabled, for: layout)
                if !desktopWasShown, DesktopIndicatorPreference.isEnabled(for: layout) {
                    // Turning the arrows off brought the desktop indicator back.
                    self.pendingDisplayLayoutRefresh = true
                }
                self.updateMenuBarDesktopBadge(liveCustomization: true)
            }
            item.view = indicatorRow
            desktopIndicatorAppearanceMenu.addItem(item)

            let desktopTooltipItem = NSMenuItem(title: desktopTooltipTitle, action: nil, keyEquivalent: "")
            desktopTooltipItem.tag = -108
            let desktopTooltipRow = DockSettingToggleRowView(
                title: desktopTooltipTitle,
                isOn: UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
                width: 280,
                leadingInset: 20,
                trailingInset: 12,
                hasSubmenu: true
            ) { [weak self] enabled in
                UserDefaults.standard.set(enabled, forKey: DesktopChangeTooltip.preferenceKey)
                self?.desktopChangeTooltip.setEnabled(enabled)
                self?.refreshDesktopBoundarySwipeObserver()
                self?.refreshDesktopChangeTooltipMenu()
                self?.refreshDesktopIndicatorAppearanceMenu()
            }
            desktopTooltipRow.autoresizingMask = [.width]
            desktopTooltipItem.view = desktopTooltipRow
            self.desktopChangeTooltipRowView = desktopTooltipRow
            desktopTooltipItem.submenu = desktopChangeTooltipMenu
            desktopIndicatorAppearanceMenu.addItem(desktopTooltipItem)

            let targetItem = NSMenuItem(title: "Customize: All Displays", action: nil, keyEquivalent: "")
            targetItem.tag = -106
            targetItem.view = SubmenuLabelView.customizeDisplays()
            targetItem.submenu = NSMenu()
            targetItem.submenu?.autoenablesItems = false
            desktopIndicatorAppearanceMenu.addItem(targetItem)
            let targetSeparator = NSMenuItem.separator()
            targetSeparator.tag = -107
            desktopIndicatorAppearanceMenu.addItem(targetSeparator)
            if appearance == .systemText {
                let optionsItem = NSMenuItem()
                optionsItem.tag = -100
                let options = DesktopIndicatorStyleOptionsView(frame: .zero)
                let appearanceControlWidth = options.intrinsicContentSize.width
                options.onChange = { [weak self] option, enabled in
                    guard let self else { return }
                    var style = self.cleanDesktopTextStyle
                    if option == 11 {
                        UserDefaults.standard.set(enabled, forKey: "activeDisplayIndicatorFirst")
                        self.configureDisplayAccentTracking()
                        self.pendingDisplayLayoutRefresh = true
                        self.updateMenuBarDesktopBadge(liveCustomization: true)
                        return
                    }
                    if option == 12 {
                        style.pillOnlyWhenActive = enabled
                        if enabled {
                            style.encapsulatesDockIndicator = false
                        }
                        self.saveCleanDesktopTextStyle(style)
                        self.configureDisplayAccentTracking()
                        self.pendingDisplayLayoutRefresh = true
                        self.updateMenuBarDesktopBadge(liveCustomization: true)
                        return
                    }
                    if option == 7 {
                        style.encapsulatesDockIndicator = enabled
                        if enabled {
                            style.pillOnlyWhenActive = false
                        }
                        self.saveCleanDesktopTextStyle(style)
                        self.pendingDisplayLayoutRefresh = true
                        self.updateMenuBarDesktopBadge(liveCustomization: true)
                        return
                    }
                    if option == 8 {
                        guard !enabled || style.badge != .none else { return }
                        style.accentOnlyWhenActive = enabled
                        if enabled {
                            // Untoggle Accent Color: both can't be on at the same time
                            style.usesAccentColor = false
                        }
                        self.saveCleanDesktopTextStyle(style)
                        self.configureDisplayAccentTracking()
                        self.pendingDisplayLayoutRefresh = true
                        self.updateMenuBarDesktopBadge(liveCustomization: true)
                        return
                    }
                    if option == 9 {
                        UserDefaults.standard.set(enabled, forKey: "stackDisplayIndicators")
                        self.pendingDisplayLayoutRefresh = true
                        self.updateMenuBarDesktopBadge(liveCustomization: true)
                        return
                    }
                    if option == 3 && enabled {
                        // Accent Color turned ON -> untoggle Accented Active Display Count
                        style.accentOnlyWhenActive = false
                        self.pendingDisplayLayoutRefresh = true
                    }
                    style.setOption(option, enabled: enabled)
                    if option == 5 && enabled {
                        if self.desktopDisplaySections.count >= 2 && self.indicatorEditingDisplay == nil {
                            style.encapsulatesDockIndicator = true
                            style.pillOnlyWhenActive = false
                        }
                    }
                    if style.badge == .none { style.fillOnlyWhenActive = false }
                    if (option == 0 || option == 1) && style.badge == .none {
                        style.accentOnlyWhenActive = false
                    }
                    self.saveCleanDesktopTextStyle(style)
                    self.configureDisplayAccentTracking()
                    self.updateMenuBarDesktopBadge(liveCustomization: true)
                }
                let separatorMenu = DesktopIndicatorSeparatorMenu()
                separatorMenu.onChange = { [weak self] separator in
                    guard let self else { return }
                    var style = self.cleanDesktopTextStyle
                    style.separator = separator
                    self.saveCleanDesktopTextStyle(style)
                    self.updateMenuBarDesktopBadge(liveCustomization: true)
                }
                optionsItem.view = options
                desktopIndicatorAppearanceMenu.addItem(optionsItem)
                let opacityItem = NSMenuItem()
                opacityItem.tag = -102
                let opacityView = DockSettingSliderView(
                    title: "Pill Opacity", leadingTitle: "Transparent", trailingTitle: "Opaque",
                    accessibilityLabel: "Pill opacity",
                    accessibilityHelp: "Adjust the pill background opacity. The default is 8 percent.",
                    width: appearanceControlWidth,
                    helpHeading: "Pill Opacity",
                    helpTextProvider: {
                        "Adjusts the background opacity of the desktop indicator pill container.\n\n• Slide left for subtle translucent glass or right for solid tinting.\n• Integrates smoothly with both Light and Dark mode menu bars.\n• macOS default is 8% opacity."
                    }
                )
                opacityView.slider.target = self
                opacityView.slider.action = #selector(previewIndicatorPillOpacity(_:))
                opacityView.slider.commitHandler = { [weak self] percentage in
                    self?.setIndicatorPillOpacity(percentage)
                }
                opacityItem.view = opacityView
                opacityItem.isHidden = !cleanDesktopTextStyle.usesPill
                desktopIndicatorAppearanceMenu.addItem(opacityItem)

                let cornerRadiusItem = NSMenuItem()
                cornerRadiusItem.tag = -104
                let cornerRadiusView = DockSettingSliderView(
                    title: "Pill Corner Radius",
                    leadingTitle: "Square",
                    trailingTitle: "Round",
                    accessibilityLabel: "Pill corner radius",
                    accessibilityHelp: "Adjust the pill from square corners to fully rounded corners.",
                    width: appearanceControlWidth,
                    helpHeading: "Pill Corner Radius",
                    helpTextProvider: {
                        "Changes the curvature of the desktop indicator pill.\n\n• Slide left for square corners.\n• Slide right for a fully rounded capsule.\n• Every position between them updates smoothly in real time."
                    }
                )
                cornerRadiusView.slider.target = self
                cornerRadiusView.slider.action = #selector(previewIndicatorPillCornerRadius(_:))
                cornerRadiusView.slider.commitHandler = { [weak self] percentage in
                    self?.setIndicatorPillCornerRadius(percentage)
                }
                cornerRadiusItem.view = cornerRadiusView
                cornerRadiusItem.isHidden = !cleanDesktopTextStyle.usesPill
                desktopIndicatorAppearanceMenu.addItem(cornerRadiusItem)

                let paddingItem = NSMenuItem()
                paddingItem.tag = -103
                let paddingView = PillPaddingSlidersView(width: appearanceControlWidth)
                paddingView.horizontalSlider.target = self
                paddingView.horizontalSlider.action = #selector(previewIndicatorPillPaddingHorizontal(_:))
                paddingView.horizontalSlider.commitHandler = { [weak self] value in
                    self?.setIndicatorPillPadding(value)
                }
                paddingItem.view = paddingView
                paddingItem.isHidden = !cleanDesktopTextStyle.usesPill
                desktopIndicatorAppearanceMenu.addItem(paddingItem)
                desktopIndicatorAppearanceMenu.addItem(.separator())

                // For the whole indicator on every display, so it sits with
                // the shared rows rather than one display's style.
                let menuBarPaddingItem = NSMenuItem()
                menuBarPaddingItem.tag = -110
                let menuBarPaddingView = DockSettingSliderView(
                    title: "Menu Bar Padding", leadingTitle: "None", trailingTitle: "Wide",
                    accessibilityLabel: "Menu bar padding",
                    accessibilityHelp: "Add space on each side of DockAway's indicator in the menu bar.",
                    width: appearanceControlWidth,
                    helpHeading: "Menu Bar Padding",
                    helpTextProvider: {
                        "Adds space on each side of DockAway's indicator, setting it apart from the menu bar items beside it.\n\n• Up to 12 points on each side, on top of the spacing macOS gives every item.\n• Applies to the whole indicator, on every display.\n• None keeps the spacing macOS uses."
                    }
                )
                menuBarPaddingView.slider.minValue = Self.menuBarPaddingRange.lowerBound
                menuBarPaddingView.slider.maxValue = Self.menuBarPaddingRange.upperBound
                menuBarPaddingView.slider.snapMarkerValues = [2, 4, 6, 8, 10]
                menuBarPaddingView.slider.target = self
                menuBarPaddingView.slider.action = #selector(previewMenuBarPadding(_:))
                menuBarPaddingView.slider.commitHandler = { [weak self] value in
                    self?.setMenuBarPadding(value)
                }
                menuBarPaddingView.setValue(menuBarPadding, displayText: Self.menuBarPaddingText(menuBarPadding))
                menuBarPaddingItem.view = menuBarPaddingView
                self.menuBarPaddingSliderView = menuBarPaddingView
                desktopIndicatorAppearanceMenu.addItem(menuBarPaddingItem)

                let separatorItem = NSMenuItem(title: "Desktop Number Separator", action: nil, keyEquivalent: "")
                separatorItem.tag = -101
                separatorItem.view = SubmenuLabelView.indicatorSeparator()
                separatorItem.submenu = separatorMenu
                desktopIndicatorAppearanceMenu.addItem(separatorItem)
            }
        }
    }

    private func populateDesktopChangeTooltipMenuIfNeeded(_ desktopChangeTooltipMenu: NSMenu) {
        guard desktopChangeTooltipMenu.items.isEmpty else { return }
        let tooltipSubmenuWidth: CGFloat = 280
        let tooltipDurationItem = NSMenuItem(title: "Display Duration", action: nil, keyEquivalent: "")
        let tooltipDurationView = DockSettingSliderView(
            title: "Display Duration",
            leadingTitle: "1 sec",
            trailingTitle: "10 sec",
            accessibilityLabel: "Popup display duration",
            accessibilityHelp: "Set how long the desktop change popup remains visible on screen.",
            width: tooltipSubmenuWidth,
            helpHeading: "Display Duration",
            helpTextProvider: {
                "Controls how long the desktop change popup stays on screen after switching desktops.\n\n• The popup appears centered below the menu bar on the active display.\n• Slide left for a shorter duration or right for a longer duration.\n• Snaps to every second.\n• Default duration in DockAway is 4.0 seconds.\n• Changes apply immediately."
            }
        )
        tooltipDurationView.slider.minValue = DesktopChangeTooltip.minDuration
        tooltipDurationView.slider.maxValue = DesktopChangeTooltip.maxDuration
        // Every second. 1 and 10 seconds are the slider's ends, which already
        // stop and tap there.
        tooltipDurationView.slider.snapMarkerValues = [2, 3, 4, 5, 6, 7, 8, 9]
        tooltipDurationView.slider.target = self
        tooltipDurationView.slider.action = #selector(previewDesktopChangeTooltipDuration(_:))
        tooltipDurationView.slider.commitHandler = { [weak self] val in
            let duration = (val * 10).rounded() / 10
            DesktopChangeTooltip.duration = duration
            self?.refreshDesktopChangeTooltipMenu()
        }
        tooltipDurationItem.view = tooltipDurationView
        self.desktopChangeTooltipDurationSliderView = tooltipDurationView
        desktopChangeTooltipMenu.addItem(tooltipDurationItem)

        desktopChangeTooltipMenu.addItem(wideMenuSeparator(
            width: tooltipSubmenuWidth,
            leadingInset: 18,
            trailingInset: 14
        ))

        let appIconsTitle = "Show App Icons"
        let appIconsItem = NSMenuItem(title: appIconsTitle, action: nil, keyEquivalent: "")
        let appIconsRow = DockSettingToggleRowView(
            title: appIconsTitle,
            isOn: DesktopChangeTooltip.showsAppIcons,
            width: tooltipSubmenuWidth,
            leadingInset: 18,
            trailingInset: 12
        ) { [weak self] enabled in
            DesktopChangeTooltip.showsAppIcons = enabled
            self?.desktopChangeTooltip.resetPanel()
            self?.refreshDesktopChangeTooltipMenu()
        }
        appIconsRow.autoresizingMask = [.width]
        appIconsItem.view = appIconsRow
        self.desktopChangeTooltipAppIconsRowView = appIconsRow
        desktopChangeTooltipMenu.addItem(appIconsItem)
    }

    private func populateMissionControlMenuIfNeeded(_ missionControlMenu: NSMenu) {
        guard missionControlMenu.items.isEmpty else { return }
        let expandTitle = "Auto-Expand Desktop Strip"
        let instantCloseTitle = "Show Desktop Close Buttons Instantly"
        let closeWindowsTitle = "Close Windows in Mission Control"
        let keyboardTitle = "Keyboard Shortcuts in Mission Control"
        let expandItem = NSMenuItem(title: expandTitle, action: nil, keyEquivalent: "")
        let missionControlRowWidth = ceil([expandTitle, instantCloseTitle, closeWindowsTitle, keyboardTitle].map {
            ($0 as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 13)]).width
        }.max() ?? 0) + 90 // Widen menu row so the help buttons and separator align cleanly with comfortable padding.
        expandItem.view = DockSettingPersistenceRowView(
            title: expandTitle,
            isOn: UserDefaults.standard.bool(forKey: MissionControlAutoExpand.preferenceKey),
            width: missionControlRowWidth, leadingInset: 18, titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13), indicatorSize: 16, multiline: false,
            helpHeading: "Auto-Expand Desktop Strip",
            helpTextProvider: {
                "Automatically expands the desktop thumbnail strip immediately upon entering Mission Control.\n\n• No need to move your pointer to the top edge to see spaces.\n• Smoothly centers your mouse pointer on the active display so you can click any desktop instantly.\n• Respects trackpad gesture direction and cancels cleanly when dismissed."
            }
        ) { enabled in
            UserDefaults.standard.set(enabled, forKey: MissionControlAutoExpand.preferenceKey)
        }
        missionControlMenu.addItem(expandItem)
        let instantCloseItem = NSMenuItem()
        instantCloseItem.view = DockSettingPersistenceRowView(
            title: instantCloseTitle,
            isOn: UserDefaults.standard.bool(forKey: MissionControlDesktopCloseButtons.preferenceKey),
            width: missionControlRowWidth, leadingInset: 18, titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13), indicatorSize: 16, multiline: false,
            helpHeading: "Show Desktop Close Buttons Instantly",
            helpTextProvider: {
                "Shows the close buttons on the desktops in Mission Control as soon as your pointer reaches the desktop strip, instead of after a pause.\n\n• Works by holding Option for you while your pointer is over the strip, as macOS shows every desktop's close button while Option is held.\n• Lets go when your pointer leaves the strip or Mission Control closes."
            }
        ) { enabled in
            UserDefaults.standard.set(enabled, forKey: MissionControlDesktopCloseButtons.preferenceKey)
        }
        missionControlMenu.addItem(instantCloseItem)
        let closeWindowsItem = NSMenuItem()
        closeWindowsItem.view = DockSettingPersistenceRowView(
            title: closeWindowsTitle,
            isOn: UserDefaults.standard.bool(forKey: MissionControlWindowClose.preferenceKey),
            width: missionControlRowWidth, leadingInset: 18, titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13), indicatorSize: 16, multiline: false,
            helpHeading: "Close Windows in Mission Control",
            helpTextProvider: {
                "Displays a native red close button on the hovered window while in Mission Control.\n\n• Hover over any window to reveal the close button in its upper-left corner.\n• Closes only that specific window, leaving the rest of the application open.\n• Stays hidden while dragging windows between desktops or spaces."
            }
        ) { [weak self] enabled in
            UserDefaults.standard.set(enabled, forKey: MissionControlWindowClose.preferenceKey)
            self?.dockWatcher?.refreshMissionControlClosePreference()
        }
        missionControlMenu.addItem(closeWindowsItem)
        missionControlMenu.addItem(wideMenuSeparator(width: missionControlRowWidth, leadingInset: 18, trailingInset: 14))
        let keyboardItem = NSMenuItem()
        keyboardItem.identifier = NSUserInterfaceItemIdentifier("missionControlKeyboardCommands")
        let keyboardRowView = DockSettingPersistenceRowView(
            title: keyboardTitle,
            isOn: UserDefaults.standard.bool(forKey: MissionControlWindowClose.keyboardPreferenceKey),
            width: missionControlRowWidth, leadingInset: 18, titleLeadingAdjustment: 1,
            font: .menuFont(ofSize: 13), indicatorSize: 16,
            helpHeading: "Keyboard Shortcuts in Mission Control",
            helpTextProvider: { [weak self] in
                self?.dockWatcher?.missionControlKeyboardCommandsToolTip
                    ?? MissionControlWindowClose.shortcutHelp(appName: nil, shortcuts: [])
            }
        ) { [weak self] enabled in
            UserDefaults.standard.set(enabled, forKey: MissionControlWindowClose.keyboardPreferenceKey)
            self?.dockWatcher?.refreshMissionControlClosePreference()
        }
        keyboardItem.view = keyboardRowView
        missionControlMenu.addItem(keyboardItem)
    }

    private func populateExtrasMenuIfNeeded(_ extrasMenu: NSMenu) {
        guard extrasMenu.items.isEmpty else { return }
        let settingsRowWidth: CGFloat = 300
        let mutedSoundTitle = "Show Sound Icon When Muted"
        let mutedSoundItem = NSMenuItem(title: mutedSoundTitle, action: nil, keyEquivalent: "")
        let mutedSoundRow = DockSettingPersistenceRowView(
            title: mutedSoundTitle,
            isOn: UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: mutedSoundTitle,
            helpTextProvider: {
                "Uses the native macOS Sound menu bar icon. Set Sound to Show When Active in System Settings first.\n\nWhile muted or at zero volume, DockAway switches Sound to Always Show. When audible again, it restores Show When Active. macOS may still show the icon during audio activity.\n\nDisabling this option or quitting restores Show When Active. Changing the Sound visibility setting manually disables this option."
            }
        ) { [weak self] enabled in
            self?.setMutedSoundIconEnabled(enabled)
        }
        mutedSoundRow.autoresizingMask = [.width]
        mutedSoundItem.view = mutedSoundRow
        mutedVolumeMenuBarRow = mutedSoundRow

        let lockSoundTitle = "Lock Sound"
        let lockSoundItem = NSMenuItem(title: lockSoundTitle, action: nil, keyEquivalent: "")
        let lockSoundRow = DockSettingPersistenceRowView(
            title: lockSoundTitle,
            isOn: UserDefaults.standard.bool(forKey: LockscreenSoundPlayer.Event.lock.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: lockSoundTitle,
            helpTextProvider: {
                "Plays a sound whenever you lock your Mac.\n\n• Press ▶︎ to hear it.\n• Uses your current sound output and volume.\n• Works while DockAway is running."
            },
            previewAccessibilityLabel: "Play Lock Sound",
            previewHandler: { [weak self] in
                self?.lockscreenSoundPlayer.play(.lock)
            }
        ) { [weak self] enabled in
            self?.setLockscreenSoundEnabled(.lock, enabled)
        }
        lockSoundRow.autoresizingMask = [.width]
        lockSoundItem.view = lockSoundRow
        self.lockSoundRowView = lockSoundRow
        extrasMenu.addItem(lockSoundItem)

        let unlockSoundTitle = "Unlock Sound"
        let unlockSoundItem = NSMenuItem(title: unlockSoundTitle, action: nil, keyEquivalent: "")
        let unlockSoundRow = DockSettingPersistenceRowView(
            title: unlockSoundTitle,
            isOn: UserDefaults.standard.bool(forKey: LockscreenSoundPlayer.Event.unlock.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: unlockSoundTitle,
            helpTextProvider: {
                "Plays a sound whenever you unlock your Mac.\n\n• Press ▶︎ to hear it.\n• Uses your current sound output and volume.\n• Works while DockAway is running."
            },
            previewAccessibilityLabel: "Play Unlock Sound",
            previewHandler: { [weak self] in
                self?.lockscreenSoundPlayer.play(.unlock)
            }
        ) { [weak self] enabled in
            self?.setLockscreenSoundEnabled(.unlock, enabled)
        }
        unlockSoundRow.autoresizingMask = [.width]
        unlockSoundItem.view = unlockSoundRow
        self.unlockSoundRowView = unlockSoundRow
        extrasMenu.addItem(unlockSoundItem)

        if fullscreenVideoKeyboardLightController.isAvailable {
            let keyboardLightTitle = "Keyboard Light Off for Full-Screen Video"
            let keyboardLightItem = NSMenuItem(title: keyboardLightTitle, action: nil, keyEquivalent: "")
            let keyboardLightRow = DockSettingPersistenceRowView(
                title: keyboardLightTitle,
                isOn: UserDefaults.standard.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey),
                width: settingsRowWidth,
                leadingInset: 18,
                trailingInset: 12,
                titleLeadingAdjustment: 1,
                indicatorSize: 16,
                helpHeading: keyboardLightTitle,
                helpTextProvider: {
                    "Turns your keyboard backlight off while a video plays fullscreen, and keeps it on the rest of the time.\n\n• Turning this on sets Turn Off After Inactivity to Never. Turning it off puts your previous setting back.\n• Comes back on when the video pauses or ends, or when you leave fullscreen or switch apps.\n• Pressing a key during the video lights it briefly.\n• Uses macOS's own dimming, so your keyboard brightness and low-light settings aren't changed.\n• Other fullscreen apps that keep your display awake, such as video calls and presentations, also turn the backlight off."
                }
            ) { [weak self] enabled in
                self?.setKeyboardLightOffForVideo(enabled)
            }
            keyboardLightRow.autoresizingMask = [.width]
            keyboardLightItem.view = keyboardLightRow
            self.fullscreenVideoKeyboardLightRowView = keyboardLightRow
            extrasMenu.addItem(keyboardLightItem)

            // Mirrors System Settings > Keyboard > "Turn keyboard backlight off
            // after inactivity", using the same setting.
            let timeoutTitle = "Turn Off After Inactivity"
            let timeoutItem = NSMenuItem(title: timeoutTitle, action: nil, keyEquivalent: "")
            let timeoutRow = DockAwayMenuRowView(
                title: timeoutTitle,
                icon: NSImage(systemSymbolName: "timer", accessibilityDescription: timeoutTitle),
                hasSubmenu: true,
                alignsChevronWithHelpButtons: true,
                leadingInset: 46,
                hierarchyParentLeadingInset: 18,
                titleLeadingAdjustment: 1,
                width: settingsRowWidth
            )
            timeoutItem.view = timeoutRow
            self.keyboardLightTimeoutRowView = timeoutRow
            let timeoutMenu = NSMenu(title: timeoutTitle)
            timeoutMenu.autoenablesItems = false
            keyboardLightTimeoutChoiceRows = FullscreenVideoKeyboardLightController.inactivityChoices.map { choice in
                let item = NSMenuItem()
                let row = DockSettingPersistenceRowView(
                    title: choice.title,
                    isOn: false,
                    width: 170,
                    leadingInset: 20
                ) { [weak self] _ in
                    self?.setKeyboardLightTimeout(choice.seconds)
                }
                item.view = row
                timeoutMenu.addItem(item)
                return (choice.seconds, row)
            }
            timeoutItem.submenu = timeoutMenu
            extrasMenu.addItem(timeoutItem)
            refreshKeyboardLightTimeoutMenu()
        }

        extrasMenu.addItem(wideMenuSeparator(width: settingsRowWidth, leadingInset: 18, trailingInset: 14))

        let screenshotClipboardTitle = "Save Screenshots to Clipboard"
        let screenshotClipboardItem = NSMenuItem(title: screenshotClipboardTitle, action: nil, keyEquivalent: "")
        let screenshotClipboardRow = DockSettingPersistenceRowView(
            title: screenshotClipboardTitle,
            isOn: screenshotClipboardManager.isEnabled,
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: screenshotClipboardTitle,
            helpTextProvider: {
                "Automatically copies newly captured screenshots to your clipboard.\n\n• Paste (⌘V) your screenshot anywhere once macOS saves it, after its floating thumbnail goes away. Turn on Copy Instantly to paste right away.\n• Screenshots are still saved to your folder as usual.\n• Works with standard macOS screenshot shortcuts.\n• macOS natively captures all displays, but DockAway clips the screenshot from the display your mouse is on."
            }
        ) { [weak self] enabled in
            self?.setScreenshotClipboardEnabled(enabled)
        }
        screenshotClipboardRow.autoresizingMask = [.width]
        screenshotClipboardItem.view = screenshotClipboardRow
        self.screenshotClipboardRowView = screenshotClipboardRow
        extrasMenu.addItem(screenshotClipboardItem)

        // A sub-option of Save Screenshots to Clipboard, indented beneath it.
        let screenshotInstantCopyTitle = "Copy Instantly"
        let screenshotInstantCopyItem = NSMenuItem(title: screenshotInstantCopyTitle, action: nil, keyEquivalent: "")
        let screenshotInstantCopyRow = DockSettingPersistenceRowView(
            title: screenshotInstantCopyTitle,
            isOn: screenshotClipboardManager.copiesInstantly,
            width: settingsRowWidth,
            leadingInset: 46,
            hierarchyParentLeadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: screenshotInstantCopyTitle,
            helpTextProvider: {
                "Hides the macOS floating screenshot thumbnail, so each screenshot is saved and copied the moment you take it.\n\n• macOS doesn't save a screenshot until its thumbnail goes away, so while the thumbnail shows, DockAway can't copy it any sooner.\n• Turning this off, turning off Save Screenshots to Clipboard, or quitting DockAway restores your thumbnail setting.\n• Turning the thumbnail back on in the Screenshot app's Options menu turns this option off."
            }
        ) { [weak self] enabled in
            self?.setScreenshotCopiesInstantly(enabled)
        }
        screenshotInstantCopyRow.autoresizingMask = [.width]
        screenshotInstantCopyItem.view = screenshotInstantCopyRow
        self.screenshotInstantCopyRowView = screenshotInstantCopyRow
        extrasMenu.addItem(screenshotInstantCopyItem)
        screenshotInstantCopyRow.setControlEnabled(screenshotClipboardManager.isEnabled)

        let greenButtonFillTitle = "Fill Window with Green Button"
        let greenButtonFillItem = NSMenuItem(title: greenButtonFillTitle, action: nil, keyEquivalent: "")
        let greenButtonFillRow = DockSettingPersistenceRowView(
            title: greenButtonFillTitle,
            isOn: UserDefaults.standard.bool(forKey: GreenButtonFillController.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: greenButtonFillTitle,
            helpTextProvider: {
                "Makes a normal click on the green macOS traffic-light button fill the window instead of entering full screen.\n\nHold Option while clicking the green button to enter full screen."
            }
        ) { [weak self] enabled in
            self?.setGreenButtonFillEnabled(enabled)
        }
        greenButtonFillRow.autoresizingMask = [.width]
        greenButtonFillItem.view = greenButtonFillRow
        self.greenButtonFillRowView = greenButtonFillRow
        extrasMenu.addItem(greenButtonFillItem)

        let forceClickTitle = "Middle Click with Force Click"
        let forceClickItem = NSMenuItem(title: forceClickTitle, action: nil, keyEquivalent: "")
        let forceClickRow = DockSettingPersistenceRowView(
            title: forceClickTitle,
            isOn: UserDefaults.standard.bool(forKey: ForceClickMiddleClickController.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: forceClickTitle,
            helpTextProvider: {
                "Press harder on the trackpad, past an ordinary click, to middle click: open a link in a new tab, close a tab, and more.\n\n• Takes the place of Look Up on a force click while it's on.\n• Uses the force click pressure from System Settings > Trackpad, with Force Click and haptic feedback turned on.\n• To tell the two apart, a trackpad click reaches the app as you let go or start dragging. Clicks with a mouse go through as usual."
            }
        ) { [weak self] enabled in
            self?.setForceClickMiddleClickEnabled(enabled)
        }
        forceClickRow.autoresizingMask = [.width]
        forceClickItem.view = forceClickRow
        self.forceClickMiddleClickRowView = forceClickRow
        extrasMenu.addItem(forceClickItem)

        let finderDeleteKeyTitle = "Delete Finder Items with Delete Key"
        let finderDeleteKeyItem = NSMenuItem(
            title: finderDeleteKeyTitle,
            action: nil,
            keyEquivalent: ""
        )
        let finderDeleteKeyRow = DockSettingPersistenceRowView(
            title: finderDeleteKeyTitle,
            isOn: UserDefaults.standard.bool(
                forKey: FinderDeleteKeyController.preferenceKey
            ),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: finderDeleteKeyTitle,
            helpTextProvider: {
                "Press Delete in Finder to move the selected files or folders to Trash, without holding Command.\n\n• Uses Finder's native Move to Trash command.\n• Rename fields, search fields, dialogs, and modified shortcuts keep their normal Delete-key behavior.\n• Holding Delete triggers the action only once per key press."
            }
        ) { [weak self] enabled in
            self?.setFinderDeleteKeyEnabled(enabled)
        }
        finderDeleteKeyRow.autoresizingMask = [.width]
        finderDeleteKeyItem.view = finderDeleteKeyRow
        self.finderDeleteKeyRowView = finderDeleteKeyRow
        extrasMenu.addItem(finderDeleteKeyItem)

        let quickLookOrientationTitle = "Correct Quick Look Copy Orientation"
        let quickLookOrientationItem = NSMenuItem(
            title: quickLookOrientationTitle,
            action: nil,
            keyEquivalent: ""
        )
        let quickLookOrientationRow = DockSettingPersistenceRowView(
            title: quickLookOrientationTitle,
            isOn: UserDefaults.standard.bool(
                forKey: QuickLookCopyOrientationManager.preferenceKey
            ),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: quickLookOrientationTitle,
            helpTextProvider: {
                "Keeps images copied from Finder's Quick Look in their displayed orientation.\n\n• Applies the image's built-in orientation before placing it on the clipboard.\n• Prevents pasted images from turning sideways.\n• Regular Finder file copies and images copied from other apps are unchanged."
            }
        ) { [weak self] enabled in
            self?.setQuickLookCopyOrientationEnabled(enabled)
        }
        quickLookOrientationRow.autoresizingMask = [.width]
        quickLookOrientationItem.view = quickLookOrientationRow
        self.quickLookCopyOrientationRowView = quickLookOrientationRow
        extrasMenu.addItem(quickLookOrientationItem)

        let menuBarBlackoutTitle = "Black Out Menu Bar for Filled Screens"
        let menuBarBlackoutItem = NSMenuItem(title: menuBarBlackoutTitle, action: nil, keyEquivalent: "")
        let menuBarBlackoutRow = DockSettingPersistenceRowView(
            title: menuBarBlackoutTitle,
            isOn: UserDefaults.standard.bool(forKey: MenuBarBlackoutController.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: menuBarBlackoutTitle,
            helpTextProvider: {
                let fdaNote = WallpaperAccessExplanation.macOSSupportsGranularFullDiskAccess
                    ? "• Some wallpaper apps keep their wallpapers in their own private folder, which requires Full Disk Access (which you can allow for just that folder). The first time that keeps the menu bar from turning black, DockAway explains why."
                    : "• Some wallpaper apps keep their wallpapers in their own private folder, which DockAway can only read with Full Disk Access. The first time that keeps the menu bar from turning black, DockAway explains why."
                return "Turns the menu bar black while one or more windows fill the screen (including side-by-side tiled windows), so it blends into them instead of showing your wallpaper.\n\n• Works on each display with its own menu bar.\n• To keep the menu bar text white on lighter wallpapers, DockAway uses a copy of your wallpaper with a black band at the top while the window fills the screen, then puts your wallpaper back.\n• Dynamic and aerial wallpapers can't be copied, so their menu bar text keeps the color macOS picks.\n• If your wallpaper is in a place macOS asks about, such as your Downloads folder, DockAway explains why it needs to read it before macOS asks.\n\(fdaNote)\n• Until DockAway can read your wallpaper, \"Allow Wallpaper Access\" appears below this option.\n• Full screen apps are unaffected, since macOS hides the menu bar there."
            }
        ) { [weak self] enabled in
            self?.setMenuBarBlackoutEnabled(enabled)
        }
        menuBarBlackoutRow.autoresizingMask = [.width]
        menuBarBlackoutItem.view = menuBarBlackoutRow
        self.menuBarBlackoutRowView = menuBarBlackoutRow
        extrasMenu.addItem(menuBarBlackoutItem)

        // Beneath Black Menu Bar, only while macOS keeps DockAway from
        // reading the wallpaper, as with a wallpaper app's private folder.
        let wallpaperAccessTitle = WallpaperAccessExplanation.menuTitle + "…"
        let wallpaperAccessItem = NSMenuItem(title: wallpaperAccessTitle, action: nil, keyEquivalent: "")
        wallpaperAccessItem.view = DockAwayMenuRowView(
            title: wallpaperAccessTitle,
            icon: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: wallpaperAccessTitle),
            leadingInset: 46,
            hierarchyParentLeadingInset: 18,
            titleLeadingAdjustment: 1,
            width: settingsRowWidth,
            helpHeading: WallpaperAccessExplanation.menuTitle,
            helpTextProvider: { [weak self] in
                WallpaperAccessExplanation.menuHelp(for: self?.menuBarBlackoutController.blockedWallpaper)
            }
        ) { [weak self] in
            self?.explainWallpaperAccess()
        }
        self.menuBarBlackoutAccessItem = wallpaperAccessItem
        extrasMenu.addItem(wallpaperAccessItem)
        refreshMenuBarBlackoutAccessRow()

        let rainbowAppleMenuBarTitle = "Classic Rainbow Apple Logo"
        let rainbowAppleMenuBarItem = NSMenuItem(title: rainbowAppleMenuBarTitle, action: nil, keyEquivalent: "")
        let rainbowAppleMenuBarRow = DockSettingPersistenceRowView(
            title: rainbowAppleMenuBarTitle,
            isOn: UserDefaults.standard.bool(forKey: RainbowAppleMenuBarController.preferenceKey),
            width: settingsRowWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: rainbowAppleMenuBarTitle,
            helpTextProvider: {
                "Replaces the monochrome Apple logo in the menu bar with the classic six-color rainbow Apple logo.\n\n• Works on every display with a visible menu bar.\n• Automatically hides in full screen and whenever the menu bar is hidden.\n• Clicks pass right through to the Apple menu as usual."
            }
        ) { [weak self] enabled in
            self?.setRainbowAppleMenuBarEnabled(enabled)
        }
        rainbowAppleMenuBarRow.autoresizingMask = [.width]
        rainbowAppleMenuBarItem.view = rainbowAppleMenuBarRow
        self.rainbowAppleMenuBarRowView = rainbowAppleMenuBarRow
        extrasMenu.addItem(rainbowAppleMenuBarItem)

        if menuBarHoverMenusController.isAvailable {
            let menuBarHoverMenusTitle = "Hide App Menus Until Hover"
            let menuBarHoverMenusItem = NSMenuItem(title: menuBarHoverMenusTitle, action: nil, keyEquivalent: "")
            let menuBarHoverMenusRow = DockSettingPersistenceRowView(
                title: menuBarHoverMenusTitle,
                isOn: menuBarHoverMenusController.isEnabled,
                width: settingsRowWidth,
                leadingInset: 18,
                trailingInset: 12,
                titleLeadingAdjustment: 1,
                indicatorSize: 16,
                helpHeading: menuBarHoverMenusTitle,
                helpTextProvider: {
                    "Hides the left-side application menus (File, Edit, View, and so on) until you move your pointer over the menu bar, like on iPadOS.\n\n• Mirrors macOS's built-in menu bar hover setting and updates right away.\n• Stays in effect even if you pause or quit DockAway."
                }
            ) { [weak self] enabled in
                self?.setMenuBarHoverMenusEnabled(enabled)
            }
            menuBarHoverMenusRow.autoresizingMask = [.width]
            menuBarHoverMenusItem.view = menuBarHoverMenusRow
            self.menuBarHoverMenusRowView = menuBarHoverMenusRow
            extrasMenu.addItem(menuBarHoverMenusItem)
        }

        extrasMenu.addItem(mutedSoundItem)

        // Wide enough for the longest title, so every row's help button
        // lines up at the same edge instead of a long title pushing its own
        // out of line. Title, checkbox, gap, and help take 78 pt between them.
        let extrasTitleWidth = extrasMenu.items.map {
            ceil(($0.title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 13)]).width)
        }.max() ?? 0
        let extrasRowWidth = max(settingsRowWidth, extrasTitleWidth + 78)
        for item in extrasMenu.items {
            guard let view = item.view, view.frame.width < extrasRowWidth else { continue }
            view.setFrameSize(NSSize(width: extrasRowWidth, height: view.frame.height))
        }
        screenshotClipboardManager.updateThumbnailSuppression()
        screenshotClipboardManager.validateWatchedDirectory()
        refreshMenuBarBlackoutAccessRow()
        refreshKeyboardLightTimeoutMenu()
    }

    private func populateAdvancedMenuIfNeeded(_ advancedMenu: NSMenu) {
        guard advancedMenu.items.isEmpty else { return }
        let settingsRowWidth: CGFloat = 300
        let webAppsTitle = "Open Web Apps & Finder on Active Desktop"
        let webAppsItem = NSMenuItem(title: webAppsTitle, action: nil, keyEquivalent: "")
        let advancedRowWidth = ceil(
            (webAppsTitle as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 13)]).width
        ) + 90
        let advancedMenuWidth = max(settingsRowWidth, advancedRowWidth)
        let webAppsRow = DockSettingPersistenceRowView(
            title: webAppsTitle,
            isOn: ChromiumWebAppPlacementController.isEnabled,
            width: advancedMenuWidth,
            leadingInset: 18,
            trailingInset: 12,
            titleLeadingAdjustment: 1,
            indicatorSize: 16,
            helpHeading: webAppsTitle,
            helpTextProvider: {
                if !DockAwayBridgedSpaceOperationsAvailable() {
                    return "Opens closed Chromium browsers (Google Chrome, Brave, Edge, etc.) on your current desktop and centers Chromium web apps (Google Maps, Messages, etc.) and Finder/Trash windows on your active display.\n\n• Launches closed Chromium browsers without pulling you back to their previous desktop.\n• Automatically places newly opened windows on your active display.\n• Note: On macOS 27.3+, Apple restricts moving existing windows across Spaces, so cross-desktop relocation is unavailable."
                }
                return "Opens closed Chromium browsers (Google Chrome, Brave, Edge, etc.), Chromium web apps (Google Maps, Messages, etc.), and Finder/Trash windows on your current desktop and display instead of pulling you to a previous Space or another monitor.\n\n• Launches closed Chromium browsers without pulling you back to their previous desktop.\n• Prevents web apps and Finder from pulling you away to a different Space or monitor.\n• Centers newly opened windows cleanly on your active display."
            }
        ) { [weak self] enabled in
            ChromiumWebAppPlacementController.isEnabled = enabled
            self?.chromiumWebAppPlacementRowView?.setOn(enabled)
            self?.refreshChromiumWebAppPlacementController()
        }
        webAppsRow.autoresizingMask = [.width]
        webAppsItem.view = webAppsRow
        self.chromiumWebAppPlacementRowView = webAppsRow
        advancedMenu.addItem(webAppsItem)
    }

    private func pruneLazySubmenus() {
        blacklistMenu?.removeAllItems()
        focusOnHoverBlacklistMenu?.removeAllItems()
        desktopChangeTooltipMenu?.removeAllItems()
        desktopIndicatorAppearanceMenu?.removeAllItems()
        keyboardNavigationMenu?.removeAllItems()
        displayOrderMenu?.removeAllItems()
        missionControlMenu?.removeAllItems()
        focusOnHoverMenu?.removeAllItems()
        extrasMenu?.removeAllItems()
        advancedMenu?.removeAllItems()
        updateFrequencyMenu?.removeAllItems()
        dockSettingsMenu?.removeAllItems()
        dockAwaySettingsMenu?.removeAllItems()
        dockSettingsPersistenceItems.removeAll()
        keyboardNavigationRowViews.removeAll()
        keyboardNavigationHandToggleRows.removeAll()
        rightOptionArrowSwitchRowView = nil
        rightOptionSlashDeleteRowView = nil
        displayOrderRows.removeAll()
        keyboardLightTimeoutChoiceRows.removeAll()
        desktopIndicatorPreviewContext = nil
    }

    // MARK: - Desktop Manager Setting

    private func setDesktopManagerEnabled(_ enabled: Bool) {
        isDesktopManagerEnabled = enabled
        desktopManagerRowView?.setOn(enabled)
        permissionSetupDesktopManagerRowView?.setOn(enabled)

        let shouldAnimate = statusMenuIsOpen
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if enabled {
            desktopTilesView?.prepareForExpand()
            refreshDesktopTiles()
            desktopTilesMenuItem?.isHidden = false
            statusItem.menu?.update()
            desktopTilesView?.animateVisibility(expand: true, animated: shouldAnimate, onFrame: { [weak self] in
                self?.statusItem.menu?.update()
            }, completion: { [weak self] in
                self?.statusItem.menu?.update()
                if self?.statusMenuIsOpen == true {
                    self?.beginDesktopIconRefresh()
                }
            })
        } else {
            stopDesktopIconRefresh()
            desktopTilesView?.cancelActiveDrag(animated: false)

            desktopTilesView?.animateVisibility(expand: false, animated: shouldAnimate, onFrame: { [weak self] in
                self?.statusItem.menu?.update()
            }, completion: { [weak self] in
                self?.desktopTilesMenuItem?.isHidden = true
                self?.statusItem.menu?.update()
            })
        }
        if !shouldAnimate {
            statusItem.menu?.update()
        }
    }

    private func setupOpenShortcutHotKey() {
        let hotKey = DockAwayHotKey { [weak self] in
            self?.toggleStatusMenuFromShortcut()
        }
        openShortcutHotKey = hotKey
        if isOpenShortcutEnabled && KeyboardNavigationPreferences.isEnabled {
            hotKey.enable()
        }
    }

    private func toggleStatusMenuFromShortcut() {
        guard !isQuitting else { return }
        if statusMenuIsOpen {
            pendingDesktopMenuRestoreGeneration = nil
            desktopMenuRestoreTimer?.invalidate()
            desktopMenuRestoreTimer = nil
            dockAwayDebugLog("⌨️ Open-menu shortcut: closing open menu")
            statusItem?.menu?.cancelTracking()
        } else {
            openStatusMenuFromShortcut()
        }
    }

    private func openStatusMenuFromShortcut() {
        guard !isQuitting, statusItem?.menu != nil else { return }
        desktopMenuRestoreGeneration &+= 1
        let generation = desktopMenuRestoreGeneration
        pendingDesktopMenuRestoreGeneration = generation
        dockAwayDebugLog("⌨️ Open-menu shortcut: opening menu (switching=\(desktopSwitcher.isSwitching), creation=\(desktopCreationInProgress))")
        statusItem?.button?.performClick(nil)
        // menuWillOpen clears pendingDesktopMenuRestoreGeneration synchronously
        // when AppKit accepts performClick. Right after a Space switch, AppKit
        // can silently ignore the first click while the destination menu bar
        // settles, so retry briefly until the menu opens.
        if pendingDesktopMenuRestoreGeneration == generation {
            dockAwayDebugLog("⌨️ Open-menu shortcut: AppKit ignored immediate performClick; retrying")
            attemptDesktopMenuRestore(generation: generation, attemptsRemaining: 25)
        }
    }

    private func setTeleportCursorEnabled(_ enabled: Bool) {
        isTeleportCursorEnabled = enabled
        teleportCursorRowView?.setOn(enabled)
        cursorTeleportManager?.refreshConfiguration()
    }

    private func setTeleportWindowMoveEnabled(_ enabled: Bool) {
        isTeleportWindowMoveEnabled = enabled
        teleportWindowMoveRowView?.setOn(enabled)
        cursorTeleportManager?.refreshConfiguration()
    }

    private func setKeyboardNavigationEnabled(_ enabled: Bool) {
        KeyboardNavigationPreferences.isEnabled = enabled
        applyKeyboardNavigationEnabledState()
    }

    private func applyKeyboardNavigationEnabledState() {
        let enabled = KeyboardNavigationPreferences.isEnabled
        isOpenShortcutEnabled = enabled
        keyboardNavigationEnabledRowView?.setOn(enabled)
        if enabled {
            openShortcutHotKey?.enable()
        } else {
            openShortcutHotKey?.disable()
        }
        refreshRightOptionArrowSpaceSwitchController()
        refreshKeyboardNavigationMenu()
    }

    private func setKeyboardNavigationHandEnabled(_ hand: NavigationHand, enabled: Bool) {
        let wasEnabled = KeyboardNavigationPreferences.isHandEnabled(hand)
        KeyboardNavigationPreferences.setHandEnabled(hand, enabled: enabled)

        if wasEnabled && !enabled {
            // A held delete/create key must not keep repeating after its hand is disabled.
            cancelContinuousDelete()
            cancelContinuousAdd()
        }

        applyKeyboardNavigationEnabledState()
        openShortcutHotKey?.reloadHotKeys()
        refreshKeyboardNavigationMenu()
    }

    private func refreshKeyboardNavigationMenu() {
        let isEnabled = KeyboardNavigationPreferences.isEnabled
        keyboardNavigationEnabledRowView?.setOn(isEnabled)
        let rightHandEnabled = KeyboardNavigationPreferences.isRightHandEnabled
        let leftHandEnabled = KeyboardNavigationPreferences.isLeftHandEnabled
        keyboardNavigationHandToggleRows[.rightHand]?.setOn(isEnabled && rightHandEnabled)
        keyboardNavigationHandToggleRows[.leftHand]?.setOn(isEnabled && leftHandEnabled)
        let settings = KeyboardNavigationPreferences.current
        for row in keyboardNavigationRowViews {
            let sc1 = settings.shortcut(for: row.hand, action: row.actionType, slot: 1)
            let sc2 = row.hasSecondary ? settings.shortcut(for: row.hand, action: row.actionType, slot: 2) : nil
            row.updateShortcuts(
                keyCode: sc1.keyCode,
                modifiers: sc1.modifiers,
                secondaryKeyCode: sc2?.keyCode,
                secondaryModifiers: sc2?.modifiers
            )
            let handEnabled = row.hand == .rightHand ? rightHandEnabled : leftHandEnabled
            row.setControlEnabled(isEnabled && handEnabled)
        }
        rightOptionArrowSwitchRowView?.setOn(KeyboardNavigationPreferences.isRightOptionArrowSwitchEnabled)
        rightOptionArrowSwitchRowView?.setControlEnabled(isEnabled && rightHandEnabled)
        rightOptionSlashDeleteRowView?.setOn(KeyboardNavigationPreferences.isRightOptionSlashDeleteEnabled)
        rightOptionSlashDeleteRowView?.setControlEnabled(isEnabled && rightHandEnabled)
        resetKeyboardControlsRowView?.setControlEnabled(isEnabled)
    }

    private func resetKeyboardNavigationRowToDefault(
        _ row: DockSettingKeyRebindRowView,
        defaults: KeyboardNavigationSettings,
        isFinalRow: Bool
    ) {
        let primary = defaults.shortcut(for: row.hand, action: row.actionType, slot: 1)
        let secondary = row.hasSecondary
            ? defaults.shortcut(for: row.hand, action: row.actionType, slot: 2)
            : nil

        var settings = KeyboardNavigationPreferences.current
        settings.setShortcut(
            keyCode: primary.keyCode,
            modifiers: primary.modifiers,
            for: row.hand,
            action: row.actionType,
            slot: 1
        )
        if let secondary {
            settings.setShortcut(
                keyCode: secondary.keyCode,
                modifiers: secondary.modifiers,
                for: row.hand,
                action: row.actionType,
                slot: 2
            )
        }
        KeyboardNavigationPreferences.current = settings

        row.updateShortcuts(
            keyCode: primary.keyCode,
            modifiers: primary.modifiers,
            secondaryKeyCode: secondary?.keyCode,
            secondaryModifiers: secondary?.modifiers
        )
        openShortcutHotKey?.reloadHotKeys()

        if isFinalRow {
            // The persisted result is now exactly the defaults, so remove the
            // override just as a conventional full reset would.
            KeyboardNavigationPreferences.resetToDefaults()
        }
    }

    private func refreshDisplayOrderMenu() {
        guard let displayOrderMenu, !displayOrderMenu.items.isEmpty else { return }
        let screenCount = max(NSScreen.screens.count, desktopDisplaySections.count)
        let hasThreeOrMore = screenCount >= 3
        let current = DisplayListOrder.current
        let isActiveFirstOn = (current != .numerical)
        let isLastUsedOn = (current == .lastUsed && hasThreeOrMore)

        displayOrderRows[.numerical]?.setOn(!isActiveFirstOn)
        displayOrderRows[.activeFirst]?.setOn(isActiveFirstOn)
        displayOrderRows[.lastUsed]?.setOn(isLastUsedOn)
        displayOrderRows[.lastUsed]?.setControlEnabled(isActiveFirstOn && hasThreeOrMore, updateMenuItem: false)
    }

    private func refreshDesktopChangeTooltipMenu() {
        let isEnabled = UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey)
        desktopChangeTooltipRowView?.setOn(isEnabled)
        desktopChangeTooltipDurationSliderView?.slider.isEnabled = isEnabled
        desktopChangeTooltipAppIconsRowView?.setOn(DesktopChangeTooltip.showsAppIcons)
        desktopChangeTooltipAppIconsRowView?.setControlEnabled(isEnabled)
        let duration = DesktopChangeTooltip.duration
        let durationText = String(format: "%.1f sec", duration)
        desktopChangeTooltipDurationSliderView?.setValue(duration, displayText: durationText)
    }

    @objc private func previewDesktopChangeTooltipDuration(_ sender: NSSlider) {
        let duration = (sender.doubleValue * 10).rounded() / 10
        let durationText = String(format: "%.1f sec", duration)
        desktopChangeTooltipDurationSliderView?.setValue(duration, displayText: durationText)
    }

    // MARK: - Extras

    // The Extras menu and onboarding change these settings through the same
    // methods, so each stays in sync with the other.

    private func setMutedSoundIconEnabled(_ enabled: Bool) {
        // Turning it on or off here is the person's own choice; it no longer
        // waits to come back on by itself.
        stopWatchingForMutedSoundReturn()
        // Checked and saved now, but while paused it waits for Resume.
        let accepted = enabled && !dockAwayEnabled
            ? mutedVolumeMenuBarController.saveEnabledWithoutStarting()
            : mutedVolumeMenuBarController.setEnabled(enabled)
        mutedVolumeMenuBarRow?.setOn(enabled && accepted)
        extrasDidChange()
        guard enabled, !accepted else { return }
        mutedSoundSetupPrompt.show(
            // Called Menu Bar on macOS 26 and later, and Control Center before.
            openSettings: { [weak self] in self?.openSystemSettingsPane("com.apple.ControlCenter-Settings.extension") },
            onReady: { [weak self] in self?.finishMutedSoundSetup() }
        )
    }

    /// Says why "Show Sound Icon When Muted" turned itself off.
    private func showMutedSoundDisabledPopover(_ reason: MutedVolumeMenuBarController.DisableReason) {
        let detail: String
        switch reason {
        case .changedInSettings(let mode) where mode == MutedVolumeMenuBarController.alwaysShowMode:
            detail = "Sound was set to \"Always Show\". Set it back to \"Show When Active\" to turn this on again."
        case .changedInSettings:
            detail = "Sound was changed in System Settings. Set it back to \"Show When Active\" to turn this on again."
        case .couldNotSwitch:
            detail = "macOS didn't let DockAway change Sound's menu bar setting. Turn this on again to retry."
        }
        showMutedSoundNotice(turnedOn: false) { [weak self] in
            self?.showMenuBarPopover(
                symbolName: "exclamationmark.triangle.fill",
                symbolDescription: "Turned off",
                symbolColor: .systemOrange,
                title: "Show Sound Icon When Muted is off",
                detail: detail,
                contentSize: NSSize(width: 360, height: 76)
            )
        }
    }

    /// Set while "Show Sound Icon When Muted" is off only because Sound was
    /// changed in System Settings: setting Sound back to Show When Active
    /// turns it on again.
    private static let mutedSoundAwaitingReturnKey = "MutedSoundAwaitingShowWhenActive"
    private var mutedSoundReturnTimer: Timer?
    /// Checks in a row that found Sound on Show When Active.
    private var mutedSoundReturnReads = 0

    /// Watches for Sound to be set back to Show When Active, and waits for two
    /// checks in a row to agree so a passing value can't turn it on. Reading
    /// the setting is a quick local lookup, so every second costs nothing.
    private func pauseMutedSoundReturnTimer() {
        mutedSoundReturnTimer?.invalidate()
        mutedSoundReturnTimer = nil
    }

    private func resumeMutedSoundReturnTimerIfNeeded() {
        guard automaticSuspensionReasons.isEmpty,
              UserDefaults.standard.bool(forKey: Self.mutedSoundAwaitingReturnKey),
              !UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey),
              mutedSoundReturnTimer == nil else { return }
        watchForMutedSoundReturn()
    }

    private func watchForMutedSoundReturn() {
        UserDefaults.standard.set(true, forKey: Self.mutedSoundAwaitingReturnKey)
        mutedSoundReturnTimer?.invalidate()
        mutedSoundReturnTimer = nil
        mutedSoundReturnReads = 0
        guard automaticSuspensionReasons.isEmpty else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard MutedVolumeMenuBarController.readMode() == 2 else {
                    self.mutedSoundReturnReads = 0
                    return
                }
                self.mutedSoundReturnReads += 1
                guard self.mutedSoundReturnReads >= 2 else { return }
                self.stopWatchingForMutedSoundReturn()
                self.finishMutedSoundSetup(returned: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        mutedSoundReturnTimer = timer
    }

    private func stopWatchingForMutedSoundReturn() {
        mutedSoundReturnTimer?.invalidate()
        mutedSoundReturnTimer = nil
        UserDefaults.standard.removeObject(forKey: Self.mutedSoundAwaitingReturnKey)
    }

    /// Sound is set to Show When Active now: turns the option on and says so.
    private func finishMutedSoundSetup(returned: Bool = false) {
        let accepted = dockAwayEnabled
            ? mutedVolumeMenuBarController.setEnabled(true)
            : mutedVolumeMenuBarController.saveEnabledWithoutStarting()
        mutedVolumeMenuBarRow?.setOn(accepted)
        extrasDidChange()
        guard accepted else { return }
        let detail = !dockAwayEnabled
            ? "It starts when you resume DockAway."
            : returned
                ? "Sound is \"Show When Active\" again, so the icon shows while you’re muted."
                : "The Sound icon now shows in the menu bar while you’re muted."
        showMutedSoundNotice(turnedOn: true) { [weak self] in
            self?.showMenuBarPopover(
                // The muted Sound icon this option shows, in a green circle.
                symbolName: "speaker.slash.circle.fill",
                symbolDescription: "Turned on",
                symbolColor: .systemGreen,
                title: returned ? "Show Sound Icon When Muted is back on" : "Show Sound Icon When Muted is on",
                detail: detail,
                contentSize: NSSize(width: 360, height: 76)
            )
        }
    }

    /// The latest note about "Show Sound Icon When Muted" turning on or off,
    /// held while System Settings is in front: shown there, a note pinned to
    /// the menu bar as macOS rearranges it for the Sound icon made the Menu
    /// Bar page stop responding.
    private var pendingMutedSoundNotice: (() -> Void)?
    /// Whether the option was on before the first held note.
    private var mutedSoundOnBeforeNotices: Bool?
    private var mutedSoundNoticeObserver: NSObjectProtocol?

    private func showMutedSoundNotice(turnedOn: Bool, _ show: @escaping () -> Void) {
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" else {
            show()
            return
        }
        if pendingMutedSoundNotice == nil { mutedSoundOnBeforeNotices = !turnedOn }
        pendingMutedSoundNotice = show
        guard mutedSoundNoticeObserver == nil else { return }
        mutedSoundNoticeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier != "com.apple.systempreferences" else { return }
            MainActor.assumeIsolated { self?.showHeldMutedSoundNotice() }
        }
    }

    /// Out of System Settings: the latest note, unless the option ended up
    /// as it was, when there's nothing to say.
    private func showHeldMutedSoundNotice() {
        if let observer = mutedSoundNoticeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        mutedSoundNoticeObserver = nil
        let show = pendingMutedSoundNotice
        let wasOn = mutedSoundOnBeforeNotices
        pendingMutedSoundNotice = nil
        mutedSoundOnBeforeNotices = nil
        let isOn = UserDefaults.standard.bool(forKey: MutedVolumeMenuBarController.preferenceKey)
        guard let show, wasOn != isOn else { return }
        show()
    }

    private func setLockscreenSoundEnabled(_ event: LockscreenSoundPlayer.Event, _ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: event.preferenceKey)
        (event == .lock ? lockSoundRowView : unlockSoundRowView)?.setOn(enabled)
        if enabled {
            lockscreenSoundPlayer.play(event)
        }
        extrasDidChange()
    }

    private func setKeyboardLightOffForVideo(_ enabled: Bool) {
        fullscreenVideoKeyboardLightController.setEnabledFromMenu(enabled)
        if !dockAwayEnabled { fullscreenVideoKeyboardLightController.stop() }
        fullscreenVideoKeyboardLightRowView?.setOn(enabled)
        refreshKeyboardLightTimeoutMenu()
        extrasDidChange()
    }

    private func setKeyboardLightTimeout(_ seconds: TimeInterval) {
        fullscreenVideoKeyboardLightController.setInactivityTimeout(seconds)
        refreshKeyboardLightTimeoutMenu()
        extrasDidChange()
    }

    private func setScreenshotClipboardEnabled(_ enabled: Bool) {
        screenshotClipboardManager.isEnabled = enabled
        screenshotClipboardRowView?.setOn(enabled)
        screenshotInstantCopyRowView?.setControlEnabled(enabled)
        extrasDidChange()
    }

    private func setScreenshotCopiesInstantly(_ enabled: Bool) {
        screenshotClipboardManager.copiesInstantly = enabled
        screenshotInstantCopyRowView?.setOn(screenshotClipboardManager.copiesInstantly)
        extrasDidChange()
    }

    private func setGreenButtonFillEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: GreenButtonFillController.preferenceKey)
        greenButtonFillRowView?.setOn(enabled)
        refreshGreenButtonFillController()
        extrasDidChange()
    }

    private func setForceClickMiddleClickEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: ForceClickMiddleClickController.preferenceKey)
        forceClickMiddleClickRowView?.setOn(enabled)
        refreshForceClickMiddleClickController()
        extrasDidChange()
    }

    private func refreshForceClickMiddleClickController() {
        let enabled = UserDefaults.standard.bool(forKey: ForceClickMiddleClickController.preferenceKey)
            && accessibilityAccessGranted
            && inputMonitoringAccessGranted
            && dockAwayEnabled
            && automaticSuspensionReasons.isEmpty
        forceClickMiddleClickController.setEnabled(enabled)
    }

    private func setFinderDeleteKeyEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: FinderDeleteKeyController.preferenceKey)
        finderDeleteKeyRowView?.setOn(enabled)
        refreshFinderDeleteKeyController()
        extrasDidChange()
    }

    private func setMenuBarBlackoutEnabled(_ enabled: Bool, fromOnboarding: Bool = false) {
        if enabled && fromOnboarding {
            WallpaperPermissionConsentState.markAcknowledged()
            menuBarBlackoutController.allowAskingForAcknowledgedConsent()
            DesktopWallpaperThumbnails.shared.resetAccessCache()
        } else if enabled && WallpaperPermissionConsentState.needsConfirmation() {
            menuBarBlackoutRowView?.setOn(false)
            let previous = settingsMenuPreviousApplication ?? NSWorkspace.shared.frontmostApplication
            settingsMenuPreviousApplication = nil
            statusItem.menu?.cancelTracking()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isQuitting else { return }
                self.wallpaperPermissionConsentPrompt.show(for: .menuBarBlackout, returningTo: previous) { [weak self] proceeded in
                    guard let self, !self.isQuitting else { return }
                    guard proceeded else {
                        self.menuBarBlackoutRowView?.setOn(false)
                        return
                    }
                    WallpaperPermissionConsentState.markAcknowledged()
                    self.menuBarBlackoutController.allowAskingForAcknowledgedConsent()
                    DesktopWallpaperThumbnails.shared.resetAccessCache()
                    self.applyMenuBarBlackoutEnabled(true)
                    self.verifyWallpaperAccessAfterProceed(for: .menuBarBlackout)
                }
            }
            return
        }
        applyMenuBarBlackoutEnabled(enabled)
    }

    private func applyMenuBarBlackoutEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: MenuBarBlackoutController.preferenceKey)
        menuBarBlackoutRowView?.setOn(enabled)
        menuBarBlackoutController.setEnabled(enabled && dockAwayEnabled)
        refreshMenuBarBlackoutAccessRow()
        extrasDidChange()
    }

    private func setDesktopBoxWallpaperEnabled(_ enabled: Bool) {
        if enabled && WallpaperPermissionConsentState.needsConfirmation() {
            desktopBoxWallpaperRowView?.setOn(false)
            let previous = settingsMenuPreviousApplication ?? NSWorkspace.shared.frontmostApplication
            settingsMenuPreviousApplication = nil
            statusItem.menu?.cancelTracking()
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isQuitting else { return }
                self.wallpaperPermissionConsentPrompt.show(for: .desktopBoxWallpapers, returningTo: previous) { [weak self] proceeded in
                    guard let self, !self.isQuitting else { return }
                    guard proceeded else {
                        self.desktopBoxWallpaperRowView?.setOn(false)
                        return
                    }
                    WallpaperPermissionConsentState.markAcknowledged()
                    self.menuBarBlackoutController.allowAskingForAcknowledgedConsent()
                    self.applyDesktopBoxWallpaperEnabled(true)
                    self.verifyWallpaperAccessAfterProceed(for: .desktopBoxWallpapers)
                }
            }
            return
        }
        applyDesktopBoxWallpaperEnabled(enabled)
    }

    private func applyDesktopBoxWallpaperEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: DesktopWallpaperThumbnails.preferenceKey)
        desktopBoxWallpaperRowView?.setOn(enabled)
        if enabled {
            DesktopWallpaperThumbnails.shared.resetAccessCache()
        }
        NotificationCenter.default.post(name: DesktopWallpaperThumbnails.didChangeNotification, object: nil)
        if enabled {
            DesktopWallpaperThumbnails.shared.prefetchCurrentDisplays()
        }
    }

    /// Confirms wallpaper readability after clicking Proceed (waiting for any
    /// macOS folder permission dialog on a background queue) and shows a menu
    /// bar popover confirming the feature is ready.
    private func verifyWallpaperAccessAfterProceed(for feature: WallpaperPermissionConsentFeature) {
        let urls = NSScreen.screens.compactMap { NSWorkspace.shared.desktopImageURL(for: $0) }
        DispatchQueue.global(qos: .userInitiated).async {
            let readable = WallpaperPermissionConsentFeature.canReadWallpaperFiles(urls)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, !self.isQuitting, !self.statusMenuIsOpen else { return }
                    let stillEnabled: Bool
                    switch feature {
                    case .menuBarBlackout:
                        stillEnabled = UserDefaults.standard.bool(forKey: MenuBarBlackoutController.preferenceKey)
                    case .desktopBoxWallpapers:
                        stillEnabled = DesktopWallpaperThumbnails.isEnabled
                    }
                    guard stillEnabled else { return }
                    if readable {
                        if feature == .desktopBoxWallpapers {
                            DesktopWallpaperThumbnails.shared.resetAccessCache()
                            NotificationCenter.default.post(name: DesktopWallpaperThumbnails.didChangeNotification, object: nil)
                            DesktopWallpaperThumbnails.shared.prefetchCurrentDisplays()
                        }
                        _ = self.showMenuBarPopover(
                            symbolName: "checkmark.circle.fill",
                            symbolDescription: "Ready",
                            symbolColor: .systemGreen,
                            title: feature.confirmedPopoverTitle,
                            detail: feature.confirmedPopoverDetail(dockAwayEnabled: self.dockAwayEnabled),
                            contentSize: NSSize(width: 360, height: 76)
                        )
                    } else if feature == .desktopBoxWallpapers {
                        _ = self.showMenuBarPopover(
                            symbolName: "exclamationmark.triangle.fill",
                            symbolDescription: "Permission denied",
                            symbolColor: .systemOrange,
                            title: "Wallpaper access wasn’t allowed",
                            detail: "Allow folder access in Privacy & Security > Files & Folders to show your wallpaper.",
                            contentSize: NSSize(width: 360, height: 76)
                        )
                    }
                }
            }
        }
    }

    private func setRainbowAppleMenuBarEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: RainbowAppleMenuBarController.preferenceKey)
        rainbowAppleMenuBarRowView?.setOn(enabled)
        rainbowAppleMenuBarController.setEnabled(enabled && dockAwayEnabled)
        extrasDidChange()
    }

    private func setMenuBarHoverMenusEnabled(_ enabled: Bool) {
        _ = menuBarHoverMenusController.setEnabled(enabled)
        menuBarHoverMenusRowView?.setOn(menuBarHoverMenusController.isEnabled)
        extrasDidChange()
    }

    private func refreshMenuBarBlackoutAccessRow() {
        menuBarBlackoutAccessItem?.isHidden = menuBarBlackoutController.blockedWallpaper == nil
    }

    private func explainWallpaperAccess() {
        guard let blocked = menuBarBlackoutController.blockedWallpaper else { return }
        // Not Now goes back to the app the menu was opened over, rather than
        // the menu closing reactivating it from under the explanation.
        let previous = settingsMenuPreviousApplication ?? NSWorkspace.shared.frontmostApplication
        settingsMenuPreviousApplication = nil
        markWallpaperAccessExplained(blocked)
        // Once the menu has closed, outside its event handling.
        DispatchQueue.main.async { [weak self] in
            self?.presentWallpaperAccess(blocked, returningTo: previous)
        }
    }

    /// The first time the wallpaper keeps the menu bar from turning black,
    /// or is in a folder macOS hasn't asked about yet, DockAway explains why by
    /// itself, once for each case. After that it's in the menu, under Black
    /// Menu Bar. With the menu open, it waits for the menu to close.
    private func offerWallpaperAccess(_ blocked: MenuBarBlackoutBlockedWallpaper) {
        let explained = UserDefaults.standard.stringArray(forKey: Self.wallpaperAccessExplainedKey) ?? []
        guard !explained.contains(Self.wallpaperAccessExplanationKey(for: blocked)) else { return }
        // Offered again once the menu or the explanation showing closes. Only
        // the same case replaces the one showing, which just brings it forward.
        guard !statusMenuIsOpen,
              !wallpaperAccessPrompt.isShowing || wallpaperAccessPrompt.showing == blocked else { return }
        markWallpaperAccessExplained(blocked)
        presentWallpaperAccess(blocked, returningTo: wallpaperAccessReturnApplication
                                   ?? NSWorkspace.shared.frontmostApplication)
    }

    private static let wallpaperAccessExplainedKey = "menuBarBlackoutWallpaperAccessExplained"

    private static func wallpaperAccessExplanationKey(for blocked: MenuBarBlackoutBlockedWallpaper) -> String {
        if let location = blocked.askingLocation, !blocked.isInAppFolder {
            return (blocked.awaitingPermission ? "ask:" : "turnedDown:") + location.rawValue
        }
        return blocked.appFolder ?? "elsewhere"
    }

    private func markWallpaperAccessExplained(_ blocked: MenuBarBlackoutBlockedWallpaper) {
        var explained = UserDefaults.standard.stringArray(forKey: Self.wallpaperAccessExplainedKey) ?? []
        let key = Self.wallpaperAccessExplanationKey(for: blocked)
        guard !explained.contains(key) else { return }
        explained.append(key)
        UserDefaults.standard.set(explained, forKey: Self.wallpaperAccessExplainedKey)
    }

    private func presentWallpaperAccess(_ blocked: MenuBarBlackoutBlockedWallpaper,
                                        returningTo previous: NSRunningApplication?) {
        dockAwayDebugLog("Menu bar blackout: explaining wallpaper access (\(Self.wallpaperAccessExplanationKey(for: blocked)))")
        wallpaperAccessPrompt.show(for: blocked, returningTo: previous) { [weak self] in
            guard let self else { return }
            if blocked.awaitingPermission, let location = blocked.askingLocation {
                self.menuBarBlackoutController.allowAsking(for: location)
                self.refreshMenuBarBlackoutAccessRow()
            } else if blocked.askingLocation != nil, !blocked.isInAppFolder {
                self.openSystemSettingsPane("com.apple.preference.security?Privacy_FilesAndFolders")
            } else {
                self.openSystemSettingsPane("com.apple.preference.security?Privacy_AllFiles")
            }
        }
    }

    private func setQuickLookCopyOrientationEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: QuickLookCopyOrientationManager.preferenceKey)
        quickLookCopyOrientationRowView?.setOn(enabled)
        refreshQuickLookCopyOrientationManager()
        extrasDidChange()
    }

    private func extrasDidChange() {
        permissionSetupExtrasView?.refresh()
    }

    /// The Extras settings as onboarding shows them, in the menu's order.
    private func makeOnboardingExtrasOptions() -> [OnboardingExtrasOption] {
        let defaults = UserDefaults.standard
        var options: [OnboardingExtrasOption] = [
            OnboardingExtrasOption(
                title: "Lock Sound",
                detail: "Plays a sound when you lock your Mac",
                control: .toggle(isOn: { defaults.bool(forKey: LockscreenSoundPlayer.Event.lock.preferenceKey) },
                                 setOn: { [weak self] in self?.setLockscreenSoundEnabled(.lock, $0) }),
                preview: { [weak self] in self?.lockscreenSoundPlayer.play(.lock) }
            ),
            OnboardingExtrasOption(
                title: "Unlock Sound",
                detail: "Plays a sound when you unlock your Mac",
                control: .toggle(isOn: { defaults.bool(forKey: LockscreenSoundPlayer.Event.unlock.preferenceKey) },
                                 setOn: { [weak self] in self?.setLockscreenSoundEnabled(.unlock, $0) }),
                preview: { [weak self] in self?.lockscreenSoundPlayer.play(.unlock) }
            )
        ]
        if fullscreenVideoKeyboardLightController.isAvailable {
            options += [
                OnboardingExtrasOption(
                    title: "Keyboard Light Off for Full-Screen Video",
                    detail: "Turns the keyboard light off only while a video plays fullscreen",
                    control: .toggle(isOn: { defaults.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey) },
                                     setOn: { [weak self] in self?.setKeyboardLightOffForVideo($0) })
                ),
                OnboardingExtrasOption(
                    title: "Turn Off After Inactivity",
                    detail: "Matches System Settings > Keyboard",
                    isNested: true,
                    control: .choice(
                        choices: FullscreenVideoKeyboardLightController.inactivityChoices.map { ($0.seconds, $0.title) },
                        current: { [weak self] in self?.fullscreenVideoKeyboardLightController.inactivityTimeout },
                        select: { [weak self] in self?.setKeyboardLightTimeout($0) }
                    )
                )
            ]
        }
        options += [
            OnboardingExtrasOption(
                title: "Save Screenshots to Clipboard",
                detail: "Copies each new screenshot so you can paste it anywhere",
                control: .toggle(isOn: { [weak self] in self?.screenshotClipboardManager.isEnabled ?? false },
                                 setOn: { [weak self] in self?.setScreenshotClipboardEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Copy Instantly",
                detail: "Skips the floating thumbnail so you can paste right away",
                isNested: true,
                isEnabled: { [weak self] in self?.screenshotClipboardManager.isEnabled ?? false },
                control: .toggle(isOn: { [weak self] in self?.screenshotClipboardManager.copiesInstantly ?? false },
                                 setOn: { [weak self] in self?.setScreenshotCopiesInstantly($0) })
            ),
            OnboardingExtrasOption(
                title: "Fill Window with Green Button",
                detail: "Fills the window; hold Option to enter full screen",
                control: .toggle(isOn: { defaults.bool(forKey: GreenButtonFillController.preferenceKey) },
                                 setOn: { [weak self] in self?.setGreenButtonFillEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Middle Click with Force Click",
                detail: "Press harder on the trackpad to middle click",
                control: .toggle(isOn: { defaults.bool(forKey: ForceClickMiddleClickController.preferenceKey) },
                                 setOn: { [weak self] in self?.setForceClickMiddleClickEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Delete Finder Items with Delete Key",
                detail: "Moves selected Finder items to the Trash",
                control: .toggle(isOn: { defaults.bool(forKey: FinderDeleteKeyController.preferenceKey) },
                                 setOn: { [weak self] in self?.setFinderDeleteKeyEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Correct Quick Look Copy Orientation",
                detail: "Keeps images copied from Quick Look upright when pasted",
                control: .toggle(isOn: { defaults.bool(forKey: QuickLookCopyOrientationManager.preferenceKey) },
                                 setOn: { [weak self] in self?.setQuickLookCopyOrientationEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Black Out Menu Bar for Filled Screens",
                detail: "Blacks out the menu bar while windows fill the screen",
                control: .toggle(isOn: { defaults.bool(forKey: MenuBarBlackoutController.preferenceKey) },
                                 setOn: { [weak self] in self?.setMenuBarBlackoutEnabled($0, fromOnboarding: true) }),
                enabledNote: OnboardingExtrasOption.DisclosureNote(
                    heading: "Wallpaper folder permission:",
                    message: "When enabled, macOS may ask for permission to access the folder where your wallpaper is saved (such as Downloads or Desktop) so DockAway can read it and keep menu bar text white. DockAway only reads your wallpaper file."
                )
            ),
            OnboardingExtrasOption(
                title: "Classic Rainbow Apple Logo",
                detail: "Turns the menu bar Apple logo into the classic six-color rainbow Apple logo",
                control: .toggle(isOn: { defaults.bool(forKey: RainbowAppleMenuBarController.preferenceKey) },
                                 setOn: { [weak self] in self?.setRainbowAppleMenuBarEnabled($0) })
            ),
            OnboardingExtrasOption(
                title: "Show Sound Icon When Muted",
                detail: "Shows the Sound icon in the menu bar while muted",
                control: .toggle(isOn: { defaults.bool(forKey: MutedVolumeMenuBarController.preferenceKey) },
                                 setOn: { [weak self] in self?.setMutedSoundIconEnabled($0) })
            )
        ]
        if menuBarHoverMenusController.isAvailable, let insertIndex = options.lastIndex(where: { $0.title == "Classic Rainbow Apple Logo" }) {
            options.insert(
                OnboardingExtrasOption(
                    title: "Hide App Menus Until Hover",
                    detail: "Hides app menus (File, Edit, View) until you hover the menu bar",
                    control: .toggle(isOn: { [weak self] in self?.menuBarHoverMenusController.isEnabled ?? false },
                                     setOn: { [weak self] in self?.setMenuBarHoverMenusEnabled($0) })
                ),
                at: insertIndex + 1
            )
        }
        return options
    }

    private func refreshKeyboardLightTimeoutMenu() {
        guard let timeout = fullscreenVideoKeyboardLightController.inactivityTimeout else { return }
        keyboardLightTimeoutRowView?.detail = FullscreenVideoKeyboardLightController.inactivityLabel(for: timeout)
        for choice in keyboardLightTimeoutChoiceRows {
            choice.row.setOn(choice.seconds == timeout)
        }
    }

    private func refreshDockAwaySettingsMenu() {
        desktopManagerRowView?.setOn(isDesktopManagerEnabled)
        refreshDesktopChangeTooltipMenu()
        keepMenuOpenOnDesktopSwitchRowView?.setOn(keepMenuOpenOnDesktopSwitch)
        keepMenuOpenOnNewDesktopRowView?.setOn(keepMenuOpenOnNewDesktop)
        teleportCursorRowView?.setOn(isTeleportCursorEnabled)
        teleportWindowMoveRowView?.setOn(isTeleportWindowMoveEnabled)
        lockSoundRowView?.setOn(UserDefaults.standard.bool(forKey: LockscreenSoundPlayer.Event.lock.preferenceKey))
        unlockSoundRowView?.setOn(UserDefaults.standard.bool(forKey: LockscreenSoundPlayer.Event.unlock.preferenceKey))
        fullscreenVideoKeyboardLightRowView?.setOn(
            UserDefaults.standard.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey)
        )
        // Catches changes made in System Settings.
        refreshKeyboardLightTimeoutMenu()
        screenshotClipboardRowView?.setOn(screenshotClipboardManager.isEnabled)
        // Catches the thumbnail having been turned back on outside DockAway.
        screenshotClipboardManager.updateThumbnailSuppression()
        screenshotInstantCopyRowView?.setOn(screenshotClipboardManager.copiesInstantly)
        screenshotInstantCopyRowView?.setControlEnabled(screenshotClipboardManager.isEnabled)
        greenButtonFillRowView?.setOn(
            UserDefaults.standard.bool(forKey: GreenButtonFillController.preferenceKey)
        )
        finderDeleteKeyRowView?.setOn(
            UserDefaults.standard.bool(forKey: FinderDeleteKeyController.preferenceKey)
        )
        forceClickMiddleClickRowView?.setOn(
            UserDefaults.standard.bool(forKey: ForceClickMiddleClickController.preferenceKey)
        )
        quickLookCopyOrientationRowView?.setOn(
            UserDefaults.standard.bool(forKey: QuickLookCopyOrientationManager.preferenceKey)
        )
        menuBarBlackoutRowView?.setOn(
            UserDefaults.standard.bool(forKey: MenuBarBlackoutController.preferenceKey)
        )
        refreshMenuBarBlackoutAccessRow()
        rainbowAppleMenuBarRowView?.setOn(
            UserDefaults.standard.bool(forKey: RainbowAppleMenuBarController.preferenceKey)
        )
        menuBarHoverMenusRowView?.setOn(menuBarHoverMenusController.isEnabled)
        refreshFocusOnHoverMenu()
        chromiumWebAppPlacementRowView?.setOn(
            ChromiumWebAppPlacementController.isEnabled
        )
        screenshotClipboardManager.validateWatchedDirectory()
        refreshKeyboardNavigationMenu()
        refreshDisplayOrderMenu()
    }

    private func refreshChromiumWebAppPlacementController() {
        chromiumWebAppPlacementController.setEnabled(
            ChromiumWebAppPlacementController.isEnabled
                && accessibilityAccessGranted
                && dockAwayEnabled
        )
    }

    private func refreshGreenButtonFillController() {
        greenButtonFillController.setEnabled(
            UserDefaults.standard.bool(forKey: GreenButtonFillController.preferenceKey)
                && accessibilityAccessGranted
                && inputMonitoringAccessGranted
                && dockAwayEnabled
        )
    }

    private func refreshFinderDeleteKeyController() {
        finderDeleteKeyController.setEnabled(
            UserDefaults.standard.bool(
                forKey: FinderDeleteKeyController.preferenceKey
            )
                && accessibilityAccessGranted
                && inputMonitoringAccessGranted
                && dockAwayEnabled
        )
    }

    private func refreshRightOptionArrowSpaceSwitchController() {
        let baseEnabled = dockAwayEnabled
            && accessibilityAccessGranted
            && automaticSuspensionReasons.isEmpty
            && KeyboardNavigationPreferences.isEnabled
            && KeyboardNavigationPreferences.isRightHandEnabled
        rightOptionArrowSpaceSwitchController.configure(
            allowsSwitch: baseEnabled && KeyboardNavigationPreferences.isRightOptionArrowSwitchEnabled,
            allowsDelete: baseEnabled && KeyboardNavigationPreferences.isRightOptionSlashDeleteEnabled
        )
    }

    private func refreshQuickLookCopyOrientationManager() {
        quickLookCopyOrientationManager.setEnabled(
            UserDefaults.standard.bool(
                forKey: QuickLookCopyOrientationManager.preferenceKey
            ) && dockAwayEnabled
        )
    }

    private func refreshFocusOnHoverController() {
        focusOnHoverController.setEnabled(
            FocusOnHoverController.isEnabled
                && accessibilityAccessGranted
                && dockAwayEnabled
        )
        refreshFocusOnHoverMenu()
    }

    private func refreshFocusOnHoverMenu() {
        let enabled = FocusOnHoverController.isEnabled
        focusOnHoverEnabledRowView?.setOn(enabled)
        focusOnHoverPointerStopRowView?.setOn(
            FocusOnHoverController.waitsForPointerToStop
        )
        focusOnHoverPointerStopRowView?.setControlEnabled(enabled, updateMenuItem: false)
        focusOnHoverRaiseRowView?.setOn(FocusOnHoverController.raisesWindow)
        focusOnHoverRaiseRowView?.setControlEnabled(enabled, updateMenuItem: false)
        focusOnHoverDelaySliderView?.slider.isEnabled = enabled
        let delay = FocusOnHoverController.delay
        focusOnHoverDelaySliderView?.setValue(
            delay,
            displayText: Self.formatFocusOnHoverDelay(delay)
        )
    }

    private static func formatFocusOnHoverDelay(_ delay: TimeInterval) -> String {
        let hundredths = Int((max(0, delay) * 100).rounded())
        if hundredths == 0 {
            return "Instant"
        }
        let rounded = Double(hundredths) / 100
        if hundredths % 10 == 0 {
            return String(format: "%.1f sec", rounded)
        }
        return String(format: "%.2f sec", rounded)
    }

    @objc private func previewFocusOnHoverDelay(_ sender: NSSlider) {
        focusOnHoverDelaySliderView?.setValue(
            sender.doubleValue,
            displayText: Self.formatFocusOnHoverDelay(sender.doubleValue)
        )
    }

    /// Minimize and hide exclude each other. Cycle combines with either one,
    /// which then handles apps with only one window.
    private func setDockIconClickOption(_ key: String, enabled: Bool) {
        let defaults = UserDefaults.standard
        defaults.set(enabled, forKey: key)
        if enabled, key == DockIconClickMinimizeController.preferenceKey {
            defaults.set(false, forKey: DockIconClickMinimizeController.hidePreferenceKey)
            defaults.set(true, forKey: Self.dockIconClickMinimizeListedFirstKey)
        } else if enabled, key == DockIconClickMinimizeController.hidePreferenceKey {
            defaults.set(false, forKey: DockIconClickMinimizeController.preferenceKey)
            defaults.set(false, forKey: Self.dockIconClickMinimizeListedFirstKey)
        }
        refreshDockIconClickMinimizeController()
        refreshDockSettingsMenu()
    }

    /// Only true while Cycle Through Windows is on, so said only then.
    private static var dockIconCycleFallbackNote: String {
        UserDefaults.standard.bool(forKey: DockIconClickMinimizeController.cyclePreferenceKey)
            ? "• With Cycle Through Windows on, this happens only when the app has one window to show.\n"
            : ""
    }

    /// With a fallback on too, cycling is the primary action and the fallback
    /// takes over for an app with only one window to show.
    private func updateDockIconClickRoles(cycle: Bool, hide: Bool, minimize: Bool) {
        let hasFallback = cycle && (hide || minimize)
        dockIconClickCycleRowView?.setRoleLabel(hasFallback ? "Primary" : nil)
        dockIconClickHideRowView?.setRoleLabel(hasFallback && hide ? "Secondary" : nil)
        dockIconClickMinimizeRowView?.setRoleLabel(hasFallback && minimize && !hide ? "Secondary" : nil)
    }

    /// Whether Minimize & Restore was the fallback chosen last, and so is
    /// listed above Hide & Show.
    private static let dockIconClickMinimizeListedFirstKey = "dockIconClickMinimizeListedFirst"

    /// The fallback chosen last sits right below Cycle Through Windows, and
    /// stays there when turned off; Minimize & Restore at first. Only as the menu opens, so rows never
    /// move under the pointer.
    private func arrangeDockIconClickRows() {
        let defaults = UserDefaults.standard
        let minimizeOn = defaults.bool(forKey: DockIconClickMinimizeController.preferenceKey)
        let hideOn = defaults.bool(forKey: DockIconClickMinimizeController.hidePreferenceKey)
        // A choice made before the order was remembered counts too.
        if minimizeOn != hideOn { defaults.set(minimizeOn, forKey: Self.dockIconClickMinimizeListedFirstKey) }
        // Minimize & Restore leads until Hide & Show is chosen.
        let minimizeFirst = defaults.object(forKey: Self.dockIconClickMinimizeListedFirstKey) as? Bool ?? true
        let fallback = minimizeFirst ? dockIconClickMinimizeRowView : dockIconClickHideRowView
        guard let item = fallback?.enclosingMenuItem, let menu = item.menu,
              let cycleItem = dockIconClickCycleRowView?.enclosingMenuItem, cycleItem.menu === menu,
              menu.index(of: item) != menu.index(of: cycleItem) + 1 else { return }
        menu.removeItem(item)
        menu.insertItem(item, at: menu.index(of: cycleItem) + 1)
    }

    private func refreshDockIconClickMinimizeController() {
        let hasRequiredPermissions = accessibilityAccessGranted
            && inputMonitoringAccessGranted
        let hideEnabled = UserDefaults.standard.bool(
            forKey: DockIconClickMinimizeController.hidePreferenceKey
        )
        var minimizeEnabled = UserDefaults.standard.bool(
            forKey: DockIconClickMinimizeController.preferenceKey
        )
        let cycleEnabled = UserDefaults.standard.bool(forKey: DockIconClickMinimizeController.cyclePreferenceKey)
        // Normalize a conflicting saved pair; hide wins, matching mode(…).
        if minimizeEnabled && hideEnabled {
            minimizeEnabled = false
            UserDefaults.standard.set(false, forKey: DockIconClickMinimizeController.preferenceKey)
        }
        let mode = DockIconClickMinimizeController.mode(
            minimizeEnabled: minimizeEnabled, hideEnabled: hideEnabled, cycleEnabled: cycleEnabled
        )
        dockIconClickMinimizeRowView?.setOn(minimizeEnabled)
        dockIconClickHideRowView?.setOn(hideEnabled)
        dockIconClickCycleRowView?.setOn(cycleEnabled)
        updateDockIconClickRoles(cycle: cycleEnabled, hide: hideEnabled, minimize: minimizeEnabled)
        dockIconClickMinimizeController.setMode(hasRequiredPermissions && dockAwayEnabled ? mode : .disabled)
    }

    // MARK: - Desktop Indicator Appearance

    func applyDisplayListOrderSelection(_ clickedOrder: DisplayListOrder) {
        let screenCount = max(NSScreen.screens.count, desktopDisplaySections.count)
        let current = DisplayListOrder.current

        let newOrder: DisplayListOrder
        switch clickedOrder {
        case .numerical:
            newOrder = .numerical

        case .activeFirst:
            if current != .numerical {
                newOrder = .numerical
            } else {
                newOrder = .activeFirst
            }

        case .lastUsed:
            guard screenCount >= 3, current != .numerical else { return }
            if current == .lastUsed {
                newOrder = .activeFirst
            } else {
                newOrder = .lastUsed
            }
        }

        UserDefaults.standard.set(newOrder.rawValue, forKey: DisplayListOrder.preferenceKey)
        refreshDisplayOrderMenu()
        if let id = pointerDisplayID() { recordDisplayUsage(id) }
        configureDisplayAccentTracking()
        pendingDisplayLayoutRefresh = true
        refreshDesktopTiles()
    }

    @objc private func selectDisplayListOrder(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let clickedOrder = DisplayListOrder(rawValue: raw) else { return }
        applyDisplayListOrderSelection(clickedOrder)
    }

    private func recordDisplayUsage(_ id: CGDirectDisplayID) {
        guard DisplayListOrder.current != .numerical else { return }
        let key = indicatorDisplayKey(id)
        var history = UserDefaults.standard.stringArray(forKey: DisplayListOrder.historyKey) ?? []
        guard history.first != key else { return }
        history.removeAll { $0 == key }
        history.insert(key, at: 0)
        UserDefaults.standard.set(Array(history.prefix(32)), forKey: DisplayListOrder.historyKey)
    }

    @objc private func reloadMissionControlKeyboardShortcuts() {
        dockWatcher?.reloadMissionControlKeyboardShortcuts()
    }

    @objc private func previewIndicatorPillOpacity(_ sender: NSSlider) {
        setIndicatorPillOpacity(sender.doubleValue)
    }

    private func setIndicatorPillOpacity(_ percentage: Double) {
        guard percentage.isFinite else { return }
        var editedStyle = cleanDesktopTextStyle
        editedStyle.pillOpacity = min(100, max(0, percentage)) / 100
        saveCleanDesktopTextStyle(editedStyle)
        // Slider tracking must not change menu-item visibility, titles, or row
        // geometry. Update only the existing content, including on mouse-up.
        let (current, total, isFS) = currentDesktopInfo()
        for item in desktopIndicatorAppearanceMenu?.items ?? [] {
            if let sliderView = item.view as? DockSettingSliderView, item.tag == -102 {
                sliderView.setPercentage(percentage, usesSystemDefault: false)
            } else if let paddingView = item.view as? PillPaddingSlidersView, item.tag == -103 {
                paddingView.update(
                    horizontal: editedStyle.pillPaddingHorizontal ?? 8.0
                )
            } else if item.tag == -105, let row = item.view as? DesktopIndicatorPreviewRow {
                row.preview = desktopIndicatorPreview(.systemText, current: current, total: total, isFS: isFS)
            } else if let row = item.view as? DesktopIndicatorPreviewRow,
                      let appearance = DesktopIndicatorAppearance(rawValue: item.tag) {
                row.preview = desktopIndicatorPreview(appearance, current: current, total: total, isFS: isFS)
            }
        }
        updateMenuBarDesktopBadge(liveCustomization: true, refreshMenu: false)
    }

    @objc private func previewIndicatorPillPaddingHorizontal(_ sender: NSSlider) {
        setIndicatorPillPadding(sender.doubleValue)
    }

    @objc private func previewIndicatorPillCornerRadius(_ sender: NSSlider) {
        setIndicatorPillCornerRadius(sender.doubleValue)
    }

    private func setIndicatorPillCornerRadius(_ percentage: Double) {
        guard percentage.isFinite else { return }
        let clamped = min(100, max(0, percentage))
        var editedStyle = cleanDesktopTextStyle
        editedStyle.pillCornerRadius = clamped / 100
        editedStyle.usesRoundPill = clamped >= 99.5
        saveCleanDesktopTextStyle(editedStyle)
        let (current, total, isFS) = currentDesktopInfo()
        for item in desktopIndicatorAppearanceMenu?.items ?? [] {
            if let sliderView = item.view as? DockSettingSliderView, item.tag == -104 {
                sliderView.setPercentage(clamped, usesSystemDefault: false)
            } else if item.tag == -105, let row = item.view as? DesktopIndicatorPreviewRow {
                row.preview = desktopIndicatorPreview(.systemText, current: current, total: total, isFS: isFS)
            } else if let row = item.view as? DesktopIndicatorPreviewRow,
                      let appearance = DesktopIndicatorAppearance(rawValue: item.tag) {
                row.preview = desktopIndicatorPreview(appearance, current: current, total: total, isFS: isFS)
            }
        }
        updateMenuBarDesktopBadge(liveCustomization: true, refreshMenu: false)
    }

    private func setIndicatorPillPadding(_ horizontal: Double) {
        var editedStyle = cleanDesktopTextStyle
        if horizontal.isFinite {
            editedStyle.pillPaddingHorizontal = min(24, max(0, horizontal))
        }
        saveCleanDesktopTextStyle(editedStyle)
        let (current, total, isFS) = currentDesktopInfo()
        for item in desktopIndicatorAppearanceMenu?.items ?? [] {
            if let paddingView = item.view as? PillPaddingSlidersView, item.tag == -103 {
                paddingView.update(
                    horizontal: editedStyle.pillPaddingHorizontal ?? 8.0
                )
            } else if item.tag == -105, let row = item.view as? DesktopIndicatorPreviewRow {
                row.preview = desktopIndicatorPreview(.systemText, current: current, total: total, isFS: isFS)
            } else if let row = item.view as? DesktopIndicatorPreviewRow,
                      let appearance = DesktopIndicatorAppearance(rawValue: item.tag) {
                row.preview = desktopIndicatorPreview(appearance, current: current, total: total, isFS: isFS)
            }
        }
        updateMenuBarDesktopBadge(liveCustomization: true, refreshMenu: false)
    }

    @objc private func selectDesktopIndicatorAppearance(_ sender: NSMenuItem) {
        guard let appearance = DesktopIndicatorAppearance(rawValue: sender.tag) else { return }
        saveCleanDesktopTextStyle(cleanDesktopTextStyle)
        DesktopIndicatorPreference.setEnabled(appearance != .none, for: indicatorLayout)
        refreshDesktopIndicatorAppearanceMenu()
        updateMenuBarDesktopBadge(liveCustomization: true)
    }

    private func refreshDesktopIndicatorAppearanceMenu() {
        guard let menu = desktopIndicatorAppearanceMenu, !menu.items.isEmpty else { return }
        if indicatorLayout == .singleDisplay {
            indicatorEditingDisplay = nil
        } else if let selected = indicatorEditingDisplay,
                  !desktopDisplaySections.contains(where: { indicatorDisplayKey($0.snapshot.displayID) == selected }) {
            indicatorEditingDisplay = nil
        }
        let current = currentDesktopIndicatorAppearance
        let (cur, tot, isFS) = currentDesktopInfo()
        let style = cleanDesktopTextStyle
        let context = "\(cur):\(tot):\(isFS):\(style.badge.rawValue):\(style.hierarchical):\(style.usesAccentColor):\(style.separator.rawValue):\(style.usesPill):\(style.usesRoundPill):\(style.encapsulatesDockIndicator):\(style.pillOnlyWhenActive ?? false):\(String(describing: glyphShowsDockVisible)):\(NSApp.effectiveAppearance.name.rawValue)"
        let opacityContext = context + ":\(style.pillOpacity):\(style.pillCornerRadius ?? (style.usesRoundPill ? 1.0 : 0.3)):\(style.pillPaddingHorizontal ?? 8.0):\(style.pillPaddingVertical ?? 3.0)"
        let needsPreview = desktopIndicatorPreviewContext != opacityContext
        desktopIndicatorPreviewContext = opacityContext
        for item in menu.items {
            if item.tag == -106, let targets = item.submenu {
                let hideSelector = desktopDisplaySections.count <= 1
                if item.isHidden != hideSelector { item.isHidden = hideSelector }
                if item.view == nil {
                    item.view = SubmenuLabelView.customizeDisplays()
                }
                let displays = desktopDisplaySections.map { (indicatorDisplayKey($0.snapshot.displayID), $0.name) }
                if let selected = indicatorEditingDisplay, !displays.contains(where: { $0.0 == selected }) {
                    indicatorEditingDisplay = nil
                }
                item.title = "Customize: " + (displays.first { $0.0 == indicatorEditingDisplay }?.1 ?? "All Displays")
                item.view?.needsDisplay = true
                let keys = [""] + displays.map { $0.0 }
                if targets.items.compactMap({ $0.representedObject as? String }) != keys {
                    targets.removeAllItems()
                    for (key, name) in [("", "All Displays")] + displays {
                        let choice = NSMenuItem(title: name, action: #selector(selectIndicatorEditingDisplay(_:)), keyEquivalent: "")
                        choice.target = self
                        choice.representedObject = key
                        let helpHeading = key.isEmpty ? "All Displays" : name
                        let helpText = key.isEmpty
                            ? "When All Displays is selected, appearance style changes (pills, fills, outlines, and accents) are applied globally across all connected monitors.\n\n• Changes update every display's menu bar indicator in unison.\n• Perfect for maintaining a consistent look across all screens.\n• With only one display, DockAway keeps a separate look and switches, so changes here don't affect it."
                            : "When \(name) is selected, appearance style changes are isolated specifically to this monitor.\n\n• Customize pills, outlines, and badges independently per display.\n• Other displays retain their existing appearances."
                        let row = DockSettingPersistenceRowView(
                            title: name,
                            isOn: key == (indicatorEditingDisplay ?? ""),
                            width: 280,
                            leadingInset: 18,
                            helpHeading: helpHeading,
                            helpTextProvider: { helpText }
                        ) { [weak self] _ in
                            self?.indicatorEditingDisplay = key.isEmpty ? nil : key
                            self?.refreshDesktopIndicatorAppearanceMenu()
                        }
                        choice.view = row
                        targets.addItem(choice)
                    }
                }
                for choice in targets.items {
                    choice.state = (choice.representedObject as? String) == (indicatorEditingDisplay ?? "") ? .on : .off
                    (choice.view as? DockSettingPersistenceRowView)?.setOn(choice.state == .on)
                }
                continue
            }
            if item.isSeparatorItem {
                if item.tag == -107 {
                    let hideSelector = desktopDisplaySections.count <= 1
                    if item.isHidden != hideSelector { item.isHidden = hideSelector }
                }
                continue
            }
            if item.tag == -105, let row = item.view as? DesktopIndicatorPreviewRow {
                row.selected = current != .none
                row.dockIndicatorOn = showsMenuBarDockIndicator
                row.preview = desktopIndicatorPreview(.systemText, current: cur, total: tot, isFS: isFS)
                continue
            }
            if item.tag == -102, let opacityView = item.view as? DockSettingSliderView {
                if item.isHidden != !style.usesPill {
                    item.isHidden = !style.usesPill
                }
                opacityView.setPercentage(style.pillOpacity * 100, usesSystemDefault: false)
                continue
            }
            if item.tag == -104, let radiusView = item.view as? DockSettingSliderView {
                if item.isHidden != !style.usesPill {
                    item.isHidden = !style.usesPill
                }
                let normalizedRadius = style.pillCornerRadius
                    ?? (style.usesRoundPill ? 1.0 : 0.3)
                radiusView.setPercentage(normalizedRadius * 100, usesSystemDefault: false)
                continue
            }
            if item.tag == -110, let menuBarPaddingView = item.view as? DockSettingSliderView {
                menuBarPaddingView.setValue(menuBarPadding, displayText: Self.menuBarPaddingText(menuBarPadding))
                continue
            }
            if item.tag == -103, let paddingView = item.view as? PillPaddingSlidersView {
                if item.isHidden != !style.usesPill {
                    item.isHidden = !style.usesPill
                }
                paddingView.update(
                    horizontal: style.pillPaddingHorizontal ?? 8.0
                )
                continue
            }
            if let separatorMenu = item.submenu as? DesktopIndicatorSeparatorMenu {
                if item.view == nil {
                    item.view = SubmenuLabelView.indicatorSeparator()
                }
                separatorMenu.update(style.separator)
                continue
            }
            if let options = item.view as? DesktopIndicatorStyleOptionsView {
                options.update(style)
                continue
            }
            if item.tag == -108, let tooltipRow = item.view as? DockSettingToggleRowView {
                tooltipRow.setOn(UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey))
                continue
            }
            guard let appearance = DesktopIndicatorAppearance(rawValue: item.tag) else { continue }
            item.state = (appearance == current) ? .on : .off
            item.title = appearance.title
            if let row = item.view as? DesktopIndicatorPreviewRow {
                row.selected = appearance == current
                if needsPreview || row.preview == nil {
                    row.preview = desktopIndicatorPreview(appearance, current: cur, total: tot, isFS: isFS)
                }
            }
        }
    }

    private func desktopIndicatorPreview(_ appearance: DesktopIndicatorAppearance, current: Int, total: Int, isFS: Bool) -> NSImage {
        let style = cleanDesktopTextStyle
        let targetAppearance = NSApp.effectiveAppearance
        let isDark = targetAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if appearance == .systemText {
            // Render the prospective status-item content, not a separate mockup.
            // This deliberately reads current settings even while the status-item
            // resize is deferred until menu tracking ends.
            var grouped: NSAttributedString?
            var text: NSAttributedString!
            targetAppearance.performAsCurrentDrawingAppearance {
                grouped = self.groupedDisplayIndicatorText()
                text = grouped ?? style.text(current: current, total: total, isFullscreen: isFS,
                    dockIndicator: self.showsMenuBarDockIndicator ? self.statusGlyph : nil)
            }
            // The preview shows both parts and greys out whichever is turned off.
            let desktopIndicatorAlpha: CGFloat = currentDesktopIndicatorAppearance == .none ? 0.35 : 1
            let dockIndicatorAlpha: CGFloat = showsMenuBarDockIndicator ? 1 : 0.35
            // A single display's pill can hold the Dock arrows; a group of
            // displays shows them in front, like the menu bar does.
            let showsLogo = grouped != nil || !(style.usesPill && style.encapsulatesDockIndicator)
            let rawLogo = showsLogo ? (statusGlyph ?? NSImage(named: isDockCurrentlyVisible() ? "DockAwayStatus-Up" : "DockAwayStatus-Down")) : nil
            let logoSize = rawLogo?.size ?? .zero
            let logoColor: NSColor = isDark ? .white : .black
            let logo: NSImage? = rawLogo.map { img in
                NSImage(size: logoSize, flipped: false) { rect in
                    img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                    logoColor.setFill()
                    rect.fill(using: .sourceIn)
                    return true
                }
            }
            let textSize = text.size()
            let logoWidth = logo == nil ? 0 : logoSize.width + 4
            let height = max(32, ceil(max(textSize.height, logoSize.height)) + 4)
            let preview = NSImage(size: NSSize(width: ceil(logoWidth + textSize.width) + 16, height: height), flipped: false) { rect in
                targetAppearance.performAsCurrentDrawingAppearance {
                    logo?.draw(in: NSRect(x: 8, y: (rect.height - logoSize.height) / 2,
                                         width: logoSize.width, height: logoSize.height),
                               from: .zero, operation: .sourceOver, fraction: dockIndicatorAlpha)
                    let textOrigin = NSPoint(x: 8 + logoWidth, y: (rect.height - textSize.height) / 2)
                    if desktopIndicatorAlpha < 1 {
                        // Fade the finished indicator as one image, so badges
                        // drawn as attachments dim along with the text.
                        let indicator = NSImage(size: textSize, flipped: false) { _ in
                            text.draw(at: .zero)
                            return true
                        }
                        indicator.draw(at: textOrigin, from: .zero, operation: .sourceOver, fraction: desktopIndicatorAlpha)
                    } else {
                        text.draw(at: textOrigin)
                    }
                }
                return true
            }
            preview.isTemplate = false
            preview.accessibilityDescription = text.string
            return preview
        }
        let encapsulated = appearance == .systemText && style.usesPill && style.encapsulatesDockIndicator
        var cleanText: NSAttributedString!
        targetAppearance.performAsCurrentDrawingAppearance {
            cleanText = style.text(current: current, total: total, isFullscreen: isFS, dockIndicator: self.statusGlyph)
        }
        let sourceLogo = statusGlyph ?? NSImage(named: isDockCurrentlyVisible() ? "DockAwayStatus-Up" : "DockAwayStatus-Down")
        let logoColor: NSColor = isDark ? .white : .black
        let logoSize = sourceLogo?.size ?? NSSize(width: 22, height: 16)
        let logo = NSImage(size: logoSize, flipped: false) { rect in
            sourceLogo?.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            logoColor.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        // Both rows share a content-sized column. An encapsulated indicator
        // already contains the logo, so do not reserve a second logo column.
        let indicatorOrigin: CGFloat = style.usesPill && style.encapsulatesDockIndicator ? 8 : 42
        let noneWidth = 42 + ("None" as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        ]).width
        let previewWidth = ceil(max(noneWidth, indicatorOrigin + cleanText.size().width) + 8)
        let preview = NSImage(size: NSSize(width: previewWidth, height: 32), flipped: false) { rect in
            targetAppearance.performAsCurrentDrawingAppearance {
                // The row supplies live native glass behind this transparent content.
                if !encapsulated {
                    logo.draw(in: NSRect(x: 8, y: (32 - logoSize.height) / 2, width: logoSize.width, height: logoSize.height), from: .zero, operation: .sourceOver, fraction: 1)
                }
                let text = isFS ? "FS" : "\(desktopCountText(current)) of \(desktopCountText(total))"
                let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
                let textColor: NSColor = isDark ? .white : .labelColor
                func drawText(_ value: String, x: CGFloat = 42, font: NSFont = font, color: NSColor = textColor) {
                    let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
                    let size = (value as NSString).size(withAttributes: attributes)
                    (value as NSString).draw(at: NSPoint(x: x, y: (32 - size.height) / 2), withAttributes: attributes)
                }
                switch appearance {
                case .none:
                    drawText("None", color: .secondaryLabelColor)
                case .systemText:
                    let previewText = NSMutableAttributedString(attributedString: cleanText)
                    previewText.addAttribute(.foregroundColor, value: textColor, range: NSRange(location: 0, length: previewText.length))
                    let size = previewText.size()
                    previewText.draw(at: NSPoint(x: encapsulated ? 8 : 42, y: (32 - size.height) / 2))
                case .compactSlash:
                    drawText(isFS ? "FS" : "\(desktopCountText(current))/\(desktopCountText(total))")
                case .pillBadge:
                    let pill = Self.makePillBadgeImage(text: text)
                    pill.draw(in: NSRect(x: 42, y: 8, width: pill.size.width, height: 16), from: .zero, operation: .sourceOver, fraction: 1)
            case .activeBadge:
                let badge = Self.makeActiveBoxImage(numberText: isFS ? "FS" : desktopCountText(current))
                badge.draw(in: NSRect(x: 42, y: 8, width: badge.size.width, height: 16), from: .zero, operation: .sourceOver, fraction: 1)
                if !isFS { drawText(" of \(desktopCountText(total))", x: 42 + badge.size.width, color: .secondaryLabelColor) }
            case .hierarchical:
                let strong = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold)
                let number = isFS ? "FS" : desktopCountText(current)
                drawText(number, font: strong)
                if !isFS {
                    let width = (number as NSString).size(withAttributes: [.font: strong]).width
                    drawText(" of \(desktopCountText(total))", x: 42 + width, font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
                }
            }
        }
        return true
    }
        preview.isTemplate = false
        preview.accessibilityDescription = appearance.title
        return preview
    }

    @objc private func selectIndicatorEditingDisplay(_ sender: NSMenuItem) {
        let key = sender.representedObject as? String ?? ""
        indicatorEditingDisplay = key.isEmpty ? nil : key
        refreshDesktopIndicatorAppearanceMenu()
    }

    // MARK: - Dock Preferences

    @objc private func openDesktopAndDockSettings() {
        openSystemSettingsPane("com.apple.Desktop-Settings.extension")
    }

    private func openSystemSettingsPane(_ identifier: String) {
        statusItem.menu?.cancelTracking()
        guard let url = URL(string: "x-apple.systempreferences:\(identifier)") else { return }
        if !NSWorkspace.shared.open(url),
           let settingsURL = NSWorkspace.shared.urlForApplication(
               withBundleIdentifier: "com.apple.systempreferences"
           ) {
            NSWorkspace.shared.open(settingsURL)
        }
    }

    private var dockSettingsCanRestartDock: Bool {
        guard !dockSettingsRestartInProgress, !fourFingersDown, !isQuitting,
              automaticSuspensionReasons.isEmpty, !desktopCreationInProgress else { return false }
        if let dockWatcher {
            return dockWatcher.canRestartDockSafely
        }
        return missionControlStateForDockSettings() == false
    }

    private func refreshRestartDockAction() {
        let title = dockSettingsRestartInProgress ? "Restarting Dock…" : "Restart Dock"
        restartDockMenuItem?.title = title
        restartDockMenuItem?.isEnabled = dockSettingsCanRestartDock
        restartDockRowView?.update(title: title)
        restartDockRowView?.setControlEnabled(dockSettingsCanRestartDock)
    }

    @objc private func restartDockFromPreferences() {
        statusItem.menu?.cancelTracking()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.dockSettingsCanRestartDock else {
                NSSound.beep()
                self.refreshRestartDockAction()
                return
            }
            let generation = self.beginDockRestart(reason: .manual)
            self.restartDock(generation: generation)
        }
    }

    private func beginDockRestart(reason: DockRestartReason) -> Int {
        dockRestartReason = reason
        dockSettingsRestartInProgress = true
        dockRestartGeneration += 1
        fourFingersDown = false
        fourFingerStartedInMissionControl = false
        pendingSwipeEndRefreshWorkItem?.cancel()
        pendingSwipeEndRefreshWorkItem = nil
        dockWatcher?.stop()
        multitouch.stop()
        refreshRestartDockAction()
        updateDockAwayMenuState()
        dockAwayStatusView?.pauseResumeButton.isEnabled = false
        return dockRestartGeneration
    }

    private func missionControlStateForDockSettings() -> Bool? {
        guard let windows = CGWindowListCopyWindowInfo(
            .optionOnScreenOnly,
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }

        return windows.contains { info in
            let ownerName = info[kCGWindowOwnerName as String] as? String
            let layer = info[kCGWindowLayer as String] as? Int
            return ownerName == "WindowManager" && layer == 14
        }
    }

    private func dockPreferenceValue(forKey key: String) -> Any? {
        CFPreferencesCopyValue(
            key as CFString,
            Self.dockPreferencesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
    }

    private func dockPreferenceIsForced(_ key: String) -> Bool {
        CFPreferencesAppValueIsForced(
            key as CFString,
            Self.dockPreferencesDomain
        )
    }

    private func dockPreferenceDouble(forKey key: String) -> Double? {
        (dockPreferenceValue(forKey: key) as? NSNumber)?.doubleValue
    }

    private var legacyKeepDockSettingsAfterQuit: Bool {
        UserDefaults.standard.object(forKey: Self.keepDockSettingsAfterQuitKey) as? Bool ?? true
    }

    private func shouldKeepDockSettingAfterQuit(
        _ option: DockSettingPersistenceOption
    ) -> Bool {
        UserDefaults.standard.object(forKey: option.userDefaultsKey) as? Bool
            ?? legacyKeepDockSettingsAfterQuit
    }

    private func setDockSettingPersistence(
        _ option: DockSettingPersistenceOption,
        shouldKeepSetting: Bool
    ) {
        UserDefaults.standard.set(shouldKeepSetting, forKey: option.userDefaultsKey)
        refreshDockSettingsPersistenceRows()
    }

    private func clearDockSettingsPersistence() {
        for option in DockSettingPersistenceOption.allCases {
            UserDefaults.standard.set(false, forKey: option.userDefaultsKey)
        }
        refreshDockSettingsPersistenceRows()
    }

    private func refreshDockSettingsPersistenceRows() {
        var keepsAnyDockSetting = false
        for item in dockSettingsPersistenceItems {
            guard
                let option = DockSettingPersistenceOption(rawValue: item.tag),
                let rowView = item.view as? DockSettingPersistenceRowView
            else { continue }

            let shouldKeepSetting = shouldKeepDockSettingAfterQuit(option)
            keepsAnyDockSetting = keepsAnyDockSetting || shouldKeepSetting
            rowView.setOn(shouldKeepSetting)
        }
        dockSettingsPersistenceNoneRowView?.setOn(!keepsAnyDockSetting)
    }

    private func refreshDockSettingsMenu() {
        refreshRestartDockAction()
        guard
            let dockPositionRowView,
            let dockAnimationSliderView,
            let dockRevealDelaySliderView
        else { return }

        let canRestartDock = dockSettingsCanRestartDock
        let orientationIsForced = dockPreferenceIsForced(Self.dockOrientationKey)
        let animationIsForced = dockPreferenceIsForced(Self.dockAnimationDurationKey)
        let revealDelayIsForced = dockPreferenceIsForced(Self.dockRevealDelayKey)

        let orientation = dockPreferenceValue(
            forKey: Self.dockOrientationKey
        ) as? String ?? DockPosition.bottom.preferenceValue
        let selectedPosition = DockPosition.allCases.first {
            $0.preferenceValue == orientation
        } ?? .bottom
        dockPositionRowView.setSelectedTag(selectedPosition.rawValue)
        dockPositionRowView.setControlsEnabled(canRestartDock && !orientationIsForced)

        let animationValue = dockPreferenceDouble(
            forKey: Self.dockAnimationDurationKey
        )
        let animationPercentage = animationSliderPercentage(forDuration: animationValue)
        let animationUsesSystemDefault = animationValue == nil
            || dockSliderUsesSystemDefault(
                normalizedDockSliderPercentage(animationPercentage)
            )
        dockAnimationSliderView.setPercentage(
            animationPercentage,
            usesSystemDefault: animationUsesSystemDefault
        )
        dockAnimationSliderView.slider.isEnabled = canRestartDock && !animationIsForced

        let revealDelayValue = dockPreferenceDouble(
            forKey: Self.dockRevealDelayKey
        )
        let revealDelayPercentage = revealDelaySliderPercentage(forDelay: revealDelayValue)
        let revealDelayUsesSystemDefault = revealDelayValue == nil
            || dockSliderUsesSystemDefault(
                normalizedDockSliderPercentage(revealDelayPercentage)
            )
        dockRevealDelaySliderView.setPercentage(
            revealDelayPercentage,
            usesSystemDefault: revealDelayUsesSystemDefault
        )
        dockRevealDelaySliderView.slider.isEnabled = canRestartDock && !revealDelayIsForced
        refreshDockSettingsPersistenceRows()
        let minimizeEnabled = UserDefaults.standard.bool(
            forKey: DockIconClickMinimizeController.preferenceKey
        )
        let hideEnabled = UserDefaults.standard.bool(
            forKey: DockIconClickMinimizeController.hidePreferenceKey
        )
        let cycleEnabled = UserDefaults.standard.bool(
            forKey: DockIconClickMinimizeController.cyclePreferenceKey
        )
        let hasCustomDockIconActions = minimizeEnabled || hideEnabled || cycleEnabled
        dockIconClickMinimizeRowView?.setOn(minimizeEnabled)
        dockIconClickHideRowView?.setOn(hideEnabled)
        dockIconClickCycleRowView?.setOn(cycleEnabled)
        updateDockIconClickRoles(cycle: cycleEnabled, hide: hideEnabled, minimize: minimizeEnabled)

        let resettableKeys = [
            Self.dockOrientationKey,
            Self.dockAnimationDurationKey,
            Self.dockRevealDelayKey
        ].filter {
            dockPreferenceValue(forKey: $0) != nil
                && !dockPreferenceIsForced($0)
        }
        let allDockSettingsUseDefaults = orientation == DockPosition.bottom.preferenceValue
            && animationUsesSystemDefault
            && revealDelayUsesSystemDefault
            && !hasCustomDockIconActions
        restoreDockDefaultsRowView?.setControlEnabled(
            !allDockSettingsUseDefaults
                && ((canRestartDock && !resettableKeys.isEmpty) || hasCustomDockIconActions)
        )
    }

    private func animationSliderPercentage(forDuration duration: Double?) -> Double {
        guard let duration else { return Self.defaultDockSliderPercentage }
        let boundedDuration = min(Self.maximumDockAnimationDuration, max(0, duration))
        return 100 * (1 - boundedDuration / Self.maximumDockAnimationDuration)
    }

    private func animationDuration(forSliderPercentage percentage: Double) -> Double {
        Self.maximumDockAnimationDuration * (1 - percentage / 100)
    }

    private func revealDelaySliderPercentage(forDelay delay: Double?) -> Double {
        guard let delay else { return Self.defaultDockSliderPercentage }
        let boundedDelay = min(Self.maximumDockRevealDelay, max(0, delay))
        return 100 * boundedDelay / Self.maximumDockRevealDelay
    }

    private func revealDelay(forSliderPercentage percentage: Double) -> Double {
        Self.maximumDockRevealDelay * percentage / 100
    }

    private func selectDockPosition(rawValue: Int) {
        guard let position = DockPosition(rawValue: rawValue) else { return }
        let applied = applyDockPreferenceChanges([
            DockPreferenceChange(
                key: Self.dockOrientationKey,
                value: position == .bottom
                    ? nil
                    : position.preferenceValue as NSString
            )
        ])
        // Refused, as while the Dock is restarting: put the pill back where
        // the Dock really is.
        if !applied { refreshDockSettingsMenu() }
    }

    private func normalizedDockSliderPercentage(_ value: Double) -> Double {
        min(100, max(0, value.rounded()))
    }

    private func dockSliderUsesSystemDefault(_ percentage: Double) -> Bool {
        percentage == Self.defaultDockSliderPercentage
    }

    @objc private func previewDockAnimationSlider(_ sender: NSSlider) {
        let percentage = normalizedDockSliderPercentage(sender.doubleValue)
        let usesSystemDefault = dockSliderUsesSystemDefault(percentage)
        dockAnimationSliderView?.setPercentage(
            percentage,
            usesSystemDefault: usesSystemDefault
        )
    }

    private func commitDockAnimationSlider(_ value: Double) {
        let percentage = normalizedDockSliderPercentage(value)
        let usesSystemDefault = dockSliderUsesSystemDefault(percentage)
        dockAnimationSliderView?.setPercentage(
            percentage,
            usesSystemDefault: usesSystemDefault
        )
        applyDockPreferenceChanges([
            DockPreferenceChange(
                key: Self.dockAnimationDurationKey,
                value: usesSystemDefault
                    ? nil
                    : NSNumber(value: animationDuration(forSliderPercentage: percentage))
            )
        ])
    }

    @objc private func previewDockRevealDelaySlider(_ sender: NSSlider) {
        let percentage = normalizedDockSliderPercentage(sender.doubleValue)
        let usesSystemDefault = dockSliderUsesSystemDefault(percentage)
        dockRevealDelaySliderView?.setPercentage(
            percentage,
            usesSystemDefault: usesSystemDefault
        )
    }

    private func commitDockRevealDelaySlider(_ value: Double) {
        // An explicit choice always takes precedence over first-run setup.
        UserDefaults.standard.set(true, forKey: Self.initialRevealDelayHandledKey)
        let percentage = normalizedDockSliderPercentage(value)
        let usesSystemDefault = dockSliderUsesSystemDefault(percentage)
        dockRevealDelaySliderView?.setPercentage(
            percentage,
            usesSystemDefault: usesSystemDefault
        )
        applyDockPreferenceChanges([
            DockPreferenceChange(
                key: Self.dockRevealDelayKey,
                value: usesSystemDefault
                    ? nil
                    : NSNumber(value: revealDelay(forSliderPercentage: percentage))
            )
        ])
    }

    @objc private func restoreDefaultDockSettings() {
        let defaults = UserDefaults.standard
        let hadDockIconActions = defaults.bool(
            forKey: DockIconClickMinimizeController.preferenceKey
        ) || defaults.bool(
            forKey: DockIconClickMinimizeController.hidePreferenceKey
        ) || defaults.bool(
            forKey: DockIconClickMinimizeController.cyclePreferenceKey
        )
        if hadDockIconActions {
            defaults.set(false, forKey: DockIconClickMinimizeController.preferenceKey)
            defaults.set(false, forKey: DockIconClickMinimizeController.hidePreferenceKey)
            defaults.set(false, forKey: DockIconClickMinimizeController.cyclePreferenceKey)
            refreshDockIconClickMinimizeController()
        }

        guard dockSettingsCanRestartDock else {
            if !hadDockIconActions {
                NSSound.beep()
            }
            refreshDockSettingsMenu()
            return
        }

        clearDockSettingsPersistence()
        applyDockPreferenceChanges([
            DockPreferenceChange(key: Self.dockOrientationKey, value: nil),
            DockPreferenceChange(key: Self.dockAnimationDurationKey, value: nil),
            DockPreferenceChange(key: Self.dockRevealDelayKey, value: nil)
        ])
    }

    private func removeInitialDockRevealDelayIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.initialRevealDelayHandledKey) else { return }

        // Do not override managed preferences or introduce a preference where
        // none exists. This is a one-time adjustment, not a settings watchdog.
        guard !dockPreferenceIsForced(Self.dockRevealDelayKey),
              let delay = dockPreferenceDouble(forKey: Self.dockRevealDelayKey),
              delay.isFinite, delay > 0 else {
            defaults.set(true, forKey: Self.initialRevealDelayHandledKey)
            return
        }
        guard dockSettingsCanRestartDock else { return }
        if applyDockPreferenceChanges([
            DockPreferenceChange(key: Self.dockRevealDelayKey, value: NSNumber(value: 0))
        ]) {
            defaults.set(true, forKey: Self.initialRevealDelayHandledKey)
        }
    }

    @discardableResult
    private func applyDockPreferenceChanges(_ requestedChanges: [DockPreferenceChange]) -> Bool {
        guard dockSettingsCanRestartDock else {
            NSSound.beep()
            return false
        }

        let changes = requestedChanges.filter {
            !dockPreferenceIsForced($0.key)
                && !dockPreferenceValuesMatch(
                    dockPreferenceValue(forKey: $0.key),
                    $0.value
                )
        }
        guard !changes.isEmpty else {
            refreshDockSettingsMenu()
            return true
        }

        let restartGeneration = beginDockRestart(reason: .preferences)

        for change in changes {
            CFPreferencesSetValue(
                change.key as CFString,
                change.value as CFPropertyList?,
                Self.dockPreferencesDomain,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }

        guard CFPreferencesSynchronize(
            Self.dockPreferencesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            finishDockSettingsChange(
                generation: restartGeneration,
                errorMessage: "macOS could not save the Dock settings."
            )
            return false
        }

        restartDock(
            generation: restartGeneration
        )
        return true
    }

    private func dockPreferenceValuesMatch(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs as NSNumber, rhs as NSNumber):
            return abs(lhs.doubleValue - rhs.doubleValue) < 0.001
        case let (lhs as String, rhs as String):
            return lhs == rhs
        case let (lhs as NSString, rhs as NSString):
            return lhs == rhs
        default:
            return false
        }
    }

    private func restartDock(generation: Int) {
        // A preference change at first launch may already need a restart.
        // Reuse that replacement instead of immediately restarting it again.
        startupDockRestart.noteRestartAttempt()
        dockAwayDebugLog("Restarting native Dock; reason=\(dockRestartReason.rawValue)")
        dockRestartController.restart { [weak self] error in
            guard let self, !self.isQuitting, self.dockRestartGeneration == generation else { return }
            // Let the replacement establish its preference observers before
            // DockAway resumes. Failures report directly instead of stalling UI.
            DispatchQueue.main.asyncAfter(deadline: .now() + (error == nil ? 0.10 : 0)) { [weak self] in
                self?.finishDockSettingsChange(generation: generation, errorMessage: error)
            }
        }
    }

    private func finishDockSettingsChange(
        generation: Int,
        errorMessage: String?
    ) {
        guard generation == dockRestartGeneration else { return }

        let reason = dockRestartReason
        dockRestartReason = .preferences
        dockSettingsRestartInProgress = false
        dockAwayStatusView?.pauseResumeButton.isEnabled = true
        refreshDockSettingsMenu()
        applyStatusIcon(dockVisible: isDockCurrentlyVisible())

        // Re-read the live pause, permission, sleep, and session state now.
        // Any of those can change while launchd replaces Dock.app.
        startMonitoringIfAllowed()
        if dockWatcher?.isRunning == true {
            dockWatcher.repairStateAfterDockRestart()
        }
        updateDockAwayMenuState()

        if let errorMessage {
            dockAwayDebugLog("Native Dock restart failed; reason=\(reason.rawValue): \(errorMessage)")
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = reason == .preferences ? "Dock Settings" : "Restart Dock"
            alert.informativeText = errorMessage
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        } else {
            dockAwayDebugLog("Native Dock restart completed; reason=\(reason.rawValue)")
        }
    }

    private func refreshUpdateMenuItem() {
        guard let updateMenuItem else { return }
        let updateIsAvailable = availableUpdateVersion != nil
        let title: String
        // The version being replaced, grayed, then the new one.
        var dimmedRange: NSRange?
        var accessibilityTitle: String?
        if let version = availableUpdateVersion {
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            if let current, current != version {
                let replaced = "v\(current) →"
                title = "Update Available: \(replaced) v\(version)"
                dimmedRange = (title as NSString).range(of: replaced)
                accessibilityTitle = "Update Available: version \(version), replacing version \(current)"
            } else {
                title = "Update Available: v\(version)"
            }
        } else {
            title = "Check for Updates…"
        }
        updateMenuItem.title = title

        let symbolName = updateIsAvailable
            ? "arrow.down"
            : "arrow.triangle.2.circlepath"
        let icon = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: updateIsAvailable
                ? "Update Available"
                : "Check for Updates"
        )
        updateMenuItem.state = .on
        updateMenuItem.onStateImage = menuIcon(from: icon)
        if let row = updateMenuItem.view as? DockAwayMenuRowView {
            row.update(title: title, icon: icon)
            row.iconColor = updateIsAvailable ? .systemGreen : nil
            row.dimmedTitleRange = dimmedRange
            if let accessibilityTitle { row.setAccessibilityLabel(accessibilityTitle) }
            // The menu widens to show the whole title while an update waits,
            // and returns to its usual width once there's none.
            row.setFrameSize(NSSize(width: max(190, row.titleFittingWidth), height: row.frame.height))
        }
    }

    @discardableResult
    private func ensureUpdaterController() -> SPUStandardUpdaterController {
        if let updaterController { return updaterController }
        let controller = SPUStandardUpdaterController(
            startingUpdater: true,
            updaterDelegate: self,
            userDriverDelegate: self
        )
        updaterController = controller
        updateMenuItem?.target = controller
        return controller
    }

    private func refreshUpdateFrequencyMenu() {
        guard let updateFrequencyMenu, !updateFrequencyMenu.items.isEmpty else { return }

        let checksAtLaunch = UserDefaults.standard.bool(
            forKey: Self.checkForUpdatesAtLaunchKey
        )
        checkForUpdatesAtLaunchItem?.state = checksAtLaunch ? .on : .off
        (checkForUpdatesAtLaunchItem?.view as? DockSettingPersistenceRowView)?
            .setOn(checksAtLaunch)

        let automaticChecksEnabled: Bool
        let currentInterval: TimeInterval
        let autoDownloads: Bool
        if let updater = updaterController?.updater {
            automaticChecksEnabled = updater.automaticallyChecksForUpdates
            currentInterval = updater.updateCheckInterval
            autoDownloads = updater.automaticallyDownloadsUpdates
        } else {
            let defaults = UserDefaults.standard
            automaticChecksEnabled = defaults.object(forKey: "SUEnableAutomaticChecks") == nil
                ? true
                : defaults.bool(forKey: "SUEnableAutomaticChecks")
            currentInterval = defaults.double(forKey: "SUScheduledCheckInterval")
            autoDownloads = defaults.bool(forKey: "SUAutomaticallyUpdate")
        }
        autoUpdateRowView?.setOn(autoDownloads)

        for item in updateFrequencyMenu.items {
            guard !item.isSeparatorItem, !(item.view is WideMenuSeparatorView) else { continue }
            guard let frequency = UpdateFrequency(rawValue: item.tag) else { continue }
            if frequency == .manualOnly {
                item.state = automaticChecksEnabled ? .off : .on
            } else {
                let intervalMatches = abs(currentInterval - Double(frequency.rawValue)) < 1.0
                item.state = automaticChecksEnabled && intervalMatches ? .on : .off
            }
            (item.view as? DockSettingPersistenceRowView)?.setOn(item.state == .on)
        }
    }

    private func selectUpdateFrequency(_ frequency: UpdateFrequency) {
        let updater = ensureUpdaterController().updater
        if frequency == .manualOnly {
            updater.automaticallyChecksForUpdates = false
        } else {
            updater.updateCheckInterval = Double(frequency.rawValue)
            updater.automaticallyChecksForUpdates = true
        }
        refreshUpdateFrequencyMenu()
    }

    private func setAutoUpdate(_ enabled: Bool) {
        ensureUpdaterController().updater.automaticallyDownloadsUpdates = enabled
        refreshUpdateFrequencyMenu()
    }

    private func setCheckForUpdatesAtLaunch(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.checkForUpdatesAtLaunchKey)
        refreshUpdateFrequencyMenu()
    }

    private func checkForUpdatesAtLaunchIfEnabled() {
        guard UserDefaults.standard.bool(forKey: Self.checkForUpdatesAtLaunchKey) else {
            return
        }

        let updater = ensureUpdaterController().updater
        if updater.automaticallyChecksForUpdates || updater.automaticallyDownloadsUpdates {
            // Preserve Sparkle's automatic-download/install preference. With
            // "Auto Update" on, a launch check installs what it finds even
            // when scheduled checks are off.
            updater.checkForUpdatesInBackground()
        } else {
            // "Manual Only" disables Sparkle's background driver, so probe the
            // feed and update DockAway's menu without offering the update.
            updater.checkForUpdateInformation()
        }
    }

    private func showAvailableUpdate(_ update: SUAppcastItem) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.availableUpdateVersion = update.displayVersionString
            self.refreshUpdateMenuItem()
        }
    }

    private func clearAvailableUpdateIndicator() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.availableUpdateVersion = nil
            self.refreshUpdateMenuItem()
        }
    }

    // MARK: - Focus on Hover Focus Prevention

    private func rebuildFocusOnHoverBlacklistMenu() {
        guard let menu = focusOnHoverBlacklistMenu else { return }
        menu.removeAllItems()

        let protectedIdentifiers = FocusOnHoverController.protectedBundleIdentifiers
        var applicationsByIdentifier = [String: BlacklistApplication]()
        var currentApplication: BlacklistApplication?

        let previouslyActiveApplication = settingsMenuPreviousApplication
            ?? NSWorkspace.shared.frontmostApplication
        if let application = previouslyActiveApplication,
           !application.isTerminated,
           let bundleIdentifier = application.bundleIdentifier,
           bundleIdentifier != Bundle.main.bundleIdentifier {
            currentApplication = BlacklistApplication(
                bundleIdentifier: bundleIdentifier,
                name: application.localizedName ?? bundleIdentifier,
                icon: application.icon
            )
        }

        for application in NSWorkspace.shared.runningApplications {
            guard isHoverProtectionCandidate(application),
                  let bundleIdentifier = application.bundleIdentifier,
                  bundleIdentifier != Bundle.main.bundleIdentifier,
                  bundleIdentifier != currentApplication?.bundleIdentifier else { continue }
            applicationsByIdentifier[bundleIdentifier] = BlacklistApplication(
                bundleIdentifier: bundleIdentifier,
                name: application.localizedName ?? bundleIdentifier,
                icon: application.icon
            )
        }

        for bundleIdentifier in protectedIdentifiers
        where applicationsByIdentifier[bundleIdentifier] == nil
            && bundleIdentifier != currentApplication?.bundleIdentifier {
            applicationsByIdentifier[bundleIdentifier] = applicationInfo(
                forBundleIdentifier: bundleIdentifier
            )
        }

        let applications = applicationsByIdentifier.values.filter {
            $0.bundleIdentifier != currentApplication?.bundleIdentifier
        }.sorted {
            let firstProtected = protectedIdentifiers.contains($0.bundleIdentifier)
            let secondProtected = protectedIdentifiers.contains($1.bundleIdentifier)
            if firstProtected != secondProtected { return firstProtected }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        if let currentApplication {
            menu.addItem(blacklistSectionHeader("Current Application", width: 280))
            let currentItem = hoverProtectionMenuItem(
                for: currentApplication,
                protectedIdentifiers: protectedIdentifiers
            )
            currentItem.toolTip = "Current application"
            currentItem.view?.toolTip = "Current application"
            menu.addItem(currentItem)
            menu.addItem(wideMenuSeparator(width: 280, leadingInset: 18, trailingInset: 14))
        }

        let protectedApplications = applications.filter {
            protectedIdentifiers.contains($0.bundleIdentifier)
        }
        let otherApplications = applications.filter {
            !protectedIdentifiers.contains($0.bundleIdentifier)
        }

        if applications.isEmpty {
            let emptyItem = NSMenuItem(
                title: currentApplication == nil
                    ? "No Running Applications"
                    : "No Other Applications",
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            if !protectedApplications.isEmpty {
                menu.addItem(blacklistSectionHeader("Blacklisted Applications", width: 280))
                for application in protectedApplications {
                    menu.addItem(hoverProtectionMenuItem(
                        for: application,
                        protectedIdentifiers: protectedIdentifiers
                    ))
                }
            }

            if !otherApplications.isEmpty {
                if !protectedApplications.isEmpty {
                    menu.addItem(blacklistGroupSeparator())
                }
                menu.addItem(blacklistSectionHeader("Other Applications", width: 280))
                for application in otherApplications {
                    menu.addItem(hoverProtectionMenuItem(
                        for: application,
                        protectedIdentifiers: protectedIdentifiers
                    ))
                }
            }
        }

        menu.addItem(wideMenuSeparator(width: 280, leadingInset: 18, trailingInset: 14))

        let chooseItem = NSMenuItem(title: "Choose Application…", action: nil, keyEquivalent: "")
        let chooseView = BlacklistActionMenuItemView(
            title: "Choose Application…",
            width: 280,
            titleLeadingInset: 18
        ) { [weak self, weak menu] in
            menu?.cancelTracking()
            DispatchQueue.main.async {
                self?.chooseFocusOnHoverProtectedApplications()
            }
        }
        chooseItem.view = chooseView
        chooseItem.target = chooseView
        chooseItem.action = #selector(BlacklistActionMenuItemView.performMenuAction(_:))
        menu.addItem(chooseItem)

        let clearItem = NSMenuItem(title: "Remove All", action: nil, keyEquivalent: "")
        let clearView = removeAllBlacklistRow(
            blacklistName: "Focus Prevention Blacklist",
            width: 280,
            leadingInset: 18
        ) { [weak self] in
            self?.clearFocusOnHoverProtectedApplications()
        }
        clearItem.view = clearView
        clearView.setControlEnabled(!protectedIdentifiers.isEmpty)
        focusOnHoverBlacklistClearActionView = clearView
        menu.addItem(clearItem)

        menu.addItem(wideMenuSeparator(width: 280, leadingInset: 18, trailingInset: 14))
        let helpItem = NSMenuItem(title: "About Focus Prevention Blacklist", action: nil, keyEquivalent: "")
        let helpView = BlacklistHelpMenuItemView(
            title: "About Focus Prevention Blacklist",
            heading: "Focus Prevention Blacklist",
            width: 280,
            titleLeadingInset: 18,
            iconTrailingInset: 14,
            text: {
                """
                Prevents Focus on Hover from focusing blacklisted applications or switching focus away when they are active.

                • Keeps keyboard and window focus locked to the frontmost app even when your cursor hovers over background windows.
                • Excludes blacklisted apps from being auto-focused or brought forward on hover.
                • Ideal for launchers, quick-search tools, and floating panels (e.g., Spotlight, Raycast, Alfred, rcmd, or SuperCmd) so their popups do not disappear accidentally.
                • Clicking another application or window with your mouse still switches focus immediately.
                • Select any running application from the list above or click “Choose Application…” to add any installed app.
                """
            }
        )
        helpItem.view = helpView
        helpItem.target = helpView
        helpItem.action = #selector(BlacklistHelpMenuItemView.performMenuAction(_:))
        menu.addItem(helpItem)
    }

    private func hoverProtectionMenuItem(
        for application: BlacklistApplication,
        protectedIdentifiers: Set<String>
    ) -> NSMenuItem {
        let item = NSMenuItem(
            title: application.name,
            action: nil,
            keyEquivalent: ""
        )
        item.representedObject = application.bundleIdentifier
        item.view = DockSettingPersistenceRowView(
            title: application.name,
            isOn: protectedIdentifiers.contains(application.bundleIdentifier),
            width: 280,
            leadingInset: 18,
            icon: application.icon ?? NSImage(
                systemSymbolName: "app",
                accessibilityDescription: "Application"
            )
        ) { [weak self] isProtected in
            self?.setFocusOnHoverProtectedApplication(
                application.bundleIdentifier,
                isProtected: isProtected
            )
        }
        return item
    }

    private func isHoverProtectionCandidate(
        _ application: NSRunningApplication
    ) -> Bool {
        if application.activationPolicy == .regular {
            return true
        }

        if FocusOnHoverDecision.isInteractiveAccessoryApp(bundleIdentifier: application.bundleIdentifier) {
            return true
        }

        // Launchers and menu-bar utilities commonly use accessory activation.
        // Include top-level third-party apps while excluding embedded helpers,
        // XPC services, and macOS agents from the picker.
        guard application.activationPolicy == .accessory,
              let bundleURL = application.bundleURL?.standardizedFileURL,
              bundleURL.pathExtension.localizedCaseInsensitiveCompare("app") == .orderedSame,
              isTopLevelApplicationBundle(bundleURL) else { return false }

        let path = bundleURL.path
        let userApplicationsPath = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .path
        return path.hasPrefix("/Applications/")
            || path.hasPrefix(userApplicationsPath + "/")
    }

    private func isTopLevelApplicationBundle(_ url: URL) -> Bool {
        var parent = url.deletingLastPathComponent()
        while parent.path != "/" {
            if parent.pathExtension.localizedCaseInsensitiveCompare("app") == .orderedSame {
                return false
            }
            let next = parent.deletingLastPathComponent()
            if next == parent { break }
            parent = next
        }
        return true
    }

    private func setFocusOnHoverProtectedApplication(
        _ bundleIdentifier: String,
        isProtected: Bool
    ) {
        var identifiers = FocusOnHoverController.protectedBundleIdentifiers
        if isProtected {
            identifiers.insert(bundleIdentifier)
        } else {
            identifiers.remove(bundleIdentifier)
        }
        saveFocusOnHoverProtectedBundleIdentifiers(identifiers)
    }

    private func saveFocusOnHoverProtectedBundleIdentifiers(
        _ identifiers: Set<String>
    ) {
        UserDefaults.standard.set(
            identifiers.sorted(),
            forKey: FocusOnHoverController.protectedBundleIdentifiersPreferenceKey
        )
        focusOnHoverBlacklistClearActionView?.setControlEnabled(!identifiers.isEmpty)
    }

    private func chooseFocusOnHoverProtectedApplications() {
        let panel = NSOpenPanel()
        panel.title = "Choose Applications to Blacklist"
        panel.prompt = "Blacklist"
        panel.directoryURL = FileManager.default.urls(
            for: .applicationDirectory,
            in: .localDomainMask
        ).first
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK else { return }
            var identifiers = FocusOnHoverController.protectedBundleIdentifiers
            for url in panel.urls {
                if let bundleIdentifier = Bundle(url: url)?.bundleIdentifier,
                   bundleIdentifier != Bundle.main.bundleIdentifier {
                    identifiers.insert(bundleIdentifier)
                }
            }
            self.saveFocusOnHoverProtectedBundleIdentifiers(identifiers)
            self.rebuildFocusOnHoverBlacklistMenu()
        }
    }

    private func clearFocusOnHoverProtectedApplications() {
        saveFocusOnHoverProtectedBundleIdentifiers([])
        // Uncheck in place, like the Auto-Hide Blacklist, so "Remove All" can
        // show that it worked instead of being rebuilt away.
        for item in focusOnHoverBlacklistMenu?.items ?? [] {
            guard item.representedObject is String,
                  let rowView = item.view as? DockSettingPersistenceRowView else { continue }
            rowView.setOn(false)
        }
    }

    /// "Remove All" for a blacklist, asking in place before it empties the list.
    private func removeAllBlacklistRow(
        blacklistName: String,
        width: CGFloat,
        leadingInset: CGFloat,
        removeAll: @escaping () -> Void
    ) -> DockSettingResetControlsRowView {
        DockSettingResetControlsRowView(
            title: "Remove All",
            showsIcon: false,
            prompt: "Remove all?",
            promptAccessibilityLabel: "Remove all apps from the \(blacklistName)?",
            confirmTitle: "Remove",
            successTitle: "All Apps Removed",
            // Matches "Choose Application…" right above it.
            highlightInset: 8,
            leadingInset: leadingInset,
            width: width
        ) { finished in
            removeAll()
            finished()
        }
    }

    // MARK: - Blacklist

    private var ignoredWindowBundleIdentifiers: Set<String> {
        Set(
            UserDefaults.standard.stringArray(
                forKey: Self.ignoredWindowBundleIdentifiersKey
            ) ?? []
        )
    }

    private func saveIgnoredWindowBundleIdentifiers(_ identifiers: Set<String>) {
        UserDefaults.standard.set(
            identifiers.sorted(),
            forKey: Self.ignoredWindowBundleIdentifiersKey
        )
        blacklistClearActionView?.setControlEnabled(!identifiers.isEmpty)
        dockWatcher?.updateBlacklist(identifiers)
        dockWatcher?.resetState()
    }

    private func setAutoHidePaused(_ paused: Bool) {
        pauseAutoHideRowView?.setOn(paused)
        guard paused != autoHidePaused else { return }
        UserDefaults.standard.set(paused, forKey: Self.autoHidePausedKey)
        // The Dock part of a four-finger touch starts over after the switch.
        fourFingersDown = false
        fourFingerStartedWithKnownState = false
        fourFingerStartedInMissionControl = false
        dockWatcher?.autoHidePaused = paused
        if paused, !monitoringShouldRun, !isDockCurrentlyVisible() {
            // With DockAway paused too, nothing else would bring the Dock back.
            restoreDockState()
        }
        dockAwayDebugLog(paused ? "⏸ Auto-hide paused" : "▶️ Auto-hide resumed")
        updateDockAwayMenuState()
    }

    private func rebuildBlacklistMenu() {
        guard let blacklistMenu else { return }

        blacklistMenu.removeAllItems()

        let pauseItem = NSMenuItem()
        pauseItem.title = "Pause Auto-Hide"
        let pauseRow = DockSettingToggleRowView(
            title: "Pause Auto-Hide",
            isOn: autoHidePaused,
            leadingInset: 18,
            trailingInset: 12,
            helpHeading: "Pause Auto-Hide",
            helpTextProvider: {
                "Keeps the Dock shown, and DockAway stops hiding it until you turn this off. Everything else DockAway does keeps working.\n\n• It stays paused after DockAway restarts.\n• \"Pause DockAway\" pauses everything instead."
            }
        ) { [weak self] paused in
            self?.setAutoHidePaused(paused)
        }
        pauseRow.autoresizingMask = [.width]
        pauseItem.view = pauseRow
        pauseAutoHideRowView = pauseRow
        blacklistMenu.addItem(pauseItem)
        blacklistMenu.addItem(.separator())

        let ignoredIdentifiers = ignoredWindowBundleIdentifiers
        var applicationsByIdentifier = [String: BlacklistApplication]()
        var currentApplication: BlacklistApplication?

        let previouslyActiveApplication = settingsMenuPreviousApplication
            ?? NSWorkspace.shared.frontmostApplication
        if let application = previouslyActiveApplication,
           !application.isTerminated,
           application.activationPolicy == .regular,
           let bundleIdentifier = application.bundleIdentifier,
           bundleIdentifier != Bundle.main.bundleIdentifier {
            currentApplication = BlacklistApplication(
                bundleIdentifier: bundleIdentifier,
                name: application.localizedName ?? bundleIdentifier,
                icon: application.icon
            )
        }
        currentBlacklistBundleIdentifier = currentApplication?.bundleIdentifier

        // Mos uses the same useful shortcut: show regular running apps first,
        // then offer Finder for anything that is not currently open.
        for application in NSWorkspace.shared.runningApplications {
            guard
                application.activationPolicy == .regular,
                let bundleIdentifier = application.bundleIdentifier,
                bundleIdentifier != Bundle.main.bundleIdentifier,
                bundleIdentifier != currentApplication?.bundleIdentifier
            else { continue }

            applicationsByIdentifier[bundleIdentifier] = BlacklistApplication(
                bundleIdentifier: bundleIdentifier,
                name: application.localizedName ?? bundleIdentifier,
                icon: application.icon
            )
        }

        // Keep previously blacklisted apps visible even when they are not running.
        // Running and current apps already have live metadata, so avoid looking
        // up bundle metadata and file icons that would immediately be replaced.
        for bundleIdentifier in ignoredIdentifiers
        where applicationsByIdentifier[bundleIdentifier] == nil
            && bundleIdentifier != currentApplication?.bundleIdentifier {
            applicationsByIdentifier[bundleIdentifier] = applicationInfo(
                forBundleIdentifier: bundleIdentifier
            )
        }

        let applications = applicationsByIdentifier.values.filter {
            $0.bundleIdentifier != currentApplication?.bundleIdentifier
        }.sorted {
            let firstIsBlacklisted = ignoredIdentifiers.contains($0.bundleIdentifier)
            let secondIsBlacklisted = ignoredIdentifiers.contains($1.bundleIdentifier)
            if firstIsBlacklisted != secondIsBlacklisted {
                return firstIsBlacklisted
            }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        if let currentApplication {
            blacklistMenu.addItem(blacklistSectionHeader("Current Application"))
            let currentItem = blacklistMenuItem(
                for: currentApplication,
                ignoredIdentifiers: ignoredIdentifiers
            )
            currentItem.toolTip = "Current application"
            currentItem.view?.toolTip = "Current application"
            blacklistMenu.addItem(currentItem)
            blacklistMenu.addItem(.separator())
        }

        let selectedApplications = applications.filter {
            ignoredIdentifiers.contains($0.bundleIdentifier)
        }
        let otherApplications = applications.filter {
            !ignoredIdentifiers.contains($0.bundleIdentifier)
        }

        if applications.isEmpty {
            let emptyItem = NSMenuItem(
                title: currentApplication == nil
                    ? "No Running Applications"
                    : "No Other Applications",
                action: nil,
                keyEquivalent: ""
            )
            emptyItem.isEnabled = false
            blacklistMenu.addItem(emptyItem)
        } else {
            if !selectedApplications.isEmpty {
                blacklistMenu.addItem(blacklistSectionHeader("Selected Applications"))
                for application in selectedApplications {
                    blacklistMenu.addItem(blacklistMenuItem(
                        for: application,
                        ignoredIdentifiers: ignoredIdentifiers
                    ))
                }
            }

            if !otherApplications.isEmpty {
                if !selectedApplications.isEmpty {
                    blacklistMenu.addItem(blacklistGroupSeparator())
                }
                blacklistMenu.addItem(blacklistSectionHeader("Other Applications"))
                for application in otherApplications {
                    blacklistMenu.addItem(blacklistMenuItem(
                        for: application,
                        ignoredIdentifiers: ignoredIdentifiers
                    ))
                }
            }
        }

        blacklistMenu.addItem(.separator())

        let chooseItem = NSMenuItem()
        chooseItem.title = "Choose Application…"
        chooseItem.view = BlacklistActionMenuItemView(
            title: "Choose Application…"
        ) { [weak self, weak blacklistMenu] in
            blacklistMenu?.cancelTracking()
            DispatchQueue.main.async {
                self?.chooseBlacklistApplication()
            }
        }
        chooseItem.target = chooseItem.view
        chooseItem.action = #selector(BlacklistActionMenuItemView.performMenuAction(_:))
        blacklistMenu.addItem(chooseItem)

        let clearItem = NSMenuItem()
        clearItem.title = "Remove All"
        // Wide enough for "Remove all?" and its two buttons.
        let clearActionView = removeAllBlacklistRow(
            blacklistName: "Auto-Hide Blacklist",
            width: 240,
            leadingInset: 22
        ) { [weak self] in
            self?.clearBlacklist()
        }
        clearItem.view = clearActionView
        clearActionView.setControlEnabled(!ignoredIdentifiers.isEmpty)
        blacklistClearActionView = clearActionView
        blacklistMenu.addItem(clearItem)

        blacklistMenu.addItem(.separator())

        let helpItem = NSMenuItem()
        helpItem.title = "About Auto-Hide Blacklist"
        helpItem.view = BlacklistHelpMenuItemView()
        helpItem.target = helpItem.view
        helpItem.action = #selector(BlacklistHelpMenuItemView.performMenuAction(_:))
        blacklistMenu.addItem(helpItem)
    }

    private func blacklistMenuItem(
        for application: BlacklistApplication,
        ignoredIdentifiers: Set<String>
    ) -> NSMenuItem {
        let item = NSMenuItem()
        item.title = application.name
        item.representedObject = application.bundleIdentifier
        item.view = DockSettingPersistenceRowView(
            title: application.name,
            isOn: ignoredIdentifiers.contains(application.bundleIdentifier),
            leadingInset: 18,
            icon: application.icon ?? NSImage(
                systemSymbolName: "app",
                accessibilityDescription: "Application"
            )
        ) { [weak self] isBlacklisted in
            self?.setBlacklistedApplication(
                application.bundleIdentifier,
                isBlacklisted: isBlacklisted
            )
        }
        return item
    }

    private func blacklistSectionHeader(_ title: String, width: CGFloat = 190) -> NSMenuItem {
        let item = NSMenuItem()
        item.title = title
        item.isEnabled = false
        // Over the app icons in the rows below, which follow an 18 pt inset
        // and a 16 pt checkbox.
        item.view = DockSettingSectionHeaderView(
            title: title,
            width: width,
            leadingInset: 38,
            font: .systemFont(ofSize: 11.5, weight: .semibold)
        )
        return item
    }

    private func blacklistGroupSeparator() -> NSMenuItem {
        let separator = NSMenuItem()
        separator.isEnabled = false
        separator.view = BlacklistGroupSeparatorView(frame: .zero)
        return separator
    }

    private func wideMenuSeparator(
        width: CGFloat = 190,
        leadingInset: CGFloat = 14,
        trailingInset: CGFloat = 14
    ) -> NSMenuItem {
        .wideSeparator(width: width, leadingInset: leadingInset, trailingInset: trailingInset)
    }

    private func applicationInfo(forBundleIdentifier bundleIdentifier: String) -> BlacklistApplication {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else {
            return BlacklistApplication(
                bundleIdentifier: bundleIdentifier,
                name: bundleIdentifier,
                icon: nil
            )
        }

        let bundle = Bundle(url: url)
        let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent

        return BlacklistApplication(
            bundleIdentifier: bundleIdentifier,
            name: name,
            icon: NSWorkspace.shared.icon(forFile: url.path)
        )
    }

    private func menuIcon(from image: NSImage?) -> NSImage? {
        guard let icon = image?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    private func setBlacklistedApplication(
        _ bundleIdentifier: String,
        isBlacklisted: Bool
    ) {
        var identifiers = ignoredWindowBundleIdentifiers
        if isBlacklisted {
            identifiers.insert(bundleIdentifier)
        } else {
            identifiers.remove(bundleIdentifier)
        }

        saveIgnoredWindowBundleIdentifiers(identifiers)
    }

    @objc private func chooseBlacklistApplication() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application to Blacklist"
        panel.prompt = "Blacklist"
        panel.directoryURL = FileManager.default.urls(
            for: .applicationDirectory,
            in: .localDomainMask
        ).first
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true

        NSApp.activate(ignoringOtherApps: true)
        panel.begin { [weak self] response in
            guard let self, response == .OK else { return }

            var identifiers = self.ignoredWindowBundleIdentifiers
            for url in panel.urls {
                if let bundleIdentifier = Bundle(url: url)?.bundleIdentifier,
                   bundleIdentifier != Bundle.main.bundleIdentifier {
                    identifiers.insert(bundleIdentifier)
                }
            }

            self.saveIgnoredWindowBundleIdentifiers(identifiers)
            self.rebuildBlacklistMenu()
        }
    }

    private func clearBlacklist() {
        saveIgnoredWindowBundleIdentifiers([])
        for item in blacklistMenu?.items ?? [] {
            guard
                item.representedObject is String,
                let rowView = item.view as? DockSettingPersistenceRowView
            else { continue }
            rowView.setOn(false)
        }
    }

    /// A nil `text` keeps the app last named.
    func updateStatus(_ text: String?, desktopText: String? = nil) {
        let applyUpdate = { [weak self] in
            guard let self, self.monitoringShouldRun else { return }
            let text = text ?? self.activeStatusText
            guard self.activeStatusText != text || self.activeDesktopStatusText != desktopText else { return }
            self.activeStatusText = text
            self.activeDesktopStatusText = desktopText
            self.updateDockAwayMenuState()
            self.updateMenuBarDesktopBadge()
        }

        if Thread.isMainThread {
            applyUpdate()
        } else {
            DispatchQueue.main.async(execute: applyUpdate)
        }
    }

    @objc private func toggleDockAway() {
        guard !dockSettingsRestartInProgress else {
            NSSound.beep()
            return
        }

        if dockShortcutWarningVisible {
            statusItem.menu?.cancelTracking()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let alert = NSAlert()
                alert.messageText = "Enable the Dock Keyboard Shortcut"
                alert.informativeText = "In System Settings, open Keyboard > Keyboard Shortcuts > Mission Control and enable ‘Turn Dock hiding on/off’. DockAway uses your chosen key combination and will resume Dock changes once it is enabled."
                alert.addButton(withTitle: "Open Keyboard Settings")
                alert.addButton(withTitle: "Cancel")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertFirstButtonReturn {
                    self.openSystemSettingsPane("com.apple.Keyboard-Settings.extension")
                }
            }
            return
        }

        if dockAwayEnabled, multitouchWarningVisible {
            retryMultitouchSupport()
            return
        }

        if dockAwayEnabled,
           permissionSetupInProgress || !accessibilityAccessGranted || !inputMonitoringAccessGranted {
            statusItem.menu?.cancelTracking()
            DispatchQueue.main.async { [weak self] in
                self?.requestAccessibilityPermission(userInitiated: true)
            }
            return
        }

        if dockAwayEnabled {
            dockAwayEnabled = false
            UserDefaults.standard.set(true, forKey: Self.dockAwayPausedKey)
            fourFingersDown = false
            fourFingerStartedInMissionControl = false
            dockWatcher?.stop()
            multitouch.stop()
            applyPauseStateToFeatures()
            updatePermissionHealthTimerState()
            updateDockAwayMenuState()
            restoreDockState()
            applyStatusIcon(dockVisible: isDockCurrentlyVisible())
            dockAwayDebugLog("🔴 DockAway paused")
        } else {
            dockAwayEnabled = true
            UserDefaults.standard.removeObject(forKey: Self.dockAwayPausedKey)
            applyPauseStateToFeatures()
            updatePermissionHealthTimerState()
            requestAccessibilityPermission(userInitiated: true)
            startupDockRestart.requestIfReady()
            updateDockAwayMenuState()
            dockAwayDebugLog("🟢 DockAway resumed")
        }
    }

    /// Starts or stops everything besides the Dock watcher and swipe detection
    /// for "Pause DockAway". Saved settings stay as they are, so Resume brings
    /// back exactly what they say.
    private func applyPauseStateToFeatures() {
        let running = dockAwayEnabled
        let defaults = UserDefaults.standard
        updateStatusItemPausedLook()

        if !running {
            // Nothing stays mid-swipe after the swipe detection stops.
            pendingSwipeEndRefreshWorkItem?.cancel()
            pendingSwipeEndRefreshWorkItem = nil
            desktopSwipeContactsActive = false
            desktopSwipeStartSnapshot = nil
            desktopBoundarySwipeHandledForCurrentGesture = false
            dockSwipeStartSnapshot = nil
            dockSwipeHandledForCurrentGesture = false
            desktopChangeTooltip.desktopGestureContactsChanged(0)
            desktopChangeTooltip.desktopDockSwipeChanged(active: false)
            menuBarBlackoutController.desktopGestureContactsChanged(0)
            desktopChangeTooltip.dismiss()
        }

        refreshDockIconClickMinimizeController()
        refreshFocusOnHoverController()
        refreshChromiumWebAppPlacementController()
        refreshForceClickMiddleClickController()
        refreshFinderDeleteKeyController()
        refreshRightOptionArrowSpaceSwitchController()
        refreshDesktopBoundarySwipeObserver()
        refreshGreenButtonFillController()
        refreshQuickLookCopyOrientationManager()
        running ? cursorTeleportManager?.start() : cursorTeleportManager?.stop()
        screenshotClipboardManager.isPaused = !running

        menuBarBlackoutController.setEnabled(
            running && defaults.bool(forKey: MenuBarBlackoutController.preferenceKey)
        )
        refreshMenuBarBlackoutAccessRow()
        rainbowAppleMenuBarController.setEnabled(
            running && defaults.bool(forKey: RainbowAppleMenuBarController.preferenceKey)
        )
        menuBarHoverMenusRowView?.setOn(menuBarHoverMenusController.isEnabled)

        if running {
            if defaults.bool(forKey: MutedVolumeMenuBarController.preferenceKey) {
                let accepted = mutedVolumeMenuBarController.setEnabled(true)
                mutedVolumeMenuBarRow?.setOn(accepted)
            }
            if defaults.bool(forKey: FullscreenVideoKeyboardLightController.preferenceKey) {
                fullscreenVideoKeyboardLightController.setEnabled(true)
            }
        } else {
            mutedVolumeMenuBarController.stop()
            fullscreenVideoKeyboardLightController.stop()
        }
    }

    /// The menu bar icon dims while DockAway is paused.
    private func updateStatusItemPausedLook() {
        statusItem?.button?.appearsDisabled = !dockAwayEnabled
    }

    private func updateDockAwayMenuState() {
        refreshDesktopTiles()
        dockAwayStatusView?.update(
            active: statusAppearsActive,
            status: activeStatusText,
            desktopStatus: desktopMenuStatus,
            activeTitle: activeStatusTitle,
            inactiveTitle: inactiveStatusTitle,
            inactiveDetail: dockAwayEnabled
                ? automaticSuspensionDetail
                : "App: ?",
            inactiveActionTitle: permissionRecoveryRequired
                && dockAwayEnabled
                ? permissionActionTitle
                : (permissionSetupInProgress && dockAwayEnabled ? "Show Setup" : "Resume DockAway"),
            warning: dockShortcutWarningVisible || multitouchWarningVisible,
            warningTitle: dockShortcutWarningVisible ? "Dock Shortcut Required" : "No Multitouch Support:",
            warningDetail: dockShortcutWarningVisible ? (dockShortcutWarning ?? "") : "4-finger gestures off",
            warningActionTitle: dockShortcutWarningVisible ? "Open Keyboard Settings" : "Retry Gesture Support"
        )
        dockAwayStatusView?.pauseResumeButton.isEnabled = !dockSettingsRestartInProgress
        fitStatusHeader()
    }

    /// The header loses its third line on a desktop, and its menu item the height.
    private func fitStatusHeader() {
        guard let statusView = dockAwayStatusView, let container = statusView.superview else { return }
        let height = Self.statusHeaderHeight - statusView.hiddenLineHeight
        guard abs(container.frame.height - height) > 0.5 else { return }
        container.setFrameSize(NSSize(width: container.frame.width, height: height))
        if let item = container.enclosingMenuItem { item.menu?.itemChanged(item) }
    }
    private static let statusHeaderHeight: CGFloat = 56

    private func desktopTileIcon(for app: NSRunningApplication) -> NSImage? {
        let cacheKey = (app.bundleURL?.path ?? "pid:\(app.processIdentifier)") as NSString
        if let cached = desktopTileIconCache.object(forKey: cacheKey) { return cached }
        guard let image = drawDesktopTileIcon(for: app) else { return nil }
        desktopTileIconCache.setObject(image, forKey: cacheKey)
        return image
    }

    private func drawDesktopTileIcon(for app: NSRunningApplication) -> NSImage? {
        // Use the bundle's Finder icon, then flatten its representations once
        // before miniature drawing. Avoid scaling a live application icon surface.
        guard let source = app.bundleURL.map({ NSWorkspace.shared.icon(forFile: $0.path) }) ?? app.icon,
              let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: 64, height: 64).fill(using: .copy)
        source.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64), from: .zero,
                    operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: 32, height: 32))
        image.addRepresentation(bitmap)
        image.isTemplate = false
        return image
    }

    /// One icon per app with a window on a desktop, sorted by name, as
    /// Desktop Manager's tiles show them.
    private func desktopApplicationIcons(for pids: [Int32],
                                         applications: [Int32: NSRunningApplication]? = nil) -> [DesktopApplicationIcon] {
        var seen = Set<String>()
        return pids.compactMap { pid -> DesktopApplicationIcon? in
            guard let app = applications?[pid] ?? NSRunningApplication(processIdentifier: pid),
                  app.activationPolicy == .regular,
                  let image = desktopTileIcon(for: app) else { return nil }
            let identity = app.bundleIdentifier ?? app.bundleURL?.path ?? "pid:\(pid)"
            guard seen.insert(identity).inserted else { return nil }
            return DesktopApplicationIcon(name: app.localizedName ?? "App", image: image,
                                          bundleIdentifier: app.bundleIdentifier, processIdentifier: pid)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Looks up one desktop's apps off the main thread, for the desktop-change pill.
    private func fetchDesktopApplicationIcons(for spaceID: UInt64,
                                              completion: @escaping @MainActor ([DesktopChangeAppIcon]) -> Void) {
        Task { [weak self] in
            let pids: [Int32] = await Task.detached(priority: .userInitiated) {
                DockAwayCopyDesktopApplicationPIDs([NSNumber(value: spaceID)])?[NSNumber(value: spaceID)]?
                    .map(\.int32Value) ?? []
            }.value
            guard let self else { return }
            let icons = self.desktopApplicationIcons(for: pids).compactMap { icon in
                icon.processIdentifier.map {
                    DesktopChangeAppIcon(image: icon.image, processIdentifier: $0, name: icon.name)
                }
            }
            // The desktop's apps come front to back, so the first with an icon
            // owns its frontmost window: the app in front when you're there.
            let current = pids.first { pid in icons.contains { $0.processIdentifier == pid } }
            completion(DesktopChangeTooltip.leadingWithCurrentApp(icons, current: current))
        }
    }

    /// Brings forward an app picked in the desktop-change pill, with its
    /// window on the desktop showing in front, rather than letting macOS
    /// switch to another desktop where it also has one.
    private func focusApplicationFromPill(_ processIdentifier: pid_t) {
        guard let app = NSRunningApplication(processIdentifier: processIdentifier), !app.isTerminated else { return }
        let onScreen = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []).filter {
                ($0[kCGWindowOwnerPID as String] as? pid_t) == processIdentifier
                    && ($0[kCGWindowLayer as String] as? Int) == 0
            }.compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
        let element = AXUIElementCreateApplication(processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.2)
        let windows = element.elements(kAXWindowsAttribute) ?? []
        // Front to back, so it's the window last used on this desktop.
        let window = onScreen.lazy.compactMap { id in windows.first { $0.windowID == id } }.first
        if let window {
            _ = AXUIElementSetAttributeValue(element, kAXFocusedWindowAttribute as CFString, window)
            _ = AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        _ = app.activate(options: [])
        if let window { _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString) }
    }

    private func desktopApplicationSpaceIDs() -> [UInt64] {
        desktopDisplaySections.flatMap { section in
            let snapshot = section.snapshot
            let fullscreenContentIDs = snapshot.fullscreenSpaceIDs.flatMap {
                snapshot.fullscreenContentSpaceIDs[$0] ?? []
            }
            return snapshot.desktopIDs + snapshot.fullscreenSpaceIDs + fullscreenContentIDs
        }
    }

    private func stopDesktopIconRefresh() {
        desktopIconRefreshGeneration &+= 1
        desktopIconRefreshTimer?.invalidate()
        desktopIconRefreshTimer = nil
    }

    private func beginDesktopIconRefresh() {
        stopDesktopIconRefresh()
        guard isDesktopManagerEnabled else { return }
        let generation = desktopIconRefreshGeneration

        func scheduleNextScan() {
            desktopIconRefreshTimer?.invalidate()
            let timer = Timer(timeInterval: 2.0, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.isQuitting,
                          self.desktopIconRefreshGeneration == generation,
                          self.isDesktopManagerEnabled else { return }
                    self.desktopIconRefreshTimer = nil
                    performScan()
                }
            }
            RunLoop.main.add(timer, forMode: .default)
            RunLoop.main.add(timer, forMode: .eventTracking)
            desktopIconRefreshTimer = timer
        }

        func performScan() {
            guard !isQuitting,
                  desktopIconRefreshGeneration == generation,
                  isDesktopManagerEnabled else { return }
            let ids = desktopApplicationSpaceIDs()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let owners: [UInt64: [Int32]]? = {
                    guard let raw = DockAwayCopyDesktopApplicationPIDs(ids.map { NSNumber(value: $0) }) else { return nil }
                    return Dictionary(uniqueKeysWithValues: raw.map { ($0.key.uint64Value, $0.value.map(\.int32Value)) })
                }()
                RunLoop.main.perform(inModes: [.default, .eventTracking]) {
                    MainActor.assumeIsolated {
                        guard let self, !self.isQuitting,
                              self.desktopIconRefreshGeneration == generation,
                              self.isDesktopManagerEnabled else { return }
                        if let owners, self.desktopApplicationSpaceIDs() == ids {
                            var icons: [UInt64: [DesktopApplicationIcon]] = [:]
                            var appCache: [Int32: NSRunningApplication] = [:]
                            for pid in Set(owners.values.flatMap { $0 }) {
                                if let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular {
                                    appCache[pid] = app
                                }
                            }
                            for (sid, pids) in owners {
                                icons[sid] = self.desktopApplicationIcons(for: pids, applications: appCache)
                            }
                            if self.desktopTilesView?.hasActiveDesktopGesture != true {
                                self.desktopTilesView?.updateApplicationIcons(icons)
                            }
                        }
                        scheduleNextScan()
                    }
                }
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }

        performScan()
    }

    private func refreshDesktopTiles() {
        dockWatcher?.invalidateDesktopSelectionCache()
        let displayID = statusItem.button?.window?.screen?.displayID ?? CGMainDisplayID()
        desktopTileSnapshot = dockWatcher?.desktopSelection(on: displayID)
        let screens = NSScreen.screens.sorted { lhs, rhs in
            func priority(_ screen: NSScreen) -> Int {
                let id = screen.displayID ?? 0
                return id == CGMainDisplayID() ? 0 : (CGDisplayIsBuiltin(id) != 0 ? 1 : 2)
            }
            if priority(lhs) != priority(rhs) { return priority(lhs) < priority(rhs) }
            return lhs.frame.minX == rhs.frame.minX ? lhs.frame.minY < rhs.frame.minY : lhs.frame.minX < rhs.frame.minX
        }
        let previousSpaceByDisplay = Dictionary(
            uniqueKeysWithValues: desktopDisplaySections.map { ($0.snapshot.displayID, $0.snapshot.currentID) }
        )
        var seenSpaces = Set<UInt64>()
        desktopDisplaySections = screens.enumerated().compactMap { index, screen in
            guard let id = screen.displayID,
                  let snapshot = dockWatcher?.desktopSelection(on: id),
                  !snapshot.desktopIDs.isEmpty,
                  seenSpaces.isDisjoint(with: snapshot.desktopIDs) else { return nil }
            seenSpaces.formUnion(snapshot.desktopIDs)
            let prefix = id == CGMainDisplayID() ? "Main" : "Display \(index + 1)"
            let rawName = screen.localizedName
            let screenName: String
            if CGDisplayIsBuiltin(id) != 0, rawName.contains("Built-in") {
                screenName = "Built-in Display"
            } else {
                screenName = rawName.replacingOccurrences(of: "Built-in Retina Display", with: "Built-in Display")
            }
            return DesktopDisplaySection(name: "\(prefix): \(screenName)", snapshot: snapshot)
        }
        if screens.count > 1, desktopDisplaySections.count == 1,
           !NSScreen.screensHaveSeparateSpaces, let shared = desktopDisplaySections.first {
            desktopDisplaySections = [DesktopDisplaySection(name: "All Displays", snapshot: shared.snapshot)]
        }
        let pointer = CGEvent(source: nil)?.location
        let activeDisplayID = desktopDisplaySections.first { section in
            pointer.map { CGDisplayBounds(section.snapshot.displayID).contains($0) } ?? false
        }?.snapshot.displayID ?? displayID
        let destinations = desktopDisplaySections.compactMap { section in
            Self.desktopChangeDestination(section.snapshot, spaceID: section.snapshot.currentID,
                                          displayName: section.name)
        }
        let directions = Dictionary(uniqueKeysWithValues: desktopDisplaySections.map { section in
            (
                section.snapshot.displayID,
                DesktopChangeDirection.between(
                    previous: previousSpaceByDisplay[section.snapshot.displayID],
                    current: section.snapshot.currentID,
                    in: section.snapshot.orderedSpaceIDs
                )
            )
        })
        desktopChangeTooltip.update(
            destinations,
            preferredDisplayID: activeDisplayID,
            directions: directions
        ) { [weak self] in
            self?.desktopChangePillCanPresent() ?? false
        }
        if let current = destinations.first(where: { $0.displayID == activeDisplayID }) ?? destinations.first {
            desktopChangeTooltip.prepare(for: current)
        }
        if !statusMenuIsOpen {
            prefetchDesktopSwipeIcons()
        }
        recordDisplayUsage(activeDisplayID)
        let keys = desktopDisplaySections.map { indicatorDisplayKey($0.snapshot.displayID) }
        let order = DisplayListOrder.current.indices(keys: keys, active: indicatorDisplayKey(activeDisplayID),
            recent: UserDefaults.standard.stringArray(forKey: DisplayListOrder.historyKey) ?? [])
        let orderedSections = order.map { desktopDisplaySections[$0] }
        if isDesktopManagerEnabled, statusMenuIsOpen || desktopTilesView?.isAnimatingVisibility == true {
            if desktopTilesView?.hasActiveDesktopGesture != true {
                desktopTilesView?.update(orderedSections, showLabels: screens.count > 1,
                    enabled: !desktopSwitcher.isSwitching && !desktopCreationInProgress,
                    canAdd: canCreateDesktop,
                    canClose: canRemoveRegularDesktop,
                    canReorder: canReorderDesktop,
                    maxDesktopsPerDisplay: DockAwayDesktopCreationAvailable() ? nil : MissionControlSpaceAutomation.maxRegularDesktopsPerDisplay,
                    maxColumns: DockAwayDesktopCreationAvailable() ? 5 : 4,
                    activeDisplayID: activeDisplayID)
            }
        }
        configureDisplayAccentTracking()
        let isCollapsing = desktopTilesView?.isAnimatingVisibility == true && !isDesktopManagerEnabled
        let shouldHideTiles = (!isDesktopManagerEnabled && !isCollapsing) || desktopDisplaySections.isEmpty
        if desktopTilesMenuItem?.isHidden != shouldHideTiles {
            desktopTilesMenuItem?.isHidden = shouldHideTiles
        }
        updateMenuBarDesktopBadge()
    }

    private static func desktopChangeDestination(_ snapshot: DesktopSelectionSnapshot, spaceID: UInt64,
                                                 displayName: String) -> DesktopChangeDestination? {
        if let index = snapshot.desktopIDs.firstIndex(of: spaceID) {
            return DesktopChangeDestination(displayID: snapshot.displayID, spaceID: spaceID,
                title: "Desktop \(index + 1) of \(snapshot.desktopIDs.count)",
                displayName: displayName, isFullscreen: false)
        }
        guard snapshot.fullscreenSpaceIDs.contains(spaceID) else { return nil }
        return DesktopChangeDestination(displayID: snapshot.displayID, spaceID: spaceID,
            title: snapshot.fullscreenApplicationNames[spaceID] ?? "Fullscreen",
            displayName: displayName, isFullscreen: true)
    }

    private func desktopChangePillCanPresent() -> Bool {
        !isQuitting && monitoringShouldRun && !statusMenuIsOpen
            && !permissionSetupInProgress && startedPopover == nil
            && dockWatcher?.isMissionControlActive != true
            && dockWatcher?.suppressMissionControlAssistants != true
            && !desktopSwitcher.isSwitching
            && !desktopCreationInProgress
    }

    private var canCreateDesktop: Bool {
        DockAwayDesktopCreationAvailable() || MissionControlSpaceAutomation.isAvailable
    }

    private var canRemoveRegularDesktop: Bool {
        DockAwayDesktopRemovalAvailable() || MissionControlSpaceAutomation.isAvailable
    }

    private var canReorderDesktop: Bool {
        DockAwayDesktopReorderingAvailable() || MissionControlSpaceAutomation.isAvailable
    }

    private var usesMissionControlSpaceAutomation: Bool {
        !DockAwayBridgedSpaceOperationsAvailable() && MissionControlSpaceAutomation.isAvailable
    }

    /// The desktops of the display a swipe moves.
    private func desktopSwipeDesktops() -> DesktopSelectionSnapshot? {
        let pointer = CGEvent(source: nil)?.location
        guard let section = desktopDisplaySections.first(where: { section in
                  pointer.map { CGDisplayBounds(section.snapshot.displayID).contains($0) } ?? false
              }) ?? (desktopDisplaySections.count == 1 ? desktopDisplaySections.first : nil) else { return nil }
        return dockWatcher?.desktopSelection(on: section.snapshot.displayID)
    }

    /// Looks up the app icons of the desktops either side, after each change
    /// and as a swipe starts, so the pill shows them the moment it arrives.
    private func prefetchDesktopSwipeIcons() {
        guard UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
              DesktopChangeTooltip.showsAppIcons, let desktops = desktopSwipeDesktops() else { return }
        desktopChangeTooltip.prefetchAppIcons(for: [true, false].compactMap {
            DesktopSwipePreview.adjacentSpace(in: desktops.orderedSpaceIDs, from: desktops.currentID, forward: $0)
        })
    }

    private func refreshDesktopBoundarySwipeObserver() {
        let pillEnabled = UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey)
        let shouldWatch = dockAwayEnabled
            && automaticSuspensionReasons.isEmpty
            && accessibilityAccessGranted
            && inputMonitoringAccessGranted
            && pillEnabled
        multitouch.setWatchesHorizontalSwipe(shouldWatch)
        guard shouldWatch else {
            stopDesktopBoundarySwipeObserver()
            return
        }
        guard dockSwipeEventTap == nil else { return }
        dockSwipeEventTap = EventTap(
            events: [],
            rawEventTypes: [DesktopSwipePreview.dockSwipeEventType],
            options: .listenOnly
        ) { [weak self] type, event in
            guard let self else { return false }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                self.dockSwipeStartSnapshot = nil
                self.dockSwipeHandledForCurrentGesture = false
                self.desktopChangeTooltip.desktopDockSwipeChanged(active: false)
                return false
            }
            guard let subtypeField = CGEventField(rawValue: 110),
                  let motionField = CGEventField(rawValue: 123),
                  let progressField = CGEventField(rawValue: 124),
                  let phaseField = CGEventField(rawValue: 132),
                  let signal = DesktopSwipePreview.dockSwipeSignal(
                      eventTypeRaw: type.rawValue,
                      userData: event.getIntegerValueField(.eventSourceUserData),
                      subtype: event.getIntegerValueField(subtypeField),
                      motion: event.getIntegerValueField(motionField),
                      progress: event.getDoubleValueField(progressField),
                      phase: event.getIntegerValueField(phaseField),
                      ignoredEventTag: DesktopSwitcher.eventTag
                  ) else { return false }
            switch signal {
            case .began:
                self.dockSwipeHandledForCurrentGesture = false
                self.dockSwipeStartSnapshot = self.desktopSwipeStartSnapshot
                    ?? self.captureLiveSwipeStartSnapshot(prefetchBoundaryCurrent: true)
                self.desktopChangeTooltip.desktopDockSwipeChanged(active: true)
            case .horizontal(let forward, let ended):
                let startSnapshot = self.desktopSwipeStartSnapshot ?? self.dockSwipeStartSnapshot
                if !ended {
                    self.desktopChangeTooltip.desktopDockSwipeChanged(active: true)
                    let isBoundary = startSnapshot.map {
                        DesktopSwipePreview.isBoundarySwipe(
                            in: $0.orderedSpaceIDs,
                            from: $0.currentID,
                            forward: forward
                        )
                    } ?? false
                    if !isBoundary {
                        self.desktopChangeTooltip.desktopHorizontalSwipeStarted()
                    }
                }
                if !self.dockSwipeHandledForCurrentGesture && !self.desktopBoundarySwipeHandledForCurrentGesture {
                    self.dockSwipeHandledForCurrentGesture = true
                    self.handleDesktopBoundarySwipe(
                        forward: forward,
                        startSnapshot: startSnapshot
                    )
                }
                if ended {
                    self.dockSwipeStartSnapshot = nil
                    self.dockSwipeHandledForCurrentGesture = false
                    self.desktopChangeTooltip.desktopDockSwipeChanged(active: false)
                }
            case .ended:
                self.dockSwipeStartSnapshot = nil
                self.dockSwipeHandledForCurrentGesture = false
                self.desktopChangeTooltip.desktopDockSwipeChanged(active: false)
            }
            return false
        }
    }

    private func stopDesktopBoundarySwipeObserver() {
        dockSwipeEventTap?.invalidate()
        dockSwipeEventTap = nil
        desktopSwipeStartSnapshot = nil
        desktopBoundarySwipeHandledForCurrentGesture = false
        dockSwipeStartSnapshot = nil
        dockSwipeHandledForCurrentGesture = false
        desktopChangeTooltip.desktopDockSwipeChanged(active: false)
    }

    private func captureLiveSwipeStartSnapshot(prefetchBoundaryCurrent: Bool) -> DesktopSelectionSnapshot? {
        guard let dockWatcher else { return nil }
        let displayID = liveDisplayIDUnderPointer()
        dockWatcher.invalidateDesktopSelectionCache()
        guard let snapshot = dockWatcher.desktopSelection(on: displayID) else { return nil }
        if prefetchBoundaryCurrent,
           UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
           DesktopChangeTooltip.showsAppIcons {
            var spaceIDs = [true, false].compactMap {
                DesktopSwipePreview.adjacentSpace(in: snapshot.orderedSpaceIDs, from: snapshot.currentID, forward: $0)
            }
            if DesktopSwipePreview.isAtAnyBoundary(in: snapshot.orderedSpaceIDs, current: snapshot.currentID) {
                spaceIDs.append(snapshot.currentID)
            }
            desktopChangeTooltip.prefetchAppIcons(for: spaceIDs)
        }
        return snapshot
    }

    private func handleDesktopBoundarySwipe(forward: Bool, startSnapshot: DesktopSelectionSnapshot?) {
        guard UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
              desktopChangePillCanPresent(),
              let dockWatcher else { return }
        let displayID = startSnapshot?.displayID ?? liveDisplayIDUnderPointer()
        dockWatcher.invalidateDesktopSelectionCache()
        guard let liveSnapshot = dockWatcher.desktopSelection(on: displayID) else { return }
        if let startSnapshot, startSnapshot.displayID == liveSnapshot.displayID {
            guard DesktopSwipePreview.isBoundarySwipe(
                in: startSnapshot.orderedSpaceIDs,
                from: startSnapshot.currentID,
                forward: forward
            ) else { return }
            guard liveSnapshot.currentID == startSnapshot.currentID else { return }
        }
        guard DesktopSwipePreview.isBoundarySwipe(
            in: liveSnapshot.orderedSpaceIDs,
            from: liveSnapshot.currentID,
            forward: forward
        ) else { return }
        desktopBoundarySwipeHandledForCurrentGesture = true
        dockSwipeHandledForCurrentGesture = true
        presentBoundaryDesktopPill(for: liveSnapshot, forward: forward)
    }

    private func desktopChangeDestinationForSnapshot(_ snapshot: DesktopSelectionSnapshot) -> DesktopChangeDestination? {
        let displayName: String
        if let section = desktopDisplaySections.first(where: { $0.snapshot.displayID == snapshot.displayID }) {
            displayName = section.name
        } else if NSScreen.screens.count > 1, !NSScreen.screensHaveSeparateSpaces {
            displayName = "All Displays"
        } else if let screen = NSScreen.screen(withDisplayID: snapshot.displayID) {
            let prefix = snapshot.displayID == CGMainDisplayID() ? "Main" : "Display"
            let rawName = screen.localizedName
            let screenName = CGDisplayIsBuiltin(snapshot.displayID) != 0 && rawName.contains("Built-in")
                ? "Built-in Display"
                : rawName.replacingOccurrences(of: "Built-in Retina Display", with: "Built-in Display")
            displayName = "\(prefix): \(screenName)"
        } else {
            displayName = "Main: Display"
        }
        return Self.desktopChangeDestination(snapshot, spaceID: snapshot.currentID, displayName: displayName)
    }

    private func presentBoundaryDesktopPill(for snapshot: DesktopSelectionSnapshot, forward: Bool) {
        guard UserDefaults.standard.bool(forKey: DesktopChangeTooltip.preferenceKey),
              desktopChangePillCanPresent(),
              let destination = desktopChangeDestinationForSnapshot(snapshot) else { return }
        desktopChangeTooltip.showCurrent(
            destination,
            direction: forward ? .forward : .backward,
            isBoundaryBounce: true
        ) { [weak self] in
            self?.desktopChangePillCanPresent() ?? false
        }
    }

    #if DEBUG
    /// Debug builds only: replays a trackpad swipe's sequence on request, to
    /// watch the pill without a trackpad. Fingers touch down, and a moment
    /// later the desktop slides with the system's own shortcut.
    /// Post the distributed notification "AK.DockAway.debug.desktopSwipe"
    /// with "next" or "previous" as its object.
    private func observeDebugDesktopSwipes() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AK.DockAway.debug.desktopSwipe"), object: nil, queue: .main
        ) { [weak self] notification in
            let towardNext = (notification.object as? String) != "previous"
            MainActor.assumeIsolated {
                guard let self else { return }
                self.prefetchDesktopSwipeIcons()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    guard let shortcut = DesktopNavigationShortcut.current(right: towardNext),
                          let (down, up) = DesktopNavigationInput.events(for: shortcut, releaseFlags: []) else { return }
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                }
            }
        }
    }
    #endif

    private func reorderDesktop(_ source: UInt64, onto target: UInt64, after: Bool = false) {
        desktopInteractionTrace("reorder requested")
        guard isDesktopManagerEnabled, !desktopCreationInProgress, !desktopSwitcher.isSwitching,
              canReorderDesktop,
              let before = desktopDisplaySections.first(where: { $0.snapshot.managerSpaceIDs.contains(source) })?.snapshot,
              let destination = desktopDisplaySections.first(where: { $0.snapshot.managerSpaceIDs.contains(target) })?.snapshot else { return }
        dockWatcher?.invalidateDesktopSelectionCache()
        guard dockWatcher?.desktopSelection(on: before.displayID)?.orderedSpaceIDs == before.orderedSpaceIDs else { return }
        let crossesDisplays = before.displayID != destination.displayID
        let movesLastRegularDesktop = before.desktopIDs.contains(source) && before.desktopIDs.count <= 1
        guard !crossesDisplays || !movesLastRegularDesktop,
              dockWatcher?.desktopSelection(on: destination.displayID)?.orderedSpaceIDs == destination.orderedSpaceIDs else { return }
        let expected: [UInt64]
        var expectedDestination = destination.orderedSpaceIDs
        if crossesDisplays {
            guard let insertion = expectedDestination.firstIndex(of: target) else { return }
            expected = before.orderedSpaceIDs.filter { $0 != source }
            expectedDestination.insert(source, at: insertion + (after ? 1 : 0))
        } else {
            guard let order = before.reorderedSpaceIDs(moving: source, onto: target) else { return }
            expected = order
        }
        let useMissionControlFallback = !DockAwayDesktopReorderingAvailable()
        let shouldRestoreMenu = useMissionControlFallback && statusMenuIsOpen
        let hadKeyboardFocus = desktopTilesView?.currentKeyboardTarget != nil
        if statusMenuIsOpen { pendingDisplayLayoutRefresh = true }
        desktopCreationInProgress = true
        refreshDesktopTiles()
        if useMissionControlFallback {
            settingsMenuPreviousApplication = nil
            statusItem.menu?.cancelTracking()
            dockWatcher?.suppressMissionControlAssistants = true
        }
        Task { [weak self] in
            if useMissionControlFallback {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            let sent = await Task.detached(priority: .userInitiated) {
                if useMissionControlFallback {
                    return MissionControlSpaceAutomation.reorderDesktop(
                        source: source,
                        sourceDisplayID: before.displayID,
                        target: target,
                        targetDisplayID: destination.displayID,
                        after: after,
                        expectedSourceOrder: expected,
                        expectedDestinationOrder: crossesDisplays ? expectedDestination : nil
                    )
                }
                return after ? DockAwayAppendDesktop(source, target) : DockAwayReorderDesktop(source, target)
            }.value
            guard let self, !self.isQuitting else { return }
            if useMissionControlFallback {
                try? await Task.sleep(nanoseconds: 120_000_000)
                self.dockWatcher?.suppressMissionControlAssistants = false
            }
            var confirmed = false
            if sent {
                for _ in 0..<20 {
                    self.dockWatcher?.invalidateDesktopSelectionCache()
                    if self.dockWatcher?.desktopSelection(on: before.displayID)?.orderedSpaceIDs == expected,
                       !crossesDisplays || self.dockWatcher?.desktopSelection(on: destination.displayID)?.orderedSpaceIDs == expectedDestination {
                        confirmed = true
                        break
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            self.desktopCreationInProgress = false
            desktopInteractionTrace("reorder finished confirmed=\(confirmed)")
            self.dockWatcher?.refreshStatus()
            self.updateDockAwayMenuState()
            if !confirmed {
                self.statusItem.menu?.cancelTracking()
                let alert = NSAlert()
                alert.messageText = crossesDisplays ? "Desktop move wasn't confirmed" : "Desktop reorder wasn't confirmed"
                alert.informativeText = "macOS did not confirm the requested order. Check Mission Control before trying again. No automatic retries were made."
                alert.runModal()
            } else if shouldRestoreMenu {
                if hadKeyboardFocus {
                    self.pendingRestoredKeyboardSpaceID = source
                }
                self.restoreMenuAfterDesktopRemoval(true)
            }
        }
    }

    #if DEBUG
    /// Logs where the display is for a few seconds after a Desktop Manager
    /// jump, and every app activation meanwhile, to catch a slide back.
    private func traceDesktopArrival(_ target: UInt64, on display: CGDirectDisplayID, activatedWindow: Bool) {
        let frontmost = NSWorkspace.shared.frontmostApplication?.localizedName ?? "none"
        dockAwayDebugLog("Desktop arrival: target \(target), activated a window there: \(activatedWindow), frontmost \(frontmost)")
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.localizedName ?? "?"
            MainActor.assumeIsolated {
                let current = self?.dockWatcher?.desktopSelection(on: display)?.currentID ?? 0
                dockAwayDebugLog("Desktop arrival: \(app) activated, current desktop \(current)")
            }
        }
        for delay in [0.3, 1.0, 2.0, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                let current = self?.dockWatcher?.desktopSelection(on: display)?.currentID ?? 0
                dockAwayDebugLog("Desktop arrival: after \(delay) s current desktop \(current)\(current == target ? "" : " (NOT the target)")")
                if delay == 4.0 {
                    NSWorkspace.shared.notificationCenter.removeObserver(observer)
                }
            }
        }
    }
    #endif

    private func selectDesktop(_ identifier: UInt64) {
        guard isDesktopManagerEnabled, !desktopCreationInProgress else { return }
        guard let initial = desktopDisplaySections.first(where: {
            $0.snapshot.managerSpaceIDs.contains(identifier)
        })?.snapshot else { return }
        let pointerAtSelection = CGEvent(source: nil)?.location
        let crossesDisplays = pointerAtSelection.map { !CGDisplayBounds(initial.displayID).contains($0) }
            ?? (initial.displayID != desktopTileSnapshot?.displayID)
        if initial.currentID == identifier && !crossesDisplays {
            statusItem.menu?.cancelTracking()
            return
        }
        let shouldMoveCursor = crossesDisplays && (UserDefaults.standard.object(forKey: "moveCursorToSelectedDisplay") as? Bool ?? true)
        let bridgedAvailable = DockAwayBridgedSpaceOperationsAvailable()
        let instantSwipeAvailable = !bridgedAvailable && DockAwayInstantSwipeGestureAvailable()
        if !bridgedAvailable,
           crossesDisplays,
           shouldMoveCursor,
           CGDisplayIsActive(initial.displayID) != 0,
           NSEvent.pressedMouseButtons == 0 {
            let currentPointer = CGEvent(source: nil)?.location
            let bounds = CGDisplayBounds(initial.displayID)
            if currentPointer == nil || !bounds.contains(currentPointer!) {
                let targetPoint = CGPoint(x: bounds.midX, y: bounds.midY)
                if CGWarpMouseCursorPosition(targetPoint) == .success, let currentPointer {
                    DockStuckHoverController.shared.clearDockHoverAfterWarpIfNeeded(
                        from: currentPointer,
                        to: targetPoint
                    )
                }
            }
        }
        // Prevent menuDidClose from reactivating the previous application on the old desktop,
        // which triggers an incomplete macOS slide animation back to the origin space.
        let shouldRestoreMenu = statusMenuIsOpen && keepMenuOpenOnDesktopSwitch
        settingsMenuPreviousApplication = nil
        focusOnHoverController.beginSpaceTransition()
        statusItem.menu?.cancelTracking()
        desktopSwitcher.switchTo(identifier, initial: initial,
            forceDirectJump: bridgedAvailable,
            allowDirectJump: bridgedAvailable,
            canUseDirectDesktopShortcut: desktopDisplaySections.count == 1,
            snapshot: { [weak self] in
            guard let self, !self.isQuitting else { return nil }
            self.dockWatcher?.invalidateDesktopSelectionCache()
            return self.dockWatcher?.desktopSelection(on: initial.displayID)
        }, teleport: { target, current in
            await Task.detached(priority: .userInitiated) {
                DockAwayJumpToDesktop(target, current)
            }.value
        }, instantSwipe: instantSwipeAvailable ? { moveRight in
            await Task.detached(priority: .userInitiated) {
                DockAwayPostInstantSpaceSwipe(moveRight, DesktopSwitcher.eventTag)
            }.value
        } : nil, missionControlFallback: (!bridgedAvailable && MissionControlSpaceAutomation.isAvailable) ? { [weak self] target in
            guard let self, !self.isQuitting else { return false }
            self.dockWatcher?.suppressMissionControlAssistants = true
            let switched = await Task.detached(priority: .userInitiated) {
                MissionControlSpaceAutomation.switchToSpace(target, on: initial.displayID)
            }.value
            try? await Task.sleep(nanoseconds: 120_000_000)
            self.dockWatcher?.suppressMissionControlAssistants = false
            return switched
        } : nil, completion: { [weak self] outcome in
            guard let self else { return }
            if outcome == .arrived {
                if shouldMoveCursor,
                   CGDisplayIsActive(initial.displayID) != 0,
                   NSEvent.pressedMouseButtons == 0 {
                    let currentPointer = CGEvent(source: nil)?.location
                    let bounds = CGDisplayBounds(initial.displayID)
                    if currentPointer == nil || !bounds.contains(currentPointer!) {
                        let targetPoint = CGPoint(x: bounds.midX, y: bounds.midY)
                        if CGWarpMouseCursorPosition(targetPoint) == .success, let currentPointer {
                            DockStuckHoverController.shared.clearDockHoverAfterWarpIfNeeded(
                                from: currentPointer,
                                to: targetPoint
                            )
                        }
                    }
                }
                // An empty desktop keeps the current app in front, as a
                // native switch does; activating Finder would slide back.
                if bridgedAvailable {
                    #if DEBUG
                    let activated = DockAwayActivateSpaceWindow(identifier)
                    self.traceDesktopArrival(identifier, on: initial.displayID, activatedWindow: activated)
                    #else
                    _ = DockAwayActivateSpaceWindow(identifier)
                    #endif
                }
            }
            self.dockWatcher?.refreshStatus()
            self.refreshDesktopTiles()
            WindowSnapshotHub.shared.noteActivity(burstDuration: 1.0, immediate: true)
            if outcome == .arrived, shouldRestoreMenu {
                self.pendingRestoredKeyboardSpaceID = identifier
                self.restoreMenuAfterDesktopRemoval(true, initialDelay: (bridgedAvailable || instantSwipeAvailable) ? 0.06 : 0.15)
            } else if case .failed(let message) = outcome {
                let alert = NSAlert()
                alert.messageText = "Desktop switching stopped"
                alert.informativeText = message
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        })
    }

    private func liveDisplayIDUnderPointer() -> CGDirectDisplayID {
        if let point = CGEvent(source: nil)?.location,
           let screen = NSScreen.screens.first(where: { screen in
               guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                   return false
               }
               return CGDisplayBounds(CGDirectDisplayID(id.uint32Value)).contains(point)
           }),
           let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            return CGDirectDisplayID(id.uint32Value)
        }
        return pointerDisplayID() ?? CGMainDisplayID()
    }

    private func switchAdjacentDesktopFromRightOptionArrow(_ direction: RightOptionArrowSpaceSwitchDecision.Direction) {
        guard !isQuitting,
              dockAwayEnabled,
              automaticSuspensionReasons.isEmpty,
              KeyboardNavigationPreferences.isEnabled,
              KeyboardNavigationPreferences.isRightHandEnabled,
              KeyboardNavigationPreferences.isRightOptionArrowSwitchEnabled,
              let dockWatcher else { return }

        let displayID = liveDisplayIDUnderPointer()
        dockWatcher.invalidateDesktopSelectionCache()
        guard let snapshot = dockWatcher.desktopSelection(on: displayID),
              let currentIndex = snapshot.orderedSpaceIDs.firstIndex(of: snapshot.currentID) else { return }

        let targetIndex = currentIndex + (direction.moveRight ? 1 : -1)
        guard snapshot.orderedSpaceIDs.indices.contains(targetIndex) else {
            presentBoundaryDesktopPill(for: snapshot, forward: direction.moveRight)
            return
        }

        let targetSpaceID = snapshot.orderedSpaceIDs[targetIndex]
        let currentSpaceID = snapshot.currentID
        let bridgedAvailable = DockAwayBridgedSpaceOperationsAvailable()
        let instantSwipeAvailable = !bridgedAvailable && DockAwayInstantSwipeGestureAvailable()
        let moveRight = direction.moveRight

        focusOnHoverController.beginSpaceTransition()
        if bridgedAvailable {
            Task.detached(priority: .userInitiated) { [weak self] in
                let jumped = DockAwayJumpToDesktop(targetSpaceID, currentSpaceID)
                if jumped {
                    _ = DockAwayActivateSpaceWindow(targetSpaceID)
                }
                await MainActor.run { [weak self] in
                    guard let self, !self.isQuitting else { return }
                    self.dockWatcher?.invalidateDesktopSelectionCache()
                    self.dockWatcher?.refreshStatus()
                }
            }
        } else if instantSwipeAvailable {
            Task.detached(priority: .userInitiated) { [weak self] in
                _ = DockAwayPostInstantSpaceSwipe(moveRight, DesktopSwitcher.eventTag)
                try? await Task.sleep(nanoseconds: 120_000_000)
                await MainActor.run { [weak self] in
                    guard let self, !self.isQuitting else { return }
                    self.dockWatcher?.invalidateDesktopSelectionCache()
                    self.dockWatcher?.refreshStatus()
                }
            }
        } else if MissionControlSpaceAutomation.isAvailable {
            dockWatcher.suppressMissionControlAssistants = true
            Task { @MainActor [weak self] in
                let switched = await Task.detached(priority: .userInitiated) {
                    MissionControlSpaceAutomation.switchToSpace(targetSpaceID, on: displayID)
                }.value
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard let self else { return }
                self.dockWatcher?.suppressMissionControlAssistants = false
                if switched, !self.isQuitting {
                    self.dockWatcher?.invalidateDesktopSelectionCache()
                    self.dockWatcher?.refreshStatus()
                }
            }
        }
    }

    private func deleteCurrentDesktopFromRightOptionSlash() {
        guard !isQuitting,
              dockAwayEnabled,
              automaticSuspensionReasons.isEmpty,
              KeyboardNavigationPreferences.isEnabled,
              KeyboardNavigationPreferences.isRightHandEnabled,
              KeyboardNavigationPreferences.isRightOptionSlashDeleteEnabled,
              !desktopCreationInProgress,
              !desktopSwitcher.isSwitching,
              let dockWatcher else { return }

        let displayID = liveDisplayIDUnderPointer()
        dockWatcher.invalidateDesktopSelectionCache()
        guard let snapshot = dockWatcher.desktopSelection(on: displayID) else { return }
        _ = closeDesktop(
            snapshot.currentID,
            restoreMenu: false,
            allowWhenDesktopManagerDisabled: true,
            allowHeldOption: true
        )
    }

    private func restoreMenuAfterDesktopRemoval(_ requested: Bool, initialDelay: TimeInterval = 0.04) {
        guard requested else { return }
        desktopMenuRestoreGeneration &+= 1
        let generation = desktopMenuRestoreGeneration
        pendingDesktopMenuRestoreGeneration = generation
        attemptDesktopMenuRestore(generation: generation, attemptsRemaining: 25, delay: initialDelay)
    }

    private func attemptDesktopMenuRestore(generation: UInt, attemptsRemaining: Int, delay: TimeInterval = 0.04) {
        desktopMenuRestoreTimer?.invalidate()
        desktopMenuRestoreTimer = nil
        guard attemptsRemaining > 0 else {
            if pendingDesktopMenuRestoreGeneration == generation {
                dockAwayDebugLog("⚠️ Menu open retry exhausted without AppKit opening the status menu")
                pendingDesktopMenuRestoreGeneration = nil
                pendingRestoredKeyboardSpaceID = nil
            }
            return
        }
        // Run from CFRunLoop rather than DispatchQueue.main so opening NSMenu
        // never occupies the main dispatch queue during nested event tracking.
        let timer = Timer(timeInterval: max(0.001, delay), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.desktopMenuRestoreTimer = nil
                guard !self.isQuitting,
                      self.pendingDesktopMenuRestoreGeneration == generation,
                      self.statusItem?.menu != nil else { return }
                if self.statusMenuIsOpen {
                    self.attemptDesktopMenuRestore(
                        generation: generation,
                        attemptsRemaining: attemptsRemaining - 1
                    )
                    return
                }

                self.statusItem?.button?.performClick(nil)
                // menuWillOpen clears the token before native menu tracking begins.
                // Reaching here with the token intact means AppKit ignored the click.
                if self.pendingDesktopMenuRestoreGeneration == generation {
                    self.attemptDesktopMenuRestore(
                        generation: generation,
                        attemptsRemaining: attemptsRemaining - 1
                    )
                }
            }
        }
        RunLoop.main.add(timer, forMode: .default)
        RunLoop.main.add(timer, forMode: .eventTracking)
        desktopMenuRestoreTimer = timer
    }

    @discardableResult
    private func closeDesktop(
        _ identifier: UInt64,
        restoreMenu: Bool = false,
        didSwitchAway: Bool = false,
        allowWhenDesktopManagerDisabled: Bool = false,
        allowHeldOption: Bool = false
    ) -> Bool {
        guard (isDesktopManagerEnabled || allowWhenDesktopManagerDisabled), !desktopCreationInProgress, !desktopSwitcher.isSwitching else {
            restoreMenuAfterDesktopRemoval(restoreMenu)
            return false
        }
        dockWatcher?.invalidateDesktopSelectionCache()
        let display = desktopDisplaySections.first(where: {
            $0.snapshot.desktopIDs.contains(identifier) || $0.snapshot.fullscreenSpaceIDs.contains(identifier)
        })?.snapshot.displayID ?? NSScreen.screens.compactMap(\.displayID).first(where: { screenID in
            guard let snap = self.dockWatcher?.desktopSelection(on: screenID) else { return false }
            return snap.desktopIDs.contains(identifier) || snap.fullscreenSpaceIDs.contains(identifier)
        })
        guard let display, let before = dockWatcher?.desktopSelection(on: display) else {
            restoreMenuAfterDesktopRemoval(restoreMenu)
            return false
        }

        let isFullscreen = before.fullscreenSpaceIDs.contains(identifier)
        let isRegular = before.desktopIDs.contains(identifier)

        guard isFullscreen || (isRegular && before.desktopIDs.count > 1 && canRemoveRegularDesktop) else {
            restoreMenuAfterDesktopRemoval(restoreMenu)
            return false
        }

        if !isFullscreen && !DockAwayDesktopRemovalAvailable() {
            let hadKeyboardFocus = desktopTilesView?.currentKeyboardTarget != nil
            let shouldRestoreMenu = statusMenuIsOpen || restoreMenu
            let preferredExitSpaceID: UInt64
            let restoredFocusSpaceID: UInt64?
            if before.currentID == identifier,
               let index = before.desktopIDs.firstIndex(of: identifier) {
                let neighbor = before.desktopIDs[index + 1 < before.desktopIDs.count ? index + 1 : index - 1]
                preferredExitSpaceID = neighbor
                restoredFocusSpaceID = shouldRestoreMenu ? neighbor : nil
            } else {
                preferredExitSpaceID = before.currentID
                if shouldRestoreMenu && hadKeyboardFocus,
                   let index = before.managerSpaceIDs.firstIndex(of: identifier),
                   before.managerSpaceIDs.count > 1 {
                    let successorIndex = index + 1 < before.managerSpaceIDs.count ? index + 1 : index - 1
                    restoredFocusSpaceID = before.managerSpaceIDs[successorIndex]
                } else {
                    restoredFocusSpaceID = nil
                }
            }
            settingsMenuPreviousApplication = nil
            statusItem.menu?.cancelTracking()
            dockWatcher?.suppressMissionControlAssistants = true
            desktopCreationInProgress = true
            refreshDesktopTiles()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 50_000_000)
                let sent = await Task.detached(priority: .userInitiated) {
                    MissionControlSpaceAutomation.removeDesktop(
                        spaceID: identifier,
                        on: display,
                        preferredExitSpaceID: preferredExitSpaceID
                    )
                }.value
                guard let self, !self.isQuitting else { return }
                try? await Task.sleep(nanoseconds: 120_000_000)
                self.dockWatcher?.suppressMissionControlAssistants = false
                var confirmed = false
                if sent {
                    for _ in 0..<20 {
                        self.dockWatcher?.invalidateDesktopSelectionCache()
                        if let current = self.dockWatcher?.desktopSelection(on: display),
                           !current.orderedSpaceIDs.contains(identifier) {
                            confirmed = true
                            break
                        }
                        try? await Task.sleep(nanoseconds: 80_000_000)
                    }
                }
                self.desktopCreationInProgress = false
                self.dockWatcher?.refreshStatus()
                self.updateDockAwayMenuState()
                if !confirmed {
                    self.pendingRestoredKeyboardSpaceID = nil
                    self.cancelContinuousDelete()
                    self.statusItem.menu?.cancelTracking()
                    let alert = NSAlert()
                    alert.messageText = "Desktop removal wasn't confirmed"
                    alert.informativeText = "macOS did not confirm that the desktop was closed. Some windows may already have moved to another desktop. Check Mission Control before trying again."
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                } else {
                    if let restoredFocusSpaceID {
                        self.pendingRestoredKeyboardSpaceID = restoredFocusSpaceID
                    }
                    self.restoreMenuAfterDesktopRemoval(shouldRestoreMenu)
                }
            }
            return true
        }

        if !isFullscreen && before.currentID == identifier {
            if didSwitchAway {
                restoreMenuAfterDesktopRemoval(restoreMenu)
                return false
            }
            guard let index = before.desktopIDs.firstIndex(of: identifier) else {
                restoreMenuAfterDesktopRemoval(restoreMenu)
                return false
            }
            let neighbor = before.desktopIDs[index + 1 < before.desktopIDs.count ? index + 1 : index - 1]

            guard neighbor != 0, neighbor != identifier else {
                restoreMenuAfterDesktopRemoval(restoreMenu)
                return false
            }

            let shouldRestoreMenu = restoreMenu || statusMenuIsOpen
            if statusMenuIsOpen || restoreMenu {
                pendingRestoredKeyboardSpaceID = neighbor
            }
            // The switch needs to end native menu tracking. Restore that menu
            // once removal finishes, rather than leaving it permanently closed.
            settingsMenuPreviousApplication = nil
            focusOnHoverController.beginSpaceTransition()
            statusItem.menu?.cancelTracking()
            desktopSwitcher.switchTo(neighbor, initial: before,
                forceDirectJump: true, allowHeldOption: allowHeldOption, snapshot: { [weak self] in
                self?.dockWatcher?.invalidateDesktopSelectionCache()
                return self?.dockWatcher?.desktopSelection(on: display)
            }, teleport: { target, current in
                await Task.detached(priority: .userInitiated) {
                    DockAwayJumpToDesktop(target, current)
                }.value
            }, completion: { [weak self] outcome in
                guard let self, !self.isQuitting else { return }
                self.refreshDesktopTiles()
                switch outcome {
                case .arrived:
                    DockAwayActivateSpaceWindow(neighbor)
                    self.closeDesktop(
                        identifier,
                        restoreMenu: shouldRestoreMenu,
                        didSwitchAway: true,
                        allowWhenDesktopManagerDisabled: allowWhenDesktopManagerDisabled,
                        allowHeldOption: allowHeldOption
                    )
                case .failed(let message):
                    let alert = NSAlert()
                    alert.messageText = "Desktop wasn't closed"
                    alert.informativeText = message
                    alert.runModal()
                    self.restoreMenuAfterDesktopRemoval(shouldRestoreMenu)
                case .cancelled:
                    // A click or key press of the person's own stopped it, so
                    // the menu stays closed and nothing waits to refocus.
                    self.pendingRestoredKeyboardSpaceID = nil
                }
            })
            return true
        }

        // Closing another desktop's fullscreen window leaves the menu open.
        // Closing the one you're on moves you off it, so the menu closes for
        // the move and comes back afterward.
        let reopensMenu = isFullscreen && before.currentID == identifier && (statusMenuIsOpen || restoreMenu)
        if reopensMenu {
            statusItem.menu?.cancelTracking()
        }
        desktopCreationInProgress = true
        refreshDesktopTiles()
        DesktopMenuOperation.run(work: {
            isFullscreen ? DockAwayCloseFullscreenSpace(identifier) : DockAwayRemoveDesktop(identifier)
        }, attempts: 40, confirmed: { [weak self] sent in
            // A web app such as Google Keep can quit the moment its window
            // closes, failing the press that closed it. Whether the desktop
            // is gone decides, not what the press reported.
            guard sent || isFullscreen else { return false }
            self?.dockWatcher?.invalidateDesktopSelectionCache()
            guard let current = self?.dockWatcher?.desktopSelection(on: display) else { return false }
            return !current.orderedSpaceIDs.contains(identifier)
        }) { [weak self] _, confirmed in
            guard let self, !self.isQuitting else { return }
            self.desktopCreationInProgress = false
            self.dockWatcher?.refreshStatus()
            self.updateDockAwayMenuState()
            if !confirmed {
                self.cancelContinuousDelete()
                self.statusItem.menu?.cancelTracking()
                let alert = NSAlert()
                alert.messageText = isFullscreen ? "Fullscreen desktop wasn't closed" : "Desktop removal wasn't confirmed"
                alert.informativeText = isFullscreen
                    ? "DockAway couldn't confirm that the selected window closed or left fullscreen. The app may be waiting for you to save a document, or may not support this action. No app-wide Quit was sent. Check the window before trying again."
                    : "macOS did not confirm that the desktop was closed. Some windows may already have moved to another desktop. Check Mission Control before trying again."
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } else {
                self.restoreMenuAfterDesktopRemoval(restoreMenu || reopensMenu)
                self.scheduleContinuousDeleteIfNeeded()
            }
        }
        return true
    }

    /// When the latest held-key add or delete began. Repeat pauses count from
    /// here, so the time macOS takes to finish an action is part of the pause.
    private var continuousActionStart: CFTimeInterval = 0

    private func progressiveActionDelay(count: Int) -> TimeInterval {
        // 0.75 s before the first repeat, then 0.1 s shorter each time, down to 0.25 s.
        let pause = max(0.25, 0.75 - Double(max(1, count) - 1) * 0.1)
        return max(0, pause - (CACurrentMediaTime() - continuousActionStart))
    }

    private var continuousDeleteTimer: DispatchWorkItem?
    private var continuousDeleteCount: Int = 0
    private var closePressOnlyMovesFocus = false

    private func cancelContinuousDelete() {
        closePressOnlyMovesFocus = false
        continuousDeleteTimer?.cancel()
        continuousDeleteTimer = nil
        continuousDeleteCount = 0
    }

    private func handleRepeatCloseKey() {
        guard !closePressOnlyMovesFocus,
              continuousDeleteTimer == nil,
              !desktopCreationInProgress,
              !desktopSwitcher.isSwitching,
              !usesMissionControlSpaceAutomation,
              canRemoveRegularDesktop else { return }
        let hasDeletableDesktop = desktopDisplaySections.contains {
            $0.snapshot.desktopIDs.count > 1 || !$0.snapshot.fullscreenSpaceIDs.isEmpty
        }
        guard hasDeletableDesktop else { return }
        scheduleContinuousDeleteIfNeeded()
    }

    private func scheduleContinuousDeleteIfNeeded() {
        continuousDeleteTimer?.cancel()
        continuousDeleteTimer = nil
        guard isDesktopManagerEnabled,
              statusMenuIsOpen,
              !closePressOnlyMovesFocus,
              !desktopCreationInProgress,
              !desktopSwitcher.isSwitching,
              desktopKeyboardCapture.isCloseKeyHeld,
              let key = desktopKeyboardCapture.heldCloseKey else {
            continuousDeleteCount = 0
            return
        }

        let delay = progressiveActionDelay(count: continuousDeleteCount)
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isDesktopManagerEnabled,
                  self.statusMenuIsOpen,
                  !self.desktopCreationInProgress,
                  !self.desktopSwitcher.isSwitching,
                  self.desktopKeyboardCapture.isCloseKeyHeld else {
                self?.cancelContinuousDelete()
                return
            }
            self.continuousDeleteTimer = nil
            self.continuousDeleteCount += 1
            self.continuousActionStart = CACurrentMediaTime()
            let handled = self.desktopTilesView?.handleNavigationKey(key) ?? false
            if !handled {
                self.cancelContinuousDelete()
            }
        }
        continuousDeleteTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private var continuousAddTimer: DispatchWorkItem?
    private var continuousAddCount: Int = 0

    private func cancelContinuousAdd() {
        continuousAddTimer?.cancel()
        continuousAddTimer = nil
        continuousAddCount = 0
    }

    private func handleRepeatSelectKey() {
        guard keepMenuOpenOnNewDesktop,
              continuousAddTimer == nil,
              !desktopCreationInProgress,
              !desktopSwitcher.isSwitching,
              !usesMissionControlSpaceAutomation,
              canCreateDesktop,
              case .add = desktopTilesView?.currentKeyboardTarget else { return }
        scheduleContinuousAddIfNeeded()
    }

    private func scheduleContinuousAddIfNeeded() {
        continuousAddTimer?.cancel()
        continuousAddTimer = nil
        guard isDesktopManagerEnabled,
              keepMenuOpenOnNewDesktop,
              statusMenuIsOpen,
              !desktopCreationInProgress,
              !desktopSwitcher.isSwitching,
              desktopKeyboardCapture.isSelectKeyHeld,
              let key = desktopKeyboardCapture.heldSelectKey else {
            continuousAddCount = 0
            return
        }

        guard case .add = desktopTilesView?.currentKeyboardTarget else {
            cancelContinuousAdd()
            return
        }

        let delay = progressiveActionDelay(count: continuousAddCount)
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isDesktopManagerEnabled,
                  self.statusMenuIsOpen,
                  !self.desktopCreationInProgress,
                  !self.desktopSwitcher.isSwitching,
                  self.desktopKeyboardCapture.isSelectKeyHeld,
                  case .add = self.desktopTilesView?.currentKeyboardTarget else {
                self?.cancelContinuousAdd()
                return
            }
            self.continuousAddTimer = nil
            self.continuousAddCount += 1
            self.continuousActionStart = CACurrentMediaTime()
            let handled = self.desktopTilesView?.handleNavigationKey(key) ?? false
            if !handled {
                self.cancelContinuousAdd()
            }
        }
        continuousAddTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    @discardableResult
    private func addDesktop(on displayID: CGDirectDisplayID) -> Bool {
        guard isDesktopManagerEnabled, !desktopCreationInProgress, !desktopSwitcher.isSwitching,
              canCreateDesktop else { return false }
        dockWatcher?.invalidateDesktopSelectionCache()
        guard let before = dockWatcher?.desktopSelection(on: displayID),
              let anchor = before.desktopIDs.last else { return false }
        let useMissionControlFallback = !DockAwayDesktopCreationAvailable()
        if useMissionControlFallback {
            guard before.desktopIDs.count < MissionControlSpaceAutomation.maxRegularDesktopsPerDisplay else { return false }
            let shouldRestoreMenu = statusMenuIsOpen && keepMenuOpenOnNewDesktop
            let switchToCreated = !keepMenuOpenOnNewDesktop
            settingsMenuPreviousApplication = nil
            statusItem.menu?.cancelTracking()
            dockWatcher?.suppressMissionControlAssistants = true
            suspendingBlackoutForNewDesktop = true
            menuBarBlackoutController.refreshSuspensionState()
            desktopCreationInProgress = true
            refreshDesktopTiles()
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 50_000_000)
                let created = await Task.detached(priority: .userInitiated) {
                    MissionControlSpaceAutomation.createDesktop(on: displayID, switchToCreated: switchToCreated)
                }.value
                guard let self, !self.isQuitting else { return }
                try? await Task.sleep(nanoseconds: 120_000_000)
                self.dockWatcher?.suppressMissionControlAssistants = false
                var confirmed = false
                if created != 0 && !before.orderedSpaceIDs.contains(created) {
                    for _ in 0..<20 {
                        self.dockWatcher?.invalidateDesktopSelectionCache()
                        if self.dockWatcher?.desktopSelection(on: displayID)?.desktopIDs.contains(created) == true {
                            confirmed = true
                            break
                        }
                        try? await Task.sleep(nanoseconds: 80_000_000)
                    }
                }
                self.desktopCreationInProgress = false
                self.dockWatcher?.refreshStatus()
                self.updateDockAwayMenuState()
                if !confirmed {
                    self.suspendingBlackoutForNewDesktop = false
                    self.menuBarBlackoutController.refreshSuspensionState()
                    self.statusItem.menu?.cancelTracking()
                    let alert = NSAlert()
                    alert.messageText = "Desktop creation wasn't confirmed"
                    if created != 0, let actual = self.desktopDisplaySections.first(where: { $0.snapshot.desktopIDs.contains(created) }) {
                        alert.informativeText = "The new desktop was found on \(actual.name), but its placement on the requested display wasn't confirmed. No second desktop was created. Check Mission Control before trying again."
                    } else {
                        alert.informativeText = "A new desktop could not be confirmed on the requested display. No automatic retry was made. Check Mission Control before trying again."
                    }
                    alert.addButton(withTitle: "OK")
                    alert.runModal()
                } else if switchToCreated {
                    self.dockWatcher?.invalidateDesktopSelectionCache()
                    let alreadyOnCreated = self.dockWatcher?.desktopSelection(on: displayID)?.currentID == created
                    self.menuBarBlackoutController.noteEmptyDesktopCreated(
                        created,
                        on: displayID,
                        switchingToCreated: true
                    )
                    self.suspendingBlackoutForNewDesktop = false
                    if !alreadyOnCreated {
                        self.selectDesktop(created)
                    } else {
                        self.menuBarBlackoutController.refreshSuspensionState()
                    }
                } else {
                    self.menuBarBlackoutController.noteEmptyDesktopCreated(
                        created,
                        on: displayID,
                        switchingToCreated: false
                    )
                    self.suspendingBlackoutForNewDesktop = false
                    self.menuBarBlackoutController.refreshSuspensionState()
                    if shouldRestoreMenu {
                        self.pendingRestoredKeyboardSpaceID = created
                    }
                    self.restoreMenuAfterDesktopRemoval(shouldRestoreMenu)
                }
            }
            return true
        }
        let keepOpen = keepMenuOpenOnNewDesktop
        if !keepOpen && statusMenuIsOpen {
            statusItem.menu?.cancelTracking()
        }
        desktopCreationInProgress = true
        refreshDesktopTiles()
        DesktopMenuOperation.run(work: {
            DockAwayCreateDesktopOnDisplay(displayID, anchor)
        }, attempts: 20, confirmed: { [weak self] created in
            guard created != 0 && !before.orderedSpaceIDs.contains(created) else { return false }
            self?.dockWatcher?.invalidateDesktopSelectionCache()
            return self?.dockWatcher?.desktopSelection(on: displayID)?.desktopIDs.contains(created) == true
        }) { [weak self] created, confirmed in
            guard let self, !self.isQuitting else { return }
            self.desktopCreationInProgress = false
            self.updateDockAwayMenuState()
            if !confirmed {
                self.statusItem.menu?.cancelTracking()
                let alert = NSAlert()
                alert.messageText = "Desktop creation wasn't confirmed"
                if created != 0, let actual = self.desktopDisplaySections.first(where: { $0.snapshot.desktopIDs.contains(created) }) {
                    alert.informativeText = "The new desktop was found on \(actual.name), but its placement on the requested display wasn't confirmed. No second desktop was created. Check Mission Control before trying again."
                } else {
                    alert.informativeText = "A new desktop could not be confirmed on the requested display. No automatic retry was made. Check Mission Control before trying again."
                }
                alert.addButton(withTitle: "OK")
                alert.runModal()
            } else {
                self.menuBarBlackoutController.noteEmptyDesktopCreated(
                    created,
                    on: displayID,
                    switchingToCreated: !self.keepMenuOpenOnNewDesktop
                )
                if self.keepMenuOpenOnNewDesktop {
                    self.scheduleContinuousAddIfNeeded()
                } else {
                    self.selectDesktop(created)
                }
            }
        }
        return true
    }

    // MARK: - Launch at Login

    private func isLaunchAtLoginEnabled() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        }
        return false
    }

    @objc private func toggleLaunchAtLogin() {
        guard #available(macOS 13.0, *) else { return }
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                // Already registered; only the user can approve it.
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    showLaunchAtLoginApprovalAlert()
                }
            }
        } catch {
            dockAwayDebugLog("⚠️ Launch at login error: \(error)")
            showLaunchAtLoginError(error)
        }
        refreshLaunchAtLoginRows()
    }

    private func refreshLaunchAtLoginRows() {
        let isEnabled = isLaunchAtLoginEnabled()
        launchAtLoginRowView?.setOn(isEnabled)
        permissionSetupLaunchAtLoginRowView?.setOn(isEnabled)
    }

    @available(macOS 13.0, *)
    private func showLaunchAtLoginApprovalAlert() {
        let alert = NSAlert()
        alert.messageText = "Allow DockAway in Login Items"
        alert.informativeText = "macOS needs your approval before DockAway can open at login. Turn on DockAway in System Settings > General > Login Items & Extensions."
        alert.addButton(withTitle: "Open Login Items")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func showLaunchAtLoginError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Couldn't change Launch at Login"
        alert.informativeText = "\(error.localizedDescription)\n\nYou can also change this in System Settings > General > Login Items & Extensions."
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - About

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        let creditsText = "Copyright © Abdullah Khairaddin 2026                  All rights reserved."

        let attributedCredits = NSAttributedString(
            string: creditsText,
            attributes: [.paragraphStyle: paragraphStyle]
        )

        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        NSApp.orderFrontStandardAboutPanel(options: [
            NSApplication.AboutPanelOptionKey.applicationName: "DockAway",
            NSApplication.AboutPanelOptionKey.credits: attributedCredits
        ])

        // Keep AppKit's standard About panel, using the avatar's sky blue.
        // A light appearance keeps its native text legible on this fixed color.
        // Accessory apps do not necessarily have a key window immediately after
        // opening this panel. Track the newly created panel and reuse it later.
        if aboutPanelWindow == nil {
            aboutPanelWindow = NSApp.windows.first {
                $0 is NSPanel && !existingWindows.contains(ObjectIdentifier($0))
            }
        }
        if let aboutPanel = aboutPanelWindow {
            // Only the close button: the panel can't be minimized or zoomed,
            // so those two would just sit there, grayed out.
            aboutPanel.standardWindowButton(.miniaturizeButton)?.isHidden = true
            aboutPanel.standardWindowButton(.zoomButton)?.isHidden = true
            aboutPanel.appearance = NSAppearance(named: .aqua)
            aboutPanel.backgroundColor = NSColor(
                srgbRed: 84.0 / 255.0,
                green: 172.0 / 255.0,
                blue: 1,
                alpha: 1
            )
            if let content = aboutPanel.contentView,
               !content.subviews.contains(where: { $0.identifier?.rawValue == "aboutSkyBackground" }) {
                let sky = NonHitTestingImageView(frame: content.bounds)
                sky.identifier = NSUserInterfaceItemIdentifier("aboutSkyBackground")
                sky.image = NSImage(named: "AboutSky")
                sky.imageScaling = .scaleAxesIndependently
                sky.autoresizingMask = [.width, .height]
                sky.setAccessibilityElement(false)
                content.addSubview(sky, positioned: .below, relativeTo: nil)
            }
        }
    }

    // MARK: - First Launch

    private func ensureDockAwayIsOn() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard
                let self,
                self.monitoringShouldRun,
                self.dockWatcher?.isRunning == true
            else { return }

            // Let DockWatcher decide the desired state. A raw ⌘⌥D here could
            // otherwise hide the Dock in the middle of Mission Control or a
            // Space swipe just because this delayed launch check fired.
            self.dockWatcher.resetState()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self, self.monitoringShouldRun else { return }
                self.dockWatcher?.resetState()
            }
        }
    }

    // MARK: - Permission Setup

    private func requestAccessibilityPermission(userInitiated: Bool = false) {
        guard !isQuitting, !permissionContinuePending, !permissionRelaunchScheduled else { return }
        if userInitiated, completedPermissionOnboarding, !permissionRecovery.isRecovering {
            // A deliberate Resume click may retry a previously failed recovery,
            // but ordinary health checks must never create a relaunch loop.
            permissionRecovery.allowRetry()
            UserDefaults.standard.removeObject(forKey: Self.automaticPermissionRelaunchAttemptedKey)
        }
        if permissionSetupInProgress {
            if userInitiated {
                NSApp.activate(ignoringOtherApps: true)
                permissionSetupWindow?.makeKeyAndOrderFront(nil)
            }
            permissionMonitor.refresh(force: true)
            return
        }
        permissionSetupRequested = true
        permissionMonitor.refresh(force: true)
    }

    private func presentPermissionSetup() {
        guard !permissionSetupInProgress, !isQuitting else { return }
        // The visible tour owns completion until Get Started. Invalidate a
        // background recovery callback that was queued before it opened.
        permissionRecovery.cancel()
        MajorReleaseOnboarding.markStarted()
        permissionSetupInProgress = true

        let setupView = PermissionSetupView(
            requestAccessibility: { [weak self] in
                self?.openAccessibilitySettings()
            },
            requestInputMonitoring: { [weak self] in
                self?.openInputMonitoringSettings()
            }
        )
        permissionSetupView = setupView

        let (
            setupWindow,
            continueButton,
            entranceViews,
            welcomeEmojiView,
            iconShineView
        ) = makePermissionSetupWindow(setupView: setupView)
        permissionSetupWindow = setupWindow
        permissionSetupContinueButton = continueButton
        continueButton.isEnabled = false
        renderPermissionSetupState()

        separateSpacesPreferenceController.startObserving { [weak self] in
            // Bypass the fallback polling throttle for external edits while
            // the modeless onboarding panel is visible in System Settings.
            self?.refreshSeparateSpacesOnboardingRow()
        }

        startPermissionSetupTimerIfNeeded()

        // Keep this window modeless. System Settings needs to be able to quit
        // and reopen DockAway after Input Monitoring changes, and a nested
        // modal application loop can interfere with that lifecycle handoff.
        NSApp.activate(ignoringOtherApps: true)
        setupWindow.center()
        let finalFrame = setupWindow.frame
        preparePermissionSetupEntrance(
            window: setupWindow,
            revealViews: entranceViews
        )
        permissionMonitor.refresh()
        setupWindow.makeKeyAndOrderFront(nil)
        animatePermissionSetupEntrance(
            window: setupWindow,
            finalFrame: finalFrame,
            revealViews: entranceViews,
            welcomeEmojiView: welcomeEmojiView
        )
        iconShineView.play(after: 1.08)
    }


    private func makePermissionSetupWindow(
        setupView: PermissionSetupView
    ) -> (
        window: NSPanel,
        continueButton: NSButton,
        entranceViews: [NSView],
        welcomeEmojiView: NSView,
        iconShineView: AppIconShineView
    ) {
        let visibleFrame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        let windowSize = OnboardingPageLayout.windowSize(visibleFrame: visibleFrame)
        let compactPermissions = OnboardingPageLayout.needsCompactLayout(visibleFrame: visibleFrame)
        let compactKeyboard = compactPermissions
        let panelCornerRadius: CGFloat = 28
        let panel = PermissionSetupPanel(
            contentRect: NSRect(origin: .zero, size: windowSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // In a virtual machine, the solid background below goes without the
        // shadow too, as tested there.
        let usesSolidBackground: Bool
        if #available(macOS 26.0, *) {
            usesSolidBackground = false
        } else {
            usesSolidBackground = PermissionSetupPanel.isVirtualMachine
        }
        panel.hasShadow = !usesSolidBackground
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.level = .normal
        panel.collectionBehavior = [.moveToActiveSpace]
        // Both pages share one width; content must never widen the window.
        panel.contentMinSize = NSSize(width: OnboardingPageLayout.windowWidth, height: 1)
        panel.contentMaxSize = NSSize(width: OnboardingPageLayout.windowWidth, height: .greatestFiniteMagnitude)

        let contentView = NSView(frame: NSRect(origin: .zero, size: windowSize))
        let backgroundView: NSView
        if usesSolidBackground {
            let plainView = OnboardingSolidBackgroundView(frame: NSRect(origin: .zero, size: windowSize),
                                                          cornerRadius: panelCornerRadius)
            contentView.translatesAutoresizingMaskIntoConstraints = false
            plainView.addSubview(contentView)
            NSLayoutConstraint.activate([
                contentView.leadingAnchor.constraint(equalTo: plainView.leadingAnchor),
                contentView.trailingAnchor.constraint(equalTo: plainView.trailingAnchor),
                contentView.topAnchor.constraint(equalTo: plainView.topAnchor),
                contentView.bottomAnchor.constraint(equalTo: plainView.bottomAnchor)
            ])
            backgroundView = plainView
        } else if #available(macOS 26.0, *) {
            let glassView = NSGlassEffectView(frame: NSRect(origin: .zero, size: windowSize))
            // The standard glass treatment gives the panel a defined rim and
            // keeps the content behind the window visible.
            glassView.style = .regular
            glassView.tintColor = NSColor.white.withAlphaComponent(0.035)
            glassView.cornerRadius = panelCornerRadius
            glassView.wantsLayer = true
            glassView.layer?.cornerRadius = panelCornerRadius
            glassView.layer?.cornerCurve = .continuous
            glassView.layer?.masksToBounds = true
            glassView.layer?.borderWidth = 1
            glassView.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
            if #available(macOS 27.0, *) {
                glassView.effectIsInteractive = true
            }
            glassView.contentView = contentView
            backgroundView = glassView
        } else {
            let effectView = NSVisualEffectView(frame: NSRect(origin: .zero, size: windowSize))
            effectView.material = .popover
            effectView.blendingMode = .behindWindow
            effectView.state = .active
            // A mask image rounds the blur in the window server. Masking the
            // layer instead redraws the whole blurred panel on every frame,
            // which made scrolling stutter on slower graphics.
            effectView.maskImage = PermissionSetupPanel.roundedMask(radius: panelCornerRadius)
            effectView.wantsLayer = true
            effectView.layer?.cornerRadius = panelCornerRadius
            effectView.layer?.cornerCurve = .continuous
            effectView.layer?.borderWidth = 1
            effectView.layer?.borderColor = NSColor.white.withAlphaComponent(0.15).cgColor
            contentView.translatesAutoresizingMaskIntoConstraints = false
            effectView.addSubview(contentView)
            NSLayoutConstraint.activate([
                contentView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
                contentView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
                contentView.topAnchor.constraint(equalTo: effectView.topAnchor),
                contentView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor)
            ])
            backgroundView = effectView
        }
        backgroundView.autoresizingMask = [.width, .height]
        panel.contentView = backgroundView

        let titleLabel = NSTextField(labelWithString: "Welcome to DockAway")
        titleLabel.font = .systemFont(ofSize: 20, weight: .bold)
        titleLabel.textColor = .labelColor

        let titleEmojiLabel = NSButton(
            title: "👋🏻",
            target: self,
            action: #selector(highFiveWelcomeHand(_:))
        )
        titleEmojiLabel.font = .systemFont(ofSize: 20)
        titleEmojiLabel.isBordered = false
        titleEmojiLabel.focusRingType = .none
        if let buttonCell = titleEmojiLabel.cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        titleEmojiLabel.toolTip = "High five!"
        titleEmojiLabel.setAccessibilityLabel("Wave hello to DockAway")
        titleEmojiLabel.setAccessibilityHelp("Gives the DockAway welcome hand a high five.")

        let welcomeEmojiView = NSView()
        welcomeEmojiView.translatesAutoresizingMaskIntoConstraints = false
        welcomeEmojiView.wantsLayer = true

        let titleContainer = NSView()
        titleContainer.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleEmojiLabel.translatesAutoresizingMaskIntoConstraints = false
        welcomeEmojiView.addSubview(titleEmojiLabel)
        titleContainer.addSubview(titleLabel)
        titleContainer.addSubview(welcomeEmojiView)
        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: titleContainer.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: titleContainer.centerYAnchor),
            welcomeEmojiView.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 6),
            welcomeEmojiView.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            welcomeEmojiView.widthAnchor.constraint(equalToConstant: 28),
            welcomeEmojiView.heightAnchor.constraint(equalToConstant: 28),
            welcomeEmojiView.trailingAnchor.constraint(
                lessThanOrEqualTo: titleContainer.trailingAnchor
            ),
            titleEmojiLabel.centerXAnchor.constraint(equalTo: welcomeEmojiView.centerXAnchor),
            titleEmojiLabel.centerYAnchor.constraint(equalTo: welcomeEmojiView.centerYAnchor),
            titleContainer.heightAnchor.constraint(equalToConstant: 28)
        ])

        let appIconImage = NSApp.applicationIconImage
            ?? NSImage(size: NSSize(width: 92, height: 92))
        let iconShineView = AppIconShineView(maskImage: appIconImage)
        iconShineView.translatesAutoresizingMaskIntoConstraints = false

        let iconView = DraggableAppIconButton(
            image: appIconImage,
            target: iconShineView,
            action: #selector(AppIconShineView.replay(_:))
        )
        iconView.isBordered = false
        iconView.imagePosition = .imageOnly
        iconView.imageScaling = .scaleProportionallyUpOrDown
        if let buttonCell = iconView.cell as? NSButtonCell {
            buttonCell.highlightsBy = []
            buttonCell.showsStateBy = []
        }
        iconView.setAccessibilityLabel("DockAway app icon")
        if AccessibilityTrust.usesSystemProtectionOverride {
            iconView.setAccessibilityHelp("Click to play the icon shine animation.")
            iconView.toolTip = nil
        } else {
            iconView.setAccessibilityHelp("Drag DockAway into a permission list in System Settings. Click to play the icon shine animation.")
            iconView.toolTip = "Drag into System Settings to add DockAway to a permission list."
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false

        let iconContainer = NSView()
        iconContainer.translatesAutoresizingMaskIntoConstraints = false
        iconContainer.addSubview(iconView)
        iconContainer.addSubview(iconShineView)

        titleLabel.alignment = .center
        NSLayoutConstraint.activate([
            iconContainer.heightAnchor.constraint(equalToConstant: compactPermissions ? 48 : 92),
            iconView.widthAnchor.constraint(equalToConstant: compactPermissions ? 48 : 92),
            iconView.heightAnchor.constraint(equalToConstant: compactPermissions ? 48 : 92),
            iconView.centerYAnchor.constraint(equalTo: iconContainer.centerYAnchor),
            iconView.centerXAnchor.constraint(equalTo: iconContainer.centerXAnchor),
            iconShineView.leadingAnchor.constraint(equalTo: iconView.leadingAnchor),
            iconShineView.trailingAnchor.constraint(equalTo: iconView.trailingAnchor),
            iconShineView.topAnchor.constraint(equalTo: iconView.topAnchor),
            iconShineView.bottomAnchor.constraint(equalTo: iconView.bottomAnchor)
        ])

        let introductionLabel = NSTextField(
            wrappingLabelWithString: AccessibilityTrust.usesSystemProtectionOverride
                ? "Let’s get DockAway ready. Allow System & App Protection Override for all apps first, then check input access."
                : "Let’s get DockAway ready. Enable Accessibility first. DockAway will then check whether any additional input access is needed."
        )
        introductionLabel.font = .systemFont(ofSize: 13)
        introductionLabel.textColor = .labelColor
        introductionLabel.maximumNumberOfLines = 2
        introductionLabel.alignment = .center

        let permissionHeading = NSTextField(labelWithString: "Here’s what DockAway checks:")
        permissionHeading.font = .systemFont(ofSize: 13, weight: .medium)
        permissionHeading.textColor = .labelColor

        let launchAtLoginContainer = DockSettingPersistenceRowView(
            title: "Launch at Login",
            isOn: isLaunchAtLoginEnabled(),
            width: 460,
            leadingInset: 20,
            titleLeadingAdjustment: 8,
            fullRowHitTarget: false
        ) { [weak self] _ in
            self?.toggleLaunchAtLogin()
        }
        launchAtLoginContainer.translatesAutoresizingMaskIntoConstraints = false
        permissionSetupLaunchAtLoginRowView = launchAtLoginContainer

        let quitButton = NSButton(
            title: "Quit",
            target: self,
            action: #selector(cancelPermissionSetup)
        )
        let continueButton = OnboardingPrimaryButton(
            title: "Continue",
            target: self,
            action: #selector(continuePermissionSetup)
        )
        quitButton.bezelStyle = .automatic
        quitButton.controlSize = .large
        quitButton.translatesAutoresizingMaskIntoConstraints = false
        quitButton.widthAnchor.constraint(equalToConstant: OnboardingPageLayout.footerButtonWidth).isActive = true
        quitButton.keyEquivalent = "\u{1b}"
        if #available(macOS 26.0, *) {
            quitButton.borderShape = .capsule
        }

        continueButton.controlSize = .large
        continueButton.translatesAutoresizingMaskIntoConstraints = false
        continueButton.widthAnchor.constraint(equalToConstant: OnboardingPageLayout.footerButtonWidth).isActive = true
        continueButton.keyEquivalent = ""

        let buttonStack = NSStackView(views: [quitButton, continueButton])
        buttonStack.orientation = .horizontal
        buttonStack.alignment = .centerY
        buttonStack.spacing = 10
        buttonStack.translatesAutoresizingMaskIntoConstraints = false

        let bottomControlsSpacer = NSView()
        bottomControlsSpacer.translatesAutoresizingMaskIntoConstraints = false
        bottomControlsSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        bottomControlsSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let bottomControlsRow = NSStackView(
            views: [launchAtLoginContainer, bottomControlsSpacer, buttonStack]
        )
        bottomControlsRow.orientation = .horizontal
        bottomControlsRow.alignment = .centerY
        bottomControlsRow.spacing = 0
        bottomControlsRow.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bottomControlsRow.heightAnchor.constraint(equalToConstant: 32),
            launchAtLoginContainer.widthAnchor.constraint(equalToConstant: 220),
            launchAtLoginContainer.heightAnchor.constraint(equalToConstant: 26),
            bottomControlsSpacer.widthAnchor.constraint(greaterThanOrEqualToConstant: 14)
        ])

        let desktopManagerHeading = NSTextField(labelWithString: "Included Features:")
        desktopManagerHeading.font = .systemFont(ofSize: 13, weight: .medium)
        desktopManagerHeading.textColor = .labelColor
        desktopManagerHeading.translatesAutoresizingMaskIntoConstraints = false

        // Separate Spaces changes how the Desktop Manager lays out displays,
        // so it lives in the same card and drives its preview.
        let separateSpacesRow = OnboardingSeparateSpacesRowView(
            snapshot: separateSpacesPreferenceController.refresh(), compact: compactPermissions, embedded: true
        ) { [weak self] enabled in
            self?.setSeparateSpacesFromOnboarding(enabled)
        }
        permissionSetupSeparateSpacesRowView = separateSpacesRow

        let desktopManagerRow = OnboardingDesktopManagerRowView(
            isOn: isDesktopManagerEnabled, compact: compactPermissions, separateSpacesRow: separateSpacesRow
        ) { [weak self] enabled in
            self?.setDesktopManagerEnabled(enabled)
        }
        desktopManagerRow.translatesAutoresizingMaskIntoConstraints = false
        permissionSetupDesktopManagerRowView = desktopManagerRow

        let contentStack = NSStackView(
            views: [
                iconContainer,
                titleContainer,
                introductionLabel,
                permissionHeading,
                setupView,
                desktopManagerHeading,
                desktopManagerRow
            ]
        )
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = compactPermissions ? 8 : 13
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        contentStack.setCustomSpacing(compactPermissions ? 8 : 16, after: iconContainer)
        contentStack.setCustomSpacing(compactPermissions ? 8 : 12, after: titleContainer)
        contentStack.setCustomSpacing(compactPermissions ? 8 : 14, after: introductionLabel)
        contentStack.setCustomSpacing(8, after: permissionHeading)
        contentStack.setCustomSpacing(compactPermissions ? 8 : 14, after: setupView)
        contentStack.setCustomSpacing(8, after: desktopManagerHeading)
        contentStack.setCustomSpacing(compactPermissions ? 8 : 14, after: desktopManagerRow)
        buttonStack.setHuggingPriority(.required, for: .horizontal)

        let firstPage = OnboardingPermissionsPageView(
            body: contentStack, footer: bottomControlsRow,
            instructions: setupView.instructionView, compact: compactPermissions
        )
        permissionSetupFirstPageView = firstPage
        contentView.addSubview(firstPage)
        if let closeButton = NSWindow.standardWindowButton(.closeButton, for: [.titled, .closable]) {
            closeButton.target = self
            closeButton.action = #selector(closePermissionSetup)
            closeButton.keyEquivalent = "w"
            closeButton.keyEquivalentModifierMask = [.command]
            closeButton.toolTip = "Close setup. DockAway keeps running in the menu bar."
            closeButton.setAccessibilityLabel("Close onboarding")
            closeButton.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(closeButton)
            NSLayoutConstraint.activate([
                closeButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 18),
                closeButton.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 18)
            ])
        }
        permissionSetupFirstPageConstraints = OnboardingPageLayout.edgeConstraints(
            for: firstPage, in: contentView,
            topInset: compactPermissions ? 24 : 28, bottomInset: compactPermissions ? 12 : 18
        )
        NSLayoutConstraint.activate(permissionSetupFirstPageConstraints)
        NSLayoutConstraint.activate([
            iconContainer.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            titleContainer.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            introductionLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            setupView.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            desktopManagerRow.widthAnchor.constraint(equalTo: contentStack.widthAnchor)
        ])

        let extrasView = OnboardingExtrasView(options: makeOnboardingExtrasOptions(), compact: compactKeyboard)
        permissionSetupExtrasView = extrasView
        let keyboardSettingsView = OnboardingKeyboardSettingsView(
            compact: compactKeyboard,
            extras: extrasView,
            onBack: { [weak self] in
                self?.transitionFromOnboardingStep2ToStep1()
            },
            onGetStarted: { [weak self] in
                self?.finishOnboardingFromKeyboardSettings()
            }
        )
        keyboardSettingsView.translatesAutoresizingMaskIntoConstraints = false
        keyboardSettingsView.onToggle = { [weak self] enabled in
            self?.setKeyboardNavigationEnabled(enabled)
        }
        keyboardSettingsView.onShortcutChanged = { [weak self] in
            self?.applyKeyboardNavigationEnabledState()
            self?.openShortcutHotKey?.reloadHotKeys()
            self?.refreshKeyboardNavigationMenu()
        }
        keyboardSettingsView.isHidden = true
        keyboardSettingsView.alphaValue = 0
        contentView.addSubview(keyboardSettingsView)
        permissionSetupFooterRow = bottomControlsRow
        permissionSetupKeyboardSettingsView = keyboardSettingsView
        onboardingCurrentStep = 1

        permissionSetupKeyboardPageConstraints = OnboardingPageLayout.edgeConstraints(
            for: keyboardSettingsView, in: contentView,
            topInset: compactKeyboard ? 20 : 28, bottomInset: compactKeyboard ? 16 : 20
        )

        let entranceViews: [NSView] = [
            iconContainer,
            titleContainer,
            introductionLabel,
            permissionHeading,
            setupView,
            desktopManagerHeading,
            desktopManagerRow,
            bottomControlsRow,
            setupView.instructionView
        ]
        return (
            panel,
            continueButton,
            entranceViews,
            welcomeEmojiView,
            iconShineView
        )
    }

    private func preparePermissionSetupEntrance(
        window: NSPanel,
        revealViews: [NSView]
    ) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.alphaValue = 0
        if !reduceMotion {
            let finalFrame = window.frame
            let zoomScale: CGFloat = 0.94
            let initialSize = NSSize(
                width: finalFrame.width * zoomScale,
                height: finalFrame.height * zoomScale
            )
            var initialFrame = NSRect(
                x: finalFrame.midX - (initialSize.width / 2),
                y: finalFrame.midY - (initialSize.height / 2),
                width: initialSize.width,
                height: initialSize.height
            )
            initialFrame.origin.y -= 9
            window.setFrame(initialFrame, display: false)
        }

        for view in revealViews {
            view.alphaValue = 0
            guard !reduceMotion else { continue }
            view.wantsLayer = true
            view.layer?.transform = CATransform3DMakeTranslation(0, 12, 0)
        }
    }

    private func animatePermissionSetupEntrance(
        window: NSPanel,
        finalFrame: NSRect,
        revealViews: [NSView],
        welcomeEmojiView: NSView
    ) {
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let windowAnimationDuration: TimeInterval = reduceMotion ? 0.24 : 0.78

        NSAnimationContext.runAnimationGroup { context in
            context.duration = windowAnimationDuration
            context.timingFunction = CAMediaTimingFunction(
                controlPoints: 0.22,
                0.61,
                0.36,
                1.00
            )
            window.animator().alphaValue = 1
            if !reduceMotion {
                window.animator().setFrame(finalFrame, display: true)
            }
        }

        let firstStageStart: TimeInterval = reduceMotion
            ? 0.04
            : windowAnimationDuration + 0.06
        let firstStageStagger: TimeInterval = reduceMotion ? 0 : 0.09
        let firstStageDuration: TimeInterval = reduceMotion ? 0.20 : 0.72
        let secondStageStart = firstStageStart
            + firstStageStagger
            + firstStageDuration
            + (reduceMotion ? 1.08 : 1.18)
        let thirdStageStart = secondStageStart + 2.0

        for (index, view) in revealViews.enumerated() {
            let delay: TimeInterval
            switch index {
            case 0:
                delay = firstStageStart
            case 1:
                delay = firstStageStart + firstStageStagger
            case 2:
                delay = secondStageStart
            case 3:
                delay = thirdStageStart - 0.25
            default:
                let thirdStageStagger = reduceMotion
                    ? 0
                    : Double(index - 3) * 0.09
                delay = thirdStageStart + thirdStageStagger
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                [weak self, weak window, weak view] in
                guard
                    let self,
                    let window,
                    let view,
                    self.permissionSetupWindow === window
                else { return }

                if !reduceMotion, let layer = view.layer {
                    let slideAnimation = CABasicAnimation(keyPath: "transform")
                    slideAnimation.fromValue = CATransform3DMakeTranslation(0, 12, 0)
                    slideAnimation.toValue = CATransform3DIdentity
                    slideAnimation.duration = 0.72
                    slideAnimation.timingFunction = CAMediaTimingFunction(
                        controlPoints: 0.16,
                        0.84,
                        0.30,
                        1.00
                    )
                    layer.transform = CATransform3DIdentity
                    layer.add(slideAnimation, forKey: "permissionEntranceSlide")
                }

                NSAnimationContext.runAnimationGroup { context in
                    context.duration = reduceMotion ? 0.20 : 0.62
                    context.timingFunction = CAMediaTimingFunction(
                        controlPoints: 0.16,
                        0.84,
                        0.30,
                        1.00
                    )
                    view.animator().alphaValue = 1
                }
            }
        }

        let armReturnKeyDelay = reduceMotion ? 0.3 : windowAnimationDuration + 0.5
        DispatchQueue.main.asyncAfter(deadline: .now() + armReturnKeyDelay) { [weak self] in
            guard let self, self.onboardingCurrentStep == 1 else { return }
            self.permissionSetupContinueButton?.keyEquivalent = "\r"
        }

        guard !reduceMotion else { return }
        let welcomeWaveDelay = windowAnimationDuration + 0.54
        DispatchQueue.main.asyncAfter(deadline: .now() + welcomeWaveDelay) {
            [weak self, weak window, weak welcomeEmojiView] in
            guard
                let self,
                let window,
                let welcomeEmojiView,
                self.permissionSetupWindow === window
            else { return }
            self.animateWelcomeEmojiWave(welcomeEmojiView)
        }
    }

    private func animateWelcomeEmojiWave(_ emojiView: NSView) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        emojiView.wantsLayer = true
        emojiView.layoutSubtreeIfNeeded()
        guard let layer = emojiView.layer else { return }

        let wristAnchor = CGPoint(x: 0.46, y: -0.12)
        let oldAnchor = layer.anchorPoint
        let oldPosition = layer.position
        layer.anchorPoint = wristAnchor
        layer.position = CGPoint(
            x: oldPosition.x + ((wristAnchor.x - oldAnchor.x) * layer.bounds.width),
            y: oldPosition.y + ((wristAnchor.y - oldAnchor.y) * layer.bounds.height)
        )

        func cartoonHandTransform(
            rotation: CGFloat,
            horizontalScale: CGFloat,
            shear: CGFloat
        ) -> CATransform3D {
            var transform = CGAffineTransform(rotationAngle: rotation)
            transform = transform.concatenating(
                CGAffineTransform(
                    a: horizontalScale,
                    b: shear * 0.28,
                    c: shear,
                    d: 1,
                    tx: 0,
                    ty: 0
                )
            )
            return CATransform3DMakeAffineTransform(transform)
        }

        let wave = CAKeyframeAnimation(keyPath: "transform")
        wave.values = [
            cartoonHandTransform(rotation: 0, horizontalScale: 1, shear: 0),
            cartoonHandTransform(rotation: -0.07, horizontalScale: 0.99, shear: -0.018),
            cartoonHandTransform(rotation: 0.105, horizontalScale: 1.014, shear: 0.026),
            cartoonHandTransform(rotation: -0.082, horizontalScale: 0.992, shear: -0.021),
            cartoonHandTransform(rotation: 0.06, horizontalScale: 1.008, shear: 0.016),
            cartoonHandTransform(rotation: -0.032, horizontalScale: 0.996, shear: -0.009),
            cartoonHandTransform(rotation: 0.012, horizontalScale: 1.002, shear: 0.004),
            cartoonHandTransform(rotation: 0, horizontalScale: 1, shear: 0),
            cartoonHandTransform(rotation: 0, horizontalScale: 1, shear: 0)
        ]
        wave.keyTimes = [0, 0.035, 0.07, 0.105, 0.14, 0.175, 0.21, 0.235, 1]
        wave.timingFunctions = (0..<8).map { _ in
            CAMediaTimingFunction(name: .easeInEaseOut)
        }
        wave.duration = 10
        wave.repeatCount = .infinity
        wave.calculationMode = .cubic
        wave.isRemovedOnCompletion = true
        layer.add(wave, forKey: "welcomeWave")
    }

    @objc private func highFiveWelcomeHand(_ sender: NSButton) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }

        sender.wantsLayer = true
        guard let layer = sender.layer else { return }

        let highFive = CAKeyframeAnimation(keyPath: "transform.scale")
        highFive.values = [1, 1.28, 0.97, 1.035, 1]
        highFive.keyTimes = [0, 0.30, 0.58, 0.80, 1]
        highFive.timingFunctions = [
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut),
            CAMediaTimingFunction(name: .easeOut),
            CAMediaTimingFunction(name: .easeInEaseOut)
        ]
        highFive.duration = 0.56
        highFive.calculationMode = .cubic

        layer.removeAnimation(forKey: "welcomeHighFive")
        layer.add(highFive, forKey: "welcomeHighFive")
    }

    @objc private func continuePermissionSetup() {
        guard permissionSetupInProgress, onboardingCurrentStep == 1, !permissionContinuePending,
              !permissionRelaunchScheduled, !isQuitting,
              automaticSuspensionReasons.isEmpty else { return }
        permissionContinueGeneration += 1
        let generation = permissionContinueGeneration
        permissionContinuePending = true
        permissionContinueCheckIsSlow = false
        renderPermissionSetupState()
        // A quick check keeps the descriptions as they are. Only a slow one
        // says "Checking…", so nothing flashes before the next page.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self, self.isPermissionCompletionCurrent(generation) else { return }
            self.permissionContinueCheckIsSlow = true
            self.renderPermissionSetupState()
        }
        // Check authorization first, then actual access in this running process.
        permissionMonitor.refresh(force: true) { [weak self] snapshot in
            guard let self, self.isPermissionCompletionCurrent(generation) else { return }
            guard snapshot?.allGranted == true else {
                self.finishPermissionCompletionAttempt()
                return
            }
            self.permissionContinuePending = false
            self.renderPermissionSetupState()
            self.transitionToOnboardingStep2()
            self.runtimePermissionAccess.refresh {}
        }
    }

    private func transitionToOnboardingStep2() {
        guard onboardingCurrentStep == 1,
              let step1 = permissionSetupFirstPageView,
              let step2 = permissionSetupKeyboardSettingsView else { return }
        onboardingCurrentStep = 2
        permissionSetupContinueButton?.keyEquivalent = ""
        step2.prepareForOnboarding(
            applyDefaults: !UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey)
        )
        permissionSetupExtrasView?.refresh()
        // Back and Get Started go where Quit and Continue are, measured while
        // both pages are laid out, since the welcome page's footer can move.
        if let footer = permissionSetupFooterRow, let contentView = step2.superview {
            NSLayoutConstraint.activate(permissionSetupKeyboardPageConstraints)
            contentView.layoutSubtreeIfNeeded()
            let footerBottom = footer.convert(footer.bounds, to: nil).minY
            let pageBottom = step2.convert(step2.bounds, to: nil).minY
            step2.footerBottomInset = max(0, footerBottom - pageBottom)
        }
        slideOnboardingPage(from: step1, to: step2, incomingConstraints: permissionSetupKeyboardPageConstraints,
                            forward: true) { [weak self] in
            self?.resizePermissionSetupWindow(for: 2)
        }
    }

    private func transitionFromOnboardingStep2ToStep1() {
        guard onboardingCurrentStep == 2,
              let step1 = permissionSetupFirstPageView,
              let step2 = permissionSetupKeyboardSettingsView else { return }
        onboardingCurrentStep = 1
        permissionSetupContinueButton?.keyEquivalent = "\r"
        slideOnboardingPage(from: step2, to: step1, incomingConstraints: permissionSetupFirstPageConstraints,
                            forward: false) { [weak self] in
            self?.resizePermissionSetupWindow(for: 1)
        }
    }

    private func slideOnboardingPage(
        from outgoing: NSView,
        to incoming: NSView,
        incomingConstraints: [NSLayoutConstraint],
        forward: Bool,
        completion: @escaping () -> Void
    ) {
        onboardingTransitionGeneration &+= 1
        let generation = onboardingTransitionGeneration
        // Both pages share the window size, so the incoming page can be laid
        // out in place before anything moves.
        NSLayoutConstraint.activate(incomingConstraints)
        OnboardingPageLayout.slide(
            from: outgoing,
            to: incoming,
            forward: forward,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            isCurrent: { [weak self] in self?.onboardingTransitionGeneration == generation },
            completion: completion
        )
    }

    private func resizePermissionSetupWindow(for step: Int) {
        guard let window = permissionSetupWindow else { return }
        NSLayoutConstraint.deactivate(permissionSetupFirstPageConstraints + permissionSetupKeyboardPageConstraints)
        NSLayoutConstraint.activate(step == 1 ? permissionSetupFirstPageConstraints : permissionSetupKeyboardPageConstraints)
        let visibleFrame = (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
        let size = OnboardingPageLayout.windowSize(visibleFrame: visibleFrame)
        var frame = window.frame
        // Keep the title and close button stationary across page transitions.
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        if let visibleFrame {
            frame.origin.y = min(max(frame.minY, visibleFrame.minY + 12),
                                 visibleFrame.maxY - 12 - frame.height)
        }
        window.setFrame(frame, display: true)
    }

    private func setSeparateSpacesFromOnboarding(_ enabled: Bool) {
        let result = separateSpacesPreferenceController.setEnabled(enabled)
        permissionSetupSeparateSpacesRowView?.update(separateSpacesPreferenceController.snapshot)
        switch result {
        case .changed, .unchanged:
            return
        case .managed, .unavailable, .failed:
            guard let window = permissionSetupWindow else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Unable to change Displays have separate Spaces"
            alert.informativeText = result == .managed
                ? "This macOS setting is managed by your organization."
                : "macOS did not confirm the change. The switch reflects the last observed setting. You can change it in System Settings > Desktop & Dock > Mission Control."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.openDesktopAndDockSettings()
            }
        }
    }

    private func refreshSeparateSpacesOnboardingRow(force: Bool = true) {
        guard !isQuitting, onboardingCurrentStep == 1, permissionSetupWindow?.isVisible == true,
              let row = permissionSetupSeparateSpacesRowView else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now >= nextSeparateSpacesRefresh else { return }
        nextSeparateSpacesRefresh = now + 1
        let previous = separateSpacesPreferenceController.snapshot
        let observed = separateSpacesPreferenceController.refresh()
        // Do not reset the native switch animation on every polling tick.
        if force || observed != previous { row.update(observed) }
    }

    private func finishOnboardingFromKeyboardSettings() {
        guard permissionSetupInProgress, onboardingCurrentStep == 2, !permissionContinuePending,
              !permissionRelaunchScheduled, !isQuitting,
              automaticSuspensionReasons.isEmpty else { return }
        permissionContinueGeneration += 1
        let generation = permissionContinueGeneration
        permissionContinuePending = true
        permissionContinueCheckIsSlow = false

        permissionMonitor.refresh(force: true) { [weak self] snapshot in
            guard let self, self.isPermissionCompletionCurrent(generation) else { return }
            guard snapshot?.allGranted == true else {
                self.finishPermissionCompletionAttempt()
                self.transitionFromOnboardingStep2ToStep1()
                return
            }
            self.runtimePermissionAccess.refresh { [weak self] in
                guard let self, self.isPermissionCompletionCurrent(generation) else { return }
                self.confirmPermissionCompletion(generation: generation)
            }
        }
    }

    private func isPermissionCompletionCurrent(_ generation: Int) -> Bool {
        permissionContinueGeneration == generation && permissionContinuePending
            && permissionSetupInProgress && !permissionRelaunchScheduled
            && !isQuitting && automaticSuspensionReasons.isEmpty
    }

    private func finishPermissionCompletionAttempt() {
        permissionContinuePending = false
        permissionContinueGeneration += 1
        renderPermissionSetupState()
        updateDockAwayMenuState()
    }

    private func confirmPermissionCompletion(generation: Int, initializationFailed: Bool = false) {
        permissionMonitor.refresh(force: true) { [weak self] snapshot in
            guard let self, self.isPermissionCompletionCurrent(generation) else { return }
            let decision = PermissionCompletionDecision.decide(
                authorization: snapshot,
                runtime: initializationFailed ? nil : self.runtimePermissionAccess.snapshot
            )
            switch decision {
            case .remainInSetup:
                self.finishPermissionCompletionAttempt()
            case .continueInPlace:
                self.finishPermissionSetupInPlace(generation: generation)
            case .restart:
                self.permissionConfirmation.request(.onboarding)
                MajorReleaseOnboarding.markCompleted()
                UserDefaults.standard.set(true, forKey: Self.permissionSetupCompletedKey)
                self.dismissPermissionSetup()
                self.scheduleRelaunchAfterPermissionSetup()
            }
        }
    }

    private func finishPermissionSetupInPlace(generation: Int) {
        guard isPermissionCompletionCurrent(generation) else { return }
        // Allow initialization only during this synchronous, user-approved
        // handoff. Keep the window available until monitoring has started.
        permissionSetupInProgress = false
        startMonitoringIfAllowed(resetState: true)
        permissionSetupInProgress = true
        guard dockWatcher?.isRunning == true,
              accessibilityAccessGranted, inputMonitoringAccessGranted else {
            dockWatcher?.stop()
            multitouch.stop()
            // Initialization failure is not evidence of a permission grant.
            // Reconfirm before falling back, rather than blindly restarting.
            confirmPermissionCompletion(generation: generation, initializationFailed: true)
            return
        }
        permissionConfirmation.request(.onboarding)
        MajorReleaseOnboarding.markCompleted()
        dismissPermissionSetup(preservingPermissionState: true)
        completePermissionSetup()
    }

    @objc private func cancelPermissionSetup() {
        MajorReleaseOnboarding.markDismissed()
        dismissPermissionSetup()
        NSApp.terminate(self)
    }

    @objc private func closePermissionSetup() {
        permissionSetupRequested = false
        // Closing is not completion or quitting. Keep permission monitoring alive
        // and leave unfinished setup available from the menu-bar recovery action.
        // Someone who finished the tour before goes back to normal recovery.
        MajorReleaseOnboarding.markDismissed()
        dismissPermissionSetup(preservingPermissionState: true)
        updateDockAwayMenuState()
        permissionMonitor.refresh(force: true)
    }

    private func dismissPermissionSetup(preservingPermissionState: Bool = false) {
        sapoSetupGuidePopover.close()
        accessibilitySettingsVisitInProgress = false
        separateSpacesPreferenceController.stopObserving()
        permissionSetupTimer?.invalidate()
        permissionSetupTimer = nil
        permissionSetupWindow?.orderOut(nil)
        permissionSetupWindow = nil
        permissionSetupView = nil
        permissionSetupContinueButton = nil
        permissionSetupLaunchAtLoginRowView = nil
        permissionSetupDesktopManagerRowView = nil
        permissionSetupSeparateSpacesRowView = nil
        nextSeparateSpacesRefresh = 0
        permissionSetupKeyboardSettingsView = nil
        permissionSetupExtrasView = nil
        permissionSetupFirstPageView = nil
        permissionSetupFirstPageConstraints.removeAll()
        permissionSetupKeyboardPageConstraints.removeAll()
        onboardingCurrentStep = 1
        permissionSetupInProgress = false
        permissionContinuePending = false
        permissionContinueGeneration += 1
        updatePermissionHealthTimerState()
        if !preservingPermissionState {
            permissionMonitor.stop()
            runtimePermissionAccess.invalidate()
        }
    }

    private func scheduleRelaunchAfterPermissionSetup(automaticRecovery: Bool = false) {
        guard !permissionRelaunchScheduled, !isQuitting else { return }
        permissionRelaunchScheduled = true
        permissionRelaunchIsAutomatic = automaticRecovery
        UserDefaults.standard.set(!dockAwayEnabled, forKey: Self.permissionRelaunchWasPausedKey)

        // Give the setup window a brief moment to dismiss before the new
        // process takes over, keeping the restart quiet and intentional.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
            guard let self, !self.isQuitting, self.permissionRelaunchScheduled else { return }
            if automaticRecovery {
                // Recheck after the presentation delay. Revocation or sleep
                // during the handoff must not turn a stale grant into a restart.
                self.permissionMonitor.refresh(force: true) { [weak self] snapshot in
                    guard let self, !self.isQuitting, self.permissionRelaunchScheduled else { return }
                    guard snapshot?.allGranted == true,
                          self.automaticSuspensionReasons.isEmpty else {
                        self.cancelAutomaticPermissionRelaunch()
                        self.updateDockAwayMenuState()
                        return
                    }
                    self.performPermissionRelaunch(automaticRecovery: true)
                }
            } else {
                self.performPermissionRelaunch(automaticRecovery: false)
            }
        }
    }

    private func cancelAutomaticPermissionRelaunch() {
        guard permissionRelaunchScheduled, permissionRelaunchIsAutomatic,
              !isPermissionRelaunching else { return }
        permissionRelaunchScheduled = false
        permissionRelaunchIsAutomatic = false
        permissionRecovery.allowRetry()
        UserDefaults.standard.removeObject(forKey: Self.automaticPermissionRelaunchAttemptedKey)
        UserDefaults.standard.removeObject(forKey: Self.permissionRelaunchWasPausedKey)
    }

    private func performPermissionRelaunch(automaticRecovery: Bool) {
        isPermissionRelaunching = true
        do {
            try launchRelaunchHelper()
            NSApp.terminate(nil)
        } catch {
            isPermissionRelaunching = false
            permissionRelaunchScheduled = false
            permissionRelaunchIsAutomatic = false
            UserDefaults.standard.removeObject(forKey: Self.permissionRelaunchWasPausedKey)
            if !automaticRecovery { presentPermissionSetup() }
            permissionMonitor.refresh(force: true)
            updateDockAwayMenuState()
            dockAwayDebugLog("⚠️ Could not prepare DockAway relaunch after restoring permissions: \(error)")
        }
    }

    private func launchRelaunchHelper() throws {
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = [
            "-c",
            """
            old_pid="$1"
            app_path="$2"
            while /bin/kill -0 "$old_pid" 2>/dev/null; do
                /bin/sleep 0.1
            done
            exec /usr/bin/open -n "$app_path"
            """,
            "DockAway-permission-relaunch",
            String(ProcessInfo.processInfo.processIdentifier),
            Bundle.main.bundlePath
        ]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        try helper.run()
    }

    private func completePermissionSetup() {
        guard !permissionSetupInProgress, !MajorReleaseOnboarding.needsPresentation(),
              permissionMonitor.snapshot?.allGranted == true,
              accessibilityAccessGranted, inputMonitoringAccessGranted else { return }
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.permissionSetupCompletedKey) {
            permissionConfirmation.request(.onboarding)
        }
        defaults.set(true, forKey: Self.permissionSetupCompletedKey)
        defaults.removeObject(forKey: Self.automaticPermissionRelaunchAttemptedKey)

        if dockWatcher == nil {
            dockWatcher = DockWatcher()
        }
        // Apply only after this process has usable access, whether onboarding
        // completed in place or a fallback relaunch was needed.
        removeInitialDockRevealDelayIfNeeded()
        startMonitoringIfAllowed()
        ensureDockAwayIsOn()
        startupDockRestart.requestIfReady()
        updateDockAwayMenuState()

        if permissionConfirmation.beginPresentation() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in
                self?.showStartedPopoverAfterDockRestart()
            }
        }
    }

    private func showStartedPopoverAfterDockRestart() {
        guard !isQuitting, !permissionRelaunchScheduled, !permissionSetupInProgress,
              completedPermissionOnboarding,
              accessibilityAccessGranted, inputMonitoringAccessGranted,
              automaticSuspensionReasons.isEmpty else {
            permissionConfirmation.deferPresentation()
            return
        }
        guard !dockSettingsRestartInProgress else {
            // Confirm startup only after the replacement is ready. This does
            // not alter the confetti button's interaction/dismissal cooldown.
            DockLifecycleRunLoop.schedule(after: 0.25) { [weak self] in
                self?.showStartedPopoverAfterDockRestart()
            }
            return
        }
        guard let reason = permissionConfirmation.pendingReason else {
            permissionConfirmation.deferPresentation()
            return
        }
        if showDockAwayStartedPopover(reason: reason) {
            permissionConfirmation.didPresent(reason)
        } else {
            permissionConfirmation.deferPresentation()
        }
    }

    private func showDockAwayStartedPopover(reason: PermissionCompletionConfirmation.Reason) -> Bool {
        return showMenuBarPopover(
            symbolName: "checkmark.circle.fill",
            symbolDescription: reason.accessibilityDescription,
            symbolColor: .systemGreen,
            title: reason.title,
            detail: "You can manage it here from the menu bar.",
            contentSize: NSSize(width: 275, height: 60),
            celebrationEmoji: "🎉"
        )
    }

    private func showPermissionRevokedPopover() {
        guard
            !permissionSetupInProgress,
            !permissionRelaunchScheduled,
            UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey)
        else { return }

        let title: String
        let detail: String
        if accessibilityPermissionMissing && inputMonitoringPermissionMissing {
            title = "DockAway permissions were revoked"
            detail = "Restore DockAway’s access in System Settings. DockAway will resume automatically."
        } else if accessibilityPermissionMissing && accessibilityPermissionPartiallyGranted {
            title = "DockAway needs access to all apps"
            detail = "Allow all apps in System Settings › Privacy & Security › System & App Protection Override. DockAway will resume automatically."
        } else if accessibilityPermissionMissing {
            title = AccessibilityTrust.usesSystemProtectionOverride
                ? "System & App Protection Override was revoked"
                : "Accessibility permission was revoked"
            detail = "Restore DockAway’s access in System Settings. DockAway will resume automatically."
        } else if inputMonitoringPermissionMissing {
            title = "Input Monitoring permission was revoked"
            detail = "Gesture detection is paused. Restore access in System Settings to resume automatically."
        } else {
            return
        }

        showMenuBarPopover(
            symbolName: "exclamationmark.triangle.fill",
            symbolDescription: "DockAway permission required",
            symbolColor: .systemOrange,
            title: title,
            detail: detail,
            contentSize: NSSize(width: 325, height: 76)
        )
    }

    /// The width a wrapping label needs to keep its line breaks: its longest
    /// line, without the space a wrapped line ends in, plus the 2 pt the label
    /// keeps on each side of its text.
    private static func widestLine(of label: NSTextField, within width: CGFloat) -> CGFloat {
        let padding: CGFloat = 2
        let storage = NSTextStorage(string: label.stringValue,
                                    attributes: [.font: label.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)])
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = padding
        layout.addTextContainer(container)
        let text = storage.string as NSString
        var widest: CGFloat = 0
        layout.enumerateLineFragments(forGlyphRange: layout.glyphRange(for: container)) { _, _, _, glyphs, _ in
            var characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            while characters.length > 0,
                  let scalar = UnicodeScalar(text.character(at: NSMaxRange(characters) - 1)),
                  CharacterSet.whitespacesAndNewlines.contains(scalar) {
                characters.length -= 1
            }
            guard characters.length > 0 else { return }
            let trimmed = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            widest = max(widest, layout.boundingRect(forGlyphRange: trimmed, in: container).maxX)
        }
        return widest > 0 ? min(width, widest + padding) : width
    }

    @discardableResult
    private func showMenuBarPopover(
        symbolName: String,
        symbolDescription: String,
        symbolColor: NSColor,
        title: String,
        detail: String,
        contentSize: NSSize,
        celebrationEmoji: String? = nil
    ) -> Bool {
        guard let statusButton = statusItem?.button,
              statusButton.window?.isVisible == true else { return false }

        closeStartedPopover()

        let statusImage = NSImageView()
        statusImage.image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: symbolDescription
        )
        statusImage.contentTintColor = symbolColor
        statusImage.imageScaling = .scaleProportionallyDown
        statusImage.translatesAutoresizingMaskIntoConstraints = false
        // As wide as the symbol itself, so no empty margin sits to its left.
        let iconWidth = ceil(statusImage.image?.size.width ?? 16)
        NSLayoutConstraint.activate([
            statusImage.widthAnchor.constraint(equalToConstant: iconWidth),
            statusImage.heightAnchor.constraint(equalToConstant: 28)
        ])

        let titleLabel = celebrationEmoji == nil
            ? NSTextField(wrappingLabelWithString: title)
            : NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.maximumNumberOfLines = celebrationEmoji == nil ? 2 : 1
        if celebrationEmoji != nil {
            titleLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        }

        let titleView: NSView
        let celebrationButton: NSButton?
        if let celebrationEmoji {
            // Keep Apple Color Emoji out of the vibrant button-title rendering
            // path. A non-template image preserves its colors on bright backdrops.
            let emojiText = NSAttributedString(
                string: celebrationEmoji,
                attributes: [.font: NSFont.systemFont(ofSize: 14)]
            )
            let emojiSize = emojiText.size()
            let emojiImage = NSImage(
                size: NSSize(width: ceil(emojiSize.width), height: ceil(emojiSize.height)),
                flipped: false
            ) { rect in
                emojiText.draw(at: NSPoint(
                    x: (rect.width - emojiSize.width) / 2,
                    y: (rect.height - emojiSize.height) / 2
                ))
                return true
            }
            emojiImage.isTemplate = false
            let emojiButton = PopoverCelebrationButton(
                image: emojiImage,
                target: self,
                action: #selector(replayStartedPopoverConfetti(_:))
            )
            emojiButton.interactionBegan = { [weak self] in
                dockAwayDebugLog("Startup confetti button press began")
                self?.startedPopoverCooldown.interactionBegan()
            }
            emojiButton.interactionEnded = { [weak self] in
                dockAwayDebugLog("Startup confetti button press ended")
                self?.startedPopoverCooldown.interactionEnded()
            }
            emojiButton.font = .systemFont(ofSize: 14)
            emojiButton.isBordered = false
            emojiButton.focusRingType = .none
            emojiButton.toolTip = "Celebrate again"
            emojiButton.setAccessibilityLabel("Celebrate again")
            emojiButton.setContentHuggingPriority(.required, for: .horizontal)

            let titleStack = NSStackView(views: [titleLabel, emojiButton])
            titleStack.orientation = .horizontal
            titleStack.alignment = .firstBaseline
            titleStack.spacing = 3
            titleView = titleStack
            celebrationButton = emojiButton
        } else {
            titleView = titleLabel
            celebrationButton = nil
        }

        let detailLabel = NSTextField(wrappingLabelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.maximumNumberOfLines = 2

        let textStack = NSStackView(views: [titleView, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 3

        let stack = NSStackView(views: [statusImage, textStack])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 11
        stack.translatesAutoresizingMaskIntoConstraints = false

        // A label draws its text a few points inside its frame, so a row
        // ending in text gets less margin to match the space left of the icon.
        let leadingMargin: CGFloat = 14
        let trailingMargin: CGFloat = celebrationButton != nil ? 14 : 10
        let textInset = leadingMargin + iconWidth + stack.spacing + trailingMargin
        var fittedContentSize = contentSize
        if celebrationButton != nil {
            // Preserve the one-line title and emoji without compressing either
            // when the confirmation uses the longer restart wording.
            fittedContentSize.width = max(contentSize.width, ceil(titleView.fittingSize.width) + textInset)
        } else {
            // Wrapped text rarely fills its line, which left a wide gap on the
            // right. Narrow the popover to the longest line it actually has.
            let available = contentSize.width - textInset
            let usedWidth = [titleLabel, detailLabel]
                .map { Self.widestLine(of: $0, within: available) }
                .max() ?? available
            fittedContentSize.width = min(contentSize.width, ceil(usedWidth) + textInset)
        }
        let contentView = NSView(frame: NSRect(origin: .zero, size: fittedContentSize))
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: leadingMargin),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -trailingMargin),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])

        let viewController = NSViewController()
        viewController.view = contentView

        let popover = NSPopover()
        popover.animates = true
        popover.behavior = .applicationDefined
        popover.contentSize = contentView.frame.size
        popover.contentViewController = viewController
        // Keep only the timed startup confirmation independent of the native
        // status-item window. Permission notices retain their existing anchor.
        let anchor = celebrationButton != nil ? PopoverPresentationAnchor(positioningView: statusButton) : nil
        let positioningView = anchor?.view ?? statusButton
        startedPopoverAnchor = anchor
        popover.show(
            relativeTo: positioningView.bounds,
            of: positioningView,
            preferredEdge: .minY
        )
        guard popover.isShown else {
            popover.close()
            anchor?.close()
            startedPopoverAnchor = nil
            return false
        }
        startedPopover = popover
        startedPopoverContentView = contentView
        startedPopoverCelebrationButton = celebrationButton
        dockAwayDebugLog("Startup popover shown window=\(contentView.window?.windowNumber ?? 0)")
        monitorStartedPopoverDismissal()

        if let celebrationButton {
            startedPopoverCooldown.start()
            DispatchQueue.main.async { [weak self, weak celebrationButton, weak contentView, weak popover] in
                guard
                    let self,
                    let celebrationButton,
                    let contentView,
                    let popover,
                    self.startedPopover === popover
                else { return }
                contentView.layoutSubtreeIfNeeded()
                self.animatePopoverConfetti(
                    from: celebrationButton,
                    in: contentView
                )
            }
        }
        return true
    }

    @objc private func replayStartedPopoverConfetti(_ sender: NSButton) {
        guard
            sender === startedPopoverCelebrationButton,
            let contentView = startedPopoverContentView,
            startedPopover != nil
        else { return }

        dockAwayDebugLog("Startup confetti button action")
        startedPopoverCooldown.interactionPerformed()
        animatePopoverConfetti(from: sender, in: contentView)
    }

    private func animatePopoverConfetti(from emojiLabel: NSView, in contentView: NSView) {
        guard
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let popoverWindow = contentView.window
        else { return }

        let emojiFrameInWindow = emojiLabel.convert(emojiLabel.bounds, to: nil)
        let emojiFrameOnScreen = popoverWindow.convertToScreen(emojiFrameInWindow)
        let emitterPoint = CGPoint(
            x: emojiFrameOnScreen.midX,
            y: emojiFrameOnScreen.midY
        )
        let overlaySize = NSSize(width: 250, height: 230)
        var overlayFrame = NSRect(
            x: emitterPoint.x - 34,
            y: emitterPoint.y - 112,
            width: overlaySize.width,
            height: overlaySize.height
        )
        if let screenFrame = popoverWindow.screen?.frame {
            overlayFrame.origin.x = min(
                max(overlayFrame.minX, screenFrame.minX),
                screenFrame.maxX - overlayFrame.width
            )
            overlayFrame.origin.y = min(
                max(overlayFrame.minY, screenFrame.minY),
                screenFrame.maxY - overlayFrame.height
            )
        }

        let overlayView = NSView(frame: NSRect(origin: .zero, size: overlaySize))
        overlayView.wantsLayer = true
        overlayView.layer?.backgroundColor = NSColor.clear.cgColor
        overlayView.layer?.masksToBounds = true

        let overlayWindow = NSPanel(
            contentRect: overlayFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        overlayWindow.isOpaque = false
        overlayWindow.backgroundColor = .clear
        overlayWindow.hasShadow = false
        overlayWindow.ignoresMouseEvents = true
        overlayWindow.isReleasedWhenClosed = false
        overlayWindow.isFloatingPanel = true
        overlayWindow.hidesOnDeactivate = false
        overlayWindow.animationBehavior = .none
        overlayWindow.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle
        ]
        overlayWindow.level = NSWindow.Level(
            rawValue: popoverWindow.level.rawValue + 1
        )
        overlayWindow.contentView = overlayView
        overlayWindow.orderFrontRegardless()
        startedPopoverConfettiWindows.append(overlayWindow)

        let origin = CGPoint(
            x: emitterPoint.x - overlayFrame.minX,
            y: emitterPoint.y - overlayFrame.minY
        )
        let colors: [NSColor] = [
            .systemPink,
            .systemYellow,
            .systemBlue,
            .systemGreen,
            .systemPurple,
            .systemOrange
        ]
        let animationStart = CACurrentMediaTime() + 0.08

        func cubicPoint(
            from start: CGPoint,
            control1: CGPoint,
            control2: CGPoint,
            to end: CGPoint,
            progress: CGFloat
        ) -> CGPoint {
            let inverse = 1 - progress
            let startWeight = inverse * inverse * inverse
            let firstControlWeight = 3 * inverse * inverse * progress
            let secondControlWeight = 3 * inverse * progress * progress
            let endWeight = progress * progress * progress
            return CGPoint(
                x: start.x * startWeight
                    + control1.x * firstControlWeight
                    + control2.x * secondControlWeight
                    + end.x * endWeight,
                y: start.y * startWeight
                    + control1.y * firstControlWeight
                    + control2.y * secondControlWeight
                    + end.y * endWeight
            )
        }

        let particleCount = 22
        for index in 0..<particleCount {
            let particle = CALayer()
            let particleSize: CGSize
            switch index % 3 {
            case 0:
                let diameter = CGFloat.random(in: 3.0...4.5)
                particleSize = CGSize(width: diameter, height: diameter)
            case 1:
                particleSize = CGSize(
                    width: CGFloat.random(in: 2.5...3.8),
                    height: CGFloat.random(in: 6.0...8.0)
                )
            default:
                particleSize = CGSize(
                    width: CGFloat.random(in: 3.0...4.5),
                    height: CGFloat.random(in: 5.0...7.0)
                )
            }
            particle.bounds = CGRect(origin: .zero, size: particleSize)
            particle.position = origin
            particle.backgroundColor = colors[index % colors.count].cgColor
            particle.cornerRadius = index % 3 == 0
                ? particleSize.width / 2
                : min(particleSize.width, particleSize.height) * 0.34
            overlayView.layer?.addSublayer(particle)

            let fanPosition = CGFloat(index) / CGFloat(particleCount - 1)
            let launchAngleDegrees = 18
                + (56 * fanPosition)
                + CGFloat.random(in: -3.5...3.5)
            let launchAngle = launchAngleDegrees * .pi / 180
            let launchDistance = CGFloat.random(in: 66...104)
            let apexOffset = CGPoint(
                x: cos(launchAngle) * launchDistance,
                y: min(sin(launchAngle) * launchDistance, 78)
            )
            let fallHorizontalTravel = CGFloat.random(in: 18...44)
            let fallDistance = CGFloat.random(in: 68...106)
            let apex = CGPoint(
                x: origin.x + apexOffset.x,
                y: origin.y + apexOffset.y
            )
            let landing = CGPoint(
                x: apex.x + fallHorizontalTravel,
                y: apex.y - fallDistance
            )

            let apexTime: CGFloat = 0.46
            let horizontalApexVelocity = CGFloat.random(in: 72...92)
            let launchControl = CGPoint(
                x: origin.x + apexOffset.x * 0.36,
                y: origin.y + apexOffset.y * 0.46
            )
            let ascentControl = CGPoint(
                x: apex.x - horizontalApexVelocity * apexTime / 3,
                y: apex.y
            )
            let descentControl = CGPoint(
                x: apex.x + horizontalApexVelocity * (1 - apexTime) / 3,
                y: apex.y
            )
            let landingControl = CGPoint(
                x: landing.x - fallHorizontalTravel * 0.42,
                y: landing.y + fallDistance * 0.42
            )

            let sampleCount = 72
            let positionValues: [NSValue] = (0...sampleCount).map { sample in
                let progress = CGFloat(sample) / CGFloat(sampleCount)
                let point: CGPoint
                if progress <= apexTime {
                    point = cubicPoint(
                        from: origin,
                        control1: launchControl,
                        control2: ascentControl,
                        to: apex,
                        progress: progress / apexTime
                    )
                } else {
                    point = cubicPoint(
                        from: apex,
                        control1: descentControl,
                        control2: landingControl,
                        to: landing,
                        progress: (progress - apexTime) / (1 - apexTime)
                    )
                }
                return NSValue(point: point)
            }

            let position = CAKeyframeAnimation(keyPath: "position")
            position.values = positionValues
            position.calculationMode = .linear

            let opacity = CAKeyframeAnimation(keyPath: "opacity")
            opacity.values = [0, 1, 1, 0]
            opacity.keyTimes = [0, 0.10, 0.76, 1]

            let rotation = CABasicAnimation(keyPath: "transform.rotation")
            rotation.fromValue = 0
            rotation.toValue = CGFloat.random(in: -2.5...2.5) * .pi

            let scale = CAKeyframeAnimation(keyPath: "transform.scale")
            scale.values = [0.72, 1, 0.92]
            scale.keyTimes = [0, 0.28, 1]

            let group = CAAnimationGroup()
            group.animations = [position, opacity, rotation, scale]
            group.duration = Double.random(in: 1.95...2.30)
            group.beginTime = animationStart
                + Double(index % 6) * 0.06
                + Double(index / 6) * 0.13
            group.fillMode = .backwards
            particle.opacity = 0
            particle.add(group, forKey: "popoverConfetti")
        }

        emojiLabel.wantsLayer = true
        let emojiPop = CAKeyframeAnimation(keyPath: "transform.scale")
        emojiPop.values = [1, 1.18, 0.96, 1]
        emojiPop.keyTimes = [0, 0.34, 0.68, 1]
        emojiPop.duration = 0.72
        emojiPop.beginTime = animationStart
        emojiPop.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        emojiLabel.layer?.add(emojiPop, forKey: "celebrationPop")

        let closeWorkItem = DispatchWorkItem { [weak self, weak overlayWindow] in
            guard let self, let overlayWindow else { return }
            overlayWindow.orderOut(nil)
            self.startedPopoverConfettiWindows.removeAll { $0 === overlayWindow }
        }
        startedPopoverConfettiCloseWorkItems.append(closeWorkItem)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.35, execute: closeWorkItem)
    }

    private func closeStartedPopoverConfetti() {
        startedPopoverConfettiCloseWorkItems.forEach { $0.cancel() }
        startedPopoverConfettiCloseWorkItems.removeAll()
        startedPopoverConfettiWindows.forEach { $0.orderOut(nil) }
        startedPopoverConfettiWindows.removeAll()
    }

    private func monitorStartedPopoverDismissal() {
        removeStartedPopoverEventMonitors()
        guard let popover = startedPopover else { return }

        let mouseEvents: NSEvent.EventTypeMask = [
            .leftMouseDown,
            .rightMouseDown,
            .otherMouseDown
        ]
        startedPopoverLocalEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: mouseEvents
        ) { [weak self, weak popover] event in
            guard let self, let popover, self.startedPopover === popover else { return event }
            // Use the event's window, not the cursor's later position. Native
            // button tracking and clicks within the popover are not outside clicks.
            if let window = self.startedPopoverContentView?.window, event.window === window {
                return event
            }
            // Close before returning the event so a status-item click still
            // reaches the DockAway menu instead of being consumed.
            let statusItemWasClicked = self.statusItemContainsMouse()
            dockAwayDebugLog("Startup popover outside local click window=\(event.windowNumber)")
            self.closeStartedPopover()
            if statusItemWasClicked {
                self.reopenStatusMenuAfterPopoverClick()
            }
            return event
        }
        startedPopoverGlobalEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: mouseEvents
        ) { [weak self, weak popover] _ in
            guard let self, let popover, self.startedPopover === popover else { return }
            let statusItemWasClicked = self.statusItemContainsMouse()
            dockAwayDebugLog("Startup popover outside global click")
            RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self, weak popover] in
                MainActor.assumeIsolated {
                    guard let self, let popover, self.startedPopover === popover else { return }
                    self.closeStartedPopover()
                    if statusItemWasClicked {
                        self.reopenStatusMenuAfterPopoverClick()
                    }
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func statusItemContainsMouse() -> Bool {
        guard
            let button = statusItem?.button,
            let window = button.window
        else { return false }

        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        let buttonFrameOnScreen = window.convertToScreen(buttonFrameInWindow)
        return buttonFrameOnScreen.contains(NSEvent.mouseLocation)
    }

    private func reopenStatusMenuAfterPopoverClick() {
        // Opening NSMenu enters a nested event-tracking loop until dismissal.
        // Schedule via RunLoop.main instead of DispatchQueue.main so desktop
        // icon and wallpaper refreshes aren't blocked while the menu is open.
        RunLoop.main.perform(inModes: [.default, .eventTracking]) { [weak self] in
            MainActor.assumeIsolated {
                guard
                    let self,
                    !self.isQuitting,
                    !self.statusMenuIsOpen,
                    self.statusItem?.menu != nil,
                    let button = self.statusItem?.button
                else { return }

                // The popover normally consumes the status-item click while it is
                // visible. Re-present the native status menu for that same click.
                button.performClick(nil)
            }
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private func removeStartedPopoverEventMonitors() {
        if let monitor = startedPopoverLocalEventMonitor {
            NSEvent.removeMonitor(monitor)
            startedPopoverLocalEventMonitor = nil
        }
        if let monitor = startedPopoverGlobalEventMonitor {
            NSEvent.removeMonitor(monitor)
            startedPopoverGlobalEventMonitor = nil
        }
    }

    private func closeStartedPopover() {
        startedPopoverCooldown.cancel()
        removeStartedPopoverEventMonitors()
        closeStartedPopoverConfetti()
        startedPopover?.close()
        startedPopover = nil
        startedPopoverAnchor?.close()
        startedPopoverAnchor = nil
        startedPopoverContentView = nil
        startedPopoverCelebrationButton = nil
    }

    // MARK: - Live Permission Observation

    private func renderPermissionSetupState() {
        let snapshot = permissionMonitor.snapshot
        let accessibilityGranted = snapshot?.accessibilityGranted == true
        let accessibilityPartiallyGranted = snapshot?.accessibilityPartiallyGranted == true
        if accessibilityGranted || onboardingCurrentStep != 1 {
            if accessibilityGranted {
                accessibilitySettingsVisitInProgress = false
            }
            sapoSetupGuidePopover.close()
        } else if accessibilityPartiallyGranted,
                  AccessibilityTrust.usesSystemProtectionOverride,
                  permissionSetupInProgress,
                  let row = permissionSetupView?.accessibilityRowView {
            sapoSetupGuidePopover.show(relativeTo: row, mode: .expandToAllApps, userInitiated: false)
        } else if sapoSetupGuidePopover.isShown {
            sapoSetupGuidePopover.updateModeIfShown(.addApp)
        }
        permissionSetupView?.update(
            accessibilityGranted: accessibilityGranted,
            accessibilityPartiallyGranted: accessibilityPartiallyGranted,
            accessibilitySettingsOpen: accessibilitySettingsVisitInProgress,
            inputMonitoringGranted: inputMonitoringAccessGranted,
            inputMonitoringRestartPending: inputMonitoringRestartPending,
            inputMonitoringSettingsOpen: inputMonitoringSettingsVisitInProgress,
            checkingPermissions: snapshot == nil || (permissionContinuePending && permissionContinueCheckIsSlow)
        )
        permissionSetupContinueButton?.isEnabled = snapshot?.allGranted == true
            && !permissionContinuePending && !permissionRelaunchScheduled

        if onboardingCurrentStep == 2 && snapshot?.allGranted != true {
            transitionFromOnboardingStep2ToStep1()
        }
    }

    private func applyPermissionSnapshot(_ snapshot: PermissionSnapshot?) {
        guard !isQuitting else { return }
        let previouslyGranted = !accessibilityPermissionMissing && !inputMonitoringPermissionMissing
        let hadAppliedSnapshot = hasAppliedPermissionSnapshot
        let previousSnapshot = lastAppliedPermissionSnapshot
        let previousEffectiveAccess = lastAppliedEffectiveAccess
        // A failed or timed-out check is unknown, never a cached grant.
        accessibilityPermissionMissing = snapshot?.accessibilityGranted != true
        accessibilityPermissionPartiallyGranted = snapshot?.accessibilityPartiallyGranted == true
        inputMonitoringPermissionMissing = snapshot?.inputMonitoringGranted != true
        let effectiveAccess = (accessibility: accessibilityAccessGranted, inputMonitoring: inputMonitoringAccessGranted)
        lastAppliedPermissionSnapshot = snapshot
        lastAppliedEffectiveAccess = effectiveAccess
        hasAppliedPermissionSnapshot = true
        defer { updatePermissionHealthTimerState() }
        if hadAppliedSnapshot,
           snapshot == previousSnapshot,
           previousEffectiveAccess.map({ $0.accessibility == effectiveAccess.accessibility && $0.inputMonitoring == effectiveAccess.inputMonitoring }) == true,
           !permissionSetupRequested,
           !permissionContinuePending,
           !permissionSetupInProgress,
           !permissionRecovery.isRecovering,
           previouslyGranted == (effectiveAccess.accessibility && effectiveAccess.inputMonitoring),
           (!canRecoverPermissionsWithoutOnboarding || snapshot?.allGranted != true || (!permissionRestartRequired && permissionConfirmation.pendingReason == nil)),
           !(monitoringShouldRun && dockWatcher?.isRunning != true) {
            return
        }
        permissionRecovery.observeAuthorization(snapshot)
        if snapshot?.allGranted == false {
            UserDefaults.standard.removeObject(forKey: Self.automaticPermissionRelaunchAttemptedKey)
            if canRecoverPermissionsWithoutOnboarding {
                // Keep the confirmation across macOS's own Quit & Reopen flow,
                // not just relaunches initiated by DockAway.
                permissionConfirmation.request(.permissionRecovery)
            }
        }
        if snapshot?.allGranted != true {
            permissionRecovery.cancel()
            cancelAutomaticPermissionRelaunch()
        }
        if let snapshot, !snapshot.allGranted {
            // Drop obsolete runtime grants. Setup or external recovery can
            // reacquire them through a new serialized local capability check.
            runtimePermissionAccess.invalidate()
        }
        refreshGreenButtonFillController()
        refreshDockIconClickMinimizeController()
        refreshChromiumWebAppPlacementController()
        refreshFinderDeleteKeyController()
        refreshForceClickMiddleClickController()
        refreshRightOptionArrowSpaceSwitchController()
        refreshDesktopBoundarySwipeObserver()
        refreshFocusOnHoverController()
        if !accessibilityAccessGranted || !inputMonitoringAccessGranted {
            fourFingersDown = false
            fourFingerStartedInMissionControl = false
            dockWatcher?.stop()
            multitouch.stop()
        }
        renderPermissionSetupState()
        updateDockAwayMenuState()

        if canRecoverPermissionsWithoutOnboarding, snapshot?.allGranted == true,
           !permissionContinuePending, !permissionRelaunchScheduled,
           automaticSuspensionReasons.isEmpty, !dockSettingsRestartInProgress {
            // A system grant is not onboarding completion. Existing users only
            // need a capability handoff, including when Settings was opened
            // independently or the app was launched before access was restored.
            if runtimePermissionAccess.isChecking || permissionRecovery.isRecovering { return }
            if permissionRestartRequired {
                permissionSetupRequested = false
                recoverPermissionsWithoutOnboarding(snapshot)
                return
            }
            if permissionConfirmation.pendingReason != nil {
                permissionSetupRequested = false
                permissionConfirmation.request(.permissionRecovery)
                completePermissionSetup()
                return
            }
        }

        if permissionSetupRequested {
            if snapshot?.allGranted == true, runtimePermissionAccess.isChecking {
                return
            }
            permissionSetupRequested = false
            let setupCompleted = UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey)
            if setupCompleted, !MajorReleaseOnboarding.needsPresentation(),
               snapshot?.allGranted == true,
               accessibilityAccessGranted, inputMonitoringAccessGranted {
                completePermissionSetup()
            } else {
                presentPermissionSetup()
            }
            return
        }
        guard !permissionSetupInProgress, !permissionContinuePending,
              !permissionRelaunchScheduled else { return }
        if monitoringShouldRun, dockWatcher?.isRunning != true {
            startMonitoringIfAllowed(resetState: true)
        }
        // Also retries a deferred launch after unlock or restored permissions.
        // Once consumed, routine health checks and Resume never restart Dock.
        startupDockRestart.requestIfReady()
        if previouslyGranted, let snapshot, !snapshot.allGranted {
            showPermissionRevokedPopover()
        }
    }

    private func recoverPermissionsWithoutOnboarding(_ authorization: PermissionSnapshot?) {
        guard let generation = permissionRecovery.begin(
            authorization: authorization,
            setupCompleted: UserDefaults.standard.bool(forKey: Self.permissionSetupCompletedKey),
            onboardingRequired: MajorReleaseOnboarding.needsPresentation(),
            onboardingInProgress: permissionSetupInProgress
        ) else { return }
        permissionConfirmation.request(.permissionRecovery)
        updateDockAwayMenuState()
        dockAwayDebugLog("Rechecking runtime access after permissions were restored externally")
        runtimePermissionAccess.refresh { [weak self] in
            guard let self, self.isPermissionRecoveryCurrent(generation) else { return }
            self.confirmAutomaticPermissionRecovery(generation: generation)
        }
    }

    private func isPermissionRecoveryCurrent(_ generation: Int) -> Bool {
        permissionRecovery.isCurrent(generation) && !isQuitting
            && !permissionContinuePending && !permissionRelaunchScheduled
            && automaticSuspensionReasons.isEmpty && canRecoverPermissionsWithoutOnboarding
    }

    private func confirmAutomaticPermissionRecovery(generation: Int, initializationFailed: Bool = false) {
        // Authorization may have changed while the local system call ran.
        permissionMonitor.refresh(force: true) { [weak self] authorization in
            guard let self, self.isPermissionRecoveryCurrent(generation) else { return }
            let decision = PermissionCompletionDecision.decide(
                authorization: authorization,
                runtime: initializationFailed ? nil : self.runtimePermissionAccess.snapshot
            )
            switch decision {
            case .remainInSetup:
                self.permissionRecovery.cancel()
            case .continueInPlace:
                self.startMonitoringIfAllowed(resetState: true)
                // A user-paused app stays paused. Otherwise verify monitoring
                // actually started before reporting that recovery succeeded.
                guard !self.dockAwayEnabled || self.dockWatcher?.isRunning == true else {
                    self.confirmAutomaticPermissionRecovery(generation: generation, initializationFailed: true)
                    return
                }
                self.permissionRecovery.finish(generation: generation)
                self.completePermissionSetup()
                dockAwayDebugLog("Permission access restored in place without onboarding")
            case .restart:
                self.permissionRecovery.finish(generation: generation)
                let defaults = UserDefaults.standard
                defaults.set(true, forKey: Self.automaticPermissionRelaunchAttemptedKey)
                self.permissionConfirmation.request(.permissionRecovery)
                self.scheduleRelaunchAfterPermissionSetup(automaticRecovery: true)
                dockAwayDebugLog("Permission access requires one automatic DockAway relaunch")
            }
            self.updateDockAwayMenuState()
        }
    }

    private var shouldRunPermissionHealthTimer: Bool {
        guard !isQuitting,
              !permissionRelaunchScheduled,
              !permissionContinuePending,
              automaticSuspensionReasons.isEmpty else { return false }
        if permissionSetupInProgress { return true }
        guard dockAwayEnabled else { return false }
        if permissionRecoveryRequired
            || !accessibilityAccessGranted
            || !inputMonitoringAccessGranted
            || permissionMonitor.snapshot == nil {
            return true
        }
        let frontmost = FrontmostAppTracker.shared.frontmostBundleIdentifier
        return frontmost == "com.apple.systempreferences"
            || frontmost == "com.apple.SystemSettings"
    }

    private func startPermissionSetupTimerIfNeeded() {
        guard permissionSetupInProgress,
              permissionSetupTimer == nil,
              !isQuitting,
              automaticSuspensionReasons.isEmpty else { return }
        let refreshTimer = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            // This timer is registered exclusively on the main run loop.
            MainActor.assumeIsolated {
                guard let self, !self.isQuitting else { return }
                // KVO handles external edits immediately. Retain this slower
                // fallback for unavailable or managed preference changes.
                self.refreshSeparateSpacesOnboardingRow(force: false)
                guard !self.permissionContinuePending,
                      self.automaticSuspensionReasons.isEmpty else { return }
                self.permissionMonitor.refresh()
            }
        }
        refreshTimer.tolerance = 0.08
        permissionSetupTimer = refreshTimer
        RunLoop.main.add(refreshTimer, forMode: .common)
    }

    private func updatePermissionHealthTimerState() {
        guard shouldRunPermissionHealthTimer else {
            permissionHealthTimer?.invalidate()
            permissionHealthTimer = nil
            return
        }
        guard permissionHealthTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.shouldRunPermissionHealthTimer else {
                    self.permissionHealthTimer?.invalidate()
                    self.permissionHealthTimer = nil
                    return
                }
                guard !ScrollActivity.isScrolling else { return }

                let frontmost = FrontmostAppTracker.shared.frontmostBundleIdentifier
                let settingsIsFrontmost = frontmost == "com.apple.systempreferences"
                    || frontmost == "com.apple.SystemSettings"
                let onPermissionsPage = self.permissionSetupInProgress
                    && self.onboardingCurrentStep == 1
                self.permissionMonitor.refresh(
                    minimumInterval: onPermissionsPage || settingsIsFrontmost ? 0.4 : 2.0
                )
            }
        }
        // Allow system timer coalescing without changing the polling interval.
        timer.tolerance = 0.1
        permissionHealthTimer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    private func startPermissionHealthMonitoring() {
        permissionMonitor.onChange = { [weak self] snapshot in
            self?.applyPermissionSnapshot(snapshot)
        }
        lastFrontmostBundleIdentifier = FrontmostAppTracker.shared.frontmostBundleIdentifier
        if frontmostAppObserverToken == nil {
            frontmostAppObserverToken = FrontmostAppTracker.shared.addObserver { [weak self] app in
                guard let self else { return }
                let bundleID = app?.bundleIdentifier
                let previous = self.lastFrontmostBundleIdentifier
                self.lastFrontmostBundleIdentifier = bundleID
                let wasSettings = previous == "com.apple.systempreferences"
                    || previous == "com.apple.SystemSettings"
                let isSettings = bundleID == "com.apple.systempreferences"
                    || bundleID == "com.apple.SystemSettings"
                self.updatePermissionHealthTimerState()
                if wasSettings && !isSettings
                    && !self.isQuitting
                    && !self.permissionContinuePending
                    && self.automaticSuspensionReasons.isEmpty {
                    self.permissionMonitor.refresh()
                }
            }
        }
        updatePermissionHealthTimerState()
    }

    func accessibilityPermissionWasRevoked() {
        guard !isQuitting else { return }
        // A failed protected operation is a reason to revalidate, not permission
        // to publish a cached API result as the System Settings switch state.
        runtimePermissionAccess.invalidate()
        permissionRecovery.cancel()
        fourFingersDown = false
        fourFingerStartedInMissionControl = false
        pendingSwipeEndRefreshWorkItem?.cancel()
        pendingSwipeEndRefreshWorkItem = nil
        dockWatcher?.stop()
        multitouch.stop()
        stopDesktopBoundarySwipeObserver()
        if !permissionContinuePending {
            permissionMonitor.refresh(force: true)
            renderPermissionSetupState()
        }
        updatePermissionHealthTimerState()
        updateDockAwayMenuState()
    }

    @objc private func openAccessibilitySettings() {
        if !permissionContinuePending {
            permissionMonitor.refresh()
        }
        if AccessibilityTrust.usesSystemProtectionOverride {
            accessibilitySettingsVisitInProgress = true
            renderPermissionSetupState()
            if AccessibilityTrust.requestAccessForAllApplications() {
                if !permissionContinuePending {
                    permissionMonitor.refresh(force: true)
                }
                return
            }
            if let row = permissionSetupView?.accessibilityRowView {
                let mode: SapoSetupGuideMode = accessibilityPermissionPartiallyGranted
                    ? .expandToAllApps
                    : .addApp
                sapoSetupGuidePopover.show(relativeTo: row, mode: mode)
            }
        }
        if let settingsURL = AccessibilityTrust.settingsURL {
            NSWorkspace.shared.open(settingsURL)
        }
    }

    @objc private func openInputMonitoringSettings() {
        // Open the native pane without an additional permission request alert.
        // This flag controls instructions only, never permission observations.
        inputMonitoringSettingsVisitInProgress = true
        renderPermissionSetupState()
        if !permissionContinuePending {
            permissionMonitor.refresh()
        }
        if let settingsURL = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        ) {
            NSWorkspace.shared.open(settingsURL)
        }
    }

    // MARK: - Unix Signal & Cleanup

    private func setupSignalHandler() {
        // 1. Ignore the default sudden-death SIGTERM so we can handle it ourselves
        signal(SIGTERM, SIG_IGN)
        
        // 2. Set up a listener for the Unix signal
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, !self.isQuitting else { return }
            dockAwayDebugLog("  ⚠️ Caught Unix SIGTERM (Activity Monitor)")
            // Use the same verified, asynchronous cleanup as the Quit menu.
            NSApp.terminate(nil)
        }
        source.resume()
        sigtermSource = source
    }

    private func restoreDockState() {
        let defaults = UserDefaults(suiteName: "com.apple.dock")
        defaults?.synchronize()
        let isHidden = defaults?.bool(forKey: "autohide") ?? false
        
        if isHidden, let watcher = dockWatcher {
            dockAwayDebugLog("  ⚡ Restoring Dock visibility before termination")
            watcher.simulateOptionCommandDPublic()
            applyStatusIcon(dockVisible: true)
            
            // Pausing leaves the app alive; quit restoration is handled
            // separately by applicationShouldTerminate, with verification.
        }
    }

    private func restoreDefaultDockPreferencesBeforeExitIfNeeded() -> Bool {
        let resettableKeys: [String] = DockSettingPersistenceOption.allCases.compactMap { option in
            let key = option.dockPreferenceKey
            guard
                !shouldKeepDockSettingAfterQuit(option),
                dockPreferenceValue(forKey: key) != nil,
                !dockPreferenceIsForced(key)
            else { return nil }
            return key
        }
        guard !resettableKeys.isEmpty else { return false }

        for key in resettableKeys {
            CFPreferencesSetValue(
                key as CFString,
                nil,
                Self.dockPreferencesDomain,
                kCFPreferencesCurrentUser,
                kCFPreferencesAnyHost
            )
        }

        guard CFPreferencesSynchronize(
            Self.dockPreferencesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) else {
            Logger(subsystem: "AK.DockAway", category: "DockQuit")
                .error("Could not restore the default Dock preferences before exit")
            return false
        }

        // The quit restorer reloads these settings and verifies the replacement
        // using the shared current-user-only restart implementation.
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Permission relaunches are a handoff, not a user-requested quit.
        guard !isPermissionRelaunching else { return .terminateNow }
        guard !quitRestorationCompleted else { return .terminateNow }
        guard !isQuitting else { return .terminateLater }
        isQuitting = true
        sapoSetupGuidePopover.close()
        dockWatcher?.stop()
        multitouch.stop()
        stopDesktopBoundarySwipeObserver()
        permissionMonitor.stop()
        runtimePermissionAccess.invalidate()
        permissionSetupTimer?.invalidate()
        permissionHealthTimer?.invalidate()
        statusItemSpaceRefresh.cancel()
        statusItem?.menu?.cancelTracking()
        let reloadPreferences = restoreDefaultDockPreferencesBeforeExitIfNeeded()
        // Reply only after .terminateLater has been returned to AppKit, even
        // when a managed preference or unsafe process fails synchronously.
        DockLifecycleRunLoop.perform { [weak self] in
            guard let self else { sender.reply(toApplicationShouldTerminate: true); return }
            // Do not fire-and-forget after process exit: save the intended
            // quit state, restart only our Dock, and verify its replacement
            // before replying to AppKit. Internal permission handoffs skip it.
            dockAwayDebugLog("Restarting native Dock before quitting")
            self.quitDockRestoration.restore(reloadPreferences: reloadPreferences, forceRestart: true) { [weak self] error in
                if let error {
                    Logger(subsystem: "AK.DockAway", category: "DockQuit")
                        .error("Dock restoration failed: \(error, privacy: .public)")
                }
                self?.quitRestorationCompleted = true
                dockAwayDebugLog(error == nil ? "Dock restarted and visibility verified before quitting" : "Dock restoration failed before quitting")
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    @objc private func quit() {
        // Polite exit (triggers applicationWillTerminate)
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        mutedVolumeMenuBarController.stop()
        fullscreenVideoKeyboardLightController.stop()
        menuBarBlackoutController.stop()
        rainbowAppleMenuBarController.stop()
        isQuitting = true
        statusItemSpaceRefresh.cancel()
        desktopChangeTooltip.dismiss()
        DockSettingKeyRebindRowView.stopRecording()
        screenshotClipboardManager.stopMonitoring()
        screenshotClipboardManager.restoreThumbnail()
        greenButtonFillController.stop()
        finderDeleteKeyController.stop()
        forceClickMiddleClickController.stop()
        stopDesktopBoundarySwipeObserver()
        quickLookCopyOrientationManager.stop()
        focusOnHoverController.stop()
        dockIconClickMinimizeController.stop()
        chromiumWebAppPlacementController.stop()
        cursorTeleportManager?.stop()
        cursorTeleportManager = nil
        openShortcutHotKey?.disable()
        openShortcutHotKey = nil
        desktopSwitcher.cancel()
        stopDesktopIconRefresh()
        desktopMenuRestoreTimer?.invalidate()
        desktopMenuRestoreTimer = nil
        closeStartedPopover()
        permissionHealthTimer?.invalidate()
        permissionHealthTimer = nil
        permissionSetupTimer?.invalidate()
        permissionSetupTimer = nil
        pauseMutedSoundReturnTimer()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        if let token = frontmostAppObserverToken {
            FrontmostAppTracker.shared.removeObserver(token)
            frontmostAppObserverToken = nil
        }
        separateSpacesPreferenceController.stopObserving()
        permissionContinuePending = false
        permissionMonitor.stop()
        runtimePermissionAccess.invalidate()
        dockWatcher?.stop()
        multitouch.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        // Dock restoration has already completed in applicationShouldTerminate.
    }
}

// MARK: - Sparkle Update Discovery

extension AppDelegate: SPUUpdaterDelegate {
    // This callback is shared by Sparkle's manual, scheduled, and automatic
    // update drivers. Keep the menu indicator independent of whether the user
    // has enabled automatic downloads and installation.
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        showAvailableUpdate(item)
    }

    // A later check with nothing to install, such as after a version is
    // withdrawn from the feed, turns the row back into Check for Updates.
    // A check that fails, such as offline, doesn't come here, so it leaves
    // an update already found in place.
    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        clearAvailableUpdateIndicator()
    }

    func updater(
        _ updater: SPUUpdater,
        userDidMake choice: SPUUserUpdateChoice,
        forUpdate item: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        switch choice {
        case .skip:
            clearAvailableUpdateIndicator()
        case .dismiss, .install:
            showAvailableUpdate(item)
        @unknown default:
            showAvailableUpdate(item)
        }
    }
}

// MARK: - Sparkle Gentle Reminders

extension AppDelegate: SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool {
        true
    }

    // Let Sparkle present its native update window when a scheduled or
    // launch-time check finds an update. DockAway still mirrors the available
    // version in its menu so the update remains easy to return to later.
    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem,
        andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        true
    }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool,
        forUpdate update: SUAppcastItem,
        state: SPUUserUpdateState
    ) {
        guard !state.userInitiated, !handleShowingUpdate else { return }
        showAvailableUpdate(update)
    }

}

extension AppDelegate: NSMenuDelegate {
    private func installDesktopMenuDelegates(in menu: NSMenu) {
        menu.delegate = self
        for item in menu.items {
            if let submenu = item.submenu { installDesktopMenuDelegates(in: submenu) }
        }
    }

    private func dismissOpenSubmenusAndClearMenuHighlight() {
        guard let rootMenu = statusItem?.menu else { return }
        for item in rootMenu.items {
            if let row = item.view as? DockAwayMenuRowView {
                row.clearHoverState()
            } else if let row = item.view as? DockSettingResetControlsRowView {
                row.clearHover()
            }
        }
        DesktopMenuKeyboardCapture.dismissOpenSubmenusAndHighlight(in: rootMenu)
    }

    private func installMenuPointerLockMonitor() {
        removeMenuPointerLockMonitor()
        let events: NSEvent.EventTypeMask = [
            .mouseMoved, .mouseEntered, .mouseExited,
            .leftMouseDown, .rightMouseDown, .otherMouseDown
        ]
        menuPointerLockMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.statusMenuIsOpen, let tilesView = self.desktopTilesView else { return false }
                switch event.type {
                case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                    tilesView.unlockPointerHover()
                    return false
                case .mouseMoved, .mouseEntered, .mouseExited:
                    return !tilesView.allowPointerHover(
                        atScreenPoint: NSEvent.mouseLocation,
                        fromUserPointerEvent: true
                    )
                default:
                    return false
                }
            }
            return consumed ? nil : event
        }
    }

    private func removeMenuPointerLockMonitor() {
        if let monitor = menuPointerLockMonitor {
            NSEvent.removeMonitor(monitor)
            menuPointerLockMonitor = nil
        }
    }

    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        guard statusMenuIsOpen,
              menu === statusItem.menu,
              item != nil,
              let tilesView = desktopTilesView else { return }
        if !tilesView.allowPointerHover(atScreenPoint: NSEvent.mouseLocation, fromUserPointerEvent: true) {
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.statusMenuIsOpen,
                          let tilesView = self.desktopTilesView,
                          !tilesView.allowPointerHover(fromUserPointerEvent: false) else { return }
                    self.dismissOpenSubmenusAndClearMenuHighlight()
                }
            }
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        if statusMenuIsOpen && menu !== statusItem.menu {
            desktopKeyboardCapture.setSubmenu(menu, isOpen: true)
            cancelContinuousDelete()
            cancelContinuousAdd()
        }
        desktopChangeTooltip.dismiss()
        if menu === statusItem.menu {
            // Catches approval or removal in System Settings > Login Items.
            refreshLaunchAtLoginRows()
            // "Auto Update" can also change in Sparkle's update window.
            refreshUpdateFrequencyMenu()
        }
        // Native switches use the system accent while their application is active.
        // Match a native settings panel without replacing or recoloring the control.
        // Before macOS 26, activating while the menu opens closes it again, so
        // the switches keep their inactive look there.
        if menu === statusItem.menu,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() {
            settingsMenuPreviousApplication = NSWorkspace.shared.frontmostApplication
            if #available(macOS 26.0, *) {
                RunLoop.main.perform(inModes: [.common, .eventTracking]) {
                    NSApp.activate(ignoringOtherApps: true)
                }
            }
        }
        if menu === dockSettingsMenu {
            populateDockSettingsMenuIfNeeded(menu)
            arrangeDockIconClickRows()
        }
        if menu === blacklistMenu {
            rebuildBlacklistMenu()
        } else if menu === focusOnHoverBlacklistMenu {
            rebuildFocusOnHoverBlacklistMenu()
        } else if menu === dockSettingsMenu {
            refreshDockSettingsMenu()
        } else if menu === desktopIndicatorAppearanceMenu {
            populateDesktopIndicatorAppearanceMenuIfNeeded(menu)
            refreshDesktopIndicatorAppearanceMenu()
        } else if menu === dockAwaySettingsMenu {
            populateDockAwaySettingsMenuIfNeeded(menu)
            refreshDockAwaySettingsMenu()
        } else if menu === updateFrequencyMenu {
            populateUpdateFrequencyMenuIfNeeded(menu)
            _ = ensureUpdaterController()
            refreshUpdateFrequencyMenu()
        } else if menu === desktopChangeTooltipMenu {
            populateDesktopChangeTooltipMenuIfNeeded(menu)
            refreshDesktopChangeTooltipMenu()
        } else if menu === displayOrderMenu {
            populateDisplayOrderMenuIfNeeded(menu)
            refreshDisplayOrderMenu()
        } else if menu === keyboardNavigationMenu {
            populateKeyboardNavigationMenuIfNeeded(menu)
            refreshKeyboardNavigationMenu()
        } else if menu === missionControlMenu {
            populateMissionControlMenuIfNeeded(menu)
        } else if menu === focusOnHoverMenu {
            populateFocusOnHoverMenuIfNeeded(menu)
            refreshFocusOnHoverMenu()
        } else if menu === extrasMenu {
            populateExtrasMenuIfNeeded(menu)
        } else if menu === advancedMenu {
            populateAdvancedMenuIfNeeded(menu)
        } else if menu === statusItem.menu {
            pendingDesktopMenuRestoreGeneration = nil
            desktopMenuRestoreTimer?.invalidate()
            desktopMenuRestoreTimer = nil
#if DEBUG
            DesktopReleaseDiagnostics.start()
#endif
            desktopInteractionTrace("status menu opening")
            statusMenuIsOpen = true
            installMenuPointerLockMonitor()
            if KeyboardNavigationPreferences.isEnabled && isDesktopManagerEnabled {
                let captured = desktopKeyboardCapture.start(action: { [weak self] key in
                    guard let self, self.statusMenuIsOpen else { return }
                    if key == 53 {
                        self.statusItem.menu?.cancelTracking()
                    } else {
                        let prefs = KeyboardNavigationPreferences.current
                        if prefs.directionalKeyCodes.contains(Int64(key)) {
                            self.desktopTilesView?.lockPointerForKeyboardNavigation(at: NSEvent.mouseLocation)
                            self.dismissOpenSubmenusAndClearMenuHighlight()
                        }
                        if prefs.closeKeyCodes.contains(Int64(key)) {
                            // A press starting on + is navigation only, including
                            // autorepeats. A fresh press may delete the desktop.
                            self.closePressOnlyMovesFocus = false
                            if case .add = self.desktopTilesView?.currentKeyboardTarget {
                                self.closePressOnlyMovesFocus = true
                            }
                            self.continuousDeleteCount = 1
                            self.continuousActionStart = CACurrentMediaTime()
                        }
                        if prefs.selectKeyCodes.contains(Int64(key)) {
                            self.continuousAddCount = 1
                            self.continuousActionStart = CACurrentMediaTime()
                        }
                        _ = self.desktopTilesView?.handleNavigationKey(key)
                    }
                }, closeAction: { [weak self] in
                    guard let self, self.statusMenuIsOpen else { return }
                    self.statusItem.menu?.cancelTracking()
                }, onCloseKeyUp: { [weak self] _ in
                    self?.cancelContinuousDelete()
                }, onSelectKeyUp: { [weak self] _ in
                    self?.cancelContinuousAdd()
                }, onRepeatCloseKey: { [weak self] _ in
                    self?.handleRepeatCloseKey()
                }, onRepeatSelectKey: { [weak self] _ in
                    self?.handleRepeatSelectKey()
                }, dismissSubmenusAction: { [weak self] in
                    guard let self, self.statusMenuIsOpen else { return }
                    self.desktopTilesView?.lockPointerForKeyboardNavigation(at: NSEvent.mouseLocation)
                    self.dismissOpenSubmenusAndClearMenuHighlight()
                })
                if !captured { dockAwayDebugLog("Desktop Manager keyboard capture unavailable; check Accessibility access") }
            }
            refreshDesktopTiles()
            if let restoreID = pendingRestoredKeyboardSpaceID {
                desktopTilesView?.restoreKeyboardFocus(to: restoreID)
                pendingRestoredKeyboardSpaceID = nil
                if desktopKeyboardCapture.isCloseKeyHeld {
                    scheduleContinuousDeleteIfNeeded()
                }
            } else if isDesktopManagerEnabled {
                desktopTilesView?.focusCurrentDesktop()
            }
            closeStartedPopover()
            dockWatcher?.refreshStatus()
            updateDockAwayMenuState()
            if isDesktopManagerEnabled {
                beginDesktopIconRefresh()
            }
            // The menu opening is an event-driven opportunity to reflect a
            // manual Dock shortcut or a permission changed in System Settings.
            applyStatusIcon(dockVisible: isDockCurrentlyVisible())
            if !permissionContinuePending {
                // Reopening the menu must not cancel a healthy in-flight probe.
                permissionMonitor.refresh()
            }
            if dockShortcutWarning != nil, DockShortcut.current() != nil {
                updateDockShortcutWarning(nil)
            }
            refreshDockSettingsMenu()
            refreshUpdateFrequencyMenu()
            refreshDesktopIndicatorAppearanceMenu()
        }
        // Include dynamically rebuilt menus so nested submenus retain native
        // arrow/Return handling for their entire tracking lifetime.
        installDesktopMenuDelegates(in: menu)
    }

    func menuDidClose(_ menu: NSMenu) {
        if menu !== statusItem.menu {
            desktopKeyboardCapture.setSubmenu(menu, isOpen: false)
        }
        if menu === keyboardNavigationMenu || menu === statusItem.menu {
            DockSettingKeyRebindRowView.stopRecording()
        }
        if menu === statusItem.menu {
            desktopInteractionTrace("status menu closed")
#if DEBUG
            DesktopReleaseDiagnostics.finish()
#endif
            desktopTilesView?.cancelActiveDrag()
            desktopTilesView?.finishVisibilityTransition(enabled: isDesktopManagerEnabled)
            desktopTilesMenuItem?.isHidden = !isDesktopManagerEnabled
            statusMenuIsOpen = false
            statusItemSpaceRefresh.menuDidClose()
            DispatchQueue.main.async { [weak self] in self?.menuBarAppearanceDidChange() }
            let previousApplication = settingsMenuPreviousApplication
            settingsMenuPreviousApplication = nil
            // A wallpaper explanation held back while the menu was open, ahead
            // of putting the previous app back, which it replaces.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.statusMenuIsOpen else { return }
                self.wallpaperAccessReturnApplication = previousApplication
                self.menuBarBlackoutController.offerHeldBackExplanations()
                self.wallpaperAccessReturnApplication = nil
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !StatusMenuFocus.keepsFocusForWindow, !self.statusMenuIsOpen,
                      !self.desktopSwitcher.isSwitching,
                      NSApp.isActive,
                      NSApp.keyWindow == nil,
                      let previousApplication, !previousApplication.isTerminated else { return }
                // Do not steal focus from a window opened by a menu command or
                // from another application selected while dismissing the menu.
                previousApplication.activate(options: [])
            }
            desktopKeyboardCapture.stop()
            removeMenuPointerLockMonitor()
            cancelContinuousDelete()
            cancelContinuousAdd()
            if pendingDesktopMenuRestoreGeneration == nil && pendingRestoredKeyboardSpaceID == nil {
                desktopTilesView?.endKeyboardNavigation()
            }
            if pendingDisplayLayoutRefresh {
                pendingDisplayLayoutRefresh = false
                DispatchQueue.main.async { [weak self] in self?.updateMenuBarDesktopBadge() }
            }
            stopDesktopIconRefresh()
            pruneLazySubmenus()
        }
    }
}
