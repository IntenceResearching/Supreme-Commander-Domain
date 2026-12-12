-- Desync Probe: a deterministic, machine-readable snapshot of everything that
-- decides whether two clients can simulate the same game.
--
-- This module belongs to the standalone passive mod `desync-probe/`, not to any
-- gameplay mod: it only reads state and writes log lines. It has no options, no
-- UI and no settings file, and it does not change units, economy or callbacks.
-- Install it in any lobby - with or without Supreme Commander Domain - and every
-- client writes the same records at sim start, so two logs of one game can be
-- compared line by line.
--
-- Why this exists (DESYNC.md): FAF mounts sim mods in an order each client
-- computes locally, so the same set of mods can be applied in different orders
-- on different machines (game_28258041: three clients, three orders, three
-- different beat-0 checksums). The engine then reports "Desync at beat 1" and
-- nothing in the log says *which* mod difference caused it. This module removes
-- the guesswork.
--
-- The `[SCD_MODFINGER]` prefix is a log *format* name kept for compatibility
-- with the already shipped mod v29 and with tools/modfinger.py - it does not
-- mean the probe depends on Supreme Commander Domain.
--
--   [SCD_MODFINGER] order <index> <uid> v<version> <location>
--   [SCD_MODFINGER] unit a=<army> id=<entityId> bp=<blueprint> hp=.. m=.. e=.. bt=.. sh=..
--   [SCD_MODFINGER] sum a=<army> n=<count> h=<hash>
--   [SCD_MODFINGER] end mods=<count> units=<count> h=<hash>
--
-- Records are emitted once per client (plus one later aggregate), sorted by army
-- and entity id, so two clients with identical state produce byte-identical
-- lines regardless of engine iteration order.
--
-- FA runs Lua 5.0.1: no # operator, no % operator (use math.mod), strict globals,
-- at most 32 upvalues per function. Helpers are declared before first use.

local FingerprintVersion = 1
local FingerprintScheduled = false
local FingerprintInitialDone = false
local FingerprintLateDone = false

-- Deterministic rolling hash: enough to prove two states differ, cheap enough to
-- run over a few hundred units once per game. 2147483647 keeps hash * 33 inside
-- double precision (< 2^53) before the modulo.
local function HashText(text, seed)
    local hash = seed or 5381
    local length = string.len(text)
    local index = 1

    while index <= length do
        hash = math.mod(hash * 33 + string.byte(text, index), 2147483647)
        index = index + 1
    end

    return hash
end

local function Emit(message, level)
    local ok = pcall(function()
        local text = "[SCD_MODFINGER] " .. message
        if level == "warn" then
            WARN(text)
        else
            LOG(text)
        end
    end)

    return ok
end

local function Fingerprint(message)
    return Emit(message, "info")
end

local function ReadGameTick()
    local ok, reader = pcall(function()
        return GameTick
    end)
    if not ok or type(reader) ~= "function" then
        return -1
    end

    local tickOk, value = pcall(reader)
    if tickOk and type(value) == "number" then
        return value
    end

    return -1
end

local function ReadOrder()
    -- __active_mods is the mount order the engine actually used; this is the
    -- single most important record in the whole dump.
    local ok, mods = pcall(function()
        return __active_mods
    end)
    if not ok or type(mods) ~= "table" then
        Fingerprint("order unavailable")
        return 0
    end

    local count = 0
    local orderHash = 5381
    local index = 1
    while mods[index] ~= nil do
        local mod = mods[index]
        local uid = tostring(mod.uid or "?")
        local version = tostring(mod.version or "?")
        local location = tostring(mod.location or "?")
        Fingerprint(string.format("order %d %s v%s %s", index, uid, version, location))
        orderHash = HashText(uid .. "@" .. version .. "@" .. location, orderHash)

        count = count + 1
        index = index + 1
    end

    Fingerprint(string.format("order-total n=%d h=%d", count, orderHash))
    return count
end

local function ReadUnitField(reader, fallback)
    local ok, value = pcall(reader)
    if ok and type(value) == "number" then
        return value
    end

    return fallback
end

local MassPath = { "Economy", "BuildCostMass" }
local EnergyPath = { "Economy", "BuildCostEnergy" }
local BuildTimePath = { "Economy", "BuildTime" }
local ShieldPath = { "Defense", "Shield", "ShieldMaxHealth" }

local function ReadBlueprintField(unit, path, fallback)
    local ok, value = pcall(function()
        local node = unit:GetBlueprint()
        for index = 1, table.getn(path) do
            if type(node) ~= "table" then
                return fallback
            end
            node = node[path[index]]
        end

        return node
    end)
    if ok and type(value) == "number" then
        return value
    end

    return fallback
end

local function ReadUnitIdentity(unit)
    local ok, army, entityId, blueprint = pcall(function()
        local unitArmy = unit.Army or -1
        local unitEntityId = unit.EntityId or -1
        local unitBlueprint = unit.UnitId
        if unitBlueprint == nil and type(unit.GetUnitId) == "function" then
            unitBlueprint = unit:GetUnitId()
        end

        return unitArmy, unitEntityId, tostring(unitBlueprint or "?")
    end)
    if not ok then
        return -1, -1, "?"
    end

    return army, entityId, blueprint
