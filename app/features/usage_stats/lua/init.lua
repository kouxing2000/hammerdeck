-- features/usage_stats
--
-- Tracks computer usage to daily CSV files (ported from the author's prior
-- Hammerspoon config -- the widget renders natively from snapshot() data; no
-- HTML/webview):
--   <dir>/YYYY-MM/YYYY-MM-DD.csv        sessions (wake,sleep,minutes)
--   <dir>/YYYY-MM/YYYY-MM-DD-apps.csv   per-app focus time (seconds)
--   <dir>/YYYY-MM/YYYY-MM-DD-active.csv when that time was (start,end in UTC)
--
-- <dir> is the `dir` option (default ~/.computer-usage): a user-owned,
-- app-name-neutral home, NOT under Application Support -- this is a personal
-- dataset you keep across renames and may git-commit, so it shouldn't be
-- namespaced under the app or buried in the Library. Resolved once at start();
-- changing it in Settings takes effect on the next enable/restart (existing
-- data is not auto-moved).
--
-- Sessions span unlock/wake -> lock/sleep. App focus time accrues to the
-- frontmost app, with idle time subtracted at each flush. The `context` column
-- records what the app was looking at: for code editors, the project name
-- parsed from the focused window title (always on -- low sensitivity, your own
-- repo names); for browsers, the active tab's DOMAIN ONLY (e.g. github.com, never
-- the full URL/path), each browser behind its OWN opt-in toggle (both OFF by
-- default -- browsing domains are sensitive). Chrome (`trackChromeSite`) excludes
-- incognito at the seam (browserActiveURL returns nil for a private window), so it
-- can promise "never incognito". Safari (`trackSafariSite`) CANNOT -- AppleScript
-- exposes no private-window flag -- so its toggle is separately RISK-FLAGGED:
-- enabling it may record Private Browsing domains. A 30s poll splits the accrual
-- when the context changes mid-app (tab switch, project switch).
--
-- The active file holds the stretches the app times are made of, with no app named. App
-- times alone cannot say whether two computers were in use at the same moment; whoever
-- adds up more than one merges the stretches first, so a minute counts once. A pause of a
-- second or two at a flush cuts a stretch, as it comes off the app times too, so a row is
-- not a whole sitting: count breaks only after bridging the small gaps.
--
-- Deliberate departures from the donor: no git auto-commit of the data dir
-- (plain CSVs; commit yourself if you want history), and the storage root is a
-- configurable, app-name-neutral folder (default ~/.computer-usage) instead of
-- the donor's hard-coded ~/.hammerspoon/.usage.
--
-- SERVICE feature: all bindings go through ctx, so disable tears them down.
-- stop() records the open session so disable/quit doesn't lose the day.

local FLUSH_SECONDS       = 10 * 60   -- write app time to disk this often
local REFRESH_SECONDS     = 60        -- widget refresh cadence
local CONTEXT_SECONDS     = 30        -- poll for tab/project switches (donor)
local MIN_SESSION_SECONDS = 30        -- ignore rapid wake/sleep blips
local MIN_ENTRY_SECONDS   = 30        -- drop sub-30s apps from the CSV
local APPS_HEADER = "app,context,seconds"
local SESSIONS_HEADER = "wake_time,sleep_time,duration_min"
local ACTIVE_HEADER = "start_utc,end_utc"
local TOP_APPS            = 5         -- widget shows this many rows
local TOP_CONTEXTS        = 3         -- context sub-rows per app (donor)
local IDLE_POLL_SKIP      = 5 * 60    -- skip context polling while idle
local IGNORE_APPS  = { loginwindow = true }
-- Browsers we can track sites for, each behind its OWN opt-in toggle. The split
-- exists because incognito-safety differs by browser: Chrome's window `mode`
-- marks incognito, so the seam returns nil for private windows -- Chrome tracking
-- can honestly promise "never incognito". Safari exposes NO private-window flag
-- via AppleScript (verified online: no scripting property; only a fragile,
-- locale-dependent Window-menu-scrape hack exists), so a Safari private window
-- CANNOT be excluded -- its toggle is therefore separate and RISK-FLAGGED:
-- enabling it MAY record Private Browsing domains. Both default off. (tab_switcher
-- still lists Safari tabs; this map governs only what usage_stats writes to disk.)
local BROWSER_OPT = {
    ["Google Chrome"] = "trackChromeSite",
    ["Safari"]        = "trackSafariSite",
}
local EDITOR_APPS  = { ["Code"] = true, ["Cursor"] = true }

