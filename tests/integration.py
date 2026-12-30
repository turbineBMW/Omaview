"""Install and exercise the plugin with a clean home and a separate compositor.

The outer process mounts a temporary directory over the home path inside
bubblewrap. HOME itself is unchanged. System packages are those on this machine;
this proves configuration independence, not a fresh OS installation.
"""
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile
import time

from pointer import VirtualPointer

plugin = Path(__file__).resolve().parents[1]

if os.environ.get("OMAVIEW_TEST_ISOLATED") != "1":
    for command in ("bwrap", "dbus-run-session", "git", "Hyprland", "qs", "foot", "wtype", "grim"):
        if not shutil.which(command):
            raise SystemExit(f"Test prerequisite missing: {command}")
    with tempfile.TemporaryDirectory(prefix="omaview-clean-install-", ignore_cleanup_errors=True) as directory:
        outer = Path(directory)
        clean_home = outer / "home"
        clean_home.mkdir()
        release = outer / "release"
        shutil.copytree(plugin, release, ignore=shutil.ignore_patterns(".git", "__pycache__"))
        runtime = os.environ["XDG_RUNTIME_DIR"]
        command = ["bwrap", "--ro-bind", "/", "/", "--dev-bind", "/dev", "/dev",
                   "--proc", "/proc", "--tmpfs", "/tmp", "--bind", str(outer), str(outer),
                   "--bind", str(clean_home), str(Path.home()), "--bind", runtime, runtime,
                   "--die-with-parent", "--setenv", "OMAVIEW_TEST_ISOLATED", "1"]
        for key in ("XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
                    "QS_CONFIG_PATH", "QS_CONFIG_NAME", "QS_MANIFEST"):
            command += ["--unsetenv", key]
        command += ["dbus-run-session", "--", "python3", str(release / "tests/integration.py")]
        result = subprocess.run(command, cwd=outer)
        raise SystemExit(result.returncode)

assert not (Path.home() / ".config/hypr").exists(), "Test must have an empty home"
assert not (Path.home() / ".cache/omaview").exists(), "Test must start without a native binary"
work = tempfile.TemporaryDirectory(prefix="omaview-test-")
base = Path(work.name)
config = base / "hyprland.lua"
config.write_text("""hl.monitor({output="", mode="1280x800@60", position="auto", scale=1})
hl.config({general={layout="scrolling"}, decoration={rounding=0}, input={resolve_binds_by_sym=true}, animations={enabled=false}, misc={disable_hyprland_logo=true, disable_splash_rendering=true}, ecosystem={no_update_news=true, no_donation_nag=true}})
hl.bind("SUPER + Left", hl.dsp.layout("focus l"))
hl.bind("SUPER + SPACE", function()
    hl.exec_cmd("omarchy-shell shell toggle turbinebmw.omaview '{}'")
end)
""")
config_base = config.read_text()
# A real image is needed to catch rectangular image content covering a
# rounded wallpaper background. Use a uniform color for pixel assertions.
wallpaper_color = bytes.fromhex("e0c050")
wallpaper_file = base / "wallpaper.ppm"
wallpaper_file.write_bytes(b"P6\n16 16\n255\n" + wallpaper_color * 256)
background = Path.home() / ".local/state/omarchy/current/background"
background.parent.mkdir(parents=True)
background.symlink_to(wallpaper_file)
server_log = (base / "hyprland.log").open("w")
server = subprocess.Popen(["Hyprland", "--config", str(config)],
                          env=os.environ | {"AQ_DRM_DEVICES": "/dev/null"},
                          stdout=server_log, stderr=server_log)
processes = []
env = os.environ.copy()

# Stands in for xdg-desktop-portal's FileChooser on the test's session bus:
# it logs each OpenFile call and answers with the URI in its third argument.
# The shell activates the real portal for its settings at startup; that copy
# would open a GTK dialog outside the test compositor, so it is stopped first.
FAKE_PORTAL = r'''
import json, os, signal, sys
from gi.repository import Gio, GLib
log, ready, answer = sys.argv[1:]
NAME = "org.freedesktop.portal.Desktop"
try:
    pid = Gio.bus_get_sync(Gio.BusType.SESSION).call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "GetConnectionUnixProcessID", GLib.Variant("(s)", (NAME,)),
        None, Gio.DBusCallFlags.NONE, -1, None).unpack()[0]
    os.kill(pid, signal.SIGTERM)
except GLib.Error:
    pass  # Not running.
XML = """<node><interface name="org.freedesktop.portal.FileChooser"><method name="OpenFile">
<arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="a{sv}" direction="in"/>
<arg type="o" direction="out"/></method></interface></node>"""
def call(connection, sender, path, interface, method, parameters, invocation):
    _parent, title, options = parameters.unpack()
    request = ("/org/freedesktop/portal/desktop/request/" + sender[1:].replace(".", "_")
               + "/" + options.get("handle_token", "t"))
    folder = bytes(options.get("current_folder", b"")).rstrip(b"\0").decode()
    with open(log, "a") as handle:
        handle.write(json.dumps({"title": title, "filters": options.get("filters"), "folder": folder}) + "\n")
    invocation.return_value(GLib.Variant("(o)", (request,)))
    GLib.idle_add(lambda: connection.emit_signal(sender, request, "org.freedesktop.portal.Request", "Response",
        GLib.Variant("(ua{sv})", (0, {"uris": GLib.Variant("as", [answer])}))) and False)
def bus_acquired(connection, _name):
    connection.register_object("/org/freedesktop/portal/desktop", Gio.DBusNodeInfo.new_for_xml(XML).interfaces[0], call)
def name_acquired(_connection, _name):
    open(ready, "w").close()
# Queue for the name: it passes over once the real portal has exited.
Gio.bus_own_name(Gio.BusType.SESSION, NAME, Gio.BusNameOwnerFlags.NONE, bus_acquired, name_acquired, None)
GLib.MainLoop().run()
'''


def run(*args, timeout=15):
    return subprocess.check_output(args, env=env, text=True, timeout=timeout).strip()


def compositor():
    return json.loads(run("hyprctl", "omaview-state"))


def shell(method, *args):
    return run("omarchy-shell", "shell", method, *args)


def ipc(method, arg=""):
    return shell("call", "turbinebmw.omaview", method, arg)


