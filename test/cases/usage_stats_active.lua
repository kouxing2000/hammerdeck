-- test/cases/usage_stats_active.lua -- WHEN the user was active, beside how long.
--
-- The app times carry no clock, so two computers' days cannot be added up: a minute used
-- on both would count twice. The active file holds the stretches those same seconds are
-- made of. What must hold, and is checked here:
--   * the stretches add up to the app times, idle taken out of both;
--   * an app switch does not cut a stretch, and a lock does;
--   * each day's file holds that local day only;
--   * a row that could not be written is written later, once;
--   * no app, title or site is in the file.
local BASE = "/fake/data/usage"
local HEADER = "start_utc,end_utc"

---@param day string "YYYY-MM-DD"
local function pathOf(day, suffix) return BASE .. "/" .. day:sub(1, 7) .. "/" .. day .. suffix end

local function utc(t) return os.date("!%Y-%m-%dT%H:%M:%SZ", t) end

return {
    id = "usage_stats_active",
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry
        local store = require("features.usage_stats.store")

        registry.register(require("features.usage_stats"))
        fake.settings["hammerdeck.opt.usage_stats.dir"] = BASE
        fake.idle = 0
        fake.frontmost = "Code"

        local DAY = "2026-08-27"
        local nine = os.time({ year = 2026, month = 8, day = 27, hour = 9 })
        local function at(seconds) fake.clockOffset = nine + seconds - os.time() end
        local activeCsv, appsCsv = pathOf(DAY, "-active.csv"), pathOf(DAY, "-apps.csv")
        local function rows(path)
            local out = {}
            for line in (fake.files[path] or ""):gmatch("[^\n]+") do out[#out + 1] = line end
            return out
        end
        local function row(from, to) return utc(nine + from) .. "," .. utc(nine + to) end

        at(0)
        registry.setEnabled("usage_stats", true)
        at(120); fake.activateApp("Safari")
        at(180); fake.fireTimers("every", 600)
        local got = rows(activeCsv)
        ok(got[1] == HEADER and got[2] == row(0, 180) and #got == 2,
            "an app switch does not cut the stretch (got: " .. table.concat(got, " / ") .. ")")

        -- 60s pass, the last 20 of them idle; then a whole idle minute; then a busy one.
        fake.idle = 20;  at(240); fake.fireTimers("every", 60)
        fake.idle = 80;  at(300); fake.fireTimers("every", 60)
        fake.idle = 0.3; at(360); fake.fireTimers("every", 60)
        fake.idle = 0;   at(420); fake.fireTimers("every", 600)
        got = rows(activeCsv)
        ok(got[3] == row(180, 220) and got[4] == row(300, 420) and #got == 4,
            "a stretch ends at the last input, an idle minute adds none, and a fraction of a "
            .. "second does not cut one (got: " .. table.concat(got, " / ") .. ")")

        -- Locked time belongs to no stretch, and locking writes at once.
        at(450); fake.systemEvent("screenLock")
        ok(rows(activeCsv)[5] == row(420, 450), "locking writes the stretch before it returns")
        at(1000); fake.systemEvent("screenUnlock")
        at(1060); fake.fireTimers("every", 600)
        ok(rows(activeCsv)[6] == row(1000, 1060), "the next one starts at the unlock")

        local seconds, appSeconds = 0, 0
        for line in fake.files[appsCsv]:gmatch("[^\n]+") do
            appSeconds = appSeconds + (tonumber(line:match(",(%d+)$")) or 0)
        end
        seconds = 180 + 40 + 120 + 30 + 60
        ok(math.abs(appSeconds - seconds) <= 1,
            "the stretches add up to the app times (" .. seconds .. " vs " .. appSeconds .. ")")
        ok(not fake.files[activeCsv]:gsub("^" .. HEADER .. "\n", ""):find("[^%d%-T:Z,\n]"),
            "nothing but times is in the file")

        -- Off and on again: the file goes on, with one header.
        registry.setEnabled("usage_stats", false)
        registry.setEnabled("usage_stats", true)
        at(1120); fake.fireTimers("every", 600)
        local _, headers = fake.files[activeCsv]:gsub(HEADER, "")
        ok(headers == 1 and rows(activeCsv)[7] == row(1060, 1120),
            "a restart appends to the day's file")

        -- A locked file keeps its rows for later, and writes them once.
        local before = fake.files[activeCsv]
        fake.lockedFiles[activeCsv] = true
        at(1180); fake.fireTimers("every", 600)
        local adapter = require("platform.adapter")
        local append, tries = adapter.fileAppend, 0
        adapter.fileAppend = function(path, line)
            if path == activeCsv then tries = tries + 1 end
            return append(path, line)
        end
        at(1240); fake.systemEvent("screenLock")
        adapter.fileAppend = append
        ok(fake.files[activeCsv] == before, "nothing is written while the file is locked")
        ok(tries == 1, "a locked file is tried once per flush, not once per row (" .. tries .. ")")
        ok((fake.files[pathOf(DAY, ".csv")] or ""):match(",3\n$") ~= nil,
            "and does not hold back the session row, which goes to another file")
        fake.systemEvent("screenUnlock")
        fake.lockedFiles = {}
        at(1300); fake.fireTimers("every", 600)
        fake.fireTimers("every", 600)
        ok(fake.files[activeCsv] == before .. row(1120, 1180) .. "\n" .. row(1180, 1240) .. "\n"
            .. row(1240, 1300) .. "\n", "the kept rows are written in order, once the file is free")
        registry.setEnabled("usage_stats", false)

        -- Across midnight each day's file gets its own part.
        local midnight = os.time({ year = 2026, month = 8, day = 30, hour = 0 })
        fake.clockOffset = midnight - 600 - os.time()
        registry.setEnabled("usage_stats", true)
        fake.clockOffset = midnight + 300 - os.time()
        fake.fireTimers("every", 600)
        ok(rows(pathOf("2026-08-29", "-active.csv"))[2] == utc(midnight - 600) .. "," .. utc(midnight),
            "the evening's part is in its own day")
        ok(rows(pathOf("2026-08-30", "-active.csv"))[2] == utc(midnight) .. "," .. utc(midnight + 300),
            "and the part after midnight in the next")
        registry.setEnabled("usage_stats", false)

        local parts = store.splitByDay(midnight - 86400 - 60, midnight + 60)
        ok(#parts == 3 and parts[1].to == parts[2].from and parts[2].to == parts[3].from
            and parts[2].to - parts[2].from == 86400,
            "a stretch over two midnights is cut twice, with no gap")

        fake.settings["hammerdeck.opt.usage_stats.dir"] = nil
        ok(registry.liveHandleCount() == 0 and fake.liveHandles == 0, "clean after the active case")
    end,
}
