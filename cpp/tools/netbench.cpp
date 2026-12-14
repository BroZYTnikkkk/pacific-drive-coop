// netbench: the PDCoopCore transport (Net.cpp) without the game, for tests through a bad network (coop-anything chaos relay).
//   netbench host <port> [reliable=10000] [latest=1000] [unreliable=1000] [reliablePerSecond=10000]
//   netbench client <address> <port> [reliable=10000] [latest=1000] [unreliable=1000] [reliablePerSecond=10000]
// Both sides send the same load at once and check what they get:
//   reliable   "r<seq>"  every one must arrive, in order, exactly once
//   latest     key "pos", value <seq> rising: what arrives must only rise (stale values dropped), the last value must arrive
//              (it is repeated every 100 ms until the peer says it saw it, as a feature would do with its state)
//   unreliable "u<seq>"  counted only
// End: the client closes (gracefully, all queued data first) once it has everything; the host waits for that.
// Prints one JSON line with the result; exit code 0 = pass.
#include "Net.hpp"

#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <vector>

using namespace PDCoop;
using clock_type = std::chrono::steady_clock;

namespace
{
    auto ms_since(clock_type::time_point t) -> double
    {
        return std::chrono::duration<double, std::milli>(clock_type::now() - t).count();
    }
} // namespace

