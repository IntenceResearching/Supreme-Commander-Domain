-- Add the domain editor's UI controls after FAF creates the in-game interface.
do
    -- Vault updates require a new uid per release (VAULT.md), so the mod is
    -- located by its stable uid prefix instead of an exact match.
    local DomainModUidPrefix = "supreme_commander_domain"
    local domainUi = false
    local lookupAttempted = false
    local failureReported = false

    local function HasFunction(module, functionName)
        local ok, member = pcall(function()
            return module[functionName]
        end)
        return ok and type(member) == "function"
    end

    -- A UI file that fails to compile used to fail silently: FAF still hands
    -- back an (empty) module table, so the mod was in the mod list while no
    -- panel, buttons or borders appeared, and every call into the module raised
    -- "access to nonexistent global variable ..." (game_28256324). Report the
    -- failure in the log and once on screen instead.
    local function ReportDomainUiFailure(message)
        WARN("Supreme Commander Domain E2: " .. message)
        if failureReported then
            return
        end

        failureReported = true
        pcall(function()
            local UIUtil = import("/lua/ui/uiutil.lua")
            if UIUtil.ShowInfoDialog then
                UIUtil.ShowInfoDialog(
                    GetGameParent(),
                    "Supreme Commander Domain did not load its interface, so Draw, Delete and View are unavailable in this session.\n\n"
                        .. message
                        .. "\n\nThe game log has the compiler details (look for SCR_LuaDoFileConcat).",
                    "OK"
                )
            end
        end)
    end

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
                    ReportDomainUiFailure("could not load domain UI: " .. tostring(result))
                    return domainUi
                end

                if not HasFunction(result, "CreateButtons") then
                    ReportDomainUiFailure("the domain UI module has no CreateButtons - it probably failed to compile (see the SCR_LuaDoFileConcat warning above)")
                    return domainUi
                end

                domainUi = result
                break
            end
        end

        return domainUi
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
                if HasFunction(domainUi, "OnUIDestroyed") then
                    domainUi.OnUIDestroyed()
                end
            end)
            if HasFunction(domainUi, "SetOverlayHidden") then
                domainUi.SetOverlayHidden(gameUIHidden)
            end
        end
    end

    local oldHideGameUI = HideGameUI
    HideGameUI = function(state)
        oldHideGameUI(state)

        local domainUi = GetDomainUi()
        if domainUi and HasFunction(domainUi, "SetOverlayHidden") then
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
