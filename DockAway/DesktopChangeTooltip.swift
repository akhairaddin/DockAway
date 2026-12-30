import AppKit
import IOKit.ps
import QuartzCore

struct DesktopChangeDestination: Equatable {
    let displayID: CGDirectDisplayID
    let spaceID: UInt64
    let title: String
    let displayName: String
    let isFullscreen: Bool
}

enum DesktopChangeDirection: Equatable {
    case none
    case backward
    case forward

    var sign: CGFloat {
        switch self {
        case .forward: 1
        case .backward: -1
        case .none: 0
        }
    }

    static func between(previous: UInt64?, current: UInt64, in order: [UInt64]) -> DesktopChangeDirection {
        guard let previous, previous != current,
              let oldIndex = order.firstIndex(of: previous),
              let newIndex = order.firstIndex(of: current) else { return .none }
        return newIndex > oldIndex ? .forward : .backward
    }
}

struct DesktopTitleParts: Equatable {
    let prefix: String
    let number: Int
    let suffix: String

    static func parse(_ title: String) -> DesktopTitleParts? {
        guard title.hasPrefix("Desktop ") else { return nil }
        let afterPrefix = title.dropFirst("Desktop ".count)
        guard let ofRange = afterPrefix.range(of: " of ") else { return nil }
        let numberPart = afterPrefix[..<ofRange.lowerBound]
        let totalPart = afterPrefix[ofRange.upperBound...]
        guard !numberPart.isEmpty, !totalPart.isEmpty,
              numberPart.allSatisfy(\.isASCII), numberPart.allSatisfy(\.isNumber),
              totalPart.allSatisfy(\.isASCII), totalPart.allSatisfy(\.isNumber),
              let number = Int(numberPart), number > 0,
              let total = Int(totalPart), total > 0 else {
            return nil
        }
        return DesktopTitleParts(prefix: "Desktop", number: number, suffix: "of \(total)")
    }
}

/// Crisp Slot horizontal number carousel for `"Desktop N of M"` titles.
/// Keeps `"Desktop"` and `"of M"` stationary while only the desktop number
/// slides horizontally inside a masked slot driven by the tooltip's single
/// `DisplayLinkDriver`.
@MainActor
final class DesktopCarouselTitleView: NSView {
    static let titleFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private static let slideStiffness: CGFloat = 220
    private static let slideDamping: CGFloat = 24
    private static let bumpStiffness: CGFloat = 280
    private static let bumpDamping: CGFloat = 18
    private static let bumpVelocity: CGFloat = 2.4

    private let rowStack = NSStackView()
    private let prefixLabel = NSTextField(labelWithString: "Desktop")
    private let slotView = NSView()
    private let outgoingLabel = NSTextField(labelWithString: "")
    private let currentLabel = NSTextField(labelWithString: "1")
    private let suffixLabel = NSTextField(labelWithString: "of 1")
    private let slotWidthConstraint: NSLayoutConstraint
    private let slotHeightConstraint: NSLayoutConstraint

    private var digitSpring = SpringScalar(value: 0, stiffness: slideStiffness, damping: slideDamping)
    private var delayRemaining: TimeInterval = 0
    private var outgoingDirectionSign: CGFloat = 0
    private var outgoingWidth: CGFloat = 17
    private var edgeMaskLayer: CAGradientLayer?

    private(set) var currentNumber: Int = 1
    var renderedTitle: String {
        "\(prefixLabel.stringValue) \(currentLabel.stringValue) \(suffixLabel.stringValue)"
    }
    var currentDigitOffsetX: CGFloat { currentLabel.frame.minX }
    var isSettled: Bool { delayRemaining <= 0 && digitSpring.isScaleSettled }

    override init(frame frameRect: NSRect) {
        let initialWidth = Self.slotWidth(for: 1)
        let initialHeight = ceil(prefixLabel.fittingSize.height)
        slotWidthConstraint = slotView.widthAnchor.constraint(equalToConstant: initialWidth)
        slotHeightConstraint = slotView.heightAnchor.constraint(equalToConstant: initialHeight)
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false

        for label in [prefixLabel, suffixLabel, outgoingLabel, currentLabel] {
            label.font = Self.titleFont
            label.textColor = .labelColor
            label.maximumNumberOfLines = 1
            label.setAccessibilityElement(false)
        }
        prefixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        suffixLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        outgoingLabel.alignment = .center
        currentLabel.alignment = .center
        outgoingLabel.isHidden = true

        slotView.translatesAutoresizingMaskIntoConstraints = false
        slotView.clipsToBounds = true
        slotView.addSubview(outgoingLabel)
        slotView.addSubview(currentLabel)
        let exactHeight = ceil(prefixLabel.fittingSize.height)
        slotHeightConstraint.constant = exactHeight
        NSLayoutConstraint.activate([slotWidthConstraint, slotHeightConstraint])

        // `NSTextField` adds horizontal cell padding (larger on centered digit
        // labels), so slotWidth uses +8 pt (17/25 pt) and custom spacing matches
        // native `"Desktop 1 of 2"` inter-word gaps to 0.0 pt.
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 0
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        rowStack.addArrangedSubview(prefixLabel)
        rowStack.addArrangedSubview(slotView)
        rowStack.addArrangedSubview(suffixLabel)
        rowStack.setCustomSpacing(-1.5, after: prefixLabel)
        rowStack.setCustomSpacing(-1.0, after: slotView)
        addSubview(rowStack)
        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowStack.topAnchor.constraint(equalTo: topAnchor),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        snapToRest()
    }

    required init?(coder: NSCoder) { nil }

    override func isAccessibilityElement() -> Bool { !isHidden }
    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }
    override func accessibilityLabel() -> String? { renderedTitle }
    override func accessibilityValue() -> Any? { renderedTitle }

    override func layout() {
        super.layout()
        if isSettled {
            let bounds = slotView.bounds
            if bounds.width > 0, bounds.height > 0 {
                currentLabel.frame = bounds
            }
        }
    }

    private static func slotWidth(for number: Int) -> CGFloat {
        let text = String(number) as NSString
        return ceil(text.size(withAttributes: [.font: titleFont]).width) + 8
    }

    private func updateLabels(prefix: String, suffix: String, animateSuffixChange: Bool) {
        if prefixLabel.stringValue != prefix {
            prefixLabel.stringValue = prefix
        }
        if suffixLabel.stringValue != suffix {
            if animateSuffixChange {
                suffixLabel.wantsLayer = true
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.16
                suffixLabel.layer?.add(fade, forKey: "desktopTotalChange")
            }
            suffixLabel.stringValue = suffix
        }
    }

    func setStatic(_ parts: DesktopTitleParts, animateSuffixChange: Bool) {
        updateLabels(prefix: parts.prefix, suffix: parts.suffix, animateSuffixChange: animateSuffixChange)
        currentNumber = parts.number
        currentLabel.stringValue = "\(parts.number)"
        slotWidthConstraint.constant = Self.slotWidth(for: parts.number)
        snapToRest()
    }

    func animateTransition(from oldNumber: Int,
                           to parts: DesktopTitleParts,
                           direction: DesktopChangeDirection,
                           animateSuffixChange: Bool,
                           delay: TimeInterval = 0) {
        updateLabels(prefix: parts.prefix, suffix: parts.suffix, animateSuffixChange: animateSuffixChange)
        outgoingWidth = Self.slotWidth(for: oldNumber)
        slotWidthConstraint.constant = Self.slotWidth(for: parts.number)
        outgoingLabel.stringValue = "\(oldNumber)"
        outgoingLabel.isHidden = false
        currentNumber = parts.number
        currentLabel.stringValue = "\(parts.number)"

        let carriedVelocity: CGFloat = (outgoingDirectionSign == direction.sign)
            ? digitSpring.velocity * 0.35
            : 0
        digitSpring = SpringScalar(
            value: direction.sign,
            target: 0,
            velocity: carriedVelocity,
            stiffness: Self.slideStiffness,
            damping: Self.slideDamping
        )
        outgoingDirectionSign = direction.sign
        delayRemaining = delay
        applyDigitLayout(maskActive: true)
    }

    func applyBoundaryBump(direction: DesktopChangeDirection) {
        guard direction != .none, !isHidden else { return }
        outgoingLabel.isHidden = true
        outgoingDirectionSign = 0
        delayRemaining = 0
        digitSpring.stiffness = Self.bumpStiffness
        digitSpring.damping = Self.bumpDamping
        digitSpring.target = 0
        digitSpring.velocity = min(max(digitSpring.velocity - direction.sign * Self.bumpVelocity, -3.2), 3.2)
        applyDigitLayout(maskActive: true)
    }

    func stepAnimation(dt: CFTimeInterval) {
        guard !isSettled else { return }
        if delayRemaining > 0 {
            delayRemaining = max(0, delayRemaining - dt)
            applyDigitLayout(maskActive: true)
            return
        }
        digitSpring.step(dt: dt)
        if digitSpring.isScaleSettled {
            snapToRest()
        } else {
            applyDigitLayout(maskActive: true)
        }
    }

    func snapToRest() {
        delayRemaining = 0
        outgoingDirectionSign = 0
        digitSpring = SpringScalar(value: 0, stiffness: Self.slideStiffness, damping: Self.slideDamping)
        outgoingLabel.isHidden = true
        // Clear mask at rest so "Desktop", the digit, and "of M" share
        // identical native Liquid Glass vibrancy.
        slotView.layer?.mask = nil
        currentLabel.alphaValue = 1
        let slotW = slotWidthConstraint.constant
        let slotH = slotHeightConstraint.constant
        currentLabel.frame = NSRect(x: 0, y: 0, width: slotW, height: slotH)
    }

    private func applyDigitLayout(maskActive: Bool) {
        let slotW = slotWidthConstraint.constant
        let slotH = slotHeightConstraint.constant
        let stride = max(slotW, outgoingWidth)
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if maskActive {
            slotView.wantsLayer = true
            let mask: CAGradientLayer
            if let existing = edgeMaskLayer {
                mask = existing
            } else {
                mask = CAGradientLayer()
                mask.startPoint = CGPoint(x: 0, y: 0.5)
                mask.endPoint = CGPoint(x: 1, y: 0.5)
                mask.colors = [
                    NSColor.clear.cgColor,
                    NSColor.black.cgColor,
                    NSColor.black.cgColor,
                    NSColor.clear.cgColor
                ]
                mask.locations = [0.0, 0.20, 0.80, 1.0]
                edgeMaskLayer = mask
            }
            mask.frame = NSRect(x: 0, y: 0, width: slotW, height: slotH)
            if slotView.layer?.mask !== mask {
                slotView.layer?.mask = mask
            }
        } else {
            slotView.layer?.mask = nil
        }

        let offset = digitSpring.value
        currentLabel.frame = NSRect(x: pixel(offset * stride), y: 0, width: slotW, height: slotH)
        if outgoingDirectionSign != 0, !outgoingLabel.isHidden {
            currentLabel.alphaValue = max(0, min(1, 1 - abs(offset) * 1.15))
            let outNorm = offset - outgoingDirectionSign
            let outBaseX = (slotW - outgoingWidth) / 2
            outgoingLabel.frame = NSRect(x: pixel(outBaseX + outNorm * stride), y: 0, width: outgoingWidth, height: slotH)
            outgoingLabel.alphaValue = max(0, min(1, 1 - abs(outNorm) * 1.15))
        } else {
            currentLabel.alphaValue = max(0.65, min(1, 1 - abs(offset) * 0.85))
        }
        CATransaction.commit()
    }
}

enum DesktopSwipePreview {
    struct TrackpadSwipeConfiguration: Equatable {
        let threeFingerHorizontalEnabled: Bool
        let fourFingerHorizontalEnabled: Bool
        let threeFingerDragEnabled: Bool
        let naturalScrolling: Bool

        static func current() -> TrackpadSwipeConfiguration {
            func intPref(_ key: String, domain: CFString) -> Int? {
                guard let value = CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber else {
                    return nil
                }
                return value.intValue
            }
            func boolPref(_ key: String, domain: CFString) -> Bool? {
                guard let value = CFPreferencesCopyAppValue(key as CFString, domain) as? NSNumber else {
                    return nil
                }
                return value.boolValue
            }
            let builtIn = "com.apple.AppleMultitouchTrackpad" as CFString
            let bluetooth = "com.apple.driver.AppleBluetoothMultitouch.trackpad" as CFString
            let global = kCFPreferencesAnyApplication
            let threeFingerDragEnabled =
                boolPref("TrackpadThreeFingerDrag", domain: builtIn) == true
                || boolPref("TrackpadThreeFingerDrag", domain: bluetooth) == true
            let threeFingerHorizontalEnabled =
                intPref("TrackpadThreeFingerHorizSwipeGesture", domain: builtIn) == 2
                || intPref("TrackpadThreeFingerHorizSwipeGesture", domain: bluetooth) == 2
                || intPref("com.apple.trackpad.threeFingerHorizSwipeGesture", domain: global) == 2
            let fourFingerHorizontalEnabled =
                intPref("TrackpadFourFingerHorizSwipeGesture", domain: builtIn) == 2
                || intPref("TrackpadFourFingerHorizSwipeGesture", domain: bluetooth) == 2
                || intPref("com.apple.trackpad.fourFingerHorizSwipeGesture", domain: global) == 2
            let naturalScrolling = boolPref("com.apple.swipescrolldirection", domain: global) ?? true
            return TrackpadSwipeConfiguration(
                threeFingerHorizontalEnabled: threeFingerHorizontalEnabled,
                fourFingerHorizontalEnabled: fourFingerHorizontalEnabled,
                threeFingerDragEnabled: threeFingerDragEnabled,
                naturalScrolling: naturalScrolling
            )
        }

        func allowsHorizontalSpaceSwipe(fingerCount: Int) -> Bool {
            switch fingerCount {
            case 3:
                return threeFingerHorizontalEnabled && !threeFingerDragEnabled
            case 4:
                return fourFingerHorizontalEnabled
            default:
                return false
            }
        }

        func movesForward(movingFingersLeft: Bool) -> Bool {
            naturalScrolling ? movingFingersLeft : !movingFingersLeft
        }
    }

    enum DockSwipeSignal: Equatable {
        case began
        case horizontal(forward: Bool, ended: Bool)
        case ended
    }

    static let dockSwipeEventType: UInt32 = 30
    static let dockSwipeProgressThreshold: Double = 0.02

    static func adjacentSpace(in order: [UInt64], from current: UInt64, forward: Bool) -> UInt64? {
        guard let index = order.firstIndex(of: current) else { return nil }
        let next = index + (forward ? 1 : -1)
        return order.indices.contains(next) ? order[next] : nil
    }

    static func isBoundarySwipe(in order: [UInt64], from current: UInt64, forward: Bool) -> Bool {
        order.contains(current) && adjacentSpace(in: order, from: current, forward: forward) == nil
    }

    static func isAtAnyBoundary(in order: [UInt64], current: UInt64) -> Bool {
        isBoundarySwipe(in: order, from: current, forward: false)
            || isBoundarySwipe(in: order, from: current, forward: true)
    }

    static func dockSwipeSignal(
        eventTypeRaw: UInt32,
        userData: Int64,
        subtype: Int64,
        motion: Int64,
        progress: Double,
        phase: Int64,
        ignoredEventTag: Int64
    ) -> DockSwipeSignal? {
        guard eventTypeRaw == dockSwipeEventType,
              userData != ignoredEventTag,
              subtype == 23,
              motion == 1 else { return nil }
        switch phase {
        case 1:
            return .began
        case 2:
            guard abs(progress) >= dockSwipeProgressThreshold else { return nil }
            return .horizontal(forward: progress < 0, ended: false)
        case 4:
            guard abs(progress) >= dockSwipeProgressThreshold else { return .ended }
            return .horizontal(forward: progress < 0, ended: true)
        case 8:
            return .ended
        default:
            return nil
        }
    }
}

// Track Space identities, not desktop numbers: renumbering after deletion or
// reordering must not announce a switch when the current Space stayed the same.
struct DesktopChangeTracker {
    private var previous: [CGDirectDisplayID: UInt64] = [:]

    mutating func update(_ destinations: [DesktopChangeDestination]) -> [DesktopChangeDestination] {
        let changed = destinations.filter {
            guard let old = previous[$0.displayID] else { return false }
            return old != $0.spaceID
        }
        previous = Dictionary(uniqueKeysWithValues: destinations.map { ($0.displayID, $0.spaceID) })
        return changed
    }
}

// Require a short uninterrupted ready interval, rather than presenting on
// whichever notification happens to arrive first during a Space transition.
struct DesktopTooltipReadiness {
    private var readySince: TimeInterval?

    mutating func update(isReady: Bool, now: TimeInterval, settlingDuration: TimeInterval = 0.1) -> Bool {
        guard isReady else {
            readySince = nil
            return false
        }
        if readySince == nil { readySince = now }
        return now - (readySince ?? now) >= settlingDuration
    }
}

