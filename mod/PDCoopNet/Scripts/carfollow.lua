-- The host's car on player 2: smooth under lag.
-- The host simulates the car. Every frame it sends the car's state on our channel, latest-only lane, key "car":
--   "c <hostMs> x y z pitch yaw roll vx vy vz"
-- Player 2's copy is kinematic (physics and the vehicle simulation off: left to its own physics it flew around the
-- garage, exp314: 10 000 uu/s while the host's car stood still) and ignores the engine's replicated movement (each
-- update snapped it; v1's smoothing on top of those snaps stayed jerky, owner's playtest). Instead it is drawn a
-- little in the past, between the two host states around that moment (snapshot interpolation); positions use the
-- velocities too (Hermite), so the path stays smooth when updates are 50 ms or more apart. The delay follows the
-- jitter of the arrivals (100..400 ms); past the newest state it extrapolates by velocity for at most 250 ms. When
-- the target jumps anyway (an extrapolation that was wrong, e.g. a reversal during a loss burst), the jump becomes an
-- offset that fades over ~150 ms (exp326: 89 uu in one frame at a reversal on bad_wifi).
local Util = require("util")
local log, valid, objName = Util.log, Util.valid, Util.objName

local CAR_CLASS = "BP_PlayerCarNew_C"
local MIN_DELAY, MAX_DELAY, MAX_EXTRAPOLATE = 100, 400, 250     -- ms
local KEEP = 64                                                  -- states kept

