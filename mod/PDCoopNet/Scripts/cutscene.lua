-- Cutscenes: the new-game opening (the story title cards in the intro map) is skipped with E, for both players.
-- Ported from v1 (cutscene.lua, exp232).
--   The intro map's level script skips the opening itself on Interact (E) while its CanSkip is set (it moves the
--   opening sequence to its end). The player controller binds Interact too, consumes the key and comes before the
--   level script in the input stack, so the press never reaches the level (v1 owner's playtest: nobody could skip).
--   The controller's own Interact input event is hooked (events, no polling; once per map, the Blueprint classes load
--   again with a map): a press of the local player while a level can skip goes to the level's own Interact event,
--   and the skip is sent to the other player ("cut skip"), so the opening ends on both machines together.
--   While a level can skip, E does nothing else (seats.lua asks C.skippable(): a riding player 2 stays seated).
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local LEVEL_INTERACT = "InpActEvt_Interact_K2Node_InputActionEvent_0"
local PC_PATH = "/Game/Systems/Controller/BP_PlayerController_MainCharacter.BP_PlayerController_MainCharacter_C:"
local PC_INTERACT = { "InpActEvt_Interact_K2Node_InputActionEvent_46", "InpActEvt_Interact_K2Node_InputActionEvent_45" }

return function(ctx)
    local role = ctx.role
    local C = { stats = { skips = 0, sent = 0, got = 0, presses = 0 } }
    local lastPress, lastSkipAt = -1e9, -1e9

    -- the current world's level script (the host had a second instance of the intro's level script class whose
    -- CanSkip never changed: exp459)
    local function skippableLevel()
        local l = nil
        pcall(function() l = UEHelpers.GetWorld().PersistentLevel.LevelScriptActor end)
        if not valid(l) then return nil end
        local ok, can = pcall(function() return l.CanSkip end)
        return (ok and can == true) and l or nil
    end
    function C.skippable() return skippableLevel() ~= nil or PDC.now() - lastSkipAt < 1500 end

    local function skipHere(why)
        local l = skippableLevel()
        if not l then log("CUTSCENE skip (%s): nothing to skip here", why); return false end
        local ok, err = pcall(function() l[LEVEL_INTERACT](l, { KeyName = FName("E") }) end)
        lastSkipAt = PDC.now()
        if ok then C.stats.skips = C.stats.skips + 1 end
        log("CUTSCENE opening skipped here (%s) ok=%s %s", why, tostring(ok), ok and "" or tostring(err))
        return ok
    end

    -- the local player pressed E (the controller's Interact event; tests call it too)
    function C.press()
        if not skippableLevel() or PDC.now() - lastPress < 1000 then return false end
        lastPress = PDC.now()
        C.stats.presses = C.stats.presses + 1
        local ok = skipHere("my E")
        if ok then
            for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "cut skip") end
            C.stats.sent = C.stats.sent + 1
        end
        return ok
    end

    function C.onMessage(e)
        if e.lane ~= "r" or e.data ~= "cut skip" then return end
        C.stats.got = C.stats.got + 1
        skipHere(role == "host" and "player 2's E" or "the host's E")
    end

    local hookedFor = nil
    function C.hookInput(worldName)
        if hookedFor == worldName then return end
        local any = false
        for _, fn in ipairs(PC_INTERACT) do if valid(StaticFindObject(PC_PATH .. fn)) then any = true end end
        if not any then return end
        hookedFor = worldName
        local n = 0
        for _, fn in ipairs(PC_INTERACT) do
            local ok = pcall(RegisterHook, PC_PATH .. fn, function(selfp)
                local local_ = false
                pcall(function() local_ = selfp:get():IsLocalController() end)
                if local_ then pcall(C.press) end
            end)
            if ok then n = n + 1 end
        end
        log("CUTSCENE E hooks on %s: %d", worldName, n)
    end

    -- for tests
    function C.canSkip() return skippableLevel() ~= nil end
    local probedClasses = {}
    -- diagnostics: what is on screen (camera fade, view target, widgets, sequences, level scripts)
    function C.probe(tag)
        local pc = Util.localController()
        pcall(function()
            local cm = pc.PlayerCameraManager
            local vt = "nil"
            pcall(function() vt = cm.ViewTarget.Target:GetFName():ToString() end)
            log("CUTPROBE %s camera fade=%.2f color=%.2f,%.2f,%.2f enable=%s view=%s", tag, cm.FadeAmount, cm.FadeColor.R,
                cm.FadeColor.G, cm.FadeColor.B, tostring(cm.bEnableFading), vt)
        end)
        local ws = {}
        for _, w in ipairs(FindAllOf("UserWidget") or {}) do
            local ok, on = pcall(function() return w:IsInViewport() and w:IsVisible() end)
            if ok and on then ws[#ws + 1] = w:GetClass():GetFName():ToString() end
        end
        log("CUTPROBE %s widgets on screen: %s", tag, table.concat(ws, ","))
        for _, s in ipairs(FindAllOf("LevelSequenceActor") or {}) do
            local playing, seq = "?", "?"
            pcall(function() playing = tostring(s.SequencePlayer:IsPlaying()) end)
            pcall(function() seq = s.LevelSequence:GetFName():ToString() end)
            log("CUTPROBE %s sequence %s (%s) playing=%s", tag, s:GetFName():ToString(), seq, playing)
        end
        for _, l in ipairs(FindAllOf("LevelScriptActor") or {}) do
            local can = "-"
            pcall(function() can = tostring(l.CanSkip) end)
            local cls = l:GetClass()
            local cname = cls:GetFName():ToString()
            log("CUTPROBE %s level %s CanSkip=%s", tag, cname, can)
            if can ~= "-" and not probedClasses[cname] then
                probedClasses[cname] = true
                local fns = {}
                pcall(function() cls:ForEachFunction(function(f) fns[#fns + 1] = f:GetFName():ToString() end) end)
                log("CUTPROBE level %s functions: %s", cname, table.concat(fns, ","))
                local props = {}
                pcall(function() cls:ForEachProperty(function(p) props[#props + 1] = p:GetFName():ToString() end) end)
                log("CUTPROBE level %s properties: %s", cname, table.concat(props, ","))
            end
        end
    end
    return C
end
