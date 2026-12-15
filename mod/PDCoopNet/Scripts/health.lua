-- Health: each player has their own; a player who would die goes down instead, the partner can revive them; the run
-- ends for both only when nobody is up (owner's rules from v1, 2026-10-20/21).
--   down:       lies still (no move, no jump), takes no damage, 60 s until the team dies; both down -> the team dies.
--   revive:     the partner holds E within 2 m for 5 s; with a first aid item (food, medicine; one is used up) the
--               downed player gets 60 % health, without one 20 %. Both ways.
--   team death: the game's own death on the host (back to the garage, losses by the game's rules, tombstone);
--               player 2 never dies in its own game (that takes it out of the session): it gets 20 % like the host
--               after a death, loses items by the host's rule (the host sends the arguments the game used for its
--               own pockets), and its lost items go into the host's tombstone.
-- Where health lives: BP_ResourceManager.PlayerHealth, one per game process, so each machine has its own player's.
-- The game applies player damage in AC_PlayerHealthReceiverHelper; CheckForLifesaver has an out parameter
-- UpdatedDMG (negative = damage) that a hook can change (the hook runs after the function body, v1): a hit that
-- would leave less than 1 HP is cut to leave 1 HP and the player goes down; while down every hit is 0.
-- Each machine's game sends some damage to "its player" whichever character caused it: falls are blocked at the
-- source for the other player's character (blocklist.lua, ApplyFallDamage); here damage that reaches the other
-- character's receiver is dropped too, that character's own machine counts it.
-- Hazards are the host's (landmines are engine-replicated actors; a client copy does not detonate: its StartExplode
-- stops before OnExplode, exp425): the host's mine hits player 2's character on the host, the host drops that hit
-- and sends it to player 2 ("hp hit"), player 2's game applies it with the same down rule; "hp boom" plays the
-- explosion on player 2's copy of the mine. A hit both machines computed for player 2 counts once (dupes).
-- Messages (reliable lane), all "hp ...":
--   player 2 -> host: "hp down" | "hp up" (revived by the host's answer) | "hp revive <pct>" (it revived the host)
--                     | "hp lost <arch@state*n;...>" (its items lost in the team death, for the tombstone)
--   host -> player 2: "hp st <hostLeft> <p2Left>" (seconds until the team dies, "-" = up; on every change)
--                     | "hp revived <pct>" (the host revived player 2) | "hp teamdeath <id>"
--                     | "hp penalty <id> <rate> <keep> <mode>"
--                     | "hp hit <damage>" (the host's game hit player 2's character) | "hp boom <x> <y> <z>" (a mine)
local Util = require("util")
local log, valid = Util.log, Util.valid
local UEHelpers = require("UEHelpers")

local DOWN_SECONDS = 60
local REVIVE_SECONDS = 5
local REVIVE_RANGE = 200          -- uu
local HP_WITH_KIT, HP_WITHOUT = 0.60, 0.20
local SAFE_WORLDS = { RB_Garage = true, RB_MainMenu = true }
local RECEIVER = "/Game/Characters/Player/Components/AC_PlayerHealthReceiverHelper.AC_PlayerHealthReceiverHelper_C"
local LIFESAVER = RECEIVER .. ":CheckForLifesaver"
local DAMAGE_MESSAGES = { "MSG_Base_Damage_C", "MSG_Damage_Acid_C", "MSG_Damage_Electrical_C", "MSG_Damage_FallDamage_C",
                          "MSG_Damage_Physical_C", "MSG_Damage_Radiation_C" }
local REMOVE_RANDOM = "/Game/Systems/ScriptingLibraries/BFL_ItemPropertyUtilityFns.BFL_ItemPropertyUtilityFns_C:RemoveRandomItems"
local FIRST_AID = "/Game/Gameplay/Inventory/GenericItemProperties/IP_FirstAid.IP_FirstAid"
local CHARACTER_CLASS = "PDP_MainCharacter_C"
local MINE_EXPLODE = "/Game/Gameplay/Hazards/Landmine/BP_Hazard_Landmine.BP_Hazard_Landmine_C:StartExplode"
local DUPE_SECONDS, DUPE_DIFF = 1.5, 0.5
-- a character that just appeared takes no damage: player 2 spawning next to the car copy took a physics impact of
-- -17..-20 on its own machine (exp437/440); after a team death (20 %) that put it down on arrival (exp448)
local SPAWN_GRACE = 5
-- damage kinds player 2's own game computes for its character (local physics, the car copy, local radiation
-- volumes; falls are blocked on the host): not forwarded. A character spawning next to the car takes an impact on
-- both machines (-60 on the host, -19.8 on player 2: exp437/440). Every other kind is the host's (mines: Explosive).
local PLAYER2_COMPUTES = { "MSG_Damage_Physical_Impact", "MSG_Damage_FallDamage", "MSG_Damage_Radiation",
                           "MSG_Damage_Water" }

