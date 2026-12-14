cmake_minimum_required(VERSION 3.22)
project(PDCoopCpp)

# UE4SS sources (RE-UE4SS v4.0.0 with its submodules; UEPseudo needs a GitHub account linked to Epic Games).
# (Not named UE4SS_SOURCE_DIR: UE4SS caches that name for its own subfolder.)
# Our mods link against UE4SS.dll built from the same commit (same ABI), so we ship that UE4SS build too.
set(PDCOOP_UE4SS_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../ue4ss-src" CACHE PATH "RE-UE4SS source checkout")
add_subdirectory(${PDCOOP_UE4SS_DIR} ue4ss)
add_subdirectory(PDCoopCore)

# netbench: the transport without the game, for tests through the chaos relay (see docs/V2_PLAN.md, step 0)
add_executable(netbench tools/netbench.cpp PDCoopCore/Net.cpp)
target_include_directories(netbench PRIVATE PDCoopCore)
target_link_libraries(netbench PRIVATE enet)
set_target_properties(netbench PROPERTIES CXX_STANDARD 20)
