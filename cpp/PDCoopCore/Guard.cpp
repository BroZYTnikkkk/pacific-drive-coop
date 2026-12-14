#include "Guard.hpp"
#include "World.hpp"

#include <DynamicOutput/DynamicOutput.hpp>
#include <Unreal/AActor.hpp>
#include <Unreal/FFrame.hpp>
#include <Unreal/Hooks/Hooks.hpp>
#include <Unreal/UClass.hpp>
#include <Unreal/UFunction.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectGlobals.hpp>

#include <Unreal/NameTypes.hpp>

#include <atomic>
#include <memory>
#include <mutex>
#include <shared_mutex>
#include <unordered_map>

using namespace RC;
using namespace RC::Unreal;

namespace PDCoop::Guard
{
    namespace
    {
        constexpr int ROLE_SimulatedProxy = 1;
        constexpr int ROLE_Authority = 3;

        auto widen(const std::string& s) -> std::wstring { return std::wstring(s.begin(), s.end()); }

        // Blocks are kept by name (function FName + owning class name), not by UFunction pointer: Blueprint classes
        // load with their map, and the functions to block often run during that load (BeginPlay), before Lua could
        // look them up.
        constexpr int k_remote = 100;

        struct Entry
        {
            std::string path;
            std::string mode;
            std::wstring class_name;
            int only_role{-1};  // -1: every call; else only calls on objects whose actor has this role (k_remote: whose
                                // actor another player controls, on the host)
            std::atomic<uint64_t> hits{0};
            std::atomic<uint64_t> passed{0};
        };

        std::shared_mutex g_mutex;
        std::vector<std::unique_ptr<Entry>> g_entries;
        std::unordered_map<uint32_t, std::vector<Entry*>> g_by_function_name;  // FName comparison index -> entries
        std::atomic<size_t> g_block_count{0};

        auto rebuild_index() -> void  // g_mutex held exclusively
        {
            g_by_function_name.clear();
            for (auto& e : g_entries)
            {
                auto colon = e->path.rfind(':');
                std::wstring fn_name = widen(e->path.substr(colon + 1));
                FName name(fn_name.c_str(), FNAME_Add);
                g_by_function_name[name.GetComparisonIndex().ToUnstableInt()].push_back(e.get());
            }
            g_block_count = g_entries.size();
        }

        std::mutex g_trace_mutex;
        std::vector<std::wstring> g_spawn_patterns;
        std::vector<std::wstring> g_call_patterns;
        std::unordered_map<UFunction*, int> g_call_counts;
        std::unordered_map<UFunction*, bool> g_call_match;
        std::atomic<bool> g_tracing_spawns{false};
        std::atomic<bool> g_tracing_calls{false};

        // the innermost Blueprint frame being executed on this thread (game thread), for call stacks
        thread_local FFrame* t_top = nullptr;
        thread_local std::vector<FFrame*> t_saved;

        auto narrow(const StringType& s) -> std::string
        {
            std::string out;
            out.reserve(s.size());
            for (auto c : s) out.push_back(c < 128 ? static_cast<char>(c) : '?');
            return out;
        }

        auto actor_role(UObject* object) -> int
        {
            if (!object) return -1;
            UObject* actor = object->IsA<AActor>() ? object : object->GetTypedOuter<AActor>();
            if (!actor) return -1;
            auto* role = actor->GetValuePtrByPropertyNameInChain<uint8_t>(STR("Role"));
            return role ? *role : -1;
        }

        // the actor an object belongs to (itself, or its outer actor)
        auto actor_of(UObject* object) -> UObject*
        {
            if (!object) return nullptr;
            return object->IsA<AActor>() ? object : object->GetTypedOuter<AActor>();
        }

        // true when another player controls the actor: a pawn whose controller's player is a net connection, not a
        // local player (on the host: player 2's character; RemoteRole does not tell, it is AutonomousProxy for the
        // host's own character too on a listen server)
        auto remote_controlled(UObject* actor) -> bool
        {
            if (!actor) return false;
            auto** controller = actor->GetValuePtrByPropertyNameInChain<UObject*>(STR("Controller"));
            if (!controller || !*controller) return false;
            auto** player = (*controller)->GetValuePtrByPropertyNameInChain<UObject*>(STR("Player"));
            if (!player || !*player) return false;
            auto cls = (*player)->GetClassPrivate();
            for (auto* c = cls; c; c = c->GetSuperClass())
                if (c->GetName() == STR("NetConnection")) return true;
            return false;
        }

