-- platform/hotkeys.lua
--
-- Tiny shared hotkey helpers (used by the window / tab switchers).

local hotkeys = {}

-- The modifier a "release-to-pick" switcher should watch, derived from the
-- hotkey trigger that opened it -- so rebinding the trigger retargets the
-- release automatically, with no separate option to keep in sync. Prefers
-- alt, then cmd / ctrl / shift among the trigger's modifiers. Returns nil
-- when `spec` is not a hotkey (a chord, or no binding); the caller then picks
-- with Enter instead of on key-release. Callers pass the action's BOUND
-- trigger, so a menubar fire of a hotkey-bound action still gets a modifier:
-- whether it is held when the action fires is what tells the two apart.
local MOD_PRIORITY = { "alt", "cmd", "ctrl", "shift" }

-- Long aliases fold to their short names (triggers.validate blesses both, and
-- the seam treats command+k and cmd+k as one combo -- so must this scan).
--
-- The ONE copy on the Lua side. It lives in this leaf because a leaf may not
-- `require`, so every other consumer can reach down to it and none can be
-- reached from here: `triggers.conflicts` (which spellings contend for a
-- physical key) and the test fake's dispatch both read it. A second copy would
-- eventually disagree, and a conflict check reading a stale map certifies the
-- very collision it exists to catch.
hotkeys.CANON_MOD = { command = "cmd", option = "alt", control = "ctrl" }
local CANON_MOD = hotkeys.CANON_MOD

-- Canonical menu order (⌃ ⌥ ⇧ ⌘), the same as KeyGlyphs.modifiers on the Swift side.
local MOD_GLYPHS = { { "ctrl", "⌃" }, { "alt", "⌥" }, { "shift", "⇧" }, { "cmd", "⌘" } }

--- Modifier config names -> their Mac glyphs, in menu order: { "cmd", "alt" } -> "⌥⌘".
--- The ONE way Lua turns a modifier into text a user reads: a Mac keyboard labels the
--- key ⌥ / option, so the config name ("alt") in a hint or a settings row reads as a
--- Windows word. Accepts the long aliases too (option, command, control). Unknown
--- names render nothing rather than leaking a raw word.
---@param mods string[]|nil modifier config names
---@return string glyphs, "" for none
function hotkeys.modGlyphs(mods)
    local has = {}
    for _, m in ipairs(mods or {}) do
        local c = tostring(m):lower()
        has[CANON_MOD[c] or c] = true
    end
    local s = ""
    for _, g in ipairs(MOD_GLYPHS) do
        if has[g[1]] then s = s .. g[2] end
    end
    return s
end

function hotkeys.cycleModifier(spec)
    if not (spec and spec.type == "hotkey") then return nil end
    local has = {}
    for _, m in ipairs(spec.mods or {}) do
        local c = tostring(m):lower()
        has[CANON_MOD[c] or c] = true
    end
    for _, m in ipairs(MOD_PRIORITY) do
        if has[m] then return m end
    end
    return nil
end

return hotkeys
