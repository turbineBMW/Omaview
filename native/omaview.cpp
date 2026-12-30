#include <hyprland/src/plugins/PluginAPI.hpp>
#include <hyprland/src/desktop/state/FocusState.hpp>
#include <hyprland/src/desktop/state/LayerState.hpp>
#include <hyprland/src/desktop/state/WindowState.hpp>
#include <hyprland/src/desktop/view/LayerSurface.hpp>
#include <hyprland/src/desktop/view/window/Window.hpp>
#include <hyprland/src/managers/input/InputManager.hpp>
#include <hyprland/src/managers/SessionLockManager.hpp>
#include <hyprland/src/managers/SeatManager.hpp>
#include <hyprland/src/ipc/s1/S1.hpp>
#include <hyprland/src/ipc/s2/S2.hpp>
#include <hyprland/src/managers/screenshare/ScreenshareManager.hpp>
#include <hyprland/src/output/Monitor.hpp>
#include <hyprland/src/state/MonitorState.hpp>

#include <hyprland/src/protocols/LayerShell.hpp>

#include <algorithm>
#include <cstdint>
#include <format>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace {
constexpr auto NAMESPACE = "omarchy-omaview";
std::vector<CHyprSignalListener> listeners;
std::unordered_map<MONITORID, CHyprSignalListener> captureListeners;

struct SWindowGeometry {
    // Identities to compare, never dereferenced: either may be gone by the next frame.
    const void* window    = nullptr;
    const void* workspace = nullptr;
    int         x = 0, y = 0, w = 0, h = 0;

    bool        operator==(const SWindowGeometry&) const = default;
    static bool sameWindow(const SWindowGeometry& a, const SWindowGeometry& b) {
        return a.window == b.window && a.workspace == b.workspace;
    }
};
// Hyprland cuts event data off at 1024 bytes, which would leave invalid JSON.
constexpr size_t MAX_RECTS = 1000;
std::vector<SWindowGeometry> geometry, lastGeometry;
bool                         geometryKnown = false;

PHLLS overview() {
    for (const auto& layer : Desktop::layerState()->layers()) {
        // Only the nonexclusive overview participates. Other shell panels and
        // secure surfaces keep Hyprland's normal focus policy.
        const auto layerSurface = layer->m_layerSurface.lock();
        if (layer->mapped() && layer->m_namespace == NAMESPACE && layerSurface &&
            layerSurface->m_current.keyboardInteractivity == ZWLR_LAYER_SURFACE_V1_KEYBOARD_INTERACTIVITY_ON_DEMAND)
            return layer;
    }
    return nullptr;
}

void routeKeyboard() {
    if (g_pSessionLockManager->isSessionLocked() || !g_pInputManager->m_exclusiveKeyboardLSes.empty() || g_pSeatManager->m_seatGrab)
        return;
    const auto layer = overview();
    if (!layer)
        return;

    // A layer can receive keyboard input without changing the active WINDOW.
    // This runs before Hyprland processes binds. A bind is still dispatched by
    // Hyprland against its real active window; unbound typing reaches QML.
    if (const auto wlSurface = layer->wlSurface())
        Desktop::focusState()->rawSurfaceFocus(wlSurface->resource());
}

void copyOverviewFrames(PHLMONITOR monitor) {
    const auto layer = overview();
    if (!layer || layer->m_monitor != monitor || g_pSessionLockManager->isSessionLocked())
        return;
    const auto layerSurface = layer->m_layerSurface.lock();
    const auto surface = layerSurface ? layerSurface->m_surface.lock() : nullptr;
    if (!surface)
        return;

    // Hyprland 0.57.2 skips window capture when the real window is outside
    // its monitor. Its export renderer already supports those windows.
    // Complete only Omaview's pending offscreen captures at the same output
    // commit stage as the normal manager. copy() retains all permission,
    // no-screen-share, buffer, lifetime and in-flight checks.
    // These private SDK members require -fno-access-control; no hooks or
    // changes to window geometry or the compositor's capture policy are used.
    const auto& mgr = Screenshare::mgr();
    if (!mgr)
        return;
    const auto pending = mgr->m_pendingFrames;
    // Hyprland 0.57 owns frames and sessions through CUniquePointer, so their
    // weak refs can't be lock()ed (hyprutils asserts and aborts the
    // compositor). Use the weak refs directly; expired() also skips objects
    // that are mid-destruction.
    for (const auto& frame : pending) {
        if (frame.expired() || !frame->m_shared || frame->done())
            continue;
        const auto& session = frame->m_session;
        if (session.expired() || session->m_type != Screenshare::SHARE_WINDOW || session->monitor() != monitor || session->m_client != surface->client())
            continue;
        const auto window = session->m_window.lock();
        if (!window || window->isHidden())
            continue;
        if (!window->geometricBox(Desktop::View::IGeometric::GEOMETRIC_CURRENT).intersection({monitor->m_position, monitor->m_size}).empty())
            continue;
        frame->copy();
    }
}

