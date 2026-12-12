-- Desync Probe is a passive diagnostic mod: it writes one machine-readable
-- fingerprint of the simulation start into the log and changes nothing else.
--
-- Deliberately minimal, so that nothing else can go wrong:
--   * no UI file, no options file, no keybindings;
--   * no Callbacks.* keys are registered or wrapped - the whole mod is this
--     file plus lua/sim/desync_probe.lua;
--   * every step is contained in pcall: a broken probe must not break the game.
do
    -- Vault requires a new uid per release, so the mod finds itself by prefix.
    local ProbeUidPrefix = "desync_probe"
    local modLocation = false

    for _, activeMod in pairs(__active_mods or {}) do
        local uid = string.lower(activeMod.uid or "")
        -- FA runs Lua 5.0: no # length operator (use string.len).
        if uid:sub(1, string.len(ProbeUidPrefix)) == ProbeUidPrefix then
            modLocation = activeMod.location
            break
        end
    end

    if modLocation then
        local ok, probe = pcall(function()
            return import(modLocation .. "/lua/sim/desync_probe.lua")
        end)
        if ok and type(probe) == "table" and type(probe.Schedule) == "function" then
            local started = pcall(probe.Schedule)
            if not started then
                WARN("Desync Probe: fingerprint did not start")
            end
        else
            WARN("Desync Probe: fingerprint module unavailable")
        end
    else
        WARN("Desync Probe: mod location not found; nothing was written to the log")
    end
end
