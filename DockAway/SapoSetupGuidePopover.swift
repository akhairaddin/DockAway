import AppKit

/// Step-by-step instructions for macOS 27.3+'s System & App Protection Override
/// ("SAPO") pane, where non-assistive apps are no longer auto-listed with a
/// toggle and drag-and-drop into the list is gone.
enum SapoSetupGuideMode: Equatable {
    case addApp
    case expandToAllApps
}

struct SapoSetupGuideStep: Equatable {
    let text: String
    let boldPhrases: [String]
}

struct SapoSetupGuideContent: Equatable {
    let title: String
    let steps: [SapoSetupGuideStep]
    let footer: String

    static func content(for mode: SapoSetupGuideMode) -> SapoSetupGuideContent {
        switch mode {
        case .addApp:
            return SapoSetupGuideContent(
                title: "How to Add DockAway",
                steps: [
                    SapoSetupGuideStep(
                        text: "Click “+” at the bottom of the list in System Settings.",
                        boldPhrases: ["“+”"]
                    ),
                    SapoSetupGuideStep(
                        text: "Pick DockAway under Recently Requested (or click Choose App… and select DockAway).",
                        boldPhrases: ["DockAway", "Recently Requested", "Choose App…"]
                    ),
                    SapoSetupGuideStep(
                        text: "Choose Override System Protections (not Choose Apps).",
                        boldPhrases: ["Override System Protections"]
                    ),
                    SapoSetupGuideStep(
                        text: "Click OK on each item, then click Allow System & App Protection Override and confirm.",
                        boldPhrases: ["OK", "Allow System & App Protection Override"]
                    )
                ],
                footer: "DockAway detects this automatically once allowed."
            )
        case .expandToAllApps:
            return SapoSetupGuideContent(
                title: "Allow All Apps",
                steps: [
                    SapoSetupGuideStep(
                        text: "In System Settings, click DockAway (or the ⓘ button) in the list.",
                        boldPhrases: ["DockAway", "ⓘ"]
                    ),
                    SapoSetupGuideStep(
                        text: "Turn on Control Your Entire Mac and All Apps.",
                        boldPhrases: ["Control Your Entire Mac and All Apps"]
                    ),
                    SapoSetupGuideStep(
                        text: "Click OK on each item, then click Allow System & App Protection Override and confirm.",
                        boldPhrases: ["OK", "Allow System & App Protection Override"]
                    )
                ],
                footer: "DockAway detects this automatically once allowed."
            )
        }
    }
}

/// Floating popover anchored to the onboarding SAPO row so step-by-step
/// instructions stay visible while the user clicks around in System Settings.
@MainActor
final class SapoSetupGuidePopover: NSObject {
    private var popover: NSPopover?
    private weak var anchoredView: NSView?
    private(set) var currentMode: SapoSetupGuideMode?
    private(set) var wasDismissedByUser = false

    var isShown: Bool { popover?.isShown == true }

