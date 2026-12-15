// Steam bridge: the game's own UDP traffic (the UE connection and our ENet channel) carried over Steam, so player 2
// joins through Valve's relay by Steam friends / lobby: no IP, no port, no VPN. The game has no Steam net driver
// (only IpNetDriver), so the bridge is a UDP proxy:
//   host:   per remote player two local UDP sockets "connected" to the host's own UE port and channel port; what the
//           player sends on Steam channel 0 (UE) / 1 (channel) goes out of them, what the game answers goes back.
//           The game sees every remote player as a 127.0.0.1 client.
//   client: two local UDP sockets on 127.0.0.1; the game connects to them ("open 127.0.0.1:<ue>", ENet to
//           <chan>); everything goes to the host's Steam id.
//   channel 2: keep-alive (1 s) and hello, reliable.
// Steam: the game's own Steam session and steam_api64 (flat API, loaded from the game's process, no SDK headers, no
// callbacks: call results and session requests are polled). Mock: the same calls between copies on one PC (one
// Steam account cannot talk to itself): ids 900000000 + slot, datagrams over localhost UDP, lobbies as files in a
// shared folder; like Steam it holds a stranger's messages until accepted.
// Thread model: lobby / friends work runs on the game thread (tick, from Lua); the forwarding runs on its own thread.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace PDCoop::Steam
{
    struct PeerInfo
    {
        uint64_t id{0};
        std::string name;
        uint64_t sent{0}, received{0};
        double heard_ms_ago{0};
    };

    struct Status
    {
        std::string transport{"off"};  // off | steam | mock
        std::string state{"off"};      // off | waiting | ready | hosting | joining | joined | error
        std::string error;
        uint64_t me{0}, lobby{0}, host{0};
        uint32_t app{0};
        std::string name;
        uint16_t local_ue{0}, local_chan{0};
        uint64_t sent{0}, received{0}, sent_bytes{0}, received_bytes{0}, dropped{0};
        std::vector<PeerInfo> peers;
    };

    // transport "steam" | "mock"; options for mock: "slot=1 port=47001 host=127.0.0.1:47001 dir=C:\..." (host = the
    // host's mock address, client only). Returns an error text, empty on success. Steam may come up later
    // (state "waiting" until the game's Steam session exists).
    auto start(const std::string& transport, const std::string& options) -> std::string;
    // host: make a friends-only lobby and forward to the game's own ports
    auto host(uint16_t ue_port, uint16_t chan_port) -> std::string;
    // client: "auto" (the first friend hosting a co-op lobby), "invite" (wait for one), a lobby id or the host's Steam
    // id; again with another target: leaves the lobby it is in
    auto join(const std::string& target) -> std::string;
    auto tick() -> void;  // game thread, every frame
    auto stop() -> void;
    auto status() -> Status;
    // open Steam's invite dialog for the lobby (host); false when there is none
    auto invite() -> bool;
    // host: invite one friend to the lobby (also how the mock's invites work)
    auto invite_friend(uint64_t friend_id) -> bool;
    auto overlay() -> bool;  // the Steam overlay is on in this game (its invite dialog can open)
    // invites this player accepted (Steam: "accept" on an invite or "Join game" in the friends list) since the
    // last call: (lobby, from)
    auto take_invites() -> std::vector<std::pair<uint64_t, uint64_t>>;
    auto name_of(uint64_t id) -> std::string;
    // the lobby on the command line when Steam started the game for an accepted invite ("+connect_lobby <id>"), 0
    auto launch_lobby() -> uint64_t;
    // the bridge's log lines since the last call (Lua writes them to the UE4SS log)
    auto take_log() -> std::vector<std::string>;
} // namespace PDCoop::Steam
