#include "Net.hpp"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <enet/enet.h>

#include <chrono>
#include <unordered_set>

namespace PDCoop
{
    namespace
    {
        constexpr enet_uint8 kChannels = 3;

        auto ensure_enet() -> bool
        {
            static bool ok = enet_initialize() == 0;
            return ok;
        }

        auto lane_flags(Lane lane) -> enet_uint32
        {
            switch (lane)
            {
            case Lane::Reliable:
                return ENET_PACKET_FLAG_RELIABLE;
            case Lane::Unreliable:
                return ENET_PACKET_FLAG_UNSEQUENCED;
            case Lane::Latest:
            default:
                return 0;  // unreliable, sequenced: ENet drops anything older than what already arrived
            }
        }
    } // namespace

    auto Net::get() -> Net&
    {
        static Net instance;
        return instance;
    }

    Net::~Net()
    {
        close();
    }

    auto Net::host(uint16_t port, uint32_t max_peers) -> std::string
    {
        close();
        if (!ensure_enet()) return "enet_initialize failed";
        ENetAddress address{};
        address.host = ENET_HOST_ANY;
        address.port = port;
        m_host = enet_host_create(&address, max_peers, kChannels, 0, 0);
        if (!m_host) return "cannot open UDP port " + std::to_string(port);
        m_is_host = true;
        {
            std::lock_guard lock(m_stats_mutex);
            m_stats = Stats{};
            m_stats.role = "host";
        }
        start_thread();
        return {};
    }

    auto Net::connect(const std::string& address_text, uint16_t port) -> std::string
    {
        close();
        if (!ensure_enet()) return "enet_initialize failed";
        m_host = enet_host_create(nullptr, 1, kChannels, 0, 0);
        if (!m_host) return "cannot create a client socket";
        ENetAddress address{};
        if (enet_address_set_host(&address, address_text.c_str()) != 0)
        {
            enet_host_destroy(m_host);
            m_host = nullptr;
            return "cannot resolve " + address_text;
        }
        address.port = port;
        if (!enet_host_connect(m_host, &address, kChannels, 0))
        {
            enet_host_destroy(m_host);
            m_host = nullptr;
            return "no free peer slot";
        }
        m_is_host = false;
        {
            std::lock_guard lock(m_stats_mutex);
            m_stats = Stats{};
            m_stats.role = "client";
        }
        start_thread();
        return {};
    }

    auto Net::close(uint32_t linger_ms) -> void
    {
        m_linger_ms = linger_ms;
        if (m_running.exchange(false) && m_thread.joinable()) m_thread.join();
        if (m_thread.joinable()) m_thread.join();
        if (m_host)
        {
            for (auto& [id, peer] : m_peers) enet_peer_disconnect_now(peer, 0);
            enet_host_flush(m_host);
            enet_host_destroy(m_host);
            m_host = nullptr;
        }
        m_peers.clear();
        m_next_peer_id = 1;
        {
            std::lock_guard lock(m_out_mutex);
            m_outbox.clear();
        }
        {
            std::lock_guard lock(m_in_mutex);
            m_inbox.clear();
        }
        std::lock_guard lock(m_stats_mutex);
        m_stats.role = "off";
        m_stats.peers.clear();
    }

    auto Net::send(uint32_t peer, Lane lane, std::string key, std::string data) -> bool
    {
        if (!m_running.load()) return false;
        std::lock_guard lock(m_out_mutex);
        m_outbox.push_back(Outgoing{peer, lane, std::move(key), std::move(data)});
        return true;
    }

