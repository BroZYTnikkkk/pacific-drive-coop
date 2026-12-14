// PDCoopCore: C++ core of the Pacific Drive co-op mod (UE4SS C++ mod).
// Gives our Lua mods (names starting with "PDCoop") the global table PDC: the message transport (Net.cpp).
#include "Guard.hpp"
#include "LuaApi.hpp"
#include "Net.hpp"

#include <DynamicOutput/DynamicOutput.hpp>
#include <LuaMadeSimple/LuaMadeSimple.hpp>
#include <Mod/CppUserModBase.hpp>
#include <Unreal/UObject.hpp>
#include <Unreal/UObjectGlobals.hpp>

using namespace RC;
using namespace RC::Unreal;

class PDCoopCore : public CppUserModBase
{
  public:
    PDCoopCore() : CppUserModBase()
    {
        ModName = STR("PDCoopCore");
        ModVersion = STR("0.2.0");
        ModDescription = STR("Pacific Drive co-op: C++ core");
        ModAuthors = STR("PDCoop");
        Output::send<LogLevel::Verbose>(STR("[PDCoopCore] loaded {}\n"), ModVersion);
    }

    ~PDCoopCore() override
    {
        PDCoop::Net::get().close();
    }

    auto on_unreal_init() -> void override
    {
        auto cls = UObjectGlobals::StaticFindObject<UObject*>(nullptr, nullptr, STR("/Script/PenDriverPro.DrivingGameInstance"));
        Output::send<LogLevel::Verbose>(STR("[PDCoopCore] unreal init, DrivingGameInstance class: {}\n"),
                                        cls ? cls->GetFullName() : STR("not found"));
        PDCoop::Guard::install();
    }

    auto on_lua_start(StringViewType mod_name,
                      LuaMadeSimple::Lua& lua,
                      LuaMadeSimple::Lua& main_lua,
                      LuaMadeSimple::Lua& async_lua,
                      LuaMadeSimple::Lua* hook_lua) -> void override
    {
        if (!mod_name.starts_with(STR("PDCoop"))) return;
        PDCoop::register_lua_api(lua.get_lua_state());
        PDCoop::register_lua_api(main_lua.get_lua_state());
        PDCoop::register_lua_api(async_lua.get_lua_state());
        if (hook_lua) PDCoop::register_lua_api(hook_lua->get_lua_state());
        Output::send<LogLevel::Verbose>(STR("[PDCoopCore] PDC API given to Lua mod {}\n"), mod_name);
    }
};

#define PDCOOP_API __declspec(dllexport)
extern "C"
{
    PDCOOP_API CppUserModBase* start_mod()
    {
        return new PDCoopCore();
    }

    PDCOOP_API void uninstall_mod(CppUserModBase* mod)
    {
        delete mod;
    }
}