    func show(relativeTo view: NSView, mode: SapoSetupGuideMode, userInitiated: Bool = true) {
        guard view.window != nil else { return }
        if userInitiated {
            wasDismissedByUser = false
        } else if wasDismissedByUser {
            return
        }
        if isShown, currentMode == mode, anchoredView === view {
            return
        }
        let controller = makeViewController(for: mode)
        if let popover, popover.isShown, anchoredView === view {
            popover.contentViewController = controller
            popover.contentSize = controller.view.frame.size
            currentMode = mode
            return
        }
        close()

        let popover = NSPopover()
        popover.animates = true
        // Keep the guide open while the user interacts with System Settings.
        popover.behavior = .applicationDefined
        popover.contentViewController = controller
        popover.contentSize = controller.view.frame.size
        popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxX)
        self.popover = popover
        self.anchoredView = view
        self.currentMode = mode
    }

    func updateModeIfShown(_ mode: SapoSetupGuideMode) {
        guard isShown, currentMode != mode, let view = anchoredView else { return }
        show(relativeTo: view, mode: mode)
    }

    func close(resetDismissal: Bool = true) {
        popover?.close()
        popover = nil
        anchoredView = nil
        currentMode = nil
        if resetDismissal {
            wasDismissedByUser = false
        }
    }

    @objc private func dismissClicked() {
        wasDismissedByUser = true
        close(resetDismissal: false)
    }

    private func makeViewController(for mode: SapoSetupGuideMode) -> NSViewController {
        let content = SapoSetupGuideContent.content(for: mode)
        let width: CGFloat = 312
        let inset: CGFloat = 16
        let innerWidth = width - inset * 2
        let badgeSize: CGFloat = 20
        let stepSpacing: CGFloat = 9
        let stepTextWidth = innerWidth - badgeSize - stepSpacing

        let headerIcon = NSImageView()
        headerIcon.image = NSImage(
            systemSymbolName: mode == .addApp ? "plus.circle.fill" : "slider.horizontal.3",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        headerIcon.contentTintColor = .controlAccentColor
        headerIcon.translatesAutoresizingMaskIntoConstraints = false
        headerIcon.setContentHuggingPriority(.required, for: .horizontal)

        let titleLabel = NSTextField(labelWithString: content.title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let closeButton = NSButton(
            image: NSImage(
                systemSymbolName: "xmark.circle.fill",
                accessibilityDescription: "Close instructions"
            ) ?? NSImage(),
            target: self,
            action: #selector(dismissClicked)
        )
        closeButton.isBordered = false
        closeButton.contentTintColor = .tertiaryLabelColor
        closeButton.toolTip = "Close"
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        closeButton.setContentHuggingPriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let headerRow = NSStackView(views: [headerIcon, titleLabel, spacer, closeButton])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let stepsStack = NSStackView()
        stepsStack.orientation = .vertical
        stepsStack.alignment = .leading
        stepsStack.spacing = 10
        stepsStack.translatesAutoresizingMaskIntoConstraints = false

        for (index, step) in content.steps.enumerated() {
            let row = makeStepRow(
                number: index + 1,
                step: step,
                badgeSize: badgeSize,
                spacing: stepSpacing,
                textWidth: stepTextWidth
            )
            stepsStack.addArrangedSubview(row)
        }

        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        separator.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let footerLabel = NSTextField(wrappingLabelWithString: content.footer)
        footerLabel.font = .systemFont(ofSize: 11)
        footerLabel.textColor = .secondaryLabelColor
        footerLabel.preferredMaxLayoutWidth = innerWidth
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        footerLabel.widthAnchor.constraint(equalToConstant: innerWidth).isActive = true

        let mainStack = NSStackView(views: [headerRow, stepsStack, separator, footerLabel])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 12
        mainStack.setCustomSpacing(10, after: stepsStack)
        mainStack.setCustomSpacing(8, after: separator)
        mainStack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(mainStack)
        NSLayoutConstraint.activate([
            mainStack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            mainStack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            mainStack.topAnchor.constraint(equalTo: container.topAnchor),
            mainStack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            mainStack.widthAnchor.constraint(equalToConstant: width)
        ])
        container.layoutSubtreeIfNeeded()
        let size = NSSize(width: width, height: ceil(mainStack.fittingSize.height))
        container.frame = NSRect(origin: .zero, size: size)

        let controller = NSViewController()
        controller.view = container
        return controller
    }

    private func makeStepRow(
        number: Int,
        step: SapoSetupGuideStep,
        badgeSize: CGFloat,
        spacing: CGFloat,
        textWidth: CGFloat
    ) -> NSView {
        let badge = StepNumberBadgeView(number: number, size: badgeSize)
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: badgeSize),
            badge.heightAnchor.constraint(equalToConstant: badgeSize)
        ])

        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = Self.formattedStepText(step)
        label.preferredMaxLayoutWidth = textWidth
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: textWidth).isActive = true

        let row = NSStackView(views: [badge, label])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = spacing
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    static func formattedStepText(_ step: SapoSetupGuideStep) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: 12)
        let boldFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        let attributed = NSMutableAttributedString(
            string: step.text,
            attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        )
        let nsText = step.text as NSString
        for phrase in step.boldPhrases {
            var searchRange = NSRange(location: 0, length: nsText.length)
            while searchRange.location < nsText.length {
                let found = nsText.range(of: phrase, options: [], range: searchRange)
                guard found.location != NSNotFound else { break }
                attributed.addAttributes([
                    .font: boldFont,
                    .foregroundColor: NSColor.labelColor
                ], range: found)
                let nextLocation = found.location + found.length
                searchRange = NSRange(location: nextLocation, length: nsText.length - nextLocation)
            }
        }
        return attributed
    }
}

private final class StepNumberBadgeView: NSView {
    private let label: NSTextField

    init(number: Int, size: CGFloat) {
        label = NSTextField(labelWithString: "\(number)")
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.cornerRadius = size / 2
        label.font = .systemFont(ofSize: 11, weight: .bold)
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            updateColors()
        }
    }

    private func updateColors() {
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.15).cgColor
        label.textColor = .controlAccentColor
    }
}
