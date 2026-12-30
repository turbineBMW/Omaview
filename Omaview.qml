import Quickshell
import Quickshell.Io
import Quickshell.Services.UPower
import Quickshell.Wayland
import Quickshell.Hyprland
import QtQuick
import qs.Commons
import qs.Ui
import "MenuModel.js" as MenuModel
import "Navigation.js" as Navigation

// Omaview: a fullscreen niri-style workspace view on top, a GNOME-style grid
// of apps and Omarchy menus in the middle, and a dock at the bottom.
//
//   omarchy-shell shell toggle turbinebmw.omaview '{}'
//
// Payload: {"layout":"scrolling"|"strip"} forces the top section's mode
// instead of following the active workspace's layout; {"menu":"setup"} opens
// straight into an Omarchy submenu.
Item {
  id: root

  property string omarchyPath: Quickshell.env("OMARCHY_PATH")
  readonly property string configHome: Quickshell.env("XDG_CONFIG_HOME") || (Quickshell.env("HOME") + "/.config")
  property var shell: null
  property var manifest: null

  property bool opened: false
  property bool stateLoaded: false
  property string layoutOverride: ""

  // The shell's shared app library when the host grants it; otherwise the
  // same behavior is rebuilt from DesktopEntries below.
  readonly property var appLibrary: root.shell && root.shell.appLibrary ? root.shell.appLibrary : null

  function appEntries() {
    var out = []
    if (root.appLibrary) {
      var sorted = root.appLibrary.sortedEntries("")
      for (var i = 0; i < sorted.length; i++) out.push(sorted[i].entry)
      return out
    }
    var values = DesktopEntries.applications.values || []
    for (var j = 0; j < values.length; j++)
      if (values[j] && !values[j].noDisplay && values[j].name) out.push(values[j])
    out.sort(function(a, b) { return String(a.name).toLowerCase().localeCompare(String(b.name).toLowerCase()) })
    return out
  }

  function launchApp(appId, name) {
    if (!appId) return
    if (root.appLibrary) root.appLibrary.launch(appId, name)
    else Util.execDetached("uwsm-app -- gtk-launch " + Util.shellQuote(appId + ".desktop"))
  }

  property bool iconsRefreshed: false

  // Milliseconds since open(), including any cold native bootstrap.
  property double openStarted: 0
  property int panelReadyMs: -1
  property int firstFrameMs: -1
  property bool capturesReady: false
  property int previewsReadyMs: -1

  function checkPreviews() {
    if (!panel.visible || root.previewsReadyMs >= 0) return
    var previews = root.previewStatus()
    var count = 0
    for (var i = 0; i < previews.length; i++) {
      if (!previews[i].capturing) continue
      if (!previews[i].hasContent) return
      count++
    }
    if (count) root.previewsReadyMs = Date.now() - root.openStarted
  }

  function startCaptures() {
    if (panel.visible) root.capturesReady = true
  }

  function refreshAfterOpen() {
    if (!panel.visible) return
    Style.refresh()
    wallpaperProc.running = true
    root.evaluateGuards()
  }

  Connections {
    target: root.opened && root.firstFrameMs < 0 ? panel.contentItem.Window.window : null
    // Let Qt submit the initial layout before screencopy negotiates buffers.
    function onAfterAnimating() { Qt.callLater(root.startCaptures) }
    function onFrameSwapped() {
      if (panel.visible && root.firstFrameMs < 0) {
        root.firstFrameMs = Date.now() - root.openStarted
        root.startCaptures()
        Qt.callLater(root.refreshAfterOpen)
      }
    }
  }

  function open(payloadJson) {
    root.openStarted = Date.now()
    root.snapshotCount = 0
    root.patchCount = 0
    root.panelReadyMs = -1
    root.firstFrameMs = -1
    root.capturesReady = false
    root.previewsReadyMs = -1
    var payload = ({})
    try { payload = JSON.parse(payloadJson || "{}") } catch (e) { payload = ({}) }

    root.layoutOverride = String(payload.layout || "")
    root.allApps = payload.page === "apps"
    root.filterText = ""
    root.navStack = []
    root.activeMenu = "root"
    root.setDockHints(false)
    root.clearDockDrag()
    root.closeAppMenu()
    workspaceAnimation.stop()
    root.stateLoaded = false
    root.nativeError = ""
    root.nativeRecovered = false
    root.modePending = true
    root.opened = true
    if (root.nativeReady) root.refreshState()
    else root.startNative(false)
    // The app library rescans icons itself whenever desktop entries change;
    // one explicit refresh per shell session covers icons placed after start.
    if (root.appLibrary && !root.iconsRefreshed) { root.iconsRefreshed = true; root.appLibrary.refreshIcons() }
    if (payload.menu) root.setActiveMenu(MenuModel.resolveRoute(root.items, root.itemOrder, payload.menu), false)
    else root.rebuildDisplay(true)
  }

  // Hyprland already owns the selected window and layout. Closing only
  // removes the layer; Hyprland returns keyboard input to its active window.
  function close() {
    root.opened = false
    root.setDockHints(false)
    root.clearDockDrag()
    root.closeAppMenu()
    workspaceAnimation.stop()
    stateSocket.cancel()
  }

  // Two pages: the workspaces, and the apps (all of them, a menu, or what a
  // search found). Typing goes to the apps by itself, and clearing what was
  // typed comes back unless they were asked for (allApps).
  property bool allApps: false
  readonly property bool appsPage: root.allApps || root.filterText !== "" || root.activeMenu !== "root"
  onAppsPageChanged: if (!appsPage) root.releaseTouchKeyboard()

  function showAllApps() {
    root.closeAppMenu()
    root.allApps = true
  }

  function showOverview() {
    root.allApps = false
    root.navStack = []
    root.setActiveMenu("root", false)
  }

  // Touching the search bar brings up the on-screen keyboard of the Tablet
  // plugin, if that is there and in tablet mode. It answers with how much of
  // the bottom of the screen the keyboard covers. Without it this does nothing.
  property bool touchKeyboard: false
  property int touchKeyboardHeight: 0
  function engageSearch(touched) {
    root.showAllApps()
    keyCatcher.forceActiveFocus()
    if (!touched || keyboardSummon.running) return
    root.touchKeyboard = true
    keyboardSummon.running = true
  }
  function releaseTouchKeyboard() {
    if (!root.touchKeyboard) return
    root.touchKeyboard = false
    root.touchKeyboardHeight = 0
    Quickshell.execDetached(["omarchy-shell", "osk", "release"])
  }
  Process {
    id: keyboardSummon
    command: ["omarchy-shell", "osk", "summon", "name"]
    stdout: SplitParser {
      onRead: function(line) {
        var height = parseInt(line, 10)
        if (root.touchKeyboard && height > 0) root.touchKeyboardHeight = Math.min(height, panel.layoutHeight / 2)
      }
    }
    // Closed while it was still coming up.
    onExited: if (!root.touchKeyboard) Quickshell.execDetached(["omarchy-shell", "osk", "release"])
  }

  property bool nativeReady: false
  property bool nativeRecovered: false
  property string nativeError: ""
  function nativeBootstrapEnvironment() {
    var allowed = ({})
    var cacheHome = Quickshell.env("XDG_CACHE_HOME")
    var runtimeDirectory = Quickshell.env("XDG_RUNTIME_DIR")
    var instance = Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE")
    if (cacheHome) allowed.XDG_CACHE_HOME = cacheHome
    if (runtimeDirectory) allowed.XDG_RUNTIME_DIR = runtimeDirectory
    if (instance) allowed.HYPRLAND_INSTANCE_SIGNATURE = instance
    return allowed
  }
  // Let the shell finish starting, then load the cached companion. A new
  // Hyprland needs it compiled again, which waits for the notification's
  // Rebuild button or the first open. Other errors are reported on demand.
  Timer {
    interval: 1500
    running: true
    onTriggered: if (!root.nativeReady && !nativeLoader.running && !root.opened) root.startNative(true)
  }

  readonly property string nativeRebuildTitle: "Omaview needs a rebuild"
  property bool nativeRebuilding: false

  function startNative(loadOnly) {
    if (nativeLoader.running) return
    nativeLoader.loadOnly = loadOnly
    nativeLoader.running = true
  }

  // The Rebuild button: omarchy-shell shell call turbinebmw.omaview rebuildNative ''
  function rebuildNative() {
    if (root.nativeReady) return "ready"
    root.nativeRebuilding = true
    root.startNative(false)
    return "building"
  }

  function finishNative(code, loadOnly) {
    // An open or a Rebuild click that arrived during the startup check.
    if (code === 3 && loadOnly && (root.opened || root.nativeRebuilding)) {
      Qt.callLater(function() { root.startNative(false) })
      return
    }
    var rebuilding = root.nativeRebuilding
    root.nativeRebuilding = false
    if (code === 0) {
      root.nativeReady = true
      if (root.nativeNoticeSent) Quickshell.execDetached(["omarchy-notification-dismiss", root.nativeRebuildTitle])
      if (rebuilding) root.notifyNative(["-t", "6000", "Omaview is ready", "The native helper was rebuilt and loaded. No restart needed."])
      if (root.opened) root.refreshState()
      return
    }
    if (code === 3) {
      root.nativeNoticeSent = true
      root.notifyNative(["--sticky", root.nativeRebuildTitle,
        "Its native helper has to be compiled for this version of Hyprland. This takes a few seconds.",
        "--action", "Rebuild", "omarchy-shell", "shell", "call", "turbinebmw.omaview", "rebuildNative", ""])
      return
    }
    console.warn("Omaview native companion:", root.nativeError)
    var wasOpened = root.opened
    if (wasOpened) root.close()
    var detail = (root.nativeError || "Native Hyprland companion failed to load.").replace(/^Omaview: /, "").slice(0, 400)
    if (code === 4) {
      // Clicking a card runs its first action, so that one must be harmless.
      root.notifyNative(["--sticky", "Omaview needs a new session", detail,
        "--action", "Later", "true", "--action", "Log out", "omarchy", "system", "logout"])
    } else if (rebuilding) {
      root.notifyNative(["--sticky", "Omaview could not be rebuilt", "--body-text", detail,
        "--action", "Try again", "omarchy-shell", "shell", "call", "turbinebmw.omaview", "rebuildNative", ""])
    } else if (wasOpened) {
      root.notifyNative(["Omaview could not open", "--body-text", detail])
    }
  }

  property bool nativeNoticeSent: false
  // At login the notification service may start after this plugin. The app
  // name is left out: Omarchy's image viewer is also called Omaview.
  function notifyNative(args) {
    nativeNotice.attempts = 0
    nativeNotice.command = ["omarchy-notification-send", "-g", "󰕮", "--transient"].concat(args)
    nativeNotice.running = true
  }
  Process {
    id: nativeNotice
    property int attempts: 0
    onExited: function(code) { if (code !== 0 && ++attempts < 6) nativeNoticeRetry.restart() }
  }
  Timer {
    id: nativeNoticeRetry
    interval: 2000
    onTriggered: nativeNotice.running = true
  }

  Process {
    id: nativeLoader
    property bool loadOnly: false
    clearEnvironment: true
    environment: root.nativeBootstrapEnvironment()
    command: ["/usr/bin/python3", "-I", "-S",
      decodeURIComponent(Qt.resolvedUrl("native/ensure-native.py").toString().replace(/^file:\/\//, ""))].concat(loadOnly ? ["--load-only"] : [])
    stderr: StdioCollector { onStreamFinished: root.nativeError = text.trim() }
    onExited: function(code) { root.finishNative(code, loadOnly) }
  }

  // A state query that fails while the companion was assumed loaded means
  // the shell missed its unload; verify and reload it once, then give up.
  function recoverNative() {
    if (!root.opened || root.stateLoaded) return
    if (root.nativeRecovered) {
      root.close()
      Quickshell.execDetached(["/usr/bin/notify-send", "Omaview could not open", "The native Hyprland companion is not answering."])
      return
    }
    root.nativeRecovered = true
    root.nativeReady = false
    root.startNative(false)
  }

  function status(arg) {
    return JSON.stringify({ opened: root.opened, nativeReady: root.nativeReady, panelVisible: panel.visible,
      updates: { snapshots: root.snapshotCount, patches: root.patchCount },
      timing: { panelReadyMs: root.panelReadyMs, firstFrameMs: root.firstFrameMs, previewsReadyMs: root.previewsReadyMs },
      workspace: root.activeWsId, focusedAddress: root.focusedAddress, rounding: root.previewRounding,
      page: root.appsPage ? "apps" : "overview", controls: root.controlGeometry(), touchKeyboard: root.touchKeyboard,
      filter: root.filterText, clients: root.clientsByWs, previews: root.previewStatus(), error: root.nativeError,
      dockHintsVisible: root.dockHintsVisible, dockShortcutKeys: root.dockShortcutKeys, dock: root.dockItems,
      launchingApps: Object.keys(root.launchingApps),
      activeMenu: root.activeMenu, rows: root.rows, gridSlots: root.gridSlotGeometry(), hiddenApps: root.hiddenApps,
      appMenu: { appId: root.contextAppId, source: root.contextSource, actions: root.contextActions,
        rows: root.contextActions.map(function(_, index) { return appMenu.rowGeometry(index) }),
        x: appMenu.card.x, y: appMenu.card.y, w: appMenu.card.width, rowHeight: root.contextRowHeight },
      dockSlots: overviewDock.slotGeometry(), dockDragging: overviewDock.dragging, dockDropValid: overviewDock.dropValid,
      dockShown: overviewDock.shown, dockHeight: overviewDock.height, dockRadius: overviewDock.radius, dockWidth: overviewDock.width, dockFitScale: overviewDock.fitScale,
      desktopDock: root.desktopDockEnabled, desktopDocks: root.desktopDockStatus(),
      settings: root.effectiveSettings(), theme: root.themeDockStatus(),
      iconPick: iconPickProc.running ? iconPickProc.appId : "", iconOverrides: root.iconOverrides,
      workspaceMotion: { running: workspaceAnimation.running, position: root.workspacePosition,
        duration: root.previewDuration, frames: root.slideFrames, maxGapMs: root.slideMaxGap,
        views: root.workspaceStackStatus() }, wallpapers: root.wallpaperStatus() })
  }

  function previewStatus() {
    var result = []
    var previews = root.scrollingMode ? scrollingPreviews : workspacePreviews
    for (var i = 0; i < previews.count; i++) {
      var workspace = previews.itemAt(i)
      if (workspace) result = result.concat(workspace.previewStatus())
    }
    return result
  }

  function wallpaperStatus() {
    var result = []
    var previews = root.scrollingMode ? scrollingPreviews : workspacePreviews
    for (var i = 0; i < previews.count; i++) {
      var workspace = previews.itemAt(i)
      if (workspace) result.push(workspace.wallpaperStatus())
    }
    return result
  }

  function refresh() {
    defaultMenuFile.reload()
    userMenuFile.reload()
    return "ok"
  }

  function ping() { return "ok" }

  // ------------------------------------------------------------- settings

  // ~/.config/omarchy/omaview.json, all keys optional:
  //   overviewBackground     "transparent" | "solid" | "auto"  backdrop & dock mode
  //                          ("transparent"; "auto" goes solid in power-saver)
  //   overviewZoom           0.2..0.75  size of a workspace in the overview, as a
  //                          share of the screen; Niri's default and maximum (0.5)
  //   overviewOpacity        0..1    backdrop tint opacity when transparent (0.65)
  //   desktopDock            bool    show the dock on the desktop (false)
  //   desktopDockPosition    "bottom" | "left" | "right" | "top"  screen edge ("bottom")
  //   desktopDockVisibility  "always" | "intellihide" | "autohide" | "off"  ("always");
  //                          "off" is saved as desktopDock false, keeping the last mode
  //   desktopDockMargin      number  gap from the screen edge, in style units (14)
  //   desktopDockIconSize    number  desktop dock icon size, in style units (35)
  //   desktopDockBorder      bool    outline around the desktop dock (true)
  //   dockBackground         "theme" | "bar" | "app"  color behind the desktop dock ("theme":
  //                          the theme's [omaview] dock-background, else the bar's)
  //   dockOpacity            0..1    opacity of that color (0.85)
  //   dockSpacing            number  gap between dock icons, in style units (6);
  //                          at most 10 in the overview
  //   dockPadding            number  space around the dock's icons, in style units (10)
  property var settings: ({})
  readonly property var settingLimits: ({
    overviewZoom: { fallback: 0.5, min: 0.2, max: 0.75 },
    overviewOpacity: { fallback: 0.65, min: 0, max: 1 },
    desktopDockMargin: { fallback: 14, min: 0, max: 200 },
    desktopDockIconSize: { fallback: 35, min: 16, max: 96 },
    dockOpacity: { fallback: 0.85, min: 0, max: 1 },
    dockSpacing: { fallback: 6, min: 0, max: 40 },
    dockPadding: { fallback: 10, min: 0, max: 40 }
  })
  readonly property var overviewBackgroundModes: ["transparent", "solid", "auto"]
  readonly property string overviewBackground: root.overviewBackgroundModes.indexOf(root.settings.overviewBackground) >= 0 ? root.settings.overviewBackground : "transparent"
  readonly property bool powerSaverActive: PowerProfiles.profile === PowerProfile.PowerSaver
  readonly property real overviewZoom: root.settingNumber("overviewZoom")
  readonly property real overviewOpacity: root.settingNumber("overviewOpacity")
  readonly property bool desktopDockEnabled: root.settings.desktopDock === true && root.settings.desktopDockVisibility !== "off"
  readonly property var desktopDockPositionModes: ["bottom", "left", "right", "top"]
  readonly property string desktopDockPosition: root.desktopDockPositionModes.indexOf(root.settings.desktopDockPosition) >= 0 ? root.settings.desktopDockPosition : "bottom"
  readonly property bool desktopDockVertical: root.desktopDockPosition === "left" || root.desktopDockPosition === "right"
  readonly property var desktopDockVisibilityModes: ["always", "intellihide", "autohide", "off"]
  readonly property string desktopDockVisibility: root.desktopDockEnabled ? root.dockVisibilityMode(root.settings.desktopDockVisibility) : "off"

  // Earlier versions used Omarchy's names for the auto-hide modes.
  function dockVisibilityMode(name) {
    var mode = String(name || "").toLowerCase()
    if (mode === "first-app") return "intellihide"
    if (mode === "hidden") return "autohide"
    return root.desktopDockVisibilityModes.indexOf(mode) >= 0 ? mode : "always"
  }

  // "off" only turns the dock off, so turning it on again restores the mode.
  function dockVisibilityPatch(mode) {
    return mode === "off" ? { desktopDock: false } : { desktopDock: true, desktopDockVisibility: mode }
  }
  readonly property real desktopDockMargin: Style.space(root.settingNumber("desktopDockMargin"))
  readonly property real desktopDockIconSize: Style.space(root.settingNumber("desktopDockIconSize"))
  readonly property bool desktopDockBorder: root.settings.desktopDockBorder !== false
  readonly property var dockBackgroundModes: ["theme", "bar", "app"]
  readonly property string dockBackground: root.dockBackgroundModes.indexOf(root.settings.dockBackground) >= 0 ? root.settings.dockBackground : "theme"
  readonly property real dockOpacity: root.settingNumber("dockOpacity")
  readonly property real dockSpacing: Style.space(root.settingNumber("dockSpacing"))
  readonly property real dockPadding: Style.space(root.settingNumber("dockPadding"))

  // Themes override the overview and dock colors through an [omaview] section
  // of the shell's theme values: a theme ships themes/<name>/shell.omaview.toml
  // and omarchy-theme-set folds it into the staged shell.toml, or the user puts
  // the section in ~/.config/omarchy/shell.toml. Keys: overview-background
  // (falls back to menu.background), plus dock-background, dock-border,
  // desktop-dock-background and desktop-dock-border, each with an -alpha
  // companion (the desktop keys fall back to the dock ones). Values are hex
  // colors, palette roles (background, foreground, accent, muted, urgent) or
  // another shell.toml key. The dock background keys apply while omaview.json's
  // dockBackground is "theme" (its default); the border keys always apply.
  function themeColor(keys, fallback) {
    var values = Color.shellValues
    for (var i = 0; i < keys.length; i++) {
      var raw = values["omaview." + keys[i]]
      if (typeof raw === "string" && raw.length > 0) return Color.flatColor(raw, fallback)
    }
    return null
  }

  function themeAlpha(keys, fallback) {
    var values = Color.shellValues
    for (var i = 0; i < keys.length; i++) {
      var number = Number(values["omaview." + keys[i] + "-alpha"])
      if (typeof values["omaview." + keys[i] + "-alpha"] === "string" && isFinite(number)) return Util.clampAlpha(number)
    }
    return fallback
  }

  readonly property bool solidBackground: root.overviewBackground === "solid"
    || (root.overviewBackground === "auto" && root.powerSaverActive)
  readonly property color overviewBackgroundColor: {
    var themed = root.themeColor(["overview-background"], Color.menu.background)
    return themed !== null ? themed : Color.menu.background
  }
  readonly property real overviewBackgroundAlpha: root.solidBackground ? 1 : root.overviewOpacity

  readonly property color settingBackgroundColor: root.dockBackground === "app" ? Color.background : Color.bar.background
  readonly property bool themeBackground: root.dockBackground === "theme"

  // The bar's look from shell.json's bar.background: "opaque", "glassy" or
  // "none" (clear), read the way the bar reads it. A dock whose color comes
  // from the bar takes the bar's alpha as drawn: [bar] background-alpha when
  // opaque, capped at 0.35 when glassy (Bar.qml's glassBackground). A clear
  // bar has no alpha worth copying, so the dock keeps dockOpacity then.
  property string barLook: "none"
  readonly property real barGlassAlpha: 0.35
  readonly property real barAlpha: root.barLook === "opaque" ? Color.bar.background.a
    : (root.barLook === "glassy" ? Math.min(Color.bar.background.a, root.barGlassAlpha) : -1)
  readonly property bool followsBarAlpha: root.barAlpha >= 0
  // Alpha for a dock background: a theme's -alpha key while dockBackground is
  // "theme", then the bar's alpha whenever the color is the bar's, then
  // dockOpacity.
  function dockAlpha(keys) {
    if (root.solidBackground) return 1
    var themed = root.themeBackground ? root.themeAlpha(keys, -1) : -1
    if (themed >= 0) return themed
    var barColored = root.dockBackground === "bar" || (root.themeBackground && root.themeColor(keys, Color.background) === null)
    return barColored && root.followsBarAlpha ? root.barAlpha : root.dockOpacity
  }
  // True while the dock's alpha comes from the theme or the bar rather than
  // dockOpacity, so the settings panel's Opacity stepper would do nothing.
  function dockAlphaSource(keys) {
    if (root.solidBackground) return "solid"
    if (root.themeBackground && root.themeAlpha(keys, -1) >= 0) return "theme"
    var barColored = root.dockBackground === "bar" || (root.themeBackground && root.themeColor(keys, Color.background) === null)
    return barColored && root.followsBarAlpha ? "bar" : ""
  }

  // The overview's dock is the same light glass as its search bar, without an
  // outline, unless the theme has a color or border for it. The dockBackground
  // and dockOpacity settings are the desktop dock's.
  readonly property real glassAlpha: 0.09
  readonly property var themedDockBackground: root.themeBackground ? root.themeColor(["dock-background"], Color.background) : null
  readonly property color dockBackgroundColor: root.themedDockBackground !== null ? root.themedDockBackground : Color.foreground
  readonly property real dockBackgroundAlpha: root.themedDockBackground !== null ? root.dockAlpha(["dock-background"]) : root.glassAlpha
  readonly property color dockBorderColor: {
    var themed = root.themeColor(["dock-border"], Color.foreground)
    return themed !== null ? Util.alpha(themed, root.themeAlpha(["dock-border"], 0.18)) : "transparent"
  }
  readonly property color desktopDockBackgroundColor: {
    var themed = root.themeBackground ? root.themeColor(["desktop-dock-background", "dock-background"], Color.background) : null
    return themed !== null ? themed : (root.themeBackground ? Color.bar.background : root.settingBackgroundColor)
  }
  readonly property real desktopDockBackgroundAlpha: root.dockAlpha(["desktop-dock-background", "dock-background"])
  readonly property color desktopDockBorderColor: {
    var themed = root.themeColor(["desktop-dock-border", "dock-border"], Color.foreground)
    return Util.alpha(themed !== null ? themed : Color.foreground, root.themeAlpha(["desktop-dock-border", "dock-border"], 0.18))
  }

  function themeDockStatus() {
    var out = ({})
    var values = Color.shellValues
    for (var key in values) if (key.indexOf("omaview.") === 0) out[key] = values[key]
    return { keys: out, powerSaver: root.powerSaverActive, solidBackground: root.solidBackground,
      barLook: root.barLook, barAlpha: root.barAlpha,
      overviewBackground: String(root.overviewBackgroundColor), overviewBackgroundAlpha: root.overviewBackgroundAlpha,
      dockBackground: String(root.dockBackgroundColor), dockBackgroundAlpha: root.dockBackgroundAlpha,
      dockBorder: String(root.dockBorderColor), desktopDockBackground: String(root.desktopDockBackgroundColor),
      desktopDockBackgroundAlpha: root.desktopDockBackgroundAlpha, desktopDockBorder: String(root.desktopDockBorderColor) }
  }

  function settingNumber(key) {
    var limit = root.settingLimits[key]
    var value = Number(root.settings[key])
    if (!isFinite(value)) return limit.fallback
    return Math.max(limit.min, Math.min(limit.max, value))
  }

  function applySettings(raw) {
    var parsed = ({})
    try { parsed = JSON.parse(raw) } catch (e) { parsed = ({}) }
    root.settings = parsed && typeof parsed === "object" && !Array.isArray(parsed) ? parsed : ({})
  }

  function updateSettings(patch) {
    var next = ({})
    for (var key in root.settings) next[key] = root.settings[key]
    // An undefined value removes the key, restoring its default.
    for (var changed in patch) {
      if (patch[changed] === undefined) delete next[changed]
      else next[changed] = patch[changed]
    }
    root.settings = next
    // Writes are atomic and asynchronous; a second one while the first is in
    // flight would be dropped, so a burst of changes lands as one write.
    settingsWrite.restart()
  }

  Timer {
    id: settingsWrite
    interval: 50
    onTriggered: {
      settingsFile.setText(JSON.stringify(root.settings, null, 2) + "\n")
    }
  }

  function setDesktopDock(enabled) {
    var patch = { desktopDock: enabled === true }
    if (enabled && root.settings.desktopDockVisibility === "off") patch.desktopDockVisibility = undefined
    root.updateSettings(patch)
  }

  // omarchy-shell shell call turbinebmw.omaview setting 'desktopDockMargin=20'
  // Returns the key's effective value; a bare key only reads it.
  function setting(arg) {
    var text = String(arg || "").trim()
    var at = text.indexOf("=")
    var key = (at >= 0 ? text.substring(0, at) : text).trim()
    var known = ["overviewBackground", "overviewZoom", "overviewOpacity", "desktopDock", "desktopDockPosition", "desktopDockVisibility",
      "desktopDockMargin", "desktopDockIconSize", "desktopDockBorder", "dockBackground", "dockOpacity", "dockSpacing", "dockPadding"]
    if (known.indexOf(key) < 0) return "unknown setting: " + key
    if (at >= 0) {
      var raw = text.substring(at + 1).trim()
      var value
      if (key === "overviewBackground") value = root.overviewBackgroundModes.indexOf(raw.toLowerCase()) >= 0 ? raw.toLowerCase() : "transparent"
      else if (key === "dockBackground") value = root.dockBackgroundModes.indexOf(raw) >= 0 ? raw : "theme"
      else if (key === "desktopDockPosition") value = root.desktopDockPositionModes.indexOf(raw.toLowerCase()) >= 0 ? raw.toLowerCase() : "bottom"
      else if (key === "desktopDockVisibility") value = root.dockVisibilityMode(raw)
      else if (key === "desktopDock" || key === "desktopDockBorder") value = ["on", "true", "1", "yes"].indexOf(raw.toLowerCase()) >= 0
      else {
        value = Number(raw)
        if (!isFinite(value)) return "not a number: " + raw
        var limit = root.settingLimits[key]
        value = Math.max(limit.min, Math.min(limit.max, value))
      }
      if (key === "desktopDock") root.setDesktopDock(value)
      else {
        var patch = ({})
        patch[key] = value
        root.updateSettings(key === "desktopDockVisibility" ? root.dockVisibilityPatch(value) : patch)
      }
    }
    return JSON.stringify(root.effectiveSettings()[key])
  }

  function effectiveSettings() {
    return { overviewBackground: root.overviewBackground, overviewZoom: root.overviewZoom, overviewOpacity: root.overviewOpacity,
      desktopDock: root.desktopDockEnabled, desktopDockPosition: root.desktopDockPosition,
      desktopDockVisibility: root.desktopDockVisibility, desktopDockMargin: root.settingNumber("desktopDockMargin"),
      desktopDockIconSize: root.settingNumber("desktopDockIconSize"), desktopDockBorder: root.desktopDockBorder,
      dockBackground: root.dockBackground, dockOpacity: root.dockOpacity,
      dockSpacing: root.settingNumber("dockSpacing"), dockPadding: root.settingNumber("dockPadding") }
  }

  // omarchy-shell shell call turbinebmw.omaview desktopDock on|off|toggle
  function desktopDock(arg) {
    var value = String(arg || "").trim().toLowerCase()
    if (value === "on" || value === "true" || value === "1") root.setDesktopDock(true)
    else if (value === "off" || value === "false" || value === "0") root.setDesktopDock(false)
    else if (value === "toggle") root.setDesktopDock(!root.desktopDockEnabled)
    return root.desktopDockEnabled ? "on" : "off"
  }

  FileView {
    id: settingsFile
    path: root.configHome + "/omarchy/omaview.json"
    watchChanges: true
    printErrors: false
    atomicWrites: true
    onLoaded: root.applySettings(text())
    onLoadFailed: root.settings = ({})
    // A change on disk while a write is pending is ours; keep the newer state.
    onFileChanged: if (!settingsWrite.running) reload()
    onSaveFailed: console.warn("Omaview could not save omaview.json")
  }

  // ------------------------------------------------------- compositor state

  property var monitor: ({ name: "", x: 0, y: 0, w: 1920, h: 1080 })
  property int activeWsId: 1
  property bool scrollingMode: true
  property string activeLayout: "scrolling"   // tiledLayout of the active workspace
  property var workspaces: []        // [{id, name}] on the focused monitor, by id
  property var clientsByWs: ({})     // wsId -> [client] in monitor-local coords

  readonly property int activeWsIndex: {
    for (var i = 0; i < workspaces.length; i++) if (workspaces[i].id === activeWsId) return i
    return -1
  }
  // niri always keeps an empty workspace at the bottom; mirror that.
  property int nextFreeWsId: 2
  readonly property var nextWs: activeWsIndex >= 0 && activeWsIndex < workspaces.length - 1
    ? workspaces[activeWsIndex + 1]
    : root.clientsFor(root.activeWsId).length > 0 ? ({ id: nextFreeWsId, name: String(nextFreeWsId) }) : null

  // These are observations of the compositor, never an editable selection.
  property string focusedAddress: ""
  property string lastState: ""
  property bool modePending: false

  // Animation changes only the presentation. Workspace selection and window
  // contents always come from the latest compositor observation.
  readonly property int previewDuration: 180
  readonly property int previewEasing: Easing.OutCubic
  property real workspacePosition: 0
  property int workspaceTargetId: 0
  property string workspaceMonitor: ""
  ListModel { id: scrollingWorkspaces }
  property int slideFrames: 0
  property int slideMaxGap: 0
  property double lastSlideFrame: 0
  Connections {
    target: workspaceAnimation.running ? panel.contentItem.Window.window : null
    function onFrameSwapped() {
      var now = Date.now()
      if (root.slideFrames) root.slideMaxGap = Math.max(root.slideMaxGap, now - root.lastSlideFrame)
      root.lastSlideFrame = now
      root.slideFrames++
    }
  }
  NumberAnimation {
    id: workspaceAnimation
    target: root
    property: "workspacePosition"
    duration: root.previewDuration
    easing.type: root.previewEasing
    onStarted: {
      root.slideFrames = 0
      root.slideMaxGap = 0
    }
    onFinished: root.syncWorkspaceStack(false)
  }

  function workspaceStackStatus() {
    var result = []
    for (var i = 0; i < scrollingPreviews.count; i++) {
      var view = scrollingPreviews.itemAt(i)
      if (view) result.push({ id: view.wsId, y: view.y, h: view.height, active: view.isActive })
    }
    return result
  }

  function syncWorkspaceStack(animate) {
    if (!root.scrollingMode) {
      workspaceAnimation.stop()
      scrollingWorkspaces.clear()
      root.workspaceTargetId = 0
      return
    }

    var rows = root.workspaces.slice()
    if (root.nextWs && !rows.some(function(ws) { return ws.id === root.nextWs.id })) rows.push(root.nextWs)
    var oldIds = []
    var canAnimate = animate && root.workspaceMonitor === root.monitor.name && root.workspaceTargetId !== 0
    var selectionChanged = root.workspaceTargetId !== root.activeWsId
    for (var i = 0; i < scrollingWorkspaces.count; i++) {
      var old = scrollingWorkspaces.get(i)
      oldIds.push(old.workspaceId)
      // Hyprland may remove an empty workspace as soon as we leave it. Keep
      // its preview until it has slid out, then prune it on animation finish.
      if (canAnimate && (selectionChanged || workspaceAnimation.running)
          && !rows.some(function(ws) { return ws.id === old.workspaceId }))
        rows.push({ id: old.workspaceId, name: old.workspaceName })
    }
    rows.sort(function(a, b) { return a.id - b.id })
    var ids = rows.map(function(ws) { return ws.id })
    var target = ids.indexOf(root.activeWsId)
    if (target < 0) return
    var structureChanged = JSON.stringify(ids) !== JSON.stringify(oldIds)
    if (canAnimate && !selectionChanged && !structureChanged) {
      for (var k = 0; k < rows.length; k++)
        if (scrollingWorkspaces.get(k).workspaceName !== rows[k].name)
          scrollingWorkspaces.setProperty(k, "workspaceName", rows[k].name)
      return
    }
    var oldPosition = root.workspacePosition
    var anchor = oldIds.indexOf(root.workspaceTargetId)
    var newAnchor = ids.indexOf(root.workspaceTargetId)
    var reposition = !canAnimate || selectionChanged || structureChanged
    if (reposition) workspaceAnimation.stop()

    // Preserve delegates by workspace ID, just as WorkspaceView preserves
    // window captures by address. A focus change must not rebuild either.
    for (var row = 0; row < rows.length; row++) {
      var at = -1
      for (var j = row; j < scrollingWorkspaces.count; j++)
        if (scrollingWorkspaces.get(j).workspaceId === rows[row].id) { at = j; break }
      if (at < 0) scrollingWorkspaces.insert(row, { workspaceId: rows[row].id, workspaceName: rows[row].name })
      else {
        if (at !== row) scrollingWorkspaces.move(at, row, 1)
        scrollingWorkspaces.setProperty(row, "workspaceName", rows[row].name)
      }
    }
    if (scrollingWorkspaces.count > rows.length)
      scrollingWorkspaces.remove(rows.length, scrollingWorkspaces.count - rows.length)

    root.workspaceTargetId = root.activeWsId
    root.workspaceMonitor = root.monitor.name
    if (!reposition) return // Geometry updates must not restart the transition.
    root.workspacePosition = canAnimate && anchor >= 0 && newAnchor >= 0
      ? oldPosition + newAnchor - anchor : target
    if (root.workspacePosition !== target) {
      workspaceAnimation.from = root.workspacePosition
      workspaceAnimation.to = target
      workspaceAnimation.start()
    } else if (canAnimate) root.syncWorkspaceStack(false)
  }

  function focusDirection(dir) {
    if (!root.opened || ["l", "r", "u", "d"].indexOf(dir) < 0) return
    root.dispatch(Navigation.focus(dir))
  }

  function stepWorkspace(direction) {
    if (!root.opened) return
    root.dispatch(Navigation.stepWorkspace(direction < 0 ? -1 : 1))
  }

  function clientsFor(wsId) {
    return root.clientsByWs[wsId] || []
  }

  property int snapshotCount: 0
  property int patchCount: 0
  property var clientLocations: ({})

  // The native event contains only changed [address, x, y, width, height]
  // tuples. Never mix a patch with an older snapshot still in flight.
  function applyGeometry(raw) {
    if (!root.stateLoaded || stateSocket.busy) return false
    var changes
    try { changes = JSON.parse(raw) } catch (e) { return false }
    if (!Array.isArray(changes) || !changes.length) return false
    var next = Object.assign({}, root.clientsByWs)
    for (var i = 0; i < changes.length; i++) {
      var row = changes[i]
      if (!Array.isArray(row) || row.length !== 5) return false
      var at = root.clientLocations[row[0]]
      if (!at || !next[at.ws]) return false
      var clients = next[at.ws]
      if (clients === root.clientsByWs[at.ws]) clients = next[at.ws] = clients.slice()
      clients[at.index] = Object.assign({}, clients[at.index], {
        x: row[1] - root.monitor.x, y: row[2] - root.monitor.y, w: row[3], h: row[4]
      })
    }
    root.lastState = ""
    root.clientsByWs = next
    root.patchCount++
    return true
  }

  function refreshState() {
    if (!root.opened || !root.nativeReady) return
    if (stateSocket.busy) {
      stateSocket.rerun = true
      return
    }
    root.snapshotCount++
    stateSocket.busy = true
    stateSocket.rerun = false
    stateTimeout.restart()
    stateSocket.connected = true
  }

  function applyState(raw, data) {
    if (!root.opened) return
    if (!data || typeof data !== "object" || !data.monitors) { root.recoverNative(); return }

    root.lastState = raw
    root.focusedAddress = String((data.activewindow || {}).address || "")
    var monitors = data.monitors || []
    var mon = null
    for (var i = 0; i < monitors.length; i++) if (monitors[i].focused) mon = monitors[i]
    if (!mon && monitors.length > 0) mon = monitors[0]
    if (!mon) return

    var scale = mon.scale || 1
    var rotated = (mon.transform % 2) === 1
    var w = (rotated ? mon.height : mon.width) / scale
    var h = (rotated ? mon.width : mon.height) / scale
    if (root.monitor.name !== mon.name || root.monitor.x !== mon.x || root.monitor.y !== mon.y
        || root.monitor.w !== w || root.monitor.h !== h)
      root.monitor = { name: mon.name, x: mon.x, y: mon.y, w: w, h: h }
    // Hyprland 0.57 leaves the id out for special workspaces; 0 is never shown.
    root.activeWsId = mon.activeWorkspace ? mon.activeWorkspace.id || 0 : 1

    var wsList = []
    var activeLayout = ""
    var all = data.workspaces || []
    for (var j = 0; j < all.length; j++) {
      var ws = all[j]
      if (ws.id === root.activeWsId) activeLayout = String(ws.tiledLayout || "")
      if (!(ws.id > 0) || ws.monitorID !== mon.id) continue
      wsList.push({ id: ws.id, name: String(ws.name || ws.id) })
    }
    wsList.sort(function(a, b) { return a.id - b.id })
    var highestId = 0
    for (var wi = 0; wi < all.length; wi++) highestId = Math.max(highestId, all[wi].id || 0)
    root.nextFreeWsId = highestId + 1
    if (JSON.stringify(wsList) !== JSON.stringify(root.workspaces)) root.workspaces = wsList
    root.activeLayout = activeLayout

    // The mode is chosen once per open, from the workspace you opened on.
    // Workspace layouts are per-workspace in Omarchy, so re-deciding on every
    // switch would flip all of omaview while you move around inside it.
    if (root.modePending) {
      root.modePending = false
      if (root.layoutOverride === "scrolling") root.scrollingMode = true
      else if (root.layoutOverride === "strip") root.scrollingMode = false
      else root.scrollingMode = activeLayout === "scrolling"
    }

    var byWs = ({})
    var locations = ({})
    var history = []
    var clients = data.clients || []
    for (var k = 0; k < clients.length; k++) {
      var c = clients[k]
      if (!c.mapped || c.hidden) continue
      var client = {
        address: String(c.address || ""),
        x: c.at[0] - mon.x,
        y: c.at[1] - mon.y,
        w: c.size[0],
        h: c.size[1],
        cls: String(c["class"] || ""),
        title: String(c.title || ""),
        floating: c.floating === true,
        focused: c.address === root.focusedAddress,
        focusOrder: c.focusHistoryID,
        wsId: c.workspace ? c.workspace.id || 0 : 0
      }
      history.push(client)
      if (client.wsId <= 0 || c.monitor !== mon.id) continue
      if (!byWs[client.wsId]) byWs[client.wsId] = []
      locations[client.address] = { ws: client.wsId, index: byWs[client.wsId].length }
      byWs[client.wsId].push(client)
    }
    // Reuse unchanged arrays so other workspaces keep their preview bindings.
    for (var id in byWs) {
      var old = root.clientsByWs[id]
      var next = byWs[id]
      if (!old || old.length !== next.length) continue
      var same = true
      for (var n = 0; n < next.length && same; n++) {
        for (var key in next[n]) {
          if (old[n][key] !== next[n][key]) { same = false; break }
        }
      }
      if (same) byWs[id] = old
    }
    root.clientLocations = locations
    root.clientsByWs = byWs
    // Hyprland's focus history is authoritative while the overview is open;
    // the dock keeps following activewindowv2 events after it closes.
    history.sort(function(a, b) { return a.focusOrder - b.focusOrder })
    var ordered = history.map(function(entry) { return root.normalizeAddress(entry.address) })
    if (JSON.stringify(ordered) !== JSON.stringify(root.focusHistory)) root.focusHistory = ordered

    var screens = Quickshell.screens
    for (var s = 0; s < screens.length; s++) {
      if (screens[s].name === mon.name) { panel.screen = screens[s]; break }
    }
    root.syncWorkspaceStack(root.stateLoaded && panel.visible)
    root.stateLoaded = true
  }

  // Hyprland socket1 serves one request per connection. Collect bytes until
  // the full outer object arrives, including replies split across reads.
  Socket {
    id: stateSocket
    path: Quickshell.env("XDG_RUNTIME_DIR") + "/hypr/" + Quickshell.env("HYPRLAND_INSTANCE_SIGNATURE") + "/.socket.sock"
    property bool busy: false
    property bool rerun: false
    function cancel() {
      busy = false
      rerun = false
      stateTimeout.stop()
      connected = false
    }
    function finish(raw, data) {
      if (!busy) return
      if (rerun) Qt.callLater(root.refreshState)
      cancel()
      if (!raw) root.recoverNative()
      else if (data) root.applyState(raw, data)
    }
    onConnectionStateChanged: {
      if (connected) write("/omaview-state")
      else if (busy) finish("")
    }
    onError: function(error) { if (busy) finish("") }
    parser: StdioCollector {
      waitForEnd: false
      onDataChanged: {
        if (!stateSocket.busy || !text.endsWith("}")) return
        if (root.stateLoaded && !root.modePending && text === root.lastState) {
          stateSocket.finish(text, null)
          return
        }
        var data
        try { data = JSON.parse(text) } catch (e) { return }
        stateSocket.finish(text, data)
      }
    }
  }

  Timer {
    id: stateTimeout
    interval: 1500
    onTriggered: stateSocket.finish("")
  }

  // Window focus order, most recent first, as normalized addresses. It is
  // kept while the overview is closed so the desktop dock cycles windows the
  // same way the overview does.
  property var focusHistory: []

  function noteFocus(address) {
    var key = root.normalizeAddress(address)
    if (!key) return
    var next = root.focusHistory.filter(function(entry) { return entry !== key })
    next.unshift(key)
    if (next.length > 64) next.length = 64
    root.focusHistory = next
  }

  function forgetWindow(address) {
    var key = root.normalizeAddress(address)
    if (root.focusHistory.indexOf(key) < 0) return
    root.focusHistory = root.focusHistory.filter(function(entry) { return entry !== key })
  }

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var n = event.name
      if (n === "omaview" && event.data === "unloaded") {
        root.nativeReady = false
        root.close()
        return
      }
      if (n === "activewindowv2") root.noteFocus(event.data)
      else if (n === "closewindow") root.forgetWindow(event.data)
      else if (n === "fullscreen") {
        // Hyprland's window and workspace lists do not follow fullscreen on
        // their own; keep the desktop dock's auto-hide in sync.
        Hyprland.refreshWorkspaces()
        Hyprland.refreshToplevels()
      }
      if (!root.opened) return
      if (n === "omaview" && event.data.startsWith("rects:") && root.applyGeometry(event.data.slice(6))) return
      if (n === "omaview" || n === "openwindow" || n === "closewindow" || n === "movewindowv2" || n === "workspacev2"
          || n === "createworkspacev2" || n === "destroyworkspacev2" || n === "changefloatingmode"
          || n === "focusedmonv2" || n === "activewindowv2" || n === "windowtitlev2" || n === "fullscreen"
          || n === "monitoraddedv2" || n === "monitorremoved" || n === "moveworkspacev2" || n === "configreloaded") {
        Qt.callLater(root.refreshState)
      }
    }
  }

  function normalizeAddress(address) {
    return String(address || "").toLowerCase().replace(/^0x/, "")
  }

  readonly property var toplevelsByAddress: {
    var lookup = ({})
    var tops = Hyprland.toplevels ? Hyprland.toplevels.values : []
    for (var i = 0; i < tops.length; i++) {
      lookup[root.normalizeAddress(tops[i].address)] = tops[i].wayland
    }
    return lookup
  }

  function toplevelFor(address) {
    return root.toplevelsByAddress[root.normalizeAddress(address)] || null
  }

  function dispatch(lua) {
    Hyprland.dispatch(lua)
  }

  property var pendingNoAnimUnsets: []

  function scheduleNoAnimUnset(address) {
    if (root.pendingNoAnimUnsets.indexOf(address) < 0)
      root.pendingNoAnimUnsets = root.pendingNoAnimUnsets.concat([address])
    noAnimUnsetTimer.restart()
  }

  function flushNoAnimUnsets() {
    noAnimUnsetTimer.stop()
    var addresses = root.pendingNoAnimUnsets
    root.pendingNoAnimUnsets = []
    for (var i = 0; i < addresses.length; i++)
      root.dispatch("hl.dsp.window.set_prop({ prop = 'no_anim', value = 'unset', window = 'address:" + addresses[i] + "' })")
  }

  Component.onDestruction: root.flushNoAnimUnsets()

  Timer {
    id: noAnimUnsetTimer
    interval: 400
    repeat: false
    onTriggered: root.flushNoAnimUnsets()
  }

  function focusWindow(address, keepOpen) {
    var addr = String(address || "")
    if (!/^0x[0-9a-fA-F]+$/.test(addr)) return
    root.dispatch("hl.dsp.focus({ window = 'address:" + addr + "' })")
    if (!keepOpen) root.close()
  }

  // Brings a dock window forward, restoring a minimized window to the focused
  // monitor's active workspace without animating in and raising floating windows.
  function bringForwardWindow(win, keepOpen) {
    if (!win) return
    var addr = String(win.address || "")
    if (!/^0x[0-9a-fA-F]+$/.test(addr)) return
    if (win.minimized) {
      var monitor = Hyprland.focusedMonitor
      var ws = monitor && monitor.activeWorkspace ? monitor.activeWorkspace.id : -1
      if (!(ws >= 1)) return
      root.dispatch("hl.dsp.window.set_prop({ prop = 'no_anim', value = '1', window = 'address:" + addr + "' })")
      root.dispatch("hl.dsp.window.move({ workspace = '" + ws + "', window = 'address:" + addr + "' })")
      root.scheduleNoAnimUnset(addr)
    }
    root.dispatch("hl.dsp.focus({ window = 'address:" + addr + "' })")
    root.dispatch("hl.dsp.window.alter_zorder({ mode = 'top', window = 'address:" + addr + "' })")
    if (!keepOpen) root.close()
  }

  function closeWindow(address) {
    var top = root.toplevelFor(address)
    if (top && typeof top.close === "function") top.close()
  }

  function focusWorkspace(wsId, keepOpen) {
    var id = parseInt(wsId)
    if (!(id > 0)) return
    root.dispatch("hl.dsp.focus({ workspace = '" + id + "' })")
    if (!keepOpen) root.close()
  }

  readonly property string wallpaper: Util.fileUrl(wallpaperPath)
  property string wallpaperPath: ""

  Process {
    id: wallpaperProc
    command: ["/usr/bin/readlink", "-f", (Quickshell.env("XDG_STATE_HOME") || (Quickshell.env("HOME") + "/.local/state")) + "/omarchy/current/background"]
    stdout: StdioCollector {
      onStreamFinished: root.wallpaperPath = text.trim()
    }
  }


  // ------------------------------------------------------------ menu model

  property string defaultMenuPath: omarchyPath + "/default/omarchy/omarchy-menu.jsonc"
  property string userMenuPath: root.configHome + "/omarchy/extensions/omarchy-menu.jsonc"
  property var defaultMenuItems: []
  property var userMenuItems: []
  property var items: ({})
  property var itemOrder: []
  property string activeMenu: "root"
  property var navStack: []
  property string filterText: ""
  property var rows: []
  property string rowsJson: "[]"
  property var cachedRootRows: null
  onItemsChanged: root.cachedRootRows = null
  onWhenResultsChanged: root.cachedRootRows = null
  onCheckedResultsChanged: root.cachedRootRows = null
  property var providersLoaded: ({})
  property var providerQueue: []
  property int providerRevision: 0
  property var whenResults: ({})
  property var checkedResults: ({})
  property bool guardsPending: false
  // SplitParser emits strings, so this caps retained UTF-16 code units. The
  // process is killed before an oversized stream can be merged into the model.
  readonly property int collectorCharacterLimit: 262144

  function appendBoundedOutput(target, data, description) {
    if (target.outputOverflow) return
    var chunk = String(data)
    if (chunk.length > root.collectorCharacterLimit - target.collected.length) {
      target.outputOverflow = true
      target.collected = ""
      console.warn("Omaview " + description + " exceeded the output limit")
      target.signal(9)
      return
    }
    target.collected += chunk
  }

  // Same providers the Omarchy menu knows: label\tvalue\tcurrent per line.
  readonly property var providers: ({
    "fonts": {
      script: "current=$(omarchy-font-current 2>/dev/null); omarchy-font-list 2>/dev/null | while read -r f; do [[ -z $f ]] && continue; printf '%s\\t%s\\t%s\\n' \"$f\" \"$f\" \"$current\"; done",
      icon: "",
      volatile: true,
      actionFor: function(value) { return "omarchy-font-set " + Util.shellQuote(value) }
    },
    "power-profiles": {
      script: "current=$(powerprofilesctl get 2>/dev/null); omarchy-powerprofiles-list 2>/dev/null | while read -r p; do [[ -z $p ]] && continue; printf '%s\\t%s\\t%s\\n' \"$p\" \"$p\" \"$current\"; done",
      icon: "󰐋",
      actionFor: function(value) { return "omarchy-powerprofiles-set autodetect " + Util.shellQuote(value) }
    }
  })

  function item(id) { return MenuModel.item(root.items, id) }

  function isVisible(entry) {
    if (entry && entry.kind === "app" && root.isHidden(entry.appId)) return false
    return MenuModel.isVisible(root.items, root.itemOrder, root.whenResults, entry, 0)
  }

  function rebuildItemsFromSources() {
    var merged = MenuModel.mergeMenuSources(root.defaultMenuItems, root.userMenuItems)
    root.providerRevision += 1
    root.providersLoaded = ({})
    root.providerQueue = []
    root.items = merged.items
    root.itemOrder = merged.itemOrder
    root.mergeAppRows()
    root.evaluateGuards()
    if (root.opened) root.rebuildDisplay()
  }

  // Observe in-place changes (notably icon resets) as well as additions
  // and removals. DesktopEntry properties can change without a new list.
  readonly property var applicationRows: {
    var entries = root.appEntries()
    var appRows = []
    for (var j = 0; j < entries.length; j++) {
      var entry = entries[j]
      var appId = String(entry.id || "")
      if (!appId) continue
      var subtext = String(entry.genericName || "")
      var aliases = subtext ? [subtext] : []
      try {
        if (entry.keywords && typeof entry.keywords.join === "function") aliases = aliases.concat(entry.keywords)
      } catch (e) { }
      appRows.push({
        id: "apps." + appId, parent: "apps", kind: "app", icon: "", iconFont: "",
        appIcon: String(entry.icon || ""), appId: appId,
        label: String(entry.name || appId), title: "", target: "",
        description: subtext, action: "", provider: "", aliases: aliases,
        when: "", checked: "", order: 0
      })
    }

    return appRows
  }
  onApplicationRowsChanged: Qt.callLater(root.mergeAppRows)

  function mergeAppRows() {
    var merged = MenuModel.mergeAppRows(root.items, root.itemOrder, root.applicationRows)
    root.items = merged.items
    root.itemOrder = merged.itemOrder
    if (root.opened) root.rebuildDisplay()
  }

  // Navigation always resets the grid. Refreshes from guards, providers or
  // app changes keep the current selection when nothing changed. Assigning
  // an equal array would still rebuild every delegate and reload its icon.
  function rebuildDisplay(reset) {
    var out = []
    var query = root.filterText.trim()
    var i, entry

    var home = !query && root.activeMenu === "root"
    if (home && root.cachedRootRows) {
      out = root.cachedRootRows
    } else if (root.activeMenu === root.hiddenMenuId) {
      for (i = 0; i < root.itemOrder.length; i++) {
        entry = root.item(root.itemOrder[i])
        if (!entry || entry.kind !== "app" || !root.isHidden(entry.appId)) continue
        if (query && !MenuModel.matchesQuery(entry, query, true)) continue
        out.push(MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, entry, "", 0, "app"))
      }
      out.sort(function(a, b) { return a.label.localeCompare(b.label) })
    } else if (query) {
      for (i = 0; i < root.itemOrder.length; i++) {
        entry = root.item(root.itemOrder[i])
        if (!entry || entry.id === "apps") continue
        if (!MenuModel.matchesQuery(entry, query, root.isVisible(entry))) continue
        var detail = entry.kind === "app" ? "" : MenuModel.parentPathFor(root.items, entry.id)
        out.push(MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, entry, detail,
          MenuModel.searchScore(root.items, entry, query), ""))
      }
      out.sort(function(a, b) { return a.score - b.score })
    } else if (root.activeMenu === "root") {
      // Every Omarchy menu that isn't Apps gets a tile, then the apps themselves.
      var apps = []
      for (i = 0; i < root.itemOrder.length; i++) {
        entry = root.item(root.itemOrder[i])
        if (!entry || !root.isVisible(entry)) continue
        if (entry.parent === "root" && entry.id !== "apps")
          out.push(MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, entry, "", 0, "menu"))
        else if (entry.kind === "app")
          apps.push(MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, entry, "", 0, "app"))
      }
      apps.sort(function(a, b) { return a.label.localeCompare(b.label) })
      out = out.concat(apps)
      out.push({ itemId: root.hiddenMenuId, kind: "menu", icon: "󰈉", iconFont: "",
        appIcon: "", appId: "", label: "Hidden", target: root.hiddenMenuId, detail: "", action: "" })
    } else {
      for (i = 0; i < root.itemOrder.length; i++) {
        entry = root.item(root.itemOrder[i])
        if (!entry || entry.parent !== root.activeMenu || !root.isVisible(entry)) continue
        out.push(MenuModel.displayRow(root.items, root.itemOrder, root.checkedResults, entry, "", 0, ""))
      }
    }

    var json = out === root.rows ? root.rowsJson : JSON.stringify(out)
    var changed = json !== root.rowsJson
    if (changed) {
      root.rowsJson = json
      root.rows = out
    }
    if (home) root.cachedRootRows = root.rows
    if (!changed && !reset) return
    grid.currentIndex = out.length > 0 ? 0 : -1
    grid.positionViewAtBeginning()
  }

  function setFilter(next) {
    if (next === root.filterText) return
    root.closeAppMenu()
    root.filterText = next
    if (next.trim()) root.loadProvidersForSearch()
    root.rebuildDisplay(true)
  }

  function setActiveMenu(id, pushHistory) {
    var entry = root.item(id)
    root.closeAppMenu()
    if ((!entry && id !== root.hiddenMenuId) || id === "apps") id = "root"
    if (pushHistory && id !== root.activeMenu) root.navStack = root.navStack.concat([root.activeMenu])
    root.activeMenu = id
    root.filterText = ""
    if (id !== "root") {
      root.invalidateVolatileProvider(id)
      root.loadProviderForMenu(id)
    }
    root.rebuildDisplay(true)
  }

  function goBack() {
    if (root.activeMenu === "root") return false
    var stack = root.navStack.slice()
    var previous = stack.length > 0 ? stack.pop() : "root"
    root.navStack = stack
    root.setActiveMenu(previous, false)
    return true
  }

  function activateIndex(index) {
    if (index < 0 || index >= root.rows.length) return
    var row = root.rows[index]

    if (row.kind === "app") {
      root.close()
      root.launchApp(row.appId, row.label)
    } else if (row.kind === "menu" || row.kind === "link") {
      root.setActiveMenu(row.target, true)
    } else if (row.action) {
      root.close()
      Util.execDetached(row.action)
    }
  }

  // providers ---------------------------------------------------------------

  function startProviderForMenu(id) {
    var entry = root.item(id)
    if (!entry || !entry.provider || root.providersLoaded[id]) return
    var spec = root.providers[entry.provider]
    if (!spec) return

    root.providersLoaded[id] = true
    providerProc.menuId = id
    providerProc.providerKey = entry.provider
    providerProc.revision = root.providerRevision
    providerProc.collected = ""
    providerProc.outputOverflow = false
    providerProc.command = ["/usr/bin/bash", "-lc", spec.script]
    providerProc.running = true
  }

  function loadProviderForMenu(id) {
    var entry = root.item(id)
    if (!entry || !entry.provider || entry.provider === "apps" || root.providersLoaded[id]) return
    if (providerProc.running) {
      if (root.providerQueue.indexOf(id) < 0) root.providerQueue = root.providerQueue.concat([id])
      return
    }
    root.startProviderForMenu(id)
  }

  function loadProvidersForSearch() {
    for (var i = 0; i < root.itemOrder.length; i++) {
      var entry = root.item(root.itemOrder[i])
      if (entry && entry.provider) root.loadProviderForMenu(entry.id)
    }
  }

  function invalidateVolatileProvider(id) {
    var entry = root.item(id)
    var spec = entry && entry.provider ? root.providers[entry.provider] : null
    if (spec && spec.volatile) root.providersLoaded[id] = false
  }

  function mergeProviderRows(raw, menuId, providerKey) {
    var spec = root.providers[providerKey]
    if (!spec) return
    var lines = String(raw || "").split("\n")
    var providerRows = []
    var taken = ({})
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i].trim()
      if (!line) continue
      var parts = line.split("\t")
      var label = parts[0] || ""
      var value = parts[1] || parts[0] || ""
      if (!label) continue
      var rowId = menuId + "." + MenuModel.slugify(value)
      while (taken[rowId]) rowId += "-"
      taken[rowId] = true
      providerRows.push({
        id: rowId, parent: menuId, kind: "action",
        icon: (value === (parts[2] || "")) ? "✓" : (spec.icon || ""), iconFont: "",
        label: label, title: "", target: "", description: "",
        action: spec.actionFor(value), provider: "", aliases: [], when: "", checked: "", order: 0
      })
    }
    var merged = MenuModel.swapProviderRows(root.items, root.itemOrder, menuId, providerRows)
    root.items = merged.items
    root.itemOrder = merged.itemOrder
    if (root.opened) root.rebuildDisplay()
  }

  Process {
    id: providerProc
    property string menuId: ""
    property string providerKey: ""
    property int revision: 0
    property string collected: ""
    property bool outputOverflow: false
    stdout: SplitParser {
      // Raw chunks prevent SplitParser from retaining an unlimited partial line.
      splitMarker: ""
      onRead: function(data) { root.appendBoundedOutput(providerProc, data, "provider") }
    }
    onExited: {
      if (!providerProc.outputOverflow && providerProc.revision === root.providerRevision)
        root.mergeProviderRows(providerProc.collected, providerProc.menuId, providerProc.providerKey)
      Qt.callLater(function() {
        while (!providerProc.running && root.providerQueue.length > 0) {
          var queue = root.providerQueue.slice()
          var id = queue.shift()
          root.providerQueue = queue
          root.startProviderForMenu(id)
        }
      })
    }
  }

  // guards ------------------------------------------------------------------

  function evaluateGuards() {
    if (guardProc.running) { root.guardsPending = true; return }
    root.guardsPending = false

    var script = MenuModel.guardScript(root.items)
    if (!script) { root.whenResults = ({}); root.checkedResults = ({}); return }
    guardProc.collected = ""
    guardProc.outputOverflow = false
    guardProc.command = ["/usr/bin/bash", "-lc", script]
    guardProc.running = true
  }

  Process {
    id: guardProc
    property string collected: ""
    property bool outputOverflow: false
    stdout: SplitParser {
      splitMarker: ""
      onRead: function(data) { root.appendBoundedOutput(guardProc, data, "guard") }
    }
    onExited: function(exitCode, exitStatus) {
      if (!guardProc.outputOverflow && exitCode === 0 && exitStatus === 0) {
        var nextWhen = ({})
        var nextChecked = ({})
        var lines = guardProc.collected.split("\n")
        for (var i = 0; i < lines.length; i++) {
          var line = lines[i].trim()
          var colon = line.lastIndexOf(":")
          if (colon < 0) continue
          var rest = line.substring(0, colon)
          var tagAt = rest.lastIndexOf(":")
          if (tagAt < 0) continue
          var id = rest.substring(0, tagAt)
          var tag = rest.substring(tagAt + 1)
          if (tag === "w") nextWhen[id] = line.substring(colon + 1) === "1"
          else if (tag === "c") nextChecked[id] = line.substring(colon + 1) === "1"
        }
        if (JSON.stringify(nextWhen) !== JSON.stringify(root.whenResults)) root.whenResults = nextWhen
        if (JSON.stringify(nextChecked) !== JSON.stringify(root.checkedResults)) root.checkedResults = nextChecked
        if (root.opened) root.rebuildDisplay()
      }
      if (guardProc.outputOverflow) root.guardsPending = false
      else if (root.guardsPending) Qt.callLater(function() { root.evaluateGuards() })
    }
  }

  // Apps that arrive after a failed pin load (DesktopEntries fills in async),
  // and class lookups that must follow installed or edited entries.
  Connections {
    target: DesktopEntries.applications
    function onValuesChanged() {
      root.classEntryCache = ({})
      if (root.pinnedLoaded && root.pinned.length === 0 && !pinnedFile.loaded) root.pinned = root.defaultPins()
    }
  }

  FileView {
    id: defaultMenuFile
    path: root.defaultMenuPath
    watchChanges: true
    printErrors: false
    onLoaded: { root.defaultMenuItems = MenuModel.parseMenuJsonc(text()); root.rebuildItemsFromSources() }
    onFileChanged: reload()
  }

  FileView {
    id: userMenuFile
    path: root.userMenuPath
    watchChanges: true
    printErrors: false
    onLoaded: { root.userMenuItems = MenuModel.parseMenuJsonc(text()); root.rebuildItemsFromSources() }
    onLoadFailed: { root.userMenuItems = []; root.rebuildItemsFromSources() }
    onFileChanged: reload()
  }

  // ------------------------------------------ app visibility / context menu

  readonly property string hiddenMenuId: "__omaview_hidden"
  property var hiddenApps: []
  onHiddenAppsChanged: { root.cachedRootRows = null; root.rebuildDisplay() }

  function isHidden(appId) { return root.hiddenApps.indexOf(appId) >= 0 }

  function setAppHidden(appId, hidden) {
    if (!appId || root.isHidden(appId) === hidden) return
    var next = root.hiddenApps.slice()
    if (hidden) next.push(appId)
    else next.splice(next.indexOf(appId), 1)
    root.hiddenApps = next
    hiddenFile.setText(JSON.stringify(next, null, 2) + "\n")
  }

  FileView {
    id: hiddenFile
    path: root.configHome + "/omarchy/omaview-hidden.json"
    printErrors: false
    atomicWrites: true
    onLoaded: {
      try {
        var parsed = JSON.parse(text())
        if (Array.isArray(parsed)) root.hiddenApps = parsed.map(String)
      } catch (e) { }
    }
    onLoadFailed: root.hiddenApps = []
  }

  property string contextAppId: ""
  property string contextSource: ""
  readonly property var contextActions: root.contextSource
    ? root.contextActionsFor(root.contextAppId === "__background" ? "" : root.contextAppId, root.contextSource)
    : []
  property int contextIndex: 0
  property point contextPoint: Qt.point(0, 0)
  readonly property int contextRowHeight: Style.space(44)

  function dockItemFor(keyOrAppId) {
    if (!keyOrAppId) return null
    for (var i = 0; i < root.dockItems.length; i++) {
      var d = root.dockItems[i]
      if (d.key === keyOrAppId || (d.appId && d.appId === keyOrAppId)) return d
    }
    return null
  }

  // Sources: "launcher" and "hidden" tiles, "dock" icons in the overview,
  // "desktop" icons on the desktop dock, "background" and "desktopBackground"
  // for the dock's padding, and "overviewBackground" for empty overview space.
  function contextActionsFor(appId, source) {
    var actions = []
    if (source === "hidden") {
      actions.push({ label: "Unhide app", action: "unhide" })
    } else if (source === "dock" || source === "desktop") {
      var dockItem = root.dockItemFor(appId)
      var entryId = dockItem ? dockItem.appId : (appId && appId.indexOf("class:") !== 0 ? appId : "")
      var running = !!(dockItem && dockItem.windows.length > 0)
      if (entryId) {
        actions.push({ label: root.isPinned(entryId) ? "Unpin from dock" : "Pin to dock", action: "pin" })
        if (running) actions.push({ label: "New window", action: "newWindow" })
        actions.push({ label: "Change icon…", action: "icon" })
        if (root.iconOverrides.indexOf(entryId) >= 0) actions.push({ label: "Reset icon", action: "resetIcon" })
      }
      if (running) actions.push({ label: "Quit", action: "quit" })
    } else if (appId && source !== "background" && source !== "desktopBackground" && source !== "overviewBackground") {
      actions.push({ label: root.isPinned(appId) ? "Unpin from dock" : "Pin to dock", action: "pin" })
      if (source === "launcher") actions.push({ label: "Hide app", action: "hide" })
      actions.push({ label: "Change icon…", action: "icon" })
      if (root.iconOverrides.indexOf(appId) >= 0) actions.push({ label: "Reset icon", action: "resetIcon" })
    }
    if (source === "background")
      actions.push({ kind: "stepper", arrows: true, label: "Desktop dock", key: "desktopDockVisibility", step: 1,
        value: root.desktopDockVisibility, keep: true })
    if (source === "overviewBackground") {
      actions.push(root.dockSettingRow("Size", "overviewZoom", 0.05))
      actions.push({ kind: "stepper", arrows: true, label: "Background", key: "overviewBackground", step: 1,
        value: root.overviewBackground, keep: true })
      var overviewOpacityRow = root.dockSettingRow("Opacity", "overviewOpacity", 0.05)
      if (root.solidBackground) {
        overviewOpacityRow.value = "solid"
        overviewOpacityRow.canDec = overviewOpacityRow.canInc = false
      }
      actions.push(overviewOpacityRow)
      actions.push({ label: "Reset to defaults", action: "resetOverview", keep: true })
    }
    // The desktop dock's padding opens a settings panel that stays open:
    // switches and steppers run in place and the rows track the settings.
    if (source === "desktopBackground") {
      actions.push({ kind: "stepper", arrows: true, label: "Position", key: "desktopDockPosition", step: 1,
        value: root.desktopDockPosition, keep: true })
      actions.push({ kind: "stepper", arrows: true, label: "Visibility", key: "desktopDockVisibility", step: 1,
        value: root.desktopDockVisibility, keep: true })
      actions.push({ kind: "toggle", label: "Border", action: "border", checked: root.desktopDockBorder, keep: true })
      actions.push({ kind: "stepper", arrows: true, label: "Background", key: "dockBackground", step: 1,
        value: root.dockBackground, keep: true })
      var opacity = root.dockSettingRow("Opacity", "dockOpacity", 0.05)
      // A solid background, a theme's background alpha or the bar's alpha
      // wins over dockOpacity, so the stepper would do nothing.
      var alphaSource = root.dockAlphaSource(["desktop-dock-background", "dock-background"])
      if (alphaSource !== "") {
        opacity.value = alphaSource
        opacity.canDec = opacity.canInc = false
      }
      actions.push(opacity)
      actions.push(root.dockSettingRow("Icon size", "desktopDockIconSize", 2))
      actions.push(root.dockSettingRow("Margin", "desktopDockMargin", 2))
      actions.push(root.dockSettingRow("Spacing", "dockSpacing", 1))
      actions.push(root.dockSettingRow("Padding", "dockPadding", 1))
      actions.push({ label: "Reset to defaults", action: "resetDock", keep: true })
    }
    return actions
  }

  function dockSettingRow(label, key, step) {
    var limit = root.settingLimits[key]
    var value = root.settingNumber(key)
    var percent = key === "dockOpacity" || key === "overviewOpacity" || key === "overviewZoom"
    return { kind: "stepper", label: label, key: key, step: step, keep: true,
      value: percent ? Math.round(value * 100) + "%" : String(Math.round(value * 10) / 10),
      canDec: value > limit.min, canInc: value < limit.max }
  }

  // Keys each settings panel edits; Reset to defaults removes them.
  readonly property var overviewLookKeys: ["overviewBackground", "overviewZoom", "overviewOpacity"]
  readonly property var dockLookKeys: ["desktopDockPosition", "desktopDockVisibility", "desktopDockMargin", "desktopDockIconSize",
    "desktopDockBorder", "dockBackground", "dockOpacity", "dockSpacing", "dockPadding"]

  function quitDockItem(keyOrAppId) {
    var dockItem = root.dockItemFor(keyOrAppId)
    if (!dockItem) return
    var windows = (dockItem.windows || []).slice()
    for (var i = 0; i < windows.length; i++) root.closeWindow(windows[i].address)
  }

  function runContextAction(appId, action) {
    if (action === "pin") root.togglePin(appId)
    else if (action === "newWindow") {
      var dockItem = root.dockItemFor(appId)
      if (dockItem) root.activateDockItem(dockItem, true)
      else if (appId) root.launchApp(appId, appId)
    } else if (action === "quit") root.quitDockItem(appId)
    else if (action === "hide" || action === "unhide") root.setAppHidden(appId, action === "hide")
    else if (action === "icon") root.beginIconPick(appId)
    else if (action === "resetIcon") root.applyIcon(appId, "")
    else if (action === "desktopDock") root.setDesktopDock(!root.desktopDockEnabled)
    else if (action === "border") root.updateSettings({ desktopDockBorder: !root.desktopDockBorder })
    else if (action === "resetOverview") {
      var clearedOverview = ({})
      for (var j = 0; j < root.overviewLookKeys.length; j++) clearedOverview[root.overviewLookKeys[j]] = undefined
      root.updateSettings(clearedOverview)
    } else if (action === "resetDock") {
      var cleared = { desktopDock: true }
      for (var i = 0; i < root.dockLookKeys.length; i++) cleared[root.dockLookKeys[i]] = undefined
      root.updateSettings(cleared)
    }
  }

  // Steps a numeric setting, rounded so repeated 0.05 steps stay exact;
  // enum settings cycle through their modes in either direction.
  function stepSetting(key, delta) {
    var patch = ({})
    var enumModes = key === "overviewBackground" ? root.overviewBackgroundModes
      : key === "dockBackground" ? root.dockBackgroundModes
      : key === "desktopDockPosition" ? root.desktopDockPositionModes
      : key === "desktopDockVisibility" ? root.desktopDockVisibilityModes
      : null
    if (enumModes) {
      var current = key === "overviewBackground" ? root.overviewBackground
        : key === "dockBackground" ? root.dockBackground
        : key === "desktopDockPosition" ? root.desktopDockPosition
        : root.desktopDockVisibility
      var count = enumModes.length
      patch[key] = enumModes[((enumModes.indexOf(current) + Math.round(delta)) % count + count) % count]
      if (key === "desktopDockVisibility") patch = root.dockVisibilityPatch(patch[key])
    } else {
      var limit = root.settingLimits[key]
      var next = Math.round((root.settingNumber(key) + delta) * 100) / 100
      patch[key] = Math.max(limit.min, Math.min(limit.max, next))
    }
    root.updateSettings(patch)
  }

  function closeAppMenu() {
    root.contextSource = ""
    root.contextAppId = ""
  }

  function openAppMenu(appId, source, point) {
    if (root.contextActionsFor(appId, source).length === 0) return
    root.contextPoint = point
    root.contextIndex = 0
    root.contextAppId = appId || "__background"
    root.contextSource = source
    keyCatcher.forceActiveFocus()
  }

  function activateAppMenu(index) {
    if (index < 0 || index >= root.contextActions.length) return
    var entry = root.contextActions[index]
    var appId = root.contextAppId === "__background" ? "" : root.contextAppId
    if (!entry.keep) root.closeAppMenu()
    if (entry.kind === "stepper" && entry.arrows && entry.key) root.stepSetting(entry.key, entry.step || 1)
    else if (entry.action) root.runContextAction(appId, entry.action)
  }

  function controlGeometry() {
    function place(item) {
      if (!item.visible) return null
      var point = item.mapToItem(keyCatcher, 0, 0)
      return { x: point.x, y: point.y, w: item.width, h: item.height }
    }
    return { search: place(searchBar), allApps: place(allAppsButton), close: place(closeButton),
             back: place(backButton), workspaces: place(topArea) }
  }

  function gridSlotGeometry() {
    var result = []
    if (!root.appsPage) return result
    for (var i = 0; i < grid.count; i++) {
      var tile = grid.itemAtIndex(i)
      if (!tile) continue
      var point = tile.mapToItem(keyCatcher, 0, 0)
      if (point.y < grid.y || point.y + tile.height > grid.y + grid.height) continue
      result.push({ itemId: tile.modelData.itemId, appId: tile.modelData.appId,
        x: point.x, y: point.y, w: tile.width, h: tile.height })
    }
    return result
  }

  // ------------------------------------------------------------ icon picker

  // "Change icon…" closes the overview and opens the desktop's file chooser
  // (xdg-desktop-portal) through scripts/pick-image.py. The chosen image is
  // written by scripts/set-icon.py into a user-local desktop entry.
  property var iconOverrides: []

  function allowedEnvironment(keys) {
    var allowed = ({})
    for (var i = 0; i < keys.length; i++) {
      var value = Quickshell.env(keys[i])
      if (value) allowed[keys[i]] = value
    }
    return allowed
  }

  function scriptPath(name) {
    return decodeURIComponent(Qt.resolvedUrl("scripts/" + name).toString().replace(/^file:\/\//, ""))
  }

  readonly property string iconToolPath: root.scriptPath("set-icon.py")
  readonly property string iconPickerPath: root.scriptPath("pick-image.py")

  function beginIconPick(appId) {
    if (!appId || iconPickProc.running) return
    root.closeAppMenu()
    // The overview's layer would cover the dialog.
    if (root.opened) root.close()
    var entry = DesktopEntries.byId(appId)
    var name = entry ? String(entry.name || appId) : appId
    var current = entry ? String(entry.icon || "") : ""
    var folder = current.charAt(0) === "/" ? current.replace(/\/[^\/]*$/, "") : ""
    iconPickProc.appId = appId
    iconPickProc.error = ""
    iconPickProc.command = ["/usr/bin/python3", "-I", root.iconPickerPath, "Icon for " + name].concat(folder ? [folder] : [])
    iconPickProc.running = true
  }

  // Not -S: the portal call needs PyGObject from the system site-packages.
  Process {
    id: iconPickProc
    property string appId: ""
    property string error: ""
    clearEnvironment: true
    environment: root.allowedEnvironment(["HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS"])
    stdout: StdioCollector { id: iconPickOutput }
    stderr: StdioCollector { onStreamFinished: iconPickProc.error = text.trim() }
    onExited: function(code) {
      var path = iconPickOutput.text.trim()
      if (code === 0 && path) root.applyIcon(iconPickProc.appId, path)
      else if (code !== 1) {
        console.warn("Omaview icon picker:", iconPickProc.error)
        Quickshell.execDetached(["/usr/bin/notify-send", "Omaview could not open the file chooser", iconPickProc.error || "The file chooser portal did not answer."])
      }
    }
  }

  function applyIcon(appId, value) {
    if (!appId || iconProc.running) return
    iconProc.appId = appId
    iconProc.error = ""
    iconProc.command = value
      ? ["/usr/bin/python3", "-I", "-S", root.iconToolPath, "set", appId, value]
      : ["/usr/bin/python3", "-I", "-S", root.iconToolPath, "reset", appId]
    iconProc.running = true
  }

  Process {
    id: iconProc
    property string appId: ""
    property string error: ""
    clearEnvironment: true
    environment: root.allowedEnvironment(["HOME", "XDG_DATA_HOME", "XDG_DATA_DIRS"])
    stderr: StdioCollector { onStreamFinished: iconProc.error = text.trim() }
    onExited: function(code) {
      if (code !== 0) {
        console.warn("Omaview icon change:", iconProc.error)
        Quickshell.execDetached(["/usr/bin/notify-send", "Omaview could not change the icon", iconProc.error || "The desktop entry could not be updated."])
      }
      root.listIconOverrides()
    }
  }

  function listIconOverrides() {
    if (iconListProc.running) { iconListProc.rerun = true; return }
    iconListProc.running = true
  }

  Process {
    id: iconListProc
    property bool rerun: false
    clearEnvironment: true
    environment: root.allowedEnvironment(["HOME", "XDG_DATA_HOME", "XDG_DATA_DIRS"])
    command: ["/usr/bin/python3", "-I", "-S", root.iconToolPath, "list"]
    stdout: StdioCollector {
      onStreamFinished: {
        var ids = text.split("\n").filter(function(id) { return id.length > 0 })
        if (JSON.stringify(ids) !== JSON.stringify(root.iconOverrides)) root.iconOverrides = ids
      }
    }
    onExited: {
      if (rerun) { rerun = false; Qt.callLater(root.listIconOverrides) }
    }
  }

  Component.onCompleted: {
    root.listIconOverrides()
    root.syncIconWarmSources()
    wallpaperProc.running = true
  }

  // ------------------------------------------------------------------ dock

  property string pinnedPath: root.configHome + "/omarchy/omaview-pinned.json"
  property var pinned: []
  property bool pinnedLoaded: false
  property bool dockHintsVisible: false
  property var dockShortcutKeys: []

  function clearDockDrag() {
    if (overviewDock.pressedItem || overviewDock.dragging) overviewDock.clearDrag()
  }

  function setDockHints(held) {
    held = held && root.opened
    if (held === root.dockHintsVisible) return
    // Keep letters attached to app identities if windows change while Ctrl
    // is held. A fresh press assigns a-z in the current dock order.
    root.dockShortcutKeys = held ? overviewDock.displayItems.slice(0, 26).map(function(item) { return item.key }) : []
    root.dockHintsVisible = held
  }

  function activateDockShortcut(index) {
    if (!root.opened || !root.dockHintsVisible || index < 0 || index >= root.dockShortcutKeys.length) return false
    var key = root.dockShortcutKeys[index]
    for (var i = 0; i < root.dockItems.length; i++) {
      if (root.dockItems[i].key !== key) continue
      root.activateDockItem(root.dockItems[i], false)
      return true
    }
    // The app disappeared after its badge was shown. Do not reinterpret its
    // letter as a different app or as a search-editing command.
    return true
  }
  readonly property string minimizedWorkspace: "special:minimized"
  readonly property var standInEntries: [
    { id: "omarchy-terminal", category: "TerminalEmulator" },
    { id: "omarchy-browser", category: "WebBrowser" }
  ]
  property var shellDockPins: []
  property var launchingApps: ({})
  readonly property int launchTimeout: 10000

  function noteLaunch(key, currentWindows) {
    if (!key) return
    var next = Object.assign({}, root.launchingApps)
    next[key] = { at: Date.now(), windows: currentWindows || 0 }
    root.launchingApps = next
  }

  function settleLaunches() {
    var keys = Object.keys(root.launchingApps)
    if (keys.length === 0) return
    var byKey = ({})
    for (var i = 0; i < root.dockItems.length; i++) byKey[root.dockItems[i].key] = root.dockItems[i]
    var next = ({})
    var changed = false
    var now = Date.now()
    for (var j = 0; j < keys.length; j++) {
      var key = keys[j]
      var launch = root.launchingApps[key]
      var item = byKey[key]
      var count = item ? item.windows.length : 0
      if (count > launch.windows || now - launch.at > root.launchTimeout) changed = true
      else next[key] = launch
    }
    if (changed) root.launchingApps = next
  }

  Timer {
    id: launchSettleTimer
    interval: 1000
    repeat: true
    running: Object.keys(root.launchingApps).length > 0
    onTriggered: root.settleLaunches()
  }

  onDockItemsChanged: root.settleLaunches()

  readonly property var defaultPinCandidates: [
    "chromium", "firefox", "brave-browser", "com.mitchellh.ghostty", "Alacritty", "kitty", "foot",
    "org.gnome.Nautilus", "nvim", "code", "obsidian", "signal-desktop", "spotify", "1password"
  ]

  function defaultPins() {
    var out = []
    var source = root.shellDockPins.length > 0 ? root.shellDockPins : root.defaultPinCandidates
    for (var i = 0; i < source.length; i++)
      if (DesktopEntries.byId(source[i]) && out.indexOf(source[i]) < 0) out.push(source[i])
    return out
  }

  FileView {
    id: shellPinsFile
    path: root.configHome + "/omarchy/shell.json"
    printErrors: false
    // Watched for the bar's look, which `omarchy bar background` rewrites.
    watchChanges: true
    onFileChanged: reload()
    onLoaded: {
      try {
        var parsed = JSON.parse(text())
        var bar = parsed && parsed.bar ? parsed.bar : ({})
        var look = bar.background || (bar.transparent === false ? "opaque" : "none")
        root.barLook = ["opaque", "glassy", "none"].indexOf(look) >= 0 ? look : "none"
        if (parsed && parsed.dock && Array.isArray(parsed.dock.pinned)) {
          root.shellDockPins = parsed.dock.pinned.map(function(id) { return String(id || "").trim().replace(/\.desktop$/, "") }).filter(Boolean)
          if (root.pinnedLoaded && !pinnedFile.loaded && root.shellDockPins.length > 0) root.pinned = root.defaultPins()
        }
      } catch (e) { }
    }
  }

  function isPinned(appId) {
    return root.pinned.indexOf(appId) >= 0
  }

  function savePins(next) {
    if (JSON.stringify(next) === JSON.stringify(root.pinned)) return
    root.pinned = next
    pinnedFile.setText(JSON.stringify(next, null, 2) + "\n")
  }

  function togglePin(appId) {
    if (!appId) return
    var next = root.pinned.slice()
    var at = next.indexOf(appId)
    if (at >= 0) next.splice(at, 1)
    else next.push(appId)
    root.savePins(next)
  }

  FileView {
    id: pinnedFile
    path: root.pinnedPath
    printErrors: false
    atomicWrites: true
    onLoaded: {
      try {
        var parsed = JSON.parse(text())
        if (Array.isArray(parsed)) root.pinned = parsed.map(String)
      } catch (e) { }
      root.pinnedLoaded = true
    }
    onLoadFailed: { root.pinned = root.defaultPins(); root.pinnedLoaded = true }
  }

  // Pinned apps, then running apps grouped by desktop entry. Running windows
  // come from Hyprland's toplevel list, which Quickshell keeps current without
  // any process, so the desktop dock stays live while the overview is closed.
  readonly property var dockItems: {
    var _apps = DesktopEntries.applications.values
    var out = []
    var seen = ({})
    var i

    for (i = 0; i < root.pinned.length; i++) {
      var pinnedEntry = DesktopEntries.byId(root.pinned[i])
      if (!pinnedEntry || seen[pinnedEntry.id] !== undefined) continue
      seen[pinnedEntry.id] = out.length
      out.push({ key: pinnedEntry.id, appId: pinnedEntry.id, name: pinnedEntry.name, icon: pinnedEntry.icon, pinned: true, windows: [], sepBefore: false })
    }

    var firstRunning = true
    var toplevels = Hyprland.toplevels ? Hyprland.toplevels.values : []
    for (i = 0; i < toplevels.length; i++) {
      var toplevel = toplevels[i].wayland
      if (!toplevel || !toplevel.appId) continue
      var ws = toplevels[i].workspace
      var minimized = !!ws && String(ws.name || "") === root.minimizedWorkspace
      // Dialogs belong to their parent unless minimized, since the dock is
      // the only way back to a minimized window.
      if (toplevel.parent && !minimized) continue
      // Skip non-minimized special workspaces (such as the scratchpad).
      if (!minimized && ws && ws.id < 0) continue
      var cls = String(toplevel.appId)
      var entry = root.entryForClass(cls)
      var resolvedId = entry ? root.standInKey(entry.id, entry.categories) : ""
      var resolvedEntry = resolvedId && (!entry || resolvedId !== entry.id) ? DesktopEntries.byId(resolvedId) : entry
      var key = resolvedEntry ? resolvedEntry.id : "class:" + cls
      if (seen[key] === undefined) {
        seen[key] = out.length
        out.push({
          key: key, appId: resolvedEntry ? resolvedEntry.id : "", name: resolvedEntry ? resolvedEntry.name : cls,
          icon: resolvedEntry ? resolvedEntry.icon : cls, pinned: false, windows: [],
          sepBefore: firstRunning && out.length > 0
        })
        firstRunning = false
      }
      var normalized = root.normalizeAddress(toplevels[i].address)
      var order = root.focusHistory.indexOf(normalized)
      out[seen[key]].windows.push({ address: "0x" + normalized, cls: cls,
        workspaceId: ws ? ws.id : -1, minimized: minimized,
        focused: toplevel.activated === true, focusOrder: order >= 0 ? order : 1e9 })
    }
    return out
  }

  function iconCandidates(icon) {
    var id = String(icon || "").trim()
    if (!id) return []
    var names = [id]
    if (id.indexOf("org.omarchy.") === 0) {
      var suffix = id.slice("org.omarchy.".length)
      if (suffix && suffix !== "omarchy") names.push(suffix)
      names.push("omarchy")
    } else if (id.toLowerCase() === "omarchy" && id !== "omarchy") {
      names.push("omarchy")
    }
    return names
  }

  function iconSource(icon) {
    var value = String(icon || "")
    if (value.indexOf("file://") === 0 || value.indexOf("image://") === 0) return value
    if (value.charAt(0) === "/") return Util.fileUrl(value)
    var candidates = root.iconCandidates(value)
    if (root.appLibrary) return root.appLibrary.iconSource(candidates.length === 1 ? candidates[0] : candidates)
    for (var i = 0; i < candidates.length; i++) {
      var themed = Quickshell.iconPath(candidates[i], true)
      if (themed.length > 0) return themed
    }
    return Quickshell.iconPath("application-x-executable", true)
  }

  // Every app icon is decoded once at this size. Qt's pixmap cache is keyed
  // by URL and decode size, and it keeps only about 2 MB of images that no
  // item references, so a grid tile or window badge recreated on open, while
  // filtering or while scrolling would otherwise decode its icon again,
  // asynchronously, and appear a frame or more after the tile. The hidden
  // holders in the overview keep each icon referenced for the shell session,
  // so every visible Image with the same source and size loads it at once.
  readonly property int iconDecodeSize: 128

  // Dock icons and window badges resolve to these same app entries; this list
  // deliberately does not read dockItems, which changes on every focus change.
  readonly property var iconWarmWanted: {
    var seen = ({})
    var out = []
    for (var i = 0; i < root.itemOrder.length; i++) {
      var entry = root.item(root.itemOrder[i])
      if (!entry || entry.kind !== "app") continue
      var src = String(root.iconSource(entry.appIcon) || "")
      if (src && !seen[src]) { seen[src] = true; out.push(src) }
    }
    return out.sort()
  }
  // Reassigning an equal list would recreate every holder, so only real
  // changes (apps installed or removed, icons changed) reach it.
  property var iconWarmSources: []
  function syncIconWarmSources() {
    if (root.iconWarmWanted.join("\n") !== root.iconWarmSources.join("\n")) root.iconWarmSources = root.iconWarmWanted
  }
  onIconWarmWantedChanged: root.syncIconWarmSources()

  // Entries that can claim a terminal app's window or a Chromium web app's
  // secondary windows (such as compose/meeting windows on the same host).
  readonly property var terminalEntries: {
    var values = DesktopEntries.applications.values || []
    var out = []
    for (var i = 0; i < values.length; i++) {
      var entry = values[i]
      if (entry.runInTerminal || String(entry.execString || "").indexOf("--app-id=") >= 0)
        out.push({ id: entry.id, execString: entry.execString, command: entry.command, runInTerminal: entry.runInTerminal })
    }
    return out
  }

  readonly property var webAppEntries: {
    var values = DesktopEntries.applications.values || []
    var out = []
    for (var i = 0; i < values.length; i++) {
      var entry = values[i]
      if (String(entry.startupClass || "").indexOf("chrome-") === 0)
        out.push({ id: entry.id, startupClass: entry.startupClass })
    }
    return out
  }

  function claimingEntryId(appId) {
    var id = String(appId || "")
    if (!id) return ""
    var list = root.terminalEntries
    var flag = "--app-id=" + id
    for (var i = 0; i < list.length; i++) {
      var words = String(list[i].execString || "").split(/\s+/)
      if (words.indexOf(flag) >= 0) return list[i].id
    }
    if (id.indexOf("org.omarchy.") !== 0) return ""
    var command = id.slice("org.omarchy.".length)
    for (var j = 0; j < list.length; j++) {
      var program = String((list[j].command || [])[0] || "")
      if (list[j].runInTerminal && program.slice(program.lastIndexOf("/") + 1) === command) return list[j].id
    }
    return ""
  }

  function webAppEntryId(appId) {
    var id = String(appId || "")
    var end = id.indexOf("__")
    if (id.indexOf("chrome-") !== 0 || end <= "chrome-".length) return ""
    var host = id.slice(0, end + 2)
    var list = root.webAppEntries
    for (var i = 0; i < list.length; i++) {
      if (String(list[i].startupClass || "").indexOf(host) === 0) return list[i].id
    }
    return ""
  }

  function standInKey(id, categories) {
    if (!id || root.pinned.indexOf(id) >= 0) return id
    var cats = categories || []
    for (var i = 0; i < root.standInEntries.length; i++) {
      var standIn = root.standInEntries[i]
      if (id !== standIn.id && root.pinned.indexOf(standIn.id) >= 0 && cats.indexOf(standIn.category) >= 0)
        return standIn.id
    }
    return id
  }

  // Window class -> desktop entry. Falls back to terminal --app-id / org.omarchy.*
  // entries and Chromium web apps whose class is chrome-<host>__<path>-Default.
  property var classEntryCache: ({})
  function entryForClass(cls) {
    var key = String(cls || "")
    if (!key) return null
    if (root.classEntryCache[key] !== undefined) return root.classEntryCache[key]

    var found = DesktopEntries.heuristicLookup(key)
    if (!found) {
      var claimed = root.claimingEntryId(key) || root.webAppEntryId(key)
      if (claimed) found = DesktopEntries.byId(claimed)
    }
    var webapp = /^(?:chrome|chromium|brave|msedge)-(.+?)__/.exec(key)
    if (!found && webapp) {
      var host = webapp[1].toLowerCase()
      var values = DesktopEntries.applications.values || []
      for (var i = 0; i < values.length && !found; i++) {
        var exec = String(values[i].execString || "").toLowerCase()
        if (exec.indexOf("//" + host) >= 0 || exec.indexOf("." + host) >= 0) found = values[i]
      }
    }
    root.classEntryCache[key] = found || null
    return found || null
  }

  function iconForClass(cls) {
    var entry = root.entryForClass(cls)
    return root.iconSource(entry ? entry.icon : cls)
  }

  function activateDockItem(dockItem, forceNew) {
    var windows = dockItem.windows || []
    if (windows.length === 0 || forceNew) {
      if (!dockItem.appId) return
      root.noteLaunch(dockItem.key, windows.length)
      root.close()
      root.launchApp(dockItem.appId, dockItem.name)
      return
    }
    var sorted = windows.slice().sort(function(a, b) { return a.focusOrder - b.focusOrder })
    // Already on one of the app's windows: cycle to the next one in MRU order.
    var focusedIndex = -1
    for (var i = 0; i < sorted.length; i++) {
      if (sorted[i].focused) { focusedIndex = i; break }
    }
    var target = focusedIndex >= 0 && sorted.length > 1 ? sorted[(focusedIndex + 1) % sorted.length] : sorted[0]
    root.bringForwardWindow(target, false)
  }

  function scrollWorkspaces(steps) {
    // Scrolling down moves to the next workspace, matching the bar button.
    root.dispatch(Navigation.stepWorkspace(steps < 0 ? 1 : -1))
  }

  // ---------------------------------------------------------- desktop dock

  // The desktop dock is the overview's dock drawn smaller on a Top layer at
  // any screen edge. "always" reserves space for it, "intellihide" tucks it
  // away while a window overlaps it, and "autohide" keeps it tucked until the
  // pointer reaches its edge. Opening the overview scales its dock up out of
  // a visible bottom desktop dock.
  readonly property real dockMaxFraction: 0.85
  readonly property real desktopDockScale: root.desktopDockIconSize / Math.max(1, root.dockIcon)
  readonly property int desktopPopupRoom: root.contextRowHeight * 11 + Style.space(28)
  readonly property int desktopHorizontalPopupRoom: Style.space(296)

  // The dock whose menu is open. It stays up while its settings panel is open
  // so stepping Visibility through "off" does not take the panel away.
  property var desktopMenuOwner: null
  readonly property bool desktopDockPresent: root.desktopDockEnabled || root.desktopMenuOwner !== null

  // Intellihide needs window geometry, which Quickshell only reads on request.
  // Hyprland has no event for a window being dragged or resized, so geometry
  // is also polled while windows are in view, faster when one is floating.
  readonly property bool intellihideActive: root.desktopDockVisibility === "intellihide" && root.dockItems.length > 0
  // 0 with nothing in view, 1 with only tiled windows, 2 with a floating one.
  readonly property int windowsInView: {
    if (!root.intellihideActive) return 0
    var level = 0
    var toplevels = Hyprland.toplevels ? Hyprland.toplevels.values : []
    for (var i = 0; i < toplevels.length; i++) {
      if (!toplevels[i].workspace || !toplevels[i].workspace.active) continue
      var ipc = toplevels[i].lastIpcObject
      if (ipc && ipc.floating) return 2
      level = 1
    }
    return level
  }
  readonly property var geometryEvents: ["openwindow", "closewindow", "movewindowv2", "changefloatingmode",
    "activewindowv2", "workspacev2", "focusedmonv2", "moveworkspacev2", "activespecial", "configreloaded",
    "monitoraddedv2", "monitorremoved", "togglegroup", "moveintogroup", "moveoutofgroup", "pin"]
  onIntellihideActiveChanged: if (intellihideActive) geometryRefresh.restart()

  function refreshDockGeometry() {
    Hyprland.refreshToplevels()
    Hyprland.refreshMonitors()
  }

  Connections {
    target: Hyprland
    enabled: root.intellihideActive
    function onRawEvent(event) {
      if (root.geometryEvents.indexOf(event.name) >= 0 && !geometryRefresh.running) geometryRefresh.start()
    }
  }

  // Lets the layout settle and folds a burst of events into one refresh.
  Timer {
    id: geometryRefresh
    interval: 60
    onTriggered: root.refreshDockGeometry()
  }

  Timer {
    interval: root.windowsInView === 2 ? 400 : 1000
    repeat: true
    running: root.windowsInView > 0 && !root.opened
    onTriggered: Hyprland.refreshToplevels()
  }

  function desktopDockStatus() {
    var result = []
    for (var i = 0; i < desktopDocks.instances.length; i++) {
      var window = desktopDocks.instances[i]
      result.push({ screen: window.screen ? window.screen.name : "", visible: window.visible,
        position: window.position, visibility: root.desktopDockVisibility,
        autohide: window.autohide, overlapped: window.overlapped, tucked: window.tucked, revealed: window.revealed,
        exclusiveZone: window.exclusiveZone, width: window.dock.width * window.dock.scale,
        height: window.dock.height * window.dock.scale, fitScale: window.dock.fitScale,
        slots: window.dock.slotGeometry(), tooltip: window.dock.tooltipGeometry(),
        menu: { appId: window.menuAppId, source: window.menuSource, actions: window.menuActions,
          rows: window.menuActions.map(function(_, index) { return window.menuRow(index) }) } })
    }
    return result
  }

  Variants {
    id: desktopDocks
    model: root.desktopDockPresent ? Quickshell.screens : []

    delegate: PanelWindow {
      id: desktopPanel
      required property var modelData
      property alias dock: desktopDock
      screen: modelData
      readonly property string position: root.desktopDockPosition
      readonly property bool vertical: root.desktopDockVertical
      readonly property var monitor: Hyprland.monitorFor(screen)
      readonly property var workspace: monitor ? monitor.activeWorkspace : null
      readonly property int workspaceId: workspace ? workspace.id : -1
      // The most fullscreen window on the workspace: 1 is maximized, 2 or 3 fullscreen.
      readonly property int fullscreenMode: currentFullscreenMode()

      function currentFullscreenMode() {
        var mode = 0
        var toplevels = Hyprland.toplevels ? Hyprland.toplevels.values : []
        for (var i = 0; i < toplevels.length; i++) {
          var toplevel = toplevels[i]
          if (!toplevel.workspace || toplevel.workspace.id !== workspaceId) continue
          var ipc = toplevel.lastIpcObject
          mode = Math.max(mode, ipc && ipc.fullscreen ? ipc.fullscreen : 0)
        }
        return mode
      }

      function covered() {
        return currentFullscreenMode() >= 2
      }

      // The dock's place on screen while it is out, in global coordinates.
      // Independent of the tuck animation, so hiding cannot undo its cause.
      readonly property rect restingRect: {
        var w = dockBody.width, h = dockBody.height, gap = root.desktopDockMargin
        var x = position === "left" ? gap : position === "right" ? screen.width - w - gap : (screen.width - w) / 2
        var y = position === "top" ? gap : position === "bottom" ? screen.height - h - gap : (screen.height - h) / 2
        return Qt.rect((monitor ? monitor.x : 0) + x, (monitor ? monitor.y : 0) + y, w, h)
      }

      // True while a window on the workspace, or on a special workspace shown
      // over it, reaches into the dock's place.
      readonly property bool overlapped: {
        if (root.desktopDockVisibility !== "intellihide") return false
        var monitorIpc = monitor ? monitor.lastIpcObject : null
        // By name: Hyprland 0.57 gives special workspaces no id.
        var specialName = monitorIpc && monitorIpc.specialWorkspace ? monitorIpc.specialWorkspace.name : ""
        var area = restingRect
        var toplevels = Hyprland.toplevels ? Hyprland.toplevels.values : []
        for (var i = 0; i < toplevels.length; i++) {
          var toplevel = toplevels[i]
          if (!toplevel.workspace) continue
          if (toplevel.workspace.id !== workspaceId && (!specialName || toplevel.workspace.name !== specialName)) continue
          var ipc = toplevel.lastIpcObject
          if (!ipc || !ipc.at || !ipc.size || ipc.hidden) continue
          if (ipc.at[0] < area.x + area.width && ipc.at[0] + ipc.size[0] > area.x
              && ipc.at[1] < area.y + area.height && ipc.at[1] + ipc.size[1] > area.y) return true
        }
        return false
      }
      readonly property bool autohide: root.desktopDockVisibility === "autohide" || fullscreenMode === 1 || overlapped
      property bool revealed: false
      property bool holdOpen: false
      readonly property bool menuOpen: desktopPanel.menuSource !== ""
      readonly property bool tucked: autohide && !(revealed || menuOpen || desktopDock.dragging || holdOpen)
      readonly property bool shown: root.desktopDockPresent && root.dockItems.length > 0 && fullscreenMode < 2
      readonly property bool contentShown: shown && !tucked

      visible: root.desktopDockPresent && root.dockItems.length > 0
      color: "transparent"
      WlrLayershell.namespace: "omarchy-omaview-dock"
      WlrLayershell.layer: WlrLayer.Top
      WlrLayershell.keyboardFocus: WlrKeyboardFocus.None
      exclusionMode: ExclusionMode.Normal
      exclusiveZone: root.desktopDockVisibility === "always" && desktopPanel.fullscreenMode === 0
        ? Math.round((desktopPanel.vertical ? dockBody.width : dockBody.height) + root.desktopDockMargin)
        : 0
      anchors {
        top: desktopPanel.position !== "bottom"
        bottom: desktopPanel.position !== "top"
        left: desktopPanel.position !== "right"
        right: desktopPanel.position !== "left"
      }
      implicitWidth: desktopPanel.vertical ? Math.round(dockBody.width + root.desktopDockMargin + root.desktopHorizontalPopupRoom) : 0
      implicitHeight: desktopPanel.vertical ? 0 : Math.round(dockBody.height + root.desktopDockMargin + root.desktopPopupRoom)

      property string lastPosition: position
      onPositionChanged: {
        if (lastPosition !== position) {
          lastPosition = position
          holdOpen = true
          holdTimer.restart()
        }
      }
      onAutohideChanged: desktopPanel.revealed = false
      onShownChanged: {
        if (shown) return
        closeMenu()
        desktopPanel.revealed = false
      }

      Timer {
        id: holdTimer
        interval: 1000
        onTriggered: {
          desktopPanel.holdOpen = false
          if (desktopPanel.autohide) hideTimer.restart()
        }
      }

      Timer {
        id: hideTimer
        interval: 150
        onTriggered: {
          if (!bodyHover.hovered && !edgeHover.hovered && !desktopPanel.menuOpen && !desktopDock.dragging && !desktopPanel.holdOpen)
            desktopPanel.revealed = false
        }
      }

      property string menuAppId: ""
      property string menuSource: ""
      property real menuX: 0
      property real menuY: 0
      // A binding, so rows that stay open show each change as it lands.
      readonly property var menuActions: desktopPanel.menuSource
        ? root.contextActionsFor(desktopPanel.menuAppId, desktopPanel.menuSource) : []

      function openMenu(appId, source, at) {
        if (root.contextActionsFor(appId, source).length === 0) return
        desktopPanel.menuAppId = appId
        desktopPanel.menuX = at.x
        desktopPanel.menuY = at.y
        desktopPanel.menuSource = source
        root.desktopMenuOwner = desktopPanel
        desktopMenu.currentIndex = 0
      }

      function closeMenu() {
        desktopPanel.menuAppId = ""
        desktopPanel.menuSource = ""
        // Deferred: when the dock is off this removes the window we are in.
        Qt.callLater(function() { if (root.desktopMenuOwner === desktopPanel && !desktopPanel.menuOpen) root.desktopMenuOwner = null })
        if (desktopPanel.autohide) hideTimer.restart()
      }

      function menuRow(index) { return desktopMenu.rowGeometry(index) }

      // Only the dock, the edge reveal strip (when auto-hiding), and an open
      // menu take input; the room kept inward for tooltips and menus lets
      // clicks through to the windows below.
      mask: Region {
        item: desktopPanel.contentShown ? dockBody : null
        Region { item: desktopPanel.shown && desktopPanel.autohide ? edgeTrigger : null }
        Region { item: desktopMenu.visible ? desktopMenu.card : null }
      }

      Item {
        id: edgeTrigger
        readonly property int depth: Math.max(Style.space(8), Math.round(root.desktopDockMargin) + Style.space(4))
        x: desktopPanel.position === "left" ? 0
          : desktopPanel.position === "right" ? desktopPanel.width - depth
          : dockBody.x
        y: desktopPanel.position === "top" ? 0
          : desktopPanel.position === "bottom" ? desktopPanel.height - depth
          : dockBody.y
        width: desktopPanel.vertical ? depth : dockBody.width
        height: desktopPanel.vertical ? dockBody.height : depth

        HoverHandler {
          id: edgeHover
          onHoveredChanged: {
            if (hovered) desktopPanel.revealed = true
            else hideTimer.restart()
          }
        }
      }

      HyprlandFocusGrab {
        active: desktopMenu.visible
        windows: [desktopPanel]
        onCleared: desktopPanel.closeMenu()
      }

      Item {
        id: dockBody
        // Hide the desktop copy while the overview covers this screen so a
        // translucent overview never shows a second dock behind it, while
        // keeping the layer's exclusiveZone intact so windows do not shift.
        opacity: panel.visible && panel.screen === desktopPanel.screen ? 0 : 1
        width: desktopDock.width * desktopDock.scale
        height: desktopDock.height * desktopDock.scale
        readonly property real tuckDistance: (desktopPanel.vertical ? width : height) + root.desktopDockMargin + Style.space(6)
        readonly property real tuckTarget: desktopPanel.tucked ? tuckDistance : 0
        property real tuck: 0
        property int tuckWorkspace: -1

        function placeTuck() {
          if (desktopPanel.covered()) return
          tuckMotion.stop()
          if (desktopPanel.visible && tuckWorkspace === desktopPanel.workspaceId) {
            tuckMotion.to = tuckTarget
            tuckMotion.start()
          } else {
            tuck = tuckTarget
          }
        }

        function catchUpTuck() {
          if (desktopPanel.covered()) return
          tuckMotion.stop()
          tuck = tuckTarget
        }

        function settleWorkspace() {
          tuckWorkspace = desktopPanel.workspaceId
        }

        onTuckTargetChanged: placeTuck()
        Component.onCompleted: {
          settleWorkspace()
          tuck = tuckTarget
        }

        Connections {
          target: desktopPanel
          function onWorkspaceIdChanged() { Qt.callLater(dockBody.settleWorkspace) }
          function onShownChanged() { dockBody.catchUpTuck() }
        }

        NumberAnimation {
          id: tuckMotion
          target: dockBody
          property: "tuck"
          duration: Style.duration(tuckMotion.to > 0 ? 110 : 140)
          easing.type: Easing.OutCubic
        }

        x: desktopPanel.position === "left" ? root.desktopDockMargin - tuck
          : desktopPanel.position === "right" ? parent.width - width - root.desktopDockMargin + tuck
          : Math.round((parent.width - width) / 2)
        y: desktopPanel.position === "top" ? root.desktopDockMargin - tuck
          : desktopPanel.position === "bottom" ? parent.height - height - root.desktopDockMargin + tuck
          : Math.round((parent.height - height) / 2)

        HoverHandler {
          id: bodyHover
          onHoveredChanged: if (!hovered && desktopPanel.autohide) hideTimer.restart()
        }

        Dock {
          id: desktopDock
          transformOrigin: Item.TopLeft
          scale: root.desktopDockScale
          position: desktopPanel.position
          items: root.dockItems
          pinnedOrder: root.pinned
          launchingKeys: root.launchingApps
          maxWidth: ((desktopPanel.width > 0 ? desktopPanel.width : (desktopPanel.screen ? desktopPanel.screen.width : 0)) * root.dockMaxFraction) / Math.max(0.01, root.desktopDockScale)
          maxHeight: ((desktopPanel.height > 0 ? desktopPanel.height : (desktopPanel.screen ? desktopPanel.screen.height : 0)) * root.dockMaxFraction) / Math.max(0.01, root.desktopDockScale)
          iconSize: root.dockIcon
          spacing: root.dockSpacing
          padding: root.dockPadding
          iconSource: root.iconSource
          backgroundColor: root.desktopDockBackgroundColor
          backgroundOpacity: root.desktopDockBackgroundAlpha
          borderVisible: root.desktopDockBorder
          borderColor: root.desktopDockBorderColor
          onActivated: function(item, forceNew) { root.activateDockItem(item, forceNew) }
          onContextRequested: function(item, at) { desktopPanel.openMenu(item.appId || item.key, "desktop", at) }
          onBackgroundContextRequested: function(at) { desktopPanel.openMenu("", "desktopBackground", at) }
          onReordered: function(appIds) { root.savePins(appIds) }
          onScrolled: function(steps) { root.scrollWorkspaces(steps) }
        }
      }

      AppMenu {
        id: desktopMenu
        actions: desktopPanel.menuActions
        // Opens inward from whichever edge the dock sits on.
        at: desktopPanel.position === "top" ? Qt.point(desktopPanel.menuX, dockBody.y + dockBody.height + Style.space(8))
          : desktopPanel.position === "left" ? Qt.point(dockBody.x + dockBody.width + Style.space(8), desktopPanel.menuY)
          : desktopPanel.position === "right" ? Qt.point(dockBody.x, desktopPanel.menuY)
          : Qt.point(desktopPanel.menuX, dockBody.y)
        above: desktopPanel.position === "bottom"
        alignRight: desktopPanel.position === "right"
        rowHeight: root.contextRowHeight
        radius: root.radius
        onHovered: function(index) { desktopMenu.currentIndex = index }
        onActivated: function(index) {
          var entry = desktopPanel.menuActions[index]
          if (!entry) return
          var appId = desktopPanel.menuAppId
          if (!entry.keep) desktopPanel.closeMenu()
          root.runContextAction(appId, entry.action)
        }
        onStepped: function(index, delta) {
          var entry = desktopPanel.menuActions[index]
          if (entry && entry.key) root.stepSetting(entry.key, delta * (entry.step || 1))
        }
        onDismissed: desktopPanel.closeMenu()
      }
    }
  }

  // ------------------------------------------------------------------ view

  readonly property int edge: Style.space(14)
  readonly property int peek: Style.space(22)
  // Between workspaces, as a share of a workspace's height, like Niri.
  readonly property real workspaceGap: 0.1
  readonly property int controlHeight: Style.space(52)
  readonly property int cellW: Style.space(132)
  readonly property int cellH: Style.space(120)
  readonly property int iconSize: Style.space(64)
  readonly property int dockIcon: Style.space(44)
  readonly property int radius: Math.max(Style.cornerRadius, Style.space(6))
  readonly property real previewRounding: Math.max(0, Style.cornerRadius)

  PanelWindow {
    id: panel
    visible: root.opened && root.nativeReady && root.stateLoaded
    onVisibleChanged: {
      if (visible) {
        root.panelReadyMs = Date.now() - root.openStarted
        keyCatcher.forceActiveFocus()
      } else {
        root.setDockHints(false)
        root.releaseTouchKeyboard()
      }
    }
    anchors { top: true; bottom: true; left: true; right: true }
    color: "transparent"
    WlrLayershell.namespace: "omarchy-omaview"
    WlrLayershell.layer: WlrLayer.Overlay
    WlrLayershell.keyboardFocus: WlrKeyboardFocus.OnDemand
    exclusionMode: ExclusionMode.Ignore

    // Icon holders (see iconDecodeSize). They live in this window so the
    // decode matches its device pixel ratio, and they load while it is hidden.
    Item {
      visible: false
      Repeater {
        model: root.iconWarmSources
        delegate: Image {
          required property string modelData
          source: modelData
          sourceSize.width: root.iconDecodeSize
          sourceSize.height: root.iconDecodeSize
          asynchronous: true
        }
      }
    }

    // The layer loses its dimensions when unmapped. Keep the last fullscreen
    // geometry so GridView retains the visible tiles and their decoded icons.
    readonly property real layoutWidth: screen ? screen.width : root.monitor.w
    readonly property real layoutHeight: screen ? screen.height : root.monitor.h
    // What is left between the top edge and the search bar.
    readonly property real roomH: layoutHeight - root.edge - Style.space(12) - root.controlHeight - root.edge
    readonly property real zoomedH: layoutHeight * root.overviewZoom
    // The stack runs from the screen's edge to the search bar, so workspaces
    // above and below show as far as they fit. The largest sizes still leave them a sliver.
    readonly property real topH: root.scrollingMode ? root.edge + roomH : stripH
    readonly property real mainH: Math.round(Math.min(zoomedH, (roomH - 2 * root.peek) / (1 + 2 * root.workspaceGap)))
    readonly property real mainGap: Math.round(mainH * root.workspaceGap)
    readonly property real mainScale: mainH / Math.max(1, root.monitor.h)

    // The strip keeps the focused workspace centered; others run off the
    // sides, where a swipe or scroll reaches them.
    readonly property real stripGap: Math.round(stripH * root.workspaceGap)
    readonly property real aspect: root.monitor.w / Math.max(1, root.monitor.h)
    readonly property real stripH: Math.round(Math.min(roomH, zoomedH, (layoutWidth - root.edge * 2) / aspect))
    readonly property real stripX: layoutWidth / 2 - stripH * aspect / 2
      - Math.max(0, root.activeWsIndex) * (stripH * aspect + stripGap)

    // Changing page. Off until the first frame, so opening doesn't animate.
    readonly property bool animatePage: visible && root.firstFrameMs >= 0

    // A round-ended button big enough for a finger.
    component PillButton: Rectangle {
      id: pill
      property string label: ""
      property string glyph: ""
      signal clicked()
      width: Math.max(height, pillRow.implicitWidth + (label ? Style.space(36) : 0))
      height: root.controlHeight
      radius: height / 2
      color: pillMouse.pressed ? Color.menu.selectedBackground
        : pillMouse.containsMouse ? Util.alpha(Color.foreground, 0.16) : Util.alpha(Color.foreground, root.glassAlpha)

      Row {
        id: pillRow
        anchors.centerIn: parent
        spacing: Style.space(9)
        Text {
          visible: pill.glyph !== ""
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: pill.glyph
          color: Color.menu.text
          font.family: Style.font.family
          font.pixelSize: Style.font.heading
        }
        Text {
          visible: pill.label !== ""
          anchors.verticalCenter: parent.verticalCenter
          textFormat: Text.PlainText
          text: pill.label
          color: Color.menu.text
          font.family: Style.font.family
          font.pixelSize: Style.font.title
        }
      }

      MouseArea {
        id: pillMouse
        anchors.fill: parent
        hoverEnabled: true
        cursorShape: Qt.PointingHandCursor
        onClicked: pill.clicked()
      }
    }

    // Backdrop: either solid theme background or a translucent tint that lets
    // Hyprland's layer-rule blur show through (see docs/omaview-blur.lua).
    Rectangle {
      id: overviewBackdrop
      anchors.fill: parent
      color: Util.alpha(root.overviewBackgroundColor, root.overviewBackgroundAlpha)
    }

    MouseArea {
      anchors.fill: parent
      acceptedButtons: Qt.LeftButton | Qt.RightButton
      onClicked: function(mouse) {
        if (mouse.button === Qt.RightButton)
          root.openAppMenu("", "overviewBackground", mapToItem(keyCatcher, mouse.x, mouse.y))
        else if (root.appsPage)
          root.showOverview()
        else
          root.close()
      }
      // Holding a finger down is a touchscreen's right click.
      onPressAndHold: function(mouse) {
        mouse.accepted = mouse.source !== Qt.MouseEventNotSynthesized
        if (mouse.accepted) root.openAppMenu("", "overviewBackground", mapToItem(keyCatcher, mouse.x, mouse.y))
      }
    }

    Item {
      id: keyCatcher
      width: panel.layoutWidth
      height: panel.layoutHeight
      focus: true

      function pasteFilter() {
        var clip = String(Quickshell.clipboardText || "").split("\n")[0].trim()
        if (clip) root.setFilter(root.filterText + clip)
      }

      Keys.onPressed: function(event) {
        var ctrl = (event.modifiers & Qt.ControlModifier) !== 0
        root.setDockHints(ctrl || event.key === Qt.Key_Control)
        if (root.contextAppId) {
          if (event.key === Qt.Key_Escape) root.closeAppMenu()
          else if (event.key === Qt.Key_Up || event.key === Qt.Key_Down) {
            var delta = event.key === Qt.Key_Up ? -1 : 1
            root.contextIndex = (root.contextIndex + delta + root.contextActions.length) % root.contextActions.length
          } else if (event.key === Qt.Key_Left || event.key === Qt.Key_Right) {
            var currentEntry = root.contextActions[root.contextIndex]
            var stepDir = event.key === Qt.Key_Left ? -1 : 1
            if (currentEntry && currentEntry.kind === "stepper" && currentEntry.key
                && (stepDir < 0 ? currentEntry.canDec !== false : currentEntry.canInc !== false))
              root.stepSetting(currentEntry.key, stepDir * (currentEntry.step || 1))
          } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) root.activateAppMenu(root.contextIndex)
          event.accepted = true
          return
        }
        if (event.key === Qt.Key_Escape && overviewDock.pressedItem) {
          overviewDock.cancelDrag()
          event.accepted = true
          return
        }
        if (event.key === Qt.Key_Control) {
          event.accepted = true
          return
        }
        // Shift+Insert pastes into the search.
        if (event.key === Qt.Key_Insert && (event.modifiers & Qt.ShiftModifier)) {
          keyCatcher.pasteFilter()
          event.accepted = true
          return
        }
        if (ctrl && !(event.modifiers & (Qt.AltModifier | Qt.MetaModifier))
            && event.key >= Qt.Key_A && event.key <= Qt.Key_Z) {
          if (event.isAutoRepeat || root.activateDockShortcut(event.key - Qt.Key_A)) {
            event.accepted = true
            return
          }
        }
        if (event.key === Qt.Key_Escape) {
          if (root.filterText) root.setFilter("")
          else if (root.goBack()) {}
          else if (root.allApps) root.showOverview()
          else root.close()
        } else if (event.key === Qt.Key_Tab && !ctrl) {
          if (root.appsPage) root.showOverview()
          else root.showAllApps()
        } else if (ctrl && !root.appsPage && (event.key === Qt.Key_Plus || event.key === Qt.Key_Equal)) {
          root.stepSetting("overviewZoom", 0.05)
        } else if (ctrl && !root.appsPage && (event.key === Qt.Key_Minus || event.key === Qt.Key_Underscore)) {
          root.stepSetting("overviewZoom", -0.05)
        } else if (ctrl && !root.appsPage && event.key === Qt.Key_0) {
          root.updateSettings({ overviewZoom: undefined })
        } else if (ctrl && event.key === Qt.Key_Up) {
          root.stepWorkspace(-1)
        } else if (ctrl && event.key === Qt.Key_Down) {
          root.stepWorkspace(1)
        } else if (ctrl && event.key === Qt.Key_Left) {
          root.focusDirection("l")
        } else if (ctrl && event.key === Qt.Key_Right) {
          root.focusDirection("r")
        } else if (Util.editsFilter(event, root.filterText)) {
          root.setFilter(Util.editedFilter(event, root.filterText))
        } else if (event.key === Qt.Key_Backspace && !root.filterText) {
          root.goBack()
        } else if (!root.appsPage && [Qt.Key_Left, Qt.Key_Right, Qt.Key_Up, Qt.Key_Down].indexOf(event.key) >= 0) {
          // Over the workspaces, the arrows move through them.
          if (event.key === Qt.Key_Left) root.focusDirection("l")
          else if (event.key === Qt.Key_Right) root.focusDirection("r")
          else root.stepWorkspace(event.key === Qt.Key_Up ? -1 : 1)
        } else if (!root.appsPage && (event.key === Qt.Key_Return || event.key === Qt.Key_Enter)) {
          root.close()
        } else if (event.key === Qt.Key_Left) {
          grid.moveCurrentIndexLeft()
        } else if (event.key === Qt.Key_Right) {
          grid.moveCurrentIndexRight()
        } else if (event.key === Qt.Key_Up) {
          grid.moveCurrentIndexUp()
        } else if (event.key === Qt.Key_Down) {
          grid.moveCurrentIndexDown()
        } else if (event.key === Qt.Key_Return || event.key === Qt.Key_Enter) {
          root.activateIndex(grid.currentIndex)
        } else if (event.text && event.text.length === 1 && event.text.charCodeAt(0) >= 32 && event.text.charCodeAt(0) !== 127
                   && (event.modifiers === Qt.NoModifier || event.modifiers === Qt.ShiftModifier)) {
          root.setFilter(root.filterText + event.text)
        } else {
          return
        }
        event.accepted = true
      }

      Keys.onReleased: function(event) {
        if (event.isAutoRepeat) return
        root.setDockHints(event.key !== Qt.Key_Control && (event.modifiers & Qt.ControlModifier) !== 0)
        if (event.key === Qt.Key_Control) event.accepted = true
      }

      // ------------------------------------------------ workspaces (top)
      Item {
        id: topArea
        x: 0
        y: root.scrollingMode ? 0 : root.edge + Math.round((panel.roomH - panel.topH) / 2)
        width: parent.width
        height: panel.topH
        clip: true
        enabled: !root.appsPage
        opacity: root.appsPage ? 0 : 1
        visible: opacity > 0
        Behavior on opacity { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }

        // Non-scrolling layouts: every workspace side by side, the focused
        // one centered.
        Row {
          id: strip
          visible: !root.scrollingMode
          x: panel.stripX
          Behavior on x { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(root.previewDuration); easing.type: root.previewEasing } }
          height: panel.stripH
          spacing: panel.stripGap

          Repeater {
            id: workspacePreviews
            model: root.scrollingMode ? [] : root.workspaces
            delegate: WorkspaceView {
              required property var modelData
              anchors.verticalCenter: parent.verticalCenter
              wsId: modelData.id
              wsName: modelData.name
              clients: root.clientsFor(modelData.id)
              monW: root.monitor.w
              monH: root.monitor.h
              s: panel.stripH / Math.max(1, root.monitor.h)
              width: wallW
              wallpaper: root.wallpaper
              clipToMonitor: true
              isActive: modelData.id === root.activeWsId
              radius: root.previewRounding * s
              toplevelFor: root.toplevelFor
              onPreviewReady: Qt.callLater(root.checkPreviews)
              live: panel.visible && root.capturesReady
              animationDuration: 140
              animationEasing: root.previewEasing
              iconFor: root.iconForClass
              onWorkspaceActivated: function(id) { root.focusWorkspace(id, true) }
              onWindowAccepted: function(address) { root.focusWindow(address, false) }
              onWindowCloseRequested: function(address) { root.closeWindow(address) }
            }
          }
        }

        // Stable workspace previews slide through the viewport together.
        // The neighbors show above and below as far as they fit.
        Repeater {
          id: scrollingPreviews
          model: scrollingWorkspaces
          delegate: WorkspaceView {
            required property int index
            required property int workspaceId
            required property string workspaceName
            visible: root.scrollingMode
            width: parent.width
            y: Math.round((panel.topH - panel.mainH) / 2) + (index - root.workspacePosition) * (height + panel.mainGap)
            wsId: workspaceId
            wsName: workspaceName
            clients: root.clientsFor(workspaceId)
            monW: root.monitor.w
            monH: root.monitor.h
            s: panel.mainScale
            wallpaper: root.wallpaper
            isActive: workspaceId === root.activeWsId
            showBadges: isActive
            radius: root.previewRounding * s
            toplevelFor: root.toplevelFor
            onPreviewReady: Qt.callLater(root.checkPreviews)
            live: panel.visible && root.capturesReady
            animationDuration: 140
            animationEasing: root.previewEasing
            iconFor: root.iconForClass
            onWorkspaceActivated: function(id) { root.focusWorkspace(id, true) }
            onWindowActivated: function(address) { root.focusWindow(address, true) }
            onWindowAccepted: function(address) { root.focusWindow(address, false) }
            onWindowCloseRequested: function(address) { root.closeWindow(address) }
          }
        }

        // One-finger swipes. The handler grabs passively on press, so taps
        // still reach the previews; past the drag threshold it takes the
        // touch point and the tap is cancelled. The axis locks on the first
        // movement, and every swipeStep of travel dispatches one step, so a
        // longer swipe moves further. Content follows the finger: swiping up
        // or left reveals the next workspace or the column to the right.
        Item {
          anchors.fill: parent
          z: 10

          DragHandler {
            id: swipe
            target: null
            acceptedDevices: PointerDevice.TouchScreen
            property string axis: ""
            property real consumed: 0
            readonly property real swipeStep: Style.space(130)

            onActiveChanged: {
              axis = ""
              consumed = 0
            }
            onActiveTranslationChanged: {
              if (!active) return
              var t = activeTranslation
              if (!axis) axis = Math.abs(t.x) >= Math.abs(t.y) ? "x" : "y"
              var travel = axis === "x" ? -t.x : -t.y
              while (Math.abs(travel - consumed) >= swipeStep) {
                var direction = travel > consumed ? 1 : -1
                consumed += direction * swipeStep
                if (axis === "y" && root.scrollingMode) root.stepWorkspace(direction)
                else if (axis === "x" && root.scrollingMode) root.focusDirection(direction > 0 ? "r" : "l")
                else if (axis === "x") root.stepWorkspace(direction)
              }
            }
          }

          // Mouse wheels and touchpads. Deltas accumulate so one notch (120)
          // is one step and a touchpad needs a deliberate scroll; reversing
          // direction or pausing starts over, and touchpad momentum is
          // ignored so a flick stops where the fingers lift. Vertical
          // scrolling switches workspaces; horizontal scrolling moves through
          // columns in the scrolling layout and through workspaces in the
          // strip.
          MouseArea {
            id: wheelArea
            anchors.fill: parent
            acceptedButtons: Qt.NoButton
            property real accX: 0
            property real accY: 0
            readonly property real notch: 120

            Timer {
              id: wheelIdle
              interval: 300
              onTriggered: {
                wheelArea.accX = 0
                wheelArea.accY = 0
              }
            }

            onWheel: function(event) {
              event.accepted = true
              if (event.phase === Qt.ScrollMomentum) return
              wheelIdle.restart()
              var dx = event.angleDelta.x
              var dy = event.angleDelta.y
              if (Math.abs(dy) >= Math.abs(dx)) {
                if (dy * accY < 0) accY = 0
                accY += dy
                accX = 0
                while (Math.abs(accY) >= notch) {
                  var down = accY < 0
                  accY += down ? notch : -notch
                  root.stepWorkspace(down ? 1 : -1)
                }
              } else {
                if (dx * accX < 0) accX = 0
                accX += dx
                accY = 0
                while (Math.abs(accX) >= notch) {
                  var right = accX < 0
                  accX += right ? notch : -notch
                  if (root.scrollingMode) root.focusDirection(right ? "r" : "l")
                  else root.stepWorkspace(right ? 1 : -1)
                }
              }
            }
          }
        }
      }

      // ---------------------------------------------------- search / path
      // At the bottom under the workspaces, with the way to all apps beside it.
      // On the apps page it moves to the top, clear of the on-screen keyboard,
      // with the way back and the way out.
      Item {
        id: header
        readonly property real atBottom: parent.height - root.edge - height
        // Holding Ctrl over the workspaces puts the dock and its letters here.
        readonly property bool shown: root.appsPage || !root.dockHintsVisible
        enabled: shown
        opacity: shown ? 1 : 0
        Behavior on opacity { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(120); easing.type: Easing.OutCubic } }
        anchors.horizontalCenter: parent.horizontalCenter
        y: root.appsPage ? root.edge : atBottom
        width: parent.width - root.edge * 2
        height: root.controlHeight
        z: 2
        Behavior on y { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }

        PillButton {
          id: backButton
          visible: root.activeMenu !== "root" && !root.filterText
          anchors.left: parent.left
          width: Math.min(implicitPillWidth, searchBar.x - Style.space(10))
          readonly property real implicitPillWidth: backMetrics.advanceWidth + Style.space(36)
          clip: true
          label: backMetrics.text
          onClicked: root.goBack()
          TextMetrics {
            id: backMetrics
            text: "‹  " + (root.activeMenu === root.hiddenMenuId ? "Hidden" : MenuModel.pathFor(root.items, root.activeMenu))
            font.family: Style.font.family
            font.pixelSize: Style.font.title
          }
        }

        Rectangle {
          id: searchBar
          readonly property real pair: width + Style.space(10) + allAppsButton.width
          width: Math.min(Style.space(460), parent.width - (allAppsButton.width + Style.space(10)) * (root.appsPage ? 2 : 1))
          height: parent.height
          x: (parent.width - (root.appsPage ? width : pair)) / 2
          radius: height / 2
          color: Util.alpha(Color.foreground, searchMouse.pressed ? 0.16 : root.glassAlpha)
          border.width: root.appsPage ? Math.max(1, Style.space(2)) : 0
          border.color: Util.alpha(Color.accent, 0.7)
          Behavior on x { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(180); easing.type: Easing.OutCubic } }

          Text {
            id: searchGlyph
            anchors.left: parent.left
            anchors.leftMargin: Style.space(18)
            anchors.verticalCenter: parent.verticalCenter
            textFormat: Text.PlainText
            text: "\u{F0349}"
            color: Color.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.heading
          }

          Text {
            id: searchText
            anchors.left: searchGlyph.right
            anchors.leftMargin: Style.space(12)
            anchors.verticalCenter: parent.verticalCenter
            width: Math.min(implicitWidth, clearButton.x - x - Style.space(6))
            textFormat: Text.PlainText
            elide: Text.ElideLeft
            text: root.filterText ? root.filterText : "Search apps and menus"
            color: root.filterText ? Color.menu.text : Color.muted
            font.family: Style.font.family
            font.pixelSize: Style.font.title
          }

          // The caret: typing goes here.
          Rectangle {
            id: caret
            visible: root.appsPage
            x: root.filterText ? searchText.x + searchText.width + 2 : searchText.x - 3
            anchors.verticalCenter: parent.verticalCenter
            width: Math.max(1, Style.space(2))
            height: Style.font.title * 1.3
            color: Color.accent
          }

          MouseArea {
            id: searchMouse
            anchors.fill: parent
            cursorShape: Qt.IBeamCursor
            onClicked: function(mouse) { root.engageSearch(mouse.source !== Qt.MouseEventNotSynthesized) }
          }

          PillButton {
            id: clearButton
            visible: root.filterText !== ""
            anchors.right: parent.right
            color: "transparent"
            glyph: "\u{F0156}"
            // Stay with the apps: a finger that cleared the search isn't done.
            onClicked: {
              root.allApps = true
              root.setFilter("")
            }
          }
        }

        PillButton {
          id: allAppsButton
          visible: !root.appsPage
          x: searchBar.x + searchBar.width + Style.space(10)
          glyph: "\u{F003B}"
          label: "All apps"
          onClicked: root.showAllApps()
        }

        PillButton {
          id: closeButton
          visible: root.appsPage
          anchors.right: parent.right
          glyph: "\u{F0156}"
          onClicked: root.showOverview()
        }
      }

      // -------------------------------------------------- apps and menus
      GridView {
        id: grid
        y: root.edge + root.controlHeight + Style.space(12)
        // It ends above the dock, or runs under the on-screen keyboard.
        readonly property bool aboveDock: overviewDock.displayItems.length > 0 && root.touchKeyboardHeight === 0
        height: parent.height - y - (aboveDock ? overviewDock.height + root.edge + Style.space(12) : 0)
        // Room to scroll the last row clear of the edge or the keyboard.
        bottomMargin: aboveDock ? 0 : Math.max(root.edge, root.touchKeyboardHeight)
        enabled: root.appsPage
        opacity: root.appsPage ? 1 : 0
        visible: opacity > 0
        Behavior on opacity { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
        anchors.horizontalCenter: parent.horizontalCenter
        width: Math.max(1, Math.floor((parent.width - root.edge * 2) / root.cellW)) * root.cellW
        cellWidth: root.cellW
        cellHeight: root.cellH
        clip: true
        model: root.rows
        boundsBehavior: Flickable.StopAtBounds
        keyNavigationEnabled: false
        highlightFollowsCurrentItem: true

        delegate: Item {
          id: tile
          required property var modelData
          required property int index
          readonly property bool current: GridView.isCurrentItem
          readonly property bool isApp: modelData.kind === "app"
          readonly property bool isMenu: modelData.kind === "menu" || modelData.kind === "link"
          width: root.cellW
          height: root.cellH

          Rectangle {
            anchors.fill: parent
            anchors.margins: Style.space(3)
            radius: root.radius
            color: tile.current ? Color.menu.selectedBackground : "transparent"
            border.width: tile.current ? Border.left(Border.surfaceSpec("menu", "selected-border", Color.menu.selectedBorder, 0)) : 0
            border.color: Color.menu.selectedBorder
          }

          Item {
            id: iconBox
            width: root.iconSize
            height: root.iconSize
            anchors.horizontalCenter: parent.horizontalCenter
            y: Style.space(10)

            Image {
              visible: tile.isApp
              anchors.fill: parent
              source: tile.isApp ? root.iconSource(tile.modelData.appIcon) : ""
              sourceSize.width: root.iconDecodeSize
              sourceSize.height: root.iconDecodeSize
              asynchronous: true
            }

            // Omarchy menu entries have Nerd Font glyphs rather than icons;
            // give them an app-icon-sized plate so they sit in the same grid.
            Rectangle {
              visible: !tile.isApp
              anchors.fill: parent
              radius: width * 0.26
              color: tile.isMenu ? Util.alpha(Color.accent, 0.16) : Style.normalFill
              border.width: 1
              border.color: Util.alpha(tile.isMenu ? Color.accent : Color.foreground, 0.28)

              Text {
                anchors.centerIn: parent
                text: tile.modelData.icon || (tile.isMenu ? "" : "")
                color: tile.isMenu ? Color.accent : Color.menu.text
                font.family: tile.modelData.iconFont || Style.font.menuFamily
                font.pixelSize: Math.round(root.iconSize * 0.46)
              }
            }

            // Pinned marker.
            Rectangle {
              visible: tile.isApp && root.isPinned(tile.modelData.appId)
              width: Style.space(8)
              height: width
              radius: width / 2
              color: Color.accent
              anchors.right: parent.right
              anchors.top: parent.top
            }
          }

          Text {
            anchors.top: iconBox.bottom
            anchors.topMargin: Style.space(6)
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width - Style.space(10)
            horizontalAlignment: Text.AlignHCenter
            wrapMode: Text.Wrap
            maximumLineCount: tile.modelData.detail ? 1 : 2
            elide: Text.ElideRight
            text: tile.modelData.label
            color: tile.current ? Color.menu.selectedText : Color.menu.text
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
          }

          Text {
            visible: !!tile.modelData.detail
            anchors.bottom: parent.bottom
            anchors.bottomMargin: Style.space(6)
            anchors.horizontalCenter: parent.horizontalCenter
            width: parent.width - Style.space(10)
            horizontalAlignment: Text.AlignHCenter
            elide: Text.ElideLeft
            text: tile.modelData.detail
            color: Color.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(8, Style.font.caption - 2)
          }

          MouseArea {
            anchors.fill: parent
            hoverEnabled: true
            acceptedButtons: Qt.LeftButton | Qt.RightButton
            onPositionChanged: grid.currentIndex = tile.index
            onPressed: grid.currentIndex = tile.index
            onPressAndHold: function(mouse) {
              mouse.accepted = tile.isApp && mouse.source !== Qt.MouseEventNotSynthesized
              if (mouse.accepted) root.openAppMenu(tile.modelData.appId,
                root.activeMenu === root.hiddenMenuId ? "hidden" : "launcher", mapToItem(keyCatcher, mouse.x, mouse.y))
            }
            onClicked: function(mouse) {
              if (mouse.button === Qt.RightButton) {
                if (tile.isApp) root.openAppMenu(tile.modelData.appId,
                  root.activeMenu === root.hiddenMenuId ? "hidden" : "launcher", mapToItem(keyCatcher, mouse.x, mouse.y))
              } else {
                root.activateIndex(tile.index)
              }
            }
          }
        }

        Text {
          visible: root.rows.length === 0
          anchors.horizontalCenter: parent.horizontalCenter
          y: Style.space(30)
          text: root.filterText ? "No matches" : (root.activeMenu === root.hiddenMenuId ? "No hidden apps" : "Nothing here")
          color: Color.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.body
        }
      }

      // ------------------------------------------------------------ dock
      Dock {
        id: overviewDock
        // It belongs to the apps page. Holding Ctrl brings it up anywhere, for
        // its letters; the on-screen keyboard takes its place.
        readonly property bool shown: root.dockHintsVisible || (root.appsPage && root.touchKeyboardHeight === 0)
        enabled: shown
        opacity: shown ? 1 : 0
        visible: displayItems.length > 0 && opacity > 0
        Behavior on opacity { enabled: panel.animatePage; NumberAnimation { duration: Style.duration(160); easing.type: Easing.OutCubic } }
        anchors.bottom: parent.bottom
        anchors.bottomMargin: root.edge
        anchors.horizontalCenter: parent.horizontalCenter
        maxWidth: panel.layoutWidth * root.dockMaxFraction
        iconSize: root.dockIcon
        spacing: Math.min(root.dockSpacing, Style.space(10))
        radius: height / 2
        padding: root.dockPadding
        items: root.dockItems
        pinnedOrder: root.pinned
        hintsVisible: root.dockHintsVisible
        shortcutKeys: root.dockShortcutKeys
        launchingKeys: root.launchingApps
        iconSource: root.iconSource
        backgroundColor: root.dockBackgroundColor
        backgroundOpacity: root.dockBackgroundAlpha
        borderColor: root.dockBorderColor
        borderVisible: root.dockBorderColor.a > 0
        onActivated: function(item, forceNew) { root.activateDockItem(item, forceNew) }
        onContextRequested: function(item, at) { root.openAppMenu(item.appId || item.key, "dock", at) }
        onBackgroundContextRequested: function(at) { root.openAppMenu("", "background", at) }
        onReordered: function(appIds) { root.savePins(appIds) }
        onScrolled: function(steps) { root.scrollWorkspaces(steps) }
      }

      // Keep the menu in this layer so native keyboard routing and pointer
      // dismissal work without a separate Wayland popup or focus grab.
      AppMenu {
        id: appMenu
        actions: root.contextActions
        currentIndex: root.contextIndex
        at: root.contextPoint
        rowHeight: root.contextRowHeight
        radius: root.radius
        onHovered: function(index) { root.contextIndex = index }
        onActivated: function(index) { root.activateAppMenu(index) }
        onStepped: function(index, delta) {
          var entry = root.contextActions[index]
          if (entry && entry.key) root.stepSetting(entry.key, delta * (entry.step || 1))
        }
        onDismissed: root.closeAppMenu()
      }
    }
  }
}
