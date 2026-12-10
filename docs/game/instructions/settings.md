# Saved settings

`src/main.lua` persists UI options with the standard executor filesystem API:
`writefile`, `readfile`, optional `isfile` / `makefolder` (each guarded with
`type(...) == "function"` and `pcall`), JSON via `HttpService:JSONEncode` / `JSONDecode`.

- Path: `nm2/settings.json` (`Settings.path`); if writing there fails, the bot retries the
  flat `nm2_settings.json` (`Settings.fallbackPath`).
- `isfile` is optional. When the executor does not expose it, the read itself is the existence
  check (`pcall(readfile, path)`), so executors with only `readfile`/`writefile` still work.
- Folder `nm2` is created with `makefolder` when the executor exposes it.
- `Settings.load()` reads the file once; missing file or bad JSON falls back to defaults.
- `Settings.persist()` writes only when the encoded JSON differs from the last written text
  (`Settings.lastJson`), and writes **only registered keys**: leftovers from older builds are
  dropped from the file instead of lingering as if they were still saved.

## Architecture: typed registry

Every saved option is one `Settings.define(key, spec)` entry in the "Saved options" block,
placed after the runtime modules and before the UI:

```lua
Settings.define("instantMove", {
    kind = "bool", default = Config.instantMove,
    apply = function(value) Config.instantMove = value end,
})
```

- `kind` — `bool`, `number` (`min`, `max`, optional `round`) or `names` (array of resource
  names). `Settings.normalize` is the single validation point.
- `default` — used when the file has no entry, or the stored value is unusable.
  For `names`, `"all"` means the whole current option list, `"none"` an empty list.
- `apply` — restore hook. `Settings.restore()` runs every hook once in the bootstrap block
  before the UI exists, so no option needs its own `if saved...` block.

The UI never touches the file: it calls `Settings.read(key)` for the widget default and
`Settings.write(key, value)` in the callback (write normalizes, stores, persists and applies).
Adding an option is one registry line, one `read`, one `write`.

Selections are special because widgets work with indexes while the catalogue order is not
stable across sessions:

- `Settings.selection(key, legacyKey, names)` returns the index list for a widget;
  `Settings.bindSelection(key, names, widget)` registers the widget and
  `Settings.flushSelections()` (a 0.5 s job on the shared scheduler) stores the current
  names. The job is separate from the 3 s stats readout: a failing stat cannot stop the
  options from being saved.
- The Venyx UI has no multi-select widget, so `Ui.selection(names, indexes)` builds one as a
  toggle per entry and exposes `getSelected()` / `setSelected()`, the interface `Ores`,
  `Sell` and `Settings.bindSelection` already use.
- Names that no longer exist are dropped. If a saved list has entries but none matches, the
  option default wins (`all` for ores, `none` for the sell list). An intentionally empty list
  stays empty.
- Older files with index arrays (`ores`, `sellSelected`) are still read once: they are clamped
  to the current list size and used only when the name keys are absent.
- `Ores.names()` and `Sell.names()` sort by price and then by name, so ties do not reorder the
  catalogue between sessions.

## Saved keys

| Key | Kind | UI control | Restore hook |
|---|---|---|---|
| `mode` | number (1..2) | Category dropdown | — |
| `farmEnabled` | bool | Main → Mode → Enabled | — (started explicitly by `Ui.create` when the flag is true) |
| `instantMove` | bool | Instant move (movement method: tween ⇄ teleport) | `Config.instantMove` |
| `tweenSpeed` | number (20..400) | Tween speed slider | `Config.tweenSpeed` |
| `oreNames` | names (`all`) | Farm ores selection | — |
| `sellEnabled` | bool | Auto sell Enabled | `Sell.enabled` |
| `sellNames` | names (`none`) | Resources to sell selection, three UI sections (Ores, Mushrooms, Smelted) | — |
| `forgeEnabled` | bool | Forge → Service on surface | `Forge.enabled` |
| `forgeOres` | names (`none`) | Forge → Ores to smelt selection | — |
| `forgeFuels` | names (`none`) | Forge → Fuel selection | — |
| `verboseLogs` | bool | Verbose logs | `Log.enabled` |
| `logsWindow` | bool | Debug → Logs → Logs window (show/hide) | — (applied by `LogView.create`; the toggle calls `LogView.setEnabled`) |
| `antiAfk` | bool | Session → Anti AFK | `AntiAfk.set` |
| `instantMine` | bool | Mining → Instant mine | `Config.instantMine` |
| `collectDrops` | bool | Mining → Collect drops | `Config.collectDrops` |
| `multiMine` | bool | Mining → Multi mine → Mine 5 blocks (3x3) | `Multi.setEnabled` |
| `autoRejoin` | bool | Auto rejoin → Session → Auto rejoin | `Rejoin.set` |
| `autoloadEnabled` | bool | Auto load → Autoload | `AutoLoad.set` |
| `autoloadSlot` | number (1..3) | Auto load → Save slot dropdown | `AutoLoad.slot` |

