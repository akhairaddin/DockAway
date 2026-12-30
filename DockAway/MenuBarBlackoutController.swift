import AppKit
import CryptoKit
import SwiftUI

enum MenuBarBlackoutDockEdge {
    case bottom, left, right
}

/// A display's frame and the area apps can fill below its menu bar and beside
/// the Dock, in global display coordinates.
struct MenuBarBlackoutDisplay: Equatable {
    let id: CGDirectDisplayID
    let frame: CGRect
    let usableFrame: CGRect

    /// Zero when the display has no menu bar, or it hides automatically.
    var menuBarHeight: CGFloat { max(0, usableFrame.minY - frame.minY) }
}

/// One filling window's cut-out opening inside the black frame, in view or
/// screen coordinates (origin at the bottom left).
struct MenuBarBlackoutOpening: Equatable {
    let rect: CGRect
    let radius: CGFloat
}

enum MenuBarBlackoutDecision {
    /// Windows within this of the usable area's edges still fill it.
    static let tolerance: CGFloat = 2

    /// Maximum interior gap between adjacent tiled windows (such as odd-pixel
    /// splits or hairline manual placement) that still counts as filling the
    /// display together. Outer display edges still use `tolerance`.
    static let seamTolerance: CGFloat = 4

    /// The wallpaper copy's black corners sit behind the window, so corners a
    /// little rounder than the window's fill the whole gap by its rounded
    /// corners even where the window's own curve is slightly different.
    static let cornerRoundingAllowance: CGFloat = 4

    /// How thick the black is down each side of a filling window, like a thin
    /// picture frame joined to the black menu bar.
    static let sideFrame: CGFloat = 0.5

    /// How far the black reaches over the window's top edge. macOS lights the
    /// outer line of a window's border there with a warm highlight, uneven
    /// around the corners, which looks jagged on black; the frame draws its
    /// own thin gray border around the opening instead.
    static let topCover: CGFloat = 0.5

    /// The part of a filling window that shows inside the black frame, in
    /// screen coordinates: its full height up to just under the menu bar,
    /// less the frame's sides. Its corners are rounded like the window's.
    static func frameOpening(window: CGRect, menuBarBottom: CGFloat) -> CGRect {
        let top = min(window.maxY, menuBarBottom) - topCover
        return CGRect(x: window.minX + sideFrame, y: window.minY,
                      width: max(0, window.width - 2 * sideFrame), height: max(0, top - window.minY))
    }

    /// Cut-out openings for one or more filling windows inside `frameArea`.
    /// Single-window frames delegate to `frameOpening(window:menuBarBottom:)`;
    /// multi-window tiled frames inset only outer edges and trim top edges
    /// reaching the menu bar so interior seams stay flush.
    static func frameOpenings(
        windows: [(frame: CGRect, radius: CGFloat)],
        frameArea: CGRect,
        menuBarBottom: CGFloat
    ) -> [MenuBarBlackoutOpening] {
        guard !windows.isEmpty else { return [] }
        if windows.count == 1 {
            return [MenuBarBlackoutOpening(
                rect: frameOpening(window: windows[0].frame, menuBarBottom: menuBarBottom),
                radius: windows[0].radius
            )]
        }
        let topEdge = min(frameArea.maxY, menuBarBottom)
        return windows.map { window, radius in
            let minX = window.minX <= frameArea.minX + tolerance ? max(window.minX, frameArea.minX) + sideFrame : window.minX
            let maxX = window.maxX >= frameArea.maxX - tolerance ? min(window.maxX, frameArea.maxX) - sideFrame : window.maxX
            let maxY = window.maxY >= topEdge - tolerance ? min(window.maxY, topEdge) - topCover : window.maxY
            let minY = window.minY
            let rect = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
            return MenuBarBlackoutOpening(rect: rect, radius: radius)
        }
    }

    /// Displays whose usable area one or more ordinary windows fill (including
    /// side-by-side or gridded tiled windows). A window reaching into the menu
    /// bar is in native full screen, where macOS hides the menu bar itself, so
    /// it doesn't count. On a display with a camera notch, a full-screen window
    /// sits below the notch like a filling window does, so the controller also
    /// steps aside on a full-screen desktop.
    static func filledDisplays(_ displays: [MenuBarBlackoutDisplay], windows: [MenuBarBlackoutWindow],
                               excluding ownPID: pid_t) -> Set<CGDirectDisplayID> {
        Set(fillingWindowGroups(displays, windows: windows, excluding: ownPID).keys)
    }

    /// The frontmost filling window on each display, from a front-to-back list.
    static func fillingWindows(_ displays: [MenuBarBlackoutDisplay], windows: [MenuBarBlackoutWindow],
                               excluding ownPID: pid_t) -> [CGDirectDisplayID: MenuBarBlackoutWindow] {
        fillingWindowGroups(displays, windows: windows, excluding: ownPID).compactMapValues(\.first)
    }

    /// The front-to-back group of ordinary windows filling each display's
    /// usable area (a single window when one fills the screen, or the visible
    /// tiled windows covering it together).
    static func fillingWindowGroups(_ displays: [MenuBarBlackoutDisplay], windows: [MenuBarBlackoutWindow],
                                    excluding ownPID: pid_t) -> [CGDirectDisplayID: [MenuBarBlackoutWindow]] {
        var filling: [CGDirectDisplayID: [MenuBarBlackoutWindow]] = [:]
        for display in displays where display.menuBarHeight > 0 {
            if let group = fillingGroup(for: display.usableFrame, windows: windows, excluding: ownPID) {
                filling[display.id] = group
            }
        }
        return filling
    }

    private static func fillingGroup(for usable: CGRect, windows: [MenuBarBlackoutWindow],
                                     excluding ownPID: pid_t) -> [MenuBarBlackoutWindow]? {
        guard usable.width > 0, usable.height > 0 else { return nil }
        let ordinary = windows.filter { $0.layer == 0 && $0.alpha > 0 && $0.ownerPID != ownPID }
        // Fast path: preserve exact single-window priority.
        if let single = ordinary.first(where: { window in
            abs(window.bounds.minY - usable.minY) <= tolerance
                && window.bounds.minX <= usable.minX + tolerance
                && window.bounds.maxX >= usable.maxX - tolerance
                && window.bounds.maxY >= usable.maxY - tolerance
        }) {
            return [single]
        }

        let minTileWidth = min(100, usable.width * 0.15)
        let minTileHeight = min(100, usable.height * 0.15)
        let seamAllowance = min(tolerance, seamTolerance / 2)
        var candidates: [(window: MenuBarBlackoutWindow, cov: CGRect)] = []
        candidates.reserveCapacity(ordinary.count)
        for window in ordinary {
            guard window.bounds.minY >= usable.minY - tolerance else { continue }
            let clipped = window.bounds.intersection(usable)
            guard !clipped.isNull, clipped.width >= minTileWidth, clipped.height >= minTileHeight else { continue }
            let minX = window.bounds.minX <= usable.minX + tolerance ? usable.minX : max(usable.minX, window.bounds.minX - seamAllowance)
            let maxX = window.bounds.maxX >= usable.maxX - tolerance ? usable.maxX : min(usable.maxX, window.bounds.maxX + seamAllowance)
            let minY = window.bounds.minY <= usable.minY + tolerance ? usable.minY : max(usable.minY, window.bounds.minY - seamAllowance)
            let maxY = window.bounds.maxY >= usable.maxY - tolerance ? usable.maxY : min(usable.maxY, window.bounds.maxY + seamAllowance)
            guard maxX > minX, maxY > minY else { continue }
            candidates.append((window, CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)))
        }
        guard candidates.count >= 2 else { return nil }

        // Quick reject by union bounds and total area.
        var unionRect = candidates[0].cov
        var totalArea: CGFloat = 0
        for candidate in candidates {
            unionRect = unionRect.union(candidate.cov)
            totalArea += candidate.cov.width * candidate.cov.height
        }
        guard unionRect.minX <= usable.minX + 0.01,
              unionRect.maxX >= usable.maxX - 0.01,
              unionRect.minY <= usable.minY + 0.01,
              unionRect.maxY >= usable.maxY - 0.01,
              totalArea >= usable.width * usable.height - 1 else { return nil }

        let eps: CGFloat = 1e-3
        func dedupSorted(_ values: [CGFloat], min minVal: CGFloat, max maxVal: CGFloat) -> [CGFloat] {
            let sorted = values.map { Swift.min(maxVal, Swift.max(minVal, $0)) }.sorted()
            var result: [CGFloat] = []
            for value in sorted {
                if let last = result.last, value - last <= eps { continue }
                result.append(value)
            }
            if let last = result.last, abs(last - maxVal) > eps {
                result.append(maxVal)
            } else if !result.isEmpty {
                result[result.count - 1] = maxVal
            }
            return result
        }

        var rawXs: [CGFloat] = [usable.minX, usable.maxX]
        var rawYs: [CGFloat] = [usable.minY, usable.maxY]
        rawXs.reserveCapacity(candidates.count * 2 + 2)
        rawYs.reserveCapacity(candidates.count * 2 + 2)
        for candidate in candidates {
            rawXs.append(candidate.cov.minX)
            rawXs.append(candidate.cov.maxX)
            rawYs.append(candidate.cov.minY)
            rawYs.append(candidate.cov.maxY)
        }
        let xs = dedupSorted(rawXs, min: usable.minX, max: usable.maxX)
        let ys = dedupSorted(rawYs, min: usable.minY, max: usable.maxY)
        let cols = xs.count - 1
        let rows = ys.count - 1
        guard cols > 0, rows > 0 else { return nil }

        var covered = Array(repeating: false, count: cols * rows)
        var remaining = cols * rows
        var selected: [(window: MenuBarBlackoutWindow, cov: CGRect)] = []
        for candidate in candidates {
            let cov = candidate.cov
            var claimedAny = false
            for iy in 0..<rows {
                let midY = (ys[iy] + ys[iy + 1]) / 2
                guard midY >= cov.minY && midY <= cov.maxY else { continue }
                let rowOffset = iy * cols
                for ix in 0..<cols {
                    let index = rowOffset + ix
                    if covered[index] { continue }
                    let midX = (xs[ix] + xs[ix + 1]) / 2
                    guard midX >= cov.minX && midX <= cov.maxX else { continue }
                    covered[index] = true
                    remaining -= 1
                    claimedAny = true
                }
            }
            if claimedAny { selected.append(candidate) }
            if remaining == 0 { break }
        }
        guard remaining == 0 else { return nil }

