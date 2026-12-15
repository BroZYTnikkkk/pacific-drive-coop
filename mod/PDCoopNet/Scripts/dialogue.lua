-- Story dialogue: after the opening the story is told by voice lines with subtitles (radio, Oppy in the garage, the
-- mission characters), not by camera cutscenes. Every machine has its own dialogue manager (BP_DialogueManager_C, a
-- BaseDialogueManager) fed by its own level scripts, missions and car events; player 2 has none of the host's
-- missions or progress, so the host's lines are the story.
--   host:     the manager asks its Blueprint for the actor that speaks each segment of a playing sequence
--             (GetActorForSpeaker, called through the engine, hooked): the first segment of a sequence sends
--             "dlg play <sequence path>" to player 2.
--   player 2: plays that sequence with its own manager (PlaySequence: the voice on its own car / character and the
--             subtitles of its own caption widget). A sequence its own game starts is stopped on the next tick: the
--             host's story is the one both hear.
local Util = require("util")
local log, valid = Util.log, Util.valid

local MGR = "/Game/Systems/Managers/BP_DialogueManager.BP_DialogueManager_C"
local SPEAKER_FN = MGR .. ":GetActorForSpeaker"
local CAPTION_FN = "/Game/UI/UXFeedback/UMG_Feedback_ClosedCaptions.UMG_Feedback_ClosedCaptions_C:OnBeginSubtitle_Event_0"
local PRIORITY_DEFAULT = 4

return function(ctx)
    local role = ctx.role
    local D = { stats = { sent = 0, got = 0, played = 0, failed = 0, ownStopped = 0, subtitles = 0 }, log = {} }
    local hookedFns = {}
    local last = { seq = nil, at = -1e9 }
    local fromHost = {}           -- player 2: sequence paths the host asked for (path -> time)
    local stopOwn = nil           -- player 2: a sequence of its own to stop on the next tick

    local function manager()
        local m = FindFirstOf("BP_DialogueManager_C")
        return valid(m) and m or nil
    end
    local function pathOf(obj)
        local ok, n = pcall(function() return obj:GetFullName() end)
        if not ok or not n then return nil end
        return n:match("^%S+ (.+)$") or n
    end
    local function remember(kind, text)
        D.log[#D.log + 1] = { kind = kind, text = text, at = PDC.now() }
        if #D.log > 50 then table.remove(D.log, 1) end
    end

    local function onSegment(seq, segment)
        local path = pathOf(seq)
        if not path then return end
        local now = PDC.now()
        local first = segment == 0 or path ~= last.seq or now - last.at > 30000
        last.seq, last.at = path, now
        if not first then return end
        remember("start", path)
        if role == "host" then
            log("DIALOG host plays %s", path)
            for p in pairs(ctx.peers()) do PDC.send(p, "r", "dlg play " .. path) end
            D.stats.sent = D.stats.sent + 1
        elseif fromHost[path] and now - fromHost[path] < 10000 then
            log("DIALOG player 2 plays the host's %s", path)
            D.stats.played = D.stats.played + 1
        else
            log("DIALOG player 2's own game started %s: stopped (the host's story is the one both hear)", path)
            stopOwn = path
        end
    end

    local function hookOne(path, fn)
        local f = StaticFindObject(path)
        if not valid(f) then return end
        local addr = f:GetAddress()
        if hookedFns[path] == addr then return end
        local ok, err = pcall(RegisterHook, path, fn)
        if ok then hookedFns[path] = addr; log("DIALOG hook %s set", path:match("[^:]+$"))
        else log("DIALOG hook %s failed: %s", path, tostring(err)) end
    end
    local function hook()
        hookOne(SPEAKER_FN, function(_, _, seqP, segP)
            local ok, err = pcall(function() onSegment(seqP:get(), segP:get()) end)
            if not ok then log("DIALOG segment hook: %s", tostring(err)) end
        end)
        hookOne(CAPTION_FN, function(_, textP)
            local t = "?"
            pcall(function() t = textP:get():ToString() end)
            D.stats.subtitles = D.stats.subtitles + 1
            remember("subtitle", t)
            log("DIALOG subtitle: %s", t)
        end)
    end

    -- plays a sequence on this machine (player 2: the host's; tests: on the host; asOwn: as if this machine's own
    -- game started it)
    function D.play(path, asOwn)
        local m = manager()
        if not m then log("DIALOG no dialogue manager for %s", path); D.stats.failed = D.stats.failed + 1; return false end
        local seq = StaticFindObject(path)
        if not valid(seq) then pcall(function() seq = LoadAsset(path) end) end
        if not valid(seq) then log("DIALOG cannot load %s", path); D.stats.failed = D.stats.failed + 1; return false end
        if not asOwn then fromHost[path] = PDC.now() end
        local ok, err = pcall(function() m:PlaySequence(seq, PRIORITY_DEFAULT, nil) end)
        if not ok then log("DIALOG PlaySequence %s failed: %s", path, tostring(err)); D.stats.failed = D.stats.failed + 1 end
        return ok
    end

    function D.onMessage(e)
        if e.data:sub(1, 4) ~= "dlg " then return end
        local path = e.data:match("^dlg play (.+)$")
        if role == "client" and path then
            D.stats.got = D.stats.got + 1
            D.play(path)
        end
    end

    function D.tick()
        hook()
        if stopOwn then
            local m = manager()
            if m then pcall(function() m:StopCurrentSequence() end) end
            D.stats.ownStopped = D.stats.ownStopped + 1
            stopOwn = nil
        end
    end
    function D.reset() last.seq = nil; fromHost = {} end
    D.manager = manager
    function D.current()
        local m, p = manager(), nil
        if m then pcall(function() local s = m.CurrentlyPlayingSequence; if valid(s) then p = pathOf(s) end end) end
        return p
    end
    return D
end
