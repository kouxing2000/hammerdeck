-- platform/registry_view.lua
--
-- The registry's READ MODEL: everything that turns live registry state into
-- something a human (or the Swift config UI) reads. Split out of registry.lua
-- (CODE-9, 2026-07-24), which had grown to ~1130 lines and roughly fifteen
-- responsibilities.
--
-- The line is lifecycle vs presentation. registry.lua decides what IS -- which
-- features exist, which are enabled, what is bound, what failed. This module
-- only describes it: localized names and labels, the trigger summary, the
-- command list, the Hyper legend, the whole describe() payload. Nothing here
-- mutates anything; every function is a pure projection of state it is handed.
--
-- DEPENDENCY DIRECTION: registry -> view, never the reverse. The read model
-- needs live state (all/isEnabled/triggerFor/...), so registry INJECTS those as
-- accessors at load time via view.configure. That is the same composition-root
-- idiom window_ops already uses for its pointer-follow predicate, and it is what
-- keeps this from becoming a require cycle.
--
-- Localized feature metadata. The English source lives INLINE (feature.json /
-- init.lua); these resolve a per-feature catalog
-- (app/features/<id>/i18n/<locale>.json) keyed by the field PATH, falling back to
-- that inline English (so an untranslated feature/field just shows English).
-- Applied at describe()/emit time, so a language switch needs only a re-describe,
-- never a re-register. The key scheme is the convention feature authors follow:
--   name | description | summary | page.title
--   action.<id>.label | .description | .mnemonic
--   option.<key>.label | .hint | .section | .defaultLabel | .actionLabel
--   option.<key>.values.<value>     (enum labels, parallel to values)

local adapter  = require("platform.adapter")
local triggers = require("platform.triggers")
local ctxlib   = require("platform.ctx")
local json     = require("platform.json")
local i18n     = require("platform.i18n")
local options  = require("platform.options")

local view = {}

---Live registry accessors, injected by registry.lua at load.
---@class RegistryViewDeps
---@field all fun(): table[]                       every registered manifest, id-sorted
---@field isEnabled fun(id: string): boolean
---@field triggerFor fun(m: table, a: table): table|nil   effective spec (stored or default)
---@field storedTrigger fun(m: table, a: table): table|nil user override only, nil if none
---@field storedOption fun(m: table, o: table): any      the value the user gave an option, nil if none
---@field startFailures fun(): table<string, string>      id -> start error
---@field loadFailures fun(): table[]                     { source, id?, error }
---@field waiting fun(m: table, a: table): table|nil      why this shortcut is not live (keyclaims.waiting)
local deps

---Wire the read model to live registry state. Called once, by registry.lua.
---@param d RegistryViewDeps
function view.configure(d)
    deps = d
end

-- ---------------------------------------------------------------------------
-- Localized metadata (pure: manifest in, string out -- no registry state)
-- ---------------------------------------------------------------------------

function view.locName(m) return i18n.tFeature(m.id, "name", m.name) end

function view.locDesc(m)
    if not m.description or m.description == "" then return "" end
    return i18n.tFeature(m.id, "description", m.description)
end

