-- PDCoopNet v2: Pacific Drive co-op, the Lua side. Needs the C++ core PDCoopCore (gives the global table PDC).
-- The host's game is a UE listen server; player 2 is a thin UE client: the world comes from the host, player 2's own
-- single-player logic is blocked at the source by PDCoopCore (see blocklist.lua).
--
-- Settings: ue4ss/Mods/PDCoopNet/session.txt, "key = value" lines:
--   role = auto | host | client | off (auto, the default: chosen in the game. Starting or continuing a game from
--                                      the main menu makes this player the host; accepting a Steam invite or
--                                      "Join game" in the menu, or F8 there (the first friend hosting), player 2.
--                                      auto means transport = steam. off: the mod does nothing)
--   map = /Game/Maps/RunProto/RB_Garage   (role = host: the map it opens with ?listen once the main menu is up)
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
--   autoStart = on                    (role = auto, tests: 8 s into the menu open the map without ?listen, as a
--                                      player starting the game would)
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local CFG = Util.readSettings("ue4ss/Mods/PDCoopNet/session.txt", {
    role = "auto", map = "/Game/Maps/RunProto/RB_Garage", address = "127.0.0.1:7777",
    chanHost = "127.0.0.1", chanPort = "7778", traceSpawns = "", traceCalls = "", block = "on", test = "", carDrive = "40", worldrep = "on",
    transport = "direct", join = "auto", uePort = "7777", mock = "", autoInvite = "", autoStart = "", open = "on",
})
-- Steam started the game for an accepted invite ("+connect_lobby <id>"): player 2 of that lobby, whatever session.txt says
local launchLobby = PDC.steamLaunchLobby()
if launchLobby ~= "" then
    CFG.role = "client"
    CFG.transport = CFG.transport == "mock" and "mock" or "steam"
    CFG.join = launchLobby
    log("started by a Steam invite to lobby %s: player 2", launchLobby)
end
log("v2 starting, role=%s map=%s address=%s", CFG.role, CFG.map, CFG.address)
if CFG.role ~= "host" and CFG.role ~= "client" and CFG.role ~= "auto" then return end
if CFG.role == "auto" then
    if CFG.transport == "direct" then CFG.transport = "steam" end
    CFG.open = "off"   -- the player starts the game: nothing opens a map by itself
end

local ROLE = nil
local Session, Blocklist, Bodies, Seats, CarFollow, WorldRep, Doors, Items, Health, Pause, Trunk, CarParts, Dialogue, Cutscene, InvSave
local WalkTest = nil
local function begin(role)
    ROLE = role
    CFG.role = role
    log("role %s", role)
    Session = require("session")({ cfg = CFG, role = ROLE })
    Bodies = require("bodies")({ role = ROLE })
    Blocklist = require("blocklist")
    Seats = require("seats")({ role = ROLE })
    CarFollow = require("carfollow")({ role = ROLE, peers = function() return Session.peers() end })
    WorldRep = require("worldrep")({ role = ROLE })
    Doors = require("doors")({ role = ROLE, peers = function() return Session.peers() end })
    Items = require("items")({ role = ROLE, peers = function() return Session.peers() end })
    Health = require("health")({ role = ROLE, peers = function() return Session.peers() end })
    Pause = require("pause")({ role = ROLE, peers = function() return Session.peers() end })
    Trunk = require("trunk")({ role = ROLE, peers = function() return Session.peers() end, items = Items })
    CarParts = require("carparts")({ role = ROLE, peers = function() return Session.peers() end, trunk = Trunk, items = Items })
    Dialogue = require("dialogue")({ role = ROLE, peers = function() return Session.peers() end })
    Cutscene = require("cutscene")({ role = ROLE, peers = function() return Session.peers() end })
    Seats.pressBlocked = Cutscene.skippable
    InvSave = require("invsave")({ role = ROLE, peers = function() return Session.peers() end, trunk = Trunk })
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
    if TESTS[CFG.test] then
        WalkTest = require(TESTS[CFG.test])({ role = ROLE, seats = Seats, carFollow = CarFollow, doors = Doors, items = Items, health = Health, pause = Pause, trunk = Trunk, invsave = InvSave, cutscene = Cutscene, carparts = CarParts, dialogue = Dialogue,
            drive = tonumber(CFG.carDrive), map = CFG.map, peers = function() return Session.peers() end })
        table.insert(Session.handlers, WalkTest.onMessage)
    end
end

-- role = auto: until the player chooses, only the Steam bridge runs (it receives invites) and the menu says how to
-- host or join. A map load out of the main menu (the player started or continued a game) makes this player the host:
-- the choice is made in the LoadMap pre-hook, before PDCoopCore's travel hook, so that very load listens. An invite
-- accepted or "Join game" used in the menu, or F8 there, makes it player 2. A choice holds until the game restarts.
local MENU = "RB_MainMenu"
-- short lines: the version box squeezes a long line to fit its width (exp501: unreadable)
local MENU_HINT = "CO-OP: Play = host for Steam friends\nJoin: Steam invite / Join game, or F8"
local choose = nil
if CFG.role == "auto" then
    choose = { menuSince = nil, noted = false, f8 = false, decided = nil, autoStarted = false }
    local ok, err = PDC.steamStart(CFG.transport, CFG.mock or "")
    log("CHOOSE waiting for the player (Steam bridge %s: %s %s)", CFG.transport, tostring(ok), tostring(err or ""))
    PDC.travelListen(false)   -- installs the native travel hook now; the pre-hook below turns listening on
    local okHook, errHook = pcall(RegisterLoadMapPreHook, function()
        if choose.decided then return end
        local w = UEHelpers.GetWorld()
        local name = valid(w) and w:GetFName():ToString() or "nil"
        if name == MENU and choose.menuSince then
            choose.decided = "host"
            PDC.travelListen(true)
            log("CHOOSE a game is starting from the main menu: this player hosts")
        end
    end)
    if not okHook then log("CHOOSE no LoadMap pre-hook: %s", tostring(errHook)) end
    pcall(RegisterKeyBind, Key.F8, function() choose.f8 = true end)   -- not the game thread: the tick does the work
