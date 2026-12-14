-- Step 4 health test (session test = health), run by the host; real falls are the damage (the host moves a
-- character up, it falls on its own):
--   1 separate health: player 2 falls -> only player 2 loses health; the host falls -> only the host
--   2 down: player 2 at 10 HP falls -> down, alive (>= 1 HP); falls again while down -> no damage
--   3 the host revives player 2 (stands next to it, "holds E") -> player 2 up with 20 % (60 % with a first aid item)
--   4 the host at 10 HP falls -> down; player 2 revives the host -> the host up with 20 % / 60 %
--   5 team death: both at 10 HP fall -> both down -> the game's death on the host, player 2 gets 20 % and never
--     dies in its own game (BPI_HandleDeath not called there)
-- HEALTHCHECK|<role>|...|bad=N lines, HEALTHDONE at the end; run_pair passes it when both say bad=0.
local Util = require("util")
local log, valid = Util.log, Util.valid

local DEATH = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:BPI_HandleDeath"

return function(ctx)
    local role, health = ctx.role, ctx.health
    local T = {}
    local t0 = nil
    local done = {}
    local bad = 0
    local deaths = 0
    local mark = {}               -- values remembered between steps
    local function once(k, f) if not done[k] then done[k] = true; f() end end
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("HEALTHTEST %s: %s", what, ok and "ok" or "BAD")
    end
    local function hp() return health.state().health or -1 end
    local function setHp(v)
        local rm = FindFirstOf("BP_ResourceManager_C")
        local g = rm.PlayerHealth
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
    local function lift(ch, dz)
        local l = ch:K2_GetActorLocation()
        ch:K2_SetActorLocation({ X = l.X, Y = l.Y, Z = l.Z + dz }, false, {}, true)
    end
    local function besides(ch, target)
        local l = target:K2_GetActorLocation()
        ch:K2_SetActorLocation({ X = l.X + 90, Y = l.Y, Z = l.Z + 20 }, false, {}, true)
    end
    local function send(text) PDC.send(0, "r", "htest " .. text) end
    local hookedDeath = false
    local function hookDeath()
        if hookedDeath or not StaticFindObject(DEATH) then return end
        hookedDeath = pcall(RegisterHook, DEATH, function()
            deaths = deaths + 1
            log("HEALTHTEST the game's death ran here (%d)", deaths)
        end)
    end

    -- player 2's side of each step
    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "htest " then return end
        if role ~= "client" then return end
        local kind, rest = e.data:match("^htest (%S+)%s*(.*)$")
        hookDeath()
        if kind == "full" then
            log("HEALTHTEST player 2 health set to %.1f", setHp(100))
        elseif kind == "low" then
            log("HEALTHTEST player 2 health set to %.1f", setHp(10))
        elseif kind == "mark" then
            mark[rest] = hp()
        elseif kind == "chk1" then
            check(hp() < (mark.before or 100) - 5, string.format("player 2's own fall took player 2's health (%.1f -> %.1f)", mark.before or -1, hp()))
            mark.afterOwn = hp()
        elseif kind == "chk1b" then
            -- (health regenerates by itself: "not touched" = not lower)
            check(hp() >= (mark.afterOwn or 1000) - 0.5, string.format("the host's fall did not touch player 2's health (%.1f -> %.1f)", mark.afterOwn or -1, hp()))
        elseif kind == "chk2" then
            local s = health.state()
            check(s.down, "player 2 is down after a lethal fall")
            check(hp() >= 0.9 and deaths == 0, string.format("player 2 alive (%.1f HP, deaths %d)", hp(), deaths))
            mark.downHp = hp()
        elseif kind == "chk2b" then
            check(hp() >= (mark.downHp or 1000) - 0.5, string.format("no damage while down (%.1f -> %.1f)", mark.downHp or -1, hp()))
        elseif kind == "chk3" then
            local s = health.state()
            check(not s.down, "player 2 up after the host's revive")
            check(hp() >= 19 and hp() <= 61, string.format("player 2 revived with 20 / 60 %% (%.1f)", hp()))
        elseif kind == "hold" then
            health.testHoldRevive = rest == "on"
        elseif kind == "final" then
            local s = health.state()
            check(s.dying or health.stats.teamDeaths >= 1, "player 2 got the team death")
            check(deaths == 0, string.format("player 2 never died in its own game (%d)", deaths))
            check(hp() >= 15, string.format("player 2 has its 20 %% after the team death (%.1f)", hp()))
            log("HEALTHCHECK|client|bad=%d|downs=%d|revives=%d|foreign=%d", bad, health.stats.downs, health.stats.revives,
                health.stats.foreign)
            log("HEALTHDONE|client")
        end
    end

    -- the host's timeline
    local STEPS = {
        { 6, "full", function() setHp(100); send("full") end },
        { 8, "mark1", function() send("mark before"); mark.host0 = hp() end },
        { 9, "p2fall", function() lift(other(), 1500) end },
        { 17, "chk1", function()
            check(hp() >= mark.host0 - 0.5, string.format("player 2's fall did not touch the host's health (%.1f -> %.1f)", mark.host0, hp()))
            send("chk1")
        end },
        { 18, "hostfall", function() mark.host1 = hp(); lift(mine(), 1300) end },   -- (1500 took 99.9 of 100: exp418; 1100 none: exp419)
        { 26, "chk1b", function()
            check(hp() < mark.host1 - 5, string.format("the host's own fall took the host's health (%.1f -> %.1f)", mark.host1, hp()))
            send("chk1b")
        end },
        { 27, "p2low", function() setHp(100); send("low") end },
        { 29, "p2down", function() lift(other(), 1800) end },
        { 43, "chk2", function()
            check(health.state().p2Down, "the host knows player 2 is down")
            send("chk2")
        end },
        { 44, "p2fallDown", function() lift(other(), 1500) end },
        { 52, "chk2b", function() send("chk2b") end },
        { 53, "toP2", function() besides(mine(), other()); health.testHoldRevive = true end },
        { 62, "chk3", function()
            health.testHoldRevive = false
            check(not health.state().p2Down, "the host revived player 2")
            send("chk3")
        end },
        { 64, "hostlow", function() setHp(10) end },
        { 65, "hostdown", function() lift(mine(), 1800) end },
        { 73, "chk4", function()
            check(health.state().down, "the host is down after a lethal fall")
            check(hp() >= 0.9 and deaths == 0, string.format("the host alive (%.1f HP)", hp()))
            besides(other(), mine())
            send("hold on")
        end },
        { 82, "chk4b", function()
            send("hold off")
            check(not health.state().down, "player 2 revived the host")
            check(hp() >= 19 and hp() <= 61, string.format("the host revived with 20 / 60 %% (%.1f)", hp()))
        end },
        { 84, "bothlow", function() setHp(10); send("low") end },
        { 86, "bothfall", function() lift(mine(), 1800); lift(other(), 1800) end },
        { 96, "final", function()
            check(health.stats.teamDeaths >= 1, "the team death ran on the host")
            send("final")
            log("HEALTHCHECK|host|bad=%d|downs=%d|revives=%d|teamDeaths=%d|deaths=%d", bad, health.stats.downs,
                health.stats.revives, health.stats.teamDeaths, deaths)
            log("HEALTHDONE|host")
        end },
    }

    function T.tick(peers)
        hookDeath()
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not t0 then t0 = now; log("HEALTHTEST start") end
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
