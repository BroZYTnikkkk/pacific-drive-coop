// PDCoopCore: C++ core of the Pacific Drive co-op mod (UE4SS C++ mod).
// Step 0: proves the toolchain - loads, logs, finds a game class after Unreal init.
#include <Mod/CppUserModBase.hpp>
#include <DynamicOutput/DynamicOutput.hpp>
#include <Unreal/UObjectGlobals.hpp>
#include <Unreal/UObject.hpp>

using namespace RC;
using namespace RC::Unreal;

class PDCoopCore : public CppUserModBase
{
  public:
    PDCoopCore() : CppUserModBase()
    {
        ModName = STR("PDCoopCore");
        ModVersion = STR("0.0.1");
        ModDescription = STR("Pacific Drive co-op: C++ core");
        ModAuthors = STR("PDCoop");
        Output::send<LogLevel::Verbose>(STR("[PDCoopCore] loaded\n"));
    }

    ~PDCoopCore() override = default;

    auto on_unreal_init() -> void override
    {
        auto cls = UObjectGlobals::StaticFindObject<UObject*>(nullptr, nullptr, STR("/Script/PenDriverPro.DrivingGameInstance"));
        Output::send<LogLevel::Verbose>(STR("[PDCoopCore] unreal init, DrivingGameInstance class: {}\n"),
                                        cls ? cls->GetFullName() : STR("not found"));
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
