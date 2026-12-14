-- Step 4 hazards test (session test = mine), run by the host. Mines are the host's: a client copy does not
-- detonate, the host's mine hits player 2's character on the host and health.lua sends that hit to player 2.
--   1 a mine under player 2 (the host far away) -> player 2 loses health, the host does not; player 2 saw the boom
--   2 a mine under the host (player 2 far away) -> the host loses health, player 2 does not
-- Mines come from the game's own debug event (BP_HazardManager DbgActEvt_SPAWN_LANDMINE), the host brings one next
-- to a character and sets it off (a teleported character does not always trigger it, exp426/427).
-- Moving the other player away put it over a slope once: a fall (exp435/439); the target moves now. MINECHECK|<role>|...|bad=N lines; run_pair passes it when both say bad=0.
local Util = require("util")
local log, valid = Util.log, Util.valid

return function(ctx)
    local role, health = ctx.role, ctx.health
    local T = {}
    local t0 = nil
    local done = {}
    local bad = 0
    local mark = {}
    local known = {}
    local function once(k, f) if not done[k] then done[k] = true; f() end end
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("MINETEST %s: %s", what, ok and "ok" or "BAD")
    end
    local function hp() return health.state().health or -1 end
    local function setHp(v)
        local g = FindFirstOf("BP_ResourceManager_C").PlayerHealth
        g:Adjust(Util.localController(), v - g.Current)
        return g.Current
    end
    local function mine()
        local ch = nil
        pcall(function() ch = Util.localController().Pawn end)
        return ch
    end
    local function other()
        for _, ch in ipairs(FindAllOf("PDP_MainCharacter_C") or {}) do
            if valid(ch) and not ch:IsLocallyControlled() then return ch end
        end
    end
    local function rememberMines()
        known = {}
        for _, a in ipairs(FindAllOf("BP_Hazard_Landmine_C") or {}) do known[a:GetFName():ToString()] = true end
    end
    local function spawnMine()
        rememberMines()
        FindFirstOf("BP_HazardManager_C"):DbgActEvt_SPAWN_LANDMINE_Execute()
    end
    local function newMine()
        for _, a in ipairs(FindAllOf("BP_Hazard_Landmine_C") or {}) do
            if valid(a) and not known[a:GetFName():ToString()] then return a end
        end
    end
    local function send(text) PDC.send(0, "r", "mtest " .. text) end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "mtest " or role ~= "client" then return end
        local kind = e.data:match("^mtest (%S+)")
        if kind == "full" then
            log("MINETEST player 2 health set to %.1f", setHp(100))
        elseif kind == "mark" then
            mark.p2 = hp()
        elseif kind == "chk1" then
            check(hp() < (mark.p2 or 0) - 10, string.format("the mine at player 2 hurt player 2 (%.1f -> %.1f)", mark.p2 or -1, hp()))
            check(health.stats.hits >= 1, "player 2 got the hit from the host (" .. health.stats.hits .. ")")
            check(health.stats.booms >= 1, "player 2 played the explosion (" .. health.stats.booms .. ")")
        elseif kind == "chk2" then
            check(hp() >= (mark.p2 or 1000) - 3, string.format("the mine at the host did not hurt player 2 (%.1f -> %.1f)", mark.p2 or -1, hp()))
            check(health.stats.booms >= 2, "player 2 played the second explosion (" .. health.stats.booms .. ")")
            log("MINECHECK|client|bad=%d|hits=%d|booms=%d|dupes=%d", bad, health.stats.hits, health.stats.booms, health.stats.dupes)
            log("MINEDONE|client")
        end
    end

    -- the target character goes 8 m off, the mine is brought to it; the checks look at a few seconds
    -- around the explosion only (a zone can hurt both players a little all the time, exp433)
    local used = {}
    local function usableMine()
        local m = newMine()
        if m and not used[m:GetFName():ToString()] then return m end
        for _, a in ipairs(FindAllOf("BP_Hazard_Landmine_C") or {}) do
            local ok, l = pcall(function() return a:K2_GetActorLocation() end)
            if ok and valid(a) and not used[a:GetFName():ToString()] and math.abs(l.X) + math.abs(l.Y) > 100 then return a end
        end
    end
    -- the target walks off 8 m (it may slide or fall a little: only its own health), the mine comes 2 s later
    local function moveAway(target, from)
        local l = from:K2_GetActorLocation()
        target:K2_SetActorLocation({ X = l.X + 800, Y = l.Y, Z = l.Z + 30 }, false, {}, true)
    end
    local function bring(target)
        local m = usableMine()
        if not m then check(false, "a mine to use"); return end
        used[m:GetFName():ToString()] = true
        local l = target:K2_GetActorLocation()
        m:K2_SetActorLocation({ X = l.X + 100, Y = l.Y, Z = l.Z - 90 }, false, {}, true)
        mark.mine = m
        log("MINETEST mine %s brought next to %s", m:GetFName():ToString(), target:GetFName():ToString())
    end
    local function explode()
        if valid(mark.mine) then mark.mine:StartExplode() end
    end

    local STEPS = {
        { 6, "full", function() setHp(100); send("full") end },
        { 8, "spawn1", function() spawnMine() end },
        { 9, "away1", function() moveAway(other(), mine()) end },
        { 11, "bring1", function() bring(other()) end },
        { 12, "mark1", function() send("mark"); mark.host = hp() end },
        { 13, "off1", explode },
        { 18, "chk1", function()
            check(hp() >= mark.host - 3, string.format("the mine at player 2 did not hurt the host (%.1f -> %.1f)", mark.host, hp()))
            check(health.stats.forwarded >= 1, "the host sent player 2's hit (" .. health.stats.forwarded .. ")")
            send("chk1")
        end },
        { 20, "spawn2", function() spawnMine() end },
        { 21, "away2", function() moveAway(mine(), other()) end },
        { 23, "bring2", function() bring(mine()) end },
        { 24, "mark2", function() send("mark"); mark.host2 = hp() end },
        { 25, "off2", explode },
        { 30, "chk2", function()
            check(hp() < mark.host2 - 10, string.format("the mine at the host hurt the host (%.1f -> %.1f)", mark.host2, hp()))
            send("chk2")
            log("MINECHECK|host|bad=%d|forwarded=%d", bad, health.stats.forwarded)
            log("MINEDONE|host")
        end },
    }

    function T.tick(peers)
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not t0 then t0 = now; log("MINETEST start") end
        local t = (now - t0) / 1000
        for _, s in ipairs(STEPS) do
            if t >= s[1] then
                once(s[2], function()
                    local ok, err = pcall(s[3])
                    if not ok then check(false, "step " .. s[2] .. " ran (" .. tostring(err) .. ")") end
                end)
            end
        end
    end

    return T
end
