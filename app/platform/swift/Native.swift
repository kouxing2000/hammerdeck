import AppKit
import CLua

/// The native backend: builds the `native` Lua table that
/// `lua/platform/adapter.lua` targets. This file + the panels/hotkey helpers
/// are the macOS-API surface of the project (the Swift side of the seam).
///
/// Conventions:
/// - Every binding-creating call returns an integer resource id; `native.stop(id)`
///   cancels it. Lua-side, the adapter wraps ids into `{ stop = ... }` handles.
/// - Lua callbacks are pinned via registry refs (LuaState.makeRef) and released
///   on cancel -- the callback-lifetime problem is solved HERE, once.
/// - Everything runs on the main thread: Lua boots on main, timers are on the
///   main RunLoop, Carbon/notification/panel callbacks arrive on main.
@MainActor
final class Native {
    static let shared = Native()
    private init() {}

    private(set) var lua: LuaState!

    private var nextId: Int32 = 1
    var cancellers: [Int32: () -> Void] = [:]
    var banners: [Int32: BannerPanel] = [:]
    var windowModeHUDs: [Int32: WindowModeHUDPanel] = [:]
    var choosers: [Int32: ChooserPanel] = [:]
    var windowPickers: [Int32: WindowPickerPanel] = [:]
    var displayPickers: [Int32: DisplayPickerPanel] = [:]
    var outlines: [Int32: OutlinePanel] = [:]
    var scrims: [Int32: ScrimPanel] = [:]
    var deckWidgets: [Int32: DeckWidgetPanel] = [:]
    var fanWidgets: [Int32: FanWidgetPanel] = [:]
    var roomPanels: [Int32: RoomPanel] = [:]
    var progresses: [Int32: ProgressPanel] = [:]
    var askTexts: [Int32: AskTextPanel] = [:]
    var chats: [Int32: ChatPanel] = [:]
    var widgets: [Int32: UsageWidgetPanel] = [:]
    var mouseLocator: MouseLocatorPanel?
    var pasteboardOverride: NSPasteboard?

    // Window listing cache (rebuilt each list_windows; used by Native+Windows).
    // The CGWindowID rides along so focus_window can target the exact window via
    // the SkyLight front-process API (0 when the window had no matching CG row,
    // e.g. minimized -- the app is still front-ordered, just not window-targeted).
    struct AXWindowRef { let element: AXUIElement; let wid: CGWindowID }
    var axWindowCache: [Int: AXWindowRef] = [:]
    var nextWindowId = 1

    // AX cold-start warming (see Native+Windows.warmAXConnection): when a warm-up
    // was last ATTEMPTED per app, which both rate-limits retries for a genuinely
    // wedged app and (because the attempt's own ceiling is far shorter) subsumes
    // "one at a time" per app.
    var axWarmAttemptedAt: [pid_t: Date] = [:]

    /// Serial queue for the cold-start AX warm-ups. Serial on purpose: each warm-up
    /// BLOCKS on a cross-process read, and the case that motivates warming is many
    /// apps missing the ceiling in one listing -- concurrently that is a thread
    /// explosion. Nothing waits on these, so serializing costs only latency.
    static let axWarmQueue = DispatchQueue(label: "hammerdeck.ax-warm", qos: .utility)

    // Bundle ids whose windows were DROPPED from the most recent list_windows
    // because the app did not answer AX. Rebuilt by every listing, and read via
    // windows_dropped_apps() -- absence from a listing is otherwise
    // indistinguishable from "the window closed", and a caller that guesses wrong
    // can destroy state (see window_fan's refan).
    var lastListingDroppedApps: [String] = []

    func attach(_ lua: LuaState) {
        self.lua = lua
        // Callback errors are the audit trail's highest-value entries (an
        // automation failing while nobody watches) -- route them into the same
        // stdout + daily-file sink as ctx.log, not a bare print.
        lua.errorSink = { msg in
            MainActor.assumeIsolated {
                print("[hammerdeck]", msg)
                Native.shared.appendLogLine(msg)
            }
        }
    }

