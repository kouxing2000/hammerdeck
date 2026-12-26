-- test/cases/_integration/platform/key_claims.lua -- two things want the same shortcut.
--
-- What platform.keyclaims promises, checked from outside it (registry + rules + what the
-- user would find on the keyboard): the holder keeps a contested key, a choice the user
-- made beats that and survives a relaunch, walking away from the question changes
-- nothing, and a waiting shortcut -- a feature's or a rule's -- goes live the moment its
-- key comes free.
--
-- The fake refuses a combo that is already live, because macOS does
-- (RegisterEventHotKey -> eventHotKeyExistsErr, per process).

local rules = require("platform.rules")
local json  = require("platform.json")

local HYPER = { "cmd", "alt", "ctrl" }
local function hyper(key) return { type = "hotkey", mods = HYPER, key = key } end

local M = { id = "key_claims", tags = { "integration" }, scenarios = {} }
local function scenario(name, fn) M.scenarios[#M.scenarios + 1] = { name = name, run = fn } end

--- The world one scenario plays in: `w.press(key)` tells who answers a Hyper key.
local function world(t)
    local fake, registry = t.fake, t.registry
    local w = { fired = {} }

    local function liveOn(mods, key)
        for _, h in ipairs(fake.hotkeys) do
            if not h.stopped and not h.parked and t.triggers.conflicts(
                { type = "hotkey", mods = h.mods, key = h.key },
                { type = "hotkey", mods = mods, key = key }) then return true end
        end
        return false
    end
    w.refused = {}      -- keys the system refuses outright, whoever asks
    fake.rejectHotkey = function(mods, key, shadow)
        return w.refused[key] or (not shadow and liveOn(mods, key))
    end

    --- A feature with one action per { id, label, key }; key nil = no default.
    function w.feature(id, name, actions)
        local list = {}
        for _, a in ipairs(actions) do
            list[#list + 1] = {
                id = a[1], label = a[2], defaultTrigger = a[3] and hyper(a[3]) or nil,
                run = function() w.fired[#w.fired + 1] = id .. "." .. a[1] end,
            }
        end
        package.loaded["features._" .. id] = { api = 1, id = id, name = name, actions = list }
        registry.load("features._" .. id)
    end

    --- Press a Hyper key; returns who ran, comma-joined ("" = nobody).
    function w.press(key)
        w.fired = {}
        fake.pressHotkey(key, HYPER)
        return table.concat(w.fired, ",")
    end

    function w.rule(id, key)
        return { id = id, name = id, on = hyper(key),
                 effect = { kind = "command", feature = "sink", action = id } }
    end

    --- Quit and relaunch: every binding gone, settings kept, then the real boot order.
    function w.restart()
        registry.stopAll()
        rules.stopAll()
        local function boot()
            registry.startAll()
            rules.loadFromSettings()
            rules.startAll()
        end
        local has, keyclaims = pcall(require, "platform.keyclaims")
        if has then keyclaims.batch(boot) else boot() end
    end

    --- The "waiting" notice on an action's (or a rule's) row, or an empty table.
    function w.row(id, actionId)
        for _, f in ipairs(registry.describe()) do
            for _, a in ipairs(f.id == id and f.actions or {}) do
                if a.id == actionId then return a.waiting or {} end
            end
        end
        for _, r in ipairs(rules.describe()) do
            if r.id == id then return r.waiting or {} end
        end
        return {}
    end

    --- Everything a change could touch: the settings, and which keys are bound.
    function w.snapshot()
        local out = {}
        for k, v in pairs(fake.settings) do out[#out + 1] = k .. "=" .. tostring(v) end
        for _, h in ipairs(fake.hotkeys) do
            if not h.stopped then out[#out + 1] = "live " .. table.concat(h.mods, "+") .. "+" .. h.key end
        end
        table.sort(out)
        return table.concat(out, "\n")
    end

    -- Grid holds Hyper+P by the user's own choice; Alpha ships wanting it. "alpha" sorts
    -- before "grid", so an alphabetical launch order would hand Alpha the key.
    w.feature("grid", "Grid", { { "left", "Left", "left" }, { "right", "Right", "right" } })
    w.feature("alpha", "Alpha", { { "main", "Alpha", "p" } })
    -- Rules run these: no key of their own, so only the rule can fire them.
    w.feature("sink", "Sink", { { "r1", "R1" }, { "r2", "R2" } })
    registry.setEnabled("sink", true)
    registry.setEnabled("grid", true)
    t.ok(registry.setTrigger("grid", "left", hyper("p")) == true, "fixture: Grid takes Hyper+P")
    t.ok(w.press("p") == "grid.left" and w.press("right") == "grid.right", "fixture: Grid is live")
    return w
end

scenario("enable, nobody to ask: the holder keeps the key, only the newcomer waits", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true)
    ok(registry.failures().start.alpha == nil, "the newcomer is enabled, not failed")
    ok(registry.runAction("alpha", "main") == true, "...and still runs from the menu bar")
    ok(w.press("p") == "grid.left", "the holder still answers the key")
    ok(w.row("alpha", "main").by == "Grid: Left", "the waiting row names who has the key")
    ok(w.row("alpha", "main").chosen == false, "...and does not claim the user chose this")
    for i = 1, 3 do
        w.restart()
        ok(w.press("p") == "grid.left" and w.press("right") == "grid.right",
            "relaunch " .. i .. ": same holder, and its other shortcuts are untouched")
    end
    ok(registry.setTrigger("grid", "left", hyper("j")) == true, "the holder moves away")
    ok(w.press("p") == "alpha.main", "the waiting shortcut is live at once")
    ok(w.row("alpha", "main").by == nil, "...and its row has nothing left to say")
end)

scenario("enable, the user gives the key to the newcomer", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    local q = (registry.enableQuestions and registry.enableQuestions("alpha") or {})[1] or {}
    ok(q.shortcut == "⌃⌥⌘P" and q.wants == "Alpha" and q.holds == "Grid: Left",
        "the question names the key and both sides")
    registry.setEnabled("alpha", true, { main = true })
    ok(w.press("p") == "alpha.main", "the chosen side is live at once")
    ok(w.press("right") == "grid.right", "the loser stays enabled, its other shortcuts live")
    ok(w.row("grid", "left").by == "Alpha" and w.row("grid", "left").chosen == true,
        "the loser's row says the key was given to Alpha")
    for i = 1, 3 do
        w.restart()
        ok(w.press("p") == "alpha.main", "relaunch " .. i .. ": the choice holds")
    end
    registry.setEnabled("alpha", false)
    ok(w.press("p") == "grid.left", "winner off: the loser has its key back by itself")
    w.restart()
    ok(w.press("p") == "grid.left", "...also after a relaunch")
    ok(#registry.enableQuestions("alpha") == 0, "winner on again: not asked a second time")
    registry.setEnabled("alpha", true)
    ok(w.press("p") == "alpha.main", "...and the choice applies again")
end)

scenario("enable, the user leaves the key where it is", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true, { main = false })
    ok(registry.isEnabled("alpha") and w.press("p") == "grid.left", "enabled, and the holder keeps the key")
    ok(w.row("alpha", "main").by == "Grid: Left" and w.row("alpha", "main").chosen == true,
        "the newcomer's row says the key was given to Grid")
    w.restart()
    ok(w.press("p") == "grid.left", "relaunch: the choice holds")
    registry.setEnabled("alpha", false)
    ok(#registry.enableQuestions("alpha") == 0, "off and on again: not asked a second time")
    registry.setEnabled("alpha", true)
    ok(w.press("p") == "grid.left", "...and the answer is the same")
    registry.setEnabled("grid", false)
    ok(w.press("p") == "alpha.main", "holder off: the newcomer gets the key by itself")
end)

scenario("cancel: asking changes nothing, in every situation", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    w.feature("beta", "Beta", { { "main", "Beta", "b" } })
    registry.setEnabled("beta", true)
    ok(rules.add(w.rule("r1", "k")) == true, "fixture: a rule on Hyper+K")
    rules.setEnabled("r1", false)
    rules.add(w.rule("r3", "k"))
    local before = w.snapshot()
    ok(#registry.enableQuestions("alpha") == 1, "enable asks")
    ok(registry.rebindQuestion("beta", "main", hyper("p")) ~= nil, "rebind asks")
    ok(#registry.swapQuestions("beta", "main", "alpha", "main") == 1, "swap asks")
    ok(rules.keyQuestion("", json.encode(w.rule("r2", "p"))) ~= nil, "saving a new rule asks")
    local edited = w.rule("r1", "p")
    ok(rules.keyQuestion("r1", json.encode(edited)) == nil, "saving an edit to a rule that stays off does not")
    edited.enabled = true
    ok(rules.keyQuestion("r1", json.encode(edited)) ~= nil, "saving one that is on asks")
    ok(rules.keyQuestion("r1") ~= nil, "switching a rule on asks")
    ok(w.snapshot() == before, "no setting and no live key moved")
    -- Reset needs the default taken: give Beta's to Grid.
    registry.setTrigger("beta", "main", hyper("y"))
    registry.setTrigger("grid", "right", hyper("b"))
    before = w.snapshot()
    ok(registry.rebindQuestion("beta", "main").holds == "Grid: Right", "reset asks")
    ok(w.snapshot() == before, "...and changes nothing either")
end)

scenario("rebind onto a taken key", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    w.feature("beta", "Beta", { { "main", "Beta", "b" } })
    registry.setEnabled("beta", true)
    ok(registry.setTrigger("beta", "main", hyper("p")) == false, "nobody asked: refused")
    ok(w.press("b") == "beta.main" and w.press("p") == "grid.left", "...and both keep what they had")
    ok(registry.setTrigger("beta", "main", hyper("p"), true) == true, "the user gives it to Beta")
    ok(w.press("p") == "beta.main" and w.press("b") == "", "Beta moved")
    ok(w.row("grid", "left").chosen == true, "Grid's row says the key was given away")
    w.restart()
    ok(w.press("p") == "beta.main", "relaunch: the choice holds")
    ok(registry.setTrigger("grid", "left", hyper("j")) == true, "the loser picks another key")
    ok(w.press("j") == "grid.left" and w.row("grid", "left").by == nil, "...and is done waiting")
    -- A key the system refuses costs nothing, on either side.
    w.refused.q = true
    ok(registry.setTrigger("beta", "main", hyper("q")) == false, "a key the system refuses is refused")
    ok(w.press("p") == "beta.main"
        and fake.settings["hammerdeck.trigger.beta.main"] == t.triggers.encode(hyper("p")),
        "...with the old key live and stored")
end)

scenario("rebind: a refusal by the system hands the key back to its holder", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    w.feature("beta", "Beta", { { "main", "Beta", "b" } })
    registry.setEnabled("beta", true)
    w.refused.p = true          -- from here on nobody new can register Hyper+P...
    local okSet = registry.setTrigger("beta", "main", hyper("p"), true)
    w.refused.p = nil
    ok(okSet == false and w.press("b") == "beta.main", "Beta keeps its key")
    w.restart()
    ok(w.press("p") == "grid.left", "...and no choice was recorded against Grid")
end)

scenario("reset to a default somebody is using now", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    registry.setTrigger("alpha", "main", hyper("a"))
    registry.setEnabled("alpha", true)
    ok(registry.clearTrigger("alpha", "main") == false, "nobody asked: refused")
    ok(w.press("a") == "alpha.main" and w.press("p") == "grid.left", "...and the custom key still works")
    ok(registry.clearTrigger("alpha", "main", true) == true, "the user gives it to Alpha")
    ok(w.press("p") == "alpha.main" and fake.settings["hammerdeck.trigger.alpha.main"] == nil,
        "Alpha is back on its default")
    w.restart()
    ok(w.press("p") == "alpha.main", "relaunch: a chosen default beats the other side's custom key")
end)

scenario("swap with a switched-off feature whose key a third one has", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    w.feature("beta", "Beta", { { "main", "Beta", "b" } })
    registry.setEnabled("beta", true)
    -- Alpha is off; its Hyper+P is Grid's now.
    ok(registry.swapTriggers("beta", "main", "alpha", "main") == false, "nobody asked: refused")
    ok(w.press("b") == "beta.main" and w.press("p") == "grid.left", "...and nothing moved")
    ok(registry.swapTriggers("beta", "main", "alpha", "main", true) == true, "the user gives it to Beta")
    ok(w.press("p") == "beta.main" and w.press("b") == "", "Beta has Hyper+P")
    ok(w.row("grid", "left").by == "Beta", "Grid waits and says for whom")
    w.restart()
    ok(w.press("p") == "beta.main", "relaunch: the choice holds")
    registry.setEnabled("alpha", true)
    ok(w.press("b") == "alpha.main", "Alpha got Beta's old key")
end)

scenario("a rule saved onto a taken key", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    ok(rules.add(w.rule("r1", "p")) == false and rules.count() == 0, "nobody asked: refused, not saved")
    ok(rules.add(w.rule("r1", "p"), true) == true, "the user gives it to the rule")
    ok(w.press("p") == "sink.r1", "the rule is live")
    ok(w.row("grid", "left").by == 'Rule "r1"', "the feature's row names the rule")
    w.restart()
    ok(w.press("p") == "sink.r1", "relaunch: the choice holds, though features load first")
    rules.setEnabled("r1", false)
    ok(w.press("p") == "grid.left", "rule off: the feature has its key back")
    ok(rules.keyQuestion("r1") == nil, "rule on again: not asked a second time")
    rules.setEnabled("r1", true)
    ok(w.press("p") == "sink.r1", "...and the choice applies again")
    ok(rules.add(w.rule("r2", "right"), false) == true and rules.count() == 2,
        "the user leaves a key with its feature: the rule is saved all the same")
    ok(w.press("right") == "grid.right" and w.row("r2").by == "Grid: Right"
        and w.row("r2").chosen == true, "...waits, and its row says for whom")
    local renamed = w.rule("r2", "right"); renamed.name = "renamed"
    ok(rules.keyQuestion("r2", json.encode(renamed)) == nil and rules.update("r2", renamed) == true,
        "editing something else about it does not ask again")
end)

scenario("a waiting rule comes back the moment its key is free", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    rules.add(w.rule("r1", "p"), false)
    ok(w.press("p") == "grid.left", "fixture: the rule waits for Grid")
    registry.setTrigger("grid", "left", hyper("j"))
    ok(w.press("p") == "sink.r1", "the feature moved to another key: the rule is live")
    registry.setTrigger("grid", "left", hyper("p"), true)
    ok(w.press("p") == "grid.left", "fixture: Grid has it again")
    registry.setEnabled("grid", false)
    ok(w.press("p") == "sink.r1", "the feature was switched off: the rule is live")
    rules.add(w.rule("r2", "p"), false)
    ok(w.press("p") == "sink.r1" and w.row("r2").by == 'Rule "r1"', "a second rule waits for the first")
    rules.remove("r1")
    ok(w.press("p") == "sink.r2", "the first rule was deleted: the second is live")
end)

scenario("two stored rules on one key: the same one wins every launch", function(t)
    local ok, fake, w = t.ok, t.fake, world(t)
    fake.settings["hammerdeck.rules"] = json.encode({ w.rule("r2", "k"), w.rule("r1", "k") })
    for i = 1, 8 do
        w.restart()
        ok(w.press("k") == "sink.r1", "launch " .. i .. ": the same rule")
    end
    ok(w.row("r2").by == 'Rule "r1"', "the other one's row says why it is silent")
end)

scenario("an update ships a default the user is already using", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    fake.settings["hammerdeck.rules"] = json.encode({ w.rule("r1", "s") })
    w.restart()
    ok(w.press("s") == "sink.r1", "fixture: the user's rule is on Hyper+S")
    -- The new version: a feature that is on gains two shortcuts.
    w.feature("aaa_new", "New", { { "p", "P", "p" }, { "s", "S", "s" }, { "n", "N", "n" } })
    fake.settings["hammerdeck.enabled.aaa_new"] = true
    w.restart()
    ok(w.press("p") == "grid.left" and w.press("s") == "sink.r1", "the user's own keys win")
    ok(w.press("n") == "aaa_new.n", "the feature's free key works")
    ok(w.row("aaa_new", "p").by == "Grid: Left" and w.row("aaa_new", "p").chosen == false,
        "the new default waits, says for whom, and offers to take the key")
end)

scenario("the row's \"Give it to me\" is the same as choosing it when asked", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true)
    local claim = w.row("alpha", "main").claim
    ok(claim ~= nil and require("platform.keyclaims").take(claim) == true, "taken from the row")
    ok(w.press("p") == "alpha.main" and w.row("grid", "left").chosen == true, "...the key changed hands")
    w.restart()
    ok(w.press("p") == "alpha.main", "relaunch: the choice holds")
    ok(w.row("alpha", "main").by == nil, "...and the row has nothing left to say")
end)

scenario("one taken ⌥ number costs Window Deck that number, not the deck", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    ok(registry.load("features.window_deck"), "fixture: Window Deck loads")
    fake.mousePos = { x = 10, y = 10 }
    fake.screenList = { { x = 0, y = 0, w = 1440, h = 900, name = "Main", index = 1, builtin = true } }
    fake.windows = {
        { id = 1, title = "A", appName = "AppA", bundleID = "com.a", x = 100, y = 100, w = 300, h = 200 },
        { id = 2, title = "B", appName = "AppB", bundleID = "com.b", x = 900, y = 550, w = 300, h = 200 },
    }
    registry.setTrigger("grid", "left", { type = "hotkey", mods = { "alt" }, key = "2" })
    registry.setEnabled("window_deck", true)
    fake.pressHotkey("k", HYPER)
    local display = fake.openDisplayPicker()
    if display then display.userConfirm(display.preselect) end
    local picker = fake.openWindowPicker()
    ok(picker ~= nil, "fixture: the window picker opens")
    ok(pcall(picker.confirm, nil), "entering the deck does not raise")
    fake.fireTimers("after")
    ok(fake.liveScrim() ~= nil, "the deck is up, scrim and all")
    w.fired = {}
    fake.pressHotkey("2", { "alt" })
    ok(w.fired[1] == "grid.left", "the holder still answers ⌥2")
end)

scenario("a hotkey against several chords on its prefix is one question", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    local function chord(follow) return { type = "chord", mods = HYPER, key = "m", follows = { follow } } end
    registry.setTrigger("grid", "left", chord("a"))
    registry.setTrigger("grid", "right", chord("b"))
    w.feature("beta", "Beta", { { "main", "Beta", "m" } })
    local qs = registry.enableQuestions("beta")
    ok(#qs == 1 and qs[1].shortcut == "⌃⌥⌘M" and qs[1].holds == "Grid: Left, Grid: Right",
        "both holders in one question, about the key they share")
    registry.setEnabled("beta", true, { main = true })
    ok(w.press("m") == "beta.main" and w.row("grid", "left").by == "Beta"
        and w.row("grid", "right").by == "Beta", "both gave way")
    registry.setEnabled("beta", false)
    ok(w.row("grid", "left").by == nil and w.row("grid", "right").by == nil, "both are back")
end)

-- An answer is about one key. It ends when either side wants another one or is deleted,
-- and it outlives both being switched off.
scenario("an answer ends when either side moves to another key", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true, { main = true })
    ok(w.press("p") == "alpha.main", "fixture: the user gave Hyper+P to Alpha")
    registry.setTrigger("alpha", "main", hyper("z"))
    ok(w.press("p") == "grid.left" and w.press("z") == "alpha.main", "fixture: Alpha moved, Grid has it back")
    ok(registry.setTrigger("alpha", "main", hyper("p")) == false and w.press("p") == "grid.left",
        "Alpha wants it again, unasked: refused, and the working shortcut goes on working")
    ok((registry.rebindQuestion("alpha", "main", hyper("p")) or {}).holds == "Grid: Left", "...it is a new question")
    -- The other way round: the loser leaves, and comes back for the key.
    registry.setTrigger("alpha", "main", hyper("p"), true)
    registry.setTrigger("grid", "left", hyper("j"))
    registry.setTrigger("alpha", "main", hyper("z"))
    registry.setTrigger("grid", "left", hyper("p"))
    ok(w.press("p") == "grid.left", "fixture: Grid is back on Hyper+P")
    ok(registry.setTrigger("alpha", "main", hyper("p")) == false and w.press("p") == "grid.left",
        "the loser moved: that ended the answer too")
end)

scenario("an answer ends as well when a side moves while switched off", function(t)
    local ok, registry = t.ok, t.registry
    local action = { alpha = "main", grid = "left" }
    for _, c in ipairs({ { moves = "alpha" }, { moves = "alpha", on = true }, { moves = "grid" } }) do
        world(t)
        local other = c.moves == "alpha" and "grid" or "alpha"
        registry.setEnabled("alpha", true, { main = true })
        registry.setEnabled(other, false)
        if not c.on then registry.setEnabled(c.moves, false) end
        registry.setTrigger(c.moves, action[c.moves], hyper("z"))
        ok(registry.setTrigger(c.moves, action[c.moves], hyper("p")) == true,
            "fixture: nobody has the key, so nobody is asked")
        registry.setEnabled("alpha", c.moves == "grid" or c.on)
        registry.setEnabled("grid", not registry.isEnabled("alpha"))
        local late = registry.isEnabled("alpha") and "grid" or "alpha"
        ok(#registry.enableQuestions(late) == 1, c.moves .. " moved: switching " .. late .. " on asks")
        require("harness").freshWorld()
    end
end)

scenario("an answer ends when a new version moves a default away", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true, { main = true })
    registry.unregister("alpha")
    w.feature("alpha", "Alpha", { { "main", "Alpha", "q" } })
    w.restart()
    ok(w.press("p") == "grid.left" and w.press("q") == "alpha.main", "fixture: each has a key of its own")
    ok(registry.setTrigger("alpha", "main", hyper("p")) == false and w.press("p") == "grid.left",
        "Alpha set to Hyper+P by hand: asked, not taken")
end)

scenario("an answer outlives switching both sides off and on", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("alpha", true, { main = true })
    for _, order in ipairs({ { "alpha", "grid" }, { "grid", "alpha" } }) do
        for _, id in ipairs(order) do registry.setEnabled(id, false) end
        w.restart()
        for _, id in ipairs(order) do
            ok(#registry.enableQuestions(id) == 0, id .. " on again: not asked")
            registry.setEnabled(id, true)
        end
        ok(w.press("p") == "alpha.main" and w.row("grid", "left").chosen == true, "...and the choice applies")
    end
    -- Setting a side to the key it already has is not a move, on or off.
    ok(registry.setTrigger("alpha", "main", hyper("p")) == true, "fixture: the winner, on")
    registry.setEnabled("alpha", false)
    registry.setTrigger("alpha", "main", hyper("p"), true)
    registry.setEnabled("grid", false)
    registry.setTrigger("grid", "left", hyper("p"))
    registry.setEnabled("grid", true)
    registry.setEnabled("alpha", true)
    ok(w.press("p") == "alpha.main" and w.row("grid", "left").chosen == true, "set to the same key: the choice stands")
end)

scenario("a deleted rule leaves no answer to the next one of its name", function(t)
    local ok, w = t.ok, world(t)
    local function unnamed(action)      -- as saved from the JSON editor, without an id
        local r = w.rule(action, "p"); r.id = nil
        return json.encode(r) or ""
    end
    local _, id = rules.addJSON(unnamed("r1"), true)
    ok(w.press("p") == "sink.r1" and rules.remove(id) == true, "fixture: a rule was given the key, then deleted")
    ok(w.press("p") == "grid.left", "the feature has its key back")
    ok(rules.keyQuestion("", unnamed("r2")) ~= nil, "an unrelated new rule asks")
    ok(rules.addJSON(unnamed("r2")) == false and w.press("p") == "grid.left",
        "...and does not take the key unasked")
    local _, again = rules.addJSON(unnamed("r2"), false)
    ok(again == id and w.press("p") == "grid.left", "...although it goes by the same id")
end)

scenario("a rule that could not load leaves no answer either", function(t)
    local ok, fake, w = t.ok, t.fake, world(t)
    local function note(id, key, kind)
        return { id = id, on = hyper(key), effect = { kind = kind or "notify", title = "t", text = "x" } }
    end
    local function saved(raw) fake.settings["hammerdeck.rules"] = raw; w.restart() end
    local function answered()
        ok(select(2, rules.add(note(nil, "p"), true)) == "rule1", "fixture: a rule was given the key")
    end

    answered()
    saved(json.encode({ note("rule1", "p", "from_a_newer_version") }))
    ok(rules.count() == 0 and w.press("p") == "grid.left", "fixture: the rule is greyed out, Grid has the key")
    ok(rules.remove("rule1") == true and rules.keyQuestion("", json.encode(note(nil, "p"))) ~= nil,
        "deleted: a new rule asks")

    answered()
    saved("not json")
    ok(rules.count() == 0 and w.press("p") == "grid.left", "fixture: the saved rules cannot be read")
    ok(rules.keyQuestion("", json.encode(note(nil, "p"))) ~= nil, "lost: a new rule asks")

    -- A greyed-out copy shares its id with a rule that runs, and the answer is that one's.
    ok(rules.add(note("r1", "p"), true) == true, "fixture: a rule was given the key")
    saved(json.encode({ note("r1", "p"), note("r1", "p") }))
    for _, r in ipairs(rules.describe()) do
        if r.id ~= "r1" then ok(rules.remove(r.id) == true, "fixture: the copy is deleted") end
    end
    ok(#rules.describe() == 1 and w.row("grid", "left").chosen == true, "the rule keeps its answer")
end)

scenario("whoever had the key before a relaunch has it after", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    -- Grid, on a key the user set, once lost it to Zed. With both off, Alpha takes it as
    -- its default, and Grid is switched on where nobody can be asked.
    w.feature("zed", "Zed", { { "main", "Zed", "p" } })
    registry.setEnabled("zed", true, { main = true })
    registry.setEnabled("zed", false)
    registry.setEnabled("grid", false)
    registry.setEnabled("alpha", true)
    registry.setEnabled("grid", true)
    ok(w.press("p") == "alpha.main", "fixture: Alpha has the key, Grid waits")
    for i = 1, 3 do
        w.restart()
        ok(w.press("p") == "alpha.main" and w.row("grid", "left").by == "Alpha", "relaunch " .. i .. ": still Alpha")
    end
end)

scenario("the first launch with no record of owners leaves every key where it worked", function(t)
    local ok, fake, w = t.ok, t.fake, world(t)
    -- What a version without the record leaves behind: two features whose shortcuts work, one
    -- on its default and one on the user's own key, and two rules on those keys that never fired.
    w.feature("beta", "Beta", { { "main", "Beta", "k" } })
    w.feature("zed", "Zed", { { "main", "Zed", "z" } })
    fake.settings["hammerdeck.enabled.beta"], fake.settings["hammerdeck.enabled.zed"] = true, true
    fake.settings["hammerdeck.trigger.zed.main"] = t.triggers.encode(hyper("j"))
    fake.settings["hammerdeck.rules"] = json.encode({ w.rule("r1", "k"), w.rule("r2", "j") })
    fake.settings["hammerdeck.keys.owners"] = nil
    for i = 1, 2 do
        w.restart()
        ok(w.press("k") == "beta.main" and w.press("j") == "zed.main", "launch " .. i .. ": both shortcuts still work")
        ok(w.row("r1").by == "Beta" and w.row("r2").by == "Zed", "...and each rule's row says who has its key")
    end
end)

scenario("a launch after one where nothing had a key goes by the user's own keys", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    registry.setEnabled("grid", false)
    w.restart()
    ok(w.press("p") == "", "fixture: nothing has a key")
    -- Both switched on in the settings file: Alpha on its default, Grid on a key the user set.
    fake.settings["hammerdeck.enabled.alpha"], fake.settings["hammerdeck.enabled.grid"] = true, true
    w.restart()
    ok(w.press("p") == "grid.left", "the user's own key wins over a default")
end)

scenario("a newcomer does not get a key by arriving at a launch", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    registry.setEnabled("grid", false)
    registry.setEnabled("alpha", true)
    ok(w.press("p") == "alpha.main", "fixture: Alpha has Hyper+P")
    -- A default that a new version adds, and a trigger edited in the settings file.
    w.feature("aaa_new", "New", { { "main", "New", "p" } })
    fake.settings["hammerdeck.enabled.aaa_new"] = true
    fake.settings["hammerdeck.trigger.sink.r1"] = t.triggers.encode(hyper("p"))
    w.restart()
    ok(w.press("p") == "alpha.main", "still Alpha")
    ok(w.row("aaa_new", "main").by == "Alpha" and w.row("sink", "r1").by == "Alpha", "...and both wait for it")
end)

scenario("a launch that could not use a key does not cost its owner the key", function(t)
    local ok, registry, w = t.ok, t.registry, world(t)
    registry.setEnabled("grid", false)
    registry.setEnabled("alpha", true)
    registry.setEnabled("grid", true)
    ok(w.press("p") == "alpha.main", "fixture: Alpha has the key, Grid waits")
    w.refused.p = true                          -- another program has it for a while
    w.restart()
    ok(w.row("alpha", "main").err ~= nil, "fixture: the system refuses it")
    w.refused.p = nil
    w.restart()
    ok(w.press("p") == "alpha.main", "accepted again: still Alpha")

    -- Safe mode: no rule runs, so a waiting feature has the rule's key for that launch.
    rules.add(w.rule("r1", "k"))
    w.feature("beta", "Beta", { { "main", "Beta", "k" } })
    registry.setEnabled("beta", true)
    ok(w.press("k") == "sink.r1" and w.row("beta", "main").by == 'Rule "r1"', "fixture: Beta waits for a rule")
    rules.setPaused(true)
    w.restart()
    ok(w.press("k") == "beta.main", "fixture: safe mode, the feature has it")
    rules.setPaused(false)
    w.restart()
    ok(w.press("k") == "sink.r1", "the next launch: the rule has it again")
end)

scenario("stored choices that form a ring cannot hang the launch", function(t)
    local ok, fake, registry, w = t.ok, t.fake, t.registry, world(t)
    registry.setEnabled("alpha", true)
    local answers, owners = "hammerdeck.keys.answers", "hammerdeck.keys.owners"
    ok(fake.settings[owners] ~= nil, "fixture: the names these are stored under")
    fake.settings[answers] = '{"alpha.main":["grid.left"],"grid.left":["alpha.main"]}'
    w.restart()
    ok(w.press("p") ~= "", "somebody has the key")
    for _, damaged in ipairs({ "not json", "7", '["alpha.main"]', '{"alpha.main":7,"grid.left":[7,{}]}' }) do
        fake.settings[answers], fake.settings[owners] = damaged, damaged
        w.restart()
        ok(w.press("p") == "grid.left", "damaged values count as nothing stored: the user's own key wins")
        registry.setEnabled("alpha", false)
        registry.setEnabled("alpha", true, { main = true })
        ok(w.press("p") == "alpha.main", "...and a new answer is stored over them")
    end
end)

---@param t Harness
function M.run(t)
    for _, s in ipairs(M.scenarios) do
        s.run(t)
        require("harness").freshWorld()
    end
end

return M
