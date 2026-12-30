# Omaview

A fullscreen overview for Omarchy: live workspaces, an app launcher, Omarchy
menus, and a dock. Inspired by niri's overview and GNOME's app grid.

![Scrolling through workspaces and launching apps in Omaview](docs/scrolling-and-launching.gif)

## Install

Requires Omarchy with Quickshell. Tested with **Hyprland 0.57**; other
versions haven't been validated.

```bash
omarchy plugin add https://github.com/turbineBMW/Omaview --enable
```

The plugin includes a status bar button styled like the Omarchy menu button.
Left-click it to toggle the overview; right-click it to open a terminal.
Scroll over it to switch workspaces: down for the next one, up for the
previous one. Scrolling past the last occupied workspace gives you an empty
one, the same as in the overview. To
show it beside the Omarchy menu button, add `{ "id": "turbinebmw.omaview" }`
after `{ "id": "omarchy.menu" }` in `bar.layout.left` of
`~/.config/omarchy/shell.json`, or run:

```bash
omarchy plugin enable turbinebmw.omaview --section left --after omarchy.menu
```

### Omarchy menu toggles

Add the entries in [docs/omarchy-menu-entry.jsonc](docs/omarchy-menu-entry.jsonc)
to `~/.config/omarchy/extensions/omarchy-menu.jsonc`. They appear under
**Setup → Plugins** with checkmarks for the bar button and the desktop dock.
They use Omarchy's menu `when`, `checked`, and `action` fields, the native
`omarchy bar set` command, and the plugin's `desktopDock` call. Hiding the
button leaves the overview available through its keyboard shortcut.

To open it with **Super+Space**, replace your existing binding in
`~/.config/hypr/bindings.lua`:

```lua
hl.unbind("SUPER + SPACE")
hl.bind("SUPER + SPACE", function()
  hl.exec_cmd("omarchy-shell shell toggle turbinebmw.omaview '{}'")
end)
```

Run `hyprctl reload`, then `hyprctl configerrors` to check the config.
You can also run the `omarchy-shell` command above directly.

Omaview uses a small native Hyprland companion, compiled for the version of
Hyprland you run. The first time, and after each Hyprland update, a
notification offers to **Rebuild** it. That takes a few seconds, and it loads
right away without a restart. Opening Omaview first builds it too. If Hyprland
was updated while you were logged in, a notification offers to log out instead,
since a running session can't load a companion built for another version. Standard
Omarchy includes the build dependencies; there's no separate Hyprpm setup.
After an update that changes the companion, restart your Hyprland session.

## Remove

Run `omarchy plugin remove turbinebmw.omaview`, then restart your Hyprland
session to unload the native companion. If you added the Super+Space binding
above, remove that binding and restore your previous one before reloading
Hyprland. The plugin does not modify Hyprland configuration during install.

Omarchy removes the plugin checkout. Your dock pins, hidden-app settings and
options remain in `~/.config/omarchy/omaview-pinned.json`, `omaview-hidden.json`
and `omaview.json` (or under `XDG_CONFIG_HOME`), and compiled companions remain
in `~/.cache/omaview/` (or under `XDG_CACHE_HOME`). You may delete those files
after the session restarts if you no longer need them. Icons you changed stay
in `~/.local/share/applications`; use **Reset icon** before removing the plugin
to restore the originals.

## Workspaces

With Hyprland's scrolling layout, the current workspace sits in the center at
half the screen's size, with its neighbors above and below. Other layouts put the workspaces side by side with the current
one in the center. The search bar and **All apps** sit underneath.

- Click or tap a window to focus it and close the overview. Middle-click it, or press
  its **×**, to close it.
- Click a workspace to switch to it without leaving the overview.
- On a touchscreen, swipe with one finger over the workspaces. In the scrolling
  layout, swipe up/down to switch workspaces and left/right to scroll through
  windows. In other layouts, swipe left/right to switch workspaces. Longer
  swipes move further.
- Scroll over the workspaces to switch between them. Scrolling sideways moves
  through windows in the scrolling layout. When windows run off the screen, click
  the arrow chips on the edges of the current workspace to scroll to them.
