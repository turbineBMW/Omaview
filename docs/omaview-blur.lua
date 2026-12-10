-- Frosted glass behind Omaview and its desktop dock, the same blur Omarchy's
-- Glassy bar uses (default/hypr/glass.lua). Save as ~/.config/hypr/omaview-blur.lua
-- and add `require("hypr.omaview-blur")` to ~/.config/hypr/hyprland.lua.
require("default.hypr.glass")()

hl.layer_rule({
  match = { namespace = "^omarchy-omaview$" },
  blur = true,
  -- Blur the wallpaper behind the overview rather than windows, so live
  -- windows never show through behind the zoomed-out workspaces.
  xray = true,
})

hl.layer_rule({
  match = { namespace = "^omarchy-omaview-dock$" },
  blur = true,
  -- The dock's layer is wider than the dock to leave room for tooltips and
  -- menus; only the dock's own pixels are blurred, never the clear padding.
  ignore_alpha = 0.3,
  -- Blur the wallpaper behind the dock rather than windows, like a glassy bar.
  xray = true,
})
