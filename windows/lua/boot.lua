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

local WINDOWS_FEATURES = { "usage_stats" }

-- loadCatalog, not loadFromDir: no feature dir is set, so registry.reload() also
-- re-reads this list instead of rediscovering the whole of app/features.
local modules = {}
for i, id in ipairs(WINDOWS_FEATURES) do modules[i] = "features." .. id end
registry.loadCatalog(modules)

-- There is no Settings window on Windows yet, so a supported feature the user has
-- never toggled starts enabled (an explicit stored choice still wins).
for _, id in ipairs(WINDOWS_FEATURES) do
    if adapter.getSetting("hammerdeck.enabled." .. id, nil) == nil then
        registry.setEnabled(id, true)
    end
end

registry.startAll()

adapter.log("[hammerdeck-win] started; features=" .. #registry.all())
return registry
