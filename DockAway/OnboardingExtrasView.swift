import AppKit
import QuartzCore

/// One Extras setting as onboarding shows it. The actions are the same ones
/// the Extras menu uses.
struct OnboardingExtrasOption {
    struct DisclosureNote {
        let heading: String
        let message: String
        var symbolName: String = "info.circle.fill"
    }

    enum Control {
        case toggle(isOn: () -> Bool, setOn: (Bool) -> Void)
        case choice(choices: [(value: Double, title: String)], current: () -> Double?, select: (Double) -> Void)
    }

    let title: String
    let detail: String
    /// Shown beneath the previous option with the down-and-right arrow.
    var isNested = false
    var isEnabled: () -> Bool = { true }
    let control: Control
    /// Plays a preview, such as a sound, shown as a play button by the switch.
    var preview: (() -> Void)?
    /// Tinted callout that slides out beneath the row while the toggle is on.
    var enabledNote: DisclosureNote? = nil
}

/// The Extras card on onboarding's keyboard page.
final class OnboardingExtrasView: NSView {
    private struct Row {
        let option: OnboardingExtrasOption
        let toggle: DockMenuSwitch?
        let popUp: NSPopUpButton?
        let labels: NSView?
        var callout: OnboardingExtrasCalloutContainer?
    }

    private var rows: [Row] = []
    private var separators: [NSView] = []
    private let stack = NSStackView()
    private let compact: Bool

