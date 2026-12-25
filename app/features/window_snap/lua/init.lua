-- features/window_snap
--
-- Arrange the focused window (ported from the author's prior Hammerspoon
-- config): snap to screen halves, toggle
-- maximize <-> centered 75%, throw to the next/previous screen with
-- proportional rescaling + the mouse pointer carried along, swap ALL
-- windows between the two displays, and spread an app's windows over every
-- display (side by side in place when there is only one).
--
-- MULTI-ACTION feature: each arrangement is its own independently rebindable
-- action (the donor's seven hotkeys). Fullscreen windows are taken out of
-- fullscreen first, and the arrangement applies once the window server has
-- caught up (settleThen); a window that stays fullscreen is left alone.
--
-- Needs the Accessibility permission (focused-window frame surface); without
-- it every action alerts the onboarding message.

local W = require("platform.windows")
local json = require("platform.json")

-- Leaving fullscreen: poll until the window server has finished (the exit runs
-- about 0.65s, measured on TextEdit), giving up after 3s. After a fullscreen
-- exit nothing applies before 0.5s either: the settle signal was measured on
-- TextEdit alone, and an app whose window-list entry matched its AX frame early
-- would otherwise be moved mid-exit at 0.1s.
local EXIT_POLL_SECONDS = 0.1
local EXIT_MIN_POLLS    = 5
local EXIT_MAX_POLLS    = 30
local TOGGLE_SCALE  = 0.75  -- the "smaller" size of the maximize toggle
-- Slack, in px, for "is this window already maximized". Exact equality is the
-- wrong test: an app that QUANTIZES the frame it accepts -- Terminal to character
-- cells, roughly 7px x 17px -- settles a few px short of the screen, so it never
-- reads as maximized and the toggle just re-maximizes it forever, never reaching
-- the 75% state. 24 clears any such quantum and stays far inside the 25% gap to
-- the other state, so the two remain unambiguous.
local MAX_SLACK     = 24

-- Build the helpers around a ctx once per enablement.
---@param ctx Ctx
local function arranger(ctx)
    local a = {}

    -- The focused window, or nil after alerting (the per-action guard).
    local function focused()
        return W.focusedOrAlert(ctx, "Window Arrange")
    end

    -- Whether `f` cannot take a frame yet. AX refuses a frame write to a
    -- fullscreen window, so without this the shortcut is silent. And a frame
    -- written while the window server still lags the AX frame strands the
    -- window: after a fullscreen exit, which AXFullScreen reports done at once
    -- while the animation runs on, a window moved to another display stays
    -- assigned to the old display's Space and neither display draws it.
    local function unsettled(f) return f.fullscreen or f.transitioning end

    local waiting = false   -- a settleThen wait is in flight
    -- Leave fullscreen if needed, then poll until the window has settled and run
    -- `apply` with that settled frame -- polled, not a fixed beat, since how long
    -- the exit runs is the app's business. A press during the wait is dropped:
    -- its own wait would apply a second frame when this one lands. A window
    -- still fullscreen at the end is NOT applied, which also ends the wait for
    -- an app that refuses the exit.
    local function settleThen(f, apply)
        if waiting then
            ctx.log("snap: still waiting for the window to settle -- press ignored")
            return
        end
        waiting = true
        ctx.log(string.format("snap: waiting to settle (fullscreen=%s, transitioning=%s)",
            tostring(f.fullscreen), tostring(f.transitioning)))
        local minPolls = f.fullscreen and EXIT_MIN_POLLS or 1
        if f.fullscreen then ctx.window.setFullscreen(false) end
        local polls = 0
        local function check()
            polls = polls + 1
            local g = ctx.window.frame()
            if (not g or unsettled(g) or polls < minPolls) and polls < EXIT_MAX_POLLS then
                ctx.afterSeconds(EXIT_POLL_SECONDS, check)
                return
            end
            waiting = false
            if not g then
                ctx.log("snap: no focused window when the wait ended -- nothing applied")
            elseif g.fullscreen then
                ctx.log(string.format(
                    "snap: still fullscreen after %d polls -- nothing applied", polls))
            elseif g.transitioning then
                ctx.log(string.format(
                    "snap: gave up waiting after %d polls -- applying anyway", polls))
                apply(g)
            else
                ctx.log(string.format("snap: settled after %d polls", polls))
                apply(g)
            end
        end
        ctx.afterSeconds(EXIT_POLL_SECONDS, check)
    end

    -- Each action below takes an optional `settled` frame: the one settleThen
    -- waited for, applied as-is. Without it the action reads the focused window
    -- and waits first when that window is unsettled.

    -- Snap to a screen-ratio rect: x/y position, w/h size (donor's
    -- positionWindow).
    function a.snap(xR, yR, wR, hR, settled)
        local f = settled or focused()
        if not f then return end
        if not settled and unsettled(f) then
            return settleThen(f, function(g) a.snap(xR, yR, wR, hR, g) end)
        end
        ctx.window.setFrame(W.rectFromRatios(f.screen, xR, yR, wR, hR))
    end

    -- Maximized (full width or height) -> centered 75%; else maximize.
    function a.toggleMax(settled)
        local f = settled or focused()
        if not f then return end
        if not settled and unsettled(f) then return settleThen(f, a.toggleMax) end
        local s = f.screen
        if f.w >= s.w - MAX_SLACK or f.h >= s.h - MAX_SLACK then
            local m = (1 - TOGGLE_SCALE) / 2
            ctx.window.setFrame(
                W.rectFromRatios(s, m, m, TOGGLE_SCALE, TOGGLE_SCALE))
        else
            ctx.window.setFrame(W.rectFromRatios(s, 0, 0, 1, 1))
        end
    end

    -- Move to the adjacent screen (by index), rescaling the frame with the
    -- shared least-distortion geometry (windows.moveToScreen). The pointer is
    -- carried over at the same relative spot and flashed.
    ---@param dir ScreenDir
    ---@param settled table|nil
    function a.moveScreen(dir, settled)
        local f = settled or focused()
        if not f then return end
        if not settled and unsettled(f) then
            return settleThen(f, function(g) a.moveScreen(dir, g) end)
        end
        local screens = ctx.screen.frames()
        if #screens < 2 then
            ctx.alert(ctx.t("alert.oneScreen", "Only one screen"))
            return
        end
        -- "next/prev" follow the PHYSICAL display arrangement (left-to-right),
        -- not NSScreen.screens' registration order (see windows.adjacentScreen).
        local s, t = f.screen, W.adjacentScreen(screens, f.screenIndex, dir)
        if not t then return end   -- unreachable (#screens >= 2); keeps types exact
        local nf = W.moveToScreen(f, s, t)

        -- Capture the pointer's spot INSIDE the window (as a ratio) BEFORE moving,
        -- then map it onto the NEW frame so the cursor tracks the WINDOW across the
        -- hop. Two fixes over the old carry: (1) window-relative, not the raw
        -- SCREEN offset -- moveToScreen rescales the window, so a screen offset
        -- drifted the pointer clean off it; (2) read BEFORE ctx.window.setFrame,
        -- which may ITSELF carry the pointer (the pointer_follows_window policy in
        -- window_ops) -- reading after compounded the two carries and flung the
        -- pointer away. Ratio clamped so a pointer outside the window lands on its
        -- edge, not off-screen.
        local m = ctx.mouse.position()
        local rx = (f.w > 0) and math.min(math.max((m.x - f.x) / f.w, 0), 1) or 0.5
        local ry = (f.h > 0) and math.min(math.max((m.y - f.y) / f.h, 0), 1) or 0.5

        ctx.window.setFrame(nf)   -- least-distortion rescale + clamp (windows.lua)
        ctx.mouse.setPosition(nf.x + rx * nf.w, nf.y + ry * nf.h)
        ctx.mouse.locate(2)
    end

    -- Swap EVERY window between two displays: all windows on one move to the
    -- other and vice versa, each rescaled with the same least-distortion geometry
    -- as the single-window throw (windows.moveToScreen). Distinct from moveScreen:
    -- it operates on the whole window LIST, not just the focused one.
    --
    -- Uses the batch placement primitive (ctx.window.setFrameFor) on purpose: it
    -- sets each frame WITHOUT raising or activating the window and WITHOUT moving
    -- the pointer -- a multi-window layout must never fight z-order or yank the
    -- cursor (the Z-order hard constraint; see CLAUDE.md -- window_deck and the
    -- rules-engine layout effect follow the same rule). Minimized/fullscreen
    -- windows, and windows on any OTHER display, are left untouched.
    local function swapBetween(frames, iA, iB)
        local A, B = frames[iA], frames[iB]
        -- Guard the indices against the CURRENT frames: the picker is async, so a
        -- display may have been unplugged/rearranged while it was open, leaving a
        -- picked index dangling. Abort rather than index a nil screen rect.
        if not A or not B then return end
        -- One snapshot: ids stay valid (no re-list mid-batch) and each window's
        -- target is computed from its captured frame BEFORE its own move.
        local wins = ctx.window.list()
        local moved = 0
        for _, w in ipairs(wins) do
            if not (w.minimized or w.fullscreen) then
                -- Containing, not At: this asks which display the window IS on,
                -- and screenIndexAt's `or 1` answered "display 1" for a window
                -- whose centre is on no display at all -- so an off-screen
                -- window was dragged onto display 1 and counted as swapped.
                -- nil matches neither side, which leaves it where it is.
                local idx = W.screenIndexContaining(frames, w.x + w.w / 2, w.y + w.h / 2)
                local src, dst
                if idx == iA then src, dst = A, B
                elseif idx == iB then src, dst = B, A end
                if src then
                    ctx.window.setFrameFor(w.id, W.moveToScreen(w, src, dst))
                    moved = moved + 1
                end
            end
        end
        ctx.log(string.format(
            "window_snap: swap displays -- moved %d window(s) between %s and %s",
            moved, A.name or ("#" .. iA), B.name or ("#" .. iB)))
    end

    -- Needs Accessibility to read/move windows. Onboard like the other actions
    -- (which route through W.focusedOrAlert) instead of silently no-op'ing --
    -- without the grant ctx.window.list() is empty, so a whole-list action would
    -- move nothing, and its picker would open showing "0 windows" everywhere.
    local function axReady()
        if ctx.axTrusted() then return true end
        ctx.axPrompt()
        ctx.alert(
            ctx.t("window.axRequired",
                "%1$s needs the Accessibility permission -- grant %2$s in System Settings, then try again", "Window Arrange", ctx.appName))
        return false
    end

    -- Per-display window counts (skipping minimized/fullscreen, matching what the
    -- swap will actually move) so the picker can show "N windows" on each display.
    local function displaysWithCounts(frames)
        local counts = {}
        for i = 1, #frames do counts[i] = 0 end
        for _, w in ipairs(ctx.window.list()) do
            if not (w.minimized or w.fullscreen) then
                -- Same membership question as swapBetween, and the count has to
                -- agree with what the swap will move: the `or 1` fallback
                -- inflated display 1's "N windows" with every off-screen window.
                local idx = W.screenIndexContaining(frames, w.x + w.w / 2, w.y + w.h / 2)
                if idx then counts[idx] = (counts[idx] or 0) + 1 end
            end
        end
        local out = {}
        for i, s in ipairs(frames) do
            out[i] = { x = s.x, y = s.y, w = s.w, h = s.h, name = s.name, windows = counts[i] }
        end
        return out
    end

    -- The spatial display picker for the 3+-display case: the user picks the TWO
    -- displays to swap off a map. The active display is a DEFAULT only (passed
    -- LAST in `preselect` so it stays selected when the user clicks a new partner);
    -- either side is freely changeable -- there is no locked "current". One-shot +
    -- scope-tracked, so nothing to memoize or tear down here. cb gets {a, b}.
    local function pickPair(frames, activeIdx, cb)
        -- default the other side to the display spatially next to the active one
        local _, nextIdx = W.adjacentScreen(frames, activeIdx, W.DIR.NEXT)
        local other = (nextIdx and nextIdx ~= activeIdx) and nextIdx or nil
        if not other then
            for i = 1, #frames do if i ~= activeIdx then other = i; break end end
        end
        ctx.screen.pickDisplay {
            displays    = displaysWithCounts(frames),
            preselect   = other and { other, activeIdx } or { activeIdx },
            selectCount = 2,
            title       = ctx.t("swap.pickTitle", "Swap which two displays?"),
            prompt      = ctx.t("swap.pickPrompt",
                "Pick the two displays to swap. Your current one is selected by default -- change either."),
            confirmVerb = ctx.t("swap.pickVerb", "Swap"),
            onPick      = function(pair)
                if pair and pair[1] and pair[2] then cb(pair[1], pair[2]) end
            end,
        }
    end

    -- Swap the windows of the ACTIVE display (the one the user is on) with those
    -- of another. Per the design: the active display is ALWAYS one side of the
    -- swap. With exactly two displays there is nothing to choose, so it swaps
    -- immediately; with three or more it first asks which OTHER display to use.
    function a.swapScreens()
        local frames = ctx.screen.frames()
        if #frames < 2 then
            ctx.alert(ctx.t("alert.oneScreen", "Only one screen"))
            return
        end
        if not axReady() then return end
        -- The active display: the focused window's screen, else the pointer's,
        -- else the main screen (screenIndexAt defaults to 1 off every screen).
        local activeIdx
        local wf = ctx.window.frame()
        if wf and wf.screenIndex then
            activeIdx = wf.screenIndex
        else
            local m = ctx.mouse.position()
            activeIdx = W.screenIndexAt(frames, m.x, m.y)
        end

        local others = {}
        for i = 1, #frames do
            if i ~= activeIdx then others[#others + 1] = i end
        end

        if #others == 1 then
            swapBetween(frames, activeIdx, others[1])
        else
            pickPair(frames, activeIdx, function(ia, ib)
                -- Re-fetch the screen rects: the picker is async, so the display
                -- arrangement may have changed while it was open. swapBetween
                -- bounds-guards the picked indices against the current frames.
                swapBetween(ctx.screen.frames(), ia, ib)
            end)
        end
    end

    -- SPREAD an app's windows across every display, then lay each display's share
    -- out at a similar size (with one display, only the tiling happens): windows.spreadPlan picks the fewest windows to change
    -- display, moveToScreen keeps each one's relative spot, and every display
    -- holding two or more of the app's windows tiles them in an even grid (Window
    -- Deck's tileSlots + assignNearest, so each window takes the slot nearest where
    -- it sits). Each app spreads ON ITS OWN, so two picked apps are each shared
    -- across the displays -- pooling them would count the whole set as balanced
    -- while one app sat entirely on one display. Same batch primitive as the swap
    -- (no pointer move, one Rewind step), then one call fronts each app's windows.

    -- Each app's spreadable windows, front-to-back, from ONE listing (the ids are
    -- valid only until the next one): on a display, not minimized or fullscreen,
    -- owned by a real bundle. `order` is first appearance, so frontmost app first.
    ---@param frames ScreenFrame[]
    ---@return table<string, WindowInfo[]> byApp, string[] order
    local function windowsByApp(frames)
        local byApp, order = {}, {}
        for _, w in ipairs(ctx.window.list()) do
            local b = w.bundleID
            if b and b ~= "" and W.arrangeable(w)
                and W.screenIndexContaining(frames, w.x + w.w / 2, w.y + w.h / 2) then
                if not byApp[b] then
                    byApp[b] = {}
                    order[#order + 1] = b
                end
                byApp[b][#byApp[b] + 1] = w
            end
        end
        return byApp, order
    end

    -- "4/0/0": the per-display counts the plan decided from.
    local function distribution(frames, wins)
        local counts = {}
        for i = 1, #frames do counts[i] = 0 end
        for _, w in ipairs(wins) do
            local idx = W.screenIndexContaining(frames, w.x + w.w / 2, w.y + w.h / 2)
            if idx then counts[idx] = counts[idx] + 1 end
        end
        return table.concat(counts, "/")
    end

    -- " (1->2 x2 [105 102], 1->3 x1 [99])": where the windows that changed
    -- display went, by window id.
    ---@param plan SpreadMove[]
    ---@param wins WindowInfo[]
    local function describeMoves(plan, wins)
        local ids, keys = {}, {}
        for _, m in ipairs(plan) do
            local k = m.from .. "->" .. m.to
            if not ids[k] then
                ids[k] = {}
                keys[#keys + 1] = k
            end
            local w = wins[m.i]
            ids[k][#ids[k] + 1] = tostring(w.wid or w.id)
        end
        local parts = {}
        for _, k in ipairs(keys) do
            parts[#parts + 1] = string.format("%s x%d [%s]", k, #ids[k], table.concat(ids[k], " "))
        end
        return #parts > 0 and (" (" .. table.concat(parts, ", ") .. ")") or ""
    end

    -- Window Deck's default gap, so a spread display reads like a deck.
    local SPREAD_GUTTER = 8
    -- How far (points) a window may sit from its target and still count as there.
    -- Apps that snap their size to a character grid (terminals) or enforce a
    -- minimum land a few points off the slot; an exact compare would rewrite them
    -- on every press and never say "Already spread".
    local SPREAD_SETTLED = 16
    -- A tile smaller than this (points) makes a crowded spread: about where an
    -- editor or a browser stops being usable. The spread still runs; the alert
    -- says so and names the undo key. By size, not count, so a big display
    -- holding many windows stays quiet.
    local SPREAD_TIGHT_W, SPREAD_TIGHT_H = 480, 360

    -- Where every picked window ends up. Each app's display changes are planned
    -- ON ITS OWN (see above), but each display then tiles the UNION of the picked
    -- apps' windows on it: tiling app by app lays every app over the same slots,
    -- so all but the top app's windows sit exactly underneath. Computed whole
    -- before any write, so a window that changes display AND tiles is one write,
    -- not two. A display holding a single picked window keeps that window's
    -- frame: a lone window is not maximized.
    ---@param frames ScreenFrame[]
    ---@param groups WindowInfo[][] one list per app, front-to-back
    ---@return {w:WindowInfo, at:{x:number,y:number,w:number,h:number}, on:integer}[] placed
    ---@return SpreadMove[][] plans per app
    ---@return string[] grids one "display:colsxrows" per tiled display
    ---@return {s:integer, n:integer, w:number, h:number}? tight the crowded display holding the most windows
    local function spreadTargets(frames, groups)
        local placed, plans = {}, {}
        for g, wins in ipairs(groups) do
            local base = #placed
            for i, w in ipairs(wins) do
                placed[base + i] = { w = w, at = { x = w.x, y = w.y, w = w.w, h = w.h },
                    on = W.screenIndexContaining(frames, w.x + w.w / 2, w.y + w.h / 2) }
            end
            plans[g] = W.spreadPlan(frames, wins)
            for _, m in ipairs(plans[g]) do
                local e = placed[base + m.i]
                e.at, e.on = W.moveToScreen(e.w, frames[m.from], frames[m.to]), m.to
            end
        end
        local grids, tight = {}, nil
        for s = 1, #frames do
            local members = {}
            for _, e in ipairs(placed) do
                if e.on == s then members[#members + 1] = e end
            end
            if #members >= 2 then
                local slots = W.tileSlots(frames[s], #members, SPREAD_GUTTER)
                local winC, slotC = {}, {}
                for k, e in ipairs(members) do winC[k] = W.center(e.at) end
                for k, r in ipairs(slots) do slotC[k] = W.center(r) end
                local perm = W.assignNearest(winC, slotC)
                for k, e in ipairs(members) do e.at = slots[perm[k]] end
                local d = W.gridDims(#members)
                grids[#grids + 1] = string.format("%d:%dx%d", s, d.w, d.h)
                -- slot 1 sits in a full row, so no tile is narrower or shorter
                local tile = slots[1]
                if (tile.w < SPREAD_TIGHT_W or tile.h < SPREAD_TIGHT_H)
                    and (not tight or #members > tight.n) then
                    tight = { s = s, n = #members, w = tile.w, h = tile.h }
                end
            end
        end
        return placed, plans, grids, tight
    end

    local function settled(a, b)
        return math.abs(a.x - b.x) <= SPREAD_SETTLED and math.abs(a.y - b.y) <= SPREAD_SETTLED
            and math.abs(a.w - b.w) <= SPREAD_SETTLED and math.abs(a.h - b.h) <= SPREAD_SETTLED
    end

    -- Spread each app in `bundles`; returns how many window frames were written.
    ---@param frames ScreenFrame[]
    ---@param byApp table<string, WindowInfo[]>
    ---@param bundles string[]
    ---@return integer written
    local function spread(frames, byApp, bundles)
        local groups = {}
        for g, b in ipairs(bundles) do groups[g] = byApp[b] or {} end
        local placed, plans, grids, tight = spreadTargets(frames, groups)
        -- One undo step however long the batch takes: Rewind groups writes by
        -- whole-second gaps, so a crowded spread straddling a second would undo
        -- only its later half -- the half the crowded alert's undo key promises.
        local hold = ctx.window.holdUndoGroup()
        local written = 0
        for _, e in ipairs(placed) do
            if not settled(e.at, e.w) then
                ctx.window.setFrameFor(e.w.id, e.at)
                written = written + 1
            end
        end
        hold.stop()
        for g, b in ipairs(bundles) do
            ctx.log(string.format("window_snap: spread %s -- %d window(s) on %s, %d change display%s",
                b, #groups[g], distribution(frames, groups[g]), #plans[g],
                describeMoves(plans[g], groups[g])))
        end
        ctx.log(string.format("window_snap: spread tiled %s, wrote %d",
            #grids > 0 and table.concat(grids, " ") or "none", written))
        -- Front each spread app's windows, last-listed first so the first ends on
        -- top: tiling puts every window in plain view, so one left under another
        -- app's window reads as a failed spread. A move never changes stacking, and
        -- an app's windows sit interleaved with other apps' windows. Done even when
        -- nothing was written: pressing again is how a covered window comes back.
        for k = #bundles, 1, -1 do
            local fronted = ctx.window.frontApp(bundles[k])
            ctx.log(string.format("window_snap: spread fronted %s -- %s",
                bundles[k], fronted and "ok" or "not running"))
        end
        if tight and written > 0 then
            local key = ctx.window.undoShortcut()
            ctx.log(string.format("window_snap: spread crowded -- %d windows on display %d, "
                .. "tiles %dx%d under %dx%d; undo key %s", tight.n, tight.s,
                math.floor(tight.w), math.floor(tight.h), SPREAD_TIGHT_W, SPREAD_TIGHT_H,
                key or "none (Window Rewind off or unbound)"))
            if key then
                ctx.alert(ctx.t("spread.tightUndo", "Tight fit: %1$d windows on one display. %2$s undoes it.",
                    tight.n, key))
            else
                ctx.alert(ctx.t("spread.tight", "Tight fit: %d windows on one display.", tight.n))
            end
        end
        return written
    end

    ---@param frames ScreenFrame[]
    local function alertAlreadySpread(frames)
        if #frames < 2 then
            ctx.alert(ctx.t("spread.alreadyOne", "Already side by side"))
        else
            ctx.alert(ctx.t("spread.already", "Already spread across your displays"))
        end
    end

    -- Spread the FRONTMOST app: no picker, so it suits its own shortcut. With one
    -- display there is nowhere to move, so its windows tile side by side in place
    -- (spreadPlan plans no moves below two displays).
    function a.spreadFrontApp()
        local frames = ctx.screen.frames()
        if not axReady() then return end
        local app = ctx.frontmostAppInfo()
        local byApp = windowsByApp(frames)
        local wins = byApp[app.bundleId] or {}
        if #wins < 2 then
            ctx.log(string.format("window_snap: spread %s -- %d window(s), nothing to spread",
                app.bundleId ~= "" and app.bundleId or "(no frontmost app)", #wins))
            ctx.alert(ctx.t("spread.fewWindows", "%s has fewer than two windows to spread",
                app.name ~= "" and app.name or ctx.t("spread.thisApp", "This app")))
            return
        end
        if spread(frames, byApp, { app.bundleId }) == 0 then alertAlreadySpread(frames) end
    end

    -- Pick the apps to spread: one row per app with two or more windows, the
    -- frontmost app checked. Rows are apps, not windows, so the picker's groups
    -- (and their whole-group button) never appear.
    function a.pickAndSpread()
        local frames = ctx.screen.frames()
        if not axReady() then return end
        local byApp, order = windowsByApp(frames)
        local front = ctx.frontmostAppInfo().bundleId
        local items = {}
        for _, b in ipairs(order) do
            local wins = byApp[b]
            if #wins >= 2 then
                -- the checked row leads, even when another app's window is on top
                table.insert(items, (b == front) and 1 or #items + 1, {
                    bundleID = b,
                    text     = (wins[1].appName ~= "" and wins[1].appName) or b,
                    subText  = ctx.plural("spread.count", #wins,
                        { one = "%d window", other = "%d windows" }, #wins),
                    image    = ctx.appIcon(b),
                    checked  = (b == front),
                })
            end
        end
        if #items == 0 then
            ctx.log("window_snap: spread picker -- no app has two or more windows")
            ctx.alert(ctx.t("spread.noApps", "No app has two or more windows to spread"))
            return
        end
        ctx.log(string.format("window_snap: spread picker -- %d app(s) offered, frontmost %s",
            #items, front ~= "" and front or "(none)"))
        ctx.askWindows {
            title       = #frames < 2
                and ctx.t("spread.pickTitleOne", "Tile which apps side by side?")
                or ctx.t("spread.pickTitle", "Spread which apps across your displays?"),
            items       = items,
            min         = 1,
            confirmVerb = ctx.t("spread.pickVerb", "Spread"),
            screen      = W.focusedScreen(ctx),
            onChoose    = function(kept)
                if not kept then
                    ctx.log("window_snap: spread picker cancelled")
                    return
                end
                local bundles = {}
                for _, it in ipairs(kept) do bundles[#bundles + 1] = it.bundleID end
                -- The lease is claimed HERE, once the user has confirmed: claimed
                -- around the picker, a cancel would still have ended a live Deck,
                -- and a Deck started while the picker was open would be moved
                -- underneath. Reaches every display, so every live mode clears.
                ctx.window.requestExclusive({ screen = ctx.window.ANY_SCREEN }, function()
                    -- Re-list and re-fetch: the picker is async and an evicted mode
                    -- has just restored its windows, so ids and frames are stale.
                    local now = ctx.screen.frames()
                    if spread(now, windowsByApp(now), bundles) == 0 then alertAlreadySpread(now) end
                end)
            end,
        }
    end

    return a
end

-- One arranger per enablement (ctx changes on re-enable; ctx.perEnable memoizes).

-- A window MODE (Window Deck, Window Fan) holds each member's pre-mode frame so
-- it can put it back on exit; moving a member underneath it does not update that
-- record, so the mode's restore quietly stops being one. Every action here
-- therefore asks first when a mode owns the screen it is about to touch -- the
-- platform shows the dialog, tears that mode down and waits for its layout to
-- land before running us. No mode live (the normal case) = synchronous, no
-- dialog, so an auto-repeating arrow key costs nothing.
--
-- W.focusedScreen, not f.screen: a frame's `screen` is a bare {x,y,w,h} with no
-- index to key a lease by, and focusedScreen also falls back to the display under
-- the POINTER -- so focus on the desktop asks about the right screen instead of
-- resolving to nothing and running ungated over a mode's windows.
---@param ctx Ctx
---@param fn fun()
local function onFocusedScreen(ctx, fn)
    ctx.window.requestExclusive({ screen = W.focusedScreen(ctx) }, fn)
end

-- Reaches BOTH displays, so no single screen describes it: every live mode has to
-- be cleared first.
---@param ctx Ctx
---@param fn fun()
local function onAnyScreen(ctx, fn)
    ctx.window.requestExclusive({ screen = ctx.window.ANY_SCREEN }, fn)
end

---@param ctx Ctx
local function with(ctx)
    return ctx.perEnable(arranger)
end

-- ---------------------------------------------------------------------------
-- User-defined placement presets. Each is a saved rectangle {id,name,x,y,w,h}
-- (x/y/w/h are screen fractions in [0,1]) designed in the inline Settings editor
-- (the `placementList` option). The registry turns each stored preset into its
-- OWN rebindable action ("preset_<uuid>") via the dynamicActions hook below, so a
-- user can bind a custom placement to a shortcut -- the one-key replacement for
-- stepping a window through the grid by hand. All self-contained: presets live in
-- window_snap's own option namespace and apply with the SAME rectFromRatios call
-- the built-in half-snaps use. No dependency on any other feature.
-- ---------------------------------------------------------------------------

---@class SnapPreset
---@field id string     stable UUID (the action key -- survives rename/reorder)
---@field name string
---@field x number
---@field y number
---@field w number
---@field h number

local function clamp01(v) return math.max(0, math.min(1, v)) end

-- Decode the stored presets option (a JSON array string) into a validated list.
-- Tolerant by design: a nil / blank / corrupt / partial value yields {} and any
-- malformed or duplicate-id entry is dropped, so a bad setting can NEVER break the
-- feature -- the built-in snaps still bind. Pure (platform.json is a leaf util).
---@param raw any
---@return SnapPreset[]
local function decodePresets(raw)
    if type(raw) ~= "string" or raw:match("^%s*$") then return {} end
    local ok, data = pcall(json.decode, raw)
    if not ok or type(data) ~= "table" then return {} end
    local out, seen = {}, {}
    for _, p in ipairs(data) do
        if type(p) == "table" and type(p.id) == "string" and p.id ~= "" and not seen[p.id]
            and type(p.x) == "number" and type(p.y) == "number"
            and type(p.w) == "number" and type(p.h) == "number" then
            -- Clamp to on-screen fractions so even a hand-edited / corrupt-but-typed
            -- setting can only ever produce a rectangle INSIDE the display (the
            -- Swift editor already constrains to [0,1]; this guards the seam).
            local x, y = clamp01(p.x), clamp01(p.y)
            local w = math.min(clamp01(p.w), 1 - x)
            local h = math.min(clamp01(p.h), 1 - y)
            if w > 0 and h > 0 then
                seen[p.id] = true
                out[#out + 1] = {
                    id   = p.id,
                    name = (type(p.name) == "string" and p.name ~= "") and p.name or "Placement",
                    x = x, y = y, w = w, h = h,
                }
            end
        end
    end
    return out
end

local MODS = { "cmd", "alt", "ctrl" }

return {
    api         = 1,
    id          = "window_snap",

    options = {
        -- The inline placement designer: a variable-length list of rectangles,
        -- edited in Settings (PlacementListEditor -- click two corners on a grid).
        -- Stored as a JSON-array string in window_snap's OWN option namespace; the
        -- registry turns each entry into a bindable action via the dynamicActions
        -- hook below.
        -- The saved list starts EMPTY -- your placements only. Common arrangements
        -- (thirds, quarters, center, ...) are a QUICK-ADD library in the editor, NOT
        -- seeded data, so there is nothing to mask or restore. Adding one drops a
        -- normal placement into the list; each becomes a "preset_<id>" action via
        -- dynamicActions. Not collapsible: it is the feature's primary content.
        { key = "presets", type = "placementList", default = "",
          label = "Saved placements",
          hint = "Quick-add a common arrangement or design your own, then bind it to a shortcut." },
    },

    -- Turn each stored preset into its own independently-rebindable action.
    -- Invoked by the REGISTRY at register time with a scoped option reader, so the
    -- feature never touches the adapter seam. Action ids are stable
    -- ("preset_<uuid>") so a rename or reorder keeps the user's bound shortcut.
    -- Presets ship WITHOUT a defaultTrigger -- dormant until the user binds one,
    -- like the swap action (no uninvited hotkey grabs).
    ---@param read fun(key: string): any
    dynamicActions = function(read)
        local out = {}
        for _, p in ipairs(decodePresets(read("presets"))) do
            out[#out + 1] = {
                id    = "preset_" .. p.id,
                label = p.name,
                description = "Move the focused window to your saved \"" .. p.name .. "\" placement.",
                -- Through the lease like every built-in snap. A preset is an
                -- ordinary window move; the only thing separating it from the
                -- Left-half action above is that the user drew the rectangle.
                run   = function(ctx)
                    onFocusedScreen(ctx, function() with(ctx).snap(p.x, p.y, p.w, p.h) end)
                end,
            }
        end
        return out
    end,

    actions = {
        { id = "left", label = "Left half", icon = "rectangle.lefthalf.filled",
          description = "Move the focused window to the left half of the screen.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "left" },
          mnemonic = "Hyper+← — the arrow points to the edge",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).snap(0, 0, 0.5, 1) end) end },
        { id = "right", label = "Right half", icon = "rectangle.righthalf.filled",
          description = "Move the focused window to the right half of the screen.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "right" },
          mnemonic = "Hyper+→ — the arrow points to the edge",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).snap(0.5, 0, 0.5, 1) end) end },
        { id = "top", label = "Top half", icon = "rectangle.tophalf.filled",
          description = "Move the focused window to the top half of the screen.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "up" },
          mnemonic = "Hyper+↑ — the arrow points to the edge",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).snap(0, 0, 1, 0.5) end) end },
        { id = "bottom", label = "Bottom half", icon = "rectangle.bottomhalf.filled",
          description = "Move the focused window to the bottom half of the screen.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "down" },
          mnemonic = "Hyper+↓ — the arrow points to the edge",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).snap(0, 0.5, 1, 0.5) end) end },

        -- The thirds (and quarters, center, ...) are no longer hardcoded here: they
        -- live as a QUICK-ADD recipe library in the placement editor. Add one and it
        -- becomes your own "preset_<id>" placement (editable, bindable) via
        -- dynamicActions -- the columns-of-three idiom the halves don't cover, self-served.

        { id = "toggle_max", label = "Maximize / 75%", icon = "arrow.up.left.and.arrow.down.right",
          description = "Toggle the focused window between maximized and 75% centered.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "return" },
          mnemonic = "Hyper+Return — Return = fill the screen",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).toggleMax() end) end },
        { id = "screen_next", label = "To next screen", icon = "arrow.right.to.line",
          description = "Throw the focused window to the next screen, rescaling it "
              .. "proportionally and carrying the pointer along.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "]" },
          mnemonic = "Hyper+] — ] pushes forward to the next screen",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).moveScreen(W.DIR.NEXT) end) end },
        { id = "screen_prev", label = "To previous screen", icon = "arrow.left.to.line",
          description = "Throw the focused window to the previous screen, rescaling "
              .. "it proportionally and carrying the pointer along.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "[" },
          mnemonic = "Hyper+[ — [ pushes back to the previous screen",
          ---@param ctx Ctx
          run = function(ctx) onFocusedScreen(ctx, function() with(ctx).moveScreen(W.DIR.PREV) end) end },

        -- Swap the whole layout across the two displays. No default trigger (like
        -- the thirds): a swap-all is a deliberate, occasional action, not worth
        -- grabbing another global hotkey for uninvited -- fire it from the menubar
        -- or bind any key/chord in Settings.
        { id = "swap_screens", label = "Swap windows between displays", icon = "arrow.left.arrow.right",
          description = "Swap the windows of the display you are on with another "
              .. "display's -- everything on each moves to the other, rescaled "
              .. "proportionally. On three or more displays it first asks which "
              .. "one. Minimized and fullscreen windows stay put.",
          ---@param ctx Ctx
          run = function(ctx) onAnyScreen(ctx, function() with(ctx).swapScreens() end) end },

        -- Spread an app's windows over every display (tile them in place on a
        -- lone one). Reaches every display, so
        -- it clears every live mode first, like the swap (the picker form only
        -- once the pick is confirmed). The
        -- one-key form gets Hyper+S; the picker stays unbound, since it opens a
        -- panel anyway and the menubar or palette reaches it as fast.
        { id = "spread_app", label = "Spread this app across displays", icon = "rectangle.split.3x1",
          description = "Share the frontmost app's windows evenly across your displays, "
              .. "then lay each display's share out side by side at a similar size. "
              .. "As few windows as possible change display, each going to the nearest "
              .. "display with room, and every window takes the grid slot nearest "
              .. "where it was. Its windows then come to the front. Minimized and "
              .. "fullscreen windows stay put. With one display, the windows tile "
              .. "side by side where they are.",
          defaultTrigger = { type = "hotkey", mods = MODS, key = "s" },
          mnemonic = "Hyper+S — S for spread",
          ---@param ctx Ctx
          run = function(ctx) onAnyScreen(ctx, function() with(ctx).spreadFrontApp() end) end },
        { id = "spread_apps", label = "Spread apps across displays…", icon = "rectangle.split.3x1",
          description = "Pick one or more apps, then share each one's windows evenly "
              .. "across your displays, the same way as Spread this app.",
          -- pickAndSpread claims the lease itself, after the pick is confirmed.
          ---@param ctx Ctx
          run = function(ctx) with(ctx).pickAndSpread() end },
    },
}
