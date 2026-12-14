-- Doors of the zone (BP_Door_Single_C and its subclasses, BP_Door_Sliding_Single_C): the host's are the truth.
-- A door is either a level actor (each game has its own copy) or prefab content (worldrep replicates the host's);
-- either way its state is in plain Blueprint variables (CurrentState, the door mesh's relative transform), each game
-- randomizes it at BeginPlay, and collision that counts is the host's (player 2's character moves on the host).
-- A door is known on both sides by class + position (the same spot on both: level, or worldrep's placement).
--   events (owner's rule: the same animation at the same moment): every E on a door, the host's own or player 2's,
--     runs the door's interact event on the host; the host tells the other players, who run the same event on their
--     copy. Player 2's own E also runs locally at once (prediction) and goes to the host ("door use").
--   state, the check afterwards: the host sends each door's state when it changed and has stopped moving, and all
--     of them to a player who joins; player 2 puts a still door that differs into the host's state.
local Util = require("util")
local log, valid = Util.log, Util.valid

local BASES = { "BP_Door_Single_C", "BP_Door_Sliding_Single_C" }
local INTERACT = "BndEvt__Highlight_K2Node_ComponentBoundEvent_0_OnHighlightInteract__DelegateSignature"
local MATCH = 40            -- uu: the same door on both sides
local AWAIT_MS = 8000       -- player 2: after an E, the host's state of that door waits for the host's answer this long

return function(ctx)
    local role = ctx.role
    local D = { stats = { events = 0, applied = 0, sent = 0, used = 0 } }
    local doors, foundAt = {}, -1e9
    local seen = {}               -- player 2: door full names already found
    local resendLog = false       -- host: the next full send answers player 2's "want"
    local hooked = {}
    local applying = false        -- running the interact event for a remote player: not an E of this machine
    local skipPeer = nil          -- host: the player whose E is being run here (already did it itself)
    local lastSent = {}           -- host: door full name -> state text
    local knownPeers = ""
    local awaiting = {}           -- player 2: door full name -> PDC.now() of an E whose result the host has not sent yet
    local desired = {}            -- player 2: door full name -> { d, v, text }: the host's last state of the door

    local function className(d) return d:GetClass():GetFName():ToString() end
    local function where(d)
        local l = d:K2_GetActorLocation()
        return string.format("%s %.0f %.0f %.0f", className(d), l.X, l.Y, l.Z)
    end

    local function stateText(d)
        local m = d.SM_DoorMesh
        local l, r = m.RelativeLocation, m.RelativeRotation
        -- + the widest opening each way: each game rolls it per door (exp365: 75 on player 2, 90 on the host, so
        -- the same E opened the door to different angles); sliding doors have none (0)
        local pos, neg = 0, 0
        pcall(function() pos, neg = d.MaxDoorAngleYPos, d.MaxDoorAngleYNeg end)
        if type(pos) ~= "number" or type(neg) ~= "number" then pos, neg = 0, 0 end   -- sliding doors: no such field
        return string.format("%d %.0f %.0f %.0f %.1f %.1f %.1f %d %.1f %.1f", d.CurrentState, l.X, l.Y, l.Z, r.Pitch, r.Yaw,
            r.Roll, d.LockStrength, pos, neg)
    end

    local function moving(d)
        local ok, playing = pcall(function() return d.AnimTimeline:IsPlaying() end)
        return ok and playing
    end

    local function hookClass(cls)
        for _ = 1, 6 do
            if not (cls and cls:IsValid()) then return end
            local path = cls:GetFullName():match("%s(%S+)$")
            local fn = path .. ":" .. INTERACT
            if hooked[path] ~= nil then return end
            local f = StaticFindObject(fn)
            if f and f:IsValid() then
                local ok, err = pcall(RegisterHook, fn, function(selfp)
                    local d = selfp:get()
                    if valid(d) then pcall(D.onInteract, d) end
                end)
                hooked[path] = ok
                log("DOORS hooked %s: %s", path:match("[^.]+$"), ok and "ok" or tostring(err))
                return
            end
            cls = cls:GetSuperStruct()
        end
    end

    -- the doors of this machine, looked up every 5 s (FindAllOf includes subclasses)
    local function refresh()
        local now = PDC.now()
        if now - foundAt < 5000 then return end
        foundAt = now
        local list = {}
        for _, base in ipairs(BASES) do
            for _, d in ipairs(FindAllOf(base) or {}) do
                if valid(d) then
                    local okM = pcall(function() return d.SM_DoorMesh:IsValid() end)
                    if okM then list[#list + 1] = d; hookClass(d:GetClass()) end
                end
            end
        end
        -- player 2: a door not seen before (replicated in, or come into relevance): ask for all states again (exp373:
        -- asking only when the count changed missed one, its state never came)
        if role == "client" then
            local new = 0
            for _, d in ipairs(list) do
                local n = d:GetFullName()
                if not seen[n] then seen[n] = true; new = new + 1 end
            end
            if new > 0 then PDC.send(0, "r", "door want x 0 0 0"); log("DOORS %d new door(s) here: asked the host for its states", new) end
        end
        doors = list
    end

    local function find(c, x, y, z)
        local best, bestD = nil, MATCH
        for _, d in ipairs(doors) do
            if valid(d) and className(d) == c then
                local l = d:K2_GetActorLocation()
                local dist = math.abs(l.X - x) + math.abs(l.Y - y) + math.abs(l.Z - z)
                if dist < bestD then best, bestD = d, dist end
            end
        end
        return best
    end

    -- the other player's character on this machine (one other player for now)
    local function otherCharacter()
        local mine = nil
        pcall(function() mine = Util.localController().Pawn end)
        for _, ch in ipairs(FindAllOf("PDP_MainCharacter_C") or {}) do
            if valid(ch) and not (valid(mine) and ch:GetFullName() == mine:GetFullName()) then return ch end
        end
    end

    -- run the door's E for another player: the door opens away from "the player" (the character manager's), so
    -- for the time of the call that is the player who pressed it (exp356: the host ran player 2's E as if it was
    -- its own, the door swung the other way than on player 2's screen)
    local function interact(d)
        applying = true
        local cm, saved, user = FindFirstOf("BP_MainCharacterManager_C"), nil, otherCharacter()
        pcall(function() saved = cm.CharacterActor; if valid(user) then cm.CharacterActor = user end end)
        local ok, err = pcall(function() d[INTERACT](d, d.Highlight, nil) end)
        pcall(function() if valid(saved) then cm.CharacterActor = saved end end)
        applying = false
        return ok, err
    end

    -- the interact event ran on this machine (hook)
    function D.onInteract(d)
        if role == "host" then
            D.stats.events = D.stats.events + 1
            lastSent[d:GetFullName()] = nil     -- the state after it goes out once the door stands still
            for peer in pairs(ctx.peers()) do
                if peer ~= skipPeer then PDC.send(peer, "r", "door i " .. where(d)) end
            end
        elseif not applying then
            D.stats.used = D.stats.used + 1
            awaiting[d:GetFullName()] = PDC.now()
            PDC.send(0, "r", "door use " .. where(d))
            log("DOORS player 2 used %s: sent to the host", where(d))
        end
    end

    local function setState(d, v)
        -- unlocked on the host: the game's own unlock first (it hides the lock and its prompt; exp358: the state
        -- alone left the lock hanging on an open door), then the host's exact state
        if v[8] == 0 and d.LockStrength > 0 then pcall(function() d:ForceUnlockDoor() end) end
        pcall(function() d.AnimTimeline:Stop() end)
        d.SM_DoorMesh:K2_SetRelativeLocationAndRotation({ X = v[2], Y = v[3], Z = v[4] },
            { Pitch = v[5], Yaw = v[6], Roll = v[7] }, false, {}, true)
        d.CurrentState = v[1]
        d.LockStrength = v[8]
        if v[9] ~= 0 or v[10] ~= 0 then pcall(function() d.MaxDoorAngleYPos, d.MaxDoorAngleYNeg = v[9], v[10] end) end
    end

    local function differs(d, v)
        local ok, now = pcall(stateText, d)
        if not ok then return false end
        local i = 0
        for s in now:gmatch("%S+") do
            i = i + 1
            local dv = (tonumber(s) or 0) - v[i]
            if i >= 5 and i <= 7 then dv = (dv + 540) % 360 - 180 end
            local tol = (i == 1 or i == 8) and 0 or (i <= 4 and 1 or 0.5)
            if math.abs(dv) > tol then return true end
        end
        return false
    end

    function D.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 5) ~= "door " then return end
        refresh()
        local kind, c, x, y, z, rest = e.data:match("^door (%a+) (%S+) (%S+) (%S+) (%S+)%s*(.*)$")
        if not kind then return end
        if role == "host" and kind == "want" then knownPeers = ""; resendLog = true; return end   -- all again, next tick
        local d = find(c, tonumber(x), tonumber(y), tonumber(z))
        if not d then
            if kind ~= "s" then log("DOORS no %s at %s,%s,%s here (%s)", c, x, y, z, kind) end
            return
        end
        if role == "host" and kind == "use" then
            skipPeer = e.peer
            local ok, err = interact(d)
            skipPeer = nil
            log("DOORS player 2 used %s: %s on the host", where(d), ok and "done" or tostring(err))
        elseif role == "client" and kind == "i" then
            awaiting[d:GetFullName()] = PDC.now()
            interact(d)
        elseif role == "client" and kind == "s" then
            local v = {}
            for s in rest:gmatch("%S+") do v[#v + 1] = tonumber(s) end
            -- the host sends a door's state after every E on it, once it stands still: the answer to an E here
            if #v == 10 then desired[d:GetFullName()] = { d = d, v = v, text = rest }; awaiting[d:GetFullName()] = nil end
        end
    end

    local function waiting(name, now) return awaiting[name] and now - awaiting[name] < AWAIT_MS end

    -- player 2, 4 times a second: every door it has the host's state of is kept in that state while it stands
    -- still and no E on it waits for the host's answer (exp366: a door put into the host's state when it came in
    -- went back to its own roll later, and the host had no reason to send it again)
    local applyAt = 0
    local function applyDesired()
        local now = PDC.now()
        if now - applyAt < 250 then return end
        applyAt = now
        for name, w in pairs(desired) do
            local d = w.d
            if not valid(d) then
                desired[name] = nil
            elseif not moving(d) and not waiting(name, now) then
                local was = select(2, pcall(stateText, d))
                if differs(d, w.v) and pcall(setState, d, w.v) then
                    D.stats.applied = D.stats.applied + 1
                    log("DOORS %s put into the host's state %s (was %s)", where(d), w.text, tostring(was))
                end
            end
        end
    end

    -- every game tick in game
    function D.tick()
        refresh()
        if role ~= "host" then applyDesired(); return end
        local keys = {}
        for p in pairs(ctx.peers()) do keys[#keys + 1] = tostring(p) end
        table.sort(keys)
        local key = table.concat(keys, ",")
        if key == "" then knownPeers = ""; return end
        local fresh = key ~= knownPeers
        knownPeers = key
        if fresh then lastSent = {} end     -- every door again, a moving one once it stands still
        local sentNow = 0
        for _, d in ipairs(doors) do
            if valid(d) and not moving(d) then
                local ok, text = pcall(stateText, d)
                local name = d:GetFullName()
                if ok and lastSent[name] ~= text then
                    lastSent[name] = text
                    PDC.send(0, "r", "door s " .. where(d) .. " " .. text)
                    D.stats.sent = D.stats.sent + 1
                    sentNow = sentNow + 1
                end
            end
        end
        if fresh and resendLog then log("DOORS player 2 asked: sent %d door state(s)", sentNow) end
        if fresh then resendLog = false end
    end

    function D.reset() doors, foundAt, lastSent, knownPeers, awaiting, desired, seen = {}, -1e9, {}, "", {}, {}, {} end
    function D.list() refresh(); return doors end
    function D.stateText(d) return stateText(d) end
    function D.where(d) return where(d) end
    function D.moving(d) return moving(d) end
    -- player 2: the door stands still and has nothing of the host's left to apply
    function D.settled(d)
        local name = d:GetFullName()
        local w = desired[name]
        return not moving(d) and not waiting(name, PDC.now()) and not (w and differs(d, w.v))
    end
    function D.lockShown(d)
        local ok, shown = pcall(function() return d.LockMeshSM.bVisible end)
        return ok and shown
    end
    function D.hinged(d)
        local ok, yes = pcall(function() return d:IsA(StaticFindObject("/Game/Gameplay/Props/Doors/BP_Door_Single.BP_Door_Single_C")) end)
        return ok and yes
    end
    function D.use(d) return d[INTERACT](d, d.Highlight, nil) end   -- as this machine's E would (tests)

    return D
end
