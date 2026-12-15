-- Step 5 travel test (session test = travel), run by the host. Player 2 must follow every map change of the host:
--   leg 1: the game's own travel: a team death in the zone sends the host to RB_Garage
--   leg 2: an engine travel like the game's route: "open <zone>" without ?listen (PDCoopCore must add it)
-- After each leg: the host listens there (not standalone), player 2 is in the same map with its own character, the
-- host sees player 2's character where player 2 says it is, player 2 sees the host's; screenshots both ways.
-- TRAVELCHECK|<role>|...|bad=N lines, TRAVELDONE at the end; run_pair passes it when both say bad=0.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local LEG_TIMEOUT = 180   -- s from the travel to player 2 standing in the new map

return function(ctx)
    local role, health, map = ctx.role, ctx.health, ctx.map
    local T = {}
    local bad, arrivals = 0, 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("TRAVELTEST %s: %s", what, ok and "ok" or "BAD")
        return ok
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "ttest " .. text) end end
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
    local function loc(a)
        local l = a:K2_GetActorLocation()
        return l.X, l.Y, l.Z
    end
    local function shoot(tag)
        local pc, o = Util.localController(), other()
        if not (valid(pc) and o) then log("TRAVELSHOT %s: nothing to aim at", tag); return end
        local ok = pcall(function()
            local cam = pc.PlayerCameraManager:GetCameraLocation()
            local rot = UEHelpers.GetKismetMathLibrary():FindLookAtRotation(cam, o:K2_GetActorLocation())
            pc:SetControlRotation(rot)
        end)
        ExecuteInGameThreadWithDelay(400, function()
            log("TRAVELSHOT %s %s aim=%s at %s", role, tag, tostring(ok), Util.fmtLoc(o))
            Util.console("HighResShot 1")
        end)
    end

    -- ------------------------------------------------------------ player 2
    local p2 = { world = nil, since = nil, reported = {}, travelAt = nil, travels = 0 }
    local function clientTick()
        local w = worldName()
        if w ~= p2.world then p2.world, p2.since = w, PDC.now() end
        local key = w .. "#" .. p2.travels
        if w == "RB_MainMenu" or w == "nil" or w == "Untitled" or p2.reported[key] then return end
        -- 6 s in the new map with my own character and the host's in sight: report where I stand
        if PDC.now() - p2.since < 6000 then return end
        local me, o = mine(), other()
        if not (me and o) then return end
        p2.reported[key] = true
        arrivals = arrivals + 1
        local x, y, z = loc(me)
        local gap = p2.travelAt and (PDC.now() - p2.travelAt) / 1000 or -1
        log("TRAVELTEST player 2 in %s (arrival %d), %.0f s after the host left", w, arrivals, gap)
        check(me:IsLocallyControlled(), "player 2 controls its own character in " .. w)
        send(string.format("arrived %s %.0f %.0f %.0f", w, x, y, z))
        shoot(w)
    end

    function T.onMessage(e)
        if e.lane ~= "r" then return end
        if role == "client" and e.data:sub(1, 12) == "sess travel " then
            if not p2.travelAt or PDC.now() - p2.travelAt > 5000 then p2.travels = p2.travels + 1; p2.travelAt = PDC.now() end
            return
        end
        if e.data:sub(1, 6) ~= "ttest " then return end
        local kind, rest = e.data:match("^ttest (%S+)%s*(.*)$")
        if role == "client" and kind == "final" then
            check(arrivals >= 3, string.format("player 2 arrived in 3 maps (%d)", arrivals))
            log("TRAVELCHECK|client|arrivals=%d|bad=%d", arrivals, bad)
            log("TRAVELDONE|client")
        elseif role == "host" and kind == "arrived" then
            local w, x, y, z = rest:match("^(%S+) (%S+) (%S+) (%S+)$")
            T.arrived = { world = w, x = tonumber(x), y = tonumber(y), z = tonumber(z), at = PDC.now() }
        end
    end

    -- ------------------------------------------------------------ host
    local h = { stage = "start", t = nil, leg = 0 }
    local function legDone()
        local w = worldName()
        local a = T.arrived
        if not (a and a.world == w) then return false end
        local o = other()
        if not o then return false end
        local standalone = true
        pcall(function() standalone = UEHelpers.GetKismetSystemLibrary():IsStandalone(UEHelpers.GetWorldContextObject()) end)
        local x, y, z = loc(o)
        local d = math.sqrt((x - a.x) ^ 2 + (y - a.y) ^ 2 + (z - a.z) ^ 2)
        local secs = (PDC.now() - h.t) / 1000
        log("TRAVELTEST leg %d: player 2 in %s %.0f s after the travel started", h.leg, w, secs)
        check(not standalone, "the host listens in " .. w)
        check(d < 150, string.format("the host sees player 2's character where player 2 is (%.0f uu off)", d))
        check(secs < LEG_TIMEOUT, string.format("player 2 followed within %d s (%.0f s)", LEG_TIMEOUT, secs))
        -- (exp449: after the travel player 2's character sat at the wheel inside the host's, 3-9 uu apart)
        local hc = nil
        pcall(function() hc = FindFirstOf("BP_MainCharacterManager_C").CharacterActor end)
        if valid(hc) then
            local hx, hy, hz = loc(hc)
            local apart = math.sqrt((x - hx) ^ 2 + (y - hy) ^ 2 + (z - hz) ^ 2)
            check(apart > 60, string.format("player 2's character is not inside the host's (%.0f uu apart)", apart))
            -- the host arrives at the wheel: player 2 rides along as passenger (seats.lua)
            local hostIn, p2In = false, false
            pcall(function() hostIn = valid(hc:GetAttachParentActor()) end)
            pcall(function() p2In = valid(o:GetAttachParentActor()) end)
            if hostIn then check(p2In, "the host is at the wheel and player 2 rides along as passenger") end
        else
            check(false, "the host's character found")
        end
        shoot(w)
        T.arrived = nil
        return true
    end

    local function hostTick(peers)
        local w = worldName()
        local now = PDC.now()
        if h.stage == "start" then
            if next(peers) and other() and w ~= "RB_MainMenu" then
                h.stage, h.t = "settle", now
                log("TRAVELTEST start in %s", w)
            end
        elseif h.stage == "settle" and now - h.t > 10000 then
            -- leg 1: the game's own travel (team death -> garage)
            h.stage, h.t, h.leg = "leg1", now, 1
            T.arrived = nil
            log("TRAVELTEST leg 1: team death in %s", w)
            health.teamDeath("travel test")
        elseif h.stage == "leg1" then
            if w == "RB_Garage" and legDone() then h.stage, h.t = "garage", now
            elseif now - h.t > LEG_TIMEOUT * 1000 then check(false, "leg 1 finished in time (host in " .. w .. ")"); h.stage = "final" end
        elseif h.stage == "garage" and now - h.t > 8000 then
            -- leg 2: an engine travel without ?listen, as the route makes it
            h.stage, h.t, h.leg = "leg2", now, 2
            T.arrived = nil
            log("TRAVELTEST leg 2: open %s (no listen)", map)
            Util.console("open " .. map)
        elseif h.stage == "leg2" then
            if w ~= "RB_Garage" and legDone() then h.stage, h.t = "zone", now
            elseif now - h.t > LEG_TIMEOUT * 1000 then check(false, "leg 2 finished in time (host in " .. w .. ")"); h.stage = "final" end
        elseif h.stage == "zone" and now - h.t > 5000 then
            h.stage = "final"
        elseif h.stage == "final" then
            h.stage = "done"
            send("final")
            log("TRAVELCHECK|host|legs=%d|bad=%d", h.leg, bad)
            log("TRAVELDONE|host")
        end
    end

    function T.tick(peers)
        if role == "host" then hostTick(peers) else clientTick() end
    end

    return T
end