        // Drop any window completely contained inside a single other selected
        // window (such as a small floating panel inside one tile), while
        // keeping front windows that straddle a seam between two tiles.
        let pruned = selected.enumerated().compactMap { index, item -> MenuBarBlackoutWindow? in
            let inner = item.cov
            let containedInSingleOther = selected.enumerated().contains { otherIndex, other in
                otherIndex != index
                    && other.cov.minX <= inner.minX + eps
                    && other.cov.maxX >= inner.maxX - eps
                    && other.cov.minY <= inner.minY + eps
                    && other.cov.maxY >= inner.maxY - eps
            }
            return containedInSingleOther ? nil : item.window
        }
        return pruned.isEmpty ? selected.map(\.window) : pruned
    }

    /// Displays a window covers completely, menu bar and all, in front of any
    /// window or tiled group filling the space below the menu bar, such as a
    /// video player's full screen that stays on the desktop. The black steps
    /// aside there rather than frame the window behind it.
    static func coveredDisplays(_ displays: [MenuBarBlackoutDisplay], windows: [MenuBarBlackoutWindow],
                                excluding ownPID: pid_t) -> Set<CGDirectDisplayID> {
        var covered = Set<CGDirectDisplayID>()
        for display in displays {
            var frontCandidates: [MenuBarBlackoutWindow] = []
            for window in windows where window.layer == 0 && window.alpha > 0 && window.ownerPID != ownPID
                && window.bounds.intersects(display.frame) {
                let bounds = window.bounds
                if bounds.minX <= display.frame.minX + tolerance && bounds.minY <= display.frame.minY + tolerance
                    && bounds.maxX >= display.frame.maxX - tolerance && bounds.maxY >= display.frame.maxY - tolerance {
                    if fillingGroup(for: display.usableFrame, windows: frontCandidates, excluding: ownPID) == nil {
                        covered.insert(display.id)
                    }
                    break
                }
                frontCandidates.append(window)
            }
        }
        return covered
    }

    /// The display as it may be on another desktop, where the Dock might be
    /// showing or hidden: a window sized to sit beside a showing Dock still
    /// fills it.
    static func allowingForDock(_ display: MenuBarBlackoutDisplay, on edge: MenuBarBlackoutDockEdge,
                                size: CGFloat) -> MenuBarBlackoutDisplay {
        let top = display.usableFrame.minY
        var area = CGRect(x: display.frame.minX, y: top, width: display.frame.width,
                          height: display.frame.maxY - top)
        switch edge {
        case .bottom: area.size.height -= size
        case .left: area.origin.x += size; area.size.width -= size
        case .right: area.size.width -= size
        }
        return MenuBarBlackoutDisplay(id: display.id, frame: display.frame, usableFrame: area)
    }

    /// Where the desktop draws a wallpaper image for its scaling options, in a
    /// canvas of the screen's pixel size.
    nonisolated static func wallpaperRect(imageSize: CGSize, canvas: CGSize, scaling: NSImageScaling,
                                          allowClipping: Bool) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return CGRect(origin: .zero, size: canvas) }
        let size: CGSize
        switch scaling {
        case .scaleAxesIndependently:
            size = canvas
        case .scaleNone:
            size = imageSize
        case .scaleProportionallyDown:
            let fit = min(1, canvas.width / imageSize.width, canvas.height / imageSize.height)
            size = CGSize(width: imageSize.width * fit, height: imageSize.height * fit)
        default:
            // Fill Screen clips the image to cover the screen; Fit to Screen shows it whole.
            let widthScale = canvas.width / imageSize.width, heightScale = canvas.height / imageSize.height
            let scale = allowClipping ? max(widthScale, heightScale) : min(widthScale, heightScale)
            size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        }
        return CGRect(x: (canvas.width - size.width) / 2, y: (canvas.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// Where a window filling the screen covers a wallpaper copy, in its pixels
    /// (origin at the bottom left): everything below the menu bar band. The
    /// bottom reaches well below the image, so only the top corners round.
    nonisolated static func wallpaperWindowRect(canvas: CGSize, bandHeight: Int) -> CGRect {
        let top = canvas.height - CGFloat(bandHeight)
        return CGRect(x: 0, y: -canvas.height, width: canvas.width, height: top + canvas.height)
    }

    /// The squares beside that window's top corners in a wallpaper copy, each
    /// big enough for a smooth corner of this radius in pixels.
    nonisolated static func wallpaperCornerRects(canvas: CGSize, bandHeight: Int, radius: CGFloat) -> [CGRect] {
        guard radius > 0 else { return [] }
        let side = ceil(radius * 1.6) + 1
        let top = canvas.height - CGFloat(bandHeight)
        return [CGRect(x: 0, y: top - side, width: side, height: side),
                CGRect(x: canvas.width - side, y: top - side, width: side, height: side)]
    }

    /// macOS picks the menu bar's text color from the wallpaper behind it. A
    /// top band this dark already gets white text, so the wallpaper can stay.
    nonisolated static let darkBandLuminance = 0.3

    /// Whether macOS is reporting its stand-in still rather than the wallpaper
    /// itself, as it does while the desktop shows an aerial or anything else
    /// that isn't a picture file. A banded copy of it would replace the real
    /// wallpaper, and putting it back would set the stand-in for good.
    nonisolated static func isStandInWallpaper(_ path: String) -> Bool {
        path == "/System/Library/CoreServices/DefaultDesktop.heic"
            || path.hasPrefix("/System/Library/Wallpapers/.default/")
    }

    /// Where macOS asks before any app opens a file there: Desktop, Documents
    /// or Downloads in the home folder, iCloud Drive, or a removable or network
    /// disk. Nil elsewhere.
    nonisolated static func askingLocation(of path: String, home: String, volumeIsRemovable: Bool = false,
                                           volumeIsNetwork: Bool = false) -> MenuBarBlackoutAskingLocation? {
        for location in [MenuBarBlackoutAskingLocation.desktop, .documents, .downloads, .iCloudDrive] {
            guard let folder = location.homeFolder else { continue }
            let prefix = (home as NSString).appendingPathComponent(folder) + "/"
            if path.hasPrefix(prefix), path.count > prefix.count { return location }
        }
        guard path.hasPrefix("/Volumes/") else { return nil }
        if volumeIsNetwork { return .networkVolumes }
        return volumeIsRemovable ? .removableVolumes : nil
    }

    /// The app whose private folder holds a file: the folder's name under
    /// ~/Library/Containers, which is the app's bundle identifier, or under
    /// ~/Library/Group Containers. Nil anywhere else.
    nonisolated static func appFolderIdentifier(of path: String, home: String) -> String? {
        let library = (home as NSString).appendingPathComponent("Library")
        for folder in ["Containers", "Group Containers"] {
            let prefix = (library as NSString).appendingPathComponent(folder) + "/"
            guard path.hasPrefix(prefix),
                  let identifier = path.dropFirst(prefix.count).split(separator: "/").first,
                  path.count > prefix.count + identifier.count else { continue }
            return String(identifier)
        }
        return nil
    }

    /// How long to wait before swapping to a banded wallpaper copy so its
    /// full-width black top band does not cut an opening bar sweep short.
    nonisolated static func bandSwapDelay(
        allowDefer: Bool,
        reduceMotion: Bool,
        overlayShown: Bool,
        overlayWaitingToHide: Bool,
        remainingBarCoverDelay: TimeInterval,
        wipeInDuration: TimeInterval
    ) -> TimeInterval {
        guard allowDefer, !reduceMotion else { return 0 }
        if overlayShown { return max(0, remainingBarCoverDelay) }
        if overlayWaitingToHide { return 0 }
        return max(0, wipeInDuration)
    }

    /// How long a display must stay without a filling window before the black
    /// menu bar starts hiding. Arriving on a desktop keeps a longer grace in
    /// case macOS takes a moment to report the new desktop's windows.
    nonisolated static func unfilledGraceDelay(settledDesktop: Bool) -> TimeInterval {
        settledDesktop ? 0.4 : 0.1
    }

    /// Longest wait after starting a wallpaper restore before starting the close
    /// sweep when macOS doesn't flip the menu bar's text color first (such as in
    /// Dark Mode). Animated closes already keep the menu bar fully covered for
    /// their opening overhang while the restored wallpaper finishes applying.
    nonisolated static func wallpaperRestoreWait(hasNotch: Bool, reduceMotion: Bool) -> TimeInterval {
        if reduceMotion { return 0.5 }
        return hasNotch ? 0.3 : 0.4
    }
}

/// A place macOS asks about before an app opens a file there, by its
/// setting in Privacy & Security, Files & Folders.
enum MenuBarBlackoutAskingLocation: String, CaseIterable, Equatable, Sendable {
    case desktop = "Desktop Folder"
    case documents = "Documents Folder"
    case downloads = "Downloads Folder"
    case iCloudDrive = "iCloud Drive"
    case removableVolumes = "Removable Volumes"
    case networkVolumes = "Network Volumes"

    /// Its setting's name in Files & Folders.
    var settingName: String { rawValue }

    /// Its folder in the home folder, for those that are one.
    var homeFolder: String? {
        switch self {
        case .desktop: "Desktop"
        case .documents: "Documents"
        case .downloads: "Downloads"
        case .iCloudDrive: "Library/Mobile Documents"
        case .removableVolumes, .networkVolumes: nil
        }
    }

    /// Where the wallpaper is, to follow "Your wallpaper is".
    var whereItIs: String {
        switch self {
        case .desktop: "in your Desktop folder"
        case .documents: "in your Documents folder"
        case .downloads: "in your Downloads folder"
        case .iCloudDrive: "in iCloud Drive"
        case .removableVolumes: "on a removable disk"
        case .networkVolumes: "on a network disk"
        }
    }

    /// What macOS asks about, to follow "when macOS asks about".
    var whatMacOSAsksAbout: String {
        switch self {
        case .desktop: "your Desktop folder"
        case .documents: "your Documents folder"
        case .downloads: "your Downloads folder"
        case .iCloudDrive: "iCloud Drive"
        case .removableVolumes: "removable disks"
        case .networkVolumes: "network disks"
        }
    }
}

/// A wallpaper DockAway can't read yet: one in another app's private folder,
/// which needs Full Disk Access, or one in a place macOS asks about, such as
/// Downloads.
struct MenuBarBlackoutBlockedWallpaper: Equatable {
    /// The app that keeps it in its private folder, when that's known.
    let appName: String?
    /// That folder's name, or nil if it's in another place macOS protects.
    let appFolder: String?
    /// Where it is, when that's a place macOS asks about.
    var askingLocation: MenuBarBlackoutAskingLocation? = nil
    /// macOS hasn't asked about that place yet. DockAway explains first,
    /// then lets macOS ask.
    var awaitingPermission = false

    var isInAppFolder: Bool { appFolder != nil }
}

/// Extras: blacks out the menu bar while a window fills the screen.
///
/// Black over the menu bar, and in a thin frame down the sides of the window,
/// gives the look right away. macOS picks
/// the menu bar's text color from the wallpaper image itself, so on a lighter
/// wallpaper the desktop briefly uses a copy with a black band at the top,
/// which turns the text white. The original wallpaper comes back as soon as
/// no window fills the screen, the option is turned off, or DockAway quits,
/// and on the next launch if DockAway was interrupted.
@MainActor
final class MenuBarBlackoutController {
    static let preferenceKey = "blackMenuBarWhenScreenFilled"
    private static let swapsKey = "menuBarBlackoutWallpaperSwaps"
    private static let fastPollReason = "menuBarBlackout-transition"
    /// Safety backstop for detecting external wallpaper changes on a filled
    /// display. Normal changes trigger on fill transitions, Space changes,
    /// display changes, and wake instead of polling wallpaper XPC every 2 s.
    private static let wallpaperCheckInterval: TimeInterval = 60
    private static let maximumSwapRecords = 16

    /// A wallpaper DockAway replaced with a banded copy, so it can be put back.
    private struct Swap: Codable {
        let originalPath: String
        /// The same picture without the band, in case the original file is gone.
        let plainCopyPath: String
        let scaling: Int
        let allowClipping: Bool
        let fillColor: [Double]?
        let created: Date

        var options: [NSWorkspace.DesktopImageOptionKey: Any] {
            var options: [NSWorkspace.DesktopImageOptionKey: Any] = [
                .imageScaling: scaling, .allowClipping: allowClipping
            ]
            if let fillColor, fillColor.count == 4 {
                options[.fillColor] = NSColor(srgbRed: fillColor[0], green: fillColor[1],
                                              blue: fillColor[2], alpha: fillColor[3])
            }
            return options
        }
    }

    /// True while DockAway's menu bar should stay as it is, such as in Mission Control.
    var isSuspended: () -> Bool = { false }
    /// Whether the menu bar on a display shows white text right now, when known.
    var menuBarTextIsWhite: (CGDirectDisplayID) -> Bool? = { _ in nil }
    /// The desktop a display shows, to remember which desktops have a filling window.
    var currentSpaceID: (CGDirectDisplayID) -> UInt64? = { _ in nil }
    /// Whether a display shows an app's full-screen desktop rather than an ordinary one.
    var currentDesktopIsFullscreen: (CGDirectDisplayID) -> Bool = { _ in false }
    /// Puts the black back on every desktop before it shows. macOS takes it
    /// off all but one if it's hidden when a full-screen desktop closes.
    var restoreToEveryDesktop: (NSWindow) -> Void = { _ in }
    /// True while DockAway itself is moving between desktops.
    var isSwitchingDesktops: () -> Bool = { false }
    /// The desktops either side of a display's current one, to look ahead
    /// during a swipe.
    var adjacentDesktops: (CGDirectDisplayID) -> (previous: (id: UInt64, isFullscreen: Bool)?,
                                                  next: (id: UInt64, isFullscreen: Bool)?) = { _ in (nil, nil) }
    /// The ordinary windows on a desktop, including one that isn't showing.
    var windowIDsOnDesktop: (UInt64) -> [CGWindowID]? = { _ in nil }
    /// All windows (including those on non-visible desktops) for swipe lookahead
    /// and unvisited-space emptiness checks.
    var allWindowsProvider: () -> [MenuBarBlackoutWindow] = {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return WindowSnapshotHub.parseWindows(from: list)
    }
    /// Optional test overrides so controller tests never touch real displays or wallpapers.
    var displaysProvider: (() -> [MenuBarBlackoutDisplay])?
    var onScreenWindowsProvider: (() -> [MenuBarBlackoutWindow])?
    var overlayGeometryProvider: ((CGDirectDisplayID) -> (frame: NSRect, visibleFrame: NSRect, notch: CGRect?)?)?
    var wallpaperRestoreHandler: ((CGDirectDisplayID) -> Bool)?
    var wallpaperPrepareHandler: ((CGDirectDisplayID) -> Void)?
    var bandApplyHandler: ((CGDirectDisplayID) -> Bool?)?
    /// A window fills the screen, but the menu bar can't turn black because
    /// macOS won't let DockAway read the wallpaper. Called at each check
    /// while that lasts.
    var wallpaperAccessNeeded: (MenuBarBlackoutBlockedWallpaper) -> Void = { _ in }
    /// The wallpaper is in a place macOS asks about, such as Downloads, and
    /// DockAway hasn't let it ask yet. Called before DockAway opens it, so the
    /// reason can come first, and again at each check until it's answered.
    var wallpaperPermissionNeeded: (MenuBarBlackoutBlockedWallpaper) -> Void = { _ in }

    private(set) var isEnabled = false
    private let windowSnapshotHub: WindowSnapshotHub
    private var snapshotToken: WindowSnapshotHub.SubscriptionToken?
    private var observers: [NSObjectProtocol] = []
    private var overlays: [CGDirectDisplayID: MenuBarBlackoutOverlay] = [:]
    /// Displays whose black is waiting for their put-back wallpaper to show.
    private var fadesAwaitingWallpaper = Set<CGDirectDisplayID>()
    /// Displays waiting for the opening sweep to reach the screen edges before
    /// swapping to the banded wallpaper, so the copy's full-width black band
    /// never appears mid-sweep and cuts the slide-out short.
    private var pendingBandSwaps: [CGDirectDisplayID: DispatchWorkItem] = [:]
    /// One-shot backstop checks after creating and switching to an empty desktop,
    /// in case macOS settles the new desktop's wallpaper slightly after arrival.
    private var postCreationWallpaperRechecks: [CGDirectDisplayID: DispatchWorkItem] = [:]
    /// Whether each desktop had a filling window when it was last showing, so
    /// swiping between filled desktops keeps the black instead of dropping it
    /// while the window list is mid-transition.
    private var spaceFilled: [UInt64: Bool] = [:]
    /// What was last remembered for each display's current desktop.
    private var rememberedFilled: [CGDirectDisplayID: Bool] = [:]
    private var desktopGestureActive = false
    /// After a swipe lands, the window list is unreliable until macOS reports
    /// the new desktop, or until then if the swipe was cancelled instead.
    private var desktopSwitchSettlesAt: TimeInterval = 0
    /// macOS just reported a new desktop: its window list is settled, so the
    /// next check acts on it straight away.
    private var desktopJustChanged = false
    /// Preserves a wallpaper check requested while suspended, switching, or sliding.
    private var pendingWallpaperCheck = false
    /// True once suspension has been observed, so exiting suspension re-checks wallpapers.
    private var wasSuspended = false
    /// The desktop each display showed as the swipe started. macOS keeps
    /// reporting it as current until the swipe's animation ends, so it's no
    /// sign of where the swipe is landing.
    private var swipeStartDesktops: [CGDirectDisplayID: UInt64] = [:]
    /// The menu bar text color last logged, to log only changes.
    private var loggedTextIsWhite: Bool?
    /// The lock screen shows the desktop's wallpaper, so while the screen is
    /// locked, asleep, or switched to another user, the original wallpaper is
    /// back and there's no black.
    private var isAway = false
    private var externallyAway = false
    private var screenLockedNotified = false
    private var displaysAsleep = false
    /// Since when windows from another desktop have been showing, which means
    /// a desktop is sliding in or out.
    private var slidingSince: TimeInterval?
    /// A slide is over in about a second. A window on every desktop can look
    /// like one for good, so after this the desktop counts as settled.
    private static let longestSlide: TimeInterval = 2
    /// Since when the menu bar text has stayed black behind the black.
    private var blackTextSince: [CGDirectDisplayID: TimeInterval] = [:]
    /// How often the wallpaper was put back and banded again on this desktop
    /// to bring the text back to white.
    private var wallpaperRedos: [CGDirectDisplayID: Int] = [:]
    /// Longer than macOS takes to turn the text white after a wallpaper swap.
    private static let blackTextGrace: TimeInterval = 1.5
    /// When each display's black last stopped having a filling window. It stays
    /// until that's lasted a moment, so a brief gap mid-transition can't drop it.
    /// Deadline when an unfilled display may start hiding, and a scheduled
    /// check to catch that moment promptly instead of waiting for the next poll.
    private var unfilledHideAt: [CGDirectDisplayID: TimeInterval] = [:]
    private var pendingHideChecks: [CGDirectDisplayID: DispatchWorkItem] = [:]
    /// macOS reports the new desktop about a second after the fingers lift,
    /// once the swipe's animation finishes; a cancelled swipe reports nothing.
    private static let swipeLandingTimeout: TimeInterval = 1.4
    /// Corner radii the window server reported, by window.
    private var cornerRadii: [CGWindowID: CGFloat] = [:]
    private var filledSince: [CGDirectDisplayID: TimeInterval] = [:]
    private var lastWallpaperCheck: [CGDirectDisplayID: TimeInterval] = [:]
    /// Displays whose wallpaper was swapped while the current window filled it.
    private var swappedWhileFilled = Set<CGDirectDisplayID>()
    /// How often something else put the wallpaper back while still filled.
    private var wallpaperReverts: [CGDirectDisplayID: Int] = [:]
    private var swapsPausedUntil: [CGDirectDisplayID: TimeInterval] = [:]
    /// What each wallpaper needs, by cache key: its copies, or nothing because
    /// it's dark behind the menu bar already, or it can't be copied.
    private var preparedWallpapers: [String: WallpaperCopies] = [:]
    /// Wallpapers whose copies are being made in the background.
    private var preparingWallpapers = Set<String>()
    /// Places DockAway has let macOS ask about, after explaining why.
    private var locationsAllowedToAsk = MenuBarBlackoutController.loadLocationsAllowedToAsk()
    private static let locationsAllowedToAskKey = "menuBarBlackoutWallpaperLocationsAsked"
    /// Places just allowed, so if macOS says no anyway, as it does when it
    /// asked once before, the way to turn it on follows straight away.
    private var locationsJustAllowed = Set<MenuBarBlackoutAskingLocation>()
    /// Places macOS said no to after Continue, until they can be read.
    private var locationsTurnedDown = Set<MenuBarBlackoutAskingLocation>()

    private static func loadLocationsAllowedToAsk() -> Set<MenuBarBlackoutAskingLocation> {
        let defaults = UserDefaults.standard
        if let saved = defaults.stringArray(forKey: locationsAllowedToAskKey) {
            return Set(saved.compactMap(MenuBarBlackoutAskingLocation.init(rawValue:)))
        }
        // Before 2.1.5, the black menu bar opened the wallpaper wherever it
        // was, so with it on, macOS has asked already wherever it would.
        let asked: [MenuBarBlackoutAskingLocation] = defaults.bool(forKey: preferenceKey)
            ? MenuBarBlackoutAskingLocation.allCases : []
        defaults.set(asked.map(\.rawValue), forKey: locationsAllowedToAskKey)
        return Set(asked)
    }
    /// Whether each filled display's menu bar text will be white behind the
    /// black. Without that it stays as it is, rather than black on black.
    private var textWillBeWhite: [CGDirectDisplayID: Bool] = [:]
    private var swaps: [String: Swap] = [:]
    private let workspace = NSWorkspace.shared

    init(windowSnapshotHub: WindowSnapshotHub = .shared) {
        self.windowSnapshotHub = windowSnapshotHub
        if let data = UserDefaults.standard.data(forKey: Self.swapsKey),
           let saved = try? JSONDecoder().decode([String: Swap].self, from: data) {
            swaps = saved
        }
    }

    /// Puts back any wallpaper left banded by an interrupted session, on the
    /// desktops showing now. Later desktops are handled as they appear.
    func recoverPreviousSession() {
        guard !swaps.isEmpty else { return }
        for screen in NSScreen.screens { restoreWallpaper(on: screen) }
        observeSpacesForLeftovers()
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled { start() } else { stop(animated: true) }
    }

    func setSystemAway(_ away: Bool) {
        guard externallyAway != away else { return }
        externallyAway = away
        if away {
            stepAway()
        } else {
            refreshSessionState(force: true)
            if isEnabled && !shouldBeAway {
                subscribeToWindowSnapshots()
                evaluate(checkWallpapers: true)
                windowSnapshotHub.noteActivity(burstDuration: 1.0)
            }
        }
    }

    private func cancelPendingBandSwap(on display: CGDirectDisplayID) {
        pendingBandSwaps.removeValue(forKey: display)?.cancel()
    }

    private func cancelAllPendingBandSwaps() {
        pendingBandSwaps.values.forEach { $0.cancel() }
        pendingBandSwaps.removeAll()
    }

    private func cancelPendingHideCheck(on display: CGDirectDisplayID) {
        pendingHideChecks.removeValue(forKey: display)?.cancel()
    }

    private func cancelAllPendingHideChecks() {
        pendingHideChecks.values.forEach { $0.cancel() }
        pendingHideChecks.removeAll()
    }

    private func cancelPostCreationWallpaperRecheck(on display: CGDirectDisplayID) {
        postCreationWallpaperRechecks.removeValue(forKey: display)?.cancel()
    }

    private func cancelAllPostCreationWallpaperRechecks() {
        postCreationWallpaperRechecks.values.forEach { $0.cancel() }
        postCreationWallpaperRechecks.removeAll()
    }

    var activeOverlayCountForTesting: Int { overlays.count }
    func isOverlayShownForTesting(on display: CGDirectDisplayID) -> Bool {
        overlays[display]?.isShown == true
    }
    var rememberedSpaceFilledForTesting: [UInt64: Bool] { spaceFilled }
    var hasPendingWallpaperCheckForTesting: Bool { pendingWallpaperCheck }
    func evaluateForTesting(checkWallpapers: Bool, windows: [MenuBarBlackoutWindow]) {
        evaluate(checkWallpapers: checkWallpapers, polledWindows: windows)
    }
    func simulateActiveSpaceDidChangeForTesting() {
        handleActiveSpaceDidChange()
    }

    /// Immediately reconciles blackout overlay visibility when Mission Control
    /// or DockAway's desktop-creation automation toggles suspension.
    func refreshSuspensionState() {
        guard isEnabled, !shouldBeAway else { return }
        if isSuspended() {
            wasSuspended = true
            for display in activeDisplays() {
                hideOverlay(on: display.id, animated: false, reason: "Mission Control")
            }
            windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: false)
        } else if wasSuspended {
            windowSnapshotHub.noteActivity(burstDuration: 1.0, immediate: true)
        }
    }

    /// Records a newly created empty desktop so switching into it drops any
    /// lingering overlay immediately and verifies wallpaper restoration once settled.
    func noteEmptyDesktopCreated(
        _ spaceID: UInt64,
        on displayID: CGDirectDisplayID,
        switchingToCreated: Bool,
        recheckDelay: TimeInterval = 0.6
    ) {
        if spaceID != 0 {
            spaceFilled[spaceID] = false
        }
        guard switchingToCreated else { return }
        pendingWallpaperCheck = true
        cancelPendingBandSwap(on: displayID)
        hideOverlay(on: displayID, animated: false, reason: "switching to newly created desktop")
        cancelPostCreationWallpaperRecheck(on: displayID)
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.postCreationWallpaperRechecks.removeValue(forKey: displayID)
                guard self.isEnabled, !self.isAway, !self.shouldBeAway else { return }
                if self.isSuspended() || self.desktopGestureActive || self.isSwitchingDesktops()
                    || ProcessInfo.processInfo.systemUptime < self.desktopSwitchSettlesAt {
                    self.pendingWallpaperCheck = true
                    return
                }
                guard spaceID == 0 || self.currentSpaceID(displayID) == spaceID,
                      self.filledSince[displayID] == nil else { return }
                _ = self.performRestoreWallpaper(on: displayID)
            }
        }
        postCreationWallpaperRechecks[displayID] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, recheckDelay), execute: work)
        if isEnabled && !shouldBeAway && !isSuspended() && !isSwitchingDesktops() {
            windowSnapshotHub.noteActivity(burstDuration: 1.0, immediate: true)
        }
    }

    private func schedulePendingHideCheck(on display: CGDirectDisplayID, after delay: TimeInterval) {
        guard pendingHideChecks[display] == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingHideChecks.removeValue(forKey: display)
                self.windowSnapshotHub.requestRefresh()
            }
        }
        pendingHideChecks[display] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.01, delay + 0.005), execute: work)
    }

    /// Takes the black away and puts back any wallpaper DockAway replaced.
    /// Quitting stops at once; turning the option off fades out.
    func stop(animated: Bool = false) {
        isEnabled = false
        unsubscribeFromWindowSnapshots()
        windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: false)
        cancelAllPendingBandSwaps()
        cancelAllPendingHideChecks()
        cancelAllPostCreationWallpaperRechecks()
        pendingWallpaperCheck = false
        wasSuspended = false
        filledSince.removeAll()
        unfilledHideAt.removeAll()
        lastWallpaperCheck.removeAll()
        swappedWhileFilled.removeAll()
        textWillBeWhite.removeAll()
        rememberedFilled.removeAll()
        desktopSwitchSettlesAt = 0
        if wallpaperRestoreHandler != nil {
            for display in activeDisplays() {
                let restored = performRestoreWallpaper(on: display.id)
                hideOverlay(on: display.id, animated: animated, awaitingWallpaper: restored, reason: "turned off or quitting")
            }
        } else {
            for screen in NSScreen.screens {
                let restored = restoreWallpaper(on: screen)
                if let display = screen.displayID {
                    hideOverlay(on: display, animated: animated, awaitingWallpaper: restored, reason: "turned off or quitting")
                }
            }
        }
        for display in Array(overlays.keys) where !animated {
            hideOverlay(on: display, animated: false, reason: "turned off or quitting")
        }
        removeObservers()
        // Banded copies may remain on desktops that aren't showing.
        if !swaps.isEmpty { observeSpacesForLeftovers() }
    }

    private func handleActiveSpaceDidChange() {
        // Each desktop has its own wallpaper; finding a different one
        // after switching isn't another app changing it back.
        cancelAllPendingBandSwaps()
        cancelAllPendingHideChecks()
        unfilledHideAt.removeAll()
        swappedWhileFilled.removeAll()
        wallpaperReverts.removeAll()
        rememberedFilled.removeAll()
        swipeStartDesktops.removeAll()
        wallpaperRedos.removeAll()
        blackTextSince.removeAll()
        desktopSwitchSettlesAt = 0
        desktopJustChanged = true
        dockAwayDebugLog("Menu bar blackout: desktop changed")
        evaluate(checkWallpapers: true)
        windowSnapshotHub.noteActivity(burstDuration: 1.2)
    }

    private func start() {
        removeObservers()
        let workspaceCenter = workspace.notificationCenter
        observers.append(workspaceCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleActiveSpaceDidChange()
            }
        })
        observers.append(workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification,
                                                     object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.evaluate(checkWallpapers: true)
                self.windowSnapshotHub.noteActivity(burstDuration: 1.2)
            }
        })
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            observers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.windowSnapshotHub.noteActivity(burstDuration: 0.8, immediate: true)
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.evaluate(checkWallpapers: true)
                self.windowSnapshotHub.noteActivity(burstDuration: 1.2)
            }
        })
        observeLockAndSleep()
        if !shouldBeAway {
            subscribeToWindowSnapshots()
        }
        evaluate(checkWallpapers: true)
        windowSnapshotHub.noteActivity(burstDuration: 1.0)
    }

    private func subscribeToWindowSnapshots() {
        guard snapshotToken == nil else { return }
        snapshotToken = windowSnapshotHub.subscribe { [weak self] windows in
            guard let self, self.isEnabled else { return }
            self.evaluate(checkWallpapers: false, polledWindows: windows)
        }
    }

    private func unsubscribeFromWindowSnapshots() {
        if let token = snapshotToken {
            windowSnapshotHub.unsubscribe(token)
            snapshotToken = nil
        }
    }

    private func observeSpacesForLeftovers() {
        guard observers.isEmpty else { return }
        observers.append(workspace.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isEnabled else { return }
                for screen in NSScreen.screens { self.restoreWallpaper(on: screen) }
            }
        })
    }

    private func removeObservers() {
        observers.forEach {
            workspace.notificationCenter.removeObserver($0)
            NotificationCenter.default.removeObserver($0)
            DistributedNotificationCenter.default().removeObserver($0)
        }
        observers.removeAll()
    }

    // MARK: - Lock screen

    private func observeLockAndSleep() {
        let distributed = DistributedNotificationCenter.default()
        for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
            observers.append(distributed.addObserver(forName: Notification.Name(name), object: nil,
                                                     queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.screenLockedNotified = locked
                    self?.refreshSessionState(force: true)
                    self?.evaluate(checkWallpapers: true)
                }
            })
        }
        let workspaceCenter = workspace.notificationCenter
        let sleepChanges: [(Notification.Name, Bool?)] = [
            (NSWorkspace.screensDidSleepNotification, true), (NSWorkspace.screensDidWakeNotification, false),
            (NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false),
            (NSWorkspace.sessionDidResignActiveNotification, nil), (NSWorkspace.sessionDidBecomeActiveNotification, nil)
        ]
        for (name, asleep) in sleepChanges {
            observers.append(workspaceCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let asleep { self.displaysAsleep = asleep }
                    self.refreshSessionState(force: true)
                    self.evaluate(checkWallpapers: true)
                }
            })
        }
    }

    /// Whether the screen is locked, asleep, or switched to another user.
    private var shouldBeAway: Bool {
        externallyAway || screenLockedNotified || displaysAsleep || sessionAway
    }

    /// The lock and session state as the window server last reported it,
    /// refreshed only on lock/sleep/wake/session notifications rather than polled.
    private var sessionAway = false
    private var sessionCheckInFlight = false

    /// Asks the window server in the background when a lock/sleep/session
    /// notification arrives so a busy WindowServer never stalls the main run loop.
    private func refreshSessionState(force: Bool = false) {
        guard force, !sessionCheckInFlight else { return }
        sessionCheckInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            let away = session?["CGSSessionScreenIsLocked"] as? Bool == true
                || session?[kCGSessionOnConsoleKey as String] as? Bool == false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sessionCheckInFlight = false
                    guard away != self.sessionAway else { return }
                    self.sessionAway = away
                    self.evaluate(checkWallpapers: true)
                }
            }
        }
    }

    /// Puts the original wallpapers back and takes the black away at once,
    /// before the lock screen shows them.
    private func stepAway() {
        isAway = true
        unsubscribeFromWindowSnapshots()
        windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: false)
        dockAwayDebugLog("Menu bar blackout: the screen locked or slept")
        cancelAllPendingBandSwaps()
        cancelAllPendingHideChecks()
        cancelAllPostCreationWallpaperRechecks()
        pendingWallpaperCheck = false
        wasSuspended = false
        if wallpaperRestoreHandler != nil {
            for display in activeDisplays() { _ = performRestoreWallpaper(on: display.id) }
        } else {
            for screen in NSScreen.screens { restoreWallpaper(on: screen) }
        }
        for display in Array(overlays.keys) {
            hideOverlay(on: display, animated: false, reason: "the screen locked or slept")
        }
        fadesAwaitingWallpaper.removeAll()
        filledSince.removeAll()
        unfilledHideAt.removeAll()
        lastWallpaperCheck.removeAll()
        swappedWhileFilled.removeAll()
        textWillBeWhite.removeAll()
        rememberedFilled.removeAll()
        blackTextSince.removeAll()
    }

    // MARK: - Filled displays

    /// Trackpad fingers resting or moving: three or more is a desktop swipe.
    func desktopGestureContactsChanged(_ fingers: Int) {
        let active = fingers >= 3
        guard active != desktopGestureActive else { return }
        desktopGestureActive = active
        dockAwayDebugLog("Menu bar blackout: \(active ? "swipe started" : "fingers lifted")")
        if active {
            // macOS pictures the black on the desktop sliding in as the swipe
            // begins, so a sweep caught partway would arrive cut off and then
            // jump to its full width as the swipe lands.
            cancelAllPendingBandSwaps()
            for overlay in overlays.values { overlay.finishSweep() }
            lookAheadForSwipe()
            if isEnabled {
                windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: true)
            }
        } else {
            // Wait for macOS to report where the swipe landed.
            desktopSwitchSettlesAt = ProcessInfo.processInfo.systemUptime + Self.swipeLandingTimeout
            if isEnabled {
                windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: true)
                windowSnapshotHub.noteActivity(burstDuration: Self.swipeLandingTimeout + 0.2)
            }
        }
    }

    /// Works out whether the desktops either side have a filling window, so
    /// the black can follow as soon as the swipe lands instead of waiting for
    /// the window list to settle. Until then, the menu bar stays as it is.
    private func lookAheadForSwipe() {
        swipeStartDesktops.removeAll()
        guard isEnabled else { return }
        for display in NSScreen.screens.compactMap(\.displayID) {
            swipeStartDesktops[display] = currentSpaceID(display)
        }
        guard let display = displayUnderPointer(),
              let displayInfo = currentDisplays().first(where: { $0.id == display }) else { return }
        let neighbors = adjacentDesktops(display)
        guard neighbors.previous != nil || neighbors.next != nil else { return }
        var windowsByID: [CGWindowID: MenuBarBlackoutWindow] = [:]
        for window in allWindowsProvider() { windowsByID[window.id] = window }
        // The Dock may be hidden here and showing there, or the other way
        // round, and macOS fits tiled windows beside a showing Dock.
        let otherDesktop = MenuBarBlackoutDecision.allowingForDock(displayInfo, on: Self.dockEdge(),
                                                                   size: Self.dockAllowance())
        func filled(_ desktop: (id: UInt64, isFullscreen: Bool)?) -> Bool? {
            guard let desktop else { return nil }
            // macOS hides the menu bar in full screen, so there's no black there.
            if desktop.isFullscreen { return false }
            guard let ids = windowIDsOnDesktop(desktop.id) else { return spaceFilled[desktop.id] }
            let windows = ids.compactMap { windowsByID[$0] }
            let isFilled = MenuBarBlackoutDecision.fillingWindows([otherDesktop], windows: windows,
                                                                  excluding: getpid())[display] != nil
            spaceFilled[desktop.id] = isFilled
            return isFilled
        }
        let lookahead = (previous: filled(neighbors.previous), next: filled(neighbors.next))
        func describe(_ filled: Bool?) -> String { filled.map { $0 ? "filled" : "not filled" } ?? "none" }
        dockAwayDebugLog("Menu bar blackout: previous desktop \(describe(lookahead.previous)), "
                         + "next desktop \(describe(lookahead.next))")
    }

    private static func dockEdge() -> MenuBarBlackoutDockEdge {
        switch CFPreferencesCopyAppValue("orientation" as CFString, "com.apple.dock" as CFString) as? String {
        case "left": .left
        case "right": .right
        default: .bottom
        }
    }

    /// Room for a showing Dock: its icons plus the space around them.
    private static func dockAllowance() -> CGFloat {
        let tileSize = (CFPreferencesCopyAppValue("tilesize" as CFString, "com.apple.dock" as CFString)
                        as? NSNumber)?.doubleValue ?? 64
        return CGFloat(min(max(tileSize, 16), 128)) + 40
    }

    private func displayUnderPointer() -> CGDirectDisplayID? {
        let pointer = NSEvent.mouseLocation
        return (NSScreen.screens.first { NSMouseInRect(pointer, $0.frame, false) } ?? NSScreen.main)?.displayID
    }

    /// While moving between desktops, keeps the black as it is, or follows
    /// what the arriving desktop had last time, instead of reading the window
    /// list mid-transition.
    private func followDesktopSwitch(on displays: [MenuBarBlackoutDisplay]) {
        guard !desktopGestureActive, !isSwitchingDesktops() else { return }
        for display in displays {
            guard let space = currentSpaceID(display.id), space != swipeStartDesktops[display.id],
                  let filled = spaceFilled[space] else { continue }
            if filled {
                overlays[display.id]?.setShown(true, animated: true, reason: "arrived on a desktop that was filled")
            } else if overlays[display.id]?.isShown == true,
                      MenuBarBlackoutDecision.fillingWindows([display], windows: currentWindows(),
                                                             excluding: getpid())[display.id] == nil {
                // Only once the window list agrees, in case this desktop
                // has been filled since it was last showing.
                hideOverlay(on: display.id, animated: true, reason: "arrived on a desktop that wasn't filled")
            }
        }
    }

    private func activeDisplays() -> [MenuBarBlackoutDisplay] {
        displaysProvider?() ?? currentDisplays()
    }

    private func performRestoreWallpaper(on displayID: CGDirectDisplayID) -> Bool {
        if let wallpaperRestoreHandler {
            return wallpaperRestoreHandler(displayID)
        }
        guard let screen = NSScreen.screen(withDisplayID: displayID) else { return false }
        return restoreWallpaper(on: screen)
    }

    private func spaceHasFillingWindowOnAllList(_ space: UInt64, on display: MenuBarBlackoutDisplay) -> Bool? {
        guard let ids = windowIDsOnDesktop(space) else { return nil }
        if ids.isEmpty { return false }
        let idSet = Set(ids)
        let windows = allWindowsProvider().filter { idSet.contains($0.id) }
        let otherDesktop = MenuBarBlackoutDecision.allowingForDock(
            display,
            on: Self.dockEdge(),
            size: Self.dockAllowance()
        )
        return MenuBarBlackoutDecision.fillingWindows(
            [otherDesktop],
            windows: windows,
            excluding: getpid()
        )[display.id] != nil
    }

    private func evaluate(
        checkWallpapers requestedWallpaperCheck: Bool,
        polledWindows: [MenuBarBlackoutWindow]? = nil
    ) {
        guard isEnabled else { return }
        if shouldBeAway {
            if !isAway { stepAway() }
            return
        }
        // Latch wallpaper checks requested while suspended, switching, or sliding
        // so they still run once the destination desktop settles.
        if requestedWallpaperCheck || isAway {
            pendingWallpaperCheck = true
        }
        isAway = false
        subscribeToWindowSnapshots()
        let now = ProcessInfo.processInfo.systemUptime
        let displays = activeDisplays()
        // Mission Control shows the desktops without the menu bar; the black
        // steps aside immediately so it never lingers over Mission Control or
        // a newly created empty desktop.
        if isSuspended() {
            wasSuspended = true
            for display in displays { hideOverlay(on: display.id, animated: false, reason: "Mission Control") }
            windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: false)
            return
        }
        if desktopGestureActive || isSwitchingDesktops() || now < desktopSwitchSettlesAt {
            windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: true)
            followDesktopSwitch(on: displays)
            return
        }
        let settledDesktop = desktopJustChanged
        let windows = polledWindows ?? currentWindows()
        let filling = MenuBarBlackoutDecision.fillingWindowGroups(displays, windows: windows, excluding: getpid())
        // A full-screen window, on its own desktop or covering the display in
        // place, such as a video, hides the menu bar itself. The black and its
        // frame step aside rather than draw over it, and the wallpaper stays
        // as it is for when the window leaves full screen.
        let fullScreen = MenuBarBlackoutDecision.coveredDisplays(displays, windows: windows, excluding: getpid())
            .union(displays.map(\.id).filter(currentDesktopIsFullscreen))
        // Mid-slide, the window list mixes two desktops, and macOS still
        // counts the one being left as current, so a wallpaper set then lands
        // on the wrong desktop and the menu bar text ends up out of step with
        // it. Keyboard shortcuts and other switches give no notice of the
        // slide, so nothing changes until it's over.
        let changing = displays.contains {
            !fullScreen.contains($0.id) && (filling[$0.id] != nil) != (overlays[$0.id]?.isShown == true)
        }
        if !changing || settledDesktop {
            slidingSince = nil
        } else if desktopIsSliding(displays, windows: windows, now: now) {
            windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: true)
            return
        }
        let checkWallpapers = pendingWallpaperCheck || wasSuspended
        pendingWallpaperCheck = false
        wasSuspended = false
        desktopJustChanged = false
        let fillingIDs = Set(filling.values.flatMap { $0.map(\.id) })
        cornerRadii = cornerRadii.filter { fillingIDs.contains($0.key) }

        for display in displays {
            let screen = NSScreen.screen(withDisplayID: display.id)
            let geometry: (frame: NSRect, visibleFrame: NSRect, notch: CGRect?)
            if let override = overlayGeometryProvider?(display.id) {
                geometry = override
            } else if let screen {
                geometry = (frame: screen.frame, visibleFrame: screen.visibleFrame, notch: Self.notch(of: screen))
            } else {
                continue
            }
            if fullScreen.contains(display.id) {
                hideOverlay(on: display.id, animated: true, quickly: true, reason: "a full-screen window covers the screen")
                continue
            }
            if checkWallpapers {
                if let wallpaperPrepareHandler {
                    wallpaperPrepareHandler(display.id)
                } else if let screen, let inputs = wallpaperInputs(for: screen), !isBandedCopy(inputs.url) {
                    // Ready before a window fills this desktop, so the swap is instant.
                    prepareWallpaper(inputs)
                    // Until it's answered, in case it couldn't show last time.
                    if case .awaitingPermission? = preparedWallpapers[inputs.key] {
                        wallpaperPermissionNeeded(blockedWallpaper(at: inputs.url, awaitingPermission: true))
                    }
                }
            }
            let actuallyFilled = filling[display.id] != nil
            var filled = actuallyFilled
            var holdingThroughGrace = false
            // Just arrived on a desktop, its window can be missing from the
            // list for a moment, so unless the desktop was empty last time (or
            // is confirmed empty by the all-windows list), the black waits for
            // it like any other gap rather than closing and opening again.
            let space = currentSpaceID(display.id)
            var arrivedEmpty = space.flatMap { spaceFilled[$0] } == false
            if !filled && settledDesktop && !arrivedEmpty && overlays[display.id]?.isShown == true,
               let space, spaceFilled[space] == nil,
               let spaceHasFilling = spaceHasFillingWindowOnAllList(space, on: display) {
                spaceFilled[space] = spaceHasFilling
                arrivedEmpty = !spaceHasFilling
            }
            if filled {
                unfilledHideAt[display.id] = nil
                cancelPendingHideCheck(on: display.id)
            } else if overlays[display.id]?.isShown == true, !settledDesktop || !arrivedEmpty {
                let hideAt = unfilledHideAt[display.id]
                    ?? (now + MenuBarBlackoutDecision.unfilledGraceDelay(settledDesktop: settledDesktop))
                unfilledHideAt[display.id] = hideAt
                // Keep the black through a brief gap, such as mid-transition.
                if now < hideAt {
                    filled = true
                    holdingThroughGrace = true
                    schedulePendingHideCheck(on: display.id, after: hideAt - now)
                }
            }
            if !holdingThroughGrace && rememberedFilled[display.id] != actuallyFilled {
                rememberedFilled[display.id] = actuallyFilled
                if let space { spaceFilled[space] = actuallyFilled }
            }
            if !filled {
                unfilledHideAt[display.id] = nil
                cancelPendingHideCheck(on: display.id)
            }
            if !actuallyFilled, filled { continue }
            if let windows = filling[display.id] {
                cancelPostCreationWallpaperRecheck(on: display.id)
                filledSince[display.id] = filledSince[display.id] ?? now
                // The banded wallpaper swaps once the opening sweep reaches the
                // screen edges so the copy's full-width black band never
                // cuts the slide-out short.
                let checkedRecently: Bool
                if let last = lastWallpaperCheck[display.id] {
                    checkedRecently = now - last < Self.wallpaperCheckInterval
                } else {
                    checkedRecently = false
                }
                if checkWallpapers || !checkedRecently {
                    lastWallpaperCheck[display.id] = now
                    // Without a wallpaper DockAway can band, the black needs
                    // the text white already. While its color can't be told,
                    // such as with DockAway's menu open, the black stays as it is.
                    let white: Bool?
                    if let bandApplyHandler {
                        white = bandApplyHandler(display.id)
                    } else if let screen {
                        white = applyBand(on: screen, display: display.id, now: now)
                    } else {
                        white = nil
                    }
                    if let white {
                        textWillBeWhite[display.id] = white
                    }
                }
                if textWillBeWhite[display.id] == true {
                    showOverlay(geometry: geometry, display: display, around: windows)
                    if let screen {
                        checkTextTurnedWhite(on: screen, display: display.id, now: now)
                    }
                } else {
                    hideOverlay(on: display.id, animated: true, reason: "the menu bar text wouldn't be white")
                }
            } else {
                cancelPendingBandSwap(on: display.id)
                let wasFilled = filledSince.removeValue(forKey: display.id) != nil
                lastWallpaperCheck[display.id] = nil
                textWillBeWhite[display.id] = nil
                blackTextSince[display.id] = nil
                swappedWhileFilled.remove(display.id)
                let restored = (wasFilled || checkWallpapers) && performRestoreWallpaper(on: display.id)
                if settledDesktop {
                    // Arriving on this desktop, macOS gives its menu bar the
                    // wallpaper's text color right away, so the black goes now
                    // rather than waiting for a wallpaper.
                    hideOverlay(on: display.id, animated: true, reason: "arrived on a desktop with nothing filling it")
                } else {
                    hideOverlay(on: display.id, animated: true, awaitingWallpaper: restored, reason: "no window fills the screen")
                }
            }
        }
        let current = Set(displays.map(\.id))
        for display in overlays.keys where !current.contains(display) {
            hideOverlay(on: display, animated: false, reason: "display disconnected")
        }
        let needsFastPolling = slidingSince != nil
            || now < desktopSwitchSettlesAt
            || !unfilledHideAt.isEmpty
            || !blackTextSince.isEmpty
            || !pendingBandSwaps.isEmpty
            || desktopGestureActive
            || isSwitchingDesktops()
        windowSnapshotHub.setFastPolling(reason: Self.fastPollReason, active: needsFastPolling)
    }

    /// Whether a desktop is sliding in or out. macOS lines up the menu bars
    /// of the desktops either side just off screen while it slides, even when
    /// the desktop coming in has no windows; and the windows of the desktop
    /// coming in show before macOS counts it as current.
    private func desktopIsSliding(_ displays: [MenuBarBlackoutDisplay], windows: [MenuBarBlackoutWindow],
                                  now: TimeInterval) -> Bool {
        let ownPID = getpid()
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let menuBarsOffScreen = windows.contains { window in
            window.layer == menuBarLevel && !displays.contains { $0.frame.intersects(window.bounds) }
        }
        let sliding = menuBarsOffScreen || displays.contains { display in
            guard let space = currentSpaceID(display.id), let ids = windowIDsOnDesktop(space) else { return false }
            let onDesktop = Set(ids)
            return windows.contains {
                $0.layer == 0 && $0.ownerPID != ownPID && $0.bounds.intersects(display.frame) && !onDesktop.contains($0.id)
            }
        }
        guard sliding else {
            slidingSince = nil
            return false
        }
        let since = slidingSince ?? now
        slidingSince = since
        return now - since < Self.longestSlide
    }

    /// The black is showing and the wallpaper is banded, so the menu bar text
    /// should be white. If it stays black anyway, macOS and the wallpaper are
    /// out of step. Rather than leave black text on black, the black goes and
    /// the wallpaper is put back, to be banded afresh at the next check.
    private func checkTextTurnedWhite(on screen: NSScreen, display: CGDirectDisplayID, now: TimeInterval) {
        guard pendingBandSwaps[display] == nil else {
            blackTextSince[display] = nil
            return
        }
        guard menuBarTextIsWhite(display) == false else {
            blackTextSince[display] = nil
            return
        }
        let since = blackTextSince[display] ?? now
        blackTextSince[display] = since
        guard now - since >= Self.blackTextGrace else { return }
        blackTextSince[display] = nil
        hideOverlay(on: display, animated: true, quickly: true, reason: "the menu bar text stayed black")
        textWillBeWhite[display] = nil
        lastWallpaperCheck[display] = now
        // Putting it back here isn't another app competing for the wallpaper.
        swappedWhileFilled.remove(display)
        let redos = (wallpaperRedos[display] ?? 0) + 1
        wallpaperRedos[display] = redos
        guard redos <= 2 else {
            swapsPausedUntil[display] = now + 300
            dockAwayDebugLog("Menu bar blackout: the menu bar text keeps staying black; pausing for 5 minutes")
            return
        }
        restoreWallpaper(on: screen)
    }

    private func currentDisplays() -> [MenuBarBlackoutDisplay] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.displayID else { return nil }
            let bounds = CGDisplayBounds(id)
            let visible = screen.visibleFrame
            let usable = CGRect(x: bounds.minX + visible.minX - screen.frame.minX,
                                y: bounds.minY + screen.frame.maxY - visible.maxY,
                                width: visible.width, height: visible.height)
            return MenuBarBlackoutDisplay(id: id, frame: bounds, usableFrame: usable)
        }
    }

    private func currentWindows() -> [MenuBarBlackoutWindow] {
        onScreenWindowsProvider?() ?? WindowSnapshotHub.fetchOnScreenWindows()
    }

    // MARK: - Overlay

    /// The camera housing between the menu bar's two halves, in screen
    /// coordinates, on a display that has one.
    private static func notch(of screen: NSScreen) -> CGRect? {
        guard let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else { return nil }
        return CGRect(x: left.maxX, y: left.minY, width: right.minX - left.maxX, height: left.height)
    }

    /// Blacks out the menu bar and a thin frame around the filling window(s),
    /// with each window showing through an opening rounded like its corners.
    private func showOverlay(
        geometry: (frame: NSRect, visibleFrame: NSRect, notch: CGRect?),
        display: MenuBarBlackoutDisplay,
        around windows: [MenuBarBlackoutWindow]
    ) {
        guard !windows.isEmpty else { return }
        // Convert each window to screen coordinates (origin at the bottom left).
        let windowFrames = windows.map { window -> (frame: CGRect, radius: CGFloat) in
            let rect = CGRect(x: geometry.frame.minX + window.bounds.minX - display.frame.minX,
                              y: geometry.frame.maxY - (window.bounds.maxY - display.frame.minY),
                              width: window.bounds.width, height: window.bounds.height)
            return (frame: rect, radius: cornerRadius(of: window.id))
        }
        let menuBarBottom = geometry.visibleFrame.maxY + MenuBarBlackoutDecision.tolerance
        let topEdgeMaxY = windowFrames
            .filter { $0.frame.maxY >= geometry.visibleFrame.maxY - MenuBarBlackoutDecision.tolerance }
            .map(\.frame.maxY)
            .min()
        let top = min(topEdgeMaxY ?? menuBarBottom, menuBarBottom)
        let menuBar = NSRect(x: geometry.frame.minX, y: top, width: geometry.frame.width, height: geometry.frame.maxY - top)
        let unionFrame = windowFrames
            .map(\.frame)
            .reduce(CGRect.null) { $0.union($1) }
            .intersection(geometry.frame)
        let openings = MenuBarBlackoutDecision.frameOpenings(
            windows: windowFrames,
            frameArea: unionFrame,
            menuBarBottom: menuBarBottom
        )
        let overlay: MenuBarBlackoutOverlay
        if let existing = overlays[display.id] {
            overlay = existing
        } else {
            let created = MenuBarBlackoutOverlay { [weak self] in self?.restoreToEveryDesktop($0) }
            let displayID = display.id
            created.onHidden = { [weak self, weak created] in
                guard let self, let created,
                      self.overlays[displayID] === created,
                      !created.isShown, !created.isWaitingToHide else { return }
                self.overlays.removeValue(forKey: displayID)
                created.releaseWindow()
            }
            overlays[display.id] = created
            overlay = created
        }
        overlay.update(screen: geometry.frame, menuBar: menuBar,
                       window: unionFrame, openings: openings, notch: geometry.notch)
        fadesAwaitingWallpaper.remove(display.id)
        overlay.setShown(true, animated: true, reason: windows.count == 1 ? "a window fills the screen" : "windows fill the screen")
    }

    private func hideOverlay(on display: CGDirectDisplayID, animated: Bool, awaitingWallpaper: Bool = false,
                             quickly: Bool = false, reason: String) {
        cancelPendingBandSwap(on: display)
        cancelPendingHideCheck(on: display)
        unfilledHideAt[display] = nil
        guard let overlay = overlays[display] else { return }
        if animated && awaitingWallpaper {
            let wait = MenuBarBlackoutDecision.wallpaperRestoreWait(
                hasNotch: overlay.hasNotch,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
            fadesAwaitingWallpaper.insert(display)
            overlay.setShown(false, animated: true, after: wait, reason: reason)
        } else {
            fadesAwaitingWallpaper.remove(display)
            overlay.setShown(false, animated: animated, quickly: quickly, reason: reason)
        }
        if !animated {
            overlays.removeValue(forKey: display)?.releaseWindow()
        }
    }

    /// macOS changed the menu bar's text color. That happens once a wallpaper
    /// DockAway put back is showing, so black waiting for that fades out now.
    /// And if the text turned black with the black still showing and no window
    /// filling the screen, nothing is about to turn it white again, so the
    /// black goes at once rather than leave black text on black.
    func menuBarAppearanceDidChange() {
        if let display = NSScreen.main?.displayID, let white = menuBarTextIsWhite(display),
           white != loggedTextIsWhite {
            loggedTextIsWhite = white
            dockAwayDebugLog("Menu bar blackout: menu bar text turned \(white ? "white" : "black")")
        }
        for display in fadesAwaitingWallpaper { overlays[display]?.fadeOutIfWaiting() }
        fadesAwaitingWallpaper.removeAll()
        guard isEnabled else { return }
        let displays = currentDisplays()
        for display in displays where overlays[display.id]?.isShown == true
            && menuBarTextIsWhite(display.id) == false {
            let filled = MenuBarBlackoutDecision.fillingWindows([display], windows: currentWindows(),
                                                                excluding: getpid())[display.id] != nil
            if !filled {
                hideOverlay(on: display.id, animated: true, quickly: true, reason: "the menu bar text turned black")
            }
        }
    }

    private func cornerRadius(of window: CGWindowID) -> CGFloat {
        if let known = cornerRadii[window] { return known }
        let radius = WindowCornerRadius.radius(of: window) ?? Self.typicalWindowRadius
        cornerRadii[window] = radius
        return radius
    }

    /// Typical window corners, where the window server can't say.
    private static var typicalWindowRadius: CGFloat {
        if #available(macOS 26.0, *) { 16 } else { 10 }
    }

    /// A window's outline, with the same corners the black's are drawn with.
    private static func windowShape(in rect: CGRect, radius: CGFloat) -> CGPath {
        if #available(macOS 26.0, *) {
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
        }
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    // MARK: - Wallpaper

    /// Uses a copy of the wallpaper with a black band at the top, so the
    /// menu bar text turns white, unless the wallpaper is dark there already.
    /// The current wallpaper on a screen and what identifies its copies.
    private struct WallpaperInputs {
        let url: URL
        let options: [NSWorkspace.DesktopImageOptionKey: Any]
        let pixelSize: CGSize
        let bandHeight: Int
        /// The corners beside a filling window's top corners, in pixels.
        let cornerRadius: CGFloat
        let key: String
    }

    private func wallpaperInputs(for screen: NSScreen) -> WallpaperInputs? {
        guard let url = workspace.desktopImageURL(for: screen), url.isFileURL,
              !MenuBarBlackoutDecision.isStandInWallpaper(url.path),
              !MenuBarBlackoutDecision.isStandInWallpaper(url.resolvingSymlinksInPath().path) else { return nil }
        let options = workspace.desktopImageOptions(for: screen) ?? [:]
        let pixelSize = CGSize(width: (screen.frame.width * screen.backingScaleFactor).rounded(),
                               height: (screen.frame.height * screen.backingScaleFactor).rounded())
        let bandHeight = Int(ceil((screen.frame.maxY - screen.visibleFrame.maxY) * screen.backingScaleFactor))
        // Shaped like the black's own corners over a typical window.
        let cornerRadius = ((Self.typicalWindowRadius + MenuBarBlackoutDecision.cornerRoundingAllowance)
                            * screen.backingScaleFactor).rounded()
        return inputs(url: url, options: options, pixelSize: pixelSize, bandHeight: bandHeight,
                      cornerRadius: cornerRadius)
    }

    private func inputs(url: URL, options: [NSWorkspace.DesktopImageOptionKey: Any], pixelSize: CGSize,
                        bandHeight: Int, cornerRadius: CGFloat) -> WallpaperInputs {
        WallpaperInputs(url: url, options: options, pixelSize: pixelSize, bandHeight: bandHeight,
                        cornerRadius: cornerRadius,
                        key: cacheKey(for: url, options: options, pixelSize: pixelSize, bandHeight: bandHeight,
                                      cornerRadius: cornerRadius))
    }

    /// Returns whether the menu bar text will be white behind the black, or
    /// nil if that can't be told right now, as while DockAway's menu is open.
    private func applyBand(on screen: NSScreen, display: CGDirectDisplayID, now: TimeInterval,
                           allowDefer: Bool = true) -> Bool? {
        if allowDefer, pendingBandSwaps[display] != nil { return true }
        guard var inputs = wallpaperInputs(for: screen) else { return menuBarTextIsWhite(display) }
        if isBandedCopy(inputs.url) {
            guard let swap = swaps[inputs.url.lastPathComponent] else { return true }
            let original = self.inputs(url: URL(fileURLWithPath: swap.originalPath), options: swap.options,
                                       pixelSize: inputs.pixelSize, bandHeight: inputs.bandHeight,
                                       cornerRadius: inputs.cornerRadius)
            // A copy made before the corners were part of it is made again.
            guard inputs.url.lastPathComponent != "\(original.key)-band.jpg",
                  FileManager.default.fileExists(atPath: swap.originalPath) else { return true }
            inputs = original
        }
        let current = inputs.url, options = inputs.options
        // Full Disk Access may have been turned on since macOS last said no.
        // It stays blocked while it's checked again, in the background.
        if case .blocked(let checkedAt)? = preparedWallpapers[inputs.key],
           now - checkedAt >= Self.blockedRetryInterval {
            prepareWallpaper(inputs, recheckingBlocked: true)
        }
        let copies: (banded: URL, plain: URL)
        switch preparedWallpapers[inputs.key] {
        case nil:
            // The copy is still being made. The black shows now and the
            // wallpaper follows as soon as the copy is ready, unless macOS
            // won't let DockAway read the wallpaper at all.
            prepareWallpaper(inputs)
            switch preparedWallpapers[inputs.key] {
            case .blocked?: return textIsWhiteWithoutWallpaper(inputs, on: display)
            // Its explanation is up already, offered as it was held back.
            case .awaitingPermission?: return menuBarTextIsWhite(display)
            default: break
            }
            // macOS may be asking about it now, which can take a while, so the
            // black waits unless the text is white already.
            if preparingWallpapers.contains(inputs.key), Self.askingLocation(of: inputs.url) != nil {
                return menuBarTextIsWhite(display)
            }
            return true
        case .alreadyDark?:
            return true
        case .uncopyable?:
            return menuBarTextIsWhite(display)
        case .blocked?:
            return textIsWhiteWithoutWallpaper(inputs, on: display)
        case .awaitingPermission?:
            return menuBarTextIsWhite(display)
        case .copies(let banded, let plain)?:
            guard FileManager.default.fileExists(atPath: banded.path) else {
                preparedWallpapers[inputs.key] = nil
                prepareWallpaper(inputs)
                return true
            }
            copies = (banded, plain)
        }
        guard (swapsPausedUntil[display] ?? 0) <= now else { return false }

        let overlay = overlays[display]
        let deferDelay = MenuBarBlackoutDecision.bandSwapDelay(
            allowDefer: allowDefer,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            overlayShown: overlay?.isShown == true,
            overlayWaitingToHide: overlay?.isWaitingToHide == true,
            remainingBarCoverDelay: overlay?.remainingBarCoverDelay ?? 0,
            wipeInDuration: MenuBarBlackoutOverlay.wipeInDuration
        )
        if deferDelay > 0.01 {
            let scheduledSpace = currentSpaceID(display)
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingBandSwaps.removeValue(forKey: display)
                    guard self.isEnabled, !self.isAway, !self.desktopGestureActive,
                          !self.isSwitchingDesktops(),
                          self.filledSince[display] != nil,
                          self.overlays[display]?.isShown == true,
                          scheduledSpace == nil || self.currentSpaceID(display) == scheduledSpace,
                          let screen = NSScreen.screen(withDisplayID: display) else { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    self.lastWallpaperCheck[display] = now
                    if let white = self.applyBand(on: screen, display: display, now: now, allowDefer: false) {
                        self.textWillBeWhite[display] = white
                        if !white {
                            self.hideOverlay(on: display, animated: true, reason: "the menu bar text wouldn't be white")
                        }
                    }
                }
            }
            pendingBandSwaps[display] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + deferDelay, execute: work)
            return true
        }

        // Another app putting its wallpaper back while the window still fills
        // the screen means it's managing the wallpaper; stop competing for a while.
        // Counted only here, as the swap happens, so a deferred swap isn't
        // counted both when it's scheduled and when it runs.
        if swappedWhileFilled.contains(display) {
            let reverts = (wallpaperReverts[display] ?? 0) + 1
            wallpaperReverts[display] = reverts
            if reverts >= 2 {
                wallpaperReverts[display] = 0
                swapsPausedUntil[display] = now + 300
                dockAwayDebugLog("Menu bar blackout: the wallpaper keeps changing back; pausing for 5 minutes")
                return false
            }
        }

        swappedWhileFilled.insert(display)

        let scaling = (options[.imageScaling] as? NSNumber)?.intValue ?? Int(NSImageScaling.scaleProportionallyUpOrDown.rawValue)
        let fill = (options[.fillColor] as? NSColor)?.usingColorSpace(.sRGB)
        swaps[copies.banded.lastPathComponent] = Swap(
            originalPath: current.path, plainCopyPath: copies.plain.path, scaling: scaling,
            allowClipping: (options[.allowClipping] as? NSNumber)?.boolValue ?? true,
            fillColor: fill.map { [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent] },
            created: Date())
        saveSwaps()
        do {
            try workspace.setDesktopImageURL(copies.banded, for: screen, options: [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true,
                .fillColor: NSColor.black
            ])
            return true
        } catch {
            dockAwayDebugLog("Menu bar blackout: couldn't set the banded wallpaper: \(error.localizedDescription)")
            return false
        }
    }

    private enum WallpaperCopies: Sendable {
        case copies(banded: URL, plain: URL)
        /// Dark enough behind the menu bar that the text is white already.
        case alreadyDark
        /// Dynamic, aerial, or unreadable wallpapers.
        case uncopyable
        /// macOS won't let DockAway read it, as when it's in another app's
        /// private folder, as of this time.
        case blocked(at: TimeInterval)
        /// In a folder macOS hasn't asked about yet, so it isn't opened
        /// until DockAway has said why.
        case awaitingPermission
    }

    /// How often a wallpaper macOS wouldn't let DockAway read is tried again,
    /// in case Full Disk Access was turned on. macOS answers at once.
    private static let blockedRetryInterval: TimeInterval = 10

    /// Whether macOS's privacy protection stops DockAway reading a file, as it
    /// does in another app's private folder without Full Disk Access.
    nonisolated private static func readingIsBlocked(_ url: URL) -> Bool {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor < 0 else {
            close(descriptor)
            return false
        }
        return errno == EPERM
    }

    /// The wallpaper showing on a display, when macOS won't let DockAway read
    /// it, so the menu can explain why the menu bar isn't turning black.
    /// One waiting for macOS to ask comes first, since a click sorts it out.
    var blockedWallpaper: MenuBarBlackoutBlockedWallpaper? {
        guard isEnabled else { return nil }
        var blocked: MenuBarBlackoutBlockedWallpaper?
        for screen in NSScreen.screens {
            guard let inputs = wallpaperInputs(for: screen) else { continue }
            switch preparedWallpapers[inputs.key] {
            case .blocked?: blocked = blocked ?? blockedWallpaper(at: inputs.url)
            case .awaitingPermission?: return blockedWallpaper(at: inputs.url, awaitingPermission: true)
            default: continue
            }
        }
        return blocked
    }

    /// Offers again an explanation that couldn't show, as while DockAway's
    /// menu or another explanation was open: one for a wallpaper waiting for
    /// macOS to ask, or for one macOS just said no to after Continue.
    func offerHeldBackExplanations() {
        guard isEnabled else { return }
        for screen in NSScreen.screens {
            guard let inputs = wallpaperInputs(for: screen) else { continue }
            switch preparedWallpapers[inputs.key] {
            case .awaitingPermission?:
                wallpaperPermissionNeeded(blockedWallpaper(at: inputs.url, awaitingPermission: true))
            case .blocked?:
                if let location = Self.askingLocation(of: inputs.url), locationsTurnedDown.contains(location) {
                    wallpaperAccessNeeded(blockedWallpaper(at: inputs.url))
                }
            default:
                continue
            }
        }
    }

    private func blockedWallpaper(at url: URL, awaitingPermission: Bool = false) -> MenuBarBlackoutBlockedWallpaper {
        let folder = MenuBarBlackoutDecision.appFolderIdentifier(of: url.path, home: NSHomeDirectory())
        let app = folder.flatMap { workspace.urlForApplication(withBundleIdentifier: $0) }
        return MenuBarBlackoutBlockedWallpaper(
            appName: app?.deletingPathExtension().lastPathComponent, appFolder: folder,
            askingLocation: Self.askingLocation(of: url), awaitingPermission: awaitingPermission)
    }

    /// Where a file is, when that's a place macOS asks about. Reading a disk's
    /// own details doesn't make macOS ask.
    nonisolated private static func askingLocation(of url: URL) -> MenuBarBlackoutAskingLocation? {
        var removable = false, network = false
        if url.path.hasPrefix("/Volumes/"),
           let volume = try? url.resourceValues(forKeys: [.volumeIsRemovableKey, .volumeIsEjectableKey,
                                                          .volumeIsLocalKey]) {
            removable = volume.volumeIsRemovable == true || volume.volumeIsEjectable == true
            network = volume.volumeIsLocal == false
        }
        return MenuBarBlackoutDecision.askingLocation(of: url.path, home: NSHomeDirectory(),
                                                      volumeIsRemovable: removable, volumeIsNetwork: network)
    }

    /// After DockAway has explained why, opens the wallpaper in a place macOS
    /// asks about, so macOS asks. DockAway keeps working while it waits.
    func allowAsking(for location: MenuBarBlackoutAskingLocation) {
        locationsAllowedToAsk.insert(location)
        locationsJustAllowed.insert(location)
        UserDefaults.standard.set(locationsAllowedToAsk.map(\.rawValue).sorted(), forKey: Self.locationsAllowedToAskKey)
        for (key, state) in preparedWallpapers {
            if case .awaitingPermission = state { preparedWallpapers[key] = nil }
        }
        lastWallpaperCheck.removeAll()
        guard isEnabled else { return }
        evaluate(checkWallpapers: true)
    }

    /// Marks standard macOS Files & Folders wallpaper locations as explained
    /// after the person acknowledged upfront consent (onboarding callout or
    /// Settings Proceed popup), so macOS asks directly without a second
    /// DockAway explanation alert. Still never opens any folder unless an
    /// active desktop wallpaper lives there.
    func allowAskingForAcknowledgedConsent() {
        for location in MenuBarBlackoutAskingLocation.allCases {
            locationsAllowedToAsk.insert(location)
            locationsJustAllowed.insert(location)
        }
        UserDefaults.standard.set(locationsAllowedToAsk.map(\.rawValue).sorted(), forKey: Self.locationsAllowedToAskKey)
        for (key, state) in preparedWallpapers {
            if case .awaitingPermission = state { preparedWallpapers[key] = nil }
        }
        lastWallpaperCheck.removeAll()
        guard isEnabled else { return }
        evaluate(checkWallpapers: true)
    }

    /// Without reading the wallpaper, the black only shows if the menu bar
    /// text is white already. If it isn't, DockAway says why.
    private func textIsWhiteWithoutWallpaper(_ inputs: WallpaperInputs, on display: CGDirectDisplayID) -> Bool? {
        guard let white = menuBarTextIsWhite(display) else { return nil }
        if !white { wallpaperAccessNeeded(blockedWallpaper(at: inputs.url)) }
        return white
    }

    /// Puts back the wallpaper a banded copy replaced on this screen's desktop.
    /// Returns whether it did.
    @discardableResult
    private func restoreWallpaper(on screen: NSScreen) -> Bool {
        guard let current = workspace.desktopImageURL(for: screen), isBandedCopy(current) else { return false }
        let fileManager = FileManager.default
        let original: URL
        let options: [NSWorkspace.DesktopImageOptionKey: Any]
        if let swap = swaps[current.lastPathComponent] {
            original = fileManager.fileExists(atPath: swap.originalPath)
                ? URL(fileURLWithPath: swap.originalPath)
                : URL(fileURLWithPath: swap.plainCopyPath)
            options = fileManager.fileExists(atPath: swap.originalPath)
                ? swap.options
                : [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true]
        } else {
            let name = current.lastPathComponent
            guard name.hasSuffix("-band.jpg") else { return false }
            let plainName = String(name.dropLast("-band.jpg".count)) + "-plain.jpg"
            let plainURL = Self.copiesDirectory.appendingPathComponent(plainName)
            guard fileManager.fileExists(atPath: plainURL.path) else { return false }
            original = plainURL
            options = [.imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue, .allowClipping: true]
        }
        do {
            try workspace.setDesktopImageURL(original, for: screen, options: options)
            dockAwayDebugLog("Menu bar blackout: restored original wallpaper")
            return true
        } catch {
            dockAwayDebugLog("Menu bar blackout: couldn't restore the wallpaper: \(error.localizedDescription)")
            return false
        }
    }

    private func isBandedCopy(_ url: URL) -> Bool {
        url.standardizedFileURL.deletingLastPathComponent().path == Self.copiesDirectory.standardizedFileURL.path
            && url.lastPathComponent.hasSuffix("-band.jpg")
    }

    nonisolated private static var copiesDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DockAway/Menu Bar Wallpapers", isDirectory: true)
    }

    private func cacheKey(for url: URL, options: [NSWorkspace.DesktopImageOptionKey: Any],
                          pixelSize: CGSize, bandHeight: Int, cornerRadius: CGFloat) -> String {
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970 ?? 0
        let scaling = (options[.imageScaling] as? NSNumber)?.intValue ?? -1
        let clipping = (options[.allowClipping] as? NSNumber)?.boolValue ?? true
        let fill = (options[.fillColor] as? NSColor)?.usingColorSpace(.sRGB).map {
            "\($0.redComponent),\($0.greenComponent),\($0.blueComponent)"
        } ?? "-"
        let text = "\(url.path)|\(modified)|\(scaling)|\(clipping)|\(fill)|\(Int(pixelSize.width))x\(Int(pixelSize.height))|\(bandHeight)|corners \(Int(cornerRadius))"
        return SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    /// Makes a wallpaper's copies in the background, ahead of a window filling
    /// the screen where possible, so neither the swap nor the fade waits on it.
    private func prepareWallpaper(_ inputs: WallpaperInputs, recheckingBlocked: Bool = false) {
        let key = inputs.key
        guard preparedWallpapers[key] == nil || recheckingBlocked, !preparingWallpapers.contains(key) else { return }
        let directory = Self.copiesDirectory
        let banded = directory.appendingPathComponent("\(key)-band.jpg")
        let plain = directory.appendingPathComponent("\(key)-plain.jpg")
        if FileManager.default.fileExists(atPath: banded.path), FileManager.default.fileExists(atPath: plain.path) {
            preparedWallpapers[key] = .copies(banded: banded, plain: plain)
            return
        }
        // Opening a file in a place such as Downloads makes macOS ask first,
        // so DockAway says why before it does.
        let askingLocation = Self.askingLocation(of: inputs.url)
        if let askingLocation, !locationsAllowedToAsk.contains(askingLocation) {
            preparedWallpapers[key] = .awaitingPermission
            dockAwayDebugLog("Menu bar blackout: the wallpaper is \(askingLocation.whereItIs); explaining before macOS asks")
            wallpaperPermissionNeeded(blockedWallpaper(at: inputs.url, awaitingPermission: true))
            return
        }
        preparingWallpapers.insert(key)
        let url = inputs.url, pixelSize = inputs.pixelSize, bandHeight = inputs.bandHeight
        let cornerRadius = inputs.cornerRadius
        let windowShape = Self.windowShape(in: MenuBarBlackoutDecision.wallpaperWindowRect(canvas: pixelSize,
                                                                                           bandHeight: bandHeight),
                                           radius: cornerRadius)
        let scaling = (inputs.options[.imageScaling] as? NSNumber)?.uintValue
            ?? NSImageScaling.scaleProportionallyUpOrDown.rawValue
        let allowClipping = (inputs.options[.allowClipping] as? NSNumber)?.boolValue ?? true
        let fill = (inputs.options[.fillColor] as? NSColor)?.usingColorSpace(.sRGB).map {
            [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent]
        }
        let controller = self
        let wallpaperURL = inputs.url
        DispatchQueue.global(qos: .utility).async {
            // Off the main thread: while macOS asks about a folder, opening a
            // file in it waits for the answer.
            if Self.readingIsBlocked(url) {
                let blocked = WallpaperCopies.blocked(at: ProcessInfo.processInfo.systemUptime)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { controller.finishPreparing(key, blocked, url: wallpaperURL) }
                }
                return
            }
            let result = Self.renderCopies(of: url, scaling: scaling, allowClipping: allowClipping, fill: fill,
                                           pixelSize: pixelSize, bandHeight: bandHeight,
                                           cornerRadius: cornerRadius, windowShape: windowShape,
                                           banded: banded, plain: plain, directory: directory)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { controller.finishPreparing(key, result, url: wallpaperURL) }
            }
        }
    }

    private func finishPreparing(_ key: String, _ result: WallpaperCopies, url: URL) {
        preparingWallpapers.remove(key)
        let wasBlocked: Bool
        if case .blocked? = preparedWallpapers[key] { wasBlocked = true } else { wasBlocked = false }
        preparedWallpapers[key] = result
        let askingLocation = Self.askingLocation(of: url)
        if case .blocked = result {
            if !wasBlocked {
                dockAwayDebugLog("Menu bar blackout: macOS won't let DockAway read the wallpaper")
            }
            // Turned down just now, or before: how to turn it on comes next.
            if let askingLocation, locationsJustAllowed.remove(askingLocation) != nil {
                locationsTurnedDown.insert(askingLocation)
                if isEnabled { wallpaperAccessNeeded(blockedWallpaper(at: url)) }
            }
            // Nothing new to show until it can be read.
            if wasBlocked { return }
        } else if let askingLocation {
            locationsJustAllowed.remove(askingLocation)
            locationsTurnedDown.remove(askingLocation)
        }
        pruneCopies()
        // A filled display waiting on this copy swaps at the next check.
        lastWallpaperCheck.removeAll()
    }

    /// Renders the wallpaper as the desktop shows it, once plain and once with
    /// the black band, unless it's dark there already or can't be copied.
    nonisolated private static func renderCopies(of url: URL, scaling scalingValue: UInt, allowClipping: Bool,
                                                 fill: [CGFloat]?, pixelSize: CGSize, bandHeight: Int,
                                                 cornerRadius: CGFloat, windowShape: CGPath,
                                                 banded: URL, plain: URL, directory: URL) -> WallpaperCopies {
        autoreleasepool {
            guard bandHeight > 0,
                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  CGImageSourceGetCount(source) == 1 else { return .uncopyable }

            let scaling = NSImageScaling(rawValue: scalingValue) ?? .scaleProportionallyUpOrDown
            let image: CGImage?
            if scaling != .scaleNone,
               let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let rawWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
               let rawHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
               rawWidth > 0, rawHeight > 0 {
                let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                let sourceSize = orientation >= 5
                    ? CGSize(width: rawHeight, height: rawWidth)
                    : CGSize(width: rawWidth, height: rawHeight)
                let drawRect = MenuBarBlackoutDecision.wallpaperRect(
                    imageSize: sourceSize,
                    canvas: pixelSize,
                    scaling: scaling,
                    allowClipping: allowClipping
                )
                let targetMax = Int(ceil(max(drawRect.width, drawRect.height)))
                let sourceMax = Int(ceil(max(sourceSize.width, sourceSize.height)))
                if sourceMax > targetMax && targetMax > 0 {
                    image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: targetMax,
                        kCGImageSourceShouldCache: false
                    ] as CFDictionary)
                } else {
                    image = CGImageSourceCreateImageAtIndex(source, 0, [
                        kCGImageSourceShouldCache: false
                    ] as CFDictionary)
                }
            } else {
                image = CGImageSourceCreateImageAtIndex(source, 0, [
                    kCGImageSourceShouldCache: false
                ] as CFDictionary)
            }

            guard let image,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: Int(pixelSize.width), height: Int(pixelSize.height),
                                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return .uncopyable }

            let fillColor = fill.flatMap { $0.count == 4 ? CGColor(srgbRed: $0[0], green: $0[1], blue: $0[2], alpha: $0[3]) : nil }
                ?? CGColor(gray: 0, alpha: 1)
            context.setFillColor(fillColor)
            context.fill(CGRect(origin: .zero, size: pixelSize))
            context.interpolationQuality = .high
            context.draw(image, in: MenuBarBlackoutDecision.wallpaperRect(
                imageSize: CGSize(width: image.width, height: image.height), canvas: pixelSize,
                scaling: scaling, allowClipping: allowClipping))
            guard let plainImage = context.makeImage() else { return .uncopyable }

            // Bitmap contexts put row zero at the bottom, so the band is at the top.
            let bandRect = CGRect(x: 0, y: Int(pixelSize.height) - bandHeight, width: Int(pixelSize.width), height: bandHeight)
            if let luminance = averageLuminance(of: plainImage, in: bandRect),
               luminance < MenuBarBlackoutDecision.darkBandLuminance {
                return .alreadyDark
            }
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(bandRect)
            // And the gaps beside a filling window's rounded top corners. The
            // window hides the rest, so they come in black with the band as the
            // desktop slides in, rather than when the black over it fades in.
            for square in MenuBarBlackoutDecision.wallpaperCornerRects(canvas: pixelSize, bandHeight: bandHeight,
                                                                       radius: cornerRadius) {
                context.saveGState()
                context.clip(to: square)
                context.addRect(square)
                context.addPath(windowShape)
                context.fillPath(using: .evenOdd)
                context.restoreGState()
            }
            guard let bandedImage = context.makeImage() else { return .uncopyable }

            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch { return .uncopyable }
            guard writeJPEG(plainImage, to: plain), writeJPEG(bandedImage, to: banded) else { return .uncopyable }
            return .copies(banded: banded, plain: plain)
        }
    }

    nonisolated private static func writeJPEG(_ image: CGImage, to url: URL) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image,
                                   [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    /// Average luminance of a region, sampled down to a small grid.
    nonisolated private static func averageLuminance(of image: CGImage, in rect: CGRect) -> Double? {
        let gridWidth = 64, gridHeight = 4
        guard let region = image.cropping(to: CGRect(x: rect.minX, y: CGFloat(image.height) - rect.maxY,
                                                     width: rect.width, height: rect.height)),
              let context = CGContext(data: nil, width: gridWidth, height: gridHeight, bitsPerComponent: 8,
                                      bytesPerRow: gridWidth * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = context.data else { return nil }
        context.draw(region, in: CGRect(x: 0, y: 0, width: gridWidth, height: gridHeight))
        let pixels = data.bindMemory(to: UInt8.self, capacity: gridWidth * gridHeight * 4)
        var total = 0.0
        for index in 0..<(gridWidth * gridHeight) {
            let red = Double(pixels[index * 4]), green = Double(pixels[index * 4 + 1]), blue = Double(pixels[index * 4 + 2])
            total += (0.2126 * red + 0.7152 * green + 0.0722 * blue) / 255
        }
        return total / Double(gridWidth * gridHeight)
    }

    private func saveSwaps() {
        if swaps.count > Self.maximumSwapRecords {
            for (name, _) in swaps.sorted(by: { $0.value.created < $1.value.created })
                .prefix(swaps.count - Self.maximumSwapRecords) {
                swaps[name] = nil
            }
        }
        if let data = try? JSONEncoder().encode(swaps) {
            UserDefaults.standard.set(data, forKey: Self.swapsKey)
        }
    }

    /// Deletes copies no saved swap refers to any more.
    private func pruneCopies() {
        let directory = Self.copiesDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        var keep = Set(swaps.keys)
        swaps.values.forEach { keep.insert(URL(fileURLWithPath: $0.plainCopyPath).lastPathComponent) }
        for case .copies(let banded, let plain) in preparedWallpapers.values {
            keep.insert(banded.lastPathComponent)
            keep.insert(plain.lastPathComponent)
        }
        // Leave the newest copies alone: they may be in use before their swap is saved.
        let recent = files.filter { name in
            guard let modified = (try? FileManager.default.attributesOfItem(
                atPath: directory.appendingPathComponent(name).path))?[.modificationDate] as? Date else { return false }
            return Date().timeIntervalSince(modified) < 60
        }
        for name in files where !keep.contains(name) && !recent.contains(name) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }
}

/// The black menu bar and thin frame around the window filling one display,
/// rendered in thin perimeter strip windows so the interior of the screen
/// allocates zero WindowServer backing store.
@MainActor
final class MenuBarBlackoutOverlay {
    private var coordinator: MenuBarBlackoutStripCoordinator? = MenuBarBlackoutStripCoordinator()
    /// Whether it's showing or sweeping in, rather than hidden or sweeping out.
    private(set) var isShown = false
    /// Cancels a delayed sweep out when the black is wanted again first.
    private var fadeGeneration = 0
    private var fadeOutWaiting = false
    /// System uptime when an opening bar sweep finishes covering the menu bar.
    private var barCoveredAt: TimeInterval = 0
    /// The black opens out from the middle of the screen and closes back into it.
    static let wipeInDuration: TimeInterval = 0.85
    private static let wipeOutDuration: TimeInterval = 1.3
    /// For when the menu bar text is already, or about to be, black.
    private static let quickWipeDuration: TimeInterval = 0.6
    private let restoreToEveryDesktop: (NSWindow) -> Void
    /// Called once a hide/close sweep finishes and the overlay is fully hidden.
    var onHidden: (() -> Void)?

    init(restoreToEveryDesktop: @escaping (NSWindow) -> Void) {
        self.restoreToEveryDesktop = restoreToEveryDesktop
    }

    var stripWindows: [NSWindow] { coordinator?.allPanels ?? [] }
    var activeStripWindows: [NSWindow] { coordinator?.activePanels ?? [] }

    func releaseWindow() {
        fadeGeneration += 1
        fadeOutWaiting = false
        barCoveredAt = 0
        coordinator?.releaseAll()
        coordinator = nil
    }

    var isWaitingToHide: Bool { fadeOutWaiting }

    var hasNotch: Bool { coordinator?.notch != nil }

    var remainingBarCoverDelay: TimeInterval {
        max(0, barCoveredAt - ProcessInfo.processInfo.systemUptime)
    }

    private func orderFront(_ windows: [NSWindow]) {
        windows.forEach { restoreToEveryDesktop($0); $0.orderFrontRegardless() }
    }

    /// Everything in screen coordinates (origin at the bottom left).
    func update(screen: NSRect, menuBar: NSRect, window: CGRect, opening: CGRect, radius: CGFloat,
                notch: CGRect? = nil) {
        update(screen: screen, menuBar: menuBar, window: window,
               openings: [MenuBarBlackoutOpening(rect: opening, radius: radius)],
               notch: notch)
    }

    /// Everything in screen coordinates (origin at the bottom left).
    func update(screen: NSRect, menuBar: NSRect, window: CGRect, openings: [MenuBarBlackoutOpening],
                notch: CGRect? = nil) {
        if coordinator == nil {
            coordinator = MenuBarBlackoutStripCoordinator()
        }
        func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -screen.minX, dy: -screen.minY) }
        let localOpenings = openings.map { MenuBarBlackoutOpening(rect: local($0.rect), radius: $0.radius) }
        coordinator?.update(
            screenOrigin: screen.origin,
            screenSize: screen.size,
            menuBar: local(menuBar),
            window: local(window),
            openings: localOpenings,
            notch: notch.map(local),
            isOverlayShown: isShown,
            restoreToEveryDesktop: restoreToEveryDesktop
        )
    }

    /// Sweeps in or out. A sweep out can wait, keeping the black solid meanwhile.
    func setShown(_ shown: Bool, animated: Bool, after delay: TimeInterval = 0, quickly: Bool = false,
                  reason: String) {
        guard animated else {
            if shown != isShown || fadeOutWaiting || coordinator?.isSweeping == true {
                dockAwayDebugLog("Menu bar blackout: \(shown ? "show" : "hide") (immediate) — \(reason)")
            }
            fadeGeneration += 1
            fadeOutWaiting = false
            barCoveredAt = 0
            isShown = shown
            let active = activeStripWindows
            active.forEach { $0.contentView?.alphaValue = shown ? 1 : 0 }
            coordinator?.setRevealed(shown)
            if shown { orderFront(active) } else { stripWindows.forEach { $0.orderOut(nil) } }
            return
        }
        // Repeating the same request, as every check does, keeps a pending sweep.
        guard shown != isShown else { return }
        dockAwayDebugLog("Menu bar blackout: \(shown ? "show" : "hide") — \(reason)")
        fadeGeneration += 1
        isShown = shown
        fadeOutWaiting = !shown && delay > 0
        if fadeOutWaiting {
            let generation = fadeGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.fadeGeneration == generation else { return }
                self.fadeOutWaiting = false
                self.sweep(shown: false)
            }
        } else {
            sweep(shown: shown, quickly: quickly)
        }
    }

    /// Ends a sweep that's under way at once, where it was heading: fully
    /// open, or hidden.
    func finishSweep() {
        barCoveredAt = 0
        guard let coordinator, coordinator.isSweeping else { return }
        if isShown {
            coordinator.setRevealed(true)
        } else {
            fadeGeneration += 1
            fadeOutWaiting = false
            coordinator.setRevealed(false)
            stripWindows.forEach { $0.orderOut(nil) }
            onHidden?()
        }
        // Onto the screen before macOS pictures the desktops.
        CATransaction.flush()
    }

    /// Starts a sweep out that's waiting, without waiting any longer.
    func fadeOutIfWaiting() {
        guard fadeOutWaiting, !isShown else { return }
        fadeGeneration += 1
        fadeOutWaiting = false
        sweep(shown: false)
    }

    /// Sweeps the black through its clips, so Core Animation runs the
    /// sweep and work on DockAway's main thread can't make it stall.
    private func sweep(shown: Bool, quickly: Bool = false) {
        let active = activeStripWindows
        if shown { orderFront(active) }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            barCoveredAt = 0
            active.forEach { $0.contentView?.alphaValue = shown ? 1 : 0 }
            coordinator?.setRevealed(shown)
            if !shown {
                stripWindows.forEach { $0.orderOut(nil) }
                onHidden?()
            }
            return
        }
        let generation = fadeGeneration
        let overlay = self
        active.forEach { $0.contentView?.alphaValue = 1 }
        let duration = quickly ? Self.quickWipeDuration : (shown ? Self.wipeInDuration : Self.wipeOutDuration)
        coordinator?.setRevealed(shown, duration: duration) {
            // A later sweep in wins over this one finishing.
            guard !shown, overlay.fadeGeneration == generation else { return }
            overlay.stripWindows.forEach { $0.orderOut(nil) }
            overlay.onHidden?()
        }
        barCoveredAt = (shown && coordinator?.isSweeping == true)
            ? ProcessInfo.processInfo.systemUptime + duration
            : 0
    }
}