local getDomain = require("platform.urls").getDomain
-- The on-disk CSV format (parse, dir resolution, path builders, aggregation) is
-- shared with the historical report reader (report.lua) so the two never drift.
local store = require("features.usage_stats.store")

-- start() publishes its closures here so the manifest-level stop() can reach
-- them (same shared-upvalue pattern as count_down's cross-action state).
local shared = {}

---@param ctx Ctx
local function start(ctx)
    local st = {
        wakeAt   = nil,   -- session start (nil = no open session)
        curApp   = nil,   -- frontmost app accruing time
        curCtx   = "",    -- its current context (domain / project / "")
        curSince = nil,   -- when it started accruing
        appTime  = {},    -- "app\tcontext" -> seconds today (donor keying)
        appDate  = nil,   -- the day appTime belongs to
        dayCache = {},    -- date -> total secs (past days never change)
        widget   = nil,   -- live desktop widget handle (when shown)
        ctxGen   = {},     -- app -> newest issued context-read id (drops stale answers)
        unsavedDays = {},  -- past date -> its appTime, when its last write failed
        spans    = {},     -- { from, to } active stretches since the last write
        rows     = {},     -- { day, path, header, line } session and active rows not on disk yet
    }
    shared.st = st

    -- What is the app looking at right now? Browsers: the active tab's
    -- domain. Editors: the project name from the window title (macOS "file —
    -- Project" or Windows "file - Project - Visual Studio Code", any
    -- " [SSH: ...]"-style suffix stripped; store.projectFromTitle).
    -- ASYNC -- cb(context). The browser branch is a subprocess round-trip (~0.3-0.5s),
    -- because reading a browser's active tab SYNCHRONOUSLY blocked the main thread
    -- for ~1s (and up to 6.7s) on every activation -- the app's worst stall, found
    -- 2026-07-25. See the seam comment in Native+Browser for the measurements. The
    -- editor branch is a cheap local read but answers through the same callback, so
    -- callers have ONE shape to reason about rather than two.
    local function contextFor(app, cb)
        local siteOpt = BROWSER_OPT[app]
        if siteOpt then
            -- Site (domain) tracking is OPT-IN per browser: off by default, so the
            -- user must agree before any domain is recorded. Read live each poll, so
            -- toggling applies on the next tick without a restart. For Chrome the
            -- seam excludes incognito (returns nil -> ""); for Safari it cannot,
            -- which is exactly why trackSafariSite is its own risk-flagged toggle.
            if ctx.opt(siteOpt) ~= true then return cb("") end
            -- ORDERED per browser, via a generation counter: only the answer to the
            -- NEWEST request for this app is delivered, and any answer overtaken by a
            -- later request is dropped. Activations and the 30s poll both land here,
            -- so two reads for the same app can be in flight, and an out-of-order
            -- landing would let the OLDER domain win -- after which the next flush
            -- banks up to a full poll interval of real focus time under the wrong site
            -- in a daily CSV the user keeps.
            --
            -- A counter rather than tab_switcher's "skip while one is in flight":
            -- there, a skipped tick just resamples, but HERE the callback is what
            -- resolves st.curCtx, so a skip that never calls back would leave this
            -- app's context permanently unresolved and its time unbanked.
            local gen = (st.ctxGen[app] or 0) + 1
            st.ctxGen[app] = gen
            return ctx.browserActiveURL(app, function(url)
                if st.ctxGen[app] ~= gen then return end   -- superseded; drop it
                cb(getDomain(url) or "")
            end)
        elseif EDITOR_APPS[app] then
            local project = store.projectFromTitle(ctx.window.title())
            if project then return cb(project) end
        end
        return cb("")
    end

    -- Storage root, resolved once via the shared resolver: the `dir` option with
    -- a leading ~ expanded via the seam (the feature never reads HOME itself),
    -- defaulted and anchored under home. Months live directly under here.
    local base = store.resolveDir(ctx.opt("dir"), ctx.homeDir())

    local function dateStr(t)     return store.dateStr(t) end
    local function monthDir(d)    return store.monthDir(base, d) end
    local function appsPath(d)    return store.appsPath(base, d) end
    local function sessionsPath(d) return store.sessionsPath(base, d) end
    local function activePath(d)  return store.activePath(base, d) end

    -- Move elapsed time onto the current app+context, minus the trailing
    -- idle stretch.
    local function flushCurrent()
        if not (st.curApp and st.curSince) then return end
        -- curCtx == nil means "not resolved yet" (a browser's domain is a subprocess
        -- round-trip). DEFER rather than banking: st.curSince is left where it is, so
        -- when the answer lands the whole span -- including the resolve window -- is
        -- attributed to the real domain. Banking here instead would file a sub-second
        -- sliver under a BLANK context on every browser activation, and those
        -- accumulate into a bogus context-less row over a day. Distinct from "" which
        -- is a RESOLVED empty context (a non-browser app, or tracking switched off).
        if st.curCtx == nil then return end
        local now = ctx.now()
        local elapsed = now - st.curSince
        st.curSince = now
        if elapsed <= 0 then return end
        local idle = ctx.idleSeconds()
        if idle >= elapsed then return end        -- idle the whole interval
        local key = st.curApp .. "\t" .. (st.curCtx or "")
        st.appTime[key] = (st.appTime[key] or 0) + (elapsed - idle)
        -- The same time as a stretch: up to the last input, to the nearest second.
        local from, to = now - elapsed, math.floor(now - idle + 0.5)
        local last = st.spans[#st.spans]
        if last and last.to == from then
            last.to = to
        elseif to > from then
            st.spans[#st.spans + 1] = { from = from, to = to }
        end
    end

    -- A write can fail now and work later: on Windows a CSV open in Excel is locked,
    -- and the folder may be on a drive that is unplugged. So both writers report
    -- failure, and what they could not save is kept for the next flush (retryUnsaved).
    local function writeApps(d, appTime)
        if not next(appTime) then return true end
        ctx.mkdir(monthDir(d))
        local rows = {}
        for key, secs in pairs(appTime) do
            local app, context = key:match("^(.-)\t(.*)$")
            rows[#rows + 1] = { app = app or key, context = context or "", secs = secs }
        end
        table.sort(rows, function(a, b) return a.secs > b.secs end)
        local out = { APPS_HEADER }
        for _, r in ipairs(rows) do
            if r.secs >= MIN_ENTRY_SECONDS then
                out[#out + 1] = store.csvField(r.app) .. "," .. store.csvField(r.context)
                    .. "," .. math.floor(r.secs)
            end
        end
        if ctx.fileWrite(appsPath(d), table.concat(out, "\n") .. "\n") then return true end
        ctx.log("could not write the app times of " .. d .. "; keeping them for the next flush")
        return false
    end

    local function appendRow(r)
        ctx.mkdir(monthDir(r.day))
        if not ctx.fileExists(r.path) and not ctx.fileAppend(r.path, r.header) then
            return false
        end
        return ctx.fileAppend(r.path, r.line)
    end

    -- Append the queued session rows and the active stretches so far, oldest first; true
    -- when none is left. A stretch still going on is written up to now and goes on as the
    -- next row, so a crash loses no more of it than of the app times.
    local function saveRows()
        for _, s in ipairs(st.spans) do
            for _, part in ipairs(store.splitByDay(s.from, s.to)) do
                local day = dateStr(part.from)
                st.rows[#st.rows + 1] = {
                    day = day, path = activePath(day), header = ACTIVE_HEADER,
                    line = store.utcStamp(part.from) .. "," .. store.utcStamp(part.to),
                }
            end
        end
        st.spans = {}
        -- A file that refused one row is left for the next flush: with the folder's drive
        -- unplugged for hours, trying every row would be hundreds of failing calls.
        local left, refused = {}, {}
        for _, r in ipairs(st.rows) do
            if refused[r.path] or not appendRow(r) then
                refused[r.path] = true
                left[#left + 1] = r
            end
        end
        st.rows = left
        if #left == 0 then return true end
        ctx.log("could not write " .. #left .. " session or active row(s); keeping them for the next flush")
        return false
    end

    local function retryUnsaved()
        for d, appTime in pairs(st.unsavedDays) do
            if writeApps(d, appTime) then
                st.unsavedDays[d] = nil
                st.dayCache[d] = nil     -- its total was read while the file was behind
            end
        end
        saveRows()
    end

    -- At midnight, save the old day's pending time before resetting.
    local function rollover()
        local today = dateStr(ctx.now())
        if st.appDate and st.appDate ~= today then
            flushCurrent()
            if not writeApps(st.appDate, st.appTime) then
                st.unsavedDays[st.appDate] = st.appTime
            end
            st.appTime = {}
        end
        st.appDate = today
    end

    -- Restore today's accumulated time after a restart / re-enable.
    local function loadFromDisk()
        local body = ctx.fileRead(appsPath(st.appDate))
        if not body then return end
        local first = true
        for line in body:gmatch("[^\n]+") do
            if first then
                first = false
            else
                local app, context, value = store.parseAppsRow(line)
                if app then
                    st.appTime[app .. "\t" .. context] = value
                end
            end
        end
    end

    local function todayTotal()
        local t = 0
        for _, secs in pairs(st.appTime) do t = t + secs end
        return t
    end

    local function readDayTotal(d)
        if st.dayCache[d] then return st.dayCache[d] end
        local total = store.readDayTotal(ctx.fileRead, base, d)
        st.dayCache[d] = total
        return total
    end

    -- Today's stats as plain data: per-app rows (descending, aggregated
    -- across contexts, each carrying its top context sub-rows), the 7-day
    -- series, and the average over past days. The widget renders this.
    local function snapshot(topN)
        local now = ctx.now()
        local rows = store.aggregate(st.appTime, topN, TOP_CONTEXTS)

        -- Noon-anchored calendar days, NOT `now - i*86400`: a fixed-second step
        -- from the current time of day repeats a date across a DST transition
        -- and drops the seventh. store.dayAnchors owns the why.
        local anchors = store.dayAnchors(now, 7)

        local week, weekTotal, pastTotal, pastDays = {}, 0, 0, 0
        for i = 6, 0, -1 do
            local t = anchors[7 - i]
            local secs = (i == 0) and todayTotal() or readDayTotal(dateStr(t))
            weekTotal = weekTotal + secs
            if i > 0 and secs > 0 then
                pastDays = pastDays + 1
                pastTotal = pastTotal + secs
            end
            week[#week + 1] = {
                label = store.DAY_LABELS[tonumber(os.date("%w", t)) + 1],
                secs = math.floor(secs),
                today = (i == 0),
            }
        end
        local data = {
            total = math.floor(todayTotal()),
            updated = os.date("%H:%M", now),
            apps = rows, week = week, weekTotal = math.floor(weekTotal),
        }
        if pastDays > 0 then data.avg = math.floor(pastTotal / pastDays) end
        return data
    end
    shared.snapshot = snapshot

    -- The storage root may be shared. Only expire files matching both our
    -- daily layout and the header written for that kind of record.
    local function sweepRetention()
        local keep = ctx.opt("keepMonths")
        if not keep or keep <= 0 then return end
        if st.sweepDate == st.appDate then return end
        st.sweepDate = st.appDate
        local t = os.date("*t", ctx.now())
        for k = keep, keep + 23 do
            local m = { year = t.year, month = t.month - k, day = 1, hour = 12 }
            local ym = os.date("%Y-%m", os.time(m))
            local headers = {}
            local days = os.date("*t", os.time({ year = t.year, month = t.month - k + 1, day = 0 })).day
            for day = 1, days do
                local date = string.format("%s-%02d", ym, day)
                headers[date .. ".csv"] = SESSIONS_HEADER
                headers[date .. "-apps.csv"] = APPS_HEADER
                headers[date .. "-active.csv"] = ACTIVE_HEADER
            end
            ctx.removeSubdir(base, ym, headers)
        end
    end

    local function flushAll()
        rollover()
        flushCurrent()
        writeApps(st.appDate, st.appTime)
        retryUnsaved()
        sweepRetention()
    end
    shared.flushAll = flushAll

    -- Sync the desktop widget to the showWidget option and feed it data.
    -- Runs on the 60s tick AND immediately when the option is edited
    -- (onOptionChange below), so the Settings toggle applies on the spot.
    local function refreshWidget()
        local want = ctx.opt("showWidget") == true
        if want and not st.widget then
            st.widget = ctx.usageWidget(ctx.opt("screen") == "secondary" and 2 or 1)
        end
        if not want then
            if st.widget then st.widget.stop(); st.widget = nil end
            return
        end
        rollover()
        flushCurrent()
        st.widget.setData(snapshot(TOP_APPS))
    end
    shared.refreshWidget = refreshWidget

    local function onWake()
        if st.wakeAt then return end
        local now = ctx.now()
        st.wakeAt = now
        st.curSince = now
        rollover()
        local app = ctx.frontmostApp()
        if app and not IGNORE_APPS[app] then
            st.curApp = app
            st.curCtx = nil          -- UNRESOLVED (flushCurrent defers), not blank
            -- Async: the slice already started, so the resolved context simply
            -- labels it when it lands (no flush -- see onAppActivated below).
            contextFor(app, function(c)
                if st.curApp == app then st.curCtx = c end
            end)
        end
        ctx.log("wake at " .. os.date("%H:%M:%S", now))
    end

    -- Tab/project switches WITHIN an app don't fire an activation event; the
    -- donor polled for them. On change: flush the old slice, start the new.
    -- The flush is REQUIRED here (unlike the activation path): real time has
    -- accrued under the OLD context, so it must be banked before relabelling.
    local function pollContext()
        if not st.curApp or ctx.idleSeconds() > IDLE_POLL_SKIP then return end
        rollover()
        local app = st.curApp
        contextFor(app, function(newCtx)
            -- The app may have changed during the round-trip; that activation
            -- already set its own context, so this answer is stale -- drop it.
            if st.curApp ~= app then return end
            if newCtx ~= st.curCtx then
                flushCurrent()
                st.curCtx = newCtx
            end
        end)
    end

    local function recordSession()
        if not st.wakeAt then return end
        flushCurrent()
        st.curSince = nil               -- sleep must not accrue to the last app
        local now = ctx.now()
        local dur = now - st.wakeAt
        st.wakeAt = nil
        if dur < MIN_SESSION_SECONDS then
            ctx.log("skipping short session (" .. dur .. "s)")
            return
        end
        -- The session belongs to the day it STARTED. Keying it to st.appDate
        -- AFTER rollover() filed a 23:00 -> 01:00 session under the WAKE-UP day:
        -- those minutes landed on a day the user was asleep for, and the day
        -- that earned them recorded no session at all, so activeMinutes and
        -- longestSessionMin were wrong on two days at once. rollover() already
        -- flushes the APP accumulator under the outgoing st.appDate for exactly
        -- this reason -- only the session row was keyed to the wrong day.
        local sessionDay = dateStr(now - dur)
        rollover()
        local minutes = math.floor(dur / 60 + 0.5)
        st.rows[#st.rows + 1] = {
            day = sessionDay, path = sessionsPath(sessionDay), header = SESSIONS_HEADER,
            line = os.date("%H:%M:%S", now - dur) .. "," .. os.date("%H:%M:%S", now)
                .. "," .. minutes,
        }
        local saved = saveRows()
        -- Still st.appDate: the accumulator holds only post-rollover time.
        writeApps(st.appDate, st.appTime)
        if saved then ctx.log("session recorded (" .. minutes .. " min)") end
    end
    shared.recordSession = recordSession

    -- Wire up.
    st.appDate = dateStr(ctx.now())
    loadFromDisk()
    onWake()
    ctx.onAppActivated(function(app)
        if not app or IGNORE_APPS[app] then return end
        rollover()
        flushCurrent()
        st.curApp = app
        -- The new slice starts NOW, before its context is known: resolving a
        -- browser tab is a subprocess round-trip. Start it UNRESOLVED (nil, not "")
        -- and let the answer label it -- flushCurrent defers while nil, so the whole
        -- span lands under the real domain instead of banking a sub-second sliver
        -- into a blank-context bucket on every browser activation. Do not flush when
        -- the answer arrives either. A stale answer (the user moved on, or a newer
        -- read superseded this one) is dropped.
        st.curCtx = nil
        st.curSince = ctx.now()
        contextFor(app, function(c)
            if st.curApp == app then st.curCtx = c end
        end)
    end)
    ctx.onSystemEvent("wake", onWake)
    ctx.onSystemEvent("screenUnlock", onWake)
    ctx.onSystemEvent("sleep", recordSession)
    ctx.onSystemEvent("screenLock", recordSession)
    ctx.everySeconds(FLUSH_SECONDS, flushAll)
    ctx.everySeconds(CONTEXT_SECONDS, pollContext)
    ctx.everySeconds(REFRESH_SECONDS, refreshWidget)
    refreshWidget()
    ctx.log("started")
end

return {
    api         = 1,
    id          = "usage_stats",
    -- Identity / presentation (name, version, description, category, context,
    -- page) lives in feature.json beside this lua/. `id` stays here as the
    -- structural anchor; api + behavior below.

    options = {
        { key = "dir", type = "string", default = "~/.computer-usage",
          collapsible = true, restarts = true,
          label = "Storage folder (~ allowed)", hint = "Restart to apply." },
        { key = "trackChromeSite", type = "bool", default = false,
          label = "Record which website you're on in Chrome (domain only, e.g. github.com; off by default, incognito never recorded)" },
        { key = "trackSafariSite", type = "bool", default = false,
          label = "Also record Safari sites -- RISK: Safari can't hide Private Browsing, so private sites may be recorded (off by default)" },
        { key = "showWidget", type = "bool", default = true,
          label = "Show desktop widget" },
        { key = "screen", type = "enum", default = "primary",
          values = { "primary", "secondary" },
          labels = { "Main display", "Second display" },
          label = "Widget screen" },
        { key = "keepMonths", type = "int", default = 0, min = 0, max = 24,
          label = "Keep history (months, 0 = forever)" },
    },

    start = start,

    -- Widget option edits apply the moment they are made: the toggle
    -- shows/hides, the screen choice recreates the panel on the other display.
    onOptionChange = function(ctx, key)
        if not shared.refreshWidget then return end
        if key == "screen" and shared.st and shared.st.widget then
            shared.st.widget.stop()
            shared.st.widget = nil
        end
        if key == "showWidget" or key == "screen" then
            shared.refreshWidget()
        end
    end,

    ---@param ctx Ctx
    stop = function(ctx)
        -- Record the open session, then flush regardless -- pending app time
        -- must hit disk even when no session is open (e.g. disabled while the
        -- screen is locked), or disabling loses the day's tail.
        if shared.recordSession then shared.recordSession() end
        if shared.flushAll then shared.flushAll() end
        shared.recordSession, shared.flushAll, shared.snapshot,
            shared.refreshWidget, shared.st = nil, nil, nil, nil, nil
    end,
}
