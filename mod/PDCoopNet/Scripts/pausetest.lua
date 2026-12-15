-- Step 5 pause test (session test = pause), run by the host; ported from v1's dev/test_pause.ps1. The Esc press is
-- the controller's own pause input event, resume the pause menu's own Resume button. Each step: an action on one
-- side, 3 s later both sides' "world paused" and "pause menu visible" compared with what they should be; player 2's
-- world time must stand still while the host pauses. Then 5 fast rounds (v1's crash 0x178 came on resume).
-- Screenshots with the UI ("shot showui": HighResShot leaves menus out) on both sides at steps 1, 4 and 7.
-- PAUSECHECK|<role>|...|bad=N lines, PAUSEDONE at the end.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

return function(ctx)
    local role = ctx.role
    local T = {}
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("PAUSETEST %s: %s", what, ok and "ok" or "BAD")
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "ptest " .. text) end end

    local function esc()
        for _, p in ipairs(FindAllOf("BP_PlayerController_MainCharacter_C") or {}) do
            if valid(p) and p:IsLocalController() then
                p:InpActEvt_PauseMenu_K2Node_InputActionEvent_35({ KeyName = FName("Escape") })
                return
            end
        end
        log("PAUSETEST esc: no local controller")
    end
    local function menu()
        for _, w in ipairs(FindAllOf("PDP_PauseMenu_C") or {}) do
            if valid(w) and w:GetFullName():find("Transient", 1, true) then return w end
        end
    end
    local function resume()
        local m = menu()
        if not m then log("PAUSETEST resume: no menu"); return end
        m:BndEvt__PDP_MenuItem_Resume_K2Node_ComponentBoundEvent_1_Pressed__DelegateSignature(m.PDP_MenuItem_Resume)
    end
    local function state()
        local gs = UEHelpers.GetGameplayStatics()
        local wco = UEHelpers.GetWorldContextObject()
        local m = menu()
        local vis = false
        pcall(function() vis = m ~= nil and m:IsVisible() end)
        return tostring(gs:IsGamePaused(wco)), tostring(vis), gs:GetTimeSeconds(wco)
    end
    local function act(what)
        if what == "esc" then esc() elseif what == "resume" then resume() end
    end

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "ptest " then return end
        local kind, rest = e.data:match("^ptest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "do" then
                local ok, err = pcall(act, rest)
                log("PAUSETEST player 2 %s ok=%s %s", rest, tostring(ok), ok and "" or tostring(err))
            elseif kind == "shot" then
                log("PAUSETEST screenshot %s", rest); Util.console("shot showui")
            elseif kind == "q" then
                local p, m, t = state()
                send(string.format("r %s %s %s %.3f", rest, p, m, t))
            elseif kind == "final" then
                log("PAUSECHECK|client|bad=%d|applied=%d|menus=%d", bad, ctx.pause.stats.applied, ctx.pause.stats.menus)
                log("PAUSEDONE|client")
            end
        elseif kind == "r" then
            local label, p, m, t = rest:match("^(%S+) (%S+) (%S+) (%S+)$")
            T.replies[label] = { paused = p, menu = m, t = tonumber(t) }
        end
    end

    -- host: { who acts, action, host paused, host menu, p2 paused, p2 menu }
    local STEPS = {
        { "host", "esc", "true", "true", "true", "false", "host Esc: both paused, the host's menu" },
        { "none", "", "true", "true", "true", "false", "player 2's world stands still while the host pauses", "time" },
        { "host", "resume", "false", "false", "false", "false", "host resume: nobody paused (crashed here in v1)" },
        { "p2", "esc", "true", "false", "true", "true", "player 2 Esc: both paused, player 2's menu" },
        { "p2", "resume", "false", "false", "false", "false", "player 2 resume: nobody paused" },
        { "host", "esc", "true", "true", "true", "false", "host Esc again" },
        { "p2", "esc", "true", "true", "true", "true", "player 2 Esc too: both menus" },
        { "host", "resume", "true", "false", "true", "true", "host resume: still paused for player 2's menu" },
        { "p2", "resume", "false", "false", "false", "false", "player 2 resume: nobody paused" },
        { "p2", "esc", "true", "false", "true", "true", "player 2 Esc" },
        { "host", "esc", "true", "true", "true", "true", "host Esc too" },
        { "p2", "resume", "true", "true", "true", "false", "player 2 resume: still paused for the host's menu" },
        { "host", "resume", "false", "false", "false", "false", "host resume: nobody paused" },
    }
    for i = 1, 5 do
        table.insert(STEPS, { "host", "esc", "true", "true", "true", "false", "round " .. i .. " host Esc" })
        table.insert(STEPS, { "host", "resume", "false", "false", "false", "false", "round " .. i .. " host resume" })
    end
    T.replies = {}
    local h = { i = 0, t0 = nil, next = 0, phase = "act", startAt = nil }

    function T.tick(peers)
        if role ~= "host" or not next(peers) then return end
        local now = PDC.now()
        if not h.startAt then h.startAt = now + 10000; log("PAUSETEST start in 10 s") end
        if now < h.startAt or now < h.next then return end
        if h.i > #STEPS then return end
        if h.phase == "act" then
            h.i = h.i + 1
            local s = STEPS[h.i]
            if not s then
                local alive = next(ctx.peers()) ~= nil
                check(alive, "player 2 still connected after the rounds")
                send("final")
                log("PAUSECHECK|host|bad=%d|steps=%d|sent=%d", bad, #STEPS, ctx.pause.stats.hostSent)
                log("PAUSEDONE|host")
                return
            end
            if s[1] == "host" then
                local ok, err = pcall(act, s[2])
                if not ok then log("PAUSETEST host %s error %s", s[2], tostring(err)) end
            elseif s[1] == "p2" then send("do " .. s[2]) end
            h.phase, h.next = "query", now + 3000
            if s[8] == "time" then
                -- player 2's world time now and 3 s later
                send("q t0")
            end
        elseif h.phase == "query" then
            local s = STEPS[h.i]
            send("q s" .. h.i)
            h.hostState = { state() }
            -- screenshots both ways: host's menu (step 1), player 2's menu (step 4), both menus (step 7)
            if h.i == 1 or h.i == 4 or h.i == 7 then
                log("PAUSETEST screenshot step %d", h.i); Util.console("shot showui"); send("shot step " .. h.i)
            end
            h.phase, h.next = "judge", now + 1500
        elseif h.phase == "judge" then
            local s = STEPS[h.i]
            local r = T.replies["s" .. h.i]
            local hp, hm = h.hostState[1], h.hostState[2]
            if not r then
                check(false, s[7] .. " (no answer from player 2)")
            elseif s[8] == "time" then
                local t0 = T.replies.t0 and T.replies.t0.t or -1
                check(t0 > 0 and math.abs(r.t - t0) < 0.001, string.format("%s (%.3f -> %.3f)", s[7], t0, r.t))
            else
                check(hp == s[3] and hm == s[4] and r.paused == s[5] and r.menu == s[6],
                    string.format("%s (host paused=%s menu=%s; player 2 paused=%s menu=%s)", s[7], hp, hm, r.paused, r.menu))
            end
            h.phase, h.next = "act", now + 500
        end
    end

    return T
end
