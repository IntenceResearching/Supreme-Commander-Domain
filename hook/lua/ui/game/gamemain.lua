-- Add the domain editor's UI controls after FAF creates the in-game interface.
do
    -- Vault updates require a new uid per release (VAULT.md), so the mod is
    -- located by its stable uid prefix instead of an exact match.
    local DomainModUidPrefix = "supreme_commander_domain"

    local function GetDomainUi()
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

    -- FAF resolves the player keymap before session mods register their key
    -- actions, so mod hotkeys are dropped with "Keybindings cannot find
    -- action" warnings (game_28250974: Y, Alt-Num2, Alt-Num3 all failed
    -- before this mod's keyactions hook was applied). Re-install the
    -- resolved map now that this session's mod hooks are active.
    -- IN_AddKeyMapTable merges per key, so the hotbuild modifier entries
    -- added by the stock CreateUI are preserved.
    local ok, errorMessage = pcall(function()
        IN_AddKeyMapTable(import("/lua/keymap/keymapper.lua").GetKeyMappings())
    end)
    if not ok then
        WARN("Supreme Commander Domain E3: could not refresh key bindings: " .. tostring(errorMessage))
    end
end