    func allocId() -> Int32 {
        let id = nextId
        nextId += 1
        return id
    }

    func registerResource(_ cancel: @escaping () -> Void) -> Int32 {
        let id = allocId()
        cancellers[id] = cancel
        return id
    }

    func freeResource(_ id: Int32) {
        cancellers[id] = nil
        banners[id] = nil
        windowModeHUDs[id] = nil
        choosers[id] = nil
        windowPickers[id] = nil
        displayPickers[id] = nil
        outlines[id] = nil
        scrims[id] = nil
        deckWidgets[id] = nil
        fanWidgets[id] = nil
        roomPanels[id] = nil
        progresses[id] = nil
        askTexts[id] = nil
        chats[id] = nil
        widgets[id] = nil
    }

    // MARK: - Table registration

    func installBindings() {
        // Bound every AX call in the process before any of them can run (see
        // Native+Windows.applyAXMessagingTimeout) -- the seam's blocking calls
        // must be time-boxed from the first Lua line onward, not from first use.
        Native.applyAXMessagingTimeout()
        // SwiftC cannot type-check one ~90-entry [String: @convention(c) closure]
        // literal in reasonable time -- split into smaller literals it can handle,
        // then merge. Keys are unique, so the conflict resolver is never hit.
        var fns: [String: LuaState.Function] = [
            // core
            "log":          { L in MainActor.assumeIsolated { Native.shared.log(L) } },
            "stop":         { L in MainActor.assumeIsolated { Native.shared.stop(L) } },
            // triggers
            "bind_hotkey":  { L in MainActor.assumeIsolated { Native.shared.bindHotkey(L) } },
            "bind_chord":   { L in MainActor.assumeIsolated { Native.shared.bindChord(L) } },
            "timer_every":  { L in MainActor.assumeIsolated { Native.shared.timerEvery(L) } },
            "timer_after":  { L in MainActor.assumeIsolated { Native.shared.timerAfter(L) } },
            "timer_daily_at": { L in MainActor.assumeIsolated { Native.shared.timerDailyAt(L) } },
            "on_system_event": { L in MainActor.assumeIsolated { Native.shared.onSystemEvent(L) } },
            // persistence
            "get_setting":  { L in MainActor.assumeIsolated { Native.shared.getSetting(L) } },
            "set_setting":  { L in MainActor.assumeIsolated { Native.shared.setSetting(L) } },
            // secrets (login Keychain -- never plaintext UserDefaults)
            "keychain_get":    { L in MainActor.assumeIsolated { Native.shared.keychainGet(L) } },
            "keychain_set":    { L in MainActor.assumeIsolated { Native.shared.keychainSet(L) } },
            "keychain_delete": { L in MainActor.assumeIsolated { Native.shared.keychainDelete(L) } },
            // clipboard (general pasteboard -- no permission required)
            "pasteboard_read":  { L in MainActor.assumeIsolated { Native.shared.pasteboardRead(L) } },
            "pasteboard_write": { L in MainActor.assumeIsolated { Native.shared.pasteboardWrite(L) } },
            "pasteboard_write_concealed": { L in MainActor.assumeIsolated { Native.shared.pasteboardWriteConcealed(L) } },
            "pasteboard_info":  { L in MainActor.assumeIsolated { Native.shared.pasteboardInfo(L) } },
            // output
            "notify":        { L in MainActor.assumeIsolated { Native.shared.notify(L) } },
            "system_notify": { L in MainActor.assumeIsolated { Native.shared.systemNotify(L) } },
            "alert":         { L in MainActor.assumeIsolated { Native.shared.alert(L) } },
            "flash":         { L in MainActor.assumeIsolated { Native.shared.flash(L) } },
            // banner
            "banner_show":  { L in MainActor.assumeIsolated { Native.shared.bannerShow(L) } },
            "banner_set_text": { L in MainActor.assumeIsolated { Native.shared.bannerSetText(L) } },
            "hud_show":     { L in MainActor.assumeIsolated { Native.shared.hudShow(L) } },
            "hud_update":   { L in MainActor.assumeIsolated { Native.shared.hudUpdate(L) } },
        ]
        let fns2: [String: LuaState.Function] = [
            // chooser / dialogs
            "chooser_new":  { L in MainActor.assumeIsolated { Native.shared.chooserNew(L) } },
            "chooser_set_choices": { L in MainActor.assumeIsolated { Native.shared.chooserSetChoices(L) } },
            "chooser_set_placeholder": { L in MainActor.assumeIsolated { Native.shared.chooserSetPlaceholder(L) } },
            "chooser_set_title": { L in MainActor.assumeIsolated { Native.shared.chooserSetTitle(L) } },
            "chooser_set_query": { L in MainActor.assumeIsolated { Native.shared.chooserSetQuery(L) } },
            "chooser_query": { L in MainActor.assumeIsolated { Native.shared.chooserQuery(L) } },
            "chooser_show": { L in MainActor.assumeIsolated { Native.shared.chooserShow(L) } },
            "chooser_hide": { L in MainActor.assumeIsolated { Native.shared.chooserHide(L) } },
            "chooser_visible": { L in MainActor.assumeIsolated { Native.shared.chooserVisible(L) } },
            "chooser_selected_row": { L in MainActor.assumeIsolated { Native.shared.chooserSelectedRow(L) } },
            "chooser_set_selected_row": { L in MainActor.assumeIsolated { Native.shared.chooserSetSelectedRow(L) } },
            "chooser_step": { L in MainActor.assumeIsolated { Native.shared.chooserStep(L) } },
            "chooser_select": { L in MainActor.assumeIsolated { Native.shared.chooserSelect(L) } },
            "ask_choice":   { L in MainActor.assumeIsolated { Native.shared.askChoice(L) } },
            "display_picker": { L in MainActor.assumeIsolated { Native.shared.displayPicker(L) } },
            "ask_windows":  { L in MainActor.assumeIsolated { Native.shared.askWindows(L) } },
            "ask_text":     { L in MainActor.assumeIsolated { Native.shared.askText(L) } },
            "ask_text_dismiss": { L in MainActor.assumeIsolated { Native.shared.askTextDismiss(L) } },
            "chat_show":    { L in MainActor.assumeIsolated { Native.shared.chatShow(L) } },
            "chat_set_messages": { L in MainActor.assumeIsolated { Native.shared.chatSetMessages(L) } },
            "outline_show":      { L in MainActor.assumeIsolated { Native.shared.outlineShow(L) } },
            "outline_set_frame": { L in MainActor.assumeIsolated { Native.shared.outlineSetFrame(L) } },
            "outline_set_style": { L in MainActor.assumeIsolated { Native.shared.outlineSetStyle(L) } },
            "outline_set_filled": { L in MainActor.assumeIsolated { Native.shared.outlineSetFilled(L) } },
            "outline_set_clip":  { L in MainActor.assumeIsolated { Native.shared.outlineSetClip(L) } },
            "outline_clear_clip": { L in MainActor.assumeIsolated { Native.shared.outlineClearClip(L) } },
            "outline_set_color": { L in MainActor.assumeIsolated { Native.shared.outlineSetColor(L) } },
            "outline_set_hole":  { L in MainActor.assumeIsolated { Native.shared.outlineSetHole(L) } },
            "outline_animate_frame": { L in MainActor.assumeIsolated { Native.shared.outlineAnimateFrame(L) } },
            "outline_hide":      { L in MainActor.assumeIsolated { Native.shared.outlineHide(L) } },
            "scrim_show":      { L in MainActor.assumeIsolated { Native.shared.scrimShow(L) } },
            "scrim_set_holes": { L in MainActor.assumeIsolated { Native.shared.scrimSetHoles(L) } },
            "scrim_set_dim":   { L in MainActor.assumeIsolated { Native.shared.scrimSetDim(L) } },
            "scrim_reanchor":  { L in MainActor.assumeIsolated { Native.shared.scrimReanchor(L) } },
            "scrim_hide":      { L in MainActor.assumeIsolated { Native.shared.scrimHide(L) } },
            "scrim_show_again":{ L in MainActor.assumeIsolated { Native.shared.scrimShowAgain(L) } },
            "deck_widget_show":       { L in MainActor.assumeIsolated { Native.shared.deckWidgetShow(L) } },
            "deck_widget_set_hero":   { L in MainActor.assumeIsolated { Native.shared.deckWidgetSetHero(L) } },
            "deck_widget_set_dirty":  { L in MainActor.assumeIsolated { Native.shared.deckWidgetSetDirty(L) } },
            "deck_widget_set_switch_hint": { L in MainActor.assumeIsolated { Native.shared.deckWidgetSetSwitchHint(L) } },
            "deck_widget_set_cells":  { L in MainActor.assumeIsolated { Native.shared.deckWidgetSetCells(L) } },
            "deck_widget_reanchor":   { L in MainActor.assumeIsolated { Native.shared.deckWidgetReanchor(L) } },
            "deck_widget_hide":       { L in MainActor.assumeIsolated { Native.shared.deckWidgetHide(L) } },
            "deck_widget_show_again": { L in MainActor.assumeIsolated { Native.shared.deckWidgetShowAgain(L) } },
            "fan_widget_show":      { L in MainActor.assumeIsolated { Native.shared.fanWidgetShow(L) } },
            "fan_widget_set":       { L in MainActor.assumeIsolated { Native.shared.fanWidgetSet(L) } },
            "fan_widget_reanchor":  { L in MainActor.assumeIsolated { Native.shared.fanWidgetReanchor(L) } },
            "room_panel_show":      { L in MainActor.assumeIsolated { Native.shared.roomPanelShow(L) } },
            "progress_show": { L in MainActor.assumeIsolated { Native.shared.progressShow(L) } },
            "progress_set":  { L in MainActor.assumeIsolated { Native.shared.progressSet(L) } },
            "usage_widget_show": { L in MainActor.assumeIsolated { Native.shared.usageWidgetShow(L) } },
            "usage_widget_set":  { L in MainActor.assumeIsolated { Native.shared.usageWidgetSet(L) } },
            "locate_mouse":  { L in MainActor.assumeIsolated { Native.shared.locateMouse(L) } },
            // network / files / wallpaper
            "http_get":      { L in MainActor.assumeIsolated { Native.shared.httpGet(L) } },
            "http_request":  { L in MainActor.assumeIsolated { Native.shared.httpRequest(L) } },
            "download_file": { L in MainActor.assumeIsolated { Native.shared.downloadFile(L) } },
            "set_wallpaper": { L in MainActor.assumeIsolated { Native.shared.setWallpaper(L) } },
            "set_wallpaper_color": { L in MainActor.assumeIsolated { Native.shared.setWallpaperColor(L) } },
            "cache_dir":     { L in MainActor.assumeIsolated { Native.shared.cacheDir(L) } },
            "ask_choice_dismiss": { L in MainActor.assumeIsolated { Native.shared.askChoiceDismiss(L) } },
            // subprocess (the `exec` capability -- see Native+Process.swift)
            "run_process":   { L in MainActor.assumeIsolated { Native.shared.runProcess(L) } },
        ]
        let fns3: [String: LuaState.Function] = [
            // windows / apps (AXUIElement -- needs the Accessibility permission)
            "list_windows": { L in MainActor.assumeIsolated { Native.shared.listWindows(L) } },
            "windows_dropped_apps": { L in MainActor.assumeIsolated { Native.shared.windowsDroppedApps(L) } },
            "focus_window": { L in MainActor.assumeIsolated { Native.shared.focusWindow(L) } },
            "raise_window": { L in MainActor.assumeIsolated { Native.shared.raiseWindow(L) } },
            "on_focused_window_changed": { L in MainActor.assumeIsolated { Native.shared.onFocusedWindowChanged(L) } },
            "on_window_frames_changed": { L in MainActor.assumeIsolated { Native.shared.onWindowFramesChanged(L) } },
            "focused_window_wid": { L in MainActor.assumeIsolated { Native.shared.focusedWindowWid(L) } },
            "ax_trusted":   { L in MainActor.assumeIsolated { Native.shared.axTrusted(L) } },
            "ax_prompt":    { L in MainActor.assumeIsolated { Native.shared.axPrompt(L) } },
            "ax_open_settings": { L in MainActor.assumeIsolated { Native.shared.openAccessibilitySettings(L) } },
            "focused_window_frame": { L in MainActor.assumeIsolated { Native.shared.focusedWindowFrame(L) } },
            "focused_window_title": { L in MainActor.assumeIsolated { Native.shared.focusedWindowTitle(L) } },
            "set_focused_window_frame": { L in MainActor.assumeIsolated { Native.shared.setFocusedWindowFrame(L) } },
            "set_window_frame": { L in MainActor.assumeIsolated { Native.shared.setWindowFrame(L) } },
            "appearance":    { L in MainActor.assumeIsolated { Native.shared.appearance(L) } },
            "set_appearance": { L in MainActor.assumeIsolated { Native.shared.setAppearance(L) } },
            "running_apps_info": { L in MainActor.assumeIsolated { Native.shared.runningAppsInfo(L) } },
            "power_source":  { L in MainActor.assumeIsolated { Native.shared.powerSource(L) } },
            "display_sleep_prevented": { L in
                MainActor.assumeIsolated { Native.shared.displaySleepPrevented(L) } },
            "set_focused_window_fullscreen": { L in MainActor.assumeIsolated { Native.shared.setFocusedWindowFullscreen(L) } },
            "minimize_app":  { L in MainActor.assumeIsolated { Native.shared.minimizeApp(L) } },
            "hide_app":      { L in MainActor.assumeIsolated { Native.shared.hideApp(L) } },
            "quit_app":      { L in MainActor.assumeIsolated { Native.shared.quitApp(L) } },
            "screen_frames": { L in MainActor.assumeIsolated { Native.shared.screenFrames(L) } },
            "mouse_position": { L in MainActor.assumeIsolated { Native.shared.mousePosition(L) } },
            "set_mouse_position": { L in MainActor.assumeIsolated { Native.shared.setMousePosition(L) } },
            "app_icon":     { L in MainActor.assumeIsolated { Native.shared.appIcon(L) } },
            // installed-app inventory (plain directory scan -- no Spotlight)
            "installed_apps": { L in MainActor.assumeIsolated { Native.shared.installedApps(L) } },
            // platform: discover feature modules on disk
            "discover_features": { L in MainActor.assumeIsolated { Native.shared.discoverFeatures(L) } },
            // platform: the user's enabled macOS system shortcuts (read-only)
            "system_hotkeys": { L in MainActor.assumeIsolated { Native.shared.systemHotkeys(L) } },
            // app metadata: the user-visible display name (single source of truth)
            "app_name":     { L in MainActor.assumeIsolated { Native.shared.appName(L) } },
            // resolved UI locale code (shared with Lua via adapter.locale())
            "locale":       { L in MainActor.assumeIsolated { Native.shared.locale(L) } },
            // app focus tracking (NSWorkspace -- no permission required)
            "frontmost_app":    { L in MainActor.assumeIsolated { Native.shared.frontmostApp(L) } },
            "on_app_activated": { L in MainActor.assumeIsolated { Native.shared.onAppActivated(L) } },
            // bundle-id-carrying twins -- the frontmostApp signal matches by bundle id
            "frontmost_app_info":    { L in MainActor.assumeIsolated { Native.shared.frontmostAppInfo(L) } },
            "on_app_activated_info": { L in MainActor.assumeIsolated { Native.shared.onAppActivatedInfo(L) } },
        ]
        let fns4: [String: LuaState.Function] = [
            // data files (feature-owned storage under Application Support)
            "data_dir":         { L in MainActor.assumeIsolated { Native.shared.dataDir(L) } },
            "home_dir":         { L in MainActor.assumeIsolated { Native.shared.homeDir(L) } },
            "mkdir":            { L in MainActor.assumeIsolated { Native.shared.mkdir(L) } },
            "remove_subdir":    { L in MainActor.assumeIsolated { Native.shared.removeSubdir(L) } },
            // input synthesis (CGEvent posting -- needs Accessibility)
            "key_stroke":   { L in MainActor.assumeIsolated { Native.shared.keyStroke(L) } },
            "type_text":    { L in MainActor.assumeIsolated { Native.shared.typeText(L) } },
            // apps / urls
            "open_url":     { L in MainActor.assumeIsolated { Native.shared.openUrl(L) } },
            "activate_app": { L in MainActor.assumeIsolated { Native.shared.activateApp(L) } },
            "front_app_windows": { L in MainActor.assumeIsolated { Native.shared.frontAppWindows(L) } },
            "launch_or_focus_app": { L in MainActor.assumeIsolated { Native.shared.launchOrFocusApp(L) } },
            "focus_browser_tab": { L in MainActor.assumeIsolated { Native.shared.focusBrowserTab(L) } },
            "focus_safari_tab":  { L in MainActor.assumeIsolated { Native.shared.focusSafariTab(L) } },
            "open_site_app":     { L in MainActor.assumeIsolated { Native.shared.openSiteApp(L) } },
            "open_site":         { L in MainActor.assumeIsolated { Native.shared.openSite(L) } },
            "default_browser_bundle_id": { L in MainActor.assumeIsolated { Native.shared.defaultBrowserBundleId(L) } },
            "app_running":       { L in MainActor.assumeIsolated { Native.shared.appRunning(L) } },
            "browser_list_tabs": { L in MainActor.assumeIsolated { Native.shared.browserListTabs(L) } },
            "browser_focus_tab": { L in MainActor.assumeIsolated { Native.shared.browserFocusTab(L) } },
            "browser_active_url":   { L in MainActor.assumeIsolated { Native.shared.browserActiveUrl(L) } },
            "extract_favicons":     { L in MainActor.assumeIsolated { Native.shared.extractFavicons(L) } },
        ]
        let fns5: [String: LuaState.Function] = [
            // input / system
            "idle_seconds": { L in MainActor.assumeIsolated { Native.shared.idleSeconds(L) } },
            "random_int": { L in MainActor.assumeIsolated { Native.shared.randomInt(L) } },
            "is_modifier_held": { L in MainActor.assumeIsolated { Native.shared.isModifierHeld(L) } },
            "valid_modifiers": { L in MainActor.assumeIsolated { Native.shared.validModifiers(L) } },
            "system_sleep": { L in MainActor.assumeIsolated { Native.shared.systemSleep(L) } },
            "lock_screen":  { L in MainActor.assumeIsolated { Native.shared.lockScreen(L) } },
            "run_shortcut": { L in MainActor.assumeIsolated { Native.shared.runShortcut(L) } },
            "display_sleep": { L in MainActor.assumeIsolated { Native.shared.displaySleep(L) } },
            "start_screensaver": { L in MainActor.assumeIsolated { Native.shared.startScreensaver(L) } },
            "say": { L in MainActor.assumeIsolated { Native.shared.speak(L) } },
            "adjust_volume": { L in MainActor.assumeIsolated { Native.shared.adjustVolume(L) } },
            "toggle_mute": { L in MainActor.assumeIsolated { Native.shared.toggleMute(L) } },
            "empty_trash": { L in MainActor.assumeIsolated { Native.shared.emptyTrash(L) } },
            "eject": { L in MainActor.assumeIsolated { Native.shared.eject(L) } },
            "media_key": { L in MainActor.assumeIsolated { Native.shared.mediaKey(L) } },
        ]
        for chunk in [fns2, fns3, fns4, fns5] { fns.merge(chunk) { current, _ in current } }
        lua.registerTable("native", fns)
    }

