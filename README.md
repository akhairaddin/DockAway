<p align="center">
  <img src="DockAway/docs/DockAwayIcon.png" alt="DockAway app icon" width="160" height="160">
</p>

<h1 align="center">DockAway</h1>

<p align="center">
  <a href="https://github.com/akhairaddin/DockAway/releases/latest">Download</a> ·
  <a href="#a-whole-desktop-manager-in-your-menubar">Desktop Manager</a> ·
  <a href="#features">Features</a> ·
  <a href="#extras">Extras</a> ·
  <a href="#first-launch-and-permissions">Setup</a> ·
  <a href="#privacy">Privacy</a> ·
  <a href="changelog.html">Changelog</a> ·
  <a href="https://github.com/akhairaddin/DockAway/issues">Support</a>
</p>

<p align="center">A native macOS menu-bar app that manages your desktops and keeps the Dock out of the way.</p>

<p align="center">
  <img src="DockAway/docs/desktop-manager.png" alt="DockAway Desktop Manager showing app icons over each desktop's wallpaper, numbered desktops, and add buttons grouped across two displays" width="380">
</p>

## A Whole Desktop Manager, In Your Menubar.

See your desktops and their app icons, grouped by display, with each box optionally showing that desktop's own wallpaper. Switch to, create, close, drag desktops to reorder them or even move them between monitors. Fullscreen apps get their own named tiles, and the layout adapts to the number of desktops and apps. Incredibly handy when you have 2+ Displays and you're juggling between desktops.

Open the menu with **Option+Up** or **Option+Shift+W**, then navigate with **arrow keys or WASD**, or optionally switch desktops directly with **Right Option+Left/Right**. Right- and left-hand profiles have customizable select and close bindings. Closing while **+** is selected first moves the highlight back to a desktop; a second press closes it. Escape dismisses the menu.

## Features

- **Automatic Dock visibility:** Reacts to app switches, window changes, and desktop swipes on the display under your pointer. Predictive hiding helps the Dock get out of the way as you open an app.
- **Desktop indicators:** Customize desktop numbers in the menu bar and optionally show a brief **Desktop Change Popup**, which can list the apps on the desktop you arrive on, the app in front first. Drag an app's icon out of the popup to quit it.
- **Window navigation:** Optional **Focus on Hover**, cursor teleportation between displays, and active-desktop placement for Finder and Chromium web apps.
- **Mission Control:** Optional automatic desktop-strip expansion, desktop close buttons that appear as soon as your pointer reaches the strip, and hovered-window actions for closing, minimizing, or quitting. Ability to use keyboard shortcuts to close or minimize apps.
- **Dock controls:** Drag the position pill between Left, Bottom and Right, and adjust animation speed, reveal delay, and which settings persist after quitting. Optional Dock-icon actions minimize or hide an app's windows and restore them on another click, or cycle through its windows.
- **Everyday essentials:** Pause DockAway to stop everything it does at once, until you resume. Launch at Login, scheduled update checks or **Auto Update** through Sparkle, and signed, Apple-notarized official releases. Appearance follows macOS.

### Dock behavior and Auto-Hide Blacklist

An empty desktop or minimizing its last window shows the Dock. App windows hide it, unless a blacklisted app is frontmost. A blacklisted window behind another app does not keep the Dock visible.

Use **Auto-Hide Blacklist → Choose Application…** for apps that aren't running. To keep the Dock shown for a while without pausing anything else, turn on **Pause Auto-Hide** at the top of the Auto-Hide Blacklist. DockAway respects your system Dock-hiding shortcut, **Command+Option+D** by default, and checks the live Dock state before toggling it. Quitting restores normal Dock visibility.

## Extras

<p align="center">
  <img src="DockAway/docs/extras.png" alt="DockAway Extras menu listing Lock Sound, Unlock Sound, Keyboard Light Off for Full-Screen Video, Save Screenshots to Clipboard, Fill Window with Green Button, Middle Click with Force Click, Delete Finder Items with Delete Key, Correct Quick Look Copy Orientation, Black Out Menu Bar for Filled Screens, Classic Rainbow Apple Logo, Hide App Menus Until Hover, and Show Sound Icon When Muted" width="380">
</p>

<p align="center">Optional quality-of-life tweaks tucked into the <b>Extras</b> menu — hover any <code>?</code> in the app for details.</p>

## First launch and permissions

