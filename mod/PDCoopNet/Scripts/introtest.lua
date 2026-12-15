-- Step 5 intro test (session test = intro), run by the host: the start of a new game, the way the game does it.
--   the host in the zone goes to the main menu (the game's own QuitToMenu) and starts a new story game there (the
--   save manager's own UserNewGame, slot 5 of the test copy: never the owner's saves) -> the intro map
--   (Narrative_Forest_OlympicOpening_Sentry_01), the host seated in the intro car, the opening's title cards
--   then in the intro map: the host listens, player 2 follows with its own character, player 2's game has exactly
--   one car (v1: its own copy of the intro car), player 2 is not inside the host (v1: both at the wheel) and rides
--   as passenger when the host is at the wheel; screenshots with the UI on both sides
--   skip: once the opening can be skipped, player 2 presses E (its controller's own Interact event) -> the opening
--   is skipped on both machines (cutscene.lua); player 2 still seated; screenshots again
-- INTROCHECK|<role>|...|bad=N lines, INTRODONE at the end. Run with -CarDrive 300 (time for two map loads).
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local INTRO = "OlympicOpening"
local SLOT = 5
local TIMEOUT = 240

return function(ctx)
    local role, cut = ctx.role, ctx.cutscene
    local T = {}
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("INTROTEST %s: %s", what, ok and "ok" or "BAD")
        return ok
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "itest " .. text) end end
    local function worldName()
        local w = UEHelpers.GetWorld()
        return valid(w) and w:GetFName():ToString() or "nil"
    end
    local function mine()
        local ch = nil
        pcall(function() ch = Util.localController().Pawn end)
        if valid(ch) and ch:GetClass():GetFName():ToString() == "PDP_MainCharacter_C" then return ch end
    end
    local function other()
        for _, ch in ipairs(FindAllOf("PDP_MainCharacter_C") or {}) do
            if valid(ch) and not ch:IsLocallyControlled() then return ch end
        end
    end
    local function cars()
        local n, names = 0, {}
        for _, c in ipairs(FindAllOf("BaseNewCar") or {}) do
            if valid(c) then n = n + 1; names[#names + 1] = c:GetFName():ToString() end
        end
        return n, table.concat(names, ",")
    end
    local function attached(ch)
        local a = false
        pcall(function() a = valid(ch:GetAttachParentActor()) end)
        return a
    end
    local function shot(tag)
        log("INTROTEST screenshot %s %s", role, tag)
        Util.console("shot showui")
    end

    -- ------------------------------------------------------------ player 2
    local p2 = { since = nil, world = nil, reported = false }
    local function clientTick()
        local w = worldName()
        if w ~= p2.world then p2.world, p2.since, p2.reported = w, PDC.now(), false end
        if not w:find(INTRO, 1, true) or p2.reported or PDC.now() - p2.since < 8000 then return end
        local me = mine()
        if not (me and other()) then return end
        p2.reported = true
        local n, names = cars()
        log("INTROTEST player 2 in %s: cars %d (%s), seated %s, can skip %s", w, n, names, tostring(attached(me)), tostring(cut.canSkip()))
        cut.probe("arrived")
        check(n == 1, string.format("player 2's game has exactly one car (%d: %s)", n, names))
        send(string.format("arrived %s %d %s", w, n, tostring(attached(me))))
        shot("arrived")
    end
    local function pressE()
        local pc = Util.localController()
        local ok, err = pcall(function() pc:InpActEvt_Interact_K2Node_InputActionEvent_46({ KeyName = FName("E") }) end)
        log("INTROTEST player 2 pressed E (controller's Interact) ok=%s %s", tostring(ok), ok and "" or tostring(err))
        if cut.stats.presses == 0 then
            -- the hooked event was the release one: press through the module as the hook would
            log("INTROTEST the hook did not see the press: pressing through cutscene.lua")
            cut.press()
        end
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "itest " then return end
        local kind, rest = e.data:match("^itest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "press" then pressE()
            elseif kind == "q" then
                local me = mine()
                send(string.format("r %s %s %s %d", rest, tostring(cut.canSkip()), tostring(me and attached(me)), cut.stats.skips))
                shot(rest)
                cut.probe(rest)
                ExecuteInGameThreadWithDelay(10000, function() cut.probe(rest .. "+10s"); shot(rest .. "+10s") end)
            elseif kind == "final" then
                log("INTROCHECK|client|bad=%d|skips=%d|presses=%d|got=%d", bad, cut.stats.skips, cut.stats.presses, cut.stats.got)
                log("INTRODONE|client")
            end
        elseif kind == "arrived" then
            local w, n, seated = rest:match("^(%S+) (%d+) (%S+)$")
            T.arrived = { world = w, cars = tonumber(n), seated = seated == "true", at = PDC.now() }
        elseif kind == "r" then
            local label, can, seated, skips = rest:match("^(%S+) (%S+) (%S+) (%d+)$")
            T.replies[label] = { can = can == "true", seated = seated == "true", skips = tonumber(skips) }
        end
    end

    -- ------------------------------------------------------------ host
    T.replies = {}
    local h = { stage = "start", t = nil }
    local function newGame(tries)
        if worldName() ~= "RB_MainMenu" then
            if tries < 30 then ExecuteInGameThreadWithDelay(2000, function() newGame(tries + 1) end)
            else check(false, "the host reached the main menu") ; h.stage = "final" end
            return
        end
        local mgr = nil
        for _, m in ipairs(FindAllOf("BaseSaveGameManager") or {}) do if valid(m) then mgr = m end end
        local ok, res = pcall(function() return mgr:UserNewGame(SLOT, 1) end)
        log("INTROTEST UserNewGame(slot %d, story) ok=%s result=%s", SLOT, tostring(ok), tostring(res))
        check(ok, "the host started a new game")
    end

    local function hostTick(peers)
        local w = worldName()
        local now = PDC.now()
        if h.stage == "start" then
            if next(peers) and other() and not w:find(INTRO, 1, true) then
                h.stage, h.t = "settle", now
                log("INTROTEST start in %s", w)
            end
        elseif h.stage == "settle" and now - h.t > 8000 then
            h.stage, h.t = "intro", now
            T.arrived = nil
            log("INTROTEST QuitToMenu from %s", w)
            local ok = pcall(function() StaticFindObject("/Script/PenDriverPro.Default__BaseSaveGameManager"):QuitToMenu(UEHelpers.GetWorldContextObject()) end)
            check(ok, "the host quit to the menu")
            ExecuteInGameThreadWithDelay(8000, function() newGame(0) end)
        elseif h.stage == "intro" then
            local a = T.arrived
            if w:find(INTRO, 1, true) and a and a.world == w and other() then
                local secs = (now - h.t) / 1000
                h.stage, h.t = "arrived", now
                log("INTROTEST both in %s, %.0f s after the quit to the menu", w, secs)
                local standalone = true
                pcall(function() standalone = UEHelpers.GetKismetSystemLibrary():IsStandalone(UEHelpers.GetWorldContextObject()) end)
                check(not standalone, "the host listens in " .. w)
                check(a.cars == 1, "player 2's game has exactly one car (" .. a.cars .. ")")
                local hc = nil
                pcall(function() hc = FindFirstOf("BP_MainCharacterManager_C").CharacterActor end)
                local o = other()
                if valid(hc) then
                    local l1, l2 = hc:K2_GetActorLocation(), o:K2_GetActorLocation()
                    local apart = math.sqrt((l1.X - l2.X) ^ 2 + (l1.Y - l2.Y) ^ 2 + (l1.Z - l2.Z) ^ 2)
                    check(apart > 40, string.format("player 2 is not inside the host (%.0f uu apart)", apart))
                    local hostIn, p2In = attached(hc), attached(o)
                    log("INTROTEST host seated %s, player 2 seated %s (host side), player 2 says %s", tostring(hostIn), tostring(p2In), tostring(a.seated))
                    if hostIn then check(p2In and a.seated, "the host is at the wheel and player 2 rides as passenger") end
                else
                    check(false, "the host's character found")
                end
                local n, names = cars()
                log("INTROTEST host cars %d (%s), can skip %s", n, names, tostring(cut.canSkip()))
                shot("arrived")
                cut.probe("arrived")
            elseif now - h.t > TIMEOUT * 1000 then
                check(false, string.format("both in the intro within %d s (host in %s, player 2 said %s)", TIMEOUT, w, a and a.world or "nothing"))
                h.stage = "final"
            end
        elseif h.stage == "arrived" then
            -- the opening can be skipped a few seconds in
            if cut.canSkip() then
                h.stage, h.t = "skip", now
                log("INTROTEST the opening can be skipped now: player 2 presses E")
                send("press")
            elseif now - h.t > 90000 then
                check(false, "the opening became skippable on the host")
                h.stage = "final"
            end
        elseif h.stage == "skip" and now - h.t > 6000 then
            h.stage, h.t = "skipcheck", now
            send("q after")
            shot("after")
            cut.probe("after")
            ExecuteInGameThreadWithDelay(10000, function() cut.probe("after+10s"); shot("after+10s") end)
        elseif h.stage == "skipcheck" and now - h.t > 2000 then
            local r = T.replies.after
            check(cut.stats.got >= 1 and cut.stats.skips >= 1, string.format("player 2's E skipped the opening on the host (got %d, skips %d)", cut.stats.got, cut.stats.skips))
            check(not cut.canSkip(), "the host's opening is over")
            if r then
                check(r.skips >= 1, "the opening was skipped on player 2's machine (" .. r.skips .. ")")
                check(not r.can, "player 2's opening is over")
                -- exp459/460: the opening's end put player 2 at the wheel on its own screen and out of the car on the host
                local o, hc = other(), nil
                pcall(function() hc = FindFirstOf("BP_MainCharacterManager_C").CharacterActor end)
                check(r.seated and o and attached(o), string.format("player 2 still rides as passenger after the skip (says %s, host sees %s)",
                    tostring(r.seated), tostring(o and attached(o))))
                if o and valid(hc) then
                    local l1, l2 = hc:K2_GetActorLocation(), o:K2_GetActorLocation()
                    local apart = math.sqrt((l1.X - l2.X) ^ 2 + (l1.Y - l2.Y) ^ 2 + (l1.Z - l2.Z) ^ 2)
                    check(apart > 40, string.format("after the skip player 2 is not inside the host (%.0f uu apart)", apart))
                end
            else
                check(false, "player 2 answered after the skip")
            end
            h.stage, h.t = "final", now
        elseif h.stage == "final" and now - h.t > 14000 then
            h.stage = "done"
            send("final")
            log("INTROCHECK|host|bad=%d|skips=%d|got=%d", bad, cut.stats.skips, cut.stats.got)
            log("INTRODONE|host")
        end
    end

    function T.tick(peers)
        if role == "host" then hostTick(peers) else clientTick() end
    end

    return T
end
