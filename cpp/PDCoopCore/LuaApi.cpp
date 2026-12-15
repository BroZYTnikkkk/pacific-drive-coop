// Global table PDC for our Lua mods (names starting with "PDCoop"):
//   PDC.host(port [, maxPeers=3])          -> true | nil, err
//   PDC.connect(address, port)             -> true | nil, err   (the "connect" event comes through poll)
//   PDC.close([lingerMs=2000])              sends what is queued first (blocks up to lingerMs), then disconnects
//   PDC.send(peer, lane, data [, key])     -> bool   peer 0 = everyone / the host; lane "r" | "u" | "l"
//   PDC.poll([max=4096])                   -> { {t="msg", peer=, lane=, data=, key=} | {t="connect"|"disconnect", peer=} ... }
//   PDC.stats()                            -> { role=, sent=, received=, sentBytes=, receivedBytes=, latestCollapsed=,
//                                               outbox=, inbox=, peers={ {id=, rtt=, loss=} } }
//   PDC.now()                              -> milliseconds (monotonic, float)
//   PDC.log(text)                          -> writes "[PDCoopCore] text" to the UE4SS log
// Guard (Guard.cpp): stop single-player Blueprint functions at the source, find who spawns what
//   PDC.block(functionPath [, mode="local"]) -> true | nil, err   mode "local": only on objects this machine made, "proxy": only on others' replicated actors, "remote": only on actors another player controls (host), "all"
//   PDC.unblock(functionPath) -> bool;  PDC.clearBlocks();  PDC.blocks() -> { {path=, mode=, hits=, passed=} }
//   PDC.traceSpawns(classNamePart)  log the Blueprint call stack when such an actor begins play ("" = stop all)
//   PDC.traceCalls(part)   log calls of Blueprint functions whose "OwnerClass:Function" contains part ("" = stop all)
// World (World.cpp): the actors this game spawns at runtime, as they begin play (host: what to replicate)
//   PDC.worldCollect(on)  start / stop collecting (clears);  PDC.worldPending() -> count
//   PDC.worldTake(minAgeMs [, max=500]) -> { {path=, cls=, at=} }  those at least minAgeMs old, oldest first, removed
// Steam bridge (Steam.cpp): the UE connection and the channel over Steam (or the mock on one PC)
//   PDC.steamStart(transport, options) -> true | nil, err   transport "steam" | "mock"
//   PDC.steamHost(uePort, chanPort) / PDC.steamJoin(target)  -> true | nil, err   target "auto" | lobby id | Steam id
//   PDC.steamTick()  every frame (game thread);  PDC.steamStop();  PDC.steamInvite() -> bool
//   PDC.steamStatus() -> { transport=, state=, error=, me=, name=, app=, lobby=, host=, localUe=, localChan=, sent=,
//                          received=, sentBytes=, receivedBytes=, dropped=, peers={ {id=, name=, sent=, received=, heardAgo=} } }
//     (Steam ids as decimal strings)
//   PDC.steamLog() -> { lines }
//   PDC.steamInviteFriend(steamId) -> bool;  PDC.steamOverlay() -> bool
//   PDC.steamInvites() -> { {lobby=, from=, name=} }   invites this player accepted (Steam ids as strings)
//   PDC.steamLaunchLobby() -> lobby id string ("" when Steam did not start the game for an invite)
// The functions never raise Lua errors (no longjmp across C++ frames): bad arguments give nil, err.
#include "LuaApi.hpp"
#include "World.hpp"
#include "Travel.hpp"
#include "Guard.hpp"
#include "Net.hpp"
#include "Steam.hpp"

#include <DynamicOutput/DynamicOutput.hpp>
#include <lua.hpp>

#include <chrono>
#include <string>

namespace PDCoop
{
    namespace
    {
        auto arg_string(lua_State* L, int index, std::string& out) -> bool
        {
            if (lua_type(L, index) != LUA_TSTRING) return false;
            size_t len = 0;
            const char* s = lua_tolstring(L, index, &len);
            out.assign(s, len);
            return true;
        }

