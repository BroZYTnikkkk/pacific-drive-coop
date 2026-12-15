-- Step 5 trunk test (session test = trunk), run by the host. Items are moved by the containers' own functions (what
-- the game's menu calls underneath), on each player's own machine:
--   1 the host puts 3 kinds into its trunk -> player 2's trunk shows the same slots
--   2 player 2 takes one item into its pockets -> gone from the host's trunk
--   3 player 2 puts an item from its pockets into the trunk -> in the host's trunk
--   4 both take the last item of a kind at the same moment -> the host's take wins, player 2's copy leaves its
--     pockets again (deny): that item exists once
--   5 the trunks are the same on both sides at the end
-- TRUNKCHECK|<role>|...|bad=N lines, TRUNKDONE at the end.
local Util = require("util")
local log, valid = Util.log, Util.valid

local function archOf(k) return "~Resources/Basic/Raw" .. k .. "/IA_Resource_Raw_" .. k .. ".IA_Resource_Raw_" .. k end
local KINDS = { archOf("Copper"), archOf("Glass"), archOf("Rubber") }

return function(ctx)
    local role, trunk = ctx.role, ctx.trunk
    local T = {}
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("TRUNKTEST %s: %s", what, ok and "ok" or "BAD")
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "ktest " .. text) end end
    local function pockets()
        local m = FindFirstOf("BP_InventoryManager_C")
        local c = nil
        pcall(function() c = m.Inventory_Player end)
        return valid(c) and c or nil
    end
    local function count(c, key)
        local n = 0
        for _, e in pairs((trunk.slotsOf(c))) do if e[1]:match("^[^@]+") == key then n = n + e[2] end end
        return n
    end
    local function put(c, key, n)
        local added = 0
        for _ = 1, n do
            local inst = trunk.create(key)
            if inst and pcall(function() c:AddItem(inst, true) end) then added = added + 1 end
        end
        return added
    end
    -- move n items of key from one container to another (take out of one, a new one of the same kind into the other)
    local function move(from, to, key, n)
        local removed = trunk.removeKey(from, key, n)
        put(to, key, removed)
        return removed
    end

    -- the scrap archetype paths: find what exists (names differ between game versions)
    local function resolveKinds()
        local found = {}
        for _, k in ipairs(KINDS) do
            local a = ctx.items.archLoad(k)
            if a then found[#found + 1] = k end
        end
        return found
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "ktest " then return end
        local kind, rest = e.data:match("^ktest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "q" then
                send("r " .. rest .. " " .. (trunk.text() or "nil"))
            elseif kind == "clear" then
                -- (invsave.lua gives player 2 its saved pockets back on join: start empty)
                for _, name in ipairs({ "Inventory_Player", "Inventory_PlayerHand" }) do
                    local c = trunk.container(name)
                    if c then pcall(function() c:RemoveAllItems() end) end
                end
            elseif kind == "take" then
                local key, n = rest:match("^(%S+) (%d+)$")
                if not T.base then T.base = count(pockets(), key) end
                local moved = move(trunk.container(), pockets(), key, tonumber(n))
                log("TRUNKTEST player 2 took %d %s", moved, key)
            elseif kind == "put" then
                local key, n = rest:match("^(%S+) (%d+)$")
                local added = put(pockets(), key, tonumber(n))
                local moved = move(pockets(), trunk.container(), key, added)
                log("TRUNKTEST player 2 put %d %s", moved, key)
            elseif kind == "pocket" then
                local key, want = rest:match("^(%S+) (%d+)$")
                local have = count(pockets(), key) - (T.base or 0)
                check(have == tonumber(want), string.format("player 2 has %d more %s in its pockets than at the start (want %s)", have, key, want))
            elseif kind == "final" then
                log("TRUNKCHECK|client|bad=%d|rebuilt=%d|denies=%d", bad, trunk.stats.rebuilt, trunk.stats.denies)
                log("TRUNKDONE|client")
            end
        elseif kind == "r" then
            local label, text = rest:match("^(%S+) (.*)$")
            T.replies[label] = text
        end
    end

    T.replies = {}
    local h = { t0 = nil, done = {} }
    local kinds = nil
    local function same(label, what)
        local mine = trunk.text() or "nil"
        local theirs = T.replies[label]
        check(theirs == mine, string.format("%s: trunks equal (host %s | player 2 %s)", what, mine, tostring(theirs)))
    end
    local STEPS = {
        { 3, "setup", function()
            kinds = resolveKinds()
            check(#kinds >= 2, "test items found (" .. #kinds .. ")")
            pcall(function() trunk.container():RemoveAllItems() end)
            pcall(function() pockets():RemoveAllItems() end)
            send("clear")
        end },
        { 6, "hostput", function()
            for i, k in ipairs(kinds) do put(trunk.container(), k, i + 1) end
            log("TRUNKTEST host trunk: %s", tostring(trunk.text()))
        end },
        { 10, "q1", function() send("q s1") end },
        { 12, "c1", function() same("s1", "host put items") end },
        { 13, "p2take", function() send("take " .. kinds[1] .. " 1"); h.before1 = count(trunk.container(), kinds[1]) end },
        { 17, "q2", function() send("q s2") end },
        { 19, "c2", function()
            check(count(trunk.container(), kinds[1]) == h.before1 - 1, "player 2's take left the host's trunk")
            same("s2", "player 2 took one")
        end },
        { 20, "p2put", function() h.before2 = count(trunk.container(), kinds[2]); send("put " .. kinds[2] .. " 2") end },
        { 24, "q3", function() send("q s3") end },
        { 26, "c3", function()
            check(count(trunk.container(), kinds[2]) == h.before2 + 2, "player 2's 2 items arrived in the host's trunk")
            same("s3", "player 2 put two")
        end },
        { 27, "race", function()
            -- the last item of kind 1 (2 put by the host, 1 taken by player 2 -> 1 left): both take it at once
            h.left = count(trunk.container(), kinds[1])
            send("take " .. kinds[1] .. " " .. h.left)
            move(trunk.container(), pockets(), kinds[1], h.left)
        end },
        { 33, "q4", function() send("q s4"); send("pocket " .. kinds[1] .. " 1") end },
        { 35, "c4", function()
            check(count(pockets(), kinds[1]) == h.left, "the host got the raced item")
            check(count(trunk.container(), kinds[1]) == 0, "the raced item is out of the trunk")
            same("s4", "after the race")
        end },
        { 37, "final", function()
            send("final")
            log("TRUNKCHECK|host|bad=%d|deltas=%d|denies=%d|sent=%d", bad, trunk.stats.deltas, trunk.stats.denies, trunk.stats.sent)
            log("TRUNKDONE|host")
        end },
    }

    function T.tick(peers)
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not h.t0 then h.t0 = now; log("TRUNKTEST start") end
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
