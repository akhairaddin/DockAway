#import <Foundation/Foundation.h>
#import <ApplicationServices/ApplicationServices.h>

BOOL DockAwayCloseWindow(pid_t pid, CGWindowID windowID);
BOOL DockAwayMinimizeWindow(pid_t pid, CGWindowID windowID);

NS_ASSUME_NONNULL_BEGIN
NSArray<NSDictionary<NSString *, id> *> *DockAwayMissionControlShortcuts(pid_t pid);
/// True on macOS 14–27.2. On macOS 27.3+, WindowManager rejects
/// SLSBridged*Operation XPC requests from third-party apps.
BOOL DockAwayBridgedSpaceOperationsAvailable(void);
BOOL DockAwayDesktopCreationAvailable(void);
BOOL DockAwayDesktopRemovalAvailable(void);
BOOL DockAwayDesktopReorderingAvailable(void);
BOOL DockAwayRemoveDesktop(uint64_t spaceID);
BOOL DockAwayCloseFullscreenSpace(uint64_t spaceID);
uint64_t DockAwayCreateDesktop(void);
uint64_t DockAwayCreateDesktopOnDisplay(uint32_t displayID, uint64_t anchorSpaceID);
BOOL DockAwayJumpToDesktop(uint64_t spaceID, uint64_t expectedCurrentID);
/// True on macOS when Accessibility is granted for all apps, IOKit DockSwipe
/// symbols are available, and trackpad horizontal Space swiping is enabled.
BOOL DockAwayInstantSwipeGestureAvailable(void);
/// Builds a serialized CGEvent (type 30, DockControl) carrying an embedded
/// TokenizedCoding V2 tag 4205 IOHIDEvent (type 23, DockSwipe) for unit tests
/// and instant Space switching. Negative progress/velocity is applied when
/// moveRight is YES (independent of Natural Scrolling). Never posts events.
NSData * _Nullable DockAwayBuildInstantSwipeEventData(uint32_t phase, double progress, double velocity, BOOL moveRight, int64_t eventTag);
/// Posts a synthetic high-velocity DockControl swipe gesture to snap one
/// adjacent Space left or right with minimal animation on macOS 27.3+.
BOOL DockAwayPostInstantSpaceSwipe(BOOL moveRight, int64_t eventTag);
BOOL DockAwayActivateSpace(uint64_t spaceID);
/// Activates the frontmost application window on a Space reached by
/// DockAwayJumpToDesktop. Unlike DockAwayActivateSpace, an empty Space
/// activates nothing: the jump bypasses the Dock, and activating Finder
/// there makes macOS slide back to the Space the Dock still thinks is current.
BOOL DockAwayActivateSpaceWindow(uint64_t spaceID);
BOOL DockAwayReorderDesktop(uint64_t spaceID, uint64_t targetID);
BOOL DockAwayAppendDesktop(uint64_t spaceID, uint64_t targetID);
BOOL DockAwayMoveWindowToSpace(CGWindowID windowID, uint64_t targetSpaceID);
BOOL DockAwayIsWindowOnSpace(CGWindowID windowID, uint64_t spaceID);
/// Whether WindowServer currently has the window ordered in (open on some Space, not minimized or hidden).
BOOL DockAwayIsWindowOrderedIn(CGWindowID windowID);
/// Whether the window belongs to at least one macOS Space (excludes phantom
/// unordered-in helper windows such as Chrome's spaceless backing windows).
BOOL DockAwayWindowHasSpaceMembership(CGWindowID windowID);
/// Puts an all-desktops window back on every Space it's missing from. macOS
/// strips a hidden one down to a single Space when a full-screen Space
/// closes. Returns whether it had to.
BOOL DockAwayRestoreWindowToEverySpace(CGWindowID windowID);
BOOL DockAwayRepositionWindowToDisplay(pid_t pid, CGWindowID windowID, CGRect displayBounds);
NSDictionary<NSNumber *, NSArray<NSNumber *> *> * _Nullable DockAwayCopyDesktopApplicationPIDs(NSArray<NSNumber *> *spaceIDs);
NS_ASSUME_NONNULL_END
