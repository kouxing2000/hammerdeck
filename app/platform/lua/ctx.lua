-- platform/ctx.lua
--
-- Builds the scoped, curated `ctx` a feature receives -- the plugin API.
--
-- Two design rules:
--   1. CURATED: features never see the raw adapter. ctx mirrors exactly the
--      adapter surface features are allowed to use, which also enables
--      per-feature capability scoping later without a contract change.
--   2. SCOPED: every live handle a feature creates through ctx (hotkey, timer,
--      watcher, chooser, dialog, banner) is tracked in the feature's
--      enablement scope. Disabling the feature tears down everything it ever
--      created -- a feature CANNOT leak bindings, even if its own cleanup is
--      buggy or absent. stop() on the wrappers is idempotent.
--
-- Note: a feature that creates many short-lived handles without stopping them
-- (e.g. an afterSeconds per cycle) accumulates small dead entries in the scope
-- until disable. Stopping a handle removes it from the scope, so well-behaved
-- features stay lean; teardown is correct either way.

local adapter    = require("platform.adapter")
local manifest   = require("platform.manifest")
local modal      = require("platform.modal")
local i18n       = require("platform.i18n")
local window_ops = require("platform.window_ops")

-- ---------------------------------------------------------------------------
-- The plugin API's SHAPES (CODE-10).
--
-- These are the tables that cross the boundary into feature code, so they are
-- declared here rather than inline at each use: a feature author reads this file
-- to learn what `ctx` hands them, and `scripts/check-lua-types.sh` runs LuaLS
-- over the workspace at Error level, so every one of these is checked rather
-- than merely documented. `BrowserTab` is declared in adapter.lua and reused.
--
-- Frames are TOP-LEFT-ORIGIN GLOBAL POINTS everywhere in this API -- macOS's own
-- screen coordinates are bottom-left-origin, and the seam converts once so no
-- feature has to. Getting that backwards puts a window on the wrong display in a
-- multi-monitor setup, which is exactly the sort of thing a type can pin down.
--
-- HOW FAR THESE REACH -- measured, not assumed. They are ENFORCED at feature
-- call sites, not merely documentation: every feature entry point carries
-- `---@param ctx Ctx`, so `ctx.window.focus("not an id")` inside a feature fails
-- check-lua-types.sh at Error level, which CI runs. Verified by injecting
-- exactly that into a feature and watching it go red (it passed silently before
-- the class existed).
--
-- The class is declared ON the ctx table rather than as a hand-written
-- `---@field` list, so it is complete by construction -- see the note at
-- `local ctx` below for why that distinction is load-bearing.
-- ---------------------------------------------------------------------------

---A live resource a feature created through ctx. Always scope-tracked: disabling
---the feature stops it even if the feature never does. `stop()` is idempotent.
---@class Handle
---@field stop fun()

---A rectangle in top-left-origin global points.
---@class Frame
---@field x number
---@field y number
---@field w number
---@field h number

---`ctx.window.frame()`: the focused window's frame plus where it sits.
---@class FocusedFrame : Frame
---@field fullscreen boolean
---@field transitioning boolean  the window server still lags this frame: a
---                              fullscreen exit in flight, or ~90ms after any
---                              frame write. A frame written to ANOTHER display
---                              now strands the window off every display.
---@field screenIndex integer     indexes ctx.screen.frames()
---@field screen Frame            that display's VISIBLE frame

---One row of `ctx.window.list()`, front-to-back stacking order (not focus recency).
---@class WindowInfo : Frame
---@field id integer          valid ONLY until the next list() -- never persist it
---@field wid integer         OS-stable CGWindowID (0 = unresolved); the key for
---                           long-lived identity, survives a retitle
---@field title string
---@field appName string
---@field bundleID string
---@field minimized boolean   listed WITH its normal frame -- filter if unwanted
---@field fullscreen boolean
---@field screenName string?

---One row of `ctx.screen.frames()`, primary first; `screenIndex` indexes this.
---The row itself is the VISIBLE frame (menu bar and Dock subtracted) -- what
---PLACEMENT wants. `full` is the same display before that subtraction, which is
---what MEMBERSHIP wants: a window parked over the Dock is on that display, and
---`listWindows` labels it so. Use `windows.contains` rather than picking one.
---@class ScreenFrame : Frame
---@field name string         the display's localizedName -- how layouts target it
---@field index integer
---@field builtin boolean     true for the laptop's own panel
---@field full Frame          the un-subtracted frame; membership tests use it

---One selectable row of `ctx.askChoice`. `id` is what `onChoose` receives; when
---omitted it is the row's 1-based index. NEVER the label -- see adapter.askChoice
---for why dispatching on display text is a silent bug (CODE-12).
---@class ChoiceAction
---@field id string|integer|nil
---@field label string
---@field icon string?        icon token: "symbol:…" | "appicon:…" | "file:…"

local M = {}

local function optKey(id, k)   return "hammerdeck.opt." .. id .. "." .. k end
local function stateKey(id, k) return "hammerdeck.state." .. id .. "." .. k end

-- The focused-window move + "Pointer Follows Moved Window" policy lives in
-- platform/window_ops.lua now (ctx.window.setFrame delegates to it). That keeps
-- the cross-feature policy out of this boundary builder and resolves the old
-- registry back-door (window_ops takes an injected enabled-state predicate).