    auto Net::poll(size_t max_events) -> std::vector<Event>
    {
        std::vector<Event> batch;
        {
            std::lock_guard lock(m_in_mutex);
            size_t n = std::min(max_events, m_inbox.size());
            batch.reserve(n);
            for (size_t i = 0; i < n; ++i)
            {
                batch.push_back(std::move(m_inbox.front()));
                m_inbox.pop_front();
            }
        }
        // Latest lane: per (peer, key) only the newest message of this batch is handed out
        std::unordered_set<std::string> seen;
        std::vector<bool> keep(batch.size(), true);
        uint64_t collapsed = 0;
        for (size_t i = batch.size(); i-- > 0;)
        {
            auto& e = batch[i];
            if (e.kind != Event::Kind::Message || e.lane != Lane::Latest) continue;
            auto id = std::to_string(e.peer) + '\x1f' + e.key;
            if (!seen.insert(std::move(id)).second)
            {
                keep[i] = false;
                ++collapsed;
            }
        }
        std::vector<Event> out;
        out.reserve(batch.size() - collapsed);
        for (size_t i = 0; i < batch.size(); ++i)
        {
            if (keep[i]) out.push_back(std::move(batch[i]));
        }
        if (collapsed)
        {
            std::lock_guard lock(m_stats_mutex);
            m_stats.latest_collapsed += collapsed;
        }
        return out;
    }

    auto Net::stats() -> Stats
    {
        Stats copy;
        {
            std::lock_guard lock(m_stats_mutex);
            copy = m_stats;
        }
        {
            std::lock_guard lock(m_out_mutex);
            copy.outbox = m_outbox.size();
        }
        {
            std::lock_guard lock(m_in_mutex);
            copy.inbox = m_inbox.size();
        }
        return copy;
    }

    auto Net::start_thread() -> void
    {
        m_running = true;
        m_thread = std::thread([this] { thread_main(); });
    }

    auto Net::peer_id(_ENetPeer* peer) -> uint32_t
    {
        return static_cast<uint32_t>(reinterpret_cast<uintptr_t>(peer->data));
    }

