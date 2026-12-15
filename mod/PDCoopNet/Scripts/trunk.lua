-- Trunk: one shared car trunk; the host's is the truth, player 2's own game shows a copy it may change at once.
-- Every machine has its own inventory system (the game instance's BP_InventoryManager): its own Inventory_Trunk
-- container. v1 synced counts only (and had a one-player lock as a stopgap); here slots keep their place.
--   host:     its trunk changed (the containers' own item added / removed functions are hooked: events, no polling)
--             -> "trunk s <ver> <ack> <numSlots> <slot>:<key>*<n>;..." with every non-empty slot (0-based index;
--             key = archetype "@" item state, itemstate.lua); again to a player who joins or asks ("trunk ?").
--   player 2: its own trunk changed (it put in or took out items in its own menu) -> the difference to the host's
--             last state, by key: "trunk d <id> <key>*<+n|-n>;...". The host adds / removes those items in its trunk
--             (slots of its own choosing) and answers with its state, ack = id. If an item player 2 took was gone
--             already on the host (the host took it first), the host answers "trunk deny <key> <n>" and player 2
--             removes it from its pockets again: each item exists once. Player 2 rebuilds its trunk from a host state
--             only when it has no change of its own on the way (ack >= its last id): the host state then includes it.
local Util = require("util")
local log, valid = Util.log, Util.valid
local UEHelpers = require("UEHelpers")

local CONTAINER = "Inventory_Trunk"
local POCKETS = { "Inventory_Player", "Inventory_PlayerHand" }

return function(ctx)
    local role, items = ctx.role, ctx.items
    local IS = items.ItemState
    local T = { stats = { sent = 0, deltas = 0, applied = 0, rebuilt = 0, denies = 0, added = 0, removed = 0 } }
    local dirty = {}                -- container full name -> true (hooked item added / removed)
    local hooked = false
    local host = { text = nil, ver = 0, ack = {}, peersKey = "" }
    local cl = { base = nil, lastId = 0, ackedId = 0, applying = false, hostState = nil }

    local function send(peer, text) PDC.send(peer, "r", text) end
    local function broadcast(text) for peer in pairs(ctx.peers()) do send(peer, text) end end
    local function im() return FindFirstOf("BP_InventoryManager_C") end
    local function container(name)
        local m, c = im(), nil
        if valid(m) then pcall(function() c = m[name or CONTAINER] end) end
        return valid(c) and c or nil
    end

    local function hook()
        if hooked then return end
        local base = "/Script/PenDriverInventory.ItemContainer:"
        local ok = true
        for _, fn in ipairs({ "HandleSlotItemAdded", "HandleSlotItemRemoved" }) do
            local okH, err = pcall(RegisterHook, base .. fn, function(selfp)
                local okN, name = pcall(function() return selfp:get():GetFullName() end)
                if okN and name then dirty[name] = true end
            end)
            if not okH then ok = false; log("TRUNK hook %s failed: %s", fn, tostring(err)) end
        end
        hooked = ok
        log("TRUNK container hooks: %s", tostring(ok))
    end
    local function takeDirty(c)
        local ok, name = pcall(function() return c:GetFullName() end)
        if not ok or not dirty[name] then return false end
        dirty[name] = nil
        return true
    end

    -- ------------------------------------------------------------ contents
    local function keyOf(inst)
        local a = nil
        pcall(function() a = inst.Archetype end)
        if not valid(a) then return nil end
        local arch = items.archShort(a:GetFullName():match("%s(%S+)$"))
        local st = IS.read(inst)
        return st ~= "" and (arch .. "@" .. st) or arch
    end
    -- { [slot0] = { key, n } }, numSlots
    local function slotsOf(c)
        local out, i = {}, -1
        pcall(function()
            c.Slots:ForEach(function(_, e)
                i = i + 1
                local slot = e:get()
                local key, n = nil, 0
                pcall(function()
                    slot.Items:ForEach(function(_, it)
                        local k = keyOf(it:get())
                        if k then key = key or k; n = n + 1 end
                    end)
                end)
                if key then out[i] = { key, n } end
            end)
        end)
        return out, i + 1
    end
    local function encode(slots)
        local idx = {}
        for i in pairs(slots) do idx[#idx + 1] = i end
        table.sort(idx)
        local parts = {}
        for _, i in ipairs(idx) do parts[#parts + 1] = string.format("%d:%s*%d", i, slots[i][1], slots[i][2]) end
        return table.concat(parts, ";")
    end
    local function decode(text)
        local out = {}
        for i, key, n in (text or ""):gmatch("(%d+):([^;*]+)%*(%d+)") do out[tonumber(i)] = { key, tonumber(n) } end
        return out
    end
    local function counts(slots)
        local c = {}
        for _, e in pairs(slots) do c[e[1]] = (c[e[1]] or 0) + e[2] end
        return c
    end
    local function diff(new, old)
        local parts = {}
        for k, v in pairs(new) do if v ~= (old[k] or 0) then parts[#parts + 1] = string.format("%s*%+d", k, v - (old[k] or 0)) end end
        for k, v in pairs(old) do if new[k] == nil then parts[#parts + 1] = string.format("%s*%+d", k, -v) end end
        table.sort(parts)
        return #parts > 0 and table.concat(parts, ";") or nil
    end
    local function splitKey(key)
        local arch, st = key:match("^([^@]+)@?(.*)$")
        return arch, st or ""
    end
    local function create(key)
        local arch, st = splitKey(key)
        local a = items.archLoad(arch)
        if not a then log("TRUNK cannot load %s", arch); return nil end
        local inst = nil
        local ok = pcall(function()
            inst = a:CreateInstance(UEHelpers.GetWorldContextObject(), 0)
            if st ~= "" then IS.write(inst, st, arch) end
        end)
        return ok and valid(inst) and inst or nil
    end
    -- n items with this key out of the container (same type with another state when the exact ones run out)
    local function removeKey(c, key, n)
        local arch = splitKey(key)
        local exact, other = {}, {}
        pcall(function()
            c.Slots:ForEach(function(_, e)
                pcall(function()
                    e:get().Items:ForEach(function(_, it)
                        local inst = it:get()
                        local k = keyOf(inst)
                        if k == key then exact[#exact + 1] = inst
                        elseif k and splitKey(k) == arch then other[#other + 1] = inst end
                    end)
                end)
            end)
        end)
        local removed = 0
        for _, list in ipairs({ exact, other }) do
            for _, inst in ipairs(list) do
                if removed >= n then break end
                local ok, r = pcall(function() return c:RemoveItem(inst) end)
                if ok and r ~= false then removed = removed + 1 end
            end
        end
        return removed
    end
    -- the container exactly as the slots say: each slot's first item set into that slot, the rest of a stack added
    local function rebuild(c, slots, numSlots)
        pcall(function() c:RemoveAllItems() end)
        pcall(function() if numSlots and numSlots > 0 and c:GetNumSlots() ~= numSlots then c:SetNumSlots(numSlots) end end)
        local idx = {}
        for i in pairs(slots) do idx[#idx + 1] = i end
        table.sort(idx)
        for _, i in ipairs(idx) do
            local key, n = slots[i][1], slots[i][2]
            for j = 1, n do
                local inst = create(key)
                if inst then
                    local ok = false
                    if j == 1 then
                        ok = pcall(function()
                            local slot = c:GetSlot(i)
                            slot:SetItem(inst, {})
                        end)
                    end
                    if not ok then pcall(function() c:AddItem(inst, true) end) end
                end
            end
        end
    end

    -- ------------------------------------------------------------ host
    local function hostSend(force, peer)
        local c = container()
        if not c then return end
        local slots, n = slotsOf(c)
        local text = encode(slots)
        if text == host.text and not force then return end
        if text ~= host.text then host.ver = host.ver + 1 end
        host.text, host.n = text, n
        local function one(p)
            send(p, string.format("trunk s %d %d %d %s", host.ver, host.ack[p] or 0, n, text))
            T.stats.sent = T.stats.sent + 1
        end
        if peer then one(peer) else for p in pairs(ctx.peers()) do one(p) end end
    end

    local function hostDelta(peer, id, text)
        local c = container()
        if not c then return end
        local denied = {}
        for key, d in text:gmatch("([^;*]+)%*([+-]%d+)") do
            d = tonumber(d)
            if d > 0 then
                local added = 0
                for _ = 1, d do
                    local inst = create(key)
                    if inst and pcall(function() c:AddItem(inst, true) end) then added = added + 1 end
                end
                T.stats.added = T.stats.added + added
                if added < d then log("TRUNK host could add only %d of %d %s", added, d, key) end
            elseif d < 0 then
                local removed = removeKey(c, key, -d)
                T.stats.removed = T.stats.removed + removed
                if removed < -d then denied[#denied + 1] = { key, -d - removed } end
            end
        end
        T.stats.deltas = T.stats.deltas + 1
        log("TRUNK player 2's change #%d: %s%s", id, text, #denied > 0 and " (some items were gone already)" or "")
        for _, e in ipairs(denied) do
            send(peer, string.format("trunk deny %s %d", e[1], e[2]))
            T.stats.denies = T.stats.denies + 1
        end
        host.ack[peer] = math.max(host.ack[peer] or 0, id)
        hostSend(true, peer)
    end

    -- ------------------------------------------------------------ player 2
    local function clientApply()
        local hs = cl.hostState
        if not hs or cl.ackedId < cl.lastId then return end
        local c = container()
        if not c then return end
        -- a change of mine not sent yet goes first (the host state then follows with it)
        if cl.base then
            local slots = slotsOf(c)
            local d = diff(counts(slots), cl.base)
            if d then return end
        end
        local slots, n = slotsOf(c)
        if encode(slots) ~= hs.text or n ~= hs.n then
            cl.applying = true
            rebuild(c, decode(hs.text), hs.n)
            cl.applying = false
            T.stats.rebuilt = T.stats.rebuilt + 1
            log("TRUNK rebuilt from the host's state v%d (%d slots)", hs.ver, hs.n)
        end
        takeDirty(c)
        cl.base = counts(slotsOf(c))
        cl.hostState = nil
        T.stats.applied = T.stats.applied + 1
    end

    local function clientTick()
        local c = container()
        if not c then return end
        if takeDirty(c) and cl.base and not cl.applying then
            local d = diff(counts(slotsOf(c)), cl.base)
            if d then
                cl.lastId = cl.lastId + 1
                broadcast(string.format("trunk d %d %s", cl.lastId, d))
                cl.base = counts(slotsOf(c))
                log("TRUNK my change #%d sent: %s", cl.lastId, d)
            end
        end
        clientApply()
        if not cl.base and not cl.asked and next(ctx.peers()) then
            cl.asked = true
            broadcast("trunk ?")
        end
    end

    local function clientDeny(key, n)
        local arch = splitKey(key)
        local m = im()
        local left = n
        for _, name in ipairs(POCKETS) do
            local c = container(name)
            if c and left > 0 then left = left - removeKey(c, key, left) end
        end
        T.stats.denies = T.stats.denies + 1
        log("TRUNK the host had no more %s: removed %d of %d from my pockets again", arch, n - left, n)
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "trunk " then return end
        local kind, rest = e.data:match("^trunk (%S+)%s*(.*)$")
        if role == "host" then
            if kind == "?" then hostSend(true, e.peer)
            elseif kind == "d" then
                local id, text = rest:match("^(%d+) (.*)$")
                if id then hostDelta(e.peer, tonumber(id), text) end
            end
        else
            if kind == "s" then
                local ver, ack, n, text = rest:match("^(%d+) (%d+) (%d+) ?(.*)$")
                if ver then
                    cl.ackedId = math.max(cl.ackedId, tonumber(ack))
                    cl.hostState = { ver = tonumber(ver), n = tonumber(n), text = text }
                    clientApply()
                end
            elseif kind == "deny" then
                local key, n = rest:match("^(%S+) (%d+)$")
                if key then clientDeny(key, tonumber(n)) end
            end
        end
    end

    function T.tick()
        hook()
        if role == "host" then
            local c = container()
            if not c then return end
            local key = ""
            for p in pairs(ctx.peers()) do key = key .. p .. "," end
            local changed = takeDirty(c)
            if key ~= host.peersKey then host.peersKey = key; changed = true; host.text = nil end
            if changed then hostSend(false) end
        else
            clientTick()
        end
    end

    function T.reset()
        host.text, host.peersKey = nil, ""
        cl.base, cl.hostState, cl.asked = nil, nil, false
        cl.ackedId = cl.lastId
    end

    -- for tests and invsave.lua
    T.slotsOf, T.encode, T.container, T.create, T.removeKey = slotsOf, encode, container, create, removeKey
    -- for invsave.lua (player 2's pockets saved on the host)
    T.decode, T.rebuild, T.takeDirty, T.keyOf = decode, rebuild, takeDirty, keyOf
    function T.text() local c = container(); return c and encode((slotsOf(c))) or nil end
    return T
end
