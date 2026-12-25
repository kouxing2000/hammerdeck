-- test/cases/window_switcher.lua -- window_switcher (list windows, preselect the
-- previous, cycle on repeat, backward-wrap, rich subtext) AND its no-windows
-- onboarding (the Accessibility grant prompt vs a plain "No windows" message).
--
-- Migrated from run.lua T3 + T21 (RUN_LUA_SPLIT_SPEC Phase 2). Both were
-- window_switcher behavior that leaned on T1's all-manifests registration; the case
-- registers its own copy. The two blocks keep their own enable/disable cycles
-- verbatim (so the disable-frees-handles assertions survive); freshWorld() + the
-- handle tripwire keep the whole case isolated.

return {
    id = "window_switcher",
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry
        registry.register(require("features.window_switcher"))

        -- happy path: open, list, preselect, cycle, pick.
        fake.windows = {
            { id = 11, title = "Current Window",  appName = "AppA", bundleID = "com.a" },
            { id = 22, title = "Previous Window", appName = "AppB", bundleID = "com.b" },
            { id = 33, title = "Older Window",    appName = "AppC", bundleID = "com.c" },
        }
        registry.setEnabled("window_switcher", true)
        fake.pressHotkey("tab")
        local ch = fake.visibleChooser()
        ok(ch ~= nil, "window_switcher opened a chooser")
        ok(#ch.choices == 3, "chooser lists all windows")
        ok(ch.selectedRow == 2, "chooser preselects the previous window")
        ok(ch.choices[1].image == "icon:com.a", "choices carry app icons")
        ok(ch.title == "Switch Window" and ch.titleSymbol == "macwindow.on.rectangle"
            and ch.titleBadge == "3 windows",
            "header carries title, glyph symbol, and live count badge")
        ch.userSelect(2)
        ok(fake.focused[#fake.focused] == 22, "selecting focuses the chosen window")

        -- a fire with NO modifier down (menubar / chord) never arms: the panel
        -- waits for Enter however many ticks pass.
        fake.modifiers.alt = false
        local enterBefore = #fake.focused
        fake.pressHotkey("tab")
        fake.fireTimers("every", 0.1)
        ch = fake.visibleChooser()
        ok(ch ~= nil and #fake.focused == enterBefore,
            "a fire with no modifier down waits for Enter")
        ch.userSelect(2)

        -- hold-release: open with the modifier held, look, release with nothing
        -- typed -- row 2 (the previous window) is picked with no second cycle
        -- and no Enter (parity with tab_switcher).
        local flickBefore = #fake.focused
        fake.modifiers.alt = true
        fake.pressHotkey("tab")                        -- open armed (alt held)
        fake.fireTimers("every", 0.1)                  -- held: panel stays up
        ok(#fake.focused == flickBefore and fake.visibleChooser() ~= nil,
            "while the modifier is held the panel stays up")
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)                  -- modifier poll sees release
        ok(#fake.focused == flickBefore + 1 and fake.focused[#fake.focused] == 22,
            "open-hold-release flicks to the previous window")

        -- quick TAP: released before the first poll tick -- it switches exactly
        -- as a hold does (release always commits; only typing keeps the panel).
        local tapBefore = #fake.focused
        fake.modifiers.alt = true
        fake.pressHotkey("tab")                        -- open armed (alt held)
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)                  -- tick 1
        ok(#fake.focused == tapBefore + 1 and fake.focused[#fake.focused] == 22,
            "a quick tap flicks to the previous window, same as a hold")

        -- a tap that ENDS while the windows are still being listed (AX is slow)
        -- must switch too: the modifier is sampled at fire time, not after the
        -- listing, or this tap would read as "never held" and strand the panel.
        local realList = fake.adapter.listWindows
        fake.adapter.listWindows = function()
            fake.modifiers.alt = false                 -- released mid-listing
            return realList()
        end
        local midBefore = #fake.focused
        fake.modifiers.alt = true
        fake.pressHotkey("tab")
        fake.adapter.listWindows = realList
        fake.fireTimers("every", 0.1)
        ok(#fake.focused == midBefore + 1 and fake.focused[#fake.focused] == 22,
            "a tap released during the window listing still flicks to the previous window")

        -- the same on the FIRST fire after enable, which builds the panel before
        -- anything else: the sample must precede that build too.
        registry.setEnabled("window_switcher", false)
        registry.setEnabled("window_switcher", true)   -- fresh enable: no panel yet
        local realChooser = fake.adapter.chooser
        fake.adapter.chooser = function(...)
            fake.modifiers.alt = false                 -- released while the panel builds
            return realChooser(...)
        end
        local firstBefore = #fake.focused
        fake.modifiers.alt = true
        fake.pressHotkey("tab")
        fake.adapter.chooser = realChooser
        fake.fireTimers("every", 0.1)
        ok(#fake.focused == firstBefore + 1 and fake.focused[#fake.focused] == 22,
            "a tap released while the first panel builds still flicks to the previous window")

        -- repeat-invocation cycling, release modifier to pick (the cycle arm is
        -- gated on the modifier being held, so the test holds it as a user would)
        fake.modifiers.alt = true
        fake.pressHotkey("tab")                        -- reopen (row 2)
        fake.pressHotkey("tab")                        -- cycle -> row 3
        ch = fake.visibleChooser()
        ok(ch.selectedRow == 3, "second invoke cycles the selection")
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)                  -- modifier poll sees release
        ok(fake.focused[#fake.focused] == 33, "releasing the modifier picks the row")

        -- backward turn-around: shift+tab / option+arrows land in the panel's
        -- own step (userStep models the key monitor); wraps at the top, and
        -- release-to-pick (armed by the forward cycle) still fires after it.
        fake.modifiers.alt = true
        fake.pressHotkey("tab")                        -- reopen (row 2)
        fake.pressHotkey("tab")                        -- cycle -> row 3 (arms release)
        ch = fake.visibleChooser()
        ch.userStep(-1)                                -- shift+tab -> row 2
        ok(ch.selectedRow == 2, "shift+tab steps the selection back")
        ch.userStep(-1); ch.userStep(-1)               -- past the top -> wrap
        ok(ch.selectedRow == 3, "backward stepping wraps to the bottom")
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)
        ok(fake.focused[#fake.focused] == 33, "release still picks after stepping back")

        -- stepping against a FILTERED list: the panel owns the wrap (chooser.step
        -- moves over the VISIBLE rows). The old Lua-side wrap passed the FULL
        -- choice count to setSelectedRow -- which rejects rows beyond the
        -- filtered list -- so backward wrap jammed at row 1 the moment a query
        -- narrowed the list. Repro was: open, type a query, step back at the top.
        fake.windows = {
            { id = 44, title = "Alpha",    appName = "AppA", bundleID = "com.a" },
            { id = 55, title = "Beta One", appName = "AppB", bundleID = "com.b" },
            { id = 66, title = "Beta Two", appName = "AppC", bundleID = "com.c" },
        }
        fake.modifiers.alt = true
        fake.pressHotkey("tab")                        -- open (row 2, armed: alt held)
        ch = fake.visibleChooser()
        ch.userType("beta")                            -- narrows 3 rows -> the two Betas
        ok(ch.selectedRow == 1, "typing a query reselects the first visible row")
        ch.userStep(-1)                                -- shift+tab from the top
        ok(ch.selectedRow == 2, "backward wrap stays within the FILTERED rows")
        fake.pressHotkey("tab")                        -- forward from the bottom
        ok(ch.selectedRow == 1, "forward wrap stays within the filtered rows")
        -- typing DISARMED release-to-pick: the user let go of the modifier to
        -- keep typing the filter, so the release must NOT commit a pick.
        local focusedBefore = #fake.focused
        fake.modifiers.alt = false
        fake.fireTimers("every", 0.1)
        ok(#fake.focused == focusedBefore and ch.visible,
            "typing disarms release-to-pick: releasing the modifier no longer commits")
        ch.userSelect(1)
        ok(fake.focused[#fake.focused] == 55, "Enter then picks the FILTERED row's choice")

        -- subtext = browser tab count and/or screen name (app name dropped -- the icon
        -- carries it); screen name only when the display is reported (native reports it
        -- only on multi-display), tab count only for browser windows (native reports it
        -- only for them). Either may be absent; both nil collapses the row to one line.
        fake.windows = {
            { id = 11, title = "W1", appName = "AppA", bundleID = "com.a", screenName = "Studio Display", tabCount = 12 },
            { id = 22, title = "W2", appName = "AppB", bundleID = "com.b", tabCount = 1 },
            { id = 33, title = "W3", appName = "AppC", bundleID = "com.c", screenName = "Studio Display" },
            { id = 44, title = "W4", appName = "AppD", bundleID = "com.d" },
        }
        fake.modifiers.alt = true
        fake.pressHotkey("tab")
        ch = fake.visibleChooser()
        ok(ch.choices[1].subText == "12 tabs · Studio Display",
            "tab count and screen name join in the subtext when both reported")
        ok(ch.choices[2].subText == "1 tab",
            "tab count alone is the subtext (singular pluralization), no screen name")
        ok(ch.choices[3].subText == "Studio Display",
            "screen name alone is the subtext when there is no tab count")
        ok(ch.choices[4].subText == nil,
            "no tab count and no screen name collapses the row to one line")
        ch.userSelect(1)
        fake.modifiers.alt = false

        registry.setEnabled("window_switcher", false)
        ok(registry.liveHandleCount() == 0, "window_switcher disable left no live handles")

        -- focus RECENCY, not stacking order. The user worked in A2, then B1, then
        -- ⌘Tabbed back to AppA landing on A1 -- which lifts BOTH AppA windows, so
        -- the OS stacking order (the listing) reads A1, C1, A2, B1 with AppA
        -- clumped. The previous window is B1, not A2. C1 was never focused since
        -- enable, so it trails every focused window despite sitting high in the
        -- stack; U (wid unresolved) can never be stamped and trails too.
        registry.setEnabled("window_switcher", true)
        fake.windows = {
            { id = 1, wid = 101, title = "A1", appName = "AppA", bundleID = "com.a" },
            { id = 4, wid = 104, title = "C1", appName = "AppC", bundleID = "com.c" },
            { id = 2, wid = 102, title = "A2", appName = "AppA", bundleID = "com.a" },
            { id = 5, wid = 0,   title = "U",  appName = "AppD", bundleID = "com.d" },
            { id = 3, wid = 103, title = "B1", appName = "AppB", bundleID = "com.b" },
        }
        fake.focusedWid = 102; fake.focusWindowChanged()        -- ⌘` inside AppA
        fake.focusedWid = 103; fake.activateApp("AppB", "com.b")
        fake.focusedWid = 101; fake.activateApp("AppA", "com.a")
        fake.pressHotkey("tab")
        ch = fake.visibleChooser()
        local order = {}
        for i, c in ipairs(ch.choices) do order[i] = c.text end
        ok(table.concat(order, ",") == "A1,B1,A2,C1,U",
            "rows run most recently focused first, never-focused after in stacking order (got "
            .. table.concat(order, ",") .. ")")
        ch.userSelect(2)
        ok(fake.focused[#fake.focused] == 3, "the preselected previous window is B1, not A2")

        -- a focus move no event reported is still row 1: opening stamps it.
        fake.focusedWid = 104
        fake.pressHotkey("tab")
        ch = fake.visibleChooser()
        ok(ch.choices[1].text == "C1" and ch.choices[2].text == "A1",
            "the window focused at open leads even without a focus event")
        ch.userSelect(1)

        -- the activation race: ⌘Tab to AppB fires before AppB's focused window
        -- resolves (focusedWid reads 0), and the activation is the only event that
        -- switch sends. The settle re-read must still stamp B1, so after ⌘Tabbing
        -- back to A1 the previous window is B1 -- not C1, focused before B1.
        fake.focusedWid = 0;   fake.activateApp("AppB", "com.b")
        fake.focusedWid = 103; fake.fireTimers("after", 0.12)   -- AX settles
        fake.focusedWid = 101; fake.activateApp("AppA", "com.a")
        fake.pressHotkey("tab")
        ch = fake.visibleChooser()
        ok(ch.choices[2].text == "B1",
            "a switch whose focus resolved late is still recorded (row 2 = "
            .. tostring(ch.choices[2].text) .. ")")
        ch.userSelect(1)

        -- every focus change schedules a settle timer, so the handle count must stay
        -- flat across many of them WHILE enabled (the disable check below cannot see
        -- a pile-up: teardown clears it).
        fake.fireTimers("after", 0.12)
        local settled = registry.liveHandleCount()
        for _ = 1, 50 do fake.focusWindowChanged(); fake.fireTimers("after", 0.12) end
        ok(registry.liveHandleCount() == settled,
            "50 focus changes leave no handles behind (got " .. registry.liveHandleCount()
            .. ", expected " .. settled .. ")")
        fake.focusedWid = nil

        registry.setEnabled("window_switcher", false)
        ok(registry.liveHandleCount() == 0, "the focus-history watchers stop on disable")

        -- no-windows onboarding (was T21): untrusted fires the AX grant prompt +
        -- explains; trusted-but-empty says "No windows" plainly and does not re-prompt.
        registry.setEnabled("window_switcher", true)
        fake.windows = {}

        fake.axTrusted = false
        local alertsBefore, promptsBefore = #fake.alerts, fake.axPrompts
        fake.pressHotkey("tab")
        ok(fake.axPrompts == promptsBefore + 1, "untrusted empty list fires the AX prompt")
        ok(#fake.alerts == alertsBefore + 1 and fake.alerts[#fake.alerts]:match("Accessibility"),
            "the alert explains the Accessibility grant")
        ok(fake.visibleChooser() == nil, "no chooser opens without windows")

        -- trusted but genuinely no windows: plain message, no prompt
        fake.axTrusted = true
        fake.pressHotkey("tab")
        ok(fake.axPrompts == promptsBefore + 1, "trusted empty list does not re-prompt")
        ok(fake.alerts[#fake.alerts]:match("No windows"), "trusted empty list says so plainly")

        registry.setEnabled("window_switcher", false)
        ok(registry.liveHandleCount() == 0 and fake.liveHandles == 0, "clean after AX onboarding test")
    end,
}
