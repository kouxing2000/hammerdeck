-- features/tab_switcher
--
-- The flagship: a searchable switcher across ALL browser tabs (Chrome +
-- Safari), most-recently-focused first (ported from the author's prior
-- Hammerspoon config). Invoke to open; invoke again to cycle;
-- release the cycle modifier to jump. Selecting activates the browser,
-- raises the window, and switches to the tab.
--
-- Rank recent web tabs in memory for this enable session. Safari exposes no
-- private-window flag, so it uses only the app icon. Normal Chrome tabs can
-- use the shared favicon cache and its background fetcher.
--
-- Donor quirks dropped: the pinned "Filter Tabs" row (typing already
-- filters) and Chrome shortcut-app windows (invisible windows are skipped,
-- same as the donor).

local BROWSERS = {
    { name = "Google Chrome", bundle = "com.google.Chrome" },
    { name = "Safari", bundle = "com.apple.Safari" },
}
local BUNDLE_BY_NAME = {}
for _, b in ipairs(BROWSERS) do BUNDLE_BY_NAME[b.name] = b.bundle end
-- 3s, so even a short look at a tab gets sampled (10s missed quick visits and
-- the tab then ranked as never-seen). The tick itself is one cheap native
-- frontmost-app read; the AppleScript url read runs ONLY while a browser is
-- frontmost, so the shorter interval costs nothing when not browsing.
local POLL_SECONDS = 3
local MAX_STAMPS = 512

local getDomain = require("platform.urls").getDomain
local favicons = require("platform.favicons")
-- Release-to-jump watches the modifier of the hotkey that fired this action
-- (shared with window_switcher; nil when fired without a hotkey -> pick on Enter).
local cycleModifier = require("platform.hotkeys").cycleModifier
local modGlyphs = require("platform.hotkeys").modGlyphs
-- Shared release-to-pick mechanics (also drives window_switcher).
local cyclingChooser = require("platform.cyclingChooser")

