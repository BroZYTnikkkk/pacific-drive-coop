-- Step 5 car parts test (session test = carparts), run by the host. Parts are changed with the containers' own
-- functions (what the game's garage and repair tools call underneath), each on its own machine:
--   start: both cars have the same parts (slot by slot, with state)
--   host:  damages the front left door (health written into the part), takes the rear bumper off, puts a damaged
--          one back -> player 2's container follows each time; screenshots of the car with the bumper off
--   p2:    repairs the front left door, takes the left headlight out, puts a new one in -> the host's follows
-- CARPARTSCHECK|<role>|...|bad=N lines, CARPARTSDONE at the end.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local DOOR, BUMPER, LIGHT = "Body.DoorsFL", "Attachments.RearTow", "Attachments.HeadLightLeft"

return function(ctx)
    local role, parts = ctx.role, ctx.carparts
    local T = {}
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("CARPARTSTEST %s: %s", what, ok and "ok" or "BAD")
        return ok
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "cptest " .. text) end end
    local function withState(key, st) return key:match("^([^@]+)") .. "@" .. st end
    local function set(name, key)
        local c = parts.container()
        local did = c and parts.setSlot(c, parts.full(name), key) or "no container"
        log("CARPARTSTEST %s set %s to %s: %s", role, name, tostring(key), tostring(did))
    end
    -- look at the back of the car and take a screenshot
    local function shot(tag)
        local pc, car = Util.localController(), FindFirstOf("BaseNewCar")
        if valid(pc) and valid(car) then
            pcall(function()
                local cam = pc.PlayerCameraManager:GetCameraLocation()
                local l, f = car:K2_GetActorLocation(), car:GetActorForwardVector()
                local target = { X = l.X - f.X * 200, Y = l.Y - f.Y * 200, Z = l.Z }
                pc:SetControlRotation(UEHelpers.GetKismetMathLibrary():FindLookAtRotation(cam, target))
            end)
        end
        ExecuteInGameThreadWithDelay(500, function() log("CARPARTSTEST screenshot %s %s", role, tag); Util.console("HighResShot 1") end)
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 7) ~= "cptest " then return end
        local kind, rest = e.data:match("^cptest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "q" then send("r " .. rest .. " " .. tostring(parts.text()))
            elseif kind == "set" then
                local name, key = rest:match("^(%S+) (%S+)$")
                set(name, key ~= "-" and key or nil)
            elseif kind == "shot" then shot(rest)
            elseif kind == "probe" then parts.probe("p2 " .. rest)
            elseif kind == "final" then
                log("CARPARTSCHECK|client|bad=%d|applied=%d|replaced=%d|written=%d|removed=%d|mine=%d", bad,
                    parts.stats.applied, parts.stats.replaced, parts.stats.written, parts.stats.removed, parts.stats.mine)
                log("CARPARTSDONE|client")
            end
        elseif kind == "r" then
            local label, text = rest:match("^(%S+) (.*)$")
            T.replies[label] = text
        end
    end

    T.replies = {}
    local h = { t0 = nil, done = {} }
    local function same(label, what)
        local mine, theirs = parts.text() or "nil", T.replies[label]
        local ok = theirs == mine
        check(ok, what .. ": all slots the same on both")
        if not ok then
            -- the slots that differ
            local a, b = {}, {}
            for n, k in (mine .. ";"):gmatch("([^;=]+)=([^;]*);") do a[n] = k end
            for n, k in ((theirs or "") .. ";"):gmatch("([^;=]+)=([^;]*);") do b[n] = k end
            for n, k in pairs(a) do if b[n] ~= k then log("CARPARTSTEST   %s host %s | player 2 %s", n, k, tostring(b[n])) end end
            for n, k in pairs(b) do if a[n] == nil then log("CARPARTSTEST   %s host - | player 2 %s", n, k) end end
        end
    end
    local function key(name) return parts.slotKey(name) end
    local STEPS = {
        { 8, "q0", function() parts.probe("host start"); send("q s0") end },
        { 10, "c0", function() same("s0", "at the start") end },
        -- host: damage, bumper off, bumper back damaged
        { 11, "damage", function() h.door = key(DOOR); set(DOOR, withState(h.door, "H12")) end },
        { 15, "q1", function() send("q s1") end },
        { 17, "c1", function()
            check(key(DOOR) == withState(h.door, "H12"), "the host's door is damaged (" .. tostring(key(DOOR)) .. ")")
            same("s1", "the host damaged a door")
        end },
        { 18, "bumperoff", function() h.bumper = key(BUMPER); set(BUMPER, nil) end },
        { 22, "q2", function() send("q s2"); send("probe bumper-off"); parts.probe("host bumper-off"); shot("bumper-off"); send("shot bumper-off") end },
        { 25, "c2", function()
            check(key(BUMPER) == nil, "the host's rear bumper is off")
            same("s2", "the host took the rear bumper off")
        end },
        { 26, "bumperon", function() set(BUMPER, withState(h.bumper, "H20")) end },
        { 30, "q3", function() send("q s3") end },
        { 32, "c3", function() same("s3", "the host put a damaged bumper on") end },
        -- player 2: repair, headlight out, headlight in
        { 33, "repair", function() send("set " .. DOOR .. " " .. withState(h.door, "H35")) end },
        { 38, "q4", function() send("q s4") end },
        { 40, "c4", function()
            check(key(DOOR) == withState(h.door, "H35"), "player 2's repair reached the host (" .. tostring(key(DOOR)) .. ")")
            same("s4", "player 2 repaired the door")
        end },
        { 41, "lightout", function() h.light = key(LIGHT); send("set " .. LIGHT .. " -") end },
        { 46, "q5", function() send("q s5") end },
        { 48, "c5", function()
            check(key(LIGHT) == nil, "player 2 took the headlight out: gone on the host")
            same("s5", "player 2 took the headlight out")
        end },
        { 49, "lightin", function() send("set " .. LIGHT .. " " .. withState(h.light or "x", "H33")) end },
        { 54, "q6", function() send("q s6") end },
        { 56, "c6", function()
            check(key(LIGHT) == withState(h.light or "x", "H33"), "player 2 put a headlight in: on the host (" .. tostring(key(LIGHT)) .. ")")
            same("s6", "player 2 put a headlight in")
            shot("end"); send("shot end")
        end },
        { 60, "final", function()
            send("final")
            log("CARPARTSCHECK|host|bad=%d|sent=%d|fromP2=%d", bad, parts.stats.sent, parts.stats.fromP2)
            log("CARPARTSDONE|host")
        end },
    }
    function T.tick(peers)
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not h.t0 then h.t0 = now; log("CARPARTSTEST start") end
        local t = (now - h.t0) / 1000
        for _, s in ipairs(STEPS) do
            if t >= s[1] and not h.done[s[2]] then
                h.done[s[2]] = true
                local ok, err = pcall(s[3])
                if not ok then check(false, "step " .. s[2] .. " ran (" .. tostring(err) .. ")") end
            end
        end
    end
    return T
end
