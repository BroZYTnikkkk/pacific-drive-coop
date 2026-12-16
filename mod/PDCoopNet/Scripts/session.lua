-- Session: the host opens its map as a UE listen server, player 2 connects to it; our own message channel
-- (PDC, ENet) runs next to the UE connection. The host also gives every remote player a character next to its own.
-- Map changes: the game travels by itself (route garage -> zone -> zone, team death -> garage). PDCoopCore makes each
-- of those loads on the host a listen server (Travel.cpp); player 2's UE connection drops with the old map, our
-- channel stays. The host says "sess travel" before the load and "sess at <world> <listening>" every 2 s in a game
-- map; player 2, back in the menu, connects again as soon as the host listens.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid, objName, fmtLoc, className = Util.log, Util.valid, Util.objName, Util.fmtLoc, Util.className

local CHARACTER_CLASS = "PDP_MainCharacter_C"
local CHARACTER_PATH = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C"
local MENU = "RB_MainMenu"

return function(ctx)
    local cfg, role = ctx.cfg, ctx.role
    local S = { handlers = {} }   -- handlers: function(event) for every other channel message
    -- open = off (role chosen in the game): the player starts the game from the menu, nothing opens a map by itself
    local menuTicks, opened, lastOpenTick = 0, cfg.open == "off", -1000
    local chanOpen, chanPeers = false, {}
    local spawnedFor = {}
    local lastWorld = nil
    local hostAt = { world = nil, listening = false, t = -1e9 }   -- client: the host's last "sess at"
    S.stats = { travels = 0, rejoins = 0 }

    -- Steam bridge (transport = steam | mock): the host's lobby, player 2 joins it; player 2's game then talks to the
    -- bridge's local ports (cfg.address / chanPort are set from them) instead of the host's address
    local bridge = { on = cfg.transport == "steam" or cfg.transport == "mock", ready = cfg.transport ~= "steam" and cfg.transport ~= "mock",
                     lastState = nil, nextStatus = 0, lobby = "0", invited = false, inviteKey = false }
    local INVITE_NOTE = "PDCoopInvite"
    -- the loading screen says when the level is ready (exp489: 5 s after the world changed, the screen was still up)
    local LEVEL_READY = "/Game/UI/System/LoadingScreen.LoadingScreen_C:K2_OnLevelReady"
    local ready = { hooked = false, nextTry = 0, world = nil, at = 0 }
    local function hookLevelReady()
        if ready.hooked or PDC.now() < ready.nextTry then return end
        ready.nextTry = PDC.now() + 2000
        ready.hooked = pcall(RegisterHook, LEVEL_READY, function()
            local w = UEHelpers.GetWorld()
            ready.world = valid(w) and w:GetFName():ToString() or "nil"
            ready.at = PDC.now()
            log("LEVEL ready: %s", ready.world)
        end)
        if ready.hooked then log("LEVEL hooked %s", LEVEL_READY) end
    end
    -- the level of this world is up and the loading screen has had time to fade (or, without the event, 40 s passed)
    function S.levelReady(worldName)
        hookLevelReady()
        if ready.world == worldName and ready.at >= (bridge.worldAt or 0) - 1000 then return PDC.now() - ready.at > 1500 end
        return PDC.now() - (bridge.worldAt or 0) > 40000
    end
    if bridge.on then
        local ok, err = PDC.steamStart(cfg.transport, cfg.mock or "")
        if ok and role == "host" then ok, err = PDC.steamHost(tonumber(cfg.uePort), tonumber(cfg.chanPort))
        elseif ok then ok, err = PDC.steamJoin(cfg.join) end
        log("STEAM bridge %s (%s, join %s): %s %s", cfg.transport, role, tostring(cfg.join), tostring(ok), tostring(err or ""))
    end
    local function bridgeTick(worldName)
        if not bridge.on then return end
        if worldName ~= bridge.world then bridge.world, bridge.worldAt = worldName, PDC.now() end
        hookLevelReady()
        PDC.steamTick()
        for _, line in ipairs(PDC.steamLog()) do log("%s", line) end
        local st = PDC.steamStatus()
        if st.state ~= bridge.lastState then
            log("STEAM state %s -> %s (me %s %s, lobby %s, host %s)", tostring(bridge.lastState), st.state, st.me, st.name, st.lobby, st.host)
            bridge.lastState = st.state
        end
        -- host: the lobby is open (note on screen; a test may invite a friend right away); F7 opens Steam's invites
        if role == "host" and st.lobby ~= "0" and st.lobby ~= bridge.lobby and S.inGame(worldName) and S.levelReady(worldName) then
            bridge.lobby = st.lobby
            Util.note(INVITE_NOTE, "Co-op: friends can join you through Steam (F7: invite)")
            if cfg.test ~= "" then
                ExecuteInGameThreadWithDelay(1500, function() log("STEAM screenshot of the invite note"); Util.console("shot showui") end)
            end
            ExecuteInGameThreadWithDelay(8000, function() Util.note(INVITE_NOTE, nil) end)
            if cfg.autoInvite ~= "" and not bridge.invited then
                bridge.invited = true
                log("STEAM inviting %s: %s", cfg.autoInvite, tostring(PDC.steamInviteFriend(cfg.autoInvite)))
            end
        end
        if bridge.inviteKey then
            bridge.inviteKey = false
            if role ~= "host" then
                Util.note(INVITE_NOTE, "Co-op: only the host invites")
            elseif PDC.steamOverlay() then
                log("STEAM invite dialog: %s", tostring(PDC.steamInvite()))
            else
                Util.note(INVITE_NOTE, "Co-op: the Steam overlay is off; invite from Steam's friends list (Invite to game)")
            end
            ExecuteInGameThreadWithDelay(8000, function() Util.note(INVITE_NOTE, nil) end)
        end
        -- invites this player accepted (Steam "Accept" or "Join game", the game already running)
        for _, inv in ipairs(PDC.steamInvites()) do
            local who = inv.name ~= "" and inv.name or inv.from
            if role == "host" then
                log("STEAM invite from %s while hosting: not joined", who)
                Util.note(INVITE_NOTE, string.format("Co-op: %s invited you, but you are hosting. Restart the game and accept the invite to join.", who))
            elseif bridge.ready then
                log("STEAM invite from %s while in a game: not joined", who)
                Util.note(INVITE_NOTE, string.format("Co-op: %s invited you; you are already in a game. Restart the game and accept the invite to join.", who))
            else
                log("STEAM invite from %s accepted: joining lobby %s", who, inv.lobby)
                PDC.steamJoin(inv.lobby)
                Util.note(INVITE_NOTE, string.format("Co-op: joining %s's game", who))
            end
            ExecuteInGameThreadWithDelay(10000, function() Util.note(INVITE_NOTE, nil) end)
        end
        if role == "client" and not bridge.ready and st.state == "joined" and st.localUe > 0 then
            cfg.address = string.format("127.0.0.1:%d", st.localUe)
            cfg.chanHost, cfg.chanPort = "127.0.0.1", string.format("%d", st.localChan)
            bridge.ready = true
            log("STEAM the game talks to the bridge: UE %s, channel %s", cfg.address, cfg.chanPort)
        end
        if PDC.now() >= bridge.nextStatus then
            bridge.nextStatus = PDC.now() + 10000
            local peers = {}
            for _, p in ipairs(st.peers) do peers[#peers + 1] = string.format("%s(%s) %d/%d heard %.0f ms ago", p.id, p.name, p.sent, p.received, p.heardAgo) end
            log("STEAMSTAT|%s|state=%s|sent=%d|received=%d|sentKB=%.0f|receivedKB=%.0f|dropped=%d|peers=%s", role, st.state,
                st.sent, st.received, st.sentBytes / 1024, st.receivedBytes / 1024, st.dropped, table.concat(peers, ", "))
        end
    end
    S.bridge = bridge
    if bridge.on then
        -- the key callback is not the game thread: the tick does the work
        pcall(RegisterKeyBind, Key.F7, function() bridge.inviteKey = true end)
    end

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
            elseif e.t == "msg" and e.data:sub(1, 5) == "sess " then
                local kind, rest = e.data:match("^sess (%S+)%s*(.*)$")
                if kind == "travel" and role == "client" then
                    S.stats.travels = S.stats.travels + 1
                    hostAt.listening = false
                    log("TRAVEL the host is changing maps (%s)", rest)
                elseif kind == "at" and role == "client" then
                    local w, l = rest:match("^(%S+) (%d)$")
                    hostAt.world, hostAt.listening, hostAt.t = w, l == "1", PDC.now()
                end
                for _, h in ipairs(S.handlers) do pcall(h, e) end   -- (tests time the travel)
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
        bridgeTick(worldName)
        if worldName ~= lastWorld then onWorldChanged(worldName) end
        pcall(watchManager)
        if worldName == MENU then
            menuTicks = menuTicks + 1
            -- give the menu 8 s to settle before travelling
            if role == "host" and not opened and menuTicks >= 32 then
                opened = true
                Util.console("open " .. cfg.map .. "?listen")
            elseif role == "client" and not bridge.ready then
                -- waiting for the Steam bridge to find and join the host's lobby
            elseif role == "client" and menuTicks >= 12 and hostAt.listening and PDC.now() - hostAt.t < 5000
                and tick - lastOpenTick >= 60 then
                -- the host is in a game map and listening (after its travel): connect now, again every 15 s
                lastOpenTick = tick
                S.stats.rejoins = S.stats.rejoins + 1
                log("TRAVEL host listens in %s: connecting", tostring(hostAt.world))
                Util.console("open " .. cfg.address)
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
        if role == "host" and chanOpen and tick % 8 == 0 and S.inGame(worldName) then
            local standalone = true
            pcall(function() standalone = UEHelpers.GetKismetSystemLibrary():IsStandalone(UEHelpers.GetWorldContextObject()) end)
            for peer in pairs(chanPeers) do PDC.send(peer, "r", string.format("sess at %s %d", worldName, standalone and 0 or 1)) end
        end
        for _, l in ipairs(PDC.travelLoads()) do
            log("LOADMAP %s%s pending=%s listen=%s", l.map, l.options, tostring(l.pending), tostring(l.listen))
        end
        channelTick()
    end

    -- Host, right before every map load (UE4SS LoadMap pre-hook; runs before PDCoopCore's, maybe twice per load):
    -- remote players' characters go first (v1 exp14: tearing a map down with a second PDP_MainCharacter crashed the
    -- host), player 2 hears that the host is leaving.
    local function beforeLoadMap()
        if role ~= "host" then return end
        local n = 0
        for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
            if valid(pc) and not pc:IsLocalController() then
                local pawn = pc.Pawn
                pcall(function() pc:UnPossess() end)
                if valid(pawn) then pcall(function() pawn:K2_DestroyActor() end); n = n + 1 end
            end
        end
        for peer in pairs(chanPeers) do PDC.send(peer, "r", "sess travel " .. tostring(lastWorld)) end
        log("TRAVEL before map load: removed %d remote character(s), told %d peer(s)", n, (function() local c = 0; for _ in pairs(chanPeers) do c = c + 1 end; return c end)())
    end

    function S.start()
        PDC.travelListen(role == "host")
        local ok, err = pcall(function()
            RegisterLoadMapPreHook(function()
                local okB, errB = pcall(beforeLoadMap)
                if not okB then log("TRAVEL beforeLoadMap error: %s", tostring(errB)) end
            end)
        end)
        log("TRAVEL listen=%s, LoadMap pre-hook %s %s", tostring(role == "host"), tostring(ok), ok and "" or tostring(err))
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
                local f = hostChar:GetActorForwardVector()
                -- 250 uu beside the host, on the side farthest from the car: right of the host was often the car
                -- itself and the spawn then pushed player 2 up onto its roof (exp455)
                local pos = { X = l.X + r.X * 250, Y = l.Y + r.Y * 250 }
                local car = FindFirstOf("BP_PlayerCarNew_C")
                if valid(car) then
                    local c = car:K2_GetActorLocation()
                    local best = -1
                    for _, d in ipairs({ { r.X, r.Y }, { -r.X, -r.Y }, { -f.X, -f.Y }, { f.X, f.Y } }) do
                        local x, y = l.X + d[1] * 250, l.Y + d[2] * 250
                        local dist = (x - c.X) ^ 2 + (y - c.Y) ^ 2
                        if dist > best then best, pos = dist, { X = x, Y = y } end
                    end
                end
                local xf = { Rotation = { X = 0, Y = 0, Z = 0, W = 1 },
                             Translation = { X = pos.X, Y = pos.Y, Z = l.Z + 60 },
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