struct DesktopTooltipPlacement {
    static func centeredMenuBarAnchor(
        screenFrame: NSRect,
        visibleFrame: NSRect
    ) -> NSRect {
        let anchorY = min(screenFrame.maxY - 1, visibleFrame.maxY)
        return NSRect(x: screenFrame.midX - 1, y: anchorY, width: 2, height: 1)
    }
}

// Compatibility surface for systems that predate native Liquid Glass.
@MainActor
private final class DesktopPillMaterialView: NSVisualEffectView {
    private var maskedSize: NSSize = .zero

    override func layout() {
        super.layout()
        guard bounds.size != maskedSize, bounds.width > 0, bounds.height > 0 else { return }
        maskedSize = bounds.size
        maskImage = NSImage(size: bounds.size, flipped: false) { rect in
            NSColor.black.setFill()
            let radius = DesktopChangeTooltip.cornerRadius(forHeight: rect.height)
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
    }
}

@available(macOS 26.0, *)
@MainActor
private final class DesktopPillRimOverlayView: NSView {
    private let rimMaskLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.borderWidth = 0.75
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderColor = NSColor.white.withAlphaComponent(DesktopPillGlassSurfaceView.rimAlpha).cgColor
        // Taper the specular rim down to 15% of its 25% stroke (~3.8% white)
        // on the top and bottom lips while preserving the full curved end highlights.
        rimMaskLayer.startPoint = CGPoint(x: 0.5, y: 0)
        rimMaskLayer.endPoint = CGPoint(x: 0.5, y: 1)
        rimMaskLayer.locations = [0.0, 0.24, 0.76, 1.0]
        rimMaskLayer.colors = [
            NSColor.white.withAlphaComponent(0.15).cgColor,
            NSColor.white.cgColor,
            NSColor.white.cgColor,
            NSColor.white.withAlphaComponent(0.15).cgColor
        ]
        layer?.mask = rimMaskLayer
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rimMaskLayer.frame = bounds
        CATransaction.commit()
    }

    func setCornerRadius(_ radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = radius
        rimMaskLayer.frame = bounds
        CATransaction.commit()
    }
}

@available(macOS 26.0, *)
@MainActor
private final class DesktopPillEdgeDampenerView: NSView {
    private let gradientLayer = CAGradientLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        gradientLayer.startPoint = CGPoint(x: 0.5, y: 0)
        gradientLayer.endPoint = CGPoint(x: 0.5, y: 1)
        gradientLayer.locations = [0.0, 0.14, 0.86, 1.0]
        layer?.addSublayer(gradientLayer)
        updateColors()
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    func setCornerRadius(_ radius: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.cornerRadius = radius
        gradientLayer.frame = bounds
        CATransaction.commit()
    }

    private func updateColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let lipAlpha: CGFloat = isDark ? 0.24 : 0.06
        let edge = NSColor.black.withAlphaComponent(lipAlpha).cgColor
        let clear = NSColor.black.withAlphaComponent(0.0).cgColor
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        gradientLayer.colors = [edge, clear, clear, edge]
        CATransaction.commit()
    }
}

@available(macOS 26.0, *)
@MainActor
private final class DesktopPillGlassSurfaceView: NSView {
    static let glassVariant = 11
    static let glassAlpha: CGFloat = 0.44
    static let rimAlpha: CGFloat = 0.25

    private var currentCornerRadius: CGFloat
    let glassView: NSGlassEffectView
    private let dampenerView: DesktopPillEdgeDampenerView
    let rimView: DesktopPillRimOverlayView

    var cornerRadius: CGFloat {
        get { currentCornerRadius }
        set {
            currentCornerRadius = newValue
            updateGlassGeometry()
        }
    }

    init(frame frameRect: NSRect, content: NSView, cornerRadius: CGFloat) {
        self.currentCornerRadius = cornerRadius
        let localBounds = NSRect(origin: .zero, size: frameRect.size)

        let glass = NSGlassEffectView(frame: localBounds)
        glass.autoresizingMask = [.width, .height]
        glass.wantsLayer = true
        glass.style = .clear
        if #available(macOS 27.0, *) {
            glass.effectIsInteractive = false
        }
        if glass.responds(to: NSSelectorFromString("set_variant:")) {
            glass.setValue(Self.glassVariant, forKey: "_variant")
        }
        if glass.responds(to: NSSelectorFromString("set_subduedState:")) {
            glass.setValue(2, forKey: "_subduedState")
        }
        glass.cornerRadius = cornerRadius
        glass.contentView = nil
        glass.alphaValue = Self.glassAlpha
        self.glassView = glass

        let dampener = DesktopPillEdgeDampenerView(frame: localBounds)
        dampener.autoresizingMask = [.width, .height]
        self.dampenerView = dampener

        let rim = DesktopPillRimOverlayView(frame: localBounds)
        rim.autoresizingMask = [.width, .height]
        self.rimView = rim

        super.init(frame: frameRect)
        wantsLayer = true
        appearance = nil
        content.frame = localBounds
        content.autoresizingMask = [.width, .height]
        content.alphaValue = 1.0
        addSubview(glass)
        addSubview(dampener)
        addSubview(content)
        addSubview(rim)
        updateGlassGeometry()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        updateGlassGeometry()
    }

    private func updateGlassGeometry() {
        let b = bounds
        let clampedRadius = b.width > 0 && b.height > 0
            ? min(currentCornerRadius, min(b.width, b.height) / 2)
            : max(0, currentCornerRadius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glassView.frame = b
        glassView.cornerRadius = clampedRadius
        dampenerView.frame = b
        dampenerView.setCornerRadius(clampedRadius)
        rimView.frame = b
        rimView.setCornerRadius(clampedRadius)
        CATransaction.commit()
    }
}

@MainActor
private final class DesktopTooltipAnchorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// An app with a window on the desktop the pill shows.
struct DesktopChangeAppIcon {
    let image: NSImage
    let processIdentifier: pid_t
    let name: String
    /// The app in front on that desktop, which leads the row.
    var isCurrent = false
}

/// The thin line between the app in front and the rest of the pill's icons.
private final class DesktopChangeAppIconSeparator: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: DesktopChangeTooltip.currentAppSeparatorWidth, height: 14)
    }
    override var allowsVibrancy: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.width / 2, yRadius: bounds.width / 2).fill()
    }
}

/// One of the pill's app icons, which brings that app forward when clicked.
private final class DesktopChangeAppIconButton: NSButton {
    let processIdentifier: pid_t
    /// How much a hovered icon grows, about its center.
    private static let hoverScale: CGFloat = 1.18
    private(set) var fadeScale: CGFloat = 1
    var isHovered = false {
        didSet {
            guard isHovered != oldValue else { return }
            applyScale(animated: true)
        }
    }

    init(icon: DesktopChangeAppIcon) {
        processIdentifier = icon.processIdentifier
        super.init(frame: .zero)
        image = icon.image
        imageScaling = .scaleProportionallyUpOrDown
        isBordered = false
        title = ""
        wantsLayer = true
        setButtonType(.momentaryChange)
        setAccessibilityLabel(icon.name)
        toolTip = icon.name
    }

    required init?(coder: NSCoder) { nil }

    // The pill never becomes active, so the first click counts.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Dragging the icon away offers a close button under the pill, which
    /// the pill handles. Without these, the icon is a plain button.
    var onDragBegan: ((NSPoint) -> Void)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: ((NSPoint) -> Void)?
    /// The closed hand shows, or goes away again after a click.
    var onGrabChanged: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        guard let window, onDragBegan != nil else {
            super.mouseDown(with: event)
            return
        }
        let start = NSEvent.mouseLocation
        var dragging = false
        // Allowed now, so the hand can show the moment it's needed: allowed
        // only at that moment, the first change can be lost.
        BackgroundCursor.allow(true)
        // However the press ends, DockAway stops setting the pointer while
        // it's in the background.
        defer { BackgroundCursor.allow(false) }
        // Like a desktop in the Desktop Manager, the hand closes as soon as
        // the icon moves, or once it's held still for a moment.
        let grabTime = Date(timeIntervalSinceNow: 0.15)
        var grabbing = false
        func grab() {
            guard !grabbing else { return }
            grabbing = true
            onGrabChanged?(true)
        }
        while true {
            let wake = Date(timeIntervalSinceNow: 0.1)
            let next = window.nextEvent(
                matching: [.leftMouseDragged, .leftMouseUp],
                until: grabbing ? wake : min(wake, grabTime),
                inMode: .eventTracking,
                dequeue: true
            )
            if !grabbing, Date() >= grabTime { grab() }
            // Whatever is under the pointer may put the arrow back.
            if grabbing { NSCursor.closedHand.set() }
            let point = NSEvent.mouseLocation
            // A release can go missing; never hold on once the button is up.
            if next?.type == .leftMouseUp || (next == nil && NSEvent.pressedMouseButtons & 1 == 0) {
                if dragging {
                    onDragEnded?(point)
                } else {
                    // Held but not dragged, it's still a click.
                    if grabbing { onGrabChanged?(false) }
                    BackgroundCursor.allow(false)
                    sendAction(action, to: target)
                }
                return
            }
            guard next?.type == .leftMouseDragged else { continue }
            if point != start { grab() }
            if !dragging, hypot(point.x - start.x, point.y - start.y) >= 4 {
                dragging = true
                onDragBegan?(start)
            }
            if dragging { onDragMoved?(point) }
        }
    }

    override func layout() {
        super.layout()
        applyScale(animated: false)
    }

    func setFadeScale(_ scale: CGFloat) {
        fadeScale = scale
        applyScale(animated: false)
    }

    private func applyScale(animated: Bool) {
        guard let layer, bounds.width > 0 else { return }
        let scale = fadeScale * (isHovered ? Self.hoverScale : 1)
        let target: CATransform3D
        if abs(scale - 1) < 0.0005 {
            target = CATransform3DIdentity
        } else {
            // A layer scales about its anchor point; this keeps the icon centered.
            let offsetX = bounds.midX - layer.anchorPoint.x * bounds.width
            let offsetY = bounds.midY - layer.anchorPoint.y * bounds.height
            target = CATransform3DConcat(
                CATransform3DConcat(CATransform3DMakeTranslation(-offsetX, -offsetY, 0),
                                    CATransform3DMakeScale(scale, scale, 1)),
                CATransform3DMakeTranslation(offsetX, offsetY, 0))
        }
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.transform = target
            CATransaction.commit()
            return
        }
        let current = layer.presentation()?.transform ?? layer.transform
        layer.transform = target
        let grow = CABasicAnimation(keyPath: "transform")
        grow.fromValue = NSValue(caTransform3D: current)
        grow.toValue = NSValue(caTransform3D: target)
        grow.duration = 0.14
        grow.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(grow, forKey: "hoverScale")
    }
}

/// Lets DockAway change the pointer while another app is in front, which
/// macOS otherwise ignores, through the window server's private
/// "SetsCursorInBackground" connection property. Looked up at run time; if
/// it's missing the pointer just stays an arrow.
@MainActor
enum BackgroundCursor {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    private static let functions: (MainConnection, SetProperty)? = {
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connection = dlsym(defaultHandle, "CGSMainConnectionID"),
              let setProperty = dlsym(defaultHandle, "CGSSetConnectionProperty") else { return nil }
        return (unsafeBitCast(connection, to: MainConnection.self),
                unsafeBitCast(setProperty, to: SetProperty.self))
    }()

    static func allow(_ allowed: Bool) {
        guard let (mainConnection, setProperty) = functions else { return }
        let connection = mainConnection()
        _ = setProperty(connection, connection, "SetsCursorInBackground" as CFString,
                        (allowed ? kCFBooleanTrue : kCFBooleanFalse) as CFTypeRef)
    }
}

/// The round close button under the pill while an app icon is dragged.
/// Dropping the icon on it quits that app. On macOS 26 and later it's the
/// same clear Liquid Glass as the pill, tinted red while an icon is over it.
@MainActor
private final class DesktopChangeCloseTargetView: NSView {
    /// The glass, on macOS 26 and later.
    private var glass: NSView?
    /// The red fill used before macOS 26 instead of a glass tint.
    private let fill = NSView()
    private let symbol = NSImageView()
    var isHighlighted = false {
        didSet {
            guard isHighlighted != oldValue else { return }
            updateHighlight(animated: true)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        let diameter = frame.width
        symbol.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        symbol.symbolConfiguration = .init(pointSize: 12, weight: .bold)
        symbol.imageScaling = .scaleNone
        symbol.frame = bounds
        symbol.autoresizingMask = [.width, .height]

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: bounds)
            glass.style = .clear
            glass.cornerRadius = diameter / 2
            let content = NSView(frame: bounds)
            content.addSubview(symbol)
            glass.contentView = content
            glass.autoresizingMask = [.width, .height]
            addSubview(glass)
            self.glass = glass
        } else {
            let material = NSVisualEffectView(frame: bounds)
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.maskImage = NSImage(size: bounds.size, flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
            material.autoresizingMask = [.width, .height]
            addSubview(material)

            fill.frame = bounds
            fill.autoresizingMask = [.width, .height]
            fill.wantsLayer = true
            fill.layer?.cornerRadius = diameter / 2
            fill.layer?.backgroundColor = NSColor.systemRed.cgColor
            fill.alphaValue = 0
            addSubview(fill)
            addSubview(symbol)
        }

        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Quit App")
        updateHighlight(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    private var maskedSize: NSSize = .zero

    /// The button grows and shrinks with its window, so its circle follows.
    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView, glass.cornerRadius != radius {
            glass.cornerRadius = radius
        }
        fill.layer?.cornerRadius = radius
        if let material = subviews.first as? NSVisualEffectView, bounds.size != maskedSize, bounds.width > 0 {
            maskedSize = bounds.size
            material.maskImage = NSImage(size: bounds.size, flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(ovalIn: rect).fill()
                return true
            }
        }
    }

    private func updateHighlight(animated: Bool) {
        symbol.contentTintColor = isHighlighted ? .white : .labelColor
        symbol.symbolConfiguration = .init(pointSize: isHighlighted ? 14 : 10, weight: .bold)
        if #available(macOS 26.0, *), let glass = glass as? NSGlassEffectView {
            glass.tintColor = isHighlighted ? NSColor.systemRed.withAlphaComponent(0.85) : nil
            return
        }
        let alpha: CGFloat = isHighlighted ? 0.9 : 0
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            fill.alphaValue = alpha
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            fill.animator().alphaValue = alpha
        }
    }
}

/// Hosts the Desktop Change Pill (and its drag/close helpers) in a private
/// SkyLight overlay Space at absolute level 400 so it composites above notch
/// utilities such as Droppy, which live in their own level-400 overlay Space
/// above all normal user Spaces regardless of `NSWindow.Level`.
private final class DesktopOverlaySpace {
    private static let absoluteLevel: Int32 = 400

    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias SpaceCreateFn = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SpaceDestroyFn = @convention(c) (Int32, UInt64) -> Int32
    private typealias SpaceSetAbsoluteLevelFn = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpacesFn = @convention(c) (Int32, CFArray) -> Int32
    private typealias HideSpacesFn = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindowsFn = @convention(c) (Int32, CFArray, CFArray) -> Void
    private typealias RemoveWindowsFn = @convention(c) (Int32, CFArray, CFArray) -> Void

    private struct Symbols {
        let mainConnection: MainConnectionFn
        let spaceCreate: SpaceCreateFn
        let spaceDestroy: SpaceDestroyFn
        let spaceSetAbsoluteLevel: SpaceSetAbsoluteLevelFn
        let showSpaces: ShowSpacesFn
        let hideSpaces: HideSpacesFn
        let addWindows: AddWindowsFn
        let removeWindows: RemoveWindowsFn
    }

