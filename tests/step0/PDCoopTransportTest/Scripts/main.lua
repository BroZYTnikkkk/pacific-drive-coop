-- Step 0 in-game test: the same protocol as cpp/tools/netbench.cpp, but through the PDC API
-- (Lua -> PDCoopCore C++ -> ENet), so it checks the bridge and the transport inside the running game.
-- config.lua (written by run_ingame.ps1): role "client"|"host", address, port, result (file path), reliable, latest,
-- unreliable, rate (reliable messages per second).
local cfg = require("config")

local function log(text)
    print("[PDCoopTransportTest] " .. text .. "\n")
end

local function encode(v)
    local t = type(v)
    if t == "table" then
        local parts = {}
        for k, x in pairs(v) do
            parts[#parts + 1] = string.format("%q:%s", tostring(k), encode(x))
        end
        table.sort(parts)
        return "{" .. table.concat(parts, ",") .. "}"
    elseif t == "string" then
        return string.format("%q", v)
    elseif t == "number" then
        if v == math.floor(v) then return string.format("%d", v) end
        return string.format("%.1f", v)
    else
        return tostring(v)
    end
end

local finished = false
local function finish(result)
    finished = true
    local text = encode(result)
    log("result " .. text)
    local f = io.open(cfg.result, "w")
    if f then
        f:write(text, "\n")
        f:close()
    end
end

local s = {
    phase = "wait_api",
    peer = 0,
    sent_r = 0, sent_l = 0, sent_u = 0,
    got_r = 0, r_out_of_order = 0, got_l = 0, l_stale = 0, last_l = -1, got_u = 0,
    peer_end_r = -1, peer_end_l = -1,
    peer_saw_last = false, told_saw_last = false, disconnected = false,
    last_latest_send = 0, last_repeat = 0, done_at = -1, ticks = 0,
}
local per_tick = math.max(1, math.floor(cfg.rate / 100))

local function result_table(ok, extra)
    local st = PDC.stats()
    local r = {
        ok = ok, role = cfg.role, ms = s.done_at, ticks = s.ticks,
        reliable = { sent = s.sent_r, got = s.got_r, outOfOrder = s.r_out_of_order },
        latest = { sent = s.sent_l, got = s.got_l, stale = s.l_stale, last = s.last_l, collapsed = st.latestCollapsed },
        unreliable = { sent = s.sent_u, got = s.got_u },
        packets = { sent = st.sent, received = st.received },
        rtt = (st.peers[1] and st.peers[1].rtt) or 0,
        disconnected = s.disconnected,
    }
    for k, v in pairs(extra or {}) do r[k] = v end
    return r
end

local function step()
    if s.phase == "wait_api" then
        if PDC == nil then return end
        log("PDC " .. tostring(PDC.version) .. ", role " .. cfg.role)
        local ok, err
        if cfg.role == "host" then ok, err = PDC.host(cfg.port, 4) else ok, err = PDC.connect(cfg.address, cfg.port) end
        if not ok then
            finish({ ok = false, error = tostring(err) })
            return
        end
        s.phase, s.wait_start = "wait_peer", PDC.now()
        return
    end

    if s.phase == "wait_peer" then
        for _, e in ipairs(PDC.poll(64)) do
            if e.t == "connect" then s.peer = e.peer end
        end
        if s.peer ~= 0 then
            log("connected, peer " .. s.peer)
            s.phase, s.load_start = "run", PDC.now()
        elseif PDC.now() - s.wait_start > 120000 then
            finish({ ok = false, error = "no connection in 120 s" })
        end
        return
    end

    -- run
    s.ticks = s.ticks + 1
    local t = PDC.now() - s.load_start
    local tick = math.floor(t / 10) + 1
    local r_target = math.min(cfg.reliable, tick * per_tick)
    while s.sent_r < r_target do
        PDC.send(s.peer, "r", "r" .. s.sent_r)
        s.sent_r = s.sent_r + 1
    end
    local u_target = math.min(cfg.unreliable, tick * 10)
    while s.sent_u < u_target do
        PDC.send(s.peer, "u", "u" .. s.sent_u)
        s.sent_u = s.sent_u + 1
    end
    if s.sent_l < cfg.latest and t - s.last_latest_send >= 10 then
        s.last_latest_send = t
        PDC.send(s.peer, "l", tostring(s.sent_l), "pos")
        s.sent_l = s.sent_l + 1
    end
    local all_sent = s.sent_r == cfg.reliable and s.sent_l == cfg.latest and s.sent_u == cfg.unreliable
    if all_sent and not s.peer_saw_last and t - s.last_repeat >= 100 then
        s.last_repeat = t
        PDC.send(s.peer, "l", tostring(cfg.latest - 1), "pos")
        PDC.send(s.peer, "r", "end " .. cfg.reliable .. " " .. cfg.latest)
    end

    for _, e in ipairs(PDC.poll(100000)) do
        if e.t == "disconnect" then
            s.disconnected = true
        elseif e.t == "msg" then
            local d = e.data
            if e.lane == "r" then
                if d:sub(1, 4) == "end " then
                    local a, b = d:match("^end (%d+) (%d+)")
                    s.peer_end_r, s.peer_end_l = tonumber(a), tonumber(b)
                elseif d == "sawlast" then
                    s.peer_saw_last = true
                elseif d:sub(1, 1) == "r" then
                    local seq = tonumber(d:sub(2))
                    if seq ~= s.got_r then s.r_out_of_order = s.r_out_of_order + 1 end
                    s.got_r = seq + 1
                end
            elseif e.lane == "l" then
                local v = tonumber(d)
                s.got_l = s.got_l + 1
                if v < s.last_l then s.l_stale = s.l_stale + 1 end
                if v > s.last_l then s.last_l = v end
            else
                s.got_u = s.got_u + 1
            end
        end
    end
    if s.peer_end_l >= 0 and s.last_l == s.peer_end_l - 1 and not s.told_saw_last then
        s.told_saw_last = true
        PDC.send(s.peer, "r", "sawlast")
    end
    local complete = all_sent and s.peer_saw_last and s.told_saw_last and s.peer_end_r >= 0 and s.got_r == s.peer_end_r
    if complete and s.done_at < 0 then s.done_at = t end

    local stop = false
    if s.done_at >= 0 and cfg.role ~= "host" then stop = true end
    if s.done_at >= 0 and cfg.role == "host" and (s.disconnected or t - s.done_at > 30000) then stop = true end
    if s.done_at < 0 and s.disconnected then stop = true end
    if t > 300000 then stop = true end
    if stop then
        local ok = s.done_at >= 0 and s.r_out_of_order == 0 and s.got_r == cfg.reliable and s.l_stale == 0
            and s.last_l == cfg.latest - 1
        local r = result_table(ok)
        PDC.close(cfg.role == "host" and 2000 or 30000)
        finish(r)
    end
end

LoopAsync(5, function()
    local ok, err = pcall(step)
    if not ok then
        log("error: " .. tostring(err))
        finish({ ok = false, error = tostring(err) })
    end
    return finished
end)
log("loaded, waiting for the PDC API")