/// A click-through window just below the menu bar's level, in front of the
/// filling window, so the menu bar and its items always draw over it. At the
/// menu bar's own level, whichever was brought forward last would be on top,
/// sometimes hiding the menus. The window itself stays clear; its
/// layer-backed content sweeps in and out.
private final class MenuBarBlackoutPanel: NSWindow {
    init(content: NSView) {
        super.init(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        animationBehavior = .none
        level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.mainMenuWindow)) - 1)
        // This still joins full-screen desktops; the controller hides it there.
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        content.wantsLayer = true
        content.alphaValue = 0
        contentView = content
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    // AppKit otherwise moves windows below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

private final class MenuBarBlackoutStripView: NSView {
    var onBackingScaleChanged: (() -> Void)?

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onBackingScaleChanged?()
    }
}

@MainActor
private final class MenuBarBlackoutStrip {
    let stripView: MenuBarBlackoutStripView
    let panel: MenuBarBlackoutPanel
    let clip = CALayer()
    private(set) var windowOriginInScreenLocal: CGPoint = .zero

    var hasNonEmptyFrame: Bool { panel.frame.width > 0 && panel.frame.height > 0 }

    init(noActions: [String: CAAction]) {
        stripView = MenuBarBlackoutStripView()
        panel = MenuBarBlackoutPanel(content: stripView)
        clip.anchorPoint = .zero
        clip.masksToBounds = true
        clip.actions = noActions
        stripView.layer?.addSublayer(clip)
    }

