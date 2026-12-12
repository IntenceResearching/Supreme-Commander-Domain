-- E2 owns the visual-domain callbacks; E3 also accepts an explicit staffing
-- action. The staffing path records membership and may issue only the
-- narrowly gated one-shot move; Sim-side auto-recruit fills domains that
-- have no explicit staff.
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

        -- The base SimCallbacks chunk defines SecureUnits in its own module
        -- environment; the imported prototype cannot resolve it as a global
        -- (FAF strict globals raise on unknown reads -- game_28251274), so
        -- capture the validator here and pass it into the staffing path.
        local okSecure, secureUnitsValidator = pcall(function()
            return SecureUnits
        end)
        if not okSecure then
            secureUnitsValidator = false
            WARN("Supreme Commander Domain E2: game SecureUnits validator is unavailable")
        end

        Callbacks.FafBaseDomainsE2Create = function(data)
            prototype.Create(data)
        end

        Callbacks.FafBaseDomainsE2Remove = function(data)
            prototype.RemoveAtPosition(data)
        end

        Callbacks.FafBaseDomainsE3Staff = function(data, selection)
            prototype.AssignSelected(data, selection, secureUnitsValidator)
        end
    else
        WARN("Supreme Commander Domain E2: mod location not found; visual callbacks were not registered")
    end
end
