-- PDCoopNet v2: Pacific Drive co-op, the Lua side. Needs the C++ core PDCoopCore (gives the global table PDC).
-- The host's game is a UE listen server; player 2 is a thin UE client: the world comes from the host, player 2's own
-- single-player logic is blocked at the source by PDCoopCore (see blocklist.lua).
--
-- Settings: ue4ss/Mods/PDCoopNet/session.txt, "key = value" lines:
--   role = host | client | off        (off: the mod does nothing)
--   map = /Game/Maps/RunProto/RB_Garage   (host: the map it opens with ?listen once the main menu is up)
--   address = 127.0.0.1:7777          (client: where the host's game listens; a relay port in tests)
--   chanHost = 127.0.0.1, chanPort = 7778   (our own message channel: host listens on chanPort)
--   traceSpawns = Car,Manager         (diagnostics: log who spawns actors of these classes)
--   traceCalls = Spawn                (diagnostics: log calls of Blueprint functions with this in the name)
--   block = on | off                  (client: apply the block list, default on)
--   test = walk | car | door | item | health | mine | travel | pause | trunk | invsave | intro | carparts | dialogue   (automated tests only: walktest.lua, cartest.lua, doortest.lua, ...)
--   carDrive = 40                     (test = car: seconds of driving)
--   worldrep = on                     (host: replicate the generated world to player 2; off for comparisons)
--   transport = direct | steam | mock  (steam: through the Steam bridge, no IP or port: the host opens a friends-only
--                                      lobby, player 2 joins it; mock: the same on one PC for tests)
--   join = auto                       (client, steam / mock: auto = the first friend hosting, or a lobby / Steam id)
--   uePort = 7777                     (host, steam / mock: the port its game listens on)
--   mock = slot=1 port=47001 host=127.0.0.1:47001 dir=...   (transport = mock: options of the mock)
--   autoInvite = <Steam id>           (host, tests: invite this friend as soon as the lobby is open)
--   (join = invite: player 2 waits for an invite; F7 on the host opens Steam's invite dialog)
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local CFG = Util.readSettings("ue4ss/Mods/PDCoopNet/session.txt", {
    role = "off", map = "/Game/Maps/RunProto/RB_Garage", address = "127.0.0.1:7777",
    chanHost = "127.0.0.1", chanPort = "7778", traceSpawns = "", traceCalls = "", block = "on", test = "", carDrive = "40", worldrep = "on",
    transport = "direct", join = "auto", uePort = "7777", mock = "", autoInvite = "",
})
-- Steam started the game for an accepted invite ("+connect_lobby <id>"): player 2 of that lobby, whatever session.txt says
local launchLobby = PDC.steamLaunchLobby()
if launchLobby ~= "" then
    CFG.role = "client"
    CFG.transport = CFG.transport == "mock" and "mock" or "steam"
    CFG.join = launchLobby
    log("started by a Steam invite to lobby %s: player 2", launchLobby)
end
local ROLE = CFG.role
log("v2 starting, role=%s map=%s address=%s", ROLE, CFG.map, CFG.address)
if ROLE ~= "host" and ROLE ~= "client" then return end

local Session = require("session")({ cfg = CFG, role = ROLE })
local Bodies = require("bodies")({ role = ROLE })
local Blocklist = require("blocklist")
local Seats = require("seats")({ role = ROLE })
local CarFollow = require("carfollow")({ role = ROLE, peers = function() return Session.peers() end })
local WorldRep = require("worldrep")({ role = ROLE })
local Doors = require("doors")({ role = ROLE, peers = function() return Session.peers() end })
local Items = require("items")({ role = ROLE, peers = function() return Session.peers() end })
local Health = require("health")({ role = ROLE, peers = function() return Session.peers() end })
local Pause = require("pause")({ role = ROLE, peers = function() return Session.peers() end })
local Trunk = require("trunk")({ role = ROLE, peers = function() return Session.peers() end, items = Items })
local CarParts = require("carparts")({ role = ROLE, peers = function() return Session.peers() end, trunk = Trunk, items = Items })
local Dialogue = require("dialogue")({ role = ROLE, peers = function() return Session.peers() end })
local Cutscene = require("cutscene")({ role = ROLE, peers = function() return Session.peers() end })
Seats.pressBlocked = Cutscene.skippable
local InvSave = require("invsave")({ role = ROLE, peers = function() return Session.peers() end, trunk = Trunk })
table.insert(Session.handlers, Seats.onMessage)
table.insert(Session.handlers, CarFollow.onMessage)
table.insert(Session.handlers, Doors.onMessage)
table.insert(Session.handlers, Items.onMessage)
table.insert(Session.handlers, Health.onMessage)
table.insert(Session.handlers, Pause.onMessage)
table.insert(Session.handlers, Trunk.onMessage)
table.insert(Session.handlers, InvSave.onMessage)
table.insert(Session.handlers, Cutscene.onMessage)
table.insert(Session.handlers, CarParts.onMessage)
table.insert(Session.handlers, Dialogue.onMessage)
local TESTS = { walk = "walktest", car = "cartest", door = "doortest", item = "itemtest", health = "healthtest",
               mine = "minetest", travel = "traveltest", pause = "pausetest", trunk = "trunktest",
               invsave = "invsavetest", intro = "introtest",
               carparts = "carpartstest", dialogue = "dialoguetest" }
local WalkTest = nil
if TESTS[CFG.test] then
    WalkTest = require(TESTS[CFG.test])({ role = ROLE, seats = Seats, carFollow = CarFollow, doors = Doors, items = Items, health = Health, pause = Pause, trunk = Trunk, invsave = InvSave, cutscene = Cutscene, carparts = CarParts, dialogue = Dialogue,
        drive = tonumber(CFG.carDrive), map = CFG.map, peers = function() return Session.peers() end })
    table.insert(Session.handlers, WalkTest.onMessage)
end

local started = false
local lastWorld = nil
local function startCore()
    if started or PDC == nil then return started end
    started = true
    log("PDC %s", tostring(PDC.version))
    for pattern in CFG.traceSpawns:gmatch("[^,%s]+") do PDC.traceSpawns(pattern) end
    for pattern in CFG.traceCalls:gmatch("[^,%s]+") do PDC.traceCalls(pattern) end
    if CFG.worldrep ~= "off" then WorldRep.start() end
    Session.start()
    return true
end

local tick = 0
local function gameTick()
    tick = tick + 1
    local world = UEHelpers.GetWorld()
    local worldName = valid(world) and world:GetFName():ToString() or "nil"
    if worldName ~= lastWorld then
        lastWorld = worldName; CarFollow.reset(); Doors.reset(); Items.reset(); Health.mapChanged(worldName); Pause.reset(); Trunk.reset(); CarParts.reset(); Dialogue.reset()
    end
    Session.tick(worldName, tick)
    if CFG.block ~= "off" then Blocklist.apply(ROLE) end
    if Session.inGame(worldName) then
        if ROLE == "host" then Session.spawnForRemotePlayers(); WorldRep.tick(); Seats.hostTick() end
        Bodies.update()
        CarFollow.tick()
        Seats.hookInput(worldName)
        Cutscene.hookInput(worldName)
        Doors.tick()
        Items.tick()
        Health.tick()
        Pause.tick()
        Trunk.tick()
        InvSave.tick()
        CarParts.tick()
        Dialogue.tick()
        if WalkTest then WalkTest.tick(Session.peers()) end
    end
    if tick % 8 == 0 then Session.status(worldName) end
    if ROLE == "host" and tick % 40 == 0 then log("WORLDREP %s", WorldRep.summary()) end
end

-- Everything runs on the game thread. Not LoopAsync + ExecuteInGameThread: the async thread then runs Lua in the same
-- Lua state as the game thread and corrupts it (exp313: host crashed in FindAllOf, luaH_set; v1 exp9 the same).
local pollErrors = 0
LoopInGameThreadWithDelay(16, function()
    if not started then return end
    local ok, err = pcall(Session.poll)
    if not ok then
        pollErrors = pollErrors + 1
        if pollErrors <= 5 then log("poll error: %s", tostring(err)) end
    end
end)
LoopInGameThreadWithDelay(250, function()
    if not startCore() then return end
    local ok, err = pcall(gameTick)
    if not ok then log("tick error: %s", tostring(err)) end
end)