    private static let symbols: Symbols? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let mainConn = dlsym(handle, "SLSMainConnectionID"),
              let create = dlsym(handle, "SLSSpaceCreate"),
              let destroy = dlsym(handle, "SLSSpaceDestroy"),
              let setLevel = dlsym(handle, "SLSSpaceSetAbsoluteLevel"),
              let show = dlsym(handle, "SLSShowSpaces"),
              let hide = dlsym(handle, "SLSHideSpaces"),
              let add = dlsym(handle, "SLSAddWindowsToSpaces"),
              let remove = dlsym(handle, "SLSRemoveWindowsFromSpaces") else {
            return nil
        }
        return Symbols(
            mainConnection: unsafeBitCast(mainConn, to: MainConnectionFn.self),
            spaceCreate: unsafeBitCast(create, to: SpaceCreateFn.self),
            spaceDestroy: unsafeBitCast(destroy, to: SpaceDestroyFn.self),
            spaceSetAbsoluteLevel: unsafeBitCast(setLevel, to: SpaceSetAbsoluteLevelFn.self),
            showSpaces: unsafeBitCast(show, to: ShowSpacesFn.self),
            hideSpaces: unsafeBitCast(hide, to: HideSpacesFn.self),
            addWindows: unsafeBitCast(add, to: AddWindowsFn.self),
            removeWindows: unsafeBitCast(remove, to: RemoveWindowsFn.self)
        )
    }()

    private(set) var spaceID: UInt64 = 0
    private var attachedWindowNumbers: Set<Int> = []

    deinit {
        destroy()
    }

    func attach(windowNumber: Int) {
        guard windowNumber > 0, let symbols = Self.symbols else { return }
        let connection = symbols.mainConnection()
        if spaceID == 0 {
            let created = symbols.spaceCreate(connection, 1, nil)
            guard created != 0 else { return }
            _ = symbols.spaceSetAbsoluteLevel(connection, created, Self.absoluteLevel)
            _ = symbols.showSpaces(connection, [NSNumber(value: created)] as CFArray)
            spaceID = created
        }
        attachedWindowNumbers.insert(windowNumber)
        symbols.addWindows(
            connection,
            [NSNumber(value: windowNumber)] as CFArray,
            [NSNumber(value: spaceID)] as CFArray
        )
    }

    func detach(windowNumber: Int) {
        guard windowNumber > 0, spaceID != 0, let symbols = Self.symbols else { return }
        attachedWindowNumbers.remove(windowNumber)
        symbols.removeWindows(
            symbols.mainConnection(),
            [NSNumber(value: windowNumber)] as CFArray,
            [NSNumber(value: spaceID)] as CFArray
        )
    }

    func destroy() {
        guard spaceID != 0, let symbols = Self.symbols else { return }
        let connection = symbols.mainConnection()
        let space = spaceID
        let windows = Array(attachedWindowNumbers)
        attachedWindowNumbers.removeAll()
        spaceID = 0
        if !windows.isEmpty {
            symbols.removeWindows(
                connection,
                windows.map(NSNumber.init(value:)) as CFArray,
                [NSNumber(value: space)] as CFArray
            )
        }
        _ = symbols.hideSpaces(connection, [NSNumber(value: space)] as CFArray)
        _ = symbols.spaceDestroy(connection, space)
    }
}

@MainActor
final class DesktopChangeTooltip: NSObject {
    // Native glass draws its rim and optical effects beyond its layout bounds.
    // Asymmetric headroom lets Swipe Glide translate and bounce horizontally
    // while giving the collapsing Hide orb room to travel straight into the
    // notch / top screen edge without per-frame WindowServer frame moves.
    // Sit above notch-HUD utilities (e.g., Droppy at layer 100 in a level-400
    // overlay Space) while remaining below screen savers and system indicators.
    static let overlayWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
    static let horizontalCanvasInset: CGFloat = 44
    static let topCanvasInset: CGFloat = 56
    static let bottomCanvasInset: CGFloat = 18

    private static func panelRect(expandingPill pillRect: NSRect) -> NSRect {
        NSRect(
            x: pillRect.minX - horizontalCanvasInset,
            y: pillRect.minY - bottomCanvasInset,
            width: pillRect.width + horizontalCanvasInset * 2,
            height: pillRect.height + bottomCanvasInset + topCanvasInset
        )
    }

