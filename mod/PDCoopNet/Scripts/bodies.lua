-- Bodies. PDP_MainCharacter's mesh is the ALS mannequin with the invisible material M_PlayerCharacter_Invist (first
-- person). Other players' characters get a visible material on every machine; your own stays invisible.
-- Colour per player from our pak (M_PDCoopBody, parameter Color): the host orange, player 2 blue.
local UEHelpers = require("UEHelpers")
local Util = require("util")
local log, valid, objName = Util.log, Util.valid, Util.objName

local CHARACTER_CLASS = "PDP_MainCharacter_C"
local COLOR_MATERIAL = "/Game/Mods/PDCoopNet/M_PDCoopBody.M_PDCoopBody"
local FALLBACK_MATERIAL = "/Engine/EngineMaterials/DefaultMaterial.DefaultMaterial"
local COLORS = { host = { R = 0.85, G = 0.35, B = 0.05, A = 1 }, other = { R = 0.1, G = 0.35, B = 0.9, A = 1 } }

return function(ctx)
    local role = ctx.role
    local B = {}
    local state = {}   -- character full name -> { mid, meshAddr }

    local function isMine(ch)
        local lpc = Util.localController()
        if valid(lpc) and valid(lpc.Pawn) and lpc.Pawn:GetFullName() == ch:GetFullName() then return true end
        local r = -1
        pcall(function() r = ch.Role end)
        if role == "client" then return r == 2 end   -- player 2's own character: the autonomous proxy
        -- host: every character not controlled by a remote player is the host's own (also while it sits in the car)
        local okC, remote = pcall(function() return valid(ch.Controller) and not ch.Controller:IsLocalController() end)
        return not (okC and remote)
    end

    local function isHostCharacter(ch)
        if role == "host" then return isMine(ch) end
        local r = -1
        pcall(function() r = ch.Role end)
        return r == 1
    end

    local function colorMaterial()
        local m = StaticFindObject(COLOR_MATERIAL)
        if not valid(m) then
            local arh = StaticFindObject("/Script/AssetRegistry.Default__AssetRegistryHelpers")
            pcall(function() m = arh:GetAsset({ ObjectPath = UEHelpers.FindOrAddFName(COLOR_MATERIAL) }) end)
        end
        return valid(m) and m or nil
    end

    function B.update()
        for _, ch in ipairs(FindAllOf(CHARACTER_CLASS) or {}) do
            if valid(ch) and not isMine(ch) then
                local key = ch:GetFullName()
                local mesh = ch.Mesh
                local s = state[key] or {}
                state[key] = s
                local addr = mesh:GetAddress()
                if s.meshAddr ~= addr then s.mid = nil end
                if not valid(s.mid) then
                    local base = colorMaterial()
                    if base then
                        local ok, mid = pcall(function() return mesh:CreateDynamicMaterialInstance(0, base, UEHelpers.FindOrAddFName("None")) end)
                        if ok and valid(mid) then
                            local c = isHostCharacter(ch) and COLORS.host or COLORS.other
                            pcall(function() mid:SetVectorParameterValue(UEHelpers.FindOrAddFName("Color"), c) end)
                            s.mid, s.meshAddr = mid, addr
                        end
                    end
                end
                local want = valid(s.mid) and s.mid or LoadAsset(FALLBACK_MATERIAL)
                local cur = mesh:GetMaterial(0)
                if valid(want) and not (valid(cur) and cur:GetFullName() == want:GetFullName()) then
                    mesh:SetMaterial(0, want)
                    mesh:SetMaterial(1, want)
                    mesh:SetCastShadow(true)
                    log("BODY %s visible (%s)", objName(ch), want:GetFName():ToString())
                end
            end
        end
    end

    return B
end
