<p align="center">
  <img src="DockAway/docs/DockAwayIcon.png" alt="DockAway app icon" width="160" height="160">
</p>

<h1 align="center">DockAway</h1>

<p align="center">
  <a href="https://github.com/akhairaddin/DockAway/releases/latest">Download</a> ·
  <a href="#a-whole-desktop-manager-in-your-menubar">Desktop Manager</a> ·
  <a href="#features">Features</a> ·
  <a href="#first-launch-and-permissions">Setup</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="changelog.html">Changelog</a> ·
  <a href="https://github.com/akhairaddin/DockAway/issues">Support</a>
</p>

<p align="center">A native macOS menu-bar app that manages your desktops and keeps the Dock out of the way.</p>

> [!IMPORTANT]
> **macOS 27.3+ Notice:** Starting with macOS 27.3, Apple locked down background desktop (Space) controls for third-party apps. **DockAway 2.1.9** introduced native Mission Control workarounds so everything keeps working without weakening macOS security, and **DockAway 2.2** *will* restore instant, zero-swipe desktop switching on macOS 27.3+ (bringing back virtually full desktop switching speed alongside a few remaining Apple-imposed limits):
> - **Desktop switching** in **DockAway 2.2** snaps directly between desktops without the slow swiping animation (with automatic fallback to Mission Control shortcuts if trackpad Space swiping is disabled).
> - **Adding, closing, and drag-reordering desktops** briefly flash Mission Control instead of happening silently in the background (closing full-screen app Spaces stays silent).
> - **Desktop creation** follows Mission Control's built-in **16 regular desktops per display** limit (laid out in a 4 × 4 grid, with `+` sharing row 1 when you have 4 desktops).
> - **Open Web Apps & Finder on Active Desktop** still centers windows on your active display, but can no longer move existing windows across desktops in the background.
>
> **macOS 14–27.2 is unaffected** and keeps the original silent, instant experience.

<p align="center">
  <img src="DockAway/docs/desktop-manager.png" alt="DockAway Desktop Manager showing app icons over each desktop's wallpaper, numbered desktops, and add buttons grouped across two displays" width="380">
</p>

## A Whole Desktop Manager, In Your Menubar.

See your desktops and their app icons, grouped by display, with each box optionally showing that desktop's own wallpaper. Switch to, create, close, drag desktops to reorder them or even move them between monitors. Fullscreen apps get their own named tiles, and the layout adapts to the number of desktops and apps. Incredibly handy when you have 2+ Displays and you're juggling between desktops.

Open the menu with **Option+Up** or **Option+Shift+W**, then navigate with **arrow keys or WASD**. Right- and left-hand profiles have customizable select and close bindings. Closing while **+** is selected first moves the highlight back to a desktop; a second press closes it. Escape dismisses the menu.

## Features

- **Automatic Dock visibility:** Reacts to app switches, window changes, and desktop swipes on the display under your pointer. Predictive hiding helps the Dock get out of the way as you open an app.
- **Desktop indicators:** Customize desktop numbers in the menu bar and optionally show a brief **Desktop Change Popup**, which can list the apps on the desktop you arrive on, the app in front first. Drag an app's icon out of the popup to quit it.
- **Window navigation:** Optional **Focus on Hover**, cursor teleportation between displays, and active-desktop placement for Finder and Chromium web apps.
- **Fill Window with Green Button:** Bring a window forward and toggle between filling the available display area and its remembered size. Without a saved size, restore to a centered smaller window. Option-click enters fullscreen.
- **Black Out Menu Bar for Filled Screens:** While a window fills the screen, the menu bar and a thin frame down the window's sides turn black so the window blends in, with the menu bar text staying white on any still-image wallpaper.
- **Middle Click with Force Click:** Press harder on the trackpad to middle click, so you can open links in new tabs or close tabs without a mouse.
- **Mission Control:** Optional automatic desktop-strip expansion, desktop close buttons that appear as soon as your pointer reaches the strip, and hovered-window actions for closing, minimizing, or quitting. Ability to use keyboard shortcuts to close or minimize apps.
- **Dock controls:** Drag the position pill between Left, Bottom and Right, and adjust animation speed, reveal delay, and which settings persist after quitting. Optional Dock-icon actions minimize or hide an app's windows and restore them on another click, or cycle through its windows.
- **Extras and appearance:** Optional screenshot copying with or without the floating thumbnail, Delete moving selected Finder items to the Trash (or deleting them right away inside the Trash), upright Quick Look image copies, lock/unlock sounds, a mute-aware volume icon with guided setup, a classic rainbow Apple logo in the menu bar, and turning the keyboard light off during full-screen video. Appearance follows macOS.
- **Everyday essentials:** Pause DockAway to stop everything it does at once, until you resume. Launch at Login, scheduled update checks or **Auto Update** through Sparkle, and signed, Apple-notarized official releases.

