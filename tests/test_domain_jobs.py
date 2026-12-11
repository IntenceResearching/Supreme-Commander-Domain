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
categories = { ENGINEER = 1, SUBCOMMANDER = 2, STRUCTURE = 10 }
import = function(path)
    if path == "/lua/SimUtils.lua" then
        return { GetCurrentCommandSourceArmy = function() return sourceArmy end }
    end
    error("unexpected import: " .. tostring(path))
end
OkayToMessWithArmy = function(army) return army == 1 or army == 2 end
GetMapSize = function() return 100, 100 end
GetSurfaceHeight = function() return 0 end
IsEntity = function(value) return type(value) == "table" and value.Exists ~= false end
EntityCategoryContains = function(category, unit)
    return unit.Kind == "engineer" or unit.Kind == "subcommander"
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
moveCalls = 0
clearCalls = 0
lastMovePosition = false

local function pushOrder(unit, commandType, extra)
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
makeJobEngineer = function(position)
    nextEngineerId = nextEngineerId + 1
    local unit = {
        Army = 1,
        Kind = "engineer",
        Queue = {},
        Position = position,
        Idle = true,
        States = {},
        EntityId = nextEngineerId,
        Blueprint = { BlueprintId = "ueb0101", TechCategory = 1 },
    }
    function unit:GetCommandQueue() return self.Queue end
    function unit:IsIdleState() return self.Idle end
    function unit:IsUnitState(state) return self.States[state] == true end
    function unit:GetGuardedUnit() return self.Guarded end
    function unit:CanPathTo(target) self.PathTarget = target return true end
    function unit:CanBuild(blueprintId) return true end
    function unit:GetPosition() return self.Position end
    function unit:GetBlueprint() return self.Blueprint end
    return unit
end

local nextStructureId = 500
makeStructure = function(position, opts)
    opts = opts or {}
    nextStructureId = nextStructureId + 1
    local unit = {
        Army = 1,
        Kind = "structure",
        Position = position,
        Dead = opts.Dead or false,
        EntityId = nextStructureId,
        Blueprint = { BlueprintId = opts.Bp or "ueb9901" },
        Health = opts.Hp or 100,
        MaxHealth = opts.MaxHp or 100,
        Built = opts.Built or false,
        Work = opts.Progress or 0,
    }
    function unit:GetPosition() return self.Position end
    function unit:GetBlueprint() return self.Blueprint end
    function unit:GetHealth() return self.Health end
    function unit:GetMaxHealth() return self.MaxHealth end
    function unit:IsBeingBuilt() return self.Built end
    function unit:GetWorkProgress() return self.Work end
    return unit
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
Create({ Polygon = rectangle })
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
            assert(lastMovePosition[1] == 20 and lastMovePosition[3] == 20,
                "home is the domain centre")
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
            engineerA = makeJobEngineer({ 12, 0, 12 })
            engineerB = makeJobEngineer({ 16, 0, 16 })
            engineerC = makeJobEngineer({ 20, 0, 20 })
            engineerD = makeJobEngineer({ 24, 0, 24 })
            ArmyBrains[1].Structures = { damaged }
            ArmyBrains[1].Engineers = { engineerA, engineerB, engineerC, engineerD }

            RosterTick()
            assert(jobMetrics().Assigned == 1, "one worker starts the job")

            for _ = 1, 501 do RosterTick() end
            local metrics = jobMetrics()
            assert(metrics.Escalations == 1, "stalled repair escalates +1")
            local jobs = domainJobList(jobSnapshot())
            assert(jobs[1].Workers == 2)

            -- keep stalling: the per-job cap (4) is a hard ceiling
            for _ = 1, 1600 do RosterTick() end
            metrics = jobMetrics()
            jobs = domainJobList(jobSnapshot())
            assert(jobs[1].Workers == 4, "per-job cap is never exceeded")
            assert(metrics.Escalations == 3, "escalation stopped at the cap")
            assert(table.getn(repairCalls) == 4)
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
            for index = 1, 8 do
                table.insert(structures, makeStructure({ 12 + index, 0, 12 }))
            end
            ArmyBrains[1].Structures = structures
            RosterTick()  -- snapshot of intact structures, no jobs

            ArmyBrains[1].Structures = {}
            RosterTick()  -- all eight vanished at once

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 6,
                "rebuild creation stops at MaxRebuildJobsPerDomain (6)")
            assert(table.getn(domainJobList(jobSnapshot())) == 6)
        """)

    def test_repair_creation_wins_slots_over_rebuild_flood(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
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
            assert(metrics.RepairCreated == 8,
                "repair jobs take their slots before the rebuild diff runs")
            assert(metrics.RebuildCreated == 4,
                "rebuilds fill only the four slots repair left free")
        """)

    def test_repair_jobs_get_workers_before_rebuild_jobs(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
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
            assert(repairWorkers == 6,
                "the repair pass claims the whole domain worker cap first")
            assert(rebuildWorkers == 0, "rebuilds wait for free workers")
        """)


if __name__ == "__main__":
    unittest.main()
