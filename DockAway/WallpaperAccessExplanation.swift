import AppKit

/// Explains why the black menu bar needs to read the wallpaper and what
/// DockAway does with it: before macOS asks about the wallpaper's folder, or
/// before sending people to System Settings when it can't read it.
enum WallpaperAccessExplanation {
    static let title = "Allow DockAway to Read Your Wallpaper"
    static let menuTitle = "Allow Wallpaper Access"

    /// The button that goes on to allow it.
    static func allowButtonTitle(for blocked: MenuBarBlackoutBlockedWallpaper) -> String {
        if blocked.awaitingPermission { return "Continue" }
        return blocked.askingLocation != nil && !blocked.isInAppFolder ? "Open Files & Folders" : "Open Full Disk Access"
    }

    /// What's wrong, in a sentence or two.
    static func summary(for blocked: MenuBarBlackoutBlockedWallpaper) -> String {
        if let location = blocked.askingLocation, !blocked.isInAppFolder {
            return blocked.awaitingPermission
                ? "Your wallpaper is \(location.whereItIs). Next, macOS will ask whether DockAway can open files there."
                : "Your wallpaper is \(location.whereItIs), and DockAway isn't allowed to open files there."
        }
        guard blocked.isInAppFolder else {
            return "Your wallpaper is in a folder macOS keeps private, so DockAway can't read it."
        }
        let app = blocked.appName ?? "Your wallpaper app"
        return "\(app) saves the wallpapers it sets in its own private folder. macOS keeps other apps out of that folder, so DockAway can't read your current wallpaper."
    }

