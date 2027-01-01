"""E4 job-engine tests: repair/rebuild/assist, escalation, budget, anchor.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime test.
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
-- The sim clock. FAF's engine/Sim.lua documents GetGameTick() as the Sim-only
-- tick (the UI-only global is GameTick, which does not exist in Sim at all - game
-- 28353737 logged "access to nonexistent global variable GameTick" for both the
-- mod and Desync Probe). The mocks therefore offer exactly the Sim API.
MockTick = 1000
GetGameTick = function() return MockTick end
GetGameTimeSeconds = function() return MockTick / 10 end
AdvanceMockTick = function(delta) MockTick = MockTick + delta return MockTick end
-- The engine owns the clock: teardown removes the Sim API (v34 behaviour), a
-- restart brings it back with a fresh value.
EngineClockUp = function() GetGameTick = function() return MockTick end end
EngineClockDown = function() GetGameTick = nil end
EngineClockUp()
GetMapSize = function() return 100, 100 end
GetSurfaceHeight = function() return 0 end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
    if category == categories.ENGINEER then
        return unit.Kind == "engineer" or unit.Kind == "command"
            or unit.Kind == "subcommander" or unit.Kind == "hive"
            or unit.Kind == "pod"
    end
    if category == categories.SUBCOMMANDER then
        return unit.Kind == "subcommander"
    end
    if category == categories.COMMAND then
        return unit.Kind == "command"
    end
    if category == categories.STRUCTURE then
        return unit.Kind == "structure" or unit.Kind == "hive"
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
        return unit.Kind == "engineer" or unit.Kind == "command"
            or unit.Kind == "subcommander" or unit.Kind == "hive"
            or unit.Kind == "pod"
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
WaitTicks = function(ticks) assert(ticks == 50) end
LOG = function(message) table.insert(logs, message) end
WARN = function(message) table.insert(logs, message) end
"""


JOB_MOCKS = r"""
ArmyBrains = {
    [1] = { BaseManagers = {}, Engineers = {}, Structures = {} },
    [2] = { BaseManagers = {}, Engineers = {}, Structures = {} },
}
ArmyBrains[1].GetListOfUnits = function(self, category)
    if category == categories.STRUCTURE then
        return self.Structures
    end
    return self.Engineers
end
ArmyBrains[2].GetListOfUnits = function(self, category)
    if category == categories.STRUCTURE then
        return self.Structures
    end
    return self.Engineers
end

repairCalls = {}
guardCalls = {}
buildCalls = {}
-- v52: an in-place upgrade is ordered ON the structure itself (engine/Sim.lua
-- IssueUpgrade), never as a build order from an engineer: FA engineers do not
-- carry upgrade blueprints in their build menu.
upgradeCalls = {}
moveCalls = 0
clearCalls = 0
lastMovePosition = false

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
    assert(table.getn(unit.Queue) == 0, "repair must start from an empty queue")
    table.insert(repairCalls, { Unit = unit, Target = target })
    return pushOrder(unit, 9)
end

IssueGuard = function(units, target)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 0, "guard must start from an empty queue")
    table.insert(guardCalls, { Unit = unit, Target = target })
    return pushOrder(unit, 6)
end

IssueBuildMobile = function(units, position, blueprintId, buildTable)
    local unit = units[1]
    assert(type(buildTable) == "table", "IssueBuildMobile needs a table argument")
    assert(table.getn(unit.Queue) == 0, "build must start from an empty queue")
    table.insert(buildCalls, {
        Unit = unit,
        Position = { position[1], position[2], position[3] },
        BlueprintId = blueprintId,
        BuildTable = buildTable,
    })
    return pushOrder(unit, 7, { x = position[1], z = position[3] })
end

IssueUpgrade = function(units, blueprintId)
    local unit = units[1]
    assert(type(units) == "table", "IssueUpgrade takes a list of structures")
    assert(type(blueprintId) == "string", "IssueUpgrade takes a blueprint id")
    table.insert(upgradeCalls, { Unit = unit, BlueprintId = blueprintId })
    -- The engine turns the structure into a construction site of the new tier.
    unit.Built = true
    unit.Work = 0
    return { commandType = 20, blueprintId = blueprintId }
end

IssueMove = function(units, position)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 0, "IssueMove must not replace pre-existing orders")
    moveCalls = moveCalls + 1
    lastMovePosition = { position[1], position[2], position[3] }
    return pushOrder(unit, 2, { x = position[1], y = position[2], z = position[3] })
end

IssueClearCommands = function(units)
    local unit = units[1]
    assert(table.getn(unit.Queue) == 1, "only a single owned order may be cleared")
    clearCalls = clearCalls + 1
    unit.Queue = {}
    unit.Idle = true
end

local nextEngineerId = 100
makeJobEngineer = function(position, opts)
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
    function unit:GetCommandQueue() return self.Queue end
    function unit:IsIdleState() return self.Idle end
    function unit:IsUnitState(state) return self.States[state] == true end
    function unit:GetGuardedUnit() return self.Guarded end
    function unit:CanPathTo(target) self.PathTarget = target return true end
    function unit:CanBuild(blueprintId)
        if self.Buildables ~= nil then
            return self.Buildables[blueprintId] == true
        end
        return true
    end
    function unit:GetPosition() return self.Position end
    function unit:GetBlueprint() return self.Blueprint end
    return unit
end

local nextStructureId = 500
makeStructure = function(position, opts)
    opts = opts or {}
    nextStructureId = nextStructureId + 1
    local unit = {
        Army = opts.Army or 1,
        Kind = "structure",
        Position = position,
        Dead = opts.Dead or false,
        EntityId = tostring(nextStructureId),
        Blueprint = { BlueprintId = opts.Bp or "ueb9901" },
        Health = opts.Hp or 100,
        MaxHealth = opts.MaxHp or 100,
        Built = opts.Built or false,
        Work = opts.Progress or 0,
        ShieldRatio = opts.ShieldRatio,
        ShieldOn = opts.ShieldOn,
    }
    -- v64: the parking ring reads the real dome size from the blueprint; FAF's
    -- ShieldSize is the diameter of the bubble (lua/shield.lua: radius = Size/2).
    if opts.ShieldSize then
        unit.Blueprint.Defense = { Shield = { ShieldSize = opts.ShieldSize } }
    end
    -- v38: shield generators carry FAF's MyShield and answer GetShieldRatio /
    -- ShieldIsOn exactly like the engine's lua/sim/Unit.lua does.
    if opts.Shield then
        unit.MyShield = { ShieldType = "Bubble" }
        function unit:ShieldIsOn() return self.ShieldOn ~= false end
        function unit:GetShieldRatio() return self.ShieldRatio == nil and 1 or self.ShieldRatio end
    end
    function unit:GetPosition() return self.Position end
    function unit:GetBlueprint() return self.Blueprint end
    function unit:GetHealth() return self.Health end
    function unit:GetMaxHealth() return self.MaxHealth end
    function unit:IsBeingBuilt() return self.Built end
    function unit:GetWorkProgress() return self.Work end
    -- FAF Sim units expose AddUnitCallback/DoUnitCallbacks (lua/sim/Unit.lua);
    -- the reuse-detection in E5 hangs off "OnReclaimed".
    function unit:AddUnitCallback(fn, kind)
        self.Callbacks = self.Callbacks or {}
        self.Callbacks[kind] = self.Callbacks[kind] or {}
        table.insert(self.Callbacks[kind], fn)
    end
    return unit
end

fireUnitCallback = function(unit, kind, param)
    for _, callback in pairs((unit.Callbacks or {})[kind] or {}) do
        callback(unit, param)
    end
end

jobSnapshot = function()
    return GetJobsSnapshot()
end
jobMetrics = function()
    return GetJobsMetrics()
end
domainJobList = function(snapshot)
    return snapshot.Domains["1"].Jobs
end
"""


