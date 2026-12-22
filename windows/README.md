# Hammerdeck for Windows (preview)

A second host for the same Lua platform. The macOS app is a Swift host embedding
Lua; this is a C# (.NET 10, WinForms) host embedding Lua 5.4 through
[KeraLua](https://github.com/NLua/KeraLua). Feature code under `app/` is shared
and runs unchanged. Only the layer under `native.*` is written twice.

```
app/features/*/lua  ->  registry / ctx  ->  adapter.lua  ->  native.*  ->  OS
        shared              shared            shared         per host
```

Today the Windows host runs one feature, **usage_stats**: per-app focus time and
sessions written to the same daily CSVs as on macOS (`~/.computer-usage/YYYY-MM/`),
plus the desktop widget.

## Build, test, run

Needs the .NET 10 SDK (`winget install Microsoft.DotNet.SDK.10`).

```powershell
dotnet build windows/HammerdeckWin.slnx
dotnet test windows/HammerdeckWin.slnx
windows/src/HammerdeckWin/bin/Debug/net10.0-windows/Hammerdeck.exe
```

The exe finds `app/` by walking up from its own folder, so run it from a checkout,
or pass `--app <dir>` / set `HAMMERDECK_APP_DIR`. It lives in the tray: show/hide
the widget, open the usage folder or the logs, Start at login, Reload, Quit.

**Start at login** writes a per-user `Run` registry entry for the exe you are
running; `Hammerdeck.exe --start-at-login on|off` does the same without the tray.
If the checkout moves, turn it on again from the new place.

Start it from Explorer, not from a terminal inside a packaged (MSIX) app. A process
started there can be closed when that app updates, and its `%APPDATA%` and registry
writes can land in the app's private copy.

The running exe is locked, so Quit before rebuilding.

The shared headless Lua suite also runs on Windows, on the same Lua engine the
host embeds (`io.popen` goes through Git Bash for the suite's `ls`/`find`):

```powershell
windows/tools/LuaRun/bin/Debug/net10.0/LuaRun.exe test/run.lua            # whole suite
windows/tools/LuaRun/bin/Debug/net10.0/LuaRun.exe test/run.lua usage_stats
```

Run it from the repo root.

## Layout

| macOS | Windows | Role |
|---|---|---|
| `app/hammerdeck.lua` | `windows/lua/boot.lua` | entry script; Windows loads only `WINDOWS_FEATURES` |
| `LuaState.swift` | `src/HammerdeckWin/Bridge/LuaHost.cs` | Lua state, marshaling, callbacks |
| `Native.swift` + `Native+*.swift` | `Bridge/Native.cs` + `Native.*.cs` | the `native` table, one file per domain |
| `UsageWidgetPanel.swift` | `Ui/UsageWidgetForm.cs` | desktop widget, drawn from `snapshot()` data |
| defaults domain `Hammerdeck` | `%APPDATA%\Hammerdeck\settings.json` | settings (same `hammerdeck.*` keys) |
| `~/Library/Application Support/Hammerdeck/logs` | `%APPDATA%\Hammerdeck\logs` | daily log |

OS access sits behind the interfaces in `Platform/Abstractions.cs`. The tests swap
in fakes there and drive the real `usage_stats` Lua through the real bridge
(`tests/HammerdeckWin.Tests/UsageStatsTests.cs`).

### How the natives map to Windows

| native | Windows |
|---|---|
| `frontmost_app`, `on_app_activated` | `SetWinEventHook(EVENT_SYSTEM_FOREGROUND)` -> process -> name (`Platform/ForegroundTracker.cs`) |
| `idle_seconds` | `GetLastInputInfo` |
| `on_system_event` `screenLock`/`screenUnlock` | `WTSRegisterSessionNotification` |
| `on_system_event` `sleep`/`wake` | display off/on (`GUID_CONSOLE_DISPLAY_STATE`) and suspend/resume, folded into one edge each. `wake` waits for a user: not on an unattended resume, not before the unlock (`Platform/PresenceTracker.cs`) |
| `focused_window_title` | `GetWindowText(GetForegroundWindow())` |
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

- **Browser site tracking.** `browser_active_url` answers "no URL", so Chrome rows
  carry no domain even with the option on. The feature promises incognito is never
  recorded, so a real implementation (UI Automation or an extension) needs a
  reliable private-window check first.
- **Settings UI.** None yet: a supported feature starts enabled, and options are
  edited in `settings.json` (then Reload). A file that cannot be parsed is not used; it
  is kept as `settings.json.bad`.
- **VS Code profiles.** With a named profile the default title is `file - Project -
  Profile - Visual Studio Code`, and the title alone cannot tell the two apart, so the
  profile name is recorded as the project. To leave it out, set this in VS Code:
  `"window.title": "${dirty}${activeEditorShort}${separator}${rootName}${separator}${appName}"`.
- **Other features.** Each one needs its natives in `Bridge/` before its id joins
  `WINDOWS_FEATURES`. A missing native is logged once as
  `native.<name> is not implemented by the Windows host`.
- **Packaging.** No installer, no bundled `app/`; start-at-login points at the build
  output.
- **Non-ASCII paths.** Lua's `io.open` uses the ANSI code page, so a home folder
  with non-ASCII characters would break file IO.
- **Engine skew.** KeraLua ships Lua 5.4.9; macOS embeds the vendored 5.4.7.