    private static func pillRect(inPanelBounds bounds: NSRect) -> NSRect {
        NSRect(
            x: bounds.minX + horizontalCanvasInset,
            y: bounds.minY + bottomCanvasInset,
            width: bounds.width - horizontalCanvasInset * 2,
            height: bounds.height - bottomCanvasInset - topCanvasInset
        )
    }
    private static let hostHasInternalBattery: Bool = {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return false }
        return sources.contains { source in
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { return false }
            return description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
        }
    }()

    private func symbolName(for destination: DesktopChangeDestination) -> String {
        if destination.isFullscreen { return "arrow.up.left.and.arrow.down.right" }
        return CGDisplayIsBuiltin(destination.displayID) != 0 && Self.hostHasInternalBattery
            ? "laptopcomputer" : "display"
    }
    static let preferenceKey = "showDesktopChangeTooltip"
    static let durationPreferenceKey = "desktopChangeTooltipDuration"
    static let appIconsPreferenceKey = "desktopChangeTooltipShowsAppIcons"
    /// The most icons in one row.
    static let maximumAppIcons = 6
    static let appIconSpacing: CGFloat = 4
    /// The line after the app in front, and the space on each side of it.
    static let currentAppSeparatorWidth: CGFloat = 1
    static let currentAppSeparatorGap: CGFloat = 5
    /// How much wider the separator makes its row than an ordinary gap would.
    static var currentAppSeparatorExtraWidth: CGFloat {
        currentAppSeparatorWidth + 2 * currentAppSeparatorGap - appIconSpacing
    }
    /// The least space kept between a row of icons and the pill's edge.
    private static let iconRowMinimumMargin: CGFloat = 12
    /// The room the separator takes from its row's icons. It reaches into the
    /// pill's padding instead, so a row holds as many apps as without it.
    static var currentAppSeparatorRowCost: CGFloat {
        max(0, currentAppSeparatorExtraWidth
            - (pillLeadingPadding + pillTrailingPadding - 2 * iconRowMinimumMargin))
    }
    /// Gap between the text and the app icons beneath it.
    static let appIconRowSpacing: CGFloat = 6
    /// The pill's height without app icons.
    private static let basePillHeight: CGFloat = 44

    /// A capsule at the usual heights; a taller pill with app icons becomes a
    /// rounded rectangle instead of an oval.
    nonisolated static func cornerRadius(forHeight height: CGFloat) -> CGFloat {
        min(height / 2, 22)
    }
    static let defaultDuration: TimeInterval = 4.0
    static let minDuration: TimeInterval = 1.0
    static let maxDuration: TimeInterval = 10.0

    static var duration: TimeInterval {
        get {
            let saved = UserDefaults.standard.double(forKey: durationPreferenceKey)
            if saved >= minDuration && saved <= maxDuration {
                return saved
            }
            return defaultDuration
        }
        set {
            let clamped = min(maxDuration, max(minDuration, newValue))
            UserDefaults.standard.set(clamped, forKey: durationPreferenceKey)
        }
    }

    static var showsAppIcons: Bool {
        get { showsAppIcons(in: .standard) }
        set { UserDefaults.standard.set(newValue, forKey: appIconsPreferenceKey) }
    }

    static func showsAppIcons(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: appIconsPreferenceKey)
    }

    /// How many icons fit in a row of the given width, leaving room for a
    /// "+N" label when they don't all fit. The pill never grows for its icons.
    static func visibleAppIconCount(total: Int, rowWidth: CGFloat, iconSize: CGFloat,
                                    overflowLabelWidth: CGFloat) -> Int {
        func width(showing shown: Int) -> CGFloat {
            let overflow = shown < total ? appIconSpacing + overflowLabelWidth : 0
            guard shown > 0 else { return overflow }
            return CGFloat(shown) * iconSize + CGFloat(shown - 1) * appIconSpacing + overflow
        }
        var shown = min(total, maximumAppIcons)
        while shown > 0, width(showing: shown) > rowWidth { shown -= 1 }
        return shown
    }

    /// How many icons go in each row. Icons that fit in one row stay in one;
    /// beyond that they split evenly over two rows, the top one taking any
    /// extra (7 is 4 and 3). When even two full rows can't hold them all, the
    /// second row ends with "+N". `firstRowExtraWidth` is room the top row
    /// needs besides its icons, such as for the separator after the app in front.
    static func appIconRowCounts(total: Int, rowWidth: CGFloat, iconSize: CGFloat,
                                 overflowLabelWidth: CGFloat, firstRowExtraWidth: CGFloat = 0) -> [Int] {
        func fitting(_ width: CGFloat) -> Int {
            max(0, min(maximumAppIcons, Int((width + appIconSpacing) / (iconSize + appIconSpacing))))
        }
        let perRow = fitting(rowWidth)
        let perFirstRow = fitting(rowWidth - firstRowExtraWidth)
        guard total > 0, perFirstRow > 0 else { return [] }
        guard total > perFirstRow else { return [total] }
        guard total > perFirstRow + perRow else {
            let top = min(perFirstRow, (total + 1) / 2)
            return [top, total - top]
        }
        return [perFirstRow, visibleAppIconCount(total: total - perFirstRow, rowWidth: rowWidth,
                                                 iconSize: iconSize, overflowLabelWidth: overflowLabelWidth)]
    }

    /// The app in front leads, marked as current, then the rest by name. With
    /// no app in front among them, they're all by name.
    static func leadingWithCurrentApp(_ icons: [DesktopChangeAppIcon], current: pid_t?) -> [DesktopChangeAppIcon] {
        var lead: DesktopChangeAppIcon?
        var rest: [DesktopChangeAppIcon] = []
        for var icon in icons {
            icon.isCurrent = icon.processIdentifier == current && lead == nil
            if icon.isCurrent { lead = icon } else { rest.append(icon) }
        }
        rest.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (lead.map { [$0] } ?? []) + rest
    }


    /// Looks up a desktop's app icons, calling back on the main thread.
    var appIconProvider: ((UInt64, @escaping @MainActor ([DesktopChangeAppIcon]) -> Void) -> Void)?
    /// Returns the live active Space ID for a display (bypassing cached state)
    /// before restoring a cancelled gesture's icons.
    var currentSpaceIDProvider: (@MainActor (CGDirectDisplayID) -> UInt64?)?
    /// Brings forward the app whose icon was clicked.
    var onAppIconClick: ((pid_t) -> Void)?
    /// Follows the pointer while the pill shows, so the pill takes clicks
    /// only while the pointer is over it.
    private var pointerMonitors: [Any] = []
    /// Moves the app you switch to to the front of the row while the pill shows.
    private var activationObserver: NSObjectProtocol?
    /// Whether the pill steps aside, even while showing, such as in Mission
    /// Control, which shows the desktops itself.
    var mustStepAside: @MainActor () -> Bool = { false }
    /// Puts the pill back on every desktop. macOS takes a hidden pill off all
    /// but one when a full-screen desktop closes, and it would then show only
    /// on that one.
    var restoreToEveryDesktop: @MainActor (NSWindow) -> Void = { _ in }

    private var tracker = DesktopChangeTracker()
    private var presentation: DispatchWorkItem?
    private var dismissal: DispatchWorkItem?
    private var activePanel: DesktopTooltipAnchorPanel?
    private let overlaySpace = DesktopOverlaySpace()
    private var appearanceObservation: NSKeyValueObservation?
    private var gestureContactsActive = false
    private var dockSwipeActive = false
    private var gestureOrSwipeActive: Bool { gestureContactsActive || dockSwipeActive }
    private var presentationActive = false
    private var readingDuration: TimeInterval { Self.duration }
    /// Whether this pill has the app icon row. Set when the pill is created,
    /// so the row never comes and goes with the icons.
    private var showsIconRow = false
    /// Rows of app icons the pill has room for, none for an empty desktop. A
    /// pill fits its rows before it fades in, and while showing it grows and
    /// shrinks smoothly as they change.
    private var iconRowCount = 1
    private weak var iconAreaHeightConstraint: NSLayoutConstraint?
    /// A new pill waiting for its icons before it fades in.
    private weak var pendingRevealPanel: NSPanel?
    private var iconAreaHeight: CGFloat {
        guard iconRowCount > 0 else { return 0 }
        return CGFloat(iconRowCount) * appIconSize + CGFloat(iconRowCount - 1) * Self.appIconSpacing
    }
    /// An empty desktop gets the regular pill, without room for icons.
    private var currentPillHeight: CGFloat {
        guard showsIconRow, iconRowCount > 0 else { return Self.basePillHeight }
        return Self.basePillHeight + iconAreaHeight + Self.appIconRowSpacing + 1
    }
    private var contentWidth: CGFloat = 220
    private var generation = 0
    private var exitGeneration = 0
    private var latestDestinations: [DesktopChangeDestination] = []
    private var displayedDestination: DesktopChangeDestination?
    private weak var titleLabel: NSTextField?
    private weak var carouselTitleView: DesktopCarouselTitleView?
    private weak var subtitleLabel: NSTextField?
    private weak var destinationIcon: NSImageView?
    /// Holds the column of icon rows, plus the outgoing column during a fade.
    private weak var appIconArea: NSView?
    /// The current column of icon rows.
    private weak var appIconStrip: NSStackView?
    private var iconSwapGeneration = 0
    private static let iconFadeOutDuration: TimeInterval = 0.10
    private static let iconFadeInDuration: TimeInterval = 0.22
    private static let iconBloomDelay: TimeInterval = 0.04
    private static let iconHiddenScale: CGFloat = 0.90
    private static let swipeLandingRevealDelay: TimeInterval = 0.20
    private static let cancelledGestureRevealDelay: TimeInterval = 1.80
    private static let switchLandingRevealDelay: TimeInterval = 0.26
    private static let coldEnterLandingRevealDelay: TimeInterval = 0.24
    private var iconFadeAnimation: EasedAnimation?
    private var currentIconStripAlpha: CGFloat = 1
    private var currentIconStripScale: CGFloat = 1
    private var iconsTuckedForTransition = false
    private var gestureDidSwitchDesktop = false
    private var iconRevealWorkItem: DispatchWorkItem?
    private var iconBloomWorkItem: DispatchWorkItem?
    private var pendingLandedIcons: (spaceID: UInt64, icons: [DesktopChangeAppIcon])?
    private var cancelledGestureIcons: (spaceID: UInt64, icons: [DesktopChangeAppIcon])?
    private weak var pillSurface: NSView?
    private weak var contentContainerView: NSView?
    private var contentContainerWidthConstraint: NSLayoutConstraint?
    private var displayedAppIcons: [DesktopChangeAppIcon] = []
    private let appIconSize: CGFloat = 20
    private var canRemainVisible: (@MainActor () -> Bool)?
    private var dismissalDeadline: TimeInterval = 0
    /// A window being built ahead of the first desktop change.
    private var preparing = false
    /// App icons of the desktops beside the current one, looked up as a swipe
    /// starts, so the pill has them the moment the swipe arrives.
    private var prefetchedAppIcons: [UInt64: (icons: [DesktopChangeAppIcon], time: TimeInterval)] = [:]
    /// Lookups still under way, with whatever is waiting for each.
    private var prefetchWaiters: [UInt64: [@MainActor ([DesktopChangeAppIcon]) -> Void]] = [:]
    private static let prefetchedIconsLifetime: TimeInterval = 4
    // Calm pill-only Swipe Glide on Show + circular glass orb collapse upward
    // into the notch on Hide.
    private static let enterHorizontalOffset: CGFloat = 18
    private static let enterVerticalOffset: CGFloat = 2
    private static let enterInitialScale: CGFloat = 0.97
    private static let enterFadeDuration: TimeInterval = 0.24
    private static let boundaryEnterFadeDuration: TimeInterval = 0.11
    private static let orbSize: CGFloat = 26
    private static let morphStiffness: CGFloat = 260
    private static let morphDamping: CGFloat = 24
    private static let retractLiftStiffness: CGFloat = 220
    private static let retractLiftDamping: CGFloat = 23
    private static let exitLiftDelay: TimeInterval = 0.045
    private static let expandLiftOffset: CGFloat = 5
    private static let contentHideDuration: TimeInterval = 0.09
    private static let orbFadeOutDelay: TimeInterval = 0.195
    private static let orbFadeOutDuration: TimeInterval = 0.11
    private static let boundaryRevealIconWait: TimeInterval = 0.035
    private static let switchFollowThroughVelocity: CGFloat = 78
    private static let boundaryReboundVelocity: CGFloat = 420
    private static let maxHorizontalExcursion: CGFloat = 28
    private static let sizeSpringStiffness: CGFloat = 195
    private static let sizeSpringDamping: CGFloat = 23
    private static let shrinkHeightDelay: TimeInterval = 0.045
    private var motionDriver: DisplayLinkDriver?
    private var morphProgress = SpringScalar(value: 1, stiffness: 260, damping: 24)
    private var pillWidthSpring = SpringScalar(value: 220, stiffness: 195, damping: 23)
    private var pillHeightSpring = SpringScalar(value: 44, stiffness: 195, damping: 23)
    private var sizeDelayRemaining: TimeInterval = 0
    private var glideX = SpringScalar(value: 0, stiffness: 150, damping: 21)
    private var glideY = SpringScalar(value: 0, stiffness: 150, damping: 21)
    private var glideScale = SpringScalar(value: 1, stiffness: 150, damping: 21)
    private var exitFadeWorkItem: DispatchWorkItem?
    private var exitLiftDelayRemaining: TimeInterval = 0
    private static let enterDigitSlideDelay: TimeInterval = 0.045
    private var pendingEnterPreviousNumber: Int?
    private var pendingRevealDirection: DesktopChangeDirection = .none
    private var pendingRevealBoundaryBounce = false
    func setEnabled(_ enabled: Bool) {
        if !enabled {
            resetPanel()
            purgeCaches()
        }
    }

    func purgeCaches() {
        prefetchedAppIcons.removeAll()
        if !presentationActive {
            displayedAppIcons.removeAll()
        }
        releaseDragPanelsIfIdle()
    }

    private func releaseDragPanelsIfIdle() {
        if !isDraggingIcon, let panel = dragImagePanel {
            panel.orderOut(nil)
            overlaySpace.detach(windowNumber: panel.windowNumber)
            panel.contentView = nil
            panel.close()
            dragImagePanel = nil
        }
        if !isDraggingIcon, !closeTargetShowing, let panel = closeTargetPanel {
            stopCloseTargetLink()
            panel.orderOut(nil)
            overlaySpace.detach(windowNumber: panel.windowNumber)
            panel.contentView = nil
            panel.close()
            closeTargetPanel = nil
            closeTargetView = nil
        }
    }

    func resetPanel() {
        iconSwapGeneration &+= 1
        iconFadeAnimation?.invalidate()
        iconFadeAnimation = nil
        iconRevealWorkItem?.cancel()
        iconRevealWorkItem = nil
        iconBloomWorkItem?.cancel()
        iconBloomWorkItem = nil
        iconsTuckedForTransition = false
        gestureDidSwitchDesktop = false
        dockSwipeActive = false
        pendingLandedIcons = nil
        cancelledGestureIcons = nil
        sizeDelayRemaining = 0
        currentIconStripAlpha = 1
        currentIconStripScale = 1
        exitFadeWorkItem?.cancel()
        exitFadeWorkItem = nil
        exitGeneration &+= 1
        exitLiftDelayRemaining = 0
        dismiss(animated: false)
        if let panel = activePanel {
            panel.orderOut(nil)
            overlaySpace.detach(windowNumber: panel.windowNumber)
            panel.contentView = nil
            panel.close()
        }
        activePanel = nil
        titleLabel = nil
        carouselTitleView = nil
        subtitleLabel = nil
        destinationIcon = nil
        appIconArea = nil
        appIconStrip = nil
        pillSurface = nil
        contentContainerView = nil
        contentContainerWidthConstraint = nil
        displayedAppIcons = []
        iconRowCount = 1
        pendingEnterPreviousNumber = nil
        appearanceObservation?.invalidate()
        appearanceObservation = nil
        purgeCaches()
        overlaySpace.destroy()
    }

    /// Windows hosted in a private SkyLight overlay Space can report
    /// `isOnActiveSpace == false`, causing AppKit to skip propagating system
    /// Light/Dark changes to them. Refreshing the panel while preserving
    /// `appearance == nil` keeps native glass following system appearance.
    private func syncOverlayAppearance() {
        guard let effective = NSApp?.effectiveAppearance else { return }
        for panel in [activePanel, closeTargetPanel] {
            guard let panel, panel.appearance == nil else { continue }
            panel.appearance = effective
            panel.appearance = nil
        }
    }

    private var isPresented: Bool {
        presentationActive
    }

    func desktopGestureContactsChanged(_ fingers: Int) {
        let wasActive = gestureContactsActive
        gestureContactsActive = fingers >= 3
        if gestureContactsActive {
            dismissalDeadline = ProcessInfo.processInfo.systemUptime + readingDuration
            // A showing pill has to be on the next desktop before the swipe slides it in.
            if presentationActive, let activePanel { restoreToEveryDesktop(activePanel) }
            iconRevealWorkItem?.cancel()
            iconRevealWorkItem = nil
            if !wasActive && !dockSwipeActive {
                gestureDidSwitchDesktop = false
            }
        } else if wasActive && !dockSwipeActive && presentationActive && iconsTuckedForTransition {
            scheduleGestureEndReveal()
        }
    }

    func desktopHorizontalSwipeStarted() {
        dismissalDeadline = ProcessInfo.processInfo.systemUptime + readingDuration
        if presentationActive, let activePanel { restoreToEveryDesktop(activePanel) }
        iconRevealWorkItem?.cancel()
        iconRevealWorkItem = nil
        if presentationActive, showsIconRow, appIconProvider != nil, !reducesMotion, !iconsTuckedForTransition {
            tuckIconsForTransition(preservingCurrentIcons: true)
        }
    }

    func desktopDockSwipeChanged(active: Bool) {
        let wasSwipeActive = dockSwipeActive
        dockSwipeActive = active
        if active {
            dismissalDeadline = ProcessInfo.processInfo.systemUptime + readingDuration
            if presentationActive, let activePanel { restoreToEveryDesktop(activePanel) }
            iconRevealWorkItem?.cancel()
            iconRevealWorkItem = nil
            if !wasSwipeActive && !gestureContactsActive {
                gestureDidSwitchDesktop = false
            }
        } else if wasSwipeActive && !gestureContactsActive && presentationActive && iconsTuckedForTransition {
            scheduleGestureEndReveal()
        }
    }

    private func scheduleGestureEndReveal() {
        if gestureDidSwitchDesktop {
            scheduleIconLandingReveal(delay: Self.swipeLandingRevealDelay, allowCancelledRestore: false)
        } else {
            scheduleIconLandingReveal(delay: Self.cancelledGestureRevealDelay, allowCancelledRestore: true)
        }
    }

    func stepAsideIfNeeded() {
        guard isPresented, mustStepAside() else { return }
        dismiss(animated: true)
    }

    func update(_ destinations: [DesktopChangeDestination], preferredDisplayID: CGDirectDisplayID,
                directions: [CGDirectDisplayID: DesktopChangeDirection] = [:],
                canPresent: @escaping @MainActor () -> Bool) {
        let previousDestinations = latestDestinations
        latestDestinations = destinations
        canRemainVisible = canPresent
        let changed = tracker.update(destinations)
        guard UserDefaults.standard.bool(forKey: Self.preferenceKey) else {
            dismiss()
            return
        }
        guard let destination = changed.first(where: { $0.displayID == preferredDisplayID }) ?? changed.first else {
            if isPresented && mustStepAside() {
                dismiss(animated: true)
                return
            }
            if let displayedDestination,
               let current = destinations.first(where: { $0.displayID == displayedDestination.displayID }),
               current != displayedDestination, isPresented {
                updateContent(current, direction: directions[current.displayID] ?? .none)
            }
            return
        }
        let direction = directions[destination.displayID] ?? .none
        let previousDestination = previousDestinations.first(where: { $0.displayID == destination.displayID })
        let enterPreviousNumber = previousDestination.flatMap {
            DesktopTitleParts.parse(formatLabels(for: $0).title)?.number
        }
        if mustStepAside() {
            if isPresented {
                dismiss(animated: true)
            } else {
                generation += 1
                presentation?.cancel()
                presentation = nil
            }
            pendingEnterPreviousNumber = enterPreviousNumber
            schedule(destination, direction: direction, generation: generation,
                     readiness: DesktopTooltipReadiness(), attemptsRemaining: 150, canPresent: canPresent)
            return
        }
        generation += 1
        presentation?.cancel()
        presentation = nil
        if isPresented {
            updateContent(destination, direction: direction)
            scheduleDismissal()
            return
        }
        pendingEnterPreviousNumber = enterPreviousNumber
        guard canPresent() else {
            schedule(destination, direction: direction, generation: generation,
                     readiness: DesktopTooltipReadiness(), attemptsRemaining: 150, canPresent: canPresent)
            return
        }
        show(destination, direction: direction, isBoundaryBounce: false)
    }

    /// Shows or refreshes the pill for the desktop currently active on a
    /// display—such as when swiping past the first or last Space—without
    /// modifying `DesktopChangeTracker`'s baseline.
    func showCurrent(_ destination: DesktopChangeDestination,
                     direction: DesktopChangeDirection = .none,
                     isBoundaryBounce: Bool = false,
                     canPresent: @escaping @MainActor () -> Bool) {
        canRemainVisible = canPresent
        guard UserDefaults.standard.bool(forKey: Self.preferenceKey) else {
            dismiss()
            return
        }
        if mustStepAside() {
            if isPresented { dismiss(animated: true) }
            return
        }
        guard canPresent() else { return }
        generation += 1
        presentation?.cancel()
        presentation = nil
        if isPresented {
            updateContent(destination, direction: .none)
            if isBoundaryBounce && direction != .none
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                applyBoundaryBounceImpulse(direction: direction)
            }
            scheduleDismissal()
            return
        }
        pendingEnterPreviousNumber = nil
        show(destination, direction: direction, isBoundaryBounce: isBoundaryBounce)
    }

    /// Looks up the app icons of the desktops a swipe could go to, so the
    /// pill shows them the moment the swipe arrives.
    func prefetchAppIcons(for spaceIDs: [UInt64]) {
        guard Self.showsAppIcons, let appIconProvider,
              UserDefaults.standard.bool(forKey: Self.preferenceKey) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        prefetchedAppIcons = prefetchedAppIcons.filter { now - $0.value.time < Self.prefetchedIconsLifetime }
        for spaceID in spaceIDs where prefetchWaiters[spaceID] == nil {
            prefetchWaiters[spaceID] = []
            appIconProvider(spaceID) { [weak self] icons in
                guard let self else { return }
                self.prefetchedAppIcons[spaceID] = (icons, ProcessInfo.processInfo.systemUptime)
                let waiters = self.prefetchWaiters.removeValue(forKey: spaceID) ?? []
                waiters.forEach { $0(icons) }
            }
        }
    }

    private func schedule(_ destination: DesktopChangeDestination,
                          direction: DesktopChangeDirection,
                          generation: Int,
                          readiness: DesktopTooltipReadiness,
                          attemptsRemaining: Int, canPresent: @escaping @MainActor () -> Bool) {
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation,
                  let current = self.latestDestinations.first(where: {
                      $0.displayID == destination.displayID && $0.spaceID == destination.spaceID
                  }),
                  UserDefaults.standard.bool(forKey: Self.preferenceKey) else { return }
            var readiness = readiness
            guard readiness.update(isReady: canPresent() && !self.mustStepAside(),
                                   now: ProcessInfo.processInfo.systemUptime,
                                   settlingDuration: 0.05) else {
                if attemptsRemaining > 0 {
                    self.schedule(destination, direction: direction, generation: generation, readiness: readiness,
                                  attemptsRemaining: attemptsRemaining - 1, canPresent: canPresent)
                }
                return
            }
            self.presentation = nil
            self.show(current, direction: direction, isBoundaryBounce: false)
        }
        presentation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: work)
    }

    func dismiss(animated: Bool = false) {
        cancelIconDrag()
        stopFollowingPointer()
        generation += 1
        iconSwapGeneration &+= 1
        iconFadeAnimation?.invalidate()
        iconFadeAnimation = nil
        iconRevealWorkItem?.cancel()
        iconRevealWorkItem = nil
        iconBloomWorkItem?.cancel()
        iconBloomWorkItem = nil
        iconsTuckedForTransition = false
        gestureDidSwitchDesktop = false
        dockSwipeActive = false
        pendingLandedIcons = nil
        cancelledGestureIcons = nil
        sizeDelayRemaining = 0
        currentIconStripAlpha = 1
        currentIconStripScale = 1
        exitGeneration &+= 1
        let closingGeneration = exitGeneration
        presentation?.cancel()
        presentation = nil
        dismissal?.cancel()
        dismissal = nil
        exitFadeWorkItem?.cancel()
        exitFadeWorkItem = nil
        exitLiftDelayRemaining = 0
        pendingEnterPreviousNumber = nil
        presentationActive = false
        pendingRevealPanel = nil
        prefetchedAppIcons.removeAll()
        guard let panel = activePanel else {
            stopMotionDriver(snapToRest: true)
            return
        }
        // Keep the window and native glass alive for the next presentation.
        // A late fade completion must never hide a newly refreshed capsule.
        if animated && panel.isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Fade content out first, collapse into the circular glass orb,
            // lift straight into the notch/top bezel, then fade the orb out.
            exitLiftDelayRemaining = Self.exitLiftDelay
            morphProgress.stiffness = Self.morphStiffness
            morphProgress.damping = Self.morphDamping
            morphProgress.target = 0
            glideY.stiffness = Self.retractLiftStiffness
            glideY.damping = Self.retractLiftDamping
            glideY.target = notchRetractLift(for: panel)
            glideX.target = 0
            glideScale.target = 1
            startMotionDriverIfNeeded()
            if let contentContainerView {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.contentHideDuration
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.67, 0)
                    contentContainerView.animator().alphaValue = 0
                }
            }
            let fadeOut = DispatchWorkItem { [weak self, weak panel] in
                guard let self, let panel,
                      self.exitGeneration == closingGeneration,
                      !self.presentationActive else { return }
                self.exitFadeWorkItem = nil
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = Self.orbFadeOutDuration
                    context.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.67, 0)
                    panel.animator().alphaValue = 0
                } completionHandler: { [weak self, weak panel] in
                    Task { @MainActor in
                        guard let self, self.exitGeneration == closingGeneration,
                              !self.presentationActive else { return }
                        self.stopMotionDriver(snapToRest: true)
                        panel?.orderOut(nil)
                    }
                }
            }
            exitFadeWorkItem = fadeOut
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.orbFadeOutDelay, execute: fadeOut)
        } else {
            stopMotionDriver(snapToRest: true)
            panel.orderOut(nil)
        }
    }

    private func formatLabels(for destination: DesktopChangeDestination) -> (title: String, subtitle: String) {
        if destination.isFullscreen {
            let isGenericFullscreen = destination.title.caseInsensitiveCompare("fullscreen") == .orderedSame
            let title = isGenericFullscreen ? "Fullscreen" : destination.title
            return (title, destination.displayName)
        } else {
            return (destination.title, destination.displayName)
        }
    }

    private static let overflowFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
    // Everything is centered, so both sides get the same padding.
    private static let pillLeadingPadding: CGFloat = 16
    private static let pillTrailingPadding: CGFloat = 16

    private func calculateContentWidth(titleText: String, subtitleText: String) -> CGFloat {
        let iconWidth: CGFloat = 16
        // Labels draw their text with about 2 pt of padding on each side.
        let labelPadding: CGFloat = 4
        let titleWidth = ceil((titleText as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)]).width) + labelPadding
        let subtitleWidth = ceil((subtitleText as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11, weight: .regular)]).width) + labelPadding
        let leadingPadding = Self.pillLeadingPadding
        let spacingAfterIcon: CGFloat = 3
        let trailingPadding = Self.pillTrailingPadding
        // The glyph and title share the first line, centered over the display
        // name. The app icons fit within this width, so they never resize the pill.
        let labelWidth = max(iconWidth + spacingAfterIcon + titleWidth, subtitleWidth)
        let calculated = leadingPadding + labelWidth + trailingPadding
        // With app icons, the narrowest pill still holds a full row of them.
        let fullIconRow = CGFloat(Self.maximumAppIcons) * appIconSize
            + CGFloat(Self.maximumAppIcons - 1) * Self.appIconSpacing
        let minimumWidth = showsIconRow
            ? max(160, leadingPadding + fullIconRow + trailingPadding)
            : 160
        return max(minimumWidth, min(380, calculated))
    }

    private func notchRetractLift(for panel: NSPanel) -> CGFloat {
        let restingTop = restingPillFrame(in: panel).maxY
        let screen = displayedDestination.flatMap { NSScreen.screen(withDisplayID: $0.displayID) }
            ?? panel.screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return 42 }
        let distanceToScreenTop = max(0, screen.frame.maxY - restingTop)
        let hasNotch: Bool
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           right.minX > left.maxX {
            hasNotch = true
        } else {
            hasNotch = false
        }
        let screenFrame = screen.frame
        let hasScreenAbove = NSScreen.screens.contains { other in
            guard other != screen else { return false }
            let otherFrame = other.frame
            let verticallyAdjacent = abs(otherFrame.minY - screenFrame.maxY) <= 2
            let horizontallyOverlaps = otherFrame.maxX > screenFrame.minX
                && otherFrame.minX < screenFrame.maxX
            return verticallyAdjacent && horizontallyOverlaps
        }
        if hasNotch {
            // Tuck the 26×26 collapsed orb completely inside the physical notch
            // while stopping 1 pt shy of screen.frame.maxY so it never crosses
            // onto a stacked display above.
            return min(Self.topCanvasInset - 2, max(34, distanceToScreenTop - 1))
        }
        if hasScreenAbove {
            return min(Self.topCanvasInset - 2, max(24, distanceToScreenTop - 1))
        }
        // Standalone/side-by-side non-notched display: rise right into the top bezel.
        return min(Self.topCanvasInset - 2, max(36, distanceToScreenTop + 4))
    }

    private func restingPillFrame(in panel: NSPanel) -> NSRect {
        let top = panel.frame.maxY - Self.topCanvasInset
        let width = pillWidthSpring.value > 0
            ? pillWidthSpring.value
            : max(0, panel.frame.width - Self.horizontalCanvasInset * 2)
        let height = pillHeightSpring.value > 0
            ? pillHeightSpring.value
            : max(0, panel.frame.height - Self.topCanvasInset - Self.bottomCanvasInset)
        return NSRect(x: panel.frame.midX - width / 2, y: top - height, width: width, height: height)
    }

    private func panelFrame(for width: CGFloat, destination: DesktopChangeDestination) -> NSRect {
        panelFrame(forPillWidth: width, pillHeight: currentPillHeight, destination: destination)
    }

    private func panelFrame(forPillWidth width: CGFloat,
                            pillHeight: CGFloat,
                            destination: DesktopChangeDestination) -> NSRect {
        let gapBelowMenuBar: CGFloat = 6
        let screen = NSScreen.screen(withDisplayID: destination.displayID)
            ?? NSScreen.main ?? NSScreen.screens.first

        guard let screen else {
            return Self.panelRect(expandingPill: NSRect(x: 0, y: 0, width: width, height: pillHeight))
        }

        let anchor = DesktopTooltipPlacement.centeredMenuBarAnchor(
            screenFrame: screen.frame, visibleFrame: screen.visibleFrame)
        var panelX = anchor.midX - width / 2
        let panelY = anchor.minY - pillHeight - gapBelowMenuBar
        let minX = screen.visibleFrame.minX + 8
        let maxX = screen.visibleFrame.maxX - width - 8
        if minX <= maxX {
            panelX = min(max(panelX, minX), maxX)
        }
        return Self.panelRect(expandingPill: NSRect(x: panelX, y: panelY, width: width, height: pillHeight))
    }

    private func updateContent(_ destination: DesktopChangeDestination,
                               requestsIcons: Bool = true,
                               direction: DesktopChangeDirection = .none) {
        // A pill already showing stays with you only if it's on every desktop.
        if presentationActive, let activePanel { restoreToEveryDesktop(activePanel) }
        let shouldAnimate = presentationActive && activePanel?.isVisible == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let labels = formatLabels(for: destination)
        let previousTitle = displayedDestination.map { formatLabels(for: $0).title }
        let desktopChanged = displayedDestination?.spaceID != destination.spaceID

        // Numbered desktops use the Crisp Slot carousel; fullscreen and custom
        // titles fall back to the plain label with a cross-fade.
        if let newParts = DesktopTitleParts.parse(labels.title), let carousel = carouselTitleView {
            let wasCarouselVisible = !carousel.isHidden
            let oldNumber = wasCarouselVisible
                ? carousel.currentNumber
                : previousTitle.flatMap { DesktopTitleParts.parse($0)?.number }
            titleLabel?.isHidden = true
            carousel.isHidden = false
            let effectiveDirection: DesktopChangeDirection
            if direction != .none {
                effectiveDirection = direction
            } else if desktopChanged, let oldNumber, oldNumber != newParts.number {
                effectiveDirection = newParts.number > oldNumber ? .forward : .backward
            } else {
                effectiveDirection = .none
            }
            if shouldAnimate && wasCarouselVisible && effectiveDirection != .none,
               let oldNumber, oldNumber != newParts.number {
                carousel.animateTransition(
                    from: oldNumber,
                    to: newParts,
                    direction: effectiveDirection,
                    animateSuffixChange: true,
                    delay: 0
                )
                startMotionDriverIfNeeded()
            } else {
                carousel.setStatic(newParts, animateSuffixChange: shouldAnimate && wasCarouselVisible)
            }
        } else {
            carouselTitleView?.snapToRest()
            carouselTitleView?.isHidden = true
            let wasHidden = titleLabel?.isHidden == true
            titleLabel?.isHidden = false
            if let label = titleLabel, label.stringValue != labels.title {
                if shouldAnimate && !wasHidden {
                    label.wantsLayer = true
                    let fade = CATransition()
                    fade.type = .fade
                    fade.duration = 0.16
                    label.layer?.add(fade, forKey: "desktopNumberChange")
                }
                label.stringValue = labels.title
            }
        }

        // Fade only text that changes. The fade drops a label's glass vibrancy
        // while it runs, so an unchanged display name would flash the backdrop's
        // color on every switch.
        if let label = subtitleLabel, label.stringValue != labels.subtitle {
            if shouldAnimate {
                label.wantsLayer = true
                let fade = CATransition()
                fade.type = .fade
                fade.duration = 0.16
                label.layer?.add(fade, forKey: "desktopNumberChange")
            }
            label.stringValue = labels.subtitle
        }
        displayedDestination = destination
        let targetWidth = calculateContentWidth(titleText: labels.title, subtitleText: labels.subtitle)
        contentWidth = targetWidth
        contentContainerWidthConstraint?.constant = targetWidth - Self.pillLeadingPadding - Self.pillTrailingPadding
        if shouldAnimate && direction != .none && desktopChanged {
            glideX.stiffness = 140
            glideX.damping = 20
            glideX.target = 0
            glideX.velocity = min(max(glideX.velocity + direction.sign * Self.switchFollowThroughVelocity, -220), 220)
            startMotionDriverIfNeeded()
        }
        if desktopChanged {
            gestureDidSwitchDesktop = true
            dockSwipeActive = false
            cancelledGestureIcons = nil
        }
        if desktopChanged && showsIconRow && appIconProvider != nil && shouldAnimate {
            tuckIconsForTransition(preservingCurrentIcons: false)
            if requestsIcons { requestAppIcons(for: destination, crossFade: true) }
            scheduleIconLandingReveal(delay: Self.switchLandingRevealDelay, allowCancelledRestore: false)
        } else if desktopChanged && requestsIcons {
            requestAppIcons(for: destination, crossFade: shouldAnimate)
        }
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        destinationIcon?.image = NSImage(systemSymbolName: symbolName(for: destination), accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        destinationIcon?.contentTintColor = destination.isFullscreen ? .systemGreen : .systemBlue

        resizePanel(toContentWidth: targetWidth, destination: destination)
    }

    private func scheduleDismissal() {
        dismissal?.cancel()
        dismissalDeadline = ProcessInfo.processInfo.systemUptime + readingDuration
        checkDismissal(generation: generation)
    }

    private func checkDismissal(generation: Int) {
        let close = DispatchWorkItem { [weak self] in
            guard let self, self.generation == generation, self.isPresented else { return }
            if self.mustStepAside() {
                self.dismiss(animated: true)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let ready = self.canRemainVisible?() != false
            // It also stays while the pointer rests on it, to pick an app.
            if !ready || self.gestureOrSwipeActive || self.pointerIsOverPill || self.isDraggingIcon {
                self.dismissalDeadline = now + self.readingDuration
            }
            if now >= self.dismissalDeadline {
                self.dismiss(animated: true)
            } else {
                self.checkDismissal(generation: generation)
            }
        }
        dismissal = close
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: close)
    }

    private func show(_ destination: DesktopChangeDestination,
                      direction: DesktopChangeDirection,
                      isBoundaryBounce: Bool) {
        exitFadeWorkItem?.cancel()
        exitFadeWorkItem = nil
        exitGeneration &+= 1
        exitLiftDelayRemaining = 0
        if let panel = activePanel {
            let wasVisible = panel.isVisible && panel.alphaValue > 0
            let coldTuck = !wasVisible && showsIconRow && appIconProvider != nil && !reducesMotion
            if !wasVisible {
                appIconArea?.subviews.forEach { $0.removeFromSuperview() }
                appIconStrip = nil
                displayedAppIcons = []
                iconRevealWorkItem?.cancel()
                iconRevealWorkItem = nil
                iconBloomWorkItem?.cancel()
                iconBloomWorkItem = nil
                pendingLandedIcons = nil
                cancelledGestureIcons = nil
                gestureDidSwitchDesktop = !isBoundaryBounce
                dockSwipeActive = false
                iconsTuckedForTransition = coldTuck
                setIconRowCount(coldTuck ? 0 : 1)
            } else {
                // Caught fading out: it redirects smoothly back into view.
                presentationActive = true
            }
            updateContent(destination, requestsIcons: wasVisible, direction: wasVisible ? direction : .none)
            presentationActive = true
            scheduleDismissal()
            if wasVisible {
                reveal(panel, direction: direction, isBoundaryBounce: isBoundaryBounce)
            } else if coldTuck {
                requestAppIcons(for: destination, crossFade: true)
                reveal(panel, direction: direction, isBoundaryBounce: isBoundaryBounce)
                scheduleIconLandingReveal(delay: Self.coldEnterLandingRevealDelay, allowCancelledRestore: false)
            } else {
                revealWithIcons(panel, destination: destination, direction: direction, isBoundaryBounce: isBoundaryBounce)
            }
            return
        }

        buildPanel(for: destination)
        guard let panel = activePanel else { return }
        presentationActive = true
        scheduleDismissal()
        if showsIconRow && appIconProvider != nil && !reducesMotion {
            iconsTuckedForTransition = true
            pendingLandedIcons = nil
            cancelledGestureIcons = nil
            gestureDidSwitchDesktop = !isBoundaryBounce
            dockSwipeActive = false
            requestAppIcons(for: destination, crossFade: true)
            reveal(panel, direction: direction, isBoundaryBounce: isBoundaryBounce)
            scheduleIconLandingReveal(delay: Self.coldEnterLandingRevealDelay, allowCancelledRestore: false)
        } else {
            revealWithIcons(panel, destination: destination, direction: direction, isBoundaryBounce: isBoundaryBounce)
        }
    }

    /// Builds the pill's window lazily on first desktop change instead of
    /// eagerly allocating glass/backing resources at launch.
    func prepare(for destination: DesktopChangeDestination) {}

    /// Builds the pill's window, hidden, showing the given desktop.
    private func buildPanel(for destination: DesktopChangeDestination) {
        displayedAppIcons = []
        showsIconRow = Self.showsAppIcons
        iconRowCount = (showsIconRow && appIconProvider != nil && !reducesMotion) ? 0 : 1
        let pillHeight = currentPillHeight
        let leadingPadding = Self.pillLeadingPadding
        let trailingPadding = Self.pillTrailingPadding
        let spacingAfterIcon: CGFloat = 3
        let iconSize: CGFloat = 16

        let labels = formatLabels(for: destination)
        contentWidth = calculateContentWidth(titleText: labels.title, subtitleText: labels.subtitle)
        let frame = panelFrame(for: contentWidth, destination: destination)

        let icon = NSImageView()
        icon.image = NSImage(
            systemSymbolName: symbolName(for: destination),
            accessibilityDescription: nil
        )
        icon.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        icon.contentTintColor = destination.isFullscreen ? .systemGreen : .systemBlue
        icon.imageScaling = .scaleProportionallyDown
        icon.setAccessibilityElement(false)
        icon.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: labels.title)
        title.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        title.textColor = .labelColor
        title.alignment = .center
        title.maximumNumberOfLines = 1
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.required, for: .horizontal)

        let subtitle = NSTextField(labelWithString: labels.subtitle)
        subtitle.font = .systemFont(ofSize: 11, weight: .regular)
        subtitle.textColor = .secondaryLabelColor
        subtitle.alignment = .center
        subtitle.maximumNumberOfLines = 1
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        titleLabel = title
        subtitleLabel = subtitle
        destinationIcon = icon
        displayedDestination = destination

        let carousel = DesktopCarouselTitleView()
        carouselTitleView = carousel
        if let parts = DesktopTitleParts.parse(labels.title) {
            carousel.setStatic(parts, animateSuffixChange: false)
            carousel.isHidden = false
            title.isHidden = true
        } else {
            carousel.isHidden = true
            title.isHidden = false
        }

        // The display glyph sits just left of the title, and the two are
        // centered over the display name. The app icons get their own row
        // beneath, centered in the pill.
        let titleRow = NSStackView(views: [icon, title, carousel])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = spacingAfterIcon

        let labelRow = NSStackView(views: [titleRow, subtitle])
        labelRow.orientation = .vertical
        labelRow.alignment = .centerX
        labelRow.spacing = 1

        // The destination desktop's app icons, beneath the text and filled in
        // once they're looked up.
        let iconRow = NSView()
        iconRow.translatesAutoresizingMaskIntoConstraints = false
        iconRow.isHidden = !showsIconRow
        appIconArea = iconRow
        appIconStrip = nil

        let containerRow = NSStackView(views: [labelRow, iconRow])
        containerRow.orientation = .vertical
        containerRow.alignment = .centerX
        containerRow.spacing = Self.appIconRowSpacing
        containerRow.translatesAutoresizingMaskIntoConstraints = false
        // Full width, so the icons sit in the middle of the pill, and as tall
        // as the rows it has room for.
        let iconAreaHeight = iconRow.heightAnchor.constraint(equalToConstant: self.iconAreaHeight)
        iconAreaHeightConstraint = iconAreaHeight
        NSLayoutConstraint.activate([
            iconRow.widthAnchor.constraint(equalTo: containerRow.widthAnchor),
            iconAreaHeight
        ])

        let content = NSView(frame: NSRect(x: 0, y: 0, width: contentWidth, height: pillHeight))
        content.autoresizingMask = [.width, .height]
        // While the pill grows or shrinks, a second icon row is cut off at its
        // edge instead of drawing below it.
        content.clipsToBounds = true
        content.addSubview(containerRow)
        let surface: NSView
        if #available(macOS 26.0, *) {
            surface = DesktopPillGlassSurfaceView(
                frame: content.bounds,
                content: content,
                cornerRadius: Self.cornerRadius(forHeight: pillHeight)
            )
        } else {
            let material = DesktopPillMaterialView(frame: content.bounds)
            material.material = .popover
            material.blendingMode = .behindWindow
            material.state = .active
            material.addSubview(content)
            surface = material
        }
        surface.autoresizingMask = []
        pillSurface = surface
        // Inherit the system appearance so a retained pill follows Light and
        // Dark changes.
        surface.appearance = nil

        // The text keeps its place at the top while a second icon row grows
        // the pill downward. Centering at fixed full width lets the clipped
        // capsule expand from / collapse into a 44×44 orb with zero layout fights.
        let topInset = (Self.basePillHeight - labelRow.fittingSize.height) / 2
        contentContainerView = containerRow
        let containerWidth = containerRow.widthAnchor.constraint(
            equalToConstant: contentWidth - leadingPadding - trailingPadding
        )
        contentContainerWidthConstraint = containerWidth
        NSLayoutConstraint.activate([
            containerRow.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            containerWidth,
            containerRow.topAnchor.constraint(equalTo: content.topAnchor, constant: topInset),
            icon.widthAnchor.constraint(equalToConstant: iconSize),
            icon.heightAnchor.constraint(equalToConstant: iconSize)
        ])

        let panel = DesktopTooltipAnchorPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = Self.overlayWindowLevel
        overlaySpace.attach(windowNumber: panel.windowNumber)
        if appearanceObservation == nil {
            appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.syncOverlayAppearance()
                }
            }
        }
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .stationary,
            .fullScreenAuxiliary,
            .ignoresCycle
        ]
        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        surface.frame = Self.pillRect(inPanelBounds: container.bounds)
        container.addSubview(surface)
        panel.contentView = container
        container.layoutSubtreeIfNeeded()
        activePanel = panel
        pillWidthSpring = SpringScalar(
            value: contentWidth,
            stiffness: Self.sizeSpringStiffness,
            damping: Self.sizeSpringDamping
        )
        pillHeightSpring = SpringScalar(
            value: pillHeight,
            stiffness: Self.sizeSpringStiffness,
            damping: Self.sizeSpringDamping
        )
        sizeDelayRemaining = 0
        syncOverlayAppearance()
        applyMotionLayout()
    }

    /// Fades the pill in with its icons already in place, waiting only briefly
    /// for them so a slow lookup never delays the pill.
    private func revealWithIcons(_ panel: NSPanel,
                                 destination: DesktopChangeDestination,
                                 direction: DesktopChangeDirection,
                                 isBoundaryBounce: Bool) {
        pendingRevealDirection = direction
        pendingRevealBoundaryBounce = isBoundaryBounce
        guard showsIconRow, appIconProvider != nil else {
            reveal(panel, direction: direction, isBoundaryBounce: isBoundaryBounce)
            return
        }
        pendingRevealPanel = panel
        requestAppIcons(for: destination, crossFade: false) { [weak self] in
            self?.finishPendingReveal(panel)
        }
        let timeout = isBoundaryBounce ? Self.boundaryRevealIconWait : 0.15
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finishPendingReveal(panel)
        }
    }

    private func finishPendingReveal(_ panel: NSPanel) {
        guard pendingRevealPanel === panel, presentationActive else { return }
        pendingRevealPanel = nil
        reveal(panel, direction: pendingRevealDirection, isBoundaryBounce: pendingRevealBoundaryBounce)
    }

    /// Fills in the destination desktop's app icons once they're looked up,
    /// ignoring results for a desktop the pill no longer shows.
    private func requestAppIcons(for destination: DesktopChangeDestination, crossFade: Bool,
                                 completion: (() -> Void)? = nil) {
        guard showsIconRow, let appIconProvider else {
            completion?()
            return
        }
        let spaceID = destination.spaceID
        func deliver(_ icons: [DesktopChangeAppIcon]) {
            guard displayedDestination?.spaceID == spaceID, appIconArea != nil else { return }
            if iconsTuckedForTransition {
                pendingLandedIcons = (spaceID, icons)
            } else if appIconStrip == nil && !icons.isEmpty && crossFade {
                expandAndBloomIcons(icons)
            } else {
                setAppIcons(icons, crossFade: crossFade)
            }
        }
        if let prefetched = prefetchedAppIcons[spaceID],
           ProcessInfo.processInfo.systemUptime - prefetched.time < Self.prefetchedIconsLifetime {
            deliver(prefetched.icons)
            completion?()
            return
        }
        let apply: @MainActor ([DesktopChangeAppIcon]) -> Void = { [weak self] icons in
            defer { completion?() }
            self?.deliverIcons(icons, for: spaceID, crossFade: crossFade)
        }
        if prefetchWaiters[spaceID] != nil {
            prefetchWaiters[spaceID]?.append(apply)
        } else {
            appIconProvider(spaceID, apply)
        }
    }

    private func deliverIcons(_ icons: [DesktopChangeAppIcon], for spaceID: UInt64, crossFade: Bool) {
        guard displayedDestination?.spaceID == spaceID, appIconArea != nil else { return }
        if iconsTuckedForTransition {
            pendingLandedIcons = (spaceID, icons)
        } else if appIconStrip == nil && !icons.isEmpty && crossFade {
            expandAndBloomIcons(icons)
        } else {
            setAppIcons(icons, crossFade: crossFade)
        }
    }

    private func tuckIconsForTransition(preservingCurrentIcons: Bool) {
        guard showsIconRow, appIconProvider != nil, !reducesMotion else { return }
        iconRevealWorkItem?.cancel()
        iconRevealWorkItem = nil
        iconBloomWorkItem?.cancel()
        iconBloomWorkItem = nil
        iconsTuckedForTransition = true
        if preservingCurrentIcons {
            if let currentSpaceID = displayedDestination?.spaceID,
               !displayedAppIcons.isEmpty,
               cancelledGestureIcons?.spaceID != currentSpaceID {
                cancelledGestureIcons = (currentSpaceID, displayedAppIcons)
            }
        } else {
            cancelledGestureIcons = nil
            pendingLandedIcons = nil
        }
        // Always drop stale displayed icons while tucked so frontmost-app
        // notifications or later callbacks can never re-expand the old desktop.
        displayedAppIcons = []
        guard appIconStrip != nil || iconRowCount > 0 else { return }
        iconFadeAnimation?.invalidate()
        iconFadeAnimation = nil
        let outgoing = appIconStrip
        let outgoingAlpha = currentIconStripAlpha
        let outgoingScale = currentIconStripScale
        iconSwapGeneration &+= 1
        let swapGen = iconSwapGeneration
        appIconStrip = nil
        appIconArea?.subviews.filter { $0 !== outgoing }.forEach { $0.removeFromSuperview() }
        let shouldDelayShrink = outgoing != nil && outgoingAlpha > 0.01
        setIconRowCount(0, delayShrink: shouldDelayShrink)

        guard let outgoing, let area = appIconArea, outgoingAlpha > 0.01 else {
            outgoing?.removeFromSuperview()
            iconAreaHeightConstraint?.constant = iconAreaHeight
            currentIconStripAlpha = 1
            currentIconStripScale = 1
            return
        }
        let duration = max(0.045, Self.iconFadeOutDuration * Double(outgoingAlpha))
        iconFadeAnimation = EasedAnimation(view: area, duration: duration, curve: easeOutSine) { [weak self, weak outgoing] progress, finished in
            guard let self, self.iconSwapGeneration == swapGen else { return }
            let alpha = outgoingAlpha * (1 - progress)
            let scale = outgoingScale + (Self.iconHiddenScale - outgoingScale) * progress
            if let outgoing {
                Self.applyIconStripPresentation(outgoing, alpha: alpha, scale: scale)
            }
            self.currentIconStripAlpha = alpha
            self.currentIconStripScale = scale
            if finished {
                outgoing?.removeFromSuperview()
                self.iconFadeAnimation = nil
                self.iconAreaHeightConstraint?.constant = self.iconAreaHeight
                self.currentIconStripAlpha = 1
                self.currentIconStripScale = 1
            }
        }
    }

    private func scheduleIconLandingReveal(delay: TimeInterval, allowCancelledRestore: Bool = false) {
        guard showsIconRow, presentationActive, !reducesMotion else { return }
        iconRevealWorkItem?.cancel()
        iconRevealWorkItem = nil
        guard !gestureOrSwipeActive else { return }
        let scheduledGeneration = generation
        let item = DispatchWorkItem { [weak self] in
            guard let self,
                  self.generation == scheduledGeneration,
                  self.presentationActive,
                  !self.gestureOrSwipeActive else { return }
            self.iconRevealWorkItem = nil
            self.revealLandedIcons(allowCancelledRestore: allowCancelledRestore)
        }
        iconRevealWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func revealLandedIcons(allowCancelledRestore: Bool) {
        guard presentationActive, !gestureOrSwipeActive else { return }
        guard let currentDestination = displayedDestination else {
            iconsTuckedForTransition = false
            cancelledGestureIcons = nil
            return
        }
        let currentSpaceID = currentDestination.spaceID
        if let landed = pendingLandedIcons, landed.spaceID == currentSpaceID {
            iconsTuckedForTransition = false
            pendingLandedIcons = nil
            cancelledGestureIcons = nil
            expandAndBloomIcons(landed.icons)
        } else if allowCancelledRestore,
                  !gestureDidSwitchDesktop,
                  let cancelled = cancelledGestureIcons,
                  cancelled.spaceID == currentSpaceID {
            if let liveSpaceID = currentSpaceIDProvider?(currentDestination.displayID),
               liveSpaceID != cancelled.spaceID {
                cancelledGestureIcons = nil
                return
            }
            iconsTuckedForTransition = false
            cancelledGestureIcons = nil
            expandAndBloomIcons(cancelled.icons)
        } else {
            iconsTuckedForTransition = false
            cancelledGestureIcons = nil
        }
    }

    private func expandAndBloomIcons(_ icons: [DesktopChangeAppIcon]) {
        guard !icons.isEmpty else {
            displayedAppIcons = []
            iconFadeAnimation?.invalidate()
            iconFadeAnimation = nil
            iconBloomWorkItem?.cancel()
            iconBloomWorkItem = nil
            appIconStrip?.removeFromSuperview()
            appIconStrip = nil
            setIconRowCount(0)
            syncSettledPanelFrameIfNeeded()
            return
        }
        setAppIcons(icons, crossFade: true, bloomDelay: Self.iconBloomDelay)
    }

    private static func applyIconStripPresentation(
        _ strip: NSStackView,
        alpha: CGFloat,
        scale: CGFloat
    ) {
        strip.alphaValue = alpha
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for view in fadingViews(in: strip) {
            if let button = view as? DesktopChangeAppIconButton {
                button.setFadeScale(scale)
            } else {
                view.wantsLayer = true
                if let layer = view.layer {
                    if abs(scale - 1) < 0.0005 || view.bounds.width <= 0 {
                        layer.transform = CATransform3DIdentity
                    } else {
                        let offsetX = view.bounds.midX - layer.anchorPoint.x * view.bounds.width
                        let offsetY = view.bounds.midY - layer.anchorPoint.y * view.bounds.height
                        layer.transform = CATransform3DConcat(
                            CATransform3DConcat(
                                CATransform3DMakeTranslation(-offsetX, -offsetY, 0),
                                CATransform3DMakeScale(scale, scale, 1)
                            ),
                            CATransform3DMakeTranslation(offsetX, offsetY, 0)
                        )
                    }
                }
            }
        }
        CATransaction.commit()
    }

    private func animateIconStripIn(_ strip: NSStackView, generation swapGen: Int) {
        guard let area = appIconArea else { return }
        area.layoutSubtreeIfNeeded()
        Self.applyIconStripPresentation(strip, alpha: 0, scale: Self.iconHiddenScale)
        currentIconStripAlpha = 0
        currentIconStripScale = Self.iconHiddenScale
        iconFadeAnimation = EasedAnimation(view: area, duration: Self.iconFadeInDuration, curve: easeOutSine) { [weak self, weak strip] progress, finished in
            guard let self, let strip,
                  self.iconSwapGeneration == swapGen,
                  self.appIconStrip === strip else { return }
            let alpha = progress
            let scale = Self.iconHiddenScale + (1 - Self.iconHiddenScale) * progress
            Self.applyIconStripPresentation(strip, alpha: alpha, scale: scale)
            self.currentIconStripAlpha = alpha
            self.currentIconStripScale = scale
            if finished { self.iconFadeAnimation = nil }
        }
    }

    private func setAppIcons(_ icons: [DesktopChangeAppIcon],
                             crossFade: Bool,
                             bloomDelay: TimeInterval = 0) {
        let unchanged = icons.map { ObjectIdentifier($0.image) } == displayedAppIcons.map { ObjectIdentifier($0.image) }
            && icons.map(\.processIdentifier) == displayedAppIcons.map(\.processIdentifier)
            && icons.map(\.isCurrent) == displayedAppIcons.map(\.isCurrent)
        displayedAppIcons = icons
        guard let area = appIconArea else { return }
        if unchanged, appIconStrip != nil { return }

        iconFadeAnimation?.invalidate()
        iconFadeAnimation = nil
        iconBloomWorkItem?.cancel()
        iconBloomWorkItem = nil
        let outgoingAlpha = currentIconStripAlpha
        let outgoingScale = currentIconStripScale

        let (strip, rowCount) = makeAppIconStrip(for: icons)
        area.addSubview(strip)
        // Centered, with the first row right under the text, so it stays put
        // while the pill grows or shrinks for a second row.
        NSLayoutConstraint.activate([
            strip.centerXAnchor.constraint(equalTo: area.centerXAnchor),
            strip.topAnchor.constraint(equalTo: area.topAnchor)
        ])
        iconSwapGeneration &+= 1
        let swapGen = iconSwapGeneration
        let outgoing = appIconStrip
        appIconStrip = strip
        // Drop any column still fading out from an earlier switch.
        area.subviews.filter { $0 !== strip && $0 !== outgoing }.forEach { $0.removeFromSuperview() }
        let oldRowCount = iconRowCount
        let shouldDelayShrink = crossFade && !reducesMotion
            && outgoing != nil && outgoingAlpha > 0.01 && rowCount < oldRowCount
        setIconRowCount(rowCount, delayShrink: shouldDelayShrink)
        area.layoutSubtreeIfNeeded()

        guard crossFade, !reducesMotion else {
            outgoing?.removeFromSuperview()
            iconAreaHeightConstraint?.constant = iconAreaHeight
            Self.applyIconStripPresentation(strip, alpha: 1, scale: 1)
            currentIconStripAlpha = 1
            currentIconStripScale = 1
            return
        }

        guard let outgoing else {
            guard !icons.isEmpty else {
                currentIconStripAlpha = 1
                currentIconStripScale = 1
                return
            }
            if bloomDelay > 0 {
                Self.applyIconStripPresentation(strip, alpha: 0, scale: Self.iconHiddenScale)
                currentIconStripAlpha = 0
                currentIconStripScale = Self.iconHiddenScale
                let item = DispatchWorkItem { [weak self, weak strip] in
                    guard let self, let strip,
                          self.iconSwapGeneration == swapGen,
                          self.appIconStrip === strip else { return }
                    self.iconBloomWorkItem = nil
                    self.animateIconStripIn(strip, generation: swapGen)
                }
                iconBloomWorkItem = item
                DispatchQueue.main.asyncAfter(deadline: .now() + bloomDelay, execute: item)
            } else {
                animateIconStripIn(strip, generation: swapGen)
            }
            return
        }

        // Fade and subtly retract the outgoing row before blooming the incoming
        // row in place (mirroring Mission Control's close button) so icons never
        // overlap or ghost.
        Self.applyIconStripPresentation(strip, alpha: 0, scale: Self.iconHiddenScale)
        guard outgoingAlpha > 0.01 else {
            outgoing.removeFromSuperview()
            iconAreaHeightConstraint?.constant = iconAreaHeight
            if !icons.isEmpty {
                animateIconStripIn(strip, generation: swapGen)
            } else {
                currentIconStripAlpha = 1
                currentIconStripScale = 1
            }
            return
        }

        let duration = max(0.045, Self.iconFadeOutDuration * Double(outgoingAlpha))
        iconFadeAnimation = EasedAnimation(view: area, duration: duration, curve: easeOutSine) { [weak self, weak outgoing, weak strip] progress, finished in
            guard let self, self.iconSwapGeneration == swapGen else { return }
            let alpha = outgoingAlpha * (1 - progress)
            let scale = outgoingScale + (Self.iconHiddenScale - outgoingScale) * progress
            if let outgoing {
                Self.applyIconStripPresentation(outgoing, alpha: alpha, scale: scale)
            }
            self.currentIconStripAlpha = alpha
            self.currentIconStripScale = scale
            if finished {
                outgoing?.removeFromSuperview()
                self.iconFadeAnimation = nil
                self.iconAreaHeightConstraint?.constant = self.iconAreaHeight
                if !icons.isEmpty, let strip, self.appIconStrip === strip {
                    self.animateIconStripIn(strip, generation: swapGen)
                } else {
                    self.currentIconStripAlpha = 1
                    self.currentIconStripScale = 1
                }
            }
        }
    }

    /// The icons and labels in a column, which fade individually.
    // MARK: - Clickable icons

    private var iconButtons: [DesktopChangeAppIconButton] {
        guard let strip = appIconStrip else { return [] }
        return Self.fadingViews(in: strip).compactMap { $0 as? DesktopChangeAppIconButton }
    }

    private var pointerIsOverPill: Bool {
        guard let panel = activePanel, panel.isVisible else { return false }
        return restingPillFrame(in: panel).contains(NSEvent.mouseLocation)
    }

    private func startFollowingPointer() {
        guard pointerMonitors.isEmpty else { return }
        activePanel?.acceptsMouseMovedEvents = true
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.followPointer() }
        }) {
            pointerMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { [weak self] event in
            self?.followPointer()
            return event
        }) {
            pointerMonitors.append(local)
        }
        followPointer()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.frontmostApplicationChanged(app?.processIdentifier) }
        }
    }

    private func stopFollowingPointer() {
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors.removeAll()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        iconButtons.forEach { $0.isHovered = false }
        activePanel?.ignoresMouseEvents = true
    }

    /// With the pointer over the pill, the pill takes its clicks, so what's
    /// beneath can't be clicked through it; only its icons act on them.
    /// Anywhere else, clicks go through as if it weren't there.
    private func followPointer() {
        guard !isDraggingIcon, let panel = activePanel, presentationActive, panel.isVisible else { return }
        let pointer = NSEvent.mouseLocation
        let overPill = pointerIsOverPill
        let hovered = !overPill ? nil : iconButtons.first { button in
            guard let window = button.window, !button.isHiddenOrHasHiddenAncestor else { return false }
            return window.convertToScreen(button.convert(button.bounds, to: nil)).contains(pointer)
        }
        for button in iconButtons { button.isHovered = button === hovered }
        if panel.ignoresMouseEvents == overPill { panel.ignoresMouseEvents = !overPill }
    }

    /// The app in front is usually known before the pill shows, from the
    /// desktop's window order. When another of its apps comes forward while
    /// the pill shows, such as the one macOS picks as you arrive, it moves to
    /// the front of the row.
    private func frontmostApplicationChanged(_ processIdentifier: pid_t?) {
        guard presentationActive, let processIdentifier else { return }
        if iconsTuckedForTransition || gestureOrSwipeActive {
            if let landed = pendingLandedIcons,
               landed.spaceID == displayedDestination?.spaceID,
               landed.icons.contains(where: { $0.processIdentifier == processIdentifier }) {
                pendingLandedIcons = (
                    landed.spaceID,
                    Self.leadingWithCurrentApp(landed.icons, current: processIdentifier)
                )
            }
            return
        }
        guard appIconStrip != nil,
              displayedAppIcons.contains(where: { $0.processIdentifier == processIdentifier }) else { return }
        setAppIcons(Self.leadingWithCurrentApp(displayedAppIcons, current: processIdentifier), crossFade: true)
    }

    @objc private func appIconClicked(_ sender: DesktopChangeAppIconButton) {
        let processIdentifier = sender.processIdentifier
        dismiss(animated: true)
        onAppIconClick?(processIdentifier)
    }

    // MARK: - Dragging an app to quit it

    private var isDraggingIcon = false
    private weak var draggedIconButton: DesktopChangeAppIconButton?
    private var dragImagePanel: DesktopTooltipAnchorPanel?
    private var dragGrabOffset: NSPoint = .zero
    private var closeTargetPanel: DesktopTooltipAnchorPanel?
    private weak var closeTargetView: DesktopChangeCloseTargetView?
    /// The close button is small until an icon is dragged onto it.
    private static let closeTargetDiameter: CGFloat = 24
    private static let closeTargetHighlightedDiameter: CGFloat = 34
    /// Where the close button rests, centered under the pill.
    private var closeTargetCenter: NSPoint = .zero
    /// The close button leans a little toward the dragged icon: this share
    /// of the distance, never more than the maximum.
    private static let closeTargetFollow: CGFloat = 0.015
    private static let closeTargetMaxLean: CGFloat = 3
    /// How quickly it catches up with where it's heading, in seconds: its
    /// position, and its size, which is quicker.
    private static let closeTargetSmoothing: TimeInterval = 0.09
    private static let closeTargetSizeSmoothing: TimeInterval = 0.04
    /// How far up, under the pill, it slides out from and back into.
    private static let closeTargetSlide: CGFloat = 14
    private var closeTargetLink: CADisplayLink?
    private var closeTargetLastTick: CFTimeInterval = 0
    private var closeTargetLean: NSPoint = .zero
    private var closeTargetGoalLean: NSPoint = .zero
    private var closeTargetDiameterNow: CGFloat = 0
    private var closeTargetGoalDiameter: CGFloat = 0
    /// Out or on its way out, as opposed to fading away.
    private var closeTargetShowing = false
    private static let closeTargetGap: CGFloat = 10
    private static let dragImageSize: CGFloat = 28

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    private func makeOverlayPanel(level: NSWindow.Level) -> DesktopTooltipAnchorPanel {
        let panel = DesktopTooltipAnchorPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = level
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        return panel
    }

    private func screenFrame(of view: NSView) -> NSRect? {
        guard let window = view.window, window.isVisible, !view.isHiddenOrHasHiddenAncestor else { return nil }
        return window.convertToScreen(view.convert(view.bounds, to: nil))
    }

    private func dragImageFrame(at point: NSPoint) -> NSRect {
        let size = Self.dragImageSize
        return NSRect(x: point.x - dragGrabOffset.x - size / 2,
                      y: point.y - dragGrabOffset.y - size / 2,
                      width: size, height: size)
    }

    private func iconDragBegan(_ button: DesktopChangeAppIconButton, at start: NSPoint) {
        guard presentationActive, let iconFrame = screenFrame(of: button) else { return }
        isDraggingIcon = true
        iconSnapped = false
        iconSnapBlend = 0
        lastDragPoint = start
        draggedIconButton = button
        iconButtons.forEach { $0.isHovered = false }
        button.alphaValue = 0.3
        // Held at the same spot it was grabbed, scaled to the larger icon.
        let grow = Self.dragImageSize / max(iconFrame.width, 1)
        dragGrabOffset = NSPoint(x: (start.x - iconFrame.midX) * grow, y: (start.y - iconFrame.midY) * grow)

        let panel = dragImagePanel ?? makeOverlayPanel(level: NSWindow.Level(rawValue: Self.overlayWindowLevel.rawValue + 1))
        dragImagePanel = panel
        let imageView = NSImageView(frame: NSRect(x: 0, y: 0, width: Self.dragImageSize, height: Self.dragImageSize))
        imageView.image = button.image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        panel.contentView = imageView
        panel.setFrame(dragImageFrame(at: start), display: true)
        panel.alphaValue = 1
        overlaySpace.attach(windowNumber: panel.windowNumber)
        panel.orderFrontRegardless()
        showCloseTarget()
        BackgroundCursor.allow(true)
        NSCursor.closedHand.set()
    }

    /// Near the close button, the dragged icon snaps onto it, in a quick
    /// ease, and stays until it's pulled a little further away than that.
    private static let closeTargetSnapDistance: CGFloat = 9
    private static let closeTargetUnsnapDistance: CGFloat = 14
    /// How quickly the icon eases onto and off the button, in seconds.
    private static let closeTargetSnapSmoothing: TimeInterval = 0.03
    private var iconSnapped = false
    /// How far the icon is drawn toward the button, from 0 under the pointer
    /// to 1 on it, eased toward whether it's snapped.
    private var iconSnapBlend: CGFloat = 0
    private var lastDragPoint: NSPoint = .zero

    /// Updates whether the dragged icon is snapped to the close button.
    private func updateIconSnap(at point: NSPoint) {
        let frame = dragImageFrame(at: point)
        guard let panel = closeTargetPanel, panel.isVisible, let view = closeTargetView else {
            iconSnapped = false
            return
        }
        let target = panel.convertToScreen(view.frame)
        let distance = hypot(target.midX - frame.midX, target.midY - frame.midY)
        iconSnapped = distance < (iconSnapped ? Self.closeTargetUnsnapDistance : Self.closeTargetSnapDistance)
    }

    /// Draws the dragged icon between the pointer and the close button, by
    /// how far it has eased onto the button.
    private func placeDraggedIcon() {
        guard let dragPanel = dragImagePanel else { return }
        var frame = dragImageFrame(at: lastDragPoint)
        if iconSnapBlend > 0, let panel = closeTargetPanel, panel.isVisible, let view = closeTargetView {
            let target = panel.convertToScreen(view.frame)
            frame.origin.x += (target.midX - frame.midX) * iconSnapBlend
            frame.origin.y += (target.midY - frame.midY) * iconSnapBlend
        }
        if dragPanel.frame != frame { dragPanel.setFrame(frame, display: true) }
    }

    private func iconDragMoved(to point: NSPoint) {
        guard isDraggingIcon, dragImagePanel != nil else { return }
        lastDragPoint = point
        updateIconSnap(at: point)
        if reducesMotion { iconSnapBlend = iconSnapped ? 1 : 0 }
        placeDraggedIcon()
        // Set on every move: whatever the pointer passes over may reset it.
        NSCursor.closedHand.set()
        // On the button exactly when it's snapped to it.
        let over = iconSnapped
        setCloseTargetGoal(pointer: point, highlighted: over)
        if let target = closeTargetView, target.isHighlighted != over {
            target.isHighlighted = over
            if over {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
        }
    }

    private func iconDragEnded(_ button: DesktopChangeAppIconButton, at point: NSPoint) {
        guard isDraggingIcon else {
            // The drag never started, as when the pill was refreshing or
            // going away: put back the arrow and take away the close button
            // the held icon brought out.
            NSCursor.arrow.set()
            BackgroundCursor.allow(false)
            if closeTargetShowing { hideCloseTarget() }
            return
        }
        isDraggingIcon = false
        draggedIconButton = nil
        NSCursor.arrow.set()
        BackgroundCursor.allow(false)
        updateIconSnap(at: point)
        let dropped = iconSnapped
        iconSnapped = false
        iconSnapBlend = 0
        hideCloseTarget()
        dismissalDeadline = ProcessInfo.processInfo.systemUptime + readingDuration
        guard let panel = dragImagePanel else {
            button.alphaValue = 1
            return
        }
        if dropped, quitApp(button.processIdentifier) {
            // Gone from the pill right away; the app may still ask to save.
            NSAnimationContext.runAnimationGroup { context in
                context.duration = reducesMotion ? 0 : 0.15
                panel.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    panel.orderOut(nil)
                    self?.releaseDragPanelsIfIdle()
                }
            }
            return
        }
        // Back into its place in the pill.
        guard let home = screenFrame(of: button), !reducesMotion else {
            panel.orderOut(nil)
            button.alphaValue = 1
            releaseDragPanelsIfIdle()
            followPointer()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(home, display: true)
        } completionHandler: { [weak self, weak button] in
            MainActor.assumeIsolated {
                guard self?.isDraggingIcon != true else { return }
                panel.orderOut(nil)
                button?.alphaValue = 1
                self?.releaseDragPanelsIfIdle()
                self?.followPointer()
            }
        }
    }

    /// Ends a drag at once, as when the pill goes away mid-drag.
    private func cancelIconDrag() {
        guard isDraggingIcon || dragImagePanel != nil || closeTargetPanel != nil else { return }
        if isDraggingIcon {
            NSCursor.arrow.set()
            BackgroundCursor.allow(false)
        }
        isDraggingIcon = false
        draggedIconButton?.alphaValue = 1
        draggedIconButton = nil
        closeTargetShowing = false
        stopCloseTargetLink()
        releaseDragPanelsIfIdle()
    }

    private func showCloseTarget() {
        guard !closeTargetShowing, let pill = activePanel else { return }
        closeTargetShowing = true
        let pillFrame = restingPillFrame(in: pill)
        let diameter = Self.closeTargetDiameter
        // Centered under the pill, with room above it to grow.
        closeTargetCenter = NSPoint(
            x: pillFrame.midX.rounded(),
            y: (pillFrame.minY - Self.closeTargetGap - Self.closeTargetHighlightedDiameter / 2).rounded())
        // It slides down out from under the pill.
        closeTargetLean = reducesMotion ? .zero : NSPoint(x: 0, y: Self.closeTargetSlide)
        closeTargetGoalLean = .zero
        closeTargetDiameterNow = diameter
        closeTargetGoalDiameter = diameter
        // The window stays one size, with room for the button fully grown and
        // leaning. Only the button inside moves and resizes, which is smooth;
        // resizing the window each frame snaps to whole points and stutters.
        let canvas = Self.closeTargetCanvas
        let panelFrame = NSRect(x: closeTargetCenter.x - canvas / 2, y: closeTargetCenter.y - canvas / 2,
                                width: canvas, height: canvas)
        let panel: DesktopTooltipAnchorPanel
        if let existing = closeTargetPanel {
            panel = existing
        } else {
            panel = makeOverlayPanel(level: Self.overlayWindowLevel)
            let container = NSView(frame: NSRect(x: 0, y: 0, width: canvas, height: canvas))
            let view = DesktopChangeCloseTargetView(frame: NSRect(x: 0, y: 0, width: diameter, height: diameter))
            container.addSubview(view)
            panel.contentView = container
            closeTargetView = view
            closeTargetPanel = panel
        }
        closeTargetView?.isHighlighted = false
        panel.setFrame(panelFrame, display: false)
        closeTargetView?.frame = closeTargetFrame(diameter: diameter)
        panel.alphaValue = reducesMotion ? 1 : 0
        overlaySpace.attach(windowNumber: panel.windowNumber)
        // Beneath the pill, so it comes out from behind it.
        panel.order(.below, relativeTo: pill.windowNumber)
        if !panel.isVisible { panel.orderFrontRegardless() }
        startCloseTargetLink()
        guard !reducesMotion else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    /// The close button's window: room for it fully grown, leaning either way.
    private static let closeTargetCanvas: CGFloat = closeTargetHighlightedDiameter + 2 * closeTargetMaxLean + 4

    /// The button's frame inside its window, which is centered on its rest spot.
    private func closeTargetFrame(diameter: CGFloat) -> NSRect {
        let middle = Self.closeTargetCanvas / 2
        return NSRect(x: middle + closeTargetLean.x - diameter / 2,
                      y: middle + closeTargetLean.y - diameter / 2,
                      width: diameter, height: diameter)
    }

    /// Where the close button heads: grown while an icon is over it, and
    /// leaning a little toward the pointer. Without motion, it stays put.
    private func setCloseTargetGoal(pointer: NSPoint, highlighted: Bool) {
        closeTargetGoalDiameter = highlighted ? Self.closeTargetHighlightedDiameter : Self.closeTargetDiameter
        guard !reducesMotion else {
            closeTargetGoalLean = .zero
            return
        }
        let dx = pointer.x - closeTargetCenter.x
        let dy = pointer.y - closeTargetCenter.y
        let distance = hypot(dx, dy)
        let lean = min(distance * Self.closeTargetFollow, Self.closeTargetMaxLean)
        closeTargetGoalLean = distance > 0
            ? NSPoint(x: dx / distance * lean, y: dy / distance * lean)
            : .zero
    }

    private func startCloseTargetLink() {
        guard closeTargetLink == nil, let view = closeTargetView else { return }
        closeTargetLastTick = CACurrentMediaTime()
        let link = view.displayLink(target: self, selector: #selector(closeTargetTick(_:)))
        link.add(to: .main, forMode: .common)
        closeTargetLink = link
    }

    private func stopCloseTargetLink() {
        closeTargetLink?.invalidate()
        closeTargetLink = nil
    }

    /// Eases the close button's size and lean toward their goals, each frame.
    @objc private func closeTargetTick(_ link: CADisplayLink) {
        guard let panel = closeTargetPanel, panel.isVisible else {
            stopCloseTargetLink()
            return
        }
        let now = CACurrentMediaTime()
        let dt = min(max(now - closeTargetLastTick, 1.0 / 240), 1.0 / 20)
        closeTargetLastTick = now
        let step = reducesMotion ? 1 : CGFloat(1 - exp(-dt / Self.closeTargetSmoothing))
        let sizeStep = reducesMotion ? 1 : CGFloat(1 - exp(-dt / Self.closeTargetSizeSmoothing))
        closeTargetDiameterNow += (closeTargetGoalDiameter - closeTargetDiameterNow) * sizeStep
        closeTargetLean.x += (closeTargetGoalLean.x - closeTargetLean.x) * step
        closeTargetLean.y += (closeTargetGoalLean.y - closeTargetLean.y) * step
        let frame = closeTargetFrame(diameter: closeTargetDiameterNow)
        if let view = closeTargetView, view.frame != frame { view.frame = frame }
        if isDraggingIcon {
            let snapStep = reducesMotion ? 1 : CGFloat(1 - exp(-dt / Self.closeTargetSnapSmoothing))
            let goal: CGFloat = iconSnapped ? 1 : 0
            iconSnapBlend += (goal - iconSnapBlend) * snapStep
            if abs(goal - iconSnapBlend) < 0.002 { iconSnapBlend = goal }
            placeDraggedIcon()
        }
    }

    private func hideCloseTarget() {
        closeTargetShowing = false
        guard let panel = closeTargetPanel, panel.isVisible else { return }
        // Back up under the pill as it fades.
        closeTargetGoalLean = NSPoint(x: 0, y: Self.closeTargetSlide)
        closeTargetGoalDiameter = Self.closeTargetDiameter
        guard !reducesMotion else {
            panel.orderOut(nil)
            stopCloseTargetLink()
            releaseDragPanelsIfIdle()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard self?.closeTargetShowing != true else { return }
                panel.orderOut(nil)
                self?.stopCloseTargetLink()
                self?.releaseDragPanelsIfIdle()
            }
        }
    }

    /// Asks the app to quit, as Quit in its menu would, and drops it from
    /// the pill. Never DockAway itself.
    @discardableResult
    private func quitApp(_ processIdentifier: pid_t) -> Bool {
        guard processIdentifier != getpid(),
              let app = NSRunningApplication(processIdentifier: processIdentifier),
              !app.isTerminated,
              app.terminate() else { return false }
        removeAppIcon(processIdentifier)
        return true
    }

    /// Takes a quit app out of the pill. In a single row, its slot closes up
    /// and the icons beside it slide into its place. Otherwise, as when an
    /// icon would move up from a second row or out of the overflow count, the
    /// row is redrawn with a cross-fade.
    private func removeAppIcon(_ processIdentifier: pid_t) {
        let remaining = displayedAppIcons.filter { $0.processIdentifier != processIdentifier }
        guard let strip = appIconStrip,
              strip.arrangedSubviews.count == 1,
              let row = strip.arrangedSubviews.first as? NSStackView,
              !row.arrangedSubviews.contains(where: { $0 is NSTextField }),
              let button = row.arrangedSubviews.first(where: {
                  ($0 as? DesktopChangeAppIconButton)?.processIdentifier == processIdentifier
              }),
              !remaining.isEmpty else {
            setAppIcons(remaining, crossFade: true)
            return
        }
        // The app in front is set apart by a line; it goes too, unless
        // another app follows it in front.
        var collapsing: [NSView] = [button]
        let index = row.arrangedSubviews.firstIndex(of: button)!
        if index + 1 < row.arrangedSubviews.count,
           row.arrangedSubviews[index + 1] is DesktopChangeAppIconSeparator {
            collapsing.append(row.arrangedSubviews[index + 1])
        }
        if remaining.count == 1, let separator = row.arrangedSubviews.first(where: { $0 is DesktopChangeAppIconSeparator }) {
            collapsing.append(separator)
        }
        // The pill already shows the rest, so a refresh with the same apps
        // leaves this row alone.
        displayedAppIcons = remaining
        let finish = {
            for view in collapsing {
                row.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
        }
        guard !reducesMotion else {
            finish()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            context.allowsImplicitAnimation = true
            for view in collapsing {
                view.animator().alphaValue = 0
                view.isHidden = true
            }
            row.layoutSubtreeIfNeeded()
        } completionHandler: {
            MainActor.assumeIsolated { finish() }
        }
    }

    private static func fadingViews(in strip: NSStackView) -> [NSView] {
        strip.arrangedSubviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [$0] }
    }

    /// A column of icon rows for the given apps, empty when there are none.
    private func makeAppIconStrip(for icons: [DesktopChangeAppIcon]) -> (strip: NSStackView, rowCount: Int) {
        let strip = NSStackView()
        strip.orientation = .vertical
        strip.alignment = .centerX
        strip.spacing = Self.appIconSpacing
        strip.translatesAutoresizingMaskIntoConstraints = false
        guard !icons.isEmpty else { return (strip, 0) }
        let size = appIconSize
        let overflowWidth = ceil(("+\(icons.count)" as NSString).size(withAttributes: [.font: Self.overflowFont]).width)
        // The app in front leads, set apart from the rest by a thin line.
        let leadsWithCurrent = icons.count > 1 && icons[0].isCurrent
        let rowCounts = Self.appIconRowCounts(
            total: icons.count,
            rowWidth: contentWidth - Self.pillLeadingPadding - Self.pillTrailingPadding,
            iconSize: size,
            overflowLabelWidth: overflowWidth,
            firstRowExtraWidth: leadsWithCurrent ? Self.currentAppSeparatorRowCost : 0
        )
        let shown = rowCounts.reduce(0, +)
        var remaining = icons.prefix(shown)[...]
        for (index, count) in rowCounts.enumerated() {
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = Self.appIconSpacing
            // Hug the icons, so a shorter row is centered instead of stretched
            // to the column's width with its icons pushed to the left.
            row.setHuggingPriority(.required, for: .horizontal)
            for icon in remaining.prefix(count) {
                let view = DesktopChangeAppIconButton(icon: icon)
                view.target = self
                view.action = #selector(appIconClicked(_:))
                view.onDragBegan = { [weak self, weak view] start in
                    guard let self, let view else { return }
                    self.iconDragBegan(view, at: start)
                }
                view.onDragMoved = { [weak self] point in self?.iconDragMoved(to: point) }
                // The close button comes out as soon as the hand closes.
                view.onGrabChanged = { [weak self] grabbing in
                    if grabbing {
                        // AppKit skips setting a cursor it thinks is already
                        // showing, so the arrow first makes it a real change.
                        NSCursor.arrow.set()
                        NSCursor.closedHand.set()
                    } else {
                        NSCursor.arrow.set()
                    }
                    if grabbing {
                        self?.showCloseTarget()
                    } else {
                        self?.hideCloseTarget()
                    }
                }
                view.onDragEnded = { [weak self, weak view] point in
                    guard let self, let view else { return }
                    self.iconDragEnded(view, at: point)
                }
                let processIdentifier = icon.processIdentifier
                view.setAccessibilityCustomActions([
                    NSAccessibilityCustomAction(name: "Quit \(icon.name)") { [weak self] in
                        self?.quitApp(processIdentifier) ?? false
                    }
                ])
                view.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    view.widthAnchor.constraint(equalToConstant: size),
                    view.heightAnchor.constraint(equalToConstant: size)
                ])
                row.addArrangedSubview(view)
                if leadsWithCurrent, icon.isCurrent {
                    let separator = DesktopChangeAppIconSeparator()
                    separator.setAccessibilityElement(false)
                    row.addArrangedSubview(separator)
                    row.setCustomSpacing(Self.currentAppSeparatorGap, after: view)
                    row.setCustomSpacing(Self.currentAppSeparatorGap, after: separator)
                }
            }
            remaining = remaining.dropFirst(count)
            if index == rowCounts.count - 1, shown < icons.count {
                let more = NSTextField(labelWithString: "+\(icons.count - shown)")
                more.font = Self.overflowFont
                more.textColor = .secondaryLabelColor
                more.setContentCompressionResistancePriority(.required, for: .horizontal)
                row.addArrangedSubview(more)
            }
            strip.addArrangedSubview(row)
        }
        return (strip, rowCounts.count)
    }

    private func setIconRowCount(_ count: Int, delayShrink: Bool = false) {
        guard showsIconRow, count != iconRowCount else { return }
        iconRowCount = count
        if !delayShrink {
            iconAreaHeightConstraint?.constant = iconAreaHeight
        }
        if let displayedDestination {
            resizePanel(toContentWidth: contentWidth, destination: displayedDestination, delayHeight: delayShrink)
        }
    }

    private func syncSettledPanelFrameIfNeeded() {
        guard presentationActive, !iconsTuckedForTransition, motionDriver == nil,
              let panel = activePanel, let destination = displayedDestination else { return }
        let expected = panelFrame(for: contentWidth, destination: destination)
        if panel.frame != expected {
            panel.setFrame(expected, display: true)
            applyMotionLayout()
        }
    }

    private func resizePanel(toContentWidth newWidth: CGFloat,
                             destination: DesktopChangeDestination,
                             delayHeight: Bool = false) {
        contentWidth = newWidth
        contentContainerWidthConstraint?.constant = newWidth - Self.pillLeadingPadding - Self.pillTrailingPadding
        guard let panel = activePanel else { return }
        let targetHeight = currentPillHeight
        let targetFrame = panelFrame(for: newWidth, destination: destination)
        let shouldAnimate = presentationActive && panel.isVisible
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            sizeDelayRemaining = 0
            pillWidthSpring = SpringScalar(
                value: newWidth,
                stiffness: Self.sizeSpringStiffness,
                damping: Self.sizeSpringDamping
            )
            pillHeightSpring = SpringScalar(
                value: targetHeight,
                stiffness: Self.sizeSpringStiffness,
                damping: Self.sizeSpringDamping
            )
            iconAreaHeightConstraint?.constant = iconAreaHeight
            if #available(macOS 26.0, *), let glass = pillSurface as? DesktopPillGlassSurfaceView {
                glass.cornerRadius = Self.cornerRadius(forHeight: targetHeight)
            }
            if panel.frame != targetFrame {
                panel.setFrame(targetFrame, display: true)
            }
            applyMotionLayout()
            return
        }
        if abs(glideScale.value - 1) > 0.0005 {
            glideScale.snapToTarget()
        }
        // Expand the transparent canvas at most once before animating so the
        // visible pill never resizes its NSWindow frame per tick.
        let enclosingWidth = max(pillWidthSpring.value, newWidth)
        let enclosingHeight = max(pillHeightSpring.value, targetHeight)
        let enclosingFrame = panelFrame(
            forPillWidth: enclosingWidth,
            pillHeight: enclosingHeight,
            destination: destination
        )
        if enclosingFrame.width > panel.frame.width
            || enclosingFrame.height > panel.frame.height
            || enclosingFrame.maxY != panel.frame.maxY {
            panel.setFrame(enclosingFrame, display: false)
            applyMotionLayout()
        }

        let heightTargetChanged = abs(pillHeightSpring.target - targetHeight) > 0.5
        pillWidthSpring.stiffness = Self.sizeSpringStiffness
        pillWidthSpring.damping = Self.sizeSpringDamping
        pillWidthSpring.target = newWidth
        pillHeightSpring.stiffness = Self.sizeSpringStiffness
        pillHeightSpring.damping = Self.sizeSpringDamping
        pillHeightSpring.target = targetHeight
        if delayHeight && targetHeight < pillHeightSpring.value {
            sizeDelayRemaining = Self.shrinkHeightDelay
        } else if heightTargetChanged && targetHeight > pillHeightSpring.value {
            sizeDelayRemaining = 0
        }

        if !pillWidthSpring.isSettled || !pillHeightSpring.isSettled || sizeDelayRemaining > 0 {
            startMotionDriverIfNeeded()
        } else if !iconsTuckedForTransition && panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
            applyMotionLayout()
        }
    }

    private func applyBoundaryBounceImpulse(direction: DesktopChangeDirection) {
        guard direction != .none else { return }
        glideX.stiffness = 185
        glideX.damping = 14
        glideX.target = 0
        glideX.velocity = min(max(glideX.velocity + direction.sign * Self.boundaryReboundVelocity, -540), 540)
        carouselTitleView?.applyBoundaryBump(direction: direction)
        startMotionDriverIfNeeded()
    }

    private func stopMotionDriver(snapToRest: Bool) {
        motionDriver?.invalidate()
        motionDriver = nil
        exitLiftDelayRemaining = 0
        sizeDelayRemaining = 0
        if snapToRest {
            morphProgress = SpringScalar(value: 1, stiffness: Self.morphStiffness, damping: Self.morphDamping)
            pillWidthSpring = SpringScalar(
                value: contentWidth,
                stiffness: Self.sizeSpringStiffness,
                damping: Self.sizeSpringDamping
            )
            pillHeightSpring = SpringScalar(
                value: currentPillHeight,
                stiffness: Self.sizeSpringStiffness,
                damping: Self.sizeSpringDamping
            )
            iconAreaHeightConstraint?.constant = iconAreaHeight
            if let panel = activePanel, let destination = displayedDestination {
                let expected = panelFrame(for: contentWidth, destination: destination)
                if panel.frame != expected {
                    panel.setFrame(expected, display: true)
                }
            }
            glideX = SpringScalar(value: 0, stiffness: 150, damping: 21)
            glideY = SpringScalar(value: 0, stiffness: Self.retractLiftStiffness, damping: Self.retractLiftDamping)
            glideScale = SpringScalar(value: 1, stiffness: 150, damping: 21)
            contentContainerView?.alphaValue = 1
            carouselTitleView?.snapToRest()
            applyMotionLayout()
        }
    }

    private func applyMotionLayout() {
        guard let panel = activePanel, let container = panel.contentView, let surface = pillSurface else { return }
        let baseRect = Self.pillRect(inPanelBounds: container.bounds)
        let baseWidth = pillWidthSpring.value > 0 ? pillWidthSpring.value : baseRect.width
        let baseHeight = pillHeightSpring.value > 0 ? pillHeightSpring.value : baseRect.height
        guard baseWidth > 0, baseHeight > 0 else { return }
        let scale = max(panel.backingScaleFactor, 1)
        func pixel(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
        let clampedX = min(max(glideX.value, -Self.maxHorizontalExcursion), Self.maxHorizontalExcursion)
        let clampedY = min(max(glideY.value, -8), Self.topCanvasInset - 2)
        let progress = max(0, morphProgress.value)
        let w = pixel(max(Self.orbSize, min(container.bounds.width - 16,
                                            Self.orbSize + (baseWidth - Self.orbSize) * progress)))
        let h = pixel(max(Self.orbSize, min(container.bounds.height - 12,
                                            Self.orbSize + (baseHeight - Self.orbSize) * progress)))
        let anchorTopY = container.bounds.maxY - Self.topCanvasInset
        let targetFrame = NSRect(
            x: pixel(container.bounds.midX - w / 2 + clampedX),
            y: pixel(anchorTopY - h + clampedY),
            width: w,
            height: h
        )

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let currentScale = glideScale.value
        let needsScale = abs(currentScale - 1) > 0.0005
        if surface.frame != targetFrame {
            if let layer = surface.layer, !CATransform3DIsIdentity(layer.transform) {
                layer.transform = CATransform3DIdentity
            }
            surface.frame = targetFrame
        }
        if #available(macOS 26.0, *), let glass = surface as? DesktopPillGlassSurfaceView {
            let radius = Self.cornerRadius(forHeight: h)
            if abs(glass.cornerRadius - radius) > 0.05 {
                glass.cornerRadius = radius
            }
        }
        if let layer = surface.layer {
            if needsScale {
                let offsetX = surface.bounds.midX - layer.anchorPoint.x * surface.bounds.width
                let offsetY = surface.bounds.midY - layer.anchorPoint.y * surface.bounds.height
                layer.transform = CATransform3DConcat(
                    CATransform3DConcat(
                        CATransform3DMakeTranslation(-offsetX, -offsetY, 0),
                        CATransform3DMakeScale(currentScale, currentScale, 1)
                    ),
                    CATransform3DMakeTranslation(offsetX, offsetY, 0)
                )
            } else if !CATransform3DIsIdentity(layer.transform) {
                layer.transform = CATransform3DIdentity
            }
        }
        CATransaction.commit()
    }

    private func startMotionDriverIfNeeded() {
        guard let container = activePanel?.contentView else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopMotionDriver(snapToRest: true)
            return
        }
        guard motionDriver == nil else { return }
        motionDriver = DisplayLinkDriver(view: container) { [weak self] dt in
            guard let self else { return false }
            self.morphProgress.step(dt: dt)
            self.pillWidthSpring.step(dt: dt)
            if self.sizeDelayRemaining > 0 {
                self.sizeDelayRemaining = max(0, self.sizeDelayRemaining - dt)
            } else {
                self.pillHeightSpring.step(dt: dt)
            }
            self.glideX.step(dt: dt)
            if self.exitLiftDelayRemaining > 0 {
                self.exitLiftDelayRemaining = max(0, self.exitLiftDelayRemaining - dt)
            } else {
                self.glideY.step(dt: dt)
            }
            self.glideScale.step(dt: dt)
            self.carouselTitleView?.stepAnimation(dt: dt)
            self.glideX.value = min(max(self.glideX.value, -Self.maxHorizontalExcursion), Self.maxHorizontalExcursion)
            let settled = self.morphProgress.isScaleSettled
                && self.sizeDelayRemaining <= 0
                && self.pillWidthSpring.isSettled
                && self.pillHeightSpring.isSettled
                && self.glideX.isSettled
                && self.exitLiftDelayRemaining <= 0
                && self.glideY.isSettled
                && self.glideScale.isScaleSettled
                && (self.carouselTitleView?.isSettled ?? true)
            if settled {
                self.morphProgress.snapToTarget()
                self.pillWidthSpring.snapToTarget()
                self.pillHeightSpring.snapToTarget()
                self.iconAreaHeightConstraint?.constant = self.iconAreaHeight
                self.glideX.snapToTarget()
                self.glideY.snapToTarget()
                self.glideScale.snapToTarget()
                self.carouselTitleView?.snapToRest()
                self.motionDriver = nil
                if self.presentationActive && !self.iconsTuckedForTransition {
                    self.syncSettledPanelFrameIfNeeded()
                }
                self.applyMotionLayout()
                return false
            }
            self.applyMotionLayout()
            return true
        }
    }

    /// Glides the pill in along the swipe direction using spring physics, or
    /// re-expands smoothly when caught mid-collapse.
    private func reveal(_ panel: NSPanel,
                        direction: DesktopChangeDirection,
                        isBoundaryBounce: Bool) {
        exitFadeWorkItem?.cancel()
        exitFadeWorkItem = nil
        exitLiftDelayRemaining = 0
        let enterPreviousNumber = pendingEnterPreviousNumber
        pendingEnterPreviousNumber = nil
        restoreToEveryDesktop(panel)
        overlaySpace.attach(windowNumber: panel.windowNumber)
        // Leaving full screen can still take it off the other desktops just
        // after it shows, so look once more as it settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak panel] in
            guard let self, let panel, self.presentationActive, panel === self.activePanel else { return }
            self.restoreToEveryDesktop(panel)
            self.overlaySpace.attach(windowNumber: panel.windowNumber)
        }
        startFollowingPointer()
        let fadingOut = panel.isVisible && panel.alphaValue > 0
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stopMotionDriver(snapToRest: true)
            carouselTitleView?.snapToRest()
            contentContainerView?.alphaValue = 1
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            return
        }
        if !fadingOut {
            panel.alphaValue = 0
            contentContainerView?.alphaValue = 1
            morphProgress = SpringScalar(
                value: 1,
                target: 1,
                stiffness: Self.morphStiffness,
                damping: Self.morphDamping
            )
            if isBoundaryBounce && direction != .none {
                glideX = SpringScalar(
                    value: 0,
                    target: 0,
                    velocity: direction.sign * Self.boundaryReboundVelocity,
                    stiffness: 185,
                    damping: 14
                )
                carouselTitleView?.applyBoundaryBump(direction: direction)
            } else {
                glideX = SpringScalar(
                    value: direction == .none ? 0 : direction.sign * Self.enterHorizontalOffset,
                    target: 0,
                    stiffness: 150,
                    damping: 21
                )
                if direction != .none,
                   let fromNumber = enterPreviousNumber,
                   let carousel = carouselTitleView,
                   !carousel.isHidden,
                   let parts = displayedDestination.flatMap({ DesktopTitleParts.parse(formatLabels(for: $0).title) }),
                   fromNumber != parts.number {
                    carousel.animateTransition(
                        from: fromNumber,
                        to: parts,
                        direction: direction,
                        animateSuffixChange: false,
                        delay: Self.enterDigitSlideDelay
                    )
                }
            }
            glideY = SpringScalar(
                value: direction == .none ? Self.expandLiftOffset : Self.enterVerticalOffset,
                target: 0,
                stiffness: 150,
                damping: 21
            )
            glideScale = SpringScalar(
                value: Self.enterInitialScale,
                target: 1,
                stiffness: 150,
                damping: 21
            )
            applyMotionLayout()
            panel.orderFrontRegardless()
            startMotionDriverIfNeeded()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = isBoundaryBounce ? Self.boundaryEnterFadeDuration : Self.enterFadeDuration
                context.timingFunction = easeOutCubicTiming
                panel.animator().alphaValue = 1
            }
        } else {
            morphProgress.stiffness = Self.morphStiffness
            morphProgress.damping = Self.morphDamping
            morphProgress.target = 1
            glideY.stiffness = Self.morphStiffness
            glideY.damping = Self.morphDamping
            glideY.target = 0
            glideScale.target = 1
            if isBoundaryBounce && direction != .none {
                applyBoundaryBounceImpulse(direction: direction)
            }
            panel.orderFrontRegardless()
            startMotionDriverIfNeeded()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = easeOutCubicTiming
                panel.animator().alphaValue = 1
            }
            if let contentContainerView {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = easeOutCubicTiming
                    contentContainerView.animator().alphaValue = 1
                }
            }
        }
    }
}
