-- Car parts: the parts installed on the car (doors, wheels, bumpers, tank, battery, ...) and their state (health,
-- fuel, charge) follow the host. Every machine's inventory system has its own Inventory_CarEquipped (a
-- UNamedItemContainer: 81 slots by name, "Car.Equip.Body.DoorsFL", ...) and each machine's car manager puts the parts
-- of its own container on the car as local actors (manifestations, not replicated; probe exp469). Both test copies
-- start with the same basic car; in a real run the host's car comes from its save and player 2's from nothing.
--   host:     its parts as "parts s <slot>=<key>;..." (empty slots left out; key = archetype "@" state, trunk.lua) on
--             the latest-only lane, when the container changes (its own item added / removed functions, hooked) and
--             when a state changed (checked once a second: fuel and damage change without a container event).
--   player 2: makes its container the same, slot by slot: another part -> the old one out, the host's in; the same
--             part with another state -> the state written into it (no new part actor for every scratch).
--             Its own changes go to the host: a part it put in or took out (container events outside our own
--             apply), a state that went up (repair, refuel, charge: "parts p <slot> <key|->"); damage is the host's.
--             A slot it changed waits for the host (3 s at most) before the host's state is written over it.
local Util = require("util")
local log, valid = Util.log, Util.valid

local CONTAINER = "Inventory_CarEquipped"

