-- ~/.hammerspoon/init.lua
-- Spotlight-style space jumper for macOS (native Mission Control Spaces).
--
-- Hotkeys (rebind in CONFIG below):
--   cmd+shift+space  -> fuzzy-search chooser; Enter jumps to the selected space
--   cmd+shift+r      -> name the current space
--   cmd+shift+u      -> clear the current space's name
--
-- Search matches the custom name, the apps on each space, window titles, and
-- Chrome background tabs (e.g. type "foxglove" to find the space running it).
--
-- WHY THE SWIFT HELPER:
--   hs.spaces.windowsForSpace() returns CG window IDs but no app info, and
--   resolving them via hs.window.get() is pathologically slow (a full
--   Accessibility enumeration per call -> minutes for a few dozen windows,
--   which beach-balls Hammerspoon). Instead we read the CoreGraphics window
--   list once via a tiny compiled helper (~0.1s, all spaces, no Accessibility)
--   and map window IDs -> owning app. The helper is written + compiled
--   automatically on load. If no Swift toolchain is present, the chooser still
--   works with custom names; it just won't list/search apps.

require("hs.ipc") -- enables the `hs` command-line tool (reloads, scripting)

local M = {}

-- ============================================================
-- CONFIG
-- ============================================================
local DEBUG = false -- true -> append a trace to spacejumper.log

-- Navigation: hs.spaces.gotoSpace works on this setup. If it ever stops
-- working, set this true to navigate by synthesizing ctrl+<n> instead. That
-- requires System Settings -> Keyboard -> Keyboard Shortcuts -> Mission
-- Control -> "Switch to Desktop N" to be enabled, and only works for 1-9.
local USE_KEYSTROKE_NAV = false

-- Also search Chrome *background* tabs (not just the active tab in the title).
-- Uses Chrome's AppleScript dictionary; triggers a one-time Hammerspoon->Chrome
-- Automation prompt. Set false to skip it (active-tab titles still searchable).
local SEARCH_BROWSER_TABS = true

local HOTKEY_CHOOSER = { mods = {"cmd", "shift"}, key = "space" }
local HOTKEY_RENAME  = { mods = {"cmd", "shift"}, key = "r"     }
local HOTKEY_CLEAR   = { mods = {"cmd", "shift"}, key = "u"     }

local SETTINGS_KEY = "spaceJumper.names"

-- ============================================================
-- PATHS
-- ============================================================
local HOME       = os.getenv("HOME")
local HS_DIR     = HOME .. "/.hammerspoon"
local BIN_DIR    = HS_DIR .. "/bin"
local HELPER_SRC = BIN_DIR .. "/winlist.swift"
local HELPER_BIN = BIN_DIR .. "/winlist"
local LOGFILE    = HS_DIR .. "/spacejumper.log"

-- ============================================================
-- DEBUG LOG (no-op unless DEBUG)
-- ============================================================
local function dbg(fmt, ...)
  if not DEBUG then return end
  local msg = (select("#", ...) > 0) and string.format(fmt, ...) or fmt
  local f = io.open(LOGFILE, "a")
  if f then f:write(string.format("%.4f  %s\n", hs.timer.secondsSinceEpoch(), msg)); f:close() end
end

-- ============================================================
-- CG WINDOW-LIST HELPER (auto-written, auto-compiled)
-- ============================================================
local WINLIST_SWIFT = [==[
// winlist.swift — dump every on-screen window across all Spaces using the
// CoreGraphics window list (no Accessibility, no Space switching, ~instant).
// Output: one TSV line per window:
//   <windowNumber>\t<ownerPID>\t<layer>\t<ownerName>\t<windowTitle>
// Layer 0 == normal app windows; menubar/Dock/wallpaper/etc. use other layers.
// The <windowTitle> column is only populated when this binary (or its
// responsible parent, Hammerspoon) has Screen Recording permission; otherwise
// it is empty and the chooser falls back to app-name search only.
//   `winlist --request`  triggers the one-time Screen Recording prompt.
import CoreGraphics
import Foundation

if CommandLine.arguments.contains("--request") {
    let granted = CGRequestScreenCaptureAccess()
    print("screen_recording_granted=\(granted)")
    exit(0)
}

func clean(_ s: String) -> String {
    return s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
}

let opts: CGWindowListOption = [.optionAll]
guard let infoList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
    exit(0)
}
var out = ""
for info in infoList {
    let number = info[kCGWindowNumber as String] as? Int ?? -1
    let pid = info[kCGWindowOwnerPID as String] as? Int ?? -1
    let layer = info[kCGWindowLayer as String] as? Int ?? 999
    let owner = clean(info[kCGWindowOwnerName as String] as? String ?? "")
    let title = clean(info[kCGWindowName as String] as? String ?? "")
    out += "\(number)\t\(pid)\t\(layer)\t\(owner)\t\(title)\n"
}
FileHandle.standardOutput.write(out.data(using: .utf8)!)
]==]