- **Ctrl +** and **Ctrl −** make the workspaces larger or smaller, and **Ctrl 0**
  goes back to the default. The size is saved, and is also in the panel you get by
  right-clicking empty space.
- **Ctrl+Up/Down** switches workspaces. Moving past the last occupied one gives
  you an empty workspace.
- **Ctrl+Left/Right** moves focus between windows using the current layout. While
  the workspaces are showing, the arrow keys do all of this without Ctrl, and
  **Enter** closes the overview.

Your usual Hyprland shortcuts still work, so you can move, resize, or rearrange
windows while the overview is open. Previews are live, including windows on
other workspaces.

![Using Omaview with the dwindle layout](docs/dwindle-layout.gif)

## Apps, menus, and the dock

**All apps** (or **Tab**) replaces the workspaces with a full page of your apps and
the Omarchy menus. The **×** in its corner, **Tab** or **Esc** goes back.

Type at any time to search apps and Omarchy menu entries together. Use the arrow
keys and **Enter** to choose one. Your Omarchy menu extensions show up here too.
**Esc** clears the search, backs out of a menu, leaves the apps, then closes the
overview.

On a touchscreen, tap the search bar to search. With the
`turbinebmw.tablet` plugin in tablet mode that also brings up its
on-screen keyboard. Hold a finger on an app, a dock icon, the dock's padding or
empty space for what a right-click does.

![Browsing Omarchy menus in Omaview](docs/omarchy-menus.gif)

Right-click an app in the launcher to open a menu with **Pin to dock** (or
**Unpin from dock**), **Hide app** and **Change icon…**. The **Hidden** tile at
the end of the grid opens your hidden apps; right-click one and choose
**Unhide app** to restore it. Hidden apps stay out of the main grid and normal
search. Hiding an app leaves its dock pin and running windows alone.

The dock is at the bottom of the All apps page. It holds pinned apps followed by
anything else that's running.

- **Click** to launch an app (pulsing its icon while it starts) or focus its
  windows; click again to cycle through them. Minimized windows parked on
  `special:minimized` stay in the dock and return to the active workspace when
  clicked.
- **Middle-click** to open a new instance.
- **Right-click** to open a menu with **Pin to dock** or **Unpin from dock**,
  **New window** and **Quit** (for running apps), and **Change icon…**.
  Right-click the dock's padding to choose how it shows on the desktop.
- **Drag** pinned icons to reorder them. Press Esc or drop outside the pinned
  section to cancel.
- **Scroll** over the dock to switch workspaces.
- Hold **Ctrl** to show letter shortcuts, then press **Ctrl+A**, **Ctrl+B**, etc.
  to switch to that app and close the overview.

Pins are saved in `~/.config/omarchy/omaview-pinned.json`
(or under `XDG_CONFIG_HOME` if set), seeding from Omarchy's `dock.pinned` in
`shell.json` on first run if present. Hidden apps are saved alongside pins in
`omaview-hidden.json`. Context menus support arrow keys and Enter; Esc or a
click outside dismisses them.

![Using and reordering the Omaview dock](docs/dock.gif)

### Changing an app's icon

**Change icon…** closes the overview and opens your desktop's standard file
chooser (through xdg-desktop-portal), filtered to image files: PNG, SVG, JPEG,
WebP, XPM, ICO and BMP. When the app already uses an image file, the chooser
starts in that file's folder. Choose an image to apply it, or cancel to leave
the icon as it is. Icon themes live under `/usr/share/icons` and
`~/.local/share/icons` if you want to reuse one of their images.

The icon is stored as a user-local desktop entry in
`~/.local/share/applications` (or under `XDG_DATA_HOME`). An app whose entry
lives in `/usr/share/applications` or another system directory is cloned there
first, keeping its id, and only its `Icon=` line is changed. The original icon
is kept in the entry as `X-Omaview-Icon-Original`, so **Reset icon** in the
same menu restores it, and removes the clone again when nothing else differs
from the system entry. Other launchers that read desktop entries pick up the
change too.

### Dock on the desktop

The dock can also stay on the desktop while the overview is closed: a smaller
copy along any screen edge. It launches, focuses, restores minimized
windows, and cycles apps, shows running dots and tooltips, reorders pins by
dragging, switches workspaces on scroll, and has the same right-click menu.
It steps aside while the overview is open.

