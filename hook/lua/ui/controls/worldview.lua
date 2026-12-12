-- Let the polygon editor consume left-clicks only while an explicit domain
-- mode is active; otherwise defer entirely to FAF's normal selection/orders.
do
    -- Vault updates require a new uid per release (VAULT.md), so the mod is
    -- located by its stable uid prefix instead of an exact match.
    local DomainModUidPrefix = "supreme_commander_domain"
    local oldWorldView = WorldView
    local domainUi = false
    local lookupAttempted = false

    -- FAF hands back an (empty) module table even when the UI file failed to
    -- compile, and reading a missing member of that table raises the strict
    -- globals error "access to nonexistent global variable ...". In
    -- game_28256324 that produced 4 765 errors, one per mouse event, because
    -- this hook read `prototype.HandleWorldViewEvent` on every event. Ask the
    -- module for the function we actually need, inside pcall, and degrade to
    -- the stock handler when it is not there.
    local function GetDomainUi()
        if lookupAttempted then
            return domainUi
        end

        lookupAttempted = true
        for _, activeMod in pairs(__active_mods or {}) do
            local uid = string.lower(activeMod.uid or "")
            -- FA runs Lua 5.0: no # length operator (use string.len).
            if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
                local ok, result = pcall(
                    import,
                    activeMod.location .. "/lua/ui/game/domain_visual_prototype.lua"
                )
                if not ok then
                    WARN("Supreme Commander Domain E2: could not load domain input handler: " .. tostring(result))
                    return domainUi
                end

                local memberOk, handleEvent = pcall(function()
                    return result.HandleWorldViewEvent
                end)
                if not memberOk or type(handleEvent) ~= "function" then
                    WARN("Supreme Commander Domain E2: the domain UI module has no HandleWorldViewEvent - it probably failed to compile (see the SCR_LuaDoFileConcat warning above); world-view input stays stock this session")
                    return domainUi
                end

                domainUi = result
                break
            end
        end

        return domainUi
    end

    WorldView = ClassUI(oldWorldView) {
        HandleEvent = function(self, event)
            local prototype = GetDomainUi()
            if prototype then
                -- Active domain modes must see left-clicks before FAF processes
                -- them as selection or unit orders.
                local ok, handled = pcall(prototype.HandleWorldViewEvent, self, event)
                if not ok then
                    WARN("Supreme Commander Domain E2: domain input handler failed: " .. tostring(handled))
                    local consumeOk, shouldConsume = pcall(
                        prototype.ShouldConsumeWorldEvent,
                        event
                    )
                    if consumeOk and shouldConsume then
                        return true
                    end
                elseif handled then
                    return true
                end
            end

            return oldWorldView.HandleEvent(self, event)
        end,
    }
end