### Dock behavior and Auto-Hide Blacklist

An empty desktop or minimizing its last window shows the Dock. App windows hide it, unless a blacklisted app is frontmost. A blacklisted window behind another app does not keep the Dock visible.

Use **Auto-Hide Blacklist → Choose Application…** for apps that aren't running. To keep the Dock shown for a while without pausing anything else, turn on **Pause Auto-Hide** at the top of the Auto-Hide Blacklist. DockAway respects your system Dock-hiding shortcut, **Command+Option+D** by default, and checks the live Dock state before toggling it. Quitting restores normal Dock visibility.

## First launch and permissions

Requires **macOS 14 Sonoma or newer**. Guided setup walks you through **Accessibility** (**System & App Protection Override** for all apps on macOS 27.3+) and checks **Input Access**, requesting Input Monitoring only when needed. Choose **Later** if macOS asks to quit during setup, then return to DockAway and select **Continue**. The app verifies access and restarts only if necessary. On macOS 27.3+, macOS shows a system menu bar activity indicator (and optional Live Activity, which you can toggle under **System & App Protection Override → DockAway**) whenever an app controls other apps.

If permissions are later revoked, DockAway pauses and shows **Permission Required**. Restore access and choose **Resume** to finish setup again. Signing and notarization do not bypass these permissions.

**Black Out Menu Bar for Filled Screens** reads your wallpaper. If it's somewhere macOS protects, such as Downloads, Desktop, Documents, iCloud Drive or an external disk, DockAway explains why first, then macOS asks for access to just that place. **Full Disk Access** is needed only when a wallpaper app keeps its wallpapers in its own private folder (and on macOS 27.3+ can be scoped to just that folder). Everything else works without either.

**Reveal delay:** On its first ready launch, DockAway removes any existing nonzero Dock reveal delay and briefly restarts the Dock. Later choices in **Dock Settings → Reveal Delay** are respected; another Dock utility can override them.

## Privacy

No accounts, ads, analytics, or telemetry. Window and gesture processing stays on your Mac. DockAway uses application identities, window metadata, Accessibility events, and trackpad contacts and pressure to manage the Dock, windows, and clicks. Keyboard features handle configured shortcuts; DockAway does not keep a keystroke or gesture history. Preferences are stored locally. Optional screenshot copying places captured images on your clipboard while retaining their saved files. To keep menu bar text white, the black menu bar briefly uses a copy of your wallpaper with a black band at the top, kept in DockAway's own folder, and puts yours back as soon as no window fills the screen. With access to a wallpaper's folder, DockAway reads only the wallpaper macOS reports for your desktop. With **Show Wallpaper in Desktop Boxes** on, Desktop Manager shows each desktop's wallpaper only where DockAway can already read it, so it never asks for more access; it's off by default.

Sparkle checks GitHub-hosted update information and downloads releases. GitHub may receive ordinary connection information such as your IP address. For manual-only checks, open **DockAway Settings → Update Frequency**, select **Manual Only**, and turn off **Check at Launch**.

<details>
<summary>How it works</summary>

Accessibility and workspace notifications drive window and desktop detection, backed by lightweight safety checks and cached application identities. Trackpad contacts allow early Dock hiding during desktop swipes. Mission Control transitions temporarily hold visibility decisions to avoid competing with macOS animations. Monitoring pauses during sleep and lock, and missing permissions stop monitoring safely. Some desktop and gesture capabilities depend on private macOS interfaces and can vary across OS versions or hardware; on macOS 27.3+, where Apple's WindowManager restricts third-party bridged Space mutations, Desktop Manager switches desktops using native Mission Control shortcuts and performs desktop creation, regular-desktop removal, and drag-reordering via Mission Control Accessibility (while keeping full-screen Space closing silent and macOS 14–27.2 on the direct path).

</details>

## Special thanks

[Rilmazafone](https://github.com/kageroumado/rilmazafone), by [kageroumado](https://github.com/kageroumado), powers DockAway's DMG design and release workflow, including signing, notarization, and verification.