        auto arg_int(lua_State* L, int index, lua_Integer fallback, bool required, lua_Integer& out) -> bool
        {
            if (lua_isnoneornil(L, index))
            {
                out = fallback;
                return !required;
            }
            int ok = 0;
            out = lua_tointegerx(L, index, &ok);
            return ok != 0;
        }

        auto fail(lua_State* L, const std::string& error) -> int
        {
            lua_pushnil(L);
            lua_pushlstring(L, error.data(), error.size());
            return 2;
        }

        auto set_string(lua_State* L, const char* field, const std::string& value) -> void
        {
            lua_pushlstring(L, value.data(), value.size());
            lua_setfield(L, -2, field);
        }

        auto set_number(lua_State* L, const char* field, double value) -> void
        {
            lua_pushnumber(L, value);
            lua_setfield(L, -2, field);
        }

        auto set_int(lua_State* L, const char* field, lua_Integer value) -> void
        {
            lua_pushinteger(L, value);
            lua_setfield(L, -2, field);
        }

        int l_host(lua_State* L)
        {
            lua_Integer port = 0, max_peers = 0;
            if (!arg_int(L, 1, 0, true, port) || port <= 0 || port > 65535) return fail(L, "PDC.host(port [, maxPeers])");
            if (!arg_int(L, 2, 3, false, max_peers) || max_peers < 1 || max_peers > 32) return fail(L, "maxPeers 1..32");
            auto error = Net::get().host(static_cast<uint16_t>(port), static_cast<uint32_t>(max_peers));
            if (!error.empty()) return fail(L, error);
            lua_pushboolean(L, 1);
            return 1;
        }

        int l_connect(lua_State* L)
        {
            std::string address;
            lua_Integer port = 0;
            if (!arg_string(L, 1, address) || !arg_int(L, 2, 0, true, port) || port <= 0 || port > 65535)
                return fail(L, "PDC.connect(address, port)");
            auto error = Net::get().connect(address, static_cast<uint16_t>(port));
            if (!error.empty()) return fail(L, error);
            lua_pushboolean(L, 1);
            return 1;
        }

        int l_close(lua_State* L)
        {
            lua_Integer linger = 0;
            if (!arg_int(L, 1, 2000, false, linger) || linger < 0 || linger > 60000) linger = 2000;
            Net::get().close(static_cast<uint32_t>(linger));
            return 0;
        }

        int l_send(lua_State* L)
        {
            lua_Integer peer = 0;
            std::string lane_text, data, key;
            if (!arg_int(L, 1, 0, true, peer) || peer < 0 || !arg_string(L, 2, lane_text) || !arg_string(L, 3, data))
                return fail(L, "PDC.send(peer, lane, data [, key])");
            Lane lane;
            if (lane_text == "r") lane = Lane::Reliable;
            else if (lane_text == "u") lane = Lane::Unreliable;
            else if (lane_text == "l") lane = Lane::Latest;
            else return fail(L, "lane must be \"r\", \"u\" or \"l\"");
            if (lane == Lane::Latest && !arg_string(L, 4, key)) return fail(L, "the latest lane needs a key");
            lua_pushboolean(L, Net::get().send(static_cast<uint32_t>(peer), lane, std::move(key), std::move(data)) ? 1 : 0);
            return 1;
        }