Requires **macOS 14 Sonoma or newer**. On first launch, guided setup opens as a normal window (if it falls behind System Settings, click the DockAway menu bar icon and select **Show Setup**). Setup checks **Input Access** (requesting **Input Monitoring** only when needed) and then lets you configure keyboard navigation, **Displays have separate Spaces**, and **Extras**. Choose **Later** if macOS asks to quit and reopen, then return to DockAway and select **Continue** — DockAway verifies access and restarts only if necessary.

- **macOS 27.3+ (System & App Protection Override):** Apple moved non-assistive utilities out of Accessibility into **System & App Protection Override**, where apps are no longer auto-listed with a toggle. DockAway displays a step-by-step guide right beside System Settings: click **“+”** → choose **DockAway** (under **Recently Requested** or via **Choose App…**) → pick **Override System Protections** (not *Choose Apps*, or enable **Control Your Entire Mac and All Apps** if partially allowed) → confirm and click **Allow System & App Protection Override**. DockAway detects access automatically once allowed. While DockAway controls other apps on macOS 27.3+, macOS shows a system menu bar activity indicator (and an optional Live Activity you can toggle under **System & App Protection Override → DockAway**).
- **macOS 14–27.2 (Accessibility):** Enable **DockAway** in **System Settings → Privacy & Security → Accessibility** (and **Input Monitoring** if prompted).
- **If permissions are revoked:** DockAway pauses and shows **Permission Required**. Open the menu and choose **Restore Permissions** to re-enable access. Signing and notarization do not bypass macOS permissions.
- **Wallpaper access (optional):** **Black Out Menu Bar for Filled Screens** and **Show Wallpaper in Desktop Boxes** are off by default and explain upfront before macOS asks for folder access (such as Downloads, Desktop, Documents, iCloud Drive, or an external disk). **Full Disk Access** is only needed if a third-party wallpaper app stores wallpapers in its own private folder — on **macOS 27.3+**, you can scope it to **just that folder** rather than the entire drive. Everything else works without either.
- **Reveal delay:** On its first ready launch, DockAway removes any existing nonzero Dock reveal delay and briefly restarts the Dock. Later choices in **Dock Settings → Reveal Delay** are respected; another Dock utility can override them.

## Privacy

No accounts, ads, analytics, or telemetry. Window and gesture processing stays on your Mac. DockAway uses application identities, window metadata, Accessibility events, and trackpad contacts and pressure to manage the Dock, windows, and clicks, and never requests Screen Recording permission. Keyboard features handle configured shortcuts; DockAway does not keep a keystroke or gesture history. Preferences are stored locally. Optional screenshot copying places captured images on your clipboard while retaining their saved files. To keep menu bar text white, the black menu bar briefly uses a copy of your wallpaper with a black band at the top, kept in DockAway's own folder, and puts yours back as soon as no windows fill the screen. With access to a wallpaper's folder, DockAway reads only the wallpaper macOS reports for your desktop. With **Show Wallpaper in Desktop Boxes** on (off by default), DockAway asks for confirmation before macOS prompts for a protected wallpaper folder and never touches wallpapers while the option is off.

Sparkle checks GitHub-hosted update information and downloads releases. GitHub may receive ordinary connection information such as your IP address. For manual-only checks, open **DockAway Settings → Update Frequency**, select **Manual Only**, and turn off **Check at Launch**.

<details>
<summary>How it works</summary>

Accessibility and workspace notifications drive window and desktop detection, backed by lightweight safety checks and cached application identities. Trackpad contacts allow early Dock hiding during desktop swipes. Mission Control transitions temporarily hold visibility decisions to avoid competing with macOS animations. Monitoring pauses during sleep and lock, and missing permissions stop monitoring safely. Some desktop and gesture capabilities depend on private macOS interfaces and can vary across OS versions or hardware; on macOS 27.3+, where Apple's WindowManager restricts third-party bridged Space mutations, Desktop Manager switches desktops directly via native Space swipe gestures (with automatic fallback to Mission Control shortcuts) and performs desktop creation, regular-desktop removal, and drag-reordering via Mission Control Accessibility (while keeping full-screen Space closing silent and macOS 14–27.2 on the direct path).

</details>

## Special thanks

[Rilmazafone](https://github.com/kageroumado/rilmazafone), by [kageroumado](https://github.com/kageroumado), powers DockAway's DMG design and release workflow, including signing, notarization, and verification.