---@param ctx Ctx
local function jumperFor(ctx)
    local st = {
        mru = {},          -- browser name -> { url -> visit sequence }
        choices = nil,     -- the list currently shown / shown next (stable per open)
        pending = nil,     -- fresh list staged by a background relist, for the NEXT open
        chooser = nil,
        altTimer = nil,
        lastActive = {},   -- browser name -> last polled url
        urlReading = {},   -- browser name -> true while an active-url read is in flight
        refreshing = false,
        cycleMod = nil,    -- the BOUND trigger's cycle modifier (set per open; a menubar fire has one too)
        heldAtFire = false, -- was cycleMod down when the action fired (set per open)
    }

    local fav = favicons.new(ctx)
    for _, b in ipairs(BROWSERS) do st.mru[b.name] = {} end

    -- Bound memory even if the switcher polls for months between opens.
    -- Sequence numbers also break ties between jumps in the same second.
    local recent, sequence = {}, 0
    local function stamp(browser, url)
        if not url or not url:find("^https?://") then return end
        sequence = sequence + 1
        local slot = (sequence - 1) % MAX_STAMPS + 1
        local old = recent[slot]
        if old and st.mru[old.browser][old.url] == sequence - MAX_STAMPS then
            st.mru[old.browser][old.url] = nil
        end
        recent[slot] = { browser = browser, url = url }
        st.mru[browser][url] = sequence
    end

    local function iconFor(url, browser)
        local icon = ctx.appIcon(BUNDLE_BY_NAME[browser])
        if browser == "Google Chrome" then return fav.iconFor(url, icon) end
        return icon
    end

    -- Choices -----------------------------------------------------------------

    local function sortChoices(list)
        -- MRU-desc, with a stable tie-break by text: Lua's table.sort is NOT stable,
        -- and now that we re-sort on every show, unstamped tabs (ts == 0) would
        -- otherwise shuffle order between opens.
        table.sort(list, function(a, b)
            if a.ts ~= b.ts then return a.ts > b.ts end
            return a.text < b.text
        end)
        return list
    end

    -- List every running browser's tabs, then cb(choices). Async fan-in.
    local function buildChoices(cb)
        local active = {}
        for _, b in ipairs(BROWSERS) do
            if ctx.isAppRunning(b.name) then active[#active + 1] = b end
        end
        if #active == 0 then return cb({}) end

        local out, pending = {}, #active
        for _, b in ipairs(active) do
            ctx.browserListTabs(b.name, function(tabs)
                for _, tab in ipairs(tabs or {}) do
                    if tab.visible ~= false and tab.url and tab.url ~= "" then
                        local title = tab.title ~= "" and tab.title or tab.url
                        if b.name == "Safari" then title = ctx.t("row.safariPrefix", "[Safari] %s", title) end
                        out[#out + 1] = {
                            text = title,
                            subText = tab.url,
                            image = iconFor(tab.url, b.name),
                            browser = b.name,
                            -- Stable identity for re-resolution at pick time:
                            -- Chrome's tab id survives reorder / close-before /
                            -- window-move; Safari has none (0), so the pick falls
                            -- back to the url with winId as a tie-break hint, and
                            -- the listed (winId, tabIndex) as the resolver's
                            -- last-resort tertiary (an in-place navigation).
                            tabId = tab.id or 0,
                            winId = tab.winId,
                            tabIndex = tab.tabIndex or 0,
                            ts = st.mru[b.name][tab.url] or 0,
                        }
                    end
                end
                pending = pending - 1
                if pending == 0 then cb(sortChoices(out)) end
            end)
        end
    end

    -- Rebuild the tab list, then hand the fresh choices to `apply`, which decides
    -- WHERE they land. Two callers, two sinks: the loading path installs them as the
    -- LIVE list and shows; a background refresh STAGES them in st.pending for the NEXT
    -- open. A background relist must NEVER setChoices the visible chooser -- that runs
    -- ChooserPanel.applyFilter -> selectFirstValid, resetting the selection to row 1,
    -- which would yank release-to-jump onto the wrong tab mid-hold. st.refreshing
    -- serializes overlapping relists.
    local function relist(apply)
        if st.refreshing then return end
        st.refreshing = true
        buildChoices(function(choices)
            st.refreshing = false
            local urls = {}
            for _, c in ipairs(choices) do
                if c.browser == "Google Chrome" then urls[#urls + 1] = c.subText end
            end
            if #urls > 0 then fav.prefetch(urls) end
            apply(choices)
        end)
    end

    -- Jumping -----------------------------------------------------------------

    local function onPick(choice)
        if not choice then return end
        -- Re-resolve by STABLE IDENTITY (id first, else url + winId hint), searching
        -- all windows. Position is never primary identity (it drifts on any tab
        -- churn) -- the listed (winId, tabIndex) rides along only as the resolver's
        -- last-resort tertiary, for a Safari tab that navigated in place since
        -- listing (no id, url changed; its position is all that's left).
        ctx.browserFocusTab(choice.browser, choice.tabId or 0, choice.winId, choice.subText,
            choice.tabIndex or 0,
            function(url, via)
                if not url then
                    ctx.log("jump miss (moved/closed): " .. choice.browser)
                    ctx.alert(ctx.t("alert.tabMoved", "That tab moved -- try again"))
                    relist(function(choices) st.pending = choices end)
                    return
                end
                ctx.log(string.format("jump ok via %s (%s)", choice.browser, via or "?"))
                stamp(choice.browser, url)   -- MRU rank; showChooser re-ranks from it
                -- `and d` first: getDomain returns nil for anything it will not
                -- vouch for (localhost, a port, an IPv6 literal), and two nils
                -- compare EQUAL -- which would call two unrelated URLs the same
                -- site and stamp one of them onto the other's row. An unknown
                -- domain is not a match with another unknown domain.
                local d = getDomain(url)
                if d and d == getDomain(choice.subText) then
                    choice.subText = url   -- same site: refresh the exact url on the row
                end
                -- (a domain change is picked up by the next open's background relist)
            end)
    end

    -- Release-to-jump: poll the cycle modifier (donor's autoJump). Arms on open
    -- and on every cycle step whenever the modifier was down when the action
    -- FIRED -- st.heldAtFire, sampled first thing in open() (cyclingChooser's
    -- model: release always commits). A fire with no modifier down (menubar)
    -- waits for Enter. st.cycleMod comes from the BOUND trigger, so a menubar
    -- fire has one too; only heldAtFire tells the two apart.
    local function armAutoJump()
        local mod = st.cycleMod
        if not mod or not st.heldAtFire then return end
        -- Armed = releasing will jump; say so (otherwise the open path's
        -- "Search tabs" placeholder lies during a held-modifier preview).
        st.chooser.setPlaceholder(
            ctx.t("chooser.releaseToJump", "Release %s to jump · type to filter · ⇧⇥ back", modGlyphs({ mod })))
        cyclingChooser.armRelease(ctx, st.chooser, st, mod)
    end

    -- `front` is the frontmost app's name, sampled when the action fired.
    local function showChooser(front)
        -- Icons AND MRU rank resolve at SHOW time, so the order reflects the CURRENT
        -- state no matter which list is showing (cached, or one promoted from
        -- st.pending): a favicon that landed since upgrades its row, and the last
        -- jump's restamp floats that tab to the top. The ts refresh is load-bearing
        -- for the flick-to-previous gesture -- a promoted list carries the ts values
        -- from when it was BUILT (possibly pre-jump), so without re-ranking here the
        -- preselected row would not be the tab you were just on.
        for _, c in ipairs(st.choices) do
            c.image = iconFor(c.subText, c.browser)
            c.ts = st.mru[c.browser][c.subText] or 0
        end
        sortChoices(st.choices)
        st.chooser.setPlaceholder(ctx.t("chooser.placeholder", "Search tabs"))
        st.chooser.setChoices(st.choices)
        st.chooser.setQuery(nil)
        st.chooser.show()
        -- A tap lands on the tab you left. Row 1 is the newest stamp: when it
        -- belongs to the browser in front it is taken to be the tab on screen, so
        -- the tab you left is row 2; from any other app (or the other browser) it
        -- is row 1. The guess misses when the tab on screen has no stamp: a
        -- non-web page (new tab, favorites://) or a tab switched to within the
        -- last poll.
        local owner = st.choices[1] and st.choices[1].browser
        local row = math.min((owner ~= nil and owner == front) and 2 or 1, #st.choices)
        if row > 0 then st.chooser.setSelectedRow(row) end
        ctx.log("open: row " .. row .. " preselected (front " .. tostring(front)
            .. ", row 1 from " .. tostring(owner) .. "); release-to-jump "
            .. (st.heldAtFire and ("armed (" .. st.cycleMod .. " down at fire)")
            or st.cycleMod and ("off (" .. st.cycleMod .. " up at fire)")
            or "off (trigger has no cycle modifier)"))
        armAutoJump()
    end

    function st.open(actionId)
        st.cycleMod = cycleModifier(ctx.actionTrigger(actionId))
        st.heldAtFire = st.cycleMod ~= nil and ctx.isModifierHeld(st.cycleMod)
        local front = ctx.frontmostApp()
        if not st.chooser then
            st.chooser = ctx.chooser {
                searchSubText = true,
                onHide = function() cyclingChooser.stop(st) end,
                onSelect = function(choice)
                    cyclingChooser.stop(st)
                    onPick(choice)
                end,
            }
        end

        if st.chooser.isVisible() then
            -- Repeat invocation: cycle forward (backward is the panel's own
            -- shift+tab / option+arrows; the panel wraps the visible rows).
            -- The hint states what a release does NOW: armed already (by the
            -- open) -> release; armAutoJump below rewrites it when this press arms.
            st.chooser.setPlaceholder((st.altTimer and st.cycleMod)
                and ctx.t("chooser.releaseToJump", "Release %s to jump · type to filter · ⇧⇥ back", modGlyphs({ st.cycleMod }))
                or ctx.t("chooser.pressEnter", "Press Enter to jump"))
            st.chooser.step(1)
            armAutoJump()
            return
        end

        if not st.choices then
            ctx.alert(ctx.t("alert.loading", "Loading tabs..."))
            relist(function(choices)
                st.choices = choices
                -- The cold list can take seconds (a first-use Automation prompt
                -- waits on the user) and the MRU may still be empty, so a tap that
                -- ended during "Loading tabs..." must not commit a row nobody saw:
                -- arm only if the modifier is STILL down now the list has landed.
                if st.heldAtFire and not ctx.isModifierHeld(st.cycleMod) then
                    st.heldAtFire = false
                    ctx.log("cold open: " .. st.cycleMod .. " released while loading -- waiting for Enter")
                end
                showChooser(front)
            end)
        else
            -- Promote any completed background relist BEFORE showing, then show the
            -- cached list -- which stays STABLE for this entire interaction (never
            -- swapped under the user). Kick a fresh relist for the NEXT open, staged
            -- into st.pending. So a closed/opened tab self-heals one open later
            -- WITHOUT ever moving the live selection (stable-id resolution already
            -- makes a pick from a slightly-stale list land correctly).
            if st.pending then st.choices = st.pending; st.pending = nil end
            showChooser(front)
            relist(function(choices) st.pending = choices end)
        end
    end

    -- Service: MRU poll -------------------------------------------------------

    ctx.everySeconds(POLL_SECONDS, function()
        local front = ctx.frontmostApp()
        for _, b in ipairs(BROWSERS) do
            if b.name ~= front then
                -- Out of front: forget the last url, so coming back restamps the
                -- tab on screen even when it is the same one. A tab the other
                -- browser stamped in between would otherwise outrank it.
                st.lastActive[b.name] = nil
            elseif not st.urlReading[b.name] then
                -- Async (a subprocess read -- the sync form blocked the main
                -- thread for ~1s per call; see the seam comment in
                -- Native+Browser).
                --
                -- SERIALIZED per browser (the urlReading test above), the same way
                -- relist guards itself with st.refreshing. Without it the poll fires every POLL_SECONDS
                -- while a read may live up to the runJXA watchdog, so a slow
                -- browser accumulates concurrent subprocesses AND their answers can
                -- land OUT OF ORDER -- an older url then wins the `~= lastActive`
                -- test and gets stamped with a fresh timestamp, inverting the very
                -- MRU ranking this poll exists to maintain. One in flight at a time
                -- makes ordering impossible to violate; the callback always fires
                -- (or is dropped wholesale on teardown), so the flag cannot stick.
                st.urlReading[b.name] = true
                ctx.browserActiveURL(b.name, function(url)
                    st.urlReading[b.name] = nil
                    -- Re-check the front app: the user may have switched away
                    -- mid-flight, and stamping then would record a tab they are no
                    -- longer looking at.
                    if ctx.frontmostApp() ~= b.name then return end
                    if url and url ~= st.lastActive[b.name] then
                        st.lastActive[b.name] = url
                        stamp(b.name, url)
                    end
                end)
            end
        end
    end)
    ctx.log("started")

    return st
end

---@param ctx Ctx
local function with(ctx)
    return ctx.perEnable(jumperFor)
end

return {
    api         = 1,
    id          = "tab_switcher",

    options = {},

    ---@param ctx Ctx
    start = function(ctx) with(ctx) end,

    actions = {
        { id = "open", label = "Switch to a tab", icon = "rectangle.stack",
          description = "Tap to flick back to the previous tab. Hold to see the "
              .. "list: press again to cycle (⇧Tab steps back), release to jump. "
              .. "Type while holding to search -- the panel then stays open until Enter.",
          defaultTrigger = { type = "hotkey", mods = { "ctrl", "alt" }, key = "tab" },
          mnemonic = "⌃⌥Tab — the window-switch keys + ⌃, for tabs",
          ---@param ctx Ctx
          run = function(ctx) with(ctx).open("open") end },
    },
}