    @discardableResult
    func configureWindow(screenOrigin: CGPoint, localRect: CGRect) -> Bool {
        if localRect.isNull || localRect.isEmpty {
            panel.orderOut(nil)
            windowOriginInScreenLocal = .zero
            if panel.frame != .zero { panel.setFrame(.zero, display: false) }
            return false
        }
        let x0 = floor(localRect.minX)
        let y0 = floor(localRect.minY)
        let x1 = ceil(localRect.maxX)
        let y1 = ceil(localRect.maxY)
        let alignedLocal = CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
        windowOriginInScreenLocal = alignedLocal.origin
        let screenFrame = alignedLocal.offsetBy(dx: screenOrigin.x, dy: screenOrigin.y)
        if panel.frame != screenFrame {
            panel.setFrame(screenFrame, display: false)
        }
        return true
    }

    func setClip(to localRect: CGRect) {
        clip.position = CGPoint(
            x: localRect.minX - windowOriginInScreenLocal.x,
            y: localRect.minY - windowOriginInScreenLocal.y
        )
        clip.bounds = localRect
    }

    func release() {
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }
}

/// Coordinates the 5 base perimeter strip windows (`bar`, `left`, `right`,
/// `top`, `bottom`) plus any narrow seam strip windows for multi-window tiled
/// layouts so Core Animation runs 120 Hz sweeps with minimal WindowServer
/// backing memory.
@MainActor
private final class MenuBarBlackoutStripCoordinator {
    /// The solid middle of the black menu bar, centered on the notch, with its
    /// lower corners rounded like the notch.
    private let barBody = CALayer()
    /// Pre-rendered inward top flares at each end of the bar so only their
    /// horizontal position moves during a sweep.
    private let leftFlare = CALayer()
    private let rightFlare = CALayer()
    /// The 5 fixed base perimeter strip windows.
    private let barStrip: MenuBarBlackoutStrip
    private let leftStrip: MenuBarBlackoutStrip
    private let rightStrip: MenuBarBlackoutStrip
    private let topStrip: MenuBarBlackoutStrip
    private let bottomStrip: MenuBarBlackoutStrip
    private var barClip: CALayer { barStrip.clip }
    private var leftDropClip: CALayer { leftStrip.clip }
    private var rightDropClip: CALayer { rightStrip.clip }
    private var topDropClip: CALayer { topStrip.clip }
    private var bottomDropClip: CALayer { bottomStrip.clip }
    private let topLeftCorner = CALayer()
    private let bottomLeftCorner = CALayer()
    private let leftEdgeBlack = CALayer()
    private let leftEdgeBorder = CALayer()
    private let topRightCorner = CALayer()
    private let bottomRightCorner = CALayer()
    private let rightEdgeBlack = CALayer()
    private let rightEdgeBorder = CALayer()
    private let topEdgeBlack = CALayer()
    private let topEdgeBorder = CALayer()
    private let bottomEdgeBlack = CALayer()
    private let bottomEdgeBorder = CALayer()
    private var topDynamicLayers: [CALayer] = []
    private var bottomDynamicLayers: [CALayer] = []
    private var leftDynamicLayers: [CALayer] = []
    private var rightDynamicLayers: [CALayer] = []
    private var seamStrips: [(strip: MenuBarBlackoutStrip, band: CGRect)] = []
    private var screenOrigin: CGPoint = .zero
    private var screenSize: CGSize = .zero
    private var bounds: CGRect { CGRect(origin: .zero, size: screenSize) }
    private var menuBarRect: CGRect = .zero
    private var windowRect: CGRect = .zero
    private var openings: [MenuBarBlackoutOpening] = []
    private var frameArea: CGRect = .zero
    private var leftBand: CGRect = .zero
    private var rightBand: CGRect = .zero
    private var topBand: CGRect = .zero
    private var bottomBand: CGRect = .zero
    private var renderedScale: CGFloat = 0
    private var isRevealed = false
    /// The band's current width, from one end's outer edge to the other's.
    private var wipeWidth: CGFloat = 0
    /// The camera housing, in screen-local coordinates.
    var notch: CGRect? {
        didSet {
            guard notch != oldValue, barBody.animation(forKey: "wipe") == nil else { return }
            wipeWidth = wipeWidth(revealed: isRevealed)
            wipeDrop = isRevealed ? 1 : 0
            applyVisualState(width: wipeWidth, drop: wipeDrop, settle: isRevealed ? 0 : 1)
        }
    }
    /// The notch's rounded lower corners.
    private static let notchBottomRadius: CGFloat = 10
    /// The small inward curves where the notch meets the top of the screen.
    private static let notchTopRadius: CGFloat = 6
    /// Solid overlap tucked behind `barBody` so fractional x positions never
    /// expose an anti-aliased seam between each flare and the body.
    private static let flareOverlap: CGFloat = 1
    /// How much deeper than the notch the band's shaped ends reach.
    private static let extraNotchDepth: CGFloat = 1
    /// How long the extra point below the notch takes to rise back into it
    /// at the end of a close, or grow at the start of an open, as a share of
    /// the close's usual duration.
    private static let settleShare: Double = 0.12
    /// Without a notch, how narrow the last of the band gets before it pulls
    /// up toward the top of the screen.
    private static let skinnyWidth: CGFloat = 8
    /// How far each shaped end reaches in from the band's outer edge.
    private static var endLength: CGFloat { notchTopRadius + notchBottomRadius }
    private var wipeGeneration = 0
    /// Opening starts gently out of the notch and reaches the screen's edges
    /// at full speed, with no easing out. Closing, without a notch, lands
    /// softly in the middle.
    private static let wipeInTiming = CAMediaTimingFunction(controlPoints: 0.42, 0, 1, 1)
    private static let wipeOutTiming = CAMediaTimingFunction(controlPoints: 0.5, 0, 0.2, 1)
    /// Closing into a notch glides in and, the moment the band's ends meet
    /// the notch's sides, bounces straight back off them, with no dip behind
    /// the notch: out a little way, then back in an arc, like a ball, to rest.
    /// How long the glide and the bounce take, as shares of the close's usual
    /// duration.
    private static let glideShare: Double = 0.36
    private static let bounceShare: Double = 0.35
    /// How far each end bounces back out from where it rests, in points:
    /// about 17 pt past the notch's side, since at rest its straight side
    /// sits a flare's width inside it.
    private static let bounceHeight: CGFloat = 23
    /// The band arrives faster than it bounces back, as a ball loses some
    /// speed when it bounces.
    private static let bounceRestitution: Double = 0.55