def plugin_loaded():
    # omarchy-shell exits non-zero until the plugin has loaded.
    return subprocess.run(["omarchy-shell", "shell", "call", "turbinebmw.omaview", "ping", ""], env=env,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip() == "ok"


def observed():
    return json.loads(ipc("status"))


def wait_for(predicate, timeout=5):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if predicate():
            return
        time.sleep(.05)
    raise AssertionError("Timed out waiting for compositor/overview state")


def matches_focus():
    return observed()["focusedAddress"] == compositor()["activewindow"].get("address", "")


def wait_focus_change(before):
    wait_for(lambda: compositor()["activewindow"].get("address", "") != before)
    wait_for(matches_focus)


try:
    # Every mutating command below targets this isolated compositor's signature.
    deadline = time.monotonic() + 10
    instance = None
    while time.monotonic() < deadline and server.poll() is None:
        instances = json.loads(subprocess.check_output(["hyprctl", "-j", "instances"], text=True))
        instance = next((i for i in instances if i["pid"] == server.pid), None)
        if instance:
            break
        time.sleep(.1)
    if not instance:
        raise RuntimeError((base / "hyprland.log").read_text())
    env.update(HYPRLAND_INSTANCE_SIGNATURE=instance["instance"], WAYLAND_DISPLAY=instance["wl_socket"])
    # Keep application launches inside this test's compositor and session bus.
    # The real gtk-launch still resolves and starts the test desktop entry;
    # only UWSM's host-systemd scope wrapper is replaced for isolation.
    launcher_bin = base / "bin"
    launcher_bin.mkdir()
    launcher_wrapper = launcher_bin / "uwsm-app"
    launcher_wrapper.write_text('#!/bin/sh\nif [ "$1" = "--" ]; then shift; fi\nexec "$@"\n')
    launcher_wrapper.chmod(0o755)
    shadow_marker = base / "shadow-build-tool-ran"
    for shadowed in ("g++", "pkg-config"):
        wrapper = launcher_bin / shadowed
        wrapper.write_text("#!/bin/sh\nprintf '%s\\n' " + shadowed + " >> " + str(shadow_marker) + "\nexit 99\n")
        wrapper.chmod(0o755)
    env["PATH"] = str(launcher_bin) + os.pathsep + env["PATH"]
    for compiler_variable in (
        "COMPILER_PATH", "GCC_EXEC_PREFIX", "CPATH", "CPLUS_INCLUDE_PATH",
        "LIBRARY_PATH", "PKG_CONFIG_PATH", "PKG_CONFIG_LIBDIR",
    ):
        env[compiler_variable] = str(launcher_bin)
    applications = Path.home() / ".local/share/applications"
    applications.mkdir(parents=True)
    (applications / "omaview-dock-launch.desktop").write_text(
        '[Desktop Entry]\nType=Application\nName=Omaview Dock Launch\n'
        'Exec=foot -a omaview-dock-launch -T "Omaview dock launch" sleep 600\n'
        'Icon=utilities-terminal\nTerminal=false\nStartupWMClass=omaview-dock-launch\n')
    pin_file = Path.home() / ".config/omarchy/omaview-pinned.json"
    pin_file.parent.mkdir(parents=True)
    for suffix in ("two", "three"):
        (applications / f"omaview-dock-{suffix}.desktop").write_text(
            '[Desktop Entry]\nType=Application\nName=Omaview Dock ' + suffix + '\n'
            'Exec=foot -a omaview-dock-' + suffix + ' sleep 600\nIcon=utilities-terminal\nTerminal=false\n')
    pin_file.write_text('["omaview-dock-launch", "omaview-dock-two", "omaview-dock-three"]\n')
    time.sleep(.5)
    assert run("hyprctl", "eval", "assert(not pcall(require, 'hypr.layout_aware')); assert(not pcall(require, 'hypr.dynamic_workspaces'))") == "ok"
    assert json.loads(run("hyprctl", "-j", "plugin", "list")) == []
    colors = dict(zip("abcdef", ("cc2244", "22aa55", "2266cc", "cc9922", "9933bb", "22aabb")))
    for name, color in colors.items():
        processes.append(subprocess.Popen(["foot", "-a", "omaview-test-" + name,
            "-o", "colors-dark.background=" + color,
            "-T", "Omaview test " + name, "sleep", "600"], env=env,
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))
        time.sleep(.2)
    shell_log = (base / "shell.log").open("w")
    shell_command = ["qs", "-p", os.environ.get("OMARCHY_PATH", "/usr/share/omarchy") + "/shell"]
    shell_process = subprocess.Popen(shell_command, env=env, stdout=shell_log, stderr=shell_log)
    processes.append(shell_process)
    wait_for(lambda: subprocess.run(["omarchy-shell", "shell", "ping"], env=env,
              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0, timeout=15)
    # Disable the stock dock so pointer checks against Omaview's desktop dock
    # at the bottom edge are not intercepted by a second Top-layer dock.
    shell("setPluginEnabled", "omarchy.dock", "false")

    # Use the real installer and the real shell, not a mock plugin loader.
    run("git", "init", "-q", str(plugin))
    run("git", "-C", str(plugin), "add", ".")
    run("git", "-C", str(plugin), "-c", "user.name=Omaview Test", "-c", "user.email=test@localhost",
        "commit", "-qm", "Test release")
    print(run("omarchy", "plugin", "add", str(plugin), "--yes", "--enable"), flush=True)
    installed = Path.home() / ".config/omarchy/plugins/turbinebmw.omaview"
    assert (installed / "Navigation.js").is_file()
    run("omarchy", "plugin", "validate", str(installed))
    # omarchy-shell exits non-zero until the plugin has loaded.
    wait_for(lambda: subprocess.run(["omarchy-shell", "shell", "call", "turbinebmw.omaview", "ping", ""], env=env,
             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip() == "ok", timeout=15)
    if os.environ.get("OMAVIEW_BENCHMARK"):
        ipc("rebuildNative")
        wait_for(lambda: observed()["nativeReady"], timeout=30)
        assert not observed()["opened"]
    run("wtype", "-M", "logo", "-k", "space", "-m", "logo")
    wait_for(lambda: observed()["opened"] and observed()["nativeReady"] and observed()["clients"], timeout=30)
    wait_for(lambda: observed()["timing"]["firstFrameMs"] >= 0)
    print("Initial open", observed()["timing"], flush=True)
    if os.environ.get("OMAVIEW_BENCHMARK"):
        import statistics
        samples = []
        for _ in range(15):
            shell("hide", "turbinebmw.omaview")
            time.sleep(.2)
            shell("summon", "turbinebmw.omaview", "{}")
            wait_for(lambda: observed()["timing"]["previewsReadyMs"] >= 0)
            sample = observed()
            assert sample["timing"]["firstFrameMs"] >= 0
            assert any(p["capturing"] for p in sample["previews"])
            assert all(p["hasContent"] for p in sample["previews"] if p["capturing"])
            samples.append(sample["timing"])
        for key in samples[0]:
            values = [sample[key] for sample in samples]
            print(key, values, "median", statistics.median(values), flush=True)
        sys.exit(0)
    cache_root = Path.home() / ".cache/omaview"
    artifacts = list(cache_root.rglob("omaview-*.so"))
    assert len(artifacts) == 1
    assert stat.S_IMODE(cache_root.stat().st_mode) == 0o700
    assert stat.S_IMODE(artifacts[0].stat().st_mode) == 0o400
    assert len(list(cache_root.rglob("binding.json"))) == 1
    assert not shadow_marker.exists(), "Native bootstrap used a PATH-shadowed build tool"
    wait_for(matches_focus)
    print("PASS: actual plugin install, enable, keybind, and automatic build with an empty home/cache", flush=True)

    # A full-width column in front leaves its neighbor just off the desktop
    # and, at the overview's scale, inside the overview.
    run("hyprctl", "eval", 'hl.config({ general = { gaps_out = 0 } }) hl.dispatch(hl.dsp.layout("colresize 1.0"))')
    time.sleep(.6)
    original = compositor()
    mon = next(m for m in original["monitors"] if m["focused"])
    offscreen = {c["address"] for c in original["clients"]
                 if c["at"][0] + c["size"][0] <= mon["x"] or c["at"][0] >= mon["x"] + mon["width"]}
    visible_offscreen = {p["address"] for p in observed()["previews"] if p["capturing"]} & offscreen
    assert visible_offscreen, "Regression needs a window outside the desktop but inside the overview"
    wait_for(lambda: all(p["hasContent"] for p in observed()["previews"] if p["capturing"]))
    assert any(not p["capturing"] for p in observed()["previews"]), "Test should also include clipped previews"
    assert all(not p["hasContent"] for p in observed()["previews"] if not p["capturing"])
    current = compositor()
    assert current["activewindow"]["address"] == original["activewindow"]["address"]
    assert {c["address"]: c["at"] for c in current["clients"]} == {c["address"]: c["at"] for c in original["clients"]}

    # Verify pixels, not just successful frame delivery: the offscreen
    # terminal's solid background must appear in the overview screenshot.
    ppm = subprocess.check_output(["grim", "-t", "ppm", "-"], env=env)
    magic, size, maximum, pixels = ppm.split(b"\n", 3)
    assert magic == b"P6" and maximum == b"255"
    width, height = map(int, size.split())
    previews = [p for p in observed()["previews"] if p["address"] in visible_offscreen]
    sample = max(previews, key=lambda p: min(width - 100, p["x"] + p["w"]) - max(100, p["x"]))
    x = int(min(width - 100, sample["x"] + sample["w"])) - 12  # Clear of the fade at the view's edge.
    y = int(sample["y"] + sample["h"] * .35)
    client = next(c for c in current["clients"] if c["address"] == sample["address"])
    expected = bytes.fromhex(colors[client["class"].removeprefix("omaview-test-")])
    actual = pixels[(y * width + x) * 3:(y * width + x) * 3 + 3]
    # Unfocused windows are slightly translucent; the test colors differ by far more.
    assert len(actual) == 3 and all(abs(a - b) < 24 for a, b in zip(actual, expected)), (actual.hex(), expected.hex())
    print("PASS: offscreen desktop windows have visible preview pixels without moving focus or layout; clipped captures stop", flush=True)
    run("hyprctl", "eval", 'hl.dispatch(hl.dsp.layout("colresize 0.5"))')
    run("hyprctl", "reload")
    time.sleep(.6)

    def screenshot_pixel(x, y):
        shot = subprocess.check_output(["grim", "-t", "ppm", "-"], env=env)
        magic, size, maximum, pixels = shot.split(b"\n", 3)
        width, height = map(int, size.split())
        x, y = int(x), int(y)
        assert 0 <= x < width and 0 <= y < height
        return pixels[(y * width + x) * 3:(y * width + x) * 3 + 3]

    def close_color(actual, expected):
        return all(abs(a - b) < 12 for a, b in zip(actual, expected))

    def set_rounding(value):
        config.write_text(config_base + f'\nhl.config({{decoration={{rounding={value}}}}})\n')
        run("hyprctl", "reload")
        wait_for(lambda: observed()["rounding"] == value)
        time.sleep(.15)

    address = original["activewindow"]["address"]
    window_color = bytes.fromhex(colors[original["activewindow"]["class"].removeprefix("omaview-test-")])

    def window_corner():
        preview = next(p for p in observed()["previews"] if p["address"] == address)
        assert preview["capturing"] and preview["hasContent"] and preview["border"] > 0
        # Bottom right: the terminal's cursor is in the top left.
        return screenshot_pixel(preview["x"] + preview["w"] - 4, preview["y"] + preview["h"] - 4)

    assert observed()["rounding"] == 0
    assert all(p["radius"] == 0 for p in observed()["previews"])
    assert close_color(window_corner(), window_color)
    set_rounding(48)
    assert all(p["radius"] > 0 for p in observed()["previews"])
    assert not close_color(window_corner(), window_color), "Window capture must be clipped at rounded corners"

    ipc("stepWorkspace", "1")
    wait_for(lambda: observed()["workspace"] == 2 and not observed()["workspaceMotion"]["running"])

    def wallpaper_corner():
        wall = next(w for w in observed()["wallpapers"] if w["workspace"] == 2)
        assert abs(wall["radius"] - observed()["rounding"] * wall["scale"]) < .001
        assert close_color(screenshot_pixel(wall["x"] + wall["w"] / 2, wall["y"] + wall["h"] / 2), wallpaper_color)
        return screenshot_pixel(wall["x"] + 2, wall["y"] + wall["h"] - 3)

    assert not close_color(wallpaper_corner(), wallpaper_color), "Wallpaper image must be clipped at rounded corners"
    set_rounding(0)
    assert close_color(wallpaper_corner(), wallpaper_color), "Zero rounding must restore square wallpaper corners"
    ipc("stepWorkspace", "-1")
    wait_for(lambda: observed()["workspace"] == 1 and not observed()["workspaceMotion"]["running"])
    wait_for(lambda: all(p["hasContent"] for p in observed()["previews"] if p["capturing"]))
    assert close_color(window_corner(), window_color), "Zero rounding must restore square window corners"
    print("PASS: actual window and wallpaper pixels follow Hyprland rounding, including zero after a live config reload", flush=True)

    for direction in ("l", "l", "r", "r"):
        before = compositor()["activewindow"]["address"]
        ipc("focusDirection", direction)
        wait_focus_change(before)
        run("wtype", "z")
    wait_for(lambda: observed()["filter"] == "zzzz")
    print("PASS: scrolling navigation and search without personal Lua modules", flush=True)

    before = compositor()["activewindow"]["address"]
    run("wtype", "-M", "ctrl", "-k", "Left", "-m", "ctrl")
    wait_focus_change(before)
    ipc("focusDirection", "r")
    wait_for(lambda: compositor()["activewindow"]["address"] == before)
    run("wtype", "-M", "logo", "-k", "Left", "-m", "logo")
    wait_focus_change(before)
    print("PASS: Ctrl navigation and ordinary compositor bindings", flush=True)

    prior_updates = observed()["updates"]
    run("hyprctl", "dispatch", 'hl.dsp.layout("colresize -0.1")')
    def matches_geometry():
        data = compositor()
        actual = data["activewindow"]
        mon = next(m for m in data["monitors"] if m["focused"])
        clients = observed()["clients"].get(str(actual["workspace"]["id"]), [])
        client = next((c for c in clients if c["address"] == actual["address"]), None)
        return client and (client["x"], client["y"], client["w"], client["h"]) == (
            actual["at"][0] - mon["x"], actual["at"][1] - mon["y"], *actual["size"])
    wait_for(matches_geometry)
    wait_for(lambda: observed()["updates"]["patches"] > prior_updates["patches"])
    print("PASS: native geometry updates without per-binding callbacks", flush=True)

    # Alternate sizes across successive renders and finish at a new size.
    # Every preview must settle at its compositor position, including windows
    # moved indirectly by the scrolling layout.
    before_burst = observed()["updates"]
    original_width = compositor()["activewindow"]["size"][0]
    for delta in ["+0.05", "-0.05"] * 5 + ["+0.05"]:
        run("hyprctl", "dispatch", f'hl.dsp.layout("colresize {delta}")')
        time.sleep(.016)
    assert compositor()["activewindow"]["size"][0] != original_width
    def all_geometry_matches():
        actual = compositor()
        mon = next(m for m in actual["monitors"] if m["focused"])
        rows = {c["address"]: c for c in observed()["clients"]["1"]}
        for c in actual["clients"]:
            if c["workspace"]["id"] != 1 or c["hidden"] or not c["mapped"]:
                continue
            row = rows.get(c["address"])
            if not row or (row["x"], row["y"], row["w"], row["h"]) != (
                    c["at"][0] - mon["x"], c["at"][1] - mon["y"], *c["size"]):
                return False
        return True
    wait_for(all_geometry_matches)
    after_burst = observed()["updates"]
    patches = after_burst["patches"] - before_burst["patches"]
    snapshots = after_burst["snapshots"] - before_burst["snapshots"]
    assert patches > 1 and patches > snapshots, (patches, snapshots)
    print(f"PASS: resize burst settled with {patches} patches and {snapshots} full queries", flush=True)

    def clear_search():
        # The search's results cover the workspaces, which only slide in view.
        run("wtype", "-k", "Escape")
        wait_for(lambda: observed()["page"] == "overview" and observed()["filter"] == "")
        time.sleep(.3)

    clear_search()
    settled_workspace_y = next(v for v in observed()["workspaceMotion"]["views"] if v["active"])["y"]

    def collect_workspace_motion(workspace, direction):
        frames = []
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            frame = observed()
            motion = frame["workspaceMotion"]
            if frame["workspace"] == workspace:
                frames.append(motion)
                if not motion["running"]:
                    break
            time.sleep(.01)
        moving = [m for m in frames if m["running"]]
        assert len(moving) >= 2, "Workspace transition must have intermediate frames"
        assert not frames[-1]["running"], "Workspace transition must settle"
        positions = [m["position"] for m in frames]
        assert all((b - a) * direction >= 0 for a, b in zip(positions, positions[1:])), positions
        assert abs(positions[-1] - positions[0]) > .01
        assert all(m["duration"] == 180 for m in frames)
        assert all({v["id"] for v in m["views"]} == {1, 2} for m in frames)
        active = next(v for v in frames[-1]["views"] if v["active"])
        assert active["id"] == workspace and active["y"] == settled_workspace_y
        assert frames[-1]["frames"] >= 2
        print("Workspace slide", frames[-1]["frames"], "frames, largest swap gap",
              frames[-1]["maxGapMs"], "ms", flush=True)
        return frames

    run("wtype", "-M", "ctrl", "-k", "Down", "-m", "ctrl")
    downward = collect_workspace_motion(2, 1)
    assert compositor()["activewindow"] == {}
    for _ in range(3):
        run("wtype", "-M", "ctrl", "-k", "Down", "-m", "ctrl")
    run("wtype", "q")
    wait_for(lambda: observed()["filter"] == "q")
    assert observed()["workspace"] == 2
    assert max(w["id"] for w in compositor()["workspaces"]) == 2
    clear_search()
    run("wtype", "-M", "ctrl", "-k", "Up", "-m", "ctrl")
    upward = collect_workspace_motion(1, -1)
    print("PASS: native workspace navigation and a single trailing empty workspace", flush=True)
    assert next(v for v in downward[0]["views"] if v["id"] == 1)["y"] > next(v for v in downward[-1]["views"] if v["id"] == 1)["y"]
    assert next(v for v in upward[0]["views"] if v["id"] == 1)["y"] < next(v for v in upward[-1]["views"] if v["id"] == 1)["y"]
    print("PASS: workspace previews slide both directions with intermediate frames and the 180 ms timing", flush=True)

    # Reverse while moving. Hyprland switches immediately; presentation
    # continues from its current position instead of jumping to either end.
    ipc("stepWorkspace", "1")
    wait_for(lambda: observed()["workspaceMotion"]["running"] and
             .1 < observed()["workspaceMotion"]["position"] < .9)
    ipc("stepWorkspace", "-1")
    wait_for(lambda: observed()["workspace"] == 1)
    reversing = observed()["workspaceMotion"]
    assert reversing["running"] and 0 < reversing["position"] < 1
    assert next(m for m in compositor()["monitors"] if m["focused"])["activeWorkspace"]["id"] == 1
    wait_for(lambda: not observed()["workspaceMotion"]["running"])
    assert observed()["workspaceMotion"]["position"] == 0
    print("PASS: rapid workspace reversal stays continuous while compositor focus updates immediately", flush=True)

    # A departing empty workspace may vanish from Hyprland's list before
    # its slide finishes. Keep its view through the animation, then remove it.
    ipc("stepWorkspace", "1")
    wait_for(lambda: observed()["workspace"] == 2 and not observed()["workspaceMotion"]["running"])
    run("hyprctl", "dispatch", 'hl.dsp.focus({workspace="3"})')
    wait_for(lambda: observed()["workspace"] == 3)
    departing = observed()["workspaceMotion"]
    assert departing["running"] and any(v["id"] == 2 for v in departing["views"])
    wait_for(lambda: not observed()["workspaceMotion"]["running"])
    assert {v["id"] for v in observed()["workspaceMotion"]["views"]} == {1, 3}
    run("hyprctl", "dispatch", 'hl.dsp.focus({workspace="1"})')
    wait_for(lambda: observed()["workspace"] == 1 and not observed()["workspaceMotion"]["running"])
    assert {v["id"] for v in observed()["workspaceMotion"]["views"]} == {1, 2}
    print("PASS: destroyed empty workspaces slide out before their previews are removed", flush=True)

    run("hyprctl", "eval", 'hl.workspace_rule({workspace="1", layout="dwindle"})')
    wait_for(lambda: next(w for w in compositor()["workspaces"] if w["id"] == 1)["tiledLayout"] == "dwindle")
    windows = sorted(compositor()["clients"], key=lambda c: (c["at"][0], c["at"][1]))
    run("hyprctl", "dispatch", 'hl.dsp.focus({window="address:' + windows[-1]["address"] + '"})')
    wait_for(matches_focus)
    before = compositor()["activewindow"]["address"]
    run("wtype", "-M", "ctrl", "-k", "Left", "-m", "ctrl")
    wait_focus_change(before)
    run("wtype", "d")
    wait_for(lambda: observed()["filter"] == "d")
    print("PASS: dwindle navigation uses the actual layout without configuration helpers", flush=True)

    selected = compositor()["activewindow"]["address"]
    shell("hide", "turbinebmw.omaview")
    time.sleep(.2)
    assert compositor()["activewindow"]["address"] == selected
    assert not observed()["opened"]
    assert all(not p["capturing"] for p in observed()["previews"])
    binary = next((Path.home() / ".cache/omaview").rglob("omaview-*.so"))
    mtime = binary.stat().st_mtime_ns
    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["nativeReady"] and observed()["opened"])
    assert binary.stat().st_mtime_ns == mtime
    shell("hide", "turbinebmw.omaview")
    assert run("hyprctl", "configerrors") == ""
    assert not (Path.home() / ".config/hypr").exists()
    print("PASS: close/reopen preserves focus and reuses the compiled companion; no Hyprland config installed", flush=True)

    # Hyprland gives special workspaces no id. A window parked on one must not
    # add a workspace to the overview or stop the real ones from being drawn.
    assert compositor()["activewindow"]["address"] == selected
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = 'special:parked', follow = false, window = 'address:{selected}' }})")
    wait_for(lambda: any(w["name"] == "special:parked" for w in compositor()["workspaces"]))
    shell("summon", "turbinebmw.omaview", '{"layout":"scrolling"}')
    wait_for(lambda: observed()["nativeReady"] and observed()["opened"] and observed()["clients"])
    parked = observed()
    assert [v["id"] for v in parked["workspaceMotion"]["views"]] == [1, 2], parked["workspaceMotion"]
    assert set(parked["clients"]) == {"1"}, list(parked["clients"])
    shell("hide", "turbinebmw.omaview")
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = '1', window = 'address:{selected}' }})")
    wait_for(lambda: compositor()["activewindow"].get("address") == selected)
    print("PASS: windows on special workspaces leave the overview's workspaces intact", flush=True)

    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["opened"] and observed()["nativeReady"] and observed()["dock"])
    run("wtype", "search")
    wait_for(lambda: observed()["filter"] == "search")
    assert not observed()["dockHintsVisible"]

    def dock_chord(*keys):
        # wtype's -M sends only a modifiers packet. Include the actual Ctrl
        # key press/release that a physical keyboard sends to show the hints.
        return subprocess.Popen(["wtype", "-P", "Control_L", "-M", "ctrl", "-s", "700",
                                 *keys, "-p", "Control_L", "-m", "ctrl"], env=env)

    held = dock_chord()
    processes.append(held)
    wait_for(lambda: observed()["dockHintsVisible"])
    shortcuts = observed()["dockShortcutKeys"]
    assert shortcuts == [d["key"] for d in observed()["dock"]][:26]
    held.wait(timeout=3)
    wait_for(lambda: not observed()["dockHintsVisible"])
    assert observed()["filter"] == "search" and observed()["opened"]
    print("PASS: holding Ctrl shows left-to-right dock hints; releasing hides them without editing search", flush=True)

    # Use the same MRU/cycling behavior as a mouse click, and ensure the
    # chord does not enter its letter into the search field.
    target = next(d for d in observed()["dock"] if d["windows"] and not any(w["focused"] for w in d["windows"]))
    index = next(i for i, d in enumerate(observed()["dock"]) if d["key"] == target["key"])
    address = min(target["windows"], key=lambda w: w["focusOrder"])["address"]
    held = dock_chord("-k", chr(ord("a") + index))
    processes.append(held)
    wait_for(lambda: observed()["dockHintsVisible"])
    held.wait(timeout=3)
    wait_for(lambda: not observed()["opened"])
    wait_for(lambda: compositor()["activewindow"].get("address") == address)
    assert observed()["filter"] == "search" and not observed()["dockHintsVisible"]
    print("PASS: Ctrl+letter focuses the dock app, closes the overview, and preserves search text", flush=True)

    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["opened"] and observed()["nativeReady"])
    assert not observed()["dockHintsVisible"]
    launcher = observed()["dock"][0]
    assert launcher["appId"] == "omaview-dock-launch" and not launcher["windows"]
    held = dock_chord("-k", "a")
    processes.append(held)
    wait_for(lambda: observed()["dockHintsVisible"])
    held.wait(timeout=3)
    wait_for(lambda: not observed()["opened"])
    wait_for(lambda: any(c["class"] == "omaview-dock-launch" for c in compositor()["clients"]))
    print("PASS: Ctrl+A launches an unstarted pinned app and closes the overview", flush=True)

    shell("summon", "turbinebmw.omaview", "{}")
    assert not observed()["dockShown"], "The workspaces page has no dock"
    run("wtype", "-k", "Tab")
    wait_for(lambda: observed()["page"] == "apps" and observed()["dockShown"])
    time.sleep(.3)
    # Slots persist while hidden. Wait for the new layer to receive a frame
    # before using its coordinates for virtual pointer input.
    wait_for(lambda: observed()["panelVisible"] and observed()["timing"]["firstFrameMs"] >= 0
             and observed()["dockSlots"])
    def pinned_order():
        return [d["appId"] for d in observed()["dock"] if d["pinned"]]

    def pinned_slots():
        return [d for d in observed()["dockSlots"] if d["pinned"]]

    pointer = VirtualPointer(env, 1280, 800)

    def pointer_move(x, y):
        pointer.move(x, y)
        time.sleep(.2)

    def pointer_button(state):
        pointer.button(state == "down")
        time.sleep(.2)

    def center(slot):
        return slot["x"] + slot["w"] / 2, slot["y"] + slot["h"] / 2

    original_pins = pinned_order()
    before_drag = compositor()
    first, second, last = pinned_slots()
    pointer_move(*center(first))
    pointer_button("down")
    pointer_move(last["x"] + last["w"] * .8, center(last)[1])
    wait_for(lambda: observed()["dockDragging"] and observed()["dockDropValid"])
    assert json.loads(pin_file.read_text()) == original_pins
    pointer_button("up")
    reordered = original_pins[1:] + original_pins[:1]
    wait_for(lambda: pinned_order() == reordered and not observed()["dockDragging"])
    wait_for(lambda: json.loads(pin_file.read_text()) == reordered)
    assert observed()["opened"]
    after_drag = compositor()
    assert after_drag["activewindow"]["address"] == before_drag["activewindow"]["address"]
    assert {c["address"] for c in after_drag["clients"]} == {c["address"] for c in before_drag["clients"]}
    print("PASS: actual pointer drag reorders pinned icons, persists once on drop, and does not activate an app", flush=True)

    held = dock_chord()
    processes.append(held)
    wait_for(lambda: observed()["dockHintsVisible"])
    assert observed()["dockShortcutKeys"] == [d["key"] for d in observed()["dock"]][:26]
    held.wait(timeout=3)

    # Cancel inside the original icon so an accidental click would launch it.
    first, second, last = pinned_slots()
    pointer_move(*center(first))
    pointer_button("down")
    pointer_move(*center(last))
    wait_for(lambda: observed()["dockDragging"])
    run("wtype", "-k", "Escape")
    pointer_move(*center(first))
    pointer_button("up")
    assert observed()["opened"] and pinned_order() == reordered
    assert json.loads(pin_file.read_text()) == reordered

    pointer_move(*center(first))
    pointer_button("down")
    pointer_move(center(first)[0], first["y"] - 80)
    wait_for(lambda: observed()["dockDragging"] and not observed()["dockDropValid"])
    pointer_button("up")
    assert observed()["opened"] and pinned_order() == reordered
    assert json.loads(pin_file.read_text()) == reordered
    print("PASS: Escape and dropping outside the pinned section cancel; Ctrl badges follow the new order", flush=True)

    def click(slot, button=272):
        pointer_move(*center(slot))
        pointer.button(True, button)
        pointer.button(False, button)
        time.sleep(.1)

    def menu_action(action):
        menu = observed()["appMenu"]
        index = next(i for i, row in enumerate(menu["actions"]) if row["action"] == action)
        pointer_move(menu["x"] + menu["w"] / 2, menu["y"] + 4 + menu["rowHeight"] * (index + .5))
        pointer_button("down")
        pointer_button("up")
        wait_for(lambda: not observed()["appMenu"]["appId"])

    # The two pages. A workspace takes half of the screen by
    # default, with the search bar under them; All apps swaps them for a full grid.
    def controls():
        return observed()["controls"]

    def settled_page(page):
        wait_for(lambda: observed()["page"] == page)
        time.sleep(.3)

    run("wtype", "-k", "Tab")
    settled_page("overview")
    layout = controls()
    front = next(w for w in observed()["wallpapers"] if w["workspace"] == observed()["workspace"])
    assert abs(front["h"] - 400) <= 1 and abs(front["w"] - 640) <= 2, front
    # Ctrl +/- resize the workspaces and Ctrl 0 goes back to the default.
    def front_height():
        return next(w for w in observed()["wallpapers"] if w["workspace"] == observed()["workspace"])["h"]
    def ctrl_keys(*names):
        keys = [part for name in names for part in ("-k", name)]
        run("wtype", "-P", "Control_L", "-M", "ctrl", *keys, "-p", "Control_L", "-m", "ctrl")
    ctrl_keys("minus", "minus")
    wait_for(lambda: observed()["settings"]["overviewZoom"] == 0.4 and abs(front_height() - 320) <= 1)
    ctrl_keys("equal")
    wait_for(lambda: observed()["settings"]["overviewZoom"] == 0.45 and abs(front_height() - 360) <= 1)
    ctrl_keys("0")
    wait_for(lambda: observed()["settings"]["overviewZoom"] == 0.5 and abs(front_height() - 400) <= 1)
    assert ipc("setting", "overviewZoom=9") == "0.75" and ipc("setting", "overviewZoom=0") == "0.2"
    ctrl_keys("0")
    wait_for(lambda: observed()["settings"]["overviewZoom"] == 0.5 and abs(front_height() - 400) <= 1)
    settled_page("overview")
    wait_for(lambda: not observed()["dockShown"])
    pin_file.with_name("omaview.json").unlink(missing_ok=True)
    assert layout["workspaces"]["y"] + layout["workspaces"]["h"] <= layout["search"]["y"]
    assert 0 < 800 - layout["search"]["y"] - layout["search"]["h"] <= 40, "Search sits at the bottom edge"
    assert not observed()["dockShown"]
    assert layout["close"] is None and observed()["gridSlots"] == []
    click(layout["allApps"])
    settled_page("apps")
    apps = controls()
    assert apps["workspaces"] is None and apps["allApps"] is None and apps["search"]["y"] < 100
    tiles = observed()["gridSlots"]
    assert min(t["y"] for t in tiles) >= apps["search"]["y"] + apps["search"]["h"]
    dock = observed()
    dock_top = min(d["y"] for d in dock["dockSlots"])
    assert 560 < max(t["y"] + t["h"] for t in tiles) <= dock_top, "The grid must fill the page down to the dock"
    assert dock["dockShown"] and dock["dockRadius"] == dock["dockHeight"] / 2
    assert dock["theme"]["dockBackgroundAlpha"] == .09
    click(apps["close"])
    settled_page("overview")
    wait_for(lambda: controls() == layout and observed()["opened"])
    click(layout["search"])
    settled_page("apps")
    assert not observed()["touchKeyboard"], "A mouse click must not summon the on-screen keyboard"
    run("wtype", "zzz")
    wait_for(lambda: observed()["filter"] == "zzz")
    for page in ("apps", "overview"):
        run("wtype", "-k", "Escape")
        settled_page(page)
        assert observed()["filter"] == "" and observed()["opened"]
    print("PASS: large overview, bottom search bar, All apps page and its close button", flush=True)

    test_app = "omaview-dock-two"
    run("wtype", "-k", "Tab")
    settled_page("apps")
    slot = next(d for d in pinned_slots() if d["key"] == test_app)
    click(slot, 273)
    wait_for(lambda: observed()["appMenu"]["appId"] == test_app)
    assert pinned_order() == reordered, "Right-click must not immediately change pins"
    assert [a["label"] for a in observed()["appMenu"]["actions"]] == ["Unpin from dock", "Change icon…"]
    run("wtype", "-k", "Escape")
    wait_for(lambda: not observed()["appMenu"]["appId"] and observed()["opened"])
    click(slot, 273)
    menu_action("pin")
    wait_for(lambda: test_app not in pinned_order())

    run("wtype", "-k", "Tab")
    settled_page("overview")
    run("wtype", "Omaview Dock two")
    wait_for(lambda: len(observed()["gridSlots"]) == 1)
    tile = observed()["gridSlots"][0]
    assert tile["appId"] == test_app
    click(tile, 273)
    assert [a["label"] for a in observed()["appMenu"]["actions"]] == ["Pin to dock", "Hide app", "Change icon…"]
    assert test_app not in pinned_order()
    # Clicking outside dismisses without activating the tile or closing the overview.
    click({"x": 1, "y": 1, "w": 1, "h": 1})
    assert observed()["opened"] and not observed()["appMenu"]["appId"]
    click(tile, 273)
    menu_action("pin")
    reordered = [app for app in reordered if app != test_app] + [test_app]
    wait_for(lambda: pinned_order() == reordered)
    click(tile, 273)
    menu_action("hide")
    hidden_file = pin_file.with_name("omaview-hidden.json")
    wait_for(lambda: json.loads(hidden_file.read_text()) == [test_app])
    assert observed()["rows"] == [], "Hidden apps must be excluded from normal search"
    assert test_app in pinned_order(), "Hiding a launcher tile must preserve dock pins"
    run("wtype", "-k", "Escape")
    assert observed()["page"] == "overview", "Clearing a typed search returns to the workspaces"
    run("wtype", "-k", "Tab")
    wait_for(lambda: observed()["page"] == "apps")
    assert observed()["rows"][-1]["label"] == "Hidden"
    assert all(r["appId"] != test_app for r in observed()["rows"])
    # Keyboard navigation reaches the final tile even when the grid must scroll.
    pointer_move(1, 1)
    for direction in ("Down", "Right"):
        for _ in range(len(observed()["rows"])):
            run("wtype", "-k", direction)
    wait_for(lambda: any(t["itemId"] == "__omaview_hidden" for t in observed()["gridSlots"]))
    time.sleep(.3)  # Let keyboard scrolling settle before clicking.
    hidden_tile = next(t for t in observed()["gridSlots"] if t["itemId"] == "__omaview_hidden")
    click(hidden_tile)
    wait_for(lambda: observed()["activeMenu"] == "__omaview_hidden")
    assert [r["appId"] for r in observed()["rows"]] == [test_app]
    click(observed()["gridSlots"][0], 273)
    assert [a["label"] for a in observed()["appMenu"]["actions"]] == ["Unhide app"]
    run("wtype", "-k", "Escape")
    assert observed()["activeMenu"] == "__omaview_hidden"
    print("PASS: launcher/dock context menus, dismissal, explicit pin actions, hiding, search exclusion, and Hidden submenu", flush=True)

    # Change icon: the overview closes for the file chooser portal, the system
    # entry is cloned into the user's applications directory with the chosen
    # image, and reset removes the clone again.
    icon_file = base / "icon.png"
    portal_log = base / "portal.log"
    portal_ready = base / "portal.ready"
    (base / "fake-portal.py").write_text(FAKE_PORTAL)
    processes.append(subprocess.Popen(["python3", str(base / "fake-portal.py"), str(portal_log), str(portal_ready),
                                       icon_file.as_uri()], env=env))
    wait_for(portal_ready.exists)
    icon_file.write_bytes(bytes.fromhex(
        "89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d4944415478"
        "9c63f8cfc0f01f000501020017cb3b1b0000000049454e44ae426082"))
    local_foot = Path.home() / ".local/share/applications/foot.desktop"
    system_foot = Path("/usr/share/applications/foot.desktop")
    assert system_foot.is_file() and not local_foot.exists()
    run("wtype", "-k", "Escape")  # Back out of the Hidden submenu to the root grid.
    wait_for(lambda: observed()["activeMenu"] == "root" and observed()["opened"])
    run("wtype", "foot")
    wait_for(lambda: any(t["appId"] == "foot" for t in observed()["gridSlots"]))
    click(next(t for t in observed()["gridSlots"] if t["appId"] == "foot"), 273)
    wait_for(lambda: observed()["appMenu"]["appId"] == "foot")
    menu_action("icon")
    wait_for(lambda: not observed()["opened"])
    wait_for(lambda: local_foot.is_file() and "Icon=" + str(icon_file) in local_foot.read_text())
    cloned = local_foot.read_text()
    assert "X-Omaview-Icon-Original=" in cloned
    assert cloned.count("[Desktop Entry]") == 1 and cloned.endswith("\n")
    request = json.loads(portal_log.read_text().splitlines()[-1])
    assert request["title"] == "Icon for Foot" and request["folder"] == ""
    assert [1, "image/png"] in request["filters"][0][1] and [1, "image/svg+xml"] in request["filters"][0][1]
    wait_for(lambda: observed()["iconPick"] == "" and "foot" in observed()["iconOverrides"])
    run("wtype", "-M", "logo", "-k", "space", "-m", "logo")
    wait_for(lambda: observed()["opened"] and observed()["activeMenu"] == "root")
    wait_for(lambda: any(r["appId"] == "foot" and r["appIcon"] == str(icon_file) for r in observed()["rows"]))
    run("wtype", "foot")
    wait_for(lambda: any(t["appId"] == "foot" for t in observed()["gridSlots"]))
    click(next(t for t in observed()["gridSlots"] if t["appId"] == "foot"), 273)
    wait_for(lambda: observed()["appMenu"]["appId"] == "foot")
    assert [a["label"] for a in observed()["appMenu"]["actions"]] == ["Pin to dock", "Hide app", "Change icon…", "Reset icon"]
    menu_action("resetIcon")
    wait_for(lambda: not local_foot.exists())
    wait_for(lambda: "foot" not in observed()["iconOverrides"])
    wait_for(lambda: any(r["appId"] == "foot" and r["appIcon"] != str(icon_file) for r in observed()["rows"]))
    run("wtype", "-k", "Escape")
    print("PASS: change icon clones a system entry with the chosen image and reset removes the clone", flush=True)

    # Desktop dock: a Top layer on every screen that reserves its height, with
    # the overview's dock growing out of it on open.
    settings_file = pin_file.with_name("omaview.json")

    def saved_settings():
        # The shell writes omaview.json shortly after a change, so it can be
        # missing or mid-replace when polled.
        try:
            return json.loads(settings_file.read_text())
        except (FileNotFoundError, json.JSONDecodeError):
            return None
    assert ipc("desktopDock", "") == "off" and not observed()["desktopDocks"]
    assert ipc("desktopDock", "on") == "on"
    wait_for(lambda: saved_settings() == {"desktopDock": True})
    wait_for(lambda: observed()["desktopDocks"] and all(d["visible"] for d in observed()["desktopDocks"]))

    def dock_layer():
        for monitor in json.loads(run("hyprctl", "-j", "layers")).values():
            for layers in monitor["levels"].values():
                for layer in layers:
                    if layer["namespace"] == "omarchy-omaview-dock":
                        return layer
        return None
    wait_for(lambda: dock_layer() is not None)
    layer = dock_layer()
    desktop = observed()["desktopDocks"][0]
    assert desktop["exclusiveZone"] > 0 and layer["h"] > desktop["exclusiveZone"]
    assert [s["key"] for s in desktop["slots"]] == [d["key"] for d in observed()["dock"]]
    shell("hide", "turbinebmw.omaview")
    wait_for(lambda: not observed()["opened"])
    # The desktop dock keeps running windows current while the overview is closed.
    target = next(d for d in observed()["dock"] if d["windows"] and not any(w["focused"] for w in d["windows"]))
    address = min(target["windows"], key=lambda w: w["focusOrder"])["address"]
    slot = next(s for s in observed()["desktopDocks"][0]["slots"] if s["key"] == target["key"])
    click({"x": layer["x"] + slot["x"], "y": layer["y"] + slot["y"], "w": slot["w"], "h": slot["h"]})
    wait_for(lambda: compositor()["activewindow"].get("address") == address)
    assert not observed()["opened"]
    print("PASS: desktop dock reserves space, mirrors the overview dock, and focuses apps while the overview is closed", flush=True)

    # Right-clicking the desktop dock's padding opens a settings panel that
    # stays open while its switches and − / + steppers change omaview.json.
    def desktop_menu():
        return observed()["desktopDocks"][0]["menu"]

    def press_in_dock(point, button=272):
        here = dock_layer()
        click({"x": here["x"] + point["x"] - 1, "y": here["y"] + point["y"] - 1, "w": 2, "h": 2}, button)

    def padding_point():
        first = observed()["desktopDocks"][0]["slots"][0]
        return {"x": first["x"] - 3, "y": first["y"] + first["h"] / 2}

    def menu_press(label, part):
        menu = desktop_menu()
        index = next(i for i, row in enumerate(menu["actions"]) if row["label"] == label)
        press_in_dock(menu["rows"][index][part])

    def row_value(label):
        return next(row.get("value") for row in desktop_menu()["actions"] if row["label"] == label)

    press_in_dock(padding_point(), 273)
    wait_for(lambda: desktop_menu()["source"] == "desktopBackground")
    assert [a["label"] for a in desktop_menu()["actions"]] == ["Position", "Visibility", "Border",
                                                                "Background", "Opacity", "Icon size", "Margin",
                                                                "Spacing", "Padding", "Reset to defaults"]
    assert row_value("Position") == "bottom" and row_value("Visibility") == "always"
    assert row_value("Margin") == "14" and row_value("Icon size") == "35" and row_value("Opacity") == "85%"
    menu_press("Margin", "inc")
    wait_for(lambda: observed()["settings"]["desktopDockMargin"] == 16 and row_value("Margin") == "16")
    menu_press("Icon size", "dec")
    wait_for(lambda: observed()["settings"]["desktopDockIconSize"] == 33 and row_value("Icon size") == "33")
    menu_press("Opacity", "dec")
    wait_for(lambda: observed()["settings"]["dockOpacity"] == 0.8 and row_value("Opacity") == "80%")
    menu_press("Background", "inc")
    wait_for(lambda: observed()["settings"]["dockBackground"] == "bar")
    menu_press("Border", "row")
    wait_for(lambda: observed()["settings"]["desktopDockBorder"] is False)
    assert desktop_menu()["source"] == "desktopBackground"
    wait_for(lambda: saved_settings() == {
        "desktopDock": True, "desktopDockMargin": 16, "desktopDockIconSize": 33, "dockOpacity": 0.8,
        "dockBackground": "bar", "desktopDockBorder": False})
    # Stepping through "off" keeps the panel, so the dock can be turned on again.
    menu_press("Visibility", "dec")
    wait_for(lambda: observed()["settings"]["desktopDock"] is False and row_value("Visibility") == "off")
    menu_press("Visibility", "inc")
    wait_for(lambda: observed()["settings"]["desktopDock"] is True and row_value("Visibility") == "always")
    menu_press("Reset to defaults", "row")
    wait_for(lambda: saved_settings() == {"desktopDock": True})
    wait_for(lambda: row_value("Margin") == "14" and desktop_menu()["source"] == "desktopBackground")
    press_in_dock(padding_point())
    wait_for(lambda: not desktop_menu()["source"])
    print("PASS: the desktop dock's settings panel stays open, steps each value in place and resets to defaults", flush=True)

    # Desktop dock hover labels stay at a normal font size and do not shrink
    # with the dock's scale.
    def hover_first_slot():
        here = dock_layer()
        first = observed()["desktopDocks"][0]["slots"][0]
        pointer_move(here["x"] + first["x"] + first["w"] / 2, here["y"] + first["y"] + first["h"] / 2)
        wait_for(lambda: observed()["desktopDocks"][0]["tooltip"] is not None
                 and observed()["desktopDocks"][0]["tooltip"]["key"] == first["key"])
        return observed()["desktopDocks"][0]["tooltip"]

    tip_default = hover_first_slot()
    assert tip_default["fontSize"] >= 12, tip_default
    assert ipc("setting", "desktopDockIconSize=18") == "18"
    wait_for(lambda: observed()["desktopDocks"][0]["slots"][0]["w"] < desktop["slots"][0]["w"] * 0.7)
    pointer_move(640, 200)
    wait_for(lambda: observed()["desktopDocks"][0]["tooltip"] is None)
    tip_small = hover_first_slot()
    assert abs(tip_small["w"] - tip_default["w"]) < 1 and abs(tip_small["h"] - tip_default["h"]) < 1, (tip_default, tip_small)
    assert tip_small["y"] + tip_small["h"] < observed()["desktopDocks"][0]["slots"][0]["y"], tip_small
    assert ipc("setting", "desktopDockIconSize=35") == "35"
    wait_for(lambda: abs(observed()["desktopDocks"][0]["slots"][0]["w"] - desktop["slots"][0]["w"]) < 1)
    print("PASS: desktop dock hover tooltips stay at normal font size regardless of dock scale", flush=True)

    # Ported Omarchy dock behaviors: edge positions, auto-hide visibility modes,
    # minimized window restoration, and running app context menu (New window / Quit).
    assert ipc("setting", "desktopDockPosition=left") == '"left"'
    wait_for(lambda: observed()["desktopDocks"][0]["position"] == "left" and dock_layer()["w"] < dock_layer()["h"])
    left_slots = observed()["desktopDocks"][0]["slots"]
    assert left_slots[1]["y"] > left_slots[0]["y"], "Vertical dock slots must stack top to bottom"
    assert ipc("setting", "desktopDockPosition=bottom") == '"bottom"'
    wait_for(lambda: observed()["desktopDocks"][0]["position"] == "bottom" and dock_layer()["w"] > dock_layer()["h"])

    # Visibility: "intellihide" tucks while a window overlaps the dock, with
    # exclusiveZone 0, reveals on edge hover, and stays out when nothing does.
    pointer_move(640, 200)
    assert ipc("setting", "desktopDockVisibility=intellihide") == '"intellihide"'
    wait_for(lambda: observed()["desktopDocks"][0]["exclusiveZone"] == 0 and observed()["desktopDocks"][0]["tucked"])
    # Touch the bottom screen edge to reveal the tucked dock.
    pointer_move(640, 799)
    wait_for(lambda: observed()["desktopDocks"][0]["revealed"] and not observed()["desktopDocks"][0]["tucked"])
    pointer_move(640, 200)
    wait_for(lambda: observed()["desktopDocks"][0]["tucked"])
    # Switch to an empty workspace: "intellihide" comes out; "autohide" tucks.
    run("hyprctl", "dispatch", "hl.dsp.focus({ workspace = '9' })")
    wait_for(lambda: not observed()["desktopDocks"][0]["autohide"] and not observed()["desktopDocks"][0]["tucked"])
    # A floating window hides the dock only while it reaches into its place.
    floater = next(w["address"] for d in observed()["dock"] if d["appId"] == "omaview-dock-launch" for w in d["windows"])
    home = next(c["workspace"]["id"] for c in compositor()["clients"] if c["address"] == floater)
    sel = f"window = 'address:{floater}'"
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = '9', {sel} }})")
    wait_for(lambda: observed()["desktopDocks"][0]["overlapped"] and observed()["desktopDocks"][0]["tucked"])
    run("hyprctl", "dispatch", f"hl.dsp.window.float({{ action = 'enable', {sel} }})")
    run("hyprctl", "dispatch", f"hl.dsp.window.resize({{ x = 300, y = 200, {sel} }})")
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ x = 100, y = 100, {sel} }})")
    wait_for(lambda: not observed()["desktopDocks"][0]["overlapped"] and not observed()["desktopDocks"][0]["tucked"])
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ x = 500, y = 590, {sel} }})")
    wait_for(lambda: observed()["desktopDocks"][0]["overlapped"] and observed()["desktopDocks"][0]["tucked"])
    # On a special workspace it counts only while that workspace is shown.
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = 'special:over', follow = false, {sel} }})")
    wait_for(lambda: not observed()["desktopDocks"][0]["overlapped"])
    run("hyprctl", "dispatch", "hl.dsp.workspace.toggle_special('over')")
    wait_for(lambda: observed()["desktopDocks"][0]["overlapped"] and observed()["desktopDocks"][0]["tucked"])
    run("hyprctl", "dispatch", "hl.dsp.workspace.toggle_special('over')")
    wait_for(lambda: not observed()["desktopDocks"][0]["overlapped"])
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = '9', {sel} }})")
    run("hyprctl", "dispatch", f"hl.dsp.window.float({{ action = 'disable', {sel} }})")
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = '{home}', follow = false, {sel} }})")
    wait_for(lambda: not observed()["desktopDocks"][0]["tucked"])
    # "off" removes the dock and keeps the mode for the next time it is on;
    # the older names still work.
    assert ipc("setting", "desktopDockVisibility=off") == '"off"'
    wait_for(lambda: not observed()["desktopDocks"] and dock_layer() is None)
    assert ipc("desktopDock", "on") == "on" and ipc("setting", "desktopDockVisibility") == '"intellihide"'
    assert ipc("setting", "desktopDockVisibility=first-app") == '"intellihide"'
    wait_for(lambda: observed()["desktopDocks"] and dock_layer() is not None)
    assert ipc("setting", "desktopDockVisibility=hidden") == '"autohide"'
    wait_for(lambda: observed()["desktopDocks"][0]["autohide"] and observed()["desktopDocks"][0]["tucked"])
    assert ipc("setting", "desktopDockVisibility=always") == '"always"'
    wait_for(lambda: observed()["desktopDocks"][0]["exclusiveZone"] > 0 and not observed()["desktopDocks"][0]["tucked"])

    # Minimized window restoration: a window parked on special:minimized stays
    # in the dock and returns to the active workspace when clicked.
    launch_entry = next(d for d in observed()["dock"] if d["appId"] == "omaview-dock-launch" and d["windows"])
    min_addr = launch_entry["windows"][0]["address"]
    run("hyprctl", "dispatch", f"hl.dsp.window.move({{ workspace = 'special:minimized', window = 'address:{min_addr}' }})")
    wait_for(lambda: any(w["address"] == min_addr and w["minimized"]
                         for d in observed()["dock"] if d["appId"] == "omaview-dock-launch" for w in d["windows"]))
    here = dock_layer()
    min_slot = next(s for s in observed()["desktopDocks"][0]["slots"] if s["key"] == "omaview-dock-launch")
    click({"x": here["x"] + min_slot["x"], "y": here["y"] + min_slot["y"], "w": min_slot["w"], "h": min_slot["h"]})
    wait_for(lambda: compositor()["activewindow"].get("address") == min_addr
             and any(c["address"] == min_addr and c["workspace"]["id"] == 9 for c in compositor()["clients"]))

    # Running app right-click menu offers New window and Quit.
    click({"x": here["x"] + min_slot["x"], "y": here["y"] + min_slot["y"], "w": min_slot["w"], "h": min_slot["h"]}, 273)
    wait_for(lambda: desktop_menu()["appId"] == "omaview-dock-launch")
    running_labels = [a["label"] for a in desktop_menu()["actions"]]
    assert "New window" in running_labels and "Quit" in running_labels, running_labels
    menu_press("Quit", "row")
    wait_for(lambda: not any(c["address"] == min_addr for c in compositor()["clients"]))
    run("hyprctl", "dispatch", "hl.dsp.focus({ workspace = '1' })")
    wait_for(lambda: next(m for m in compositor()["monitors"] if m["focused"])["activeWorkspace"]["id"] == 1)
    print("PASS: dock positions, auto-hide visibility, minimized restore, and running app Quit/New window actions work", flush=True)

    # Sample the actual desktop. The test wallpaper symlink supplies preview
    # images, but there may be no wallpaper daemon behind a gap in the layout.
    sample_x, sample_y = 20, 420
    behind_color = screenshot_pixel(sample_x, sample_y)
    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["panelVisible"])
    assert not observed()["dockShown"], "The desktop dock must not bring the overview's dock up"
    # Margin, icon size, border and colors come from omaview.json and apply live.
    assert ipc("setting", "desktopDockMargin") == "14" and ipc("setting", "desktopDockIconSize") == "35"
    assert ipc("setting", "desktopDockMargin=30") == "30" and ipc("setting", "desktopDockIconSize=50") == "50"
    assert ipc("setting", "desktopDockBorder=off") == "false" and ipc("setting", "dockBackground=app") == '"app"'
    assert ipc("setting", "dockOpacity=2") == "1" and ipc("setting", "bogus=1").startswith("unknown")
    wait_for(lambda: observed()["desktopDocks"][0]["exclusiveZone"] > desktop["exclusiveZone"] + 16)
    wait_for(lambda: observed()["desktopDocks"][0]["slots"][0]["w"] > desktop["slots"][0]["w"] * 1.3)
    # Spacing and padding are shared by both docks and scale with the desktop dock.
    assert ipc("setting", "dockSpacing") == "6" and ipc("setting", "dockPadding") == "10"
    sized = observed()["desktopDocks"][0]

    def gap(dock):
        return dock["slots"][1]["x"] - dock["slots"][0]["x"]
    assert ipc("setting", "dockSpacing=20") == "20" and ipc("setting", "dockPadding=-5") == "0"
    wait_for(lambda: gap(observed()["desktopDocks"][0]) > gap(sized) + 8)
    wait_for(lambda: observed()["desktopDocks"][0]["exclusiveZone"] < sized["exclusiveZone"] - 8)
    wait_for(lambda: (saved_settings() or {}).get("dockPadding") == 0)
    saved = saved_settings()
    assert saved["desktopDockMargin"] == 30 and saved["desktopDockIconSize"] == 50
    assert saved["desktopDockBorder"] is False and saved["dockBackground"] == "app" and saved["dockOpacity"] == 1
    assert saved["dockSpacing"] == 20 and saved["dockPadding"] == 0
    assert observed()["settings"] == {"overviewBackground": "transparent", "overviewZoom": 0.5, "overviewOpacity": 0.65,
                                      "desktopDock": True, "desktopDockPosition": "bottom",
                                      "desktopDockVisibility": "always", "desktopDockMargin": 30,
                                      "desktopDockIconSize": 50, "desktopDockBorder": False, "dockBackground": "app",
                                      "dockOpacity": 1, "dockSpacing": 20, "dockPadding": 0}
    assert ipc("setting", "dockBackground=bogus") == '"theme"'
    # Let that write land first, or it replaces the file written below.
    wait_for(lambda: (saved_settings() or {}).get("dockBackground") == "theme")
    settings_file.write_text(json.dumps({"desktopDock": True}) + "\n")
    wait_for(lambda: observed()["settings"]["desktopDockMargin"] == 14 and observed()["settings"]["desktopDockIconSize"] == 35)
    print("PASS: dock margin, icon size, spacing, padding, border and background settings apply live and persist", flush=True)

    # Right-clicking empty overview space opens a stay-open background panel
    # (transparent/solid + opacity + reset), and transparent mode lets the
    # underlying pixels show through instead of drawing an opaque wallpaper blur.
    def overview_menu():
        return observed()["appMenu"]

    def overview_menu_press(label, part):
        menu = overview_menu()
        index = next(i for i, row in enumerate(menu["actions"]) if row["label"] == label)
        pt = menu["rows"][index][part]
        click({"x": pt["x"] - 1, "y": pt["y"] - 1, "w": 2, "h": 2})

    def overview_row(label):
        return next(row for row in overview_menu()["actions"] if row["label"] == label)

    solid_color = bytes.fromhex("101315")

    click({"x": 19, "y": 549, "w": 2, "h": 2}, 273)
    wait_for(lambda: overview_menu()["source"] == "overviewBackground")
    assert [a["label"] for a in overview_menu()["actions"]] == ["Size", "Background", "Opacity", "Reset to defaults"]
    assert overview_row("Size")["value"] == "50%"
    assert overview_row("Background")["value"] == "transparent" and overview_row("Opacity")["value"] == "65%"
    overview_menu_press("Opacity", "dec")
    wait_for(lambda: observed()["settings"]["overviewOpacity"] == 0.6 and overview_row("Opacity")["value"] == "60%")
    assert ipc("setting", "overviewOpacity=0") == "0"
    wait_for(lambda: observed()["theme"]["overviewBackgroundAlpha"] == 0)
    time.sleep(.15)
    transparent = screenshot_pixel(sample_x, sample_y)
    assert close_color(transparent, behind_color), (transparent.hex(), behind_color.hex())
    overview_menu_press("Background", "inc")
    wait_for(lambda: observed()["settings"]["overviewBackground"] == "solid"
             and observed()["theme"]["dockBackgroundAlpha"] == .09
             and observed()["theme"]["desktopDockBackgroundAlpha"] == 1
             and overview_row("Background")["value"] == "solid"
             and overview_row("Opacity")["value"] == "solid"
             and not overview_row("Opacity")["canDec"] and not overview_row("Opacity")["canInc"])
    time.sleep(.15)
    assert close_color(screenshot_pixel(sample_x, sample_y), solid_color), "Solid overview background must be opaque theme color"
    wait_for(lambda: saved_settings() == {"desktopDock": True, "overviewOpacity": 0, "overviewBackground": "solid"})
    overview_menu_press("Background", "inc")
    wait_for(lambda: observed()["settings"]["overviewBackground"] == "auto"
             and overview_row("Background")["value"] == "auto"
             and observed()["theme"]["solidBackground"] == observed()["theme"]["powerSaver"])
    auto_solid = observed()["theme"]["powerSaver"]
    assert observed()["theme"]["overviewBackgroundAlpha"] == (1 if auto_solid else 0)
    assert observed()["theme"]["dockBackgroundAlpha"] == .09
    assert observed()["theme"]["desktopDockBackgroundAlpha"] == (1 if auto_solid else 0.85)
    overview_menu_press("Reset to defaults", "row")
    wait_for(lambda: observed()["settings"]["overviewBackground"] == "transparent"
             and observed()["settings"]["overviewOpacity"] == 0.65
             and observed()["theme"]["dockBackgroundAlpha"] == .09
             and observed()["theme"]["desktopDockBackgroundAlpha"] == 0.85
             and overview_menu()["source"] == "overviewBackground")
    wait_for(lambda: saved_settings() == {"desktopDock": True})
    run("wtype", "-k", "Escape")
    wait_for(lambda: not overview_menu()["source"] and observed()["opened"])
    assert ipc("setting", "overviewBackground=bogus") == '"transparent"'
    assert ipc("setting", "overviewOpacity=2") == "1"
    wait_for(lambda: (saved_settings() or {}).get("overviewOpacity") == 1)
    settings_file.write_text(json.dumps({"desktopDock": True}) + "\n")
    wait_for(lambda: observed()["settings"]["overviewOpacity"] == 0.65)
    print("PASS: overview background toggles between transparent and solid with live opacity, pixels, and reset", flush=True)
    assert ipc("desktopDock", "off") == "off"
    wait_for(lambda: not observed()["desktopDocks"] and dock_layer() is None)
    wait_for(lambda: saved_settings() == {"desktopDock": False})
    print("PASS: the overview opens without a dock; the desktop dock setting toggles off again", flush=True)

    # Restart only this test shell to prove the saved order is loaded from disk.
    shell_process.terminate()
    shell_process.wait(timeout=5)
    shell_process = subprocess.Popen(shell_command, env=env, stdout=shell_log, stderr=shell_log)
    processes.append(shell_process)
    wait_for(lambda: subprocess.run(["omarchy-shell", "shell", "ping"], env=env,
              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0, timeout=15)
    # Disable the stock dock so pointer checks against Omaview's desktop dock
    # at the bottom edge are not intercepted by a second Top-layer dock.
    shell("setPluginEnabled", "omarchy.dock", "false")
    wait_for(plugin_loaded, timeout=15)
    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["opened"] and observed()["nativeReady"] and pinned_order() == reordered)
    assert observed()["hiddenApps"] == [test_app]
    run("wtype", "Omaview Dock two")
    assert observed()["rows"] == []
    run("wtype", "-k", "Escape")
    run("wtype", "-k", "Tab")
    pointer_move(1, 1)
    for direction in ("Down", "Right"):
        for _ in range(len(observed()["rows"])):
            run("wtype", "-k", direction)
    wait_for(lambda: any(t["itemId"] == "__omaview_hidden" for t in observed()["gridSlots"]))
    time.sleep(.3)  # Let keyboard scrolling settle before clicking.
    hidden_tile = next(t for t in observed()["gridSlots"] if t["itemId"] == "__omaview_hidden")
    click(hidden_tile)
    wait_for(lambda: observed()["activeMenu"] == "__omaview_hidden")
    click(observed()["gridSlots"][0], 273)
    # Enter activates the context menu rather than launching the hidden app.
    run("wtype", "-k", "Return")
    wait_for(lambda: observed()["hiddenApps"] == [] and observed()["rows"] == [])
    wait_for(lambda: json.loads(hidden_file.read_text()) == [])
    assert observed()["opened"]
    run("wtype", "-k", "Escape")
    run("wtype", "Omaview Dock two")
    wait_for(lambda: [r["appId"] for r in observed()["rows"]] == [test_app])
    run("wtype", "-k", "Escape")
    assert observed()["page"] == "apps", "All apps stays up when its search is cleared"
    run("wtype", "-k", "Tab")
    wait_for(lambda: observed()["page"] == "overview" and observed()["controls"]["allApps"])
    time.sleep(.3)
    print("PASS: hidden apps survive shell restart; Unhide restores launcher and search without launching", flush=True)
    run("wtype", "-k", "Tab")
    settled_page("apps")
    running_slot = next(d for d in pinned_slots() if d["key"] == "omaview-dock-launch")
    pointer_move(*center(running_slot))
    pointer_button("down")
    pointer_move(center(running_slot)[0] + 1, center(running_slot)[1])
    pointer_button("up")
    wait_for(lambda: not observed()["opened"])
    assert json.loads(pin_file.read_text()) == reordered
    print("PASS: pin order survives shell restart; a small pointer movement still behaves as a normal click", flush=True)

    # A runtime change made while the overview is closed is refreshed on open.
    run("hyprctl", "eval", 'hl.config({decoration={rounding=24}})')
    shell("summon", "turbinebmw.omaview", '{"layout":"strip"}')
    wait_for(lambda: observed()["opened"] and observed()["nativeReady"] and observed()["rounding"] == 24)
    assert all(abs(w["radius"] - 24 * w["scale"]) < .001 for w in observed()["wallpapers"])
    assert all(p["radius"] > 0 for p in observed()["previews"])
    shell("hide", "turbinebmw.omaview")
    print("PASS: strip previews use the same rounding and pick up runtime changes on reopen", flush=True)

    # Overflowing docks shrink proportionally so neither the overview dock nor
    # the desktop dock exceeds 85% of the monitor along its main axis.
    crowd_pins = []
    for i in range(26):
        app_id = f"omaview-crowd-{i:02d}"
        crowd_pins.append(app_id)
        (applications / f"{app_id}.desktop").write_text(
            f"[Desktop Entry]\nType=Application\nName=Omaview Crowd {i:02d}\n"
            f"Exec=foot -a {app_id} sleep 600\nIcon=utilities-terminal\nTerminal=false\n")
    pin_file.write_text(json.dumps(crowd_pins) + "\n")
    settings_file.write_text(json.dumps({"desktopDock": True}) + "\n")
    shell_process.terminate()
    shell_process.wait(timeout=5)
    shell_process = subprocess.Popen(shell_command, env=env, stdout=shell_log, stderr=shell_log)
    processes.append(shell_process)
    wait_for(lambda: subprocess.run(["omarchy-shell", "shell", "ping"], env=env,
              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0, timeout=15)
    shell("setPluginEnabled", "omarchy.dock", "false")
    wait_for(plugin_loaded, timeout=15)
    monitor_info = compositor()["monitors"][0]
    max_w = monitor_info["width"] * 0.85
    max_h = monitor_info["height"] * 0.85
    wait_for(lambda: observed()["desktopDocks"] and len(observed()["desktopDocks"][0]["slots"]) >= 26
             and observed()["desktopDocks"][0]["fitScale"] < 1
             and ((observed()["desktopDocks"][0]["slots"][-1]["x"] + observed()["desktopDocks"][0]["slots"][-1]["w"])
                  - observed()["desktopDocks"][0]["slots"][0]["x"]) <= observed()["desktopDocks"][0]["width"] + 0.5)
    crowded_desktop = observed()["desktopDocks"][0]
    assert crowded_desktop["width"] <= max_w + 0.5, (crowded_desktop["width"], max_w)
    shell("summon", "turbinebmw.omaview", "{}")
    wait_for(lambda: observed()["opened"] and observed()["panelVisible"] and len(observed()["dockSlots"]) >= 26
             and observed()["dockFitScale"] < 1
             and ((observed()["dockSlots"][-1]["x"] + observed()["dockSlots"][-1]["w"])
                  - observed()["dockSlots"][0]["x"]) <= observed()["dockWidth"] + 0.5)
    crowded_overview = observed()
    assert crowded_overview["dockWidth"] <= max_w + 0.5, (crowded_overview["dockWidth"], max_w)
    shell("hide", "turbinebmw.omaview")
    assert ipc("setting", "desktopDockPosition=left") == '"left"'
    wait_for(lambda: observed()["desktopDocks"][0]["position"] == "left" and observed()["desktopDocks"][0]["fitScale"] < 1
             and ((observed()["desktopDocks"][0]["slots"][-1]["y"] + observed()["desktopDocks"][0]["slots"][-1]["h"])
                  - observed()["desktopDocks"][0]["slots"][0]["y"]) <= observed()["desktopDocks"][0]["height"] + 0.5)
    crowded_vertical = observed()["desktopDocks"][0]
    assert crowded_vertical["height"] <= max_h + 0.5, (crowded_vertical["height"], max_h)
    print("PASS: crowded overview and desktop docks shrink to stay within 85% of the monitor", flush=True)
except Exception:
    for name in ("shell.log", "hyprland.log"):
        path = base / name
        if path.exists():
            print(name + ":\n" + path.read_text()[-6000:])
    raise
finally:
    if "pointer" in locals():
        pointer.close()
    for process in reversed(processes):
        process.terminate()
    for process in processes:
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
    server.terminate()
    try:
        server.wait(timeout=10)
    except subprocess.TimeoutExpired:
        server.kill()
        server.wait()
    work.cleanup()
