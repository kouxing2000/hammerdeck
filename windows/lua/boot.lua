-- windows/lua/boot.lua -- Hammerdeck's Windows entry point: the counterpart of
-- app/hammerdeck.lua, run by the Windows host (windows/src/HammerdeckWin) after it
-- has installed the `native` global. The one argument is the shared app/ dir.
--
-- Same platform, same feature code; what differs is the catalog. Only features
-- whose native surface the Windows host implements are loaded: loading all of
-- app/features would bind every enabled one and quarantine each at its first
-- missing native. Port a feature by implementing what it reaches in the host, then
-- adding its id here.

local appdir = assert(..., "boot.lua: pass the app/ directory")
package.path = appdir .. "/?.lua;" .. appdir .. "/?/init.lua;" .. package.path

require("loader").install()

local adapter  = require("platform.adapter")
local registry = require("platform.registry")

require("platform.i18n").configure({ locale = adapter.locale(), log = adapter.log })

local WINDOWS_FEATURES = {
    "bing_daily", "break_reminder", "insert_datetime", "password_generator", "plain_paste",
    "sleep_schedule", "usage_stats",
}

-- Started without being asked for. The rest wait for their switch in the tray menu:
-- each changes something the user sees, and sleep_schedule puts the PC to sleep.
local ON_FROM_THE_START = { "usage_stats" }

-- loadCatalog, not loadFromDir: no feature dir is set, so registry.reload() also
-- re-reads this list instead of rediscovering the whole of app/features.
local modules = {}
for i, id in ipairs(WINDOWS_FEATURES) do modules[i] = "features." .. id end
registry.loadCatalog(modules)

-- The hand-edited settings file has no slider enforcing the declared password length.
for _, feature in ipairs(registry.all()) do
    if feature.id == "password_generator" then
        for _, option in ipairs(feature.options) do
            if option.key == "length" then
                feature.start = function(ctx)
                    local n = ctx.opt("length")
                    assert(type(n) == "number" and math.tointeger(n) and n >= option.min and n <= option.max,
                        "Password length must be a whole number from 8 to 128.")
                end
            end
        end
    end
end

-- One batch: settling the shortcuts of the first feature alone would forget which other
-- feature had which.
require("platform.keyclaims").batch(function()
    -- An explicit stored choice always wins.
    for _, id in ipairs(ON_FROM_THE_START) do
        if adapter.getSetting("hammerdeck.enabled." .. id, nil) == nil then
            registry.setEnabled(id, true)
        end
    end
    registry.startAll()
end)

adapter.log("[hammerdeck-win] started; features=" .. #registry.all())
return registry
