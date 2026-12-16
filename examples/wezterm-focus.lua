-- Optional module for the user's WezTerm config directory.
local wezterm = require("wezterm")
local function observe(window, pane, regained)
  if not window:is_focused() then return end
  local key = tostring(window:window_id()) .. "/" .. tostring(pane:pane_id())
  local previous = wezterm.GLOBAL.panebell_focus
  wezterm.GLOBAL.panebell_focus = key
  if not regained and (previous == nil or previous == key) then return end
  local view, index = pane:get_title():match("^([%w_-]+):(%d+):")
  local vars = pane:get_user_vars()
  if view and index and vars.panebell_session == view then
    local base = view:match("^(.-)__mac") or view
    local url = "panebell-console://focused-window?target=" .. base .. ":" .. index
    wezterm.background_child_process({"/bin/sh", "-c",
      '/usr/bin/pgrep -x PaneBell >/dev/null && /usr/bin/open -g "$1"', "panebell", url})
  end
end
wezterm.on("window-focus-changed", function(window, pane) observe(window, pane, true) end)
wezterm.on("update-status", function(window, pane) observe(window, pane, false) end)
return {}
