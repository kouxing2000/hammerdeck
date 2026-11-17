-- test/cases/tab_switcher.lua -- cross-browser tab switcher (MRU-first ordering,
-- favicon resolution, modifier-release auto-jump, pruning, cycling).
--
-- Migrated from run.lua T26 (RUN_LUA_SPLIT_SPEC Phase 2). Hermetic: registers its
-- own feature and seeds its own MRU file / running apps / browser tabs; freshWorld()
-- before + handle tripwire after keep it isolated.

return {
    id = "tab_switcher",
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry
        local jsonlib = require("platform.json")

        -- the new encoder round-trips what the feature persists
        local encT = jsonlib.encode({ b = { ["https://x.y/z?a=1"] = 123 }, n = 1.5, s = 'q"q' })
        local decT = jsonlib.decode(encT)
        ok(decT.b["https://x.y/z?a=1"] == 123 and decT.n == 1.5 and decT.s == 'q"q',
            "json.encode round-trips nested tables, floats, and quotes")
        ok(jsonlib.encode({ 1, 2, 3 }) == "[1,2,3]", "arrays encode as arrays")
        ok(jsonlib.encode(function() end) == nil, "unencodable values return nil, not a throw")

        registry.register(require("features.tab_switcher"))

        local mruPath = "/fake/data/tab_switcher/mru.json"
        local nowT = fake.now()
        fake.files[mruPath] = jsonlib.encode({
            ["Google Chrome"] = {
                ["https://github.com/x"] = nowT - 60,             -- fresh: sorts first
                ["https://dead.example/old"] = nowT - 40 * 86400, -- stale: pruned
            },
            ["Safari"] = {
                ["https://apple.com/"] = nowT - 3600,
                ["favorites://"] = nowT - 60,   -- pre-guard junk: cleaned on load
            },
        })
        fake.runningApps["Google Chrome"] = true
        fake.runningApps["Safari"] = true
        fake.chromeFavicons["github.com"] = true   -- Chrome's icon DB knows github
        fake.browserTabsByApp = {
            ["Google Chrome"] = {
                { title = "Docs", url = "https://docs.example/d", winId = 1, tabIndex = 1, id = 101, visible = true },
                { title = "GitHub", url = "https://github.com/x", winId = 1, tabIndex = 2, id = 102, visible = true },
                { title = "Shortcut App", url = "https://app.example/", winId = 7, tabIndex = 1, id = 103, visible = false },
            },
            ["Safari"] = {   -- Safari tabs have no stable id (0) -> url + winId resolution
                { title = "Apple", url = "https://apple.com/", winId = 9, tabIndex = 1, id = 0, visible = true },
            },
        }

        registry.setEnabled("tab_switcher", true)

        fake.frontmost = "Google Chrome"   -- browsing in Chrome: row 1 (GitHub) is on screen
        fake.modifiers.alt = true
        fake.pressHotkey("tab", { "ctrl", "alt" })
        local tch = fake.visibleChooser()
        ok(tch ~= nil, "tab chooser opened")
        ok(#tch.choices == 3, "visible tabs listed; invisible shortcut-app window skipped")
        ok(tch.choices[1].text == "GitHub", "freshest MRU stamp sorts first")
        ok(tch.choices[2].text == "[Safari] Apple", "Safari tabs are prefixed and ranked by stamp")
        ok(tch.choices[1].image == "file:/tmp/hammerdeck-fake-cache/favicons/github.com.png",
            "a Chrome-DB icon shows as soon as extraction lands (show-time resolution)")
        ok(tch.choices[3].image == "icon:com.google.Chrome",
            "no cached favicon -> the browser's app icon")
        ok(tch.selectedRow == 2, "the previous tab is preselected")
        ok(#fake.extractedBatches >= 1 and #fake.extractedBatches[1].domains >= 2,
            "missing favicons go to Chrome's icon DB first")
        local dlSeen = {}
        for _, d in ipairs(fake.downloads) do dlSeen[d.path] = d.url end
        ok(dlSeen["/tmp/hammerdeck-fake-cache/favicons/docs.example.png"]
                == "https://docs.example/favicon.ico",
            "domains Chrome doesn't know fall back to the site's own /favicon.ico")
        ok(dlSeen["/tmp/hammerdeck-fake-cache/favicons/github.com.png"] == nil,
            "extracted domains are not re-downloaded")

        -- release the modifier: the armed auto-jump picks the selected row
        fake.fireTimers("every", 0.1)                  -- held: panel stays up
        ok(#fake.tabJumps == 0, "while the modifier is held the tab panel stays up")
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)
        ok(fake.tabJumps[#fake.tabJumps].app == "Safari" and fake.tabJumps[#fake.tabJumps].winId == 9,
            "releasing the modifier jumps to the selected tab")
        ok(fake.files[mruPath]:find("apple.com", 1, true) ~= nil
            and fake.files[mruPath]:find("dead.example", 1, true) == nil
            and fake.files[mruPath]:find("favorites://", 1, true) == nil,
            "the landed tab is stamped; 30-day-old and non-web entries were pruned")

        -- the extracted favicon upgrades the row on the next open (show-time icon
        -- re-resolution -- no relist needed)
        fake.frontmost = "Google Chrome"
        fake.activeUrls["Google Chrome"] = "https://news.example/today"
        fake.fireTimers("every", 3)   -- the MRU poll stamps + marks dirty
        ok(fake.files[mruPath]:find("news.example", 1, true) ~= nil,
            "the 3s poll stamps the active browser url")
        fake.activeUrls["Google Chrome"] = "chrome://extensions/"
        fake.fireTimers("every", 3)
        ok(fake.files[mruPath]:find("chrome://", 1, true) == nil,
            "a non-web url (chrome://, favorites://) is never stamped")
        fake.activeUrls["Google Chrome"] = "http://localhost:3000/app"
        fake.fireTimers("every", 3)
        ok(fake.files[mruPath]:find("localhost:3000", 1, true) ~= nil,
            "the scheme guard keeps localhost dev tabs rankable (unlike getDomain)")

        -- The active-url read is ASYNC and out-of-process (the sync form blocked the
        -- main thread ~1s per call), and the poll fires every 3s while a read may live
        -- far longer. Unserialized that piles up subprocesses AND lets answers land out
        -- of order, so an older url wins the `~= lastActive` test and is stamped with a
        -- FRESH timestamp -- inverting the MRU ranking the poll exists to maintain.
        -- One read per browser at a time is what makes that impossible.
        do
            fake.deferAsync = true
            fake.activeUrls["Google Chrome"] = "https://slowpoll.example/one"
            fake.fireTimers("every", 3)
            fake.fireTimers("every", 3)
            fake.fireTimers("every", 3)
            ok(#fake.pendingAsync == 1,
                "overlapping MRU polls keep ONE active-url read in flight, not one per tick")

            fake.deliverAsync()
            fake.deferAsync = false
            ok(fake.files[mruPath]:find("slowpoll.example", 1, true) ~= nil,
                "the in-flight read still lands and stamps once delivered")
            -- ... and the guard released, so polling resumes.
            fake.activeUrls["Google Chrome"] = "https://after.example/two"
            fake.fireTimers("every", 3)
            ok(fake.files[mruPath]:find("after.example", 1, true) ~= nil,
                "the in-flight flag is cleared on delivery -- the next poll reads again")
        end
        fake.modifiers.alt = true
        fake.pressHotkey("tab", { "ctrl", "alt" })
        tch = fake.visibleChooser()
        ok(tch.choices[1].text == "[Safari] Apple",
            "the jumped-to tab now ranks first (stamped at jump time)")
        local ghChoice
        for _, c in ipairs(tch.choices) do if c.text == "GitHub" then ghChoice = c end end
        ok(ghChoice and ghChoice.image == "file:/tmp/hammerdeck-fake-cache/favicons/github.com.png",
            "a cached favicon replaces the app icon after refresh")

        -- cycling: a second invocation advances the row; wrap works
        local rowBefore = tch.selectedRow
        fake.pressHotkey("tab", { "ctrl", "alt" })
        ok(tch.selectedRow == rowBefore + 1, "repeat invocation cycles forward")
        tch.userStep(-1)                               -- shift+tab in the panel
        ok(tch.selectedRow == rowBefore, "shift+tab steps back")

        -- a drifted/closed tab alerts and triggers a relist
        fake.jumpUrlOverride = false
        tch.userSelect(1)
        ok(fake.alerts[#fake.alerts]:match("moved") ~= nil, "a vanished tab alerts to retry")
        fake.jumpUrlOverride = nil
        fake.modifiers.alt = false

        -- A tap lands on the tab you left. Row 1 (Safari's Apple, the newest
        -- stamp) is on screen only while Safari is in front; from a non-browser
        -- app, or from the other browser, row 1 IS the tab you left, so the tap
        -- lands there and not on the tab before it.
        for _, front in ipairs({ "Finder", "Google Chrome" }) do
            fake.frontmost = front
            fake.modifiers.alt = true
            fake.pressHotkey("tab", { "ctrl", "alt" })
            local fch = fake.visibleChooser()
            ok(fch and fch.choices[1].text == "[Safari] Apple" and fch.selectedRow == 1,
                "with " .. front .. " in front the tap preselects row 1, the tab you left")
            fake.modifiers.alt = false
            fake.fireTimers("every", 0.1)
            local j = fake.tabJumps[#fake.tabJumps]
            ok(j.app == "Safari" and j.winId == 9,
                "with " .. front .. " in front releasing jumps back to the tab you left")
        end

        -- a fire with NO modifier down (menubar) never arms: the panel waits for
        -- Enter. cycleMod is still "alt" here -- it comes from the BOUND trigger --
        -- so only the fire-time held sample tells this apart from a tap.
        local menuBefore = #fake.tabJumps
        fake.modifiers.alt = false
        fake.pressHotkey("tab", { "ctrl", "alt" })
        fake.fireTimers("every", 0.1)
        local mch = fake.visibleChooser()
        ok(mch ~= nil and #fake.tabJumps == menuBefore,
            "a fire with no modifier down waits for Enter")
        if mch then mch.userSelect(2) end

        -- a tap that ENDS while the first (cold) tab list is still loading must
        -- NOT jump when the list finally lands: that can be seconds later (a
        -- first-use Automation prompt) onto a row nobody saw, so the cold path
        -- re-checks the modifier and the panel waits for Enter.
        registry.setEnabled("tab_switcher", false)
        registry.setEnabled("tab_switcher", true)      -- fresh enable: no cached list
        local jumpsBefore = #fake.tabJumps
        fake.deferAsync = true
        fake.modifiers.alt = true
        fake.pressHotkey("tab", { "ctrl", "alt" })    -- cold open: relist in flight
        fake.modifiers.alt = false                    -- tap over before tabs arrive
        while fake.deliverAsync() > 0 do end
        fake.deferAsync = false
        fake.fireTimers("every", 0.1)
        local cch = fake.visibleChooser()
        ok(cch ~= nil and #fake.tabJumps == jumpsBefore,
            "a tap released while tabs are still loading waits for Enter, no late jump")
        if cch then cch.userSelect(2) end
        ok(#fake.tabJumps == jumpsBefore + 1, "Enter then jumps from the cold-loaded panel")

        -- Chrome (GitHub) -> Safari (Apple) -> back to the SAME Chrome tab: the
        -- return restamps GitHub, so from Finder a tap goes back to GitHub, not
        -- to the Safari tab visited in between.
        fake.activeUrls["Google Chrome"] = "https://github.com/x"
        fake.activeUrls["Safari"] = "https://apple.com/"
        for _, front in ipairs({ "Google Chrome", "Safari", "Google Chrome" }) do
            fake.clockOffset = fake.clockOffset + 10
            fake.frontmost = front
            fake.fireTimers("every", 3)
        end
        fake.frontmost = "Finder"
        fake.modifiers.alt = true
        fake.pressHotkey("tab", { "ctrl", "alt" })
        local rch = fake.visibleChooser()
        ok(rch and rch.choices[rch.selectedRow].text == "GitHub",
            "returning to a browser's same tab restamps it, so it outranks the other browser's")
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)

        registry.setEnabled("tab_switcher", false)
        ok(registry.liveHandleCount() == 0 and fake.liveHandles == 0, "clean after tab_switcher test")
    end,
}
