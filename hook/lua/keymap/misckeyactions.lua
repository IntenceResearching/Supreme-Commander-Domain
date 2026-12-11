-- Load the UI module by this mod's runtime path instead of assuming a mount path.
local function GetFafBaseDomainsE2Ui()
    for _, activeMod in pairs(__active_mods or {}) do
        if string.lower(activeMod.uid or "") == "890d98e6-d9f3-461d-b9f7-52896e2f36ed" then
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
