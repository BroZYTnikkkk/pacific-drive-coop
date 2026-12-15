-- Seats: player 2 rides in the host's car as passenger. The host decides; both sides do the same to player 2's
-- character so neither corrects the other:
--   player 2 -> host  "seat" / "unseat"             (reliable lane)
--   host: seat: movement off, no collision, at the passenger point, attached to the car; the server stops
--         checking player 2's moves meanwhile (bIgnoreClientMovementErrorChecksAndCorrection);
--         unseat: detached, on its feet, at a free spot outside the passenger door
--   host -> player 2  "seated" / "place <x> <y> <z>"  player 2 does the same to its own character
-- The passenger point: the car's TempSocket_Seat (the driver's seat) moved 91.6 uu to the right (v1, measured);
-- exit spots: the game's driver exit mirrored, then fallbacks (v1 exp183/191: TeleportTo refuses spots inside
-- something, the garage furniture trapped player 2 before).
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid, objName = Util.log, Util.valid, Util.objName

local CAR_CLASS = "BaseNewCar"   -- every player car: BP_PlayerCarNew_C, the new game's intro car BP_PlayerCar_Intro_C
local CHARACTER_CLASS = "PDP_MainCharacter_C"
local PASSENGER_SIDE_OFFSET = 91.6
local PASSENGER_EXITS = { { -48, 167 }, { -48, 250 }, { -150, 167 }, { 60, 220 }, { -250, 0 } }   -- forward, right
local KEEP_WORLD = 1