Its visibility has four settings:

- `always`: always shown, with space reserved so windows never cover it
- `intellihide`: shown until a window overlaps it, then hidden until the
  pointer reaches its edge
- `autohide`: hidden until the pointer reaches its edge
- `off`: no desktop dock

If Omarchy's built-in dock is also on, turn it off with
`omarchy dock visibility off` so only Omaview's desktop dock is shown. That
keeps its app grid (**Super+Alt+Space**), which
`omarchy plugin disable omarchy.dock` removes too.

It is off by default. Right-click the padding of the dock on the All apps page and step
**Desktop dock** to a mode, add the menu entry above, or run:

```bash
omarchy-shell shell call turbinebmw.omaview desktopDock on    # on, off, toggle, or '' to query
```

The choice is saved as `{"desktopDock": true}` in `~/.config/omarchy/omaview.json`
(or under `XDG_CONFIG_HOME`). Hyprland draws fullscreen windows over it.

The same file holds the dock's look. Edits apply live, and each key can also be
read or set with `omarchy-shell shell call turbinebmw.omaview setting 'key=value'`
(a bare key reads it).

Right-clicking the desktop dock's padding opens a settings panel that stays
open while you adjust it: a switch for **Border**,
**‹ ›** to cycle **Position**, **Visibility** and **Background**, and
**− value +** steppers for **Opacity**, **Icon size**, **Margin**, **Spacing**
and **Padding** (hold a button to repeat). Changes apply and save as you click.
**Reset to defaults** clears them all, and clicking anywhere else closes the
panel. Opacity shows **solid** while the overview background is set to solid,
and **theme** while the theme sets its own background alpha.

