import AppKit

/// Caches `NSWorkspace.shared.frontmostApplication` and updates it strictly
/// from workspace notifications so hot paths avoid `_LSCopyApplicationInformation`.
@MainActor
final class FrontmostAppTracker {
    static let shared = FrontmostAppTracker()

    private(set) var frontmostApplication: NSRunningApplication?
    private(set) var frontmostPID: pid_t?
    private(set) var frontmostBundleIdentifier: String?

    private var observers: [UUID: @MainActor (NSRunningApplication?) -> Void] = [:]
    private var workspaceObservers: [NSObjectProtocol] = []

    private init() {
        let initial = NSWorkspace.shared.frontmostApplication
        frontmostApplication = initial
        frontmostPID = initial?.processIdentifier
        frontmostBundleIdentifier = initial?.bundleIdentifier
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    self?.update(app ?? NSWorkspace.shared.frontmostApplication)
                }
            }
        )
        workspaceObservers.append(
            center.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let terminated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let terminated,
                       self.frontmostApplication?.processIdentifier == terminated.processIdentifier {
                        self.refresh()
                    }
                }
            }
        )
        workspaceObservers.append(
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refresh()
                }
            }
        )
    }

    func refresh() {
        update(NSWorkspace.shared.frontmostApplication)
    }

    @discardableResult
    func addObserver(_ handler: @escaping @MainActor (NSRunningApplication?) -> Void) -> UUID {
        let token = UUID()
        observers[token] = handler
        return token
    }

    func removeObserver(_ token: UUID) {
        observers.removeValue(forKey: token)
    }

    private func update(_ app: NSRunningApplication?) {
        let previousPID = frontmostPID
        let nextPID = app?.processIdentifier
        frontmostApplication = app
        frontmostPID = nextPID
        frontmostBundleIdentifier = app?.bundleIdentifier
        guard previousPID != nextPID else { return }
        let snapshot = Array(observers.values)
        for handler in snapshot {
            handler(app)
        }
    }
}
