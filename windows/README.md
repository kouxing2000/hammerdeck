# Hammerdeck for Windows (preview)

A second host for the same Lua platform. The macOS app is a Swift host embedding
Lua; this is a C# (.NET 10, WinForms) host embedding Lua 5.4 through
[KeraLua](https://github.com/NLua/KeraLua). Feature code under `app/` is shared
and runs unchanged. Only the layer under `native.*` is written twice.

```
app/features/*/lua  ->  registry / ctx  ->  adapter.lua  ->  native.*  ->  OS
        shared              shared            shared         per host
```

The Windows host runs the features listed under [Features](#features). `usage_stats`
(per-app focus time, sessions and active stretches, written to the same daily CSVs as on
macOS in `~/.computer-usage/YYYY-MM/`, plus the desktop widget) is on from the start; the others
wait for their switch in the tray menu.

## Install

Needs the .NET 10 SDK (`winget install Microsoft.DotNet.SDK.10`). From a PowerShell window
opened from the Start menu, in the checkout:

```powershell
powershell -ExecutionPolicy Bypass -File windows/install.ps1
```

It builds the app and puts it, with its own copy of the Lua under `app/`, into
`%LOCALAPPDATA%\Programs\Hammerdeck`, adds a Start menu entry and starts it. The checkout
can then change or move without touching the installed copy. Run it again to update.
`-StartAtLogin` also starts Hammerdeck at sign-in; if that was already on, it moves to the
installed copy. `-Uninstall` removes the app and keeps settings, logs and usage data.
Before updating or uninstalling, move personal files and custom usage data out of the
installation folder because the installer stops when it finds extra files.

## Build, test, run from the checkout

```powershell
dotnet build windows/HammerdeckWin.slnx
dotnet test windows/HammerdeckWin.slnx
windows/src/HammerdeckWin/bin/Debug/net10.0-windows/Hammerdeck.exe
```

The exe finds `app/` by walking up from its own folder, so run it from a checkout,
or pass `--app <dir>` / set `HAMMERDECK_APP_DIR`. It lives in the tray: open the
Settings window (also with a double-click on the icon), switch features on and off,
show/hide the widget, open the usage folder or the logs, use Caps Lock as a modifier,
Start at login, Reload, Quit.

**Start at login** writes a per-user `Run` registry entry for the exe you are
running; `Hammerdeck.exe --start-at-login on|off` does the same without the tray.
If the checkout moves, turn it on again from the new place.

Start it from Explorer, not from a terminal inside a packaged (MSIX) app. A process
started there can be closed when that app updates, and its `%APPDATA%` and registry
writes can land in the app's private copy.

Only one copy runs at a time, installed or not: Quit it first, or run
`Hammerdeck.exe --quit`. A running exe is also locked, so quit before rebuilding.

The shared headless Lua suite also runs on Windows, on the same Lua engine the
host embeds (`io.popen` goes through Git Bash for the suite's `ls`/`find`):

```powershell
windows/tools/LuaRun/bin/Debug/net10.0/LuaRun.exe test/run.lua            # whole suite
windows/tools/LuaRun/bin/Debug/net10.0/LuaRun.exe test/run.lua usage_stats
```

Run it from the repo root.

## Features

| Feature | At first start | Options (`hammerdeck.opt.<id>.<key>`) |
|---|---|---|
| `usage_stats` | on | `dir` ("~/.computer-usage"), `showWidget` (true), `screen` ("primary" or "secondary"), `keepMonths` (0: forever) |
| `break_reminder` | off | `workMin` (25), `idleThresholdMin` (5), `dialogIdleDismissMin` (2) |
| `sleep_schedule` | off | `sleepAt` ("00:30"), `snoozeMin` (15), `hardCapAt` ("01:00"), `weekendShiftMin` (60), `warn1Min` (10), `warn2Min` (5) |
| `bing_daily` | off | `applyTo` ("all" or "primary") |
| `password_generator` | off | `length` (20), `lowercase`, `uppercase`, `digits`, `symbols`, `avoidAmbiguous` (all true) |
| `insert_datetime` | off | `format` ("%m/%d/%Y %I:%M:%S %p", or "custom"), `customFormat` (a strftime pattern) |
| `plain_paste` | off | `mode` ("plainText" or "newlinesToCommas") |

Switch them, and change their options and shortcuts, in the **Settings** window. A change
applies at once: a switch or a choice when you make it, a number, time or text on Enter or
when you leave the field. A value the feature cannot use is not saved, and the reason is
shown below it. The window's own words are English, like the tray menu's; the names of
features and options follow the language of Windows.

It all goes into `%APPDATA%\Hammerdeck\settings.json`, which you can also edit by hand; click
Reload afterwards. Keys that Hammerdeck does not know stay in the file. A file that cannot be
parsed is not used; it is kept as `settings.json.bad`:

```json
{ "hammerdeck.opt.sleep_schedule.sleepAt": "23:45" }
```

`sleep_schedule` puts the PC to sleep every night at `sleepAt`, an hour later on Friday
and Saturday nights. `bing_daily` replaces the desktop picture, and Windows then switches
Windows Spotlight off as the background. Switching `bing_daily` off brings neither back:
choose them again in Settings > Personalization > Background.

### Shortcuts

| Shortcut | Action | Trigger key in `settings.json` |
|---|---|---|
| Ctrl+Alt+Shift+P | copy a new password | `hammerdeck.trigger.password_generator.main` |
| Ctrl+Alt+Shift+D | type the date and time | `hammerdeck.trigger.insert_datetime.main` |
| Ctrl+Shift+V | paste as plain text | `hammerdeck.trigger.plain_paste.main` |
| Ctrl+Alt+Shift+Y | type the clipboard text as keystrokes | `hammerdeck.trigger.plain_paste.type` |

The shared Lua names Mac modifiers. `cmd` is Ctrl here, as in ⌘V and Ctrl+V; together with
`ctrl` it is Shift, so ⌃⌥⌘ is Ctrl+Alt+Shift. `alt` and `shift` stay what they are. The Win
key is not used: input methods act on Ctrl+Win alone (WeChat Input does).

To use other keys, click **Change...** in the Settings window and press them; Esc cancels. A
shortcut needs Ctrl or Alt, or a function key. When another feature has the keys, the window
asks first. A shortcut of two steps is shown there, but set in the file, followed by Reload:

```json
{
  "hammerdeck.trigger.plain_paste.main": "hotkey|cmd,alt|v",
  "hammerdeck.trigger.insert_datetime.main": "chord|cmd,shift|a|d"
}
```

That is Ctrl+Alt+V, and Ctrl+Shift+A followed by D.

- A shortcut works in every program, so it hides what that program does with the same keys:
  Ctrl+Shift+V no longer opens the Markdown preview in VS Code.
- When another program has already registered the combination, the Settings window says so and
  the old shortcut stays. When that program was there first at start, the shortcut does not
  work. The tray menu then shows the feature with "(a shortcut is not working)", and its
  tooltip there names each such shortcut and says why. So does a notification, which Windows
  cuts off when it gets long. The feature's other shortcuts still work. Pick another one, or
  quit that program and click **Try again** in the Settings window.
- When two features want the same combination, the one that has it keeps it, also after a
  restart, and the other is reported in the same way. It gets the shortcut once the first one
  is switched off, or with **Use it here** in the Settings window.
- Text is typed once the shortcut's modifier keys are up, into the window that was in front
  when the action asked for it. If they stay down for a few seconds, nothing is typed and a
  message says so. A long text goes in parts, and typing stops when you switch windows.
- Ctrl+V cannot be the shortcut of `plain_paste`, which has to press Ctrl+V itself. It then
  cleans the clipboard, but shows a message instead of pasting.
- When another program keeps the clipboard busy, or the one that was copied from does not
  respond, the action stops with a message.
- Windows does not let a normal program type into one that runs as administrator. There the
  shortcut shows a message instead. `plain_paste` has cleaned the clipboard by then, so
  Ctrl+V by hand pastes the plain text.
- A generated password is marked so that the clipboard history (Win+V), the cloud clipboard
  and clipboard tools leave it out. `plain_paste` keeps that mark when it cleans such text.

### Caps Lock as Ctrl+Alt+Shift

Off at first; switch it on in the Settings window or the tray menu (`hammerdeck.capsHyper` in
`settings.json`). Hold Caps Lock and press P, and it is Ctrl+Alt+Shift+P: for the shortcuts
above and for those of any other program. Two quick taps are the normal Caps Lock, one tap
does nothing.

A program that runs as administrator keeps its keys to itself. While one is in front, Caps
Lock is the normal one; Ctrl+Alt+Shift+P itself still works there.

## Layout

| macOS | Windows | Role |
|---|---|---|
| `app/hammerdeck.lua` | `windows/lua/boot.lua` | entry script; Windows loads only `WINDOWS_FEATURES` |
| `LuaState.swift` | `src/HammerdeckWin/Bridge/LuaHost.cs` | Lua state, marshaling, callbacks |
| `Native.swift` + `Native+*.swift` | `Bridge/Native.cs` + `Native.*.cs` | the `native` table, one file per domain |
| `CapsHyperTap.swift` | `Platform/CapsKeys.cs` (the rules), `Platform/CapsHook.cs` (`WH_KEYBOARD_LL`) | Caps Lock as a modifier |
| `SettingsView.swift`, `SettingsStore.swift` | `Ui/SettingsForm.cs`, `Platform/ShortcutRecorder.cs` | the Settings window, drawn from `registry.describe()`; what may be entered is decided by `registry.setOption` |
| `UsageWidgetPanel.swift` | `Ui/UsageWidgetForm.cs` | desktop widget, drawn from `snapshot()` data |
| `design/AppIcon.png` | `src/HammerdeckWin/Hammerdeck.ico`, made from it by `tools/make-icon.ps1` | the icon of the app, the tray and the Settings window |
| defaults domain `Hammerdeck` | `%APPDATA%\Hammerdeck\settings.json` | settings (same `hammerdeck.*` keys) |
| `~/Library/Application Support/Hammerdeck/logs` | `%APPDATA%\Hammerdeck\logs` | daily log |

OS access sits behind the interfaces in `Platform/Abstractions.cs`. The tests swap in fakes
there and drive the real feature Lua through the real bridge (`UsageStatsTests.cs`,
`BackgroundFeatureTests.cs`, `TextFeatureTests.cs` and `SettingsWindowTests.cs` in
`tests/HammerdeckWin.Tests/`). `RealInputTests.cs` uses the real clipboard and shortcuts: a
clipboard of its own, not yours, and a combination nobody uses, for an instant.

### How the natives map to Windows

| native | Windows |
|---|---|
| `frontmost_app`, `on_app_activated` | `SetWinEventHook(EVENT_SYSTEM_FOREGROUND)` -> process -> name (`Platform/ForegroundTracker.cs`) |
| `idle_seconds` | `GetLastInputInfo` |
| `on_system_event` `screenLock`/`screenUnlock` | `WTSRegisterSessionNotification` |
| `on_system_event` `sleep`/`wake` | display off/on (`GUID_CONSOLE_DISPLAY_STATE`) and suspend/resume, folded into one edge each. `wake` waits for a user: not on an unattended resume, not before the unlock (`Platform/PresenceTracker.cs`) |
| `focused_window_title` | `GetWindowText(GetForegroundWindow())` |
| `notify`, `alert`, `banner_*`, `ask_choice` | own always-on-top windows (`Ui/Overlays.cs`) that never take the keyboard when they appear |
| `lock_screen`, `system_sleep` | `LockWorkStation`, `SetSuspendState` |
| `start_screensaver` | the chosen screensaver, or the blank one when none is chosen |
| `set_wallpaper` | `IDesktopWallpaper` |
| `bind_hotkey` | `RegisterHotKey`; the release is watched for with `GetAsyncKeyState` |
| `bind_chord` | the first step is a `RegisterHotKey`; the next keys are registered only until one is pressed, Esc, or about 2 s (`Bridge/Chords.cs`) |
| `valid_modifiers`, and key names in text on screen | `Platform/KeyNames.cs`: the one place that turns Mac keys and glyphs (⇧⌘V) into Windows ones |
| `key_stroke`, `type_text` | `SendInput`; text goes as Unicode characters, so the keyboard layout does not matter |
| `pasteboard_read`, `pasteboard_write`, `pasteboard_write_concealed`, `pasteboard_info` | the clipboard, text only. The change count is `GetClipboardSequenceNumber`, "concealed" the formats password managers set (`Platform/WindowsClipboard.cs`) |
| `focused_window_wid` | the handle from `GetForegroundWindow()` |
| `random_int` | `RandomNumberGenerator`, without modulo bias |
| `http_get`, `download_file` | `HttpClient` (`Platform/WebHttp.cs`) |
| `cache_dir` | `%LOCALAPPDATA%\Hammerdeck\cache`; files over 30 days old go at the next start |
| `ax_trusted` | always true: Windows has no such permission |
| shutdown | `WM_ENDSESSION` -> `registry.stopAll()`, so the open session and pending time are written |

App names follow macOS where a feature keys on them: `chrome.exe` is "Google
Chrome", `Code.exe` is "Code", and the lock screen (`LockApp.exe`) is "loginwindow".
Every other app uses its exe's FileDescription. See `Platform/AppIdentity.cs`.

### Where Windows needed a fix

- `store.resolveDir` treated `C:/...` as relative, so it would have prefixed home
  twice. It now accepts drive paths and network shares (`\\server\share`).
- VS Code titles are `file - Project - Visual Studio Code` on Windows, not
  `file — Project`. Parsing moved to `store.projectFromTitle`, which handles both.
- The host patches two Lua stdlib calls to behave as on POSIX: `os.rename`
  replaces an existing file (`adapter.fileWrite` depends on it), and `io.open`
  always opens in binary, so CSVs keep `\n` line endings and match the macOS files
  byte for byte.
- A file another program has open can refuse writes (Excel does this to a CSV), which
  POSIX never does. `usage_stats` keeps what it could not save and writes it at a later
  flush. What is still unsaved when Hammerdeck quits is lost.

## Not done yet

- **Browser site tracking.** `browser_active_url` answers "no URL", so Chrome rows carry no
  domain, and the Settings window leaves those options out. The feature promises incognito is
  never recorded, so a real implementation (UI Automation or an extension) needs a reliable
  private-window check first.
- **Settings window.** Its own words are not translated yet, and a shortcut of two steps is
  set in `settings.json`.
- **The card of shortcuts.** On macOS it appears while Caps Lock is held; here nothing does.
- **Shortcuts that hide one another.** `bind_hotkey` refuses `shadow`, which the keyboard modes
  of the window features need. The three keypad keys a PC does not have on their own
  (`keypadenter`, `keypadequals`, `keypadclear`) are unknown keys here.
- **Sleep without S3.** `system_sleep` is tested on a PC with S3 sleep only, not on one
  with Modern Standby. If Windows refuses, the log says so and the PC stays on.
- **VS Code profiles.** With a named profile the default title is `file - Project -
  Profile - Visual Studio Code`, and the title alone cannot tell the two apart, so the
  profile name is recorded as the project. To leave it out, set this in VS Code:
  `"window.title": "${dirty}${activeEditorShort}${separator}${rootName}${separator}${appName}"`.
- **Other features.** Each one needs its natives in `Bridge/` before its id joins
  `WINDOWS_FEATURES`. A missing native is logged once as
  `native.<name> is not implemented by the Windows host`.
- **Packaging.** `install.ps1` builds from a checkout; there is no signed download.
- **Non-ASCII paths.** Lua's `io.open` uses the ANSI code page, so a home folder
  with non-ASCII characters would break file IO.
- **Engine skew.** KeraLua ships Lua 5.4.9; macOS embeds the vendored 5.4.7.
