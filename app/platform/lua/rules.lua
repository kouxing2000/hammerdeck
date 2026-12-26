-- platform/rules.lua
--
-- The automation rules engine -- domain logic (pure Lua over the adapter seam).
-- A RULE binds a TRIGGER to an EFFECT, with a per-rule enabled flag:
--
--   { id = "safari-front", enabled = true,
--     on = { type = "state", signal = "frontmostApp", becomes = "Safari" },
--     effect = { kind = "notify", title = "Hammerdeck", text = "Safari is front" } }
--
-- This is the generalization of "any trigger can fire any action": a rule binds
-- ANY trigger to ANY effect, across features, without belonging to one.
--
-- Triggers: the existing hotkey/chord/schedule/event specs (bound via triggers.lua),
-- PLUS `state` triggers (M1) -- a STATE SIGNAL crossing a value, fired on the
-- false->true (`becomes`) or true->false (`leaves`) transition. State triggers are
-- bound HERE (signal subscription), not via triggers.bind (which maps 1:1 to an
-- adapter primitive).
--
-- Effects: command / notify (see effects.lua).
--
-- Persistence: the rule set lives in the `hammerdeck.rules` setting (JSON) -- the
-- same key the Settings Rules tab reads + writes. Mutations (add/remove/setEnabled)
-- persist and re-bind. Lifecycle mirrors the registry's; every binding is a handle
-- with .stop(), tracked so teardown leaks nothing.

local triggers = require("platform.triggers")
local effects  = require("platform.effects")
local signals  = require("platform.signals")
-- parkReason asks whether a command effect's target actually resolves. No new
-- edge in the layer graph: effects.lua already requires registry, and registry
-- requires nothing from here (only hammerdeck.lua requires rules), so this
-- cannot close a cycle.
local registry = require("platform.registry")
local keyclaims = require("platform.keyclaims")
local adapter  = require("platform.adapter")
local json     = require("platform.json")
local windows  = require("platform.windows")
local i18n     = require("platform.i18n")

local rules = {}

local specs = {}   -- id -> spec
local claimed = {} -- set of ids whose trigger is claimed (keyclaims binds it): the ENABLED rules

-- A rule's name in keyclaims, where it competes for a shortcut with the features'.
local function ruleKey(id) return "rule:" .. id end
-- Per-rule fire history (in-memory, this session): id -> { at, via, ok }. Surfaced
-- as the list's "fired 3m ago" / "not fired yet" status so a rule that's silently
-- never firing is visible at a glance. Reset on load (a fresh boot/reload).
local lastFire = {}

-- Per-rule consecutive-failure streak: id -> count of REAL fires that failed in a
-- row. Mirrors the registry's directly-bound `FAIL_ALERT_AFTER` path (which keys
-- by action), but keyed by RULE id -- after N real fires fail back-to-back, raise
-- ONE visible alert, then stay quiet until a success resets it (so a chain firing
-- several effects can't spray popups, and a persistently-dead rule can't spam).
-- A manual "Test" fire (via ~= nil) neither increments nor resets the streak --
-- its failure is already visible in the editor -- exactly as the registry's manual
-- menubar path stays out of the trigger-fired streak. This closes the asymmetry
-- where a scheduled rule silently dying was invisible to a user who never opened
-- the Rules tab.
local fireFailures = {}   -- id -> consecutive real-fire failure count
local FAIL_ALERT_AFTER = 3

-- The BREAKER: a RISKY rule (effects.risk -- lock, screensaver, empty Trash, run a
-- command) whose trigger fires BREAKER_LIMIT times within BREAKER_WINDOW seconds
-- is switched off, and the fire that crosses the line never runs its effect. The
-- case it exists for is the misconfigured rule that takes the Mac away -- "lock
-- when the screen unlocks" re-locks on every unlock, and with Hammerdeck a login
-- item a restart does not escape it. Scoped to risky rules because an ordinary
-- one legitimately fires this often: frontmostApp is push-backed, so "when Slack
-- loses focus, minimize it" fires on every app switch. Only AUTOMATED fires count
-- (state / event / schedule): a Test click or a hotkey press is the user acting,
-- and a person pressing a key is the rate limiter, not a loop. The window is sized
-- for the human-paced loop (each re-lock waits for an unlock), not a machine-speed one.
local BREAKER_LIMIT  = 5
local BREAKER_WINDOW = 120   -- seconds
local recentFires = {}       -- id -> ascending epoch seconds of recent real fires

-- Forward-declared: the breaker's trip persists from inside fire(), which is
-- defined above the mutation helpers.
local save

local RULES_SETTING = "hammerdeck.rules"

local function isEnabled(spec) return spec.enabled ~= false end

-- PARKED rules: a stored rule whose target isn't present THIS boot (a command
-- effect pointing at a renamed/removed/failed-to-load feature, or a state trigger
-- on a signal that no longer exists) fails validation. Rather than DROP it -- which
-- the next save() would make permanent, silently deleting the user's automation --
-- keep the raw spec here, re-persist it untouched, and surface it as "unavailable"
-- in the list. It re-activates automatically once its target returns (the next
-- load re-validates it), or the user can fix it (edit the JSON) or delete it.
local parked = {}   -- list of { spec = <raw table>, reason = <string>, address = <string|nil> }

-- A parked rule whose id is ALREADY TAKEN -- by a live rule or by an earlier
-- parked one -- is listed under an address of its own instead of its own id.
--
-- Without it `describe()` emits two rows carrying one id, and `RulesView` keys
-- `List(selection:)` and `ForEach` on exactly that: select, Test and delete then
-- resolve to whichever row SwiftUI picks, and `rules.remove` checks `specs`
-- first, so deleting the greyed duplicate deleted the LIVE rule. The user's
-- stored JSON is neither rewritten nor dropped -- parking exists so a rule is
-- never silently lost -- so the row needs an address the engine can map back.
-- `registry.lua:190-199` guards the identical hazard for load-failure rows.
--
-- \1 is the separator because a JSON string id could legitimately contain any
-- printable character. It makes a collision vanishingly unlikely, NOT impossible
-- -- \1 is legal inside a JSON string, so a user could type one. What makes a
-- collision harmless is the resolution: an address is matched by EXACT equality
-- against a token this module stamped, never parsed back into an index, and both
-- `remove` and `update` answer `specs` before they consult it. So the worst a
-- forged address can do is make a taken-id check say "taken".
--
-- The counter is MONOTONIC and the address is stamped onto the entry, so it names
-- an entry rather than a slot. `remove` and `update` both `table.remove(parked, ..)`,
-- which renumbers every later entry -- and `RulesView.editing` is a value snapshot
-- that is never re-derived from the refreshed list, so it can hand back an address
-- minted before that shift. A positional address would then resolve to a DIFFERENT
-- parked rule: the same wrong-row defect this whole scheme exists to close.
-- Never reset it, `rules.load` included -- a stale address must MISS and report
-- "no such rule", not land on whatever occupies that number next.
local PARK_TAG = "\1park"
local parkSeq = 0

