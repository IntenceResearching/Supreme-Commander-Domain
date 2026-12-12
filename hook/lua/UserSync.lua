-- Receive this mod's visual-domain updates through FAF's sync callback API.
do
    local prototype = false
    local prototypeLookupAttempted = false

    -- Match by uid prefix: Vault releases append a version suffix to the uid
    -- and only mod_info.lua changes between releases (VAULT.md).
    local DomainModUidPrefix = "supreme_commander_domain"

    -- A failed import still returns an (empty) module table in FAF, and reading
    -- a missing member raises the strict globals error "access to nonexistent
    -- global variable ..." (game_28256324). Verify the entry point inside pcall
    -- instead of trusting `if prototype then`.
    local function GetVisualPrototype()
        if prototypeLookupAttempted then
            return prototype
        end

        prototypeLookupAttempted = true
        for _, activeMod in pairs(__active_mods or {}) do
            local uid = string.lower(activeMod.uid or "")
            -- FA runs Lua 5.0: no # length operator (use string.len).
            if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
                local ok, result = pcall(
                    import,
                    activeMod.location .. "/lua/ui/game/domain_visual_prototype.lua"
                )
                if not ok then
                    WARN("Supreme Commander Domain E2: could not load UI renderer: " .. tostring(result))
                    return prototype
                end

                local memberOk, processSync = pcall(function()
                    return result.ProcessSync
                end)
                if not memberOk or type(processSync) ~= "function" then
                    WARN("Supreme Commander Domain E2: the domain UI module has no ProcessSync - it probably failed to compile (see the SCR_LuaDoFileConcat warning above); domain drawing is off this session")
                    return prototype
                end

                prototype = result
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
