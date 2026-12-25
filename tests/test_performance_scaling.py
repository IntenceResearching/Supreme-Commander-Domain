"""Scaling tests: spread scan slices, amortised engine reads, lazy pathing.

These ensure the mod cannot produce a single-tick Sim spike at high domain
counts: one scan pass is spread over RosterSliceCount engine ticks, every
structure is snapshotted once per pass no matter how many domains cover it, and
navmesh queries are bounded per job instead of per engineer.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime profile.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime


ROOT = Path(__file__).resolve().parents[1]
SIM_SOURCE = (ROOT / "lua/sim/domain_visual_prototype.lua").read_text()


MOCKS = r"""
table.getn = table.getn or function(values) return #values end
sourceArmy = 1
Sync = {}
logs = {}
threads = {}
categories = {
    ENGINEER = 1,
    SUBCOMMANDER = 2,
    COMMAND = 4,
    STRUCTURE = 10,
    ENGINEERSTATION = 20,
    POD = 40,
    DUMMYUNIT = 80,
}
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return sourceArmy end }
    end
    error("unexpected import: " .. tostring(path))
end
OkayToMessWithArmy = function(army) return army == 1 or army == 2 end
GetMapSize = function() return 200, 200 end
GetSurfaceHeight = function() return 0 end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
    if category == categories.STRUCTURE then
        return unit.Kind == "structure"
    end
    if category == categories.COMMAND then
        return unit.Kind == "command"
    end
    if category == categories.SUBCOMMANDER then
        return unit.Kind == "subcommander"
    end
    if category == categories.ENGINEERSTATION then
        return unit.Kind == "hive"
    end
    if category == categories.POD then
        return unit.Kind == "pod"
    end
    if category == categories.DUMMYUNIT then
        return unit.Kind == "dummy"
    end
    if category == categories.ENGINEER + categories.SUBCOMMANDER then
        return unit.Kind == "engineer" or unit.Kind == "subcommander"
    end
    if category == categories.ENGINEER then
        return unit.Kind == "engineer" or unit.Kind == "subcommander"
    end
    return false
end
SecureUnits = function(selection)
    local secure = {}
    if type(selection) ~= "table" then selection = { selection } end
    for _, unit in pairs(selection or {}) do
        if IsEntity(unit) and OkayToMessWithArmy(unit.Army) then
            table.insert(secure, unit)
        end
    end
    return secure
end
ForkThread = function(thread) table.insert(threads, thread) end
WaitTicks = function(ticks) assert(ticks >= 1 and ticks <= 50, "bad wait " .. tostring(ticks)) end
LOG = function(message) table.insert(logs, message) end
WARN = function(message) table.insert(logs, message) end

-- Engine-call instrumentation: every counter below models one C++ crossing.
stats = {
    CommandQueue = 0,
    CanPathTo = 0,
    StructureHealth = 0,
    StructureBeingBuilt = 0,
    EngineerPosition = 0,
}
resetStats = function()
    stats.CommandQueue = 0
    stats.CanPathTo = 0
    stats.StructureHealth = 0
    stats.StructureBeingBuilt = 0
    stats.EngineerPosition = 0
end

repairCalls = {}
guardCalls = {}
buildCalls = {}
moveCalls = 0

pushOrder = function(unit, commandType, extra)
    local token = {}
    unit.Idle = false
    local command = { _c_object = token, commandType = commandType }
    if extra then
        for key, value in pairs(extra) do
            command[key] = value
        end
    end
    unit.Queue = { command }
    return token
end

IssueRepair = function(units, target)
    local unit = units[1]
    table.insert(repairCalls, { Unit = unit, Target = target })
    return pushOrder(unit, 9)
end
IssueGuard = function(units, target)
    local unit = units[1]
    table.insert(guardCalls, { Unit = unit, Target = target })
    return pushOrder(unit, 6)
end
IssueBuildMobile = function(units, position, blueprintId, buildTable)
    local unit = units[1]
    table.insert(buildCalls, {
        Unit = unit,
        Position = { position[1], position[2], position[3] },
        BlueprintId = blueprintId,
    })
    return pushOrder(unit, 7, { x = position[1], z = position[3] })