    /// Each end's offset from where it rests in the notch, in points (wider is
    /// positive), along the whole close, sampled smoothly for the animation,
    /// and how long that takes.
    private static func bounceOffsets(from start: CGFloat, glide: Double, bounce: Double,
                                      samplesPerSecond: Double = 120) -> (offsets: [CGFloat], duration: Double) {
        // An arc out and back, like a ball, over the bounce's time, reaching
        // its height.
        let height = Double(bounceHeight)
        let pull = 8 * height / (bounce * bounce)
        // Then a second, half-height bounce, under the same pull.
        let heights = [height, height / 2]
        let arcs = heights.map { (launch: sqrt(2 * pull * $0), time: sqrt(8 * $0 / pull)) }
        let arrivalSpeed = arcs[0].launch / bounceRestitution   // Points a second, inward.
        let duration = glide + arcs.reduce(0) { $0 + $1.time }
        let count = max(2, Int(duration * samplesPerSecond))
        let offsets = (0...count).map { index -> CGFloat in
            let t = duration * Double(index) / Double(count)
            if t <= glide {
                // A smooth start, arriving at the notch still moving.
                let s = t / glide
                let h00 = 2 * s * s * s - 3 * s * s + 1, h11 = s * s * s - s * s
                return CGFloat(Double(start) * h00 - arrivalSpeed * glide * h11)
            }
            var since = t - glide
            for arc in arcs {
                if since <= arc.time {
                    return CGFloat(max(0, arc.launch * since - pull * since * since / 2))
                }
                since -= arc.time
            }
            return 0
        }
        return (offsets, duration)
    }
    /// Over the window's own colors, like the border macOS draws on a dark window.
    private static let borderColor = NSColor(white: 1, alpha: 0.12).cgColor
    private static let borderWidth: CGFloat = 0.5

