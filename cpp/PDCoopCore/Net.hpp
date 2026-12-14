// Message transport between the host and the other players: ENet over UDP on its own thread.
// Three lanes: reliable (ordered, never lost), unreliable (may be lost, any order), latest (per key only the newest
// value counts: sequenced, older ones are dropped by ENet and collapsed by key when read).
// Thread model: the network thread owns ENet; callers (Lua, any thread) only touch the locked queues.
#pragma once

#include <atomic>
#include <cstdint>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

struct _ENetHost;
struct _ENetPeer;

namespace PDCoop
{
    enum class Lane : uint8_t
    {
        Reliable = 0,
        Unreliable = 1,
        Latest = 2,
    };

    struct Event
    {
        enum class Kind : uint8_t { Message, Connect, Disconnect };
        Kind kind{Kind::Message};
        uint32_t peer{0};
        Lane lane{Lane::Reliable};
        std::string key;  // Latest lane only
        std::string data;
    };

    struct PeerStats
    {
        uint32_t id{0};
        uint32_t rtt_ms{0};
        double loss{0};  // fraction 0..1, ENet's own estimate
    };

    struct Stats
    {
        std::string role{"off"};
        uint64_t sent{0}, received{0}, sent_bytes{0}, received_bytes{0};
        uint64_t latest_collapsed{0};
        size_t outbox{0}, inbox{0};
        std::vector<PeerStats> peers;
    };

    class Net
    {
      public:
        static auto get() -> Net&;
        ~Net();

        // Host on a UDP port (0.0.0.0) for up to max_peers players. Returns an error text, empty on success.
        auto host(uint16_t port, uint32_t max_peers) -> std::string;
        // Connect to a host; the Connect event arrives through poll(). Returns an error text, empty on success.
        auto connect(const std::string& address, uint16_t port) -> std::string;
        // Graceful: queued reliable messages are delivered first (up to linger_ms), then the peers are told we left.
        auto close(uint32_t linger_ms = 2000) -> void;

        // peer 0 = everyone (host) / the host (client). Thread safe.
        auto send(uint32_t peer, Lane lane, std::string key, std::string data) -> bool;
        // Everything received since the last call, in arrival order; Latest messages collapsed per (peer, key).
        auto poll(size_t max_events) -> std::vector<Event>;
        auto stats() -> Stats;
        auto is_open() const -> bool { return m_running.load(); }

      private:
        Net() = default;
        auto start_thread() -> void;
        auto thread_main() -> void;
        auto peer_id(_ENetPeer* peer) -> uint32_t;

        struct Outgoing
        {
            uint32_t peer;
            Lane lane;
            std::string key;
            std::string data;
        };

        _ENetHost* m_host{nullptr};
        bool m_is_host{false};
        std::atomic<bool> m_running{false};
        std::atomic<uint32_t> m_linger_ms{0};
        std::thread m_thread;

        std::mutex m_out_mutex;
        std::vector<Outgoing> m_outbox;
        std::mutex m_in_mutex;
        std::deque<Event> m_inbox;

        // owned by the network thread
        std::unordered_map<uint32_t, _ENetPeer*> m_peers;
        uint32_t m_next_peer_id{1};

        std::mutex m_stats_mutex;
        Stats m_stats;
    };
} // namespace PDCoop
