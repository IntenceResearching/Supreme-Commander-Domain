"""E5/E6 tests: owner-approved demolition is never rebuilt, and a rebuilt
factory gets its production queue back.

PLAN.md E5 hard requirement: "завершённый Ctrl+K/reclaim живого здания его
текущим владельцем исключает цель из recovery-list". PLAN.md E6: a factory that
died unintentionally must have its queue restored in order after the rebuild.

Lupa mocks only; they do not replace a FAF LuaPlus/game runtime test.
"""
from pathlib import Path
import unittest

from lupa.lua51 import LuaRuntime

from test_domain_jobs import JOB_MOCKS, MOCKS, SIM_SOURCE, RECT


FACTORY_MOCKS = r"""
-- Factory helpers on top of the shared structure mock: a blueprint that carries
-- the engine FACTORY category (the mod reads it from the blueprint table, never
-- from a hardcoded unit id), a Sim command queue, unit callbacks.
factoryBuildCalls = {}
IssueBuildFactory = function(units, blueprintId, count)
    table.insert(factoryBuildCalls, {
        Unit = units[1],
        BlueprintId = blueprintId,
        Count = count,
    })
end

makeFactory = function(position, opts)
    opts = opts or {}
    local factory = makeStructure(position, opts)
    factory.Blueprint = {
        BlueprintId = opts.Bp or "ueb1101",
        CategoriesHash = { FACTORY = true, STRUCTURE = true, TECH3 = true },
        Categories = { "FACTORY", "STRUCTURE" },
    }
    factory.Queue = opts.Queue or {}
    factory.UnitBeingBuilt = opts.BeingBuiltUnit or nil   -- FactoryUnit field
    function factory:GetCommandQueue() return self.Queue end
    function factory:AddUnitCallback(fn, kind)
        self.Callbacks = self.Callbacks or {}
        self.Callbacks[kind] = self.Callbacks[kind] or {}
        table.insert(self.Callbacks[kind], fn)
    end
    return factory
end

makeQueuedUnit = function(blueprintId)
    local unit = { Blueprint = { BlueprintId = blueprintId } }
    function unit:GetBlueprint() return self.Blueprint end
    function unit:GetFractionComplete() return 0.4 end
    return unit
end

makeArmyUnit = function(army)
    return { Army = army, Dead = false }
end
"""