    /// True on macOS 27.3+, where Full Disk Access allows scoping access to
    /// specific folders instead of granting access to the entire drive.
    nonisolated static var macOSSupportsGranularFullDiskAccess: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }

    /// Why DockAway needs it, what it does with it, and how to allow it.
    static func sections(
        for blocked: MenuBarBlackoutBlockedWallpaper,
        supportsGranularFullDiskAccess: Bool = macOSSupportsGranularFullDiskAccess
    ) -> [(heading: String, body: String)] {
        let why = ("Why DockAway Needs It",
                   "macOS picks the menu bar's text color from the top of your wallpaper. To keep the text white over the black, DockAway briefly uses a copy of your wallpaper with a black band at the top. Without reading your wallpaper, it can't make that copy, so on a light wallpaper the menu bar stays as it is rather than hide black text on black.")
        if let location = blocked.askingLocation, !blocked.isInAppFolder {
            let does = ("What DockAway Does With It",
                        "• DockAway opens only the wallpaper macOS says is on your desktop, not your other files there.\n• Its copy stays on your Mac, in DockAway's own folder, and your wallpaper comes back as soon as no window fills the screen.\n• DockAway never uploads your files. It only goes online to check for updates.")
            let setting = "\"\(location.settingName)\""
            if blocked.awaitingPermission {
                return [why, does,
                        ("What Happens Next",
                         "Click Continue, then Allow when macOS asks about \(location.whatMacOSAsksAbout). You can change this later in System Settings, under Privacy & Security, then Files & Folders.\n\nIf you'd rather not, the black menu bar still works whenever the menu bar text is white already.")]
            }
            return [why, does,
                    ("How to Allow It",
                     "Click Open Files & Folders, find DockAway, and turn on \(setting). macOS may ask to reopen DockAway afterward.\n\nYou can turn it off again whenever you like. The black menu bar keeps working with wallpapers DockAway can read.")]
        }
        let stillWorks = blocked.isInAppFolder
            ? "The black menu bar keeps working with wallpapers that aren't in an app's private folder."
            : "The black menu bar keeps working with wallpapers DockAway can read."
        let whatItDoes: String
        let howToAllow: String
        if supportsGranularFullDiskAccess {
            whatItDoes = "Full Disk Access lets you allow DockAway to read just the folder where your wallpaper is saved, or broader access if you prefer.\n• DockAway uses it only to read the wallpaper macOS says is on your desktop.\n• Its copy stays on your Mac, in DockAway's own folder, and your wallpaper comes back as soon as no window fills the screen.\n• DockAway never uploads your files. It only goes online to check for updates."
            howToAllow = "Click Open Full Disk Access, open Full Disk Access in Privacy & Security, and allow DockAway for the wallpaper folder (or choose DockAway if it isn't listed yet). macOS may ask to reopen DockAway afterward.\n\nYou can turn it off again whenever you like. \(stillWorks)"
        } else {
            whatItDoes = "Full Disk Access is broad: it lets an app read files anywhere on your Mac, and macOS has no narrower setting for another app's folder.\n• DockAway asks for it only to read the wallpaper macOS says is on your desktop.\n• Its copy stays on your Mac, in DockAway's own folder, and your wallpaper comes back as soon as no window fills the screen.\n• DockAway never uploads your files. It only goes online to check for updates."
            howToAllow = "Click Open Full Disk Access and turn on DockAway. If it isn't in the list, click + and choose DockAway. macOS may ask to reopen DockAway afterward.\n\nYou can turn it off again whenever you like. \(stillWorks)"
        }
        return [
            why,
            ("What DockAway Does With It", whatItDoes),
            ("How to Allow It", howToAllow)
        ]
    }

    /// The menu row's help, shown when hovering over it.
    static func menuHelp(for blocked: MenuBarBlackoutBlockedWallpaper?) -> String {
        let summary = blocked.map(summary(for:)) ?? "macOS keeps DockAway from reading your current wallpaper."
        let click: String
        if let blocked, blocked.askingLocation != nil, !blocked.isInAppFolder {
            click = blocked.awaitingPermission
                ? "Click to see why DockAway needs to read it, what it does with it, and to let macOS ask."
                : "Click to see why DockAway needs to read it, what it does with it, and how to turn it on."
        } else {
            click = "Click to see why DockAway needs Full Disk Access to read it, what it does with that access, and how to turn it on."
        }
        return "\(summary) Until it can, the menu bar can't turn black over a light wallpaper.\n\n• \(click)\n• This goes away once DockAway can read your wallpaper."
    }

    /// The sections, left-aligned and wider than an alert's own text, so the
    /// longer explanation stays easy to read.
    @MainActor
    static func detailsView(for blocked: MenuBarBlackoutBlockedWallpaper) -> NSView {
        let width: CGFloat = 400
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let paragraph = NSMutableParagraphStyle()
        paragraph.paragraphSpacing = 2
        // Wrapped bullet lines line up under the text, not the bullet.
        let bullet = NSMutableParagraphStyle()
        bullet.paragraphSpacing = 2
        bullet.headIndent = ceil(NSAttributedString(string: "• ", attributes: [.font: font]).size().width)
        let text = NSMutableAttributedString()
        for (index, section) in sections(for: blocked).enumerated() {
            let heading = NSMutableParagraphStyle()
            heading.paragraphSpacingBefore = index == 0 ? 0 : 10
            heading.paragraphSpacing = 3
            text.append(NSAttributedString(string: (index == 0 ? "" : "\n") + section.heading + "\n", attributes: [
                .font: NSFont.boldSystemFont(ofSize: font.pointSize),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: heading
            ]))
            let lines = section.body.components(separatedBy: "\n")
            for (lineIndex, line) in lines.enumerated() {
                text.append(NSAttributedString(string: line + (lineIndex < lines.count - 1 ? "\n" : ""), attributes: [
                    .font: font,
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: line.hasPrefix("• ") ? bullet : paragraph
                ]))
            }
        }
        let field = NSTextField(labelWithAttributedString: text)
        field.isSelectable = false
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        field.preferredMaxLayoutWidth = width
        let height = field.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width,
                                                            height: .greatestFiniteMagnitude)).height ?? 0
        // In line with the alert's own text, which sits a little further in.
        let inset: CGFloat = 4
        field.frame = NSRect(x: inset, y: 0, width: width, height: ceil(height))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width + inset, height: field.frame.height))
        container.addSubview(field)
        return container
    }
}

/// Shows the explanation as an alert in its own floating window rather than a
/// modal one, since it can appear by itself while a window fills the screen,
/// and DockAway keeps working while it waits for an answer.
@MainActor
final class WallpaperAccessPrompt: NSObject {
    private var alert: NSAlert?
    private var shown: MenuBarBlackoutBlockedWallpaper?
    private var previousApplication: NSRunningApplication?
    private var allow: (() -> Void)?

    var isShowing: Bool { alert?.window.isVisible == true }
    /// The case showing.
    var showing: MenuBarBlackoutBlockedWallpaper? { isShowing ? shown : nil }
    /// Called after it closes, however it closed.
    var onClose: () -> Void = {}

