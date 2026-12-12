-- Load the UI module by this mod's runtime path instead of assuming a mount path.
-- Match by uid prefix: Vault releases append a version suffix to the uid and
-- only mod_info.lua changes between releases (VAULT.md).
local DomainModUidPrefix = "supreme_commander_domain"
local function GetFafBaseDomainsE2Ui()
    for _, activeMod in pairs(__active_mods or {}) do
        local uid = string.lower(activeMod.uid or "")
        -- FA runs Lua 5.0: no # length operator (use string.len).
        if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
            local ok, result = pcall(
                import,
                activeMod.location .. "/lua/ui/game/domain_visual_prototype.lua"
            )
            if ok then
                return result
            end
            WARN("Supreme Commander Domain E2: could not load domain UI: " .. tostring(result))
            return false
        end
    end

    WARN("Supreme Commander Domain E2: active mod was not found")
    return false
end

function FafBaseDomainsE2ToggleDrawMode()
    local prototype = GetFafBaseDomainsE2Ui()
    if prototype then
        prototype.ToggleCreateMode()
    end
end

function FafBaseDomainsE2ToggleDeleteMode()
    local prototype = GetFafBaseDomainsE2Ui()
    if prototype then
        prototype.ToggleDeleteMode()
    end
end

function FafBaseDomainsE3ToggleStaffMode()
    local prototype = GetFafBaseDomainsE2Ui()
    if prototype then
        prototype.ToggleStaffMode()
    end
end
