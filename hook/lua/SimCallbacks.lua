-- E2 owns the visual-domain callbacks; E3 also accepts an explicit staffing
-- action. The staffing path only records membership and never issues commands.
do
    local modLocation = false

    for _, activeMod in pairs(__active_mods or {}) do
        if string.lower(activeMod.uid or "") == "890d98e6-d9f3-461d-b9f7-52896e2f36ed" then
            modLocation = activeMod.location
            break
        end
    end

    if modLocation then
        local prototype = import(modLocation .. "/lua/sim/domain_visual_prototype.lua")

        Callbacks.FafBaseDomainsE2Create = function(data)
            prototype.Create(data)
        end

        Callbacks.FafBaseDomainsE2Remove = function(data)
            prototype.RemoveAtPosition(data)
        end

        Callbacks.FafBaseDomainsE3Staff = function(data, selection)
            prototype.AssignSelected(data, selection)
        end
    else
        WARN("Supreme Commander Domain E2: mod location not found; visual callbacks were not registered")
    end
end
