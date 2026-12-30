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

    -- [DESYNC-FIX Z0] Почему: __active_mods — массив в порядке загрузки модов,
    -- который у клиентов различается; при двух копиях «первое совпадение» могло
    -- выбрать разные копии. Берём максимальную числовую версию, затем максимальный
    -- uid и location; обход по индексу. См. REPORT.md §4.1.
    local bestUid, bestVer, copies = false, -1, 0
    local prefixLen = string.len(ProbeUidPrefix)
    local active = __active_mods
    if type(active) == "table" then
        for index = 1, table.getn(active) do
            local activeMod = active[index]
            if type(activeMod) == "table" and type(activeMod.uid) == "string" then
                -- FA runs Lua 5.0: no # length operator (use string.len).
                local uid = string.lower(activeMod.uid)
                -- Граница префикса: uid = префикс или префикс_<число>. Шаблон ТЗ
                -- (только "_" после префикса) пропускал префикс_evil_99 [код, тест].
                local boundary = (uid == ProbeUidPrefix)
                    or (string.find(uid, "^" .. ProbeUidPrefix .. "_%d+$") ~= nil)
                if boundary then
                    copies = copies + 1
                    local ver = tonumber(activeMod.version) or 0
                    if ver == 0 then
                        local s = string.find(uid, "_%d+$")
                        if s then
                            ver = tonumber(string.sub(uid, s + 1)) or 0
                        end
                    end
                    -- Тай-брейк только по uid (как в ТЗ); location — путь,
                    -- машинно-зависим, в сравнении не участвует.
                    if not bestUid or ver > bestVer
                        or (ver == bestVer and uid > bestUid)
                    then
                        bestUid, bestVer = uid, ver
                        modLocation = activeMod.location
                    end
                end
            end
        end
    end
    if copies > 1 then
        WARN("Desync Probe: " .. copies .. " copies of the probe are enabled; using "
            .. tostring(bestUid) .. " v" .. tostring(bestVer) .. " - remove the old mod folder")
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