    // MARK: - Core

    // Logging goes to stdout AND a daily file under Application Support/
    // Hammerdeck/logs/ -- stdout dies with the terminal; troubleshooting
    // needs durable clues (the donor's fileLogger lesson).
    private var logHandle: FileHandle?
    private var logDay = ""
    nonisolated static let logsDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("Hammerdeck/logs", isDirectory: true)
    }()

    func appendLogLine(_ msg: String) {
        let now = Date()
        let day = Native.dailyLogName(for: now)
        // Keyed on the DAY alone, never on `logHandle == nil`. A failed open
        // leaves the handle nil, so a nil test would re-enter this branch for
        // every later line -- a createDirectory plus a full-directory
        // pruneOldLogs scan per log line, on a path features call freely. One
        // attempt per day.
        // Every FileHandle call here is the THROWING Swift form. The bridged ObjC
        // family -- closeFile / seekToEndOfFile / write(_:) -- raises
        // NSFileHandleOperationException, which Swift cannot catch, so a full
        // disk or an unwritable Application Support would abort the app on the
        // one path every ctx.log call takes. A logger must never be able to kill
        // the host it exists to explain.
        if day != logDay {
            try? logHandle?.close()
            logHandle = nil
            try? FileManager.default.createDirectory(at: Native.logsDir,
                                                     withIntermediateDirectories: true)
            let path = Native.logsDir.appendingPathComponent(day).path
            // O_APPEND: the kernel puts every write at the file's CURRENT end.
            // Another process writes this same file too (a dev build next to an
            // installed one, `swift test` next to the running app), so a handle
            // that remembered its own offset would overwrite that process's
            // lines. O_CREAT makes the day's file on its first line.
            let fd = Darwin.open(path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
            let openError = fd < 0 ? String(cString: strerror(errno)) : ""
            logHandle = fd >= 0 ? FileHandle(fileDescriptor: fd, closeOnDealloc: true) : nil
            logDay = day
            // The cost of one attempt per day is that today's file then stays
            // dead until midnight, so SAY SO on the way past -- an empty daily
            // log otherwise reads as "the automation never fired", which sends
            // the next investigation down the wrong path entirely.
            if logHandle == nil {
                NSLog("[hammerdeck] daily log unavailable at %@ (%@) -- "
                      + "this day's file stays empty until midnight; stdout still has everything",
                      path, openError)
            }
            Native.pruneOldLogs()   // retention rides the day rollover
        }
        let line = "[" + Native.timeFormatter.string(from: now) + "] " + msg + "\n"
        if let data = line.data(using: .utf8) { try? logHandle?.write(contentsOf: data) }
    }

    /// Keep the newest `keep` daily log files; logging is always-on (clues
    /// must exist BEFORE a bug is noticed), so retention is what bounds it.
    nonisolated static func pruneOldLogs(keep: Int = 14, in dir: URL = logsDir) {
        let logs = dailyLogNames(in: dir)
        guard logs.count > keep else { return }
        for f in logs.prefix(logs.count - keep) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// The daily log files in `dir` -- `<year>-<month>-<day>.log`, in whatever
    /// calendar and digits the user's locale wrote them -- oldest first by
    /// MODIFICATION time, never by name. Name order is not date order: the
    /// names follow the user's calendar, so a Buddhist-calendar `2569-...` sorts
    /// past every Gregorian `2026-...`, and a calendar switch leaves the old
    /// files sorting above or below the new ones. By name, read_log would serve
    /// a stale file and retention would delete the one being written. The file
    /// Hammerdeck is writing is the one modified last; an old log someone edits
    /// or touches wins only until the next line lands. Other `*.log` files are
    /// not daily logs and are left out.
    nonisolated static func dailyLogNames(in dir: URL = logsDir) -> [String] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).filter {
            $0.range(of: #"^\d{4}-\d{2}-\d{2}\.log$"#, options: .regularExpression) != nil
        }
        let dated = names.map { name -> (name: String, modified: Date) in
            let attrs = try? fm.attributesOfItem(atPath: dir.appendingPathComponent(name).path)
            return (name, attrs?[.modificationDate] as? Date ?? .distantPast)
        }
        return dated.sorted {
            $0.modified != $1.modified ? $0.modified < $1.modified : $0.name < $1.name
        }.map(\.name)
    }

    /// The daily log file name for `date`, e.g. `2026-09-26.log`.
    nonisolated static func dailyLogName(for date: Date = Date()) -> String {
        dayFormatter.string(from: date) + ".log"
    }

    nonisolated private static let dayFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f
    }()
    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()

    func log(_ L: OpaquePointer?) -> Int32 {
        let msg = LuaState.string(L, 1) ?? "(nil)"
        print("[hammerdeck]", msg)
        appendLogLine(msg)
        return 0
    }

    /// Seam-level diagnostics: stdout AND the daily log file, the same sink
    /// ctx.log and the callback error sink use. Seam failures used to `print`
    /// only, so they died with the terminal -- the 2026-07-23 AppleScript hang
    /// left nothing in the daily log, which is where a post-mortem actually
    /// looks. Terse and rare by construction; never per-frame.
    func seamLog(_ msg: String) {
        print("[hammerdeck]", msg)
        appendLogLine(msg)
    }

    private var lastSeamErrorAt: [String: Date] = [:]

    /// seamLog for a RECURRING failure, throttled per `key`.
    /// Seam errors sit on poll paths -- tab_switcher reads a browser URL every few
    /// seconds while browsing -- so a persistent failure (Automation denied, a
    /// wedged app) would otherwise write a line every tick and bury the log it
    /// exists to make readable. First occurrence logs immediately; repeats of the
    /// same key are suppressed for a minute, then log again with how many were
    /// swallowed, so a stuck condition stays visible without flooding.
    func seamLogThrottled(_ key: String, _ msg: String) {
        let now = Date()
        if let last = lastSeamErrorAt[key], now.timeIntervalSince(last) < 60 {
            suppressedSeamErrors[key, default: 0] += 1
            return
        }
        lastSeamErrorAt[key] = now
        let n = suppressedSeamErrors.removeValue(forKey: key) ?? 0
        seamLog(n > 0 ? "\(msg) (+\(n) more since the last line)" : msg)
    }

    private var suppressedSeamErrors: [String: Int] = [:]

    func stop(_ L: OpaquePointer?) -> Int32 {
        if let id = LuaState.int(L, 1).map(Int32.init), let cancel = cancellers[id] {
            cancel()
            freeResource(id)
        }
        return 0
    }

    // MARK: - Errors

    /// Raise a Lua error from a native binding.
    ///
    /// **This function does not return, and it does not unwind Swift.**
    /// `lua_error` longjmps straight to the enclosing `lua_pcallk`, so every
    /// `defer` block still live in the calling Swift frame is skipped and every
    /// ARC release that would have happened on the way out never happens. The
    /// `return` in front of a call reads like a Swift return and is only there to
    /// satisfy the signature.
    ///
    /// So the rule at every call site: **call it before you own anything.**
    /// Validate arguments at the top of a binding, while no `defer` is live and
    /// nothing has been allocated or pinned -- never from inside a loop that has
    /// pushed values, never after a `defer { lua_settop(...) }` that is balancing
    /// them, and never once a `makeRef` has pinned a callback. Where a site must
    /// raise later, it releases by hand first: `Native+Triggers.swift:60-63`
    /// and `:101-103` are the worked examples.
    ///
    /// The same rule applies to anything ELSE that can raise, which is every
    /// `lua_getfield` / `lua_geti` on a value that might not be a table --
    /// `deckWidgetShow` and `fanWidgetShow` type-check arg 1 up front for that
    /// reason.
    ///
    /// The alternative -- returning an error code and letting each binding unwind
    /// normally -- is not available cheaply: `LuaState.Function` is
    /// `@convention(c)`, and the ~40 sites are spread across every `Native+*`
    /// slice. Documented rather than removed, deliberately.
    func luaError(_ L: OpaquePointer?, _ message: String) -> Int32 {
        lua_pushstring(L, message)
        return lua_error(L)
    }
}