RECT = """
local rectangle = {
    { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
}
Create({ Active = true, Polygon = rectangle })
"""


class DomainJobsTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_damaged_structure_gets_repair_job_and_nearest_engineer(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 50, MaxHealth = 100 })
            near = makeJobEngineer({ 12, 0, 12 })
            far = makeJobEngineer({ 28, 0, 28 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { far, near }

            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RepairCreated == 1, "repair job must be created")
            assert(metrics.Assigned == 1, "exactly one worker starts the job")
            assert(table.getn(repairCalls) == 1)
            assert(repairCalls[1].Target == damaged)

            local jobs = domainJobList(jobSnapshot())
            assert(table.getn(jobs) == 1)
            assert(jobs[1].Kind == "repair")
            assert(jobs[1].Workers == 1)
            assert(jobs[1].HasTarget == true)

            -- nearest free engineer was chosen over the far one
            assert(repairCalls[1].Unit == near)

            -- lifecycle state is published to Sync for the UI
            local lastJobs
            for index = 1, table.getn(Sync.FafBaseDomainsE2) do
                local event = Sync.FafBaseDomainsE2[index]
                if event.Action == "jobs" then
                    lastJobs = event
                end
            end
            assert(lastJobs ~= nil, "job state must reach Sync")
            assert(lastJobs.Metrics.RepairCreated == 1)
            assert(table.getn(lastJobs.Domains["1"].Jobs) == 1)
        """)

    def test_completed_repair_releases_worker_and_walks_it_home(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 50, MaxHealth = 100 })
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            assert(jobMetrics().Assigned == 1)
            assert(engineer.Idle == false, "worker is busy with the job")

            damaged.Health = 100
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.Completed == 1, "job completes at full health")
            assert(metrics.Released == 1)
            assert(clearCalls == 1, "the owned repair order was cleared")
            assert(moveCalls == 1, "worker walked home")
            local homeX = lastMovePosition[1] - 20
            local homeZ = lastMovePosition[3] - 20
            assert(math.sqrt(homeX * homeX + homeZ * homeZ) < 13,
                "home is a parking slot on the domain centre ring")
            assert(table.getn(engineer.Queue) == 1)
            assert(engineer.Queue[1].commandType == 2)

            local jobs = domainJobList(jobSnapshot())
            assert(table.getn(jobs) == 0, "no jobs remain after completion")
        """)

    def test_destroyed_structure_spawns_rebuild_through_full_lifecycle(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()  -- baseline snapshot, nothing damaged
            assert(jobMetrics().RebuildCreated == 0)

            ArmyBrains[1].Structures = {}  -- structure destroyed
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 1, "vanished structure is rebuilt")
            assert(table.getn(buildCalls) == 1)
            assert(buildCalls[1].Position[1] == 15 and buildCalls[1].Position[3] == 15)
            assert(buildCalls[1].BlueprintId == "ueb9901")
            assert(type(buildCalls[1].BuildTable) == "table")

            -- foundation appears at the ordered position: chain re-attaches
            local foundation = makeStructure(
                { 15, 0, 15 }, { Built = true, Progress = 0.1, Bp = "ueb9901" }
            )
            ArmyBrains[1].Structures = { foundation }
            RosterTick()

            local jobs = domainJobList(jobSnapshot())
            assert(table.getn(jobs) == 1)
            assert(jobs[1].Kind == "rebuild")
            assert(jobs[1].HasTarget == true, "foundation attached to the job")
            assert(jobs[1].Workers == 1)
            assert(table.getn(guardCalls) == 0,
                "the original builder keeps its build order")

            foundation.Built = false  -- construction finished
            RosterTick()

            metrics = jobMetrics()
            assert(metrics.Completed == 1, "rebuild completes with the foundation")
            assert(moveCalls == 1, "builder walked home")
            assert(table.getn(domainJobList(jobSnapshot())) == 0)
        """)

    def test_wall_segment_just_outside_the_domain_edge_is_still_maintained(self):
        """game_28256372: one wall segment of a perimeter line stayed destroyed.

        Wall rows stand on the zone border, so half the segments sit a few
        tenths of a metre outside the rectangle and used to be invisible to the
        scan: never repaired, never rebuilt. A two-metre margin covers them
        while something further out stays untouched.
        """
        lua = self.runtime()
        lua.execute(RECT + r"""
            edgeWall = makeStructure({ 30.5, 0, 20 }, { Hp = 50 })
            farWall = makeStructure({ 34, 0, 20 }, { Hp = 50 })
            engineer = makeJobEngineer({ 20, 0, 20 })
            ArmyBrains[1].Structures = { edgeWall, farWall }
            ArmyBrains[1].Engineers = { engineer }

            for tick = 1, 20 do RosterTick() end

            assert(jobMetrics().RepairCreated == 1, "only the border wall is tracked")
            assert(repairCalls[1].Target == edgeWall, "the wall on the border is repaired")

            -- The same tolerance makes it rebuildable after it is destroyed.
            ArmyBrains[1].Structures = { farWall }
            for tick = 1, 20 do RosterTick() end
            assert(jobMetrics().RebuildCreated == 1, "the border wall is rebuilt as well")
        """)

    def test_cancelled_owner_construction_is_not_resurrected_and_is_explained(self):
        """A build the owner cancelled (never finished, not ours) stays gone.

        It must not come back, but the log has to say so once instead of leaving
        the player wondering why a vanished structure was ignored.
        """
        lua = self.runtime()
        lua.execute(RECT + r"""
            foundation = makeStructure({ 15, 0, 15 }, { Built = true, Progress = 0.1 })
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { foundation }
            ArmyBrains[1].Engineers = { engineer }

            for tick = 1, 20 do RosterTick() end   -- seen under construction only
            assert(jobMetrics().RebuildCreated == 0)

            ArmyBrains[1].Structures = {}          -- owner cancelled it
            for tick = 1, 20 do RosterTick() end

            assert(jobMetrics().RebuildCreated == 0,
                "an unfinished foreign build is not resurrected")
            assert(jobMetrics().UnfinishedVanished == 1,
                "the skip is counted for diagnostics")

            local explained = false
            for _, message in pairs(logs) do
                if string.find(message, "never finished", 1, true) then
                    explained = true
                end
            end
            assert(explained, "the log explains the skip once")
        """)

    def test_domains_are_no_longer_capped_per_army_or_in_total(self):
        """v21 removed MaximumDomains/MaximumDomainsPerArmy: the player decides
        how many areas to mark, the cost simply grows with each domain."""
        lua = self.runtime()
        lua.execute(r"""
            local expected = 20
            sourceArmy = 1
            for index = 1, expected do
                local x = 5 + (index - 1) * 4
                Create({ Active = true, Polygon = {
                    { x, 0, 5 }, { x + 4, 0, 5 }, { x + 4, 0, 9 }, { x, 0, 9 },
                } })
            end

            sourceArmy = 2
            for index = 1, expected do
                local x = 5 + (index - 1) * 4
                Create({ Active = true, Polygon = {
                    { x, 0, 20 }, { x + 4, 0, 20 }, { x + 4, 0, 24 }, { x, 0, 24 },
                } })
            end

            local byArmy = { [1] = 0, [2] = 0 }
            local upserts = 0
            for _, event in pairs(Sync.FafBaseDomainsE2) do
                if event.Action == "upsert" then
                    upserts = upserts + 1
                    local owner = event.Domain.Owner
                    byArmy[owner] = (byArmy[owner] or 0) + 1
                end
            end

            assert(byArmy[1] == expected,
                "an army is no longer stopped at 16 domains")
            assert(byArmy[2] == expected,
                "a second army gets its own unlimited allowance")
            assert(upserts == expected * 2)
            for _, warning in pairs(warnings or {}) do
                assert(string.find(warning, "creation limit", 1, true) == nil)
            end
        """)

    def test_player_started_construction_is_ignored_exactly_once(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            playerBuild = makeStructure(
                { 15, 0, 15 }, { Built = true, Progress = 0.05 }
            )
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { playerBuild }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.ArchitectSkipped == 1, "external build recorded once")
            assert(metrics.AssistCreated == 0, "no assist job for the player's build")
            assert(metrics.RebuildCreated == 0)
            assert(table.getn(guardCalls) == 0)
            assert(table.getn(buildCalls) == 0)
            assert(table.getn(domainJobList(jobSnapshot())) == 0)

            RosterTick()
            assert(jobMetrics().ArchitectSkipped == 1,
                "skip is counted once, not every scan")
        """)

    def test_stalled_repair_escalates_up_to_the_per_job_cap(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 50, MaxHealth = 100 })
            damaged.Repairers = {}
            engineerA = makeJobEngineer({ 14, 0, 14 }) -- already within 2m, but NOT repairing yet!
            engineerB = makeJobEngineer({ 16, 0, 16 })
            engineerC = makeJobEngineer({ 20, 0, 20 })
            engineerD = makeJobEngineer({ 24, 0, 24 })
            for _, eng in pairs({ engineerA, engineerB, engineerC, engineerD }) do
                eng.FocusUnit = nil
                function eng:GetFocusUnit() return self.FocusUnit end
            end
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineerA, engineerB, engineerC, engineerD }

            RosterTick()
            assert(jobMetrics().Assigned == 1, "solo worker starts the repair")
            assert(table.getn(repairCalls) == 1)
            local firstWorker = repairCalls[1].Unit

            -- Even standing close, while Moving / before OnStartRepair engages,
            -- escalation MUST NOT fire no matter how many ticks elapse.
            firstWorker.States.Moving = true
            for _ = 1, 20 do RosterTick() end
            assert(jobMetrics().Escalations == 0,
                "never escalate repair before actual repair starts")
            assert(domainJobList(jobSnapshot())[1].Workers == 1)

            -- Stopped moving, still obstructed (Repairers empty, FocusUnit nil):
            firstWorker.States.Moving = false
            for _ = 1, 20 do RosterTick() end
            assert(jobMetrics().Escalations == 0,
                "proximity alone must not trigger repair assist")

            -- Actual repair begins (OnStartRepair sets Repairers + Repairing + FocusUnit):
            firstWorker.States.Repairing = true
            firstWorker.FocusUnit = damaged
            damaged.Repairers[firstWorker.EntityId] = firstWorker
            RosterTick() -- records WorkStartedTick
            assert(domainJobList(jobSnapshot())[1].Workers == 1,
                "remains solo when repair just started")

            -- Stalling across RepairStallWindowScans adds at most +1 weak helper (cap = 2):
            for _ = 1, 4 do RosterTick() end
            local metrics = jobMetrics()
            local jobs = domainJobList(jobSnapshot())
            assert(metrics.Escalations == 1, "stalled active repair gets +1 weak assist")
            assert(jobs[1].Workers == 2)

            -- Even if both workers actively repair and stall forever, repair never exceeds 2:
            local secondWorker = repairCalls[2].Unit
            secondWorker.States.Repairing = true
            secondWorker.FocusUnit = damaged
            damaged.Repairers[secondWorker.EntityId] = secondWorker
            for _ = 1, 50 do RosterTick() end
            metrics = jobMetrics()
            jobs = domainJobList(jobSnapshot())
            assert(jobs[1].Workers == 2, "repair cap (2) is never exceeded")
            assert(metrics.Escalations == 1, "weak repair escalation stops at 2")
            assert(table.getn(repairCalls) == 2)
        """)

    def test_stalled_rebuild_escalates_up_to_four_after_foundation_starts(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, { Bp = "ueb2301" })
            e1 = makeJobEngineer({ 14, 0, 14 })
            e2 = makeJobEngineer({ 16, 0, 16 })
            e3 = makeJobEngineer({ 18, 0, 18 })
            e4 = makeJobEngineer({ 20, 0, 20 })
            e5 = makeJobEngineer({ 22, 0, 22 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { e1, e2, e3, e4, e5 }

            RosterTick() -- baseline snapshot
            ArmyBrains[1].Structures = {}
            RosterTick() -- rebuild created, 1 builder ordered

            -- Before foundation is placed, rebuild never escalates beyond 1 builder:
            for _ = 1, 10 do RosterTick() end
            assert(domainJobList(jobSnapshot())[1].Workers == 1)
            assert(jobMetrics().Escalations == 0)

            -- Foundation placed; active construction ramps up to MaxWorkersPerRebuildJob (4):
            local foundation = makeStructure(
                { 15, 0, 15 }, { Built = true, Progress = 0.1, Bp = "ueb2301" }
            )
            ArmyBrains[1].Structures = { foundation }
            for _ = 1, 20 do RosterTick() end
            local jobs = domainJobList(jobSnapshot())
            assert(jobs[1].Workers == 4, "rebuild escalates up to 4 workers")
            assert(jobMetrics().Escalations == 3)
        """)

    def test_job_tick_budget_and_domain_worker_cap_bound_the_engine(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local structures = {}
            local engineers = {}
            for index = 1, 10 do
                table.insert(structures, makeStructure({ 11 + index, 0, 12 }, {
                    Hp = 40, MaxHealth = 100,
                }))
                table.insert(engineers, makeJobEngineer({ 11 + index, 0, 20 }))
            end
            ArmyBrains[1].Structures = structures
            ArmyBrains[1].Engineers = engineers

            -- tick 1: the scan sees everything (creation is cheap and capped
            -- by MaxJobsPerDomain), while worker assignment stops at the
            -- domain-wide JobWorkerCap=6 and the pass stops at JobTickBudget=8.
            RosterTick()
            local metrics = jobMetrics()
            assert(metrics.RepairCreated == 10, "scan sees every damaged structure")
            assert(metrics.Assigned == 6, "domain JobWorkerCap (6) binds first")
            assert(metrics.BudgetHits >= 1, "budget overflow is measurable")
            local snapshot = jobSnapshot()
            assert(snapshot.Domains["1"].JobWorkers == 6)
            assert(table.getn(domainJobList(snapshot)) == 10)

            -- tick 2: every structure is repaired; completion is a state
            -- transition too, so only JobTickBudget=8 jobs finish this tick.
            for _, structure in pairs(structures) do
                structure.Health = 100
            end
            RosterTick()
            metrics = jobMetrics()
            assert(metrics.Completed == 8, "budget caps completions per tick")
            assert(metrics.BudgetHits >= 2, "second pass hit the budget again")
            assert(table.getn(domainJobList(jobSnapshot())) == 2,
                "two jobs wait for the next tick")

            RosterTick()
            metrics = jobMetrics()
            assert(metrics.Completed == 10, "remaining jobs finish next tick")
            assert(table.getn(domainJobList(jobSnapshot())) == 0)
        """)

    def test_staff_click_on_construction_delegates_to_anchor_job(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            playerBuild = makeStructure(
                { 15, 0, 15 }, { Built = true, Progress = 0.02 }
            )
            engineer = makeJobEngineer({ 14, 0, 14 })
            ArmyBrains[1].Structures = { playerBuild }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()  -- baseline: external build noted, no jobs
            assert(jobMetrics().ArchitectSkipped == 1)

            AssignSelected({ Position = { 15.5, 0, 15 } }, { engineer })

            local metrics = jobMetrics()
            assert(metrics.AnchorCreated == 1, "click creates an anchor job")
            assert(metrics.AssistCreated == 1)
            assert(table.getn(guardCalls) == 1, "engineer assists via guard")
            assert(moveCalls == 0, "delegated units are not moved to the click")

            local jobs = domainJobList(jobSnapshot())
            assert(table.getn(jobs) == 1)
            assert(jobs[1].Kind == "assist")
            assert(jobs[1].Anchor == true)
            assert(jobs[1].Workers == 1)

            -- the anchor keeps ownership on later scans (no duplicate skip)
            RosterTick()
            metrics = jobMetrics()
            assert(metrics.ArchitectSkipped == 1, "anchor overrides the filter")
            assert(metrics.AssistCreated == 1)

            playerBuild.Built = false
            RosterTick()
            metrics = jobMetrics()
            assert(metrics.Completed == 1, "anchor job completes with the build")
            assert(moveCalls == 1, "worker walked home afterwards")
        """)

    def test_domain_removal_publishes_emptied_jobs_snapshot(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 50, MaxHealth = 100 })
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            assert(jobMetrics().RepairCreated == 1)

            RemoveAtPosition({ Position = { 15, 0, 15 } })

            local lastJobs
            for index = 1, table.getn(Sync.FafBaseDomainsE2) do
                local event = Sync.FafBaseDomainsE2[index]
                if event.Action == "jobs" then
                    lastJobs = event
                end
            end
            assert(lastJobs ~= nil,
                "domain removal must publish a jobs snapshot immediately")
            assert(lastJobs.Domains["1"] == nil,
                "the removed domain disappears from the snapshot at once")
            assert(type(lastJobs.Metrics) == "table")
            assert(table.getn(engineer.Queue) == 0,
                "the owned repair order was cleared with the job")
        """)


    def test_explicit_staff_member_works_jobs(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            structure = makeStructure({ 15, 0, 15 }, { Hp = 40 })
            engineer = makeJobEngineer({ 15, 0, 15 })
            ArmyBrains[1].Structures = { structure }
            ArmyBrains[1].Engineers = { engineer }

            AssignSelected({ Position = { 15, 0, 15 } }, { engineer })
            -- Explicit membership used to exclude the unit from job candidacy
            -- (game_28251918: 32 idle staffed engineers never worked).
            engineer.Queue = {}
            engineer.Idle = true

            RosterTick()
            local metrics = jobMetrics()
            assert(metrics.RepairCreated == 1, "repair job created")
            assert(metrics.Assigned == 1,
                "an explicit staff member must be eligible as a job worker")
        """)

    def test_escalation_waits_for_a_worker_to_arrive(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 40, MaxHealth = 100 })
            -- both inside the domain (auto-recruit leaves them standing) and
            -- both far from the target: the assigned one is travelling, the
            -- other stays a free helper-in-waiting
            engineer = makeJobEngineer({ 10, 0, 29 })
            helper = makeJobEngineer({ 29, 0, 29 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineer, helper }

            RosterTick()   -- job created, one worker assigned but far away
            assert(jobMetrics().Assigned == 1)

            for _ = 1, 520 do RosterTick() end
            assert(jobMetrics().Escalations == 0,
                "no helper while the only worker is still travelling")

            engineer.Position = { 15, 0, 15 }
            for _ = 1, 520 do RosterTick() end
            assert(jobMetrics().Escalations == 1,
                "helper once a started worker stalls past the window")
        """)

    def test_candidate_rejections_are_counted(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 40 })
            engineer = makeJobEngineer({ 14, 0, 14 })
            engineer.Idle = false
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            local m = jobMetrics()
            assert(m.Assigned == 0)
            assert(m.RejectNotIdle >= 1, "busy candidate counted by reason")
            assert(jobSnapshot().Metrics.Rejects >= 1, "reject total published")
        """)

    def test_repair_without_workers_is_flagged_external(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            damaged = makeStructure({ 15, 0, 15 }, { Hp = 40, MaxHealth = 100 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = {}

            RosterTick()             -- job created, baseline recorded, nobody assigned
            damaged.Health = 70      -- hp rises while no worker of ours holds the job
            RosterTick()

            local m = jobMetrics()
            assert(m.Assigned == 0)
            assert(m.ExternalRepair >= 1, "external progress flagged")
        """)

    def test_rebuild_creation_is_sub_capped(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local structures = {}
            for index = 1, 11 do
                table.insert(structures, makeStructure({ 11 + index, 0, 12 }))
            end
            ArmyBrains[1].Structures = structures
            RosterTick()  -- snapshot of 11 intact structures

            ArmyBrains[1].Structures = {}
            RosterTick()  -- all 11 vanished at once

            local snap = jobSnapshot()
            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 8,
                "active rebuild creation stops at MaxRebuildJobsPerDomain (8)")
            assert(table.getn(domainJobList(snap)) == 8)
            assert(snap.Domains["1"].PendingRebuilds == 3,
                "overflow destroyed structures wait in PendingRebuilds instead of vanishing")

            -- Complete the first batch (fast completed structures appear on those 8 spots):
            local rebuilt = {}
            for index = 1, 8 do
                table.insert(rebuilt, makeStructure({ 11 + index, 0, 12 }))
            end
            ArmyBrains[1].Structures = rebuilt
            RosterTick() -- completes first 8
            RosterTick() -- drains remaining 3 from PendingRebuilds into active rebuilds

            snap = jobSnapshot()
            assert(jobMetrics().RebuildCreated == 11,
                "all 11 vanished structures eventually get rebuild jobs")
            assert(snap.Domains["1"].PendingRebuilds == 0)
        """)

    def test_repair_creation_wins_slots_over_rebuild_flood(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- Rebuild now has strict priority over repair for job slots:
            local intact = {}
            for index = 1, 8 do
                table.insert(intact, makeStructure({ 12 + index, 0, 12 }))
            end
            ArmyBrains[1].Structures = intact
            RosterTick()  -- snapshot: eight intact structures

            local damaged = {}
            for index = 1, 8 do
                table.insert(damaged,
                    makeStructure({ 12 + index, 0, 20 }, { Hp = 40 }))
            end
            ArmyBrains[1].Structures = damaged  -- old eight gone, eight new damaged
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 8,
                "rebuild jobs take slots FIRST before repair scan runs")
            assert(metrics.RepairCreated == 4,
                "repairs fill only the four slots left after rebuilds")

            -- Even if 12 repairs already fill MaxJobsPerDomain, a vanished
            -- structure evicts a repair slot so rebuild is never starved.
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            local twelveDamaged = {}
            for index = 1, 12 do
                table.insert(twelveDamaged,
                    makeStructure({ 11 + index, 0, 14 }, { Hp = 40 }))
            end
            local vitalGenerator = makeStructure({ 25, 0, 25 }, { Bp = "urb1301" })
            table.insert(twelveDamaged, vitalGenerator)
            ArmyBrains[1].Structures = twelveDamaged
            RosterTick() -- 12 repair slots full, vitalGenerator intact in snapshot

            local afterBlast = {}
            for index = 1, 12 do
                table.insert(afterBlast, twelveDamaged[index])
            end
            ArmyBrains[1].Structures = afterBlast -- vitalGenerator vanished!
            RosterTick()

            local hasVitalRebuild = false
            for _, job in pairs(jobSnapshot().Domains["2"].Jobs) do
                if job.Kind == "rebuild" and job.Key == "rebuild:25:25" then
                    hasVitalRebuild = true
                end
            end
            assert(hasVitalRebuild,
                "vanished structure evicts a repair slot when MaxJobsPerDomain is full")
        """)

    def test_repair_jobs_get_workers_before_rebuild_jobs(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- Rebuild now claims workers FIRST ahead of repair, and preempts
            -- busy repair workers when a new rebuild has no free engineer:
            local damaged = {}
            for index = 1, 6 do
                table.insert(damaged,
                    makeStructure({ 12 + index, 0, 12 }, { Hp = 40 }))
            end
            local intact = {}
            for index = 1, 4 do
                table.insert(intact, makeStructure({ 12 + index, 0, 20 }))
            end
            local all = {}
            for _, unit in pairs(damaged) do table.insert(all, unit) end
            for _, unit in pairs(intact) do table.insert(all, unit) end
            ArmyBrains[1].Structures = all
            RosterTick()  -- six repair jobs, no engineers yet
            assert(jobMetrics().RepairCreated == 6)

            ArmyBrains[1].Structures = damaged  -- four intact vanished
            for index = 1, 10 do
                table.insert(ArmyBrains[1].Engineers,
                    makeJobEngineer({ 14, 0, 14 + index }))
            end
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 4, "four vanished structures")
            local repairWorkers, rebuildWorkers = 0, 0
            for _, job in pairs(domainJobList(jobSnapshot())) do
                if job.Kind == "repair" then
                    repairWorkers = repairWorkers + job.Workers
                elseif job.Kind == "rebuild" then
                    rebuildWorkers = rebuildWorkers + job.Workers
                end
            end
            assert(rebuildWorkers == 4,
                "rebuild pass claims workers FIRST ahead of repair")
            assert(repairWorkers == 2,
                "repair receives only the remaining 2 slots of JobWorkerCap (6)")

            -- Now verify preemption: when only 2 engineers exist in total and
            -- BOTH are already repairing damaged structures, a newly destroyed
            -- turret preempts one repair worker onto rebuild!
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            local wallA = makeStructure({ 14, 0, 14 }, { Hp = 60 })
            local wallB = makeStructure({ 16, 0, 14 }, { Hp = 60 })
            local turret = makeStructure({ 20, 0, 20 }, { Bp = "urb2301" })
            local onlyA = makeJobEngineer({ 14, 0, 15 })
            local onlyB = makeJobEngineer({ 16, 0, 15 })
            ArmyBrains[1].Structures = { wallA, wallB, turret }
            ArmyBrains[1].Engineers = { onlyA, onlyB }
            RosterTick() -- both engineers busy repairing wallA & wallB

            ArmyBrains[1].Structures = { wallA, wallB } -- turret destroyed!
            RosterTick()

            local d2Rebuilds = 0
            for _, job in pairs(jobSnapshot().Domains["2"].Jobs) do
                if job.Kind == "rebuild" then
                    d2Rebuilds = d2Rebuilds + job.Workers
                end
            end
            assert(d2Rebuilds == 1,
                "busy repair worker is safely preempted so rebuild starts immediately")
        """)

    def test_faf_nil_returning_issue_commands_do_not_swarm_engineers(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- Exact reproduction of game_28255170: in real FAF, Moho IssueRepair /
            -- IssueGuard and SimHooks IssueBuildMobile return nil, and
            -- IssueBuildMobile takes ~3 ticks before populating GetCommandQueue().
            IssueRepair = function(units, target)
                local unit = units[1]
                assert(table.getn(unit.Queue) == 0)
                table.insert(repairCalls, { Unit = unit, Target = target })
                pushOrder(unit, 20)
                return nil
            end
            IssueBuildMobile = function(units, position, blueprintId, buildTable)
                local unit = units[1]
                assert(table.getn(unit.Queue) == 0)
                table.insert(buildCalls, {
                    Unit = unit,
                    Position = { position[1], position[2], position[3] },
                    BlueprintId = blueprintId,
                    BuildTable = buildTable,
                })
                -- Simulate 3-tick delayed queue population: empty on issuance tick!
                unit.Idle = false
                unit.DelayedBuildToken = {}
                return nil
            end

            local damaged = makeStructure({ 15, 0, 15 }, { Hp = 50 })
            local doomed = makeStructure({ 22, 0, 22 }, { Bp = "urb2301" })
            ArmyBrains[1].Structures = { damaged, doomed }
            for index = 1, 8 do
                table.insert(ArmyBrains[1].Engineers,
                    makeJobEngineer({ 14 + index, 0, 18 }))
            end

            RosterTick() -- damaged gets 1 solo repairer (NOT all 8 engineers!)
            assert(table.getn(repairCalls) == 1,
                "nil-returning IssueRepair must send 1 solo engineer, never swarm all 8")
            assert(jobMetrics().Assigned == 1)

            -- Destroy doomed structure -> nil-returning delayed IssueBuildMobile:
            ArmyBrains[1].Structures = { damaged }
            RosterTick()
            assert(table.getn(buildCalls) == 1,
                "nil-returning IssueBuildMobile must send 1 builder, never swarm")
            local builder = buildCalls[1].Unit
            -- 3 ticks later in Sim, C++ populates GetCommandQueue():
            builder.Queue = { { _c_object = builder.DelayedBuildToken, commandType = 8 } }
            RosterTick()
            assert(table.getn(buildCalls) == 1, "builder stays bound across scans")
        """)

    def test_upgraded_structure_rebuild_and_peaceful_upgrade_suppression(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            __blueprints = {
                urb4207 = { General = { UpgradesFrom = "urb4206" } },
                urb4206 = { General = { UpgradesFrom = "urb4205" } },
                urb4205 = { General = { UpgradesFrom = "urb4204" } },
                urb4204 = { General = { UpgradesFrom = "urb4202" } },
                urb1202 = { General = { UpgradesFrom = "urb1103" } },
            }

            local shieldEd5 = makeStructure({ 16, 0, 16 }, { Bp = "urb4207" })
            local mexT1 = makeStructure({ 24, 0, 24 }, { Bp = "urb1103" })
            local engT1 = makeJobEngineer({ 15, 0, 15 })
            engT1.CanBuild = function(self, bp) return bp == "urb1103" end
            local engT2 = makeJobEngineer({ 15.5, 0, 15.5 }) -- closer than T3, but 4 hops down
            engT2.CanBuild = function(self, bp) return bp == "urb4202" end
            local engT3 = makeJobEngineer({ 20, 0, 20 }) -- 1 hop down (urb4206)
            engT3.CanBuild = function(self, bp) return bp == "urb4206" end

            ArmyBrains[1].Structures = { shieldEd5, mexT1 }
            ArmyBrains[1].Engineers = { engT1, engT2, engT3 }
            RosterTick() -- baseline snapshot

            -- 1) mexT1 peacefully upgrades in-place to mexT2 at (24, 24), while
            --    shieldEd5 is destroyed by enemy fire at (16, 16):
            local mexT2 = makeStructure(
                { 24, 0, 24 }, { Bp = "urb1202", Built = true, Progress = 0.2 }
            )
            ArmyBrains[1].Structures = { mexT2 }
            RosterTick()

            assert(jobMetrics().RebuildCreated == 1,
                "peaceful mex upgrade suppressed; only destroyed ED5 shield rebuilt")
            assert(table.getn(buildCalls) == 1)
            assert(buildCalls[1].Unit == engT3,
                "T3 engineer (1 downgrade hop urb4206) preferred over closer T2 (4 hops urb4202)")
            assert(buildCalls[1].BlueprintId == "urb4206")
        """)

    def test_fast_rebuild_orphaned_foundation_repair_and_manual_override(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local wall = makeStructure({ 15, 0, 15 }, { Bp = "urb5101" })
            local pgen = makeStructure({ 22, 0, 22 }, { Bp = "urb1301" })
            local e1 = makeJobEngineer({ 14, 0, 14 })
            local e2 = makeJobEngineer({ 21, 0, 21 })
            local e3 = makeJobEngineer({ 25, 0, 25 })
            ArmyBrains[1].Structures = { wall, pgen }
            ArmyBrains[1].Engineers = { e1, e2, e3 }
            RosterTick() -- baseline

            ArmyBrains[1].Structures = {}
            RosterTick() -- 2 rebuilds created
            assert(jobMetrics().RebuildCreated == 2)

            -- 1) Wall finishes completely between two 5s scans (never seen as BeingBuilt),
            --    while pgen has a half-built foundation whose primary builder dies:
            local finishedWall = makeStructure({ 15, 0, 15 }, { Bp = "urb5101", Built = false })
            local halfPgen = makeStructure(
                { 22, 0, 22 }, { Bp = "urb1301", Built = true, Progress = 0.4 }
            )
            e2.Dead = true
            ArmyBrains[1].Structures = { finishedWall, halfPgen }
            RosterTick()

            assert(jobMetrics().Completed == 1,
                "fast <5s wall rebuild completes even when never observed BeingBuilt")
            assert(table.getn(guardCalls) == 0,
                "orphaned rebuild foundation must NOT use IssueGuard")
            assert(table.getn(repairCalls) == 1 and repairCalls[1].Target == halfPgen,
                "orphaned rebuild foundation resumes via IssueRepair so FA finishes it")

            -- 2) Player manually overrides e3 with a custom Move order: mod must
            --    preserve player's queue and detach e3 cleanly.
            local resumer = repairCalls[1].Unit
            local playerToken = {}
            resumer.Queue = { { _c_object = playerToken, commandType = 2, x = 80, y = 0, z = 80 } }
            RosterTick()
            assert(table.getn(resumer.Queue) == 1 and resumer.Queue[1]._c_object == playerToken,
                "player's manual command is never cleared")
        """)

    def test_wall_line_rebuilds_are_not_stolen_by_adjacent_walls_or_turrets(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- Exact reproduction of game_28255509: 1x1 Cybran walls (urb5101)
            -- sit on .5 coordinates 1.0 m apart, with a 2x2 turret on .0
            -- coordinates 0.5 m away on each axis.
            local w1 = makeStructure({ 14.5, 0, 14.5 }, { Bp = "urb5101" })
            local w2 = makeStructure({ 15.5, 0, 14.5 }, { Bp = "urb5101" })
            local w3 = makeStructure({ 16.5, 0, 14.5 }, { Bp = "urb5101" })
            local w4 = makeStructure({ 17.5, 0, 14.5 }, { Bp = "urb5101" })
            local turret = makeStructure({ 15.0, 0, 15.0 }, { Bp = "urb2301" })
            local e1 = makeJobEngineer({ 25, 0, 25 })
            local e2 = makeJobEngineer({ 26, 0, 25 })
            ArmyBrains[1].Structures = { w1, w2, w3, w4, turret }
            ArmyBrains[1].Engineers = { e1, e2 }
            RosterTick() -- baseline snapshot

            -- Destroy middle wall segments w2 and w3 while neighbours w1, w4
            -- (1.0 m away) and turret (15.0, 15.0) remain standing:
            ArmyBrains[1].Structures = { w1, w4, turret }
            RosterTick()

            assert(jobMetrics().RebuildCreated == 2,
                "both destroyed 1x1 wall segments must spawn distinct rebuild jobs")
            assert(table.getn(buildCalls) == 2,
                "both wall segments receive IssueBuildMobile orders")

            -- Engineers walk for 4 scans (20s): standing neighbour walls w1 & w4
            -- (1.0 m away) must NEVER falsely complete w2 or w3!
            for _ = 1, 4 do
                RosterTick()
            end
            assert(jobMetrics().Completed == 0,
                "standing 1.0 m neighbour walls must never auto-complete adjacent wall rebuilds")
            assert(table.getn(domainJobList(jobSnapshot())) == 2,
                "both wall rebuild jobs remain active while engineers travel")
            assert(table.getn(e1.Queue) == 1 and table.getn(e2.Queue) == 1,
                "walking engineers keep their IssueBuildMobile orders")

            -- Wall w2 finishes first as a new entity at (15.5, 14.5); it must
            -- complete ONLY rebuild:15.5:14.5 and NOT steal rebuild:16.5:14.5!
            local newW2 = makeStructure({ 15.5, 0, 14.5 }, { Bp = "urb5101" })
            ArmyBrains[1].Structures = { w1, newW2, w4, turret }
            RosterTick()
            assert(jobMetrics().Completed == 1,
                "only the rebuilt wall segment completes")
            assert(table.getn(domainJobList(jobSnapshot())) == 1,
                "adjacent unbuilt wall segment 1.0 m away stays queued until built")

            local newW3 = makeStructure({ 16.5, 0, 14.5 }, { Bp = "urb5101" })
            ArmyBrains[1].Structures = { w1, newW2, newW3, w4, turret }
            RosterTick()
            assert(jobMetrics().Completed == 2,
                "second wall segment completes once actually rebuilt")
            assert(table.getn(domainJobList(jobSnapshot())) == 0)

            -- Also verify foreign unbuildable blueprints (e.g. 8 gifted Aeon
            -- shields in a Cybran-only army) rotate behind buildable walls:
            RemoveAtPosition({ Position = { 15, 0, 15 } })
            Create({ Active = true, Polygon = {
                { 10, 0, 10 }, { 30, 0, 10 }, { 30, 0, 30 }, { 10, 0, 30 },
            } })
            local mixed = {}
            for index = 1, 8 do
                table.insert(mixed, makeStructure(
                    { 11 + index, 0, 18 }, { Bp = "uab4301" }
                ))
            end
            local cybranWall = makeStructure({ 22.5, 0, 18.5 }, { Bp = "urb5101" })
            table.insert(mixed, cybranWall)
            e1.Buildables = { urb5101 = true }
            e2.Buildables = { urb5101 = true }
            e1.Queue = {}
            e2.Queue = {}
            e1.Idle = true
            e2.Idle = true
            ArmyBrains[1].Structures = mixed
            RosterTick() -- snapshot 8 foreign shields + 1 Cybran wall

            ArmyBrains[1].Structures = {}
            RosterTick() -- 8 foreign shields take initial slots, Cybran wall in backlog, rotated in!

            local wallOrdered = false
            for index = 1, table.getn(buildCalls) do
                if buildCalls[index].BlueprintId == "urb5101"
                    and buildCalls[index].Position[1] == 22.5
                then
                    wallOrdered = true
                end
            end
            assert(wallOrdered,
                "unbuildable foreign blueprints rotate to backlog so buildable walls are built")
        """)

    def test_one_minute_rebuild_drought_scales_worker_offer_cap_one_to_one(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local structures = {}
            for index = 1, 10 do
                table.insert(structures, makeStructure(
                    { 11 + index, 0, 15 }, { Bp = "urb5101" }
                ))
            end
            local engineers = {}
            for index = 1, 14 do
                -- Far enough inside/near domain that foundation is not placed yet
                table.insert(engineers, makeJobEngineer({ 11 + index, 0, 28 }))
            end
            ArmyBrains[1].Structures = structures
            ArmyBrains[1].Engineers = engineers
            RosterTick() -- baseline snapshot of 10 structures

            -- Destroy all 10 structures at t = 0s:
            ArmyBrains[1].Structures = {}
            RosterTick()
            local snap = jobSnapshot().Domains["1"]
            assert(snap.UnrebuiltStructures == 10)
            assert(snap.JobWorkerCap == 6, "baseline cap is 6 at t=0s")
            assert(snap.JobWorkers == 6, "6 engineers assigned initially")

            -- Scans 1..11 (5s..55s < 60s): cap MUST remain 6!
            for _ = 1, 11 do
                RosterTick()
                snap = jobSnapshot().Domains["1"]
                assert(snap.JobWorkerCap == 6,
                    "offer cap must stay 6 before 1 full minute without a completed rebuild")
                assert(snap.JobWorkers == 6)
            end

            -- Scan 12 (60s = 1 minute with 0 completed rebuilds): +1 -> 7!
            RosterTick()
            snap = jobSnapshot().Domains["1"]
            assert(snap.JobWorkerCap == 7, "at 60s drought, cap increases by +1 to 7")
            assert(snap.JobWorkers == 7)

            -- Scan 13 (65s): +1 -> 8!
            RosterTick()
            snap = jobSnapshot().Domains["1"]
            assert(snap.JobWorkerCap == 8, "at 65s drought, cap increases by +1 to 8")
            assert(snap.JobWorkers == 8)

            -- Scan 14 (70s): +1 -> 9 (promotes 9th pending rebuild and staffs it)!
            RosterTick()
            snap = jobSnapshot().Domains["1"]
            assert(snap.JobWorkerCap == 9, "at 70s drought, cap increases by +1 to 9")
            assert(snap.PendingRebuilds == 1, "9th pending rebuild promoted into active jobs")
            assert(snap.JobWorkers == 9)

            -- Scan 15 (75s): +1 -> 10 (1:1 with the 10 destroyed structures)!
            RosterTick()
            snap = jobSnapshot().Domains["1"]
            assert(snap.JobWorkerCap == 10, "at 75s drought, cap reaches 1:1 (10)")
            assert(snap.PendingRebuilds == 0, "all 10 rebuilds active")
            assert(snap.JobWorkers == 10, "all 10 destroyed structures staffed 1:1")

            -- Scans 16..20 (80s..100s): even with 14 engineers available, cap
            -- NEVER exceeds 1:1 (10 destroyed structures -> max 10 offers)!
            for _ = 1, 5 do
                RosterTick()
                snap = jobSnapshot().Domains["1"]
                assert(snap.JobWorkerCap == 10,
                    "cap must never exceed 1:1 with destroyed structures")
                assert(snap.JobWorkers == 10)
            end

            -- Reconstruct 5 structures -> cap clamps down 1:1 to 6 as backlog shrinks,
            -- then reconstruct all 10 -> cap resets cleanly to baseline 6:
            local rebuilt = {}
            for index = 1, 10 do
                table.insert(rebuilt, makeStructure(
                    { 11 + index, 0, 15 }, { Bp = "urb5101" }
                ))
            end
            ArmyBrains[1].Structures = rebuilt
            RosterTick() -- completes all 10
            RosterTick() -- post-recovery clean state

            snap = jobSnapshot().Domains["1"]
            assert(snap.UnrebuiltStructures == 0)
            assert(snap.JobWorkerCap == 6, "cap resets cleanly to 6 once buildings are restored")
            assert(snap.JobWorkers == 0)
        """)

    def test_abandoned_owner_structure_finished_only_after_initial_builder_dies_and_15s_stall(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            local domainEng = makeJobEngineer({ 20, 0, 20 })
            local liveBuilder = makeJobEngineer({ 12, 0, 12 })
            liveBuilder.Idle = false
            local doomedBuilder = makeJobEngineer({ 16, 0, 16 })
            doomedBuilder.Idle = false
            local rescuerBuilder = makeJobEngineer({ 18, 0, 16 })
            rescuerBuilder.Idle = false
            local alliedBuilder = makeJobEngineer({ 24, 0, 24 }, { Army = 2 })
            alliedBuilder.Dead = true

            -- A) Owner build whose initial builder is ALIVE (paused/pulled away):
            local pausedBuild = makeStructure(
                { 12, 0, 13 }, { Built = true, Progress = 0.30, Bp = "urb2101" }
            )
            pausedBuild.originalBuilder = liveBuilder

            -- B) Allied (non-owner) build whose initial builder died:
            local alliedBuild = makeStructure(
                { 24, 0, 25 }, { Built = true, Progress = 0.50, Bp = "urb2101", Army = 2 }
            )
            alliedBuild.originalBuilder = alliedBuilder

            -- C) Owner build whose initial builder dies, then gets rescued briefly,
            --    then stalls for 15s:
            local abandonedBuild = makeStructure(
                { 16, 0, 17 }, { Built = true, Progress = 0.25, Bp = "urb2301" }
            )
            abandonedBuild.originalBuilder = doomedBuilder

            ArmyBrains[1].Structures = { pausedBuild, alliedBuild, abandonedBuild }
            ArmyBrains[1].Engineers = { domainEng, liveBuilder, doomedBuilder, rescuerBuilder }

            -- While doomedBuilder is alive, nothing is adopted even after 10 scans (50s):
            for _ = 1, 10 do
                RosterTick()
            end
            assert(jobMetrics().AbandonedAdopted == 0,
                "must never adopt while initial builder engineer is still alive")
            assert(table.getn(repairCalls) == 0)

            -- Initial builder dies! Scan K observes death at t = 0s:
            doomedBuilder.Dead = true
            RosterTick() -- t = 0s of observed dead builder
            assert(jobMetrics().AbandonedAdopted == 0)

            RosterTick() -- +5s (< 15s)
            assert(jobMetrics().AbandonedAdopted == 0)

            -- At +10s, another player engineer briefly continues construction
            -- (progress rises 0.25 -> 0.40), resetting the 15s countdown!
            abandonedBuild.Work = 0.40
            RosterTick() -- +0s from new stall point
            assert(jobMetrics().AbandonedAdopted == 0,
                "construction continuing within 15s must prevent premature takeover")

            RosterTick() -- +5s after stall
            assert(jobMetrics().AbandonedAdopted == 0, "still waiting at 5s")
            RosterTick() -- +10s after stall
            assert(jobMetrics().AbandonedAdopted == 0, "still waiting at 10s")

            -- +15s (3rd scan of zero progress with dead initial builder): ADOPTED!
            RosterTick()
            assert(jobMetrics().AbandonedAdopted == 1,
                "owner unfinished structure adopted at 15s after builder death + stall")
            assert(table.getn(repairCalls) == 1 and repairCalls[1].Target == abandonedBuild,
                "domain engineer is dispatched via IssueRepair to finish only the eligible owner build")

            -- Neither pausedBuild (live builder) nor alliedBuild (Army 2) is ever touched:
            for _ = 1, 6 do
                RosterTick()
            end
            assert(jobMetrics().AbandonedAdopted == 1,
                "paused live-builder build and allied build are never adopted")

            -- Finishing abandonedBuild completes the job and sends domainEng home:
            abandonedBuild.Built = false
            RosterTick()
            assert(jobMetrics().Completed == 1)
        """)


if __name__ == "__main__":
    unittest.main()