void watchMonitor(PHLMONITOR monitor) {
    captureListeners[monitor->m_id] = monitor->m_events.commit.listen([weak = PHLMONITORREF{monitor}]() {
        if (const auto monitor = weak.lock())
            copyOverviewFrames(monitor);
    });
}

// IPC has no geometry event. Observe compositor layout output, never user
// actions. Match the goal coordinates exported by `hyprctl clients`.
void geometryChanged(PHLMONITOR monitor) {
    const auto layer = overview();
    if (!layer) {
        lastGeometry.clear();
        geometryKnown = false;
        return;
    }
    // Every output renders on its own; one comparison per overview frame is enough.
    if (layer->m_monitor != monitor)
        return;

    geometry.clear();
    for (const auto& window : Desktop::windowState()->windows()) {
        if (!window->mapped() || window->isHidden())
            continue;
        const auto pos = window->position(Desktop::View::IGeometric::GEOMETRIC_GOAL);
        const auto size = window->size(Desktop::View::IGeometric::GEOMETRIC_GOAL);
        geometry.push_back({window.get(), window->m_workspace.get(), static_cast<int>(pos.x), static_cast<int>(pos.y),
                            static_cast<int>(size.x), static_cast<int>(size.y)});
    }

    // Changed rectangles only describe the windows the shell already knows, in
    // the workspaces it knows them on. Anything else needs a full snapshot, as
    // does the first frame: windows may have moved since the shell's query.
    bool        snapshot = !geometryKnown || !std::ranges::equal(geometry, lastGeometry, SWindowGeometry::sameWindow);
    std::string rects;
    for (size_t i = 0; !snapshot && i < geometry.size(); ++i) {
        const auto& now = geometry[i];
        if (now == lastGeometry[i])
            continue;
        rects += std::format("{}[\"0x{:x}\",{},{},{},{}]", rects.empty() ? "" : ",", reinterpret_cast<uintptr_t>(now.window), now.x, now.y, now.w, now.h);
        snapshot = rects.size() > MAX_RECTS;
    }
    if (!snapshot && rects.empty())
        return;

    std::swap(geometry, lastGeometry);
    geometryKnown = true;
    if (const auto& s2 = IPC::Socket2::sock())
        s2->postEvent({"omaview", snapshot ? "geometry" : "rects:[" + rects + "]"});
}
}

APICALL EXPORT std::string PLUGIN_API_VERSION() { return HYPRLAND_API_VERSION; }

APICALL EXPORT PLUGIN_DESCRIPTION_INFO PLUGIN_INIT(HANDLE handle) {
    if (std::string_view(__hyprland_api_get_hash()) != __hyprland_api_get_client_hash())
        throw std::runtime_error("Omaview: installed headers do not match the running Hyprland ABI");

    // Read the standard IPC serializers in one compositor turn, so window,
    // workspace and focus data cannot come from different actions.
    if (!HyprlandAPI::registerHyprCtlCommand(handle, {"omaview-state", IPC::Socket1::COMMAND_MATCH_EXACT,
        [](const IPC::Socket1::SRequest&) -> IPC::Socket1::SResponse {
            const auto& s1 = IPC::Socket1::sock();
            return "{\"clients\":" + s1->invoke("j/clients")
                 + ",\"monitors\":" + s1->invoke("j/monitors")
                 + ",\"workspaces\":" + s1->invoke("j/workspaces")
                 + ",\"activewindow\":" + s1->invoke("j/activewindow") + "}";
        }}))
        throw std::runtime_error("Omaview: could not register state command");

    listeners.emplace_back(Event::bus()->m_events.input.keyboard.key.listen(
        [](const IKeyboard::SKeyEvent&, Event::SCallbackInfo&) { routeKeyboard(); }));
    // Restore the layer's keyboard surface as part of the native focus
    // notification. Waiting for the next key would put that key in the
    // wl_keyboard.enter held-key list, causing Qt to miss its first press.
    listeners.emplace_back(Event::bus()->m_events.window.active.listen(
        [](PHLWINDOW, Desktop::eFocusReason) { routeKeyboard(); }));
    listeners.emplace_back(Event::bus()->m_events.render.pre.listen(
        [](PHLMONITOR monitor) { geometryChanged(monitor); }));
    for (const auto& monitor : State::monitorState()->monitors())
        watchMonitor(monitor);
    listeners.emplace_back(Event::bus()->m_events.monitor.added.listen(
        [](PHLMONITOR monitor) { watchMonitor(monitor); }));
    listeners.emplace_back(Event::bus()->m_events.monitor.removed.listen(
        [](PHLMONITOR monitor) { captureListeners.erase(monitor->m_id); }));

    return {"omaview", "Native focus, geometry and overview captures for the Omaview shell", "turbinebmw", "1.2.0"};
}

APICALL EXPORT void PLUGIN_EXIT() {
    listeners.clear();
    captureListeners.clear();
    lastGeometry.clear();
    if (const auto& s2 = IPC::Socket2::sock())
        s2->postEvent({"omaview", "unloaded"});
}
