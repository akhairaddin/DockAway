import AppKit

/// A native AppKit switch wrapper matching the menu and onboarding layout API
/// without creating SwiftUI `NSHostingView` or `AttributeGraph` instances.
final class DockMenuSwitch: NSControl {
    private let nativeSwitch = FirstMouseSwitch()
    private let rootStack = NSStackView()
    private let labelStack = NSStackView()
    private let titleTextField = NSTextField(labelWithString: "")
    private let detailTextField = NSTextField(labelWithString: "")
    private var labelText = ""

    var state: NSControl.StateValue {
        get { nativeSwitch.state }
        set {
            nativeSwitch.state = newValue
            setAccessibilityValue(newValue == .on ? 1 : 0)
        }
    }

    override var controlSize: NSControl.ControlSize {
        get { nativeSwitch.controlSize }
        set {
            nativeSwitch.controlSize = newValue
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    var detailLabel: String = "" {
        didSet {
            updateLabelAppearance()
        }
    }

    var showsLabel: Bool = false {
        didSet {
            guard showsLabel != oldValue else { return }
            updateLabelVisibility()
        }
    }

    override var isEnabled: Bool {
        didSet {
            nativeSwitch.isEnabled = isEnabled
            labelStack.alphaValue = isEnabled ? 1.0 : 0.45
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        nativeSwitch.controlSize = .small
        nativeSwitch.state = .off
        nativeSwitch.target = self
        nativeSwitch.action = #selector(nativeSwitchChanged(_:))
        nativeSwitch.setAccessibilityElement(false)
        nativeSwitch.setContentHuggingPriority(.required, for: .horizontal)
        nativeSwitch.setContentCompressionResistancePriority(.required, for: .horizontal)
        nativeSwitch.translatesAutoresizingMaskIntoConstraints = false

        titleTextField.lineBreakMode = .byTruncatingTail
        titleTextField.maximumNumberOfLines = 1
        titleTextField.textColor = .labelColor
        titleTextField.setAccessibilityElement(false)
        titleTextField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        detailTextField.font = .systemFont(ofSize: 11)
        detailTextField.textColor = .secondaryLabelColor
        detailTextField.lineBreakMode = .byTruncatingTail
        detailTextField.maximumNumberOfLines = 1
        detailTextField.setAccessibilityElement(false)
        detailTextField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailTextField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        labelStack.orientation = .vertical
        labelStack.alignment = .leading
        labelStack.spacing = 2
        labelStack.addArrangedSubview(titleTextField)
        labelStack.addArrangedSubview(detailTextField)
        labelStack.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labelStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labelStack.translatesAutoresizingMaskIntoConstraints = false

        rootStack.orientation = .horizontal
        rootStack.alignment = .centerY
        rootStack.distribution = .fill
        rootStack.spacing = 10
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        rootStack.addArrangedSubview(nativeSwitch)
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor),
            rootStack.topAnchor.constraint(equalTo: topAnchor),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        updateLabelAppearance()
        // Expose the AppKit wrapper so NSMenu includes the control in its AX tree.
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityValue(0)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        showsLabel ? rootStack.fittingSize : nativeSwitch.intrinsicContentSize
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = superview != nil ? convert(point, from: superview) : point
        guard bounds.contains(localPoint) else { return nil }
        let pointInRoot = rootStack.convert(localPoint, from: self)
        if nativeSwitch.frame.contains(pointInRoot) {
            return nativeSwitch.hitTest(pointInRoot) ?? nativeSwitch
        }
        return showsLabel ? self : nativeSwitch
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, showsLabel else { return }
        performClick(nil)
    }

    override func setAccessibilityLabel(_ accessibilityLabel: String?) {
        super.setAccessibilityLabel(accessibilityLabel)
        labelText = accessibilityLabel ?? ""
        titleTextField.stringValue = labelText
        updateLabelAppearance()
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }

    override func performClick(_ sender: Any?) {
        guard isEnabled else { return }
        state = nativeSwitch.state == .on ? .off : .on
        sendAction(action, to: target)
    }

    @objc private func nativeSwitchChanged(_ sender: NSSwitch) {
        guard isEnabled else {
            sender.state = sender.state == .on ? .off : .on
            return
        }
        setAccessibilityValue(sender.state == .on ? 1 : 0)
        sendAction(action, to: target)
    }

    private func updateLabelVisibility() {
        if showsLabel {
            if !rootStack.arrangedSubviews.contains(labelStack) {
                rootStack.insertArrangedSubview(labelStack, at: 0)
            }
        } else if rootStack.arrangedSubviews.contains(labelStack) {
            rootStack.removeArrangedSubview(labelStack)
            labelStack.removeFromSuperview()
        }
        updateLabelAppearance()
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func updateLabelAppearance() {
        titleTextField.stringValue = labelText
        if detailLabel.isEmpty {
            titleTextField.font = .systemFont(ofSize: 12.5, weight: .medium)
            detailTextField.stringValue = ""
            detailTextField.isHidden = true
        } else {
            titleTextField.font = .systemFont(ofSize: 13, weight: .semibold)
            detailTextField.stringValue = detailLabel
            detailTextField.isHidden = false
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }
}

/// Keeps a click on the switch from being consumed by an inactive window's
/// initial activation click while preserving native drag and click tracking.
private final class FirstMouseSwitch: NSSwitch {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