---@param specId any
---@return string|nil address, nil for an id-less spec (never listed, so never addressed)
local function nextParkAddress(specId)
    if type(specId) ~= "string" or #specId == 0 then return nil end
    parkSeq = parkSeq + 1
    return specId .. PARK_TAG .. parkSeq
end

--- The parked entry an ADDRESS names, or nil when `id` is not an address.
--- Separate from parkedIndex so callers can ask "is this specifically the parked
--- row?" -- which is what lets remove/specJSON check it before `specs`.
---@param id any
---@return integer|nil
local function parkedIndexByAddress(id)
    if type(id) ~= "string" then return nil end
    for i, p in ipairs(parked) do
        if p.address == id then return i end
    end
    return nil
end

local function parkedIndex(id)
    local byAddr = parkedIndexByAddress(id)
    if byAddr then return byAddr end
    for i, p in ipairs(parked) do
        if type(p.spec) == "table" and p.spec.id == id then return i end
    end
    return nil
end

-- A short, user-facing reason a rule is parked (shown greyed in the list).
---@param spec table the rule that refused to load
---@param err string|nil the message `validate` raised, if the caller caught one
local function parkReason(spec, err)
    if type(spec) ~= "table" then return "rule is malformed" end
    -- An id already claimed by the copy that loaded first outranks every cause
    -- below: the rule cannot run under that id whatever else is wrong with it, and
    -- it is the one park reason the user can act on directly. `specs` already holds
    -- the winner by the time this runs (loadOne's assert is what parked this copy).
    if type(spec.id) == "string" and specs[spec.id] then
        return "another rule already uses the id '" .. spec.id .. "'"
    end
    -- Check the VERIFIABLE cause first -- a state trigger on a signal that no longer
    -- exists -- BEFORE the command-effect heuristic, or a gone-signal rule that
    -- also has a command effect would be misattributed to the feature.
    local on = spec.on
    if type(on) == "table" and on.type == "state"
        and type(on.signal) == "string" and not signals.exists(on.signal) then
        return "signal '" .. on.signal .. "' isn't available"
    end
    -- A command effect is the dominant cause once the signal is ruled out -- but
    -- only when its target really is gone. ASK, don't assume: the old form blamed
    -- the feature for EVERY remaining park with a command effect, so a rule parked
    -- for an unrelated reason reported "feature 'X' isn't available" while X sat
    -- there loaded and enabled. That sends the user to fix what was never broken,
    -- and the actual cause is left with no voice at all.
    local e = spec.effect
    if type(e) == "table" and e.kind == "command"
        and type(e.feature) == "string" and #e.feature > 0 then
        if not registry.isRegistered(e.feature) then
            return "feature '" .. e.feature .. "' isn't available"
        end
        -- The feature is here but the action is not: a renamed action id, which
        -- reads nothing like a missing feature and is fixed somewhere else.
        if registry.actionLabel(e.feature, e.action) == nil then
            return "feature '" .. e.feature .. "' has no action '"
                .. tostring(e.action) .. "'"
        end
    end
    -- Nothing structured matched. The refusal message from `validate` is the one
    -- place the ACTUAL cause is known, and the commonest park lands exactly here
    -- (an automated trigger meeting a non-automatable action) -- so surface it
    -- rather than logging it and telling the user "unavailable", which names no
    -- cause and suggests no fix. It sits BELOW the cases above because those are
    -- worded for a reader; this one is worded for whoever wrote the rule.
    if type(err) == "string" then
        local msg = err:gsub("^.-:%d+:%s*", "")     -- Lua's file:line prefix
        msg = msg:gsub("^rule '[^']*':%s*", "")     -- the id the row already shows
        if #msg > 0 then return msg end
    end
    return "rule is currently unavailable"
end

--- Validate a rule spec. Throws on malformed; returns the spec on success.
--- Enforces the CONTEXT POLICY: an automated trigger (schedule/event/state --
--- nobody present) may only run a context-free effect (mirrors the registry's
--- per-action automatable gate, applied to the whole effect).
---@param spec table a rule spec
---@return table
function rules.validate(spec)
    assert(type(spec) == "table", "rule must be a table")
    assert(type(spec.id) == "string" and #spec.id > 0, "rule needs a string id")
    assert(type(spec.on) == "table", "rule '" .. spec.id .. "' needs an `on` trigger spec")
    if spec.enabled ~= nil then
        assert(type(spec.enabled) == "boolean", "rule '" .. spec.id .. "' enabled must be boolean")
    end
    if spec.name ~= nil then
        assert(type(spec.name) == "string", "rule '" .. spec.id .. "' name must be a string")
    end
    if spec.autoDisabledAt ~= nil then
        assert(type(spec.autoDisabledAt) == "number",
            "rule '" .. spec.id .. "' autoDisabledAt must be a number (epoch seconds)")
    end
    triggers.validate(spec.on)
    if spec.on.type == "state" then
        assert(signals.exists(spec.on.signal),
            "rule '" .. spec.id .. "': unknown signal '" .. tostring(spec.on.signal) .. "'")
    end
    effects.validate(spec.effect)
    -- The one trigger a lockout effect re-fires by itself: every unlock locks
    -- again. Refused at save, before the breaker has to catch it at runtime.
    -- `wake` stays allowed -- locking does not sleep the system, so "lock when the
    -- Mac wakes" cannot loop, and it is a real security rule.
    if spec.on.type == "event" and spec.on.event == "screenUnlock"
        and effects.risk(spec.effect) == "lockout" then
        error("rule '" .. spec.id .. "': locking the screen when it unlocks would lock "
            .. "you out -- it re-locks on every unlock. Pick a different trigger.")
    end
    if triggers.isAutomated(spec.on) and effects.requiresContext(spec.effect) then
        error("rule '" .. spec.id .. "': an automated trigger (" .. spec.on.type
            .. ") cannot run a context-dependent effect -- its action is not automatable. "
            .. "Use a hotkey/chord trigger, or mark the action automatable.")
    end
    return spec
end

local function loadOne(spec)
    rules.validate(spec)
    assert(not specs[spec.id], "duplicate rule id: " .. spec.id)
    specs[spec.id] = spec
end

--- Replace the rule set with `list` (stops running rules first; does NOT start
--- the new ones -- call startAll). Each rule is validated under quarantine: a
--- malformed rule is logged and skipped so one typo never drops the rest. Does
--- NOT persist (it is the LOAD direction). Returns the count kept.
---@param list table[]|nil
---@return integer
function rules.load(list)
    rules.stopAll()
    specs = {}
    parked = {}
    lastFire = {}      -- a fresh boot/reload starts the fire history clean
    recentFires = {}   -- ...and the breaker's window
    fireFailures = {}  -- ...and the failure streaks
    for _, spec in ipairs(list or {}) do
        local ok, err = pcall(loadOne, spec)
        if not ok then
            local who = (type(spec) == "table" and spec.id) or "?"
            -- Don't drop it -- PARK it (preserved + surfaced as unavailable), so a
            -- transient target absence never silently deletes a user's rule. Only a
            -- table (a real rule) is worth keeping; raw corruption is let go.
            adapter.log("rule load PARKED [" .. tostring(who) .. "]: " .. tostring(err))
            if type(spec) == "table" then
                parked[#parked + 1] = {
                    spec = spec, reason = parkReason(spec, err),
                    address = nextParkAddress(spec.id),
                }
            end
        end
    end
    return rules.count()
end

-- The values a rule's TRIGGER makes available to its effect (for params bound to
-- the trigger rather than a literal -- see effects.resolveParam / TRIGGER_*). The
-- matched entity comes from whichever transition the rule uses (`becomes` OR
-- `leaves`), and is published on BOTH edges. CAVEAT: on a LEAVE edge the entity may
-- already be GONE -- a disconnected display, a quit app -- so a from-trigger effect
-- that acts ON it (paint that display, minimize that app) finds nothing and fails.
-- The signal's `goneOnLeave` meta marks exactly those signals so the host can warn
-- (RulesView.leaveGoneFootgun). The one leave edge where the entity SURVIVES is
-- frontmostApp "loses focus" (the app is still running -- you clicked away), the
-- flagship minimize-on-focus-loss case, so frontmostApp is not marked. Spec-derived,
-- so it works on a real fire AND the Test button (both go through `fire`). The
-- "any X -> the entered one" case is future work (it needs bindOne to diff the set).
local function triggerContext(spec)
    local on = spec.on
    if type(on) ~= "table" or on.type ~= "state" then return {} end
    local value
    if on.becomes ~= nil then value = on.becomes
    elseif on.leaves ~= nil then value = on.leaves end
    if value == nil then return {} end
    -- For an app-identity signal, publish the STABLE bundle id (not the stored display
    -- name) so a from-trigger effect (@trigger:app) finds the running app even when its
    -- localizedName has drifted from the name the rule was authored with -- the case
    -- bundle-id matching exists for. The native seam dual-matches a bundle id; the name
    -- stays the value for signals/rules without one.
    local sig = signals.get(on.signal)
    if sig and sig.bundleIdMatch and type(on.bundleId) == "string" and #on.bundleId > 0 then
        value = on.bundleId
    end
    -- The signal declares which context key it publishes (meta.provides) -- so this
    -- never hardcodes "displaysPresent -> display". A signal with no `provides`
    -- (an enum like appearance) contributes nothing bindable.
    local m = signals.meta(on.signal)
    local field = m and m.provides
    if field then return { [field] = value } end
    return {}
end

-- Dispatch a rule's effect, logging the outcome either way. The SUCCESS log
-- matters: a rule that silently never runs (a typo'd app name that no app ever
-- matches, an effect targeting a now-disabled feature) is otherwise impossible
-- to diagnose -- this trace ("Open Logs" in the menubar) is the only window in.
-- The user-facing name for a rule in a failure alert: its label if set, else its
-- plain-English sentence (what the UI shows for an unnamed rule), else the bare
-- id -- so the alert names the rule the way the Rules list does, never a raw id.
local function ruleLabel(spec, id)
    if type(spec.name) == "string" and spec.name ~= "" then
        return "Rule '" .. spec.name .. "'"
    end
    local okSent, sent = pcall(rules.sentence, spec)
    if okSent and type(sent) == "string" and sent ~= "" then
        return 'Rule "' .. sent .. '"'
    end
    return "Rule '" .. tostring(id) .. "'"
end

-- The breaker's sentence, localized where it is shown -- the spec stores only
-- WHEN it tripped, so a language switch re-renders it rather than showing the
-- language that was active at the time.
local function autoDisabledReason()
    return i18n.format("rules.autoDisabled",
        "Turned off automatically: it fired %1$d times within %2$d minutes",
        BREAKER_LIMIT, BREAKER_WINDOW // 60)
end

-- Record one REAL fire of a risky rule and say whether it crosses the breaker's
-- line. Returns true when this fire is the BREAKER_LIMIT-th inside the window.
---@param id string
---@param now integer epoch seconds
---@return boolean tripped
local function breakerCounts(id, now)
    local kept = {}
    for _, t in ipairs(recentFires[id] or {}) do
        if now - t < BREAKER_WINDOW then kept[#kept + 1] = t end
    end
    kept[#kept + 1] = now
    recentFires[id] = kept
    return #kept >= BREAKER_LIMIT
end

-- The rule as the Rules list names it -- its label, else its plain-English
-- sentence, else the id -- bare, for a localized template to place.
local function ruleDisplayName(spec, id)
    if type(spec.name) == "string" and spec.name ~= "" then return spec.name end
    local okSent, sent = pcall(rules.sentence, spec)
    if okSent and type(sent) == "string" and sent ~= "" then return sent end
    return tostring(id)
end

-- Tell the user something the engine decided on its own. Notification Center,
-- not the 2s toast adapter.alert shows: a trip usually lands while the screen is
-- locked (that is the loop it stops), and NC is the channel that shows on the lock
-- screen and keeps history. Falls back to the toast where NC is unavailable (a dev
-- `swift run` has no app bundle), exactly as the notify effect does.
---@param title string
---@param body string
local function tell(title, body)
    local okN, delivered = pcall(adapter.systemNotify, title, body)
    if not (okN and delivered) then adapter.alert(title .. "\n\n" .. body) end
end

-- Switch a rule off because the breaker tripped: persisted (enabled=false plus
-- WHEN), so it stays off across a relaunch -- the loop it stops would otherwise
-- come straight back at login. Only THIS rule's binding is stopped, and
-- synchronously: we are inside its own trigger callback, and stopping one
-- subscription there is safe on every trigger path, where a full restart() would
-- add subscribers to the very table the signal is iterating.
---@param id string
---@param spec table
---@param risk string
local function trip(id, spec, risk)
    spec.enabled = false
    spec.autoDisabledAt = adapter.now()
    recentFires[id] = nil
    save()
    keyclaims.drop(ruleKey(id)); claimed[id] = nil
    adapter.log("rule '" .. id .. "' TURNED OFF by the breaker: " .. BREAKER_LIMIT
        .. " fires within " .. BREAKER_WINDOW .. "s on a " .. risk
        .. " effect -- this fire's effect was not run")
    tell(i18n.format("rules.autoDisabledTitle", '"%s" was turned off', ruleDisplayName(spec, id)),
        i18n.format("rules.autoDisabledBody",
            "It fired %1$d times within %2$d minutes, so Hammerdeck turned it off in case "
                .. "it is stuck in a loop. Turn it back on in Settings > Rules once it's fixed.",
            BREAKER_LIMIT, BREAKER_WINDOW // 60))
end

local function fire(id, spec, via)
    if via == nil and triggers.isAutomated(spec.on) then
        local risk = effects.risk(spec.effect)
        if risk and breakerCounts(id, adapter.now()) then
            trip(id, spec, risk)
            return false, autoDisabledReason()
        end
    end
    local context = triggerContext(spec)
    -- A rule the user fired with its own shortcut or chord is the user's run, so a
    -- command effect counts it toward the opt-in feature statistics; an automated
    -- trigger or the Test button never does.
    context._byUser = (via == nil and not triggers.isAutomated(spec.on)) or nil
    local ok, note = effects.dispatch(spec.effect, context)
    -- Stamp the fire history (the list's "fired/not-fired" status). A real trigger
    -- fire has no `via`; the Test button passes "test" so the UI can distinguish.
    lastFire[id] = { at = adapter.now(), via = via, ok = ok }
    -- A manual test ("Test" button) tags the trace as [test] so it never reads
    -- like the trigger itself fired -- this log is the only window into what ran.
    local tag = (type(via) == "string" and via ~= "") and (" [" .. via .. "]") or ""
    if ok then
        local msg = "rule '" .. id .. "'" .. tag .. " fired -> " .. effects.describe(spec.effect)
        -- A partial success (e.g. a layout that moved some-but-not-all windows)
        -- carries a note -- append it so a half-firing rule isn't silently "fired".
        if type(note) == "string" and note ~= "" then msg = msg .. " (" .. note .. ")" end
        adapter.log(msg)
    else
        adapter.log("rule '" .. id .. "'" .. tag .. " effect FAILED: " .. tostring(note))
    end
    -- Failure-streak alert -- only REAL fires count (a manual Test neither
    -- increments nor resets, matching the registry's manual menubar path).
    if via == nil then
        if ok then
            fireFailures[id] = nil   -- a success clears the streak
        else
            local n = (fireFailures[id] or 0) + 1
            fireFailures[id] = n
            if n == FAIL_ALERT_AFTER then
                adapter.alert(ruleLabel(spec, id) .. " keeps failing:\n" .. tostring(note)
                    .. "\n\nSee \"Open Logs\" in the menubar for details.")
            end
        end
    end
    return ok, note
end

-- Bind one rule's trigger to its effect, returning a .stop() handle. State
-- triggers subscribe to the signal and fire on the matching transition; all
-- other types go through the adapter via triggers.bind.
local function bindOne(id, spec)
    if spec.on.type == "state" then
        local sig = signals.get(spec.on.signal)   -- existence guaranteed by validate
        local wantEnter = spec.on.becomes ~= nil
        -- NB: explicit branch, not `wantEnter and spec.on.becomes or spec.on.leaves`
        -- -- that idiom collapses to leaves when becomes is the boolean `false`
        -- (e.g. a future "onAC becomes false" rule).
        local target
        if wantEnter then target = spec.on.becomes else target = spec.on.leaves end
        -- An app signal (frontmostApp) stores the STABLE bundle id beside the display
        -- name; match on it when present so a locale-renamed app still fires. The
        -- signal's value carries both id + name, so the name (becomes/leaves) remains
        -- the fallback for free-typed values. GATED on sig.bundleIdMatch: a stray
        -- bundleId on a name/enum/set signal (a hand-authored JSON rule, or a stale id
        -- left by switching signals in the form) would otherwise make the target a
        -- bundle id the signal never matches -- a silent dead rule.
        if sig.bundleIdMatch and type(spec.on.bundleId) == "string" and #spec.on.bundleId > 0 then
            target = spec.on.bundleId
        end
        -- `sig.match` is bundle-id/name for frontmostApp, scalar `==` for enum signals,
        -- set-membership for displaysPresent ("DELL" is IN the connected-displays
        -- list). Seed from the CURRENT value so we only fire on a real change, never on bind.
        local matched = sig.match(sig.read(), target)
        return sig.subscribe(function(v)
            local now = sig.match(v, target)
            if now ~= matched then
                if (wantEnter and now) or ((not wantEnter) and (not now)) then
                    fire(id, spec)
                end
                matched = now
            end
        end, "rule:" .. id)
    end
    return triggers.bind(spec.on, function() fire(id, spec) end, "rule:" .. id)
end

-- SAFE MODE: holding Option while Hammerdeck launches pauses the engine for the
-- session. Rules still load (Settings lists them, and edits persist) but none is
-- bound -- including by the restart() every edit runs, so switching off one bad
-- rule cannot re-arm the others. The escape hatch for a loop the breaker does not
-- catch; it lasts until Hammerdeck restarts (a Reload stays paused).
local paused = false

--- Pause (or resume) the whole engine; pausing unbinds every live rule.
---@param on boolean
function rules.setPaused(on)
    paused = (on == true)
    keyclaims.freezeOwners(paused)
    if paused then rules.stopAll(); keyclaims.settle() end
end

---@return boolean
function rules.isPaused() return paused end

--- Safe mode at launch (Option held): pause, and say so where it will be seen.
function rules.enterSafeMode()
    rules.setPaused(true)
    tell(i18n.t("rules.safeModeTitle", "Safe mode: rules paused"),
        i18n.t("rules.safeModeBody", "Option was held at launch, so no rules run until "
            .. "Hammerdeck restarts. Fix or turn off the rule in Settings > Rules."))
end

local function keyOwner(spec)
    return i18n.format("keys.rule", 'Rule "%s"', ruleDisplayName(spec, spec.id))
end

--- Claim the trigger of every ENABLED rule that has not claimed it yet, and bind what
--- can be bound (see keyclaims). A bind throw is contained per rule, not fatal to the
--- rest. A no-op while paused (safe mode).
function rules.startAll()
    if paused then
        adapter.log("rules: safe mode -- " .. rules.count() .. " rule(s) loaded, none bound")
        return
    end
    for id, spec in pairs(specs) do
        if isEnabled(spec) and not claimed[id] then
            claimed[id] = true
            keyclaims.put(ruleKey(id), {
                spec = spec.on, own = true,
                name = function() return keyOwner(spec) end,
                bind = function() return bindOne(id, spec) end,
            })
        end
    end
    keyclaims.settle()
end

--- Unbind every rule and withdraw its claim. Idempotent. Hands no key on: every caller
--- goes on to settle, or is tearing down.
function rules.stopAll()
    for id in pairs(claimed) do keyclaims.drop(ruleKey(id)) end
    claimed = {}
end

-- Persist the current set (id-sorted) to the settings store, and re-bind. A full
-- rebuild on each mutation (the set is small) avoids partial-state bugs.
function save()
    -- Persist the live rules AND the parked ones (verbatim), so a mutation never
    -- drops a rule that's merely unavailable this boot.
    local all = rules.all()
    for _, p in ipairs(parked) do
        if type(p.spec) == "table" then all[#all + 1] = p.spec end
    end
    local encoded = json.encode(all)
    if type(encoded) ~= "string" then
        -- Never write a nil (which would CLEAR the key and wipe every rule); a
        -- valid rule set always encodes, so this only guards a genuine bug.
        adapter.log("rules save FAILED: encode returned non-string; persisted rules left untouched")
        return
    end
    adapter.setSetting(RULES_SETTING, encoded)
end
local function restart()
    rules.stopAll()
    rules.startAll()
end

--- Read the rules config from the `hammerdeck.rules` setting (a JSON array),
--- decode, and load it -- the source the boot uses and the Settings UI writes.
--- Missing / empty / malformed -> zero rules (logged), never a throw.
---@return integer
function rules.loadFromSettings()
    local raw = adapter.getSetting(RULES_SETTING, nil)
    -- An empty list, not an early return: a reload must also stop the rules it had.
    if type(raw) ~= "string" or #raw == 0 then return rules.load({}) end
    local data, err = json.decode(raw)
    if type(data) ~= "table" or (#data == 0 and next(data) ~= nil) then
        -- The next edit writes a fresh list over this setting, so keep the original.
        adapter.setSetting(RULES_SETTING .. ".damaged", raw)
        adapter.log("rules config is unreadable, kept as " .. RULES_SETTING .. ".damaged: " .. tostring(err))
        tell(i18n.t("rules.damagedTitle", "Automation rules could not be read"),
            i18n.t("rules.damagedBody", "None are running. The saved copy was kept, so it can still be repaired."))
        return rules.load({})
    end
    return rules.load(data)
end

-- The lowest unused "ruleN" id (so generated ids stay stable + collision-free).
local function freshId()
    local n = 1
    while specs["rule" .. n] or parkedIndex("rule" .. n) or keyclaims.answered(ruleKey("rule" .. n)) do
        n = n + 1
    end
    return "rule" .. n
end

-- Who a rule about to be stored would have to displace, unless that was settled before:
-- an edit that keeps the same key does not reopen the question.
---@return string[]
local function contest(spec)
    if not isEnabled(spec) then return {} end
    local key = ruleKey(spec.id)
    local rivals = keyclaims.rivals(key, spec.on)
    local prev = specs[spec.id]
    if prev and triggers.conflicts(prev.on, spec.on) and keyclaims.decided(key, rivals) then
        return {}
    end
    return rivals
end

-- Record the answer for a rule being stored. One that moved to another key starts clean.
local function settleContest(spec, rivals, takes)
    local prev = specs[spec.id]
    if prev and not triggers.conflicts(prev.on, spec.on) then keyclaims.forget(ruleKey(spec.id)) end
    if takes ~= nil then keyclaims.decide(ruleKey(spec.id), rivals, takes) end
end

--- Add a rule (the UI "Add" action). Assigns an id if absent, validates, then
--- persists + binds. Returns (true, id) or (false, reason). `takes` answers
--- rules.keyQuestion: true = this rule gets the key, false = its holder keeps it and
--- the rule waits. Without an answer a taken key is refused.
---@param spec table
---@param takes boolean|nil
---@return boolean ok
---@return string reason_or_id
function rules.add(spec, takes)
    if type(spec) ~= "table" then return false, "rule must be a table" end
    if spec.id == nil then spec.id = freshId() end
    local okV, err = pcall(rules.validate, spec)
    if not okV then return false, tostring(err) end
    if specs[spec.id] or parkedIndex(spec.id) then
        return false, "duplicate rule id: " .. spec.id
    end
    local rivals = contest(spec)
    if #rivals > 0 and takes == nil then
        return false, keyclaims.conflict(ruleKey(spec.id), spec.on) or "shortcut in use"
    end
    settleContest(spec, rivals, takes)
    specs[spec.id] = spec
    save(); restart()
    return true, spec.id
end

--- Add a rule from a JSON string (the host builds the spec, passes JSON).
---@param str string
---@param takes boolean|nil see rules.add
---@return boolean ok
---@return string reason_or_id
function rules.addJSON(str, takes)
    local data, err = json.decode(tostring(str))
    if type(data) ~= "table" then return false, "invalid JSON: " .. tostring(err) end
    return rules.add(data, takes)
end

--- Remove a rule by id. Returns (true) or (false, reason).
function rules.remove(id)
    lastFire[id] = nil      -- drop its fire history too
    fireFailures[id] = nil  -- ...and its failure streak
    recentFires[id] = nil   -- ...and its breaker window
    -- No address branch is needed here: an address is not a key in `specs`, so it
    -- falls through to the parked lookup below, which resolves it. That is the
    -- whole repair -- before, the greyed row was addressed by the id it SHARED,
    -- this `specs` hit answered first, and the live rule was deleted instead.
    if specs[id] then
        specs[id] = nil
        keyclaims.forget(ruleKey(id))
        save(); restart()
        return true
    end
    -- a parked (unavailable) rule: drop it too -- no rebind needed (it was never bound)
    local pi = parkedIndex(id)
    if pi then
        local own = table.remove(parked, pi).spec.id
        -- A copy shares its id with a rule that runs, and the answers are that one's.
        if not specs[own] then keyclaims.forget(ruleKey(own)) end
        save()
        return true
    end
    return false, "no such rule: " .. tostring(id)
end

--- Toggle a rule on/off (kept in the set either way). Returns (true) or (false, reason).
--- `takes` as in rules.add; without an answer a rule whose key is taken waits for it.
function rules.setEnabled(id, on, takes)
    local spec = specs[id]
    if not spec then return false, "no such rule: " .. tostring(id) end
    spec.enabled = (on == true)
    settleContest(spec, contest(spec), takes)
    -- Turning a rule back on is the user overruling the breaker: the reason goes,
    -- and the window starts empty rather than one fire short of tripping again.
    if spec.enabled then spec.autoDisabledAt = nil; recentFires[id] = nil end
    save(); restart()
    return true
end

--- Replace an EXISTING rule's spec in place (the UI "Save changes" on edit). The
--- id is preserved -- editing keeps the rule's identity and list position --
--- whatever id the incoming spec carried. Validated under the same policy as add.
--- Returns (true) or (false, reason).
---@param id string
---@param spec table
---@param takes boolean|nil see rules.add
---@return boolean ok
---@return string|nil reason
function rules.update(id, spec, takes)
    local pi = parkedIndex(id)
    if not specs[id] and not pi then return false, "no such rule: " .. tostring(id) end
    if type(spec) ~= "table" then return false, "rule must be a table" end
    -- Editing a duplicate-id row: the id is the very thing that is broken, so the
    -- edit has to change it. Forcing `spec.id = id` here would either write the
    -- \1 address into the user's stored rule, or silently overwrite the LIVE rule
    -- that owns the id -- a merge they never asked for and could not see.
    -- `specs` first: a LIVE rule's id always means that rule, even in the
    -- vanishing case where the user chose an id byte-identical to a stamped
    -- address. Otherwise this branch would refuse their ordinary edit, or un-park
    -- an unrelated rule under it.
    local addr = (not specs[id]) and parkedIndexByAddress(id) or nil
    if addr then
        local dupId = parked[addr].spec.id
        if type(spec.id) ~= "string" or spec.id == "" or spec.id == dupId then
            return false, "duplicate rule id '" .. tostring(dupId)
                .. "': give this copy a different id"
        end
        if specs[spec.id] or (parkedIndex(spec.id) and parkedIndex(spec.id) ~= addr) then
            return false, "duplicate rule id: " .. spec.id
        end
        id = spec.id
        pi = addr
    end
    spec.id = id
    -- The form sends no `enabled` -- the list's toggle owns it -- so keep a rule
    -- that is OFF off: saving an edit must not switch it back on, least of all one
    -- the breaker turned off, which stays off until the user turns it on. The JSON
    -- editor sends the field, and what it sends is honored.
    local prev = specs[id] or (pi and parked[pi].spec) or nil
    if spec.enabled == nil and type(prev) == "table" and prev.enabled == false then
        spec.enabled = false
        spec.autoDisabledAt = prev.autoDisabledAt
    end
    local okV, err = pcall(rules.validate, spec)
    if not okV then return false, tostring(err) end
    local rivals = contest(spec)
    if #rivals > 0 and takes == nil then return false, keyclaims.conflict(ruleKey(id), spec.on) end
    settleContest(spec, rivals, takes)
    if pi then table.remove(parked, pi) end   -- the edit fixed it: un-park into the live set
    lastFire[id] = nil                         -- behavior changed: the old fire no longer applies
    fireFailures[id] = nil                      -- ...so does its failure streak
    recentFires[id] = nil                       -- ...and its breaker window
    -- The reason only describes an OFF rule; the JSON editor round-trips it, so a
    -- rule saved as enabled must not carry a stale one.
    if isEnabled(spec) then spec.autoDisabledAt = nil end
    specs[id] = spec
    save(); restart()
    return true
end

--- Update a rule from a JSON spec string (the host builds the spec, passes JSON).
---@param id string
---@param str string
---@param takes boolean|nil see rules.add
---@return boolean ok
---@return string|nil reason
function rules.updateJSON(id, str, takes)
    local data, err = json.decode(tostring(str))
    if type(data) ~= "table" then return false, "invalid JSON: " .. tostring(err) end
    return rules.update(id, data, takes)
end

--- What to ask before saving or switching on a rule: { shortcut, wants, holds } when
--- somebody holds its key, else nil. Only reads. `str` = the JSON about to be saved
--- (`id` "" for a new rule); without it, the stored rule `id` as if it were on.
---@param id string
---@param str string|nil
---@return table|nil
function rules.keyQuestion(id, str)
    local prev = specs[id]
    local spec = str and json.decode(str) or nil
    if not str and prev then
        spec = {}
        for k, v in pairs(prev) do spec[k] = v end
        spec.enabled = true
    end
    if type(spec) ~= "table" then return nil end
    spec.id = id ~= "" and id or spec.id or freshId()
    -- As rules.update: an edit does not switch an OFF rule back on.
    if spec.enabled == nil and prev and prev.enabled == false then return nil end
    if not pcall(rules.validate, spec) or #contest(spec) == 0 then return nil end
    return keyclaims.question(ruleKey(spec.id), spec.on, keyOwner(spec))
end

--- The canonical JSON of ONE rule's stored spec (the advanced "Edit as JSON"
--- editor loads this, so it sees the rule's FULL shape -- including advanced
--- fields the guided form can't represent, e.g. a placement's titlePattern).
--- Returns (json) or (nil, reason).
---@param id string
---@return string|nil json
---@return string|nil reason
function rules.specJSON(id)
    local spec = specs[id]
    if not spec then
        local pi = parkedIndex(id)   -- a parked rule is editable too (fix its JSON to un-park)
        if pi then spec = parked[pi].spec end
    end
    if not spec then return nil, "no such rule: " .. tostring(id) end
    local str, err = json.encode(spec)
    if not str then return nil, "encode failed: " .. tostring(err) end
    return str
end

--- Fire a rule's effect ON DEMAND -- the Settings "Test" button. Bypasses the
--- trigger entirely, so a user can verify the effect works WITHOUT staging the
--- real-world condition (plugging in a monitor, switching apps). Works on a
--- DISABLED rule too (you're testing the effect, not the binding). Returns
--- (ok, note_or_reason): `note` is a partial-success message (e.g. a layout that
--- moved some-but-not-all windows), `reason` is the failure cause.
---@param id string
---@return boolean ok
---@return string|nil noteOrReason
function rules.fire(id)
    local spec = specs[id]
    if not spec then return false, "no such rule: " .. tostring(id) end
    return fire(id, spec, "test")
end

--- Number of loaded rules.
---@return integer
function rules.count()
    local n = 0
    for _ in pairs(specs) do n = n + 1 end
    return n
end

--- Number of currently-bound rules (tests / diagnostics).
---@return integer
function rules.liveCount()
    local n = 0
    for id in pairs(claimed) do
        if keyclaims.isLive(ruleKey(id)) then n = n + 1 end
    end
    return n
end

--- The loaded rules (full specs), id-sorted. Backs persistence + describe.
---@return table[]
function rules.all()
    local out = {}
    for _, spec in pairs(specs) do out[#out + 1] = spec end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

--- Serializable rows for the Settings Rules list: { id, enabled, triggerDesc,
--- effectDesc }. The host renders this; the spec -> string formatting lives in
--- triggers.describe / effects.describe.
---@return table[]
function rules.describe()
    local out = {}
    for _, spec in ipairs(rules.all()) do
        -- The plain-English sentence (same one the editor's Name placeholder shows),
        -- so an UNNAMED rule lists as that sentence -- the placeholder is then a true
        -- preview of the row. pcall-guarded: a spec the grammar can't phrase falls back
        -- to "" and the host shows trigger -> effect instead.
        local okSent, sent = pcall(rules.sentence, spec)
        local row = {
            id          = spec.id,
            name        = spec.name or "",   -- the user's label (blank if unnamed)
            enabled     = isEnabled(spec),
            sentence    = okSent and sent or "",
            triggerDesc = triggers.describe(spec.on),
            effectDesc  = effects.describe(spec.effect),
            -- the raw spec halves, so the Settings Rules tab can PRE-FILL the edit
            -- form (the reverse of the Add form's buildSpec).
            on          = spec.on,
            effect      = spec.effect,
            -- a "from the trigger" effect reacts to its trigger, so it can't be
            -- fired in isolation -- the host hides the Test button for it.
            contextBound = effects.usesTriggerContext(spec.effect),
            -- nil for an ordinary rule; the host badges a risky one.
            risk        = effects.risk(spec.effect),
            waiting     = keyclaims.waiting(ruleKey(spec.id)),
        }
        if not isEnabled(spec) and spec.autoDisabledAt then
            row.autoDisabledReason = autoDisabledReason()
        end
        -- Fire status (this session): present only once the rule has fired.
        local lf = lastFire[spec.id]
        if lf then
            row.lastFired     = lf.at
            row.lastFiredTest = (lf.via == "test")
            row.lastFiredOk   = (lf.ok ~= false)
        end
        out[#out + 1] = row
    end
    -- Parked (unavailable) rules, surfaced AFTER the live ones so the user sees a
    -- rule preserved-but-not-firing (with the reason) instead of a silent gap. Only
    -- id'd specs are listed (an id is needed to select/edit/delete the row); an
    -- id-less corrupt spec is still preserved on disk by save(), just not shown.
    -- Track the ids already listed: a parked copy of an id that is ALREADY on the
    -- page gets its address instead, or the list carries two rows with one identity.
    -- Non-colliding parked rows keep their own id, so nothing else has to learn
    -- about addresses. The row says WHY through `reason`, which parkReason already
    -- sets to the duplicate message and RulesView already renders as the subtitle.
    local listed = {}
    for _, row in ipairs(out) do listed[row.id] = true end
    for _, p in ipairs(parked) do
        local spec = p.spec
        if type(spec.id) == "string" and #spec.id > 0 then
            local okSent, sent = pcall(rules.sentence, spec)
            local rowId = (listed[spec.id] and p.address) or spec.id
            listed[rowId] = true
            out[#out + 1] = {
                id          = rowId,
                name        = (type(spec.name) == "string") and spec.name or "",
                enabled     = false,
                sentence    = okSent and sent or "",
                triggerDesc = triggers.describe(type(spec.on) == "table" and spec.on or nil),
                effectDesc  = effects.describe(spec.effect),
                on          = (type(spec.on) == "table") and spec.on or {},
                effect      = (type(spec.effect) == "table") and spec.effect or {},
                unavailable = true,
                reason      = p.reason,
            }
        end
    end
    return out
end

-- Lowercase only the first character (so an effect fragment reads mid-sentence:
-- "Minimize it" -> "minimize it"). Shared with effects.lua via platform.text.
local lowerFirst = require("platform.text").lowerFirst

-- A friendly clause for a system event in the read-back ("the Mac wakes").
local EVENT_PHRASES = {
    wake = "the Mac wakes", sleep = "the Mac sleeps",
    screenLock = "the screen locks", screenUnlock = "the screen unlocks",
    screenChanged = "the displays change",
}
local function eventPhrase(ev)
    local en = EVENT_PHRASES[ev]
    if not en then return tostring(ev) end
    return i18n.t("rules.event." .. ev, en)
end

--- A plain-language read-back of a rule spec, e.g. "When Slack loses focus,
--- minimize it." Composed HERE (not in triggers.describe) because natural phrasing
--- needs BOTH the signal's verbs (signals.meta) and the effect (effects.describe) --
--- only this layer sees both. The effect half uses pronoun mode so a from-trigger
--- param reads as "it" (its antecedent is the trigger value earlier in the line).
--- An ENTITY signal (provides app/display) reads "<value> <verb>" ("Slack loses
--- focus"); a PROPERTY signal reads "the <name> <verb> <value>" ("the power source
--- becomes battery"); a schedule LEADS the line without "When". Returns "" when the
--- spec is too incomplete to read (the host then shows a placeholder).
---
--- DELIBERATELY ENGLISH (bare string literals, no i18n) -- the signal verbs
--- (signals.meta) and the effect words (effects.describe) are English literals too,
--- so the whole read-back stays one language. Routing only the GLUE through i18n
--- would yield a half-translated "当 the power source becomes battery 时" the moment
--- a key landed. If the rules describe layer is ever localized, do it holistically
--- (verbs + effects + this), not piecemeal here.
---@param spec table
---@return string
function rules.sentence(spec)
    if type(spec) ~= "table" or type(spec.on) ~= "table" or type(spec.effect) ~= "table" then
        return ""
    end
    local effectClause = lowerFirst(effects.describe(spec.effect, { pronoun = true }))
    if effectClause == "" then return "" end
    -- The GRAMMAR is a template, not concatenation. English wants an article and
    -- subject-verb-object ("When the power source becomes battery, lock the screen.");
    -- Chinese wants neither the article nor that order. Hardcoding `"the " .. label`
    -- hands a translator a sentence they cannot fix -- so the clause and the sentence
    -- are each ONE format string a locale owns end to end.
    local on = spec.on
    if on.type == "state" then
        local m = signals.meta(on.signal) or {}     -- already localized (signals.meta)
        local enter = on.becomes ~= nil
        -- An explicit branch, for the same reason the verb pick below is one:
        -- `enter and on.becomes or on.leaves` collapses to `on.leaves` whenever
        -- `on.becomes` is boolean FALSE, so the sentence would describe the
        -- opposite edge. Unreachable today (validate requires a non-empty string
        -- target) -- and `bindOne` already spells the same branch out at :321
        -- rather than rely on that, because it is the reachable half of one
        -- invariant and this is the half that reads it back to the user.
        local value
        if enter then value = on.becomes else value = on.leaves end
        if value == nil or value == "" then return "" end
        -- The fallback verb is resolved UNCONDITIONALLY, not short-circuited behind
        -- `m.enterVerb or ...`. Every shipped signal declares its verbs, so a lazy `or`
        -- would mean these keys are never looked up -- and a key nothing ever looks up is a
        -- key no gate can see: rules.word.becomes/leaves could be deleted from the catalog
        -- and the suite stayed green, until the day a signal omits its verbs and the
        -- sentence quietly turns English. A table index is free; a blind spot is not.
        local fallbackVerb = enter and i18n.t("rules.word.becomes", "becomes")
                                    or i18n.t("rules.word.leaves", "leaves")
        -- Written as an if, NOT `(enter and m.enterVerb or m.leaveVerb) or fallbackVerb`:
        -- that chain reads fine and is wrong. For an ENTER condition on a signal that
        -- declares only `leaveVerb`, `enter and nil` is nil, so the `or` falls through to
        -- the LEAVE verb -- and the read-back sentence then says the opposite of what the
        -- rule does ("When Slack loses focus, ..." for a rule that fires when it GAINS
        -- focus). An `and/or` chain cannot express "pick this side, else the default".
        local verb
        if enter then verb = m.enterVerb or fallbackVerb
        else            verb = m.leaveVerb or fallbackVerb end
        local clause
        if m.provides then
            -- the ENTITY is the subject: "Slack loses focus"
            clause = i18n.format("rules.clause.entity", "%1$s %2$s", tostring(value), verb)
        else
            -- a PROPERTY of the machine: "the power source becomes battery".
            -- lowerFirst is ENGLISH morphology applied to a LOCALIZED label: a no-op for zh
            -- (no letter case), but a German noun must stay capitalized -- when a cased
            -- locale ships, this belongs in the template, not around it.
            clause = i18n.format("rules.clause.property", "the %1$s %2$s %3$s",
                lowerFirst(m.label or on.signal), verb, tostring(value))
        end
        return i18n.format("rules.sentence.when", "When %1$s, %2$s.", clause, effectClause)
    elseif on.type == "event" then
        return i18n.format("rules.sentence.when", "When %1$s, %2$s.",
            eventPhrase(on.event), effectClause)
    elseif on.type == "schedule" then
        local clause
        if on.everyMin then
            clause = i18n.formatPlural("rules.clause.everyMin", on.everyMin,
                { one = "Every %d minute", other = "Every %d minutes" }, nil, on.everyMin)
        elseif on.at then
            clause = i18n.format("rules.clause.dailyAt", "Every day at %s", tostring(on.at))
        else
            return ""
        end
        return i18n.format("rules.sentence.schedule", "%1$s, %2$s.", clause, effectClause)
    end
    return ""
end

--- The read-back sentence for a JSON-encoded spec -- the host builds the in-progress
--- rule, passes JSON, and shows the result live above the form. "" on bad input.
---@param str string
---@return string
function rules.sentenceJSON(str)
    local data = json.decode(tostring(str))
    if type(data) ~= "table" then return "" end
    local ok, s = pcall(rules.sentence, data)
    return ok and s or ""
end

--- The risk class of an in-progress rule spec (JSON) -- effects.risk of its
--- effect, or "" for an ordinary or unreadable one. The form's risky warning and
--- save confirm ask this rather than re-deriving it, so a kind whose risk depends
--- on its contents (a chain, openURL's scheme) is judged by the one rule the
--- engine applies.
---@param str string
---@return string
function rules.riskJSON(str)
    local data = json.decode(tostring(str))
    if type(data) ~= "table" then return "" end
    local ok, r = pcall(effects.risk, data.effect)
    return (ok and r) or ""
end

--- Everything the Add-rule form needs to populate its dropdowns, in one call:
--- the supported trigger types, the state signals + their candidate values, the
--- system events, and the selectable effects. Effects are the CONTEXT-FREE set
--- (`catalog(true)`): the form only offers AUTOMATED triggers (state/event/
--- schedule), and the context policy refuses a context-dependent effect on any
--- automated trigger -- so listing one would be a guaranteed dead-end "Run ..."
--- the user could never add. The engine still validates on add as the backstop.
---@return table
function rules.formOptions()
    local cand, meta = {}, {}
    for _, name in ipairs(signals.list()) do
        cand[name] = signals.candidates(name)
        meta[name] = signals.meta(name)
    end
    -- Connected displays (names) for the layout editor's display picker, plus the
    -- EXTERNAL subset a "when a display connects" recipe starts on: the laptop's
    -- own panel never connects, so a rule waiting for it would never fire.
    local displays, external = {}, {}
    local okS, screens = pcall(adapter.screenFrames)
    if okS and type(screens) == "table" then
        for _, s in ipairs(screens) do
            if type(s) == "table" and s.name then
                displays[#displays + 1] = s.name
                if not s.builtin then external[#external + 1] = s.name end
            end
        end
    end
    -- The named snap positions (id + label) for the layout editor's position picker.
    -- platform.windows is a LEAF util (zero require -- it cannot reach i18n), so its
    -- English labels are localized HERE, where they cross to the host.
    local positions = {}
    for _, key in ipairs(windows.POSITION_ORDER) do
        local en = windows.POSITION_LABELS[key] or key
        positions[#positions + 1] = { id = key, label = i18n.t("rules.position." .. key, en) }
    end
    return {
        triggerTypes     = { "state", "event", "schedule" },
        signals          = signals.list(),
        signalCandidates = json.asObject(cand),
        signalMeta       = json.asObject(meta),
        events           = { "wake", "sleep", "screenLock", "screenUnlock", "screenChanged" },
        effects          = effects.catalog(true),
        -- The breaker's rule in one localized sentence, so the form's risky-effect
        -- warning quotes the live limit instead of a copy of it.
        breakerNote      = i18n.format("rules.breakerNote",
            "If it fires %1$d times within %2$d minutes, Hammerdeck turns it off.",
            BREAKER_LIMIT, BREAKER_WINDOW // 60),
        layoutDisplays   = json.asArray(displays),
        externalDisplays = json.asArray(external),
        layoutPositions  = positions,
    }
end

--- Snapshot the current window arrangement as a layout placement list (the
--- Settings "Capture current layout" button). `onlyDisplay` (a display name, e.g.
--- the rule's trigger display) restricts the snapshot to that one display;
--- nil/empty captures every external display. Delegates to effects.captureLayout;
--- tagged as an array so an empty capture still crosses the bridge as `[]`.
---@param onlyDisplay string|nil restrict capture to this display's windows
---@return table[]
function rules.captureLayout(onlyDisplay)
    return json.asArray(effects.captureLayout(onlyDisplay))
end

return rules