return function(ctx)
    local role = ctx.role
    local H = { stats = { downs = 0, revives = 0, cut = 0, foreign = 0, teamDeaths = 0, forwarded = 0, hits = 0, dupes = 0,
                         booms = 0 } }
    H.testHoldRevive = false      -- automated tests: stands in for holding E
    local world = "nil"
    local me = { down = false, since = 0, dying = false }
    local host = { downHost = nil, downP2 = nil, teamDeathId = 0, dyingSince = nil, lost = {}, penaltySent = false }
    local partnerDown = false     -- player 2: the host is down (from "hp st")
    local hooked, hookTries = false, 0
    local mineHooked, mineTryAt = false, nil
    local recentLocal, recentForward = {}, {}      -- player 2: { t, d } of hits, to count a hit once
    local lastBoom = {}                            -- host: mine name -> time of its last "hp boom"
    local lastOwnHit = nil                         -- this player's last hit, logged with its type
    local pending = nil                            -- host: player 2's hit waiting for its message type
    local revive = { held = 0, lastAt = nil }
    local lastStatus = ""
    local lastKeyAt = nil
    local ItemState = require("itemstate")({ log = log, valid = valid })

    local function now() return PDC.now() / 1000 end
    local spawn = { key = nil, at = nil }   -- this machine's character and when it appeared (SPAWN_GRACE)
    local function send(text) PDC.send(0, "r", text) end

    -- host: the hit CheckForLifesaver dropped for player 2's character, with the damage message type that carried it
    -- (a Lua hook on a Blueprint function runs after its body: the message hook comes after CheckForLifesaver)
    local function forwardPending(kind)
        local p = pending
        pending = nil
        if not p then return end
        for _, own in ipairs(PLAYER2_COMPUTES) do
            if kind:find(own, 1, true) == 1 then
                log("HEALTH player 2's character took %.1f (%s) on the host: player 2's game counts this kind itself", p.d, kind)
                return
            end
        end
        send(string.format("hp hit %.3f", p.d))
        H.stats.forwarded = H.stats.forwarded + 1
        log("HEALTH player 2's character took %.1f (%s) on the host: sent", p.d, kind)
    end
    local function playerHealth()
        local rm = FindFirstOf("BP_ResourceManager_C")
        local g = nil
        if valid(rm) then pcall(function() g = rm.PlayerHealth end) end
        return valid(g) and g or nil
    end
    local function myCharacter()
        local pc = Util.localController()
        local ch = nil
        pcall(function() ch = pc.Pawn end)
        return valid(ch) and ch or nil
    end
    local function partnerCharacter()
        for _, ch in ipairs(FindAllOf(CHARACTER_CLASS) or {}) do
            local ok, mine = pcall(function() return ch:IsLocallyControlled() end)
            if valid(ch) and ok and not mine then return ch end
        end
        return nil
    end
    local function isMine(actor)
        local ok, mine = pcall(function() return actor:IsLocallyControlled() end)
        return ok and mine
    end

    -- ------------------------------------------------------------ screen messages (the game's warning list)
    local shown = {}
    local function say(category, text)
        if shown[category] == text then return end
        shown[category] = text
        local wl = FindFirstOf("UMG_Feedback_WarningList_C")
        if valid(wl) then
            pcall(function()
                wl:SetVisibility(4)
                wl["Close Message"](wl, FName(category))
                wl["Add Message"](wl, FText(text), 1, FName(category), nil)
            end)
        end
        log("HEALTH screen [%s] %s", category, text)
    end
    local function unsay(category)
        if not shown[category] then return end
        shown[category] = nil
        local wl = FindFirstOf("UMG_Feedback_WarningList_C")
        if valid(wl) then pcall(function() wl["Close Message"](wl, FName(category)) end) end
    end

    -- ------------------------------------------------------------ this player
    local function setMovementLocked(locked)
        local pc = Util.localController()
        if valid(pc) then pcall(function() pc:SetIgnoreMoveInput(locked) end) end
        local ch = myCharacter()
        if ch then
            pcall(function()
                local mv = ch.CharacterMovement
                if locked then mv:DisableMovement() else mv:SetMovementMode(1, 0) end   -- 1 = walking
            end)
        end
    end

    local function hostSetDown(who, down)
        if who == "host" then host.downHost = down and now() or nil else host.downP2 = down and now() or nil end
        log("HEALTH host: %s is %s", who, down and "down" or "up")
    end

    local function goDown()
        if me.down then return end
        me.down, me.since = true, now()
        H.stats.downs = H.stats.downs + 1
        setMovementLocked(true)
        log("HEALTH this player is down (the hit would have killed)")
        if role == "client" then send("hp down") else hostSetDown("host", true) end
    end

    local function standUp(pct)
        local g = playerHealth()
        if g then pcall(function() g:Adjust(Util.localController(), g.Maximum * pct - g.Current) end) end
        me.down = false
        setMovementLocked(false)
        unsay("PDCoopSelf")
        H.stats.revives = H.stats.revives + 1
        log("HEALTH this player was revived with %d%% health", math.floor(pct * 100 + 0.5))
        if role == "client" then send("hp up") end
    end

    local function onLifesaver(selfp, incoming, updated)
        local recv, owner = nil, nil
        pcall(function() recv = selfp:get() end)
        pcall(function() owner = recv:GetOwner() end)
        -- the other player's character: its own machine counts its damage
        if valid(owner) and owner:GetClass():GetFName():ToString() == CHARACTER_CLASS and not isMine(owner) then
            if role == "host" then
                -- the host's world hit player 2: player 2's game applies it
                local d = nil
                pcall(function() d = updated:get() end)
                if type(d) == "number" and d < -0.05 then
                    -- sent by the message hook that called this (it knows the damage type), see forwardPending
                    pending = { d = d, owner = owner:GetFName():ToString(), t = now() }
                end
            end
            pcall(function() updated:set(0) end)
            H.stats.foreign = H.stats.foreign + 1
            return
        end
        if SAFE_WORLDS[world] then return end       -- the garage is the game's own (after a death it sets 20 HP by a hit)
        local chNow = myCharacter()
        local keyNow = chNow and chNow:GetFullName() or nil
        if keyNow and keyNow ~= spawn.key then spawn.key, spawn.at = keyNow, now() end   -- (hit before the tick saw it)
        if spawn.at and now() - spawn.at < SPAWN_GRACE then
            local d0 = updated:get()
            if type(d0) == "number" and d0 < 0 then
                log("HEALTH hit %.1f %.1f s after this character appeared: dropped", d0, now() - spawn.at)
                updated:set(0)
                H.stats.spawnHits = (H.stats.spawnHits or 0) + 1
            end
            return
        end
        if me.dying then
            -- player 2 must not die in its own game during the team death; the host dies by Adjust (not through here)
            if role == "client" then pcall(function() updated:set(0) end) end
            return
        end
        local g = playerHealth()
        if not g then return end
        local d = updated:get()
        if type(d) ~= "number" then return end
        if d < -0.05 then lastOwnHit = { t = now(), d = d } end
        if role == "client" and d < 0 and not me.down then
            local t = now()
            for i = #recentForward, 1, -1 do
                local f = recentForward[i]
                if t - f.t > DUPE_SECONDS then table.remove(recentForward, i)
                elseif math.abs(f.d - d) < DUPE_DIFF then
                    table.remove(recentForward, i)
                    H.stats.dupes = H.stats.dupes + 1
                    log("HEALTH own hit %.1f was already applied from the host: counted once", d)
                    updated:set(0)
                    return
                end
            end
            recentLocal[#recentLocal + 1] = { t = t, d = d }
            if #recentLocal > 8 then table.remove(recentLocal, 1) end
        end
        if me.down then
            updated:set(0)
        elseif d < 0 and g.Current + d <= 1.001 then
            -- also when the game's own one-time protection already cut the hit to leave 1 HP
            local inc = nil
            pcall(function() inc = incoming:get() end)
            log("HEALTH lethal hit: health %.1f, damage %.1f (incoming %s)", g.Current, d, tostring(inc))
            updated:set(math.min(0, 1 - g.Current))
            H.stats.cut = H.stats.cut + 1
            goDown()
        end
    end

    local function hook()
        if hooked or hookTries > 40 then return end
        hookTries = hookTries + 1
        if not StaticFindObject(LIFESAVER) then return end
        local ok, err = pcall(RegisterHook, LIFESAVER, onLifesaver)
        hooked = ok
        log("HEALTH hook CheckForLifesaver: %s", ok and "ok" or tostring(err))
        for _, kind in ipairs(DAMAGE_MESSAGES) do
            pcall(RegisterHook, RECEIVER .. ":MessageBind_" .. kind, function(selfp, msgp)
                -- (every damage comes through the base bind too: the message's own class is the type)
                pcall(function() kind = msgp:get():GetClass():GetFName():ToString() end)
                if pending then forwardPending(kind); return end
                -- (which damage types hit this machine's own player, for the log)
                local recv, owner = nil, nil
                pcall(function() recv = selfp:get(); owner = recv:GetOwner() end)
                if valid(owner) and isMine(owner) and lastOwnHit and now() - lastOwnHit.t < 0.5 then
                    log("HEALTH own hit %.1f (%s)", lastOwnHit.d, kind)
                    lastOwnHit = nil
                end
            end)
        end
        if role == "host" and StaticFindObject(REMOVE_RANDOM) then
            -- the game's own item removal on the host's death: its arguments for the host's pockets are player 2's rule
            pcall(RegisterHook, REMOVE_RANDOM, function(_, container, rate, keepCrafted, mode)
                if not host.dyingSince or host.penaltySent then return end
                local c = container:get()
                local im = FindFirstOf("BP_InventoryManager_C")
                local pockets = nil
                pcall(function() pockets = im.Inventory_Player end)
                if valid(c) and valid(pockets) and c:GetFullName() == pockets:GetFullName() then
                    host.penaltySent = true
                    local r, k, m = rate:get(), keepCrafted:get(), mode:get()
                    send(string.format("hp penalty %d %.4f %s %d", host.teamDeathId, r or 0, tostring(k), m or 0))
                    log("HEALTH the game removed the host's pocket items (rate %.3f, keepCrafted %s, mode %s): rule sent",
                        r or 0, tostring(k), tostring(m))
                end
            end)
        end
    end

    -- ------------------------------------------------------------ first aid
    -- uses one first aid item of this player; true if there was one
    local function useFirstAid()
        local st = StaticFindObject(FIRST_AID)
        local im = FindFirstOf("BP_InventoryManager_C")
        if not (valid(st) and valid(im)) then return false end
        for _, cname in ipairs({ "Inventory_PlayerHand", "Inventory_Player" }) do
            local cont, found = nil, nil
            pcall(function() cont = im[cname] end)
            if valid(cont) then
                pcall(function()
                    cont.Slots:ForEach(function(_, e)
                        if found then return end
                        e:get().Items:ForEach(function(_, it)
                            local inst = it:get()
                            if not found and valid(inst) and inst:HasProperties(st) then found = inst end
                        end)
                    end)
                end)
            end
            if found then
                local name = found.Archetype:GetFName():ToString()
                pcall(function() cont:RemoveItem(found) end)
                log("HEALTH used %s for the revive", name)
                return true
            end
        end
        return false
    end
    H.useFirstAid = useFirstAid

    -- ------------------------------------------------------------ team death (host)
    local function teamDeath(reason)
        if host.dyingSince then return end
        host.dyingSince = now()
        host.teamDeathId = host.teamDeathId + 1
        host.penaltySent = false
        H.stats.teamDeaths = H.stats.teamDeaths + 1
        log("HEALTH TEAM DEATH (%s): the game's own death runs on the host", reason)
        send("hp teamdeath " .. host.teamDeathId)
        me.dying, me.down = true, false
        setMovementLocked(false)
        local g = playerHealth()
        if g then pcall(function() g:Adjust(Util.localController(), -10 * g.Maximum) end) end
    end
    H.teamDeath = teamDeath   -- tests (traveltest.lua)

    local function revivePartner(pct)
        log("HEALTH revived the partner (%d%%)", math.floor(pct * 100 + 0.5))
        if role == "host" then
            hostSetDown("p2", false)
            send(string.format("hp revived %.2f", pct))
        else
            send(string.format("hp revive %.2f", pct))
        end
    end

    -- ------------------------------------------------------------ revive (this player holds E next to the downed partner)
    local function keyHeld()
        local pc = Util.localController()
        local held = false
        if valid(pc) then pcall(function() held = pc:IsInputKeyDown({ KeyName = FName("E") }) end) end
        if not held and lastKeyAt and now() - lastKeyAt < 0.6 then held = true end
        return held or H.testHoldRevive
    end

    local function reviveTick(dt, downPartner)
        local ch, other = myCharacter(), downPartner and partnerCharacter() or nil
        if not (ch and other) or me.down or me.dying then
            if revive.held > 0 then unsay("PDCoopRevive") end
            revive.held = 0
            return
        end
        local a, b = ch:K2_GetActorLocation(), other:K2_GetActorLocation()
        local near = math.sqrt((a.X - b.X) ^ 2 + (a.Y - b.Y) ^ 2 + (a.Z - b.Z) ^ 2) <= REVIVE_RANGE
        if near and keyHeld() then
            revive.held = revive.held + dt
            say("PDCoopRevive", string.format("Reviving... %d / %d s", math.floor(revive.held), REVIVE_SECONDS))
            if revive.held >= REVIVE_SECONDS then
                revive.held = 0
                unsay("PDCoopRevive")
                revivePartner(useFirstAid() and HP_WITH_KIT or HP_WITHOUT)
            end
        else
            if revive.held > 0 then unsay("PDCoopRevive") end
            revive.held = 0
        end
    end

    -- ------------------------------------------------------------ screens from the status
    local function showStatus(myLeft, partnerLeft)
        if myLeft then say("PDCoopSelf", "You are down: " .. myLeft .. " s until the team dies. Wait for your partner.")
        else unsay("PDCoopSelf") end
        if partnerLeft then say("PDCoopOther", "Your partner is down: " .. partnerLeft .. " s. Hold E next to them to revive.")
        else unsay("PDCoopOther") end
    end

    -- ------------------------------------------------------------ hazards (the host's)
    -- player 2: a hit the host's game gave player 2's character, applied here with the same down rule
    local function applyHit(d)
        if SAFE_WORLDS[world] or me.dying or me.down then return end
        local t = now()
        for i = #recentLocal, 1, -1 do
            local l = recentLocal[i]
            if t - l.t > DUPE_SECONDS then table.remove(recentLocal, i)
            elseif math.abs(l.d - d) < DUPE_DIFF then
                table.remove(recentLocal, i)
                H.stats.dupes = H.stats.dupes + 1
                log("HEALTH hit %.1f from the host was already applied here: counted once", d)
                return
            end
        end
        recentForward[#recentForward + 1] = { t = t, d = d }
        if #recentForward > 8 then table.remove(recentForward, 1) end
        local g = playerHealth()
        if not g then return end
        H.stats.hits = H.stats.hits + 1
        local pc = Util.localController()
        if g.Current + d <= 1.001 then
            log("HEALTH lethal hit from the host: health %.1f, damage %.1f", g.Current, d)
            pcall(function() g:Adjust(pc, math.min(0, 1 - g.Current)) end)
            H.stats.cut = H.stats.cut + 1
            goDown()
        else
            pcall(function() g:Adjust(pc, d) end)
            log("HEALTH hit %.1f from the host -> %.1f", d, g.Current)
        end
    end

    -- player 2: the explosion on its own copy of the host's mine (the copy does not detonate by itself)
    local function playBoom(x, y, z)
        local best, bestD = nil, 400
        for _, a in ipairs(FindAllOf("BP_Hazard_Landmine_C") or {}) do
            pcall(function()
                local l = a:K2_GetActorLocation()
                local dd = math.sqrt((l.X - x) ^ 2 + (l.Y - y) ^ 2 + (l.Z - z) ^ 2)
                if dd < bestD then best, bestD = a, dd end
            end)
        end
        if best then
            local ok = pcall(function() best:DetonationFX() end)
            H.stats.booms = H.stats.booms + 1
            log("HEALTH mine explosion at %.0f %.0f %.0f played on the local copy (%.0f uu off, ok=%s)", x, y, z, bestD, tostring(ok))
        else
            log("HEALTH mine explosion at %.0f %.0f %.0f: no local copy near", x, y, z)
        end
    end

    -- host: a mine starts its detonation (StartExplode runs every tick until it goes off, exp425: once per mine)
    local function hookMines()
        if mineHooked or role ~= "host" then return end
        local t0 = now()
        if mineTryAt and t0 - mineTryAt < 2 then return end      -- the mine class loads with the first mine
        mineTryAt = t0
        if not StaticFindObject(MINE_EXPLODE) then return end
        mineHooked = pcall(RegisterHook, MINE_EXPLODE, function(selfp)
            local m = selfp:get()
            if not valid(m) or not next(ctx.peers()) then return end
            local name = m:GetFName():ToString()
            local t = now()
            if lastBoom[name] and t - lastBoom[name] < 3 then return end
            lastBoom[name] = t
            H.stats.booms = H.stats.booms + 1
            local l = m:K2_GetActorLocation()
            send(string.format("hp boom %.0f %.0f %.0f", l.X, l.Y, l.Z))
        end)
        log("HEALTH hook mine StartExplode: %s", tostring(mineHooked))
    end

    -- ------------------------------------------------------------ messages
    function H.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 3) ~= "hp " then return end
        local kind, rest = e.data:match("^hp (%a+)%s*(.*)$")
        if role == "host" then
            if host.dyingSince then
                if kind == "lost" then host.lost[#host.lost + 1] = rest; log("HEALTH player 2's lost items: %s", rest) end
                return
            end
            if kind == "down" then hostSetDown("p2", true)
            elseif kind == "up" then hostSetDown("p2", false)
            elseif kind == "revive" then
                if me.down then standUp(tonumber(rest) or HP_WITHOUT); hostSetDown("host", false) end
            end
        else
            if kind == "hit" then
                local d = tonumber(rest)
                if d then applyHit(d) end
            elseif kind == "boom" then
                local x, y, z = rest:match("^(%-?%d+) (%-?%d+) (%-?%d+)$")
                if x then playBoom(tonumber(x), tonumber(y), tonumber(z)) end
            elseif kind == "st" then
                local hl, pl = rest:match("^(%S+) (%S+)$")
                partnerDown = hl ~= "-"
                showStatus(pl ~= "-" and pl or nil, hl ~= "-" and hl or nil)
            elseif kind == "revived" then
                if me.down then standUp(tonumber(rest) or HP_WITHOUT) end
            elseif kind == "teamdeath" then
                log("HEALTH TEAM DEATH announced by the host (#%s)", rest)
                me.dying, me.down = true, false
                setMovementLocked(false)
                unsay("PDCoopSelf"); unsay("PDCoopOther")
                say("PDCoopTeam", "Your team is dead. Back to the garage.")
                H.stats.teamDeaths = H.stats.teamDeaths + 1
                local g = playerHealth()
                if g then pcall(function() g:Adjust(Util.localController(), g.Maximum * 0.2 - g.Current) end) end
            elseif kind == "penalty" then
                H.applyPenalty(rest)
            end
        end
    end

    -- player 2: the game's own removal on its pockets with the host's arguments; the removed items go to the host
    function H.applyPenalty(rest)
        local id, rate, keep, mode = rest:match("^(%d+) (%-?[%d.]+) (%a+) (%-?%d+)$")
        if not id or H.penaltyDone == id then return end
        H.penaltyDone = id
        local lib = StaticFindObject("/Game/Systems/ScriptingLibraries/BFL_ItemPropertyUtilityFns.Default__BFL_ItemPropertyUtilityFns_C")
        local im = FindFirstOf("BP_InventoryManager_C")
        local counts, total = {}, 0
        for _, cname in ipairs({ "Inventory_Player", "Inventory_PlayerHand" }) do
            local cont = nil
            pcall(function() cont = im[cname] end)
            if valid(lib) and valid(cont) then
                local removed = {}
                local ok, err = pcall(function()
                    lib:RemoveRandomItems(cont, tonumber(rate), keep == "true", tonumber(mode),
                        UEHelpers.GetWorldContextObject(), removed)
                end)
                local n = 0
                if ok and removed.Removed then
                    pcall(function()
                        removed.Removed:ForEach(function(_, el)
                            local inst = el:get()
                            if valid(inst) then
                                local key = inst.Archetype:GetFullName():match("%s(.+)$") .. "@" .. (ItemState.read(inst) or "")
                                counts[key] = (counts[key] or 0) + 1
                                n = n + 1
                            end
                        end)
                    end)
                end
                total = total + n
                log("HEALTH penalty on %s: ok=%s removed %d %s", cname, tostring(ok), n, ok and "" or tostring(err))
            end
        end
        if total > 0 then
            local parts = {}
            for k, n in pairs(counts) do parts[#parts + 1] = k .. "*" .. n end
            send("hp lost " .. table.concat(parts, ";"))
        end
        say("PDCoopTeam", string.format("You lost %d item(s). They are in the tombstone with the host's.", total))
    end

    -- host, back in the garage after a team death: player 2's lost items into the tombstone
    local function putLostInTombstone()
        if #host.lost == 0 then return end
        local cont = nil
        for _, leg in ipairs(FindAllOf("BP_LegStateBase_C") or {}) do
            local xf, c = {}, {}
            pcall(function() leg:GetTombstoneInfo(xf, c) end)
            if valid(c.Container) then cont = c.Container end
        end
        if not cont then return end      -- (not there yet: next tick)
        local wco = UEHelpers.GetWorldContextObject()
        local n = 0
        for _, text in ipairs(host.lost) do
            for key, count in text:gmatch("([^;*]+)%*(%d+)") do
                local path, st = key:match("^(.-)@(.*)$")
                local arch = path and StaticFindObject(path)
                for _ = 1, tonumber(count) do
                    if valid(arch) then
                        pcall(function()
                            local inst = arch:CreateInstance(wco, 0)
                            if st ~= "" then ItemState.write(inst, st, path) end
                            cont:AddItem(inst, true)
                            n = n + 1
                        end)
                    end
                end
            end
        end
        log("HEALTH put %d of player 2's lost item(s) into the tombstone", n)
        host.lost = {}
    end

    -- ------------------------------------------------------------ ticks
    local lastTick = nil
    function H.tick()
        local ch = myCharacter()
        local key = valid(ch) and ch:GetFullName() or nil
        if key and key ~= spawn.key then spawn.key, spawn.at = key, now() end
        hook()
        hookMines()
        if pending and now() - pending.t > 0.3 then forwardPending("?") end
        local t = now()
        local dt = lastTick and math.min(1, t - lastTick) or 0
        lastTick = t
        if SAFE_WORLDS[world] then
            if role == "host" then putLostInTombstone() end
            return
        end
        if role == "host" then
            if host.dyingSince then return end
            -- player 2 left while down: no team death for an empty seat
            if host.downP2 and not next(ctx.peers()) then hostSetDown("p2", false) end
            local function left(since) return since and math.max(0, DOWN_SECONDS - math.floor(t - since)) or nil end
            local hl, pl = left(host.downHost), left(host.downP2)
            if (hl and hl <= 0) or (pl and pl <= 0) then teamDeath("a downed player was not revived in " .. DOWN_SECONDS .. " s"); return end
            if host.downHost and host.downP2 then teamDeath("both players are down"); return end
            if host.downHost and not next(ctx.peers()) then teamDeath("down and alone"); return end
            local text = (hl and tostring(hl) or "-") .. " " .. (pl and tostring(pl) or "-")
            if text ~= lastStatus then
                lastStatus = text
                send("hp st " .. text)
                showStatus(hl, pl)
            end
            reviveTick(dt, host.downP2 ~= nil)
        else
            reviveTick(dt, partnerDown)
        end
    end

    function H.keyPressed() lastKeyAt = now() end

    -- a new map: downs are possible again
    function H.mapChanged(worldName)
        if me.dying then log("HEALTH new map %s after the team death", tostring(worldName)) end
        world = worldName
        me.dying, me.down = false, false
        host.downHost, host.downP2, host.dyingSince = nil, nil, nil
        partnerDown, lastStatus = false, ""
        revive.held = 0
        setMovementLocked(false)
        for c in pairs(shown) do unsay(c) end
    end

    function H.state()
        return { down = me.down, dying = me.dying, hostDown = host.downHost ~= nil, p2Down = host.downP2 ~= nil,
                 partnerDown = partnerDown, health = (function() local g = playerHealth(); return g and g.Current end)() }
    end
    return H
end
