#pragma once

struct lua_State;

namespace PDCoop
{
    // Sets the global table PDC (see LuaApi.cpp) in this Lua state.
    auto register_lua_api(lua_State* L) -> void;
} // namespace PDCoop