local PREFIX = "Car.Equip."
local STATE_EVERY = 1000
local PENDING_MS = 3000   -- (the host's state is sent again at least every 5 s: the latest-only lane may drop one)

return function(ctx)
    local role, trunk, IS = ctx.role, ctx.trunk, ctx.items.ItemState
    local C = { stats = { sent = 0, applied = 0, replaced = 0, written = 0, removed = 0, mine = 0, fromP2 = 0 } }
    local dirty, hooked = false, false
    local host = { text = nil, peersKey = "", lastCheck = 0, lastSent = 0 }
    local cl = { snap = nil, base = {}, pending = {}, applying = false, lastCheck = 0 }

    local function container()
        local m, c = FindFirstOf("BP_InventoryManager_C"), nil
        if valid(m) then pcall(function() c = m[CONTAINER] end) end
        return valid(c) and c or nil
    end
    -- { [slotName] = { key, n } } for every slot (empty slots: key nil), and the number of slots
    local function namedSlots(c)
        local out, n = {}, 0
        pcall(function()
            c.Slots:ForEach(function(k, v)
                n = n + 1
                local name = k:get():ToString()
                local slot = v:get()
                local key, cnt = nil, 0
                pcall(function()
                    slot.Items:ForEach(function(_, it)
                        local kk = trunk.keyOf(it:get())
                        if kk then key = key or kk; cnt = cnt + 1 end
                    end)
                end)
                out[name] = { key, cnt }
            end)
        end)
        return out, n
    end

    -- diagnostics: the container and the part actors on the car
    function C.probe(tag)
        local c = container()
        if not c then log("CARPARTS %s: no container", tag); return end
        local slots, n = namedSlots(c)
        local names = {}
        for name in pairs(slots) do names[#names + 1] = name end
        table.sort(names)
        local filled = 0
        for _, name in ipairs(names) do
            local e = slots[name]
            if e[1] then
                filled = filled + 1
                log("CARPARTS %s slot %s = %s*%d", tag, name, e[1], e[2])
            end
        end
        log("CARPARTS %s: %d slots, %d filled, empty: %s", tag, n, filled, (function()
            local t = {}
            for _, name in ipairs(names) do if not slots[name][1] then t[#t + 1] = name end end
            return table.concat(t, ",")
        end)())
        local car = FindFirstOf("BaseNewCar")
        local by = {}
        for _, a in ipairs(FindAllOf("BaseItemAttachmentManifestation") or {}) do
            local p = nil
            pcall(function() p = a:GetAttachParentActor() end)
            local on = valid(p) and valid(car) and p:GetFullName() == car:GetFullName()
            local cls = a:GetClass():GetFName():ToString()
            local r = "?"
            pcall(function() r = tostring(a:GetLocalRole()) end)
            local k = (on and "car " or "elsewhere ") .. cls .. " role=" .. r
            by[k] = (by[k] or 0) + 1
        end
        for k, v in pairs(by) do log("CARPARTS %s manifestation %s x%d", tag, k, v) end
    end

    -- ------------------------------------------------------------ shared
    local function short(name) return (name:sub(1, #PREFIX) == PREFIX) and name:sub(#PREFIX + 1) or name end
    local function full(name) return PREFIX .. name end
    local function splitKey(key) local a, st = key:match("^([^@]+)@?(.*)$"); return a, st or "" end
    local function encode(slots)
        local names = {}
        for name, e in pairs(slots) do if e[1] then names[#names + 1] = name end end
        table.sort(names)
        local parts = {}
        for _, name in ipairs(names) do parts[#parts + 1] = short(name) .. "=" .. slots[name][1] end
        return table.concat(parts, ";")
    end
    local function decode(text)
        local out = {}
        for name, key in (text or ""):gmatch("([^;=]+)=([^;]+)") do out[full(name)] = key end
        return out
    end
    local function hook()
        if hooked then return end
        hooked = true
        local base = "/Script/PenDriverInventory.NamedItemContainer:"
        for _, fn in ipairs({ "HandleSlotItemAdded", "HandleSlotItemRemoved" }) do
            local ok, err = pcall(RegisterHook, base .. fn, function(selfp)
                local c = container()
                local okN, same = pcall(function() return c and selfp:get():GetFullName() == c:GetFullName() end)
                if okN and same then dirty = true end
            end)
            if not ok then log("CARPARTS hook %s failed: %s", fn, tostring(err)) end
        end
        log("CARPARTS container hooks set")
    end
    local function slotObj(c, name)
        local slot = nil
        pcall(function() slot = c:GetSlot(FName(name)) end)
        if not valid(slot) then pcall(function() slot = c:FindOrCreateSlot(FName(name)) end) end
        return valid(slot) and slot or nil
    end
    local function itemsIn(slot)
        local out = {}
        pcall(function() slot.Items:ForEach(function(_, it) local i = it:get(); if valid(i) then out[#out + 1] = i end end) end)
        return out
    end
    -- the slot holds exactly the part with this key (nil: empty); returns what was done
    local function setSlot(c, name, key)
        local slot = slotObj(c, name)
        local have = slot and itemsIn(slot) or {}
        local cur = have[1] and trunk.keyOf(have[1]) or nil
        if cur == key then return nil end
        if key and cur and splitKey(cur) == splitKey(key) and #have == 1 then
            local _, st = splitKey(key)
            IS.write(have[1], st, short(name))
            C.stats.written = C.stats.written + 1
            return "state"
        end
        for _, inst in ipairs(have) do pcall(function() c:RemoveItemFromSlot(FName(name), inst) end) end
        if not key then C.stats.removed = C.stats.removed + 1; return "removed" end
        local inst = trunk.create(key)
        if not inst then log("CARPARTS cannot create %s for %s", key, short(name)); return "failed" end
        local ok, err = pcall(function() c:AddItem(FName(name), inst, true) end)
        if not ok then log("CARPARTS %s into %s failed: %s", key, short(name), tostring(err)) end
        C.stats.replaced = C.stats.replaced + 1
        return "replaced"
    end
    -- a state went up (repair, refuel, charge) from the base: player 2's own doing
    local function wentUp(key, baseKey)
        if not key or not baseKey or splitKey(key) ~= splitKey(baseKey) then return false end
        local a, b = IS.parse(select(2, splitKey(key))), IS.parse(select(2, splitKey(baseKey)))
        for k, v in pairs(a) do if b[k] and v > b[k] + 0.05 then return true end end
        return false
    end

    -- ------------------------------------------------------------ host
    local function hostTick()
        local c = container()
        if not c then return end
        local key = ""
        for p in pairs(ctx.peers()) do key = key .. p .. "," end
        if key ~= host.peersKey then host.peersKey, host.text = key, nil end
        if key == "" then return end
        local now = PDC.now()
        if not dirty and host.text and now - host.lastCheck < STATE_EVERY then return end
        dirty, host.lastCheck = false, now
        local text = encode((namedSlots(c)))
        -- the latest-only lane may drop a value: the same state again every 5 s
        if text == host.text and now - host.lastSent < 5000 then return end
        host.text, host.lastSent = text, now
        for p in pairs(ctx.peers()) do PDC.send(p, "l", "parts s " .. text, "parts") end
        C.stats.sent = C.stats.sent + 1
    end
    local function hostFromP2(slot, key)
        local c = container()
        if not c then return end
        local did = setSlot(c, full(slot), key ~= "-" and key or nil)
        C.stats.fromP2 = C.stats.fromP2 + 1
        log("CARPARTS player 2 changed %s to %s: %s", slot, key, tostring(did))
        dirty = true
    end

    -- ------------------------------------------------------------ player 2
    local function clientApply()
        local snap = cl.snap
        if not snap then return end
        local c = container()
        if not c then return end
        cl.snap = nil
        local now = PDC.now()
        local mine = namedSlots(c)
        local done = {}
        cl.applying = true
        for name, e in pairs(mine) do
            local want = snap[name]
            local p = cl.pending[name]
            if p and (want == p.key or now - p.at > PENDING_MS) then cl.pending[name], p = nil, nil end
            if not p and e[1] ~= want then done[#done + 1] = short(name) .. ":" .. tostring(setSlot(c, name, want)) end
            cl.base[name] = want
        end
        for name, want in pairs(snap) do
            if not mine[name] and not cl.pending[name] then
                done[#done + 1] = short(name) .. ":" .. tostring(setSlot(c, name, want))
                cl.base[name] = want
            end
        end
        cl.applying = false
        dirty = false
        C.stats.applied = C.stats.applied + 1
        local structural = 0
        for _, d in ipairs(done) do if not d:find(":state", 1, true) then structural = structural + 1 end end
        if structural > 0 or C.stats.applied <= 2 then
            log("CARPARTS made like the host's (%d changed): %s", #done, table.concat(done, " "))
        end
    end
    local function clientMine()
        local c = container()
        if not c or cl.applying then return end
        local now = PDC.now()
        if not dirty and now - cl.lastCheck < STATE_EVERY then return end
        local structural = dirty
        dirty, cl.lastCheck = false, now
        if not next(cl.base) then return end
        for name, e in pairs(namedSlots(c)) do
            local b = cl.base[name]
            local changed = (structural and (e[1] and splitKey(e[1]) or nil) ~= (b and splitKey(b) or nil)) or wentUp(e[1], b)
            if changed and not cl.pending[name] then
                local key = e[1] or "-"
                cl.pending[name] = { key = e[1], at = now }
                for p in pairs(ctx.peers()) do PDC.send(p, "r", string.format("parts p %s %s", short(name), key)) end
                C.stats.mine = C.stats.mine + 1
                log("CARPARTS my change of %s sent: %s (was %s)", short(name), key, tostring(b))
            end
        end
    end

    function C.onMessage(e)
        if e.data:sub(1, 6) ~= "parts " then return end
        local kind, rest = e.data:match("^parts (%S+)%s*(.*)$")
        if role == "host" and kind == "p" then
            local slot, key = rest:match("^(%S+) (%S+)$")
            if slot then hostFromP2(slot, key) end
        elseif role == "client" and kind == "s" then
            cl.snap = decode(rest)
        end
    end

    function C.tick()
        hook()
        if role == "host" then hostTick() else clientMine(); clientApply() end
    end
    function C.reset() host.text = nil; cl.base, cl.pending = {}, {} end

    -- for tests
    C.container, C.namedSlots, C.setSlot, C.short, C.full = container, namedSlots, setSlot, short, full
    function C.slotKey(name)
        local c = container()
        if not c then return nil end
        local e = namedSlots(c)[full(name)]
        return e and e[1] or nil
    end
    function C.text() local c = container(); return c and encode((namedSlots(c))) or nil end
    return C
end