function view.locActionLabel(m, a)
    -- `labelFromName` (set by manifest.lua's single-action sugar) says this label is
    -- a COPY of the feature name, frozen to the ENGLISH name because register()
    -- overlays feature.json before validate runs. Falling back to that copy would
    -- print "Password Generator" in an otherwise-Chinese menubar while the translated
    -- name ("密码生成器") sits right there unused -- so fall back to the LOCALIZED name
    -- instead. An action with a label of its OWN is untouched: it looks up its own key
    -- and falls back to its own English source. (Same convention the palette and
    -- hyper-hints apply one screen down: a single-action feature IS its feature.)
    local src = a.labelFromName and view.locName(m) or (a.label or a.id)
    return i18n.tFeature(m.id, "action." .. a.id .. ".label", src)
end

-- The user-facing label for one action, the single command-surface convention:
-- a multi-action feature disambiguates as "Feature -- Action"; a single-action
-- feature IS its feature, so it collapses to the feature name. Shared by the "Do"
-- dropdown (enabledActions), the command palette, and the command effect's
-- read-back (registry.actionLabel) so all three name an action identically.
function view.commandLabel(m, a)
    local fname = view.locName(m)
    if #m.actions > 1 then return fname .. " -- " .. view.locActionLabel(m, a) end
    return fname
end

-- What a question or a notice about a contested shortcut calls this action. Read
-- mid-sentence and as a button title, so it has no " -- " in it.
function view.keyOwner(m, a)
    local fname = view.locName(m)
    if #m.actions == 1 then return fname end
    return i18n.format("keys.action", "%1$s: %2$s", fname, view.locActionLabel(m, a))
end

function view.locActionField(m, a, field, src)
    if src == nil then return nil end
    return i18n.tFeature(m.id, "action." .. a.id .. "." .. field, src)
end

function view.locOptionField(m, o, field, src)
    if src == nil then return nil end
    return i18n.tFeature(m.id, "option." .. o.key .. "." .. field, src)
end

-- Enum labels are an array parallel to o.values; localize each by its VALUE so a
-- reordering of values can't mis-key a translation.
function view.locOptionLabels(m, o)
    if not o.labels then return nil end
    local out = {}
    for i, lbl in ipairs(o.labels) do
        local v = o.values and o.values[i]
        local key = "option." .. o.key .. ".values." .. (v ~= nil and tostring(v) or tostring(i))
        out[i] = i18n.tFeature(m.id, key, lbl)
    end
    return out
end

-- ---------------------------------------------------------------------------
-- Read model (needs live registry state through `deps`)
-- ---------------------------------------------------------------------------

-- Flatten the catalog into a command list for a "commands"-capability holder:
-- one entry per action of every OTHER ENABLED feature (self excluded -- the
-- palette never lists its own opener). Backs ctx.commands(); rebuilt on each
-- call, so it always reflects the live enabled/rebound state. Stable order
-- (deps.all() is id-sorted; actions stay in declared order).
function view.commandList(selfId)
    local out = {}
    for _, m in ipairs(deps.all()) do
        if m.id ~= selfId and deps.isEnabled(m.id) then
            for _, a in ipairs(m.actions) do
                -- A key somebody else holds would not run this if pressed.
                local trigger = not deps.waiting(m, a) and deps.triggerFor(m, a) or nil
                out[#out + 1] = {
                    featureId   = m.id,
                    featureName = view.locName(m),
                    actionId    = a.id,
                    -- single-action features read better as the feature name;
                    -- multi-action ones need the per-action label to disambiguate.
                    label       = (#m.actions > 1) and view.locActionLabel(m, a) or view.locName(m),
                    -- Leading glyph for the palette row: the action's own icon
                    -- when it declares one (distinct per shortcut for a
                    -- multi-action feature), else the feature icon. Always set --
                    -- every feature declares a feature.json `icon`; the literal
                    -- is the generic Swift shows for an unknown category (see
                    -- categoryIcon in FeatureChrome.swift), so the list is never
                    -- ragged even if a future feature omits its icon. A bare SF
                    -- Symbol name (the palette wraps it as a "symbol:" token).
                    icon        = a.icon or m.icon or "puzzlepiece.fill",
                    triggerDesc = triggers.describe(trigger),
                    triggerGlyph = triggers.glyph(trigger),
                    -- "why this key" hint, only while the default still holds
                    -- (an override would make the mnemonic lie).
                    mnemonic    = (deps.storedTrigger(m, a) == nil)
                        and view.locActionField(m, a, "mnemonic", a.mnemonic) or nil,
                }
            end
        end
    end
    return out
end

-- A "which-key" legend of every ENABLED binding on the Hyper prefix
-- (cmd+alt+ctrl), for the held-Caps HUD. Returns a key-sorted list of rows
-- { key, label, chord, icon, desc, featureId, actionId, failed, failReason };
-- the renderer turns `key` into a key-cap glyph (chords get a trailing "…"),
-- shows `desc` in its hover hint, and fires the featureId/actionId pair when
-- the key is CLICKED (the mouse twin of pressing it) -- the same
-- registry.runAction pair the menubar's quick triggers use.
--
-- EXACTLY ONE ROW PER KEY CAP, because the board has exactly one cap to say it
-- with. A chord PREFIX is shared by every chord hanging off it (locate_pointer
-- alone hangs five off Hyper+M), so a group is collapsed here rather than left
-- for the renderer to pick a winner from -- which used to be genuinely random,
-- since table.sort is not stable in Lua and the renderer kept whichever row
-- landed last. That mattered more once the cap became clickable: clicking a
-- prefix ARMS the chord, so a cap labelled with one arbitrary member named an
-- action the click was guaranteed not to run.
--
-- A feature whose start/bind THREW keeps its enabled flag (registry.lua's
-- "enabled but failed"), so its binding still belongs on the board -- the
-- shortcut is configured, it just cannot fire. Those rows are marked `failed`
-- rather than dropped: hiding them would hide the only on-screen evidence that
-- something is broken, and the renderer shows the reason in its hover hint.
function view.hyperLegend()
    local function isHyper(t)
        if not t or (t.type ~= "hotkey" and t.type ~= "chord") then return false end
        local m = t.mods or {}
        if #m ~= 3 then return false end
        local s = {}
        for _, x in ipairs(m) do s[x:lower()] = true end
        return (s.cmd or s.command) and (s.alt or s.option) and (s.ctrl or s.control)
    end
    local startFailures = deps.startFailures()
    local items = {}
    for _, m in ipairs(deps.all()) do
        if deps.isEnabled(m.id) then
            for _, a in ipairs(m.actions) do
                local t = deps.triggerFor(m, a)
                -- A shortcut waiting for its key is left off: the cap belongs to
                -- whoever holds it. One the system refused stays, marked failed.
                local wait = deps.waiting(m, a)
                if isHyper(t) and not (wait and not wait.err) then
                    local desc = view.locActionField(m, a, "description", a.description)
                    if desc == nil or desc == "" then desc = view.locDesc(m) end
                    items[#items + 1] = {
                        key = t.key,
                        label = (#m.actions > 1) and view.locActionLabel(m, a) or view.locName(m),
                        chord = (t.type == "chord"),
                        -- The runAction pair, for a CLICK on the HUD's key cap.
                        featureId = m.id,
                        actionId = a.id,
                        -- Leading glyph for the Hyper cheat-sheet row; resolved
                        -- action icon -> feature icon, the same glyph the palette
                        -- / menubar / chord hint show for this action.
                        icon = a.icon or m.icon,
                        -- One-line "what it does", shown in the keyboard HUD's
                        -- hover hint (falls back to the feature description).
                        desc = desc,
                        failed = (startFailures[m.id] or wait) ~= nil,
                        failReason = startFailures[m.id] or (wait and wait.err),
                        -- Collapse-only: read while grouping, never emitted.
                        featureName = view.locName(m),
                    }
                end
            end
        end
    end

    -- Group by cap, then emit one row per group.
    local groups, order = {}, {}
    for _, it in ipairs(items) do
        local k = it.key:lower()
        if not groups[k] then groups[k] = {}; order[#order + 1] = k end
        table.insert(groups[k], it)
    end

    local out = {}
    for _, k in ipairs(order) do
        local g = groups[k]
        -- No sort: `items` is built in a deterministic order (deps.all() is
        -- id-sorted, actions keep their declared order) and grouping appends in
        -- that order, so each group already holds it.
        local first = g[1]
        local row = {
            key = first.key, label = first.label, chord = first.chord,
            featureId = first.featureId, actionId = first.actionId,
            icon = first.icon, desc = first.desc,
            failed = first.failed, failReason = first.failReason,
        }
        if #g > 1 then
            local oneFeature, allChord, allFailed, labels = true, true, true, {}
            for i, it in ipairs(g) do
                if it.featureId ~= first.featureId then oneFeature = false end
                if not it.chord then allChord = false end
                if not it.failed then allFailed = false end
                labels[i] = it.label
            end
            -- A blank/absent feature name must not blank the cap ("" is TRUTHY
            -- in Lua, so it would win the `and`/`or` below).
            if first.featureName == nil or first.featureName == "" then oneFeature = false end
            row.desc = table.concat(labels, i18n.t("list.separator", ", "))

            if allChord then
                -- The designed case: one chord PREFIX, several chords hanging
                -- off it. A click arms the prefix (featureId/actionId go
                -- unused), so name the FEATURE when the group is one -- all
                -- five of Hyper+M are locate_pointer -- and just count when it
                -- spans features. Never one arbitrary member.
                row.chord = true
                row.label = oneFeature and first.featureName
                    or i18n.format("trigger.actions", "%d actions", #g)
                row.icon = oneFeature and first.icon or nil
                -- Inert only when NOTHING on the cap can fire. A PARTLY failed
                -- prefix is still live: arming it offers whichever chords bound,
                -- and the ones that did not were never registered.
                row.failed = allFailed
                row.failReason = allFailed and first.failReason or nil
            else
                -- Several DIFFERENT bindings claim one physical key (two plain
                -- hotkeys, or a hotkey and a chord prefix). At most one can win
                -- at the OS level, and no single cap can honestly say which --
                -- so say THAT instead of picking one. Only features that never
                -- started can still collide here: keyclaims lets one live binding
                -- have a key and leaves the others off the board.
                -- Marked inert via the same channel a failed binding uses, so
                -- the cap is never clickable and its reason reaches the hover
                -- hint rather than a click that quietly does the wrong thing.
                row.chord = false
                row.icon = nil
                row.label = i18n.format("trigger.actions", "%d actions", #g)
                row.failed = true
                row.failReason = i18n.format("hyper.conflict",
                    "%d bindings claim this key", #g)
            end
        end
        out[#out + 1] = row
    end
    table.sort(out, function(a, b) return a.key < b.key end)
    return json.asArray(out)
end

function view.describeTrigger(m)
    -- Actions first: a service that ALSO declares actions (window_deck,
    -- window_fan, bing_daily, ...) is, from the user's side, TRIGGERED -- its
    -- start() is plumbing (an idle controller so disable can tear down /
    -- restore), not what this summary should read. Only a PURE service (no
    -- actions: sleep_schedule, pointer_follows_window, ...) is truly always-on.
    local n = #m.actions
    if n == 1 then
        -- A DORMANT single action (no stored trigger, no defaultTrigger -- the
        -- "no uninvited hotkey grabs" shape) describes as "no trigger", which
        -- would read as "does nothing" for a feature whose start() runs the
        -- whole time. Fall through to the always-on label instead.
        local spec = deps.triggerFor(m, m.actions[1])
        if spec or not m.start then return triggers.describe(spec) end
    elseif n > 1 then
        return i18n.format("trigger.actions", "%d actions", n)
    end
    return i18n.t("trigger.alwaysOn", "always-on service")
end

-- Normalize one entry returned by a feature's schedule(ctx) descriptor into a
-- serializable shape the Timeline can plot. Returns the normalized row, or nil
-- to skip a malformed entry (logged by the caller). `kind` is exactly one of
-- everyMin / at / event / note (a non-time-anchored condition, e.g. "after 5m
-- idle"), so the UI can route it to the ruler, a lane, or the events column.
local function normalizeScheduleEntry(e)
    if type(e) ~= "table" or type(e.label) ~= "string" or e.label == "" then return nil end
    local row = { label = e.label, optionKey = e.optionKey, category = e.category }
    if e.everyMin ~= nil then
        local n = tonumber(e.everyMin)
        if not n or n <= 0 then return nil end
        row.kind = "everyMin"; row.everyMin = n
    elseif e.at ~= nil then
        local h, mm = triggers.parseTimeOfDay(e.at)   -- shape AND range
        if not h then return nil end
        row.kind = "at"; row.at = string.format("%02d:%02d", h, mm)
    elseif e.event ~= nil then
        row.kind = "event"; row.event = tostring(e.event)
    elseif e.note ~= nil then
        row.kind = "note"; row.note = tostring(e.note)
    else
        return nil
    end
    return row
end

-- A feature's self-reported schedule (its internal timers/events made visible),
-- or nil when it declares none. Runs schedule(ctx) under a read-only ctx (no
-- handle is bound -- ctxlib.make only defines closures) and quarantines a throw,
-- so a buggy descriptor never breaks describe(). Reads live option values via
-- ctx.opt, so derived times track the user's settings even while disabled.
local function scheduleFor(m)
    if type(m.schedule) ~= "function" then return nil end
    -- A descriptor is meant to be pure metadata (read ctx.opt / ctx.now, return
    -- a list). It still receives the full ctx, so a buggy one COULD bind a
    -- handle -- and describe() runs on every Timeline/Settings open. Tear the
    -- scope down afterward so any stray handle is stopped instead of leaking.
    local ctx, scope = ctxlib.make(m, nil, nil)
    local ok, entries = pcall(m.schedule, ctx)
    scope.teardown()
    if not ok then
        adapter.log(m.id .. ": schedule() failed: " .. tostring(entries))
        return nil
    end
    if type(entries) ~= "table" then return nil end
    local out = {}
    for _, e in ipairs(entries) do
        local row = normalizeScheduleEntry(e)
        if row then
            row.category = row.category or m.category
            out[#out + 1] = row
        else
            adapter.log(m.id .. ": skipped a malformed schedule entry")
        end
    end
    return out
end

-- The whole catalog as the config UI renders it: one row per feature, with its
-- localized text, options, per-action trigger editors, and self-reported
-- schedule. Rebuilt on every call, so a locale switch or a rebind is reflected
-- by re-describing -- never by re-registering.
function view.describe(withValues)
    local startFailures = deps.startFailures()
    local out = {}
    for _, m in ipairs(deps.all()) do
        local opts = {}
        for _, o in ipairs(m.options or {}) do
            -- Only when asked for: a value can be the user's own text, and this also goes out
            -- over MCP. A secret is never in here.
            local stored
            if withValues and o.type ~= "secret" then stored = deps.storedOption(m, o) end
            opts[#opts + 1] = {
                key = o.key, type = o.type,
                label = view.locOptionField(m, o, "label", o.label or o.key),
                default = o.default, min = o.min, max = o.max,
                values = o.values, labels = view.locOptionLabels(m, o), multiline = o.multiline,
                defaultLabel = view.locOptionField(m, o, "defaultLabel", o.defaultLabel),
                hint = view.locOptionField(m, o, "hint", o.hint),
                section = view.locOptionField(m, o, "section", o.section),
                actionLabel = view.locOptionField(m, o, "actionLabel", o.actionLabel),
                preview = o.preview,
                validate = o.validate, gatedBy = o.gatedBy, valuesFrom = o.valuesFrom,
                collapsible = o.collapsible,
                -- What the user made of it (nil: nothing, the default holds), and why that
                -- cannot be used. setOption never stores such a value; an editor can.
                stored = stored,
                problem = stored ~= nil and options.refusal(o, stored) or nil,
            }
        end
        local row = {
            id = m.id, name = view.locName(m), description = view.locDesc(m),
            summary = m.summary and i18n.tFeature(m.id, "summary", m.summary),
            category = m.category, version = m.version or "",
            -- Slot within the category section, low first; nil (the common case)
            -- means "sort me after the ranked ones, alphabetically". Carried to
            -- the host as-is so Settings and the README order identically.
            order = m.order,
            -- Optional per-feature SF Symbol; nil falls back host-side to the
            -- shared category glyph (see featureIcon in FeatureChrome.swift).
            icon = m.icon,
            context = m.context or "anywhere",
            requires = json.asArray(m.requires or {}),
            -- What this feature is allowed to reach (network / input / power /
            -- browser / files / commands). Empty for the majority, which is the
            -- informative part: most features touch nothing but windows and
            -- panels. Carried to the host so the config UI can show it -- a
            -- declaration nobody can see is only half of the auditability this
            -- gate exists for. asArray so an empty list crosses the bridge as
            -- [] rather than {} (see json.asArray / LuaState.any).
            capabilities = json.asArray(m.capabilities or {}),
            recommended = m.recommended == true,
            -- A global BEHAVIOR PREFERENCE (feature.json "preference": true), not a
            -- catalog capability: the Settings UI surfaces it in General > Behavior
            -- and filters it OUT of the feature list. Still a normal registered,
            -- enable/disable-able feature -- only its presentation differs.
            preference = m.preference == true,
            -- A USER EXTENSION (loaded from hammerdeck.extensionsDir, not the
            -- built-in catalog) -- stamped by registry.load; the Settings UI
            -- badges these so third-party-on-this-machine code is visible.
            extension = m.extension == true,
            kind = m.start and "service" or "action",
            enabled = deps.isEnabled(m.id),
            triggerDesc = view.describeTrigger(m),
            options = opts,
            failed = startFailures[m.id] ~= nil,
            error = startFailures[m.id],
            -- A feature-contributed native page (Homepage sidebar), if declared.
            -- Pure metadata; the host renders the view registered for this id.
            page = m.page and { title = i18n.tFeature(m.id, "page.title", m.page.title),
                                icon = m.page.icon or "doc" } or nil,
            -- Which Gallery animation stands in for this feature. Names only --
            -- the scene and its fixture payload live host-side (see
            -- FeatureArchetype.of); Lua never learns the vocabulary, on purpose.
            preview = m.preview and { archetype = m.preview.archetype,
                                      sample = m.preview.sample } or nil,
        }
        -- Each action carries its editable trigger (current + default) and
        -- whether a user override is in effect, so the config UI renders one
        -- trigger picker per action. Empty list for pure services.
        local actions = {}
        for _, a in ipairs(m.actions) do
            local current = deps.triggerFor(m, a)
            actions[#actions + 1] = {
                id = a.id, label = view.locActionLabel(m, a),
                description = view.locActionField(m, a, "description", a.description),
                mnemonic = view.locActionField(m, a, "mnemonic", a.mnemonic),
                -- Optional per-action SF Symbol; nil falls back host-side to the
                -- feature glyph (see actionImage in StatusBar.swift). Same field
                -- the command palette resolves via view.commandList.
                icon = a.icon,
                automatable = a.automatable == true,
                trigger = current,
                defaultTrigger = a.defaultTrigger,
                triggerOverridden = deps.storedTrigger(m, a) ~= nil,
                triggerDesc = triggers.describe(current),
                waiting = deps.waiting(m, a),
                -- Created + bound by an option editor (its inline shortcut), so the
                -- UI hides it from the generic per-action trigger sections.
                dynamic = a.dynamic == true,
            }
        end
        row.actions = actions
        -- A service's self-reported internal schedule (times/intervals/events it
        -- runs on its own, not via the trigger model). Absent for features that
        -- declare no schedule() descriptor. Powers the Automation Timeline.
        row.schedule = scheduleFor(m)
        out[#out + 1] = row
    end
    -- Modules that failed to even load/register: surface as inert "failed" rows
    -- so a broken plugin is visible in the UI rather than silently missing.
    for _, f in ipairs(deps.loadFailures()) do
        out[#out + 1] = {
            id = f.id or f.source, name = f.id or f.source,
            description = "Failed to load: " .. tostring(f.error),
            category = "failed", version = "",
            kind = "failed", enabled = false,
            triggerDesc = "load error", options = {},
            failed = true, error = tostring(f.error),
            -- Carried on the FAILED rows too, not just the live ones above: the
            -- host counts a folder's extensions from this list, and a rejected
            -- extension that reports as a built-in makes "nothing was found"
            -- indistinguishable from "all of them were refused".
            extension = tostring(f.source or ""):match("^extensions%.") ~= nil,
        }
    end
    return out
end

return view
