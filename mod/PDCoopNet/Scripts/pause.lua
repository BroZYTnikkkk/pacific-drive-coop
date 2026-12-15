-- Pause: one real pause for both players (owner, v1: "pause for real, not a block"). Ported from v1's pause.lua.
-- The game pauses through BP_UIManager.PauseGame(reason, paused, out Success): it keeps PauseStates (reason -> bool)
-- and calls GameplayStatics.SetGamePaused; the pause menu ('pausemenu') shows only when that succeeds. Reasons in the
-- game: 'pausemenu' and 'pauseforlogbook' (the logbook, with the "pause in menus" setting).
--  - Host: the world pauses while the host's or player 2's pause menu is open (our reason 'PDCoopPartner' for player
--    2's); the logbook does not pause the world while player 2 is connected. A paused host world replicates nothing,
--    so the host sends the state itself: "pause s <0|1> <host|p2|both|->" (on change, every 5 s while paused).
--  - Player 2: SetGamePaused always fails on a client (no game mode), so its menu never opened: the PauseGame hook
--    reports success, sends "pause m <0|1>"; its own world pauses from the host's message (the persistent level's
--    WorldSettings.PauserPlayerState, the engine's own paused state) with a note on screen.
--  - Crash 0x178 (v1, four dumps): the pause menu runs PenDriverViewportClient:ClearAllPressedInputs, which ticks
--    every controller of the world; a remote player's controller on the host has no PlayerInput (null read). The host
--    gives each remote controller a PlayerInput of its own (no keys, does nothing).
-- UE4SS runs the Lua callback of a Blueprint function after its body (PauseStates already updated, Success already
-- written: the callback can still change it), and that of a native function before it. SetGamePaused fails when
-- the world already is in the asked state, so with a partner the pause menu's call always reports success.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local UIM = "/Game/Systems/Managers/BP_UIManager.BP_UIManager_C"
local PARTNER = "PDCoopPartner"
local NOTE = "PDCoopPause"

return function(ctx)
    local role = ctx.role
    local P = { stats = { hostSent = 0, applied = 0, menus = 0 } }
    local hookedUim, hookedSgp = false, false
    local uimFnAddr, uimIds = nil, nil   -- the hooked PauseGame (a reloaded class gets a new function: hook it again)
    local partnerWants = false      -- host: player 2's pause menu is open
    local sentState, resendAt = nil, 0
    local lastCmd = nil             -- player 2: last "pause m" sent
    local applied, appliedWho = false, nil
    local myMenu = false            -- player 2: its own pause menu is open
    local inputGiven = {}

    local function peersPresent() return next(ctx.peers()) ~= nil end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", text) end end
    local function uiManager() return FindFirstOf("BP_UIManager_C") end
    local function reasons()
        local r = {}
        local u = uiManager()
        if valid(u) then
            pcall(function() u.PauseStates:ForEach(function(k, v) r[k:get():ToString():lower()] = v:get() end) end)
        end
        return r
    end
    local function say(text)
        -- the HUD's own warning lists (transient widgets, not Blueprint templates; the host's note did not show on
        -- the one found first, exp462: every one gets it)
        local n, okAll, names = 0, true, {}
        for _, wl in ipairs(FindAllOf("UMG_Feedback_WarningList_C") or {}) do
            if valid(wl) and wl:GetFullName():find("Transient", 1, true) then
                n = n + 1
                local vis = "?"
                pcall(function() vis = tostring(wl:IsVisible()) end)
                names[#names + 1] = wl:GetFName():ToString() .. "/" .. vis
                local ok = pcall(function()
                    wl:SetVisibility(4)
                    wl["Close Message"](wl, FName(NOTE))
                    if text then wl["Add Message"](wl, FText(text), 1, FName(NOTE), nil) end
                end)
                okAll = okAll and ok
            end
        end
        log("PAUSE note %s: ok=%s on %d list(s) %s", tostring(text), tostring(okAll), n, table.concat(names, ","))
    end
    local function worldSettings()
        local ws = nil
        pcall(function() ws = UEHelpers.GetWorld().PersistentLevel.WorldSettings end)
        return valid(ws) and ws or nil
    end

    -- ------------------------------------------------------------ host
    local function hostState()
        local r = reasons()
        local host, p2 = r.pausemenu == true, r[PARTNER:lower()] == true
        local who = (host and p2) and "both" or (host and "host" or (p2 and "p2" or "-"))
        return string.format("pause s %d %s", (host or p2) and 1 or 0, who)
    end
    local function hostBroadcast(force)
        local st = hostState()
        if st ~= sentState or force then
            if st ~= sentState then log("PAUSE state %s", st) end
            sentState = st
            P.stats.hostSent = P.stats.hostSent + 1
            send(st)
        end
    end
    -- the host sees the same note while only player 2's menu holds the world
    local lastNote = nil
    local function hostNote()
        local r = reasons()
        local want = r[PARTNER:lower()] == true and r.pausemenu ~= true
        if want == lastNote then return end
        lastNote = want
        say(want and "Co-op: your partner paused the game." or nil)
    end
    local function setPartner(want)
        partnerWants = want
        local u = uiManager()
        if not valid(u) then return end
        local ok, err = pcall(function() u:PauseGame(FName(PARTNER), want, {}) end)
        log("PAUSE partner %s ok=%s %s", want and "paused" or "resumed", tostring(ok), ok and "" or tostring(err))
        hostBroadcast()
        hostNote()
    end
    local function ensureRemotePlayerInput()
        local cls = nil
        for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
            if valid(pc) and not pc:IsLocalController() then
                local has = false
                pcall(function() has = valid(pc.PlayerInput) end)
                if not has then
                    if not cls then
                        pcall(function() cls = Util.localController().PlayerInput:GetClass() end)
                        cls = cls or StaticFindObject("/Script/Engine.PlayerInput")
                    end
                    local ok, err = pcall(function() pc.PlayerInput = StaticConstructObject(cls, pc) end)
                    local name = pc:GetFullName()
                    if not ok or not inputGiven[name] then
                        inputGiven[name] = true
                        log("PAUSE PlayerInput for remote controller %s ok=%s %s", Util.objName(pc), tostring(ok), ok and "" or tostring(err))
                    end
                end
            end
        end
    end

    local function onPauseGame(selfp, reason, paused, success)
        local r = ""
        pcall(function() r = reason:get():ToString():lower() end)
        if role == "host" then
            if not peersPresent() then return end
            -- the engine reports failure when the world already is in that state (the partner's menu keeps it
            -- paused): the host's menu then neither opened nor closed (v1 exp246)
            if r == "pausemenu" then pcall(function() success:set(true) end) end
            hostBroadcast()
            hostNote()
            return
        end
        if r ~= "pausemenu" then return end
        local want = false
        pcall(function() want = paused:get() end)
        -- the menu opens / closes only on success; the world pause itself comes from the host
        pcall(function() success:set(true) end)
        myMenu = want
        local cmd = want and "1" or "0"
        if cmd ~= lastCmd then
            lastCmd = cmd
            P.stats.menus = P.stats.menus + 1
            send("pause m " .. cmd)
            log("PAUSE my pause menu %s", want and "opened" or "closed")
        end
        if want then say(nil)
        elseif applied and (appliedWho == "host" or appliedWho == "both") then say("Co-op: your partner paused the game.") end
    end

    local function hooks()
        local fn = StaticFindObject(UIM .. ":PauseGame")
        local addr = (fn and fn:IsValid()) and fn:GetAddress() or nil
        if addr and addr ~= uimFnAddr then
            if uimIds then pcall(UnregisterHook, UIM .. ":PauseGame", uimIds[1], uimIds[2]) end
            local ok, pre, post = pcall(RegisterHook, UIM .. ":PauseGame", function(...)
                local okC, err = pcall(onPauseGame, ...)
                if not okC then log("PAUSE hook error: %s", tostring(err)) end
            end)
            hookedUim, uimFnAddr, uimIds = ok, addr, ok and { pre, post } or nil
            log("PAUSE hook PauseGame: %s", tostring(ok))
        end
        if role == "host" and not hookedSgp then
            -- the world pause itself: with a partner connected only the two pause menus count
            hookedSgp = pcall(RegisterHook, "/Script/Engine.GameplayStatics:SetGamePaused", function(_, _, paused)
                if not peersPresent() then return end
                local r = reasons()
                local want = r.pausemenu == true or r[PARTNER:lower()] == true
                local asked = false
                pcall(function() asked = paused:get() end)
                if asked ~= want then
                    pcall(function() paused:set(want) end)
                    log("PAUSE world pause %s -> %s (menus: host %s, player 2 %s)", tostring(asked), tostring(want),
                        tostring(r.pausemenu == true), tostring(r[PARTNER:lower()] == true))
                end
            end)
            log("PAUSE hook SetGamePaused: %s", tostring(hookedSgp))
        end
    end

    -- ------------------------------------------------------------ player 2
    local function applyLocal(paused, who)
        local ws = worldSettings()
        if not valid(ws) then return end
        local ps = nil
        if paused then
            for _, p in ipairs(FindAllOf("PlayerState") or {}) do if valid(p) and not ps then ps = p end end
        end
        local ok, err = pcall(function() ws.PauserPlayerState = ps end)
        applied, appliedWho = paused, who
        P.stats.applied = P.stats.applied + 1
        log("PAUSE here %s (%s) ok=%s %s", paused and "paused" or "resumed", who, tostring(ok), ok and "" or tostring(err))
        if paused and (who == "host" or who == "both") and not myMenu then say("Co-op: your partner paused the game.")
        else say(nil) end
    end

    function P.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "pause " then return end
        local kind, a, b = e.data:match("^pause (%S+) (%S+)%s*(%S*)$")
        if role == "host" and kind == "m" then
            setPartner(a == "1")
        elseif role == "client" and kind == "s" then
            local want = a == "1"
            if want ~= applied or b ~= appliedWho then applyLocal(want, b) end
        end
    end

    function P.tick()
        hooks()
        if role ~= "host" then return end
        ensureRemotePlayerInput()
        if partnerWants and not peersPresent() then
            log("PAUSE player 2 left with its pause menu open")
            setPartner(false)
        elseif (reasons()[PARTNER:lower()] == true) ~= partnerWants and valid(uiManager()) then
            setPartner(partnerWants)
        end
        if sentState and sentState:sub(1, 9) == "pause s 1" and PDC.now() >= resendAt then
            resendAt = PDC.now() + 5000
            hostBroadcast(true)
        end
    end

    function P.state() return { applied = applied, who = appliedWho, myMenu = myMenu, reasons = reasons() } end

    -- a new map: nothing paused
    function P.reset()
        if applied then pcall(applyLocal, false, "map change") end
        applied, appliedWho, myMenu, lastCmd, partnerWants, sentState = false, nil, false, nil, false, nil
    end
    return P
end
