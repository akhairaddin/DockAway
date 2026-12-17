import Cocoa
import IOKit.hid

if CommandLine.arguments.contains("--dockaway-permission-probe") {
    // Exit before starting AppKit, observers, updater, or changing preferences.
    // Codes 20...26 (excluding 25) are reserved for a completed, no-prompt snapshot.
    // AX trust can lag a revocation. Corroborate it with the public posting
    // preflight, also used by Chromium to detect stale AX grants.
    let accessibility = AccessibilityTrust.isTrustedForAllApplications()
        && IOHIDCheckAccess(kIOHIDRequestTypePostEvent) == kIOHIDAccessTypeGranted
    let partialAccessibility = !accessibility && AccessibilityTrust.isPartiallyTrusted()
    let input = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
    exit(PermissionProbeState.encode(
        accessibilityGranted: accessibility,
        inputMonitoringGranted: input,
        accessibilityPartiallyGranted: partialAccessibility
    ))
} else if CommandLine.arguments.contains("--dockaway-input-monitoring-probe") {
    let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
    exit(access == kIOHIDAccessTypeGranted ? EXIT_SUCCESS : EXIT_FAILURE)
} else {
    MainActor.assumeIsolated {
        // Before the app delegate, whose views read these as they're created.
        MenuBarIndicatorDefaults.prepare()
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        _ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
    }
}
