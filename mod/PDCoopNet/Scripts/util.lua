-- Small helpers shared by the PDCoopNet v2 modules.
local UEHelpers = require("UEHelpers")
local M = {}

M.TAG = "[PDCoopNet] "
function M.log(fmt, ...) print(M.TAG .. string.format(fmt, ...) .. "\n") end

function M.valid(o)
    if o == nil or not o:IsValid() then return false end
    local ok, dead = pcall(function() return o:HasAnyInternalFlags(EInternalObjectFlags.PendingKill) end)
    return not (ok and dead)
end

function M.objName(o) return M.valid(o) and o:GetFName():ToString() or "nil" end
function M.className(o) return M.valid(o) and o:GetClass():GetFName():ToString() or "nil" end

function M.fmtLoc(a)
    local ok, l = pcall(function() return a:K2_GetActorLocation() end)
    if not ok or not l then return "?" end
    return string.format("%.0f,%.0f,%.0f", l.X, l.Y, l.Z)
end

function M.localController()
    for _, pc in ipairs(FindAllOf("PlayerController") or {}) do
        if M.valid(pc) and pc:IsLocalController() then return pc end
    end
end

function M.console(cmd)
    M.log("console: %s", cmd)
    UEHelpers.GetKismetSystemLibrary():ExecuteConsoleCommand(UEHelpers.GetWorldContextObject(), cmd, M.localController())
end

-- "key = value" lines; '#' starts a comment
function M.readSettings(path, defaults)
    local cfg = {}
    for k, v in pairs(defaults) do cfg[k] = v end
    local f = io.open(path, "r")
    if not f then return cfg end
    for line in f:lines() do
        line = line:gsub("#.*$", "")
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k then cfg[k] = v end
    end
    f:close()
    return cfg
end

-- a note in the HUD's own warning lists (transient widgets; the host has two, exp462: every one gets it); text nil
-- closes it. Returns the number of lists and whether every call went through.
function M.note(id, text)
    local n, okAll = 0, true
    for _, wl in ipairs(FindAllOf("UMG_Feedback_WarningList_C") or {}) do
        if M.valid(wl) and wl:GetFullName():find("Transient", 1, true) then
            n = n + 1
            local ok = pcall(function()
                wl:SetVisibility(4)
                wl["Close Message"](wl, FName(id))
                if text then wl["Add Message"](wl, FText(text), 1, FName(id), nil) end
            end)
            okAll = okAll and ok
        end
    end
    return n, okAll
end

return M