    private var allStrips: [MenuBarBlackoutStrip] {
        [barStrip, leftStrip, rightStrip, topStrip, bottomStrip] + seamStrips.map(\.strip)
    }
    var allPanels: [NSWindow] { allStrips.map(\.panel) }
    var activePanels: [NSWindow] { allStrips.filter(\.hasNonEmptyFrame).map(\.panel) }

    private var currentBackingScale: CGFloat {
        max(1, barStrip.panel.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
    }

    init() {
        barStrip = MenuBarBlackoutStrip(noActions: Self.noActions)
        leftStrip = MenuBarBlackoutStrip(noActions: Self.noActions)
        rightStrip = MenuBarBlackoutStrip(noActions: Self.noActions)
        topStrip = MenuBarBlackoutStrip(noActions: Self.noActions)
        bottomStrip = MenuBarBlackoutStrip(noActions: Self.noActions)

        barBody.anchorPoint = CGPoint(x: 0.5, y: 1)
        barBody.backgroundColor = NSColor.black.cgColor
        barBody.cornerCurve = .circular
        barBody.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]

        leftFlare.anchorPoint = CGPoint(x: 0, y: 1)
        leftFlare.contentsGravity = .resize
        rightFlare.anchorPoint = CGPoint(x: 1, y: 1)
        rightFlare.contentsGravity = .resize
        barClip.addSublayer(barBody)
        barClip.addSublayer(leftFlare)
        barClip.addSublayer(rightFlare)

        for blackStrip in [leftEdgeBlack, rightEdgeBlack, topEdgeBlack, bottomEdgeBlack] {
            blackStrip.backgroundColor = NSColor.black.cgColor
        }
        for borderStrip in [leftEdgeBorder, rightEdgeBorder, topEdgeBorder, bottomEdgeBorder] {
            borderStrip.backgroundColor = Self.borderColor
        }
        for sublayer in [topLeftCorner, bottomLeftCorner, leftEdgeBlack, leftEdgeBorder] {
            leftDropClip.addSublayer(sublayer)
        }
        for sublayer in [topRightCorner, bottomRightCorner, rightEdgeBlack, rightEdgeBorder] {
            rightDropClip.addSublayer(sublayer)
        }
        for sublayer in [topEdgeBlack, topEdgeBorder] {
            topDropClip.addSublayer(sublayer)
        }
        for sublayer in [bottomEdgeBlack, bottomEdgeBorder] {
            bottomDropClip.addSublayer(sublayer)
        }

        let allLayers = [
            barBody, leftFlare, rightFlare,
            topLeftCorner, bottomLeftCorner, leftEdgeBlack, leftEdgeBorder,
            topRightCorner, bottomRightCorner, rightEdgeBlack, rightEdgeBorder,
            topEdgeBlack, topEdgeBorder, bottomEdgeBlack, bottomEdgeBorder
        ]
        for item in allLayers {
            if item !== barBody && item !== leftFlare && item !== rightFlare {
                item.anchorPoint = .zero
            }
            item.actions = Self.noActions
        }
        barStrip.stripView.onBackingScaleChanged = { [weak self] in
            self?.handleBackingScaleChanged()
        }
        ensureFlareImages(scale: currentBackingScale)
    }

    private static let noActions: [String: CAAction] = [
        "position": NSNull(), "bounds": NSNull(), "frame": NSNull(),
        "cornerRadius": NSNull(), "contents": NSNull(), "hidden": NSNull()
    ]

    private func handleBackingScaleChanged() {
        let scale = currentBackingScale
        guard scale != renderedScale else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ensureFlareImages(scale: scale)
        if !openings.isEmpty {
            rebuildFrameLayers(menuBar: menuBarRect, window: windowRect,
                               openings: openings, scale: scale)
            configureBaseStripWindows(menuBar: menuBarRect)
            applyVisualState(width: wipeWidth, drop: wipeDrop, settle: isRevealed ? 0 : 1)
        }
        CATransaction.commit()
    }

    private func ensureFlareImages(scale: CGFloat) {
        renderedScale = scale
        leftFlare.contents = Self.makeFlareImage(rightSide: false, scale: scale)
        leftFlare.contentsScale = scale
        rightFlare.contents = Self.makeFlareImage(rightSide: true, scale: scale)
        rightFlare.contentsScale = scale
    }