Not saved on purpose: `Disable 3D render` (`noRender`). It is a per-session switch that
starts off on every execution. The Farm/Mushrooms `Enabled` toggle is saved as `farmEnabled`
and restored at the end of `Ui.create`: Venyx dropdowns do not fire their callback when the
label is restored, so `Modes.select` and `Modes.enable` are called directly with the saved
`mode` index.

## Disable 3D render

Debug → Logs → `Disable 3D render` calls
`RunService:Set3dRenderingEnabled(not state)` inside `pcall`. With the toggle on the call is
`RunService:Set3dRenderingEnabled(false)`. Not persisted: 3D rendering is always on at startup.

While the toggle is on, `RenderCover.set(true)` shows `PlayerGui.NM2_RenderCover`: a black
full-screen `Frame` (`IgnoreGuiInset`, `Size = UDim2.fromScale(1, 1)`) with `DisplayOrder` and
`ZIndex` at max int (2147483647), so it draws above every other ScreenGui. The frame is not
`Active`, so clicks still reach the bot UI underneath and the toggle can be turned back off.
Turning the toggle off hides the cover (`Enabled = false`); the ScreenGui is created once and
reused.

## Logs window

Debug → Logs → `Logs window` (`logsWindow`, default on) shows or hides the whole log
window. Hiding sets `ScreenGui.Enabled = false` and skips `LogView.render`, so a hidden
panel costs no text layout; re-enabling re-renders `Log.lines` immediately.

The window is a second Venyx window (`Ui.load().new("nm2 logs")`) built before the main
window. Each `Ui.load()` execution has its own `utility` keybind table, so the second
window cannot reset or double-fire the main window's menu keybind. The library's tab
column is hidden; the body is a `ScrollingFrame` with a `TextLabel` that auto-scrolls to
the newest of the `Log.maxLines = 12` lines.

- Titlebar `-`/`+` button collapses the body to `UI_TITLE` (38 px), like the main window.
- Mouse drag is the library's `DraggingEnabled`; touch drag is `Ui.enableTouchDrag`
  (drag origin in offsets, same translation as the main window on mobile).
- The window starts bottom-left above the hotbar and keeps its dragged position for the
  session (position is not saved).

## Anti AFK

Session → `Anti AFK` section (`antiAfk`, default on).

- On: `AntiAfk.bind()` drops the client's `Idled` handlers (when `getconnections` is
  available), re-runs the drop 3 s later, and keeps the `Idled` + 240 s timer presses.
- Off: `AntiAfk.press` returns immediately and the timer skips; no synthetic input is
  sent. The `Idled` handlers already removed by `silence` stay removed — an executor
  cannot restore them, so turning the option off does not re-arm the game's own idle
  disconnect. See `anti-afk.md`.

## Auto rejoin

Auto rejoin is on the Session page → `Auto rejoin` section (`autoRejoin`). Independent of
the Farm Enabled toggle.

- The watcher waits up to `Config.rejoinAttachTries = 60` s for
  `CoreGui.RobloxPromptGui`, then takes `promptOverlay` (or `WaitForChild` up to 10 s).
- `promptOverlay.ChildAdded` filters `ErrorPrompt`; the prompt may already exist when the
  toggle is turned on, so an existing `ErrorPrompt` is checked once as well.
- On a hit, `Rejoin.leave` logs `auto rejoin: <reason>, teleporting to place <id>` and starts
  the classic retry loop: `TeleportService:Teleport(game.PlaceId)` every
  `Config.rejoinDelay = 2` s while the option stays on. `Rejoin.teleport` falls back to
  `TeleportService:TeleportAsync(game.PlaceId, { LocalPlayer })` when `Teleport` errors.
- `Rejoin.busy` makes sure one prompt starts one loop; turning the option off stops the loop
  after the current delay.
- If `CoreGui`/`RobloxPromptGui`/`promptOverlay` is missing, the watcher logs a warning and
  clears `Rejoin.attached`, so toggling the option again re-arms it.
- `autoRejoin = true` is applied by `Settings.restore()` before the UI is built.

## Autoload

Session page → `Auto load` section → `Autoload` (`autoloadEnabled`) + `Save slot`
(`autoloadSlot`, 1..3). Fires
`ReplicatedStorage.LoadGameEvent(slot)` every `Config.autoloadDelay = 1` s until the player
attribute `FullyLoaded` turns true, at most `Config.autoloadTries = 10` times. Arg format and
the attribute assumptions: `docs/game/instructions/autoload.md`.
