-- test/cases/plain_paste.lua -- plain_paste (rewrite the clipboard as trimmed plain
-- text; newlines-to-commas mode; empty-clipboard alert; settle-timed cmd+v; type mode).
--
-- Migrated from run.lua T13 (RUN_LUA_SPLIT_SPEC Phase 2). Hermetic: registers its own
-- feature and drives its own clipboard/timer timeline; freshWorld() + handle tripwire
-- keep it isolated. (The describe-localization asserts that used to lean on this
-- section's registration now register their own copy -- see
-- test/cases/_integration/describe_localization.lua.)

return {
    id = "plain_paste",
    ---@param t Harness
    run = function(t)
        local ok, fake, registry = t.ok, t.fake, t.registry

        registry.register(require("features.plain_paste"))
        registry.setEnabled("plain_paste", true)
        fake.frontmostId, fake.focusedWid = "test.editor", 41

        -- plainText mode: trims (and the string round-trip strips formatting)
        fake.settings["hammerdeck.opt.plain_paste.mode"] = "plainText"
        fake.pasteboard = "   padded text\t "
        fake.pressHotkey("v")
        ok(fake.pasteboard == "padded text", "plainText mode trims the clipboard")

        -- newlinesToCommas mode
        fake.settings["hammerdeck.opt.plain_paste.mode"] = "newlinesToCommas"
        fake.pasteboard = "a\nb\r\nc"
        fake.pressHotkey("v")
        ok(fake.pasteboard == "a,b,c", "newlinesToCommas mode joins lines with commas")

        -- empty clipboard: alert, no write
        fake.pasteboard = ""
        local alertsBefore = #fake.alerts
        fake.pressHotkey("v")
        ok(#fake.alerts == alertsBefore + 1, "empty clipboard alerts")
        ok(fake.pasteboard == "", "empty clipboard left unchanged")

        -- one behavior: clean, then a synthesized cmd+v after the settle wait
        -- (immediate synthesis would merge with the still-held trigger modifiers)
        fake.settings["hammerdeck.opt.plain_paste.mode"] = "plainText"
        fake.pasteboard = "  pasted for you  "
        local keysBefore = #fake.keyEvents
        fake.pressHotkey("v")
        ok(fake.pasteboard == "pasted for you" and #fake.keyEvents == keysBefore,
            "cleans immediately; the paste waits for the settle timer")
        fake.fireTimers("after", 0.5)
        local pasteKey = fake.keyEvents[#fake.keyEvents]
        ok(pasteKey.key == "v" and pasteKey.mods[1] == "cmd", "then pastes (cmd+v)")
        ok(#fake.keyEvents == keysBefore + 1, "only the latest generation is pasted")
        fake.pressHotkey("v")
        fake.focusedWid = 42
        fake.fireTimers("after", 0.5)
        ok(#fake.keyEvents == keysBefore + 1, "plain paste cancels on a window change")

        -- the "type" action types the cleaned clipboard as keystrokes
        fake.pasteboard = "  secret token\n"
        fake.pressHotkey("y")
        ok(fake.typedTexts[#fake.typedTexts] == "secret token",
            "type action types the trimmed clipboard as keystrokes")

        fake.copyText("  synthetic secret  ", true)
        keysBefore = #fake.keyEvents
        local typedBefore = #fake.typedTexts
        fake.pressHotkey("v")
        ok(#fake.keyEvents == keysBefore and fake.pasteboardConcealed,
            "stable concealed paste keeps the marker and waits")
        ok(fake.fireTimers("after", 0.5) == 1 and #fake.keyEvents == keysBefore + 1,
            "stable concealed paste sends one key after settling")
        fake.pressHotkey("y")
        ok(#fake.typedTexts == typedBefore + 1 and fake.typedTexts[#fake.typedTexts] == "synthetic secret",
            "stable concealed Type sends the cleaned text")

        local read = fake.adapter.pasteboardRead
        local sent = {}
        for _, nextApp in ipairs({ "test.editor", "test.other" }) do
            for _, hotkey in ipairs({ "v", "y" }) do
                fake.frontmostId, fake.focusedWid = "test.editor", 41
                fake.copyText("  synthetic secret  ", true)
                keysBefore, typedBefore = #fake.keyEvents, #fake.typedTexts
                fake.adapter.pasteboardRead = function()
                    fake.frontmostId, fake.focusedWid = nextApp, 42
                    return read()
                end
                fake.pressHotkey(hotkey)
                fake.adapter.pasteboardRead = read
                ok(fake.focusedWid == 42 and fake.frontmostId == nextApp,
                    "the concealed clipboard read changes focus")
                fake.fireTimers("after", 0.5)
                if #fake.keyEvents ~= keysBefore or #fake.typedTexts ~= typedBefore then
                    sent[#sent + 1] = hotkey .. " to " .. nextApp
                end
            end
        end
        fake.frontmostId, fake.focusedWid = "test.editor", 42
        fake.copyText("  secret token\n", false)
        ok(#sent == 0, "a focus change during the concealed read must cancel input: "
            .. table.concat(sent, ", "))

        local trusted = fake.adapter.axTrusted
        keysBefore, typedBefore = #fake.keyEvents, #fake.typedTexts
        fake.copyText("  synthetic secret  ", true)
        fake.adapter.axTrusted = function()
            fake.focusedWid = 43
            return true
        end
        fake.pressHotkey("y")
        fake.adapter.axTrusted = function()
            fake.copyText("replacement", true)
            return true
        end
        fake.pressHotkey("v")
        fake.adapter.axTrusted = trusted
        fake.fireTimers("after", 0.5)
        ok(fake.focusedWid == 43 and #fake.typedTexts == typedBefore,
            "Type keeps the original window through the permission check")
        ok(fake.pasteboard == "replacement" and #fake.keyEvents == keysBefore,
            "paste never adopts a replacement during the permission check")

        local write = fake.adapter.pasteboardWriteConcealed
        fake.adapter.pasteboardWriteConcealed = function(text)
            write(text)
            local written = fake.pasteboardChange
            fake.copyText("copy after write", false)
            return written
        end
        fake.pressHotkey("v")
        fake.adapter.pasteboardWriteConcealed = write
        fake.fireTimers("after", 0.5)
        ok(fake.pasteboard == "copy after write" and #fake.keyEvents == keysBefore,
            "paste checks the version returned by the host even before the first sample")

        registry.setEnabled("plain_paste", false)
        ok(registry.liveHandleCount() == 0 and fake.liveHandles == 0, "clean after plain_paste test")
    end,
}