    /// Shows the explanation, or brings it forward if it's showing. Not Now
    /// goes back to the app that was in front before.
    func show(for blocked: MenuBarBlackoutBlockedWallpaper, returningTo previous: NSRunningApplication?,
              allow: @escaping () -> Void) {
        // A different case, such as macOS saying no after Continue, replaces
        // the one showing.
        if shown != blocked, alert?.window.isVisible == true { close() }
        shown = blocked
        self.allow = allow
        if let window = alert?.window, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        previousApplication = previous?.processIdentifier == getpid() ? nil : previous
        let alert = NSAlert()
        alert.messageText = WallpaperAccessExplanation.title
        alert.informativeText = WallpaperAccessExplanation.summary(for: blocked)
        alert.accessoryView = WallpaperAccessExplanation.detailsView(for: blocked)
        let open = alert.addButton(withTitle: WallpaperAccessExplanation.allowButtonTitle(for: blocked))
        open.target = self
        open.action = #selector(allowAccess)
        let later = alert.addButton(withTitle: "Not Now")
        later.keyEquivalent = "\u{1b}"
        later.target = self
        later.action = #selector(notNow)
        alert.layout()
        let window = alert.window
        // An accessory app has no Dock icon to bring it back with, so it
        // stays up when another app comes forward, on whichever desktop.
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        self.alert = alert
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Goes back to the app that was in front, as Not Now does, since
    /// whatever comes next, macOS asking or System Settings, shows over it.
    @objc private func allowAccess() {
        let allow = self.allow
        let previous = previousApplication
        close()
        if let previous, !previous.isTerminated { previous.activate(options: []) }
        allow?()
    }

    @objc private func notNow() {
        let previous = previousApplication
        close()
        if let previous, !previous.isTerminated { previous.activate(options: []) }
    }

    private func close() {
        alert?.window.orderOut(nil)
        let wasShowing = alert != nil
        alert = nil
        shown = nil
        allow = nil
        previousApplication = nil
        if wasShowing { DispatchQueue.main.async { [weak self] in self?.onClose() } }
    }
}

/// Which wallpaper-reading feature is requesting upfront consent before macOS
/// asks for folder access.
enum WallpaperPermissionConsentFeature: Equatable {
    case menuBarBlackout
    case desktopBoxWallpapers

    var title: String { "Wallpaper Folder Permission" }

    var informativeText: String {
        switch self {
        case .menuBarBlackout:
            return "When enabled, macOS may ask for permission to access the folder where your wallpaper is saved (such as Downloads or Desktop) so DockAway can read it and keep menu bar text white."
        case .desktopBoxWallpapers:
            return "When enabled, macOS may ask for permission to access the folder where your wallpaper is saved (such as Downloads or Desktop) so DockAway can show each desktop's wallpaper in Desktop Manager."
        }
    }

    var privacyNote: String {
        switch self {
        case .menuBarBlackout:
            return "DockAway only reads your wallpaper file and keeps its temporary copy on your Mac."
        case .desktopBoxWallpapers:
            return "DockAway only reads your wallpaper files to draw desktop box previews on your Mac."
        }
    }

    var confirmedPopoverTitle: String {
        switch self {
        case .menuBarBlackout:
            return "Black Out Menu Bar is ready"
        case .desktopBoxWallpapers:
            return "Desktop Box Wallpapers are ready"
        }
    }

    func confirmedPopoverDetail(dockAwayEnabled: Bool) -> String {
        switch self {
        case .menuBarBlackout:
            return dockAwayEnabled
                ? "DockAway can read your wallpaper and will black out the menu bar on filled screens."
                : "It starts when you resume DockAway."
        case .desktopBoxWallpapers:
            return "DockAway can read your wallpaper and now shows it in your Desktop Manager boxes."
        }
    }

    /// Checks off-main-thread whether DockAway can open each wallpaper file.
    /// If macOS needs to ask about a protected folder (such as Downloads),
    /// `open` waits until the person answers macOS's permission prompt.
    nonisolated static func canReadWallpaperFiles(_ urls: [URL]) -> Bool {
        for url in urls where url.isFileURL {
            let descriptor = open(url.path, O_RDONLY)
            if descriptor >= 0 {
                close(descriptor)
                continue
            }
            if errno == EPERM || errno == EACCES {
                return false
            }
        }
        return true
    }
}

/// Tracks whether the person has already acknowledged the wallpaper folder
/// permission notice (via onboarding or a prior Proceed confirmation).
enum WallpaperPermissionConsentState {
    static let acknowledgedKey = "wallpaperFolderPermissionAcknowledged"
    private static let askedLocationsKey = "menuBarBlackoutWallpaperLocationsAsked"

