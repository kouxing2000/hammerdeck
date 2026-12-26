-- test/cases/sleep_schedule.lua -- sleep_schedule: a service that walks graduated phases
-- toward a scheduled system sleep -- a warning dialog (snoozeable) at the lead window, a
-- live countdown banner nearer the time (dismissed + re-shown across wake/unlock), and the
-- actual sleep at T-0 -- then re-arms on a fresh enablement.
--
-- Migrated from run.lua T4 (RUN_LUA_SPLIT_SPEC Phase 2). Hermetic: registers its own
-- feature (the monolith leaned on T1's full-catalog registration) and drives its own
-- clock via minutesFromNow; freshWorld() before + handle tripwire after keep it isolated.

return {
    id = "sleep_schedule",
    ---@param t Harness
    run = function(t)
        local ok, fake, registry, minutesFromNow = t.ok, t.fake, t.registry, t.minutesFromNow

        registry.register(require("features.sleep_schedule"))
        fake.settings["hammerdeck.opt.sleep_schedule.weekendShiftMin"] = 0
        fake.settings["hammerdeck.opt.sleep_schedule.hardCapAt"] = minutesFromNow(30)
        fake.settings["hammerdeck.opt.sleep_schedule.sleepAt"] = minutesFromNow(7)

        registry.setEnabled("sleep_schedule", true)
        ok(registry.liveHandleCount() == 3, "sleep_schedule: poll timer + 2 watchers live")

        fake.fireTimers("every", 10)
        local dlg = fake.openDialog()
        ok(dlg ~= nil, "phase 1: warning dialog at T-7min")
        ok(dlg.actions[2] and dlg.actions[2]:find("^Snooze") ~= nil, "warning offers snooze")
        ok(dlg.items[1].image == "symbol:checkmark.circle" and dlg.items[2].image == "symbol:zzz",
            "dialog actions carry leading glyphs (wrap-up, snooze)")

        dlg.choose(dlg.actions[2])                     -- snooze (+15min, cap now+30)
        fake.fireTimers("every", 10)
        ok(fake.openDialog() == nil, "after snooze: no immediate re-warning")
        ok(fake.liveBanner() == nil, "after snooze: no countdown banner")

        -- The screen turning off and on again must not bring the old time back.
        fake.systemEvent("wake")
        fake.clockOffset = fake.clockOffset + 7 * 60
        fake.fireTimers("every", 10)
        ok((fake.actions.sleep or 0) == 0, "a wake keeps a snooze that is still ahead")
        fake.systemEvent("screenUnlock")
        fake.clockOffset = fake.clockOffset + (24 * 60 - 7) * 60
        fake.systemEvent("wake")                       -- the next night: the snooze is over
        fake.fireTimers("every", 10)
        local nextDlg = fake.openDialog()
        ok(nextDlg ~= nil and nextDlg.actions[2] ~= nil, "a wake after the snooze is over offers it again")

        -- A bad hard cap fails the start, not the warning just before the sleep.
        registry.setEnabled("sleep_schedule", false)
        local cap = fake.settings["hammerdeck.opt.sleep_schedule.hardCapAt"]
        fake.settings["hammerdeck.opt.sleep_schedule.hardCapAt"] = "1.30"
        registry.setEnabled("sleep_schedule", true)
        ok(registry.failures().start.sleep_schedule ~= nil, "a bad hard cap time is reported at start")
        fake.settings["hammerdeck.opt.sleep_schedule.hardCapAt"] = cap

        -- fresh enablement, inside the countdown window
        registry.setEnabled("sleep_schedule", false)
        fake.settings["hammerdeck.opt.sleep_schedule.sleepAt"] = minutesFromNow(4)
        registry.setEnabled("sleep_schedule", true)
        fake.fireTimers("every", 10)
        local banner = fake.liveBanner()
        ok(banner ~= nil, "phase 2: countdown banner at T-4min")
        ok(banner.text:find("System sleep in") ~= nil, "banner shows countdown text")

        fake.systemEvent("wake")                       -- wake resets stale UI
        ok(fake.liveBanner() == nil, "wake/unlock dismisses the banner")

        fake.fireTimers("every", 10)                   -- banner returns next poll
        ok(fake.liveBanner() ~= nil, "banner re-shown after reset while still in window")

        -- The user moves the countdown, and then the time itself, while it is up.
        registry.setOption("sleep_schedule", "warn2Min", 1)
        fake.fireTimers("every", 10)
        ok(fake.liveBanner() == nil, "a countdown that starts later now is taken down")
        registry.setOption("sleep_schedule", "warn2Min", nil)
        fake.fireTimers("every", 10)
        ok(fake.liveBanner() ~= nil, "and is back with the old offset")
        registry.setOption("sleep_schedule", "sleepAt", minutesFromNow(240))
        ok(fake.liveBanner() == nil and fake.openDialog() == nil, "a new time takes down what announced the old one")

        registry.setEnabled("sleep_schedule", false)
        -- Target an exact minute boundary, then place "now" 5s past it so the poll
        -- lands inside the T-0 window deterministically.
        local target = fake.now() + 60
        target = target - (target % 60)
        fake.settings["hammerdeck.opt.sleep_schedule.sleepAt"] = os.date("%H:%M", target)
        fake.clockOffset = fake.clockOffset + (target + 5 - fake.now())
        registry.setEnabled("sleep_schedule", true)
        fake.fireTimers("every", 10)
        ok(fake.actions.sleep == 1, "phase 3: system sleep fired at T-0")
        ok(fake.liveBanner() == nil, "phase 3 cleared the banner")

        registry.setEnabled("sleep_schedule", false)
        ok(registry.liveHandleCount() == 0, "sleep_schedule disable left no live handles")

        local accepted = {}
        for _, option in ipairs({ "sleepAt", "hardCapAt" }) do
            local key = "hammerdeck.opt.sleep_schedule." .. option
            local valid = fake.settings[key]
            for _, invalid in ipairs({ "25:30", "01:60" }) do
                fake.settings[key] = invalid
                registry.setEnabled("sleep_schedule", true)
                if registry.failures().start.sleep_schedule == nil or registry.liveHandleCount() ~= 0 then
                    accepted[#accepted + 1] = option .. "=" .. invalid
                end
                registry.setEnabled("sleep_schedule", false)
            end
            fake.settings[key] = valid
        end
        ok(#accepted == 0, "out-of-range schedule times must fail at enable: " .. table.concat(accepted, ", "))
    end,
}
