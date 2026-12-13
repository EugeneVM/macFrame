# macFrame

**English** | [Русский](README.ru.md)

![macFrame](images/about.png)

**macFrame** — an active-window border app for macOS with a menu
(menu bar tray). An independent vibe-coded Swift implementation
inspired by the [JankyBorders](https://github.com/FelixKratz/JankyBorders)
project created by Felix Kratz, distributed under the same GPLv3 license.

## Features

- A border around the active window; thickness is adjusted with a slider in the tray.
- Corner radii are queried from WindowServer for each window,
  so the border follows that window's normal corners
  and does not intrude into its content.
- Colors: presets or your pick from the color picker.
- Glow effect — a soft outer halo that scales with the border thickness.
- **Wallpaper auto-contrast**: the border color is picked automatically
  from the average color of the current wallpaper. The wallpaper file
  is read directly first; if it is unavailable (for example, a rotator
  app stores wallpapers in its protected container), the wallpaper
  itself is captured via ScreenCaptureKit with all windows excluded;
  if that is unavailable too, the border is picked by the system
  dark/light appearance. A small hysteresis on the average color
  prevents the border from flickering black↔white on borderline wallpapers.
- Window tracking via Accessibility events (focus, move, resize,
  minimize) plus a CGWindowList safety reconciliation. While dragging
  a window, the border is updated with WindowServer transactions
  at up to 120 Hz and does not lag behind the window.
- Border windows belong to the same Space as their target window
  and sit slightly above normal windows, but below the Dock,
  notifications and the menu bar: when switching Spaces the border
  travels with the window, and at the top edge of the screen it
  does not slide into the window.
- Tray UI: enable/disable, thickness, color presets and picker,
  glow effect, auto-contrast, About window.
- Interface language: Russian / English (switcher in the menu;
  by default follows the system locale: Russian only for a Russian
  locale, English for every other locale; the choice is saved).

## Requirements

- macOS 14+ (macOS 15+ recommended for wallpaper capture via ScreenCaptureKit;
  on older versions auto-contrast works from the wallpaper file).
- For building: Swift toolchain (Xcode or Command Line Tools).

## Build

```bash
./build.sh
open build/macFrame.app
```

The script builds `build/macFrame.app` from `src/MacFrame.swift`
(the tray) and `src/SwiftBorders.swift` (the border daemon; it is
launched by the same executable with the `--swiftborders-daemon` flag).
The app is signed with an ad-hoc signature. Note: because of this,
after each rebuild macOS may ask again for Accessibility and
Screen Recording permissions — you will need to grant them again.

## Permissions

macOS will ask to grant **macFrame** access
(System Settings → Privacy & Security):

- **Accessibility** — for event-driven tracking of window focus
  and geometry. Without it the daemon falls back to polling the
  window list, with laggy reactions while dragging.
- **Screen Recording** — only for auto-contrast when the wallpaper
  file cannot be read (wallpapers from other apps' protected
  containers). If the wallpaper file is readable, no screen
  capture is used.

## Usage

After launch, a macFrame icon appears in the menu bar. Everything
is controlled from its menu:

- **Enabled/Disabled** — show borders;
- **Thickness** — slider, 2–12 px;
- **Frame color** — presets or system color picker;
- **Glow effect** — a soft outer glow in the active color;
- **Auto-contrast (wallpaper)** — automatic color from the wallpaper;
- **Language** — Русский / English;
- **About** — icon, version and copyright;
- **Quit** — quit the app and the border daemon.

Alternatively, the daemon can be driven from the command line
(compatible with the usual `borders` format):

```bash
./build/macFrame.app/Contents/MacOS/macFrame --swiftborders-daemon \
    active_color=glow(0xffe1e3e4) width=6
```

Re-running with options updates the running daemon's settings
and exits.

## Project structure

- `src/MacFrame.swift` — menu bar tray, settings, wallpaper
  auto-contrast (file + ScreenCaptureKit), About window,
  diagnostics (`--contrast-test`, `--debug-screenshot`).
- `src/SwiftBorders.swift` — the border daemon: window tracking
  (AX events + CGWindowList reconciliation), high-rate updates
  while dragging, border windows on AppKit/CALayer in the target
  window's Space, corner radii from WindowServer, settings
  updates over a Unix socket.
- `resources/` — `Info.plist` and the app icon
  (`AppIcon.icns`, sources in `AppIcon.iconset/`).
- `images/` — repo pictures (`about.png`, also used as the
  GitHub social preview candidate).
- `build.sh` — builds `build/macFrame.app`.

## Acknowledgments

macFrame is a vibe-coded Swift implementation based on Felix Kratz's
**JankyBorders** project
(https://github.com/FelixKratz/JankyBorders).
Like the original, macFrame is distributed under the GPLv3 license
(see the License section below).

## License

Copyright © 2026 EugeneVM

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, version 3 of the License. This program
is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; see the [LICENSE](LICENSE) file for the full text
(also available at https://www.gnu.org/licenses/gpl-3.0.html).
