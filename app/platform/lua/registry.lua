-- platform/registry.lua
--
-- The registry knows every available feature, which ones are enabled, and is
-- responsible for a feature's lifecycle:
--
--   enable  -> start(ctx) if the feature is a service, then bind a trigger for
--              each of its declared actions (a plugin may have several -- each
--              independently rebindable)
--   disable -> optional stop(ctx), then scope teardown -- every handle the
--              feature created through ctx is stopped by the platform
--
-- Enabled-state, option values, and per-action trigger overrides persist via
-- the adapter, keyed by feature id (+ action id), so a restart restores exactly
-- what the user selected.

local adapter   = require("platform.adapter")
local manifest  = require("platform.manifest")
local triggers  = require("platform.triggers")
local keyclaims = require("platform.keyclaims")
local ctxlib    = require("platform.ctx")
local options   = require("platform.options")
local json      = require("platform.json")
local capscan   = require("platform.capscan")
local i18n      = require("platform.i18n")
local window_ops = require("platform.window_ops")
local feature_stats = require("platform.feature_stats")
-- The READ MODEL (localized metadata, describe(), the command list, the Hyper
-- legend). Split out so this file is lifecycle only; wired to live state via
-- view.configure at the bottom. See registry_view.lua for the direction rule.
local view      = require("platform.registry_view")

-- Defined below (a thin delegation to view.commandList). Injected into the ctx
-- of features holding the "commands" capability as ctx.commands().
local buildCommandList

local registry = {}

local features = {}   -- id -> manifest
local bound    = {}   -- id -> { ctx, scope } (when enabled)
local catalog  = {}   -- the module-name list, remembered so reload() can re-run it
local discoverDir = nil   -- when set, the catalog is re-scanned from disk on reload
local extensionsDir = nil -- resolved hammerdeck.extensionsDir (user extensions root);
                          -- re-resolved from the setting on every loadExtensions()

-- Quarantine bookkeeping: a broken plugin must never take the whole app down.
local loadFailures  = {}   -- list of { source, id?, error } -- never registered
local startFailures = {}   -- id -> error string -- registered but failed to start

local function enabledKey(id) return "hammerdeck.enabled." .. id end

-- Localized metadata + every read-model projection live in registry_view.lua
-- (CODE-9). Aliased locally because the lifecycle code below also names actions
-- for its notify/flash/menu surfaces -- the view owns the wording, this file
-- just uses it.
local locName        = view.locName
local locDesc        = view.locDesc
local locActionLabel = view.locActionLabel
local locActionField = view.locActionField
local commandLabel   = view.commandLabel

-- feature.json fields overlaid onto the manifest at register time. Only these:
-- an unknown key in feature.json is IGNORED rather than merged, so a typo can't
-- silently redefine part of the manifest.
local META_FIELDS = {
    "name", "version", "description", "summary", "category", "context", "order",
    "requires", "recommended", "page", "preference", "icon", "defaultEnabled",
    "selfEvident", "preview",
    -- What the feature is allowed to reach (see manifest.CAPABILITY_METHODS).
    -- feature.json is its HOME: the declarative file a reader opens to see what a
    -- feature can do, without reading its Lua. A synthetic test feature with no
    -- feature.json on disk may still declare it in the manifest table (this
    -- overlay only replaces the key when the JSON actually carries one).
    "capabilities",
}

--- Read the feature's co-located feature.json, or nil if absent. `baseDir` is
--- the feature's own folder -- defaults to the built-in catalog location
--- (<appdir>/features/<id>); a user EXTENSION passes its folder under the
--- extensions root instead (m.extensionDir, set by registry.load). Read with
--- plain io (like the module loader / require), NOT via the adapter seam:
--- feature.json is a co-located build-time asset, read once at feature-load time.
local function readFeatureMeta(id, baseDir)
    local path = (baseDir or (require("loader").appdir .. "/features/" .. id))
        .. "/feature.json"
    local f = io.open(path, "r")
    if not f then return nil end
    local raw = f:read("*a")
    f:close()
    local data, err = json.decode(raw)
    assert(data ~= nil, "feature.json at " .. path .. " is not valid JSON: " .. tostring(err))
    assert(type(data) == "table" and #data == 0,
        "feature.json at " .. path .. " must be a JSON object (not an array or scalar)")
    return data
end

-- Overlay a feature's feature.json metadata onto its manifest table, if present.
local function applyFeatureMeta(m)
    if type(m) ~= "table" or type(m.id) ~= "string" then return end
    local meta = readFeatureMeta(m.id, m.extensionDir)
    if not meta then return end
    for _, k in ipairs(META_FIELDS) do
        if meta[k] ~= nil then m[k] = meta[k] end
    end
end

-- The option-setting key for a feature's option value (mirrors ctx.opt's read
-- path, hammerdeck.opt.<id>.<key>), used to feed a feature's dynamicActions hook.
local function optSettingKey(id, key) return "hammerdeck.opt." .. id .. "." .. key end

