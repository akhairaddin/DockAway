import AppKit

/// Mirrors macOS 27.3+'s native `MenuBarShowMenuItemsOnHover` preference in
/// the global domain (`NSGlobalDomain` / `kCFPreferencesAnyApplication`).
/// `MenuBarAgent` initializes `UserDefaults(suiteName: "com.apple.MenuBar")`
/// and observes this key via KVO, so global-domain updates take effect live
/// without Full Disk Access, log out, or restarting system processes, and stay
/// active after DockAway pauses or quits.
@MainActor
final class MenuBarHoverMenusController {
    nonisolated static let systemKey = "MenuBarShowMenuItemsOnHover"
    nonisolated static let agentAppPath = "/System/Library/CoreServices/MenuBarAgent.app"
    nonisolated static let agentBundleIdentifier = "com.apple.MenuBarAgent"

    private let domain: CFString
    private let availabilityCheck: (() -> Bool)?

    init(
        domain: CFString = kCFPreferencesAnyApplication,
        availabilityCheck: (() -> Bool)? = nil
    ) {
        self.domain = domain
        self.availabilityCheck = availabilityCheck
    }

    static func isSupported(
        isMacOS27OrLater: Bool = {
            if #available(macOS 27.0, *) { return true }
            return false
        }(),
        agentAppExists: Bool = FileManager.default.fileExists(atPath: agentAppPath),
        agentIsRunning: Bool = !NSRunningApplication.runningApplications(withBundleIdentifier: agentBundleIdentifier).isEmpty
    ) -> Bool {
        isMacOS27OrLater && agentAppExists && agentIsRunning
    }

    var isAvailable: Bool {
        if let availabilityCheck { return availabilityCheck() }
        return Self.isSupported()
    }

    var isEnabled: Bool {
        isAvailable && readSystemValue() == true
    }

    func readSystemValue() -> Bool? {
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(
            Self.systemKey as CFString,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Bool
    }

    @discardableResult
    func writeSystemValue(_ value: Bool?) -> Bool {
        let cfValue: CFTypeRef? = value.map { $0 ? kCFBooleanTrue : kCFBooleanFalse }
        CFPreferencesSetValue(
            Self.systemKey as CFString,
            cfValue,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        let synced = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return synced && readSystemValue() == value
    }

    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard isAvailable else { return false }
        return writeSystemValue(enabled ? true : nil)
    }
}