    init(options: [OnboardingExtrasOption], compact: Bool = false) {
        self.compact = compact
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])

        for (index, option) in options.enumerated() {
            if index > 0, !option.isNested {
                addFullWidth(makeSeparator())
            }
            addFullWidth(makeRow(for: option))
            if let note = option.enabledNote, !rows.isEmpty {
                let callout = OnboardingExtrasCalloutContainer(note: note, compact: compact)
                addFullWidth(callout)
                rows[rows.count - 1].callout = callout
            }
        }
        updateColors()
        refresh(animated: false)
    }

    required init?(coder: NSCoder) { nil }

    /// Re-reads every setting, including changes made from the Extras menu.
    func refresh() {
        refresh(animated: window?.isVisible == true)
    }

    private func refresh(animated: Bool, revealingCalloutFor toggledToggle: DockMenuSwitch? = nil) {
        for row in rows {
            let enabled = row.option.isEnabled()
            switch row.option.control {
            case .toggle(let isOn, _):
                let on = isOn()
                row.toggle?.state = on ? .on : .off
                row.toggle?.isEnabled = enabled
                if let callout = row.callout {
                    let shouldExpand = on && enabled
                    let wasExpanded = callout.isExpanded
                    callout.setExpanded(shouldExpand, animated: animated)
                    if shouldExpand, !wasExpanded, row.toggle === toggledToggle {
                        revealCallout(callout)
                    }
                }
            case .choice(let choices, let current, _):
                let index = current().flatMap { value in choices.firstIndex { $0.value == value } }
                row.popUp?.selectItem(at: index ?? -1)
                row.popUp?.isEnabled = enabled
            }
            row.labels?.alphaValue = enabled ? 1 : 0.45
        }
    }

    private func revealCallout(_ callout: OnboardingExtrasCalloutContainer) {
        let targetHeight = callout.measuredExpandedHeight()
        DispatchQueue.main.async { [weak self, weak callout] in
            guard let self, let callout, callout.isExpanded else { return }
            self.enclosingScrollView?.documentView?.layoutSubtreeIfNeeded()
            var rect = callout.bounds
            rect.size.height = max(rect.height, targetHeight)
            callout.scrollToVisible(rect.insetBy(dx: 0, dy: -6))
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        // Matches the keyboard page's cards. The lines take the text color,
        // so they show in Light Mode as well as Dark.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.10).cgColor
            layer?.backgroundColor = NSColor.controlBackgroundColor.withAlphaComponent(0.38).cgColor
            separators.forEach { $0.layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor }
        }
    }

    private func addFullWidth(_ view: NSView) {
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func makeSeparator() -> NSView {
        let separator = NSView()
        separator.wantsLayer = true
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.heightAnchor.constraint(equalToConstant: 1).isActive = true
        separators.append(separator)
        return separator
    }

    private func makeRow(for option: OnboardingExtrasOption) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let verticalInset: CGFloat = compact ? 5 : 7
        var leadingAnchor = container.leadingAnchor
        var leadingInset: CGFloat = 0

        if option.isNested {
            let arrow = NSImageView()
            arrow.image = NSImage(systemSymbolName: "arrow.turn.down.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            arrow.contentTintColor = .secondaryLabelColor
            arrow.translatesAutoresizingMaskIntoConstraints = false
            arrow.setAccessibilityElement(false)
            container.addSubview(arrow)
            NSLayoutConstraint.activate([
                arrow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 4),
                arrow.centerYAnchor.constraint(equalTo: container.centerYAnchor, constant: 2),
                arrow.widthAnchor.constraint(equalToConstant: 18),
                arrow.heightAnchor.constraint(equalToConstant: 18)
            ])
            leadingAnchor = arrow.trailingAnchor
            leadingInset = 8
        }

        switch option.control {
        case .toggle where option.preview != nil:
            let labels = makeLabels(for: option)
            let toggle = DockMenuSwitch()
            toggle.translatesAutoresizingMaskIntoConstraints = false
            toggle.controlSize = .regular
            toggle.setAccessibilityLabel(option.title)
            toggle.target = self
            toggle.action = #selector(toggleChanged(_:))
            container.addSubview(labels)
            container.addSubview(toggle)
            NSLayoutConstraint.activate([
                labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
                labels.topAnchor.constraint(equalTo: container.topAnchor, constant: verticalInset),
                labels.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -verticalInset),
                labels.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
                toggle.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                toggle.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            rows.append(Row(option: option, toggle: toggle, popUp: nil, labels: labels))

        case .toggle:
            let toggle = DockMenuSwitch()
            toggle.translatesAutoresizingMaskIntoConstraints = false
            toggle.controlSize = .regular
            toggle.showsLabel = true
            toggle.detailLabel = option.detail
            toggle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            toggle.setAccessibilityLabel(option.title)
            toggle.target = self
            toggle.action = #selector(toggleChanged(_:))
            container.addSubview(toggle)
            NSLayoutConstraint.activate([
                toggle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
                toggle.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                toggle.topAnchor.constraint(equalTo: container.topAnchor, constant: verticalInset),
                toggle.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -verticalInset)
            ])
            rows.append(Row(option: option, toggle: toggle, popUp: nil, labels: nil))

        case .choice(let choices, _, _):
            let labels = makeLabels(for: option)
            let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
            popUp.addItems(withTitles: choices.map(\.title))
            popUp.controlSize = .regular
            popUp.translatesAutoresizingMaskIntoConstraints = false
            popUp.setAccessibilityLabel(option.title)
            popUp.target = self
            popUp.action = #selector(choiceChanged(_:))
            popUp.setContentCompressionResistancePriority(.required, for: .horizontal)
            popUp.setContentHuggingPriority(.required, for: .horizontal)

            container.addSubview(labels)
            container.addSubview(popUp)
            NSLayoutConstraint.activate([
                labels.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
                labels.topAnchor.constraint(equalTo: container.topAnchor, constant: verticalInset),
                labels.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -verticalInset),
                labels.trailingAnchor.constraint(lessThanOrEqualTo: popUp.leadingAnchor, constant: -10),
                popUp.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                popUp.centerYAnchor.constraint(equalTo: container.centerYAnchor)
            ])
            rows.append(Row(option: option, toggle: nil, popUp: popUp, labels: labels))
        }
        return container
    }

    /// A native AppKit title and description matching `DockMenuSwitch`'s
    /// typography and spacing, without SwiftUI hosting overhead.
    private func makeLabels(for option: OnboardingExtrasOption) -> NSView {
        let labels = OnboardingOptionLabelView(
            title: option.title,
            detail: option.detail,
            play: option.preview
        )
        labels.translatesAutoresizingMaskIntoConstraints = false
        // Truncate rather than widen the onboarding window.
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return labels
    }

    @objc private func toggleChanged(_ sender: DockMenuSwitch) {
        guard let row = rows.first(where: { $0.toggle === sender }),
              case .toggle(_, let setOn) = row.option.control else { return }
        setOn(sender.state == .on)
        refresh(animated: true, revealingCalloutFor: sender)
    }

    @objc private func choiceChanged(_ sender: NSPopUpButton) {
        guard let row = rows.first(where: { $0.popUp === sender }),
              case .choice(let choices, _, let select) = row.option.control,
              choices.indices.contains(sender.indexOfSelectedItem) else { return }
        select(choices[sender.indexOfSelectedItem].value)
        refresh()
    }
}

private final class OnboardingOptionLabelView: NSStackView {
    private let playHandler: (() -> Void)?

    init(title: String, detail: String, play: (() -> Void)?) {
        self.playHandler = play
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 2

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        titleRow.addArrangedSubview(titleLabel)

        if play != nil {
            let button = FirstMouseActionButton()
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            button.imagePosition = .imageOnly
            let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            button.image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: "Play \(title)")?
                .withSymbolConfiguration(config)
            button.contentTintColor = .secondaryLabelColor
            button.setAccessibilityLabel("Play \(title)")
            button.target = self
            button.action = #selector(playClicked)
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            titleRow.addArrangedSubview(button)
        }

        let detailLabel = NSTextField(labelWithString: detail)
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)

        addArrangedSubview(titleRow)
        addArrangedSubview(detailLabel)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func playClicked() {
        playHandler?()
    }
}

