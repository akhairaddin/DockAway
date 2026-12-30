import Cocoa
import ApplicationServices
import Darwin

/// Restores Desktop Manager operations (create, close, drag-reorder, and
/// fallback switch) on macOS 27.3+ where `WindowManager` restricts private
/// `SLSBridged*Operation` XPC requests to Apple-entitled system processes.
///
/// Uses only sanctioned Accessibility (`AXUIElement`) and `CGEvent` interaction
/// with Mission Control's `com.apple.WindowManager` Spaces bar.
enum MissionControlSpaceAutomation {
    struct ManagedDisplaySnapshot: Sendable {
        let displayIdentifier: String
        let currentSpaceID: UInt64
        /// Ordered Space IDs visible in Mission Control's Spaces bar (`type == 0`
        /// regular desktops and `type == 4` full-screen Spaces).
        let orderedSpaceIDs: [UInt64]
        let regularDesktopIDs: [UInt64]
    }

    /// Native macOS Mission Control caps each display at 16 regular desktops
    /// (full-screen app Spaces do not count toward this limit).
    nonisolated static let maxRegularDesktopsPerDisplay = 16

    // MARK: - Availability & Pure Geometry Helpers

    nonisolated static var isAvailable: Bool {
        let bridgedAvailable: Bool
        if #available(macOS 27.3, *) {
            bridgedAvailable = false
        } else {
            bridgedAvailable = true
        }
        return isAvailable(
            bridgedAvailable: bridgedAvailable,
            accessibilityTrusted: AccessibilityTrust.isTrustedForAllApplications()
        )
    }

    nonisolated static func isAvailable(
        bridgedAvailable: Bool,
        accessibilityTrusted: Bool
    ) -> Bool {
        !bridgedAvailable && accessibilityTrusted
    }

    nonisolated static func canAddDesktop(
        regularDesktopCount: Int,
        bridgedCreationAvailable: Bool,
        automationAvailable: Bool
    ) -> Bool {
        if bridgedCreationAvailable { return true }
        guard automationAvailable else { return false }
        return regularDesktopCount < maxRegularDesktopsPerDisplay
    }

    /// Computes visual drag endpoints for reordering a desktop thumbnail inside
    /// Mission Control's expanded `mc.spaces.list`.
    ///
    /// On macOS 27.3+, `WindowManager` reports each `mc.spaces.list` button's
    /// `kAXPositionAttribute` (`frame.origin`) as its visual center point.
    nonisolated static func dragEndpoints(
        sourceFrame: CGRect,
        targetFrame: CGRect,
        sourceIndex: Int,
        targetIndex: Int,
        sameDisplay: Bool,
        appendAfterTarget: Bool,
        targetStripBounds: CGRect
    ) -> (start: CGPoint, end: CGPoint) {
        let start = sourceFrame.origin
        let width = max(targetFrame.width, 1)
        let bias: CGFloat
        if sameDisplay {
            bias = sourceIndex > targetIndex ? -width * 0.35 : width * 0.35
        } else {
            bias = appendAfterTarget ? width * 0.55 : -width * 0.35
        }
        let minX = targetStripBounds.width > 24 ? targetStripBounds.minX + 12 : targetStripBounds.minX
        let maxX = targetStripBounds.width > 24 ? targetStripBounds.maxX - 12 : targetStripBounds.maxX
        let rawEndX = targetFrame.origin.x + bias
        let clampedEndX = minX <= maxX ? min(max(rawEndX, minX), maxX) : rawEndX
        return (start, CGPoint(x: clampedEndX, y: targetFrame.origin.y))
    }

    nonisolated static func matchingDisplayElement<T>(
        in elements: [(element: T, frame: CGRect)],
        for displayBounds: CGRect
    ) -> T? {
        if let exact = elements.first(where: {
            abs($0.frame.minX - displayBounds.minX) < 4
                && abs($0.frame.minY - displayBounds.minY) < 4
                && abs($0.frame.width - displayBounds.width) < 8
        }) {
            return exact.element
        }
        if let contained = elements.first(where: {
            displayBounds.contains(CGPoint(x: $0.frame.midX, y: $0.frame.midY))
        }) {
            return contained.element
        }
        return elements.count == 1 ? elements[0].element : nil
    }

    /// Maps a Space ID to its index inside `mc.spaces.list`. Refuses to guess
    /// if the Accessibility button count disagrees with SkyLight's Space list.
    nonisolated static func spaceButtonIndex(
        for spaceID: UInt64,
        in orderedSpaceIDs: [UInt64],
        buttonCount: Int
    ) -> Int? {
        guard buttonCount == orderedSpaceIDs.count else { return nil }
        return orderedSpaceIDs.firstIndex(of: spaceID)
    }

    // MARK: - Automated Operations (Run Off Main Thread)

    nonisolated static func preferredCreateExitSpaceID(
        createdSpaceID: UInt64,
        fallbackSpaceID: UInt64,
        switchToCreated: Bool
    ) -> UInt64 {
        (switchToCreated && createdSpaceID != 0) ? createdSpaceID : fallbackSpaceID
    }

    /// Creates a new regular desktop on `displayID` via Mission Control's
    /// `mc.spaces.add` button and returns its newly assigned Space ID (or `0`).
    nonisolated static func createDesktop(
        on displayID: CGDirectDisplayID,
        switchToCreated: Bool = true
    ) -> UInt64 {
        guard CGDisplayIsActive(displayID) != 0,
              AccessibilityTrust.isTrustedForAllApplications(),
              let before = displaySnapshot(for: displayID),
              before.regularDesktopIDs.count < maxRegularDesktopsPerDisplay else { return 0 }

        let beforeIDs = Set(before.orderedSpaceIDs)
        let displayBounds = CGDisplayBounds(displayID)
        let savedPointer = CGEvent(source: nil)?.location
        let wasAlreadyOpen = isMissionControlOpen()
        var createdSpaceID: UInt64 = 0

        guard openMissionControlIfNeeded(targetDisplayBounds: displayBounds) else { return 0 }
        defer {
            if let savedPointer { CGWarpMouseCursorPosition(savedPointer) }
            if !wasAlreadyOpen {
                let fallbackSpaceID = displaySnapshot(for: displayID)?.currentSpaceID ?? before.currentSpaceID
                let exitSpaceID = preferredCreateExitSpaceID(
                    createdSpaceID: createdSpaceID,
                    fallbackSpaceID: fallbackSpaceID,
                    switchToCreated: switchToCreated
                )
                closeMissionControl(displayID: displayID, preferredExitSpaceID: exitSpaceID)
            }
        }

        guard let mcDisplay = missionControlDisplayElement(for: displayBounds),
              let addButton = findElement(in: mcDisplay, identifier: "mc.spaces.add") else {
            return 0
        }

        let status = AXUIElementPerformAction(addButton, kAXPressAction as CFString)
        guard status == .success else { return 0 }

        for _ in 0..<30 {
            usleep(40_000)
            if let after = displaySnapshot(for: displayID),
               let created = after.regularDesktopIDs.first(where: { !beforeIDs.contains($0) }) {
                createdSpaceID = created
                if switchToCreated {
                    for _ in 0..<15 {
                        if let latest = displaySnapshot(for: displayID),
                           let refreshedDisplay = missionControlDisplayElement(for: displayBounds),
                           let list = findElement(in: refreshedDisplay, identifier: "mc.spaces.list"),
                           let buttons = axAttribute(list, kAXChildrenAttribute) as? [AXUIElement],
                           spaceButtonIndex(
                               for: created,
                               in: latest.orderedSpaceIDs,
                               buttonCount: buttons.count
                           ) != nil {
                            break
                        }
                        usleep(30_000)
                    }
                }
                return created
            }
        }
        return 0
    }

    /// Removes a regular desktop via Mission Control's `AXRemoveDesktop` action
    /// on that desktop's button. macOS's `WindowManager` migrates any open
    /// windows on that desktop to a neighboring desktop automatically.
    nonisolated static func removeDesktop(
        spaceID: UInt64,
        on displayID: CGDirectDisplayID,
        preferredExitSpaceID: UInt64? = nil
    ) -> Bool {
        guard spaceID != 0,
              CGDisplayIsActive(displayID) != 0,
              AccessibilityTrust.isTrustedForAllApplications(),
              let before = displaySnapshot(for: displayID),
              before.regularDesktopIDs.count > 1,
              before.regularDesktopIDs.contains(spaceID) else { return false }

        let displayBounds = CGDisplayBounds(displayID)
        let savedPointer = CGEvent(source: nil)?.location
        let wasAlreadyOpen = isMissionControlOpen()

        guard openMissionControlIfNeeded(targetDisplayBounds: displayBounds) else { return false }
        defer {
            if let savedPointer { CGWarpMouseCursorPosition(savedPointer) }
            if !wasAlreadyOpen {
                let latest = displaySnapshot(for: displayID)
                let exitID: UInt64
                if let preferredExitSpaceID,
                   latest?.orderedSpaceIDs.contains(preferredExitSpaceID) == true {
                    exitID = preferredExitSpaceID
                } else {
                    exitID = latest?.currentSpaceID ?? before.currentSpaceID
                }
                closeMissionControl(displayID: displayID, preferredExitSpaceID: exitID)
            }
        }

        guard let latest = displaySnapshot(for: displayID),
              latest.regularDesktopIDs.count > 1,
              latest.regularDesktopIDs.contains(spaceID),
              let mcDisplay = missionControlDisplayElement(for: displayBounds),
              let list = findElement(in: mcDisplay, identifier: "mc.spaces.list"),
              let buttons = axAttribute(list, kAXChildrenAttribute) as? [AXUIElement],
              let targetIndex = spaceButtonIndex(
                  for: spaceID,
                  in: latest.orderedSpaceIDs,
                  buttonCount: buttons.count
              ) else {
            return false
        }

        let button = buttons[targetIndex]
        guard axActions(button).contains("AXRemoveDesktop") else { return false }
        let status = AXUIElementPerformAction(button, "AXRemoveDesktop" as CFString)
        guard status == .success else { return false }

        for _ in 0..<35 {
            usleep(40_000)
            if let after = displaySnapshot(for: displayID),
               !after.orderedSpaceIDs.contains(spaceID) {
                return true
            }
        }
        return false
    }

    /// Reorders a Space within a display or moves it across displays by
    /// expanding Mission Control's Spaces bar and dragging its thumbnail.
    nonisolated static func reorderDesktop(
        source: UInt64,
        sourceDisplayID: CGDirectDisplayID,
        target: UInt64,
        targetDisplayID: CGDirectDisplayID,
        after: Bool,
        expectedSourceOrder: [UInt64],
        expectedDestinationOrder: [UInt64]?
    ) -> Bool {
        guard source != 0, target != 0, source != target,
              CGDisplayIsActive(sourceDisplayID) != 0,
              CGDisplayIsActive(targetDisplayID) != 0,
              AccessibilityTrust.isTrustedForAllApplications() else { return false }

        // Never inject synthetic mouse drags while the person holds a button.
        guard !CGEventSource.buttonState(.hidSystemState, button: .left) else { return false }

        let sameDisplay = sourceDisplayID == targetDisplayID
        let sourceBounds = CGDisplayBounds(sourceDisplayID)
        let targetBounds = CGDisplayBounds(targetDisplayID)
        let savedPointer = CGEvent(source: nil)?.location
        let wasAlreadyOpen = isMissionControlOpen()
        let initialCurrentSpace = displaySnapshot(for: sourceDisplayID)?.currentSpaceID ?? 0

        guard openMissionControlIfNeeded(targetDisplayBounds: sourceBounds) else { return false }
        defer {
            if let savedPointer { CGWarpMouseCursorPosition(savedPointer) }
            if !wasAlreadyOpen {
                let exitSpace = displaySnapshot(for: sourceDisplayID)?.currentSpaceID ?? initialCurrentSpace
                closeMissionControl(displayID: sourceDisplayID, preferredExitSpaceID: exitSpace)
            }
        }

        guard let sourceMCDisplay = missionControlDisplayElement(for: sourceBounds),
              expandSpacesStrip(in: sourceMCDisplay) else { return false }

        let targetMCDisplay: AXUIElement
        if sameDisplay {
            targetMCDisplay = sourceMCDisplay
        } else {
            guard let resolved = missionControlDisplayElement(for: targetBounds),
                  expandSpacesStrip(in: resolved) else { return false }
            targetMCDisplay = resolved
        }

        guard let sourceSnap = displaySnapshot(for: sourceDisplayID),
              let targetSnap = sameDisplay ? sourceSnap : displaySnapshot(for: targetDisplayID),
              let sourceList = findElement(in: sourceMCDisplay, identifier: "mc.spaces.list"),
              let targetList = sameDisplay ? sourceList : findElement(in: targetMCDisplay, identifier: "mc.spaces.list"),
              let targetStripBounds = axFrame(targetList),
              let sourceFrames = settledButtonFrames(in: sourceList),
              let targetFrames = sameDisplay ? sourceFrames : settledButtonFrames(in: targetList),
              let sourceIndex = spaceButtonIndex(
                  for: source,
                  in: sourceSnap.orderedSpaceIDs,
                  buttonCount: sourceFrames.count
              ),
              let targetIndex = spaceButtonIndex(
                  for: target,
                  in: targetSnap.orderedSpaceIDs,
                  buttonCount: targetFrames.count
              ) else {
            return false
        }

        let (startPoint, endPoint) = dragEndpoints(
            sourceFrame: sourceFrames[sourceIndex],
            targetFrame: targetFrames[targetIndex],
            sourceIndex: sourceIndex,
            targetIndex: targetIndex,
            sameDisplay: sameDisplay,
            appendAfterTarget: after,
            targetStripBounds: targetStripBounds
        )

        performThumbnailDrag(from: startPoint, to: endPoint)

        for _ in 0..<25 {
            if let latestSource = displaySnapshot(for: sourceDisplayID),
               latestSource.orderedSpaceIDs == expectedSourceOrder {
                if sameDisplay {
                    return true
                }
                if let expectedDest = expectedDestinationOrder,
                   let latestDest = displaySnapshot(for: targetDisplayID),
                   latestDest.orderedSpaceIDs == expectedDest {
                    return true
                }
            }
            usleep(40_000)
        }
        return false
    }

    /// Fallback Space switch via Mission Control `AXPress` when native Mission
    /// Control keyboard shortcuts are disabled in System Settings.
    nonisolated static func switchToSpace(
        _ targetSpaceID: UInt64,
        on displayID: CGDirectDisplayID
    ) -> Bool {
        guard targetSpaceID != 0,
              CGDisplayIsActive(displayID) != 0,
              AccessibilityTrust.isTrustedForAllApplications(),
              let before = displaySnapshot(for: displayID),
              before.orderedSpaceIDs.contains(targetSpaceID) else { return false }

        if before.currentSpaceID == targetSpaceID { return true }

        let displayBounds = CGDisplayBounds(displayID)
        let savedPointer = CGEvent(source: nil)?.location
        let wasAlreadyOpen = isMissionControlOpen()

        guard openMissionControlIfNeeded(targetDisplayBounds: displayBounds) else { return false }
        defer {
            if let savedPointer { CGWarpMouseCursorPosition(savedPointer) }
        }

        guard let latest = displaySnapshot(for: displayID),
              let mcDisplay = missionControlDisplayElement(for: displayBounds),
              let list = findElement(in: mcDisplay, identifier: "mc.spaces.list"),
              let buttons = axAttribute(list, kAXChildrenAttribute) as? [AXUIElement],
              let targetIndex = spaceButtonIndex(
                  for: targetSpaceID,
                  in: latest.orderedSpaceIDs,
                  buttonCount: buttons.count
              ) else {
            if !wasAlreadyOpen {
                closeMissionControl(displayID: displayID, preferredExitSpaceID: before.currentSpaceID)
            }
            return false
        }

        let status = AXUIElementPerformAction(buttons[targetIndex], kAXPressAction as CFString)
        guard status == .success else {
            if !wasAlreadyOpen {
                closeMissionControl(displayID: displayID, preferredExitSpaceID: before.currentSpaceID)
            }
            return false
        }

        for _ in 0..<35 {
            usleep(40_000)
            if !isMissionControlOpen(),
               displaySnapshot(for: displayID)?.currentSpaceID == targetSpaceID {
                return true
            }
        }
        return displaySnapshot(for: displayID)?.currentSpaceID == targetSpaceID
    }

    // MARK: - Mission Control Lifecycle

    nonisolated private static func isMissionControlOpen() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windows.contains {
            ($0[kCGWindowOwnerName as String] as? String) == "WindowManager"
                && ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 14
        }
    }

    nonisolated private static func openMissionControlIfNeeded(targetDisplayBounds: CGRect) -> Bool {
        if !isMissionControlOpen() {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-a", "Mission Control"]
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                return false
            }
        }

        for _ in 0..<50 {
            if isMissionControlOpen(),
               let mcDisplay = missionControlDisplayElement(for: targetDisplayBounds),
               findElement(in: mcDisplay, identifier: "mc.spaces.list") != nil {
                usleep(120_000)
                return true
            }
            usleep(30_000)
        }
        return false
    }

    nonisolated private static func closeMissionControl(
        displayID: CGDirectDisplayID,
        preferredExitSpaceID: UInt64
    ) {
        guard isMissionControlOpen() else { return }

        let displayBounds = CGDisplayBounds(displayID)
        if let snap = displaySnapshot(for: displayID),
           let mcDisplay = missionControlDisplayElement(for: displayBounds),
           let list = findElement(in: mcDisplay, identifier: "mc.spaces.list"),
           let buttons = axAttribute(list, kAXChildrenAttribute) as? [AXUIElement],
           let idx = spaceButtonIndex(
               for: preferredExitSpaceID,
               in: snap.orderedSpaceIDs,
               buttonCount: buttons.count
           ) ?? spaceButtonIndex(
               for: snap.currentSpaceID,
               in: snap.orderedSpaceIDs,
               buttonCount: buttons.count
           ) {
            _ = AXUIElementPerformAction(buttons[idx], kAXPressAction as CFString)
            for _ in 0..<25 {
                usleep(30_000)
                if !isMissionControlOpen() { return }
            }
        }

        // Fallback if AXPress did not dismiss Mission Control.
        let source = CGEventSource(stateID: .combinedSessionState)
        if let down = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: true) {
            down.flags = []
            down.post(tap: .cgSessionEventTap)
        }
        usleep(25_000)
        if let up = CGEvent(keyboardEventSource: source, virtualKey: 53, keyDown: false) {
            up.flags = []
            up.post(tap: .cgSessionEventTap)
        }
        for _ in 0..<25 {
            usleep(30_000)
            if !isMissionControlOpen() { return }
        }
    }

    nonisolated private static func expandSpacesStrip(in mcDisplay: AXUIElement) -> Bool {
        guard let list = findElement(in: mcDisplay, identifier: "mc.spaces.list"),
              let initialFrame = axFrame(list),
              initialFrame.width > 0, initialFrame.height > 0 else { return false }

        if initialFrame.height >= 110 {
            return true
        }

        let hoverPoint = CGPoint(
            x: initialFrame.midX,
            y: min(initialFrame.maxY - 10, initialFrame.minY + 50)
        )
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: hoverPoint, mouseButton: .left) {
            move.flags = []
            move.post(tap: .cghidEventTap)
        }

        for _ in 0..<24 {
            usleep(30_000)
            if let current = axFrame(list), current.height >= 110 {
                usleep(140_000)
                return true
            }
        }
        return (axFrame(list)?.height ?? 0) >= 110
    }

    /// Reads Space thumbnail frames once their animation has settled.
    nonisolated private static func settledButtonFrames(in spacesList: AXUIElement) -> [CGRect]? {
        var previous: [CGRect]?
        for _ in 0..<10 {
            guard let buttons = axAttribute(spacesList, kAXChildrenAttribute) as? [AXUIElement],
                  !buttons.isEmpty else { return nil }
            let frames = buttons.compactMap { axFrame($0) }
            guard frames.count == buttons.count else { return nil }
            if let prev = previous, prev.count == frames.count {
                let settled = zip(prev, frames).allSatisfy {
                    abs($0.origin.x - $1.origin.x) < 1 && abs($0.origin.y - $1.origin.y) < 1
                }
                if settled { return frames }
            }
            previous = frames
            usleep(50_000)
        }
        return previous
    }

    nonisolated private static func performThumbnailDrag(from start: CGPoint, to end: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0

        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) {
            move.flags = []
            move.post(tap: .cghidEventTap)
        }
        usleep(60_000)

        if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
            down.flags = []
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
        }
        usleep(110_000)

        let steps = 18
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let point = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
                drag.flags = []
                drag.setIntegerValueField(.mouseEventClickState, value: 1)
                drag.post(tap: .cghidEventTap)
            }
            usleep(12_000)
        }

        // Brief settle pause at the drop location so Mission Control opens the slot.
        usleep(180_000)

        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.flags = []
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }
        usleep(220_000)
    }

    // MARK: - Accessibility & SkyLight Helpers

    nonisolated private static func missionControlDisplayElement(for displayBounds: CGRect) -> AXUIElement? {
        let bundleIDs = ["com.apple.WindowManager", "com.apple.dock"]
        var candidates: [(element: AXUIElement, frame: CGRect)] = []
        for bundleID in bundleIDs {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for app in apps {
                let root = AXUIElementCreateApplication(app.processIdentifier)
                guard let children = axAttribute(root, kAXChildrenAttribute) as? [AXUIElement] else { continue }
                for child in children {
                    let identifier = axAttribute(child, kAXIdentifierAttribute) as? String
                    if identifier == "mc.display", let frame = axFrame(child) {
                        candidates.append((child, frame))
                    } else if identifier == "mc" {
                        for grandChild in (axAttribute(child, kAXChildrenAttribute) as? [AXUIElement] ?? []) {
                            if (axAttribute(grandChild, kAXIdentifierAttribute) as? String) == "mc.display",
                               let frame = axFrame(grandChild) {
                                candidates.append((grandChild, frame))
                            }
                        }
                    }
                }
            }
            if !candidates.isEmpty { break }
        }
        return matchingDisplayElement(in: candidates, for: displayBounds)
    }

    nonisolated private static func findElement(
        in root: AXUIElement,
        identifier targetIdentifier: String,
        depth: Int = 0
    ) -> AXUIElement? {
        guard depth <= 6 else { return nil }
        if (axAttribute(root, kAXIdentifierAttribute) as? String) == targetIdentifier {
            return root
        }
        guard let children = axAttribute(root, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findElement(in: child, identifier: targetIdentifier, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    nonisolated private static func axAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    nonisolated private static func axActions(_ element: AXUIElement) -> [String] {
        AXUIElementSetMessagingTimeout(element, 0.2)
        var actions: CFArray?
        guard AXUIElementCopyActionNames(element, &actions) == .success,
              let names = actions as? [String] else {
            return []
        }
        return names
    }

    nonisolated private static func axFrame(_ element: AXUIElement) -> CGRect? {
        guard let p = axAttribute(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = axAttribute(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else {
            return nil
        }
        return CGRect(origin: point, size: size)
    }

    private nonisolated final class SkyLightSpaceReader: @unchecked Sendable {
        typealias MainConnectionFn = @convention(c) () -> Int32
        typealias CopySpacesFn = @convention(c) (Int32) -> Unmanaged<CFArray>?

        static let shared = SkyLightSpaceReader()
        let mainConnection: MainConnectionFn?
        let copyManagedSpaces: CopySpacesFn?

        private init() {
            guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY | RTLD_LOCAL),
                  let mainSym = dlsym(handle, "SLSMainConnectionID"),
                  let copySym = dlsym(handle, "SLSCopyManagedDisplaySpaces") else {
                mainConnection = nil
                copyManagedSpaces = nil
                return
            }
            mainConnection = unsafeBitCast(mainSym, to: MainConnectionFn.self)
            copyManagedSpaces = unsafeBitCast(copySym, to: CopySpacesFn.self)
        }
    }

    nonisolated private static func displaySnapshot(for displayID: CGDirectDisplayID) -> ManagedDisplaySnapshot? {
        guard let mainConnection = SkyLightSpaceReader.shared.mainConnection,
              let copyManaged = SkyLightSpaceReader.shared.copyManagedSpaces,
              let displays = copyManaged(mainConnection())?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }

        let expectedUUID: String?
        if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() {
            expectedUUID = CFUUIDCreateString(nil, uuid) as String?
        } else {
            expectedUUID = nil
        }
        let spansDisplays = (CFPreferencesCopyAppValue("spans-displays" as CFString, "com.apple.spaces" as CFString) as? NSNumber)?.boolValue ?? false
        let separateSpaces = !spansDisplays

        for display in displays {
            guard let identifier = display["Display Identifier"] as? String else { continue }
            let matches = (expectedUUID != nil && identifier.caseInsensitiveCompare(expectedUUID!) == .orderedSame)
                || (!separateSpaces && identifier == "Main")
                || (displays.count == 1)
            guard matches else { continue }

            let currentDict = display["Current Space"] as? [String: Any]
            let currentID = ((currentDict?["id64"] as? NSNumber) ?? (currentDict?["ManagedSpaceID"] as? NSNumber))?.uint64Value ?? 0
            var ordered: [UInt64] = []
            var regulars: [UInt64] = []
            for space in display["Spaces"] as? [[String: Any]] ?? [] {
                guard let type = (space["type"] as? NSNumber)?.intValue,
                      type == 0 || type == 4,
                      let sid = ((space["id64"] as? NSNumber) ?? (space["ManagedSpaceID"] as? NSNumber))?.uint64Value else {
                    continue
                }
                ordered.append(sid)
                if type == 0 { regulars.append(sid) }
            }
            return ManagedDisplaySnapshot(
                displayIdentifier: identifier,
                currentSpaceID: currentID,
                orderedSpaceIDs: ordered,
                regularDesktopIDs: regulars
            )
        }
        return nil
    }
}
