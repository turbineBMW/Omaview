# Developing Omaview

See the [README](README.md) for installation and controls.

## Native companion

`native/omaview.cpp` is a small Hyprland plugin loaded on the first open. The
isolated launcher `native/ensure-native.py` compiles it against installed headers
and caches the binary under `~/.cache/omaview/<Hyprland ABI>/<build-input hash>/`.
It needs Python, `g++`, `pkg-config`, `hyprctl`, and the development headers
supplied by the installed Hyprland and its dependencies. Omarchy includes these
through its standard system packages; a trimmed installation missing a
prerequisite gets an error identifying what is missing. No package installation
or elevated access is attempted.

Quickshell starts the launcher with a cleared, allowlisted environment. The
launcher accepts only immutable system tools at fixed `/usr/bin` paths, uses the system
pkg-config directories, retains no-follow descriptors for an owner-only cache,
builds through an exclusively created file, and loads the verified artifact by
its open descriptor. Its cache identity covers the complete native source,
Hyprland ABI, build recipe, compiler and Python binaries, pkg-config binary and
metadata, package versions, and exact compiler flags. A manifest binds that
identity to the final artifact hash and is checked on every reuse. The ABI guard
also rejects mismatched headers. An incompatible Hyprland upgrade can require
updating this companion; an ordinary compatible rebuild happens automatically
on the next session's first open. A load failure produces a notification and
leaves the overview closed.

The plugin uses event listeners and a custom state query, without replacing
Hyprland functions or modifying its layout. It routes keyboard input only while
Omaview's nonexclusive layer is mapped. Lock screens, exclusive layers and seat
grabs retain Hyprland's normal handling.

`hyprctl omaview-state` reads clients, monitors, workspaces and the active window
in a single compositor turn. `omaview>>geometry` events indicate changed layout
coordinates. The QML view reads those observations and sends normal dispatches.
Window capture stops while the overview is closed.

Hyprland 0.56.2 and later normally skip capture frames for windows entirely outside their
desktop monitor. The companion completes the overview's pending frames for
those windows through Hyprland's existing capture renderer. Capture permissions
and `no_screen_share` rules still apply. This uses internal capture interfaces
as well as event listeners, so matching compositor headers remain required.

After an update that changes the native companion, restart the Hyprland session
to load the new version. The loader reports an old loaded companion instead of
silently continuing with it.

For details, alternatives, source references and limitations, see
[NATIVE-OVERVIEW.md](NATIVE-OVERVIEW.md).

## Integration checks

Run the focused trust-boundary checks first:

```bash
python3 -I -S tests/security.py
```

They verify the cleared subprocess environment, fixed system tools, symlink
rejection, artifact-integrity checks, and bounded QML collectors without loading
a Hyprland plugin.

`scripts/set-icon.py` is the other helper process. It runs with an isolated
interpreter and an allowlisted environment (`HOME`, `XDG_DATA_HOME`,
`XDG_DATA_DIRS`), only ever writes under the user's applications directory, and
edits the `Icon` key of the `[Desktop Entry]` group alone. Its `list` mode runs
once per shell start to learn which entries carry an Omaview override.

`scripts/pick-image.py` asks xdg-desktop-portal's FileChooser for an image and
prints the chosen path; Omaview then hands that path to `set-icon.py`. It runs
with `-I` but not `-S`, because it needs PyGObject from the system
site-packages, and its environment is limited to `HOME`, `XDG_RUNTIME_DIR` and
`DBUS_SESSION_BUS_ADDRESS`.

From the repository root, run (opens a separate, temporary Hyprland window):

```bash
python3 tests/integration.py
```

The test mounts an empty temporary home using Bubblewrap, starts a separate
compositor and the real Omarchy shell, and runs the actual plugin installer.
It verifies the first-open native build from an empty cache, navigation in
scrolling and dwindle layouts, actual preview pixels for offscreen windows,
capture visibility, search after focus changes, geometry updates,
workspace switching, close/reopen, Ctrl+letter dock focus/launch actions, and
pointer-driven pin reordering, cancellation, launcher/dock context menus,
hiding and unhiding apps, search exclusion, changing an icon through a stand-in
file chooser portal with the clone and reset of a system desktop entry, the
desktop dock's layer, reserved height, pointer activation while the overview is
closed and the dock's scale-up on open, and persistence across shell restarts.
Workspace animation checks sample intermediate positions in both directions
and reverse a transition while Hyprland's active workspace changes immediately.
Pixel checks verify rounded and square window/wallpaper corners after a config
reload, plus rounding in the strip layout after reopening.
The launch test uses a temporary desktop entry and runs `gtk-launch` directly
inside the test session, bypassing UWSM's host-systemd scope wrapper.
It uses the machine's installed system
packages, so this tests independence from personal configuration rather than a
fresh OS installation. Test-only tools are `bwrap`, `dbus-run-session`, `git`,
`python3`, `foot`, `wtype`, and `grim`.

## Preview behavior

The overview follows Hyprland's reported window positions and focused address.
Focus, layout and workspace changes take effect immediately; closing the view
only hides it. Geometry notifications come from the native companion, without
shell polling or changes to individual keybindings.

Scrolling workspaces slide vertically with a 220 ms ease-out animation.
Reversing direction mid-transition continues from the current position.
The layout mode is chosen when the overview opens and stays fixed until it closes.

Every window intersecting the overview viewport gets a live preview, including
scrolling columns outside the desktop monitor. Fully clipped previews stop
capturing, as do all previews when the overview closes.

Window previews and wallpapers follow Hyprland's `decoration:rounding`, scaled
to their size. Their content is clipped to those corners in both layouts.
Config reloads update the rounding while open, and reopening refreshes it too.

## Menu model and reloads

- `MenuModel.js` is a copy of the Omarchy menu's model
  (`$OMARCHY_PATH/shell/plugins/menu/MenuModel.js`); re-copy it if the menu
  format changes upstream. Its license is preserved in
  [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
- The manifest sets `keepLoaded` so omaview opens instantly and the desktop
  dock stays up. The kept instance is not replaced on hot reload, so after
  editing the QML run `omarchy restart shell`.
- `Dock.qml` draws the dock for both the overview and the desktop; `AppMenu.qml`
  is the context menu both use. Dock slots are a `ListModel` keyed by item, so
  windows opening, closing or changing focus update icons in place.
- Every app icon is decoded once per shell session at `iconDecodeSize` (128)
  by hidden holders in the overview window, and the grid, dock and window
  badges all request that same size. Qt's pixmap cache only keeps about 2 MB
  of unreferenced images, so without the holders a tile recreated on open,
  search or scroll decoded its icon again and popped in late.
- The native companion is loaded once per Hyprland session. Reopening skips the
  loader until Hyprland reports `omaview>>unloaded` or a state query fails, which
  reruns it once.
- Running windows for the dock come from `Hyprland.toplevels`, and focus order
  from `activewindowv2` events, so no process runs while the overview is closed.
- Window previews use Hyprland's toplevel export via Quickshell's
  `ScreencopyView`, so windows on other workspaces are live too.
