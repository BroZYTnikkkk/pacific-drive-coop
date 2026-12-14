// World: the host's runtime-spawned actors, collected as they begin play, for the Lua world modules (which of them
// the engine should replicate to player 2). Collecting in the BeginPlay hook replaces v1's full actor scans every
// few seconds (thousands of actors in a zone). Level actors (RF_WasLoaded) are left out: player 2 loads them itself.
#pragma once

#include <cstddef>
#include <string>
#include <vector>

namespace RC::Unreal
{
    class AActor;
}

namespace PDCoop::World
{
    struct Spawned
    {
        std::string path;   // object path, for StaticFindObject in Lua
        std::string cls;    // class name
        double at{0};       // ms (the clock of PDC.now) when it began play
    };

    auto note_begin_play(RC::Unreal::AActor* actor) -> void;  // from the BeginPlay hook, game thread
    auto set_collect(bool on) -> void;                         // also clears what was collected
    auto collecting() -> bool;
    // collected actors that began play at least min_age_ms ago, oldest first, at most max_count; removed from the list
    auto take(double min_age_ms, size_t max_count) -> std::vector<Spawned>;
    auto pending() -> size_t;
    auto now_ms() -> double;  // the clock of PDC.now
} // namespace PDCoop::World