        int l_poll(lua_State* L)
        {
            lua_Integer max_events = 0;
            if (!arg_int(L, 1, 4096, false, max_events) || max_events < 1) max_events = 4096;
            auto events = Net::get().poll(static_cast<size_t>(max_events));
            lua_createtable(L, static_cast<int>(events.size()), 0);
            lua_Integer i = 0;
            for (auto& e : events)
            {
                lua_createtable(L, 0, 5);
                set_int(L, "peer", e.peer);
                switch (e.kind)
                {
                case Event::Kind::Connect:
                    set_string(L, "t", "connect");
                    break;
                case Event::Kind::Disconnect:
                    set_string(L, "t", "disconnect");
                    break;
                case Event::Kind::Message:
                    set_string(L, "t", "msg");
                    set_string(L, "lane", e.lane == Lane::Reliable ? "r" : e.lane == Lane::Unreliable ? "u" : "l");
                    set_string(L, "data", e.data);
                    if (e.lane == Lane::Latest) set_string(L, "key", e.key);
                    break;
                }
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }

        int l_stats(lua_State* L)
        {
            auto s = Net::get().stats();
            lua_createtable(L, 0, 10);
            set_string(L, "role", s.role);
            set_int(L, "sent", static_cast<lua_Integer>(s.sent));
            set_int(L, "received", static_cast<lua_Integer>(s.received));
            set_int(L, "sentBytes", static_cast<lua_Integer>(s.sent_bytes));
            set_int(L, "receivedBytes", static_cast<lua_Integer>(s.received_bytes));
            set_int(L, "latestCollapsed", static_cast<lua_Integer>(s.latest_collapsed));
            set_int(L, "outbox", static_cast<lua_Integer>(s.outbox));
            set_int(L, "inbox", static_cast<lua_Integer>(s.inbox));
            lua_createtable(L, static_cast<int>(s.peers.size()), 0);
            lua_Integer i = 0;
            for (auto& p : s.peers)
            {
                lua_createtable(L, 0, 3);
                set_int(L, "id", p.id);
                set_int(L, "rtt", p.rtt_ms);
                set_number(L, "loss", p.loss);
                lua_rawseti(L, -2, ++i);
            }
            lua_setfield(L, -2, "peers");
            return 1;
        }

        int l_now(lua_State* L)
        {
            lua_pushnumber(L, World::now_ms());
            return 1;
        }

        // PDC.worldCollect(on): collect the actors this game spawns at runtime as they begin play (host); clears
        int l_world_collect(lua_State* L)
        {
            World::set_collect(lua_toboolean(L, 1) != 0);
            return 0;
        }

        // PDC.worldTake(minAgeMs, max) -> { {path=, cls=, at=}, ... }: collected actors at least minAgeMs old
        int l_world_take(lua_State* L)
        {
            lua_Integer min_age = 0, max_count = 0;
            if (!arg_int(L, 1, 0, false, min_age) || !arg_int(L, 2, 500, false, max_count))
                return fail(L, "PDC.worldTake(minAgeMs, max)");
            auto list = World::take(static_cast<double>(min_age), static_cast<size_t>(max_count > 0 ? max_count : 500));
            lua_createtable(L, static_cast<int>(list.size()), 0);
            lua_Integer i = 0;
            for (auto& e : list)
            {
                lua_createtable(L, 0, 3);
                set_string(L, "path", e.path);
                set_string(L, "cls", e.cls);
                set_number(L, "at", e.at);
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }

        int l_world_pending(lua_State* L)
        {
            lua_pushinteger(L, static_cast<lua_Integer>(World::pending()));
            return 1;
        }

        int l_log(lua_State* L)
        {
            std::string text;
            if (!arg_string(L, 1, text)) return 0;
            std::wstring wide(text.begin(), text.end());
            RC::Output::send(STR("[PDCoopCore] {}\n"), wide);
            return 0;
        }
        int l_block(lua_State* L)
        {
            std::string path, mode = "local";
            if (!arg_string(L, 1, path)) return fail(L, "PDC.block(functionPath [, mode])");
            if (!lua_isnoneornil(L, 2) && !arg_string(L, 2, mode)) return fail(L, "mode must be a string");
            auto error = Guard::block(path, mode);
            if (!error.empty()) return fail(L, error);
            lua_pushboolean(L, 1);
            return 1;
        }

        int l_unblock(lua_State* L)
        {
            std::string path;
            if (!arg_string(L, 1, path)) return fail(L, "PDC.unblock(functionPath)");
            lua_pushboolean(L, Guard::unblock(path) ? 1 : 0);
            return 1;
        }

        int l_clear_blocks(lua_State*)
        {
            Guard::clear_blocks();
            return 0;
        }

        int l_blocks(lua_State* L)
        {
            auto list = Guard::blocks();
            lua_createtable(L, static_cast<int>(list.size()), 0);
            lua_Integer i = 0;
            for (auto& b : list)
            {
                lua_createtable(L, 0, 4);
                set_string(L, "path", b.path);
                set_string(L, "mode", b.mode);
                set_int(L, "hits", static_cast<lua_Integer>(b.hits));
                set_int(L, "passed", static_cast<lua_Integer>(b.passed));
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }

        int l_trace_spawns(lua_State* L)
        {
            std::string pattern;
            if (!arg_string(L, 1, pattern)) return fail(L, "PDC.traceSpawns(classNamePart)");
            Guard::trace_spawns(pattern);
            lua_pushboolean(L, 1);
            return 1;
        }

        int l_trace_calls(lua_State* L)
        {
            std::string pattern;
            if (!arg_string(L, 1, pattern)) return fail(L, "PDC.traceCalls(functionNamePart)");
            Guard::trace_calls(pattern);
            lua_pushboolean(L, 1);
            return 1;
        }

        // PDC.travelListen(on): host: every map load the game makes by itself gets "listen" (Travel.cpp); also
        // installs the LoadMap hook that logs map loads (call it on player 2 with false)
        int l_travel_listen(lua_State* L)
        {
            Travel::set_listen(lua_toboolean(L, 1) != 0);
            return 0;
        }

        // PDC.travelLoads() -> { {map=, options=, pending=, listen=, at=}, ... }: map loads since the last call
        int l_travel_loads(lua_State* L)
        {
            auto list = Travel::take_loads();
            lua_createtable(L, static_cast<int>(list.size()), 0);
            lua_Integer i = 0;
            for (auto& e : list)
            {
                lua_createtable(L, 0, 5);
                set_string(L, "map", e.map);
                set_string(L, "options", e.options);
                lua_pushboolean(L, e.pending ? 1 : 0);
                lua_setfield(L, -2, "pending");
                lua_pushboolean(L, e.added_listen ? 1 : 0);
                lua_setfield(L, -2, "listen");
                set_number(L, "at", e.at);
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }
        int l_steam_start(lua_State* L)
        {
            std::string transport, options;
            if (!arg_string(L, 1, transport)) return fail(L, "PDC.steamStart(transport, options)");
            arg_string(L, 2, options);
            auto err = Steam::start(transport, options);
            if (!err.empty()) return fail(L, err);
            lua_pushboolean(L, 1);
            return 1;
        }
        int l_steam_host(lua_State* L)
        {
            lua_Integer ue = 0, chan = 0;
            if (!arg_int(L, 1, 0, true, ue) || !arg_int(L, 2, 0, true, chan)) return fail(L, "PDC.steamHost(uePort, chanPort)");
            auto err = Steam::host(static_cast<uint16_t>(ue), static_cast<uint16_t>(chan));
            if (!err.empty()) return fail(L, err);
            lua_pushboolean(L, 1);
            return 1;
        }
        int l_steam_join(lua_State* L)
        {
            std::string target;
            arg_string(L, 1, target);
            auto err = Steam::join(target);
            if (!err.empty()) return fail(L, err);
            lua_pushboolean(L, 1);
            return 1;
        }
        int l_steam_tick(lua_State*)
        {
            Steam::tick();
            return 0;
        }
        int l_steam_stop(lua_State*)
        {
            Steam::stop();
            return 0;
        }
        int l_steam_invite(lua_State* L)
        {
            lua_pushboolean(L, Steam::invite() ? 1 : 0);
            return 1;
        }
        int l_steam_status(lua_State* L)
        {
            auto s = Steam::status();
            lua_createtable(L, 0, 18);
            set_string(L, "transport", s.transport);
            set_string(L, "state", s.state);
            set_string(L, "error", s.error);
            set_string(L, "me", std::to_string(s.me));
            set_string(L, "name", s.name);
            set_number(L, "app", s.app);
            set_string(L, "lobby", std::to_string(s.lobby));
            set_string(L, "host", std::to_string(s.host));
            set_number(L, "localUe", s.local_ue);
            set_number(L, "localChan", s.local_chan);
            set_number(L, "sent", static_cast<double>(s.sent));
            set_number(L, "received", static_cast<double>(s.received));
            set_number(L, "sentBytes", static_cast<double>(s.sent_bytes));
            set_number(L, "receivedBytes", static_cast<double>(s.received_bytes));
            set_number(L, "dropped", static_cast<double>(s.dropped));
            lua_createtable(L, static_cast<int>(s.peers.size()), 0);
            lua_Integer i = 0;
            for (auto& p : s.peers)
            {
                lua_createtable(L, 0, 5);
                set_string(L, "id", std::to_string(p.id));
                set_string(L, "name", p.name);
                set_number(L, "sent", static_cast<double>(p.sent));
                set_number(L, "received", static_cast<double>(p.received));
                set_number(L, "heardAgo", p.heard_ms_ago);
                lua_rawseti(L, -2, ++i);
            }
            lua_setfield(L, -2, "peers");
            return 1;
        }
        int l_steam_invite_friend(lua_State* L)
        {
            std::string id;
            if (!arg_string(L, 1, id)) return fail(L, "PDC.steamInviteFriend(steamId)");
            lua_pushboolean(L, Steam::invite_friend(std::strtoull(id.c_str(), nullptr, 10)) ? 1 : 0);
            return 1;
        }
        int l_steam_overlay(lua_State* L)
        {
            lua_pushboolean(L, Steam::overlay() ? 1 : 0);
            return 1;
        }
        int l_steam_invites(lua_State* L)
        {
            auto list = Steam::take_invites();
            lua_createtable(L, static_cast<int>(list.size()), 0);
            lua_Integer i = 0;
            for (auto& [lobby, from] : list)
            {
                lua_createtable(L, 0, 3);
                set_string(L, "lobby", std::to_string(lobby));
                set_string(L, "from", std::to_string(from));
                set_string(L, "name", Steam::name_of(from));
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }
        int l_steam_launch_lobby(lua_State* L)
        {
            uint64_t lobby = Steam::launch_lobby();
            std::string s = lobby ? std::to_string(lobby) : "";
            lua_pushlstring(L, s.data(), s.size());
            return 1;
        }
        int l_steam_log(lua_State* L)
        {
            auto lines = Steam::take_log();
            lua_createtable(L, static_cast<int>(lines.size()), 0);
            lua_Integer i = 0;
            for (auto& line : lines)
            {
                lua_pushlstring(L, line.data(), line.size());
                lua_rawseti(L, -2, ++i);
            }
            return 1;
        }
    } // namespace

    auto register_lua_api(lua_State* L) -> void
    {
        if (!L) return;
        static const luaL_Reg functions[] = {
                {"host", l_host},
                {"connect", l_connect},
                {"close", l_close},
                {"send", l_send},
                {"poll", l_poll},
                {"stats", l_stats},
                {"now", l_now},
                {"log", l_log},
                {"block", l_block},
                {"unblock", l_unblock},
                {"clearBlocks", l_clear_blocks},
                {"blocks", l_blocks},
                {"traceSpawns", l_trace_spawns},
                {"traceCalls", l_trace_calls},
                {"worldCollect", l_world_collect},
                {"worldTake", l_world_take},
                {"worldPending", l_world_pending},
                {"travelListen", l_travel_listen},
                {"travelLoads", l_travel_loads},
                {"steamStart", l_steam_start},
                {"steamHost", l_steam_host},
                {"steamJoin", l_steam_join},
                {"steamTick", l_steam_tick},
                {"steamStop", l_steam_stop},
                {"steamInvite", l_steam_invite},
                {"steamStatus", l_steam_status},
                {"steamLog", l_steam_log},
                {"steamInviteFriend", l_steam_invite_friend},
                {"steamOverlay", l_steam_overlay},
                {"steamInvites", l_steam_invites},
                {"steamLaunchLobby", l_steam_launch_lobby},
                {nullptr, nullptr},
        };
        lua_createtable(L, 0, 28);
        for (const auto* f = functions; f->name; ++f)
        {
            lua_pushcfunction(L, f->func);
            lua_setfield(L, -2, f->name);
        }
        lua_pushstring(L, "0.2");
        lua_setfield(L, -2, "version");
        lua_setglobal(L, "PDC");
    }
} // namespace PDCoop