class DemolitionAndQueueTests(unittest.TestCase):
    def runtime(self):
        lua = LuaRuntime(unpack_returned_tuples=True)
        lua.execute(MOCKS)
        lua.execute(JOB_MOCKS)
        lua.execute(FACTORY_MOCKS)
        lua.execute(SIM_SOURCE)
        return lua

    def test_self_destruct_completion_suppresses_rebuild_and_cancel_restores_it(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            tower = makeStructure({ 15, 0, 15 }, {})
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { tower }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()   -- baseline snapshot
            assert(jobMetrics().RebuildCreated == 0)

            -- Ctrl+K: the SimCallbacks hook records the intent before FAF's
            -- countdown starts.
            assert(MarkOwnerSelfDestruct({ tower }) == 1)
            tower.SelfDestructThread = true    -- FAF's five second countdown

            -- Still alive one pass later with the countdown running: the mark is
            -- kept, and nothing is rebuilt yet.
            RosterTick()
            assert(jobMetrics().RebuildCreated == 0)

            -- Countdown finished: the engine destroys the unit.
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.RebuildCreated == 0,
                "an owner-demolished structure must not be rebuilt")
            assert(metrics.OwnerDemolitions == 1)
            assert(table.getn(buildCalls) == 0)
            assert(table.getn(domainJobList(jobSnapshot())) == 0)

            -- A cancelled countdown (second Ctrl+K) must clear the intent so a
            -- later accidental loss is still rebuilt.
            other = makeStructure({ 22, 0, 22 }, {})
            ArmyBrains[1].Structures = { other }
            RosterTick()

            MarkOwnerSelfDestruct({ other })            -- start
            other.SelfDestructThread = true
            MarkOwnerSelfDestruct({ other })            -- toggle off
            assert(other.SelfDestructThread == true)    -- the mock keeps FAF's flag

            other.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 1,
                "a cancelled self-destruct is an ordinary loss")
        """)

    def test_mark_is_dropped_when_the_countdown_never_killed_the_structure(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            -- FAF filters the selection (full share ACU rule) or the click is
            -- cancelled without a running thread: a mark that outlives a pass
            -- while the structure is alive and idle must not veto anything.
            tower = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { tower }
            RosterTick()

            MarkOwnerSelfDestruct({ tower })
            tower.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().OwnerDemolitions == 1)
        """)

    def test_owner_reclaim_suppresses_rebuild_but_enemy_reclaim_does_not(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            owner = makeArmyUnit(1)
            enemy = makeArmyUnit(2)

            -- Owner reclaim: FAF calls Unit:OnReclaimed(reclaimer) at completion.
            own = makeStructure({ 15, 0, 15 }, {})
            ArmyBrains[1].Structures = { own }
            RosterTick()
            fireUnitCallback(own, "OnReclaimed", owner)
            own.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().RebuildCreated == 0,
                "owner reclaim is an approved demolition")
            assert(jobMetrics().OwnerDemolitions == 1)

            -- Enemy reclaim: the building was lost to someone else, so the
            -- normal rebuild rule still applies.
            lost = makeStructure({ 22, 0, 22 }, {})
            ArmyBrains[1].Structures = { lost }
            RosterTick()
            fireUnitCallback(lost, "OnReclaimed", enemy)
            lost.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().RebuildCreated == 1,
                "an enemy reclaim is not an owner-approved demolition")
            assert(jobMetrics().OwnerDemolitions == 1)
        """)

    def test_rebuilt_factory_restores_its_production_queue_in_order(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            factory = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Queue = {
                    { commandType = 8, blueprintId = "uel0101" },
                    { commandType = 8, blueprintId = "uel0101" },
                    { commandType = 8, blueprintId = "uel0201" },
                },
                BeingBuiltUnit = makeQueuedUnit("uel0301"),
            })
            engineer = makeJobEngineer({ 12, 0, 12 })
            ArmyBrains[1].Structures = { factory }
            ArmyBrains[1].Engineers = { engineer }

            RosterTick()
            assert(jobMetrics().FactoryQueuesCaptured == 1,
                "the factory queue is snapshotted while the factory lives")

            -- Unintentional loss: rebuild starts.
            factory.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()
            assert(jobMetrics().RebuildCreated == 1)
            assert(table.getn(domainJobList(jobSnapshot())) == 1)

            -- The foundation appears: the queue must not be captured from it.
            local foundation = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101", Built = true, Progress = 0.2,
            })
            ArmyBrains[1].Structures = { foundation }
            RosterTick()
            assert(jobMetrics().FactoryQueuesRestored == 0)
            assert(table.getn(factoryBuildCalls) == 0,
                "nothing is reissued while the factory is still building")

            -- Construction finished: the queue comes back, active unit first,
            -- then the pending orders in their original order with their counts.
            foundation.Built = false
            RosterTick()

            local metrics = jobMetrics()
            assert(metrics.Completed == 1)
            assert(metrics.FactoryQueuesRestored == 1)
            assert(metrics.FactoryOrdersRestored == 4)
            assert(table.getn(factoryBuildCalls) == 3)
            assert(factoryBuildCalls[1].BlueprintId == "uel0301")
            assert(factoryBuildCalls[1].Count == 1)
            assert(factoryBuildCalls[2].BlueprintId == "uel0101")
            assert(factoryBuildCalls[2].Count == 2)
            assert(factoryBuildCalls[3].BlueprintId == "uel0201")
            assert(factoryBuildCalls[3].Count == 1)
            assert(factoryBuildCalls[1].Unit == foundation)

            -- A restore happens at most once.
            RosterTick()
            assert(table.getn(factoryBuildCalls) == 3)
        """)

    def test_owner_demolished_factory_is_not_rebuilt_and_loses_its_queue(self):
        lua = self.runtime()
        lua.execute(RECT + r"""
            factory = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Queue = { { commandType = 8, blueprintId = "uel0101" } },
            })
            ArmyBrains[1].Structures = { factory }
            RosterTick()
            assert(jobMetrics().FactoryQueuesCaptured == 1)

            MarkOwnerSelfDestruct({ factory })
            factory.Dead = true
            ArmyBrains[1].Structures = {}
            RosterTick()

            assert(jobMetrics().RebuildCreated == 0)
            assert(jobMetrics().OwnerDemolitions == 1)
            assert(jobMetrics().FactoryQueuesRestored == 0)

            -- A replacement built by the player later gets no ghost orders.
            local replacement = makeFactory({ 15, 0, 15 }, { Bp = "ueb1101" })
            ArmyBrains[1].Structures = { replacement }
            RosterTick()
            assert(table.getn(factoryBuildCalls) == 0)
        """)

    def test_repeat_state_is_not_invented(self):
        """FAF only exposes IsRepeatQueue on UserUnit (UI), so the Sim side must
        never claim to restore the repeat flag (documented limitation)."""
        lua = self.runtime()
        lua.execute(RECT + r"""
            factory = makeFactory({ 15, 0, 15 }, {
                Bp = "ueb1101",
                Queue = { { commandType = 8, blueprintId = "uel0101" } },
            })
            assert(factory.IsRepeatQueue == nil)
            ArmyBrains[1].Structures = { factory }
            RosterTick()
            assert(jobMetrics().FactoryQueuesCaptured == 1)
        """)

    def test_scan_guards_for_e5_e6_are_present(self):
        source = (Path(__file__).resolve().parents[1]
                  / "lua/sim/domain_visual_prototype.lua").read_text()
        self.assertIn("MarkOwnerSelfDestruct", source)
        self.assertIn("Unit:AddUnitCallback", source)          # documented wire-up
        self.assertIn('"OnReclaimed"', source)
        self.assertIn("if Approval.Consume(rec.EntityId) then", source)
        self.assertIn("Approval.RestoreQueue(domain, job, job.Target)", source)
        self.assertIn("AddUnitCallback", source)

        hook = (Path(__file__).resolve().parents[1]
                / "hook/lua/SimCallbacks.lua").read_text()
        self.assertIn('WrapSelfDestruct("ToggleSelfDestruct")', hook)


if __name__ == "__main__":
    unittest.main(verbosity=2)