-- Build ctx + scope for a validated manifest m.
-- scope.adopt(rawHandle)  -- track an externally created handle (registry uses
--                            this for the trigger binding of action features)
-- scope.teardown()        -- stop every live handle
-- scope.liveCount()       -- live handles (used by tests to assert no leaks)
-- resolveTrigger(actionId) -- optional; injected by the registry so
--                             ctx.actionTrigger can report an action's
--                             currently-bound trigger without a require cycle
-- extra -- optional table of capability-gated methods (e.g. commands /
--          runCommand) the registry injects ONLY for features that declared the
--          matching capability; copied verbatim onto ctx (see manifest.lua).
-- confirmFlash -- optional registry-injected, confirm_shortcut-gated flasher a
--          MODAL feature fires at its real-action moment (surfaced as
--          ctx.confirmAction); nil (a no-op) off the bind path (e.g. describe).
---@param m table the validated manifest
---@param resolveTrigger nil|fun(actionId: string): table|nil injected by the registry
---@param extra nil|table capability-gated methods copied verbatim onto ctx
---@param confirmFlash nil|fun(label: string?) registry-injected confirm flasher
---@return Ctx ctx, table scope
function M.make(m, resolveTrigger, extra, confirmFlash)
    local live = {}   -- set: wrapper -> true

    local function track(raw)
        local w = {}
        for k, v in pairs(raw) do w[k] = v end
        w.stop = function()
            if live[w] then
                live[w] = nil
                raw.stop()
            end
        end
        live[w] = true
        return w
    end

    -- Track an async ONE-SHOT (http, download, JXA read, favicon scan) and RETIRE
    -- its scope entry the moment it delivers.
    --
    -- Tracking alone is not enough: a one-shot that completes normally is never
    -- stopped by anyone, so its entry would sit in the scope until disable --
    -- unbounded growth on any feature that polls (tab_switcher lists tabs on every
    -- single invocation), and a liveCount() that reports handles which are long
    -- gone. Retiring on delivery keeps the scope an accurate picture of what is
    -- actually in flight, without asking each feature author to remember to stop a
    -- handle in its own callback.
    --
    -- `start` receives the wrapped callback and returns the raw handle. The
    -- `delivered` flag covers a backend that calls back SYNCHRONOUSLY (the test
    -- fake does) -- there the callback runs before `h` exists, so the retire has to
    -- happen after assignment instead.
    local function trackOneShot(start, cb)
        local h, delivered = nil, false
        local function onDeliver(...)
            delivered = true
            if h then h.stop() end     -- retire before cb: a cb that starts another
            if cb then cb(...) end     -- request must not be tangled with this one
        end
        h = track(start(onDeliver))
        if delivered then h.stop() end
        return h
    end

    -- A one-shot PANEL (a picker, a prompt, the chat window) is the same thing:
    -- its end callback `endCb` (the pick, the submit, the close) is its delivery,
    -- so the handle retires there and the caller never has to stop() it. The
    -- caller's opts are copied, not modified. Stopping a panel from inside its own
    -- end callback is safe: the bridge defers the close past the panel's frame.
    local function trackPanel(open, opts, endCb)
        local o = {}
        for k, v in pairs(opts) do o[k] = v end
        return trackOneShot(function(onEnd)
            o[endCb] = onEnd
            return open(o)
        end, opts[endCb])
    end

    local scope = {}
    function scope.adopt(raw) return track(raw) end
    function scope.teardown()
        local ws = {}
        for w in pairs(live) do ws[#ws + 1] = w end
        for _, w in ipairs(ws) do pcall(w.stop) end
    end
    function scope.liveCount()
        local n = 0
        for _ in pairs(live) do n = n + 1 end
        return n
    end

    -- The plugin API's type, declared on the table itself rather than as a
    -- hand-written field list. LuaLS attaches every `ctx.x = ...` /
    -- `function ctx.x()` below to this class, so the type is COMPLETE BY
    -- CONSTRUCTION and cannot drift as members are added -- which is the whole
    -- ballgame here. A hand-maintained `---@field` list would be a second copy
    -- of ~100 members, and the moment it missed one, every feature annotated
    -- `---@param ctx Ctx` would report that member as an undefined field.
    -- The two exceptions to "by construction": the `commands` capability injects
    -- these through the dynamic `ctx[k] = v` loop at the end of this function,
    -- which LuaLS cannot follow, so they are declared by hand. They are also
    -- absent for most features -- only one that declares the `commands`
    -- capability ever receives them.
    ---@class Ctx
    ---@field commands nil|fun(): table[] every enabled action, for a command palette
    ---@field runCommand nil|fun(featureId: string, actionId: string): boolean
    local ctx = {}
    -- Set by the registry around a manual hotkey fire (see registry.lua), read
    -- by ctx.modal to default a mode's sticky modifiers. Declared so the class
    -- covers them; features have no reason to touch either.
    ---@type string[]|nil
    ctx._leaderMods = nil
    ---@type string|nil
    ctx._leaderKey = nil
    ctx.featureId = m.id

    -- The user-visible app display name (single source of truth, from the seam).
    -- A value, not a function: it never changes during a run. Features inject it
    -- into messages ("<app> needs Accessibility"), never hardcode the brand.
    ctx.appName = adapter.appName()

    -- The trigger spec currently bound to one of this feature's actions
    -- (user override or declared default; nil for none / unknown action).
    -- Lets behavior follow the binding -- e.g. window/tab switchers derive
    -- which modifier their release-to-jump should watch from the actual
    -- hotkey instead of asking the user twice.
    function ctx.actionTrigger(actionId)
        return resolveTrigger and resolveTrigger(actionId) or nil
    end

    -- per-enable state -------------------------------------------------------
    -- ctx.perEnable(factory): build the feature's per-enable controller/cache
    -- ONCE for this ctx (one ctx per enable) and return it on every later call.
    -- Discarded with the ctx on disable -- its tracked handles are already torn
    -- down by the scope. Retires the copy-pasted memo each feature carried:
    -- `local cached; function with(ctx) if not cached or cached.ctx ~= ctx then
    -- cached = {...} end return cached end`. factory receives ctx.
    local perEnableBuilt, perEnableMemo = false, nil
    ---@generic T
    ---@param factory fun(ctx: Ctx): T built once per enable
    ---@return T the memoized controller/cache
    function ctx.perEnable(factory)
        if not perEnableBuilt then
            perEnableMemo = factory(ctx)
            perEnableBuilt = true
        end
        return perEnableMemo
    end

    -- options (typed, user-overridable, manifest default fallback) ----------
    ---The user's value for one of this feature's declared options, falling back
    ---to the manifest default. At runtime the Lua type follows the option's
    ---declared `type` (bool -> boolean, int/number -> number, everything else
    ----> string).
    ---
    ---Typed `any` ON PURPOSE, and it is the honest annotation rather than a
    ---cop-out: the concrete type is decided by manifest DATA, which LuaLS cannot
    ---see, so the only sound alternative is the union
    ---`boolean|number|string|nil`. That union makes every CORRECT call site an
    ---error -- `ctx.mouse.locate(ctx.opt("seconds"))` is right, and was rejected
    ---as "cannot assign boolean|string|number|nil to parameter number" the
    ---moment a feature was annotated `---@param ctx Ctx`. A type that is
    ---unusable at every real call site does not buy safety, it just trains
    ---people to ignore the checker. If a feature wants the guarantee, assert the
    ---shape locally (`local n = ctx.opt("seconds") --[[@as number]]`).
    ---@param key string an option key declared in this feature's manifest
    ---@return any value typed by the option's declared `type` at runtime
    function ctx.opt(key)
        return adapter.getSetting(optKey(m.id, key), manifest.defaultFor(m, key))
    end

    -- secrets (Keychain-backed; read-only here -- the user sets them in
    -- Settings). Namespaced per feature, so a feature reads only its own.
    -- Returns the stored string or nil; NEVER a manifest default (a `secret`
    -- option must not declare a plaintext default).
    ---@param key string a `secret` option key
    ---@return string|nil the stored secret, or nil -- never a manifest default
    function ctx.secret(key)
        return adapter.secretGet(optKey(m.id, key))
    end

    -- feature-scoped persistent state ----------------------------------------
    ---@generic T
    ---@param key string
    ---@param default T returned when nothing is stored yet
    ---@return T
    function ctx.getState(key, default)
        return adapter.getSetting(stateKey(m.id, key), default)
    end
    ---Persisted across restarts. Scalars only -- the settings store holds
    ---boolean/number/string, so encode a table yourself (platform.json).
    ---@param key string
    ---@param value boolean|number|string
    function ctx.setState(key, value)
        adapter.setSetting(stateKey(m.id, key), value)
    end

    -- localization ------------------------------------------------------------
    -- ctx.t(key, default): localize a feature string. Resolves the feature's own
    -- catalog first, then the shared global catalog, then the inline English
    -- `default`. Interpolate with string.format over the result (placeholders
    -- stay identical across locales). ctx.plural picks a one/other template.
    -- ctx.t(key, default)            -> the template, unformatted (a plain string)
    -- ctx.t(key, default, a, b, ...)  -> localized AND formatted, safely.
    --
    -- Pass the arguments HERE rather than doing string.format(ctx.t(...)) yourself: only
    -- this path honours a locale's positional specifiers ("把 %2$s 移到 %1$s" -- Lua's
    -- string.format cannot reorder, and RAISES on "%2$s"), and only this path refuses to
    -- throw when a translation's slots don't match. A raw string.format over a translated
    -- template turns one mistyped placeholder in a catalog into a crash in your feature.
    ---@param key string catalog key, e.g. "action.postpone1"
    ---@param default string the inline English source string
    ---@param ... any format arguments -- pass them HERE, never string.format the result
    ---@return string
    function ctx.t(key, default, ...)
        if select("#", ...) == 0 then return i18n.tFeature(m.id, key, default) end
        return i18n.formatFeature(m.id, key, default, ...)
    end
    ---@param key string
    ---@param count number selects the form
    ---@param forms { one: string, other: string } inline English templates
    ---@param ... any format arguments (same rule as ctx.t)
    ---@return string
    function ctx.plural(key, count, forms, ...)
        if select("#", ...) == 0 then return i18n.plural(key, count, forms, m.id) end
        return i18n.formatPlural(key, count, forms, m.id, ...)
    end

    -- logging / notifications -------------------------------------------------
    function ctx.log(...) adapter.log("[" .. m.id .. "]", ...) end
    function ctx.notify(title, text) adapter.notify(title, text) end
    function ctx.alert(text) adapter.alert(text) end
    -- confirmAction(label?) -- a MODAL feature calls this at the moment its REAL
    -- action lands (the key inside the mode that finally acts), so a two-step
    -- feature confirms the RESULT, not mode-entry. The platform owns the policy:
    -- it flashes only when the confirm_shortcut preference is on, stamped with the
    -- feature icon (label defaults to the feature name). No-op when uninjected.
    ctx.confirmAction = confirmFlash or function() end

    -- bindings (all scope-tracked) --------------------------------------------
    ---@param mods string[] e.g. { "cmd", "alt" }
    ---@param key string
    ---@param fn fun() on key-down
    ---@param onRelease fun()|nil on key-up (release-to-act features)
    ---@return Handle
    function ctx.bindHotkey(mods, key, fn, onRelease) return track(adapter.bindHotkey(mods, key, fn, onRelease)) end
    ---@param n number seconds between fires
    ---@param fn fun()
    ---@return Handle
    function ctx.everySeconds(n, fn)       return track(adapter.everySeconds(n, fn)) end
    -- A one-shot, so it retires its scope entry when it fires (trackOneShot): a
    -- service that schedules one per event would otherwise hold every fired
    -- timer's entry until disable.
    ---@param n number seconds to wait
    ---@param fn fun()
    ---@return Handle
    function ctx.afterSeconds(n, fn)
        return trackOneShot(function(f) return adapter.afterSeconds(n, f) end, fn)
    end
    ---@param timeStr string "HH:MM" (00:00-23:59)
    ---@param fn fun()
    ---@return Handle
    function ctx.dailyAt(timeStr, fn)      return track(adapter.dailyAt(timeStr, fn)) end
    ---@param event "sleep"|"wake"|"screenLock"|"screenUnlock"|"screenChanged"
    ---@param fn fun()
    ---@return Handle
    function ctx.onSystemEvent(event, fn)  return track(adapter.onSystemEvent(event, fn)) end

    -- UI (scope-tracked) -------------------------------------------------------
    ---@param opts table searchable picker; see adapter.chooser
    ---@return Handle
    function ctx.chooser(opts)   return track(adapter.chooser(opts)) end
    ---One-shot "pick an action" dialog. `onChoose` receives the chosen row's
    ---stable id (or its 1-based index when the row declares none) -- NOT the
    ---label. Dismissal passes nil alone. See adapter.askChoice for why.
    ---askChoice, askWindows, askText and chat leave the scope by themselves when
    ---they end (see trackPanel); stop() is only for closing one early.
    ---@param opts { title: string?, infos: string[]?, actions: (ChoiceAction|string)[], onChoose: fun(choiceId: string|integer|nil, label: string?) }
    ---@return Handle handle -- also carries dismiss()
    function ctx.askChoice(opts) return trackPanel(adapter.askChoice, opts, "onChoose") end
    -- One-shot multi-select picker (rows optionally grouped under a header with a
    -- whole-group Deck button; see adapter.askWindows).
    function ctx.askWindows(opts) return trackPanel(adapter.askWindows, opts, "onChoose") end
    function ctx.askText(opts)   return trackPanel(adapter.askText, opts, "onSubmit") end
    -- A floating chat window (see adapter.chat); the feature keeps the
    -- conversation and hands the whole of it to setMessages after each change.
    -- It leaves the scope on onClose (onSend can fire any number of times).
    function ctx.chat(opts)      return trackPanel(adapter.chat, opts, "onClose") end
    -- `screenFrame` (optional, a ctx.screen.frames() row) pins the banner to
    -- that screen's top edge (else: the key window's screen).
    function ctx.banner(text, screenFrame)
        return track(adapter.banner(text, screenFrame))
    end
    -- Click-through accent BORDER around a window region (Window Deck's member/
    -- hero/ghost markers); { setFrame(f), setStyle(kind), setColor(hex), stop() },
    -- f in top-left global points. kind: "member" | "hero" | "ghost"; color is a
    -- "#RRGGBB" hex (empty = the system accent).
    function ctx.outline(kind, color) return track(adapter.outline(kind, color)) end
    -- Window Deck "container" surface: a full-screen dim scrim on `screenFrame`
    -- (a ctx.screen.frames() row) with a hole per deck window. `dim` is 0..1.
    -- { setHoles(rects), setDim, reanchor, hide, show, stop }; holes/reanchor
    -- take top-left global rects.
    function ctx.scrim(screenFrame, dim)
        return track(adapter.scrim(screenFrame, dim))
    end
    -- Window Deck control card: a small draggable card floating above the scrim
    -- (title + Hero toggle + Exit + mini-map switcher + Rearrange). `opts`:
    -- { title, hint, name, switchHint, heroLabel, exitLabel, rearrangeLabel
    -- (button text, i18n), pos = {x,y}, screen = {x,y,w,h}, switcher = { cols,
    -- colors, hero, onSwitch(i) }, hero, onToggleHero(bool), onRearrange(),
    -- onMove(x,y), onExit() }. Returns { reanchor(pos, screen), setHero(i),
    -- setDirty(bool), setSwitchHint(t), setCells(colors, dead, cols), hide,
    -- show, stop }. setCells' `dead` marks cells whose window closed; `cols` is
    -- only passed when the cell COUNT changed (see adapter.deckWidget).
    function ctx.deckWidget(opts) return track(adapter.deckWidget(opts)) end
    function ctx.fanWidget(opts) return track(adapter.fanWidget(opts)) end
    -- Memory Room's overlay (see adapter.roomPanel for the spec shape).
    function ctx.roomPanel(spec, onPick) return track(adapter.roomPanel(spec, onPick)) end
    function ctx.progressBar()   return track(adapter.progressBar()) end
    function ctx.usageWidget(screenIndex) return track(adapter.usageWidget(screenIndex)) end
    -- enter a modal hotkey group (see platform/modal.lua); stop() exits.
    -- Default the mode's sticky modifiers to the ones the entering hotkey held
    -- (registry records ctx._leaderMods/_leaderKey around a manual hotkey fire), so
    -- a bare modal key ALSO matches with the leader (e.g. Hyper) still held -- the
    -- user need not release Caps before the key. stickyExceptKey is the entry key,
    -- excluded from twinning so the entry hotkey itself stays reachable (its own
    -- re-press, e.g. a toggle-off). A feature may set either field to override.
    function ctx.modal(spec)
        if spec.stickyMods == nil then spec.stickyMods = ctx._leaderMods end
        if spec.stickyExceptKey == nil then spec.stickyExceptKey = ctx._leaderKey end
        return track(modal.enter(spec))
    end

    -- apps (Phase 3 will namespace these into ctx.app.*) -----------------------
    function ctx.appIcon(bundleID)  return adapter.appIcon(bundleID) end
    -- Installed applications ({name, bundleId, path} rows) by a plain directory
    -- scan -- never Spotlight. Synchronous; gated by the "apps" capability.
    ---@return { name: string, bundleId: string, path: string }[]
    function ctx.installedApps() return adapter.installedApps() end
    function ctx.frontmostApp()     return adapter.frontmostApp() end
    -- { name, bundleId } of the frontmost app -- the stable bundle id lets a
    -- feature identify the focused window without the locale-sensitive name.
    function ctx.frontmostAppInfo() return adapter.frontmostAppInfo() end
    function ctx.onAppActivated(fn) return track(adapter.onAppActivated(fn)) end
    -- Accessibility permission gate -- stays TOP-LEVEL (a gate, not a domain).
    function ctx.axTrusted()        return adapter.axTrusted() end
    function ctx.axPrompt()         return adapter.axPrompt() end

    -- window / screen / mouse domains -----------------------------------------
    -- Namespaced sub-tables (was a flat ctx.<verb>Window... surface). ctx.window
    -- .setFrame routes through window_ops (focused-window move + pointer-follow);
    -- the rest are thin adapter pass-throughs. New pure-Lua window helpers
    -- (tiling/grid, ported onto platform.windows math) will surface here too.
    ctx.window = {}
    -- Routed through window_ops so window_history captures the snapshot (lets a
    -- following setFrameFor batch resolve before-frames without re-listing).
    ---Every standard window, in front-to-back STACKING order -- not focus recency:
    ---activating an app lifts all of its windows at once, so they come out clumped
    ---by app (window_switcher keeps its own focus history). Returns {} when the
    ---Accessibility permission is missing -- check axTrusted()/axPrompt() to
    ---onboard rather than treating empty as "no windows".
    ---@return WindowInfo[]
    function ctx.window.list()           return window_ops.list() end
    -- Bundle ids the LAST ctx.window.list() could not read (AX timeout), so a
    -- feature tracking windows across listings can tell "this window closed" from
    -- "its app went quiet" instead of guessing. Empty on a clean listing.
    function ctx.window.droppedApps()    return adapter.windowsDroppedApps() end
    ---@param id integer from a CURRENT list() -- ids die at the next list
    ---@return boolean
    function ctx.window.focus(id)        return adapter.focusWindow(id) end
    ---@return FocusedFrame|nil nil when there is no focused window / no permission
    function ctx.window.frame()          return adapter.focusedWindowFrame() end
    ---@return string|nil
    function ctx.window.title()          return adapter.focusedWindowTitle() end
    ---Move/resize the FOCUSED window. Routed through window_ops, so this is the
    ---one placement path that also applies the pointer-follows-window policy.
    ---@param f Frame
    ---@return boolean
    function ctx.window.setFrame(f)      return window_ops.setFrame(f) end
    ---@param b boolean
    ---@return boolean
    function ctx.window.setFullscreen(b) return adapter.setFocusedWindowFullscreen(b) end
    -- Place a SPECIFIC listed window by id (batch layout, e.g. Window Deck).
    -- Bypasses window_ops on purpose: a multi-window layout must NOT yank the
    -- pointer to follow one of them (the rules engine's layout effect follows
    -- the same rule). Ids are only valid until the next list() -- re-list right
    -- before a placement batch. Returns true on success. Routed through window_ops
    -- so the move is recorded for undo (window_history), still bypassing pointer-follow.
    ---@param id integer from a CURRENT list() -- re-list before a placement batch
    ---@param f Frame
    ---@return boolean
    -- `norecord`: this write is a window mode restoring its own captured layout,
    -- so it must not become an undoable step (see window_ops.setFrameFor).
    function ctx.window.setFrameFor(id, f, norecord)
        return window_ops.setFrameFor(id, f, norecord)
    end
    -- Call after a mode has restored its members: drops the pending undo group,
    -- which by then can only describe the mode's own arrangement.
    function ctx.window.forgetPendingLayout() return window_ops.forgetPendingLayout() end
    -- Raise a listed window above others WITHOUT activating its app or moving the
    -- pointer -- a surgical AXRaise (no same-app-sibling drag, no app activation,
    -- so no spurious focus events; see adapter.raiseWindow). Window Deck keeps the
    -- deck above non-deck windows with this. Ids valid only until the next list().
    function ctx.window.raise(id) return adapter.raiseWindow(id) end
    -- Bring EVERY window of a running app (by bundle id) above other apps'
    -- windows, keeping their order among themselves, the way Cmd-Tab does: one
    -- call, never a per-window raise pass. Activates the app. False if not running.
    ---@param bundleID string
    ---@return boolean
    function ctx.window.frontApp(bundleID) return adapter.frontAppWindows(bundleID) end
    -- Subscribe to focused-window changes (within-app switches app activation
    -- can't see). Scope-tracked; fn() is a bare pulse -- re-list to see who's
    -- focused now. Needs Accessibility.
    ---@param fn fun() a bare pulse -- re-list to see who is focused now
    ---@return Handle
    function ctx.window.onFocusChanged(fn) return track(adapter.onFocusedWindowChanged(fn)) end
    -- Subscribe to window move/resize events for the given apps: fn(info) gets
    -- { bundleID, title, wid, x, y, w, h } (top-left global). Fires for the
    -- caller's own AX moves too -- guard your own echoes. Needs Accessibility.
    ---@param bundleIds string[] apps to watch
    ---@param fn fun(info: { bundleID: string, title: string, wid: integer, x: number, y: number, w: number, h: number })
    ---@return Handle
    function ctx.window.onFramesChanged(bundleIds, fn)
        return track(adapter.onWindowFramesChanged(bundleIds, fn))
    end
    -- The focused window's stable CGWindowID (0/nil = unresolvable) -- same
    -- identity as the `wid` field on ctx.window.list() rows.
    ---@return integer|nil wid 0/nil = unresolvable
    function ctx.window.focusedWid() return adapter.focusedWindowWid() end
    -- Undo the most-recent window LAYOUT change (single-step): restore every window
    -- a snap / screen-swap / deck move just repositioned, and the pointer with them.
    -- Returns the count restored and the count that REFUSED the move back; 0, 0 is
    -- nothing to undo. When every window refused, the undo stays pending, so the
    -- same call can be retried. Powers window_rewind.
    ---@return integer restored windows moved back
    ---@return integer refused windows still open that did not take the move back
    function ctx.window.undoLast() return window_ops.undoLast() end
    --- The key that undoes the last window change, for a message to name
    --- ("⌃⌥⌘Z"), or nil when Window Rewind is off or its undo is unbound.
    ---@return string?
    function ctx.window.undoShortcut() return window_ops.undoShortcut() end
    -- Keep every window move from now until the handle stops in ONE undo step --
    -- for an action that places a window in several steps (Window Grid moves it on
    -- each cell key), so undo puts it back where it was before the action rather
    -- than one step earlier. Scope-tracked: disabling the feature releases it.
    ---@return Handle
    function ctx.window.holdUndoGroup() return track(window_ops.holdUndoGroup()) end
    -- Turn window-layout history recording on/off. window_rewind's start/stop calls
    -- this so the recording cost is paid only while that feature is enabled.
    function ctx.window.enableHistory(on) window_ops.setHistoryEnabled(on) end

    -- Target for a window action whose reach is not one display (window rewind's
    -- undoLast restores whatever the last layout change touched, which may span
    -- screens): matches a mode holding ANY screen.
    ctx.window.ANY_SCREEN = window_ops.ANY_SCREEN

    -- How long to wait after an evicted mode's restore is DISPATCHED before the
    -- newcomer may look at the screen. AX applies a frame asynchronously and
    -- reports no completion, so a timer is the only mechanism there is; 0.3s is
    -- the value the window features already settle on (window_deck's settle guard,
    -- window_fan's settle timer). Without the wait the newcomer lists the frames
    -- the OUTGOING mode put there and captures them as the layout to restore --
    -- the exact defect the lease exists to prevent, reintroduced by the fix.
    local EXCLUSIVE_SETTLE_SECONDS = 0.3

    -- Ask for exclusive use of a screen's windows, then run `onGranted`.
    --
    -- One call does the whole dance -- arbitrate, ask, evict, settle, CLAIM --
    -- because splitting it is what opens the gaps: between a grant and a later
    -- claim the slot reads empty, so a second mode is let in with no prompt and
    -- goes on to capture the first one's arrangement as its "original layout".
    -- By the time `onGranted` runs the lease is ALREADY held, and the handle it
    -- receives is the release.
    --
    -- EXACTLY ONE RESOLUTION, ALWAYS. Every path ends in `onGranted` or in
    -- `opts.onDenied`, never in silence: a caller that latches state before
    -- asking (Window Deck sets `st.picking` so the toggle cannot re-enter while a
    -- panel is open) has no other way to unwind, and a request that simply
    -- evaporates leaves that latch set -- which reads to the user as a shortcut
    -- that has stopped working, with nothing on screen to explain it. There are
    -- four ways to be denied: the user cancels, an arbitration is already in
    -- flight, a mode named no real screen, and the request lost a claim race.
    --
    -- `onEvict` present = the caller is a MODE (it will hold the screen until it
    -- releases). Absent = a one-shot mover (Window Snap, the rewind): it still
    -- waits for any incumbent to be gone and settled, but claims nothing, and
    -- `onGranted` gets nil.
    --
    -- The dialog is only ever shown for ANOTHER feature's mode. A caller that
    -- already holds the screen is re-granted silently with a FRESH handle -- so
    -- always store the handle you are given and drop the previous one.
    ---@param opts { screen: table|integer|string|nil, onEvict: fun()|nil, onDenied: fun()|nil }
    ---@param onGranted fun(lease: Handle|nil)
    function ctx.window.requestExclusive(opts, onGranted)
        local function deny(why)
            ctx.log("exclusive: denied -- " .. why)
            if opts.onDenied then opts.onDenied() end
        end

        local s = opts and opts.screen
        ---@type integer|string|nil
        local idx
        if type(s) == "table" then idx = s.index else idx = s end
        -- A MODE must name a real display -- it is about to hold one, and it
        -- cannot hold "whichever screen answers". ANY_SCREEN and an unresolvable
        -- screen are both refusals for it.
        if opts.onEvict and type(idx) ~= "number" then
            return deny("a mode must name a real screen, got " .. tostring(idx))
        end
        -- A one-shot MOVER with no resolvable screen runs UNGATED rather than not
        -- at all. Refusing here would turn "we could not tell which display this
        -- window is on" into a shortcut that silently does nothing, which is a
        -- worse failure than the layout drift the gate exists to prevent.
        if not idx then
            ctx.log("exclusive: screen unresolved -- running ungated")
            return onGranted(nil)
        end
        local name = i18n.tFeature(m.id, "name", m.name or m.id)

        -- BEFORE the holder lookup, not after. Across an eviction the slot is
        -- already empty while the outgoing mode's restore is still being written,
        -- so the uncontended fast path below would read "free" and grant against
        -- frames that are about to change underneath it.
        if window_ops.arbitrating() then
            return deny("an arbitration is already in flight")
        end

        -- Who is in the way. Resolved ONCE, here, and evicted by these exact rows
        -- later: the dialog is async, so a second scan at answer time can return a
        -- different set and tear down a mode the user was never asked about.
        local blocking = {}
        if idx == window_ops.ANY_SCREEN then
            for _, row in ipairs(window_ops.heldScreens()) do
                if row.holder.id ~= m.id then blocking[#blocking + 1] = row end
            end
        elseif type(idx) == "number" then
            local holder = window_ops.modeHolder(idx)
            if holder and holder.id ~= m.id then
                blocking[1] = { key = idx, holder = holder }
            end
        end

        local function claimAndRun()
            local lease = nil
            if opts.onEvict and type(idx) == "number" then
                lease = track(window_ops.claimMode(idx, m.id, name, opts.onEvict))
            end
            onGranted(lease)
        end
        if #blocking == 0 then return claimAndRun() end

        -- ANY_SCREEN is blocked by a mode on any display and must clear them ALL:
        -- the actions that use it (the rewind's undo, the screen-swap) reach more
        -- than one display, so leaving the second mode standing would mean the
        -- guard does not hold in the very case it was added for.
        local names = {}
        for i, row in ipairs(blocking) do names[i] = row.holder.name end
        local busy = table.concat(names, ", ")

        local arb = window_ops.beginArbitration()
        if not arb then return deny("lost the arbitration race") end
        arb = track(arb)   -- scope-tracked: teardown must be able to free the slot

        ctx.askChoice {
            title = ctx.t("window.modeBusy", "%1$s is using this screen", busy),
            infos = { ctx.t("window.modeBusyInfo",
                "%1$s needs this screen to itself. Quitting %2$s puts its windows back "
                .. "where they were.", name, busy) },
            actions = {
                { id = "quit", label = ctx.t("window.modeBusyQuit", "Quit %1$s and continue", busy) },
                { id = "cancel", label = ctx.t("window.modeBusyCancel", "Cancel") },
            },
            onChoose = function(choice)
                if choice ~= "quit" then
                    arb.stop()
                    return deny(busy .. " keeps the screen (cancelled)")
                end
                local evicted = 0
                for _, row in ipairs(blocking) do
                    if window_ops.evictHolder(row.key, row.holder.token) then
                        evicted = evicted + 1
                    end
                end
                ctx.log("exclusive: evicted " .. evicted .. " of " .. #blocking
                    .. " for " .. m.id .. " -- settling " .. EXCLUSIVE_SETTLE_SECONDS .. "s")
                -- The arbitration slot stays TAKEN across the settle: no holder
                -- remains, and a request granted inside this window would list
                -- frames the restore has not finished writing.
                ctx.afterSeconds(EXCLUSIVE_SETTLE_SECONDS, function()
                    arb.stop()
                    claimAndRun()
                end)
            end,
        }
    end

    ctx.screen = {}
    ---Visible frame of every screen, primary first. `screenIndex` arguments
    ---elsewhere in this API index into THIS list.
    ---@return ScreenFrame[]
    function ctx.screen.frames()         return adapter.screenFrames() end
    -- Spatial display picker (the "Arrange Displays"-style map: each display drawn
    -- at its real position with name/resolution/window-count). Reusable: set
    -- `selectCount` (2 for Window Snap's swap pair, 1 for a "which display?" pick)
    -- and `preselect` defaults (pass the "sticky" display LAST). onPick gets the
    -- 1-based selected indices as an array. An optional `extraLabel` adds a
    -- secondary-action button (e.g. Window Deck's "Restore last deck") whose press
    -- calls `onExtra`. Scope-tracked; one-shot (frees itself on pick/cancel/extra).
    -- See adapter.pickDisplays for the full opts.
    function ctx.screen.pickDisplay(opts) return track(adapter.pickDisplays(opts)) end

    ctx.mouse = {}
    ---@return { x: number, y: number } top-left-origin global points
    function ctx.mouse.position()        return adapter.mousePosition() end
    ---@param x number
    ---@param y number
    function ctx.mouse.setPosition(x, y) adapter.setMousePosition(x, y) end
    ---@param seconds number how long the locator ripple stays up
    function ctx.mouse.locate(seconds)   adapter.locateMouse(seconds) end

    -- data files (durable feature-owned storage) ---------------------------------
    function ctx.dataDir()                return adapter.dataDir() end
    function ctx.homeDir()                return adapter.homeDir() end
    function ctx.mkdir(path)              return adapter.mkdir(path) end
    function ctx.removeSubdir(base, rel, headers) return adapter.removeSubdir(base, rel, headers) end
    function ctx.fileRead(path)           return adapter.fileRead(path) end
    function ctx.fileWrite(path, text)    return adapter.fileWrite(path, text) end
    function ctx.fileAppend(path, line)   return adapter.fileAppend(path, line) end
    function ctx.fileExists(path)         return adapter.fileExists(path) end

    -- clipboard ----------------------------------------------------------------
    function ctx.pasteboardRead()      return adapter.pasteboardRead() end
    function ctx.pasteboardWrite(text) return adapter.pasteboardWrite(text) end
    -- For anything the feature GENERATED as a secret. A plain pasteboardWrite
    -- leaves it an ordinary clip, and Clipboard History then writes it to disk
    -- in plaintext -- the exclusion it applies to password managers only fires
    -- on the marker this sets.
    function ctx.pasteboardWriteConcealed(text) return adapter.pasteboardWriteConcealed(text) end
    function ctx.pasteboardInfo()      return adapter.pasteboardInfo() end
    -- Check the generation on both sides of a possibly lazy pasteboard read.
    -- Pollers and selection capture skip unchanged or marked text without reading it.
    function ctx.pasteboardSnapshot(previous, allowConcealed)
        local info = adapter.pasteboardInfo()
        if not info or info.change == previous then return end
        if info.concealed and not allowConcealed then return nil, info end
        local text = adapter.pasteboardRead()
        local after = adapter.pasteboardInfo()
        if after and after.change == info.change and after.concealed == info.concealed then
            return text, info
        end
    end

    -- A timer, chooser or network reply can outlive the paste destination.
    -- Window IDs are zero when Accessibility cannot resolve the target.
    function ctx.pasteTarget()
        -- The cross-process window query can block. Discard the entire sample
        -- if the clipboard or front app changed while waiting for it.
        local before = adapter.pasteboardInfo()
        local app = ctx.frontmostAppInfo().bundleId
        local wid = ctx.window.focusedWid()
        if not before or app ~= ctx.frontmostAppInfo().bundleId then return nil end
        local after = adapter.pasteboardInfo()
        if not after or after.change ~= before.change then return nil end
        return { app = app, wid = wid, change = after.change }
    end

    -- network / files / wallpaper -----------------------------------------------
    -- ASYNC ONE-SHOTS, all scope-tracked. Each returns a handle whose stop()
    -- cancels the work in flight and drops the pinned callback, so disabling a
    -- feature mid-request means it never hears back -- "disabled" has to mean
    -- disabled. (bing_daily chains httpGet -> downloadFile -> setWallpaper; an
    -- untracked chain still changed the wallpaper after the user turned it off.)
    -- Callers may ignore the handle: teardown stops it either way, and a call that
    -- completes normally retires its own scope entry (see trackOneShot).
    function ctx.httpGet(url, headers, cb)
        return trackOneShot(function(f) return adapter.httpGet(url, headers, f) end, cb)
    end
    function ctx.httpPost(url, headers, body, cb)
        return trackOneShot(function(f) return adapter.httpPost(url, headers, body, f) end, cb)
    end
    function ctx.httpRequest(url, method, headers, body, cb)
        return trackOneShot(function(f)
            return adapter.httpRequest(url, method, headers, body, f)
        end, cb)
    end
    function ctx.downloadFile(url, path, cb)
        return trackOneShot(function(f) return adapter.downloadFile(url, path, f) end, cb)
    end
    function ctx.setWallpaper(path, mode)      return adapter.setWallpaper(path, mode) end
    function ctx.cacheDir()                    return adapter.cacheDir() end

    -- Run another program; cb(status, stdout, stderr). Gated by `exec`.
    --
    -- Same async one-shot contract as the requests above. `path` is ABSOLUTE and
    -- `args` an argv array -- no shell, so nothing expands `~`, `*`, `|` or a
    -- `$VAR`, and a command built from user text cannot turn a quoting mistake
    -- into an injection. Output is capped per stream (the seam logs a
    -- truncation); a command producing more should write to a file.
    --
    -- `status` is the exit code, nil if the program could not be launched, or
    -- NEGATIVE if it was killed by signal -status -- a timeout or a teardown,
    -- not a code the command chose.
    ---@param path string    absolute executable path, e.g. "/usr/bin/git"
    ---@param args string[]|nil
    ---@param cb fun(status: integer|nil, stdout: string, stderr: string)
    function ctx.run(path, args, cb)
        return trackOneShot(function(f) return adapter.run(path, args, f) end, cb)
    end

    -- input / system state / system actions ------------------------------------
    function ctx.now()               return adapter.now() end
    -- Cryptographically secure uniform integer in [min,max] (CSPRNG via the
    -- host) -- use this, never math.random, for anything security-sensitive.
    function ctx.randomInt(min, max) return adapter.randomInt(min, max) end
    function ctx.isModifierHeld(mod) return adapter.isModifierHeld(mod) end
    -- Input synthesis onboards the Accessibility grant the same way
    -- windows.focusedOrAlert does for the window verbs -- prompt, then say which
    -- feature needs what.
    --
    -- Without the grant `CGEvent.post` discards the event and reports nothing: the
    -- action runs, returns success, and types nothing. That is worse than an
    -- error, because it is indistinguishable from a broken app. The window verbs
    -- have always handled this (an empty list is checked and explained); the
    -- typing verbs silently did not, which is why Insert Date/Time looked broken
    -- rather than unpermitted.
    --
    -- Checked HERE, not in the registry: a per-action gate there would also
    -- short-circuit the window features, replacing their situation-specific
    -- onboarding with a generic one. And not in the seam, which has no business
    -- showing UI. `false` is returned so a caller can branch; existing callers
    -- ignore it, exactly as before.
    -- Onboard ONCE per ungranted episode, not once per keystroke.
    --
    -- Features issue synthesis in bursts: text_actions' dictionary lookup fires
    -- three consecutive ctx.keyStroke calls, and each ctx.alert builds its own
    -- centered panel, so an unthrottled gate stacks three identical alerts on the
    -- same point on screen and prompts three times. Reset the moment trust returns,
    -- so a user who grants the permission and comes back is told again if it is
    -- ever revoked.
    local axOnboarded = false
    local function inputAllowed()
        if ctx.axTrusted() then
            axOnboarded = false
            return true
        end
        -- Still refuse the call, just silently after the first explanation.
        if axOnboarded then return false end
        axOnboarded = true
        ctx.axPrompt()
        -- ctx.t does the formatting: the slots are numbered so a locale may
        -- reorder them, and Lua's string.format would RAISE on "%1$s".
        ctx.alert(ctx.t("input.axRequired",
            "%1$s needs the Accessibility permission to type -- grant %2$s in System "
            .. "Settings > Privacy & Security > Accessibility, then try again. If it is "
            .. "already switched on there, quit and reopen %2$s: macOS applies a new "
            .. "grant only on relaunch.",
            m.name or m.id, ctx.appName))
        return false
    end

    function ctx.canPaste(target)
        if not inputAllowed() or not target or target.app == "" or target.wid == 0 then
            return false
        end
        local current = ctx.pasteTarget()
        return current ~= nil and target.change == current.change
            and target.app == current.app and target.wid == current.wid
    end

    local function canSend(target)
        if target then return ctx.canPaste(target) end
        return inputAllowed()
    end
    function ctx.keyStroke(mods, key, target)
        if not canSend(target) then return false end
        adapter.keyStroke(mods, key, target)
        return true
    end
    function ctx.typeText(text, target)
        if not canSend(target) then return false end
        adapter.typeText(text, target)
        return true
    end
    function ctx.openURL(url)         return adapter.openURL(url) end
    function ctx.activateApp(name)    return adapter.activateApp(name) end
    -- The return is only "is such an app installed"; `cb` hears how the async
    -- launch ended -- cb(true) or cb(false, reason) -- tracked like every one-shot,
    -- so a feature disabled mid-launch never hears back.
    ---@param cb? fun(ok: boolean, reason: string?)
    ---@return boolean found
    function ctx.launchOrFocusApp(id, cb)
        if cb == nil then return (adapter.launchOrFocusApp(id)) end
        local found = false
        local h = trackOneShot(function(f)
            local ok, raw = adapter.launchOrFocusApp(id, f)
            found = ok
            return raw or { stop = function() end }
        end, cb)
        if not found then h.stop() end   -- nothing in flight: retire the scope entry
        return found
    end
    function ctx.focusBrowserTab(pattern, fallbackURL)
        return adapter.focusBrowserTab(pattern, fallbackURL)
    end
    function ctx.focusSafariTab(pattern, fallbackURL)
        return adapter.focusSafariTab(pattern, fallbackURL)
    end
    function ctx.defaultBrowser()    return adapter.defaultBrowser() end
    function ctx.openSiteApp(pattern, url)
        return adapter.openSiteApp(pattern, url)
    end
    -- `incognito` (a private window) is Chromium-only and returns false when the
    -- browser cannot do it -- never a normal window; see adapter.openSite.
    function ctx.openSite(bundleId, profile, app, url, incognito)
        return adapter.openSite(bundleId, profile, app, url, incognito)
    end
    function ctx.isAppRunning(name)  return adapter.isAppRunning(name) end
    -- Async out-of-process reads; scope-tracked one-shots (see the network note).
    function ctx.browserListTabs(app, cb)
        return trackOneShot(function(f) return adapter.browserListTabs(app, f) end, cb)
    end
    function ctx.browserFocusTab(app, tabId, winId, url, tabIndex, cb)
        return trackOneShot(function(f)
            return adapter.browserFocusTab(app, tabId, winId, url, tabIndex, f)
        end, cb)
    end
    -- ASYNC: cb(url|nil). Tracked like the other one-shots so a feature disabled
    -- mid-flight never receives the answer.
    function ctx.browserActiveURL(app, cb)
        return trackOneShot(function(f) return adapter.browserActiveURL(app, f) end, cb)
    end
    function ctx.extractFavicons(outDir, domains, cb)
        return trackOneShot(function(f) return adapter.extractFavicons(outDir, domains, f) end, cb)
    end
    -- Seconds since the last keyboard/mouse input. It runs on the WALL CLOCK and
    -- keeps counting straight through system sleep, and the thing that wakes a Mac
    -- (lid, power button, Touch ID) is not one of the input events that reset it --
    -- so on the first polls after a wake this reads the WHOLE absence, with the
    -- user sitting right there. Anything acting on idleness across a sleep/wake
    -- boundary must bound it by the time since the wake (display_off's `wokeAt`
    -- clamp) or by the interval it is measuring (usage_stats' elapsed guard).
    function ctx.idleSeconds()       return adapter.idleSeconds() end
    -- Name of a process holding the display awake (video playback, a call, a
    -- presentation), or nil. ALWAYS pair this with idleSeconds before acting on
    -- idleness: no-input does not mean nobody-is-there.
    ---@return string|nil
    function ctx.displaySleepPrevented() return adapter.displaySleepPrevented() end
    function ctx.systemSleep()       adapter.systemSleep() end
    -- Gated like keyStroke/typeText/mediaKey: locking posts ctrl-cmd-Q through the
    -- same CGEvent path, and without the grant the event is discarded in silence.
    -- A lock is the one verb where that silence is worst -- the user walks away.
    ---@return boolean locked
    function ctx.lockScreen()
        if not inputAllowed() then return false end
        return adapter.lockScreen()
    end
    function ctx.displaySleep()      adapter.displaySleep() end
    function ctx.startScreensaver()  adapter.startScreensaver() end
    function ctx.setAppearance(mode) return adapter.setAppearance(mode) end
    function ctx.adjustVolume(delta) return adapter.adjustVolume(delta) end
    function ctx.toggleMute()        return adapter.toggleMute() end
    -- Gated like the other two synthesis verbs: a media key is posted with the
    -- same CGEvent path and is discarded just as silently without the grant.
    function ctx.mediaKey(name)
        if not inputAllowed() then return false end
        adapter.mediaKey(name)
        return true
    end

    -- CAPABILITY GATE ----------------------------------------------------------
    -- Withhold every tiered method the feature did not declare (see
    -- manifest.CAPABILITY_METHODS). This runs LAST, once the whole surface is
    -- built, so the map is checked against the real ctx rather than against the
    -- order things happen to be defined in.
    --
    -- Denied methods are replaced by a raising stub, NOT deleted. A missing
    -- method fails as "attempt to call a nil value (field 'httpGet')" from
    -- somewhere inside the feature -- true, useless, and easy to misread as a
    -- typo. The stub names the feature, the method, the capability, and the file
    -- to edit, which is the difference between a five-second fix and a debugging
    -- session. It is also the backstop for calls the static guard cannot see
    -- (dynamic dispatch, or a platform helper like favicons reaching through a
    -- ctx it was handed).
    for cap, methods in pairs(manifest.CAPABILITY_METHODS) do
        local granted = manifest.hasCapability(m, cap)
        for _, name in ipairs(methods) do
            -- A name here that is not on ctx would gate NOTHING and never be
            -- noticed -- the failure mode of every allowlist that is written by
            -- hand. Fail on the spot instead.
            assert(ctx[name] ~= nil,
                "capability map names ctx." .. name .. " (" .. cap .. "), which does not exist")
            if not granted then
                -- Name the file that actually exists. An EXTENSION lives in the
                -- user's own folder, and `exec` is for extensions, so pointing at
                -- app/features/<id>/ would send its author to a path this
                -- install does not have.
                local where = m.extensionDir
                    and (m.extensionDir .. "/feature.json")
                    or ("app/features/" .. m.id .. "/feature.json")
                ctx[name] = function()
                    error(("feature '%s' called ctx.%s without the '%s' capability -- add "
                        .. '"capabilities": ["%s"] to %s')
                        :format(m.id, name, cap, cap, where), 2)
                end
            end
        end
    end

    -- capability-gated extras (stateless; no scope handle to track) ------------
    if extra then
        for k, v in pairs(extra) do
            assert(ctx[k] == nil, "capability method '" .. k .. "' shadows a core ctx method")
            ctx[k] = v
        end
    end

    return ctx, scope
end

return M
