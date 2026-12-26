-- platform/options.lua -- may this be the value of that option?
--
-- One answer for every host: a settings window that wants to refuse a value, and a
-- settings file somebody edited by hand. The answer is a reason in words for the user.

local triggers = require("platform.triggers")
local i18n     = require("platform.i18n")

local options = {}

local CHECKS = {
    bool = function(_, v)
        if type(v) ~= "boolean" then return i18n.t("option.refused.bool", "This has to be on or off.") end
    end,
    int = function(o, v)
        local lo, hi = o.min or math.mininteger, o.max or math.maxinteger
        if type(v) == "number" and math.tointeger(v) and v >= lo and v <= hi then return nil end
        if o.min and o.max then
            return i18n.format("option.refused.range", "Enter a whole number from %1$d to %2$d.", o.min, o.max)
        end
        return i18n.t("option.refused.int", "Enter a whole number.")
    end,
    enum = function(o, v)
        -- `valuesFrom`: the real list comes from a service, the declared one only seeds it.
        if o.valuesFrom and type(v) == "string" then return nil end
        for _, known in ipairs(o.values or {}) do
            if known == v then return nil end
        end
        return i18n.t("option.refused.enum", "Choose one from the list.")
    end,
    time = function(_, v)
        if type(v) ~= "string" or not triggers.parseTimeOfDay(v) then
            return i18n.t("option.refused.time", "Enter a time from 00:00 to 23:59, like 08:30.")
        end
    end,
    string = function(_, v)
        if type(v) ~= "string" then return i18n.t("option.refused.string", "This has to be a text.") end
    end,
}

--- Why `value` cannot be the value of option `o`; nil when it can. An option type with
--- an editor of its own (a list, a secret) is not checked here.
---@param o table the option, as the manifest declares it
---@param value any
---@return string|nil
function options.refusal(o, value)
    local check = CHECKS[o.type]
    return check and check(o, value) or nil
end

return options