    private static func makeFlareImage(rightSide: Bool, scale: CGFloat) -> CGImage? {
        let totalWidth = notchTopRadius + flareOverlap
        let pw = max(1, Int((totalWidth * scale).rounded()))
        let ph = max(1, Int((notchTopRadius * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: CGFloat(pw) / totalWidth, y: CGFloat(ph) / notchTopRadius)
        let fh = notchTopRadius * quarterCircle
        let path = CGMutablePath()
        if !rightSide {
            path.move(to: CGPoint(x: 0, y: notchTopRadius))
            path.addCurve(to: CGPoint(x: notchTopRadius, y: 0),
                          control1: CGPoint(x: fh, y: notchTopRadius),
                          control2: CGPoint(x: notchTopRadius, y: fh))
            path.addLine(to: CGPoint(x: totalWidth, y: 0))
            path.addLine(to: CGPoint(x: totalWidth, y: notchTopRadius))
            path.closeSubpath()
        } else {
            path.move(to: .zero)
            path.addLine(to: CGPoint(x: flareOverlap, y: 0))
            path.addCurve(to: CGPoint(x: totalWidth, y: notchTopRadius),
                          control1: CGPoint(x: flareOverlap, y: fh),
                          control2: CGPoint(x: totalWidth - fh, y: notchTopRadius))
            path.addLine(to: CGPoint(x: 0, y: notchTopRadius))
            path.closeSubpath()
        }
        context.addPath(path)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath()
        return context.makeImage()
    }

    private static func makeCornerImage(tileRect: CGRect, frameArea: CGRect, opening: CGRect,
                                        radius: CGFloat, scale: CGFloat) -> CGImage? {
        guard tileRect.width > 0, tileRect.height > 0 else { return nil }
        let pw = max(1, Int((tileRect.width * scale).rounded()))
        let ph = max(1, Int((tileRect.height * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: CGFloat(pw) / tileRect.width, y: CGFloat(ph) / tileRect.height)
        context.translateBy(x: -tileRect.minX, y: -tileRect.minY)
        let blackPath = CGMutablePath()
        blackPath.addRect(frameArea)
        blackPath.addPath(roundedRect(opening, radius: radius))
        context.addPath(blackPath)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fillPath(using: .evenOdd)
        let inset = borderWidth / 2
        let strokePath = roundedRect(opening.insetBy(dx: inset, dy: inset), radius: max(0, radius - inset))
        context.addPath(strokePath)
        context.setStrokeColor(borderColor)
        context.setLineWidth(borderWidth)
        context.strokePath()
        return context.makeImage()
    }

    /// Renders a black tile punched with one or more rounded window openings
    /// and subtle borders along each exposed curve and gap edge, masking out
    /// neighboring openings individually so triple overlaps never invert parity.
    private static func makeTileImage(tileRect: CGRect, frameArea: CGRect,
                                      openings: [MenuBarBlackoutOpening], scale: CGFloat) -> CGImage? {
        guard tileRect.width > 0, tileRect.height > 0 else { return nil }
        let pw = max(1, Int((tileRect.width * scale).rounded()))
        let ph = max(1, Int((tileRect.height * scale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.scaleBy(x: CGFloat(pw) / tileRect.width, y: CGFloat(ph) / tileRect.height)
        context.translateBy(x: -tileRect.minX, y: -tileRect.minY)
        let fillRect = tileRect.intersection(frameArea)
        guard !fillRect.isNull, !fillRect.isEmpty else { return context.makeImage() }

        let nearby = openings.filter { $0.rect.insetBy(dx: -2, dy: -2).intersects(tileRect) }
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(fillRect)
        context.setBlendMode(.clear)
        for opening in nearby {
            context.addPath(roundedRect(opening.rect, radius: opening.radius))
            context.fillPath()
        }
        context.setBlendMode(.normal)
        let inset = borderWidth / 2
        let neighborExpansion = borderWidth + 0.25
        context.setStrokeColor(borderColor)
        context.setLineWidth(borderWidth)
        for (index, opening) in nearby.enumerated() {
            context.saveGState()
            context.clip(to: tileRect)
            for (otherIndex, other) in nearby.enumerated() where otherIndex != index {
                let expanded = other.rect.insetBy(dx: -neighborExpansion, dy: -neighborExpansion)
                guard expanded.intersects(tileRect) else { continue }
                let mask = CGMutablePath()
                mask.addRect(tileRect)
                mask.addPath(roundedRect(expanded, radius: other.radius + neighborExpansion))
                context.addPath(mask)
                context.clip(using: .evenOdd)
            }
            let strokeRect = opening.rect.insetBy(dx: inset, dy: inset)
            context.addPath(roundedRect(strokeRect, radius: max(0, opening.radius - inset)))
            context.strokePath()
            context.restoreGState()
        }
        return context.makeImage()
    }

    private static func mergeIntervals(_ intervals: [(CGFloat, CGFloat)]) -> [(CGFloat, CGFloat)] {
        guard !intervals.isEmpty else { return [] }
        let sorted = intervals.sorted { $0.0 < $1.0 }
        var merged: [(CGFloat, CGFloat)] = [sorted[0]]
        for interval in sorted.dropFirst() {
            if interval.0 <= merged[merged.count - 1].1 + 0.01 {
                merged[merged.count - 1].1 = max(merged[merged.count - 1].1, interval.1)
            } else {
                merged.append(interval)
            }
        }
        return merged
    }

    private static func mergeRects(_ rects: [CGRect]) -> [CGRect] {
        var merged = rects.filter { !$0.isEmpty }
        var changed = true
        while changed {
            changed = false
            var next: [CGRect] = []
            for rect in merged {
                if let index = next.firstIndex(where: { $0.insetBy(dx: -0.01, dy: -0.01).intersects(rect) }) {
                    next[index] = next[index].union(rect)
                    changed = true
                } else {
                    next.append(rect)
                }
            }
            merged = next
        }
        return merged
    }

    private var menuBarHeight: CGFloat { menuBarRect.isEmpty ? 0 : bounds.maxY - menuBarRect.minY }

    /// Wide enough that both shaped ends are past the screen's edges.
    private var revealedWidth: CGFloat { bounds.width + 2 * Self.endLength }

    /// Fully open, or closed: exactly as wide as the notch, where it's hidden
    /// behind it, or a small notch shape in the middle without one.
    private func wipeWidth(revealed: Bool) -> CGFloat {
        if revealed { return revealedWidth }
        // Without a notch, the last of it shrinks away to nothing.
        return notch.map { max(2 * Self.endLength, $0.width) } ?? 0
    }

    /// The band's depth for a width: a point deeper than the notch, so as it
    /// docks the notch looks a point taller, and when open at least the whole
    /// black bar. Changes in step with the width.
    private func wipeDepth(width: CGFloat) -> CGFloat {
        guard let notch else { return menuBarHeight }
        // Open, it covers the whole black bar, which reaches down to the
        // filling window's top and can be a point or two deeper than the
        // menu bar, or else a sliver of wallpaper shows below it.
        // Docked in the notch, it's a point deeper than the notch.
        let dockedDepth = notch.height + Self.extraNotchDepth
        let openDepth = max(dockedDepth, menuBarHeight)
        return dockedDepth + (openDepth - dockedDepth) * openness(width: width)
    }

    private func barDepth(width: CGFloat, settle: CGFloat = 0) -> CGFloat {
        let lift = notch == nil ? min(1, max(0, width) / Self.skinnyWidth) : 1
        return max(0, (wipeDepth(width: width) - (notch == nil ? 0 : Self.extraNotchDepth * settle)) * lift)
    }

    /// How far open the band is, from 0 docked in the notch to 1 fully open.
    private func openness(width: CGFloat) -> CGFloat {
        let closed = wipeWidth(revealed: false), open = wipeWidth(revealed: true)
        return min(1, max(0, (width - closed) / max(1, open - closed)))
    }

    /// How far below the menu bar the black has grown, from 0 to 1: the black
    /// in the window's rounded top corners and the side strips. It grows down
    /// out of the bar once the bar is nearly open, and pulls back up into it
    /// before the bar closes.
    private var wipeDrop: CGFloat = 0
    /// How long the black takes to grow down as the bar finishes opening, as
    /// a share of the opening's usual duration, and how far through the
    /// bar's sweep it starts. (0.48 of the 0.85 s opening is 0.4 s.)
    private static let dropShare: Double = 0.48
    // Where the bar is, as a share of its way out, when the black starts
    // growing down: tuned by eye to just as it reaches the screen's edges.
    private static let dropStartPosition: Double = 0.9947
    /// How long the black takes to pull back up as the bar starts to close,
    /// as a share of the close's glide.
    private static let dropRetract: Double = 0.45
    /// A cubic curve's handle for a quarter circle.
    private static let quarterCircle: CGFloat = 0.5523

    /// The band's outer edges for a width, and how far its ends' inward
    /// curves and rounded corners have shrunk (1 is full size).
    private func bandEdges(width: CGFloat) -> (left: CGFloat, right: CGFloat, shrink: CGFloat) {
        // Without a notch, once it's down to just its two ends it keeps
        // narrowing, its curves shrinking to fit.
        let shrink = notch == nil ? min(1, max(0, width) / (2 * Self.endLength)) : 1
        let center = notch?.midX ?? bounds.midX
        let half = max(width, 2 * Self.endLength * shrink) / 2
        return (center - half, center + half, shrink)
    }

    /// How much of the black below the menu bar shows for a band `width`
    /// wide: between the band's straight sides, growing down from the bar
    /// `drop` of the way down the screen.
    private func dropRect(width: CGFloat, drop: CGFloat) -> CGRect {
        let (left, right, shrink) = bandEdges(width: width)
        let flare = Self.notchTopRadius * shrink
        let barBottom = bounds.maxY - menuBarHeight
        let reach = max(0, barBottom - bounds.minY) * min(1, max(0, drop))
        return CGRect(x: left + flare, y: barBottom - reach, width: max(0, right - left - 2 * flare), height: reach)
    }

    private func barLayout(width: CGFloat, settle: CGFloat) -> (
        centerX: CGFloat, top: CGFloat, depth: CGFloat,
        left: CGFloat, right: CGFloat, flare: CGFloat,
        bodyWidth: CGFloat, cornerRadius: CGFloat, shrink: CGFloat
    ) {
        let (left, right, shrink) = bandEdges(width: width)
        let centerX = (left + right) / 2
        let depth = barDepth(width: width, settle: settle)
        let flare = Self.notchTopRadius * shrink
        let corner = Self.notchBottomRadius * shrink
        let bodyWidth = max(0, right - left - 2 * flare)
        let cornerRadius = min(corner, depth / 2, bodyWidth / 2)
        return (centerX, bounds.maxY, depth, left, right, flare, bodyWidth, cornerRadius, shrink)
    }

    /// Intersects a perimeter band with `dropRect`, returning a canonical zero-height
    /// rect at the band's top edge whenever nothing is visible so keyframe
    /// interpolation never jumps between unrelated coordinates.
    private static func clippedBandRect(_ band: CGRect, by dropRect: CGRect) -> CGRect {
        guard !band.isEmpty else { return .zero }
        guard dropRect.height > 0, dropRect.width > 0 else {
            return CGRect(x: band.minX, y: band.maxY, width: band.width, height: 0)
        }
        let minX = max(band.minX, min(band.maxX, dropRect.minX))
        let maxX = max(minX, min(band.maxX, dropRect.maxX))
        let maxY = max(band.minY, min(band.maxY, dropRect.maxY))
        let minY = max(band.minY, min(maxY, dropRect.minY))
        guard maxX > minX, maxY > minY else {
            return CGRect(x: band.minX, y: band.maxY, width: band.width, height: 0)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    private func applyVisualState(width: CGFloat, drop: CGFloat, settle: CGFloat) {
        let b = barLayout(width: width, settle: settle)
        barBody.position = CGPoint(x: b.centerX, y: b.top)
        barBody.bounds = CGRect(x: 0, y: 0, width: b.bodyWidth, height: b.depth)
        barBody.cornerRadius = b.cornerRadius

        let flareWidth = (Self.notchTopRadius + Self.flareOverlap) * b.shrink
        let flareBounds = CGRect(x: 0, y: 0, width: flareWidth, height: b.flare)
        leftFlare.position = CGPoint(x: b.left, y: b.top)
        leftFlare.bounds = flareBounds
        rightFlare.position = CGPoint(x: b.right, y: b.top)
        rightFlare.bounds = flareBounds

        let dr = dropRect(width: width, drop: drop)
        leftStrip.setClip(to: Self.clippedBandRect(leftBand, by: dr))
        rightStrip.setClip(to: Self.clippedBandRect(rightBand, by: dr))
        topStrip.setClip(to: Self.clippedBandRect(topBand, by: dr))
        bottomStrip.setClip(to: Self.clippedBandRect(bottomBand, by: dr))
        for entry in seamStrips {
            entry.strip.setClip(to: Self.clippedBandRect(entry.band, by: dr))
        }
    }

    private func clearDynamicLayers() {
        for layer in topDynamicLayers + bottomDynamicLayers + leftDynamicLayers + rightDynamicLayers {
            layer.removeFromSuperlayer()
        }
        topDynamicLayers.removeAll()
        bottomDynamicLayers.removeAll()
        leftDynamicLayers.removeAll()
        rightDynamicLayers.removeAll()
        for entry in seamStrips {
            entry.strip.release()
        }
        seamStrips.removeAll()
    }

    func releaseAll() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        clearDynamicLayers()
        for item in [topLeftCorner, bottomLeftCorner, topRightCorner, bottomRightCorner, leftFlare, rightFlare] {
            item.contents = nil
        }
        openings.removeAll()
        for strip in [barStrip, leftStrip, rightStrip, topStrip, bottomStrip] {
            strip.release()
        }
        CATransaction.commit()
    }

    private func configureBaseStripWindows(menuBar: CGRect) {
        let barWindowHeight = max(menuBar.height, notch.map { $0.height + Self.extraNotchDepth } ?? 0)
        let barWindowLocal = barWindowHeight > 0
            ? CGRect(x: 0, y: screenSize.height - barWindowHeight, width: screenSize.width, height: barWindowHeight)
            : .zero
        barStrip.configureWindow(screenOrigin: screenOrigin, localRect: barWindowLocal)
        leftStrip.configureWindow(screenOrigin: screenOrigin, localRect: leftBand)
        rightStrip.configureWindow(screenOrigin: screenOrigin, localRect: rightBand)
        topStrip.configureWindow(screenOrigin: screenOrigin, localRect: topBand)
        bottomStrip.configureWindow(screenOrigin: screenOrigin, localRect: bottomBand)
        barStrip.setClip(to: menuBar)
    }

    private func addDynamicLayer(to parent: CALayer, tracking: inout [CALayer], frame: CGRect,
                                 contents: CGImage? = nil, color: CGColor? = nil, scale: CGFloat = 1) {
        guard frame.width > 0, frame.height > 0 else { return }
        let item = CALayer()
        item.anchorPoint = .zero
        item.actions = Self.noActions
        item.frame = frame
        if let contents {
            item.contents = contents
            item.contentsScale = scale
        } else if let color {
            item.backgroundColor = color
        }
        parent.addSublayer(item)
        tracking.append(item)
    }

    private func addSeamClip(band: CGRect, contents: CGImage?, scale: CGFloat) {
        guard band.width > 0, band.height > 0, let contents else { return }
        let strip = MenuBarBlackoutStrip(noActions: Self.noActions)
        guard strip.configureWindow(screenOrigin: screenOrigin, localRect: band) else {
            strip.release()
            return
        }
        let tile = CALayer()
        tile.anchorPoint = .zero
        tile.actions = Self.noActions
        tile.frame = band
        tile.contents = contents
        tile.contentsScale = scale
        strip.clip.addSublayer(tile)
        seamStrips.append((strip: strip, band: band))
    }

    private func rebuildFrameLayers(menuBar: CGRect, window: CGRect,
                                    openings: [MenuBarBlackoutOpening], scale: CGFloat) {
        clearDynamicLayers()
        frameArea = CGRect(x: window.minX, y: window.minY, width: window.width,
                           height: max(0, menuBar.minY - window.minY))
        let allSublayers = [
            topLeftCorner, bottomLeftCorner, leftEdgeBlack, leftEdgeBorder,
            topRightCorner, bottomRightCorner, rightEdgeBlack, rightEdgeBorder,
            topEdgeBlack, topEdgeBorder, bottomEdgeBlack, bottomEdgeBorder
        ]
        guard !frameArea.isEmpty, !openings.isEmpty else {
            leftBand = .zero; rightBand = .zero; topBand = .zero; bottomBand = .zero
            for layer in allSublayers { layer.frame = .zero }
            for corner in [topLeftCorner, bottomLeftCorner, topRightCorner, bottomRightCorner] {
                corner.contents = nil
            }
            return
        }

        if openings.count == 1 {
            let opening = openings[0].rect
            let radius = openings[0].radius
            let ext = min(radius > 0 ? ceil(radius * 1.6) + 2 : 2,
                          floor(max(0, opening.width) / 2),
                          floor(max(0, opening.height) / 2))
            let leftMaxX = min(frameArea.maxX, max(frameArea.minX, ceil(opening.minX + ext)))
            let rightMinX = max(leftMaxX, min(frameArea.maxX, floor(opening.maxX - ext)))
            let tlMinY = max(frameArea.minY, min(frameArea.maxY, floor(opening.maxY - ext)))
            let blMaxY = min(tlMinY, max(frameArea.minY, ceil(opening.minY + ext)))

            leftBand = CGRect(x: frameArea.minX, y: frameArea.minY,
                              width: leftMaxX - frameArea.minX, height: frameArea.height)
            rightBand = CGRect(x: rightMinX, y: frameArea.minY,
                               width: frameArea.maxX - rightMinX, height: frameArea.height)
            let centerWidth = max(0, rightMinX - leftMaxX)
            let topBandMinY = max(blMaxY, min(frameArea.maxY, opening.maxY - Self.borderWidth))
            topBand = CGRect(x: leftMaxX, y: topBandMinY, width: centerWidth, height: frameArea.maxY - topBandMinY)
            let bottomBandMaxY = max(frameArea.minY, min(topBandMinY, opening.minY + Self.borderWidth))
            bottomBand = CGRect(x: leftMaxX, y: frameArea.minY, width: centerWidth, height: bottomBandMaxY - frameArea.minY)

            func setCorner(_ layer: CALayer, _ rect: CGRect) {
                if rect.width > 0, rect.height > 0 {
                    layer.frame = rect
                    layer.contents = Self.makeCornerImage(tileRect: rect, frameArea: frameArea,
                                                          opening: opening, radius: radius, scale: scale)
                    layer.contentsScale = scale
                } else {
                    layer.frame = .zero
                    layer.contents = nil
                }
            }
            func setStrip(_ layer: CALayer, _ rect: CGRect) {
                layer.frame = (rect.width > 0 && rect.height > 0) ? rect : .zero
            }

            let tlRect = CGRect(x: leftBand.minX, y: tlMinY, width: leftBand.width, height: frameArea.maxY - tlMinY)
            let blRect = CGRect(x: leftBand.minX, y: frameArea.minY, width: leftBand.width, height: blMaxY - frameArea.minY)
            let trRect = CGRect(x: rightBand.minX, y: tlMinY, width: rightBand.width, height: frameArea.maxY - tlMinY)
            let brRect = CGRect(x: rightBand.minX, y: frameArea.minY, width: rightBand.width, height: blMaxY - frameArea.minY)
            setCorner(topLeftCorner, tlRect)
            setCorner(bottomLeftCorner, blRect)
            setCorner(topRightCorner, trRect)
            setCorner(bottomRightCorner, brRect)

            let midY = blMaxY, midH = max(0, tlMinY - blMaxY)
            let leftBlackX1 = max(leftBand.minX, min(leftBand.maxX, opening.minX))
            let leftBorderX1 = max(leftBlackX1, min(leftBand.maxX, opening.minX + Self.borderWidth))
            setStrip(leftEdgeBlack, CGRect(x: leftBand.minX, y: midY, width: leftBlackX1 - leftBand.minX, height: midH))
            setStrip(leftEdgeBorder, CGRect(x: leftBlackX1, y: midY, width: leftBorderX1 - leftBlackX1, height: midH))

            let rightBlackX0 = max(rightBand.minX, min(rightBand.maxX, opening.maxX))
            let rightBorderX0 = min(rightBlackX0, max(rightBand.minX, opening.maxX - Self.borderWidth))
            setStrip(rightEdgeBlack, CGRect(x: rightBlackX0, y: midY, width: rightBand.maxX - rightBlackX0, height: midH))
            setStrip(rightEdgeBorder, CGRect(x: rightBorderX0, y: midY, width: rightBlackX0 - rightBorderX0, height: midH))

            let topSplitY = max(topBand.minY, min(topBand.maxY, opening.maxY))
            setStrip(topEdgeBlack, CGRect(x: topBand.minX, y: topSplitY, width: topBand.width, height: topBand.maxY - topSplitY))
            setStrip(topEdgeBorder, CGRect(x: topBand.minX, y: topBand.minY, width: topBand.width, height: topSplitY - topBand.minY))

            let bottomSplitY = max(bottomBand.minY, min(bottomBand.maxY, opening.minY))
            setStrip(bottomEdgeBlack, CGRect(x: bottomBand.minX, y: bottomBand.minY, width: bottomBand.width, height: bottomSplitY - bottomBand.minY))
            setStrip(bottomEdgeBorder, CGRect(x: bottomBand.minX, y: bottomSplitY, width: bottomBand.width, height: bottomBand.maxY - bottomSplitY))
            return
        }

        // Multi-window tiled layout: keep outer bands strictly thin (splitting
        // straight edge strips around junctions) and place every junction tile
        // and interior gap strip into its own narrow seam clip.
        let maxR = openings.map(\.radius).max() ?? 0
        let ext = min(maxR > 0 ? ceil(maxR * 1.6) + 2 : 2,
                      floor(frameArea.width / 2),
                      floor(frameArea.height / 2))
        let leftMaxX = min(frameArea.maxX, max(frameArea.minX, ceil(frameArea.minX + MenuBarBlackoutDecision.sideFrame + ext)))
        let rightMinX = max(leftMaxX, min(frameArea.maxX, floor(frameArea.maxX - MenuBarBlackoutDecision.sideFrame - ext)))
        let tlMinY = max(frameArea.minY, min(frameArea.maxY, floor(frameArea.maxY - MenuBarBlackoutDecision.topCover - ext)))
        let blMaxY = min(tlMinY, max(frameArea.minY, ceil(frameArea.minY + ext)))

        leftBand = CGRect(x: frameArea.minX, y: frameArea.minY,
                          width: leftMaxX - frameArea.minX, height: frameArea.height)
        rightBand = CGRect(x: rightMinX, y: frameArea.minY,
                           width: frameArea.maxX - rightMinX, height: frameArea.height)
        let centerWidth = max(0, rightMinX - leftMaxX)
        let midY = blMaxY, midH = max(0, tlMinY - blMaxY)

        func setMultiCorner(_ layer: CALayer, _ rect: CGRect) {
            if rect.width > 0, rect.height > 0 {
                layer.frame = rect
                layer.contents = Self.makeTileImage(tileRect: rect, frameArea: frameArea,
                                                    openings: openings, scale: scale)
                layer.contentsScale = scale
            } else {
                layer.frame = .zero
                layer.contents = nil
            }
        }
        func setStrip(_ layer: CALayer, _ rect: CGRect) {
            layer.frame = (rect.width > 0 && rect.height > 0) ? rect : .zero
        }

        let tlRect = CGRect(x: leftBand.minX, y: tlMinY, width: leftBand.width, height: frameArea.maxY - tlMinY)
        let blRect = CGRect(x: leftBand.minX, y: frameArea.minY, width: leftBand.width, height: blMaxY - frameArea.minY)
        let trRect = CGRect(x: rightBand.minX, y: tlMinY, width: rightBand.width, height: frameArea.maxY - tlMinY)
        let brRect = CGRect(x: rightBand.minX, y: frameArea.minY, width: rightBand.width, height: blMaxY - frameArea.minY)
        setMultiCorner(topLeftCorner, tlRect)
        setMultiCorner(bottomLeftCorner, blRect)
        setMultiCorner(topRightCorner, trRect)
        setMultiCorner(bottomRightCorner, brRect)

        // Top edge: detect uncovered vertical seams reaching into [tlMinY, frameArea.maxY].
        var rawTopIntervals: [(CGFloat, CGFloat)] = []
        for (index, opening) in openings.enumerated() where opening.rect.maxY >= tlMinY {
            for x in [opening.rect.minX, opening.rect.maxX] where x > leftMaxX - ext && x < rightMinX + ext {
                let deeplySpanned = openings.enumerated().contains { otherIndex, other in
                    otherIndex != index
                        && other.rect.minX <= x - other.radius
                        && other.rect.maxX >= x + other.radius
                        && other.rect.maxY >= frameArea.maxY - MenuBarBlackoutDecision.topCover - 0.1
                }
                if !deeplySpanned {
                    let lo = max(leftMaxX, floor(x - ext))
                    let hi = min(rightMinX, ceil(x + ext))
                    if hi > lo { rawTopIntervals.append((lo, hi)) }
                }
            }
        }
        let topIntervals = Self.mergeIntervals(rawTopIntervals)
        let defaultTopSplit = max(blMaxY, min(frameArea.maxY, frameArea.maxY - MenuBarBlackoutDecision.topCover))
        if topIntervals.isEmpty {
            let topBandMinY = max(blMaxY, min(frameArea.maxY, defaultTopSplit - Self.borderWidth))
            topBand = CGRect(x: leftMaxX, y: topBandMinY, width: centerWidth, height: frameArea.maxY - topBandMinY)
            setStrip(topEdgeBlack, CGRect(x: topBand.minX, y: defaultTopSplit, width: topBand.width, height: topBand.maxY - defaultTopSplit))
            setStrip(topEdgeBorder, CGRect(x: topBand.minX, y: topBand.minY, width: topBand.width, height: defaultTopSplit - topBand.minY))
        } else {
            topEdgeBlack.frame = .zero
            topEdgeBorder.frame = .zero
            var spans: [(lo: CGFloat, hi: CGFloat, splitY: CGFloat)] = []
            var cursor = leftMaxX
            for (lo, hi) in topIntervals {
                if lo > cursor {
                    let midX = (cursor + lo) / 2
                    let splitY = openings
                        .filter { $0.rect.minX <= midX && $0.rect.maxX >= midX && $0.rect.maxY >= tlMinY }
                        .map(\.rect.maxY)
                        .max() ?? defaultTopSplit
                    spans.append((cursor, lo, min(frameArea.maxY, max(blMaxY, splitY))))
                }
                let tileRect = CGRect(x: lo, y: tlMinY, width: hi - lo, height: frameArea.maxY - tlMinY)
                addSeamClip(band: tileRect,
                            contents: Self.makeTileImage(tileRect: tileRect, frameArea: frameArea, openings: openings, scale: scale),
                            scale: scale)
                cursor = hi
            }
            if cursor < rightMinX {
                let midX = (cursor + rightMinX) / 2
                let splitY = openings
                    .filter { $0.rect.minX <= midX && $0.rect.maxX >= midX && $0.rect.maxY >= tlMinY }
                    .map(\.rect.maxY)
                    .max() ?? defaultTopSplit
                spans.append((cursor, rightMinX, min(frameArea.maxY, max(blMaxY, splitY))))
            }
            let lowestSplit = spans.map(\.splitY).min() ?? defaultTopSplit
            let topBandMinY = max(blMaxY, min(frameArea.maxY, lowestSplit - Self.borderWidth))
            topBand = CGRect(x: leftMaxX, y: topBandMinY, width: centerWidth, height: frameArea.maxY - topBandMinY)
            for span in spans {
                let borderY0 = max(topBandMinY, span.splitY - Self.borderWidth)
                addDynamicLayer(to: topDropClip, tracking: &topDynamicLayers,
                                frame: CGRect(x: span.lo, y: span.splitY, width: span.hi - span.lo, height: frameArea.maxY - span.splitY),
                                color: NSColor.black.cgColor)
                addDynamicLayer(to: topDropClip, tracking: &topDynamicLayers,
                                frame: CGRect(x: span.lo, y: borderY0, width: span.hi - span.lo, height: span.splitY - borderY0),
                                color: Self.borderColor)
            }
        }

        // Bottom edge: detect uncovered vertical seams reaching into [frameArea.minY, blMaxY].
        var rawBottomIntervals: [(CGFloat, CGFloat)] = []
        for (index, opening) in openings.enumerated() where opening.rect.minY <= blMaxY {
            for x in [opening.rect.minX, opening.rect.maxX] where x > leftMaxX - ext && x < rightMinX + ext {
                let deeplySpanned = openings.enumerated().contains { otherIndex, other in
                    otherIndex != index
                        && other.rect.minX <= x - other.radius
                        && other.rect.maxX >= x + other.radius
                        && other.rect.minY <= frameArea.minY + 0.1
                }
                if !deeplySpanned {
                    let lo = max(leftMaxX, floor(x - ext))
                    let hi = min(rightMinX, ceil(x + ext))
                    if hi > lo { rawBottomIntervals.append((lo, hi)) }
                }
            }
        }
        let bottomIntervals = Self.mergeIntervals(rawBottomIntervals)
        let topBandFloor = topBand.isEmpty ? frameArea.maxY : topBand.minY
        if bottomIntervals.isEmpty {
            let bottomBandMaxY = max(frameArea.minY, min(topBandFloor, frameArea.minY + Self.borderWidth))
            bottomBand = CGRect(x: leftMaxX, y: frameArea.minY, width: centerWidth, height: bottomBandMaxY - frameArea.minY)
            bottomEdgeBlack.frame = .zero
            setStrip(bottomEdgeBorder, CGRect(x: bottomBand.minX, y: bottomBand.minY, width: bottomBand.width, height: bottomBand.height))
        } else {
            bottomEdgeBlack.frame = .zero
            bottomEdgeBorder.frame = .zero
            var spans: [(lo: CGFloat, hi: CGFloat, splitY: CGFloat)] = []
            var cursor = leftMaxX
            for (lo, hi) in bottomIntervals {
                if lo > cursor {
                    let midX = (cursor + lo) / 2
                    let splitY = openings
                        .filter { $0.rect.minX <= midX && $0.rect.maxX >= midX && $0.rect.minY <= blMaxY }
                        .map(\.rect.minY)
                        .min() ?? frameArea.minY
                    spans.append((cursor, lo, max(frameArea.minY, min(topBandFloor, splitY))))
                }
                let tileRect = CGRect(x: lo, y: frameArea.minY, width: hi - lo, height: blMaxY - frameArea.minY)
                addSeamClip(band: tileRect,
                            contents: Self.makeTileImage(tileRect: tileRect, frameArea: frameArea, openings: openings, scale: scale),
                            scale: scale)
                cursor = hi
            }
            if cursor < rightMinX {
                let midX = (cursor + rightMinX) / 2
                let splitY = openings
                    .filter { $0.rect.minX <= midX && $0.rect.maxX >= midX && $0.rect.minY <= blMaxY }
                    .map(\.rect.minY)
                    .min() ?? frameArea.minY
                spans.append((cursor, rightMinX, max(frameArea.minY, min(topBandFloor, splitY))))
            }
            let highestSplit = spans.map(\.splitY).max() ?? frameArea.minY
            let bottomBandMaxY = max(frameArea.minY, min(topBandFloor, highestSplit + Self.borderWidth))
            bottomBand = CGRect(x: leftMaxX, y: frameArea.minY, width: centerWidth, height: bottomBandMaxY - frameArea.minY)
            for span in spans {
                let borderY1 = min(bottomBandMaxY, span.splitY + Self.borderWidth)
                addDynamicLayer(to: bottomDropClip, tracking: &bottomDynamicLayers,
                                frame: CGRect(x: span.lo, y: frameArea.minY, width: span.hi - span.lo, height: span.splitY - frameArea.minY),
                                color: NSColor.black.cgColor)
                addDynamicLayer(to: bottomDropClip, tracking: &bottomDynamicLayers,
                                frame: CGRect(x: span.lo, y: span.splitY, width: span.hi - span.lo, height: borderY1 - span.splitY),
                                color: Self.borderColor)
            }
        }

        // Left edge: detect uncovered horizontal seams reaching into [frameArea.minX, leftMaxX].
        var rawLeftIntervals: [(CGFloat, CGFloat)] = []
        for (index, opening) in openings.enumerated() where opening.rect.minX <= leftMaxX {
            for y in [opening.rect.minY, opening.rect.maxY] where y > blMaxY - ext && y < tlMinY + ext {
                let deeplySpanned = openings.enumerated().contains { otherIndex, other in
                    otherIndex != index
                        && other.rect.minY <= y - other.radius
                        && other.rect.maxY >= y + other.radius
                        && other.rect.minX <= frameArea.minX + MenuBarBlackoutDecision.sideFrame + 0.1
                }
                if !deeplySpanned {
                    let lo = max(blMaxY, floor(y - ext))
                    let hi = min(tlMinY, ceil(y + ext))
                    if hi > lo { rawLeftIntervals.append((lo, hi)) }
                }
            }
        }
        let leftIntervals = Self.mergeIntervals(rawLeftIntervals)
        let defaultLeftSplit = max(leftBand.minX, min(leftBand.maxX, frameArea.minX + MenuBarBlackoutDecision.sideFrame))
        if leftIntervals.isEmpty {
            let leftBorderX1 = max(defaultLeftSplit, min(leftBand.maxX, defaultLeftSplit + Self.borderWidth))
            setStrip(leftEdgeBlack, CGRect(x: leftBand.minX, y: midY, width: defaultLeftSplit - leftBand.minX, height: midH))
            setStrip(leftEdgeBorder, CGRect(x: defaultLeftSplit, y: midY, width: leftBorderX1 - defaultLeftSplit, height: midH))
        } else {
            leftEdgeBlack.frame = .zero
            leftEdgeBorder.frame = .zero
            var cursor = blMaxY
            for (lo, hi) in leftIntervals {
                if lo > cursor {
                    let midYVal = (cursor + lo) / 2
                    let splitX = openings
                        .filter { $0.rect.minY <= midYVal && $0.rect.maxY >= midYVal && $0.rect.minX <= leftMaxX }
                        .map(\.rect.minX)
                        .min() ?? defaultLeftSplit
                    let clampedSplit = max(leftBand.minX, min(leftBand.maxX, splitX))
                    let borderX1 = min(leftBand.maxX, clampedSplit + Self.borderWidth)
                    addDynamicLayer(to: leftDropClip, tracking: &leftDynamicLayers,
                                    frame: CGRect(x: leftBand.minX, y: cursor, width: clampedSplit - leftBand.minX, height: lo - cursor),
                                    color: NSColor.black.cgColor)
                    addDynamicLayer(to: leftDropClip, tracking: &leftDynamicLayers,
                                    frame: CGRect(x: clampedSplit, y: cursor, width: borderX1 - clampedSplit, height: lo - cursor),
                                    color: Self.borderColor)
                }
                let tileRect = CGRect(x: leftBand.minX, y: lo, width: leftBand.width, height: hi - lo)
                addSeamClip(band: tileRect,
                            contents: Self.makeTileImage(tileRect: tileRect, frameArea: frameArea, openings: openings, scale: scale),
                            scale: scale)
                cursor = hi
            }
            if cursor < tlMinY {
                let midYVal = (cursor + tlMinY) / 2
                let splitX = openings
                    .filter { $0.rect.minY <= midYVal && $0.rect.maxY >= midYVal && $0.rect.minX <= leftMaxX }
                    .map(\.rect.minX)
                    .min() ?? defaultLeftSplit
                let clampedSplit = max(leftBand.minX, min(leftBand.maxX, splitX))
                let borderX1 = min(leftBand.maxX, clampedSplit + Self.borderWidth)
                addDynamicLayer(to: leftDropClip, tracking: &leftDynamicLayers,
                                frame: CGRect(x: leftBand.minX, y: cursor, width: clampedSplit - leftBand.minX, height: tlMinY - cursor),
                                color: NSColor.black.cgColor)
                addDynamicLayer(to: leftDropClip, tracking: &leftDynamicLayers,
                                frame: CGRect(x: clampedSplit, y: cursor, width: borderX1 - clampedSplit, height: tlMinY - cursor),
                                color: Self.borderColor)
            }
        }

        // Right edge: detect uncovered horizontal seams reaching into [rightMinX, frameArea.maxX].
        var rawRightIntervals: [(CGFloat, CGFloat)] = []
        for (index, opening) in openings.enumerated() where opening.rect.maxX >= rightMinX {
            for y in [opening.rect.minY, opening.rect.maxY] where y > blMaxY - ext && y < tlMinY + ext {
                let deeplySpanned = openings.enumerated().contains { otherIndex, other in
                    otherIndex != index
                        && other.rect.minY <= y - other.radius
                        && other.rect.maxY >= y + other.radius
                        && other.rect.maxX >= frameArea.maxX - MenuBarBlackoutDecision.sideFrame - 0.1
                }
                if !deeplySpanned {
                    let lo = max(blMaxY, floor(y - ext))
                    let hi = min(tlMinY, ceil(y + ext))
                    if hi > lo { rawRightIntervals.append((lo, hi)) }
                }
            }
        }
        let rightIntervals = Self.mergeIntervals(rawRightIntervals)
        let defaultRightSplit = max(rightBand.minX, min(rightBand.maxX, frameArea.maxX - MenuBarBlackoutDecision.sideFrame))
        if rightIntervals.isEmpty {
            let rightBorderX0 = min(defaultRightSplit, max(rightBand.minX, defaultRightSplit - Self.borderWidth))
            setStrip(rightEdgeBlack, CGRect(x: defaultRightSplit, y: midY, width: rightBand.maxX - defaultRightSplit, height: midH))
            setStrip(rightEdgeBorder, CGRect(x: rightBorderX0, y: midY, width: defaultRightSplit - rightBorderX0, height: midH))
        } else {
            rightEdgeBlack.frame = .zero
            rightEdgeBorder.frame = .zero
            var cursor = blMaxY
            for (lo, hi) in rightIntervals {
                if lo > cursor {
                    let midYVal = (cursor + lo) / 2
                    let splitX = openings
                        .filter { $0.rect.minY <= midYVal && $0.rect.maxY >= midYVal && $0.rect.maxX >= rightMinX }
                        .map(\.rect.maxX)
                        .max() ?? defaultRightSplit
                    let clampedSplit = max(rightBand.minX, min(rightBand.maxX, splitX))
                    let borderX0 = max(rightBand.minX, clampedSplit - Self.borderWidth)
                    addDynamicLayer(to: rightDropClip, tracking: &rightDynamicLayers,
                                    frame: CGRect(x: clampedSplit, y: cursor, width: rightBand.maxX - clampedSplit, height: lo - cursor),
                                    color: NSColor.black.cgColor)
                    addDynamicLayer(to: rightDropClip, tracking: &rightDynamicLayers,
                                    frame: CGRect(x: borderX0, y: cursor, width: clampedSplit - borderX0, height: lo - cursor),
                                    color: Self.borderColor)
                }
                let tileRect = CGRect(x: rightBand.minX, y: lo, width: rightBand.width, height: hi - lo)
                addSeamClip(band: tileRect,
                            contents: Self.makeTileImage(tileRect: tileRect, frameArea: frameArea, openings: openings, scale: scale),
                            scale: scale)
                cursor = hi
            }
            if cursor < tlMinY {
                let midYVal = (cursor + tlMinY) / 2
                let splitX = openings
                    .filter { $0.rect.minY <= midYVal && $0.rect.maxY >= midYVal && $0.rect.maxX >= rightMinX }
                    .map(\.rect.maxX)
                    .max() ?? defaultRightSplit
                let clampedSplit = max(rightBand.minX, min(rightBand.maxX, splitX))
                let borderX0 = max(rightBand.minX, clampedSplit - Self.borderWidth)
                addDynamicLayer(to: rightDropClip, tracking: &rightDynamicLayers,
                                frame: CGRect(x: clampedSplit, y: cursor, width: rightBand.maxX - clampedSplit, height: tlMinY - cursor),
                                color: NSColor.black.cgColor)
                addDynamicLayer(to: rightDropClip, tracking: &rightDynamicLayers,
                                frame: CGRect(x: borderX0, y: cursor, width: clampedSplit - borderX0, height: tlMinY - cursor),
                                color: Self.borderColor)
            }
        }

        // Interior 2D corner junctions and narrow straight gap strips (only
        // created when interior corners or 1–4 pt gaps actually exist).
        let interior = CGRect(x: leftMaxX, y: blMaxY, width: centerWidth, height: midH)
        if !interior.isEmpty {
            var rawInteriorJunctions: [CGRect] = []
            for (index, opening) in openings.enumerated() {
                let corners = [
                    CGPoint(x: opening.rect.minX, y: opening.rect.minY),
                    CGPoint(x: opening.rect.minX, y: opening.rect.maxY),
                    CGPoint(x: opening.rect.maxX, y: opening.rect.minY),
                    CGPoint(x: opening.rect.maxX, y: opening.rect.maxY)
                ]
                for pt in corners where pt.x > leftMaxX - 1 && pt.x < rightMinX + 1 && pt.y > blMaxY - 1 && pt.y < tlMinY + 1 {
                    let deeplyCovered = openings.enumerated().contains { otherIndex, other in
                        otherIndex != index
                            && other.rect.minX <= pt.x - other.radius
                            && other.rect.maxX >= pt.x + other.radius
                            && other.rect.minY <= pt.y - other.radius
                            && other.rect.maxY >= pt.y + other.radius
                    }
                    if !deeplyCovered {
                        let rect = CGRect(x: floor(pt.x - ext), y: floor(pt.y - ext),
                                          width: ceil(pt.x + ext) - floor(pt.x - ext),
                                          height: ceil(pt.y + ext) - floor(pt.y - ext)).intersection(interior)
                        if !rect.isNull && !rect.isEmpty {
                            rawInteriorJunctions.append(rect)
                        }
                    }
                }
            }
            let interiorJunctions = Self.mergeRects(rawInteriorJunctions)
            for jRect in interiorJunctions {
                addSeamClip(band: jRect,
                            contents: Self.makeTileImage(tileRect: jRect, frameArea: frameArea, openings: openings, scale: scale),
                            scale: scale)
            }

            // Detect >0.1 pt uncovered straight gap strips outside interior junctions.
            let eps: CGFloat = 0.05
            func dedup(_ values: [CGFloat], min minVal: CGFloat, max maxVal: CGFloat) -> [CGFloat] {
                let sorted = values.map { Swift.min(maxVal, Swift.max(minVal, $0)) }.sorted()
                var out: [CGFloat] = []
                for v in sorted {
                    if let last = out.last, v - last <= eps { continue }
                    out.append(v)
                }
                if let last = out.last, abs(last - maxVal) > eps { out.append(maxVal) }
                else if !out.isEmpty { out[out.count - 1] = maxVal }
                return out
            }
            var rawXs: [CGFloat] = [interior.minX, interior.maxX]
            var rawYs: [CGFloat] = [interior.minY, interior.maxY]
            for o in openings {
                rawXs.append(o.rect.minX); rawXs.append(o.rect.maxX)
                rawYs.append(o.rect.minY); rawYs.append(o.rect.maxY)
            }
            for j in interiorJunctions {
                rawXs.append(j.minX); rawXs.append(j.maxX)
                rawYs.append(j.minY); rawYs.append(j.maxY)
            }
            let xs = dedup(rawXs, min: interior.minX, max: interior.maxX)
            let ys = dedup(rawYs, min: interior.minY, max: interior.maxY)
            var rawGapRects: [CGRect] = []
            for iy in 0..<max(0, ys.count - 1) {
                let h = ys[iy + 1] - ys[iy]
                guard h > 0.1 else { continue }
                let my = (ys[iy] + ys[iy + 1]) / 2
                for ix in 0..<max(0, xs.count - 1) {
                    let w = xs[ix + 1] - xs[ix]
                    guard w > 0.1 else { continue }
                    let mx = (xs[ix] + xs[ix + 1]) / 2
                    let coveredByOpening = openings.contains { $0.rect.minX <= mx && $0.rect.maxX >= mx && $0.rect.minY <= my && $0.rect.maxY >= my }
                    let coveredByJunction = interiorJunctions.contains { $0.minX <= mx && $0.maxX >= mx && $0.minY <= my && $0.maxY >= my }
                    if !coveredByOpening && !coveredByJunction {
                        rawGapRects.append(CGRect(x: xs[ix], y: ys[iy], width: w, height: h))
                    }
                }
            }
            for gRect in Self.mergeRects(rawGapRects) {
                let band = gRect.insetBy(dx: -Self.borderWidth, dy: -Self.borderWidth).intersection(interior)
                if !band.isNull && !band.isEmpty {
                    addSeamClip(band: band,
                                contents: Self.makeTileImage(tileRect: band, frameArea: frameArea, openings: openings, scale: scale),
                                scale: scale)
                }
            }
        }
    }

    /// Where a timing curve is at `x` of the way through, as CAMediaTimingFunction would put it.
    private static func eased(_ timing: CAMediaTimingFunction, _ x: Double) -> Double {
        var a: [Float] = [0, 0], b: [Float] = [0, 0]
        timing.getControlPoint(at: 1, values: &a)
        timing.getControlPoint(at: 2, values: &b)
        let (x1, y1, x2, y2) = (Double(a[0]), Double(a[1]), Double(b[0]), Double(b[1]))
        func bezier(_ t: Double, _ p1: Double, _ p2: Double) -> Double {
            3 * (1 - t) * (1 - t) * t * p1 + 3 * (1 - t) * t * t * p2 + t * t * t
        }
        var low = 0.0, high = 1.0
        for _ in 0..<30 {
            let mid = (low + high) / 2
            if bezier(mid, x1, x2) < x { low = mid } else { high = mid }
        }
        return bezier((low + high) / 2, y1, y2)
    }

    private static func smooth(_ x: Double) -> CGFloat {
        let t = min(1, max(0, x))
        return CGFloat(t * t * (3 - 2 * t))
    }

    /// Opens the black out of the notch, or closes it back into the notch.
    /// Whether the black is sweeping in or out right now.
    var isSweeping: Bool { barBody.animation(forKey: "wipe") != nil }

    func setRevealed(_ revealed: Bool, duration: TimeInterval? = nil, completion: (() -> Void)? = nil) {
        wipeGeneration += 1
        let generation = wipeGeneration
        let wasRevealed = isRevealed
        isRevealed = revealed
        let targetWidth = wipeWidth(revealed: revealed)
        let targetDrop: CGFloat = revealed ? 1 : 0
        // Picks up from wherever an interrupted wipe had got to; otherwise from
        // where the last one ended. Black that's still fully open, such as
        // when a waiting close is called off, stays put rather than snapping
        // into the notch and sweeping out again.
        let barBottom = bounds.maxY - menuBarHeight
        let fullReach = max(1, barBottom - bounds.minY)
        let currentWidth: CGFloat, currentDrop: CGFloat
        if barBody.animation(forKey: "wipe") != nil,
           let leftX = leftFlare.presentation()?.position.x,
           let rightX = rightFlare.presentation()?.position.x {
            currentWidth = max(0, rightX - leftX)
            let sampleClip = !leftBand.isEmpty ? leftDropClip : rightDropClip
            if let clipBounds = sampleClip.presentation()?.bounds, clipBounds.height > 0.01 {
                if !frameArea.isEmpty, clipBounds.minY <= frameArea.minY + 0.5 {
                    currentDrop = 1
                } else {
                    currentDrop = min(1, max(0, (barBottom - clipBounds.minY) / fullReach))
                }
            } else {
                currentDrop = 0
            }
        } else {
            currentWidth = wipeWidth(revealed: wasRevealed)
            currentDrop = wasRevealed ? 1 : 0
        }
        wipeWidth = targetWidth
        wipeDrop = targetDrop
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [barBody, leftFlare, rightFlare, leftDropClip, rightDropClip, topDropClip, bottomDropClip]
            + seamStrips.map(\.strip.clip) {
            item.removeAnimation(forKey: "wipe")
        }
        applyVisualState(width: targetWidth, drop: targetDrop, settle: revealed ? 0 : 1)
        let distance = abs(targetWidth - currentWidth)
        guard let duration, duration > 0, distance > 0.5 || abs(targetDrop - currentDrop) > 0.01 else {
            CATransaction.setCompletionBlock { completion?() }
            CATransaction.commit()
            return
        }
        let samplesPerSecond = 120.0
        var frames: [(width: CGFloat, drop: CGFloat)] = []
        let settle = duration * Self.settleShare
        var total = duration
        let isFullClose = !revealed && notch != nil
            && abs(currentWidth - wipeWidth(revealed: true)) < 0.5
        if isFullClose {
            // The black below the bar pulls back up into it, while the bar
            // glides into the notch and bounces off it before it settles.
            let glide = duration * Self.glideShare, bounce = duration * Self.bounceShare
            // The bar holds until the black below it has fully pulled back up.
            let delay = currentDrop > 0 ? glide * Self.dropRetract : 0
            let (offsets, moveDuration) = Self.bounceOffsets(from: (currentWidth - targetWidth) / 2, glide: glide,
                                                             bounce: bounce, samplesPerSecond: samplesPerSecond)
            total = delay + moveDuration
            let count = max(2, Int(total * samplesPerSecond))
            let maxIndex = offsets.count - 1
            frames = (0...count).map { index in
                let t = total * Double(index) / Double(count)
                let moving = min(1, max(0, t - delay) / moveDuration)
                let exact = moving * Double(maxIndex)
                let low = min(maxIndex, Int(exact))
                let high = min(maxIndex, low + 1)
                let frac = CGFloat(exact - Double(low))
                let offset = offsets[low] + (offsets[high] - offsets[low]) * frac
                return (targetWidth + 2 * offset, currentDrop * (1 - Self.smooth(t / (glide * Self.dropRetract))))
            }
        } else {
            // A partial wipe takes its share of the time.
            let fullDistance = abs(wipeWidth(revealed: true) - wipeWidth(revealed: false))
            total = duration * max(0.35, Double(distance / max(1, fullDistance)))
            let timing = revealed ? Self.wipeInTiming : Self.wipeOutTiming
            // Opening grows the black down as the bar settles at the edges,
            // from the top of the screen to the bottom; closing pulls it up
            // first.
            let sweep = total
            let grow = revealed ? duration * Self.dropShare * Double(1 - currentDrop) : 0
            // The moment the bar has got that far out.
            var growStart = sweep
            if revealed {
                var low = 0.0, high = 1.0
                for _ in 0..<30 {
                    let mid = (low + high) / 2
                    if Self.eased(timing, mid) < Self.dropStartPosition { low = mid } else { high = mid }
                }
                growStart = sweep * high
            }
            total = max(sweep, growStart + grow)
            let count = max(2, Int(total * samplesPerSecond))
            frames = (0...count).map { index in
                let t = total * Double(index) / Double(count)
                let x = min(1, t / sweep)
                let width = currentWidth + (targetWidth - currentWidth) * CGFloat(Self.eased(timing, x))
                let dropProgress = revealed
                    ? (grow > 0 ? Self.smooth((t - growStart) / grow) : 1)
                    : Self.smooth(x / 0.25)
                return (width, currentDrop + (targetDrop - currentDrop) * dropProgress)
            }
        }

        let count = max(1, frames.count - 1)
        let layouts = frames.enumerated().map { index, frame in
            let t = total * Double(index) / Double(count)
            let settled = revealed ? 1 - Self.smooth(t / settle) : Self.smooth((t - (total - settle)) / settle)
            return barLayout(width: frame.width, settle: settled)
        }
        // Keeps ProMotion at its full rate through the slow bounce.
        let frameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        func makeKeyframe(_ keyPath: String, _ values: [Any], duration keyDuration: Double) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = values
            animation.calculationMode = .linear
            animation.duration = keyDuration
            animation.preferredFrameRateRange = frameRateRange
            return animation
        }

        CATransaction.setCompletionBlock { [weak self] in
            guard self?.wipeGeneration == generation else { return }
            completion?()
        }

        let bodyBounds = makeKeyframe(
            "bounds",
            layouts.map { NSValue(rect: CGRect(x: 0, y: 0, width: $0.bodyWidth, height: $0.depth)) },
            duration: total)
        let cornerRadii = layouts.map(\.cornerRadius)
        let bodyCornerVaries = cornerRadii.contains { abs($0 - barBody.cornerRadius) > 0.001 }
        if bodyCornerVaries {
            let radiusAnimation = makeKeyframe("cornerRadius", cornerRadii.map { NSNumber(value: Double($0)) }, duration: total)
            let group = CAAnimationGroup()
            group.animations = [bodyBounds, radiusAnimation]
            group.duration = total
            group.preferredFrameRateRange = frameRateRange
            barBody.add(group, forKey: "wipe")
        } else {
            barBody.add(bodyBounds, forKey: "wipe")
        }

        let leftX = makeKeyframe("position.x", layouts.map { NSNumber(value: Double($0.left)) }, duration: total)
        let rightX = makeKeyframe("position.x", layouts.map { NSNumber(value: Double($0.right)) }, duration: total)
        let flareVaries = layouts.contains { abs($0.shrink - 1) > 0.001 }
        if flareVaries {
            let flareSizes = layouts.map {
                NSValue(rect: CGRect(x: 0, y: 0, width: (Self.notchTopRadius + Self.flareOverlap) * $0.shrink,
                                     height: $0.flare))
            }
            for (flareLayer, posAnimation) in [(leftFlare, leftX), (rightFlare, rightX)] {
                let boundsAnimation = makeKeyframe("bounds", flareSizes, duration: total)
                let group = CAAnimationGroup()
                group.animations = [posAnimation, boundsAnimation]
                group.duration = total
                group.preferredFrameRateRange = frameRateRange
                flareLayer.add(group, forKey: "wipe")
            }
        } else {
            leftFlare.add(leftX, forKey: "wipe")
            rightFlare.add(rightX, forKey: "wipe")
        }

        let dropTargets = [(leftStrip, leftBand), (rightStrip, rightBand),
                           (topStrip, topBand), (bottomStrip, bottomBand)] + seamStrips
        for (strip, band) in dropTargets {
            let rects = frames.map { Self.clippedBandRect(band, by: dropRect(width: $0.width, drop: $0.drop)) }
            guard let lastNonEmpty = rects.lastIndex(where: { !$0.isEmpty }) else { continue }
            let endIndex = revealed ? count : min(count, lastNonEmpty + 1)
            let slice = Array(rects[0...endIndex])
            let clipDuration = total * Double(endIndex) / Double(count)
            let winOrigin = strip.windowOriginInScreenLocal
            let position = makeKeyframe(
                "position",
                slice.map { NSValue(point: CGPoint(x: $0.minX - winOrigin.x, y: $0.minY - winOrigin.y)) },
                duration: clipDuration
            )
            let clipBounds = makeKeyframe("bounds", slice.map { NSValue(rect: $0) }, duration: clipDuration)
            let dropAnimation = CAAnimationGroup()
            dropAnimation.animations = [position, clipBounds]
            dropAnimation.duration = clipDuration
            dropAnimation.preferredFrameRateRange = frameRateRange
            strip.clip.add(dropAnimation, forKey: "wipe")
        }

        CATransaction.commit()
    }

    /// Everything in screen-local coordinates (origin at the bottom left).
    func update(
        screenOrigin: CGPoint,
        screenSize: CGSize,
        menuBar: CGRect,
        window: CGRect,
        openings: [MenuBarBlackoutOpening],
        notch: CGRect?,
        isOverlayShown: Bool,
        restoreToEveryDesktop: (NSWindow) -> Void
    ) {
        let scale = currentBackingScale
        let originChanged = screenOrigin != self.screenOrigin
        let sizeChanged = screenSize != self.screenSize
        let geometryChanged = originChanged || sizeChanged || menuBar != menuBarRect
            || window != windowRect || openings != self.openings || scale != renderedScale
            || notch != self.notch
        self.screenOrigin = screenOrigin
        self.screenSize = screenSize
        if geometryChanged {
            self.notch = notch
            menuBarRect = menuBar
            windowRect = window
            self.openings = openings
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            ensureFlareImages(scale: scale)
            rebuildFrameLayers(menuBar: menuBar, window: window, openings: openings, scale: scale)
            configureBaseStripWindows(menuBar: menuBar)
            if barBody.animation(forKey: "wipe") == nil {
                wipeWidth = wipeWidth(revealed: isRevealed)
                wipeDrop = isRevealed ? 1 : 0
            }
            applyVisualState(width: wipeWidth, drop: wipeDrop, settle: isRevealed ? 0 : 1)
            CATransaction.commit()
        }
        if isOverlayShown {
            for strip in allStrips {
                if strip.hasNonEmptyFrame {
                    strip.stripView.alphaValue = 1
                    if !strip.panel.isVisible {
                        restoreToEveryDesktop(strip.panel)
                        strip.panel.orderFrontRegardless()
                    }
                } else {
                    strip.panel.orderOut(nil)
                }
            }
        }
    }

    private static func roundedRect(_ rect: CGRect, radius: CGFloat) -> CGPath {
        if #available(macOS 26.0, *) {
            // Matches the smooth corners windows have.
            return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
        }
        return CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

/// A window's corner radius from the window server, which knows each window's
/// actual rounding. This is private API, so it returns nil where unavailable.
enum WindowCornerRadius {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias QueryWindows = @convention(c) (Int32, CFArray, Int32) -> Unmanaged<CFTypeRef>?
    private typealias CopyWindows = @convention(c) (CFTypeRef) -> Unmanaged<CFTypeRef>?
    private typealias Advance = @convention(c) (CFTypeRef) -> Bool
    private typealias Radii = @convention(c) (CFTypeRef) -> Unmanaged<CFArray>?

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)

    private static func function<T>(_ name: String, as type: T.Type) -> T? {
        dlsym(skyLight, name).map { unsafeBitCast($0, to: type) }
    }

    /// The largest of the window's four corner radii.
    static func radius(of window: CGWindowID) -> CGFloat? {
        guard window != 0,
              let mainConnection = function("SLSMainConnectionID", as: MainConnection.self),
              let queryWindows = function("SLSWindowQueryWindows", as: QueryWindows.self),
              let copyWindows = function("SLSWindowQueryResultCopyWindows", as: CopyWindows.self),
              let advance = function("SLSWindowIteratorAdvance", as: Advance.self),
              let radii = function("SLSWindowIteratorGetResolvedCornerRadii", as: Radii.self),
              let query = queryWindows(mainConnection(), [NSNumber(value: window)] as CFArray, 0)?.takeRetainedValue(),
              let iterator = copyWindows(query)?.takeRetainedValue(),
              advance(iterator),
              let values = radii(iterator)?.takeRetainedValue() as? [NSNumber],
              let largest = values.map({ CGFloat($0.doubleValue) }).max() else { return nil }
        return max(0, largest)
    }
}
