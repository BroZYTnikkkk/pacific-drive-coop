-- Player 2's inventory (pockets and hand) saved on the host, so it is there the next time player 2 joins this host.
-- Player 2's own game keeps no save of a co-op run (it never loads a game of its own; its inventory system lives
-- in its game instance and only lasts until it quits). Ported from v1 (carsync.lua HELLO / INVSAVE / INVLOAD).
--   player 2: a random id, kept in ue4ss/Mods/PDCoopNet/player_id.txt. When our channel to a host comes up (a new
--             host session), "inv hello <id>"; the host answers "inv load <id> <saved>" or "inv load <id> NONE".
--             The saved inventory replaces the current one once per launch of player 2's game: after that its
--             inventory lives on across map changes and rejoins, and an older save would take back what it picked
--             up since. Then on every change of its pockets or hand (the containers' own item added / removed
--             functions, hooked in trunk.lua: events, no polling), at most every 2 s: "inv save <id> <inventory>".
--   host:     writes ue4ss/Mods/PDCoopNet/save_<id>.txt (next to its own game, nothing in the game's save files).
-- Inventory text: "<container>=<numSlots>|<slot>:<key>*<n>;...!..." (slots keep their place; key as in trunk.lua,
-- archetype "@" item state).
local Util = require("util")
local log, valid = Util.log, Util.valid

local DIR = "ue4ss/Mods/PDCoopNet/"
local CONTAINERS = { "Inventory_Player", "Inventory_PlayerHand" }
local SEND_EVERY = 2000

local function sanitize(id) return ((id or ""):gsub("[^%w]", "")):sub(1, 32) end
local function savePath(id) return DIR .. "save_" .. id .. ".txt" end

return function(ctx)
    local role, trunk = ctx.role, ctx.trunk
    local V = { stats = { hellos = 0, loads = 0, saves = 0, sent = 0, restored = 0 } }
    local cl = { id = nil, connected = false, loaded = false, restored = false, text = nil, lastSend = -1e9, pending = false }
    local hostIds = {}   -- peer -> player id

    local function send(peer, text) PDC.send(peer, "r", text) end
    local function broadcast(text) for peer in pairs(ctx.peers()) do send(peer, text) end end

    local function playerId()
        if cl.id then return cl.id end
        local f = io.open(DIR .. "player_id.txt", "r")
        if f then cl.id = sanitize(f:read("*l")); f:close() end
        if not cl.id or cl.id == "" then
            math.randomseed(os.time() + math.floor(PDC.now()))
            local t = {}
            for i = 1, 16 do t[i] = string.format("%x", math.random(0, 15)) end
            cl.id = table.concat(t)
            local w = io.open(DIR .. "player_id.txt", "w")
            if w then w:write(cl.id); w:close() end
            log("INVSAVE new player id %s", cl.id)
        end
        return cl.id
    end

    -- ------------------------------------------------------------ inventory text
    local function inventoryText()
        local parts = {}
        for _, name in ipairs(CONTAINERS) do
            local c = trunk.container(name)
            if not c then return nil end
            local slots, n = trunk.slotsOf(c)
            parts[#parts + 1] = string.format("%s=%d|%s", name, n, trunk.encode(slots))
        end
        return table.concat(parts, "!")
    end
    local function restore(text)
        local stacks = 0
        for name, n, items in (text .. "!"):gmatch("([%w_]+)=(%d+)|([^!]*)!") do
            local c = trunk.container(name)
            if c then
                local slots = trunk.decode(items)
                trunk.rebuild(c, slots, tonumber(n))
                trunk.takeDirty(c)
                for _ in pairs(slots) do stacks = stacks + 1 end
            else
                log("INVSAVE no container %s here", name)
            end
        end
        return stacks
    end

    -- ------------------------------------------------------------ host
    local function hostHello(peer, id)
        id = sanitize(id)
        if id == "" then return end
        hostIds[peer] = id
        V.stats.hellos = V.stats.hellos + 1
        local f = io.open(savePath(id), "r")
        local text = nil
        if f then text = (f:read("*a") or ""):gsub("%s+$", ""); f:close() end
        if text and text ~= "" then
            send(peer, "inv load " .. id .. " " .. text)
            log("INVSAVE player %s joined: its saved inventory sent (%d bytes)", id, #text)
        else
            send(peer, "inv load " .. id .. " NONE")
            log("INVSAVE player %s joined: nothing saved yet", id)
        end
    end
    local function hostSave(peer, id, text)
        id = sanitize(id)
        if id == "" or hostIds[peer] ~= id then log("INVSAVE save from peer %d for an unknown id %s: ignored", peer, tostring(id)); return end
        local f = io.open(savePath(id), "w")
        if not f then log("INVSAVE cannot write %s", savePath(id)); return end
        f:write(text)
        f:close()
        V.stats.saves = V.stats.saves + 1
        log("INVSAVE player %s's inventory saved (%d bytes)", id, #text)
    end

    -- ------------------------------------------------------------ player 2
    local function clientLoad(id, text)
        if id ~= playerId() then return end
        V.stats.loads = V.stats.loads + 1
        cl.loaded = true
        if cl.restored then
            log("INVSAVE saved inventory not applied: this game already has player 2's inventory")
        elseif text == "NONE" then
            cl.restored = true
            log("INVSAVE nothing saved on this host: keeping the current inventory")
        else
            cl.restored = true
            local n = restore(text)
            V.stats.restored = V.stats.restored + 1
            log("INVSAVE inventory restored from the host's save: %d stack(s)", n)
        end
        cl.text = inventoryText()   -- what the host has now (its save or nothing): next change is sent
        if text == "NONE" or cl.text ~= text then cl.pending = true end
    end

    local function clientTick()
        local up = next(ctx.peers()) ~= nil
        if up and not cl.connected then
            cl.connected, cl.loaded = true, false
            broadcast("inv hello " .. playerId())
            log("INVSAVE hello sent as %s", playerId())
        elseif not up then
            cl.connected = false
        end
        if not cl.loaded then return end
        for _, name in ipairs(CONTAINERS) do
            local c = trunk.container(name)
            if c and trunk.takeDirty(c) then cl.pending = true end
        end
        local now = PDC.now()
        if cl.pending and now - cl.lastSend >= SEND_EVERY then
            cl.pending = false
            local text = inventoryText()
            if text and text ~= cl.text then
                cl.text, cl.lastSend = text, now
                broadcast("inv save " .. playerId() .. " " .. text)
                V.stats.sent = V.stats.sent + 1
                log("INVSAVE inventory sent to the host for saving (%d bytes)", #text)
            end
        end
    end

    function V.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 4) ~= "inv " then return end
        local kind, id, rest = e.data:match("^inv (%S+) (%S+)%s*(.*)$")
        if role == "host" then
            if kind == "hello" then hostHello(e.peer, id)
            elseif kind == "save" then hostSave(e.peer, id, rest) end
        elseif kind == "load" then
            clientLoad(id, rest)
        end
    end

    function V.tick()
        if role == "client" then clientTick() end
    end

    -- for tests
    V.inventoryText, V.playerId = inventoryText, playerId
    function V.savedText(id)
        local f = io.open(savePath(sanitize(id)), "r")
        if not f then return nil end
        local t = (f:read("*a") or ""):gsub("%s+$", "")
        f:close()
        return t
    end
    function V.idOf(peer) return hostIds[peer] end
    -- as if player 2's game had just been started: the next hello restores the save
    function V.forgetRestore() cl.restored, cl.connected = false, false end
    return V
end
