-- Receive this mod's visual-domain updates through FAF's sync callback API.
do
    local prototype = false
    local prototypeLookupAttempted = false

    local function GetVisualPrototype()
        if prototypeLookupAttempted then
            return prototype
        end

        prototypeLookupAttempted = true
        for _, activeMod in pairs(__active_mods or {}) do
            if string.lower(activeMod.uid or "") == "890d98e6-d9f3-461d-b9f7-52896e2f36ed" then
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
