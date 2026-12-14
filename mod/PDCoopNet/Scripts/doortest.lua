-- Step 3 door test (session test = door), run by the host over the channel:
--   3 s after the start the host takes both players to one of its hinged doors, one on each side;
--   45 s after the start (worldrep sends the host's prefab doors within ~30 s) the host sends every door's state;
--   player 2 checks each against its own copy and says which doors it has (a replicated door exists on player 2
--   only within relevance); if none of those is an unlocked hinged door, the host unlocks one (the unlock must
--   reach player 2: lock hidden there too);
--   then 10 operations on unlocked hinged doors player 2 has, one after another: even ones the host's E, odd ones
--   player 2's E (the interact event, as the key runs it). Once the host's door stands still (at least 3 s after
--   the E) it must have changed; player 2 compares its door with the host's state once its own copy is settled
--   (still, the host's state applied), at most 5 s later.
-- DOORCHECK|<role>|... lines, DOORDONE at the end; run_pair passes it when both CHECK lines say bad=0.
local Util = require("util")
local log, valid = Util.log, Util.valid

local START, OPS, GAP = 45, 10, 5

return function(ctx)
    local role, doors = ctx.role, ctx.doors
    local T = {}
    local t0 = nil
    local done = {}
    local function once(k, f) if not done[k] then done[k] = true; f() end end
    local have = {}             -- host: doors player 2 has (where text), in the order it said so
    local res = { syncOk = 0, syncBad = 0, opOk = 0, opBad = 0, missing = 0 }
    local op = { k = 0, at = nil, door = nil, before = nil, lastDone = nil }   -- host: the operation under way
    local pending = {}          -- player 2: checks waiting for the door to settle
    local hold = nil            -- host: { {ch, p}, at }: players kept on the spot by the door for a while

    local function byWhere(w)
        local c, x, y, z = w:match("^(%S+) (%S+) (%S+) (%S+)$")
        if not c then return nil end
        x, y, z = tonumber(x), tonumber(y), tonumber(z)
        for _, d in ipairs(doors.list()) do
            if valid(d) and d:GetClass():GetFName():ToString() == c then
                local l = d:K2_GetActorLocation()
                if math.abs(l.X - x) + math.abs(l.Y - y) + math.abs(l.Z - z) < 40 then return d end
            end
        end
    end

    -- "state" texts equal within the door module's tolerances
    local function same(a, b)
        local va, vb = {}, {}
        for s in a:gmatch("%S+") do va[#va + 1] = tonumber(s) end
        for s in b:gmatch("%S+") do vb[#vb + 1] = tonumber(s) end
        if #va ~= #vb then return false end
        for i = 1, #va do
            local dv = va[i] - vb[i]
            if i >= 5 and i <= 7 then dv = (dv + 540) % 360 - 180 end
            local tol = (i == 1 or i == 8) and 0 or (i <= 4 and 1 or 0.5)
            if math.abs(dv) > tol then return false end
        end
        return true
    end

    -- player 2: judge one check; false = not yet (the door is still settling)
    local function judge(p, force)
        local c, x, y, z, st = p.rest:match("^(%S+) (%S+) (%S+) (%S+) (.*)$")
        local w = string.format("%s %s %s %s", c, x, y, z)
        local d = byWhere(w)
        if d and not force and not doors.settled(d) then return false end
        if not d then
            if p.kind == "chk" then res.opBad = res.opBad + 1; log("DOORTEST op door %s missing here", w) end
            res.missing = res.missing + 1
            return true
        end
        local mine = doors.stateText(d)
        local ok = same(mine, st)
        if ok and d.LockStrength == 0 and doors.lockShown(d) then ok = false; mine = mine .. " (lock still shown)" end
        if p.kind == "chk0" then
            if ok then res.syncOk = res.syncOk + 1 else res.syncBad = res.syncBad + 1 end
            PDC.send(0, "r", "dtest have " .. w)
        else
            if ok then res.opOk = res.opOk + 1 else res.opBad = res.opBad + 1 end
        end
        log("DOORTEST %s %s: host %s, here %s%s (%.1f s)", p.kind, w, st, mine, ok and "" or " BAD",
            (PDC.now() - p.at) / 1000)
        return true
    end

    -- a character's death ends the run for everyone (exp363/369): say so in the log
    local function hookDeath()
        local ok, err = pcall(RegisterHook, "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:BPI_HandleDeath",
            function(selfp)
                local ch = selfp:get()
                local l = valid(ch) and ch:K2_GetActorLocation()
                log("DOORTEST DEATH of %s (role %s) at %s", valid(ch) and ch:GetFName():ToString() or "?",
                    tostring(valid(ch) and ch.Role), l and string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z) or "?")
            end)
        log("DOORTEST death hook: %s", ok and "ok" or tostring(err))
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "dtest " then return end
        local kind, rest = e.data:match("^dtest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "start" then
                t0 = PDC.now(); log("DOORTEST start from host")
            elseif kind == "chk0" or kind == "chk" then
                pending[#pending + 1] = { kind = kind, rest = rest, at = PDC.now() }
            elseif kind == "tp" then
                local x, y, z = rest:match("^(%S+) (%S+) (%S+)$")
                local p = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) }
                local mine = Util.localController().Pawn
                pcall(function() mine:K2_SetActorLocation(p, false, {}, true) end)
                hold = { { ch = mine, p = p } }
                log("DOORTEST player 2 went to %s", rest)
            elseif kind == "use" then
                local d = byWhere(rest)
                if d then pcall(doors.use, d); log("DOORTEST player 2 pressed E on %s", rest) end
            elseif kind == "end" then
                for _, p in ipairs(pending) do judge(p, true) end
                pending = {}
                log("DOORCHECK|client|sync=%d|syncBad=%d|ops=%d|bad=%d|missing=%d", res.syncOk, res.syncBad, res.opOk,
                    res.syncBad + res.opBad, res.missing)
                log("DOORDONE|client")
            end
        elseif kind == "have" then
            have[#have + 1] = rest
        end
    end

    local function hostOps(now)
        -- hinged doors player 2 has (a sliding door stays open once opened), unlocked, in turn
        local function pool()
            local p = {}
            for _, w in ipairs(have) do
                local d = byWhere(w)
                if d and doors.hinged(d) and d.LockStrength == 0 then p[#p + 1] = w end
            end
            return p
        end
        if op.at then
            -- the operation under way: judged once the host's door stands still, at least 3 s after the E
            local d = byWhere(op.door)
            local age = now - op.at
            if age < 3000 or (d and doors.moving(d) and age < 8000) then return end
            local st = d and doors.stateText(d) or "gone"
            local changed = d and not same(st, op.before)
            if changed then res.opOk = res.opOk + 1 else res.opBad = res.opBad + 1 end
            log("DOORTEST op %d %s: %s -> %s (%s)", op.k, op.door, op.before, st, changed and "changed" or "NOT changed")
            PDC.send(0, "r", "dtest chk " .. op.door .. " " .. st)
            op.k, op.at, op.lastDone = op.k + 1, nil, now
            return
        end
        if op.k >= OPS then return end
        if op.lastDone and now - op.lastDone < GAP * 1000 - 3000 then return end
        local p = pool()
        if #p == 0 then
            log("DOORTEST op %d: no unlocked door player 2 has", op.k)
            res.opBad = res.opBad + 1
            op.k, op.lastDone = op.k + 1, now
            return
        end
        local w = p[op.k % #p + 1]
        local d = byWhere(w)
        op.door, op.before, op.at = w, doors.stateText(d), now
        if op.k % 2 == 0 then
            pcall(doors.use, d)
            log("DOORTEST op %d: host pressed E on %s", op.k, w)
        else
            PDC.send(0, "r", "dtest use " .. w)
            log("DOORTEST op %d: player 2 presses E on %s", op.k, w)
        end
    end

    function T.tick(peers)
        local now = PDC.now()
        once("death", hookDeath)
        if role == "client" then
            if hold and t0 and now - t0 < 25000 and now - (hold.at or 0) > 500 then
                hold.at = now
                for _, h in ipairs(hold) do
                    if valid(h.ch) then pcall(function() h.ch:K2_SetActorLocation(h.p, false, {}, true) end) end
                end
            end
            local left = {}
            for _, p in ipairs(pending) do
                if not judge(p, now - p.at > 5000) then left[#left + 1] = p end
            end
            pending = left
            return
        end
        if not next(peers) then return end
        if not t0 then t0 = now; PDC.send(0, "r", "dtest start") end
        local t = (now - t0) / 1000
        -- held on the spot until the zone around has streamed in (exp363: taken 780 m away, the host fell through
        -- the not yet loaded ground and the run ended in the garage)
        if t >= 3 and t < 25 and hold then
            if now - (hold.at or 0) > 500 then
                hold.at = now
                for _, h in ipairs(hold) do
                    if valid(h.ch) then pcall(function() h.ch:K2_SetActorLocation(h.p, false, {}, true) end) end
                end
            end
        end
        if t >= 3 then
            once("tp", function()
                -- the spawn point is random and prefab doors reach player 2 only within relevance: both players go
                -- to a hinged door of the host's, unlocked if there is one, one on each side (the side is along
                -- the door's right vector: the door opens away from whoever pressed E; exp360 put both on the
                -- hinge line and the side was a coin toss)
                local best, bestScore = nil, nil
                local me = nil
                pcall(function() me = Util.localController().Pawn:K2_GetActorLocation() end)
                for _, d in ipairs(doors.list()) do
                    if valid(d) and doors.hinged(d) then
                        local l = d:K2_GetActorLocation()
                        local score = me and (math.abs(l.X - me.X) + math.abs(l.Y - me.Y)) or 0
                        if d.LockStrength > 0 then score = score + 1e6 end   -- unlocked ones first
                        if not bestScore or score < bestScore then best, bestScore = d, score end
                    end
                end
                if not best then log("DOORTEST the host has no hinged door"); return end
                hold = {}
                local l, f = best:K2_GetActorLocation(), best:GetActorRightVector()
                -- each side moves its own character (exp363/369: the host moving player 2's character under lag
                -- fought player 2's own moves, a character died and the death ended the run for both)
                local pHost = { X = l.X + f.X * 250, Y = l.Y + f.Y * 250, Z = l.Z + 120 }
                local pTwo = { X = l.X - f.X * 250, Y = l.Y - f.Y * 250, Z = l.Z + 120 }
                local mine = Util.localController().Pawn
                pcall(function() mine:K2_SetActorLocation(pHost, false, {}, true) end)
                hold[#hold + 1] = { ch = mine, p = pHost }
                PDC.send(0, "r", string.format("dtest tp %.0f %.0f %.0f", pTwo.X, pTwo.Y, pTwo.Z))
                local i = 2
                log("DOORTEST %d players taken to %s", i, doors.where(best))
            end)
        end
        if t >= START then
            once("chk0", function()
                local n = 0
                for _, d in ipairs(doors.list()) do
                    if valid(d) and not doors.moving(d) then
                        PDC.send(0, "r", "dtest chk0 " .. doors.where(d) .. " " .. doors.stateText(d)); n = n + 1
                    end
                end
                log("DOORTEST host has %d doors, sent their state", n)
            end)
        end
        if t >= START + 2 then
            once("prep", function()
                for _, w in ipairs(have) do
                    local d = byWhere(w)
                    if d and doors.hinged(d) and d.LockStrength == 0 then return end
                end
                for _, w in ipairs(have) do
                    local d = byWhere(w)
                    if d and doors.hinged(d) then
                        pcall(function() d:ForceUnlockDoor() end)
                        log("DOORTEST host unlocked %s", w)
                        return
                    end
                end
            end)
        end
        if t >= START + 6 then hostOps(now) end
        if op.k >= OPS and op.lastDone and now - op.lastDone > 6000 then
            once("end", function()
                PDC.send(0, "r", "dtest end")
                log("DOORCHECK|host|doors=%d|have=%d|ops=%d|bad=%d", #doors.list(), #have, res.opOk, res.opBad)
                log("DOORDONE|host")
            end)
        end
    end

    return T
end
