-- World replication (host): the zone's generated content exists only where the spawners ran, on the host (exp93:
-- host 7794 actors, player 2 1146: no abandoned cars, barrels, props). The engine replicates an actor once it is
-- marked so, and creates it on player 2. PDCoopCore collects the actors the host spawns at runtime as they begin
-- play (no scans); this module looks at each one 1.5 s later (a prefab attaches and places its content after
-- spawning it) and marks those that player 2 does not build itself.
-- Rules (v1 worldrep, exp94-119, docs/WORLD_SYNC.md):
--   level actors (RF_WasLoaded) never come here; skipped: players, controllers / states, game mode / state, HUD,
--   cameras, managers, navigation, effects, items (synced by the item module), anything attached to the player car,
--   child actors (the replicated parent spawns them again on player 2), and content that hangs on a level actor
--   (player 2's game builds that itself in the same place).
--   Settings: movement replicated, 2 updates a second (thousands of mostly static actors), relevant to 1.5 km.
local Util = require("util")
local log, valid = Util.log, Util.valid

local RF_WasLoaded = 0x00080000
local AGE_MS = 1500
local PER_TICK = 600
local CULL_SQ = 1.5e5 * 1.5e5
local SKIP_EXACT = { WorldSettings = true, GameNetworkManager = true, NiagaraActor = true, Emitter = true,
                     AmbientSound = true, SpectatorPawn = true, DefaultPawn = true }
local SKIP_PART = { "Controller", "PlayerState", "GameMode", "GameState", "HUD", "Character", "Camera", "Manager",
                    "Director", "NavData", "NavMesh", "Navigation" }
local CAR_CLASS = "BP_PlayerCarNew_C"
-- built on player 2 by a replicated actor itself (exp344: the radiation zones' Construct spawns their volumes there
-- too, at their own random spots: hazards, step 4)
local SKIP_PREFIX = { "BP_VolCascade_" }

return function(ctx)
    local role = ctx.role
    local W = { stats = { seen = 0, replicated = 0, skipped = {} } }
    local itemClass, pawnClass = nil, nil

    local function skipClass(c)
        if SKIP_EXACT[c] then return true end
        for _, p in ipairs(SKIP_PREFIX) do if c:sub(1, #p) == p then return true end end
        for _, p in ipairs(SKIP_PART) do if c:find(p, 1, true) then return true end end
        return false
    end

    local function skip(why)
        W.stats.skipped[why] = (W.stats.skipped[why] or 0) + 1
        return false
    end

    -- false (and why) when player 2 must not get this actor from the host
    local function wanted(a, c)
        if skipClass(c) then return skip("class") end
        local already = false
        pcall(function() already = a.bReplicates end)
        if already then return skip("replicated") end
        itemClass = itemClass or StaticFindObject("/Script/PenDriverPro.ItemWorldManifestation")
        pawnClass = pawnClass or StaticFindObject("/Script/Engine.Pawn")
        if valid(itemClass) and a:IsA(itemClass) then return skip("item") end
        if valid(pawnClass) and a:IsA(pawnClass) then return skip("pawn") end
        local child = false
        pcall(function() local pa = a:GetParentActor(); child = pa ~= nil and pa:IsValid() end)
        if child then return skip("child") end
        local p = a
        for depth = 1, 8 do
            local okP, pp = pcall(function() return p:GetAttachParentActor() end)
            if not (okP and pp and pp:IsValid()) then break end
            p = pp
            local pc = p:GetClass():GetFName():ToString()
            if pc == CAR_CLASS then return skip("car") end
            local okL, loaded = pcall(function() return p:HasAnyFlags(RF_WasLoaded) end)
            if okL and loaded then return skip("onLevel") end
        end
        return true
    end

    local function replicate(a)
        a:SetReplicates(true)
        a:SetReplicateMovement(true)
        pcall(function() a.NetUpdateFrequency = 2 end)
        pcall(function() a.NetCullDistanceSquared = CULL_SQ end)
    end

    -- Attachment. The engine sends an attached actor as "attached to <parent component>, at <offset>", and when that
    -- component cannot be named over the network it falls back to the chain's root actor with the same offset: the
    -- prefab "folder" actors (plain Actor, root component added at runtime: CreationMethod 3) are such parents, so
    -- player 2 put abandoned cars, barrels and doors 150-900 uu off (exp101, exp346). v1 sent the client a table of
    -- corrections; here the host attaches such an actor to the nearest ancestor component that player 2 can resolve
    -- (a class component, CreationMethod 0 / 1, of a replicated or level actor), keeping its world transform: the
    -- engine then sends the right offset. Done twice, 12 s and 40 s after the actor began play: a prefab still
    -- places its content after spawning it (exp104, exp110).
    local ATTACH_PASSES = { 12000, 40000 }
    local attachQueues = { {}, {} }    -- per pass: { a =, at = } in order of `at`
    local function resolvable(comp)
        local ok, yes = pcall(function()
            local cm = comp.CreationMethod
            if cm ~= 0 and cm ~= 1 then return false end
            local o = comp:GetOwner()
            if not valid(o) then return false end
            return o.bReplicates or o:HasAnyFlags(RF_WasLoaded)
        end)
        return ok and yes
    end
    local function fixAttach(a)
        local rc = a.RootComponent
        if not valid(rc) then return false end
        local parent = rc:GetAttachParent()
        if not valid(parent) or resolvable(parent) then return false end
        local target = parent:GetAttachParent()
        while valid(target) and not resolvable(target) do target = target:GetAttachParent() end
        if valid(target) then
            a:K2_AttachToComponent(target, FName("None"), 1, 1, 1, false)     -- KeepWorld
        else
            a:K2_DetachFromActor(1, 1, 1)
        end
        W.stats.reattached = (W.stats.reattached or 0) + 1
        return true
    end
    local function attachTick()
        local now = PDC.now()
        for pass, q in ipairs(attachQueues) do
            local n = 0
            while #q > 0 and n < PER_TICK and now - q[1].at >= ATTACH_PASSES[pass] do
                local e = table.remove(q, 1)
                n = n + 1
                if valid(e.a) then
                    pcall(fixAttach, e.a)
                    if attachQueues[pass + 1] then table.insert(attachQueues[pass + 1], e) end
                end
            end
        end
    end

    local started = false
    function W.start()
        if started or role ~= "host" or not PDC.worldCollect then return end
        started = true
        PDC.worldCollect(true)
        log("WORLDREP collecting the host's runtime actors")
    end

    -- host, every game tick in game
    function W.tick()
        if not started then return end
        local list = PDC.worldTake(AGE_MS, PER_TICK)
        local n = 0
        for _, e in ipairs(list) do
            local a = StaticFindObject(e.path)
            if valid(a) then
                W.stats.seen = W.stats.seen + 1
                local ok, want = pcall(wanted, a, e.cls)
                if ok and want and pcall(replicate, a) then
                    n = n + 1
                    W.stats.replicated = W.stats.replicated + 1
                    table.insert(attachQueues[1], { a = a, at = e.at })
                end
            end
        end
        attachTick()
        if n > 0 then log("WORLDREP replicated %d more (total %d of %d seen, %d waiting)", n, W.stats.replicated,
            W.stats.seen, PDC.worldPending()) end
    end

    function W.summary()
        local parts = {}
        for k, v in pairs(W.stats.skipped) do parts[#parts + 1] = k .. "=" .. v end
        table.sort(parts)
        return string.format("replicated=%d reattached=%d seen=%d skipped: %s", W.stats.replicated,
            W.stats.reattached or 0, W.stats.seen, table.concat(parts, " "))
    end

    return W
end
