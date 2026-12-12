-- E2 owns the visual-domain callbacks; staffing is fully automatic (E3), so
-- there is no manual staff callback any more. The mod also observes FAF's
-- self-destruct entry points to honour owner-approved demolition (E5).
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

        -- v29: write the mod fingerprint (mount order + initial unit state) so
        -- any later desync can be attributed to a concrete difference between
        -- two clients instead of guesswork. Import and start are contained: a
        -- missing file or a broken dump must not disturb the callbacks above.
        local fingerprintOk, fingerprint = pcall(function()
            return import(modLocation .. "/lua/sim/mod_fingerprint.lua")
        end)
        if fingerprintOk and type(fingerprint) == "table" and type(fingerprint.Schedule) == "function" then
            local startOk, startError = pcall(fingerprint.Schedule)
            if not startOk then
                WARN("Supreme Commander Domain E2: mod fingerprint did not start: " .. tostring(startError))
            end
        else
            WARN("Supreme Commander Domain E2: mod fingerprint module unavailable")
        end
    else
        WARN("Supreme Commander Domain E2: mod location not found; visual callbacks were not registered")
    end
end