end

-- Units are collected per army and sorted by entity id: the engine's
-- GetListOfUnits order is not part of any contract between clients.
local function CollectArmyUnits(brain, category)
    local ok, units = pcall(function()
        return brain:GetListOfUnits(category, false)
    end)
    if not ok or type(units) ~= "table" then
        return {}, {}
    end

    local ids = {}
    local byId = {}
    for _, unit in pairs(units) do
        local army, entityId, blueprint = ReadUnitIdentity(unit)
        if entityId and entityId > 0 then
            byId[entityId] = { Unit = unit, Army = army, Blueprint = blueprint }
            table.insert(ids, entityId)
        end
    end

    table.sort(ids)
    return ids, byId
end

local function DescribeUnit(army, entityId, record)
    local unit = record.Unit
    return string.format(
        "unit a=%d id=%d bp=%s hp=%d m=%d e=%d bt=%d sh=%d",
        army,
        entityId,
        record.Blueprint,
        ReadUnitField(function() return unit:GetMaxHealth() end, -1),
        ReadBlueprintField(unit, MassPath, -1),
        ReadBlueprintField(unit, EnergyPath, -1),
        ReadBlueprintField(unit, BuildTimePath, -1),
        ReadBlueprintField(unit, ShieldPath, -1)
    )
end

local function ReadAllUnitsCategory()
    local ok, category = pcall(function()
        return categories.ALLUNITS
    end)
    if ok and category ~= nil then
        return category
    end

    return false
end

local function ReadArmyBrains()
    local ok, brains = pcall(function()
        return ArmyBrains
    end)
    if ok and type(brains) == "table" then
        return brains
    end

    return false
end

-- Full dump: mount order, every unit alive right now, per-army and global sums.
function Run()
    Fingerprint(string.format("begin v=%d tick=%d", FingerprintVersion, ReadGameTick()))

    local modCount = ReadOrder()
    local category = ReadAllUnitsCategory()
    local brains = ReadArmyBrains()
    if not category or not brains then
        Fingerprint(string.format("end mods=%d units=0 h=0 reason=api", modCount))
        return 0
    end

    local totalCount = 0
    local totalHash = 5381
    local armyIndex = 1
    while armyIndex <= 64 do
        local brain = brains[armyIndex]
        if brain ~= nil then
            local ids, byId = CollectArmyUnits(brain, category)
            local hash = 5381
            local count = 0
            for _, entityId in pairs(ids) do
                local record = byId[entityId]
                if record then
                    local line = DescribeUnit(record.Army, entityId, record)
                    Fingerprint(line)
                    hash = HashText(line, hash)
                    count = count + 1
                end
            end

            if count > 0 then
                Fingerprint(string.format("sum a=%d n=%d h=%d", armyIndex, count, hash))
                totalCount = totalCount + count
                totalHash = HashText(string.format("a=%d n=%d h=%d", armyIndex, count, hash), totalHash)
            end
        end

        armyIndex = armyIndex + 1
    end

    Fingerprint(string.format("end mods=%d units=%d h=%d", modCount, totalCount, totalHash))
    return totalCount
end

-- One aggregate line later in the match: no unit dump (cheap), but it catches
-- divergence that appears after the first wave of spawns.
function RunAggregate(label)
    local category = ReadAllUnitsCategory()
    local brains = ReadArmyBrains()
    if not category or not brains then
        return
    end

    local totalCount = 0
    local totalHash = 5381
    local armyIndex = 1
    while armyIndex <= 64 do
        local brain = brains[armyIndex]
        if brain ~= nil then
            local ids, byId = CollectArmyUnits(brain, category)
            local hash = 5381
            local count = 0
            for _, entityId in pairs(ids) do
                local record = byId[entityId]
                if record then
                    hash = HashText(DescribeUnit(record.Army, entityId, record), hash)
                    count = count + 1
                end
            end

            if count > 0 then
                totalCount = totalCount + count
                totalHash = HashText(string.format("a=%d n=%d h=%d", armyIndex, count, hash), totalHash)
            end
        end

        armyIndex = armyIndex + 1
    end

    Fingerprint(string.format("state %s tick=%d units=%d h=%d", tostring(label), ReadGameTick(), totalCount, totalHash))
end

-- Schedules the dump once. Everything is contained: a broken fingerprint must
-- never touch the domain logic, so every step runs under pcall.
function Schedule()
    if FingerprintScheduled then
        return
    end
    FingerprintScheduled = true

    local ok = pcall(function()
        ForkThread(function()
            WaitTicks(2)
            if not FingerprintInitialDone then
                FingerprintInitialDone = true
                local initialOk, err = pcall(Run)
                if not initialOk then
                    Emit("initial dump failed: " .. tostring(err), "warn")
                end
            end

            WaitTicks(300)
            if not FingerprintLateDone then
                FingerprintLateDone = true
                pcall(RunAggregate, "t300")
            end
        end)
    end)
    if not ok then
        Emit("could not start the dump thread", "warn")
    end
end
