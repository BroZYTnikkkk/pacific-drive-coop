#include "Travel.hpp"
#include "World.hpp"

#include <DynamicOutput/DynamicOutput.hpp>
#include <Unreal/FURL.hpp>
#include <Unreal/Hooks/Hooks.hpp>
#include <Unreal/UEngine.hpp>

#include <atomic>
#include <cwctype>
#include <mutex>

using namespace RC;
using namespace RC::Unreal;

namespace PDCoop::Travel
{
    namespace
    {
        std::atomic<bool> g_listen{false};
        std::once_flag g_hooked;
        thread_local bool t_inside = false;  // our own LoadMap call with the changed URL
        std::mutex g_mutex;
        std::vector<Load> g_loads;

        auto narrow(const TCHAR* s) -> std::string
        {
            std::string out;
            if (!s) return out;
            for (; *s; ++s) out.push_back(*s < 128 ? static_cast<char>(*s) : '?');
            return out;
        }

        auto lower(std::string s) -> std::string
        {
            for (auto& c : s) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
            return s;
        }

        auto on_load_map(Hook::TCallbackIterationData<bool>& info, UEngine* engine, FWorldContext& context, FURL url,
                         UPendingNetGame* pending, FString& error) -> void
        {
            if (t_inside) return;
            Load load;
            load.map = narrow(*url.Map);
            bool has_listen = false;
            for (int32 i = 0; i < url.Op.Num(); ++i)
            {
                auto op = narrow(*url.Op[i]);
                if (lower(op) == "listen") has_listen = true;
                load.options += "?" + op;
            }
            load.pending = pending != nullptr;
            load.at = World::now_ms();
            // only local loads on the host: not a client connection, not the main menu, not already listening
            bool add = g_listen.load() && !pending && !has_listen && lower(load.map).find("mainmenu") == std::string::npos;
            load.added_listen = add;
            Output::send(STR("[PDCoopCore] LOADMAP {}{} pending={} listen={}\n"), std::wstring(load.map.begin(), load.map.end()),
                         std::wstring(load.options.begin(), load.options.end()), load.pending, add ? STR("added") : has_listen ? STR("yes") : STR("no"));
            {
                std::lock_guard lock(g_mutex);
                if (g_loads.size() < 64) g_loads.push_back(load);
            }
            if (!add) return;
            FURL changed = url;
            changed.Op.Add(FString(STR("listen")));
            t_inside = true;
            bool ok = UEngine::LoadMapInternal(engine, context, changed, pending, error);
            t_inside = false;
            info.PreventOriginalFunctionCall();
            (void)info.TrySetReturnValue(ok);
            Output::send(STR("[PDCoopCore] LOADMAP with listen -> {}\n"), ok);
        }
    } // namespace

    auto set_listen(bool on) -> void
    {
        g_listen = on;
        // installed on the first call either way (player 2 too: its map loads are logged); called from Lua, after
        // UE4SS's own LoadMap hook for Lua (RegisterLoadMapPreHook) so Lua pre-hooks run before our load
        std::call_once(g_hooked, [] {
            Hook::FCallbackOptions opts{false, false, STR("PDCoopCore"), STR("TravelListen")};
            auto id = Hook::RegisterLoadMapPreCallback(on_load_map, opts);
            Output::send(STR("[PDCoopCore] travel hook installed, id {}\n"), id);
        });
    }

    auto listening() -> bool { return g_listen.load(); }

    auto take_loads() -> std::vector<Load>
    {
        std::lock_guard lock(g_mutex);
        std::vector<Load> out;
        out.swap(g_loads);
        return out;
    }
} // namespace PDCoop::Travel
