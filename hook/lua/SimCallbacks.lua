-- E2 owns the visual-domain callbacks. E3 keeps the automatic roster and adds
-- the manual entry point back (v32 Staff button): select engineers, click inside
-- a domain. The mod also observes FAF's self-destruct entry points to honour
-- owner-approved demolition (E5).
do
    -- Vault updates require a new uid per release (VAULT.md), so the mod is
    -- located by its stable uid prefix instead of an exact match.
    local DomainModUidPrefix = "supreme_commander_domain"
    local modLocation = false

    -- [DESYNC-FIX Z0] Почему: __active_mods — массив в порядке загрузки модов, и
    -- этот порядок у клиентов различается; при двух копиях мода «первое
    -- совпадение» могло выбрать разные копии. Выбираем максимальную числовую
    -- версию (поле version, иначе хвост uid), при равенстве — максимальный uid,
    -- затем location. Обход — по индексу массива, не pairs. См. REPORT.md §4.1.
    local bestUid, bestVer, copies = false, -1, 0
    local prefixLen = string.len(DomainModUidPrefix)
    local active = __active_mods
    if type(active) == "table" then
        for index = 1, table.getn(active) do
            local activeMod = active[index]
            if type(activeMod) == "table" and type(activeMod.uid) == "string" then
                -- FA runs Lua 5.0: no # length operator (use string.len).
                local uid = string.lower(activeMod.uid)
                -- Граница префикса: uid = префикс или префикс_<число>. Шаблон ТЗ
                -- (только "_" после префикса) пропускал префикс_evil_99 [код, тест].
                local boundary = (uid == DomainModUidPrefix)
                    or (string.find(uid, "^" .. DomainModUidPrefix .. "_%d+$") ~= nil)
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
        WARN("Supreme Commander Domain E2: " .. copies .. " copies of the mod are enabled; using "
            .. tostring(bestUid) .. " v" .. tostring(bestVer) .. " - remove the old mod folder")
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

        -- E5: what the player destroys on purpose is never rebuilt. FAF keeps
        -- `Callbacks` local to this file, so the wrapper can only live here.
        -- It sees both the five second countdown and the instant kill
        -- (data.noDelay), which leaves no other trace on the unit.
        local previousSelfDestruct = Callbacks.ToggleSelfDestruct
        if previousSelfDestruct then
            Callbacks.ToggleSelfDestruct = function(data, units)
                GuardedRun("self-destruct intent", function()
                    prototype.MarkOwnerSelfDestruct(units, data and data.noDelay)
                end)
                return previousSelfDestruct(data, units)
            end
            LOG("Supreme Commander Domain E5: self-destruct observer installed")
        else
            WARN("Supreme Commander Domain E5: FAF has no ToggleSelfDestruct callback")
        end

        -- v30: the desync fingerprint lives in its own passive mod
        -- (`desync-probe/`), so this gameplay mod no longer writes diagnostic
        -- records and works for everyone, whether or not the probe is loaded.
    else
        WARN("Supreme Commander Domain E2: mod location not found; visual callbacks were not registered")
    end
end
