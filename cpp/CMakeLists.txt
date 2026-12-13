cmake_minimum_required(VERSION 3.22)
project(PDCoopCpp)

# UE4SS sources (RE-UE4SS v4.0.0 with its submodules; UEPseudo needs a GitHub account linked to Epic Games).
# Our mods link against UE4SS.dll built from the same commit (same ABI), so we ship that UE4SS build too.
set(UE4SS_SOURCE_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../../ue4ss-src" CACHE PATH "RE-UE4SS source checkout")
add_subdirectory(${UE4SS_SOURCE_DIR} ue4ss)
add_subdirectory(PDCoopCore)
