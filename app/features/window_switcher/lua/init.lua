-- features/window_switcher
--
-- Alt-Tab replacement: searchable window switcher ordered by focus recency
-- (ported from the author's prior Hammerspoon config). Invoke once to
-- open; invoke again while open to cycle forward; release the cycle modifier
-- to pick -- always, even on a quick tap (see platform.cyclingChooser); only
-- typing keeps the panel open. Backward is shift+tab / option+arrows, handled
-- by the chooser panel itself (ChooserPanel's key monitor), so it works
-- whatever key the trigger is bound to. There is deliberately NO "cycle backward" action
-- (dropped 2026-07-20): on open it duplicated this action exactly (the open
-- branch never read the direction), and its default ⌥` grabbed the option+`
-- dead key (grave accents) system-wide. Window rows carry the screen name on
-- multi-display setups.
--
-- Deliberately NOT ported from the donor: browser favicon composites and
-- URL-domain subtext -- tab-level switching is tab_switcher's job now.

-- Release-to-pick watches the modifier of the hotkey that fired this action
-- (shared with tab_switcher; nil when fired without a hotkey -> pick on Enter).
local cycleModifier = require("platform.hotkeys").cycleModifier
local modGlyphs = require("platform.hotkeys").modGlyphs
-- Shared release-to-pick mechanics (also drives tab_switcher).
local cyclingChooser = require("platform.cyclingChooser")

-- 1-based index of the screen whose VISIBLE frame contains point (cx, cy), or
-- nil (a minimized / off-screen window can map to none). `screens` are
-- ctx.screen.frames() rows in index order, so the array position IS the index.
local function screenIndexAt(screens, cx, cy)
    for i, s in ipairs(screens) do
        if cx >= s.x and cx < s.x + s.w and cy >= s.y and cy < s.y + s.h then
            return i
        end
    end
    return nil
end

-- Cross-screen arrival cue: when the picked window lives on a DIFFERENT display
-- than the one that currently has focus, pulse an accent border (grown from an
-- inset -> the full screen) around the destination screen so the eye knows
-- where to look before the window fronts. Multi-display only. Reuses the
-- outline overlay -- the same primitive as Window Fan's rings -- so it floats
-- above every app's windows and needs no z-reordering; afterSeconds tears it
-- down. The handles live on `st` so a rapid second pick replaces the prior
-- pulse instead of leaking a second overlay.
---@param ctx Ctx
local function pulseScreen(ctx, st, frame)
    if st.screenGlow then st.screenGlow.stop() end
    if st.glowTimer then st.glowTimer.stop() end
    local o = ctx.outline("hero")          -- bold, system-accent border
    o.setFilled(true)                      -- + a soft tint that reads as a flash
    local inset = 48
    o.setFrame({ x = frame.x + inset, y = frame.y + inset,
                 w = frame.w - 2 * inset, h = frame.h - 2 * inset })
    o.animateFrame(frame, 0.16)            -- grow to the screen edge == a pulse
    st.screenGlow = o
    st.glowTimer = ctx.afterSeconds(0.5, function()
        if st.screenGlow then st.screenGlow.stop(); st.screenGlow = nil end
        st.glowTimer = nil
    end)
    ctx.log("cross-screen switch -- pulsed destination screen "
        .. tostring(frame.index) .. " (" .. tostring(frame.name) .. ")")
end

-- Per-enable state, memoized on the ctx: start() and every action fire share it.
-- `lastUse` maps a window's stable CGWindowID to the sequence number of its last
-- focus -- one integer per window focused since enable, gone with the ctx.
---@param ctx Ctx
local function state(ctx)
    return ctx.perEnable(function()
        return { chooser = nil, altTimer = nil, lastUse = {}, seq = 0, focusSettle = nil }
    end)
end

-- Record that the window focused right now is the most recently used one.
---@param ctx Ctx
local function stamp(ctx, st)
    local wid = ctx.window.focusedWid()
    if wid and wid ~= 0 then
        st.seq = st.seq + 1
        st.lastUse[wid] = st.seq
    end
end

-- Focus recency, the order the list is shown in. ctx.window.list() is the OS's
-- front-to-back STACKING order, and that is not recency: activating an app
-- (⌘Tab, the Dock) lifts ALL of its windows in one block, so a stacking-ordered
-- list clumps each app's windows together. Most recently focused first; windows
-- not focused since enable follow, in stacking order. table.sort is not stable,
-- so the stacking position is the explicit tie-break.
local function byRecency(windows, lastUse)
    local sorted, pos = {}, {}
    for i, w in ipairs(windows) do sorted[i] = w; pos[w] = i end
    table.sort(sorted, function(a, b)
        local ua, ub = lastUse[a.wid] or 0, lastUse[b.wid] or 0
        if ua ~= ub then return ua > ub end
        return pos[a] < pos[b]
    end)
    return sorted
end

-- The history behind byRecency: an app activation and a within-app focus move
-- (⌘`) are separate events, and only both together see every switch. Each
-- stamps now AND once more after a short settle: a cross-app activation can fire
-- before the new app's focused window resolves (focusedWid reads 0, or briefly
-- the OLD app's window), and the activation is the only signal that switch
-- sends -- without the re-read the window just switched to is never stamped
-- (window_fan's syncFocus cures the same race the same way).
---@param ctx Ctx
local function start(ctx)
    local st = state(ctx)
    local function onFocus()
        stamp(ctx, st)
        if st.focusSettle then st.focusSettle.stop() end
        st.focusSettle = ctx.afterSeconds(0.12, function()
            st.focusSettle = nil
            stamp(ctx, st)
        end)
    end
    ctx.onAppActivated(onFocus)
    ctx.window.onFocusChanged(onFocus)
    stamp(ctx, st)
end

---@param ctx Ctx
local function jump(ctx)
    local st = state(ctx)
    -- Sample the modifier FIRST, before any slow work (building the panel on the
    -- first fire, the AX listing): a quick tap can be over by the time that work
    -- returns, and it must still switch (cyclingChooser's model -- release
    -- always commits). `mod` comes from the BOUND trigger, so a menubar fire has
    -- one too; only the held sample tells the two apart.
    local mod = cycleModifier(ctx.actionTrigger("main"))
    local heldAtFire = mod ~= nil and ctx.isModifierHeld(mod)

    if not st.chooser then
        st.chooser = ctx.chooser {
            searchSubText = true,
            onHide = function() cyclingChooser.stop(st) end,
            onSelect = function(choice)
                cyclingChooser.stop(st)
                if not choice then return end
                -- Highlight the destination display first when it is NOT the one
                -- the focused window is already on (multi-display only).
                if st.screens and #st.screens > 1 and st.sourceScreen
                    and choice.screenIndex and choice.screenIndex ~= st.sourceScreen then
                    pulseScreen(ctx, st, st.screens[choice.screenIndex])
                end
                ctx.window.focus(choice.id)
            end,
        }
    end

    if st.chooser.isVisible() then
        -- Repeat invocation while open: cycle forward (backward is the
        -- panel's own shift+tab / option+arrows); the panel wraps against
        -- the visible rows.
        st.chooser.step(1)
        -- Gate on the modifier being down at fire (parity with tab_switcher's
        -- armAutoJump): a menubar re-invoke with nothing held must wait for
        -- Enter, not insta-pick the stepped row on the next poll tick.
        if heldAtFire then
            cyclingChooser.armRelease(ctx, st.chooser, st, mod)
        end
        -- The hint states what a release does NOW -- armed by this press or by
        -- the open -- so a menubar re-invoke is never told to release a key.
        st.chooser.setPlaceholder((st.altTimer and mod)
            and ctx.t("chooser.release", "Release %s to switch · type to filter · ⇧⇥ back", modGlyphs({ mod }))
            or ctx.t("chooser.pressEnter", "Press Enter to switch"))
    else
        local windows = ctx.window.list()
        if #windows == 0 then
            if not ctx.axTrusted() then
                -- Accessibility onboarding: fire the system prompt and
                -- explain; the user re-triggers once granted.
                ctx.axPrompt()
                ctx.alert(ctx.t("alert.axRequired",
                    "Window Jump needs the Accessibility permission -- enable %s under System Settings > Privacy & Security > Accessibility, then try again", ctx.appName))
            else
                ctx.alert(ctx.t("alert.noWindows", "No windows to switch between"))
            end
            return
        end
        -- Second line = tab count (browser windows only -- native reports
        -- w.tabCount just for them) and/or the display the window is on (ONLY on
        -- multi-display setups: native reports w.screenName only then). Either
        -- may be absent; when both are nil the subText collapses the row back to
        -- one line. The app name is dropped on purpose -- the leading icon
        -- already identifies the app.
        -- Screen geometry for the cross-screen arrival cue (multi-display only).
        -- Source = the screen the currently-focused window is on; windows[1] is
        -- the front (z-ordered) window, i.e. the one that has focus right now.
        local screens = ctx.screen.frames()
        st.screens = screens
        st.sourceScreen = (#screens > 1 and windows[1])
            and screenIndexAt(screens, windows[1].x + windows[1].w / 2,
                              windows[1].y + windows[1].h / 2)
            or nil

        -- Stamp the focused window first: a missed focus event must not cost
        -- row 1, which the preselect below assumes is the current window.
        stamp(ctx, st)
        windows = byRecency(windows, st.lastUse)
        local known = 0
        for _, w in ipairs(windows) do
            if st.lastUse[w.wid] then known = known + 1 end
        end
        ctx.log("opened: " .. #windows .. " windows, " .. known
            .. " by focus history, the rest by stacking order")

        local choices = {}
        for _, w in ipairs(windows) do
            local parts = {}
            -- `> 0` guards the seam: 0 is truthy in Lua, so a future native
            -- change that emitted 0 would otherwise render "0 tabs".
            if w.tabCount and w.tabCount > 0 then
                parts[#parts + 1] = ctx.plural("chooser.tabs", w.tabCount,
                    { one = "%d tab", other = "%d tabs" }, w.tabCount)
            end
            if w.screenName then parts[#parts + 1] = w.screenName end
            choices[#choices + 1] = {
                text = w.title,
                subText = parts[1] and table.concat(parts, " · ") or nil,
                image = w.icon or ctx.appIcon(w.bundleID),
                id = w.id,
                screenIndex = (#screens > 1)
                    and screenIndexAt(screens, w.x + w.w / 2, w.y + w.h / 2) or nil,
            }
        end
        local count = #choices
        st.chooser.setTitle(ctx.t("chooser.title", "Switch Window"), "macwindow.on.rectangle",
            ctx.plural("chooser.count", count,
                { one = "%d window", other = "%d windows" }, count))
        st.chooser.setPlaceholder(ctx.t("chooser.search", "Search windows"))
        st.chooser.setChoices(choices)
        st.chooser.setQuery(nil)
        st.chooser.show()
        -- Row 1 is the currently-focused window; preselect the previous one.
        if #choices >= 2 then st.chooser.setSelectedRow(2) end
        -- Release-to-pick (parity with tab_switcher): fired with the trigger's
        -- modifier down, a release -- tap or hold -- switches to the selected
        -- row, so ⌥Tab alone flicks to the previous window. Typing keeps the
        -- panel open. A fire with no modifier down (menubar / chord) waits
        -- for Enter.
        ctx.log("open: release-to-pick " .. (heldAtFire and ("armed (" .. mod .. " down at fire)")
            or mod and ("off (" .. mod .. " up at fire)")
            or "off (trigger has no cycle modifier)"))
        if heldAtFire then
            st.chooser.setPlaceholder(
                ctx.t("chooser.release", "Release %s to switch · type to filter · ⇧⇥ back", modGlyphs({ mod })))
            cyclingChooser.armRelease(ctx, st.chooser, st, mod)
        end
    end
end

return {
    api         = 1,
    id          = "window_switcher",

    options = {},
    start = start,

    actions = {
        -- id "main" keeps pre-multi-action stored trigger keys valid.
        { id = "main", label = "Switch to a window", icon = "macwindow.on.rectangle",
          description = "Tap to flick back to the previous window. Hold to see the "
              .. "list: press again to cycle (⇧Tab steps back), release to switch. "
              .. "Type while holding to search -- the panel then stays open until Enter.",
          defaultTrigger = { type = "hotkey", mods = { "alt" }, key = "tab" },
          mnemonic = "⌥Tab — mirrors ⌘Tab, but for windows",
          run = jump },
    },
}
