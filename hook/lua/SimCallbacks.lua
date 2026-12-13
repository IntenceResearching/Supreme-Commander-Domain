-- E2 owns the visual-domain callbacks. E3 keeps the automatic roster and adds
-- the manual entry point back (v32 Staff button): select engineers, click inside
-- a domain. The mod also observes FAF's self-destruct entry points to honour
-- owner-approved demolition (E5).
do
    -- Vault updates require a new uid per release (VAULT.md), so the mod is
    -- located by its stable uid prefix instead of an exact match.
    local DomainModUidPrefix = "supreme_commander_domain"
    local modLocation = false

    for _, activeMod in pairs(__active_mods or {}) do
        local uid = string.lower(activeMod.uid or "")
        -- FA runs Lua 5.0: no # length operator (use string.len).
        if uid:sub(1, string.len(DomainModUidPrefix)) == DomainModUidPrefix then
            modLocation = activeMod.location
            break
        end
    end

    if modLocation then
        local prototype = import(modLocation .. "/lua/sim/domain_visual_prototype.lua")

        -- v19: a failed request must never break the caller's chunk. The mod
        -- contains its own scan work, but the entry points are guarded too.
        local function GuardedRun(label, action)
            local ok, err = pcall(action)
            if not ok then
                WARN("Supreme Commander Domain E2: " .. label .. " failed: " .. tostring(err))
            end
        end

        Callbacks.FafBaseDomainsE2Create = function(data)
            GuardedRun("create", function()
                prototype.Create(data)
            end)
        end

        -- v32: the Staff button sends the click position with addUnitSelection,
        -- so the engine appends the current selection as the second argument and
        -- Sim translates both through SecureUnits (this chunk's own validator).
        Callbacks.FafBaseDomainsE3Staff = function(data, units)
            GuardedRun("staff", function()
                local validator = false
                local readOk, value = pcall(function()
                    return SecureUnits
                end)
                if readOk then
                    validator = value
                end

                prototype.AssignSelectionToDomain(data, units, validator)
            end)
        end

        -- v33 "Change Activity": the domain under the cursor flips between cold
        -- (records requests, never hires, waits) and hot (works as before).
        Callbacks.FafBaseDomainsE4Activity = function(data)
            GuardedRun("activity", function()
                prototype.ToggleDomainActivityAt(data)
            end)
        end

        Callbacks.FafBaseDomainsE2Remove = function(data)
            GuardedRun("remove", function()
                prototype.RemoveAtPosition(data)
            end)
        end

        -- E5: a completed Ctrl+K must never be rebuilt. FAF routes the command
        -- through Callbacks.ToggleSelfDestruct (lua/SimCallbacks.lua ->
        -- lua/selfdestruct.lua), so the mod remembers the owner's intent before
        -- the original handler starts its five second countdown. A second Ctrl+K
        -- on the same units clears the mark again (toggle off).
        local function WrapSelfDestruct(callbackName)
            local previous = Callbacks[callbackName]
            if type(previous) ~= "function" then
                -- v52: silence here meant "owner demolitions are invisible to the
                -- mod" without a single line in the log. Say it out loud instead.
                WARN("Supreme Commander Domain E5: FAF has no "
                    .. tostring(callbackName)
                    .. " callback; owner self-destructs of domain structures cannot be tracked")
                return
            end

            Callbacks[callbackName] = function(data, units)
                GuardedRun("self-destruct intent", function()
                    prototype.MarkOwnerSelfDestruct(units)
                end)
                return previous(data, units)
            end
        end

        WrapSelfDestruct("ToggleSelfDestruct")
        WrapSelfDestruct("SelfDestruct")

        -- v30: the desync fingerprint lives in its own passive mod
        -- (`desync-probe/`), so this gameplay mod no longer writes diagnostic
        -- records and works for everyone, whether or not the probe is loaded.
    else
        WARN("Supreme Commander Domain E2: mod location not found; visual callbacks were not registered")
    end
end