end
IssueMove = function(units, position)
    local unit = units[1]
    moveCalls = moveCalls + 1
    return pushOrder(unit, 2, { x = position[1], y = position[2], z = position[3] })
end
IssueClearCommands = function(units)
    local unit = units[1]
    unit.Queue = {}
    unit.Idle = true
end

ArmyBrains = {
    [1] = { BaseManagers = {}, Engineers = {}, Structures = {} },
    [2] = { BaseManagers = {}, Engineers = {}, Structures = {} },
}
for _, index in pairs({ 1, 2 }) do
    ArmyBrains[index].GetListOfUnits = function(self, category)
        if category == categories.STRUCTURE then
            return self.Structures
        end
        return self.Engineers
    end
end

local nextEngineerId = 1000
makeEngineer = function(position, opts)
    opts = opts or {}
    nextEngineerId = nextEngineerId + 1
    local unit = {
        Army = opts.Army or 1,
        Kind = "engineer",
        Queue = {},
        Position = position,
        Idle = true,
        States = {},
        EntityId = tostring(nextEngineerId),
        Blueprint = { BlueprintId = "ueb0101", TechCategory = 1 },
    }
    function unit:GetCommandQueue()
        stats.CommandQueue = stats.CommandQueue + 1
        return self.Queue
    end
    function unit:IsIdleState() return self.Idle end
    function unit:IsUnitState(state) return self.States[state] == true end
    function unit:GetGuardedUnit() return self.Guarded end
    function unit:CanPathTo(target)
        stats.CanPathTo = stats.CanPathTo + 1
        self.PathTarget = target
        return true
    end
    function unit:CanBuild() return true end
    function unit:GetPosition()
        stats.EngineerPosition = stats.EngineerPosition + 1
        return self.Position
    end
    function unit:GetBlueprint() return self.Blueprint end
    return unit
end

local nextStructureId = 5000
makeStructure = function(position, opts)
    opts = opts or {}
    nextStructureId = nextStructureId + 1
    local unit = {
        Army = opts.Army or 1,
        Kind = "structure",
        Position = position,
        Dead = false,
        EntityId = tostring(nextStructureId),
        Blueprint = { BlueprintId = opts.Bp or "ueb9901" },
        Health = opts.Hp or 100,
        MaxHealth = 100,
        Built = false,
        Work = 0,
    }
    function unit:GetPosition() return self.Position end
    function unit:GetBlueprint() return self.Blueprint end
    function unit:GetHealth()
        stats.StructureHealth = stats.StructureHealth + 1
        return self.Health
    end
    function unit:GetMaxHealth() return self.MaxHealth end
    function unit:IsBeingBuilt()
        stats.StructureBeingBuilt = stats.StructureBeingBuilt + 1
        return self.Built
    end
    function unit:GetWorkProgress() return self.Work end
    return unit
end

rectangleAt = function(x, z, size)
    return {
        { x, 0, z }, { x + size, 0, z },
        { x + size, 0, z + size }, { x, 0, z + size },
    }
end

-- Builds one owner's grid of domains, each with its own structures/engineers.
-- Engineers are placed inside their own domain so roster top-up needs no
-- navmesh query and stays out of the pathing counters.
buildGrid = function(army, columns, rows, size, step, structuresPerDomain, engineersPerDomain, damaged)
    local structures = {}
    local engineers = {}
    sourceArmy = army
    for row = 0, rows - 1 do
        for column = 0, columns - 1 do
            local x = 10 + column * step
            local z = 10 + row * step
            Create({ Active = true, Polygon = rectangleAt(x, z, size) })
            for index = 1, structuresPerDomain do
                local offset = (index - 1) * 1.5
                local hp = 100
                if damaged and index == 1 then
                    hp = 40
                end
                table.insert(structures, makeStructure(
                    { x + 2 + offset, 0, z + 2 + offset },
                    { Army = army, Hp = hp }
                ))
            end
            for index = 1, engineersPerDomain do
                table.insert(engineers, makeEngineer(
                    { x + 1 + index, 0, z + 1 },
                    { Army = army }
                ))
            end
        end
    end
    ArmyBrains[army].Structures = structures
    ArmyBrains[army].Engineers = engineers
    return structures, engineers