        // for a block decision in mode "remote": the object's actor, or for objects outside any actor (the game's
        // managers) the first actor up the Blueprint call stack (the character calling the manager)
        auto deciding_remote(UObject* context, FFrame& stack) -> bool
        {
            UObject* actor = actor_of(context);
            for (auto* f = stack.PreviousFrame(); !actor && f; f = f->PreviousFrame()) actor = actor_of(f->Object());
            return remote_controlled(actor);
        }

        // Role for a block decision: the object's own actor; for objects outside any actor (the game's managers live
        // in the GameInstance) the first actor up the Blueprint call stack, i.e. who is calling.
        auto deciding_role(UObject* context, FFrame& stack) -> int
        {
            int role = actor_role(context);
            for (auto* f = stack.PreviousFrame(); role < 0 && f; f = f->PreviousFrame()) role = actor_role(f->Object());
            return role;
        }

        auto call_stack(FFrame* frame) -> std::wstring
        {
            std::wstring out;
            int depth = 0;
            for (auto* f = frame; f && depth < 24; f = f->PreviousFrame(), ++depth)
            {
                auto* fn = f->Node();
                if (!fn) continue;
                if (!out.empty()) out += L" <- ";
                out += fn->GetName();
                if (auto* obj = f->Object()) out += L"@" + obj->GetName();
            }
            return out.empty() ? L"(no Blueprint frame: native / level start)" : out;
        }

        auto matches(const std::wstring& text, const std::vector<std::wstring>& patterns) -> bool
        {
            for (auto& p : patterns)
                if (text.find(p) != std::wstring::npos) return true;
            return false;
        }

        auto on_script_pre(Hook::TCallbackIterationData<void>& data, UObject* context, FFrame& stack, void*) -> void
        {
            t_saved.push_back(t_top);
            t_top = &stack;
            auto* fn = stack.Node();
            if (!fn) return;

            if (g_block_count.load(std::memory_order_relaxed) != 0)
            {
                bool skip = false;
                std::wstring note;
                {
                    std::shared_lock lock(g_mutex);
                    auto it = g_by_function_name.find(fn->GetFName().GetComparisonIndex().ToUnstableInt());
                    if (it != g_by_function_name.end())
                    {
                        auto* outer = fn->GetOuterPrivate();
                        auto owner = outer ? outer->GetName() : StringType{};
                        for (auto* e : it->second)
                        {
                            if (e->class_name != owner) continue;
                            bool hit = e->only_role == k_remote ? deciding_remote(context, stack)
                                                                : e->only_role < 0 || deciding_role(context, stack) == e->only_role;
                            if (hit)
                            {
                                skip = true;
                                if (++e->hits <= 5) note = widen(e->path);
                            }
                            else
                            {
                                ++e->passed;
                            }
                            break;
                        }
                    }
                }
                if (skip)
                {
                    data.PreventOriginalFunctionCall();
                    if (!note.empty())
                        Output::send(STR("[PDCoopCore] BLOCKED {} on {}\n"), note, context ? context->GetFullName() : STR("null"));
                }
            }

            if (g_tracing_calls.load(std::memory_order_relaxed))
            {
                std::lock_guard lock(g_trace_mutex);
                // patterns match "OwnerClass:Function" (e.g. "BP_CarManager_C:" = every function of that class);
                // the answer is cached per function
                auto cached = g_call_match.find(fn);
                if (cached == g_call_match.end())
                {
                    auto* outer = fn->GetOuterPrivate();
                    auto key = (outer ? outer->GetName() : StringType{}) + STR(":") + fn->GetName();
                    cached = g_call_match.emplace(fn, matches(key, g_call_patterns)).first;
                }
                if (cached->second && ++g_call_counts[fn] <= 30)
                {
                    Output::send(STR("[PDCoopCore] CALL {} on {} role={} stack: {}\n"), fn->GetFullName(),
                                 context ? context->GetFullName() : STR("null"), actor_role(context),
                                 call_stack(stack.PreviousFrame()));
                }
            }
        }

        auto on_script_post(Hook::TCallbackIterationData<void>&, UObject*, FFrame& stack, void*) -> void
        {
            // unwind to the frame that ended (tolerates a missed post call)
            while (!t_saved.empty())
            {
                bool was_this = t_top == &stack;
                t_top = t_saved.back();
                t_saved.pop_back();
                if (was_this) break;
            }
        }

