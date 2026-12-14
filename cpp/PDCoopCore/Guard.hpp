// Guard: stops single-player Blueprint logic at the source, and finds where it comes from.
//  - block list: Blueprint functions that must not run (on player 2: its own car, world generation, ...). Checked
//    before every Blueprint function body (UE4SS ProcessLocalScriptFunction pre-hook) and skipped when listed.
//    Mode "all" skips every call; mode "local" only calls on objects whose actor is ROLE_Authority, i.e. made by
//    this machine itself (replicated copies from the host still run it); mode "proxy" only calls on objects whose
//    actor is a ROLE_SimulatedProxy, i.e. someone else's replicated actor (e.g. the host's character on player 2);
//    mode "remote" only calls on objects whose actor another player controls (its controller's player is a net
//    connection: player 2's character on the host).
//    For an object outside any actor (the game's managers) the role is that of the first actor up the call stack.
//  - tracer: logs the Blueprint call stack when an actor whose class name contains a pattern begins play, and
//    every call of functions whose name contains a pattern (first 30 per function), to find who spawns what.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

namespace PDCoop::Guard
{
    struct BlockInfo
    {
        std::string path;
        std::string mode;
        uint64_t hits{0};
        uint64_t passed{0};  // "local" mode: calls let through (replicated objects)
    };

    auto install() -> void;  // once, from on_unreal_init

    // path: /Game/Foo/BP_Bar.BP_Bar_C:SpawnCar or BP_Bar_C:SpawnCar (matched by class and function name, also before
    // the class is loaded). Returns an error text, empty on success.
    auto block(const std::string& path, const std::string& mode) -> std::string;
    auto unblock(const std::string& path) -> bool;
    auto clear_blocks() -> void;
    auto blocks() -> std::vector<BlockInfo>;

    auto trace_spawns(const std::string& class_pattern) -> void;  // "" clears
    auto trace_calls(const std::string& function_pattern) -> void;  // "" clears
} // namespace PDCoop::Guard