    static func needsConfirmation(defaults: UserDefaults = .standard) -> Bool {
        if defaults.bool(forKey: acknowledgedKey) { return false }
        if let asked = defaults.stringArray(forKey: askedLocationsKey), !asked.isEmpty {
            return false
        }
        return true
    }

    static func markAcknowledged(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: acknowledgedKey)
    }
}

/// Native macOS Liquid Glass `NSAlert` shown when turning on Black Out Menu Bar
/// or Show Wallpaper in Desktop Boxes from Settings for the first time.
@MainActor
final class WallpaperPermissionConsentPrompt: NSObject {
    private var alert: NSAlert?
    private var previousApplication: NSRunningApplication?
    private var onDecision: ((Bool) -> Void)?

    var isShowing: Bool { alert?.window.isVisible == true }

    static func makeAlert(for feature: WallpaperPermissionConsentFeature) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = feature.title
        alert.informativeText = feature.informativeText
        alert.accessoryView = makePrivacyPill(text: feature.privacyNote)
        let proceed = alert.addButton(withTitle: "Proceed")
        proceed.keyEquivalent = "\r"
        let back = alert.addButton(withTitle: "Back")
        back.keyEquivalent = "\u{1b}"
        return alert
    }

    func show(
        for feature: WallpaperPermissionConsentFeature,
        returningTo previous: NSRunningApplication?,
        onDecision: @escaping (Bool) -> Void
    ) {
        if isShowing { close(callingDecision: false) }
        previousApplication = previous?.processIdentifier == getpid() ? nil : previous
        self.onDecision = onDecision

        let alert = Self.makeAlert(for: feature)
        alert.buttons[0].target = self
        alert.buttons[0].action = #selector(handleProceed)
        alert.buttons[1].target = self
        alert.buttons[1].action = #selector(handleBack)
        alert.layout()

        let window = alert.window
        window.hidesOnDeactivate = false
        window.level = .floating
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.center()
        self.alert = alert

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func handleProceed() {
        finish(proceeded: true)
    }

    @objc private func handleBack() {
        finish(proceeded: false)
    }

    private func finish(proceeded: Bool) {
        let decision = onDecision
        let previous = previousApplication
        close(callingDecision: false)
        if let previous, !previous.isTerminated {
            previous.activate(options: [])
        }
        decision?(proceeded)
    }

    private func close(callingDecision: Bool) {
        alert?.window.orderOut(nil)
        alert = nil
        previousApplication = nil
        let decision = onDecision
        onDecision = nil
        if callingDecision { decision?(false) }
    }

    private static func makePrivacyPill(text: String) -> NSView {
        let width: CGFloat = 292
        let font = NSFont.systemFont(ofSize: 11.5)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 1.5
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph
        ])
        let label = NSTextField(labelWithAttributedString: attributed)
        label.isSelectable = false
        label.isEditable = false
        label.isBezeled = false
        label.drawsBackground = false
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 0
        let textWidth = width - 38
        label.preferredMaxLayoutWidth = textWidth
        let textHeight = ceil(label.cell?.cellSize(
            forBounds: NSRect(x: 0, y: 0, width: textWidth, height: .greatestFiniteMagnitude)
        ).height ?? 28)

        let icon = NSImageView()
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        icon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        icon.contentTintColor = .systemGreen
        icon.setAccessibilityElement(false)

        let pillHeight = max(32, textHeight + 14)
        let pill = PrivacyAccessoryPillView(frame: NSRect(x: 0, y: 0, width: width, height: pillHeight))
        icon.frame = NSRect(x: 10, y: pillHeight - 21, width: 14, height: 14)
        label.frame = NSRect(x: 29, y: 7, width: textWidth, height: textHeight)
        pill.addSubview(icon)
        pill.addSubview(label)
        return pill
    }
}

private final class PrivacyAccessoryPillView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.06).cgColor
            layer?.borderColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
        }
    }
}