| Key | Default | Meaning |
| --- | --- | --- |
| `overviewBackground` | `"transparent"` | Shared background mode for the overview and both docks: `"transparent"` (uses `overviewOpacity` and `dockOpacity`, letting Hyprland's blur show through), `"solid"` (opaque theme background for the overview and docks), or `"auto"` (solid while `power-profiles-daemon` is in `power-saver`, transparent otherwise) |
| `overviewZoom` | `0.5` | Size of a workspace in the overview as a share of the screen, 0.2 to 0.75. The default, the maximum and the gap between workspaces match Niri's. The largest sizes stop growing when they would hide the neighboring workspaces |
| `overviewOpacity` | `0.65` | Opacity of the overview backdrop while `overviewBackground` is `"transparent"`, 0 to 1 |
| `desktopDockPosition` | `"bottom"` | Screen edge for the desktop dock: `"bottom"`, `"left"`, `"right"`, or `"top"` |
| `desktopDockVisibility` | `"always"` | `"always"`, `"intellihide"`, `"autohide"` or `"off"`, as above. Choosing `"off"` saves `desktopDock` as `false` and keeps the last mode for when it is turned on again. The older `"first-app"` and `"hidden"` still work, as `"intellihide"` and `"autohide"` |
| `desktopDockMargin` | `14` | Gap between the desktop dock and the screen edge, in style units |
| `desktopDockIconSize` | `35` | Icon size on the desktop, in style units (the All apps page uses 44) |
| `desktopDockBorder` | `true` | Outline around the desktop dock |
| `dockBackground` | `"theme"` | Color behind the desktop dock: `"theme"` uses the theme's `[omaview]` `dock-background` (below) and falls back to the bar's color, `"bar"` always uses the bar's, `"app"` the theme's base app background |
| `dockOpacity` | `0.85` | Opacity of the desktop dock while `overviewBackground` is `"transparent"`, 0 to 1; ignored while a theme `-alpha` key or the bar's own transparency applies (see below) |
| `dockSpacing` | `6` | Gap between icons, in style units; the overview uses at most 10 |
| `dockPadding` | `10` | Space between the icons and the dock's edge, in style units; the cross-axis gets 60% of it |

Spacing and padding are set at the overview's size and shared by both docks,
so the desktop dock shows them scaled by its icon size.

The dock on the All apps page is the same light glass as its search bar. A
theme's `dock-background` and `dock-border` keys (below) override this.

Style units follow the shell's spacing scale, like the rest of Omaview.

### Theme colors for the dock

A theme can color the dock itself. Add `shell.omaview.toml` to the theme
directory (`~/.config/omarchy/themes/<name>/`) with an `[omaview]` section;
`omarchy theme set` folds it into the theme's shell values, so it applies when
the theme is (re)applied. The same section in `~/.config/omarchy/shell.toml`
overrides every theme live.

```toml
[omaview]
overview-background   = "background" # optional overview backdrop color; falls back to menu.background
dock-background       = "#21222c"    # hex, a palette role (background, foreground, accent, muted, urgent), or another shell.toml key
dock-background-alpha = 0.9
dock-border           = "accent"
dock-border-alpha     = 0.3
# Optional: the desktop copy only; each falls back to the dock-* key above.
desktop-dock-background       = "background"
desktop-dock-background-alpha = 1.0
desktop-dock-border           = "foreground"
desktop-dock-border-alpha     = 0.18
```

The dock background keys apply while `dockBackground` in `omaview.json` is
`"theme"` (the default); `"bar"` and `"app"` ignore them. Whenever a dock takes
the bar's color (`"bar"`, or `"theme"` with no `dock-background` key) it also
takes the bar's transparency as drawn: the theme's `[bar]` `background-alpha`
while the bar is opaque, capped at 0.35 while it is glassy, as the bar caps
itself. A clear bar, `"app"` and a theme color without an `-alpha` key use
`dockOpacity`.
The border keys always apply. The desktop dock's settings panel cycles
**Background** through theme, bar and app.

### Overview background and glass blur

Right-click empty space in the overview to open its stay-open background panel:
step **Size**, cycle **Background** between **transparent**, **solid**, and **auto**, step
**Opacity** with **−** / **+** while transparent (or use the Left/Right arrow
keys), and use **Reset to defaults** to clear the overview settings. Both docks
follow the same mode: **solid** makes the overview and docks opaque, **auto**
switches them to opaque while `power-profiles-daemon` is in `power-saver` and
back to transparent otherwise, and **transparent** uses `overviewOpacity` for
the backdrop and layers `dockOpacity` on top of it for the overview dock (hiding
the desktop copy behind the overview so it never ghosts through). The same keys
(`overviewZoom`, `overviewBackground` and `overviewOpacity`) live in
`~/.config/omarchy/omaview.json` and can be read or set with
`omarchy-shell shell call turbinebmw.omaview setting 'key=value'`.

Hyprland can blur what sits behind both Omaview and its desktop dock, like
Omarchy's Glassy bar. Copy [docs/omaview-blur.lua](docs/omaview-blur.lua) to
`~/.config/hypr/omaview-blur.lua`, add `require("hypr.omaview-blur")` to
`~/.config/hypr/hyprland.lua`, and run `hyprctl reload`. The rules match the
overview layer namespace `omarchy-omaview` (blurring the wallpaper with
`xray = true` when `overviewBackground` is `"transparent"`) and the dock's
layer namespace `omarchy-omaview-dock` (blurring only the dock's own pixels, so
lower `dockOpacity` or a theme's `dock-background-alpha` to let the blur show
through). The plugin does not change Hyprland configuration itself.

## Options

Pass a JSON payload to the toggle command to choose a layout or open a submenu:

```bash
omarchy-shell shell toggle turbinebmw.omaview '{"layout":"strip"}'
omarchy-shell shell toggle turbinebmw.omaview '{"menu":"setup"}'
```

`layout` accepts `scrolling` or `strip`. Leave it out to follow the current
workspace's layout. `menu` accepts an Omarchy menu ID or alias.

See [Developing Omaview](DEVELOPING.md) for build requirements, integration
checks, and reload notes, or [Native overview](NATIVE-OVERVIEW.md) for the
architecture.

## Credits

Thanks to [rosakodu](https://github.com/rosakodu) for
[Omarchy Dock](https://github.com/rosakodu/omarchy-dock) and their work on a
native dock for Omarchy.

Omaview is released under the [MIT license](LICENSE). It also uses Omarchy's
menu model; see [Third-party notices](THIRD-PARTY-NOTICES.md) for acknowledgments
and the licenses of reused components.
