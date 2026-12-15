-- Step 5 player 2's inventory save test (session test = invsave), run by the host:
--   1 player 2 said hello with its id when the channel came up, the host answered (load)
--   2 player 2 fills its pockets and hand (the containers' own AddItem) -> 2 s later the host's save file holds
--     exactly player 2's inventory
--   3 player 2's inventory is wiped and its game acts as freshly started (hello again) -> the host's save comes
--     back: pockets and hand as before the wipe, slot for slot
-- INVSAVECHECK|<role>|...|bad=N lines, INVSAVEDONE at the end.
local Util = require("util")
local log = Util.log

local function archOf(k) return "~Resources/Basic/Raw" .. k .. "/IA_Resource_Raw_" .. k .. ".IA_Resource_Raw_" .. k end
local COPPER, GLASS, RUBBER = archOf("Copper"), archOf("Glass"), archOf("Rubber")

return function(ctx)
    local role, trunk, inv = ctx.role, ctx.trunk, ctx.invsave
    local T = {}
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("INVTEST %s: %s", what, ok and "ok" or "BAD")
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "vtest " .. text) end end
    local function put(c, key, n)
        local added = 0
        for _ = 1, n do
            local item = trunk.create(key)
            if item and pcall(function() c:AddItem(item, true) end) then added = added + 1 end
        end
        return added
    end
    local function clear()
        for _, name in ipairs({ "Inventory_Player", "Inventory_PlayerHand" }) do
            local c = trunk.container(name)
            if c then pcall(function() c:RemoveAllItems() end) end
        end
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "vtest " then return end
        local kind, rest = e.data:match("^vtest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "setup" then
                clear()
                local a = put(trunk.container("Inventory_Player"), COPPER, 2)
                local b = put(trunk.container("Inventory_Player"), GLASS, 3)
                local c = put(trunk.container("Inventory_PlayerHand"), RUBBER, 1)
                log("INVTEST player 2 filled: copper %d glass %d rubber in hand %d -> %s", a, b, c, tostring(inv.inventoryText()))
                check(a == 2 and b == 3, "player 2's pockets filled")
            elseif kind == "wipe" then
                clear()
                log("INVTEST player 2 wiped: %s", tostring(inv.inventoryText()))
                inv.forgetRestore()
            elseif kind == "q" then
                send("r " .. rest .. " " .. tostring(inv.inventoryText()))
            elseif kind == "final" then
                check(inv.stats.restored >= 1, "player 2 restored a save (" .. inv.stats.restored .. ")")
                log("INVSAVECHECK|client|bad=%d|loads=%d|sent=%d|restored=%d", bad, inv.stats.loads, inv.stats.sent, inv.stats.restored)
                log("INVSAVEDONE|client")
            end
        elseif kind == "r" then
            local label, text = rest:match("^(%S+) (.*)$")
            T.replies[label] = text
        end
    end

    T.replies = {}
    local h = { t0 = nil, done = {} }
    local function peer() return (next(ctx.peers())) end
    local STEPS = {
        { 8, "hello", function()
            h.id = inv.idOf(peer())
            check(h.id ~= nil, "player 2 said hello (id " .. tostring(h.id) .. ")")
            send("setup")
        end },
        { 16, "q1", function() send("q s1") end },
        { 18, "c1", function()
            local saved = inv.savedText(h.id or "")
            local p2 = T.replies.s1
            check(p2 ~= nil and p2:find(COPPER, 1, true) ~= nil and p2:find(RUBBER, 1, true) ~= nil,
                "player 2 has the items (" .. tostring(p2) .. ")")
            check(saved ~= nil and saved == p2, "the host's save is player 2's inventory (saved " .. tostring(saved) .. ")")
            h.before = p2
            send("wipe")
        end },
        { 27, "q2", function() send("q s2") end },
        { 29, "c2", function()
            check(T.replies.s2 ~= nil and T.replies.s2 == h.before,
                "after the wipe the save came back, slot for slot (" .. tostring(T.replies.s2) .. ")")
            check(inv.savedText(h.id or "") == h.before, "the save is unchanged after the restore")
        end },
        { 31, "final", function()
            send("final")
            log("INVSAVECHECK|host|bad=%d|hellos=%d|saves=%d", bad, inv.stats.hellos, inv.stats.saves)
            log("INVSAVEDONE|host")
        end },
    }

    function T.tick(peers)
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not h.t0 then h.t0 = now; log("INVTEST start") end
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
