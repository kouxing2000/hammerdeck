-- test/cases/_integration/modifier_glyphs.lua -- user-visible text names a modifier
-- key by its Mac glyph (⌥ ⌃ ⌘ ⇧), never by its config name (alt, ctrl, cmd).
--
-- A config name is what a trigger spec STORES ({ mods = { "alt" } }); a Mac keyboard
-- labels that key "option" / ⌥, so "Release alt to switch" reads as a Windows word.
-- Two ways the config name reaches a user, so two halves:
--
--  1. BEHAVIOUR (the defect's own altitude). The switchers' release hint interpolates
--     the trigger's cycle modifier at RUNTIME, and the settings row describes the
--     bound trigger at runtime -- no source text contains "alt" for a scan to see.
--     So this drives the real paths: open each cycling panel with the modifier held
--     (and cycle it), in both locales, and read back the placeholder it rendered.
--  2. COPY. Every string a user reads, swept for a config spelling: describe() in both
--     locales (the Settings / menubar / palette payload, triggerDesc included), every
--     inline English default handed to ctx.t / i18n.t / i18n.format, every zh-Hans
--     catalog value, and the Swift chrome's `Strings.t(default:)` English. A static
--     "Cmd+V" or "Alt-Tab" in a description is the same defect written by hand.
--
-- The fix for (1) is hotkeys.modGlyphs; for (2) it is writing the glyph in the copy.
-- (1) generalizes beyond these two panels through the harness: every case's i18n
-- format calls are watched, and run.lua fails a case that formatted a config name.

-- Config abbreviations: never English words, so any whole-word use is the defect.
local BARE = { "alt", "cmd", "ctrl" }
-- Full names: ordinary English ("an option", "a command") -- flagged only in a key
-- COMBO shape ("Shift+Tab", "Command-V"), i.e. followed by a single key or a named one.
local COMBO = { "option", "command", "control", "shift" }
local NAMED_KEYS = { tab = true, space = true, ["return"] = true, enter = true, esc = true,
    escape = true, delete = true, left = true, right = true, up = true, down = true,
    click = true }

--- The config spelling `s` names a modifier by, or nil when it uses none.
---@param s string
---@return string|nil
local function configModName(s)
    local l = s:lower()
    for _, w in ipairs(BARE) do
        if l:find("%f[%w]" .. w .. "%f[%W]") then return w end
    end
    for _, w in ipairs(COMBO) do
        for tok in l:gmatch("%f[%w]" .. w .. "%s*[-+]%s*(%w+)") do
            if #tok == 1 or NAMED_KEYS[tok] then return w .. "+" .. tok end
        end
    end
    return nil
end

-- Keys whose values are CONFIG, not text: a trigger spec legitimately stores "alt".
local CONFIG_KEYS = { trigger = true, defaultTrigger = true, values = true,
    default = true, value = true }

--- Walk every string in a describe() payload, reporting each one that names a modifier
--- by its config spelling. `path` names where it sits, for the failure message.
local function sweep(node, path, hits, count)
    if type(node) == "string" then
        count.n = count.n + 1
        local bad = configModName(node)
        if bad then hits[#hits + 1] = path .. " [" .. bad .. "]: " .. node end
    elseif type(node) == "table" then
        for k, v in pairs(node) do
            if not CONFIG_KEYS[k] then sweep(v, path .. "." .. tostring(k), hits, count) end
        end
    end
end

return {
    id = "modifier_glyphs",
    tags = { "integration" },
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry
        local i18n   = require("platform.i18n")
        local appdir = require("loader").appdir

        -- The predicate itself, so a broken pattern cannot pass the sweeps vacuously.
        ok(configModName("Release alt to switch") == "alt"
            and configModName("hotkey: ctrl+alt+tab") ~= nil
            and configModName("paste with cmd+v") == "cmd"
            and configModName("Searchable Alt-Tab") == "alt"
            and configModName("用 cmd+v 粘贴") == "cmd"
            and configModName("press Shift+Tab") == "shift+tab",
            "modifier_glyphs: the config-name predicate flags every known spelling")
        ok(configModName("Release ⌥ to switch · type to filter · ⇧⇥ back") == nil
            and configModName("an option for the command palette") == nil
            and configModName("the command-line tool") == nil
            and configModName("opt in to sharing") == nil,
            "modifier_glyphs: the predicate passes glyphs and ordinary English")

        local function locale(code) i18n.configure({ locale = code, appdir = appdir }) end

        -- ------------------------------------------------------------- behaviour
        -- window_switcher: default ⌥Tab.
        local WIN = {
            en = "Release ⌥ to switch · type to filter · ⇧⇥ back",
            ["zh-Hans"] = "松开 ⌥ 切换 · 输入可过滤 · ⇧⇥ 后退",
        }
        registry.register(require("features.window_switcher"))
        fake.windows = {
            { id = 11, title = "Current Window",  appName = "AppA", bundleID = "com.a" },
            { id = 22, title = "Previous Window", appName = "AppB", bundleID = "com.b" },
            { id = 33, title = "Older Window",    appName = "AppC", bundleID = "com.c" },
        }
        registry.setEnabled("window_switcher", true)
        for _, code in ipairs({ "en", "zh-Hans" }) do
            locale(code)
            fake.modifiers.alt = true
            fake.pressHotkey("tab")                      -- open, ⌥ held: release armed
            local ch = fake.visibleChooser()
            local opened = ch and ch.placeholder
            print("  [" .. code .. "] window_switcher open-held: " .. tostring(opened))
            ok(opened == WIN[code],
                "window_switcher [" .. code .. "] open-held hint names ⌥: " .. tostring(opened))
            fake.pressHotkey("tab")                      -- repeat: cycle
            local cycled = ch and ch.placeholder
            ok(cycled == WIN[code],
                "window_switcher [" .. code .. "] cycle hint names ⌥: " .. tostring(cycled))
            fake.modifiers.alt = false
            fake.fireTimers("every", 0.1)                -- release picks; panel closes
        end

        -- Rebound to ⌃Tab: the hint follows the trigger, so it is the mapping that
        -- renders the glyph, not a literal ⌥ baked into the copy.
        locale("en")
        registry.setTrigger("window_switcher", "main",
            { type = "hotkey", mods = { "ctrl" }, key = "tab" })
        fake.modifiers.ctrl = true
        fake.pressHotkey("tab", { "ctrl" })
        local rch = fake.visibleChooser()
        ok(rch and rch.placeholder == "Release ⌃ to switch · type to filter · ⇧⇥ back",
            "window_switcher rebound to ⌃Tab names ⌃: " .. tostring(rch and rch.placeholder))
        fake.modifiers.ctrl = false
        fake.fireTimers("every", 0.1)
        registry.clearTrigger("window_switcher", "main")
        registry.setEnabled("window_switcher", false)

        -- tab_switcher: default ⌃⌥Tab; the cycle modifier is ⌥ (hotkeys.cycleModifier).
        local TAB = {
            en = "Release ⌥ to jump · type to filter · ⇧⇥ back",
            ["zh-Hans"] = "松开 ⌥ 跳转 · 输入可过滤 · ⇧⇥ 后退",
        }
        registry.register(require("features.tab_switcher"))
        fake.runningApps["Google Chrome"] = true
        fake.browserTabsByApp = {
            ["Google Chrome"] = {
                { title = "Docs",   url = "https://docs.example/d", winId = 1, tabIndex = 1, id = 101, visible = true },
                { title = "GitHub", url = "https://github.com/x",   winId = 1, tabIndex = 2, id = 102, visible = true },
            },
        }
        registry.setEnabled("tab_switcher", true)
        for _, code in ipairs({ "en", "zh-Hans" }) do
            locale(code)
            fake.modifiers.alt = true
            fake.pressHotkey("tab", { "ctrl", "alt" })   -- open, ⌥ held: release armed
            local tch = fake.visibleChooser()
            local opened = tch and tch.placeholder
            print("  [" .. code .. "] tab_switcher open-held: " .. tostring(opened))
            ok(opened == TAB[code],
                "tab_switcher [" .. code .. "] open-held hint names ⌥: " .. tostring(opened))
            -- Released BEFORE the repeat: with ⌥ held, armAutoJump rewrites the hint
            -- through its own (open-path) site right after, shadowing the cycle's.
            fake.modifiers.alt = false
            fake.pressHotkey("tab", { "ctrl", "alt" })   -- repeat: cycle
            local cycled = tch and tch.placeholder
            ok(cycled == TAB[code],
                "tab_switcher [" .. code .. "] cycle hint names ⌥: " .. tostring(cycled))
            fake.fireTimers("every", 0.1)                -- the open's armed poll sees the release: picks
            ok(not tch.visible, "tab_switcher [" .. code .. "] closed before the next locale")
        end
        registry.setEnabled("tab_switcher", false)

        -- The Settings row under a feature's name (FeatureRow) is triggerDesc.
        local DESC = { en = "hotkey: ⌥⇥", ["zh-Hans"] = "热键：⌥⇥" }
        for _, code in ipairs({ "en", "zh-Hans" }) do
            locale(code)
            local got
            for _, d in ipairs(registry.describe()) do
                if d.id == "window_switcher" then got = d.triggerDesc end
            end
            ok(got == DESC[code],
                "window_switcher [" .. code .. "] settings row names ⌥: " .. tostring(got))
        end

        -- ------------------------------------------------------------------ copy
        -- (a) describe() for EVERY feature on disk, in both locales.
        local ids = {}
        local pipe = assert(io.popen('ls -1 "' .. appdir .. '/features" 2>/dev/null'))
        for id in pipe:lines() do
            local probe = io.open(appdir .. "/features/" .. id .. "/lua/init.lua", "r")
            if probe then probe:close(); ids[#ids + 1] = id end
        end
        pipe:close()
        registry.unregister("window_switcher")
        registry.unregister("tab_switcher")
        for _, id in ipairs(ids) do registry.register(require("features." .. id .. ".init")) end
        local hits, count = {}, { n = 0 }
        for _, code in ipairs({ "en", "zh-Hans" }) do
            locale(code)
            sweep(registry.describe(), code .. ":describe", hits, count)
        end
        locale("en")
        ok(#ids > 0 and count.n > 0,
            "modifier_glyphs: swept describe() for " .. #ids .. " features (" .. count.n .. " strings)")

        local function readAll(path)
            local fh = io.open(path, "r")
            if not fh then return nil end
            local s = fh:read("a"); fh:close()
            return s
        end
        local function files(pattern)
            local out = {}
            local p = assert(io.popen('find "' .. appdir .. '" -name "' .. pattern .. '" 2>/dev/null'))
            for path in p:lines() do out[#out + 1] = path end
            p:close()
            table.sort(out)
            return out
        end
        local function check(where, s)
            count.n = count.n + 1
            local bad = configModName(s)
            if bad then hits[#hits + 1] = where .. " [" .. bad .. "]: " .. s end
        end

        -- (b) inline English defaults: ctx.t / i18n.t / i18n.format / ctx.plural forms.
        local defaults, luaFiles = 0, files("*.lua")
        for _, path in ipairs(luaFiles) do
            local src = readAll(path) or ""
            for _, pat in ipairs({ '%.t%(%s*"[%w%._]+"%s*,%s*"([^"]*)"',
                                   '%.format%(%s*"[%w%._]+"%s*,%s*"([^"]*)"',
                                   '[%{,]%s*one%s*=%s*"([^"]*)"',
                                   '[%{,]%s*other%s*=%s*"([^"]*)"' }) do
                for s in src:gmatch(pat) do defaults = defaults + 1; check(path, s) end
            end
        end
        ok(defaults > 100, "modifier_glyphs: swept " .. defaults .. " inline English defaults")

        -- (c) every zh-Hans catalog value (plural entries are tables of forms).
        local json, values = require("platform.json"), 0
        local function catalogValues(where, v)
            if type(v) == "string" then values = values + 1; check(where, v)
            elseif type(v) == "table" then
                for k, w in pairs(v) do catalogValues(where .. "." .. tostring(k), w) end
            end
        end
        for _, path in ipairs(files("zh-Hans.json")) do
            catalogValues(path, json.decode(readAll(path) or "{}") or {})
        end
        ok(values > 100, "modifier_glyphs: swept " .. values .. " zh-Hans catalog values")

        -- (d) the Swift chrome's English: Strings.t("key", default: "...").
        local swiftDefaults = 0
        for _, path in ipairs(files("*.swift")) do
            for s in (readAll(path) or ""):gmatch('default:%s*"([^"]*)"') do
                swiftDefaults = swiftDefaults + 1; check(path, s)
            end
        end
        ok(swiftDefaults > 100, "modifier_glyphs: swept " .. swiftDefaults .. " Swift English defaults")

        ok(#hits == 0, "modifier_glyphs: no user-visible text names a modifier by its config name"
            .. (#hits > 0 and (" -- FOUND " .. #hits .. ":\n    " .. table.concat(hits, "\n    ")) or ""))
    end,
}