local function fileMtime(p)
  local a = hs.fs.attributes(p)
  return a and a.modification or nil
end

local function writeIfDifferent(path, content)
  local f = io.open(path, "r")
  local cur = f and f:read("*a")
  if f then f:close() end
  if cur == content then return end
  local w = io.open(path, "w")
  if w then w:write(content); w:close() end
end

local helperOK = false

-- Writes the helper source and (re)compiles if the binary is missing/stale.
local function ensureHelper()
  hs.fs.mkdir(BIN_DIR) -- harmless if it already exists
  writeIfDifferent(HELPER_SRC, WINLIST_SWIFT)

  local binM, srcM = fileMtime(HELPER_BIN), fileMtime(HELPER_SRC)
  local needBuild = (not binM) or (srcM and binM and srcM > binM)
  if needBuild then
    dbg("ensureHelper: compiling %s", HELPER_BIN)
    local out, ok = hs.execute("/usr/bin/swiftc -O " .. HELPER_SRC .. " -o " .. HELPER_BIN .. " 2>&1")
    if not ok then
      hs.printf("[SpaceJumper] helper compile failed (app search disabled): %s", out or "?")
    end
  end

  helperOK = (fileMtime(HELPER_BIN) ~= nil)
  return helperOK
end

-- ============================================================
-- WINDOW / APP RESOLUTION  (no hs.window — fast, cross-space)
-- ============================================================

-- winMap: cgWindowNumber -> { pid, layer, owner }
-- meta:   pid -> { kind, bid }    (kind == 1 means a regular GUI/dock app)
local function loadWinContext()
  local winMap = {}
  if helperOK then
    local ph = io.popen(HELPER_BIN .. " 2>/dev/null")
    if ph then
      for line in ph:lines() do
        local num, pid, layer, owner, title =
          line:match("^(%-?%d+)\t(%-?%d+)\t(%-?%d+)\t([^\t]*)\t(.*)$")
        if num then
          winMap[tonumber(num)] =
            { pid = tonumber(pid), layer = tonumber(layer), owner = owner, title = title }
        end
      end
      ph:close()
    end
  end

  local meta = {}
  for _, app in ipairs(hs.application.runningApplications()) do
    local pid = app:pid()
    if pid then meta[pid] = { kind = app:kind(), bid = app:bundleID() } end
  end

  return winMap, meta
end