int main(int argc, char** argv)
{
    if (argc < 3)
    {
        std::fprintf(stderr, "netbench host <port> [reliable latest unreliable] | netbench client <address> <port> [...]\n");
        return 2;
    }
    std::string mode = argv[1];
    bool is_host = mode == "host";
    int arg = is_host ? 3 : 4;
    auto opt = [&](int i, long fallback) { return argc > arg + i ? std::atol(argv[arg + i]) : fallback; };
    long n_reliable = opt(0, 10000), n_latest = opt(1, 1000), n_unreliable = opt(2, 1000), rate = opt(3, 10000);
    long per_tick = std::max(1L, rate / 100);  // one tick = 10 ms

    auto& net = Net::get();
    std::string error = is_host ? net.host(static_cast<uint16_t>(std::atoi(argv[2])), 4)
                                : net.connect(argv[2], static_cast<uint16_t>(std::atoi(argv[3])));
    if (!error.empty())
    {
        std::printf("{\"ok\":false,\"error\":\"%s\"}\n", error.c_str());
        return 1;
    }

    auto start = clock_type::now();
    uint32_t peer = 0;
    // wait for the other side; keep what came with the connect (under hell the host saw the connect together with
    // the client's first 32 reliable messages and dropped them: a false "out of order")
    std::vector<Event> early;
    while (peer == 0)
    {
        for (auto& e : net.poll(64))
        {
            if (e.kind == Event::Kind::Connect) peer = e.peer;
            else early.push_back(std::move(e));
        }
        if (ms_since(start) > 300000)  // the game can take minutes to start
        {
            std::printf("{\"ok\":false,\"error\":\"no connection in 300 s\"}\n");
            return 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }

    long sent_r = 0, sent_l = 0, sent_u = 0;
    long got_r = 0, r_out_of_order = 0, got_l = 0, l_stale = 0, last_l = -1, got_u = 0;
    long peer_end_r = -1, peer_end_l = -1;
    bool peer_saw_last = false, told_saw_last = false;
    bool disconnected = false;
    double last_latest_send = 0, last_repeat = 0;
    auto load_start = clock_type::now();
    double done_at = -1;

    while (true)
    {
        double t = ms_since(load_start);
        // reliable: 100 per 10 ms tick until done; unreliable alongside; latest every 10 ms
        long r_target = std::min<long>(n_reliable, static_cast<long>(t / 10.0 + 1) * per_tick);
        while (sent_r < r_target) net.send(peer, Lane::Reliable, {}, "r" + std::to_string(sent_r++));
        long u_target = std::min<long>(n_unreliable, static_cast<long>(t / 10.0 + 1) * 10);
        while (sent_u < u_target) net.send(peer, Lane::Unreliable, {}, "u" + std::to_string(sent_u++));
        if (sent_l < n_latest && t - last_latest_send >= 10.0)
        {
            last_latest_send = t;
            net.send(peer, Lane::Latest, "pos", std::to_string(sent_l++));
        }
        bool all_sent = sent_r == n_reliable && sent_l == n_latest && sent_u == n_unreliable;
        if (all_sent && !peer_saw_last && t - last_repeat >= 100.0)
        {
            last_repeat = t;
            net.send(peer, Lane::Latest, "pos", std::to_string(n_latest - 1));
            net.send(peer, Lane::Reliable, {}, "end " + std::to_string(n_reliable) + " " + std::to_string(n_latest));
        }

        auto events = net.poll(100000);
        if (!early.empty())
        {
            events.insert(events.begin(), std::make_move_iterator(early.begin()), std::make_move_iterator(early.end()));
            early.clear();
        }
        for (auto& e : events)
        {
            if (e.kind == Event::Kind::Disconnect)
            {
                disconnected = true;
                continue;
            }
            if (e.kind != Event::Kind::Message) continue;
            if (e.lane == Lane::Reliable)
            {
                if (e.data.rfind("end ", 0) == 0)
                {
                    std::sscanf(e.data.c_str() + 4, "%ld %ld", &peer_end_r, &peer_end_l);
                }
                else if (e.data == "sawlast")
                {
                    peer_saw_last = true;
                }
                else if (e.data[0] == 'r')
                {
                    long seq = std::atol(e.data.c_str() + 1);
                    if (seq != got_r)
                    {
                        // first few: a duplicate (seq < expected) or a gap (seq > expected)
                        if (++r_out_of_order <= 5)
                            std::fprintf(stderr, "[netbench] reliable out of order: got r%ld, expected r%ld (t=%ld ms)\n",
                                         seq, got_r, static_cast<long>(t));
                    }
                    got_r = seq + 1;
                }
            }
            else if (e.lane == Lane::Latest)
            {
                long v = std::atol(e.data.c_str());
                ++got_l;
                if (v < last_l) ++l_stale;
                if (v > last_l) last_l = v;
            }
            else
            {
                ++got_u;
            }
        }
        if (peer_end_l >= 0 && last_l == peer_end_l - 1 && !told_saw_last)
        {
            told_saw_last = true;
            net.send(peer, Lane::Reliable, {}, "sawlast");
        }
        bool complete = all_sent && peer_saw_last && told_saw_last && peer_end_r >= 0 && got_r == peer_end_r;
        if (complete && done_at < 0) done_at = t;
        if (done_at >= 0 && !is_host) break;           // client: done, close below (gracefully)
        if (done_at >= 0 && is_host && disconnected) break;  // host: done, and the client has left
        if (done_at >= 0 && is_host && t - done_at > 30000) break;
        if (done_at < 0 && disconnected) break;
        if (t > 300000) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(1));
    }

    auto s = net.stats();
    bool ok = done_at >= 0 && r_out_of_order == 0 && got_r == n_reliable && l_stale == 0 && last_l == n_latest - 1;
    std::printf("{\"ok\":%s,\"role\":\"%s\",\"ms\":%.0f,\"reliable\":{\"sent\":%ld,\"got\":%ld,\"outOfOrder\":%ld},"
                "\"latest\":{\"sent\":%ld,\"got\":%ld,\"stale\":%ld,\"last\":%ld,\"collapsed\":%llu},"
                "\"unreliable\":{\"sent\":%ld,\"got\":%ld},\"packets\":{\"sent\":%llu,\"received\":%llu},"
                "\"rtt\":%u,\"disconnected\":%s}\n",
                ok ? "true" : "false", s.role.c_str(), done_at, sent_r, got_r, r_out_of_order, sent_l, got_l, l_stale, last_l,
                static_cast<unsigned long long>(s.latest_collapsed), sent_u, got_u, static_cast<unsigned long long>(s.sent),
                static_cast<unsigned long long>(s.received), s.peers.empty() ? 0u : s.peers[0].rtt_ms, disconnected ? "true" : "false");
    net.close(is_host ? 2000 : 30000);
    return ok ? 0 : 1;
}
