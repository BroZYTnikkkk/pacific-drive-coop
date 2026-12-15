-- Step 5 story dialogue test (session test = dialogue), run by the host on a zone map:
--   0-14 s: what each machine's game plays by itself (the zone's arrival lines) is logged; player 2 stops its own
--   14 s:   the host plays a voice line (DS_GatewayOpen_Oppy_004) -> player 2 plays the same one, with a subtitle;
--           screenshots with the UI on both
--   26 s:   a second line -> the same
--   38 s:   player 2's own game starts a line -> stopped there (the host's story is the one both hear)
-- DIALOGUECHECK|<role>|...|bad=N lines, DIALOGUEDONE at the end.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid = Util.log, Util.valid

local LINES = {
    "/Game/Gameplay/VO/OnRun/Oppy/DS_GatewayOpen_Oppy_004_BetterHurry.DS_GatewayOpen_Oppy_004_BetterHurry",
    "/Game/Gameplay/VO/OnRun/Oppy/DS_OnRun_Fog_Oppy_001_AnotherFoggyDay.DS_OnRun_Fog_Oppy_001_AnotherFoggyDay",
    "/Game/Gameplay/VO/OnRun/Oppy/DS_OnRun_Hard_Oppy_001_ThatllBeA.DS_OnRun_Hard_Oppy_001_ThatllBeA",
}

return function(ctx)
    local role, dlg = ctx.role, ctx.dialogue
    local T = { replies = {} }
    local bad = 0
    local function check(ok, what)
        if not ok then bad = bad + 1 end
        log("DIALOGTEST %s: %s", what, ok and "ok" or "BAD")
        return ok
    end
    local function send(text) for peer in pairs(ctx.peers()) do PDC.send(peer, "r", "dtest " .. text) end end
    -- what this machine played and showed since a time: "starts|subtitles"
    local function since(t0)
        local starts, subs = {}, 0
        for _, e in ipairs(dlg.log) do
            if e.at >= t0 then
                if e.kind == "start" then starts[#starts + 1] = e.text:match("([^./]+)$") end
                if e.kind == "subtitle" then subs = subs + 1 end
            end
        end
        return table.concat(starts, ","), subs
    end
    local mark = { }

    function T.onMessage(e)
        if e.lane ~= "r" or e.data:sub(1, 6) ~= "dtest " then return end
        local kind, rest = e.data:match("^dtest (%S+)%s*(.*)$")
        if role == "client" then
            if kind == "mark" then mark[rest] = PDC.now()
            elseif kind == "q" then
                local starts, subs = since(mark[rest] or 0)
                send(string.format("r %s %d %s", rest, subs, starts ~= "" and starts or "-"))
            elseif kind == "shot" then T.shotAfter = rest
            elseif kind == "own" then
                log("DIALOGTEST player 2 plays %s as its own", rest)
                local before = dlg.stats.ownStopped
                log("DIALOGTEST play returned %s", tostring(dlg.play(rest, true)))
                ExecuteInGameThreadWithDelay(2500, function()
                    local cur = dlg.current()
                    local stopped = dlg.stats.ownStopped > before and cur ~= rest
                    log("DIALOGTEST own line: stopped=%s, playing now %s", tostring(stopped), tostring(cur))
                    send("r own " .. (stopped and 1 or 0) .. " " .. tostring(cur))
                end)
            elseif kind == "final" then
                log("DIALOGUECHECK|client|bad=%d|got=%d|played=%d|failed=%d|ownStopped=%d|subtitles=%d", bad,
                    dlg.stats.got, dlg.stats.played, dlg.stats.failed, dlg.stats.ownStopped, dlg.stats.subtitles)
                log("DIALOGUEDONE|client")
            end
        elseif kind == "r" then
            local label, subs, starts = rest:match("^(%S+) (%d+) (%S+)$")
            if label then T.replies[label] = { subs = tonumber(subs), starts = starts } end
        end
    end

    local h = { t0 = nil, done = {} }
    local function lineCheck(label, line)
        local r = T.replies[label]
        local name = line:match("([^./]+)$")
        check(r ~= nil, label .. ": player 2 answered")
        if not r then return end
        log("DIALOGTEST %s: player 2 played %s, %d subtitles", label, r.starts, r.subs)
        check(r.starts:find(name, 1, true) ~= nil, label .. ": player 2 played the host's line " .. name)
        check(r.subs > 0, label .. ": player 2 showed its subtitle")
        local starts, subs = since(h[label])
        check(starts:find(name, 1, true) ~= nil and subs > 0, label .. ": the host played it with a subtitle (" .. starts .. ", " .. subs .. ")")
    end
    local STEPS = {
        { 13, "hostown", function()
            local starts = since(0)
            log("DIALOGTEST host's own lines so far: %s", starts ~= "" and starts or "-")
        end },
        { 14, "l1", function() h.l1 = PDC.now(); send("mark l1"); dlg.play(LINES[1]) end },
        { 23, "q1", function() send("q l1") end },
        { 25, "c1", function() lineCheck("l1", LINES[1]) end },
        { 26, "l2", function() h.l2 = PDC.now(); send("mark l2"); send("shot l2"); dlg.play(LINES[2]) end },
        { 27.5, "shot", function() log("DIALOGTEST screenshot host l2"); Util.console("shot showui") end },
        { 35, "q2", function() send("q l2") end },
        { 37, "c2", function() lineCheck("l2", LINES[2]) end },
        -- player 2's own game starts a line (none of the host's missions): it is stopped there
        { 38, "p2own", function() send("own " .. LINES[3]) end },
        { 42, "cown", function()
            local r = T.replies.own
            check(r ~= nil and r.subs == 1, "a line player 2's own game started was stopped (" .. tostring(r and r.starts) .. ")")
        end },
        { 43, "final", function()
            send("final")
            log("DIALOGUECHECK|host|bad=%d|sent=%d|subtitles=%d", bad, dlg.stats.sent, dlg.stats.subtitles)
            log("DIALOGUEDONE|host")
        end },
    }
    -- player 2: the screenshot once its own subtitle of that line is up, looking at the car
    local function clientTick()
        local label = T.shotAfter
        if not label or not mark[label] then return end
        local _, subs = since(mark[label])
        if subs == 0 then return end
        T.shotAfter = nil
        local pc, car = Util.localController(), FindFirstOf("BaseNewCar")
        if valid(pc) and valid(car) then
            pcall(function()
                local cam = pc.PlayerCameraManager:GetCameraLocation()
                pc:SetControlRotation(UEHelpers.GetKismetMathLibrary():FindLookAtRotation(cam, car:K2_GetActorLocation()))
            end)
        end
        ExecuteInGameThreadWithDelay(800, function()
            local vis = "?"
            pcall(function()
                local w = FindFirstOf("UMG_Feedback_ClosedCaptions_C")
                vis = valid(w) and string.format("in viewport %s, visibility %s", tostring(w:IsInViewport()), tostring(w:GetVisibility())) or "no widget"
            end)
            log("DIALOGTEST screenshot client %s (caption widget %s)", label, vis)
            Util.console("shot showui")
        end)
    end
    function T.tick(peers)
        if role == "client" then clientTick() return end
        if not next(peers) then return end
        local now = PDC.now()
        if not h.t0 then h.t0 = now; log("DIALOGTEST start") end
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
