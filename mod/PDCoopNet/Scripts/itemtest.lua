-- Step 3 item test (session test = item), run by the host over the channel. Both players start at the same spot.
--   t=8   the host drops 6 resources of different kinds 6 m in front of itself (the game's SpawnItemActor; away from
--         the players, whose characters push loose items around under lag);
--   t=14  player 2 must have a mirror of each (by the host's item id), near the host's spot, and no hollow engine
--         copy of any host item;
--   ops, each checked 5-6 s later on both sides, by item id (zone events can throw other items around: exp384, an
--   anomaly scattered the host's inventory, a new rubber lay on the ground):
--     1 player 2 picks up the copper            -> gone from the host's world and from player 2's
--     2 the host picks up the glass             -> player 2's mirror gone
--     3 both pick up the rubber at once (the host first: it goes on receipt there) -> gone on both, the host denied
--       player 2, which loses its copy again (picked up once)
--     4 player 2 drops a piece of scrap steel   -> it is in the host's world and comes back to player 2 as a mirror
--   end: the test items still in the host's world (lead, fabric, magnet, the scrap) are mirrored on player 2, the
--   others are not.
-- ITEMCHECK|<role>|...|bad=N lines, ITEMDONE at the end; run_pair passes it when both say bad=0.
local Util = require("util")
local log, valid = Util.log, Util.valid

local KINDS = { "Copper", "Glass", "Rubber", "Lead", "Fabric", "Magnet" }
local function archOf(k) return "~Resources/Basic/Raw" .. k .. "/IA_Resource_Raw_" .. k .. ".IA_Resource_Raw_" .. k end
local SCRAP = "~Resources/Basic/RawSteel/IA_Resource_Raw_Scrap_Steel.IA_Resource_Raw_Scrap_Steel"
local NEAR = 150              -- uu: a mirror on the host item's spot (items settle and get pushed a little)

return function(ctx)
    local role, items = ctx.role, ctx.items
    local T = {}
    local t0 = nil
    local done = {}
    local function once(k, f) if not done[k] then done[k] = true; f() end end
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("ITEMTEST %s: %s", what, ok and "ok" or "BAD")
    end
    local ids = {}                -- kind -> host item id (both sides, from chk0)

    local function kindOf(arch)
        return arch and (arch:match("IA_Resource_Raw_(%a+)$") or arch:match("IA_Resource_Raw_(%a+_%a+)$"))
    end
    local function hostWorldById()
        local t = {}
        for _, e in ipairs(items.worldItems(false)) do t[e.id] = e end
        return t
    end
    local function myCharacter()
        local ch = nil
        pcall(function() ch = Util.localController().Pawn end)
        return ch
    end
    local function pickUp(actor)
        local me = myCharacter()
        return pcall(function() me["Pickup Actor"](me, actor, false) end)
    end
    -- engine copies of host items on player 2 (no item instance: must not exist). Only Role / bHidden / the class are
    -- read: anything that reaches into the missing instance crashes the game. The game's own event items (weather
    -- and such) stay replicated on purpose.
    local function hollowCount()
        local n = 0
        for _, a in ipairs(FindAllOf("ItemWorldManifestation") or {}) do
            local ok, r = pcall(function()
                return a.Role == 1 and not a.bHidden and a:GetClass():GetFName():ToString() ~= "BP_GameplayEventItem_World_C"
                    and not items.isHazard(a)
            end)
            if ok and r then n = n + 1 end
        end
        return n
    end
    local function mirrorNear(id, x, y)
        local m = items.mirrors()[id]
        return m ~= nil and valid(m.actor) and math.abs(m.x - x) + math.abs(m.y - y) < NEAR
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "itest " then return end
        local kind, rest = e.data:match("^itest (%S+)%s*(.*)$")
        if role ~= "client" then return end
        if kind == "start" then
            t0 = PDC.now(); log("ITEMTEST start from host")
        elseif kind == "chk0" then
            for spec in rest:gmatch("[^;]+") do
                local k, id, x, y = spec:match("^(%S+) (%S+) (%S+) (%S+)$")
                ids[k] = id
                check(mirrorNear(id, tonumber(x), tonumber(y)), string.format("mirror of the host's %s at %s,%s", k, x, y))
            end
            local h = hollowCount()
            check(h == 0, string.format("no hollow engine copies of host items (%d)", h))
        elseif kind == "pick" then
            local m = items.mirrors()[ids[rest] or ""]
            local ok = m ~= nil and valid(m.actor) and pickUp(m.actor)
            log("ITEMTEST player 2 picks up the %s: %s", rest, tostring(ok))
        elseif kind == "gone" then
            check(items.mirrors()[ids[rest] or ""] == nil, "player 2 has no mirror of the host's " .. rest)
        elseif kind == "denied" then
            check(items.stats.denies >= 1, "player 2 was denied the " .. rest)
            check(items.mirrors()[ids[rest] or ""] == nil, "player 2 has no mirror of the host's " .. rest)
        elseif kind == "drop" then
            local me = myCharacter()
            local l, f = me:K2_GetActorLocation(), me:GetActorForwardVector()
            local act = items.spawn(SCRAP, l.X - f.X * 150, l.Y - f.Y * 150, l.Z - 60, "")
            log("ITEMTEST player 2 drops scrap steel: %s", act and "spawned" or "FAILED")
        elseif kind == "final" then
            local still = {}
            for spec in rest:gmatch("[^;]+") do
                local k, id, x, y = spec:match("^(%S+) (%S+) (%S+) (%S+)$")
                still[id] = true
                check(mirrorNear(id, tonumber(x), tonumber(y)), "final: mirror of the host's " .. k)
            end
            for _, k in ipairs(KINDS) do
                local id = ids[k]
                if id and not still[id] then check(items.mirrors()[id] == nil, "final: no mirror of the gone " .. k) end
            end
            log("ITEMCHECK|client|bad=%d|denies=%d|purged=%d", bad, items.stats.denies, items.stats.purged)
            log("ITEMDONE|client")
        end
    end

    function T.tick(peers)
        if role ~= "host" then return end
        if not next(peers) then return end
        local now = PDC.now()
        if not t0 then t0 = now; PDC.send(0, "r", "itest start") end
        local t = (now - t0) / 1000
        if t >= 8 then
            once("spawn", function()
                local me = myCharacter()
                local l, f = me:K2_GetActorLocation(), me:GetActorForwardVector()
                local cx, cy = l.X + f.X * 600, l.Y + f.Y * 600
                for i, k in ipairs(KINDS) do
                    local a = (i - 1) / #KINDS * 2 * math.pi
                    local act = items.spawn(archOf(k), cx + math.cos(a) * 120, cy + math.sin(a) * 120, l.Z - 40, "")
                    log("ITEMTEST host dropped %s: %s", k, act and "ok" or "FAILED")
                end
            end)
        end
        if t >= 14 then
            once("chk0", function()
                local spec = {}
                local me = myCharacter():K2_GetActorLocation()
                -- this run's test items: the nearest of each kind to the host
                local best = {}
                for _, e in ipairs(items.worldItems(false)) do
                    local k = kindOf(e.arch)
                    if k then
                        local d = math.abs(e.x - me.X) + math.abs(e.y - me.Y)
                        if d < 2000 and (not best[k] or d < best[k].d) then best[k] = { e = e, d = d } end
                    end
                end
                for _, k in ipairs(KINDS) do
                    local b = best[k]
                    check(b ~= nil, "host has its " .. k)
                    if b then
                        ids[k] = b.e.id
                        spec[#spec + 1] = string.format("%s %s %.0f %.0f", k, b.e.id, b.e.x, b.e.y)
                    end
                end
                PDC.send(0, "r", "itest chk0 " .. table.concat(spec, ";"))
            end)
        end
        if t >= 16 then once("op1", function() PDC.send(0, "r", "itest pick Copper") end) end
        if t >= 22 then
            once("chk1", function()
                check(hostWorldById()[ids.Copper or ""] == nil, "player 2's pickup removed the host's copper")
                PDC.send(0, "r", "itest gone Copper")
            end)
        end
        if t >= 23 then
            once("op2", function()
                local e = hostWorldById()[ids.Glass or ""]
                local ok = e and pickUp(e.actor)
                log("ITEMTEST host picks up the glass: %s", tostring(ok))
            end)
        end
        if t >= 29 then
            once("chk2", function()
                check(hostWorldById()[ids.Glass or ""] == nil, "the host's glass is out of its world")
                PDC.send(0, "r", "itest gone Glass")
            end)
        end
        if t >= 30 then
            once("op3", function()
                PDC.send(0, "r", "itest pick Rubber")
                local e = hostWorldById()[ids.Rubber or ""]
                local ok = e and pickUp(e.actor)
                log("ITEMTEST host picks up the rubber as player 2 does: %s", tostring(ok))
            end)
        end
        if t >= 36 then
            once("chk3", function()
                check(hostWorldById()[ids.Rubber or ""] == nil, "the host's rubber is out of its world")
                check(items.stats.denies >= 1, "the host denied player 2 the rubber")
                PDC.send(0, "r", "itest denied Rubber")
            end)
        end
        if t >= 38 then once("op4", function() PDC.send(0, "r", "itest drop") end) end
        if t >= 44 then
            once("chk4", function()
                local found = nil
                for _, e in ipairs(items.worldItems(false)) do
                    if kindOf(e.arch) == "Scrap_Steel" then found = e end
                end
                check(found ~= nil, "player 2's drop is in the host's world")
                if found then ids.Scrap_Steel = found.id end
            end)
        end
        if t >= 47 then
            once("final", function()
                local w, spec = hostWorldById(), {}
                for _, k in ipairs({ "Copper", "Glass", "Rubber", "Lead", "Fabric", "Magnet", "Scrap_Steel" }) do
                    local e = w[ids[k] or ""]
                    if e then spec[#spec + 1] = string.format("%s %s %.0f %.0f", k, e.id, e.x, e.y) end
                end
                PDC.send(0, "r", "itest final " .. table.concat(spec, ";"))
                log("ITEMCHECK|host|bad=%d|takes=%d|denies=%d|drops=%d", bad, items.stats.takes, items.stats.denies,
                    items.stats.drops)
                log("ITEMDONE|host")
            end)
        end
    end

    return T
end
