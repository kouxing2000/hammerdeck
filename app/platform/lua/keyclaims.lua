-- platform/keyclaims.lua -- who gets a shortcut when two things want the same one.
--
-- A CLAIM is one action ("<feature>.<action>") or one rule ("rule:<id>") with a
-- trigger it wants bound. macOS gives a combo to one registration per process, so of
-- two claims on one key, one is LIVE and the other WAITS: still enabled, still
-- runnable from the menu bar, and bound the moment the key comes free.
--
--   * Whoever is live keeps the key; a newcomer waits. Who was live is stored, so a
--     launch, where everything wants its key at once, gives each key back to whoever had
--     it. A key nobody had goes to the user's own setting before a shipped default.
--     With no record at all (0.4.0 and older keep none) the launch goes by their order,
--     features by id and then rules. Nobody having a key is a record too: an empty one.
--   * A choice the user made beats that. It is stored too, and it lasts as long as both
--     sides want that key: switching either one off and on does not end it, but moving
--     one to another key or deleting it does. The same two meeting again is a new question.
--
-- Triggers that cannot contend (schedules, events, signals) pass through here too,
-- so a feature or a rule has one way to bind, not two.

local adapter  = require("platform.adapter")
local triggers = require("platform.triggers")
local json     = require("platform.json")
local i18n     = require("platform.i18n")

local keyclaims = {}

---@class KeyClaim
---@field spec table             the trigger it wants
---@field bind fun(): table      registers it, returns a handle (.stop()); raises when refused
---@field name fun(): string     what the user calls it
---@field own boolean?           the key is the user's own (a rebind, a rule), not a shipped default
---@field handle table?          set while live
---@field blocked { by: string[], err: string? }?  why it waits
---@field said string?           the last state logged, so a retry that changes nothing stays quiet

---@type table<string, KeyClaim>
local claims = {}
local batching = false
local ownersFrozen = false

-- What outlives a launch, as JSON maps in two settings:
local ANSWERS = "hammerdeck.keys.answers"   -- loser -> the winners the user chose over it
local OWNERS  = "hammerdeck.keys.owners"    -- claim -> the key it had when claims last settled

-- Outside input: anything of the wrong shape counts as absent.
---@param setting string
---@param kind string the type of every value
---@return table<string, any>
local function stored(setting, kind)
    local raw, out = adapter.getSetting(setting, nil), {}
    local map = type(raw) == "string" and json.decode(raw) or nil
    for k, v in pairs(type(map) == "table" and map or {}) do
        if type(k) == "string" and type(v) == kind then out[k] = v end
    end
    return out
end

local function store(setting, map)
    local raw = json.encode(json.asObject(map))
    if raw ~= adapter.getSetting(setting, nil) then adapter.setSetting(setting, raw) end
end

-- Has the user given the key both want to `winner`?
local function yields(loser, winner)
    for _, w in ipairs(stored(ANSWERS, "table")[loser] or {}) do
        if w == winner then return true end
    end
    return false
end

-- End every answer that `stands(loser, winner)` is false for.
---@param stands fun(loser: string, winner: string): boolean
local function keepAnswers(stands)
    local kept = {}
    for loser, winners in pairs(stored(ANSWERS, "table")) do
        for _, w in ipairs(winners) do
            if stands(loser, w) then
                kept[loser] = kept[loser] or json.asArray({})
                table.insert(kept[loser], w)
            end
        end
    end
    store(ANSWERS, kept)
end

