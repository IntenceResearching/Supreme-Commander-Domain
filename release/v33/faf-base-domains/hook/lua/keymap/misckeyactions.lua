-- Load the UI module by this mod's runtime path instead of assuming a mount path.
-- Match by uid prefix: Vault releases append a version suffix to the uid and
-- only mod_info.lua changes between releases (VAULT.md).
local DomainModUidPrefix = "supreme_commander_domain"
local FailedLookups = {}

-- A failed import still returns an (empty) module table in FAF, so
-- `if prototype then prototype.ToggleCreateMode() end` raised the strict
-- globals error "access to nonexistent global variable ToggleCreateMode" in
-- game_28256324 instead of doing nothing. Ask for the entry point we need,
-- inside pcall, and report the failure once per session.
local function GetFafBaseDomainsE2Ui(functionName)
    if FailedLookups[functionName] then
        return false
    end

    for _, activeMod in pairs(__active_mods or {}) do
        local uid = string.lower(activeMod.uid or "")
        -- FA runs Lua 5.0: no # length operator (use string.len).
        if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
            local ok, result = pcall(
                import,
                activeMod.location .. "/lua/ui/game/domain_visual_prototype.lua"
            )
            if not ok then
                WARN("Supreme Commander Domain E2: could not load domain UI: " .. tostring(result))
                FailedLookups[functionName] = true
                return false
            end

            local memberOk, member = pcall(function()
                return result[functionName]
            end)
            if not memberOk or type(member) ~= "function" then
                WARN("Supreme Commander Domain E2: the domain UI module has no " .. functionName .. " - it probably failed to compile (see the SCR_LuaDoFileConcat warning above); hotkeys are inactive this session")
                FailedLookups[functionName] = true
                return false
            end

            return result
        end
    end

    WARN("Supreme Commander Domain E2: active mod was not found")
    return false
end

function FafBaseDomainsE2ToggleDrawMode()
    local prototype = GetFafBaseDomainsE2Ui("ToggleCreateMode")
    if prototype then
        prototype.ToggleCreateMode()
    end
end

function FafBaseDomainsE2ToggleDeleteMode()
    local prototype = GetFafBaseDomainsE2Ui("ToggleDeleteMode")
    if prototype then
        prototype.ToggleDeleteMode()
    end
end
