-- Session: the host opens its map as a UE listen server, player 2 connects to it; our own message channel
-- (PDC, ENet) runs next to the UE connection. The host also gives every remote player a character next to its own.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid, objName, fmtLoc, className = Util.log, Util.valid, Util.objName, Util.fmtLoc, Util.className

local CHARACTER_CLASS = "PDP_MainCharacter_C"
local CHARACTER_PATH = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C"
local MENU = "RB_MainMenu"

return function(ctx)
    local cfg, role = ctx.cfg, ctx.role
    local S = { handlers = {} }   -- handlers: function(event) for every other channel message
    local menuTicks, opened, lastOpenTick = 0, false, -1000
    local chanOpen, chanPeers = false, {}
    local spawnedFor = {}
    local lastWorld = nil

    function S.peers() return chanPeers end

    function S.inGame(worldName)
        return worldName ~= MENU and worldName ~= "nil" and worldName ~= "Untitled"
    end

    local function onWorldChanged(worldName)
        log("WORLD %s -> %s", tostring(lastWorld), worldName)
        lastWorld = worldName
        menuTicks, spawnedFor = 0, {}
    end

    local function channelTick()
        if not chanOpen then return end
        for _, e in ipairs(PDC.poll(1000)) do
            if e.t == "connect" then
                chanPeers[e.peer] = true
                log("CHAN peer %d connected", e.peer)
                if role == "client" then PDC.send(e.peer, "r", "hello client") end
            elseif e.t == "disconnect" then
                chanPeers[e.peer] = nil
                log("CHAN peer %d left", e.peer)
            elseif e.t == "msg" and e.lane == "r" and e.data:sub(1, 6) == "hello " then
                log("CHAN hello from peer %d (%s)", e.peer, e.data:sub(7))
                if role == "host" then PDC.send(e.peer, "r", "hello host") end
            elseif e.t == "msg" then
                for _, h in ipairs(S.handlers) do
                    local ok, err = pcall(h, e)
                    if not ok then log("handler error: %s", tostring(err)) end
                end
            end
        end
    end

    -- every frame (main.lua): the latest-only lane keeps one value per key between polls, so polling every 250 ms
    -- gave player 2 four car states a second (exp319)
    function S.poll() channelTick() end

    local lastMgrChar = nil
    local function watchManager()
        local cm = FindFirstOf("BP_MainCharacterManager_C")
        local name = "nil"
        pcall(function() name = cm.CharacterActor:GetFullName() end)
        if name ~= lastMgrChar then
            log("MGRCHAR %s -> %s", tostring(lastMgrChar), name)
            lastMgrChar = name
        end
        -- player 2: native code hands the manager every character that comes in (then calls OnCharacterAvailable),
        -- so under lag the host's copy can be the last one (exp330: E, seats, HUD all on the host's copy). Blocking
        -- the copy's ReceiveBeginPlay is not enough; put my own pawn back and let the manager set up again.
        if role ~= "client" or not valid(cm) then return end
        local cur = cm.CharacterActor
        local curRole = -1
        pcall(function() curRole = cur.Role end)
        if valid(cur) and curRole == 2 then return end
        local pc = Util.localController()
        local mine = nil
        pcall(function() mine = pc.Pawn end)
        if not valid(mine) or not mine:IsA(StaticFindObject(CHARACTER_PATH)) then return end
        local mineRole = -1
        pcall(function() mineRole = mine.Role end)
        if mineRole ~= 2 then return end
        log("MGRCHAR fixing: manager had %s (role %d), giving it my %s", objName(cur), curRole, objName(mine))
        cm.CharacterActor = mine
        pcall(function() cm:OnCharacterAvailable() end)
    end

    function S.tick(worldName, tick)
        if worldName ~= lastWorld then onWorldChanged(worldName) end
        pcall(watchManager)
        if worldName == MENU then
            menuTicks = menuTicks + 1
            -- give the menu 8 s to settle before travelling
            if role == "host" and not opened and menuTicks >= 32 then
                opened = true
                Util.console("open " .. cfg.map .. "?listen")
            elseif role == "client" and menuTicks >= 32 and tick - lastOpenTick >= 120 then
                -- a pending connection gives up after a while: try again every 30 s while still in the menu
                lastOpenTick = tick
                Util.console("open " .. cfg.address)
            end
        elseif S.inGame(worldName) and not chanOpen then
            local ok, err
            if role == "host" then ok, err = PDC.host(tonumber(cfg.chanPort), 3)
            else ok, err = PDC.connect(cfg.chanHost, tonumber(cfg.chanPort)) end
            chanOpen = ok == true
            log("CHAN %s %s:%s -> %s %s", role == "host" and "listen" or "connect", cfg.chanHost, cfg.chanPort, tostring(ok), tostring(err or ""))
        end
        channelTick()
    end

    local function hostCharacter()
        local pc = Util.localController()
        if valid(pc) and valid(pc.Pawn) and className(pc.Pawn) == CHARACTER_CLASS then return pc.Pawn end
        local cm = FindFirstOf("BP_MainCharacterManager_C")
        if valid(cm) and valid(cm.CharacterActor) then return cm.CharacterActor end
    end

    -- Every remote PlayerController without a character gets one next to the host's character.
    function S.spawnForRemotePlayers()
        local hostChar = hostCharacter()
        if not valid(hostChar) then return end
        for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
            local key = valid(pc) and pc:GetFullName() or nil
            if key and not pc:IsLocalController() and not spawnedFor[key]
                and not (valid(pc.Pawn) and className(pc.Pawn) == CHARACTER_CLASS) then
                spawnedFor[key] = true
                local cm = FindFirstOf("BP_MainCharacterManager_C")
                local before = valid(cm) and cm.CharacterActor or nil
                local l = hostChar:K2_GetActorLocation()
                local r = hostChar:GetActorRightVector()
                local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                             Translation = { X = l.X + r.X * 250, Y = l.Y + r.Y * 250, Z = l.Z + 60 },
                             Scale3D = { X = 1, Y = 1, Z = 1 } }
                local gs = UEHelpers.GetGameplayStatics()
                local actor = gs:BeginDeferredActorSpawnFromClass(UEHelpers.GetWorldContextObject(), hostChar:GetClass(), xf, 2, nil)
                if valid(actor) then actor = gs:FinishSpawningActor(actor, xf) end
                if not valid(actor) then
                    log("SPAWN failed for %s", objName(pc))
                else
                    local old = pc.Pawn
                    pc:Possess(actor)
                    if valid(old) and className(old) ~= CHARACTER_CLASS then pcall(function() old:K2_DestroyActor() end) end
                    log("SPAWN %s for %s at %s", objName(actor), objName(pc), fmtLoc(actor))
                end
                -- the single-player managers keep one character reference: keep it on the host's character
                if valid(cm) and valid(before) and not (valid(cm.CharacterActor) and cm.CharacterActor:GetFullName() == before:GetFullName()) then
                    log("host CharacterManager switched to %s, restoring %s", objName(cm.CharacterActor), objName(before))
                    cm.CharacterActor = before
                end
            end
        end
    end

    -- one parseable line for the test runner: PDC2|role|world|server|pcs|my pawn|characters
    function S.status(worldName)
        local world = UEHelpers.GetWorld()
        local isServer = false
        pcall(function() isServer = UEHelpers.GetKismetSystemLibrary():IsServer(world) end)
        local lpc = Util.localController()
        local me = (valid(lpc) and valid(lpc.Pawn)) and lpc.Pawn or nil
        local chars = {}
        for _, ch in ipairs(FindAllOf(CHARACTER_CLASS) or {}) do
            if valid(ch) then
                local r = -1
                pcall(function() r = ch.Role end)
                chars[#chars + 1] = string.format("%s:%d:%s%s", objName(ch), r, fmtLoc(ch), (me and me:GetFullName() == ch:GetFullName()) and ":me" or "")
            end
        end
        local pcs = #(FindAllOf("PlayerController") or {})
        local cars = {}
        for _, c in ipairs(FindAllOf("BaseNewCar") or {}) do
            if valid(c) then
                local r = -1
                pcall(function() r = c.Role end)
                cars[#cars + 1] = string.format("%s:%d:%s", objName(c), r, fmtLoc(c))
            end
        end
        local peers = 0
        for _ in pairs(chanPeers) do peers = peers + 1 end
        local cm, carm = FindFirstOf("BP_MainCharacterManager_C"), FindFirstOf("BP_CarManager_C")
        local mgrChar, mgrCar = "nil", "nil"
        pcall(function() mgrChar = objName(cm.CharacterActor) end)
        pcall(function() mgrCar = objName(carm.NewCarActor) end)
        log("PDC2|%s|%s|server=%s|pcs=%d|me=%s|chars=%s|cars=%s|chan=%d|mgrChar=%s|mgrCar=%s", role, worldName,
            tostring(isServer), pcs, objName(me), table.concat(chars, " "), table.concat(cars, " "), peers, mgrChar, mgrCar)
    end

    return S
end