-- Resolve the regular-app windows on one space.
-- Returns { appNames, bundleIDs, titles } (each sorted/unique). `titles` is
-- only populated when Screen Recording permission is granted; otherwise empty.
local function resolveSpaceApps(spaceID, winMap, meta)
  local names, bids, titles = {}, {}, {}
  local seenN, seenB, seenT = {}, {}, {}
  local ok, wins = pcall(hs.spaces.windowsForSpace, spaceID)
  if ok and wins then
    for _, wid in ipairs(wins) do
      local w = winMap[wid]
      local m = w and meta[w.pid]
      if w and w.layer == 0 and w.owner ~= "" and m and m.kind == 1 then
        if not seenN[w.owner] then seenN[w.owner] = true; names[#names + 1] = w.owner end
        if m.bid and not seenB[m.bid] then seenB[m.bid] = true; bids[#bids + 1] = m.bid end
        if w.title and w.title ~= "" and not seenT[w.title] then
          seenT[w.title] = true; titles[#titles + 1] = w.title
        end
      end
    end
  end
  table.sort(names)
  table.sort(bids)
  table.sort(titles)
  return { appNames = names, bundleIDs = bids, titles = titles }
end

-- ============================================================
-- PERSISTENCE
-- Space IDs rotate across logout/reboot. We key names off both the space ID
-- (fast path for the current session) and a stable fingerprint: the sorted
-- bundle IDs of the regular apps on the space. Imperfect (an empty space has
-- no fingerprint; two identical workspaces collide) but resilient in practice.
-- ============================================================
local function loadNames()
  return hs.settings.get(SETTINGS_KEY) or { byID = {}, byFingerprint = {} }
end

local function saveNames(t)
  hs.settings.set(SETTINGS_KEY, t)
end

local function fingerprintOf(info)
  if #info.bundleIDs == 0 then return nil end
  return table.concat(info.bundleIDs, "|")
end

local function nameForSpace(spaceID, info, names)
  local byID = names.byID[tostring(spaceID)]
  if byID then return byID end

  local fp = fingerprintOf(info)
  if fp and names.byFingerprint[fp] then
    local n = names.byFingerprint[fp]
    names.byID[tostring(spaceID)] = n -- rehydrate ID mapping for this session
    saveNames(names)
    return n
  end
  return nil
end

local function setNameForSpace(spaceID, info, name, names)
  names.byID[tostring(spaceID)] = name
  local fp = fingerprintOf(info)
  if fp then names.byFingerprint[fp] = name end
  saveNames(names)
end

local function clearNameForSpace(spaceID, info, names)
  names.byID[tostring(spaceID)] = nil
  local fp = fingerprintOf(info)
  if fp then names.byFingerprint[fp] = nil end
  saveNames(names)
end

-- ============================================================
-- BROWSER TABS (optional — search Chrome's background tabs)
-- A Chrome window's CG title is only its *active* tab. To search background
-- tabs we ask Chrome (AppleScript) for every tab, then pin each window to its
-- Space by matching the window's ACTIVE-tab title to the CG title we already
-- have per Space. macOS truncates long CG titles as "<head>…<tail>", so the
-- match is prefix+suffix, not exact.
-- ============================================================
local ELLIPSIS = "\u{2026}"

local function cgTitleMatches(cgTitle, fullTitle)
  if cgTitle == fullTitle then return true end
  local i = cgTitle:find(ELLIPSIS, 1, true)
  if not i then return false end
  local head = cgTitle:sub(1, i - 1)
  local tail = cgTitle:sub(i + #ELLIPSIS)
  return fullTitle:sub(1, #head) == head and (#tail == 0 or fullTitle:sub(-#tail) == tail)
end

-- Every Chrome window's active title + all tab titles. {} if Chrome isn't running.
local function queryChromeTabs()
  if not hs.application.get("Google Chrome") then return {} end
  local ok, result = hs.osascript.applescript([[
    tell application "Google Chrome"
      set out to ""
      repeat with w in windows
        set out to out & "<<WIN>>" & (title of active tab of w) & linefeed
        repeat with t in tabs of w
          set out to out & (title of t) & linefeed
        end repeat
      end repeat
      return out
    end tell
  ]])
  if not ok or type(result) ~= "string" then return {} end
  local windows, cur = {}, nil
  for line in (result .. "\n"):gmatch("(.-)\n") do
    local active = line:match("^<<WIN>>(.*)$")
    if active then
      cur = { active = active, titles = {} }
      windows[#windows + 1] = cur
    elseif cur and line ~= "" then
      cur.titles[#cur.titles + 1] = line
    end
  end
  return windows
end

-- ============================================================
-- CHOOSER
-- ============================================================
-- Each choice carries a hidden lowercased `search` blob (custom name + apps +
-- window titles + background tab titles); the visible subText stays concise.
local function buildChoices()
  dbg("buildChoices: start")
  local names = loadNames()
  local winMap, meta = loadWinContext()
  local currentID = hs.spaces.focusedSpace()

  -- Pass 1: per-Space apps + frontmost titles; record Chrome active titles.
  local spaces, hasChrome = {}, false
  for _screenUUID, spaceIDs in pairs(hs.spaces.allSpaces()) do
    for i, spaceID in ipairs(spaceIDs) do
      local info = resolveSpaceApps(spaceID, winMap, meta)
      local entry = { spaceID = spaceID, i = i, info = info, chromeActive = {}, tabs = {} }
      local ok, wins = pcall(hs.spaces.windowsForSpace, spaceID)
      if ok and wins then
        for _, wid in ipairs(wins) do
          local w = winMap[wid]
          if w and w.layer == 0 and w.owner == "Google Chrome" and w.title ~= "" then
            entry.chromeActive[#entry.chromeActive + 1] = w.title
            hasChrome = true
          end
        end
      end
      spaces[#spaces + 1] = entry
    end
  end

  -- Pass 2: attach Chrome background-tab titles to the matching Space.
  if SEARCH_BROWSER_TABS and hasChrome then
    for _, win in ipairs(queryChromeTabs()) do
      for _, entry in ipairs(spaces) do
        local matched = false
        for _, cg in ipairs(entry.chromeActive) do
          if cgTitleMatches(cg, win.active) then matched = true break end
        end
        if matched then
          for _, t in ipairs(win.titles) do entry.tabs[#entry.tabs + 1] = t end
          break
        end
      end
    end
  end

  -- Build choices: concise subText, hidden search blob.
  local choices = {}
  for _, e in ipairs(spaces) do
    local info = e.info
    local customName = nameForSpace(e.spaceID, info, names)
    local appsBlurb = #info.appNames > 0 and table.concat(info.appNames, ", ") or "(empty)"
    local titleBlurb = #info.titles > 0 and ("  ·  " .. table.concat(info.titles, "  |  ")) or ""
    local isCurrent = (e.spaceID == currentID) and "   ●  current" or ""

    local searchParts = { customName or "", appsBlurb }
    for _, t in ipairs(info.titles) do searchParts[#searchParts + 1] = t end
    for _, t in ipairs(e.tabs) do searchParts[#searchParts + 1] = t end

    choices[#choices + 1] = {
      text = customName or ("Space " .. e.i),
      subText = string.format("Space %d  ·  %s%s%s", e.i, appsBlurb, titleBlurb, isCurrent),
      spaceID = e.spaceID,
      spaceIndex = e.i,
      search = table.concat(searchParts, "  "):lower(),
    }
  end

  dbg("buildChoices: %d choices", #choices)
  return choices
end

-- Multi-word AND substring filter over the hidden `search` blob.
local function filterChoices(master, query)
  query = (query or ""):lower()
  if query:match("^%s*$") then return master end
  local words = {}
  for w in query:gmatch("%S+") do words[#words + 1] = w end
  local out = {}
  for _, c in ipairs(master) do
    local keep = true
    for _, w in ipairs(words) do
      if not c.search:find(w, 1, true) then keep = false break end
    end
    if keep then out[#out + 1] = c end
  end
  return out
end

local function navigateToSpace(choice)
  if not choice or not choice.spaceID then return end
  dbg("navigate -> id=%s index=%s", tostring(choice.spaceID), tostring(choice.spaceIndex))
  if USE_KEYSTROKE_NAV and choice.spaceIndex and choice.spaceIndex >= 1 and choice.spaceIndex <= 9 then
    hs.eventtap.keyStroke({"ctrl"}, tostring(choice.spaceIndex), 0)
  else
    hs.spaces.gotoSpace(choice.spaceID)
  end
end

local theChooser = nil
local function showChooser()
  -- Rebuilt each invocation so app/tab lists are always fresh.
  local master = buildChoices()
  theChooser = hs.chooser.new(navigateToSpace)
  theChooser:choices(master)
  -- Custom filtering against the hidden `search` blob (apps + titles + tabs),
  -- so the visible subText stays clean.
  theChooser:queryChangedCallback(function(q)
    theChooser:choices(filterChoices(master, q))
  end)
  theChooser:placeholderText("Jump to space…")
  theChooser:show()
end

-- ============================================================
-- RENAME / CLEAR
-- ============================================================
local function renameCurrent()
  local spaceID = hs.spaces.focusedSpace()
  local winMap, meta = loadWinContext()
  local info = resolveSpaceApps(spaceID, winMap, meta)
  local names = loadNames()
  local current = nameForSpace(spaceID, info, names) or ""

  local button, name = hs.dialog.textPrompt(
    "Name this space",
    "Apps here: " .. (#info.appNames > 0 and table.concat(info.appNames, ", ") or "(none)"),
    current,
    "Save",
    "Cancel"
  )

  if button == "Save" and name and name ~= "" then
    setNameForSpace(spaceID, info, name, names)
    hs.alert.show("Named: " .. name)
  end
end

local function clearCurrent()
  local spaceID = hs.spaces.focusedSpace()
  local winMap, meta = loadWinContext()
  local info = resolveSpaceApps(spaceID, winMap, meta)
  local names = loadNames()
  clearNameForSpace(spaceID, info, names)
  hs.alert.show("Cleared name")
end

-- ============================================================
-- PUBLIC API (also handy from the CLI:  hs -c "spaceJumper.selftest()")
-- ============================================================
spaceJumper = {
  show          = showChooser,
  rename        = renameCurrent,
  clear         = clearCurrent,
  rebuildHelper = function() os.remove(HELPER_BIN); return ensureHelper() end,
  selftest      = function()
    local t0 = hs.timer.secondsSinceEpoch()
    local c = buildChoices()
    return string.format("helperOK=%s, %d spaces, built in %.3fs",
      tostring(helperOK), #c, hs.timer.secondsSinceEpoch() - t0)
  end,
  -- CLI search:  hs -c 'spaceJumper.find("github")'
  find          = function(query)
    local res = filterChoices(buildChoices(), query)
    local out = {}
    for _, c in ipairs(res) do
      out[#out + 1] = string.format("Space %d (%s)", c.spaceIndex, c.text)
    end
    return #out > 0 and table.concat(out, "; ") or "(no match)"
  end,
}
M = spaceJumper

-- ============================================================
-- INIT
-- ============================================================
ensureHelper()

hs.hotkey.bind(HOTKEY_CHOOSER.mods, HOTKEY_CHOOSER.key, showChooser)
hs.hotkey.bind(HOTKEY_RENAME.mods,  HOTKEY_RENAME.key,  renameCurrent)
hs.hotkey.bind(HOTKEY_CLEAR.mods,   HOTKEY_CLEAR.key,   clearCurrent)

hs.alert.show("Space Jumper loaded" .. (helperOK and "" or " (no app search)"))

return M