return function(ctx)
    local role = ctx.role
    local F = { stats = { states = 0, extrapolated = 0, delay = MIN_DELAY } }
    local buf = {}                 -- states in host time order: {t, x, y, z, p, yw, r, vx, vy, vz}
    local offsets = {}             -- recent (arrival - hostMs)
    local followed = nil           -- full name of the car made kinematic
    local loop = nil
    local smooth = {}              -- client: last target and the fading continuity offset
    local SMOOTH_TAU = 150         -- ms

    -- cached: looking it up every frame costs (v1: object scans every 200 ms slowed the game); only while missing
    local cached, cachedAt = nil, 0
    local function car()
        if cached and valid(cached) then return cached end
        local now = PDC.now()
        -- while there is none, look often: player 2's copy flies on its own physics until made kinematic (exp335:
        -- 0.7 s of flight after it came in, found by the 1 s lookup)
        if now - cachedAt < 100 then return nil end
        cachedAt = now
        local c = FindFirstOf(CAR_CLASS)
        cached = valid(c) and c or nil
        return cached
    end

    local function angleDelta(a, b)
        local d = (b - a) % 360
        if d > 180 then d = d - 360 end
        return d
    end

    -- host: send every frame
    local function hostFrame()
        if not next(ctx.peers()) then return end
        local c = car()
        if not c then return end
        local l, r, v = c:K2_GetActorLocation(), c:K2_GetActorRotation(), c:GetVelocity()
        F.stats.sent = (F.stats.sent or 0) + 1
        PDC.send(0, "l", string.format("c %.0f %.1f %.1f %.1f %.2f %.2f %.2f %.1f %.1f %.1f", PDC.now(), l.X, l.Y, l.Z,
            r.Pitch, r.Yaw, r.Roll, v.X, v.Y, v.Z), "car")
    end

    local function makeKinematic(c)
        local name = c:GetFullName()
        if followed == name then return end
        followed = name
        buf = {}
        local okM = pcall(function() c:SetReplicateMovement(false) end)
        local okK = pcall(function() c.Chassis:SetSimulatePhysics(false) end)
        local okV = pcall(function() c.VehicleController:SetComponentTickEnabled(false) end)
        log("CARFOLLOW %s: engine movement off=%s kinematic=%s vehicle tick off=%s", objName(c), tostring(okM),
            tostring(okK), tostring(okV))
    end

    -- the state at host time t, or nil
    local function sampleAt(t)
        local n = #buf
        if n == 0 then return nil end
        if t >= buf[n].t then
            local s = buf[n]
            local dt = math.min(t - s.t, MAX_EXTRAPOLATE) / 1000
            if t - s.t > 0 then F.stats.extrapolated = F.stats.extrapolated + 1 end
            return s.x + s.vx * dt, s.y + s.vy * dt, s.z + s.vz * dt, s.p, s.yw, s.r, s.vx, s.vy, s.vz
        end
        if t <= buf[1].t then local s = buf[1]; return s.x, s.y, s.z, s.p, s.yw, s.r, s.vx, s.vy, s.vz end
        local i = n - 1
        while i > 1 and buf[i].t > t do i = i - 1 end
        local a, b = buf[i], buf[i + 1]
        local span = (b.t - a.t) / 1000
        local u = span > 0 and (t - a.t) / (b.t - a.t) or 1
        -- cubic Hermite with the velocities as tangents
        local u2, u3 = u * u, u * u * u
        local h00, h10, h01, h11 = 2 * u3 - 3 * u2 + 1, u3 - 2 * u2 + u, -2 * u3 + 3 * u2, u3 - u2
        local function herm(p0, v0, p1, v1) return h00 * p0 + h10 * span * v0 + h01 * p1 + h11 * span * v1 end
        return herm(a.x, a.vx, b.x, b.vx), herm(a.y, a.vy, b.y, b.vy), herm(a.z, a.vz, b.z, b.vz),
            a.p + angleDelta(a.p, b.p) * u, a.yw + angleDelta(a.yw, b.yw) * u, a.r + angleDelta(a.r, b.r) * u,
            a.vx + (b.vx - a.vx) * u, a.vy + (b.vy - a.vy) * u, a.vz + (b.vz - a.vz) * u
    end

    local function clientFrame()
        local c = car()
        if not c then return end
        makeKinematic(c)
        if #buf == 0 or #offsets == 0 then return end
        -- host time now = local now - min offset (the fastest arrival); jitter = spread above it
        local minOff, sum = math.huge, 0
        for _, o in ipairs(offsets) do if o < minOff then minOff = o end end
        for _, o in ipairs(offsets) do sum = sum + (o - minOff) end
        local jitter = sum / #offsets
        local delay = math.max(MIN_DELAY, math.min(MAX_DELAY, 50 + 3 * jitter))
        F.stats.delay = delay
        local now = PDC.now()
        local x, y, z, p, yw, r, vx, vy, vz = sampleAt(now - minOff - delay)
        if not x then return end
        -- continuity: when the target jumps (the buffer ran dry and the extrapolation was wrong, e.g. at a reversal
        -- under loss), the jump goes into an offset that fades over ~150 ms instead of onto the screen
        local o = smooth
        local dt = o.at and math.min((now - o.at) / 1000, 0.1) or 0
        if o.x then
            local ex, ey, ez = o.x + o.vx * dt, o.y + o.vy * dt, o.z + o.vz * dt
            local dx, dy, dz = ex - x, ey - y, ez - z
            if dx * dx + dy * dy + dz * dz > 25 then o.ox, o.oy, o.oz = o.ox + dx, o.oy + dy, o.oz + dz end
            local dyaw = angleDelta(yw, o.yw + o.wyaw * dt)
            if math.abs(dyaw) > 2 then o.oyaw = o.oyaw + dyaw end
            local k = math.exp(-dt * 1000 / SMOOTH_TAU)
            o.ox, o.oy, o.oz, o.oyaw = o.ox * k, o.oy * k, o.oz * k, o.oyaw * k
            if o.ox * o.ox + o.oy * o.oy + o.oz * o.oz > 500 * 500 then o.ox, o.oy, o.oz, o.oyaw = 0, 0, 0, 0 end
            o.wyaw = dt > 0 and angleDelta(o.yw, yw) / dt or 0
        else
            o.ox, o.oy, o.oz, o.oyaw, o.wyaw = 0, 0, 0, 0, 0
        end
        o.x, o.y, o.z, o.yw, o.vx, o.vy, o.vz, o.at = x, y, z, yw, vx, vy, vz, now
        c:K2_SetActorLocationAndRotation({ X = x + o.ox, Y = y + o.oy, Z = z + o.oz },
            { Pitch = p, Yaw = yw + o.oyaw, Roll = r }, false, {}, true)
    end

    function F.onMessage(e)
        if role ~= "client" or e.lane ~= "l" then return end
        local t, x, y, z, p, yw, r, vx, vy, vz = e.data:match(
            "^c (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+) (%S+)")
        if not t then return end
        local s = { t = tonumber(t), x = tonumber(x), y = tonumber(y), z = tonumber(z), p = tonumber(p),
            yw = tonumber(yw), r = tonumber(r), vx = tonumber(vx), vy = tonumber(vy), vz = tonumber(vz) }
        local n = #buf
        if n > 0 and s.t <= buf[n].t then return end      -- late (latest-only lane, but be safe)
        table.insert(buf, s)
        if #buf > KEEP then table.remove(buf, 1) end
        table.insert(offsets, PDC.now() - s.t)
        if #offsets > 120 then table.remove(offsets, 1) end
        F.stats.states = F.stats.states + 1
    end

    -- call every game tick while in game; starts the per-frame loop once
    function F.tick()
        if loop then return end
        loop = LoopInGameThreadWithDelay(16, function()
            local ok, err = pcall(role == "host" and hostFrame or clientFrame)
            if not ok then
                F.errors = (F.errors or 0) + 1
                if F.errors <= 5 then log("CARFOLLOW error: %s", tostring(err)) end
            end
        end)
    end

    -- a new map: forget the old car
    function F.reset() followed = nil; buf = {}; offsets = {}; cached = nil; cachedAt = 0; smooth = {} end

    return F
end