return function(ctx)
    local role = ctx.role
    -- seated: this machine's view of player 2 (one passenger for now); events/lastKind/lastAt: the host's count of
    -- seat / unseat it carried out (tests check each one a moment after it happened)
    local S = { seated = false, events = 0, lastKind = nil, lastAt = 0 }
    local function noteEvent(kind) S.events, S.lastKind, S.lastAt = S.events + 1, kind, PDC.now() end

    local function car() local c = FindFirstOf(CAR_CLASS); return valid(c) and c or nil end

    -- my character = the local controller's pawn when it is a character (the manager's CharacterActor can point at
    -- the other player's copy: exp330), else the manager's (the host while driving: its pawn is the car)
    local function myCharacter()
        local ch = nil
        pcall(function()
            local p = Util.localController().Pawn
            if valid(p) and p:IsA(StaticFindObject("/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C")) then ch = p end
        end)
        if ch then return ch end
        local cm = FindFirstOf("BP_MainCharacterManager_C")
        pcall(function() ch = cm.CharacterActor end)
        return valid(ch) and ch or nil
    end

    -- host: player 2's character = the one that is not mine
    local function passengerCharacter()
        if role == "client" then return myCharacter() end
        local mine = myCharacter()
        for _, ch in ipairs(FindAllOf(CHARACTER_CLASS) or {}) do
            if valid(ch) and not (mine and ch:GetFullName() == mine:GetFullName()) then return ch end
        end
    end

    local function seatPoint(c)
        local s = c:K2_GetActorLocation()
        pcall(function() s = c.TempSocket_Seat:K2_GetComponentLocation() end)
        local r = c:GetActorRightVector()
        return { X = s.X + r.X * PASSENGER_SIDE_OFFSET, Y = s.Y + r.Y * PASSENGER_SIDE_OFFSET, Z = s.Z + 10 }
    end

    local function ignoreCorrections(ch, on)
        pcall(function() ch.CharacterMovement.bIgnoreClientMovementErrorChecksAndCorrection = on end)
    end

    local function sit(ch, c)
        pcall(function() ch:K2_DetachFromActor(KEEP_WORLD, KEEP_WORLD, KEEP_WORLD) end)
        if role == "host" then ignoreCorrections(ch, true) end
        pcall(function() ch.CharacterMovement:DisableMovement() end)
        ch:SetActorEnableCollision(false)
        ch:K2_SetActorLocation(seatPoint(c), false, {}, true)
        pcall(function() ch:K2_SetActorRotation({ Pitch = 0, Yaw = c:K2_GetActorRotation().Yaw, Roll = 0 }, true) end)
        ch:K2_AttachToActor(c, UEHelpers.FindOrAddFName("None"), KEEP_WORLD, KEEP_WORLD, KEEP_WORLD, false)
        S.seated = true
        log("SEAT %s in %s at %s (parent=%s)", objName(ch), objName(c), Util.fmtLoc(ch), objName(ch:GetAttachParentActor()))
    end

    local function standUp(ch, at)
        pcall(function() ch:K2_DetachFromActor(KEEP_WORLD, KEEP_WORLD, KEEP_WORLD) end)
        ch:SetActorEnableCollision(true)
        pcall(function()
            if ch.CapsuleComponent:GetCollisionEnabled() == 0 then ch.CapsuleComponent:SetCollisionEnabled(3) end
        end)
        pcall(function() ch.CharacterMovement:SetMovementMode(1, 0) end)     -- MOVE_Walking
        if at then pcall(function() ch:K2_TeleportTo(at, ch:K2_GetActorRotation()) end) end
        if role == "host" then ignoreCorrections(ch, false) end
        S.seated = false
    end

    -- host: a free spot outside the passenger door (the character is moved there)
    local function placeOutside(ch, c)
        local l, f, r = c:K2_GetActorLocation(), c:GetActorForwardVector(), c:GetActorRightVector()
        local rot = ch:K2_GetActorRotation()
        for _, p in ipairs(PASSENGER_EXITS) do
            local spot = { X = l.X + f.X * p[1] + r.X * p[2], Y = l.Y + f.Y * p[1] + r.Y * p[2], Z = l.Z + 25 }
            local ok, moved = pcall(function() return ch:K2_TeleportTo(spot, rot) end)
            if ok and moved then return ch:K2_GetActorLocation() end
        end
        log("SEAT no free spot next to the car for %s", objName(ch))
        return ch:K2_GetActorLocation()
    end

    local function hostSeat()
        local ch, c = passengerCharacter(), car()
        if not (ch and c) then log("SEAT refused: character=%s car=%s", objName(ch), objName(c)); return end
        sit(ch, c)
        noteEvent("in")
        PDC.send(0, "r", "seated")
    end

    local function hostUnseat()
        local ch, c = passengerCharacter(), car()
        if not (ch and c) then return end
        standUp(ch, nil)
        local at = placeOutside(ch, c)
        log("UNSEAT %s at %s", objName(ch), Util.fmtLoc(ch))
        noteEvent("out")
        PDC.send(0, "r", string.format("place %.1f %.1f %.1f", at.X, at.Y, at.Z))
    end

    -- player 2 asks: by script (tests) or with E (the Interact input, hooks below)
    local lastAsk = -1e9
    function S.requestSeat()
        if PDC.now() - lastAsk < 1000 then return end
        lastAsk = PDC.now()
        log("SEAT asking the host for the passenger seat")
        PDC.send(0, "r", "seat")
    end
    function S.requestUnseat()
        if PDC.now() - lastAsk < 1000 then return end
        lastAsk = PDC.now()
        log("UNSEAT asking the host to get out")
        PDC.send(0, "r", "unseat")
    end

    -- E on player 2 (v1's rules, owner's choice "variant a" minus the open door: door states sync with step 3):
    --   an Interact press that used nothing: riding -> get out; looking at the passenger seat -> sit down
    --   E on the passenger door while looking at the seat (the door's interaction covers the doorway) -> sit down
    local HIGHLIGHT_PRESS = "/Game/Systems/Managers/BP_HighlightManager.BP_HighlightManager_C:HighlightPress"
    local DOOR_EVENT = "/Game/Gameplay/Inventory/Items/Car/Doors/BP_CarPart_Door_Base.BP_CarPart_Door_Base_C:"
        .. "BndEvt__Highlight_K2Node_ComponentBoundEvent_%d_OnHighlightInteract__DelegateSignature"
    local LOOK_RANGE, LOOK_COS = 260, math.cos(math.rad(22))

    local function lookingAtSeat()
        local pc, c = Util.localController(), car()
        if not (valid(pc) and c) then return false end
        local cam = pc.PlayerCameraManager
        local cl, cr = cam:GetCameraLocation(), cam:GetCameraRotation()
        local p = seatPoint(c)
        local dx, dy, dz = p.X - cl.X, p.Y - cl.Y, p.Z - cl.Z
        local d = math.sqrt(dx * dx + dy * dy + dz * dz)
        if d > LOOK_RANGE or d < 1 then return false end
        local yaw, pitch = math.rad(cr.Yaw), math.rad(cr.Pitch)
        local fx, fy, fz = math.cos(pitch) * math.cos(yaw), math.cos(pitch) * math.sin(yaw), math.sin(pitch)
        return (fx * dx + fy * dy + fz * dz) / d >= LOOK_COS
    end

    local function onPress(press, interacted)
        if not press or interacted then return end
        if S.pressBlocked and S.pressBlocked() then return end   -- E skips the opening (cutscene.lua)
        if S.seated then S.requestUnseat() elseif lookingAtSeat() then S.requestSeat() end
    end
    S.onPress = onPress                    -- tests call it as if E was pressed

    local hookedFor = nil
    -- client, every game tick: (re)hook once per map (the Blueprint classes load again with a map)
    function S.hookInput(worldName)
        if role ~= "client" or hookedFor == worldName then return end
        if not valid(StaticFindObject(HIGHLIGHT_PRESS)) then return end
        hookedFor = worldName
        local okP, errP = pcall(RegisterHook, HIGHLIGHT_PRESS, function(_, pressp, interactedp)
            local press, interacted = false, true
            pcall(function() press = pressp:get() end)
            pcall(function() interacted = interactedp:get() end)
            pcall(onPress, press, interacted)
        end)
        local doors = 0
        for i = 0, 2 do
            local okD = pcall(RegisterHook, string.format(DOOR_EVENT, i), function()
                if not S.seated and lookingAtSeat() then S.requestSeat() end
            end)
            if okD then doors = doors + 1 end
        end
        log("SEAT E hooks on %s: press=%s %s doors=%d", worldName, tostring(okP), okP and "" or tostring(errP), doors)
    end

    function S.onMessage(e)
        if e.lane ~= "r" then return end
        if role == "host" then
            if e.data == "seat" then hostSeat() elseif e.data == "unseat" then hostUnseat() end
            return
        end
        if e.data == "seated" then
            local ch, c = myCharacter(), car()
            if ch and c then sit(ch, c) end
        else
            local x, y, z = e.data:match("^place (%S+) (%S+) (%S+)")
            if x then
                local ch = myCharacter()
                if ch then
                    standUp(ch, { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) })
                    log("UNSEAT me at %s", Util.fmtLoc(ch))
                end
            end
        end
    end

    -- host: a player 2 that arrives while the host drives (after a travel the game puts the host at the wheel) is
    -- seated as passenger once its character has been there 3 s (v1's join rule: never left standing in the garage)
    local arrival = { key = nil, at = 0, done = false }
    -- host: the game seats the host's character on its own (the end of the new-game opening: Exit Car, then
    -- CommandEnterCar; exp460) and takes player 2's character out of the car on the way: a player 2 who rode along
    -- is seated as passenger again a second after the host's character entered the car (the game's own call, hooked)
    local ENTER_CAR = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:CommandEnterCar"
    local enterHooked = false
    local function hostHookEnter()
        if enterHooked or not valid(StaticFindObject(ENTER_CAR)) then return end
        enterHooked = true
        local ok, err = pcall(RegisterHook, ENTER_CAR, function(selfp)
            local mine = false
            pcall(function() mine = selfp:get():IsLocallyControlled() end)
            if not mine or not S.seated then return end
            ExecuteInGameThreadWithDelay(1000, function()
                local ch = passengerCharacter()
                local attached = false
                pcall(function() attached = valid(ch:GetAttachParentActor()) end)
                if ch and S.seated and not attached then
                    log("SEAT the game took player 2 out of the car while seating the host: passenger seat again")
                    hostSeat()
                end
            end)
        end)
        log("SEAT host enter-car hook: %s %s", tostring(ok), ok and "" or tostring(err))
    end
    function S.hostTick()
        if role ~= "host" then return end
        hostHookEnter()
        local ch = passengerCharacter()
        local key = ch and ch:GetFullName() or nil
        if key ~= arrival.key then arrival.key, arrival.at, arrival.done = key, PDC.now(), false end
        if not key or arrival.done or PDC.now() - arrival.at < 3000 then return end
        arrival.done = true
        local driving = false
        -- (at the wheel the host's pawn stays its character, attached to the car: exp451)
        pcall(function()
            local p = Util.localController().Pawn
            local carCls = StaticFindObject("/Script/PenDriverPro.BaseNewCar")
            if p:IsA(carCls) then driving = true; return end
            local parent = p:GetAttachParentActor()
            driving = valid(parent) and parent:IsA(carCls)
        end)
        log("SEAT player 2 arrived (host at the wheel: %s)", tostring(driving))
        local attached = false
        pcall(function() attached = valid(ch:GetAttachParentActor()) end)
        if driving and not attached then
            log("SEAT player 2 arrived while the host drives: passenger seat")
            hostSeat()
        end
    end

    function S.passenger() return passengerCharacter() end
    function S.seatPoint(c) return seatPoint(c) end
    function S.car() return car() end

    return S
end
