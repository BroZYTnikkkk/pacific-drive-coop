// Travel: the host stays a listen server when the game changes maps by itself.
// The game travels natively (garage -> zone through the route, zone -> zone, team death -> garage): UEngine::LoadMap
// with a URL that has no "listen", so the host's world came up standalone and player 2 was left behind (v1 re-hosted
// with "servertravel <map>?listen": the zone loaded twice). Here a LoadMap pre-hook adds "listen" to the URL of every
// local map load on the host (not the main menu) and loads it with that URL instead.
#pragma once

#include <string>
#include <vector>

namespace PDCoop::Travel
{
    auto set_listen(bool on) -> void;  // host: on; installs the LoadMap hook the first time
    auto listening() -> bool;

    struct Load
    {
        std::string map;      // URL map, e.g. /Game/Maps/RunProto/RB_Garage
        std::string options;  // URL options joined with '?'
        bool pending{false};  // a client connection load (UPendingNetGame)
        bool added_listen{false};
        double at{0};         // PDC.now clock
    };
    auto take_loads() -> std::vector<Load>;  // map loads seen since the last call (logged for Lua)
} // namespace PDCoop::Travel
