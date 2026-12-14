#include "World.hpp"

#include <Unreal/AActor.hpp>
#include <Unreal/UClass.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/UnrealFlags.hpp>

#include <atomic>
#include <chrono>
#include <deque>
#include <mutex>

using namespace RC;
using namespace RC::Unreal;

namespace PDCoop::World
{
    namespace
    {
        std::atomic<bool> g_collect{false};
        std::mutex g_mutex;
        std::deque<Spawned> g_list;
        constexpr size_t MAX_KEPT = 200000;  // a guard: Lua stopped taking

        auto narrow(const StringType& s) -> std::string
        {
            std::string out;
            out.reserve(s.size());
            for (auto c : s) out.push_back(c < 128 ? static_cast<char>(c) : '?');
            return out;
        }
    } // namespace

    auto now_ms() -> double
    {
        using namespace std::chrono;
        static const auto start = steady_clock::now();
        return duration<double, std::milli>(steady_clock::now() - start).count();
    }

    auto note_begin_play(AActor* actor) -> void
    {
        if (!g_collect.load(std::memory_order_relaxed) || !actor) return;
        if (actor->HasAnyFlags(RF_WasLoaded)) return;
        auto* cls = actor->GetClassPrivate();
        Spawned s{narrow(actor->GetPathName()), cls ? narrow(cls->GetName()) : std::string{}, now_ms()};
        std::lock_guard lock(g_mutex);
        if (g_list.size() < MAX_KEPT) g_list.push_back(std::move(s));
    }

    auto set_collect(bool on) -> void
    {
        std::lock_guard lock(g_mutex);
        g_list.clear();
        g_collect = on;
    }

    auto collecting() -> bool { return g_collect.load(); }

    auto take(double min_age_ms, size_t max_count) -> std::vector<Spawned>
    {
        std::vector<Spawned> out;
        double limit = now_ms() - min_age_ms;
        std::lock_guard lock(g_mutex);
        while (!g_list.empty() && out.size() < max_count && g_list.front().at <= limit)
        {
            out.push_back(std::move(g_list.front()));
            g_list.pop_front();
        }
        return out;
    }

    auto pending() -> size_t
    {
        std::lock_guard lock(g_mutex);
        return g_list.size();
    }
} // namespace PDCoop::World