-- Expand a feature's dynamicActions(read) hook into extra actions appended to
-- m.actions, BEFORE manifest.validate runs (so the generated actions get the same
-- id-uniqueness / run checks as static ones). The REGISTRY -- not the feature --
-- reads the stored option value (a feature must never touch the adapter seam),
-- passing a reader scoped to this feature's option namespace. This is the
-- sanctioned way a feature derives actions from its own persisted data (e.g.
-- window_snap turning each placement preset into a bindable action). Re-runs on
-- every register (incl. reload()), so a fresh module's static list is expanded
-- anew from the CURRENT setting -- no stale or double-appended actions. A hook
-- throw propagates to registry.load's pcall (which quarantines the feature); the
-- hook itself should be tolerant so a corrupt setting yields no actions rather
-- than disabling the feature.
local function expandDynamicActions(m)
    if type(m) ~= "table" or type(m.dynamicActions) ~= "function" then return end
    local read = function(key)
        return adapter.getSetting(optSettingKey(m.id, key), manifest.defaultFor(m, key))
    end
    local extra = m.dynamicActions(read)
    if type(extra) ~= "table" then return end
    m.actions = m.actions or {}
    for _, a in ipairs(extra) do
        -- Tag as dynamic so the config UI can hide it from the generic per-action
        -- trigger sections: a dynamic action (e.g. a window_snap placement preset)
        -- is created + bound by the OPTION editor that owns it (the Saved
        -- placements list, with its inline shortcut), so a second system-style
        -- "Trigger -- X" section would just duplicate it.
        a.dynamic = true
        m.actions[#m.actions + 1] = a
    end
end

-- Register a feature module (its validated manifest). First overlays the
-- feature's co-located feature.json (applyFeatureMeta), then expands any
-- dynamicActions hook, so it now also reads a file and a setting and THROWS on
-- malformed JSON / a non-object root -- on top of throwing on a bad manifest or
-- duplicate id. Callers that must survive a broken plugin use registry.load()
-- (below), which quarantines all of those throws.
function registry.register(m)
    applyFeatureMeta(m)
    expandDynamicActions(m)
    manifest.validate(m)
    assert(not features[m.id], "duplicate feature id: " .. m.id)
    features[m.id] = m
    -- An extension's i18n/ lives in the user's folder, not <appdir>/features/<id>;
    -- map it every register (i18n.configure -- the freshWorld/reload reset --
    -- clears the map, and re-registration is what repopulates it).
    if m.extension and m.extensionDir then
        i18n.setFeatureRoot(m.id, m.extensionDir)
    end
    return m
end

-- Load + register one catalog module under quarantine. A broken module (require
-- error, validate failure, duplicate id) is recorded and skipped instead of
-- aborting the boot; the rest of the catalog still loads. Returns the manifest
-- on success, nil on failure.
function registry.load(source)
    local extName = source:match("^extensions%.(.+)$")
    local okReq, mod = pcall(require, source)
    if not okReq then
        loadFailures[#loadFailures + 1] = { source = source, error = tostring(mod) }
        adapter.log("feature load FAILED [" .. source .. "]: " .. tostring(mod))
        return nil
    end
    if extName then
        -- The folder name IS the module namespace (extensions.<folder>.*), so a
        -- mismatched manifest id would send every sibling require, feature.json
        -- read and i18n lookup to the wrong folder. Refuse it loudly up front.
        if type(mod) ~= "table" or mod.id ~= extName then
            local got = type(mod) == "table" and tostring(mod.id) or type(mod)
            loadFailures[#loadFailures + 1] = { source = source,
                error = "extension id must equal its folder name '" .. extName ..
                    "' (got '" .. got .. "')" }
            adapter.log("extension load FAILED [" .. source ..
                "]: id '" .. got .. "' != folder '" .. extName .. "'")
            return nil
        end
        -- Provenance, stamped BEFORE register: applyFeatureMeta reads the
        -- extension's own feature.json off extensionDir, and describe() surfaces
        -- the flag so the UI can badge user extensions.
        mod.extension = true
        mod.extensionDir = extensionsDir and (extensionsDir .. "/" .. extName) or nil
    end
    local okReg, err = pcall(registry.register, mod)
    if not okReg then
        loadFailures[#loadFailures + 1] = {
            source = source,
            -- No `id` on an EXTENSION failure record: the likeliest register
            -- failure is a duplicate id shadowing a built-in, and describe()
            -- keys failed rows by id-or-source -- a colliding id would hand
            -- SwiftUI two rows with one identity. The source is unique.
            id = (not extName) and (type(mod) == "table" and mod.id or nil) or nil,
            error = tostring(err),
        }
        adapter.log("feature register FAILED [" .. source .. "]: " .. tostring(err))
        return nil
    end
    return mod
end

-- Load a catalog (list of module names) under quarantine, and remember it so
-- registry.reload() can re-run the same list. The bootstrap calls this once.
function registry.loadCatalog(list)
    catalog = list
    for _, modname in ipairs(list) do registry.load(modname) end
end

-- Scan a directory for feature modules: a subdir holding "<name>/lua/init.lua"
-- yields the module name "features.<name>" (the co-located layout -- there is
-- no flat "<name>.lua" form). Returns a sorted module-name list (the OS scan
-- lives behind the adapter seam).
function registry.discover(dir)
    local mods = {}
    for _, name in ipairs(adapter.discoverFeatures(dir) or {}) do
        mods[#mods + 1] = "features." .. name
    end
    table.sort(mods)
    return mods
end

-- Remember a directory to (re)discover features from. reload() re-scans it, so
-- dropping in a new feature folder + Reload makes it appear (hot-plug).
function registry.setFeatureDir(dir) discoverDir = dir end

-- Discover + load every feature in `dir` (and remember it for reload). The
-- bootstrap calls this instead of a hand-maintained catalog list.
function registry.loadFromDir(dir)
    registry.setFeatureDir(dir)
    registry.loadCatalog(registry.discover(dir))
end

-- The user-extensions folder from the hammerdeck.extensionsDir setting, or nil
-- when unset/blank. Expands a leading "~" (a hand-edited default; the Settings
-- folder picker writes absolute paths) and drops any trailing "/".
local function resolveExtensionsDir()
    local dir = adapter.getSetting("hammerdeck.extensionsDir", nil)
    if type(dir) ~= "string" or dir == "" then return nil end
    if dir == "~" then
        dir = adapter.homeDir()
    elseif dir:sub(1, 2) == "~/" then
        dir = adapter.homeDir() .. dir:sub(2)
    end
    dir = dir:gsub("/+$", "")
    if dir == "" then return nil end
    return dir
end

-- Load USER EXTENSIONS: features the user authored in their own folder
-- (hammerdeck.extensionsDir), laid out exactly like a built-in --
-- <folder>/<id>/lua/init.lua plus optional feature.json and i18n/. Same
-- manifest contract, same ctx, same capability gate; Lua only (an extension
-- cannot contribute a swift/ page). Called at boot and from reload(), which
-- re-resolves the setting -- so picking/clearing the folder in Settings takes
-- effect on the next "Reload Features", no relaunch. Loads are quarantined
-- like the built-in catalog: one broken extension is a red "failed" row, not
-- a dead boot. Returns the number loaded.
function registry.loadExtensions()
    extensionsDir = resolveExtensionsDir()
    -- Always (re)point the loader, nil included: clearing the setting then
    -- reloading must actually detach the extensions.* namespace.
    require("loader").setExtensionsRoot(extensionsDir)
    if not extensionsDir then return 0 end
    local names = adapter.discoverFeatures(extensionsDir) or {}
    table.sort(names)
    local n = 0
    for _, name in ipairs(names) do
        if name:find(".", 1, true) then
            -- A dot would split into extra module-path segments and misresolve.
            loadFailures[#loadFailures + 1] = { source = "extensions." .. name,
                error = "extension folder name must not contain '.'" }
            adapter.log("extension load FAILED [" .. name .. "]: folder name contains '.'")
        elseif registry.load("extensions." .. name) then
            n = n + 1
        end
    end
    adapter.log("extensions: loaded " .. n .. "/" .. #names .. " from " .. extensionsDir)
    return n
end

-- The RESOLVED live extensions folder (tilde-expanded, what the loader is
-- actually using), or nil when the setting is unset. Read-only; the MCP
-- get_extensions_dir tool reports this so an agent writes into the same folder
-- the next reload will scan, rather than re-deriving the path host-side.
function registry.extensionsDir()
    return extensionsDir
end

-- Does this extension's feature.json declare what its code actually reaches?
--
-- The build guards deliberately cover only the first-party catalog, so an
-- extension author gets neither half of that check. The runtime capability gate
-- still fires -- but only when the gated call is REACHED, so an under-declared
-- capability on a rare branch (a retry, an error handler) ships broken and
-- surfaces at a user; and an over-declared one is invisible forever, which is
-- how a capability list rots from a claim into decoration. This answers both
-- before the code runs, which is what closes the agent's write -> verify loop:
-- reload proves it LOADS, this proves it declared itself honestly.
--
-- Walks the REQUIRE GRAPH from init.lua rather than listing the folder: the
-- module graph is what actually executes, it needs no directory-listing surface
-- on the seam, and it reaches the platform modules a feature pulls in -- whose
-- gated calls run through the feature's own ctx and count as its reach
-- (platform.favicons -> network/browser/files).
---@param id string
---@return table report { id, ok, underDeclared, overDeclared, scanned, error? }
function registry.validateExtension(id)
    local m = features[id]
    if not m then return { id = id, ok = false, error = "no such feature: " .. tostring(id) } end
    if not m.extensionDir then
        return { id = id, ok = false, error = "'" .. id .. "' is a built-in, not an extension" }
    end

    local capOf = capscan.capabilityOf()
    local appdir = require("loader").appdir
    local calls, scanned, seen, rawReach, disallowed = {}, {}, {}, {}, {}

    -- Breadth-first over the graph; `seen` keeps a cycle (a <-> b) from spinning
    -- and stops a diamond being scanned twice.
    local queue = { { path = m.extensionDir .. "/lua/init.lua", name = "extensions." .. id } }
    while #queue > 0 do
        local item = table.remove(queue, 1)
        if not seen[item.name] then
            seen[item.name] = true
            local src = adapter.fileRead(item.path)
            if src then
                scanned[#scanned + 1] = item.name
                local c, reqs, raw = capscan.scanSource(src, capOf)
                for name in pairs(c) do calls[name] = true end
                for name, reach in pairs(raw) do rawReach[name] = reach end
                for mod in pairs(reqs) do
                    local owner, leaf = mod:match("^extensions%.([%w_]+)%.([%w_]+)$")
                    local platformMod = mod:match("^platform%.([%w_]+)$")
                    if owner == id then
                        -- This extension's own siblings only. A require naming
                        -- ANOTHER extension is not a supported shape -- the
                        -- loader resolves it against a different root -- so
                        -- following it would attribute someone else's reach.
                        queue[#queue + 1] = { path = m.extensionDir .. "/lua/" .. leaf .. ".lua",
                                              name = mod }
                    elseif platformMod and manifest.FEATURE_REQUIRABLE[platformMod] then
                        -- Only the modules a feature is ALLOWED to require. The
                        -- build guard folds in the same set, and CLAUDE.md's
                        -- promise is that the two callers cannot answer this
                        -- question differently -- following an arbitrary
                        -- `platform.<mod>` here would attribute the seam's own
                        -- io.open, or capscan's RAW_REACH table, to the author.
                        queue[#queue + 1] = { path = appdir .. "/platform/lua/" .. platformMod
                                                     .. ".lua",
                                              name = mod }
                    elseif platformMod then
                        -- REPORTED, not silently skipped. `platform.adapter` is
                        -- the seam: requiring it hands the extension every native
                        -- call with no declaration to check, so a walk that just
                        -- declined to follow it would make the widest possible
                        -- bypass the quietest thing in the report.
                        disallowed[mod] = true
                    end
                end
            end
        end
    end

    local under, over, withdrawn = capscan.compare(calls, m.capabilities, capOf, rawReach)
    local used = {}
    for name in pairs(calls) do used[#used + 1] = name end
    table.sort(used)
    table.sort(scanned)
    -- Reported separately from gatedCallsUsed because the FIX differs. `io.open`
    -- works and needs declaring; `os.execute` is a raising stub, so no
    -- declaration helps and only the rewrite does -- which is why `withdrawn`
    -- fails the verdict on its own. Calling this extension honest while it
    -- cannot run would be the worst answer the tool could give.
    local declarable = {}
    for name, reach in pairs(rawReach) do
        if reach.cap then declarable[name] = reach.cap end
    end
    local blocked = {}
    for mod in pairs(disallowed) do blocked[#blocked + 1] = mod end
    table.sort(blocked)
    return {
        id = id,
        ok = #under == 0 and #over == 0 and #withdrawn == 0 and #blocked == 0,
        underDeclared = json.asArray(under),
        overDeclared = json.asArray(over),
        withdrawn = json.asArray(withdrawn),
        -- Platform modules a feature may not require (manifest.FEATURE_REQUIRABLE).
        -- Not walked, so their reach is absent from the rest of this report --
        -- which is exactly why they have to be named here.
        disallowedRequires = json.asArray(blocked),
        gatedCallsUsed = json.asArray(used),
        rawReach = json.asObject(declarable),
        scanned = json.asArray(scanned),
    }
end

function registry.all()
    local out = {}
    for _, m in pairs(features) do out[#out + 1] = m end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

-- Is a feature REGISTERED this boot (loaded, whatever its enabled-state)? The
-- read `parkReason` needs to tell "your rule points at a feature that is gone"
-- from "the feature is right here and something else parked the rule" -- blaming
-- a present feature sends the user to fix what was never broken, and leaves the
-- real cause with no voice. Enabled-state-independent, like isActionAutomatable.
---@param id string
---@return boolean
function registry.isRegistered(id)
    return features[id] ~= nil
end

function registry.isEnabled(id)
    -- A feature may ship enabled (m.defaultEnabled) -- but that is only the
    -- FALLBACK when the user has never toggled it; an explicit stored choice
    -- (getSetting returns it) always wins, so a user opt-out is never overridden.
    local m = features[id]
    return adapter.getSetting(enabledKey(id), m and m.defaultEnabled or false) == true
end

local function triggerKey(id, actionId)
    return "hammerdeck.trigger." .. id .. "." .. actionId
end

-- The stored (encoded) trigger override for one action, honoring the legacy
-- pre-multi-action key "hammerdeck.trigger.<id>" for single-action features.
local function storedTrigger(m, a)
    local s = adapter.getSetting(triggerKey(m.id, a.id), nil)
    if s == nil and a.id == "main" then
        s = adapter.getSetting("hammerdeck.trigger." .. m.id, nil)
    end
    return s
end

-- One action's chosen trigger: the user's override, else its declared default.
-- Writers are registry.setTrigger / clearTrigger below.
--
-- This is the single read point feeding bind-on-load, describe(), and conflict
-- detection, so the automatable policy is enforced HERE rather than only at the
-- setTrigger write path: a stored override that is an AUTOMATED trigger on an
-- action that is not automatable is ignored (falls back to the declared
-- default, which manifest.validate guarantees is manual-or-nil for such an
-- action). This closes the gap where a stale/hand-edited override -- or one
-- left behind after an author drops automatable -- would otherwise bind a
-- schedule/event to a context-dependent action and fire it unattended.
local function triggerFor(m, a)
    local stored = storedTrigger(m, a)
    local spec = (stored and triggers.decode(stored)) or nil
    if spec and triggers.isAutomated(spec) and not a.automatable then
        spec = nil
    end
    return spec or a.defaultTrigger
end

-- Fire-time error surfacing. A trigger fires an action's run(ctx) on its own
-- (schedule/event/hotkey) -- the user isn't watching, so a throw only reaching
-- the log is easy to miss. Count consecutive failures per action; on the Nth in
-- a row, surface one visible alert (then stay quiet until a success resets it,
-- so a persistently broken feature doesn't spam). Success clears the streak.
local fireFailures = {}   -- "id.actionId" -> consecutive failure count
local FAIL_ALERT_AFTER = 3

local function fireKey(m, a) return m.id .. "." .. a.id end

-- Count a fire for the opt-in feature statistics -- only one the USER made on
-- purpose (a shortcut, a chord, the menu bar, the command palette), never a
-- schedule, a system event, a rule or an agent: those measure configuration, and
-- an every-minute schedule would read as heavy use. Best-effort, like the fire
-- feedback below: a bad stored value must never turn a fire that worked into one
-- that failed.
local function noteFire(m)
    local ok, err = pcall(feature_stats.note, m, adapter.now())
    if not ok then adapter.log("feature stats: not counted for " .. m.id .. ": " .. tostring(err)) end
end

-- Run an action's handler from a trigger, contained: a throw is caught, logged,
-- counted, and (on a sustained streak) alerted -- never propagated to the bridge.
-- The trigger-fired streak is a separate channel from the manual menubar path
-- (registry.runAction) on purpose: a manual run neither increments nor resets
-- it, so its failures surface via runAction's return value, not this alert.
-- Returns true iff the action ran cleanly -- callers (the fire-feedback path)
-- use it to avoid reporting a crashed run as a successful one.
local function runActionGuarded(m, a, ctx)
    local key = fireKey(m, a)
    local ok, err = pcall(a.run, ctx)
    if ok then
        fireFailures[key] = nil
        return true
    end
    local n = (fireFailures[key] or 0) + 1
    fireFailures[key] = n
    adapter.log(m.id .. "." .. a.id .. ": fire failed (" .. n .. "): " .. tostring(err))
    if n == FAIL_ALERT_AFTER then
        local who = m.name or m.id
        if #m.actions > 1 then who = who .. " -- " .. (a.label or a.id) end
        adapter.alert(who .. " keeps failing:\n" .. tostring(err)
            .. "\n\nSee \"Open Logs\" in the menubar for details.")
    end
    return false
end

-- When the global "Notify on Automated Run" preference (the notify_on_trigger
-- feature) is on, show a brief toast naming the feature whose action just fired
-- from an automated trigger -- the unattended case a user can't see. ONLY the
-- automated bind path calls this (see bindAction); manual hotkey/chord fires and
-- menubar/palette runs never do, so a shortcut you pressed yourself is never
-- echoed back as noise. Best-effort: a notify failure must not disturb the fire.
local function notifyAutomatedFire(m, a)
    if not registry.isEnabled("notify_on_trigger") then return end
    pcall(adapter.notify, commandLabel(m, a), i18n.t("notify.autoFired", "Ran automatically"))
    adapter.log(m.id .. "." .. a.id .. ": notified automated run")
end

-- The quiet twin of notifyAutomatedFire: when "Confirm Shortcut Presses"
-- (the confirm_shortcut feature) is on, a MANUAL trigger (hotkey / chord) briefly
-- flashes which action just ran -- a single-slot chip that confirms the press
-- and, on a mis-remembered shortcut, reveals what actually fired. Automated
-- triggers take notifyAutomatedFire instead; menubar/palette runs never get here.
-- Best-effort: a flash failure must not disturb the fire.
local function flashManualFire(m, a)
    -- A self-evident feature (a chooser/palette opens, a window/tab fronts, or a
    -- keyboard mode with its own banner is entered) shows its own result -- the
    -- flash would just echo what you can already see. Such a feature that has a
    -- discrete later "landing" moment (window_grid) instead confirms it itself via
    -- ctx.confirmAction (below), so the flash reports the RESULT, not mode-entry.
    if m.selfEvident then return end
    if not registry.isEnabled("confirm_shortcut") then return end
    -- Per-action glyph when the action declares one (so a multi-action feature's
    -- flash matches the palette/menubar/hint), else the feature icon.
    pcall(adapter.flash, a.icon or m.icon, commandLabel(m, a))
end

-- The confirm-flash a MODAL feature fires ITSELF at its real-action moment (the
-- key inside the mode that finally acts) -- injected into its ctx as
-- ctx.confirmAction. Gated on the confirm_shortcut preference and stamped with the
-- feature icon, exactly like the automatic manual-fire flash; label defaults to
-- the feature name. This is how a self-evident, two-step feature reports the
-- RESULT rather than mode-entry (window_grid: Hyper+4 arms, then "3" lands + flashes).
local function makeConfirmFlash(m)
    return function(label)
        if not registry.isEnabled("confirm_shortcut") then return end
        pcall(adapter.flash, m.icon, label or locName(m))
    end
end

-- Bind one action's trigger inside the feature's scope and return the live handle.
-- It must NOT pcall internally: keyclaims calls it, and owns what a refusal means.
local function bindAction(b, m, a, spec)
    -- The hotkey combo that fires this action, so a modal the action enters can
    -- accept its bare keys with those modifiers STILL held (the Hyper-leader
    -- "sticky key" motion -- ctx.modal reads these). ONLY a plain hotkey qualifies:
    -- a chord RELEASES its prefix before the follow keys (nothing is held), and an
    -- automated trigger (schedule/event) has nobody at the keys; a menubar/palette
    -- run goes through registry.runAction (not this path) and leaves them nil.
    -- `leaderKey` lets the modal skip a sticky twin on the entry combo itself --
    -- which would otherwise shadow this very hotkey (e.g. break Window Mode's
    -- Hyper+w toggle-off).
    local leaderMods = spec.type == "hotkey" and spec.mods or nil
    local leaderKey  = spec.type == "hotkey" and spec.key or nil
    -- Automated = fired with nobody present (schedule / system event). Only these
    -- get the optional "which feature ran" toast; manual hotkey/chord fires don't.
    local isAutomated = triggers.isAutomated(spec)
    return b.scope.adopt(triggers.bind(spec, function()
            b.ctx._leaderMods, b.ctx._leaderKey = leaderMods, leaderKey
            local fired = runActionGuarded(m, a, b.ctx)
            b.ctx._leaderMods, b.ctx._leaderKey = nil, nil
            -- Trigger-fire feedback (two independent prefs). Automated triggers
            -- (schedule/event) NOTIFY -- but ONLY on success: that path exists to
            -- surface unattended runs faithfully, so a crashed run must not read as
            -- a clean one. Manual triggers (hotkey/chord) FLASH regardless -- the
            -- value is "the press registered + which action", true even if the
            -- action then threw (and a sustained failure still alerts separately).
            if isAutomated then
                if fired then notifyAutomatedFire(m, a) end
            else
                if fired then noteFire(m) end
                flashManualFire(m, a)
            end
        -- 4th arg: the which-key hint glyph. Resolve action icon -> feature icon
        -- (same as the palette's buildCommandList), so an action bound to a chord
        -- shows the SAME glyph in the hint that it shows in the palette/menubar.
        end, a.label or a.id, a.icon or m.icon))
end

-- Find an action by id; with actionId == nil, resolve the feature's sole
-- action (the legacy single-action call shape). Raises on a miss.
local function resolveAction(m, actionId)
    assert(#m.actions > 0, "feature '" .. m.id .. "' has no rebindable actions")
    if actionId == nil then
        assert(#m.actions == 1,
            "feature '" .. m.id .. "' has several actions; specify an actionId")
        return m.actions[1]
    end
    for _, a in ipairs(m.actions) do
        if a.id == actionId then return a end
    end
    error("feature '" .. m.id .. "' has no action '" .. tostring(actionId) .. "'")
end

-- Capability gate: only a feature that declared `commands` gets the
-- cross-feature reach (the palette). runCommand IS runAction -- the palette
-- inherits its "enabled? exists? pcall-wrapped" guards for free.
--
-- Extracted so registry.apiSurface can build a ctx the SAME way bindFeature
-- does. A second copy of this branch there would be a surface that reports
-- what a feature gets only until someone edits one of the two.
local function commandsExtra(m)
    if not manifest.hasCapability(m, "commands") then return nil end
    return {
        commands   = function() return buildCommandList(m.id) end,
        -- A built-in holder is the command palette, whose pick is the user's. An
        -- extension may hold the capability too and run commands on its own
        -- schedule, so its runs never count.
        runCommand = function(id, actionId) return registry.runAction(id, actionId, not m.extension) end,
    }
end

-- Every ctx member this feature actually receives, and every one withheld for
-- want of a capability. The authoring loop's other blind spot: an agent learns
-- that `ctx.foo` is wrong only at RUNTIME, on whichever branch reaches it -- and
-- a withheld method is a raising STUB rather than a missing key, so `ctx.httpGet
-- ~= nil` answers "yes" for a feature that may not call it.
--
-- Enumerated from a ctx built exactly the way bindFeature builds one (same
-- commandsExtra), so the answer cannot drift from the surface the feature is
-- handed. The scratch ctx binds nothing -- ctx.make's only construction-time
-- seam call is one adapter.appName() read -- so its scope stays empty and the
-- whole thing is garbage on the next collection.
--
-- Identical for a built-in and a user extension by construction -- bindFeature
-- branches on declared capabilities, never on m.extension -- which is the point
-- worth being able to SHOW an extension author rather than assert.
---@param id string
---@return table report { id, extension, granted[], available[], withheld{name->cap} }
---        or { id, error } when there is no such feature
function registry.apiSurface(id)
    local m = features[id]
    if not m then return { id = id, error = "no such feature: " .. id } end

    local withheld = {}
    for cap, methods in pairs(manifest.CAPABILITY_METHODS) do
        if not manifest.hasCapability(m, cap) then
            for _, name in ipairs(methods) do withheld[name] = cap end
        end
    end

    local ctx = ctxlib.make(m, nil, commandsExtra(m), nil)
    local available = {}
    for k, v in pairs(ctx) do
        if k:sub(1, 1) ~= "_" and not withheld[k] then
            if type(v) == "table" then
                -- The domain sub-tables (ctx.window / ctx.screen / ctx.mouse) hold
                -- a large share of the surface; naming only the parent would hide
                -- it, and "ctx.window exists" is not what the caller needs to know.
                for key in pairs(v) do
                    local name = tostring(key)
                    if name:sub(1, 1) ~= "_" then
                        available[#available + 1] = k .. "." .. name
                    end
                end
            else
                available[#available + 1] = k
            end
        end
    end
    table.sort(available)

    local granted = {}
    for _, cap in ipairs(m.capabilities or {}) do granted[#granted + 1] = cap end
    table.sort(granted)

    return {
        id = id,
        extension = m.extension == true,
        granted = json.asArray(granted),
        available = json.asArray(available),
        -- asObject so an ungated-everything feature encodes as {} and not [].
        withheld = json.asObject(withheld),
    }
end

-- One action's claim on `spec`. `own` = the user picked this key, so at launch it goes
-- ahead of a shipped default that wants the same one.
---@return KeyClaim
local function claimFor(m, a, spec, own)
    return {
        spec = spec, own = own,
        name = function() return view.keyOwner(m, a) end,
        bind = function() return bindAction(bound[m.id], m, a, spec) end,
    }
end

-- Start a feature and put in its claims. The caller settles them: at launch every
-- feature claims first, so that who gets a key never depends on who loaded first.
local function bindFeature(m)
    if bound[m.id] then return end               -- already live
    startFailures[m.id] = nil                     -- a retry clears the prior failure
    local extra = commandsExtra(m)
    local ctx, scope = ctxlib.make(m, function(actionId)
        local okR, a = pcall(resolveAction, m, actionId)
        if not okR then return nil end
        return triggerFor(m, a)
    end, extra, makeConfirmFlash(m))
    bound[m.id] = { ctx = ctx, scope = scope }

    -- Quarantine the feature's own start code: a throw in start(ctx) must not abort
    -- startAll() and strand the rest of the catalog. A key that cannot be bound costs
    -- that action alone (keyclaims); fire-time errors in an action handler are
    -- contained separately at the bridge's callRef boundary.
    local ok, err = pcall(function()
        if m.start then
            m.start(ctx)
            adapter.log(m.id .. ": started")
        end
    end)

    if not ok then
        -- A partial start may have created handles before throwing; tear the
        -- scope down so a broken feature leaks nothing, and drop the binding so
        -- it reads as not-live. The enabled flag stays set, so describe() can
        -- surface it as "enabled but failed".
        scope.teardown()
        bound[m.id] = nil
        startFailures[m.id] = tostring(err)
        adapter.log(m.id .. ": start FAILED: " .. tostring(err))
        return
    end
    for _, a in ipairs(m.actions) do
        local spec = triggerFor(m, a)
        if spec then
            keyclaims.put(fireKey(m, a), claimFor(m, a, spec, storedTrigger(m, a) ~= nil))
        else
            adapter.log(fireKey(m, a) .. ": no trigger; manual only")
        end
    end
end

local function unbindFeature(m)
    startFailures[m.id] = nil
    for _, a in ipairs(m.actions) do
        fireFailures[fireKey(m, a)] = nil
        keyclaims.drop(fireKey(m, a))
    end
    local b = bound[m.id]
    if not b then return end
    if m.stop then
        local ok, err = pcall(m.stop, b.ctx)
        if not ok then adapter.log(m.id .. ": stop() failed: " .. tostring(err)) end
    end
    b.scope.teardown()
    bound[m.id] = nil
    adapter.log(m.id .. ": stopped")
end

-- Remove a feature entirely: stop it if live, then drop its registration so it
-- can be re-registered fresh. Settings (enabled-state, options, trigger
-- override) are keyed by id and left untouched, so they survive a reload.
function registry.unregister(id)
    local m = features[id]
    if not m then return false end
    if bound[id] then unbindFeature(m) end
    features[id] = nil
    startFailures[id] = nil
    return true
end

-- The rules engine's re-load, injected by the composition root. registry cannot
-- `require("platform.rules")`: rules reaches registry through `effects`, which
-- has required it since long before parkReason did -- so this is the same
-- injection idiom window_ops' pointer-follow predicate and
-- registry_view.configure already use, and dropping parkReason's direct require
-- would not make a plain call legal.
--
-- Two halves, because the order matters: rules unbind BEFORE the catalog is torn
-- down (a signal firing mid-reload must not reach a half-loaded catalog), and
-- re-load AFTER startAll, so a rule parked last boot re-validates against the
-- features that are actually present now. Without this, `reload()` left every
-- parked rule greyed until a relaunch -- while the parking comment in rules.lua
-- promised the next load revives it.
local reloadRules = { before = nil, after = nil }

---@param before function|nil called before the catalog teardown
---@param after function|nil called after startAll
function registry.setRulesReloadHooks(before, after)
    reloadRules.before, reloadRules.after = before, after
end

-- Hot reload: tear every feature down, drop the cached feature modules so
-- `require` re-reads them from disk, then re-load the catalog and re-bind
-- whatever was enabled. Enabled-state/options persist (they live in settings),
-- so the user's selections survive. Returns { count, failures }.
local function reload()
    -- Re-read i18n catalogs too, so "Reload Features" also picks up edited
    -- translations (same locale; a language CHANGE still needs a relaunch).
    i18n.configure({ locale = i18n.locale() })
    if reloadRules.before then
        local ok, err = pcall(reloadRules.before)
        if not ok then adapter.log("reload: rules unbind failed: " .. tostring(err)) end
    end
    for _, m in ipairs(registry.all()) do registry.unregister(m.id) end
    -- Every mode is gone with its ctx scope, so no exclusive-screen lease can
    -- still be legitimate. Dropping them here is what stops a reload during a
    -- live deck from leaving a holder that outlives the controller behind it --
    -- the next mode would ask the user about a feature that no longer exists.
    window_ops.resetModes()
    loadFailures = {}
    for name in pairs(package.loaded) do
        local n = tostring(name)
        if n:match("^features%.") or n:match("^extensions%.") then
            package.loaded[name] = nil
        end
    end
    -- In discovery mode, re-scan disk so added/removed feature folders take
    -- effect on reload (true hot-plug); otherwise replay the explicit catalog.
    if discoverDir then catalog = registry.discover(discoverDir) end
    for _, modname in ipairs(catalog) do registry.load(modname) end
    -- User extensions re-scan too -- loadExtensions re-reads the setting, so a
    -- folder picked/cleared in Settings takes effect here, without a relaunch.
    registry.loadExtensions()
    registry.startAll()
    local ruleNote = ""
    if reloadRules.after then
        local ok, n = pcall(reloadRules.after)
        if ok then ruleNote = ", rules=" .. tostring(n)
        else
            ruleNote = ", rules RELOAD FAILED"
            adapter.log("reload: rules re-load failed: " .. tostring(n))
        end
    end
    adapter.log("reloaded catalog: " .. #registry.all() .. " features, "
        .. #loadFailures .. " failed" .. ruleNote)
end

-- Batched, so that features and rules compete for their keys together, as at launch.
function registry.reload()
    keyclaims.batch(reload)
    return { count = #registry.all(), failures = #loadFailures }
end

-- TEST-SUPPORT: return the platform to a pristine, EMPTY-catalog state -- the
-- teardown half of reload() without the re-populate. Used by the hermetic
-- case runner to start every case on an empty catalog. Three things must all
-- happen (a raw `features, bound = {}, {}` is WRONG and silently corrupts the
-- next case):
--   1. Tear every feature down through the real stop path (unregister ->
--      unbindFeature -> m.stop + scope.teardown), so a transitively-held
--      singleton is released -- e.g. window_rewind:stop() -> window_history
--      clear(); a dropped table would strand window_history's pending group.
--   2. Purge the cached feature modules, so a re-register re-reads a pristine
--      manifest. register() mutates the manifest in place (expandDynamicActions
--      appends to m.actions), and require() caches that mutated table -- without
--      this purge, re-registering a dynamicActions feature (window_snap) would
--      double-append its placement actions.
--   3. Clear every catalog upvalue.
-- Persisted per-feature settings (enabled/opt/trigger/state) live in the
-- adapter and are deliberately NOT touched here (unregister leaves them, so a
-- reload preserves the user's selections); a test that wants a blank slate
-- resets the adapter (fake.resetWorld) alongside this.
function registry.reset()
    for _, m in ipairs(registry.all()) do registry.unregister(m.id) end   -- (1) stop path
    for name in pairs(package.loaded) do                                  -- (2) the same purge reload() does
        local n = tostring(name)
        if n:match("^features%.") or n:match("^extensions%.") then
            package.loaded[name] = nil
        end
    end
    loadFailures, startFailures, fireFailures = {}, {}, {}                 -- (3) catalog upvalues
    catalog, discoverDir, extensionsDir = {}, nil, nil
    -- (4) the injected rules hooks: the composition root sets them at boot and
    -- the module outlives a case, so a case that wired them would otherwise
    -- drive the NEXT case's reload through a torn-down rules engine.
    reloadRules.before, reloadRules.after = nil, nil
    -- Detach the extensions.* require namespace too -- loader state is global,
    -- and a stale root would let the next case resolve modules it never set up.
    require("loader").setExtensionsRoot(nil)
end

-- `takes` answers registry.enableQuestions, one entry per action asked about: true =
-- it gets the key, false = whoever has it keeps it. Without an answer (a bulk enable,
-- an agent) the holder keeps the key and this feature's action waits for it.
---@param id string
---@param on boolean
---@param takes table<string, boolean>|nil
function registry.setEnabled(id, on, takes)
    local m = features[id]
    assert(m, "no such feature: " .. id)
    adapter.setSetting(enabledKey(id), on == true)
    if on then
        bindFeature(m)
        for actionId, take in pairs(takes or {}) do
            local a = resolveAction(m, actionId)
            local key, spec = fireKey(m, a), triggerFor(m, a)
            if spec then keyclaims.decide(key, keyclaims.rivals(key, spec), take == true) end
        end
    else
        unbindFeature(m)
    end
    keyclaims.settle()
end

-- ---------------------------------------------------------------------------
-- Before a change, what the user has to decide. These only READ, so walking away
-- from the question leaves everything as it was. Each question is
-- { action, shortcut, wants, holds }: `wants` is asking for `shortcut`, `holds` has it.
-- ---------------------------------------------------------------------------

---@return table[]
function registry.enableQuestions(id)
    local out = {}
    local m = features[id]
    if not m or registry.isEnabled(id) then return json.asArray(out) end
    for _, a in ipairs(m.actions) do
        local key, spec = fireKey(m, a), triggerFor(m, a)
        -- Already answered once (they shared this key before): nothing to ask again.
        if spec and not keyclaims.decided(key, keyclaims.rivals(key, spec)) then
            local q = keyclaims.question(key, spec, view.keyOwner(m, a))
            q.action = a.id
            out[#out + 1] = q
        end
    end
    return json.asArray(out)
end

-- For setTrigger, or for clearTrigger with `spec` nil. `off` = the asking feature is
-- switched off, so a key it is given changes hands only once it is on.
---@return table|nil
function registry.rebindQuestion(id, actionId, spec)
    local m = features[id]
    if not m then return nil end
    local a = resolveAction(m, actionId)
    local q = keyclaims.question(fireKey(m, a), spec or a.defaultTrigger, view.keyOwner(m, a))
    if q then q.off = not registry.isEnabled(id) end
    return q
end

---@return table[]
function registry.swapQuestions(idA, actA, idB, actB)
    local out = {}
    local mA, mB = features[idA], features[idB]
    if not (mA and mB) then return json.asArray(out) end
    local aA, aB = resolveAction(mA, actA), resolveAction(mB, actB)
    local keyA, keyB = fireKey(mA, aA), fireKey(mB, aB)
    out[#out + 1] = keyclaims.question(keyA, triggerFor(mB, aB), view.keyOwner(mA, aA), keyB)
    out[#out + 1] = keyclaims.question(keyB, triggerFor(mA, aA), view.keyOwner(mB, aB), keyA)
    return json.asArray(out)
end

-- Does `spec` collide with a shortcut that is live right now -- another action's,
-- across all features, or a rule's? Only hotkey/chord triggers can (many actions may
-- legitimately share a schedule or system event); chords sharing a prefix but with
-- distinct follow keys do NOT conflict -- that is the point of chords. See
-- triggers.conflicts for the rules, and keyclaims for who counts as live.
-- Returns a human-readable reason string, or nil if there is no conflict.
-- Call shapes: (id, actionId, spec) or legacy (id, spec) for sole-action features.
function registry.triggerConflict(id, actionId, spec)
    if type(actionId) == "table" and spec == nil then
        spec, actionId = actionId, nil
    end
    if type(spec) ~= "table" then return nil end
    if actionId == nil and features[id] then
        local okA, a = pcall(resolveAction, features[id], nil)
        if okA then actionId = a.id end
    end
    return keyclaims.conflict(id .. "." .. tostring(actionId), spec)
end

-- Move actions onto new triggers and store them, all or nothing. Each entry is
-- { m, a, spec, own }; `spec` nil = no trigger. Binds first and stores second, so a key
-- the system refuses leaves both the live shortcut and the stored one as they were.
---@return boolean ok
---@return string|nil reason
local function moveActions(entries, take)
    local moves = {}
    for i, e in ipairs(entries) do
        moves[i] = { key = fireKey(e.m, e.a), from = triggerFor(e.m, e.a), spec = e.spec,
                     claim = bound[e.m.id] and e.spec and claimFor(e.m, e.a, e.spec, e.own) or nil }
    end
    local ok, err = keyclaims.move(moves, take)
    if not ok then return false, "bind failed: " .. tostring(err) end
    for _, e in ipairs(entries) do
        adapter.setSetting(triggerKey(e.m.id, e.a.id), e.own and e.spec and triggers.encode(e.spec) or nil)
        if e.a.id == "main" then
            adapter.setSetting("hammerdeck.trigger." .. e.m.id, nil)   -- retire the legacy key
        end
    end
    return true
end

-- Rebind one action to a new trigger spec -- the core "any trigger can fire any
-- action" promise. Validates the spec, refuses a hotkey already taken by
-- another enabled action, persists the override (encoded, per action), and
-- live-rebinds JUST that action (a running service and sibling actions are not
-- disturbed). Returns true on success, or (false, reason) on refusal.
-- `take` = the user was asked and gave it the key; without it a taken key is refused.
-- Call shapes: setTrigger(id, actionId, spec, take) or legacy setTrigger(id, spec).
function registry.setTrigger(id, actionId, spec, take)
    if type(actionId) == "table" and spec == nil then
        spec, actionId = actionId, nil
    end
    local m = features[id]
    assert(m, "no such feature: " .. id)
    local a = resolveAction(m, actionId)
    triggers.validate(spec)

    -- Enforce the action's automatable policy: a context-dependent action
    -- (the default) accepts only manual triggers (hotkey/chord). The UI hides
    -- the automated types for such actions; this guards the seam in case a spec
    -- arrives any other way (a hand-edited setting, a test, a future caller).
    if triggers.isAutomated(spec) and not a.automatable then
        return false, "action '" .. a.id .. "' is not automatable; " ..
            "it accepts only hotkey/chord triggers"
    end

    local conflict = not take and keyclaims.conflict(fireKey(m, a), spec)
    if conflict then return false, conflict end
    return moveActions({ { m = m, a = a, spec = spec, own = true } }, take)
end

-- Drop one action's user override, reverting it to its declared default
-- trigger (which may be none -- the action then waits for a manual bind).
-- `take` as in setTrigger: a default someone else is using now is refused without it.
-- Call shapes: clearTrigger(id, actionId, take) or legacy clearTrigger(id).
function registry.clearTrigger(id, actionId, take)
    local m = features[id]
    assert(m, "no such feature: " .. id)
    local a = resolveAction(m, actionId)
    local conflict = not take and a.defaultTrigger
        and keyclaims.conflict(fireKey(m, a), a.defaultTrigger)
    if conflict then return false, conflict end
    return moveActions({ { m = m, a = a, spec = a.defaultTrigger, own = false } }, take)
end

-- Swap the triggers of two actions (the Shortcut Map's drag-one-row-onto-
-- another gesture): A takes B's current trigger and B takes A's. A and B never
-- contend with each other here -- trading is the whole point -- but a third claim can:
-- one side may be OFF, and an off feature's key can already be somebody else's. That
-- is refused unless `take` (see setTrigger). Both bindings are dropped before either is
-- re-registered, so the same combo is never live twice (which Carbon would reject).
-- Persists both as overrides and live-rebinds whichever feature is enabled.
--
-- The AUTOMATABLE policy is a separate question and is checked below: "the set is
-- unchanged" says nothing about whether each spec is legal on its new action.
-- Returns true, or false + reason (no-op returning true when A and B are the
-- same action).
function registry.swapTriggers(idA, actA, idB, actB, take)
    local mA = features[idA]; assert(mA, "no such feature: " .. tostring(idA))
    local mB = features[idB]; assert(mB, "no such feature: " .. tostring(idB))
    local aA = resolveAction(mA, actA)
    local aB = resolveAction(mB, actB)
    if idA == idB and aA.id == aB.id then return true end

    local specA = triggerFor(mA, aA)
    local specB = triggerFor(mB, aB)

    -- The AUTOMATABLE policy is the one `setTrigger` enforces on every other path.
    -- An automated spec landing on a context-dependent action is refused at LOAD,
    -- so that action silently falls back to its DEFAULT trigger: the very combo
    -- the other side has just taken. One press then fires both, and the schedule
    -- is gone. Refuse the whole swap rather than half-apply it -- a half-swap is
    -- not a state the user asked for and cannot be undone by swapping back.
    local function refusal(a, spec, fromId)
        if spec == nil or not triggers.isAutomated(spec) then return nil end
        if a.automatable then return nil end
        return "action '" .. a.id .. "' is not automatable; it cannot take the "
            .. tostring(spec.type) .. " trigger from '" .. fromId .. "'"
    end
    local function third(m, a, spec, other)
        return spec and not take and keyclaims.conflict(fireKey(m, a), spec, other) or nil
    end
    local why = refusal(aA, specB, aB.id) or refusal(aB, specA, aA.id)
        or third(mA, aA, specB, fireKey(mB, aB)) or third(mB, aB, specA, fireKey(mA, aA))
    if why then
        adapter.log("swapTriggers refused: " .. why)
        return false, why
    end

    return moveActions({
        { m = mA, a = aA, spec = specB or aA.defaultTrigger, own = specB ~= nil },
        { m = mB, a = aB, spec = specA or aB.defaultTrigger, own = specA ~= nil },
    }, take)
end

-- Run one action of an ENABLED feature on demand (the menubar's quick
-- triggers; also the only way to fire a dormant action that has no trigger
-- bound). Returns true, or false + reason. Quarantined like trigger firing.
-- `byUser` = true only from a path where the user chose this run (menu bar,
-- palette, Caps-Hyper hint, a rule fired by the user's own shortcut or chord);
-- an automated rule and the agent endpoint leave it nil, so their runs are not
-- counted as use.
function registry.runAction(id, actionId, byUser)
    local m = features[id]
    if not m then return false, "no such feature: " .. tostring(id) end
    local b = bound[id]
    if not b then return false, "feature not enabled: " .. id end
    local okResolve, a = pcall(resolveAction, m, actionId)
    if not okResolve then return false, tostring(a) end
    local okRun, err = pcall(a.run, b.ctx)
    if not okRun then
        adapter.log(id .. "." .. a.id .. ": manual run failed: " .. tostring(err))
        return false, tostring(err)
    end
    if byUser == true then noteFire(m) end
    return true
end

-- What an update check carries when the user shares feature statistics:
-- { on = "id,id" (enabled built-in features), day = "YYYY-MM-DD", use = "id:1,..." }
-- -- day/use only when a complete day with use exists. nil when sharing is off,
-- so the Swift caller needs no second check. Extensions are left out of both
-- lists: their ids are folder names the user chose.
function registry.statsReport()
    if not feature_stats.isSharing() then return nil end
    local on = {}
    for id, m in pairs(features) do
        if not m.extension and registry.isEnabled(id) then on[#on + 1] = id end
    end
    table.sort(on)
    local out = { on = table.concat(on, ",") }
    local r = feature_stats.report(adapter.now())
    if r then out.day, out.use = r.day, r.use end
    return json.asObject(out)
end

-- Is one action automatable -- may it be fired by an AUTOMATED trigger
-- (schedule/event) with nobody present? Resolves from the REGISTERED manifest
-- (independent of enabled-state), so the rules engine can apply the same
-- context policy the registry enforces per action. Returns nil for an unknown
-- feature/action (caller treats the unknown as context-dependent -- the safe
-- default). This is the single public read of the `automatable` flag.
function registry.isActionAutomatable(id, actionId)
    local m = features[id]
    if not m then return nil end
    local okA, a = pcall(resolveAction, m, actionId)
    if not okA then return nil end
    return a.automatable == true
end

-- The user-facing label of one of a feature's actions (the sole action when
-- actionId is nil) -- the human name the command effect's read-back shows
-- ("M1 Auto" instead of the raw "m1_auto.go"), echoing the "Do" dropdown via the
-- shared commandLabel convention. Returns nil for an unknown/parked feature or a
-- bad action id so the caller falls back to the raw ids. Read-only,
-- enabled-state-independent (mirrors isActionAutomatable).
function registry.actionLabel(id, actionId)
    local m = features[id]
    if not m then return nil end
    local okA, a = pcall(resolveAction, m, actionId)
    if not okA then return nil end
    return commandLabel(m, a)
end

-- Every action of every ENABLED feature, flattened -- the data source for the
-- rules UI's "Do: Run ..." effect picker. Each row: { featureId, featureName,
-- actionId, label, automatable }. `label` disambiguates multi-action features
-- ("Feature -- Action") and collapses single-action ones to the feature name,
-- matching the command palette's convention.
function registry.enabledActions()
    local out = {}
    for _, m in ipairs(registry.all()) do
        if registry.isEnabled(m.id) then
            for _, a in ipairs(m.actions) do
                out[#out + 1] = {
                    featureId   = m.id,
                    featureName = locName(m),
                    actionId    = a.id,
                    label       = commandLabel(m, a),
                    automatable = a.automatable == true,
                }
            end
        end
    end
    return out
end

-- Run a feature's option-action (the handler behind a Settings "Test" button,
-- declared in m.optionActions[optKey]) with the feature's live ctx. Requires the
-- feature enabled (it needs a bound ctx). Errors are contained + logged.
function registry.runOptionAction(id, optKey)
    local m = features[id]
    if not m then return false, "no such feature: " .. tostring(id) end
    local fn = m.optionActions and m.optionActions[optKey]
    if type(fn) ~= "function" then return false, "no option action for " .. tostring(optKey) end
    local b = bound[id]
    if not b then return false, "feature not enabled: " .. id end
    local okRun, err = pcall(fn, b.ctx)
    if not okRun then
        adapter.log(id .. ".optionAction." .. optKey .. ": failed: " .. tostring(err))
        return false, tostring(err)
    end
    return true
end

-- The config UI calls this after writing hammerdeck.opt.<id>.<key>: an
-- ENABLED feature that declared onOptionChange(ctx, key) reacts immediately
-- (e.g. the usage widget hiding the moment its toggle flips) instead of on
-- its next timer tick. Quarantined -- a throwing handler is logged, not fatal.
function registry.optionChanged(id, key)
    local m = features[id]
    local b = bound[id]
    if not (m and b and m.onOptionChange) then return end
    local okCall, err = pcall(m.onOptionChange, b.ctx, key)
    if not okCall then
        adapter.log(id .. ": onOptionChange failed: " .. tostring(err))
    end
end

-- What the feature itself has against a value its option type allows. A feature that is off
-- has no ctx, so it gets one for the question; nothing it binds there outlives it.
local function checkOption(m, key, value)
    if not m.checkOption then return nil end
    local ctx, scope = ctxlib.make(m, nil, nil)
    local ok, why = pcall(m.checkOption, ctx, key, value)
    scope.teardown()
    if ok then return why end
    adapter.log(m.id .. ": checkOption failed: " .. tostring(why))
    return tostring(why)
end

--- Give an option a new value, for good; `nil` = back to its default. It takes effect at
--- once. A value the feature could not use is refused, and the old one stays.
---@param id string
---@param key string
---@param value boolean|number|string|nil
---@return boolean ok
---@return string|nil why in words for the user
function registry.setOption(id, key, value)
    local m = features[id]
    assert(m, "no such feature: " .. tostring(id))
    local o = manifest.optionFor(m, key)
    assert(o and o.type ~= "secret", "no such option: " .. id .. "." .. tostring(key))
    if value ~= nil then
        local why = options.refusal(o, value) or checkOption(m, key, value)
        if why then
            adapter.log(id .. ": option " .. key .. " refused: " .. why)
            return false, why
        end
    end
    adapter.setSetting(optSettingKey(id, key), value)
    adapter.log(id .. ": option " .. key .. (value == nil and " reset" or " set"))
    -- One that is on but not running failed to start, maybe over the very value replaced now.
    if registry.isEnabled(id) and (o.restarts or not bound[id]) then
        keyclaims.batch(function()
            unbindFeature(m)
            bindFeature(m)
        end)
    else
        registry.optionChanged(id, key)
    end
    return true
end

-- Bind every currently-enabled feature. Call once at startup.
function registry.startAll()
    for _, m in ipairs(registry.all()) do
        if registry.isEnabled(m.id) then bindFeature(m) end
    end
    keyclaims.settle()
end

-- Tear everything down (config reload / shutdown).
function registry.stopAll()
    for _, m in ipairs(registry.all()) do unbindFeature(m) end
end

-- ---------------------------------------------------------------------------
-- Catalog description for the config UI. Returns plain serializable tables
-- (no functions) -- the Swift settings window renders forms from this. The
-- spec -> string formatting lives in triggers.lua (triggers.describe / .glyph);
-- this layer just aggregates the live registry state.
-- ---------------------------------------------------------------------------

-- The read model lives in registry_view.lua; these are the registry's public
-- face for it, kept here so callers (ctx, the Swift bridge, the HUD) keep one
-- entry point and do not need to know about the split.

-- Command list for a "commands"-capability holder -- backs ctx.commands().
function buildCommandList(selfId) return view.commandList(selfId) end

-- A "which-key" legend of every ENABLED binding on the Hyper prefix, for the
-- held-Caps HUD.
function registry.hyperLegend() return view.hyperLegend() end

-- The whole catalog as the config UI renders it.
function registry.describe(withValues) return view.describe(withValues) end

-- For tests / diagnostics: { load = { {source,id?,error}... }, start = { id->err } }.
function registry.failures()
    return { load = loadFailures, start = startFailures }
end

-- For tests: total live handles across all enabled features.
function registry.liveHandleCount()
    local n = 0
    for _, b in pairs(bound) do n = n + b.scope.liveCount() end
    return n
end

-- Composition-root wiring: window_ops owns the focused-window move + pointer-
-- follow policy (ctx.window.setFrame delegates to it), but the "is pointer-follow
-- on?" answer is the pointer_follows_window feature's enabled-state, which lives
-- here. Inject it as a predicate so window_ops stays feature-agnostic and we avoid
-- the ctx -> registry require cycle. Done once at module load; the predicate reads
-- the live state on every move. This is the single place that names these feature ids.
-- The undo shortcut is read the same way: whatever window_rewind's undo is bound to
-- right now, so a message naming it follows a rebind, and names nothing when Rewind
-- is off (no undo would happen).
window_ops.configure({
    pointerFollowEnabled = function() return registry.isEnabled("pointer_follows_window") end,
    undoShortcut = function()
        local m = features["window_rewind"]
        if not m or not registry.isEnabled("window_rewind") then return nil end
        for _, a in ipairs(m.actions or {}) do
            if a.id == "undo" then
                return not keyclaims.waiting(fireKey(m, a)) and triggers.glyph(triggerFor(m, a)) or nil
            end
        end
        return nil
    end,
})

-- Same composition-root wiring for the read model: registry_view projects live
-- registry state but must not require this module back (that would be a cycle),
-- so it receives the accessors it needs. Functions, not snapshots -- the view is
-- rebuilt on every describe()/commands() call and has to see current state.
view.configure({
    all           = function() return registry.all() end,
    isEnabled     = function(id) return registry.isEnabled(id) end,
    triggerFor    = function(m, a) return triggerFor(m, a) end,
    storedTrigger = function(m, a) return storedTrigger(m, a) end,
    storedOption  = function(m, o) return adapter.getSetting(optSettingKey(m.id, o.key), nil) end,
    startFailures = function() return startFailures end,
    loadFailures  = function() return loadFailures end,
    waiting       = function(m, a) return keyclaims.waiting(fireKey(m, a)) end,
})

return registry
