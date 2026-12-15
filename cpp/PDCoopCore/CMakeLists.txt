set(TARGET PDCoopCore)

# ENet (vendored, MIT): reliable / unreliable UDP channels
set(ENET_DIR ${CMAKE_CURRENT_SOURCE_DIR}/../third_party/enet)
add_library(enet STATIC
    ${ENET_DIR}/callbacks.c ${ENET_DIR}/compress.c ${ENET_DIR}/host.c ${ENET_DIR}/list.c
    ${ENET_DIR}/packet.c ${ENET_DIR}/peer.c ${ENET_DIR}/protocol.c ${ENET_DIR}/win32.c)
target_include_directories(enet PUBLIC ${ENET_DIR}/include)
target_compile_definitions(enet PRIVATE _WINSOCK_DEPRECATED_NO_WARNINGS NOMINMAX)
target_link_libraries(enet PUBLIC ws2_32 winmm)

add_library(${TARGET} SHARED dllmain.cpp Net.cpp LuaApi.cpp Guard.cpp World.cpp Travel.cpp Steam.cpp)
target_include_directories(${TARGET} PRIVATE .)
target_link_libraries(${TARGET} PUBLIC UE4SS PRIVATE enet)