    auto Net::thread_main() -> void
    {
        using clock = std::chrono::steady_clock;
        auto next_stats = clock::now();
        std::vector<Outgoing> sending;
        uint64_t sent = 0, sent_bytes = 0, received = 0, received_bytes = 0;

        auto push_event = [this](Event&& e) {
            std::lock_guard lock(m_in_mutex);
            m_inbox.push_back(std::move(e));
        };

        while (m_running.load())
        {
            {
                std::lock_guard lock(m_out_mutex);
                sending.swap(m_outbox);
            }
            for (auto& out : sending)
            {
                std::string payload;
                if (out.lane == Lane::Latest)
                {
                    auto len = static_cast<uint16_t>(std::min<size_t>(out.key.size(), 0xFFFF));
                    payload.reserve(2 + len + out.data.size());
                    payload.push_back(static_cast<char>(len & 0xFF));
                    payload.push_back(static_cast<char>(len >> 8));
                    payload.append(out.key.data(), len);
                    payload.append(out.data);
                }
                else
                {
                    payload = std::move(out.data);
                }
                auto channel = static_cast<enet_uint8>(out.lane);
                auto make = [&] { return enet_packet_create(payload.data(), payload.size(), lane_flags(out.lane)); };
                if (out.peer == 0)
                {
                    if (m_peers.empty()) continue;
                    enet_host_broadcast(m_host, channel, make());
                    sent += m_peers.size();
                    sent_bytes += payload.size() * m_peers.size();
                }
                else if (auto it = m_peers.find(out.peer); it != m_peers.end())
                {
                    auto* packet = make();
                    if (enet_peer_send(it->second, channel, packet) != 0)
                    {
                        enet_packet_destroy(packet);
                        continue;
                    }
                    ++sent;
                    sent_bytes += payload.size();
                }
            }
            sending.clear();

            ENetEvent ev{};
            int r = enet_host_service(m_host, &ev, 1);
            while (r > 0)
            {
                switch (ev.type)
                {
                case ENET_EVENT_TYPE_CONNECT: {
                    uint32_t id = m_next_peer_id++;
                    ev.peer->data = reinterpret_cast<void*>(static_cast<uintptr_t>(id));
                    // A peer counts as gone only after 10..30 s without acks (ENet default 5..30 s is too quick for
                    // a bad mobile link or a loading hitch on the other PC).
                    enet_peer_timeout(ev.peer, 64, 10000, 30000);
                    // No unreliable throttling: ENet drops unreliable packets before sending when the RTT jumps,
                    // which it always does with two games on one PC at 10-20 fps (exp322: player 2 got a third of
                    // the car states). Our latest-only lane already copes with loss; the reliable lane is not
                    // throttled anyway. Deceleration 0 keeps the throttle at its full default.
                    enet_peer_throttle_configure(ev.peer, ENET_PEER_PACKET_THROTTLE_INTERVAL,
                                                 ENET_PEER_PACKET_THROTTLE_ACCELERATION, 0);
                    m_peers[id] = ev.peer;
                    Event e;
                    e.kind = Event::Kind::Connect;
                    e.peer = id;
                    push_event(std::move(e));
                    break;
                }
                case ENET_EVENT_TYPE_RECEIVE: {
                    Event e;
                    e.kind = Event::Kind::Message;
                    e.peer = peer_id(ev.peer);
                    e.lane = static_cast<Lane>(ev.channelID < kChannels ? ev.channelID : 0);
                    auto* bytes = reinterpret_cast<const char*>(ev.packet->data);
                    size_t size = ev.packet->dataLength;
                    ++received;
                    received_bytes += size;
                    if (e.lane == Lane::Latest && size >= 2)
                    {
                        size_t len = static_cast<uint8_t>(bytes[0]) | (static_cast<size_t>(static_cast<uint8_t>(bytes[1])) << 8);
                        len = std::min(len, size - 2);
                        e.key.assign(bytes + 2, len);
                        e.data.assign(bytes + 2 + len, size - 2 - len);
                    }
                    else
                    {
                        e.data.assign(bytes, size);
                    }
                    enet_packet_destroy(ev.packet);
                    if (e.peer != 0) push_event(std::move(e));
                    break;
                }
                case ENET_EVENT_TYPE_DISCONNECT: {
                    uint32_t id = peer_id(ev.peer);
                    if (id != 0)
                    {
                        m_peers.erase(id);
                        Event e;
                        e.kind = Event::Kind::Disconnect;
                        e.peer = id;
                        push_event(std::move(e));
                    }
                    ev.peer->data = nullptr;
                    break;
                }
                default:
                    break;
                }
                r = enet_host_service(m_host, &ev, 0);
            }

            auto now = clock::now();
            if (!m_running.load()) break;
            if (now >= next_stats)
            {
                next_stats = now + std::chrono::milliseconds(200);
                std::lock_guard lock(m_stats_mutex);
                m_stats.sent = sent;
                m_stats.sent_bytes = sent_bytes;
                m_stats.received = received;
                m_stats.received_bytes = received_bytes;
                m_stats.peers.clear();
                for (auto& [id, peer] : m_peers)
                {
                    m_stats.peers.push_back(PeerStats{id, peer->roundTripTime, static_cast<double>(peer->packetLoss) / ENET_PEER_PACKET_LOSS_SCALE});
                }
            }
        }

        // Closing: send what is still queued, then disconnect once every reliable message is acknowledged.
        {
            std::lock_guard lock(m_out_mutex);
            sending.swap(m_outbox);
        }
        for (auto& out : sending)
        {
            if (out.lane != Lane::Reliable) continue;
            auto* packet = enet_packet_create(out.data.data(), out.data.size(), ENET_PACKET_FLAG_RELIABLE);
            if (out.peer == 0) enet_host_broadcast(m_host, 0, packet);
            else if (auto it = m_peers.find(out.peer); it != m_peers.end()) enet_peer_send(it->second, 0, packet);
            else enet_packet_destroy(packet);
        }
        for (auto& [id, peer] : m_peers) enet_peer_disconnect_later(peer, 0);
        auto deadline = clock::now() + std::chrono::milliseconds(m_linger_ms.load());
        while (!m_peers.empty() && clock::now() < deadline)
        {
            ENetEvent ev{};
            if (enet_host_service(m_host, &ev, 10) > 0)
            {
                if (ev.type == ENET_EVENT_TYPE_DISCONNECT) m_peers.erase(peer_id(ev.peer));
                else if (ev.type == ENET_EVENT_TYPE_RECEIVE) enet_packet_destroy(ev.packet);
            }
        }
    }
} // namespace PDCoop
