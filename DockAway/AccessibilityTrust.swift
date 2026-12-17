import ApplicationServices
import Foundation

/// Centralizes Accessibility / macOS 27.3+ System & App Protection Override
/// trust checks and prompts. On macOS 27.3+, plain `AXIsProcessTrusted()`
/// returns true even when access is restricted to specific apps, so DockAway
/// checks and requests trust for all applications explicitly.
enum AccessibilityTrust {
    /// True on macOS 27.3+, where non-assistive utilities moved from
    /// Accessibility to System & App Protection Override.
    nonisolated static var usesSystemProtectionOverride: Bool {
        if #available(macOS 27.3, *) {
            return true
        }
        return false
    }

    nonisolated static var settingName: String {
        usesSystemProtectionOverride ? "System & App Protection Override" : "Accessibility"
    }

    /// True when DockAway is trusted to make Accessibility requests across all
    /// applications.
    nonisolated static func isTrustedForAllApplications() -> Bool {
        if #available(macOS 27.3, *) {
            let options: [String: Any] = [
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications as String
            ]
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        return AXIsProcessTrusted()
    }

    /// True on macOS 27.3+ when the user allowed DockAway to control only
    /// selected apps rather than all applications.
    nonisolated static func isPartiallyTrusted() -> Bool {
        if #available(macOS 27.3, *) {
            return AXIsProcessTrusted() && !isTrustedForAllApplications()
        }
        return false
    }

    /// Prompts macOS for all-application trust on macOS 27.3+ (or legacy
    /// Accessibility trust on earlier macOS).
    @discardableResult
    nonisolated static func requestAccessForAllApplications() -> Bool {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if #available(macOS 27.3, *) {
            let options: [String: Any] = [
                promptKey: true,
                kAXTrustedCheckOptionTargetBundleIdentifier as String: kAXTrustedCheckTargetAllApplications as String
            ]
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        let options: [String: Any] = [promptKey: true]
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    /// Deep link to the System Settings pane for DockAway's app control setting.
    /// On macOS 27.3+, `Privacy_Accessibility` routes directly to System & App
    /// Protection Override (while assistive-only apps moved to
    /// `Privacy_AccessibilityApps`).
    nonisolated static var settingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }
}
