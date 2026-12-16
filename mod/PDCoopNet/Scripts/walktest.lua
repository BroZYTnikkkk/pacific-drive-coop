-- Test only (session.txt: test = walk). Step 1 exit test: both players walk in turns; each side checks that the other
-- player's body is where that player really is (positions exchanged over our channel), that it moved while walking,
-- and takes screenshots of it (HighResShot -> <copy>/PenDriverPro/Saved/Screenshots/WindowsNoEditor).
-- Timeline after both are in (the host asks "walk 0" on the reliable lane until player 2 answers "walk ack"; t in
-- seconds from that start):
--   0..6 player 2 walks (3 s forward, 3 s back), the host watches until 9 (the start message and the movement
--        both arrive late under lag); shot at 3 s
--   9..15 the host walks, player 2 watches until 18; shot at 12 s
--   19 both still: exchange positions, compare (WALKCHECK lines); 22 done (WALKDONE)
-- selfMoved: how far this side really got from its start (what the other side should see as otherMoved).
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid, objName = Util.log, Util.valid, Util.objName

local CHARACTER_CLASS = "PDP_MainCharacter_C"

return function(ctx)
    local role = ctx.role
    local T = {}
    local t0 = nil
    local done = {}
    local seen = { maxDist = 0, start = nil }
    local own = { maxDist = 0, start = nil }
    local peer = nil
    local remoteReport = {}   -- phase -> {x,y,z} the other side says it is at

    local function now() return PDC.now() / 1000 end

    local function me()
        local pc = Util.localController()
        return (valid(pc) and valid(pc.Pawn)) and pc.Pawn or nil
    end

    local function other()
        local m = me()
        for _, ch in ipairs(FindAllOf(CHARACTER_CLASS) or {}) do
            if valid(ch) and not (m and ch:GetFullName() == m:GetFullName()) then return ch end
        end
    end

    -- by the clock (the loop runs at the game's frame rate, not every 16 ms), along a direction fixed at the start
    -- (the character turns to its velocity, so its own forward vector flips while walking back)
    local function walk(seconds)
        local p0 = me()
        log("WALK %s start pawn=%s", role, objName(p0))
        if not p0 then return end
        local f = p0:GetActorForwardVector()
        local start = now()
        local from = p0:K2_GetActorLocation()
        local turned = false
        local nextLog = 0
        local handle
        handle = LoopInGameThreadWithDelay(16, function()
            local e = now() - start
            local p = me()
            if e >= nextLog then
                nextLog = nextLog + 1
                pcall(function()
                    local pc = Util.localController()
                    local v = p:GetVelocity()
                    log("WALK %s t=%.1f pawn=%s at %s speed=%.0f moveIgnored=%s mode=%s", role, e, objName(p),
                        Util.fmtLoc(p), math.sqrt(v.X * v.X + v.Y * v.Y), tostring(pc:IsMoveInputIgnored()),
                        tostring(p.CharacterMovement.MovementMode))
                end)
            end
            if e >= seconds then CancelDelayedAction(handle); return end
            -- facing a wall (exp308: 30 uu/s forward): after 1 s with less than 100 uu, start over the other way
            if p and not turned and e >= 1 then
                turned = true
                local l = p:K2_GetActorLocation()
                if math.sqrt((l.X - from.X) ^ 2 + (l.Y - from.Y) ^ 2) < 100 then
                    log("WALK %s blocked, turning around", role)
                    f = { X = -f.X, Y = -f.Y }
                    start = now()
                    e = 0
                end
            end
            if p then
                local dir = e < seconds / 2 and 1 or -1
                p:AddMovementInput({ X = f.X * dir, Y = f.Y * dir, Z = 0 }, 1.0, true)
            end
        end)
    end

    local function aimAndShoot(tag)
        local pc = Util.localController()
        local o = other()
        if not (valid(pc) and o) then log("WALKSHOT %s: nothing to aim at", tag); return end
        local cam = pc.PlayerCameraManager:GetCameraLocation()
        local target = o:K2_GetActorLocation()
        local rot = UEHelpers.GetKismetMathLibrary():FindLookAtRotation(cam, target)
        pc:SetControlRotation(rot)
        ExecuteInGameThreadWithDelay(300, function()
            log("WALKSHOT %s %s at %s", role, tag, Util.fmtLoc(o))
            Util.console("HighResShot 1")
        end)
    end

    local function once(key, fn)
        if done[key] then return end
        done[key] = true
        fn()
    end

    local function watchOther()
        local o = other()
        if not o then return end
        local l = o:K2_GetActorLocation()
        if not seen.start then seen.start = l end
        local d = math.sqrt((l.X - seen.start.X) ^ 2 + (l.Y - seen.start.Y) ^ 2)
        if d > seen.maxDist then seen.maxDist = d end
    end

    local function watchSelf()
        local m = me()
        if not m then return end
        local l = m:K2_GetActorLocation()
        if not own.start then own.start = l end
        local d = math.sqrt((l.X - own.start.X) ^ 2 + (l.Y - own.start.Y) ^ 2)
        if d > own.maxDist then own.maxDist = d end
    end

    -- The start is a handshake: the host repeats "walk 0" until player 2 answers "walk ack", and both count from
    -- there. A slow second PC (exp492: the laptop still loading the map) got the start 10 s late, walked after the
    -- host had stopped watching and reported after the host had checked.
    function T.onMessage(e)
        if e.lane ~= "r" then return end
        if e.data == "walk ack" and role == "host" and not t0 then
            t0 = now()
            log("WALKTEST start (player 2 is ready)")
            return
        end
        local start = e.data:match("^walk (%S+)")
        if start and start ~= "ack" and role == "client" then
            if not me() then return end   -- not in the map yet: the host asks again
            PDC.send(0, "r", "walk ack")
            if not t0 then
                t0 = now()
                log("WALKTEST start from host")
            end
        end
        local phase, x, y, z = e.data:match("^wpos (%S+) (%S+) (%S+) (%S+)")
        if phase then remoteReport[phase] = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
    end

    function T.tick(peers)
        peer = peers
        if not t0 then
            if role == "host" and #(FindAllOf(CHARACTER_CLASS) or {}) >= 2 and next(peers) then
                once("start", function()
                    -- let player 2 settle for 5 s after its character appears, then ask every 2 s until it answers
                    local handle
                    ExecuteInGameThreadWithDelay(5000, function()
                        log("WALKTEST asking player 2 to start")
                        PDC.send(0, "r", "walk 0")
                        handle = LoopInGameThreadWithDelay(2000, function()
                            if t0 then CancelDelayedAction(handle); return end
                            PDC.send(0, "r", "walk 0")
                        end)
                    end)
                end)
            end
            return
        end
        local t = now() - t0
        if role == "client" then
            if t >= 0 then once("walk2", function() walk(6) end) end
            if t < 9 then watchSelf() end
            if t >= 9 and t < 18 then watchOther() end
            if t >= 12 then once("shot2", function() aimAndShoot("host-walking") end) end
        else
            if t < 9 then watchOther() end
            if t >= 3 then once("shot1", function() aimAndShoot("p2-walking") end) end
            if t >= 9 then once("walk1", function() walk(6) end) end
            if t >= 9 and t < 18 then watchSelf() end
        end
        if t >= 19 then
            once("report", function()
                local m = me()
                if m then
                    local l = m:K2_GetActorLocation()
                    PDC.send(0, "r", string.format("wpos end %.1f %.1f %.1f", l.X, l.Y, l.Z))
                end
            end)
        end
        if t >= 22 then
            once("check", function()
                local o = other()
                local r = remoteReport["end"]
                local err = -1
                if o and r then
                    local l = o:K2_GetActorLocation()
                    err = math.sqrt((l.X - r.X) ^ 2 + (l.Y - r.Y) ^ 2 + (l.Z - r.Z) ^ 2)
                end
                log("WALKCHECK|%s|otherMoved=%.0f|posError=%.1f|selfMoved=%.0f|other=%s", role, seen.maxDist, err,
                    own.maxDist, objName(o))
                log("WALKDONE|%s", role)
            end)
        end
    end

    return T
end
