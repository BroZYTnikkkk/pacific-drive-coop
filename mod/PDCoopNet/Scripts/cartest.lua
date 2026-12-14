-- Test only (session.txt: test = car). Step 2: the host gets into its car and drives forward / back by script; both
-- sides sample the car every frame. Player 2 checks how the host's car looks on its side:
--   jumps  = frames where the car's velocity changed by more than 1000 uu/s (maxJump: the largest change, uu/s)
--   sink   = lowest car Z minus the Z it started at (negative = sank)
--   posError = car position on player 2 vs the host's own, once the car stands still at the end
--   seatErr = player 2's character away from the passenger point of the car (each side, its own view), max
-- Timeline (seconds after the host's "car <t>" message): 0 host enters (fallbacks at 2.5 and 5), 1 player 2 asks
-- for the passenger seat, 7 ignition + gear, 9..9+DRIVE driving, then 6 s standing still, positions exchanged,
-- CARCHECK lines, CARDONE.
local Util = require("util")
local log, valid, objName = Util.log, Util.valid, Util.objName

local CAR_CLASS = "BP_PlayerCarNew_C"
local CYCLES = 10       -- get out / sit down cycles after the drive (E, as player 2 presses it)

return function(ctx)
    local role = ctx.role
    local DRIVE = ctx.drive or 40      -- seconds of driving: 4 s forward, 4 s back, ... (session.txt carDrive)
    local cyc = { outOk = 0, inOk = 0, bad = 0 }
    local hostChecked, hostOuts, hostIns = nil, 0, 0   -- host: seat events already checked (nil: cycles not begun)
    local checkOut, checkIn, aimAtSeat
    local T = {}
    local t0 = nil
    local done = {}
    local remote = nil
    local s = { frames = 0, jumps = 0, maxJump = 0, last = nil, startZ = nil, minZ = nil, maxSpeed = 0,
        seatErr = 0, seatFrames = 0 }
    local sampling = false

    local function now() return PDC.now() / 1000 end
    local function car() local c = FindFirstOf(CAR_CLASS); return valid(c) and c or nil end
    local function once(key, fn) if not done[key] then done[key] = true; fn() end end

    local function callBP(obj, fname, ...)
        local cls = obj:GetClass():GetFullName():match("%s(%S+)$")
        local fn = StaticFindObject(cls .. ":" .. fname)
        if not valid(fn) then error("UFunction not found: " .. cls .. ":" .. fname) end
        return fn(obj, ...)
    end

    -- every frame on both sides while the test runs
    local function sample()
        local c = car()
        if not c then return end
        local l = c:K2_GetActorLocation()
        if not s.startZ then s.startZ = l.Z; s.minZ = l.Z end
        if l.Z < s.minZ then s.minZ = l.Z end
        -- a jump: the car's velocity (moved distance / real frame time) changes by more than 1000 uu/s in one frame
        -- (a car brakes at ~1000 uu/s per second); per-frame distance alone flagged frame-time jitter (two games on
        -- one PC at 10-20 fps) and even the host's own physics
        local tnow = PDC.now()
        if s.last and s.lastT then
            local dt = (tnow - s.lastT) / 1000
            if dt > 0.004 then
                local v = { X = (l.X - s.last.X) / dt, Y = (l.Y - s.last.Y) / dt, Z = (l.Z - s.last.Z) / dt }
                if s.lastV then
                    local dv = math.sqrt((v.X - s.lastV.X) ^ 2 + (v.Y - s.lastV.Y) ^ 2 + (v.Z - s.lastV.Z) ^ 2)
                    if dv > s.maxJump then s.maxJump = dv end
                    if dv > 1000 then
                        s.jumps = s.jumps + 1
                        if s.jumps <= 10 then log("CARJUMP %s velocity changed %.0f uu/s in %.0f ms at %s", role, dv, dt * 1000, Util.fmtLoc(c)) end
                    end
                end
                s.lastV = v
            end
        end
        s.lastT = tnow
        s.last = l
        s.frames = s.frames + 1
        local v = c:GetVelocity()
        local sp = math.sqrt(v.X * v.X + v.Y * v.Y)
        if sp > s.maxSpeed then s.maxSpeed = sp end
        if ctx.seats.seated then
            local ch = ctx.seats.passenger()
            if ch then
                local p, q = ch:K2_GetActorLocation(), ctx.seats.seatPoint(c)
                local e = math.sqrt((p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2 + (p.Z - q.Z) ^ 2)
                s.seatFrames = s.seatFrames + 1
                if e > s.seatErr then s.seatErr = e end
            end
        end
    end

    local function startSampling()
        if sampling then return end
        sampling = true
        LoopInGameThreadWithDelay(16, function() if sampling then pcall(sample) end end)
    end

    local function driving()
        local pc, c = Util.localController(), car()
        return pc and c and valid(pc.Pawn) and pc.Pawn:GetFullName() == c:GetFullName()
    end

    -- v1's way: the game's own seating, then the driver's door, then possessing the car directly
    local function hostEnter()
        local pc = Util.localController()
        local ch = pc and pc.Pawn
        local ok, err = pcall(function() callBP(ch, "CommandEnterCar", true, nil, false) end)
        log("CARTEST enter ok=%s %s", tostring(ok), ok and "" or tostring(err))
    end
    local function hostEnterDoor()
        if driving() then return end
        local c = car()
        local ok, err = pcall(function()
            callBP(c, "BndEvt__Highlight_EnterDoor_K2Node_ComponentBoundEvent_0_OnHighlightInteract__DelegateSignature",
                c.Highlight_EnterDoor, nil)
        end)
        log("CARTEST door enter ok=%s %s", tostring(ok), ok and "" or tostring(err))
    end
    local function hostPossess()
        if driving() then return end
        local pc, c = Util.localController(), car()
        local ok, err = pcall(function() pc:Possess(c) end)
        pcall(function() callBP(FindFirstOf("BP_CarManager_C"), "Register Car Possessed", true) end)
        log("CARTEST possess ok=%s %s driving=%s", tostring(ok), ok and "" or tostring(err), tostring(driving()))
    end

    local function carState(c)
        local carm = FindFirstOf("BP_CarManager_C")
        local out = {}
        local function add(k, f) local ok, v = pcall(f); out[#out + 1] = k .. "=" .. (ok and tostring(v) or "?") end
        add("ign", function() return carm.CarIgnitionState end)
        add("gear", function() return carm.MyCarGearBox end)
        add("engineOn", function() return c.EngineOn end)
        add("sim", function() return c.Chassis:IsSimulatingPhysics(require("UEHelpers").FindOrAddFName("None")) end)
        add("awake", function() return c.Chassis:IsAnyRigidBodyAwake() end)
        add("throttle", function() return c.VehicleController.ThrottleInput end)
        add("rawThrottle", function() return c.VehicleController.RawThrottleInput end)
        add("rawBrake", function() return c.VehicleController.RawBrakeInput end)
        add("vcClass", function() return c.VehicleController:GetClass():GetFName():ToString() end)
        add("brake", function() return c.VehicleController.BrakeInput end)
        add("parking", function() return c.VehicleController.bParkingBrakeActive end)
        add("rpm", function() return c.VehicleController:GetEngineRotationSpeed() end)
        add("gearNow", function() return c.VehicleController:GetCurrentGear() end)
        return table.concat(out, " ")
    end

    local function hostStart()
        local c = car()
        local pc = Util.localController()
        log("CARTEST host pawn=%s", objName(pc and pc.Pawn))
        local ok2, e2 = pcall(function() c:ManualSetIgnition_NoAnim(2) end)
        local ok3, e3 = pcall(function() c:ManualActivate_Gearbox(1, true) end)
        pcall(function() c.VehicleController:SetParkingBrakeActive(false) end)
        log("CARTEST ignition ok=%s %s gear ok=%s %s", tostring(ok2), ok2 and "" or tostring(e2), tostring(ok3), ok3 and "" or tostring(e3))
    end

    -- the car's own controller hands the keyboard's throttle axis (0, nobody presses keys here) to the car every
    -- frame (exp318: BP_Controller_PlayerCar "Input Car Throttle Brake" -> AccelerateBrake); off while the script drives
    local INPUT = "BP_Controller_PlayerCar_C:Input Car Throttle Brake"
    local function hostDrive()
        PDC.block(INPUT, "all")
        local start = now()
        local handle
        handle = LoopInGameThreadWithDelay(16, function()
            local e = now() - start
            local c = car()
            if not c then return end
            if e >= DRIVE then
                pcall(function() c.VehicleController.ThrottleInput = 0; c.VehicleController.BrakeInput = 1.0 end)
                pcall(function() c.VehicleController:SetParkingBrakeActive(true) end)
                PDC.unblock(INPUT)
                CancelDelayedAction(handle)
                return
            end
            -- the car's VehicleControllerComponent inputs directly (its own input path, AccelerateBrake, kept the brake
            -- on at a standstill; dev probe on the live host: throttle 1 = forward to 700 uu/s, -1 = reverse); the
            -- chassis falls asleep after 4 s still, so wake it every frame
            local dir = (math.floor(e / 4) % 2 == 0) and 1.0 or -1.0
            pcall(function()
                local vc = c.VehicleController
                vc.ThrottleInput = dir
                vc.BrakeInput = 0.0
                vc:SetParkingBrakeActive(false)
                vc:Wake()
            end)
        end)
    end

    -- player 2's character as this side sees it
    local function passengerState()
        local ch, c = ctx.seats.passenger(), car()
        if not (ch and c) then return nil end
        local p, q, cl = ch:K2_GetActorLocation(), ctx.seats.seatPoint(c), c:K2_GetActorLocation()
        local parent = ch:GetAttachParentActor()
        local mode = -1
        pcall(function() mode = ch.CharacterMovement.MovementMode end)
        return {
            attached = valid(parent) and parent:GetFullName() == c:GetFullName(),
            seatErr = math.sqrt((p.X - q.X) ^ 2 + (p.Y - q.Y) ^ 2 + (p.Z - q.Z) ^ 2),
            fromCar = math.sqrt((p.X - cl.X) ^ 2 + (p.Y - cl.Y) ^ 2),
            dz = p.Z - cl.Z, mode = mode, at = Util.fmtLoc(ch),
        }
    end

    checkOut = function(k)
        local st = passengerState()
        local ok = st and not st.attached and st.mode == 1 and st.fromCar > 100 and st.fromCar < 450
            and st.dz > -150 and st.dz < 150
        if ok then cyc.outOk = cyc.outOk + 1 else cyc.bad = cyc.bad + 1 end
        log("SEATCYCLE %s %d out %s attached=%s mode=%s fromCar=%.0f dz=%.0f at %s", role, k, ok and "ok" or "BAD",
            tostring(st and st.attached), tostring(st and st.mode), st and st.fromCar or -1, st and st.dz or 0,
            st and st.at or "?")
    end

    checkIn = function(k)
        local st = passengerState()
        local ok = st and st.attached and st.seatErr < 150
        if ok then cyc.inOk = cyc.inOk + 1 else cyc.bad = cyc.bad + 1 end
        log("SEATCYCLE %s %d in %s attached=%s seatErr=%.0f at %s", role, k, ok and "ok" or "BAD",
            tostring(st and st.attached), st and st.seatErr or -1, st and st.at or "?")
    end

    -- player 2 turns to the passenger seat (as a player would before pressing E)
    aimAtSeat = function()
        local pc, c = Util.localController(), car()
        if not (valid(pc) and c) then return end
        local cam = pc.PlayerCameraManager:GetCameraLocation()
        local rot = require("UEHelpers").GetKismetMathLibrary():FindLookAtRotation(cam, ctx.seats.seatPoint(c))
        pc:SetControlRotation(rot)
    end

    function T.onMessage(e)
        if e.data:match("^car ") and role == "client" then t0 = now(); log("CARTEST start from host") end
        local x, y, z = e.data:match("^cpos (%S+) (%S+) (%S+)")
        if x then remote = { X = tonumber(x), Y = tonumber(y), Z = tonumber(z) } end
    end

    function T.tick(peers)
        if not t0 then
            if role == "host" and #(FindAllOf("PDP_MainCharacter_C") or {}) >= 2 and next(peers) and car() then
                once("start", function()
                    ExecuteInGameThreadWithDelay(5000, function()
                        t0 = now()
                        PDC.send(0, "r", "car 0")
                        log("CARTEST start")
                    end)
                end)
            end
            return
        end
        local t = now() - t0
        startSampling()
        if role == "host" then
            once("enter", hostEnter)
            if t >= 2.5 then once("door", hostEnterDoor) end
            if t >= 5 then once("possess", hostPossess) end
            if t >= 7 then once("ignite", hostStart) end
            if t >= 9 then once("drive", hostDrive) end
            if t >= 19 then once("shot", function() log("CARSHOT host driving"); Util.console("HighResShot 1") end) end
        else
            if t >= 1 then once("seat", function() ctx.seats.requestSeat() end) end
            if t >= 20 then once("shot", function() log("CARSHOT client riding"); Util.console("HighResShot 1") end) end
        end
        if math.floor(t) % 5 == 0 then
            once("status" .. math.floor(t), function()
                local c = car()
                local v = c and c:GetVelocity() or { X = 0, Y = 0 }
                local pc = Util.localController()
                log("CARSTAT %s t=%d car=%s speed=%.0f frames=%d jumps=%d pawn=%s seated=%s states=%d", role,
                    math.floor(t), Util.fmtLoc(c), math.sqrt(v.X * v.X + v.Y * v.Y), s.frames, s.jumps,
                    objName(pc and pc.Pawn), tostring(ctx.seats.seated), ctx.carFollow.stats.states)
                local ns = PDC.stats()
                log("CARNET %s t=%d carSent=%d carStates=%d sent=%d received=%d collapsed=%d", role, math.floor(t),
                    ctx.carFollow.stats.sent or 0, ctx.carFollow.stats.states, ns.sent, ns.received, ns.latestCollapsed)
            end)
        end
        local tEnd = 9 + DRIVE + 6
        if t >= tEnd and role == "host" then
            once("report", function()
                local l = car():K2_GetActorLocation()
                PDC.send(0, "r", string.format("cpos %.1f %.1f %.1f", l.X, l.Y, l.Z))
            end)
        end
        -- get out / sit down cycles, 4 s each, from tEnd + 4: E to get out, check; aim at the seat, E, check
        local c0 = tEnd + 4
        if t >= c0 and t < c0 + CYCLES * 4 then
            local k = math.floor((t - c0) / 4)
            local u = (t - c0) - k * 4
            if role == "client" and u >= 0 then once("out" .. k, function() ctx.seats.onPress(true, false) end) end
            if role == "client" and u >= 1.4 and u < 2.0 then once("chkout" .. k, function() checkOut(k) end) end
            if role == "client" and u >= 2.0 then once("aim" .. k, aimAtSeat) end
            if role == "client" and u >= 2.4 then once("in" .. k, function() ctx.seats.onPress(true, false) end) end
            if role == "client" and u >= 3.4 then once("chkin" .. k, function() checkIn(k) end) end
        end
        -- the host checks each seat / unseat it carried out 1 s after it (player 2's clock runs apart from the
        -- host's, by up to a second under bad_wifi: exp333 checked before player 2 had asked)
        local se = ctx.seats
        if role == "host" and t >= c0 - 1 and hostChecked == nil then hostChecked = se.events end
        if role == "host" and hostChecked and t >= c0 - 1 and t < c0 + CYCLES * 4 + 3 and se.events > hostChecked
            and PDC.now() - se.lastAt >= 1000 then
            hostChecked = se.events
            if se.lastKind == "out" then checkOut(hostOuts); hostOuts = hostOuts + 1
            else checkIn(hostIns); hostIns = hostIns + 1 end
        end
        if t >= c0 + CYCLES * 4 + (role == "host" and 3 or 1) then
            once("check", function()
                sampling = false
                local err = -1
                local c = car()
                if role == "client" and remote and c then
                    local l = c:K2_GetActorLocation()
                    err = math.sqrt((l.X - remote.X) ^ 2 + (l.Y - remote.Y) ^ 2 + (l.Z - remote.Z) ^ 2)
                end
                log("CARCHECK|%s|frames=%d|jumps=%d|maxJump=%.0f|sink=%.0f|maxSpeed=%.0f|posError=%.1f|seatFrames=%d|seatErr=%.0f|delay=%.0f|car=%s",
                    role, s.frames, s.jumps, s.maxJump, (s.minZ or 0) - (s.startZ or 0), s.maxSpeed, err, s.seatFrames,
                    s.seatErr, ctx.carFollow.stats.delay, objName(c))
                log("SEATCHECK|%s|out=%d|in=%d|bad=%d|cycles=%d", role, cyc.outOk, cyc.inOk, cyc.bad, CYCLES)
                log("CARDONE|%s", role)
            end)
        end
    end

    return T
end
