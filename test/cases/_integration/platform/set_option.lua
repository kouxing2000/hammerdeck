-- test/cases/_integration/platform/set_option.lua -- registry.setOption: a settings window
-- hands it whatever the user entered. A value the feature could not use is refused with a
-- reason, and the stored one stays; one that is taken applies at once, also when that means
-- starting the feature again. describe() says what is stored and what is wrong with it.

return {
    id = "set_option",
    tags = { "integration" },
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry
        local starts, stops, changed = 0, 0, {}
        registry.register({
            api = 1, id = "probe", name = "Probe",
            options = {
                { key = "on",     type = "bool",   default = true },
                { key = "count",  type = "int",    default = 5, min = 2, max = 9 },
                { key = "any",    type = "int",    default = 5 },
                { key = "pick",   type = "enum",   default = "a", values = { "a", "b" } },
                { key = "model",  type = "enum",   default = "a", values = { "a" }, valuesFrom = "token" },
                { key = "at",     type = "time",   default = "00:30" },
                { key = "text",   type = "string", default = "" },
                { key = "folder", type = "string", default = "x", restarts = true },
                { key = "token",  type = "secret", validate = "openai" },
            },
            checkOption = function(_, key, value)
                if value == "boom" then error("boom") end
                if key == "text" and value == "no" then return "Not that one." end
            end,
            start = function(ctx)
                if ctx.opt("folder") == "bad" then error("no such folder", 0) end
                starts = starts + 1
            end,
            stop = function() stops = stops + 1 end,
            onOptionChange = function(_, key) changed[#changed + 1] = key end,
            actions = { { id = "go", label = "Go", run = function() end,
                defaultTrigger = { type = "hotkey", mods = { "cmd" }, key = "j" } } },
        })
        local function stored(key) return fake.settings["hammerdeck.opt.probe." .. key] end
        local function row(key)
            for _, d in ipairs(registry.describe(true)) do
                if d.id == "probe" then
                    if not key then return d end
                    for _, o in ipairs(d.options) do if o.key == key then return o end end
                end
            end
        end

        -- What each type takes, and what it does not. The feature is off: that changes nothing.
        for _, c in ipairs({
            { "on", false }, { "count", 2 }, { "count", 9 }, { "any", -3 }, { "pick", "b" }, { "model", "z" },
            { "at", "23:59" }, { "at", "8:05" }, { "text", "hello" },
        }) do
            ok(registry.setOption("probe", c[1], c[2]) == true and stored(c[1]) == c[2],
                "setOption stores " .. c[1] .. " = " .. tostring(c[2]))
        end
        for _, c in ipairs({
            { "on", "yes" }, { "count", 1 }, { "count", 10 }, { "count", 3.5 }, { "count", "7" },
            { "any", "x" }, { "pick", "c" }, { "at", "24:00" }, { "at", "8" }, { "text", 7 },
            { "text", "no" }, { "text", "boom" },
        }) do
            local before = stored(c[1])
            local took, why = registry.setOption("probe", c[1], c[2])
            ok(took == false and type(why) == "string" and why ~= "" and stored(c[1]) == before,
                "setOption refuses " .. c[1] .. " = " .. tostring(c[2]) .. " and keeps the old value")
        end
        ok(select(2, registry.setOption("probe", "count", 10)) == "Enter a whole number from 2 to 9.",
            "a refused number names the range from the manifest")
        ok(select(2, registry.setOption("probe", "text", "no")) == "Not that one.",
            "a feature's own reason reaches the user")
        ok(not pcall(registry.setOption, "probe", "nope", 1), "an unknown option raises")
        ok(not pcall(registry.setOption, "probe", "token", "s3cret"), "a secret is not stored as a setting")
        ok(starts == 0 and #changed == 0, "a feature that is off is neither started nor told")

        -- nil goes back to the default.
        registry.setOption("probe", "count", nil)
        ok(stored("count") == nil and row("count").stored == nil and row("count").problem == nil,
            "setOption(nil) removes the stored value")

        -- On: told about a change, or started again where the option says so.
        registry.setEnabled("probe", true)
        registry.setOption("probe", "count", 4)
        ok(starts == 1 and #changed == 1 and changed[1] == "count", "a running feature hears of the change")
        registry.setOption("probe", "folder", "y")
        ok(starts == 2 and stops == 1 and #changed == 1, "`restarts` starts it again instead")
        local live = 0
        for _, h in ipairs(fake.hotkeys) do if h.key == "j" and not h.stopped then live = live + 1 end end
        ok(live == 1, "its shortcut is bound again, once")

        -- The value that broke it is replaced: it runs again without anybody asking.
        registry.setOption("probe", "folder", "bad")
        ok(row().error == "no such folder", "a value only start() can judge shows as the feature's failure")
        registry.setOption("probe", "folder", "z")
        ok(row().error == nil and starts == 3, "setting a good one starts the failed feature")

        -- A settings file somebody edited: describe() names the trouble, and shows the value.
        fake.settings["hammerdeck.opt.probe.count"] = 99
        ok(row("count").stored == 99 and row("count").problem == "Enter a whole number from 2 to 9.",
            "describe() says why a stored value cannot be used")
        fake.settings["hammerdeck.opt.probe.on"] = false
        ok(row("on").stored == false and row("on").problem == nil, "a stored false is a value")
        for _, d in ipairs(registry.describe()) do
            for _, o in ipairs(d.options) do
                if o.stored ~= nil or o.problem ~= nil then ok(false, "describe() leaks a value unasked") end
            end
        end
        fake.settings["hammerdeck.opt.probe.token"] = "s3cret"
        ok(row("token").stored == nil, "describe() never carries a secret")

        -- The shipped feature with a check of its own.
        registry.register(require("features.insert_datetime"))
        ok(registry.setOption("insert_datetime", "customFormat", "%Y/%m/%d") == true, "a strftime pattern is taken")
        local took, why = registry.setOption("insert_datetime", "customFormat", "%Q")
        ok(took == false and why:find("%Q", 1, true) ~= nil, "an invalid one is refused, and named")

        registry.setEnabled("probe", false)
    end,
}