/// Lets the play button respond to the first click, like DockMenuSwitch.
private final class FirstMouseActionButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Clipping disclosure container holding a tinted callout card beneath an
/// onboarding Extras toggle. Animates its height cleanly without squishing text.
final class OnboardingExtrasCalloutContainer: NSView {
    private let box = NSView()
    private let iconView = NSImageView()
    private let textField: NSTextField
    private let bottomBreathingSpace: CGFloat
    private var heightConstraint: NSLayoutConstraint!
    private var animationGeneration: UInt = 0
    private var isAnimating = false

    private(set) var isExpanded = false
    var displayText: String { textField.stringValue }
    var currentHeightConstant: CGFloat { heightConstraint.constant }

    init(note: OnboardingExtrasOption.DisclosureNote, compact: Bool) {
        bottomBreathingSpace = compact ? 6 : 8

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        let attributed = NSMutableAttributedString()
        attributed.append(NSAttributedString(string: note.heading + " ", attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph
        ]))
        attributed.append(NSAttributedString(string: note.message, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ]))
        textField = NSTextField(labelWithAttributedString: attributed)
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        identifier = NSUserInterfaceItemIdentifier("onboardingExtrasCallout")

        box.translatesAutoresizingMaskIntoConstraints = false
        box.wantsLayer = true
        box.layer?.cornerRadius = 8
        box.layer?.cornerCurve = .continuous
        box.layer?.borderWidth = 0.5
        box.isHidden = true

        iconView.translatesAutoresizingMaskIntoConstraints = false
        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
        iconView.image = NSImage(systemSymbolName: note.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symbolConfig)
        iconView.contentTintColor = .systemBlue
        iconView.setAccessibilityElement(false)

        textField.translatesAutoresizingMaskIntoConstraints = false
        textField.isSelectable = false
        textField.isEditable = false
        textField.isBezeled = false
        textField.drawsBackground = false
        textField.lineBreakMode = .byWordWrapping
        textField.maximumNumberOfLines = 0
        textField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        box.addSubview(iconView)
        box.addSubview(textField)
        addSubview(box)

        heightConstraint = heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            heightConstraint,
            box.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            box.leadingAnchor.constraint(equalTo: leadingAnchor),
            box.trailingAnchor.constraint(equalTo: trailingAnchor),

            iconView.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            iconView.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            textField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            textField.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
            textField.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
            textField.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8)
        ])

        alphaValue = 0
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func layout() {
        super.layout()
        let textWidth = max(120, bounds.width - 43)
        if abs(textField.preferredMaxLayoutWidth - textWidth) > 0.5 {
            textField.preferredMaxLayoutWidth = textWidth
        }
        if isExpanded && !isAnimating {
            let target = measuredExpandedHeight()
            if abs(heightConstraint.constant - target) > 0.5 {
                heightConstraint.constant = target
            }
        }
    }

    func measuredExpandedHeight() -> CGFloat {
        let availableWidth: CGFloat
        if bounds.width > 100 {
            availableWidth = bounds.width
        } else if let superWidth = superview?.bounds.width, superWidth > 100 {
            availableWidth = superWidth
        } else {
            availableWidth = 444
        }
        let textWidth = max(120, availableWidth - 43)
        textField.preferredMaxLayoutWidth = textWidth
        let measured = textField.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: textWidth, height: .greatestFiniteMagnitude)
        ).height ?? 32
        let boxHeight = ceil(max(16, measured)) + 15
        return 1 + boxHeight + bottomBreathingSpace
    }

    func setExpanded(_ expanded: Bool, animated: Bool) {
        if expanded == isExpanded {
            if expanded && !isAnimating {
                heightConstraint.constant = measuredExpandedHeight()
            }
            return
        }
        isExpanded = expanded
        animationGeneration &+= 1
        let generation = animationGeneration
        let targetHeight: CGFloat = expanded ? measuredExpandedHeight() : 0
        let targetAlpha: CGFloat = expanded ? 1 : 0
        let shouldAnimate = animated
            && window?.isVisible == true
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        if expanded {
            box.isHidden = false
        }

        if shouldAnimate {
            isAnimating = true
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.24
                context.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1, 0.36, 1)
                context.allowsImplicitAnimation = true
                self.heightConstraint.animator().constant = targetHeight
                self.animator().alphaValue = targetAlpha
                self.superview?.layoutSubtreeIfNeeded()
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.animationGeneration == generation else { return }
                    self.isAnimating = false
                    if !self.isExpanded {
                        self.box.isHidden = true
                    } else {
                        self.heightConstraint.constant = self.measuredExpandedHeight()
                    }
                }
            })
        } else {
            isAnimating = false
            heightConstraint.constant = targetHeight
            alphaValue = targetAlpha
            box.isHidden = !expanded
        }
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            box.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.08).cgColor
            box.layer?.borderColor = NSColor.systemBlue.withAlphaComponent(0.24).cgColor
        }
    }
}