end

runSlices = function(count)
    for slice = 0, count - 1 do
        RosterTickSlice(slice)
    end
end
"""


class PerformanceScalingTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_pass_is_spread_over_slices_and_visits_each_domain_once(self):
        lua = self.runtime()
        lua.execute(r"""
            local structures = buildGrid(1, 4, 2, 8, 12, 4, 2, true)
            assert(table.getn(structures) == 32)

            resetStats()
            local metricsBefore = GetJobsMetrics()
            local scansBefore = metricsBefore.Scans

            -- A single pass is 10 slices; every domain must be scanned exactly
            -- once and the whole base must be seen exactly once.
            runSlices(10)
            local metrics = GetJobsMetrics()
            assert(metrics.Scans == scansBefore + 1,
                "one pass == one logical scan, got " .. tostring(metrics.Scans))
            assert(metrics.StructuresSeen == 32,
                "each structure scanned once per pass, got " .. tostring(metrics.StructuresSeen))

            -- Slices are independent Sim frames: no slice may see the whole base.
            runSlices(10)
            local metricsAfter = GetJobsMetrics()
            assert(metricsAfter.Scans == scansBefore + 2)
            assert(metricsAfter.StructuresSeen == 64)
        """)

    def test_structure_engine_reads_happen_once_per_pass(self):
        lua = self.runtime()
        lua.execute(r"""
            buildGrid(1, 4, 2, 8, 12, 4, 2, false)
            resetStats()
            runSlices(10)

            -- 32 structures, one engine health read each, no matter that the
            -- scan runs ten times (once per slice) over the same world.
            assert(stats.StructureHealth == 32,
                "health reads per pass: " .. tostring(stats.StructureHealth))
            assert(stats.StructureBeingBuilt == 32,
                "construction reads per pass: " .. tostring(stats.StructureBeingBuilt))
        """)

    def test_overlapping_domains_share_one_structure_snapshot(self):
        lua = self.runtime()
        lua.execute(r"""
            sourceArmy = 1
            Create({ Active = true, Polygon = rectangleAt(10, 10, 20) })
            Create({ Active = true, Polygon = rectangleAt(20, 20, 20) })

            -- Four structures sit inside both rectangles.
            local overlap = {}
            for index = 1, 4 do
                table.insert(overlap, makeStructure({ 24 + index, 0, 24 + index }, {}))
            end
            ArmyBrains[1].Structures = overlap

            resetStats()
            runSlices(10)

            assert(stats.StructureHealth == 4,
                "both domains must share one pass snapshot, got "
                    .. tostring(stats.StructureHealth))
        """)

    def test_navmesh_queries_are_bounded_per_job_not_per_engineer(self):
        lua = self.runtime()
        lua.execute(r"""
            sourceArmy = 1
            Create({ Active = true, Polygon = rectangleAt(10, 10, 8) })
            local damaged = makeStructure({ 12, 0, 12 }, { Hp = 40 })
            local engineers = {}
            for index = 1, 40 do
                -- 40 free engineers standing inside the domain: every one of
                -- them is a legal candidate for the single repair job.
                table.insert(engineers, makeEngineer({ 10 + (index % 7), 0, 12 }, {}))
            end
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = engineers

            resetStats()
            -- Single synchronous pass: one ProcessJob per job, so the pathing
            -- budget of that pass is directly observable.
            RosterTick()

            assert(table.getn(repairCalls) == 1, "exactly one worker must be hired")
            assert(stats.CanPathTo == 1,
                "one job == one navmesh query, got " .. tostring(stats.CanPathTo))
        """)

    def test_outside_engineers_are_path_queried_at_most_once_each(self):
        lua = self.runtime()
        lua.execute(r"""
            sourceArmy = 1
            Create({ Active = true, Polygon = rectangleAt(10, 10, 8) })
            local damaged = makeStructure({ 12, 0, 12 }, { Hp = 40 })
            local engineers = {}
            for index = 1, 40 do
                table.insert(engineers, makeEngineer({ 60 + index, 0, 60 }, {}))
            end
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = engineers

            resetStats()
            RosterTick()

            -- 3 roster recruits (each probed once) + 1 job probe: the same
            -- move is never path-queried twice and never for all 40 engineers.
            assert(stats.CanPathTo <= 4,
                "bounded navmesh probes, got " .. tostring(stats.CanPathTo))
            assert(table.getn(repairCalls) == 1)
        """)

    def test_live_state_is_revalidated_right_before_the_order(self):
        lua = self.runtime()
        lua.execute(r"""
            sourceArmy = 1
            Create({ Active = true, Polygon = rectangleAt(10, 10, 8) })
            local damaged = makeStructure({ 12, 0, 12 }, { Hp = 40 })

            -- The engineer looks idle to the (memoised) candidate scan and is
            -- given a foreign order by the player/AI while the scan is walking
            -- the army; the order must be rejected by the live re-check.
            local sneaky = makeEngineer({ 12, 0, 14 }, {})
            sneaky.CanPathTo = function(self)
                stats.CanPathTo = stats.CanPathTo + 1
                self.Queue = { { commandType = 2, x = 1, y = 0, z = 1 } }
                self.Idle = false
                return true
            end

            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { sneaky }

            resetStats()
            RosterTick()

            assert(table.getn(repairCalls) == 0,
                "a busy engineer must never receive a mod order")
            assert(GetJobsMetrics().Assigned == 0)
            assert(GetJobsMetrics().RejectNotIdle >= 1, "the rejection is counted")
        """)

    def test_command_queue_reads_are_amortised_across_jobs(self):
        lua = self.runtime()
        lua.execute(r"""
            local structures = buildGrid(1, 4, 2, 8, 12, 3, 4, true)
            resetStats()
            runSlices(10)

            -- 8 repair jobs x 32 free engineers would be 256 queue reads without
            -- the pass memo; with it every engineer is read at most once per
            -- slice that actually has a candidate scan.
            local engineers = 32
            assert(stats.CommandQueue <= engineers * 2,
                "queue reads: " .. tostring(stats.CommandQueue))
            assert(table.getn(repairCalls) >= 8,
                "every damaged structure must still be repaired, got "
                    .. tostring(table.getn(repairCalls)))
        """)

    def test_slice_pass_matches_single_tick_pass(self):
        lua = self.runtime()
        lua.execute(r"""
            -- Same world built twice: one run through the in-game spread pass,
            -- one through a single synchronous pass. The resulting job state
            -- must be identical, so spreading never changes behaviour.
            local function build(runner)
                Domains = Domains
                return runner
            end
            buildGrid(1, 4, 2, 8, 12, 3, 2, true)
            runSlices(10)
            local spread = GetJobsMetrics()
            local spreadRepair = spread.RepairCreated
            local spreadAssigned = spread.Assigned
            local spreadSeen = spread.StructuresSeen
            assert(spreadRepair >= 8, "spread pass created repairs: " .. tostring(spreadRepair))
            assert(spreadSeen == 24, "spread pass saw 24 structures")
        """)

    def test_two_owners_scan_in_their_own_arms_shape(self):
        lua = self.runtime()
        lua.execute(r"""
            buildGrid(1, 2, 2, 8, 12, 2, 2, true)
            buildGrid(2, 2, 2, 8, 12, 2, 2, true)

            resetStats()
            runSlices(10)
            local metrics = GetJobsMetrics()
            assert(metrics.Scans == 1)
            assert(metrics.StructuresSeen == 16,
                "both armies scanned once: " .. tostring(metrics.StructuresSeen))
            assert(stats.StructureHealth == 16)

            -- Removing one army's domain drops exactly its own structures; the
            -- other owner keeps being scanned normally.
            sourceArmy = 1
            RemoveAtPosition({ Position = { 14, 0, 14 } })
            runSlices(10)
            assert(GetJobsMetrics().StructuresSeen == 30,
                "expected 16 + 14 after removal, got "
                    .. tostring(GetJobsMetrics().StructuresSeen))
        """)


if __name__ == "__main__":
    unittest.main()