        auto on_begin_play(Hook::TCallbackIterationData<void>&, AActor* actor) -> void
        {
            if (!actor) return;
            World::note_begin_play(actor);
            if (!g_tracing_spawns.load(std::memory_order_relaxed)) return;
            auto* cls = actor->GetClassPrivate();
            if (!cls) return;
            auto class_name = cls->GetName();
            {
                std::lock_guard lock(g_trace_mutex);
                if (!matches(class_name, g_spawn_patterns)) return;
            }
            Output::send(STR("[PDCoopCore] SPAWN {} role={} stack: {}\n"), actor->GetFullName(), actor_role(actor), call_stack(t_top));
        }
    } // namespace

    auto install() -> void
    {
        static bool done = false;
        if (done) return;
        done = true;
        Hook::FCallbackOptions pre{false, false, STR("PDCoopCore"), STR("GuardScriptPre")};
        Hook::FCallbackOptions post{false, false, STR("PDCoopCore"), STR("GuardScriptPost")};
        Hook::FCallbackOptions begin{false, true, STR("PDCoopCore"), STR("GuardBeginPlay")};
        // UE 4.22+: every Blueprint function body runs through ProcessLocalScriptFunction
        Hook::RegisterProcessLocalScriptFunctionPreCallback(on_script_pre, pre);
        Hook::RegisterProcessLocalScriptFunctionPostCallback(on_script_post, post);
        Hook::RegisterBeginPlayPreCallback(on_begin_play, begin);
        Output::send(STR("[PDCoopCore] guard installed\n"));
    }

    auto block(const std::string& path, const std::string& mode) -> std::string
    {
        if (mode != "all" && mode != "local" && mode != "proxy" && mode != "remote")
            return "mode must be \"all\", \"local\", \"proxy\" or \"remote\"";
        // "/Game/Path/BP_Foo.BP_Foo_C:Function" or "BP_Foo_C:Function"
        auto colon = path.rfind(':');
        if (colon == std::string::npos || colon + 1 >= path.size()) return "expected <class>:<function>: " + path;
        auto dot = path.rfind('.', colon);
        auto slash = path.rfind('/', colon);
        size_t start = 0;
        if (dot != std::string::npos) start = dot + 1;
        else if (slash != std::string::npos) start = slash + 1;
        auto class_name = path.substr(start, colon - start);
        if (class_name.empty()) return "no class name in " + path;
        {
            std::unique_lock lock(g_mutex);
            Entry* e = nullptr;
            for (auto& x : g_entries)
                if (x->path == path) e = x.get();
            if (!e)
            {
                g_entries.push_back(std::make_unique<Entry>());
                e = g_entries.back().get();
            }
            e->path = path;
            e->mode = mode;
            e->class_name = widen(class_name);
            e->only_role = mode == "local" ? ROLE_Authority : mode == "proxy" ? ROLE_SimulatedProxy : mode == "remote" ? k_remote : -1;
            rebuild_index();
        }
        Output::send(STR("[PDCoopCore] block {} ({})\n"), widen(path), widen(mode));
        return {};
    }

    auto unblock(const std::string& path) -> bool
    {
        std::unique_lock lock(g_mutex);
        for (auto it = g_entries.begin(); it != g_entries.end(); ++it)
        {
            if ((*it)->path == path)
            {
                g_entries.erase(it);
                rebuild_index();
                return true;
            }
        }
        return false;
    }

    auto clear_blocks() -> void
    {
        std::unique_lock lock(g_mutex);
        g_entries.clear();
        rebuild_index();
    }

    auto blocks() -> std::vector<BlockInfo>
    {
        std::shared_lock lock(g_mutex);
        std::vector<BlockInfo> out;
        for (auto& e : g_entries) out.push_back(BlockInfo{e->path, e->mode, e->hits.load(), e->passed.load()});
        return out;
    }

    auto trace_spawns(const std::string& class_pattern) -> void
    {
        std::lock_guard lock(g_trace_mutex);
        if (class_pattern.empty()) g_spawn_patterns.clear();
        else g_spawn_patterns.push_back(widen(class_pattern));
        g_tracing_spawns = !g_spawn_patterns.empty();
    }

    auto trace_calls(const std::string& function_pattern) -> void
    {
        std::lock_guard lock(g_trace_mutex);
        if (function_pattern.empty())
        {
            g_call_patterns.clear();
            g_call_counts.clear();
            g_call_match.clear();
        }
        else
        {
            g_call_patterns.push_back(widen(function_pattern));
            g_call_match.clear();
        }
        g_tracing_calls = !g_call_patterns.empty();
    }
} // namespace PDCoop::Guard
