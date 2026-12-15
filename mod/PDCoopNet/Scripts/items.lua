-- World items (loose loot on the ground): the host's are the truth, each is picked up once.
--
-- The game replicates item actors on its own, but only the actor: on player 2 a host item is a hollow copy without
-- its item instance, and touching that instance crashes the game (exp379: one Lua read of Instance.Archetype on such
-- a copy killed player 2's game; v1 saw the same). So the host takes its world items off engine replication and
-- player 2 keeps a real local copy ("mirror") of each one, made by the game's own SpawnItemActor:
--   host:     4 times a second it lists its world items (a class lookup of item actors only, a few dozen in a zone)
--             and sends what changed: A (new: archetype, transform, state), M (moved), S (state), D (gone);
--             everything again to a player who joins ("ireset" first).
--   player 2: spawns / moves / removes its mirrors. Its own world items (its spawners roll their own loot) are
--             removed. Picking a mirror up runs player 2's own game code (the item goes into its inventory); a mirror
--             that left the world next to player 2 is a pickup: "take" goes to the host, which removes its item. If
--             the host's item was gone already (the host took it first), the host answers "deny" and player 2 removes
--             the item from its inventory again: each item is picked up once. A new local item next to player 2
--             (dropped from its inventory) goes to the host as "drop", is removed here and comes back as a mirror.
-- How an item left the world does not matter (E, the pickup function, a station): the check is on the item.
-- Items held by something (a gas pump's handle, a resource spawner's lockbox) are fixtures, not loot: not synced.
local Util = require("util")
local log, valid = Util.log, Util.valid
local UEHelpers = require("UEHelpers")

local ITEM_PREFIX = "/Game/Gameplay/Inventory/Items/"
local SKIP_CLASSES = { BP_GameplayEventItem_World_C = true }
local TICK_MS = 250
local NEAR_PICK = 500         -- uu: a mirror that leaves the world this close to player 2 was picked up by it
local NEAR_DROP = 400         -- uu (x/y): a new local item this close to player 2 was dropped by it
local SETTLE_MS = 5000        -- player 2: its own items are not "drops" until the host's list has been here a while

return function(ctx)
    local role = ctx.role
    local I = { stats = { adds = 0, moves = 0, dels = 0, takes = 0, denies = 0, drops = 0, purged = 0 } }
    local ItemState = require("itemstate")({ log = log, valid = valid })
    I.ItemState = ItemState
    local lastTick = 0

    local function archShort(path)
        if path:sub(1, #ITEM_PREFIX) == ITEM_PREFIX then return "~" .. path:sub(#ITEM_PREFIX + 1) end
        return path
    end
    local archCache = {}
    local function archLoad(short)
        local path = (short:sub(1, 1) == "~") and (ITEM_PREFIX .. short:sub(2)) or short
        if archCache[path] == nil then
            local a = StaticFindObject(path)
            if not valid(a) then
                local ok, b = pcall(LoadAsset, path)
                a = (ok and valid(b)) and b or nil
            end
            archCache[path] = a or false
        end
        return archCache[path] or nil
    end

    -- the item instance of an item actor, or nil (pooled actors have none; never call into a null instance)
    local function instanceOf(a)
        local inst = nil
        pcall(function() inst = a.Instance end)
        if inst ~= nil and valid(inst) then return inst end
        return nil
    end

    -- an item actor lying in the world as loot: { actor, name, inst, instName, arch, state, x.. } or nil
    local function worldItem(a, withState)
        if not valid(a) then return nil end
        local cls = a:GetClass():GetFName():ToString()
        if SKIP_CLASSES[cls] then return nil end
        local ok, e = pcall(function()
            if a.bHidden then return nil end           -- (bPooled is true for every pool-made item actor, in use or not)
            if a:K2_GetActorContext() ~= 0 then return nil end             -- EItemActorContext::World only
            local parent = a:GetAttachParentActor()
            if parent ~= nil and valid(parent) then return nil end        -- held by a fixture
            local inst = instanceOf(a)
            if not inst then return nil end
            local arch = inst.Archetype
            if arch == nil or not valid(arch) then return nil end
            local l = a:K2_GetActorLocation()
            if math.abs(l.X) + math.abs(l.Y) + math.abs(l.Z) < 1 then return nil end   -- parked at the origin
            local r = a:K2_GetActorRotation()
            return { actor = a, name = a:GetFullName(), inst = inst, instName = inst:GetFName():ToString(),
                     id = a:GetFName():ToString() .. "#" .. inst:GetFName():ToString(),
                     arch = archShort(arch:GetFullName():match("%s(%S+)$")),
                     state = withState and ItemState.read(inst) or nil,
                     x = l.X, y = l.Y, z = l.Z, p = r.Pitch, yw = r.Yaw, r = r.Roll }
        end)
        return ok and e or nil
    end

    -- hazards (landmines, ...) are item actors too, without an item instance; they stay engine-replicated: player 2
    -- needs its copy (owner's rule from v1: a mine explodes on player 2's own copy, its game computes the damage).
    -- Taking a level-placed mine off replication removed it from player 2's world (exp424).
    local hazardClass = nil
    local function isHazard(a)
        if not hazardClass or not valid(hazardClass) then
            hazardClass = StaticFindObject("/Game/Gameplay/Hazards/BaseHazard/BP_Base_Hazard.BP_Base_Hazard_C")
        end
        local ok, r = pcall(function() return valid(hazardClass) and a:IsA(hazardClass) end)
        return ok and r
    end
    I.isHazard = isHazard

    local function worldItems(withState)
        local out = {}
        for _, a in ipairs(FindAllOf("ItemWorldManifestation") or {}) do
            -- host: every item actor off engine replication, fixtures too (a resource spawner's lockbox: player 2's
            -- copy of the spawner makes its own, the engine copy would be a hollow double, exp381)
            if role == "host" and valid(a) and a.bReplicates and not SKIP_CLASSES[a:GetClass():GetFName():ToString()]
                and not isHazard(a) then
                pcall(function() a:SetReplicates(false) end)
                I.stats.unreplicated = (I.stats.unreplicated or 0) + 1
            end
            local e = worldItem(a, withState)
            if e then out[#out + 1] = e end
        end
        return out
    end

    local function fmtXf(e) return string.format("%.0f %.0f %.0f %.0f %.0f %.0f", e.x, e.y, e.z, e.p, e.yw, e.r) end

    local function spawnItem(arch, x, y, z, p, yw, r, state)
        local a = archLoad(arch)
        local inv = FindFirstOf("InventorySystem")
        if not (a and valid(inv)) then return nil end
        local xf = UEHelpers.GetKismetMathLibrary():MakeTransform({ X = x, Y = y, Z = z }, { Pitch = p, Yaw = yw, Roll = r },
            { X = 1, Y = 1, Z = 1 })
        local ok, act = pcall(function() return inv:SpawnItemActor(UEHelpers.GetWorldContextObject(), xf, a, 0, 0) end)
        if not (ok and act ~= nil and valid(act)) then return nil end
        local inst = instanceOf(act)
        if inst and state and state ~= "" then ItemState.write(inst, state, arch) end
        return act
    end

    local function myLocation()
        local l = nil
        pcall(function() l = Util.localController().Pawn:K2_GetActorLocation() end)
        return l
    end

    local function sendBatched(peer, ops)
        local batch, size = {}, 0
        local function flush()
            if #batch > 0 then PDC.send(peer, "r", "items " .. table.concat(batch, ";")); batch, size = {}, 0 end
        end
        for _, op in ipairs(ops) do
            if size + #op > 900 then flush() end
            batch[#batch + 1] = op; size = size + #op + 1
        end
        flush()
    end

    -- ------------------------------------------------------------------ host
    local known = {}              -- id -> entry as last sent
    local peersKey = ""

    local function hostTick()
        local keys = {}
        for p in pairs(ctx.peers()) do keys[#keys + 1] = tostring(p) end
        table.sort(keys)
        local key = table.concat(keys, ",")
        if key == "" then peersKey = ""; worldItems(false); return end   -- (keeps items off replication before a join)
        local reset = key ~= peersKey
        if reset then peersKey = key; known = {} end
        local now, ops = {}, {}
        for _, e in ipairs(worldItems(true)) do
            local k = known[e.id]
            if not k then
                ops[#ops + 1] = "A " .. e.id .. " " .. e.arch .. " " .. fmtXf(e) .. " " .. (e.state ~= "" and e.state or "-")
                now[e.id] = e
            else
                if (k.state or "") ~= (e.state or "") then ops[#ops + 1] = "S " .. e.id .. " " .. (e.state ~= "" and e.state or "-") end
                if math.abs(k.x - e.x) + math.abs(k.y - e.y) + math.abs(k.z - e.z) > 20 then
                    ops[#ops + 1] = "M " .. e.id .. " " .. fmtXf(e)
                    now[e.id] = e
                else
                    k.state, k.actor, k.inst = e.state, e.actor, e.inst     -- the sent place stays the reference
                    now[e.id] = k
                end
            end
        end
        for id in pairs(known) do
            if not now[id] then ops[#ops + 1] = "D " .. id end
        end
        known = now
        if reset then PDC.send(0, "r", "ireset") end
        if #ops > 0 then
            sendBatched(0, ops)
            local n = 0
            for _ in pairs(now) do n = n + 1 end
            log("ITEMS host sent %d op(s)%s (%d world items)", #ops, reset and " after reset" or "", n)
        end
    end

    local function hostCommand(e, kind, rest)
        if kind == "take" then
            local k = known[rest]
            local inst = k and valid(k.actor) and instanceOf(k.actor)
            if inst and inst:GetFName():ToString() == k.instName and worldItem(k.actor, false) then
                local ok = pcall(function() inst:Remove(true) end)
                I.stats.takes = I.stats.takes + 1
                log("ITEMS player 2 took %s (%s): removed on the host ok=%s", rest, k.arch, tostring(ok))
            else
                I.stats.denies = I.stats.denies + 1
                PDC.send(e.peer, "r", "items deny " .. rest)
                log("ITEMS player 2 took %s, but the host's item is gone already: denied", rest)
            end
        elseif kind == "drop" then
            local arch, x, y, z, p, yw, r, st = rest:match("^(%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
            if not arch then return end
            x, y, z = tonumber(x), tonumber(y), tonumber(z)
            -- a spawned item does not simulate until something touches it (v1: a drop reported at hand height hung
            -- in the air): put it at the feet of player 2's character
            pcall(function()
                for _, ch in ipairs(FindAllOf("PDP_MainCharacter_C") or {}) do
                    if valid(ch) and not ch:IsLocallyControlled() then
                        local feet = ch:K2_GetActorLocation().Z - 70
                        if z > feet then z = feet end
                    end
                end
            end)
            local act = spawnItem(arch, x, y, z, tonumber(p), tonumber(yw), tonumber(r), st ~= "-" and st or "")
            I.stats.drops = I.stats.drops + 1
            log("ITEMS player 2 dropped %s: spawned on the host %s", arch, act and act:GetFName():ToString() or "FAILED")
        end
    end

    -- ------------------------------------------------------------------ player 2
    local mirror = {}             -- host id -> { actor, name, inst, instName, x, y, z }
    local byActor = {}            -- local actor full name -> host id
    local taken = {}              -- host id -> instance full name (in player 2's inventory now), until confirmed
    local listAt = nil            -- PDC.now() of the first host list on this map
    local lastPickAt = nil        -- PDC.now() of this player's last "Pickup Actor" call
    local pickHooked = false

    -- the character's pickup function: a sure sign, whatever the distance (exp383: under lag the host's items were
    -- pushed around by player 2's character, the picked mirror was over 500 uu away and the pickup went unreported)
    local function hookPickup()
        if pickHooked then return end
        pickHooked = true
        local ok, err = pcall(RegisterHook, "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:Pickup Actor",
            function(selfp)
                -- (the item parameter does not come through valid here: the call's time is the sign, exp393)
                local ch = selfp:get()
                if valid(ch) and ch:IsLocallyControlled() then lastPickAt = PDC.now() end
            end)
        pickHooked = ok
        log("ITEMS pickup hook: %s", ok and "ok" or tostring(err))
    end

    local function mirrorRemove(id)
        local m = mirror[id]
        mirror[id] = nil
        if not m then return end
        byActor[m.name] = nil
        if valid(m.actor) and m.actor:GetFullName() == m.name then
            local inst = instanceOf(m.actor)
            if inst and inst:GetFName():ToString() == m.instName then pcall(function() inst:Remove(true) end) end
        end
    end

    -- mirrors that left the world: picked up by player 2 (its pickup call, or next to it) -> "take"; run before the
    -- host's ops too, so a "D" for an item player 2 has just picked up still counts as its pickup (exp394: the race
    -- copy stayed in player 2's inventory, the "D" removed the mirror first)
    local function scanMirrors(me)
        for id, m in pairs(mirror) do
            local still, attached = false, false
            if valid(m.actor) and m.actor:GetFullName() == m.name then
                pcall(function()
                    local inst = instanceOf(m.actor)
                    still = m.actor:K2_GetActorContext() == 0 and not m.actor.bHidden
                        and inst ~= nil and inst:GetFName():ToString() == m.instName
                    local parent = m.actor:GetAttachParentActor()
                    attached = parent ~= nil and valid(parent)
                    if still and not attached then
                        local l = m.actor:K2_GetActorLocation()
                        -- a picked-up item actor is parked at the origin (the instance moves to the inventory)
                        if math.abs(l.X) + math.abs(l.Y) + math.abs(l.Z) < 1 then still = false
                        else m.x, m.y, m.z = l.X, l.Y, l.Z end
                    end
                end)
            end
            if not still or attached then
                mirror[id] = nil
                byActor[m.name] = nil
                local hooked = lastPickAt ~= nil and PDC.now() - lastPickAt < 2000
                if hooked then lastPickAt = nil end   -- (one pickup, one item)
                local near = hooked
                    or (me and math.sqrt((m.x - me.X) ^ 2 + (m.y - me.Y) ^ 2 + (m.z - me.Z) ^ 2) < NEAR_PICK)
                if near and not attached then
                    taken[id] = m.inst and valid(m.inst) and m.inst:GetFullName() or nil
                    PDC.send(0, "r", "items take " .. id)
                    log("ITEMS player 2 picked up %s (%s): take sent", id, m.arch)
                else
                    log("ITEMS mirror %s left the world (near=%s, attached=%s): not a pickup", id, tostring(near), tostring(attached))
                end
            end
        end
    end

    local function clientOps(rest)
        scanMirrors(myLocation())
        local adds, moves, dels = 0, 0, 0
        for op in rest:gmatch("[^;]+") do
            local kind = op:sub(1, 1)
            if kind == "A" then
                local id, arch, x, y, z, p, yw, r, st = op:match("^A (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
                if id then
                    mirrorRemove(id)
                    local act = spawnItem(arch, tonumber(x), tonumber(y), tonumber(z), tonumber(p), tonumber(yw), tonumber(r),
                        st ~= "-" and st or "")
                    local inst = act and instanceOf(act)
                    if inst then
                        local name = act:GetFullName()
                        mirror[id] = { actor = act, name = name, inst = inst, instName = inst:GetFName():ToString(),
                                       arch = arch, x = tonumber(x), y = tonumber(y), z = tonumber(z) }
                        byActor[name] = id
                        adds = adds + 1
                    else
                        log("ITEMS cannot mirror %s (%s)", id, arch)
                    end
                end
            elseif kind == "S" then
                local id, st = op:match("^S (%S+) (%S+)$")
                local m = id and mirror[id]
                local inst = m and valid(m.actor) and instanceOf(m.actor)
                if inst and st ~= "-" then ItemState.write(inst, st, id) end
            elseif kind == "M" then
                local id, x, y, z, p, yw, r = op:match("^M (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)$")
                local m = id and mirror[id]
                if m and valid(m.actor) then
                    pcall(function()
                        m.actor:K2_SetActorLocationAndRotation({ X = tonumber(x), Y = tonumber(y), Z = tonumber(z) },
                            { Pitch = tonumber(p), Yaw = tonumber(yw), Roll = tonumber(r) }, false, {}, true)
                    end)
                    moves = moves + 1
                end
            elseif kind == "D" then
                local id = op:match("^D (%S+)$")
                if id and mirror[id] then mirrorRemove(id); dels = dels + 1 end   -- (taken[id] stays: a "deny" may follow)
            end
        end
        I.stats.adds, I.stats.moves, I.stats.dels = I.stats.adds + adds, I.stats.moves + moves, I.stats.dels + dels
        if not listAt then listAt = PDC.now() end
        local c = 0
        for _ in pairs(mirror) do c = c + 1 end
        log("ITEMS player 2 applied +%d ~%d -%d, %d mirrors", adds, moves, dels, c)
    end

    -- the host's item was gone already: the copy player 2 picked up goes out of its inventory again
    local function clientDeny(id)
        local instName = taken[id]
        taken[id] = nil
        local removed = false
        if instName then
            for _, inst in ipairs(FindAllOf("ItemInstance") or {}) do
                if valid(inst) and inst:GetFullName() == instName then
                    removed = pcall(function() inst:Remove(true) end)
                    break
                end
            end
        end
        I.stats.denies = I.stats.denies + 1
        log("ITEMS the host had taken %s first: removed from player 2's inventory=%s", id, tostring(removed))
    end

    local function clientTick()
        hookPickup()
        if not listAt then return end
        local me = myLocation()
        scanMirrors(me)
        -- 2) local world items that are not mirrors: dropped by player 2 (next to it), or its own loot
        local purged, dropped = 0, 0
        for _, e in ipairs(worldItems(false)) do
            if not byActor[e.name] then
                local near = me and math.abs(e.x - me.X) + math.abs(e.y - me.Y) < NEAR_DROP
                if near and PDC.now() - listAt > SETTLE_MS then
                    local st = ItemState.read(e.inst)
                    PDC.send(0, "r", "items drop " .. e.arch .. " " .. fmtXf(e) .. " " .. (st ~= "" and st or "-"))
                    dropped = dropped + 1
                else
                    purged = purged + 1
                end
                pcall(function() e.inst:Remove(true) end)
            end
        end
        I.stats.purged = I.stats.purged + purged
        if purged + dropped > 0 then log("ITEMS player 2 removed %d own item(s), sent %d drop(s)", purged, dropped) end
    end

    -- ------------------------------------------------------------------ both
    function I.onMessage(e)
        if e.lane ~= "r" then return end
        if role == "client" and e.data == "ireset" then
            local n = 0
            for id in pairs(mirror) do mirrorRemove(id); n = n + 1 end
            listAt = PDC.now()
            log("ITEMS reset from the host: %d old mirror(s) removed", n)
            return
        end
        if e.data:sub(1, 6) ~= "items " then return end
        local rest = e.data:sub(7)
        if role == "host" then
            local kind, args = rest:match("^(%a+) (.*)$")
            if kind then hostCommand(e, kind, args) end
        elseif rest:sub(1, 5) == "deny " then
            clientDeny(rest:sub(6))
        else
            clientOps(rest)
        end
    end

    function I.tick()
        local now = PDC.now()
        if now - lastTick < TICK_MS then return end
        lastTick = now
        if role == "host" then hostTick() else clientTick() end
    end

    function I.reset() known, peersKey, mirror, byActor, taken, listAt, lastPickAt = {}, "", {}, {}, {}, nil, nil end
    function I.mirrors() return mirror end
    function I.known() return known end
    function I.worldItems(withState) return worldItems(withState) end
    function I.spawn(arch, x, y, z, state) return spawnItem(arch, x, y, z, 0, 0, 0, state) end
    function I.myLocation() return myLocation() end
    I.archShort, I.archLoad = archShort, archLoad   -- (trunk.lua)
    return I
end
