import Foundation

/// Decides whether an app or Finder window should be moved onto the target
/// desktop and display, skipped because the user already moved to another
/// desktop, or left alone.
enum WindowPlacementRelocationDecision: Equatable {
    case noChange
    case relocate(moveSpace: Bool, repositionDisplay: Bool)
    case skipUserLeftTargetSpace

    static func decide(
        isWindowOnTargetSpace: Bool,
        isWrongDisplay: Bool,
        currentSpaceOnTargetDisplay: UInt64?,
        targetSpaceID: UInt64
    ) -> Self {
        guard !isWindowOnTargetSpace || isWrongDisplay else {
            return .noChange
        }
        if let currentSpace = currentSpaceOnTargetDisplay,
           currentSpace != targetSpaceID {
            return .skipUserLeftTargetSpace
        }
        return .relocate(
            moveSpace: !isWindowOnTargetSpace,
            repositionDisplay: isWrongDisplay
        )
    }

    static let chromiumBrowserDisableSpaceRestoreArgument = "--disable-features=AlwaysMoveWindowsToOriginalSpaces"

    private static let chromiumBrowserBundleIdentifiers: Set<String> = [
        "com.google.chrome",
        "com.google.chrome.beta",
        "com.google.chrome.dev",
        "com.google.chrome.canary",
        "org.chromium.chromium",
        "com.brave.browser",
        "com.brave.browser.beta",
        "com.brave.browser.nightly",
        "com.microsoft.edgemac",
        "com.microsoft.edgemac.beta",
        "com.microsoft.edgemac.dev",
        "com.microsoft.edgemac.canary",
        "com.vivaldi.vivaldi",
        "com.vivaldi.vivaldi.snapshot",
        "com.operasoftware.opera",
        "com.operasoftware.operagx",
        "com.operasoftware.operanext",
        "company.thebrowser.browser"
    ]

    static func chromiumBrowserLaunchArguments() -> [String] {
        [chromiumBrowserDisableSpaceRestoreArgument]
    }

    static func isChromiumBrowserBundleIdentifier(_ bundleIdentifier: String?) -> Bool {
        guard let normalized = bundleIdentifier?.lowercased() else { return false }
        return chromiumBrowserBundleIdentifiers.contains(normalized)
    }

    static func hasExplicitSingleSpaceBinding(
        bundleIdentifier: String?,
        appBindings: [String: Any]?
    ) -> Bool {
        guard let bundleIdentifier, let appBindings else { return false }
        for (key, rawValue) in appBindings {
            guard key.caseInsensitiveCompare(bundleIdentifier) == .orderedSame,
                  let value = rawValue as? String else {
                continue
            }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed.caseInsensitiveCompare("AllSpaces") != .orderedSame {
                return true
            }
        }
        return false
    }

    static func shouldInterceptClosedChromiumBrowserDockClick(
        bundleIdentifier: String?,
        isRunning: Bool,
        hasModifiers: Bool,
        clickCount: Int64,
        hasExplicitSingleSpaceBinding: Bool,
        launchedRecently: Bool
    ) -> Bool {
        isChromiumBrowserBundleIdentifier(bundleIdentifier)
            && !isRunning
            && !hasModifiers
            && clickCount <= 1
            && !hasExplicitSingleSpaceBinding
            && !launchedRecently
    }

    /// Only track/relocate a Chromium web app Dock click when it currently has
    /// zero Space-assigned regular windows (i.e. opening a brand-new window).
    /// When the web app already has an existing window on another display or
    /// desktop, leave it where it is so macOS activates it there and Cursor
    /// Teleport can move the cursor to the app instead of yanking the app.
    static func shouldRelocateChromiumWebAppDockClick(
        existingSpaceAssignedWindowCount: Int
    ) -> Bool {
        existingSpaceAssignedWindowCount == 0
    }
}
