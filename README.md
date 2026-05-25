# Spotlight for Spaces

A fuzzy-search launcher for macOS **Mission Control Spaces**, built on
[Hammerspoon](https://www.hammerspoon.org). Press a hotkey, type part of an app
name, a window title, a **browser tab**, or a label you've assigned — and jump
straight to that Space. Think Spotlight / `cmd-T`, but for your desktops.

```
┌─ Jump to space… ──────────────────────────────┐
│ pull request                                  │
├────────────────────────────────────────────────┤
│ → Space 3                                      │
│   Space 3 · Google Chrome, Code               │
└────────────────────────────────────────────────┘
```

Here `pull request` matched a **background** Chrome tab. Each row shows a Space's
apps and *active* window titles; background-tab text is searched but not shown —
so you won't always see *why* a Space matched.

## Why this exists

The obvious way to list what's on each Space —
`hs.spaces.windowsForSpace()` then `hs.window.get(id)` per window — **beach-balls
Hammerspoon**. Each `hs.window.get()` runs a full Accessibility enumeration
(~1.5s on a busy machine), so a few dozen windows takes *minutes*.

This tool instead reads the **CoreGraphics window list** once, via a tiny
compiled Swift helper: every window on every Space, with its owning app and
title, in **~0.1s**, with no Accessibility scan. Window→Space mapping comes from
`hs.spaces.windowsForSpace()`; navigation uses `hs.spaces.gotoSpace()`.

## Features

- **`⌘⇧Space`** — fuzzy chooser over all Spaces; `Enter` jumps.
- Search matches **app names**, **window titles** (Chrome active tab,
  terminal/tmux titles, editor file names…), your **custom labels**, and
  **Chrome background tabs** (every open tab's title, pinned to the right Space).
- **`⌘⇧R`** — name the current Space · **`⌘⇧U`** — clear the name.
- Labels **persist across reboots** via an app-fingerprint fallback (Space IDs
  rotate on logout; the sorted bundle-IDs of the apps on a Space don't).
- Fast and Accessibility-light; degrades gracefully if optional pieces are missing.

## Requirements

- macOS 13+ (developed on 14.4 Sonoma)
- **Hammerspoon** — `brew install --cask hammerspoon`
- **Xcode Command Line Tools** (`xcode-select --install`) to compile the helper.
  Without it the chooser still loads and jumps, but search is limited to your
  custom labels — **app, title, and tab search all rely on the helper**.

## Install

1. Install and launch Hammerspoon, then grant it **Accessibility**
   (System Settings → Privacy & Security → Accessibility). Hotkeys need this.
2. Put `init.lua` at `~/.hammerspoon/init.lua`.
   *(Already have an init.lua? See [Use as a module](#use-as-a-module).)*
3. Hammerspoon menu-bar icon → **Reload Config**. You should see a
   "Space Jumper loaded" alert.

On first load it writes and compiles a small Swift helper to
`~/.hammerspoon/bin/winlist` automatically — no manual build step.

### Use as a module

If you already maintain an `~/.hammerspoon/init.lua`, save this file as
`~/.hammerspoon/space_jumper.lua` instead and add to your config:

```lua
require("space_jumper")
```

## Permissions

| Permission | Unlocks | Without it |
|---|---|---|
| **Accessibility** (required) | Hammerspoon hotkeys | nothing works |
| **Screen Recording** (optional) | searching by **window title** | falls back to app-name + label search |
| **Automation → Chrome** (optional) | searching Chrome **background tabs** | only the active-tab title is searched |

> Screen Recording here only reads window **titles** (`kCGWindowName`) — it never
> captures pixels and never lights the recording indicator. Grant it to
> **Hammerspoon** (System Settings → Privacy & Security → Screen Recording),
> then reload; the helper inherits Hammerspoon's grant.
>
> The Automation prompt appears once, the first time the chooser queries Chrome.

## Hotkeys

| Keys | Action |
|---|---|
| `⌘⇧Space` | Open the Space chooser |
| `⌘⇧R` | Name the current Space |
| `⌘⇧U` | Clear the current Space's name |

Rebind them at the top of `init.lua` (the `HOTKEY_*` tables).

## Configuration

At the top of `init.lua`:

- `DEBUG` — set `true` to append a trace to `~/.hammerspoon/spacejumper.log`.
- `USE_KEYSTROKE_NAV` — fall back to synthesizing `ctrl-<n>` instead of
  `gotoSpace` (needs System Settings → Keyboard → Keyboard Shortcuts →
  Mission Control → "Switch to Desktop N" enabled; works for Spaces 1–9).
- `SEARCH_BROWSER_TABS` — set `false` to skip the Chrome background-tab query
  (and its Automation prompt); active-tab titles are still searchable.

From the command line (requires the Hammerspoon CLI, `hs`):

```bash
hs -c "spaceJumper.selftest()"       # "helperOK=true, N spaces, built in 0.14s"
hs -c 'spaceJumper.find("github")'   # which Space(s) match a query
hs -c "spaceJumper.rebuildHelper()"  # force-recompile the Swift helper
```

## How it works

```
hotkey ⌘⇧Space
   └─ buildChoices()
        ├─ winlist (Swift)  →  CG window list: {id, pid, layer, app, title}  (~0.1s, all Spaces)
        ├─ hs.application.runningApplications()  →  filter to regular GUI apps (kind == 1)
        ├─ hs.spaces.windowsForSpace(id)  →  which window IDs are on each Space
        ├─ Chrome AppleScript  →  every tab; pinned to a Space by matching the
        │                         window's active-tab title to its CG title
        └─ hs.settings  →  your saved labels (by Space ID, with app-fingerprint fallback)
   └─ hs.chooser  (custom queryChangedCallback filters a hidden search blob:
                   app names + window titles + tab titles + label)
   └─ on Enter → hs.spaces.gotoSpace(spaceID)
```

A subtlety worth knowing: macOS truncates long titles in the CG list as
`<head>…<tail>`, so the Chrome active-title join is **prefix+suffix**, not exact.

The Swift helper source is `bin/winlist.swift`. It's also **embedded inside
`init.lua`** so the config is self-contained — `init.lua` writes it out and
compiles it on load, recompiling only when the source changes. The standalone
copy here is just for readability.

## Caveats

- **Background-tab search is Chrome-only** for now (via Chrome's AppleScript
  dictionary). Other browsers and **deep terminal scrollback** aren't covered —
  those need extra layers not included here.
- A non-Chrome window's title is its **frontmost** content only.
- An **empty** Space (no app windows) has no fingerprint, so a label on it only
  lasts the current session.
- Multi-display setups list Spaces per display.

## Troubleshooting

- **First reload must be from the menu bar.** The `hs` CLI only works after a
  config that calls `require("hs.ipc")` (this one does) has loaded once.
- **No titles even with Screen Recording on?** Reload Hammerspoon after granting,
  then `hs -c "spaceJumper.rebuildHelper()"`.
- **Background tabs not matching?** Make sure you approved the Hammerspoon→Chrome
  Automation prompt (System Settings → Privacy & Security → Automation).
- **Helper won't compile?** Check `xcode-select -p`; install CLT with
  `xcode-select --install`. The chooser still works (app-name search) without it.
- **Trace a hang:** set `DEBUG = true`, reload, reproduce, read
  `~/.hammerspoon/spacejumper.log` — the last line is the step that stalled.

## License

MIT — see [LICENSE](LICENSE).