end

-- The menu hint: our own text block at the bottom of the menu's center overlay (the version box squeezes text to a
-- few pixels, exp501/502); the version line (collapsed in this build, made visible) if that cannot be made.
local menuHint = { widget = nil, menu = nil }
local function menuText(text)
    local menu = FindFirstOf("UMG_MainMenu_C")
    if not valid(menu) then return false end
    local key = menu:GetFullName()
    if menuHint.menu ~= key or not valid(menuHint.widget) then
        menuHint.menu, menuHint.widget = key, nil
        local ok, err = pcall(function()
            local tb = StaticConstructObject(StaticFindObject("/Script/UMG.TextBlock"), menu.WidgetTree, FName("PDCoopHint"))
            local slot = menu.CenterOverlay:AddChildToOverlay(tb)
            slot:SetHorizontalAlignment(2)   -- center
            slot:SetVerticalAlignment(3)     -- bottom
            slot:SetPadding({ Left = 0, Top = 0, Right = 0, Bottom = 400 })   -- above the "Olympic Peninsula" band (the overlay is scaled: exp504)
            tb:SetJustification(1)           -- center
            tb:SetShadowOffset({ X = 2, Y = 2 })
            tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.9 })
            tb:SetColorAndOpacity({ SpecifiedColor = { R = 1, G = 0.82, B = 0.5, A = 1 }, ColorUseRule = 0 })
            menuHint.widget = tb
            local okFont, errFont = pcall(function()
                tb.Font.Size = 46
                tb:SetFont(tb.Font)
            end)
            if not okFont then log("CHOOSE menu hint font: %s", tostring(errFont)) end
        end)
        log("CHOOSE menu hint widget: %s %s", tostring(ok), ok and "" or tostring(err))
    end
    if valid(menuHint.widget) then
        return pcall(function() menuHint.widget:SetText(FText(text)) end)
    end
    return pcall(function()
        local t = menu.GameVersion.EngineVersionText
        t:SetText(FText(text))
        t:SetVisibility(4)   -- SelfHitTestInvisible
        menu.GameVersion.VersionBox:SetVisibility(4)
    end)
end

local function chooseTick()
    local w = UEHelpers.GetWorld()
    local name = valid(w) and w:GetFName():ToString() or "nil"
    if name == MENU then choose.menuSince = choose.menuSince or PDC.now() else choose.menuSince = nil end
    PDC.steamTick()
    for _, line in ipairs(PDC.steamLog()) do log("%s", line) end
    if choose.decided then return choose.decided end
    if not choose.menuSince then return nil end
    for _, inv in ipairs(PDC.steamInvites()) do
        CFG.join = inv.lobby
        choose.decided = "client"   -- (its own connect is a map load out of the menu too: not a host)
        log("CHOOSE invite from %s accepted in the menu: player 2 of lobby %s", inv.name ~= "" and inv.name or inv.from, inv.lobby)
        menuText(string.format("CO-OP: joining %s...", inv.name ~= "" and inv.name or inv.from))
        return "client"
    end
    if choose.f8 then
        choose.f8 = false
        CFG.join = "auto"
        choose.decided = "client"
        log("CHOOSE F8 in the menu: player 2 of the first friend who hosts")
        menuText("CO-OP: looking for a friend\nwho hosts...")
        return "client"
    end
    local since = PDC.now() - choose.menuSince
    -- the menu has no HUD warning list (exp498: 0 lists), so the hint goes into the version line of the main menu
    -- (UMG_MainMenu_C.GameVersion.EngineVersionText); the widget comes up a while after the map
    if not choose.noted and since > 2000 then
        if menuText(MENU_HINT) then
            choose.noted = true
            log("CHOOSE menu hint shown")
            if CFG.test ~= "" then
                ExecuteInGameThreadWithDelay(1500, function() log("CHOOSE screenshot of the menu hint"); Util.console("shot showui") end)
            end
        end
    end
    if CFG.autoStart == "on" and not choose.autoStarted and since > 8000 then
        choose.autoStarted = true
        log("CHOOSE test: starting the game from the menu (open %s)", CFG.map)
        Util.console("open " .. CFG.map)
    end
end

local started = false
local lastWorld = nil
local function startCore()
    if started or PDC == nil or not ROLE then return started end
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
    if not ROLE then
        local role = CFG.role
        if choose then
            local okC, r = pcall(chooseTick)
            if not okC then log("choose error: %s", tostring(r)) end
            role = okC and r or nil
        end
        if not role then return end
        local okB, errB = pcall(begin, role)
        if not okB then log("begin error: %s", tostring(errB)) end
    end
    if not startCore() then return end
    local ok, err = pcall(gameTick)
    if not ok then log("tick error: %s", tostring(err)) end
end)
