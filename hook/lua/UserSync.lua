-- Receive this mod's visual-domain updates through FAF's sync callback API.
do
    local prototype = false
    local prototypeLookupAttempted = false

    local function GetVisualPrototype()
        if prototypeLookupAttempted then
            return prototype
        end

        prototypeLookupAttempted = true
        -- Match by uid prefix: Vault releases append a version suffix to the
        -- uid and only mod_info.lua changes between releases (VAULT.md).
        local DomainModUidPrefix = "supreme_commander_domain"
        for _, activeMod in pairs(__active_mods or {}) do
            local uid = string.lower(activeMod.uid or "")
            -- FA runs Lua 5.0: no # length operator (use string.len).
            if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
                local ok, result = pcall(
                    import,
                    activeMod.location .. "/lua/ui/game/domain_visual_prototype.lua"
                )
                if ok then
                    prototype = result
                else
                    WARN("Supreme Commander Domain E2: could not load UI renderer: " .. tostring(result))
                end
                break
            end
        end

        return prototype
    end

    AddOnSyncHashedCallback(
        function(events)
            local visualPrototype = GetVisualPrototype()
            if visualPrototype then
                visualPrototype.ProcessSync(events)
            end
        end,
        "FafBaseDomainsE2",
        "SupremeCommanderDomainE2"
    )
end
