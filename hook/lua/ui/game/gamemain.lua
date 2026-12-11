-- Add the domain editor's UI controls after FAF creates the in-game interface.
do
    local DomainModUid = "890d98e6-d9f3-461d-b9f7-52896e2f36ed"

    local function GetDomainUi()
        for _, activeMod in pairs(__active_mods or {}) do
            if string.lower(activeMod.uid or "") == DomainModUid then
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

        return false
    end

    local oldCreateUI = CreateUI
    CreateUI = function(isReplay)
        oldCreateUI(isReplay)

        if isReplay then
            return
        end

        local domainUi = GetDomainUi()
        local gameParent = GetGameParent()
        if domainUi and gameParent then
            domainUi.CreateButtons(gameParent)
            AddOnUIDestroyedFunction(function()
                domainUi.OnUIDestroyed()
            end)
            domainUi.SetOverlayHidden(gameUIHidden)
        end
    end

    local oldHideGameUI = HideGameUI
    HideGameUI = function(state)
        oldHideGameUI(state)

        local domainUi = GetDomainUi()
        if domainUi then
            domainUi.SetOverlayHidden(gameUIHidden)
        end
    end
end
