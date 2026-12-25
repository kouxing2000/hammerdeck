-- features/plain_paste
--
-- "Paste as Plain Text" (id plain_paste; renamed from the old clipboard_clean
-- id, which read like it cleared clipboard history and collided with the
-- clipboard_history feature): rewrites the clipboard as trimmed plain text
-- (which also
-- strips any rich RTF/HTML formatting, since we read and write the *string*
-- representation), optionally turning newlines into commas. Ported from the
-- author's prior Hammerspoon config -- now in FULL:
--
--   main  (cmd+shift+v) paste as plain text: clean the clipboard, then a
--                       synthesized cmd+v pastes it (the donor's "paste
--                       simple format" -- one behavior, no switches). On the
--                       world's paste-and-match-style key by design.
--   type  (Hyper+Y)     TYPE the cleaned clipboard as keystrokes instead of
--                       pasting (the donor's "type simple format" -- for
--                       paste-blocking password fields and the like).
--
-- The donor's "format" binding (newlines -> commas + paste) is the
-- mode=newlinesToCommas option. Pasting/typing synthesize keystrokes, which
-- needs the Accessibility permission.

local PASTE_SETTLE_SECONDS = 0.5   -- donor's pause before the synthesized cmd+v

---@param ctx Ctx
local function cleaned(ctx)
    -- A delayed clipboard owner may answer after the user has switched windows.
    local wid = ctx.window.focusedWid()
    local app = ctx.frontmostAppInfo().bundleId
    local text, info = ctx.pasteboardSnapshot(nil, true)
    if not info or app ~= ctx.frontmostAppInfo().bundleId or wid ~= ctx.window.focusedWid() then return nil end
    if not text or text == "" then
        ctx.alert(ctx.t("alert.empty", "Clipboard is empty"))
        return nil
    end
    local out = text:match("^%s*(.-)%s*$")
    if ctx.opt("mode") == "newlinesToCommas" then
        out = out:gsub("\r", ""):gsub("\n", ",")
    end
    return out, info.concealed, { wid = wid, app = app, change = info.change }
end

return {
    api         = 1,
    id          = "plain_paste",

    options = {
        { key = "mode", type = "enum", default = "plainText",
          values = { "plainText", "newlinesToCommas" },
          labels = { "Plain text", "Newlines to commas" },
          label = "Transform" },
    },

    actions = {
        -- id "main" keeps the pre-multi-action stored trigger keys valid.
        { id = "main", label = "Paste as plain text", icon = "doc.on.clipboard",
          description = "Strip formatting from the clipboard text, then paste it "
              .. "with a synthesized ⌘V.",
          defaultTrigger = { type = "hotkey", mods = { "cmd", "shift" }, key = "v" },
          mnemonic = "⇧⌘V — the system's paste-and-match-style key",
          ---@param ctx Ctx
          run = function(ctx)
              local text, concealed, target = cleaned(ctx)
              if not text then return end
              local write = concealed and ctx.pasteboardWriteConcealed or ctx.pasteboardWrite
              local written = write(text)
              -- Windows returns the generation while it still owns the clipboard.
              -- Sample immediately on hosts that do not return one.
              if written == nil then
                  local info = ctx.pasteboardInfo()
                  if not info then return end
                  written = info.change
              end
              target.change = written
              -- Without the Accessibility grant macOS silently drops the
              -- synthesized cmd+v; the clipboard IS cleaned, so say so
              -- instead of appearing dead (and fire the system prompt).
              if not ctx.axTrusted() then
                  ctx.axPrompt()
                  ctx.alert(ctx.t("alert.cleaned",
                      "Clipboard cleaned -- paste with ⌘V (grant Accessibility to paste automatically)"))
                  return
              end
              -- The settle wait is load-bearing: the user is still holding
              -- cmd+shift from the trigger; synthesizing cmd+v immediately
              -- would merge into cmd+shift+v and re-trigger this action.
              ctx.afterSeconds(PASTE_SETTLE_SECONDS, function()
                  ctx.keyStroke({ "cmd" }, "v", target)
              end)
          end },
        { id = "type", label = "Type clipboard as keystrokes", icon = "keyboard",
          description = "Type the stripped clipboard text as keystrokes instead "
              .. "of pasting -- works in paste-blocking fields.",
          defaultTrigger = { type = "hotkey", mods = { "cmd", "alt", "ctrl" }, key = "y" },
          mnemonic = "Y = keYstrokes",
          ---@param ctx Ctx
          run = function(ctx)
              local text, _, target = cleaned(ctx)
              if not text then return end
              if not ctx.axTrusted() then
                  ctx.axPrompt()
                  ctx.alert(ctx.t("alert.axRequired",
                      "Typing needs the Accessibility permission -- grant %s in System Settings, then try again", ctx.appName))
                  return
              end
              ctx.typeText(text, target)
          end },
    },
}