-- Live claims contending with `spec`, other than `key` itself.
---@return string[]
local function holders(key, spec)
    local out = {}
    for other, c in pairs(claims) do
        if other ~= key and c.handle and triggers.conflicts(spec, c.spec) then
            out[#out + 1] = other
        end
    end
    table.sort(out)
    return out
end

local function release(key)
    local c = claims[key]
    if c and c.handle then c.handle.stop(); c.handle = nil end
end

-- Bind one claim, moving aside every holder that yields to it (every holder at all
-- when `take`). If the system refuses the key, whoever was moved aside gets it back.
---@return boolean live
---@return string[] movedAside
local function tryLive(key, take)
    local c = claims[key]
    local held = holders(key, c.spec)
    local standing = {}
    for _, h in ipairs(held) do
        if not (take or yields(h, key)) then standing[#standing + 1] = h end
    end
    if #standing > 0 then
        c.blocked = { by = standing }
        return false, {}
    end
    for _, h in ipairs(held) do
        release(h)
        claims[h].blocked = { by = { key } }
    end
    local ok, handle = pcall(c.bind)
    if not ok then
        c.blocked = { by = {}, err = tostring(handle) }
        for _, h in ipairs(held) do tryLive(h) end
        return false, {}
    end
    c.handle, c.blocked = handle, nil
    return true, held
end

local function names(keys)
    local out = {}
    for i, k in ipairs(keys) do out[i] = claims[k] and claims[k].name() or k end
    return table.concat(out, i18n.t("list.separator", ", "))
end

local function note(key, c)
    local now
    if c.handle then now = "bound (" .. c.spec.type .. ")"
    elseif c.blocked.err then now = "bind FAILED: " .. c.blocked.err
    else now = "waiting -- " .. triggers.glyph(c.spec) .. " is held by " .. table.concat(c.blocked.by, ", ") end
    if now ~= c.said then adapter.log(key .. ": " .. now) end
    c.said = now
end

--- State that `key` wants a trigger. Nothing binds until settle().
---@param key string
---@param claim KeyClaim
function keyclaims.put(key, claim)
    release(key)
    claims[key] = claim
end

--- Withdraw a claim and unbind it. Call settle() to hand its key on.
function keyclaims.drop(key)
    release(key)
    claims[key] = nil
end

--- Bind every claim that can be bound, and let the rest wait.
function keyclaims.settle()
    if batching then return end
    -- A trigger can change without move(): a new version's default, an edited settings file.
    keepAnswers(function(loser, winner)
        local l, w = claims[loser], claims[winner]
        return not (l and w) or triggers.conflicts(l.spec, w.spec)
    end)
    local owned, recorded = stored(OWNERS, "string"), adapter.getSetting(OWNERS, nil) ~= nil
    local function hadIt(key, c) return triggers.conflicts(triggers.decode(owned[key]), c.spec) end
    local function rank(key, c)
        if not recorded then return key:find("^rule:") and 2 or 1 end
        return hadIt(key, c) and 1 or c.own and 2 or 3
    end
    local queue = {}
    for key, c in pairs(claims) do
        if not c.handle then queue[#queue + 1] = { key = key, rank = rank(key, c) } end
    end
    table.sort(queue, function(a, b)
        if a.rank ~= b.rank then return a.rank < b.rank end
        return a.key < b.key
    end)
    -- One claim going live can move another aside and free a third, so go round until
    -- nothing moves. Bounded: stored choices are outside input and could form a ring.
    for _ = 1, #queue do
        local moved = false
        for _, q in ipairs(queue) do
            if not claims[q.key].handle and tryLive(q.key) then moved = true end
        end
        if not moved then break end
    end
    local owners = {}
    for key, c in pairs(claims) do
        -- A key the system refuses today is still its owner's: another program may only
        -- have it for a while.
        if triggers.conflicts(c.spec, c.spec) and (c.handle or c.blocked.err and hadIt(key, c)) then
            owners[key] = triggers.encode(c.spec)
        end
        note(key, c)
    end
    if not ownersFrozen then store(OWNERS, owners) end
end

--- While `on`, who has which key now is not what the next launch goes by: safe mode runs
--- without the rules, and their keys must still be theirs afterwards.
---@param on boolean
function keyclaims.freezeOwners(on) ownersFrozen = on end

--- Run `fn` with binding held back, then settle once -- so that at launch the features
--- and the rules compete together, whichever of them loads first.
---@param fn fun()
function keyclaims.batch(fn)
    batching = true
    local ok, err = pcall(fn)
    batching = false
    keyclaims.settle()
    if not ok then error(err, 0) end
end

--- The live claims `key` would have to displace to go live on `spec`. One that already
--- yields to `key` is not among them.
---@param key string
---@param spec table
---@param except string|nil one more claim to leave out: a swap's other half
---@return string[]
function keyclaims.rivals(key, spec, except)
    local out = {}
    for _, h in ipairs(holders(key, spec)) do
        if h ~= except and not yields(h, key) then out[#out + 1] = h end
    end
    return out
end

--- Has the user already given this key to every one of `rivals`?
function keyclaims.decided(key, rivals)
    for _, r in ipairs(rivals) do
        if not yields(key, r) then return false end
    end
    return true
end

--- Record the user's choice. A winner stops yielding to anyone, which is also what
--- keeps the stored choices free of rings.
---@param winner string
---@param losers string[]
function keyclaims.choose(winner, losers)
    if #losers == 0 then return end
    local answers = stored(ANSWERS, "table")
    answers[winner] = nil
    for _, l in ipairs(losers) do
        if not yields(l, winner) then
            answers[l] = answers[l] or json.asArray({})
            table.insert(answers[l], winner)
        end
    end
    store(ANSWERS, answers)
end

--- Record the answer to "who gets it?": `takes` = `key` does, else its rivals keep it.
---@param key string
---@param rivals string[]
---@param takes boolean
function keyclaims.decide(key, rivals, takes)
    if takes then return keyclaims.choose(key, rivals) end
    for _, r in ipairs(rivals) do keyclaims.choose(r, { key }) end
end

--- End every answer about `key`, won or lost: it wants a different key now, or is gone.
function keyclaims.forget(key)
    keepAnswers(function(loser, winner) return loser ~= key and winner ~= key end)
end

--- Is there an answer about `key`? One can outlast its claim, when a rule vanished without
--- being deleted, so a new claim must not go by that name.
---@return boolean
function keyclaims.answered(key)
    for loser, winners in pairs(stored(ANSWERS, "table")) do
        if loser == key then return true end
        for _, w in ipairs(winners) do if w == key then return true end end
    end
    return false
end

--- Move claims onto new triggers, all or nothing: when the system refuses one, every
--- claim is back on the trigger it had. `from` = the trigger it wanted until now. `claim`
--- nil = nothing to bind now: its feature is off (a key it is given still counts, from
--- when it is switched on), or it has no trigger any more (`spec` nil too).
---@param moves { key: string, from: table|nil, spec: table|nil, claim: KeyClaim|nil }[]
---@param take boolean|nil the user gave these keys over whoever holds them
---@return boolean ok
---@return string|nil err
function keyclaims.move(moves, take)
    local was, moved, err = {}, {}, nil
    for i, mv in ipairs(moves) do
        local c = claims[mv.key]
        was[i] = { claim = c, live = c ~= nil and c.handle ~= nil }
        keyclaims.drop(mv.key)
    end
    for i, mv in ipairs(moves) do
        claims[mv.key] = mv.claim
        if mv.claim then
            local ok, aside = tryLive(mv.key, take)
            if not ok then
                err = mv.claim.blocked.err or ("already used by " .. names(mv.claim.blocked.by))
                break
            end
            moved[i] = aside
        elseif mv.spec and take then
            moved[i] = keyclaims.rivals(mv.key, mv.spec)
        end
    end
    if err then
        for _, mv in ipairs(moves) do keyclaims.drop(mv.key) end
        for i, mv in ipairs(moves) do
            claims[mv.key] = was[i].claim
            if was[i].live then tryLive(mv.key) end
        end
        for _, aside in pairs(moved) do
            for _, h in ipairs(aside) do
                if not claims[h].handle then tryLive(h) end
            end
        end
        return false, err
    end
    for _, mv in ipairs(moves) do
        if not triggers.conflicts(mv.from, mv.spec) then keyclaims.forget(mv.key) end
    end
    for i, mv in ipairs(moves) do keyclaims.choose(mv.key, moved[i] or {}) end
    keyclaims.settle()
    return true
end

--- "Give it to me" on a waiting claim: the same as choosing it when asked.
---@param key string
---@return boolean ok
---@return string|nil err
function keyclaims.take(key)
    local c = claims[key]
    if not c then return false, "nothing is waiting under " .. tostring(key) end
    if c.handle then return true end
    return keyclaims.move({ { key = key, from = c.spec, spec = c.spec, claim = c } }, true)
end

---@return boolean
function keyclaims.isLive(key) return claims[key] ~= nil and claims[key].handle ~= nil end

--- Why `key` is not live, for its row in Settings; nil when it is live or not claimed.
---@return { claim: string, by: string, chosen: boolean, err: string? }|nil
function keyclaims.waiting(key)
    local c = claims[key]
    if not c or c.handle or not c.blocked then return nil end
    local by = c.blocked.by
    return { claim = key, by = names(by), err = c.blocked.err,
             chosen = #by > 0 and keyclaims.decided(key, by) }
end

--- What to ask the user before `key` can have `spec`, or nil when nobody holds it.
--- `shortcut` is the contested combo: when a plain hotkey meets a chord, the prefix.
---@param key string
---@param spec table|nil
---@param name string what the user calls the claim that wants it
---@param except string|nil
---@return { shortcut: string, wants: string, holds: string }|nil
function keyclaims.question(key, spec, name, except)
    local rivals = spec and keyclaims.rivals(key, spec, except) or {}
    if #rivals == 0 then return nil end
    local combo = spec
    if spec.type ~= claims[rivals[1]].spec.type then
        combo = { type = "hotkey", mods = spec.mods, key = spec.key }
    end
    return { shortcut = triggers.glyph(combo) or "", wants = name, holds = names(rivals) }
end

--- Why `spec` cannot simply be bound for `key`, as one English line for a log or a
--- caller with nobody to ask; nil when it can.
---@param key string
---@param spec table
---@param except string|nil
---@return string|nil
function keyclaims.conflict(key, spec, except)
    local rival = keyclaims.rivals(key, spec, except)[1]
    if not rival then return nil end
    local who, other = claims[rival].name(), claims[rival].spec
    -- Name WHY it clashes (and, for the common case, the fix) rather than a flat
    -- "already bound": a plain hotkey on a chord's prefix just needs a follow key.
    if spec.type == "hotkey" and other.type == "chord" then
        return "this combo is the chord prefix for '" .. who
            .. "' -- add a follow key to make it a chord"
    elseif spec.type == "chord" and other.type == "hotkey" then
        return "the chord prefix is already the hotkey for '" .. who .. "'"
    elseif spec.type == "chord" then
        return "chord clashes with '" .. who .. "' (same prefix, overlapping follow keys)"
    end
    return "shortcut already bound to '" .. who .. "'"
end

return keyclaims
