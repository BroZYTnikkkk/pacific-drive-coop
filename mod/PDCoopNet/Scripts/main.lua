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
--   test = walk                       (automated tests only: walktest.lua)
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local CFG = Util.readSettings("ue4ss/Mods/PDCoopNet/session.txt", {
    role = "off", map = "/Game/Maps/RunProto/RB_Garage", address = "127.0.0.1:7777",
    chanHost = "127.0.0.1", chanPort = "7778", traceSpawns = "", traceCalls = "", block = "on", test = "",
})
local ROLE = CFG.role
log("v2 starting, role=%s map=%s address=%s", ROLE, CFG.map, CFG.address)
if ROLE ~= "host" and ROLE ~= "client" then return end

local Session = require("session")({ cfg = CFG, role = ROLE })
local Bodies = require("bodies")({ role = ROLE })
local Blocklist = require("blocklist")
local WalkTest = nil
if CFG.test == "walk" then
    WalkTest = require("walktest")({ role = ROLE })
    table.insert(Session.handlers, WalkTest.onMessage)
end

local started = false
local function startCore()
    if started or PDC == nil then return started end
    started = true
    log("PDC %s", tostring(PDC.version))
    for pattern in CFG.traceSpawns:gmatch("[^,%s]+") do PDC.traceSpawns(pattern) end
    for pattern in CFG.traceCalls:gmatch("[^,%s]+") do PDC.traceCalls(pattern) end
    return true
end

local tick = 0
local function gameTick()
    tick = tick + 1
    local world = UEHelpers.GetWorld()
    local worldName = valid(world) and world:GetFName():ToString() or "nil"
    Session.tick(worldName, tick)
    if ROLE == "client" and CFG.block ~= "off" then Blocklist.apply(worldName) end
    if Session.inGame(worldName) then
        if ROLE == "host" then Session.spawnForRemotePlayers() end
        Bodies.update()
        if WalkTest then WalkTest.tick(Session.peers()) end
    end
    if tick % 8 == 0 then Session.status(worldName) end
end

LoopAsync(250, function()
    if not startCore() then return false end
    ExecuteInGameThread(function()
        local ok, err = pcall(gameTick)
        if not ok then log("tick error: %s", tostring(err)) end
    end)
    return false
end)
